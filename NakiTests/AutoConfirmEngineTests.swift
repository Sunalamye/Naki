//
//  AutoConfirmEngineTests.swift
//  NakiTests
//
//  p2-5：`AutoPlayEngine` 局間確認的整合驗收。
//
//  驗收條件 #2（模式閘門）：`.off`/`.recommend` 不送、`.auto` 才送、三麻不送。
//  驗收條件 #3（送出失敗保留 pending 並重試，成功才收工）：這裡驗引擎層的 pending
//  生命週期（confirmPending 何時保留、何時清）；dispatcher 的重試細節在
//  `AutoConfirmDispatcherTests`。
//
//  confirmNewRound 的實際送出通道用 `Timing.confirmSend` 注入，避免碰
//  `LiqiResponseStore` 單例——與 `AutoPlayEngine` 把時間常數做成參數同一個理由。
//

import XCTest

@testable import Naki

/// 可控時鐘：測試推進 `now` 來驅動 watchdog（取代注入 runConfirmCycle 的時間參數）。
private final class ClockBox {
    var now: Date
    init(_ start: Date) { now = start }
}

@MainActor
final class AutoConfirmEngineTests: XCTestCase {

    // MARK: - 共用

    private func confirmed() -> LiqiToolSendOutcome {
        LiqiToolSendOutcome(
            sent: LiqiSendResult(method: ".lq.FastTest.confirmNewRound",
                                 msgId: 60001, byteCount: 20, success: true, detail: "socket=0"),
            response: LiqiResponseRecord(msgId: 60001, method: ".lq.FastTest.confirmNewRound",
                                         fields: [:], receivedAt: Date()))
    }

    private func sendFailure(_ reason: String = "send_failed") -> LiqiToolSendOutcome {
        LiqiToolSendOutcome(
            sent: LiqiSendResult(method: ".lq.FastTest.confirmNewRound",
                                 msgId: 60001, byteCount: 20, success: false,
                                 detail: reason),
            response: nil)
    }

    private func makeEngine(mode: AutoPlayMode,
                            isSanma: Bool = false,
                            confirmAckWatchdog: TimeInterval = 6.0,
                            maxWatchdogResends: Int = 3,
                            clock: (() -> Date)? = nil,
                            store: LiqiOperationStore = LiqiOperationStore(),
                            onStall: @escaping (AutoPlayStall?) -> Void = { _ in },
                            confirmSend: @escaping () async -> LiqiToolSendOutcome)
        -> AutoPlayEngine {
        var timing = AutoPlayEngine.Timing()
        timing.poll = 1.0
        timing.confirmGrace = 0
        timing.confirmAckWatchdog = confirmAckWatchdog
        timing.confirmMaxWatchdogResends = maxWatchdogResends
        if let clock { timing.clock = clock }
        timing.confirmPolicy = .init(maxAttempts: 3, delay: 0, awaitResponseMs: 0)
        timing.confirmSend = confirmSend
        return AutoPlayEngine(
            store: store,
            sender: LiqiActionSender(),
            timing: timing,
            context: {
                AutoPlayEngine.Context(mode: mode,
                                       recommendations: [],
                                       seat: 0,
                                       isSanma: isSanma,
                                       tsumoTile: nil)
            },
            onStallChanged: onStall)
    }

    // MARK: - 模式閘門（驗收條件 #2）

    /// `.auto`：局間結算後真的送 confirmNewRound
    func testAutoModeSendsConfirm() async {
        var calls = 0
        let engine = makeEngine(mode: .auto,
                                confirmSend: { calls += 1; return self.confirmed() })

        engine.roundDidEnd()
        XCTAssertTrue(engine.confirmPending)

        let result = await engine.runConfirmCycle()

        XCTAssertEqual(result, .dispatched(.confirmed(attempts: 1)))
        XCTAssertEqual(calls, 1)
        // p5 #3：第 2 層（RESPONSE 無 error）達成後不立即清 pending——要等權威
        // ActionNewRound（第 3 層）。pending 保留、進入「已受理等下一局」狀態。
        XCTAssertTrue(engine.confirmPending, "受理後仍要等 ActionNewRound，pending 不能立刻清")
        XCTAssertNotNil(engine.confirmAckedAt, "已受理，記下時間交給 watchdog")

        // ActionNewRound 到達 → 這時才真的清
        engine.roundDidBegin()
        XCTAssertFalse(engine.confirmPending)
        XCTAssertNil(engine.confirmAckedAt)
    }

