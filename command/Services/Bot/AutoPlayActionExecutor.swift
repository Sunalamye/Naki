//
//  AutoPlayActionExecutor.swift
//  Naki
//
//  「已經決定要做什麼」之後，真正把它組成 Liqi request 送出去的那一層。
//
//  兩條 WebView path 共用的唯一動作 switch（9 種動作 + unknown：discard / riichi / chi / pon / kan /
//  hora / pass / kita / ryukyoku）。
//
//  **markHandled 的語意內聚在這裡**：只有 `sendRaw` 回 success 才消化這批 oplist——
//  沒有送出成功就不能把機會當成處理完。呼叫端不需要、也不應該自己標記。
//
//  ⚠️ 重試刻意**不**在這一層。
//  15 次重試在 `AutoPlayEngine`，它每一次都會重跑 `AutoPlayDecisionResolver.resolve`
//  與 `isStillValid`——因為延遲期間 oplist 可能已經換批，盲目重送等於拿舊決策操作
//  新機會。把次數搬進本層只有兩種結果：變成不重新決策的盲送，或與外層相乘（15×N）。
//

import Foundation

/// 自動打牌動作的唯一送出點。
///
/// 做成無依賴的 enum 而不是 `NakiWebCoordinator` 的方法，是為了可單測：coordinator
/// 要有 WebSession、bot 與 GameStore，而且是 `@MainActor class`（在 NakiTests host
/// 釋放會 SIGABRT，見 CLAUDE.md「專案結構的坑」）。把 sender、oplist 儲存體、log 通道都做成參數之後，
/// 「哪個動作送出哪一種 request」「成功才 markHandled」就有機械驗收依據。
enum AutoPlayActionExecutor {

    /// 拔北的權威回音窗下限（毫秒）
    static let kitaEchoTimeoutMs = 1500

