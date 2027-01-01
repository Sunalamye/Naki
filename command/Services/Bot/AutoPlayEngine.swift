//
//  AutoPlayEngine.swift
//  Naki
//
//  自動打牌的狀態機：「什麼時候動、等多久、送幾次」全部收在這一個型別裡。
//
//      單一 Task 迴圈 ── tick ──▶ AutoPlayGate ──▶（延遲）──▶ resolver ──▶ executor
//            ▲                      同一份 snapshot 一路往下傳
//            └── wake()：推薦更新／模式切換／手動觸發提早叫醒
//
//  - `Task.sleep` 同時擔任輪詢間隔、動作延遲與重試間隔，沒有 Timer 也沒有 asyncAfter。
//  - 重試是 `while` 迴圈，不是遞迴。
//  - 執行狀態是 enum（`idle`／`waiting`／`executing`），進出只有 `occupy(...)` 這個**作用域**
//    （`stop()` 另外直接歸零）：`defer { state = .idle }` 讓「一定歸零」變成語言保證。
//    自己手寫進出、漏掉任何一條結束路徑，殘留狀態會讓輪詢永久停用、自動打牌卡死。
//  - 決策用的 snapshot 由閘門一路傳到 executor，中途**不重讀** `store.pending`：
//    重讀等於讓「因為 A 批而觸發」的動作落在換批後的 B 批上，而 resolver 的
//    `isStillValid` 補救不到——它比對的是自己剛讀的那一份。
//  - 迴圈本身就是互斥：同一時間只有一輪在跑，所以閘門的 `hasActionInFlight`
//    在正常情況下恆為 false（仍然照傳，讓輸入保持完整）。
//
//  可單測是設計條件而不是副產品：oplist 儲存體、送出器、上下文、兩條 log 通道與所有
//  時間常數都做成參數，`runCycle()` 是一個可以直接呼叫並回傳完整軌跡的單位——
//  fail-safe fixture 因此測得到**產品程式碼**，不是 harness 自己的語意。
//

import Foundation

// MARK: - 一輪的結果

/// 一輪自動打牌的結論
///
/// 刻意 `nonisolated`：app target 開了 `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`，
/// 不標的話合成的 `==` 會是 MainActor 隔離的，測試端（沒開那個設定）拿它去做
/// `XCTAssertEqual` 就會冒出 isolation 告警。
nonisolated enum AutoPlayCycleOutcome: Equatable {
    /// 閘門擋下，附原因
    case skipped(AutoPlayGate.Reason)
    /// 真的送出去了；`action`／`tile` 是 **resolver 裁決後**的，不是 AI 推薦的
    case sent(action: Recommendation.ActionType, tile: String, attempts: Int)
    /// 有值得做的動作，但模式不允許自動送出
    case surfaced(Recommendation.ActionType)
    /// 沒送：閘門之外的原因（resolver 判斷、oplist 已換批、去抖）
    case notSent(reason: String)
    /// 送了但沒成功；此時 **oplist 必須仍然 pending**
    case sendFailed(action: Recommendation.ActionType, attempts: Int)
    /// 走「主動送過」那條路（實際送出由 `AutoPassDispatcher` 負責）；
    /// `handled` 就是「有沒有消化 oplist」，失敗時必須是 false
    case passed(attempts: Int, handled: Bool)
    /// 「過」一次都沒送：執行被取消，或這批 oplist 已經換掉
    case passSuperseded
}

/// 一輪的完整軌跡（斷言要看得到中間發生什麼，不能只有結果）
nonisolated struct AutoPlayCycle {
    /// 閘門的結論；nil 代表這一輪沒經過閘門（手動觸發）
    let gate: AutoPlayGate.Decision?
    let outcome: AutoPlayCycleOutcome
    /// 這一輪的診斷輸出（包含送進 log／event 通道的每一行，外加送出結果那一行）
    let log: [String]
    /// resolver 覆蓋 AI 推薦時的紀錄；nil 代表沒有覆蓋
    let overrode: (requested: Recommendation.ActionType,
                   resolved: Recommendation.ActionType)?
}

/// 自動打牌停滯：伺服器已經給了決策機會，但連續幾拍都沒送出任何動作。
///
/// **為什麼需要這個型別**：引擎所有的失敗與略過都只走 log
/// （`note(...)` 的兩個 sink 都是寫檔案的），而 `finish` 的去重讓同一個原因
/// 只輸出一行——**故障越持久，log 裡的痕跡越少**。同時側欄的綠點讀的是
/// `botStatus.isActive`（推論層），推論照跑它就照亮。
///
/// 結果是：一手都沒送出、log 只有一行、畫面顯示「運行中」。那不是「缺少錯誤訊號」，
/// 是顯示了一個會被誤讀成正常的訊號——正好違反 `design-review-vs-akagi.md` P9
/// 自己寫下的原則（「看起來一樣但其實不是決策」不行）。
nonisolated struct AutoPlayStall: Equatable {
    /// 最近一拍沒送出的原因。可能是機器原因碼（`notSent:...`），也可能是已在地化的句子
    /// （和牌送不出去），斷線時是 `LiqiSendResult.isOffline` 對應的 detail 字串。
    let reason: String
    /// 已經連續幾拍有機會卻沒動作
    let consecutiveTicks: Int
    /// 這段停滯是從哪一批 oplist 開始的
    let sinceSequence: UInt64
    /// 停滯已持續的實際秒數（拍數不等於秒數：一拍可能含送出延遲與重試）
    var elapsedSeconds: Int = 0
}

/// 執行位的狀態。
///
/// 「有沒有動作在跑」與「跑到哪一階段」是同一個值，只有 `occupy(...)` 與 `stop()` 能改它。
nonisolated enum AutoPlayExecutionState: Equatable {
    /// 沒有動作在跑，閘門可以放行
    case idle
    /// 已經決定要動，正在等模擬人類的送出延遲
    case waiting(id: UUID, delay: TimeInterval)
    /// 正在跑決策／送出／重試
    case executing(id: UUID)
}

/// 局間確認一輪的結論
///
/// `nonisolated`：與 `AutoPlayCycleOutcome` 同理，測試端（沒開 MainActor 預設隔離）
/// 拿它做 `XCTAssertEqual` 不該冒 isolation 告警。
nonisolated enum AutoConfirmCycleResult: Equatable {
    /// 這一輪沒有待確認的局間結算
    case noPending
    /// 閘門擋下（`.off`/`.recommend` 非自動、或三麻 fail-closed）；pending 保留
    case skipped(AutoPlayGate.Reason)
    /// 真的走了送出流程，附 dispatcher 的結論
    case dispatched(AutoConfirmOutcome)
    /// 已被伺服器受理（第 2 層），正在等權威 `ActionNewRound`（第 3 層）；這一輪不重送
    case awaitingRound
    /// watchdog 重送用完仍等不到 `ActionNewRound`，放掉待確認避免自動打牌餓死
    case abandoned
}

// MARK: - Engine

@MainActor
final class AutoPlayEngine {

    // MARK: - 上下文

