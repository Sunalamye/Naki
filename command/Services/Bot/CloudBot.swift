//
//  CloudBot.swift
//  Naki
//
//  雲端推論裝飾器（docs/archive/plan/cloud-inference-plan.md）。
//
//  雲端不是平行引擎，是包在本地引擎外面的一層：本地引擎照餵每一個事件，
//  同時扮演合法動作閘門（本地回 nil ＝ 非決策點，連 API 都不打——省
//  round-trip 也省額度）、失敗 fallback 與立直捨牌後備。與 Akagi v3
//  `native.rs` 的 `remote_decision` 同構，但站在 `MahjongBot` 抽象上：
//  `local` 是 `any MahjongBot`，單測可以用 stub 引擎驗整條 overlay 流程。
//
//  必守語意（出處見 docs/reference/akagi-inference-api.md）：
//  - 每個決策點重讀設定並 reconcile（修 key、換模型局中即生效，變更 reset 斷路器）
//  - 斷路器 5s→120s：掛掉的伺服器一個視窗只付一次慢回合
//  - 立直兩段式：伺服器回裸 reach，附上 reach 再問一次拿捨牌；
//    第二段失敗＝整個決策退回本地（不做半雲半本地拼裝，見 decisions D3）。
//    第二段 429＝burst rate-limit（兩段是毫秒內連發）：短暫等待重試一次、
//    不開斷路器——rate limit 的伺服器是可達的（Akagi #227）
//  - 強制手（完整合法集單元素，最常見＝立直後摸切）本地回答、不打 API、
//    不動斷路器——伺服器只可能回同一手（Akagi #227/#228）
//  - reaction 明確為 null：可取消且首選為 none 才算過，其餘警告並退回本地
//  - 重連重放歷史事件期間抑制雲端呼叫（`suppressCloud(forNextEvents:)`）——
//    歷史決策早就做完了，重放時打 API 是純浪費（N 個決策 × 3s 逾時預算＋額度）。
//    syncGame 重放走 live 路徑，靠 `serverAuthorization` 擋掉授權已被取代的過期決策點
//

import Foundation

/// 把 `local` 引擎的決策點代理給 Akagi 推論伺服器的裝飾器。
@MainActor
final class CloudBot: MahjongBot {

    /// 本地引擎：閘門＋fallback，永遠先於雲端收到每一個事件。
    ///
    /// 三麻可使用 AkagiSanma 或 Miai。兩者皆不可用時，由 availableLocal 回報 nil。
    /// nil 時決策點改由**伺服器 oplist 驅動**（事件上的 `MJAIEventKey.oplistSequence`
    /// 標記，每批授權恰問一次雲端），雲端失敗＝這一手沒有推薦（誠實留空）。
    private let local: (any MahjongBot)?

    private let playerId: UInt8
    private let is3P: Bool

    /// 每個決策點重讀一次設定（由 `NakiRuntime` 注入 `SettingsStore.cloudConfig`）
    private let configProvider: () -> CloudInferenceConfig?

    /// 這批 oplist 授權（`MJAIEventKey.oplistSequence`）是否仍是伺服器當下待處理的那一批。
    ///
    /// 兩個用途：三麻本地引擎退回雲端-only 時的決策點守門（授權已被消化，autopass 競態，不再問雲端）；
    /// 以及 syncGame 重放歷史事件時，過期決策點（授權早被後續動作取代）不重問伺服器。
    /// 沒有序號的離線事件只餵本地引擎。即時路徑必須由控制器確認自家座位及有效序號。
    private let serverAuthorization: (UInt64) -> Bool
    private let canDecline: () -> Bool
    private var generation: UInt64 = 0
    private var seenNotices = Set<String>()

    /// 供測試注入 `URLProtocol` stub；正式路徑 ephemeral（牌局資料不落磁碟 cache）
    private let clientConfiguration: URLSessionConfiguration

    /// 本局的 per-kyoku 事件視窗（API 關著也累積，局中開啟能立刻上傳）
    private var kyokuStream = KyokuStreamAccumulator()

    /// 雲端 client（hold 一份重用；只在 URL/key 變更時重建）
    private var client: AkagiApiClient?

    /// client 目前對應的設定快照（變更偵測）
    private var appliedConfig: CloudInferenceConfig?

    /// 建不出 client 的設定 tombstone：同組壞設定只警告一次
    private var tombstone: CloudInferenceConfig?