    /// p5 #3：受理後在 watchdog 內安靜等 ActionNewRound（不重送）；逾時才重送。
    func testConfirmWaitsForActionNewRoundThenResendsOnWatchdogTimeout() async {
        var calls = 0
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let clockBox = ClockBox(t0)
        // watchdog 設 2 秒好測：受理後 2 秒沒進下一局就重送
        let engine = makeEngine(mode: .auto,
                                confirmAckWatchdog: 2.0,
                                clock: { clockBox.now },
                                confirmSend: { calls += 1; return self.confirmed() })
        engine.roundDidEnd()

        // 第一次：送出並受理（ack 記在 clock 當下 = t0）
        _ = await engine.runConfirmCycle()
        XCTAssertEqual(calls, 1)
        XCTAssertTrue(engine.confirmPending)

        // watchdog 內（+1s）：安靜等，不重送
        clockBox.now = t0.addingTimeInterval(1.0)
        let waiting = await engine.runConfirmCycle()
        XCTAssertEqual(waiting, .awaitingRound)
        XCTAssertEqual(calls, 1, "watchdog 內不該重送")

        // 逾時（+2.5s）：ActionNewRound 遲遲不到 → 重送
        clockBox.now = t0.addingTimeInterval(2.5)
        _ = await engine.runConfirmCycle()
        XCTAssertEqual(calls, 2, "逾時未進下一局要重送，否則整局卡在結算畫面")
    }

    /// BT-07：等確認期間超過上限仍沒進下一局，而伺服器已經發了新的 oplist（漏收 ActionNewRound 的跡象）
    /// → 停滯要上得了畫面；上限之前不報。
    func testConfirmPendingWithoutProgressReportsStall() async {
        let t0 = Date(timeIntervalSince1970: 3_000_000)
        let clockBox = ClockBox(t0)
        let store = LiqiOperationStore()
        var reported: [AutoPlayStall?] = []
        let engine = makeEngine(mode: .auto, confirmAckWatchdog: 2.0,
                                clock: { clockBox.now }, store: store,
                                onStall: { reported.append($0) },
                                confirmSend: { self.sendFailure() })
        engine.roundDidEnd()
        store.record(seat: 0, operations: [LiqiOperation(type: .discard)],
                     timeFixed: 300_000, contextTile: "5p", source: "test")

        for second in 0..<2 {
            clockBox.now = t0.addingTimeInterval(Double(second))
            _ = await engine.runConfirmCycle()
        }
        XCTAssertTrue(reported.compactMap { $0 }.isEmpty, "上限之前不報停滯")

        for second in 2..<10 {
            clockBox.now = t0.addingTimeInterval(Double(second))
            _ = await engine.runConfirmCycle()
        }
        XCTAssertEqual(reported.compactMap { $0 }.last?.reason, "confirmStalled")
    }

    /// BT-07：不會自動送的模式（推薦）沒有「卡住」可言，超過上限也不報停滯。
    func testConfirmPendingDoesNotReportStallWhenModeNeverSends() async {
        let t0 = Date(timeIntervalSince1970: 3_200_000)
        let clockBox = ClockBox(t0)
        let store = LiqiOperationStore()
        var reported: [AutoPlayStall?] = []
        let engine = makeEngine(mode: .recommend, confirmAckWatchdog: 2.0,
                                clock: { clockBox.now }, store: store,
                                onStall: { reported.append($0) },
                                confirmSend: { self.sendFailure() })
        engine.roundDidEnd()
        store.record(seat: 0, operations: [LiqiOperation(type: .discard)],
                     timeFixed: 300_000, contextTile: "5p", source: "test")

        for second in 0..<10 {
            clockBox.now = t0.addingTimeInterval(Double(second))
            _ = await engine.runConfirmCycle()
        }
        XCTAssertTrue(reported.compactMap { $0 }.isEmpty, "推薦模式不送 confirm，不該報 confirmStalled")
    }

