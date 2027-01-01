//
//  NakiWebCoordinator.swift
//  Naki
//
//  WebSocket → MJAI → Bot → `GameStore` 這條線的協調器。
//
//  兩條 WebView path（WebPage / WKWebView）共用這一份 MJAI pipeline，而且
//  coordinator 直接持有 `NativeBotController`、直接寫 `GameStore`，中間沒有轉發層。
//  在這裡加 path-specific 分支（log 前綴、`is3P` 的取法、要不要 `systemLog`）
//  就會退回「同一個 bug 存在兩份、而且只會修好其中一份」。
//

import Foundation
import MortalSwift

/// Bot 有新結果時要被通知的一方（正式路徑是 `NakiRuntime`：同步高亮 + 叫醒引擎）。
///
/// 用協定而不是 closure：coordinator 不該認得 `WebSession` 或 `AutoPlayEngine`。
@MainActor
protocol BotResponseObserving: AnyObject {
    /// 模型剛跑完推論，快照已經寫進 `GameStore`
    func botDidRespond()
    /// Bot 被刪除，本局資料已清空
    func botDidReset()
    /// 換頁或新對局，不得觸發終局後的續局。
    func sessionDidChange()

    // 對局流程生命週期：coordinator 看到 MJAI 事件邊界時通知，
    // `NakiRuntime` 轉給 `AutoPlayEngine` 決定要不要自動送 confirmNewRound。
    /// 一局結束（`end_kyoku`：ActionHule / ActionNoTile / ActionLiuJu）
    func roundDidEnd()
    /// 下一局開始（`start_kyoku`：ActionNewRound）
    func roundDidBegin()
    /// 整場對局結束（`end_game`：NotifyGameEndResult / NotifyGameTerminate）
    func gameDidEnd()
}

/// WebSocket → MJAI → Bot → `GameStore`。
@MainActor
final class NakiWebCoordinator {

    /// WebSocket 訊息處理器（同時是 `NakiAccountIdSource`）
    let websocketHandler = WebSocketMessageHandler()

    /// MJAI 事件流管理器
    let eventStream = MJAIEventStream()

    /// 原生 Bot 控制器（MortalSwift + Core ML）
    let bot = NativeBotController()

    private let store: GameStore

    /// 上一個事件處理失敗的訊息（連續同一個錯誤只記一次 log）
    private var lastProcessError: String?

    /// 高亮同步與自動打牌引擎的喚醒（由 `NakiRuntime` 注入）
    weak var observer: (any BotResponseObserving)?

    /// 事件序列化入口（intake）。
    ///
    /// 過去每則 WS MJAI 事件各包一個獨立 `Task { @MainActor }`，獨立 Task 間無順序保證、
    /// 各自內部 await 會亂序；且 `start_game` 在 `await createBot` 期間，後續事件的 Task
    /// 可能先跑 → 事件亂序 / 早於 bot 建立。改為單一 buffered AsyncStream + 單一 consumer
    /// 依序 `await handleMJAIEvent`，保證：
    ///   (1) FIFO：單一 stream / 單一 consumer，事件依到達順序處理；
    ///   (2) bot-ready-before-consume：`start_game` 的 handleMJAIEvent 會 `await createBot`
    ///       並啟動 eventStream consumer 後才返回。
    private(set) var intake: SerialEventIntake?
    /// 僅在連線恢復已重建，且尚無後續牌局事件時，省略同場認證的第二次重播。
    private var replayedOnConnect = false

    init(store: GameStore) {
        self.store = store
        setupEventIntake()
    }

    /// `@MainActor` class 在 NakiTests host 釋放會 SIGABRT（見 CLAUDE.md「專案結構的坑」）
    nonisolated deinit {}

    // MARK: - 接線

    private func setupEventIntake() {
        // 連線與牌局共用一個 FIFO。舊回呼不能持有已換頁的入口，也不能重置新頁的 bridge。
        let intake = SerialEventIntake(connectionChanged: { [weak self] connected in
            await self?.connectionChanged(connected)
        }) { [weak self] event in
            await self?.handleMJAIEvent(event)
        }
        self.intake = intake
        websocketHandler.majsoulBridge.onPassAccepted = { [weak self] sequence in
            self?.passAccepted(sequence)
        }
        websocketHandler.majsoulBridge.onBlockedRoundStart = { [weak self, weak intake] in
            intake?.afterPendingEvents { [weak self] in
                guard let self, self.eventStream.isGameInProgress else { return }
                self.replayedOnConnect = false
                self.eventStream.discardUnfinishedRound()
                self.observer?.roundDidBegin()
            }
        }
        websocketHandler.onMJAIEvent = { [weak intake] event in
            intake?.yield(event)
        }
        websocketHandler.onWebSocketStatusChanged = { [weak self, weak intake] connected in
            guard let self, let intake, self.intake === intake else { return }
            // 第一包 REQUEST 可能緊接著 open，這裡必須同步重置，否則會清掉新登記的 msgId。
            self.websocketHandler.reset()
            intake.connectionChanged(connected)
        }
    }