    /// 指數退避斷路器（5s→120s）
    private var breaker = CloudBreaker()
    private let now: () -> Date

    /// 還剩幾個「重放中」的歷史事件要跳過雲端呼叫
    private var suppressRemaining = 0

    /// 同一批授權只問一次，重放事件不消耗序號。
    private var lastConsultedOplistSequence: UInt64?

    /// 雲端啟用期間連續以非雲端來源結束的決策數（fallback 可視化）
    private(set) var fallbackStreak = 0

    init(local: (any MahjongBot)?, playerId: UInt8, is3P: Bool,
         configProvider: @escaping () -> CloudInferenceConfig?,
         serverAuthorization: @escaping (UInt64) -> Bool,
         canDecline: @escaping () -> Bool = { false },
         clientConfiguration: URLSessionConfiguration = .ephemeral,
         now: @escaping () -> Date = Date.init) {
        self.now = now
        self.local = local
        self.playerId = playerId
        self.is3P = is3P
        self.configProvider = configProvider
        self.serverAuthorization = serverAuthorization
        self.canDecline = canDecline
        self.clientConfiguration = clientConfiguration
    }

    /// `@MainActor` class 在 NakiTests host 釋放會 SIGABRT（見 CLAUDE.md「專案結構的坑」）
    nonisolated deinit {}

    // If the bundled engine failed to load, a downloaded model can still
    // provide the local decision. Preserve cloud-only behavior when neither can.
    private var availableLocal: (any MahjongBot)? {
        if let engine = local as? MiaiBot, !engine.hasLocalEngine { return nil }
        return local
    }

    var identity: BotIdentity {
        let base = availableLocal?.identity
            ?? BotIdentity(name: "cloud-only", displayName: "雲端推論",
                           supports3P: false, isLocal: false)
        guard let cfg = appliedConfig else { return base }
        return BotIdentity(
            name: availableLocal == nil ? "cloud-only" : "cloud+\(base.name)",
            displayName: availableLocal == nil ? "雲端推論" : "\(base.displayName) ＋ 雲端",
            // 雲端只有在「啟用＋選了 3p 模型」時才如實支援三麻
            supports3P: base.supports3P || !cfg.model3P.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            isLocal: false)
    }

    var cloudHost: String? { client?.host }

    /// 雲端已設定但斷路器不健康或退避中——決策正在 rollback
    var cloudDegraded: Bool {
        client != nil && (!breaker.healthy || !breaker.allows(now: now()))
    }

    var cloudFallbackStreak: Int { fallbackStreak }

    /// 重連重放歷史事件前呼叫：接下來 `count` 個事件只走本地，不打 API。
    func suppressCloud(forNextEvents count: Int) {
        guard count > 0 else { return }
        suppressRemaining += count
        eventLog("[Bot] ☁️ 重連重放 \(count) 個歷史事件期間暫停雲端呼叫"
               + "（歷史決策不重問伺服器）")
    }

    func reset() {
        generation &+= 1
        seenNotices.removeAll()
        kyokuStream.reset()
        suppressRemaining = 0
        lastConsultedOplistSequence = nil
        fallbackStreak = 0
        local?.reset()
    }

    // MARK: - React

    func react(events: [[String: Any]]) async throws -> BotReaction? {
        guard let last = events.last else { return nil }
        generation &+= 1
        let epoch = generation
        // 依接收的筆數扣除。即使本地引擎拋錯，下一個即時事件也不會被當成歷史。
        let replay = suppressRemaining >= events.count
        suppressRemaining = max(0, suppressRemaining - events.count)
        for event in events {
            if event["type"] as? String == "start_game" {
                seenNotices.removeAll()
                lastConsultedOplistSequence = nil
                fallbackStreak = 0
            }
            kyokuStream.accumulate(event)
        }
        let localReaction = try await local?.react(events: events)
        guard generation == epoch else { return nil }
        guard MahjongDecisionPoint.isDecision(last, seat: Int(playerId)) else { return nil }
        guard !replay, !Task.isCancelled else { return localReaction }
        if availableLocal != nil {
            guard let localReaction, !localReaction.recommendations.isEmpty else { return nil }
            if localReaction.forced { return localReaction }
        }
        guard let sequence = last[MJAIEventKey.oplistSequence] as? UInt64,
              serverAuthorization(sequence) else { return localReaction }
        if sequence == lastConsultedOplistSequence { return nil }
        reconcileSession()
        guard let client, let cfg = appliedConfig, kyokuStream.hasUploadableWindow else { return localReaction }
        lastConsultedOplistSequence = sequence

        // 確認授權也涵蓋等待 HTTP、立直第二段與限流重試的時間。
        func current() -> Bool {
            !Task.isCancelled && self.generation == epoch && self.serverAuthorization(sequence)
                && self.configProvider() == cfg
        }
        let passAllowed = canDecline()
        let cloud = await cloudOverride(client: client, cfg: cfg, passAllowed: passAllowed, current: current)
        guard current() else { return generation == epoch ? localReaction : nil }
        if let cloud {
            fallbackStreak = 0
            return cloud
        }
        fallbackStreak += 1
        return localReaction
    }

