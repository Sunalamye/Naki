//
//  NakiRuntime.swift
//  Naki
//
//  App 的組裝點（composition root）：**誰持有誰**，全專案只有這一份。
//
//  兩條 WebView path 共用這份組裝——bot、`liqiSender`、MCP 依賴表、模式收斂都只建
//  一次，「哪些能力不提供」是一個**值**（`session.supportsAutoPlay`）而不是另一份拷貝。
//  真正的平台差異（怎麼執行 JS、怎麼載入、交出哪個 View）收在 `WebSessionBackend`。
//
//  ## 生命週期
//
//  由 `NakiApp` / `Naki_MApp` 以 `@State` 持有一份，透過
//  `.environment(\.naki, runtime.environment)` 注入 Scene。
//  `NakiEnvironment` 的預設值只給 Preview（見該處）。
//

import Foundation
import SwiftUI

/// Naki 的全部活物件，以及它們之間的接線。
@MainActor
final class NakiRuntime {

    // MARK: - 狀態

    /// 牌局、連線與狀態列的唯一真實來源（SwiftUI 與 MCP 讀同一份）
    let store = GameStore()

    /// 使用者設定與這條 WebView path 的能力
    let settings = SettingsStore()

    // MARK: - 服務

    /// WebSocket → MJAI → Bot → `GameStore`
    let coordinator: NakiWebCoordinator

    /// 雀魂頁面（WebPage 或 WKWebView，平台差異只在它內部）
    let session: WebSession

    /// Liqi 動作／大廳請求送出器（Unity 時代唯一有效的動作面）
    private let liqiSender = LiqiActionSender()

    /// 自動打牌狀態機（單一 Task 迴圈；輪詢／延遲／重試都是 `Task.sleep`）
    private var autoPlayEngine: AutoPlayEngine?
    var isAutoPlayEngineRunning: Bool { autoPlayEngine != nil }
    var isDebugServerStarted: Bool { debugServer != nil }

    /// 對局結束後自動排下一場（只有 `.fullAuto` 模式會動）
    private var autoRematchEngine: AutoRematchEngine?

    /// MCP／Debug HTTP server（兩個平台都啟動，見 `DebugServer` 檔頭）
    private var debugServer: DebugServer?

    /// View 層看得到的副作用集合（一次組好，之後不變）
    private(set) var actions = NakiActions()

    /// 掃描到的插件（含無效的，供設定頁顯示原因）。放進 `PluginStore`（@Observable class）
    /// 讓引入/移除/重掃後 UI 能 reactive 更新（見 `PluginStore` 檔頭）。
    let pluginStore = PluginStore()
    var pluginDescriptors: [PluginDescriptor] { pluginStore.descriptors }

    let ui = UIState()

    /// 注入 Scene 的值
    var environment: NakiEnvironment {
        NakiEnvironment(store: store, settings: settings, actions: actions,
                        pluginStore: pluginStore, ui: ui,
                        logManager: .shared, jsInjection: .shared, parseFault: .shared)
    }

    // MARK: - 組裝

    init() {
        // ① 牌局側：coordinator 擁有 bot / event stream / WS handler，直接寫 store
        coordinator = NakiWebCoordinator(store: store)

        // ①-b 雲端推論設定注入：bot 在**每個決策點**經這個 closure 重讀設定
        //（修 key、換模型局中即生效）。只有這一條線；ReplayTools 自建的
        // controller 沒有 provider，replay 因此永遠走本地、決策指紋穩定。
        coordinator.bot.localModels = .live(settings)
        coordinator.bot.cloudConfigProvider = { [weak settings = settings] in
            settings?.cloudConfig
        }

        // ② 頁面側：JS bridge 的收件人就是 coordinator 的 WS handler
        session = WebSession(store: store,
                             settings: settings,
                             messageHandler: coordinator.websocketHandler)

        // ③ 互相接線（兩邊都不認得對方的型別，只認得協定）
        coordinator.observer = self
        session.lifecycle = coordinator
        settings.adoptAutoPlaySupport(session.supportsAutoPlay)

        // 插件：掃描只讀檔，不執行插件程式碼；沒有啟用插件＝只注入 bundled。
        pluginStore.descriptors = PluginRegistry.scan()
        session.setPluginInjection(pluginInjection())

        configureLiqiSender()
        adoptStoredAutoPlayMode()
        // test host 就是 App 本體：不跳過的話每次跑測試都會綁 8765 並啟動引擎
        let isTestHost = SettingsStore.isTestHost
        if !isTestHost { startAutoPlayEngine() }

        actions = makeActions()

        // 自動啟動 MCP Server（兩個平台、兩條 path 一律啟動）
        //
        // 頁面本身**不在這裡載入**：首次載入掛在 `WebSession.makeView()` 的 `.task` 上，
        // 等頁面真的要顯示了才開始（見 `WebSession.loadMajsoulIfNeeded`）。
        if !isTestHost { startDebugServer() }
    }