    /// 引擎每次要決策時，向外面問到的當下狀態。
    ///
    /// 做成「一次取一份」而不是持有 coordinator：引擎不該知道 UI 的存在，
    /// 而且每次重試都要拿**最新**的推薦（延遲期間模型可能已經重算）。
    struct Context {
        var mode: AutoPlayMode = .auto
        var recommendations: [Recommendation] = []
        /// 自家座位（`GameStore.autoPlaySeat`，兩條 path 同一份定義）
        var seat: Int = 0
        var isSanma: Bool = false
        /// 這批推薦是否由三麻引擎算出（`BotStatus.isSanmaCapableDecision`，每輪重取）
        var sanmaCapableDecision: Bool = false
        /// 目前引擎是否支援三麻（局間確認用；見 `AutoPlayGate.allowsConfirm`）
        var sanmaEngineAvailable: Bool = false
        /// 這一巡摸到的牌，用來判斷 moqie
        var tsumoTile: String?
        /// 使用者的延遲基準係數（`SettingsStore.actionDelayScale`）。
        ///
        /// 每輪從 context 重取，所以 stepper 一調就在下一手生效，不必重啟引擎。
        /// 1.0＝現行行為；乘進 `ActionDelayModel.delay(for:scale:)`。做進 context 而不是
        /// 讓引擎持有 settings：引擎不認得 UI／設定物件，這是它能被單測的前提。
        var actionDelayScale: Double = 1.0
        /// `recommendations` 是針對哪一批 oplist 算的（`GameStore.recommendationsOplistSequence`）。
        /// `.proceed` 用它確認推薦與當前決策機會同源；nil 代表推薦不綁任何 oplist。
        var recommendationsOplistSequence: UInt64?
    }

    /// 所有時間常數與次數上限。
    ///
    /// 集中在這裡的理由是**測試要能把它們歸零**：fixture 不該真的等 1.8 秒的
    /// 送出延遲或 0.2 秒的重試間隔。正式路徑用 `.live`。
    ///
    /// `nonisolated`：它是 `init` 的預設引數，而預設引數的運算式在 nonisolated
    /// 環境下檢查——不標的話 `.live` 會冒出 actor-isolation 告警。
    nonisolated struct Timing {
        /// 輪詢間隔
        var poll: TimeInterval = 1.0
        /// 副露機會在多久之後才允許「因為沒推薦而自動送過」
        ///
        /// 要比「oplist 到達 → 推論完成 → 推薦同步」的總延遲長。context 沒有「推論進行中」
        /// 的訊號可用，只能靠時間：live 曾見事件佇列延遲後推論 5 秒才到、雲端逾時預算 3 秒，
        /// 2 秒會在推論完成前搶先送過（不可逆）。上限而已：實際寬限期不超過
        /// 該批 `timeFixed - 1` 秒（見 `runCycle`）。段位場的等待會吃到長考時間，
        /// 這是取捨——搶送「過」不可逆，晚送最壞是伺服器逾時自己判過。
        var callPassGrace: TimeInterval = 8.0
        /// 和牌送出失敗的重試間隔。比一般動作（`retry`）長、比「過」（`passRetry`）短；0.2 的理由未知
        var horaRetry: TimeInterval = 0.2
        /// 「過」送出失敗的重試間隔（0.5 的理由未知）
        var passRetry: TimeInterval = 0.5
        /// 其餘動作送出失敗的重試間隔（0.1 的理由未知）
        var retry: TimeInterval = 0.1
        /// 一輪之內最多送幾次
        ///
        /// 從 50 降到 15：觸發點已經確認過 oplist 存在，這裡要處理的只是短暫空窗，
        /// 多試幾十次不會讓它比較可能消失。每次嘗試還要等 RESPONSE（`actionAwaitResponseMs`）
        /// 與回音（`actionEchoTimeoutMs`），所以一輪的最長佔用時間遠大於次數乘 `retry`。
        var maxAttempts: Int = 15
        /// 打牌／副露／和牌送出後等同 msgId RESPONSE 的毫秒數（第 2 層驗證）。
        /// 0＝只驗第 1 層（sendRaw）。正式路徑 800ms：實測 RESPONSE 約 100ms 到，800ms 有餘裕；
        /// 「送成功但伺服器拒絕（error 1004/1023/…）」不再被靜默當成功、能自動重送。
        var actionAwaitResponseMs: Int = 800
        /// 第 3 層：受理後等我方權威動作廣播的毫秒數；0＝停用（測試預設）。
        /// 700ms 來自實測——正常回音 < 100ms，丟單那次是 16 秒，門檻不必精算。
        var actionEchoTimeoutMs: Int = 0
        /// 同一批 oplist 一輪送不出去之後，下一輪要先等這麼久；之後每輪加倍，
        /// 上限 `failureBackoffCap`。0＝不退避（測試預設）。
        /// 沒有它，每輪 15 次的上限會被下一輪歸零，live 拔北 5 分鐘重送 1246 次。
        /// 預設起始值 0；正式路徑 `.live` 起始 2 秒，上限 30 秒。2 與 30 的數值理由未知（引入的 commit 只寫了數字）。
        var failureBackoff: TimeInterval = 0
        var failureBackoffCap: TimeInterval = 30
        /// 「過」最多送幾次（伺服器逾時會代打，不必跟和牌一樣拚）。5 這個數字的理由未知
        var passAttempts: Int = 5
        /// 副露寬限期要比該批視窗（`timeFixed`）短多少秒，留給送出與伺服器處理；1 的理由未知
        var callPassWindowMargin: TimeInterval = 1.0
        /// 去抖窗在擬人延遲之外多加的秒數；0.5 的理由未知。推測是跨輪退避之前的遺留（依 23d9eb4 commit 推得，未驗證）
        var debounceSlack: TimeInterval = 0.5
        /// 送出前的模擬人類延遲；nil＝用 `ActionDelayModel`（正式路徑）。
        ///
        /// 第二個參數是使用者的延遲係數（`Context.actionDelayScale`），第三個是該批
        /// 操作剩餘秒數（0＝未知，已耗盡時略過延遲）：seam 帶著它們，測試才驗得到「引擎真的把 stepper 與
        /// 時限讀出來並往下傳」，而不是寫進去沒人讀的假控制。
        /// 正式路徑（nil）走 `ActionDelayModel.delay(for:scale:deadline:)`。
        var actionDelay: ((Recommendation.ActionType?, Double, TimeInterval) -> TimeInterval)?

        // MARK: 局間確認（confirmNewRound）

        /// 局結束到送出 confirmNewRound 之間的等待。
        ///
        /// 給終局一個緩衝：最後一局的 `end_kyoku` 之後緊接著會來 `NotifyGameEndResult`
        /// （終局，不是進下一局）。等這段時間，若終局訊號先到並清掉 pending，這一輪的
        /// dispatcher 開頭 `isSuperseded` 就會停手，不會對終局誤送 confirmNewRound。
        /// 結算窗口有數十秒，多等這一下沒有代價。
        var confirmGrace: TimeInterval = 0.8
        /// confirmNewRound 被伺服器受理（RESPONSE 無 error，第 2 層）之後，等權威
        /// `ActionNewRound`（第 3 層）到達的上限。逾時仍沒進下一局，就重送 confirmNewRound
        /// ——RESPONSE 可能假成功、或 hook 漏了那個 frame，沒有這道 watchdog 會整局卡在
        /// 結算畫面、不重試也不 resync。結算窗口有數十秒，這個上限給得寬。
        var confirmAckWatchdog: TimeInterval = 6.0
        /// 初送之外最多再派送幾批；上一批從未收到 ACK 與收到 ACK 卻等不到開局共用。
        /// 用盡即放掉局間確認，顯示警告並恢復一般輪詢。
        var confirmMaxWatchdogResends: Int = 3
        /// 時鐘 seam：watchdog 的起算與比對都用它，測試可注入可控時鐘。
        /// 用它而不是 runConfirmCycle 的入口時間——ack 實際發生在 grace + 送出 + 等 RESPONSE
        /// 之後，用入口時間當起算點會讓後段 attempt 成功時 watchdog 立刻誤判逾時。
        var clock: () -> Date = Date.init
        /// confirmNewRound 的送出策略
        var confirmPolicy: AutoConfirmDispatcher.RetryPolicy = .default
        /// 送 confirmNewRound 並判斷伺服器是否受理；nil＝正式路徑
        /// （`sender.sendAwaitingResponse(confirmNewRound)`）。做成 seam 是為了讓
        /// 「成功清 pending／失敗保留」在單測裡不必碰 `LiqiResponseStore` 單例。
        var confirmSend: (() async -> LiqiToolSendOutcome)?

        var waitPolicy: AutoPlayWaitPolicy?
        static let live = Timing(actionEchoTimeoutMs: 700, failureBackoff: 2, waitPolicy: .init())
    }