    /// BT-07：confirm 被受理（ack）不算進展，停滯仍從進入 pending 起算。
    func testConfirmAckDoesNotResetStallClock() async {
        let t0 = Date(timeIntervalSince1970: 3_500_000)
        let clockBox = ClockBox(t0)
        let store = LiqiOperationStore()
        var reported: [AutoPlayStall?] = []
        let engine = makeEngine(mode: .auto, confirmAckWatchdog: 2.0,
                                clock: { clockBox.now }, store: store,
                                onStall: { reported.append($0) },
                                confirmSend: { self.confirmed() })
        engine.roundDidEnd()
        store.record(seat: 0, operations: [LiqiOperation(type: .discard)],
                     timeFixed: 300_000, contextTile: "5p", source: "test")

        clockBox.now = t0.addingTimeInterval(1.5)
        _ = await engine.runConfirmCycle()
        XCTAssertNotNil(engine.confirmAckedAt, "前置：此輪 confirm 已受理")
        XCTAssertTrue(reported.compactMap { $0 }.isEmpty)

        for tenths in stride(from: 25, through: 60, by: 10) {
            clockBox.now = t0.addingTimeInterval(Double(tenths) / 10)
            _ = await engine.runConfirmCycle()
        }
        XCTAssertEqual(reported.compactMap { $0 }.last?.reason, "confirmStalled",
                       "從進入 pending 算起已超過上限，ack 不重置起算點")
    }

    /// p5 #3（Codex 復核）：watchdog 重送用完仍等不到 ActionNewRound → 放掉 pending，
    /// 避免「瀏覽器已進下一局、我們漏收 frame」時 confirm 無限重送把自動打牌餓死。
    func testWatchdogAbandonsAfterMaxResendsToAvoidStarvation() async {
        var calls = 0
        let t0 = Date(timeIntervalSince1970: 2_000_000)
        let clockBox = ClockBox(t0)
        let engine = makeEngine(mode: .auto,
                                confirmAckWatchdog: 1.0,
                                maxWatchdogResends: 2,
                                clock: { clockBox.now },
                                confirmSend: { calls += 1; return self.confirmed() })
        engine.roundDidEnd()

        _ = await engine.runConfirmCycle()           // 送出並受理
        var elapsed = 1.0
        // 每次把時鐘推過 watchdog → 重送，直到用完上限
        for _ in 0..<2 {
            elapsed += 1.5
            clockBox.now = t0.addingTimeInterval(elapsed)
            let r = await engine.runConfirmCycle()
            XCTAssertEqual(r, .dispatched(.confirmed(attempts: 1)))
        }
        // 超過上限這一次：放掉 pending
        elapsed += 1.5
        clockBox.now = t0.addingTimeInterval(elapsed)
        let abandoned = await engine.runConfirmCycle()
        XCTAssertEqual(abandoned, .abandoned)
        XCTAssertFalse(engine.confirmPending, "放掉待確認，自動打牌才不會被永久餓死")
    }

    /// p5 #3（Codex 二次復核）：進入 recovery 後重送**一直回 .failed**，也必須消耗 budget
    /// 並最終放掉 pending——否則 confirmAckedAt 停在 nil、counter 卡住、confirm 永久佔住 tick。
    func testFailedResendsStillConsumeBudgetAndAbandon() async {
        var calls = 0
        let t0 = Date(timeIntervalSince1970: 3_000_000)
        let clockBox = ClockBox(t0)
        var succeed = true
        let engine = makeEngine(mode: .auto,
                                confirmAckWatchdog: 1.0,
                                maxWatchdogResends: 2,
                                clock: { clockBox.now },
                                confirmSend: {
                                    calls += 1
                                    // 第一次 ACK 成功進入等待；之後 server 已推進，重送一律失敗
                                    return succeed ? self.confirmed() : self.sendFailure()
                                })
        engine.roundDidEnd()

        _ = await engine.runConfirmCycle()           // 第一次：ACK 成功
        XCTAssertTrue(engine.confirmPending)
        succeed = false                              // 之後重送一律 .failed

        // 每次逾時 → recovery 重送（回 .failed，但仍消耗 budget）
        var last: AutoConfirmCycleResult = .noPending
        for i in 1...4 {
            clockBox.now = t0.addingTimeInterval(Double(i) * 1.5)
            last = await engine.runConfirmCycle()
            if last == .abandoned { break }
        }
        XCTAssertEqual(last, .abandoned, "失敗的重送也要消耗 budget，用完就放掉，不能無限佔 tick")
        XCTAssertFalse(engine.confirmPending)
    }