    /// `@MainActor` class 在 NakiTests host 釋放會 SIGABRT（見 CLAUDE.md「專案結構的坑」）
    nonisolated deinit {}

    // MARK: - Liqi 送出通道

    /// 送出鏈：Swift 組 envelope → base64 → `window.__nakiWebSocket.sendRaw(base64)`
    /// → JS 端取第一條 OPEN 的雀魂連線 `ws.send(buffer)`。
    ///
    /// 腳本字串與回傳值解析都在 `NakiWebSocketScript`；函式體語意（要值就寫 `return`）
    /// 由 `WebSession.callJavaScript` 統一，兩條 path 這裡看不到差別。
    private func configureLiqiSender() {
        // `addLog` 內部就會寫進 LogManager（並更新狀態列），所以這裡不能再 bridgeLog 一次；
        // 兩邊都寫的話，同一件事在 `/logs` 會以兩種前綴各出現一次。
        liqiSender.logHandler = { [weak self] message in
            let line = "[Naki] \(message)"
            if let server = self?.debugServer {
                server.addLog(line)
            } else {
                bridgeLog(line)
            }
        }

        liqiSender.sendHandler = { [weak self] base64 in
            guard let self else { return .failure("runtime_deallocated") }
            do {
                return NakiWebSocketScript.sendResult(
                    from: try await self.session.callJavaScript(
                        NakiWebSocketScript.sendRaw(base64: base64)))
            } catch {
                return .failure("js_error: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - 自動打牌

    /// 沿用上次選的模式，並收斂到這條 path 真的能執行的值。
    ///
    /// `commit` 會把收斂後的值寫回存檔：不寫的話存檔與 runtime 生效的模式會不一致，
    /// 下次啟動會讀回一個這條 path 跑不了的值。
    private func adoptStoredAutoPlayMode() {
        let stored = AutoPlayModeStore.load()
        store.autoPlayMode = AutoPlayAvailability.commit(
            stored, autoPlaySupported: settings.supportsAutoPlay)
        if store.autoPlayMode != stored {
            bridgeLog("[Naki] 存檔為自動模式，本路徑不支援 → 降級為推薦")
        }
        bridgeLog("[Naki] 自動打牌模式（沿用上次）: \(store.autoPlayMode.rawValue)")
    }

    /// 建立並啟動自動打牌狀態機。
    ///
    /// 引擎不認得 runtime：它只拿到 oplist 儲存體、送出器、一個「現在的上下文」
    /// closure 與兩條 log 通道。這是它能被單測的前提（`AutoPlayEngineTests` 與
    /// fail-safe fixture 建的是同一個型別）。
    ///
    /// **Legacy path 也跑這個迴圈**，但 `supportsAutoPlay == false` ⇒ 模式永遠不是
    /// `.auto` ⇒ `AutoPlayGate` 第一關就 `.skip(.notAutoMode)`（不記 log、不動作）。
    /// 收斂的權威是模式閘門一處，不是「這條 path 乾脆不啟動引擎」這種第二道 if。
    private func startAutoPlayEngine() {
        configureAutoPlayEngine(sender: liqiSender).start()
        startAutoRematchEngine()
    }

    /// 建立同一組資料和操作回呼，測試時由呼叫端注入不連網的送出器。
    func configureAutoPlayEngine(sender: LiqiActionSender) -> AutoPlayEngine {
        if let autoPlayEngine { return autoPlayEngine }
        let engine = AutoPlayEngine(
            store: LiqiOperationStore.shared,
            sender: sender,
            context: { [weak self] in
                guard let self else { return .init(mode: .off) }
                return .init(
                    mode: self.store.autoPlayMode,
                    recommendations: self.store.recommendations,
                    // 座位來源只有 `GameStore.autoPlaySeat` 一份定義
                    seat: self.store.autoPlaySeat,
                    isSanma: self.store.gameState.is3P,
                    sanmaCapableDecision: self.store.botStatus.isSanmaCapableDecision,
                    sanmaEngineAvailable: self.coordinator.bot.supports3P,
                    tsumoTile: self.store.tsumoTile,
                    // 延遲 stepper 的讀取端：每輪重取，調一下下一手就生效
                    actionDelayScale: self.settings.actionDelayScale,
                    // 推薦綁定的 oplist sequence：讓 .proceed 確認推薦與機會同源
                    recommendationsOplistSequence: self.store.recommendationsOplistSequence)
            },
            log: { [weak self] message in self?.logToStatusBar(message) },
            event: { [weak self] message in self?.logAutoPlayEvent(message) },
            // 「自動打牌不動作」上畫面的唯一一條路。其餘所有失敗訊息都只走 log，
            // 而 log 有去重（同一個原因只印一行）——故障越久痕跡越少。
            onCountdown: { [weak self] value in self?.store.autoPlayCountdown = value },
            onStallChanged: { [weak self] stall in self?.store.autoPlayStall = stall })

        autoPlayEngine = engine
        return engine
    }

    /// 「全自動」模式的續局引擎。
    ///
    /// 送出通道與自動打牌共用同一個 `liqiSender`——續局是大廳請求，走 `/gateway`，
    /// 由 sender 自己挑連線，這裡不另建第二條路。
    private func startAutoRematchEngine() {
        autoRematchEngine = AutoRematchEngine(
            context: { [weak self] in
                guard let self else { return .init(mode: .off) }
                return .init(mode: self.store.autoPlayMode,
                             prefersSanma: self.settings.fullAutoPrefersSanma,
                             sanmaEngineAvailable: self.coordinator.bot.supports3P,
                             roomPreference: self.settings.fullAutoRoomPreference)
            },
            // sid 的來源：遊戲自己送過的那些（Naki 自送的不算，見 ObservedMatchSids）。
            // 挑哪一個交給 RematchTargetResolver——它會優先用已確認的，
            // 目標房間沒打過時才用 MatchModeTable 推導候選。
            observations: { ObservedMatchSids.shared.observations },
            accountLevel: { [weak self] sanma in
                guard let record = await self?.fetchAccountInfo(awaitResponseMs: 4000),
                      let payload = record.fields["field2"] as? String else { return nil }
                let levels = AccountLevelParser.levels(fromBase64: payload)
                return sanma ? levels.sanma : levels.yonma
            },
            startMatch: { [weak self] sid, version in
                guard let self else { return false }
                let spec = LiqiRequestBuilder.startUnifiedMatch(
                    matchSid: sid, clientVersionString: version)
                let outcome = await self.liqiSender.sendAwaitingResponse(spec, awaitResponseMs: 6000)
                // 「送進 WebSocket」不算成功：只有同 msgId 的 RESPONSE 沒有 error 才算
                return outcome.response.map { !$0.hasError } == true
            },
            lobbyProbe: { [weak self] in await self?.fetchAccountInfo(awaitResponseMs: 3000) != nil },
            log: { [weak self] message in self?.logAutoPlayEvent(message) },
            onFailure: { [weak self] message in self?.store.statusMessage = message })
    }

    /// 帳號資訊查詢，同時是等級來源與大廳探針：沒帳號 id、逾時或伺服器拒絕都回 nil。
    ///
    /// 探針沿用 fetchAccountInfo（2026-08-01 實測可用）；
    /// 曾記錄 fetchServerTime 會被拒，但當時 hasError 誤判 field 1，結論未經驗證。
    private func fetchAccountInfo(awaitResponseMs: Int) async -> LiqiResponseRecord? {
        let accountId = coordinator.websocketHandler.majsoulAccountId
        guard accountId > 0 else { return nil }
        let spec = LiqiRequestBuilder.fetchAccountInfo(accountId: UInt32(accountId))
        let outcome = await liqiSender.sendAwaitingResponse(spec, awaitResponseMs: awaitResponseMs)
        guard let record = outcome.response, !record.hasError else { return nil }
        return record
    }

    /// 自動打牌的關鍵節點：`eventLog` 一份（LogManager 與 naki-events.log 都收得到），外加狀態列。
    ///
    /// 這些是「為什麼這樣打／為什麼沒打」的唯一線索，不能混在 parser 細節裡。
    /// 不經 `debugServer`：MCP server 停止時訊息不能消失；也不能再 `bridgeLog` 一次，
    /// 否則每條事件在 log 出現兩次。
    private func logAutoPlayEvent(_ message: String) {
        eventLog(message)
        store.statusMessage = message
    }

    /// 一般 log ＋ 狀態列（與 `NakiMCPDependencies.log` 同語意，但不依賴 debugServer 存在）
    private func logToStatusBar(_ message: String) {
        bridgeLog(message)
        store.statusMessage = message
    }

    /// 切換自動打牌模式（UI picker 與 MCP 共用同一個入口）。
    func setAutoPlayMode(_ mode: AutoPlayMode) {
        // 收斂＋持久化只有 `AutoPlayAvailability.commit` 一處
        let effective = AutoPlayAvailability.commit(
            mode, autoPlaySupported: settings.supportsAutoPlay)
        let changed = store.autoPlayMode != effective
        store.autoPlayMode = effective
        // 先同步撤銷舊模式的發送權，再等 WebKit；切走又切回時不能復活舊重試。
        if changed { autoPlayEngine?.modeDidChange(wakeImmediately: false) }

        if effective != mode {
            store.statusMessage = L10n.text("此裝置不支援自動送出，已改為推薦模式")
            bridgeLog("[Naki] 要求 \(mode.rawValue) → 降級為 \(effective.rawValue)："
                + AutoPlayAvailability.autoUnavailableReason)
        } else {
            bridgeLog("[Naki] 自動打牌模式設定為: \(effective.rawValue)")
            store.statusMessage = L10n.text("模式已變更: \(effective.localizedName), 推薦數: \(store.recommendations.count)")
        }
        bridgeLog("模式已變更: \(effective.rawValue), 推薦數: \(store.recommendations.count)")

        // 模式一改就要立刻反映在畫面上，不能等下一次 Bot 回應：
        // 切到 `.off` 時把遊戲內標記清掉，切回 `.recommend` / `.auto` 時重新染上。
        store.invalidateHighlight()
        Task { [weak self] in
            guard let self else { return }
            await self.session.syncHighlight()

            // 切到自動時，先把當前推薦真正畫到頁面，再開始動作計時。
            // 否則 0～1 秒的動作延遲可能先跑完，高亮看起來只在出牌前閃一下。
            guard self.store.autoPlayMode == effective else { return }
            self.autoPlayEngine?.wake()
        }

        // 離開全自動就取消待排的續局。不取消的話，使用者切回「推薦」之後，
        // 上一場結束時排的那個 45 秒等待仍會醒來，把帳號送進隊列。
        if !effective.autoRematch {
            autoRematchEngine?.cancel()
        }
    }

    /// 手動觸發自動打牌（MCP `bot_trigger`）。
    ///
    /// 排進引擎的下一輪，不自己送：三麻 fail-closed、無推薦、無 oplist 三道閘門
    /// 在 `AutoPlayEngine.runManualCycle` 裡。
    func triggerAutoPlayNow(delay: TimeInterval = 1.2) {
        autoPlayEngine?.requestManualTrigger(delay: delay)
    }

    /// 全自動：立刻排一場，不等 `end_game`。
    ///
    /// 在大廳切到全自動時沒有 `end_game` 可等——不主動踢一腳的話，使用者按了
    /// 「開始」會什麼都不發生。對局中呼叫也安全：伺服器會拒，而這一局的
    /// `end_game` 仍會照常觸發續局。
    func startFullAutoNow() {
        autoRematchEngine?.startNow()
    }

    // MARK: - MCP／Debug Server

    /// 這條 path 提供給 MCP／Debug HTTP 的全部能力。
    ///
    /// **會送出 Liqi request 的能力在 Legacy path 上一律不提供**（`supportsAutoPlay`
    /// 為 false 時）。不提供是明講出來的（帶一個可 grep 的短碼），不是靠「忘了接線」
    /// ——後者在工具輸出上看起來與「呼叫了但沒反應」一模一樣。
    /// 唯讀面（狀態快照、log、JS、截圖）與重連兩條 path 都有。
    private func makeMCPDependencies() -> NakiMCPDependencies {
        let javaScript = ExecuteJavaScriptAction(session: session)
        // 短碼而不是自由文字：它會出現在 MCP 工具輸出與 log 裡，要能被 grep
        let disabled = LiqiToolResult.legacySendDisabled
        let send: SendActionAction = settings.supportsAutoPlay
            ? SendActionAction(sender: liqiSender)
            : .unavailable(disabled)

        return NakiMCPDependencies(
            store: store,
            ui: ui,
            settings: settings,
            executeJavaScript: javaScript,
            captureScreenshot: CaptureScreenshotAction(),
            settingsWindow: SettingsWindowAction(),
            sendAction: send,
            passAccepted: { [weak coordinator] sequence in coordinator?.passAccepted(sequence) },
            startUnifiedMatch: StartUnifiedMatchAction(send: send),
            cancelUnifiedMatch: CancelUnifiedMatchAction(send: send),
            // 統一走主自動打牌路徑：推薦 → gate → resolver → LiqiActionSender，
            // 沒有第二條「照手牌排序索引直接打」的捷徑
            triggerAutoPlay: settings.supportsAutoPlay
                ? TriggerAutoPlayAction(runtime: self) : .unavailable,
            // Unity 下 GameMgr.clientHeatBeat 已不存在，改由 Swift 定期送 .lq.Lobby.heatbeat
            setAntiIdle: settings.supportsAutoPlay
                ? SetAntiIdleAction(sender: liqiSender) : .unavailable,
            gameSnapshot: GameSnapshotAction(
                store: store, accountSource: coordinator.websocketHandler),
            forceReconnect: ForceReconnectAction(session: session))
    }

    func startDebugServer() {
        guard !store.isDebugServerRunning else {
            store.statusMessage = L10n.text("MCP Server 已在運行")
            return
        }

        // 上一個 server 可能綁 port 全失敗而停在半死狀態：停掉再換新的才能重啟
        debugServer?.stop()
        let server = DebugServer(port: store.debugServerPreferredPort,
                                 dependencies: makeMCPDependencies())
        debugServer = server
        server.start()
    }

    func stopDebugServer() {
        debugServer?.stop()
        debugServer = nil
        store.isDebugServerRunning = false
        store.statusMessage = L10n.text("MCP Server 已停止")
        systemLog("[生命週期] MCP Server 已停止")
    }

    func toggleDebugServer() {
        if store.isDebugServerRunning {
            stopDebugServer()
        } else {
            startDebugServer()
        }
    }

    // MARK: - Action 集合

    /// 熱插拔：開關插件**免重新載入頁面**。
    ///
    /// 持久化到 `enabledPluginIds`（下次啟動照舊生效），同時對**當前活著的頁面**注入
    /// enable/disable JS。帶頁面守衛的插件只在下次 document-start 啟用、更新，停用仍立即執行。
    /// 找不到（或無效）的插件只持久化、不注入——避免注入壞源碼。
    func setPluginEnabled(id: String, enabled: Bool) {
        if enabled { settings.enabledPluginIds.insert(id) }
        else { settings.enabledPluginIds.remove(id) }
        session.setPluginInjection(pluginInjection())
        hotApplyPlugin(id: id, enabled: enabled)
    }

    private func enableScript(for descriptor: PluginDescriptor) -> String? {
        let overrides = descriptor.manifest?.settings.map {
            settings.pluginSettingOverrides(pluginId: descriptor.id, keys: Array($0.keys))
        } ?? [:]
        return PluginRegistry.enableScript(for: descriptor, overrides: overrides,
                                           mayModifyOutbound: settings.pluginsMayModifyOutbound)
    }

    /// 只對當前頁面注入 enable／disable JS（不動持久化與 user script）。
    private func hotApplyPlugin(id: String, enabled: Bool) {
        let script: String?
        if enabled {
            guard let descriptor = pluginDescriptors.first(where: { $0.id == id }),
                  descriptor.isValid else { return }
            script = enableScript(for: descriptor)
        } else {
            script = PluginRegistry.disableScript(id: id)
        }
        guard let script else { return }
        store.invalidateHighlight()
        let pending = session.fireJavaScript(script, label: "插件\(enabled ? "啟用" : "停用") \(id)")
        Task { [weak self] in
            await pending.value
            guard let self, !self.store.recommendations.isEmpty else { return }
            await self.session.syncHighlight()
        }
    }

    private static let diagnosticsScript = """
        return JSON.stringify(window.__nakiPlugins?.diagnostics?.()
          || {error: '插件診斷尚未載入，請確認 App 版本及遊戲頁面'}, null, 2);
        """

    /// 讀目前頁面的插件診斷；`reinject` 時先重新注入已啟用的有效插件。
    func pluginDiagnostics(reinject: Bool) async -> PluginDiagnostics {
        do {
            if reinject {
                store.invalidateHighlight()
                for descriptor in pluginDescriptors
                where settings.enabledPluginIds.contains(descriptor.id) && descriptor.isValid {
                    if let script = enableScript(for: descriptor) {
                        _ = try await session.callJavaScript(script)
                    }
                }
                if !store.recommendations.isEmpty { await session.syncHighlight() }
            }
            let result = try await session.callJavaScript(Self.diagnosticsScript)
            return (result as? String).map(PluginDiagnostics.report) ?? .noData
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// L3 總開關（§8.1）：持久化 + 對當前頁面即時注入新值（免 reload）。
    /// 呼叫端（UI）負責在由關轉開前做確認對話。
    func setPluginsMayModifyOutbound(_ on: Bool) {
        settings.pluginsMayModifyOutbound = on
        session.setPluginInjection(pluginInjection())
        let js = "window.__nakiPluginsMayModifyOutbound = \(on ? "true" : "false");"
        session.fireJavaScript(js, label: "設定插件 L3 總開關")
    }

    /// 重掃插件目錄，更新 `pluginDescriptors`。@Observable ⇒ UI 自動反映。
    /// URL 匯入落地後、或使用者手動放檔案後呼叫。
    ///
    /// 已啟用的插件以新源碼熱重載，下次頁面載入的注入只重建一次。
    /// 已啟用但消失或變無效的插件要從當前頁面卸掉；目錄整個不見的順便移出啟用清單，
    /// 無效但目錄還在的保留，讓使用者修好後自動恢復。
    func rescanPlugins() {
        PluginRegistry.removeStaleStaging()
        pluginStore.descriptors = PluginRegistry.scan()
        let known = Set(pluginDescriptors.map(\.id))
        let valid = Set(pluginDescriptors.filter(\.isValid).map(\.id))

        // scan 讀不出根目錄時回 []，不能據此清掉啟用清單：只移除「目錄確實不存在」的 id
        let enabled = settings.enabledPluginIds
        if let root = PluginRegistry.pluginsDirectory {
            let gone = enabled.subtracting(known).filter {
                !FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path)
            }
            settings.enabledPluginIds.subtract(gone)
        }
        session.setPluginInjection(pluginInjection())
        for id in enabled { hotApplyPlugin(id: id, enabled: valid.contains(id)) }
    }

    /// 逐一落地，有成功的就重掃（已啟用的會熱重載）。回傳失敗原因，成功的不列。
    func installPlugins(_ plugins: [ImportedPlugin]) -> [String] {
        let failures: [String] = plugins.compactMap { p in
            if case .failure(let e) = PluginImportSource.install(p, now: Date()) { return "\(p.id)：\(e.text)" }
            return nil
        }
        if failures.count < plugins.count { rescanPlugins() }
        return failures
    }

    /// 重抓每個已安裝插件的 `updateSource`，列出有新版的（不安裝）。
    func checkPluginUpdates() async -> [PluginUpdate] {
        var found: [PluginUpdate] = []
        for d in pluginDescriptors {
            guard let fresh = await PluginImportSource.fetchUpdate(pluginId: d.id) else { continue }
            found.append(PluginUpdate(fresh: fresh, installed: d.manifest))
        }
        return found
    }

    /// 檢查 App 有沒有新版。自動檢查受開關與 24 小時節流約束；手動（設定頁、App 選單）一律執行並回報結果。
    func checkForUpdate(manual: Bool) async {
        guard manual || UpdateChecker.shouldAutoCheck(
            enabled: settings.autoCheckUpdate, last: settings.lastUpdateCheck, now: Date())
        else { systemLog("[Update] 略過自動檢查（關閉或 24 小時內已查）"); return }

        let latest: ReleaseInfo?
        do {
            latest = try await UpdateChecker.fetchLatest()
        } catch {
            systemLog("[Update] 檢查失敗：\(error.localizedDescription)")
            if manual {
                store.updateCheckResult = .failed
                store.statusMessage = L10n.text("檢查失敗")
            }
            return
        }
        settings.lastUpdateCheck = Date()
        systemLog("[Update] 最新 \(latest?.version ?? "—")，目前 \(NakiAppVersion.short)")

        guard let info = latest,
              UpdateChecker.shouldSurface(info, local: NakiAppVersion.short,
                                          skipped: settings.skippedUpdateVersion, manual: manual)
        else {
            if manual {
                store.updateCheckResult = .upToDate
                store.statusMessage = L10n.text("已是最新版本")
            }
            return
        }
        store.availableUpdate = info
        if manual { store.updateCheckResult = .available(info.version) }
    }

    /// 設定先持久化。已啟用的插件重建下次注入內容，只有支援熱重載的才重跑當前實例。
    func setPluginSetting(id: String, key: String, value: Any) {
        settings.setPluginSettingValue(pluginId: id, key: key, value: value)
        if settings.enabledPluginIds.contains(id) { setPluginEnabled(id: id, enabled: true) }
    }

    /// 以目前的插件目錄、啟用清單與設定組出頁面載入時的插件注入源碼（無啟用插件＝nil）。
    private func pluginInjection() -> String? {
        let descriptors = pluginDescriptors
        return PluginRegistry.buildInjectionScript(
            descriptors: descriptors, enabled: settings.enabledPluginIds,
            mayModifyOutbound: settings.pluginsMayModifyOutbound,
            overridesFor: { [settings] id in
                guard let schema = descriptors.first(where: { $0.id == id })?.manifest?.settings
                else { return [:] }
                return settings.pluginSettingOverrides(pluginId: id, keys: Array(schema.keys))
            })
    }

    /// 以掃描時的目錄為準。檔案移除有可能被拒絕，成功後才改啟用清單及當前頁面。
    func removePlugin(id: String) {
        let error = pluginDescriptors.first(where: { $0.id == id })
            .map { PluginRegistry.remove(directory: $0.directory) } ?? PluginRegistry.remove(id: id)
        if let error {
            systemLog("[Plugin] 移除 \(id) 失敗：\(error)")
            store.statusMessage = L10n.text("移除插件失敗：\(error)")
            return
        }
        if settings.enabledPluginIds.contains(id) {
            setPluginEnabled(id: id, enabled: false)
        }
        rescanPlugins()
    }

    private func makeActions() -> NakiActions {
        NakiActions(
            setPluginEnabled: SetPluginEnabledAction(runtime: self),
            setPluginsMayModifyOutbound: SetPluginsMayModifyOutboundAction(runtime: self),
            removePlugin: RemovePluginAction(runtime: self),
            revealPluginDirectory: .live,
            fetchPluginImport: .live,
            installPlugins: InstallPluginsAction(runtime: self),
            checkPluginUpdates: CheckPluginUpdatesAction(runtime: self),
            checkForUpdate: CheckForUpdateAction(runtime: self),
            dismissUpdate: DismissUpdateAction(store: store, settings: settings),
            setPluginSetting: SetPluginSettingAction(runtime: self),
            forceReconnect: ForceReconnectAction(session: session),
            setAutoPlayMode: SetAutoPlayModeAction(runtime: self),
            startFullAuto: StartFullAutoAction(
                settings: settings, setMode: SetAutoPlayModeAction(runtime: self),
                startNow: StartFullAutoNowAction(runtime: self)),
            deleteBot: DeleteBotAction(coordinator: coordinator),
            cancelAutoPlay: { [weak self] id in
                guard let self, self.autoPlayEngine?.cancelCountdown(id) == true else { return }
                self.store.awaitingPlayer = self.coordinator.bot.awaitingPlayer
            },
            specifyLength: { [weak coordinator] length, scope in
                await coordinator?.specifyLength(length, for: scope)
            },
            toggleDebugServer: ToggleDebugServerAction(runtime: self),
            reloadPage: ReloadPageAction(session: session),
            switchServer: SwitchServerAction(session: session),
            connectionSettings: ConnectionSettingsAction(settings: settings, session: session),
            chooseServer: ChooseServerAction(
                settings: settings, switchServer: SwitchServerAction(session: session)),
            setKeepAliveInBackground: SetKeepAliveInBackgroundAction(session: session),
            setAppLanguage: SetAppLanguageAction(settings: settings),
            probeCloud: .live(),
            testCloudConnection: .live(),
            pluginDiagnostics: PluginDiagnosticsAction(runtime: self),
            clearLogs: ClearLogsAction(logManager: .shared),
            webView: WebViewAction(session: session))
    }
}

// MARK: - Bot 回應

extension NakiRuntime: BotResponseObserving {

    /// 模型剛跑完推論：同步遊戲內高亮，並叫醒自動打牌引擎。
    ///
    /// **不要在這裡直接送出**：繞過引擎就等於繞過閘門（三麻檢查、「已非本家打牌回合」
    /// 檢查）與去抖，變成第二個不受控的觸發源。兩個觸發源（輪詢與這裡）
    /// 走的是同一輪 `AutoPlayEngine.runCycle()`。
    func botDidRespond() {
        Task { [weak self] in
            guard let self else { return }

            // 推薦寫進 WebView、插件完成同一拍高亮之後，才叫醒自動打牌。
            // 高亮同步只代表已交付推薦，不能當成遊戲動畫播放完畢。
            await self.session.syncHighlight()
            self.autoPlayEngine?.recommendationsDidChange()
        }
    }

    /// Bot 被刪除：推薦已清空 → 高亮會送出 `clear()`，標記不會留在畫面上。
    func botDidReset() {
        autoPlayEngine?.botDidReset()
        Task { [weak self] in
            await self?.session.syncHighlight()
        }
    }

    func sessionDidChange() {
        autoRematchEngine?.cancel()
        autoPlayEngine?.gameDidEnd()
    }

    /// 一局結束（`end_kyoku`）：讓引擎在自動模式下送 confirmNewRound 進下一局。
    func roundDidEnd() {
        autoPlayEngine?.roundDidEnd()
    }

    /// 下一局開始（`start_kyoku`）：權威推進，清掉待確認。
    func roundDidBegin() {
        autoPlayEngine?.roundDidBegin()
    }

    /// 整場對局結束（`end_game`）：終局取消任何待送的 confirmNewRound。
    func gameDidEnd() {
        autoPlayEngine?.gameDidEnd()
        // 全自動模式才會真的動；其餘模式 engine 自己第一行就 return。
        autoRematchEngine?.gameDidEnd()
    }
}