    private func connectionChanged(_ connected: Bool) async {
        replayedOnConnect = false
        store.isConnected = connected
        store.statusMessage = L10n.text(connected ? "已連線到雀魂伺服器" : "已斷開連線")
        if !connected {
            eventStream.stopConsumer()
            bridgeLog("[協調器] WebSocket 已斷線，停止消費並保留歷史")
        } else if eventStream.canResync() {
            await resyncBot()
            replayedOnConnect = eventStream.hasActiveConsumer
        } else {
            deleteBot()
        }
    }

    // A successful pass can be the last event until another player acts.
    func passAccepted(_ sequence: UInt64) {
        guard bot.passAccepted(sequence) else { return }
        store.apply(controller: bot)
        if store.autoPlayCountdown?.sequence == sequence { store.autoPlayCountdown = nil }
        store.autoPlayStall = nil
        observer?.botDidRespond()
    }

    // MARK: - Bot 生命週期

    /// 建立 Bot 並把狀態寫進 store。
    func createBot(playerId: Int, is3P: Bool) throws {
        guard let seat = UInt8(exactly: playerId), seat < (is3P ? 3 : 4) else { throw NativeBotError.invalidEvent }
        try bot.createBot(playerId: seat, is3P: is3P)
        store.apply(controller: bot)
        store.statusMessage = L10n.text("Bot 已建立 (Player \(playerId))")
    }

    /// 刪除 Bot 並清掉屬於這一局的資料。
    ///
    /// `gameState` 刻意保留（座位來源，見 `GameStore.clearAfterBotDeleted`）。
    func deleteBot() {
        lastProcessError = nil
        bot.deleteBot()
        store.clearAfterBotDeleted()
        observer?.botDidReset()   // 推薦已清空 → 高亮送出 clear()，標記不會留在畫面上
        bridgeLog("[協調器] Bot 已刪除並清除狀態")
    }

    /// 處理單一 MJAI 事件，並把推論結果寫進 store。
    @discardableResult
    func process(event: [String: Any]) async throws -> [String: Any]? {
        // event 帶著它那批 oplist 的 sequence（MajsoulBridge 在 parse 時標的）。
        // react 內部會在推薦真的刷新時把它綁到 controller.lastRecommendationsOplistSequence，
        // GameStore.apply 再從 controller 讀——所以這裡不需要自己傳 sequence。
        guard !Task.isCancelled else { return nil }
        let generation = bot.generation
        let response: [String: Any]?
        do {
            response = try await bot.react(event: event, requireLiveAuthorization: true)
        } catch {
            guard !Task.isCancelled, bot.generation == generation else { return nil }
            // controller 已清掉推薦；照樣寫進 store，畫面才不會停在上一個成功事件
            // （模型檔缺失時每個事件都會走到這裡）
            store.apply(controller: bot)
            let message = L10n.text("Bot：\(error.localizedDescription)")
            store.statusMessage = message
            store.botFailure = message
            observer?.botDidRespond()
            throw error
        }

        guard !Task.isCancelled, bot.generation == generation else { return nil }
        // 一次寫完整份快照（`GameStore.apply` 是牌局資料唯一的寫入點）。
        // 側欄的顯示閘門在 `DecisionSidebar`（讀 `autoPlayMode.showRecommendation`）：
        // 資料層保持真實，`/bot/status` 仍看得到模型實際算出什麼；只有
        // `highlightedTile`（現在標了哪一張）在 `.off` 時必須是 nil。
        store.apply(controller: bot)
        store.botFailure = nil

        // 高亮同步 + 通知自動打牌引擎「有新推薦了，不必等下一拍輪詢」。
        observer?.botDidRespond()
        return response
    }

    // MARK: - MJAI 事件