    /// BT-04：recovery 的預算只能被真正的 dispatch 消耗。閘門 skip（例如使用者切到推薦）
    /// 期間沒有送出任何東西，不可遞增預算、不可寫假的「重送」log，更不可因此放掉 pending。
    func testSkippedTicksDuringRecoveryDoNotConsumeBudget() async {
        let t0 = Date(timeIntervalSince1970: 4_000_000)
        let clockBox = ClockBox(t0)
        var mode = AutoPlayMode.auto
        var calls = 0
        var events: [String] = []
        var timing = AutoPlayEngine.Timing()
        timing.confirmGrace = 0
        timing.confirmAckWatchdog = 1.0
        timing.confirmMaxWatchdogResends = 3
        timing.clock = { clockBox.now }
        timing.confirmPolicy = .init(maxAttempts: 3, delay: 0, awaitResponseMs: 0)
        timing.confirmSend = { calls += 1; return self.confirmed() }
        let engine = AutoPlayEngine(
            store: LiqiOperationStore(), sender: LiqiActionSender(), timing: timing,
            context: {
                AutoPlayEngine.Context(mode: mode, recommendations: [], seat: 0,
                                       isSanma: false, tsumoTile: nil)
            },
            event: { events.append($0) })
        engine.roundDidEnd()

        _ = await engine.runConfirmCycle()           // 送出並受理
        mode = .recommend
        clockBox.now = t0.addingTimeInterval(1.5)    // watchdog 逾時，進入 recovery
        for _ in 0..<5 {
            let r = await engine.runConfirmCycle()
            XCTAssertEqual(r, .skipped(.notAutoMode))
        }

        XCTAssertTrue(engine.confirmPending, "沒有送出任何東西就不能放掉待確認")
        XCTAssertFalse(events.contains { $0.contains("recovery 重送") }, "沒有 dispatch 就不該寫重送")
        XCTAssertEqual(calls, 1)

        mode = .auto
        let resumed = await engine.runConfirmCycle()
        XCTAssertEqual(resumed, .dispatched(.confirmed(attempts: 1)), "切回自動後預算仍完整")
        XCTAssertEqual(calls, 2)
    }

    /// 送出途中下一局開始（pending 被清）→ 即使沒被取消，RESPONSE 也不能計為確認。
    /// `isSuperseded` 必須是「pending 已清 或 已取消」，不是兩者同時成立。
    func testRoundBeginningDuringSendIsSupersededWithoutCancellation() async {
        var calls = 0
        var engineRef: AutoPlayEngine?
        let engine = makeEngine(mode: .auto, confirmSend: {
            calls += 1
            engineRef?.roundDidBegin()
            return self.confirmed()
        })
        engineRef = engine
        engine.roundDidEnd()

        let result = await engine.runConfirmCycle()

        XCTAssertEqual(result, .dispatched(.superseded))
        XCTAssertEqual(calls, 1)
        XCTAssertFalse(engine.confirmPending)
        XCTAssertNil(engine.confirmAckedAt)
    }

    /// `.off`：不送，pending 保留（使用者自己在遊戲內確認）
    func testOffModeDoesNotSend() async {
        var calls = 0
        let engine = makeEngine(mode: .off,
                                confirmSend: { calls += 1; return self.confirmed() })

        engine.roundDidEnd()
        let result = await engine.runConfirmCycle()

        XCTAssertEqual(result, .skipped(.notAutoMode))
        XCTAssertEqual(calls, 0)
        XCTAssertTrue(engine.confirmPending, "非自動模式不送，但 pending 不主動清")
    }