    /// 送出一個已經決定好的動作。
    ///
    /// - Parameters:
    ///   - action: resolver 裁決後的動作（不是 AI 的原始推薦）
    ///   - tile: 動作附帶的牌名（MJAI 格式）；吃的變體不讀這裡，讀 `recommendations` 裡吃的 `chiVariant`
    ///   - snapshot: 這次動作依據的 oplist 快照；index／槓型／和牌型／pass 通道都由它推導
    ///   - recommendations: 目前的推薦清單（立直要從裡面找宣言牌）
    ///   - tsumoTile: 這一巡摸到的牌，用來判斷 moqie；nil 表示不是摸切
    ///   - sender: 動作送出器
    ///   - store: oplist 儲存體（正式路徑是 `LiqiOperationStore.shared`）
    ///   - log: 逐步細節（主路徑接 `debugServer.addLog`）
    ///   - event: 「為什麼沒送出」這種必須留在 events.log 的關鍵事件
    /// - Returns: 送出結果；**`nil` 代表一個 request 都沒組出來**（牌字串轉不了、
    ///   找不到宣言牌、推薦的槓種未獲授權、和牌未獲授權、未知動作）。這與「送出失敗」不同，但兩者都不會消化 oplist。
    /// - Parameter awaitResponseMs: > 0 時等同 msgId 的 RESPONSE 並驗第 2 層（伺服器有沒有
    ///   受理）。0＝只驗第 1 層（`sendRaw` 送進 WebSocket）。正式路徑傳 > 0，讓「送成功但伺服器拒絕」
    ///   不再被靜默當成功；不給預設值，漏傳就會退回只驗第 1 層。
    @discardableResult
    static func execute(
        action: Recommendation.ActionType,
        tile: String,
        snapshot: LiqiOperationSnapshot?,
        recommendations: [Recommendation],
        tsumoTile: String? = nil,
        sender: LiqiActionSender,
        store: LiqiOperationStore,
        awaitResponseMs: Int,
        echoTimeoutMs: Int,
        echo: (any SelfActionEchoObserving)? = nil,
        log: (String) -> Void = { _ in },
        event: (String) -> Void = { _ in }
    ) async -> LiqiSendResult? {

        // ① 把動作組成 request spec（組不出來一律 return nil，不消化 oplist）
        let spec: LiqiRequestSpec
        let expected: SelfActionEcho?

        switch action {
        case .discard:
            guard let majsoulTile = LiqiTile.majsoul(fromMJAI: tile) else {
                event("❌ 打牌: 無法轉換牌字串 \(tile)，未送出，保留 oplist")
                return nil
            }
            let moqie = (tsumoTile == tile)
            log("執行: 打牌 \(tile) → \(majsoulTile) (moqie=\(moqie))")
            expected = SelfActionEcho(.discard, tile: tile)
            spec = LiqiRequestBuilder.discard(tile: majsoulTile, moqie: moqie)

        case .riichi:
            // Mortal 把「立直宣言」與「捨牌」拆成兩個動作，但 ReqSelfOperation(type=7)
            // 必須同時帶上捨牌，因此取同一批推薦中機率最高的打牌當宣言牌。
            // 伺服器的立直 combination（可宣言牌）解析得出來時，只在裡面挑；
            // 挑不到（沒有推薦落在其中）或解析不出來就維持不限制，非法牌由伺服器拒絕後重試。
            // 本地 bot 的打牌項已是立直後的第二次推論；這裡的 combination 過濾是安全網。
            // ⚠️ 未驗證：combination 的實際字串格式（此處假設單張雀魂牌字串，`|` 分隔也吃）。
            let declarable = declarableRiichiTiles(snapshot)
            let discards = recommendations.filter { $0.actionType == .discard }
            let inCombination = discards.first { declarable.contains($0.displayTile) }
            if !declarable.isEmpty, inCombination == nil {
                event("⚠️ 立直: 推薦的捨牌都不在伺服器的可宣言牌 \(declarable.sorted()) 內，退回取最高機率捨牌")
            }
            guard let discardRec = inCombination ?? discards.first,
                  let majsoulTile = LiqiTile.majsoul(fromMJAI: discardRec.displayTile)
            else {
                event("❌ 立直: 找不到可宣言的捨牌，未送出，保留 oplist")
                return nil
            }
            let moqie = (tsumoTile == discardRec.displayTile)
            log("執行: 立直 + 捨 \(discardRec.displayTile) → \(majsoulTile)")
            expected = SelfActionEcho(.riichi, tile: discardRec.displayTile)
            spec = LiqiRequestBuilder.riichi(tile: majsoulTile, moqie: moqie)

        case .chi, .pon, .kan:
            let row = recommendations.first(where: { $0.actionType == action })
                ?? Recommendation(tile: tile, probability: 0, actionType: action)
            if action == .chi, row.chiVariant == nil, row.consumed == nil {
                log("⚠️ 吃: 推薦沒有吃的變體，只允許唯一組合")
            }
            guard let choice = snapshot?.meldChoice(for: row) else {
                let combos = snapshot?.operations.flatMap(\.combination) ?? []
                event("❌ 副露無法唯一對照 [\(combos.isEmpty ? "-" : combos.joined(separator: ", "))]，未送出，保留 oplist")
                return nil
            }
            if choice.fallback { log("⚠️ 吃: 無法對照組合，採用唯一授權") }
            let called = snapshot?.contextTile.flatMap(LiqiTile.mjai(fromMajsoul:))
            switch choice.type {
            case .kakan:
                expected = SelfActionEcho(.kakan, tile: row.meldTile ?? choice.tiles.first, consumed: row.consumed ?? [])
            case .ankan:
                expected = SelfActionEcho(.ankan, consumed: choice.tiles)
            default:
                var consumed = choice.tiles
                if choice.type == .minkan, consumed.count == 4, let called,
                   let calledIndex = consumed.firstIndex(of: called) { consumed.remove(at: calledIndex) }
                expected = SelfActionEcho(choice.type, tile: row.meldTile ?? called, consumed: consumed)
            }
            let index = UInt32(choice.index)
            log("執行: \(choice.type) index=\(index)")
            switch choice.type {
            case .chi: spec = LiqiRequestBuilder.chi(index: index)
            case .pon: spec = LiqiRequestBuilder.pon(index: index)
            case .ankan, .kakan, .minkan:
                spec = LiqiRequestBuilder.kan(type: choice.type, index: index)
            default: return nil
            }

        case .hora:
            guard let hora = snapshot?.horaOperation, let horaSpec = snapshot?.horaRequest() else {
                event("❌ 和牌: oplist 沒有和牌授權，未送出，保留 oplist")
                return nil
            }
            log("執行: 和牌 (type=\(hora.rawValue))")
            expected = SelfActionEcho(hora)
            spec = horaSpec

        case .none:
            let channel = snapshot?.passChannel ?? .chiPengGang
            log("執行: 過 (\(channel.method))")
            expected = nil
            spec = LiqiRequestBuilder.cancel(channel: channel)

        case .kita:
            // 拔北（三麻）：ReqSelfOperation type=11（babei）。
            // 只有三麻引擎的推薦會走到這裡（gate/resolver 已確認 oplist 有 babei）。
            let moqie = (tsumoTile == "N")
            log("執行: 拔北 (moqie=\(moqie))")
            expected = SelfActionEcho(.babei)
            spec = LiqiRequestBuilder.babei(moqie: moqie)

        case .ryukyoku:
            // 九種九牌：ReqSelfOperation type=10（kyushu）。
            // resolver 已確認 oplist 有 kyushu；推薦可能來自四麻 Mortal（index 44）、雲端或三麻引擎。
            log("執行: 九種九牌")
            expected = SelfActionEcho(.kyushu)
            spec = LiqiRequestBuilder.kyushu()

        case .unknown:
            event("❌ 未知動作類型，未送出，保留 oplist")
            return nil
        }

        // ② 送出，並依 awaitResponseMs / echoTimeoutMs 決定驗到第幾層
        let attempt = snapshot.flatMap { store.beginAttempt($0.sequence, automatic: true) }
        guard snapshot == nil || attempt != nil else { return nil }
        let result = await sendAndVerify(action: action, spec: spec, expected: expected,
                                         sender: sender, awaitResponseMs: awaitResponseMs,
                                         echoTimeoutMs: echoTimeoutMs, echo: echo, event: event)

        // ③ 只有**確認**才消化 oplist；失敗／拒絕／逾時都保留給重試框架
        //    （重試迴圈開頭的 isStillValid 會在 oplist 換批時停手，所以逾時重試不會雙送）。
        if let attempt { store.finishAttempt(attempt, accepted: result.success) }
        return result
    }