    // MARK: - 依賴

    private let store: LiqiOperationStore
    private let sender: LiqiActionSender
    private let context: () -> Context
    /// 逐步細節（正式路徑接 `DebugServer.addLog`）
    private let log: (String) -> Void
    /// 「為什麼這樣打／為什麼沒打」——必須進 events.log
    private let event: (String) -> Void

    /// 停滯狀態變化時通知外界（UI 用）。log 之外的第二條通道——
    /// 這是「自動打牌不動作」唯一能上得了畫面的路。
    private let onStallChanged: (AutoPlayStall?) -> Void

    /// 目前這段停滯已經連續幾拍
    private var stallTicks = 0
    private var stallSequence: UInt64?
    /// 送不出去的那批 oplist 與下一次可以再試的時間；換批即失效，送出成功就清掉
    private var backoff: (sequence: UInt64, delay: TimeInterval, until: Date, offline: Bool)?
    /// 目前回報出去的停滯（用來去重，只在真的變化時通知）
    private var reportedStall: AutoPlayStall?
    private let timing: Timing
    /// 我方權威動作回音的觀測面（第 3 層驗證；`timing.actionEchoTimeoutMs == 0` 時不使用）。
    /// init 的 `echoOverride` 為 nil 時用 `.shared`；`AutoPlayActionExecutor.echo` 的 nil 則是「不等回音」，
    /// 兩者語意相反，所以 init 參數不叫 `echo`。
    private let echo: any SelfActionEchoObserving

    // MARK: - 狀態

    /// 執行位。只有 `occupy(...)` 與 `stop()` 能改。
    private(set) var state: AutoPlayExecutionState = .idle

    /// 去抖：兩個觸發源（輪詢／推薦更新）現在是同一條路，共用同一份狀態不再是耦合
    private var debounce = Debounce()

    /// 單一 Task 迴圈（取代 Timer）
    private var loop: Task<Void, Never>?
    /// 輪詢間隔的睡眠；`wake()` 靠取消它提早叫醒迴圈
    private var nap: Task<Void, Never>?
    private var wakeRequested = false
    private var activeDelay: Task<Void, Never>?

    /// 待處理的手動觸發（`requestManualTrigger`，唯一呼叫端是 `NakiRuntime.triggerAutoPlayNow`）
    private var pendingManual: (sequence: UInt64, delay: TimeInterval)?
    private let onCountdown: (AutoPlayCountdown?) -> Void
    private(set) var countdown: AutoPlayCountdown? {
        didSet { if countdown != oldValue { onCountdown(countdown) } }
    }

    /// 每局只有一份確認預算。相同局末重送不能覆寫 ACK 或重啟已用盡的預算。
    private struct Confirmation {
        // 連續允許自動確認的時間。暫停只清這個時鐘，保留 ACK 與已用額度。
        var since: Date?
        var ackedAt: Date?
        var batches = 0
    }

    private enum ConfirmPhase {
        case idle
        case pending(Confirmation)
        case abandoned
    }

    private var confirmPhase: ConfirmPhase = .idle
    var confirmPending: Bool {
        if case .pending = confirmPhase { return true }
        return false
    }

    var confirmAckedAt: Date? {
        guard case .pending(let request) = confirmPhase else { return nil }
        return request.ackedAt
    }

    /// 舊請求回來時，下一局可能也已經結束。單靠 confirmPending 無從區分。
    private var executionGeneration: UInt64 = 0

    /// 本輪的診斷軌跡（每輪開頭清空）
    private var trace: [String] = []
    private var overrode: (requested: Recommendation.ActionType,
                           resolved: Recommendation.ActionType)?

    // MARK: - 建立

    init(store: LiqiOperationStore,
         sender: LiqiActionSender,
         timing: Timing = .live,
         echoOverride: (any SelfActionEchoObserving)? = nil,
         context: @escaping () -> Context,
         log: @escaping (String) -> Void = { _ in },
         event: @escaping (String) -> Void = { _ in },
         onCountdown: @escaping (AutoPlayCountdown?) -> Void = { _ in },
         onStallChanged: @escaping (AutoPlayStall?) -> Void = { _ in }) {
        self.store = store
        self.sender = sender
        self.timing = timing
        self.echo = echoOverride ?? SelfActionEchoTracker.shared
        self.context = context
        self.log = log
        self.event = event
        self.onCountdown = onCountdown
        self.onStallChanged = onStallChanged
    }

    /// `@MainActor` class 在 NakiTests host 釋放會 SIGABRT（見 CLAUDE.md「專案結構的坑」）
    nonisolated deinit {}

    // MARK: - 迴圈