    /// `.recommend`：同樣不自動送
    func testRecommendModeDoesNotSend() async {
        var calls = 0
        let engine = makeEngine(mode: .recommend,
                                confirmSend: { calls += 1; return self.confirmed() })

        engine.roundDidEnd()
        let result = await engine.runConfirmCycle()

        XCTAssertEqual(result, .skipped(.notAutoMode))
        XCTAssertEqual(calls, 0)
    }

    /// 三麻 fail-closed：即使 `.auto` 也不送
    func testSanmaFailsClosed() async {
        var calls = 0
        let engine = makeEngine(mode: .auto, isSanma: true,
                                confirmSend: { calls += 1; return self.confirmed() })

        engine.roundDidEnd()
        let result = await engine.runConfirmCycle()

        XCTAssertEqual(result, .skipped(.sanmaUnsupported))
        XCTAssertEqual(calls, 0)
    }

    // MARK: - pending 生命週期（驗收條件 #3）

    /// 送出失敗 → 用滿次數後 .failed，且 confirmPending 保留給下一輪
    func testSendFailureKeepsPending() async {
        var calls = 0
        let engine = makeEngine(mode: .auto,
                                confirmSend: { calls += 1; return self.sendFailure() })

        engine.roundDidEnd()
        let result = await engine.runConfirmCycle()

        XCTAssertEqual(result, .dispatched(.failed(attempts: 3)))
        XCTAssertEqual(calls, 3, "bounded retry 要用滿")
        XCTAssertTrue(engine.confirmPending, "沒確認成功前不可以清 pending")
    }

    /// 通道恢復後的下一輪，對同一個待確認再送一次並成功
    func testPendingCanBeRetriedByNextCycle() async {
        var calls = 0
        var succeed = false
        let engine = makeEngine(mode: .auto,
                                confirmSend: {
                                    calls += 1
                                    return succeed ? self.confirmed() : self.sendFailure()
                                })

        engine.roundDidEnd()
        let first = await engine.runConfirmCycle()
        XCTAssertEqual(first, .dispatched(.failed(attempts: 3)))
        XCTAssertTrue(engine.confirmPending)

        // 通道恢復
        succeed = true
        let second = await engine.runConfirmCycle()
        XCTAssertEqual(second, .dispatched(.confirmed(attempts: 1)))
        // p5 #3：受理後等 ActionNewRound，pending 保留到下一局開始
        XCTAssertTrue(engine.confirmPending)
        engine.roundDidBegin()
        XCTAssertFalse(engine.confirmPending)
    }

    // MARK: - 生命週期訊號

    func testDuplicateEndKeepsAcknowledgmentAndCannotRestartExhaustedBudget() async {
        var calls = 0
        var now = Date(timeIntervalSince1970: 100)
        let engine = makeEngine(mode: .auto, maxWatchdogResends: 0, clock: { now }) {
            calls += 1
            return self.confirmed()
        }
        engine.roundDidEnd()
        _ = await engine.runConfirmCycle()
        engine.roundDidEnd()
        let waiting = await engine.runConfirmCycle()
        XCTAssertEqual(waiting, .awaitingRound)
        now.addTimeInterval(7)
        let abandoned = await engine.runConfirmCycle()
        XCTAssertEqual(abandoned, .abandoned)
        engine.roundDidEnd()
        let duplicate = await engine.runConfirmCycle()
        XCTAssertEqual(duplicate, .noPending)
        XCTAssertEqual(calls, 1)
        engine.roundDidBegin()
        engine.roundDidEnd()
        _ = await engine.runConfirmCycle()
        XCTAssertEqual(calls, 2)
    }