    /// 立直 operation 的 combination 轉成 MJAI 牌集合；沒有或解析不出來回空集合。
    private static func declarableRiichiTiles(_ snapshot: LiqiOperationSnapshot?) -> Set<String> {
        let tiles = (snapshot?.operation(of: .riichi)?.combination ?? [])
            .flatMap { $0.split(separator: "|").map(String.init) }
            .compactMap { LiqiTile.mjai(fromMajsoul: $0) }
        return Set(tiles)
    }

    /// 送出並套用三層成功判準。`awaitResponseMs == 0` 時只看第 1 層（sendRaw）。
    static func sendAndVerify(
        action: Recommendation.ActionType,
        spec: LiqiRequestSpec,
        expected: SelfActionEcho?,
        sender: LiqiActionSender,
        awaitResponseMs: Int,
        echoTimeoutMs: Int,
        echo: (any SelfActionEchoObserving)? = nil,
        event: (String) -> Void
    ) async -> LiqiSendResult {

        // baseline 必須在送出前取，否則會把別批的回音算成自己的
        let echoBaseline = echo?.count ?? 0

        guard awaitResponseMs > 0 else {
            return await sender.send(spec)   // 舊語意（測試預設）
        }

        let outcome = await sender.sendAwaitingResponse(spec, awaitResponseMs: awaitResponseMs)
        guard let raw = outcome.sent else {
            return LiqiSendResult(method: spec.method, msgId: 0, byteCount: 0,
                                  success: false, detail: "no_send_handler")
        }

        // 第 1 層就沒送出去（sendRaw 失敗）
        guard raw.success else { return raw }

        if let response = outcome.response {
            if response.hasError {
                // 第 2 層：伺服器拒絕了——這正是「sendRaw 回 success 但其實沒打成」的靜默失敗
                // （error 1004/1023/… 藏在 RESPONSE 裡）。不消化 oplist，交給重試框架。
                event("❌ 伺服器拒絕 \(action.rawValue): "
                      + (response.errorDescription ?? "error \(response.errorCode.map(String.init) ?? "?")")
                      + " → 保留 oplist 重試")
                return LiqiSendResult(method: raw.method, msgId: raw.msgId, byteCount: raw.byteCount,
                                      success: false,
                                      detail: "server_rejected:\(response.errorCode.map(String.init) ?? "?")")
            }
            // 第 3 層：伺服器受理不等於執行（2026-08-06 東家開局丟單，見
            // `SelfActionEchoTracker`）。不消化 oplist 就會由重試框架重送，
            // 而它每次都重驗 `isStillValid`，所以不會雙送。
            // 「過」跳過：伺服器不為 cancel 廣播我方 action，等它必然逾時。
            // 拔北首送 0.98 秒後才見回音時，700ms 窗已重送第二次（2026-10-09 房 13364）；
            // 手裡有兩張北時多送一次可能多拔一張。
            let echoWindow = action == .kita ? max(echoTimeoutMs, kitaEchoTimeoutMs) : echoTimeoutMs
            if let echo, let expected, echoTimeoutMs > 0,
               await !echo.waitForEcho(expected, after: echoBaseline, timeoutMs: echoWindow) {
                event("⚠️ \(action.rawValue) 已受理但 \(echoWindow)ms 內沒有權威回音（疑似丟單）→ 保留 oplist 重送")
                return LiqiSendResult(method: raw.method, msgId: raw.msgId, byteCount: raw.byteCount,
                                      success: false, detail: "no_echo")
            }
            return LiqiSendResult(method: raw.method, msgId: raw.msgId, byteCount: raw.byteCount,
                                  success: true, detail: "confirmed")
        }

        // 送出成功但沒等到 RESPONSE：不當成功。重試框架的 isStillValid 會判斷——
        // 若其實已打成，oplist 會換批 → 停手（不雙送）；若真的沒送到 → 再送一次。
        event("⚠️ \(action.rawValue) 已送出但 \(awaitResponseMs)ms 內沒有 RESPONSE → 保留 oplist")
        return LiqiSendResult(method: raw.method, msgId: raw.msgId, byteCount: raw.byteCount,
                              success: false, detail: "no_response")
    }
}