    private func publish(_ notice: CloudServerNotice?) {
        guard let notice, seenNotices.count < 64, seenNotices.insert(notice.code).inserted else { return }
        eventLog("[Cloud] 伺服器通知 \(notice.level) \(notice.code)")
    }

    /// 僅列事件類型與數量，排除伺服器回顯、原始封包、座位、牌、名字與帳戶資料。
    static func eventSummary(_ events: [[String: Any]]) -> String {
        let known: Set<String> = ["start_game", "start_kyoku", "tsumo", "dahai", "chi", "pon", "ankan",
                                  "daiminkan", "kakan", "kita", "nukidora", "dora", "reach", "reach_accepted",
                                  "hora", "ryukyoku", "end_kyoku", "end_game"]
        let tail = events.suffix(12).map { event -> String in
            guard let type = event["type"] as? String, known.contains(type) else { return "?" }
            return type
        }
        return "events=\(events.count) tail=\(tail.joined(separator: " "))"
    }

    private func fail(_ error: Error, events: [[String: Any]]) {
        let delay = breaker.recordFailure(now: now())
        let reason: String
        if case let CloudAPIError.http(code, _, _, _) = error {
            reason = "HTTP \(code)" + (code == 422 ? " " + Self.eventSummary(events) : "")
        } else {
            reason = "傳輸或回應格式錯誤"
        }
        recordHealth(ok: false)
        eventLog("[Bot] 雲端推論失敗 \(reason)，\(Int(delay))s 內不再嘗試")
    }

    private func cloudOverride(client: AkagiApiClient, cfg: CloudInferenceConfig,
                               passAllowed: Bool, current: () -> Bool) async -> BotReaction? {
        guard current(), breaker.allows(now: now()) else { return nil }
        let events = kyokuStream.apiEvents(is3P: is3P)
        let model = cfg.model(is3P: is3P)
        let response: CloudReactResponse
        do {
            response = try await client.react(model: model.isEmpty ? nil : model,
                                              playerId: Int(playerId), events: events)
        } catch {
            if current() { fail(error, events: events) }
            return nil
        }
        guard current() else { return nil }
        publish(response.notice)

        let reaction: [String: Any]
        if let answer = response.reaction {
            reaction = answer
        } else if response.nullIsRankedPass, passAllowed {
            reaction = ["type": "none"]
        } else {
            eventLog("[Bot] 雲端無決策，改用本地 \(Self.eventSummary(events))")
            return nil
        }

        // 立直兩段式：伺服器回裸 reach（捨牌是第二個決策），附上 reach 再問一次。
        // 第二段失敗＝伺服器不穩：整個決策退回本地（decisions D3）。
        var reachDiscard: String?
        if (reaction["type"] as? String) == "reach" {
            reachDiscard = await resolveReachDiscard(client: client, model: model,
                                                     events: events, current: current)
            guard reachDiscard != nil else {
                eventLog("[Bot] ☁️ 立直第二段呼叫失敗，放棄雲端反應，改用本地決策")
                return nil
            }
        }

        guard let recommendations = CloudDecisionMapper.recommendations(
            reaction: reaction, candidates: response.candidates,
            reachDiscard: reachDiscard), !recommendations.isEmpty else {
            eventLog("[Bot] ☁️ 無法映射雲端反應，改用本地")
            return nil
        }

        // 立直須連同宣言牌都取得，整手可用才結束退避，避免第一段成功抹去連敗。
        breaker.recordSuccess()
        recordHealth(ok: true)
        let source = DecisionSource.cloud(model: response.model ?? (model.isEmpty ? "default" : model))
        eventLog("[Bot] ☁️ 雲端決策生效（\(source)）: "
               + "\(recommendations.count) items [\(recommendations.logSummary)]")

        // 防禦性把 actor 蓋成自家座位（伺服器應已設對）
        var action = reaction
        if action["actor"] != nil || (action["type"] as? String) != "none" {
            action["actor"] = Int(playerId)
        }
        return BotReaction(action: action, recommendations: recommendations,
                           source: source)
    }