    func testNeverAcknowledgedStopsAfterBudgetEvenWithoutOplist() async {
        var calls = 0
        var warnings: [AutoPlayStall] = []
        let engine = makeEngine(mode: .auto, maxWatchdogResends: 2, onStall: {
            if let stall = $0 { warnings.append(stall) }
        }, confirmSend: {
            calls += 1
            return self.sendFailure()
        })
        engine.roundDidEnd()
        for _ in 0..<3 {
            let result = await engine.runConfirmCycle()
            XCTAssertEqual(result, .dispatched(.failed(attempts: 3)))
        }
        let last = await engine.runConfirmCycle()
        XCTAssertEqual(last, .abandoned)
        XCTAssertEqual(calls, 9)
        XCTAssertFalse(engine.confirmPending)
        XCTAssertEqual(warnings.last?.reason, "confirmStalled")
        XCTAssertEqual(warnings.last?.sinceSequence, 0)
        let next = await engine.runConfirmCycle()
        XCTAssertEqual(next, .noPending)
    }

    func testPausedConfirmationKeepsBudgetButRestartsOnlyTheStallClock() async {
        for tick in [false, true] {
            var mode = AutoPlayMode.auto
            var now = Date(timeIntervalSince1970: 3_420_000)
            var sent = 0
            var reports: [AutoPlayStall] = []
            var t = AutoPlayEngine.Timing()
            t.confirmAckWatchdog = 5
            t.confirmMaxWatchdogResends = 1
            t.confirmGrace = 0
            t.clock = { now }
            t.confirmSend = { sent += 1; return self.confirmed() }
            let engine = AutoPlayEngine(store: LiqiOperationStore(), sender: LiqiActionSender(),
                                        timing: t, context: { .init(mode: mode) },
                                        onStallChanged: { if let value = $0 { reports.append(value) } })
            engine.roundDidEnd()
            _ = await engine.runConfirmCycle()
            let ack = engine.confirmAckedAt
            mode = .off
            if tick { _ = await engine.runConfirmCycle() } else { engine.modeDidChange() }
            now = now.addingTimeInterval(60)
            engine.roundDidEnd()
            XCTAssertEqual(engine.confirmAckedAt, ack)
            mode = .auto
            engine.modeDidChange()
            let resumed = await engine.runConfirmCycle()
            XCTAssertEqual(resumed, .dispatched(.confirmed(attempts: 1)))
            XCTAssertEqual(sent, 2)
            XCTAssertTrue(reports.isEmpty)
            now = now.addingTimeInterval(6)
            let last = await engine.runConfirmCycle()
            XCTAssertEqual(last, .abandoned)
            XCTAssertEqual(sent, 2)
            XCTAssertEqual(reports.last?.elapsedSeconds, 6)
        }
    }