    /// 啟動輪詢迴圈。重複呼叫無效果。
    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.tick()
                guard !Task.isCancelled else { return }
                await self.sleepUntilNextTick()
            }
        }
    }

    /// 停止迴圈（App 收掉、或測試結束）
    func stop() {
        loop?.cancel()
        loop = nil
        nap?.cancel()
        nap = nil
        wakeRequested = false
        state = .idle
        resetConfirm()
    }

    /// 提早結束這次輪詢間隔。
    ///
    /// 事件驅動的觸發（推薦更新／模式切換／手動觸發）不必等下一拍。
    /// 叫醒之後仍走**同一個**閘門與同一份去抖狀態——事件源不可以自己繞過去直接送出。
    func wake() {
        wakeRequested = true
        nap?.cancel()
    }

    // Bot 被移除時，舊序號在伺服器仍然有效。重播完成前不能靠和牌保護
    // 或逾時跳過重新排程。新授權不受影響，也不把重建誤記為玩家按取消。
    private var rebuildingSequence: UInt64?

    func botDidReset() {
        rebuildingSequence = store.pending?.sequence
        invalidateActions()
    }

    private func waitingForBot(_ offer: LiqiOperationSnapshot, _ ctx: Context) -> Bool {
        guard rebuildingSequence == offer.sequence else { return false }
        guard ctx.recommendationsOplistSequence == offer.sequence, !ctx.recommendations.isEmpty,
              store.automaticState(offer.sequence) == .available else { return true }
        rebuildingSequence = nil
        return false
    }

    /// 模型給了新推薦
    func recommendationsDidChange() {
        wake()
    }

    /// 使用者改了模式。
    ///
    /// 重設去抖：切模式是明確的使用者意圖，不該被「剛才才觸發過同一個推薦」擋住。
    func modeDidChange(wakeImmediately: Bool = true) {
        invalidateActions()
        if case .pending(var request) = confirmPhase, confirmBlocked() != nil {
            request.since = nil
            confirmPhase = .pending(request)
        }
        if wakeImmediately { wake() }
    }

    /// 送出端取得本手的操作權之前才可取消。過期按鈕不能取消下一個倒數。
    @discardableResult
    func cancelCountdown(_ id: UUID) -> Bool {
        guard let current = countdown, current.id == id,
              case .waiting(let waitingID, _) = state, waitingID == id else { return false }
        guard store.cancelAutomatic(current.sequence) else {
            countdown = nil
            return false
        }
        invalidateActions()
        note("已取消本次自動操作 (seq=\(current.sequence))", to: .event)
        return true
    }

    /// 手動觸發（MCP `bot_trigger`、模式切到自動時的立即送出）。
    func requestManualTrigger(delay: TimeInterval) {
        guard let snapshot = store.pending, !confirmPending,
              store.automaticState(snapshot.sequence) != .cancelled else { return }
        if case .executing = state { return }
        // 手動觸發可以取代尚未送出的動作，不能略過局末確認的 grace 或中斷傳送。
        if case .waiting = state, !confirmPending {
            executionGeneration &+= 1
            activeDelay?.cancel()
        }
        countdown = nil
        pendingManual = (snapshot.sequence, delay)
        wake()
    }

    // MARK: - 局間確認生命週期

    /// 一局結束（`ActionHule` / `ActionNoTile` / `ActionLiuJu` → `end_kyoku`）。
    ///
    /// 只設 flag；要不要真的送 confirmNewRound 由 `runConfirmCycle` 的閘門決定。
    /// 不 `wake()`：讓確認等到下一拍輪詢再處理，配合 `confirmGrace` 給終局訊號一個
    /// 先到並取消的窗口（避免對最後一局誤送 confirmNewRound）。
    func roundDidEnd() {
        guard case .idle = confirmPhase else { return }
        invalidateActions()
        confirmPhase = .pending(Confirmation())
    }

    /// 下一局開始（`ActionNewRound` → `start_kyoku`）——權威推進（第 3 層），確認已生效。
    func roundDidBegin() {
        resetConfirm()
    }

    /// 對局結束（`NotifyGameEndResult` / `NotifyGameTerminate` → `end_game`）。
    ///
    /// 終局不進下一局：清掉待確認，避免對終局送 confirmNewRound。
    /// 終局本身客戶端還會做什麼（協定層動作）需 live 觀察，未實作。
    func gameDidEnd() {
        resetConfirm()
    }

    private func invalidateActions() {
        executionGeneration &+= 1
        countdown = nil
        activeDelay?.cancel()
        pendingManual = nil
        debounce.reset()
        backoff = nil
        lastNonSendReason = nil
        updateStall(reason: nil)
    }

    private func resetConfirm() {
        invalidateActions()
        confirmPhase = .idle
    }

    private func tick() async {
        if let manual = pendingManual {
            pendingManual = nil
            guard store.pending?.sequence == manual.sequence else { return }
            await runManualCycle(delay: manual.delay)
            return
        }
        if confirmPending {
            await runConfirmCycle()
            return
        }
        await runCycle()
    }

    private func sleepUntilNextTick() async {
        if wakeRequested {
            wakeRequested = false
            return
        }
        let interval = timing.poll
        // `_ =` 不能省：`try? await` 的結果是 `()?`，直接當 closure 尾端運算式
        // 會讓 Task 的成功型別變成 `()?` 而對不上 `Task<Void, Never>`。
        let nap = Task { _ = try? await Task.sleep(nanoseconds: Self.nanoseconds(interval)) }
        self.nap = nap
        await nap.value
        guard self.nap == nap else { return }
        self.nap = nil
        wakeRequested = false
    }

    // MARK: - 一輪

    /// 輪詢／事件路徑的一輪：閘門 →（延遲）→ resolver → 送出。
    ///
    /// - Parameter now: 注入時間，讓「副露寬限期內／已過」可以在測試裡擺出來；預設取 `timing.clock()`，與退避同一個時鐘。
    @discardableResult
    func runCycle(now: Date? = nil) async -> AutoPlayCycle {
        beginCycle()
        let now = now ?? timing.clock()

        let ctx = context()

        // 這一份 snapshot 會一路傳到 resolver 與 executor。
        // 舊實作在這裡讀一次、延遲之後再讀一次，兩份可以不是同一批（TOCTOU）。
        let snapshot = store.pending
        if let snapshot, store.automaticState(snapshot.sequence) == .cancelled || waitingForBot(snapshot, ctx) {
            return interrupted(gate: nil)
        }

        // 固定時間短的視窗（段位場 5 秒）容不下整段寬限期；timeFixed 未知（0）時用預設
        let windowSeconds = Double(snapshot?.timeFixed ?? 0) / 1000
        let grace = windowSeconds > 0
            ? max(0, min(timing.callPassGrace, windowSeconds - timing.callPassWindowMargin)) : timing.callPassGrace

        let gate = AutoPlayGate.evaluate(.init(
            isAutoMode: ctx.mode.sendsActions,
            isSanma: ctx.isSanma,
            sanmaCapableDecision: ctx.sanmaCapableDecision,
            hasActionInFlight: state != .idle,
            snapshot: snapshot,
            recommendations: ctx.recommendations,
            now: now,
            callPassGrace: grace,
            recommendationsOplistSequence: ctx.recommendationsOplistSequence))

        switch gate {
        case .skip(let reason):
            // 刻意不記 log：這條路一秒跑一次，記下來會把 log 淹掉。
            // 要看被哪一關擋住時，改用 /bot/deep（回傳同一組輸入）重新判一次。
            return finish(gate: gate, outcome: .skipped(reason))

        // 退避擋 .forceHora／.sendPass／.proceed（含和牌），不擋上面已先處理的 .skip；順序是語意。
        case _ where isBackingOff(snapshot):
            return finish(gate: gate, outcome: .notSent(reason: "backoff"))

        case .forceHora:
            guard let snapshot else {
                return finish(gate: gate, outcome: .notSent(reason: "no_oplist"))
            }
            note("🎯 oplist 有和牌但模型無推薦 → 交給 resolver (ops=\(snapshot.rawTypes))", to: .event)
            return await perform(requested: .hora,
                                 requestedTile: snapshot.contextTile ?? "",
                                 snapshot: snapshot,
                                 delay: wait(for: snapshot, requested: 0, now: now),
                                 gate: gate)

        case .sendPass:
            guard let snapshot, snapshot.canDecline else {
                return finish(gate: gate, outcome: .notSent(reason: "no_call_operation"))
            }
            note("⏰ 選項逾時仍無推薦 → 取消 (ops=\(snapshot.rawTypes))", to: .event)
            return await sendPass(snapshot: snapshot, channel: snapshot.passChannel,
                                  delay: wait(for: snapshot, requested: 0, now: now), gate: gate)

        case .proceed:
            guard let snapshot, let top = ctx.recommendations.first else {
                return finish(gate: gate, outcome: .notSent(reason: "no_recommendation"))
            }
            // 推薦必須是針對「這一批 oplist」算出來的。推論是 async 的：新的決策機會
            // （新 snapshot）可能在舊推薦還沒被新推論取代前就到達，此時用舊推薦回應新
            // 機會會送出不可逆的錯誤動作。nil 與和牌例外的理由見 `AutoPlayGate.isStale`；
            // 和牌機會放行後照樣走 resolver，會留下「決策覆蓋」的 log。
            if AutoPlayGate.isStale(recommendationsOplistSequence: ctx.recommendationsOplistSequence,
                                    for: snapshot) {
                return finish(gate: gate, outcome: .notSent(reason: "recommendations_stale"))
            }
            let total = (Double(snapshot.timeFixed) + Double(snapshot.timeAdd)) / 1000
            let elapsed = max(0, now.timeIntervalSince(snapshot.capturedAt))
            // 0 在模型裡表示未知。已過期的已知視窗不能再按未知時限抽樣。
            let sampled = total > 0 && elapsed >= total ? 0 : actionDelay(for: top.actionType,
                                    tile: top.displayTile,
                                    // 摸切＝要打的正是這一巡摸到的那張
                                    tsumogiri: ctx.tsumoTile != nil
                                        && ctx.tsumoTile == top.displayTile,
                                    scale: ctx.actionDelayScale,
                                    deadline: max(0, total - elapsed))
            let delay = wait(for: snapshot, requested: sampled, now: now)
            guard debounce.allows(key: "\(snapshot.sequence)-\(top.actionType.rawValue)-\(top.displayTile)",
                                  isPass: top.actionType == .none,
                                  window: delay + timing.debounceSlack,
                                  now: now)
            else {
                return finish(gate: gate, outcome: .notSent(reason: "debounced"))
            }
            // 延遲取一位小數：這行會上狀態列，而 `Double` 直接內插會印成
            // 「2.3470340873639475秒」——實測畫面上那串數字把訊息其餘部分擠掉了。
            note("觸發: \(top.actionType.rawValue) - \(top.displayTile) "
                 + "(延遲: \(String(format: "%.1f", delay))秒)", to: .log)
            return await perform(requested: top.actionType,
                                 requestedTile: top.displayTile,
                                 snapshot: snapshot,
                                 delay: delay,
                                 gate: gate)
        }
    }

    /// 手動觸發的一輪：**不經閘門**（閘門掛在輪詢／事件路徑上），
    /// 但三麻 fail-closed、無推薦、無 oplist 三道自己擋。
    @discardableResult
    func runManualCycle(delay: TimeInterval = 0, now: Date? = nil) async -> AutoPlayCycle {
        beginCycle()

        let ctx = context()

        // 這一輪只讀一次 pending，三道檢查與送出用同一份。
        let pending = store.pending
        guard state == .idle, !confirmPending else {
            return finish(gate: nil, outcome: .skipped(.actionInFlight))
        }
        if let pending, store.automaticState(pending.sequence) == .cancelled || waitingForBot(pending, ctx) {
            return interrupted(gate: nil)
        }
        let delay = pending.map { wait(for: $0, requested: delay, now: now ?? timing.clock(), manual: true) } ?? 0

        // 三麻 fail-closed（同 `AutoPlayGate` 規則）。手動觸發不經閘門，
        // 要自己擋一次；三麻引擎的決策放行，伺服器授權的和牌也放行（resolver 會排在推薦之上）。
        guard AutoPlayGate.sanmaAllows(isSanma: ctx.isSanma, sanmaCapableDecision: ctx.sanmaCapableDecision)
                || pending?.horaOperation != nil else {
            note("⏭️ 自動送出已停用，這一手需要本機或雲端的三麻引擎提供建議", to: .log)
            return finish(gate: nil, outcome: .notSent(reason: "sanma_unsupported"))
        }

        guard let top = ctx.recommendations.first else {
            // 伺服器授權的和牌不需要推薦（與輪詢路徑的 forceHora 同理），交給 resolver
            guard let snapshot = pending, snapshot.horaOperation != nil else {
                note("無法觸發: 無推薦", to: .log)
                return finish(gate: nil, outcome: .notSent(reason: "no_recommendation"))
            }
            note("🎯 oplist 有和牌但模型無推薦 → 交給 resolver (ops=\(snapshot.rawTypes))", to: .event)
            return await perform(requested: .hora,
                                 requestedTile: snapshot.contextTile ?? "",
                                 snapshot: snapshot,
                                 delay: delay,
                                 gate: nil)
        }

        // 沒有 oplist 就別排這次觸發：伺服器還沒授權，等下一批到達時輪詢會自己接手。
        guard let snapshot = pending else {
            note("略過觸發: 尚無 oplist（\(top.actionType.rawValue) \(top.displayTile)）", to: .log)
            return finish(gate: nil, outcome: .notSent(reason: "no_oplist"))
        }

        // 已知 stale 也要擋：就算是手動／MCP `bot_trigger` 也不該把舊推薦套到新機會——
        // 那動作不可逆，而 bot_trigger 可能由自動化呼叫。規則與輪詢路徑同一式。
        if AutoPlayGate.isStale(recommendationsOplistSequence: ctx.recommendationsOplistSequence,
                                for: snapshot) {
            note("略過觸發: 推薦是為更早的機會算的（stale）", to: .log)
            return finish(gate: nil, outcome: .notSent(reason: "recommendations_stale"))
        }

        note("觸發: \(top.actionType.rawValue) - \(top.displayTile) (延遲: \(delay)秒)", to: .log)
        return await perform(requested: top.actionType,
                             requestedTile: top.displayTile,
                             snapshot: snapshot,
                             delay: delay,
                             gate: nil)
    }

    /// 局間確認的一輪：閘門（mode + 三麻）→（`confirmGrace`）→ 送 confirmNewRound。
    ///
    /// 只在 `confirmPending` 為 true 時做事。閘門用 `AutoPlayGate.allowsConfirm`
    /// （與打牌同一組 Reason，收斂在 gate 一處）；送出與三層成功判準在
    /// `AutoConfirmDispatcher`。
    ///
    /// 三層成功判準的第 3 層（權威 `ActionNewRound`）在這裡才收尾：dispatcher 回
    /// `.confirmed`（第 2 層 RESPONSE 無 error）**不**清 pending，而是記 `confirmAckedAt`
    /// 進入「等下一局」狀態；`roundDidBegin` 到才真的清。若 `confirmAckWatchdog` 內
    /// `ActionNewRound` 仍沒到，重送 confirmNewRound（RESPONSE 可能假成功、或漏了 frame）——
    /// 沒有這道 watchdog 會整局卡在結算畫面。
    @discardableResult
    func runConfirmCycle() async -> AutoConfirmCycleResult {
        guard case .pending(var request) = confirmPhase else { return .noPending }
        guard state == .idle else { return .skipped(.actionInFlight) }
        beginCycle()

        if let reason = confirmBlocked() {
            request.since = nil
            confirmPhase = .pending(request)
            updateStall(reason: nil)
            return .skipped(reason)
        }
        let now = timing.clock()
        let since = request.since ?? now
        request.since = since
        confirmPhase = .pending(request)
        let elapsed = max(0, now.timeIntervalSince(since))
        if request.batches > 0 && elapsed >= timing.confirmAckWatchdog {
            reportConfirmStall(elapsed: elapsed)
        }
        if let ackedAt = request.ackedAt, now.timeIntervalSince(ackedAt) < timing.confirmAckWatchdog {
            return .awaitingRound
        }

        // 初送 + 固定次數重送。ACK 只啟動等待，不補回額度。跳過的輪詢不計。
        if request.batches > timing.confirmMaxWatchdogResends {
            note("⚠️ confirmNewRound 已達重送上限，停止等待下一局", to: .event)
            confirmPhase = .abandoned
            reportConfirmStall(elapsed: elapsed)
            return .abandoned
        }
        let generation = executionGeneration
        let policy = timing.confirmPolicy
        let outcome = await occupy(delay: timing.confirmGrace) {
            await AutoConfirmDispatcher.send(
                policy: policy,
                isSuperseded: {
                    Task.isCancelled || self.executionGeneration != generation
                        || !self.confirmPending || self.confirmBlocked() != nil
                },
                wait: { await self.sleep($0, sequence: nil) },
                log: { self.note($0, to: .event) },
                send: self.confirmSend(awaitResponseMs: policy.awaitResponseMs))
        }
        guard executionGeneration == generation, confirmPending, !Task.isCancelled else {
            return .dispatched(.superseded)
        }
        // 暫停或切模式保留待確認，只有局面推進才撤銷它。
        guard outcome != .superseded else { return .dispatched(outcome) }
        if outcome == .offline {
            // 保留原局、原 ACK 與剩餘額度。新局或終局會照常撤銷，不在每次重連盲目重啟。
            if request.batches == 0 && elapsed >= timing.confirmAckWatchdog {
                reportConfirmStall(elapsed: elapsed)
            }
            return .dispatched(.offline)
        }
        request.batches += 1
        if case .confirmed = outcome {
            request.ackedAt = timing.clock()
        } else {
            request.ackedAt = nil
        }
        confirmPhase = .pending(request)
        return .dispatched(outcome)
    }

    private func confirmBlocked() -> AutoPlayGate.Reason? {
        let ctx = context()
        return AutoPlayGate.allowsConfirm(isAutoMode: ctx.mode.sendsActions, isSanma: ctx.isSanma,
                                          sanmaEngineAvailable: ctx.sanmaEngineAvailable)
    }

    // 局間本來就可以沒有 oplist。此時 sequence 以 0 表示，不依賴下一局的操作表。
    private func reportConfirmStall(elapsed: TimeInterval) {
        stallTicks += 1
        let stall = AutoPlayStall(reason: "confirmStalled", consecutiveTicks: stallTicks,
                                  sinceSequence: store.pending?.sequence ?? 0, elapsedSeconds: Int(elapsed))
        reportedStall = stall
        onStallChanged(stall)
    }

    private func confirmSend(awaitResponseMs: Int) -> () async -> LiqiToolSendOutcome {
        if let injected = timing.confirmSend { return injected }
        return {
            await self.sender.sendAwaitingResponse(
                LiqiRequestBuilder.confirmNewRound(), awaitResponseMs: awaitResponseMs)
        }
    }

    // MARK: - 佔住執行位

    /// 佔住執行位，離開時**一定**歸還。
    ///
    /// 舊實作是一個裸 `UUID?` 加一個 `clearExecutionIfCurrent(_:)`，要求 8 條 return
    /// 路徑各自記得歸零；漏一條就是「1 秒輪詢永久停用」。`defer` 讓它變成語言保證。
    private func occupy<T>(delay: TimeInterval, sequence: UInt64? = nil,
                           preview: AutoPlayDecision? = nil, _ body: () async -> T) async -> T {
        let id = UUID()
        state = .waiting(id: id, delay: delay)
        defer {
            if state == .executing(id: id) { state = .idle }
        }
        if let sequence, delay > 0, case .send(let action, let tile) = preview,
           store.automaticState(sequence) == .available {
            countdown = AutoPlayCountdown(id: id, sequence: sequence, action: action,
                tile: tile, duration: delay, start: .now)
            note("自動操作等待 seq=\(sequence) action=\(action.rawValue) ms=\(Int(delay * 1000))", to: .event)
        }
        if countdown?.id == id, let current = countdown {
            await sleep(current.remaining(at: .now), sequence: sequence)
        } else {
            await sleep(delay, sequence: sequence)
        }
        if countdown?.id == id { countdown = nil }
        if state == .waiting(id: id, delay: delay) { state = .executing(id: id) }
        return await body()
    }

    // MARK: - 決策 ＋ 送出

    private func perform(requested: Recommendation.ActionType,
                         requestedTile: String,
                         snapshot: LiqiOperationSnapshot,
                         delay: TimeInterval,
                         gate: AutoPlayGate.Decision?) async -> AutoPlayCycle {
        let generation = executionGeneration
        let ctx = context()
        let preview = AutoPlayDecisionResolver.resolve(snapshot: snapshot, recommendations: ctx.recommendations,
            mode: ctx.mode, seat: ctx.seat, isSanma: ctx.isSanma,
            sanmaCapableDecision: ctx.sanmaCapableDecision,
            recommendationsOplistSequence: ctx.recommendationsOplistSequence)
        return await occupy(delay: delay, sequence: snapshot.sequence, preview: preview) {
            await self.deliver(generation: generation, preview: delay > 0 ? preview : nil,
                               requested: requested,
                               requestedTile: requestedTile,
                               snapshot: snapshot,
                               gate: gate)
        }
    }

    /// 送出（含重試）。舊實作是 `executeAutoPlayActionWithRetry` ⇄ `checkAndRetryIfNeeded`
    /// 兩個 async 函式互相遞迴（深度 15）；這裡是一個 while 迴圈。
    private func deliver(generation: UInt64, preview: AutoPlayDecision?, requested initialAction: Recommendation.ActionType,
                         requestedTile initialTile: String,
                         snapshot: LiqiOperationSnapshot,
                         gate: AutoPlayGate.Decision?) async -> AutoPlayCycle {

        var requested = initialAction
        var requestedTile = initialTile
        var attempt = 0

        while attempt < timing.maxAttempts {
            // 延遲與重試間隔的 sleep 被取消時會立刻返回，不能接著把動作送出去
            if Task.isCancelled || executionGeneration != generation {
                return interrupted(gate: gate)
            }
            attempt += 1

            // ① 這批 oplist 還是閘門看到的那一批嗎？
            //
            // 決策的權威來源綁在 `snapshot` 上，所以「已經換批」只能是放棄，
            // 不能拿舊觸發去操作新機會（舊實作會重新讀一批再送，等於替下一個決策做主）。
            guard AutoPlayDecisionResolver.isStillValid(
                decidedOn: snapshot, current: store.pending)
            else {
                note("⏭️ oplist 已更新，捨棄過期決策 (seq=\(snapshot.sequence))", to: .event)
                return finish(gate: gate, outcome: .notSent(reason: "stale_oplist"))
            }

            // 每次重試都重新取上下文：延遲／重試期間模型可能已經重算推薦。
            let ctx = context()
            if AutoPlayGate.isStale(recommendationsOplistSequence: ctx.recommendationsOplistSequence,
                                    for: snapshot) {
                return finish(gate: gate, outcome: .notSent(reason: "recommendations_stale"))
            }

            // ② 送出前的唯一決策點：終局保護（伺服器提供和牌就一定和，凌駕 AI）、
            //    模式閘門、以及確認該動作真的在這批 oplist 裡。
            let decision = AutoPlayDecisionResolver.resolve(
                snapshot: snapshot,
                recommendations: ctx.recommendations,
                mode: ctx.mode,
                seat: ctx.seat,
                isSanma: ctx.isSanma,
                sanmaCapableDecision: ctx.sanmaCapableDecision,
                recommendationsOplistSequence: ctx.recommendationsOplistSequence)

            let action: Recommendation.ActionType
            let tile: String
            switch decision {
            case .send(let resolvedAction, let resolvedTile):
                if attempt == 1, let preview, preview != decision {
                    // A recomputation changed what the player was shown. Give the
                    // replacement its own visible wait rather than silently sending it.
                    debounce.reset()
                    wake()
                    return finish(gate: gate, outcome: .notSent(reason: "decision_changed"))
                }
                action = resolvedAction
                tile = resolvedAction == .none ? "" : (resolvedTile.isEmpty ? requestedTile : resolvedTile)
            case .surfaceOnly(let resolvedAction, _):
                note("模式非自動，僅顯示不送出: \(resolvedAction.rawValue)", to: .log)
                return finish(gate: gate, outcome: .surfaced(resolvedAction))
            case .none(let reason):
                note("⏭️ 不送出: \(reason)", to: .log)
                return finish(gate: gate, outcome: .notSent(reason: reason))
            }

            if action != requested {
                overrode = (requested: requested, resolved: action)
                note("⚠️ 決策覆蓋: AI 建議 \(requested.rawValue) → 實際送出 \(action.rawValue)",
                     to: .event)
            }

            note("第 \(attempt) 次嘗試: ops=\(snapshot.rawTypes) → \(action.rawValue)", to: .event)

            // ③ 實際送出：動作 switch（9 種動作 + unknown）與「成功才 markHandled」都在 executor
            let result = await AutoPlayActionExecutor.execute(
                action: action,
                tile: tile,
                snapshot: snapshot,
                recommendations: ctx.recommendations,
                tsumoTile: ctx.tsumoTile,
                sender: sender,
                store: store,
                awaitResponseMs: timing.actionAwaitResponseMs,
                echoTimeoutMs: timing.actionEchoTimeoutMs,
                echo: echo,
                log: { self.note($0, to: .log) },
                event: { self.note($0, to: .event) })

            // 送出結果只進軌跡：正式路徑已經由 `LiqiActionSender.logHandler` 記過一次，
            // 這裡再送一次 log 通道就會在 /logs 出現兩行。
            guard executionGeneration == generation, !Task.isCancelled else { return interrupted(gate: gate) }
            // 此次無法組成請求（例如副露組合不唯一）。保留操作表等新推薦。
            guard let result else {
                note("❌ 未送出（組不出 request）: \(action.rawValue)", to: .traceOnly)
                return finish(gate: gate, outcome: .notSent(reason: "invalid_request"))
            }
            note(result.logLine, to: .traceOnly)
            if result.success {
                backoff = nil
                if action == .hora { note("✅ 已宣告和牌", to: .event) }
                return finish(gate: gate,
                              outcome: .sent(action: action, tile: tile, attempts: attempt))
            }

            // 失敗：下一輪用 resolver 裁決後的動作（舊實作的遞迴也是這樣傳）
            requested = action
            requestedTile = tile

            let offline = result.isOffline
            // 沒有連線就停手等重連；和牌例外（漏和不可逆，短暫斷線仍值得在本輪重送）
            if offline, action != .hora {
                note("❌ 與雀魂的連線已中斷，停止重送 \(action.rawValue)，等重連", to: .event)
                deferRetry(snapshot.sequence, offline: true)
                return finish(gate: gate, outcome: .sendFailed(action: action, attempts: attempt))
            }

            let limit = retryLimit(for: action)
            guard attempt < limit else {
                switch action {
                case .hora:
                    // 和牌不可逆：放棄一定要留下原因，而且 oplist 保留給下一輪
                    note("❌ 和牌送出失敗 \(attempt) 次, 放棄 (\(result.logLine))",
                         to: .event)
                    horaFailedSequence = snapshot.sequence
                case .none:
                    note("❌ Pass 送出失敗 \(attempt) 次, 放棄 (\(result.logLine))",
                         to: .event)
                default:
                    note("❌ 已達最大重試次數 (\(attempt)), ops=\(snapshot.rawTypes)", to: .log)
                }
                if action != .hora || offline { deferRetry(snapshot.sequence, offline: offline) }
                return finish(gate: gate,
                              outcome: .sendFailed(action: action, attempts: attempt))
            }

            note("⚠️ \(action.rawValue) 送出失敗, 重試 \(attempt + 1)/\(limit)", to: .event)
            await sleep(retryDelay(for: action), sequence: snapshot.sequence)
        }

        return finish(gate: gate,
                      outcome: .sendFailed(action: requested, attempts: attempt))
    }

    /// 「模型判斷不做副露 → 主動送過」。
    ///
    /// 送出與收工策略在 `AutoPassDispatcher`：**只有送出成功之後**才消化 oplist。
    private func sendPass(snapshot: LiqiOperationSnapshot,
                          channel: LiqiActionChannel,
                          delay: TimeInterval,
                          gate: AutoPlayGate.Decision?) async -> AutoPlayCycle {
        let generation = executionGeneration
        return await occupy(delay: delay, sequence: snapshot.sequence, preview: .send(action: .none, tile: "")) {
            var lastSendOffline = false
            let outcome = await AutoPassDispatcher.send(
                sequence: snapshot.sequence,
                store: self.store,
                policy: .init(maxAttempts: self.retryLimit(for: .none), delay: self.timing.passRetry),
                // 迴圈被停掉（App 收掉）就別再送
                isCurrent: {
                    let ctx = self.context()
                    return !Task.isCancelled && self.executionGeneration == generation
                        && ctx.mode.sendsActions && ctx.seat == snapshot.seat
                        && AutoPlayGate.sanmaAllows(isSanma: ctx.isSanma, sanmaCapableDecision: ctx.sanmaCapableDecision)
                        && (ctx.recommendations.isEmpty
                            || AutoPlayGate.isStale(recommendationsOplistSequence: ctx.recommendationsOplistSequence,
                                                    for: snapshot))
                },
                wait: { await self.sleep($0, sequence: snapshot.sequence) },
                log: { self.note($0, to: .event) },
                send: {
                    let result = await AutoPlayActionExecutor.sendAndVerify(
                        action: .none, spec: LiqiRequestBuilder.cancel(channel: channel), expected: nil,
                        sender: self.sender, awaitResponseMs: self.timing.actionAwaitResponseMs,
                        echoTimeoutMs: 0, event: { self.note($0, to: .event) })
                    lastSendOffline = result.isOffline
                    return result
                })

            guard self.executionGeneration == generation else { return self.interrupted(gate: gate) }
            switch outcome {
            case .handled(let attempts):
                return self.finish(gate: gate, outcome: .passed(attempts: attempts, handled: true))
            case .failed(let attempts):
                self.deferRetry(snapshot.sequence, offline: lastSendOffline)
                return self.finish(gate: gate, outcome: .passed(attempts: attempts, handled: false))
            case .superseded:
                return self.finish(gate: gate, outcome: .passSuperseded)
            }
        }
    }

    // MARK: - 參數

    private func wait(for snapshot: LiqiOperationSnapshot, requested: TimeInterval, now: Date,
                      manual: Bool = false) -> TimeInterval {
        guard let policy = timing.waitPolicy else { return requested.isFinite ? max(0, requested) : 0 }
        let delay = policy.duration(for: snapshot, now: now, requested: requested, manual: manual)
        if delay == 0 && !manual {
            note("時限保護，略過等待 seq=\(snapshot.sequence)", to: .event)
        }
        return delay
    }

    private func actionDelay(for action: Recommendation.ActionType?,
                             tile: String? = nil,
                             tsumogiri: Bool = false,
                             scale: Double,
                             deadline: TimeInterval = 0) -> TimeInterval {
        // 固定時序是指紋：正式路徑一律由 `ActionDelayModel` 抽樣，
        // `scale` 只縮放分布不取代它。使用者的基準秒數係數走 `Context.actionDelayScale`。
        //
        // `tile` 與 `tsumogiri` 是校準模型的兩個主要維度：真人對字牌／么九／中張的
        // 思考長度不同，而摸切又明顯比手切快（不必從手上挑牌）。
        timing.actionDelay?(action, scale, deadline)
            ?? ActionDelayModel.delay(for: action, tile: tile,
                                      tsumogiri: tsumogiri, scale: scale, deadline: deadline)
    }

    /// 換批代表局面變了（含重連後的 resync），舊批的退避不再適用
    private func isBackingOff(_ snapshot: LiqiOperationSnapshot?) -> Bool {
        guard let backoff, backoff.sequence == snapshot?.sequence else { return false }
        return timing.clock() < backoff.until
    }

    /// 這批 oplist 送不出去：下一輪退避，同一批連續失敗就加倍
    private func deferRetry(_ sequence: UInt64, offline: Bool) {
        let previous = backoff?.sequence == sequence ? backoff?.delay ?? 0 : 0
        let delay = min(previous > 0 ? previous * 2 : timing.failureBackoff, timing.failureBackoffCap)
        backoff = (sequence, delay, timing.clock().addingTimeInterval(delay), offline)
        if delay > 0 { note("⏳ \(String(format: "%.0f", delay)) 秒後再試 (seq=\(sequence))", to: .log) }
    }

    private func retryLimit(for action: Recommendation.ActionType) -> Int {
        // 「過」不必跟和牌一樣拚：伺服器逾時會代打，而和牌漏掉就沒了。
        action == .none ? min(timing.passAttempts, timing.maxAttempts) : timing.maxAttempts
    }

    private func retryDelay(for action: Recommendation.ActionType) -> TimeInterval {
        switch action {
        case .hora: return timing.horaRetry
        case .none: return timing.passRetry
        default: return timing.retry
        }
    }

    // MARK: - 軌跡

    private enum Sink {
        case log
        case event
        /// 只留在本輪軌跡（正式路徑已經由別人記過）
        case traceOnly
    }

    private func note(_ message: String, to sink: Sink) {
        trace.append(message)
        switch sink {
        case .log: log(message)
        case .event: event(message)
        case .traceOnly: break
        }
    }

    private func beginCycle() {
        trace.removeAll()
        overrode = nil
    }

    /// 上一次「沒送出」記過的原因——用來只在**原因變化時**記一次 log。
    /// skip 路徑也要記 log，否則「沒自動打」無從查——連 skip 原因都看不到，只能猜。
    /// 這裡在 finish() 這個唯一收尾點，把沒送出的原因去重後記進 events.log：
    /// 一秒一次的重複原因只會出現一行，卡住時能直接 grep 出「為什麼沒送」。
    private var lastNonSendReason: String?

    private func interrupted(gate: AutoPlayGate.Decision?) -> AutoPlayCycle {
        // 已換局，不能再改新局的停滯或重試狀態。
        AutoPlayCycle(gate: gate, outcome: .notSent(reason: "cancelled"), log: trace, overrode: nil)
    }

    private func finish(gate: AutoPlayGate.Decision?,
                        outcome: AutoPlayCycleOutcome) -> AutoPlayCycle {
        let reason: String?
        switch outcome {
        case .skipped(let r):        reason = "skip:\(r)"
        case .notSent(let r):        reason = "notSent:\(r)"
        case .surfaced(let a):       reason = "surfaced:\(a.rawValue)"
        case .sendFailed(_, let n):  reason = "sendFailed:\(n)"
        case .passSuperseded:        reason = "passSuperseded"
        case .passed(let n, false):  reason = "passFailed:\(n)"
        case .sent, .passed:         reason = nil   // 真的送出去了，重置
        }
        if let reason {
            if reason != lastNonSendReason {
                note("🔍 未自動送出：\(reason)（ops=\(store.pending?.rawTypes.description ?? "-")）", to: .event)
                lastNonSendReason = reason
            }
        } else {
            lastNonSendReason = nil
        }
        // 等推論的寬限期不算停滯；非自動類模式本來就不會送，不累計
        let keepConfirmAlert = reportedStall?.reason == "confirmStalled" && store.pending == nil
            && context().mode.sendsActions
        // 等模型的寬限期不計時，但若是另一批操作，舊警報必須立刻撤掉。
        if let sequence = store.pending?.sequence, stallSequence != sequence {
            stallTicks = 0
            stallSequence = sequence
            if reportedStall != nil {
                reportedStall = nil
                onStallChanged(nil)
            }
        }
        if outcome != .skipped(.awaitingInference), !keepConfirmAlert {
            updateStall(reason: context().mode.sendsActions ? reason : nil)
        }
        return AutoPlayCycle(gate: gate, outcome: outcome, log: trace, overrode: overrode)
    }

    /// 幾拍沒動作才算停滯。
    ///
    /// 輪詢是一秒一拍；等推論的寬限期（`awaitingInference`）不計入，
    /// 所以第 4 拍才出聲對伺服器的思考時間來說不會太晚。
    private static let stallTickThreshold = 4

    /// 和牌重試用盡的那一批 oplist 序號：該批的停滯警示立刻顯示、不等門檻。
    private var horaFailedSequence: UInt64?

    /// 更新停滯狀態。
    ///
    /// 判準是「**伺服器已經給了決策機會**（`store.pending != nil`）卻連續沒送出」。
    /// 沒有 pending 就不是停滯——那多半只是還沒輪到自己，一直亮警告只會變成雜訊。
    private func updateStall(reason: String?) {
        guard let reason, let pending = store.pending else {
            // 送出成功，或這一拍根本沒有決策機會 → 停滯結束
            stallTicks = 0
            stallSequence = nil
            horaFailedSequence = nil
            if reportedStall != nil {
                reportedStall = nil
                onStallChanged(nil)
            }
            return
        }

        stallTicks += 1
        // 和牌送不出去不可逆、連線中斷重送無望：都不等門檻
        let horaFailed = horaFailedSequence == pending.sequence
        let offline = backoff?.offline == true && backoff?.sequence == pending.sequence
        guard horaFailed || offline || stallTicks >= Self.stallTickThreshold else { return }

        let stall = AutoPlayStall(
            reason: horaFailed ? L10n.text("和牌送不出去，請手動操作")
                : offline ? "no_open_majsoul_connection" : reason,
            consecutiveTicks: stallTicks,
            sinceSequence: pending.sequence,
            elapsedSeconds: Int(timing.clock().timeIntervalSince(pending.capturedAt)))
        // 只在真的變化時往外送（`consecutiveTicks` 每拍都變，所以這其實是每拍一次；
        // 這是刻意的——UI 要能顯示「卡了幾秒」，而不是只有第一次。）
        guard stall != reportedStall else { return }
        reportedStall = stall
        onStallChanged(stall)
    }

    // MARK: - 睡眠

    /// 同批推薦刷新只排下一拍，保留這次延遲。換批、失效或父工作取消才提早結束。
    /// 回來後由各送出路徑重新驗證世代、批次與權限。
    private func sleep(_ seconds: TimeInterval, sequence: UInt64?) async {
        guard seconds > 0, !Task.isCancelled else { return }
        let delay = Task { _ = try? await Task.sleep(nanoseconds: Self.nanoseconds(seconds)) }
        activeDelay = delay
        if let sequence { store.registerDelay(delay, for: sequence) }
        await withTaskCancellationHandler {
            await delay.value
        } onCancel: {
            delay.cancel()
        }
        if sequence != nil { store.removeDelay(delay) }
        guard activeDelay == delay else { return }
        activeDelay = nil
        if !Task.isCancelled, let sequence, let current = store.pending, current.sequence != sequence {
            wakeRequested = true
        }
    }

    private static func nanoseconds(_ seconds: TimeInterval) -> UInt64 {
        UInt64(max(0, seconds) * 1_000_000_000)
    }

    // MARK: - 去抖

    /// 同一個推薦短時間內只觸發一次。
    ///
    /// 現在仍擋得住的情境：`wake()` 在同一批推薦內提早叫醒，上一輪剛送完又進來。
    /// 送出失敗後的重入由跨輪退避處理，不靠這裡。
    ///
    /// 「過」不去抖：每一次新的副露機會都必須回應，而它們的 key 會一樣。
    private struct Debounce {
        private var key: String?
        private var time: Date?

        mutating func allows(key candidate: String,
                             isPass: Bool,
                             window: TimeInterval,
                             now: Date) -> Bool {
            if !isPass,
               let key, let time,
               key == candidate,
               now.timeIntervalSince(time) < window {
                return false
            }
            key = candidate
            time = now
            return true
        }

        mutating func reset() {
            key = nil
            time = nil
        }
    }
}