    private func handleMJAIEvent(_ event: [String: Any]) async {
        guard let eventType = event["type"] as? String else { return }

        mjaiLog("[協調器] MJAI 事件: \(eventType)")

        let alreadyReplayed = replayedOnConnect
        replayedOnConnect = false
        switch eventType {
        case "start_game":
            guard let playerId = event["id"] as? Int, (0..<4).contains(playerId) else {
                bridgeLog("[協調器] 錯誤: start_game 沒有 id 欄位!")
                return
            }

            // 三麻旗標：優先用 bridge 依 seatList 判定後帶下來的 `is3P`；
            // 沒有的話退回數 `names`。
            let is3P = (event["is3P"] as? Bool) ?? ((event["names"] as? [String])?.count == 3)

            bridgeLog("[協調器] start_game: 為玩家 \(playerId) 開始新遊戲 (is3P=\(is3P))")

            guard !is3P || playerId < 3 else { return }
            var opening = event
            let resume = opening.removeValue(forKey: MJAIEventKey.resumesGame) as? Bool == true
            let invalid = opening.removeValue(forKey: MJAIEventKey.invalidLength) as? Bool == true
            if resume, eventStream.isGameInProgress,
               eventStream.getPlayerId() == playerId, eventStream.getIs3P() == is3P {
                eventStream.expectRestoredRound()
                var changed = false
                let rule = MatchLength.read(opening)
                if let scope = eventStream.matchScope, invalid || rule != nil {
                    changed = eventStream.setMatchLength(rule, for: scope, temporary: false)
                }
                if changed || !alreadyReplayed || !eventStream.hasActiveConsumer {
                    await resyncBot()
                }
                return
            }
            observer?.sessionDidChange()

            eventStream.startNewGame()
            store.matchScope = eventStream.matchScope
            eventStream.emit(opening)
            deleteBot()

            do {
                try createBot(playerId: playerId, is3P: is3P)
                bridgeLog("[協調器] 已為玩家 \(playerId) 建立 Bot")
                systemLog("[生命週期] 對局開始，Bot 已建立 (Player \(playerId))")
                startEventConsumer()
            } catch {
                bridgeLog("[協調器] 錯誤: 建立 Bot 失敗: \(error)")
            }

        case "end_game":
            bridgeLog("[協調器] end_game: 清理中")
            systemLog("[生命週期] 對局結束，清除 Bot 與 UI 狀態")
            observer?.gameDidEnd()   // 終局：取消任何待送的 confirmNewRound
            eventStream.emit(event)
            eventStream.endGame()
            store.matchScope = nil
            deleteBot()   // 手牌／推薦／botStatus 一併清空
            store.statusMessage = L10n.text("遊戲結束")

        case "end_kyoku":
            // 局間結算：伺服器停在結算窗口等 confirmNewRound。通知引擎（受閘門控制）。
            observer?.roundDidEnd()
            eventStream.emit(event)

        case "start_kyoku":
            // 下一局的權威 action 已到 → 局間確認已生效，清掉待確認。
            observer?.roundDidBegin()
            eventStream.emit(event)

        default:
            eventStream.emit(event)
        }
    }

    private func startEventConsumer() {
        bridgeLog("[協調器] 啟動事件消費者...")

        eventStream.startConsumer { [weak self] event in
            guard let self else { return }

            let eventType = event["type"] as? String ?? "unknown"

            do {
                if let response = try await self.process(event: event) {
                    bridgeLog("[消費者] \(eventType) → 回應: \(response)")
                } else {
                    bridgeLog("[消費者] \(eventType) → 回應: 無")
                }
                guard !Task.isCancelled else { return }
                self.lastProcessError = nil
            } catch {
                guard !Task.isCancelled else { return }
                // 同一個錯誤（例如模型缺失）每個事件都會重來，只記第一次
                let message = "\(error)"
                if message != self.lastProcessError {
                    bridgeLog("[消費者] 處理 \(eventType) 時發生錯誤: \(error)")
                    self.lastProcessError = message
                }
            }
        }
    }

    /// 重新同步 Bot（WebSocket 重連時使用）。
    ///
    /// 會用 EventStream 重放歷史事件，讓新 Bot 恢復到當前遊戲狀態。
    func specifyLength(_ length: MatchLength, for scope: UUID) async {
        guard store.isConnected, bot.isInitialized,
              eventStream.setMatchLength(length, for: scope, temporary: true) else { return }
        await resyncBot(reconsidering: LiqiOperationStore.shared.pending)
    }

    func resyncBot(reconsidering offer: LiqiOperationSnapshot? = nil) async {
        guard let playerId = eventStream.getPlayerId() else {
            bridgeLog("[協調器] 無法重新同步: 歷史記錄中找不到 playerId")
            return
        }

        // 重連重建時，由歷史中的 start_game 取回三麻旗標，保持與原局一致
        let is3P = eventStream.getIs3P()

        bridgeLog("[協調器] 為玩家 \(playerId) 重新同步 Bot, 歷史事件數: \(eventStream.eventCount), is3P=\(is3P)")

        deleteBot()

        do {
            try createBot(playerId: playerId, is3P: is3P)
            // ☁️ 重放歷史事件期間抑制雲端呼叫：歷史決策不重問伺服器
            // （只涵蓋這條 history 重放；syncGame 重放走 live 路徑，由 CloudBot 依授權序號擋）
            // （否則重連要付 N 決策 × 3s 逾時預算＋額度）
            bot.prepareForResyncReplay(eventCount: eventStream.historyCount(reconsidering: offer))
            store.statusMessage = L10n.text("Bot 已重新同步 (Player \(playerId))")
            startEventConsumer()
            bridgeLog("[協調器] Bot 重新同步成功")
        } catch {
            bridgeLog("[協調器] 錯誤: Bot 重新同步失敗: \(error)")
        }
    }
}

// MARK: - 頁面導覽

extension NakiWebCoordinator: WebNavigationLifecycle {

    /// 頁面開始重新載入 → 丟掉本局的一切。
    ///
    /// 狀態列由 `WebSession` 自己處理；這裡只管牌局側。
    func webNavigationDidStart() {
        setupEventIntake()
        websocketHandler.fullReset()
        observer?.sessionDidChange()
        ObservedMatchSids.shared.cancelAwaitingGameKind()  // 重載後排隊作廢；留著會把下一局友人房的人數標到該 sid
        eventStream.endGame()
        store.matchScope = nil
        deleteBot()   // 手牌／推薦／botStatus 一併清空
        store.isConnected = false
        bridgeLog("[協調器] 導覽開始時完整重置 (包含 EventStream)")
    }
}