    func testNewRoundInterruptsConfirmationGraceAndRetryDelay() async throws {
        for grace in [true, false] {
            var t = AutoPlayEngine.Timing()
            t.confirmGrace = grace ? 1.5 : 0
            t.confirmPolicy = .init(maxAttempts: 2, delay: 1.5, awaitResponseMs: 0)
            var sends = 0
            t.confirmSend = { sends += 1; return self.sendFailure() }
            let engine = AutoPlayEngine(store: LiqiOperationStore(), sender: LiqiActionSender(),
                                        timing: t, context: { .init(mode: .auto) })
            engine.roundDidEnd()
            let run = Task { await engine.runConfirmCycle() }
            defer { run.cancel(); engine.stop() }
            let limit = ProcessInfo.processInfo.systemUptime + 0.5
            while engine.state == .idle && ProcessInfo.processInfo.systemUptime < limit { await Task.yield() }
            engine.wake()
            try await Task.sleep(nanoseconds: 40_000_000)
            XCTAssertEqual(sends, grace ? 0 : 1)
            let changed = ProcessInfo.processInfo.systemUptime
            engine.roundDidBegin()
            let result = await run.value
            XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - changed, 0.65)
            XCTAssertEqual(result, .dispatched(.superseded))
            XCTAssertEqual(sends, grace ? 0 : 1)
            XCTAssertFalse(engine.confirmPending)
        }
    }

    func testInactiveTimeDoesNotReportStallBeforeFirstConfirmation() async {
        for initial in [AutoPlayMode.recommend, .off] {
            var mode = initial
            var now = Date(timeIntervalSince1970: 3210000)
            var sent = 0
            var reports: [String] = []
            var timing = AutoPlayEngine.Timing()
            timing.confirmGrace = 0
            timing.confirmAckWatchdog = 6
            timing.clock = { now }
            timing.confirmSend = { sent += 1; return self.confirmed() }
            let engine = AutoPlayEngine(store: LiqiOperationStore(), sender: LiqiActionSender(),
                                        timing: timing, context: { .init(mode: mode) },
                                        onStallChanged: { stall in
                if let stall { reports.append("\(stall.reason)@\(sent)") }
            })
            engine.roundDidEnd()
            now = now.addingTimeInterval(9)
            let paused = await engine.runConfirmCycle()
            XCTAssertEqual(paused, .skipped(.notAutoMode))
            XCTAssertTrue(reports.isEmpty)
            mode = .auto
            engine.modeDidChange()
            let result = await engine.runConfirmCycle()
            XCTAssertEqual(result, .dispatched(.confirmed(attempts: 1)))
            XCTAssertEqual(sent, 1)
            XCTAssertTrue(reports.isEmpty, "停用期間不應計入首次確認逾時")
        }
    }

    func testFailedConfirmationCannotRetryIntoAnotherPendingRound() async {
        var engine: AutoPlayEngine!
        var calls = 0
        engine = makeEngine(mode: .auto, confirmSend: {
            calls += 1
            if calls == 1 {
                engine.roundDidBegin()
                engine.roundDidEnd()
                return self.sendFailure()
            }
            return self.confirmed()
        })
        defer { engine = nil }
        engine.roundDidEnd()
        let stale = await engine.runConfirmCycle()
        XCTAssertEqual(stale, .dispatched(.superseded))
        XCTAssertEqual(calls, 1, "舊請求失敗後不可對新局重送")
        XCTAssertTrue(engine.confirmPending)
        XCTAssertNil(engine.confirmAckedAt)
        let current = await engine.runConfirmCycle()
        XCTAssertEqual(current, .dispatched(.confirmed(attempts: 1)))
        XCTAssertEqual(calls, 2)
    }

    func testOldConfirmationCannotAcknowledgeAnotherPendingRound() async {
        var engine: AutoPlayEngine!
        var calls = 0
        engine = makeEngine(mode: .auto, confirmSend: {
            calls += 1
            if calls == 1 {
                engine.roundDidBegin()
                engine.roundDidEnd()
            }
            return self.confirmed()
        })
        defer { engine = nil }
        engine.roundDidEnd()
        let stale = await engine.runConfirmCycle()
        XCTAssertEqual(stale, .dispatched(.superseded))
        XCTAssertTrue(engine.confirmPending)
        XCTAssertNil(engine.confirmAckedAt)
        let current = await engine.runConfirmCycle()
        XCTAssertEqual(current, .dispatched(.confirmed(attempts: 1)))
        XCTAssertEqual(calls, 2)
    }

    func testModeSwitchDuringConfirmFailureStopsRetrying() async {
        var mode = AutoPlayMode.auto
        var attempts = 0
        var timing = AutoPlayEngine.Timing()
        timing.confirmGrace = 0
        timing.confirmPolicy = .init(maxAttempts: 3, delay: 0, awaitResponseMs: 0)
        timing.confirmSend = {
            attempts += 1
            mode = .off
            return self.sendFailure()
        }
        let engine = AutoPlayEngine(store: LiqiOperationStore(), sender: LiqiActionSender(),
                                    timing: timing, context: { .init(mode: mode) })
        engine.roundDidEnd()
        let result = await engine.runConfirmCycle()
        XCTAssertEqual(result, .dispatched(.superseded))
        XCTAssertEqual(attempts, 1)
        XCTAssertTrue(engine.confirmPending)
        XCTAssertNil(engine.confirmAckedAt)
        let paused = await engine.runConfirmCycle()
        XCTAssertEqual(paused, .skipped(.notAutoMode))
    }

    func testNoPendingDoesNothing() async {
        var calls = 0
        let engine = makeEngine(mode: .auto,
                                confirmSend: { calls += 1; return self.confirmed() })

        let result = await engine.runConfirmCycle()

        XCTAssertEqual(result, .noPending)
        XCTAssertEqual(calls, 0)
    }

    /// 下一局開始（ActionNewRound → roundDidBegin）→ 清 pending，不再送
    func testRoundDidBeginClearsPending() async {
        var calls = 0
        let engine = makeEngine(mode: .auto,
                                confirmSend: { calls += 1; return self.confirmed() })

        engine.roundDidEnd()
        engine.roundDidBegin()   // 權威 action 到達
        XCTAssertFalse(engine.confirmPending)

        let result = await engine.runConfirmCycle()
        XCTAssertEqual(result, .noPending)
        XCTAssertEqual(calls, 0)
    }

    /// 終局（NotifyGameEndResult → gameDidEnd）取消待確認：不對終局送 confirmNewRound
    func testGameDidEndCancelsPendingConfirm() async {
        var calls = 0
        let engine = makeEngine(mode: .auto,
                                confirmSend: { calls += 1; return self.confirmed() })

        engine.roundDidEnd()     // 最後一局的 end_kyoku
        engine.gameDidEnd()      // 緊接著的終局訊號
        XCTAssertFalse(engine.confirmPending, "終局不進下一局，取消待確認")

        let result = await engine.runConfirmCycle()
        XCTAssertEqual(result, .noPending)
        XCTAssertEqual(calls, 0, "終局不得送 confirmNewRound")
    }

    /// stop() 清掉待確認（App 收掉 / 測試結束）
    func testStopClearsPending() {
        let engine = makeEngine(mode: .auto, confirmSend: { self.confirmed() })

        engine.roundDidEnd()
        XCTAssertTrue(engine.confirmPending)
        engine.stop()
        XCTAssertFalse(engine.confirmPending)
    }
}