    /// 立直第二段：把裸 reach 附到視窗尾再問一次，取回捨牌。
    ///
    /// 兩段是毫秒內連發，第二段吃到 429 是 burst rate-limit 而非伺服器掛
    ///（Akagi #227）：短暫等待重試一次；再 429 仍不開斷路器——rate limit 的
    /// 伺服器是可達的，開 5s→120s 退避會把接下來幾手一起賠進去
    ///（三麻退回雲端-only 時＝接下來幾手全部無推薦）。
    private func resolveReachDiscard(client: AkagiApiClient, model: String,
                                     events: [[String: Any]], current: () -> Bool) async -> String? {
        guard events.count < KyokuStreamAccumulator.eventLimit else { return nil }
        var followUp = events
        followUp.append(["type": "reach", "actor": Int(playerId)])
        var retriedAfterRateLimit = false
        while true {
            guard current() else { return nil }
            do {
                let response = try await client.react(model: model.isEmpty ? nil : model,
                                                      playerId: Int(playerId), events: followUp)
                guard current() else { return nil }
                publish(response.notice)
                if let reaction = response.reaction,
                   (reaction["type"] as? String) == "dahai",
                   let pai = reaction["pai"] as? String {
                    return pai
                }
                return nil
            } catch CloudAPIError.http(429, _, let retryAfter, _) {
                // 二連 429：這一手退回本地（D3 不變），但斷路器不開
                guard current(), !retriedAfterRateLimit else { return nil }
                retriedAfterRateLimit = true
                // Retry-After 解不出（缺席、HTTP-date、負數、NaN/Inf）用 0.4s；
                // 上限 1s——決策逾時預算才 3s，等更久不如退回本地
                let seconds = retryAfter.flatMap(Double.init)
                    .flatMap { $0.isFinite && $0 >= 0 ? min($0, 1.0) : nil } ?? 0.4
                // 取消（換局／重連）時放棄這一手，不再發第二次請求
                do { try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) } catch { return nil }
            } catch {
                // 宣告那次成功、跟進失敗＝伺服器不穩：開斷路器，下個決策不再付一次逾時。
                // 取消不是雲端故障（判法同 `cloudOverride`）
                if current() { fail(error, events: followUp) }
                return nil
            }
        }
    }

    /// 每決策 reconcile 設定與 client：URL/key 變更重建、關閉即拆除，
    /// 任何變更 reset 斷路器（使用者改設定＝明確的「現在再試一次」）。
    private func reconcileSession() {
        let current = configProvider()
        guard let cfg = current, cfg.isActive else {
            if client != nil || tombstone != nil {
                client = nil
                appliedConfig = nil
                tombstone = nil
                fallbackStreak = 0
                breaker.reset()
                eventLog("[Bot] ☁️ 雲端推論關閉，使用本機模型")
            }
            return
        }
        if cfg == appliedConfig { return }
        if cfg == tombstone { return }   // 同組壞設定只警告一次

        fallbackStreak = 0
        guard let built = AkagiApiClient(baseURL: cfg.baseURL, key: cfg.apiKey,
                                         configuration: clientConfiguration) else {
            client = nil
            appliedConfig = nil
            tombstone = cfg
            breaker.reset()
            eventLog("[Bot] ⚠️ 雲端推論設定無效（URL 無法解析），維持本地模型")
            return
        }
        let wasOff = client == nil
        client = built
        appliedConfig = cfg
        tombstone = nil
        breaker.reset()
        let model = cfg.model(is3P: is3P)
        eventLog("[Bot] ☁️ 雲端推論\(wasOff ? "已啟用" : "設定已更新")："
               + "伺服器 \(built.host)，模型 \(model.isEmpty ? "伺服器預設" : model)")
    }

    /// 只在健康狀態**轉變**時記 log：持續掛著的伺服器不會每一手都刷一行。
    private func recordHealth(ok: Bool) {
        guard ok != breaker.healthy else { return }
        breaker.healthy = ok
        if ok {
            eventLog("[Bot] ☁️ 雲端推論恢復，已回到線上模型")
        } else {
            eventLog("[Bot] ⚠️ 雲端推論不可用，退回本機模型")
        }
    }
}