extension AutoConfirmEngineTests {
    func testOfflineDoesNotSpendConfirmationBatchesOrRearmCompletedHands() async {
        for reason in ["no_open_majsoul_connection", "no_game_gateway_connection"] {
            var attempts = 0
            var online = false
            let engine = makeEngine(mode: .fullAuto, maxWatchdogResends: 0) {
                attempts += 1
                return online ? self.confirmed() : self.sendFailure(reason)
            }
            engine.roundDidEnd()
            for _ in 0..<8 {
                let cycle = await engine.runConfirmCycle()
                XCTAssertEqual(cycle, .dispatched(.offline))
            }
            XCTAssertEqual(attempts, 8, "沒有連線時，每輪最多嘗試一次")
            XCTAssertTrue(engine.confirmPending)
            online = true
            let resumed = await engine.runConfirmCycle()
            XCTAssertEqual(resumed, .dispatched(.confirmed(attempts: 1)))
            XCTAssertEqual(attempts, 9)
            engine.roundDidBegin()
            let alreadyAdvanced = await engine.runConfirmCycle()
            XCTAssertEqual(alreadyAdvanced, .noPending)
            online = false
            engine.roundDidEnd()
            _ = await engine.runConfirmCycle()
            engine.gameDidEnd()
            online = true
            let finished = await engine.runConfirmCycle()
            XCTAssertEqual(finished, .noPending)
            XCTAssertEqual(attempts, 10)
        }
    }

    func testFailureBeforeDisconnectStillSpendsOneBatch() async {
        var attempts = 0
        let engine = makeEngine(mode: .auto, maxWatchdogResends: 0) {
            attempts += 1
            return attempts == 1 ? self.sendFailure() : self.sendFailure("no_game_gateway_connection")
        }
        engine.roundDidEnd()
        let interrupted = await engine.runConfirmCycle()
        let exhausted = await engine.runConfirmCycle()
        XCTAssertEqual(interrupted, .dispatched(.failed(attempts: 1)))
        XCTAssertEqual(exhausted, .abandoned)
        XCTAssertEqual(attempts, 2)
    }
}
