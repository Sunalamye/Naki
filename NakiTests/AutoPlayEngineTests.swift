//
//  AutoPlayEngineTests.swift
//  NakiTests
//
//  `AutoPlayEngine`（p3-2）本體的機械驗收。
//
//  這些性質在 p3-2 之前**一條都測不到**：狀態機散在 `WebViewModel` 裡，
//  而那個型別要有 WebPage / DebugServer / Timer 才建得起來。於是
//  「執行位會不會殘留」「決策綁在哪一批 oplist」「去抖擋不擋得住」
//  只能靠 live 對局撞——而它們正是最不容易撞到的那幾條。
//
//  fail-safe 的三個 fixture（空推薦＋和牌、送出失敗重試、伺服器和牌覆蓋 AI）
//  在 `AutoPlayFailsafeFixtureTests`，p3-2 之後那些也是跑這個引擎。
//

import XCTest

@testable import Naki

@MainActor
final class AutoPlayEngineTests: XCTestCase {

    // MARK: - 共用

    /// 所有時間常數歸零：測試不該真的等 1.8 秒的擬人延遲或 0.2 秒的重試間隔
    private func timing(maxAttempts: Int = 15, poll: TimeInterval = 1.0) -> AutoPlayEngine.Timing {
        var timing = AutoPlayEngine.Timing()
        timing.poll = poll
        timing.horaRetry = 0
        timing.passRetry = 0
        timing.retry = 0
        timing.maxAttempts = maxAttempts
        timing.passAttempts = maxAttempts
        timing.actionDelay = { _, _, _ in 0 }
        timing.actionAwaitResponseMs = 0   // 這些測試只驗第 1 層（沒注入 RESPONSE）
        return timing
    }

    private func makeEngine(store: LiqiOperationStore,
                            sender: LiqiActionSender,
                            mode: AutoPlayMode = .auto,
                            recommendations: [Recommendation] = [],
                            isSanma: Bool = false,
                            sanmaCapableDecision: Bool = false,
                            maxAttempts: Int = 15,
                            poll: TimeInterval = 1.0) -> AutoPlayEngine {
        AutoPlayEngine(
            store: store,
            sender: sender,
            timing: timing(maxAttempts: maxAttempts, poll: poll),
            context: {
                AutoPlayEngine.Context(mode: mode,
                                       recommendations: recommendations,
                                       seat: 0,
                                       isSanma: isSanma,
                                       sanmaCapableDecision: sanmaCapableDecision,
                                       tsumoTile: nil,
                                       // 預設「推薦對應當前 oplist」＝ production 常態
                                       // （推薦就是針對當前決策機會算的）。p5 #1 的 stale 情境
                                       // 由專屬測試故意設成不一致。
                                       recommendationsOplistSequence: store.pending?.sequence)
            })
    }

    private func ok() -> LiqiRawSendResult {
        LiqiRawSendResult(success: true, detail: "socket=0 bytes=26")
    }

    @discardableResult
    private func tsumoSnapshot(_ store: LiqiOperationStore) -> LiqiOperationSnapshot {
        store.record(seat: 0,
                     operations: [LiqiOperation(type: .tsumo)],
                     timeFixed: 300_000,
                     contextTile: "5p",
                     source: "ActionDealTile")
    }

    private let discardRecommendation = [
        Recommendation(tile: "1m", probability: 0.87, actionType: .discard)
    ]

    /// 打牌機會的 oplist（走 `.proceed`，用推薦內容決策），與 tsumo（走 `.forceHora`）不同。
    @discardableResult
    private func discardSnapshot(_ store: LiqiOperationStore) -> LiqiOperationSnapshot {
        store.record(seat: 0,
                     operations: [LiqiOperation(type: .discard)],
                     timeFixed: 300_000,
                     contextTile: "5p",
                     source: "ActionDealTile")
    }

    // MARK: - p5 #1：推薦必須綁定它所根據的那批 oplist

    /// 舊 TOCTOU 測試防「決策後 oplist 換批」；這條防「決策**當下**就是新 oplist 配舊推薦」。
    /// 推論是 async 的：新決策機會（新 snapshot）可能在舊推薦被新推論取代前就到達，
    /// 此時用舊推薦（`.proceed` 唯一看推薦內容的路徑）回應新機會會送出不可逆錯誤動作。
    func testEachNewOperationCanRepeatTheSameDiscardImmediately() async {
        let store = LiqiOperationStore()
        let sender = LiqiActionSender()
        var attempts = 0
        sender.sendHandler = { _ in
            attempts += 1
            return .failure("no_gateway")
        }
        let engine = makeEngine(store: store, sender: sender, recommendations: discardRecommendation, maxAttempts: 1)
        let now = Date()
        for i in 0...2 {
            if i == 2 { engine.roundDidBegin() }
            discardSnapshot(store)
            _ = await engine.runCycle(now: now)
        }
        XCTAssertEqual(attempts, 3)
    }

    func testWaitingActionYieldsToNewOfferOnWake() async throws {
        let controlStore = LiqiOperationStore()
        let controlSender = LiqiActionSender()
        var controlArrival: TimeInterval?
        controlSender.sendHandler = { _ in
            controlArrival = ProcessInfo.processInfo.systemUptime
            return .failure("isolated_control")
        }
        let control = makeEngine(store: controlStore, sender: controlSender, maxAttempts: 1, poll: 2)
        control.start()
        defer { control.stop() }
        try await Task.sleep(nanoseconds: 50_000_000)
        let controlStart = ProcessInfo.processInfo.systemUptime
        tsumoSnapshot(controlStore)
        control.wake()
        while controlArrival == nil && ProcessInfo.processInfo.systemUptime - controlStart < 2.5 {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let latency = try XCTUnwrap(controlArrival) - controlStart
        XCTAssertLessThan(latency, 0.45)
        control.stop()
        for trigger in ["sequence", "mode", "round", "manual", "silent"] {
            let store = LiqiOperationStore()
            let sender = LiqiActionSender()
            var sends: [TimeInterval] = []
            var targets: [UInt64] = []
            var actions: [Bool] = []
            var t = timing(maxAttempts: 1, poll: 2)
            t.actionDelay = { _, _, _ in 0.8 }
            sender.sendHandler = { wire in
                let bytes = [UInt8](Data(base64Encoded: wire) ?? Data())
                actions.append(bytes.suffix(LiqiRequestBuilder.tsumo().payload.count).elementsEqual(LiqiRequestBuilder.tsumo().payload))
                sends.append(ProcessInfo.processInfo.systemUptime)
                targets.append(store.pending?.sequence ?? 0)
                return .failure("isolated_test")
            }
            let recs = discardRecommendation
            let initial = discardSnapshot(store)
            let engine = AutoPlayEngine(store: store, sender: sender, timing: t, context: {
                let recommendations = store.pending?.sequence == initial.sequence ? recs : []
                return .init(mode: .auto, recommendations: recommendations, seat: 0,
                             recommendationsOplistSequence: store.pending?.sequence)
            })
            defer { engine.stop() }
            engine.start()
            let timeout = ProcessInfo.processInfo.systemUptime + 2
            while engine.state == .idle && ProcessInfo.processInfo.systemUptime < timeout {
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            guard case .waiting(_, let seconds) = engine.state else { return XCTFail("延遲未開始") }
            XCTAssertEqual(seconds, 0.8, accuracy: 0.001)
            try await Task.sleep(nanoseconds: 50_000_000)
            let next = tsumoSnapshot(store)
            let changed = ProcessInfo.processInfo.systemUptime
            switch trigger {
            case "mode": engine.modeDidChange()
            case "round": engine.roundDidEnd(); engine.roundDidBegin(); engine.wake()
            case "manual": engine.requestManualTrigger(delay: 0)
            case "silent": break
            default: engine.recommendationsDidChange()
            }
            while sends.isEmpty && ProcessInfo.processInfo.systemUptime - changed < 2 {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            let elapsed = try XCTUnwrap(sends.first) - changed
            engine.stop()
            XCTAssertEqual(targets.first, next.sequence)
            XCTAssertEqual(actions.first, true)
            XCTAssertLessThan(elapsed, 0.45, "\(trigger) 舊決策等待不能拖住無延遲的和牌")
        }
    }

    private func waitForDelayCondition(_ condition: () -> Bool) async throws {
        let end = ProcessInfo.processInfo.systemUptime + 0.6
        while !condition() && ProcessInfo.processInfo.systemUptime < end {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertTrue(condition(), "未及時進入預期狀態")
    }

    func testExpiryHandlesRegistrationRaceAndUnregistersTimers() async {
        let store = LiqiOperationStore()
        let old = discardSnapshot(store)
        let current = discardSnapshot(store)
        let late = Task { _ = try? await Task.sleep(nanoseconds: 1_000_000_000) }
        let active = Task { _ = try? await Task.sleep(nanoseconds: 1_000_000_000) }
        let done = Task { _ = try? await Task.sleep(nanoseconds: 1_000_000_000) }
        store.registerDelay(late, for: old.sequence)
        store.registerDelay(active, for: current.sequence)
        store.registerDelay(done, for: current.sequence)
        store.removeDelay(done)
        XCTAssertTrue(late.isCancelled)
        store.markHandled(old.sequence)
        XCTAssertFalse(active.isCancelled)
        store.markHandled(current.sequence)
        XCTAssertTrue(active.isCancelled)
        XCTAssertFalse(done.isCancelled)
        late.cancel()
        active.cancel()
        done.cancel()
        await late.value
        await active.value
        await done.value
    }

    func testManualReplacesSameOfferDelayButRecommendationWakeDoesNot() async throws {
        let store = LiqiOperationStore()
        let old = discardSnapshot(store)
        let current = discardSnapshot(store)
        let sender = LiqiActionSender()
        var sends = 0
        sender.sendHandler = { _ in sends += 1; return self.ok() }
        var t = timing(maxAttempts: 1, poll: 5)
        t.actionDelay = { _, _, _ in 2 }
        let engine = AutoPlayEngine(store: store, sender: sender, timing: t, context: {
            .init(mode: .auto, recommendations: self.discardRecommendation, seat: 0,
                  recommendationsOplistSequence: current.sequence)
        })
        defer { engine.stop() }
        engine.start()
        try await waitForDelayCondition { engine.state != .idle }
        let original = engine.state
        store.markHandled(old.sequence)
        engine.recommendationsDidChange()
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertEqual(engine.state, original)
        XCTAssertEqual(sends, 0)
        engine.requestManualTrigger(delay: 0.1)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(sends, 0, "手動觸發的指定延遲也要保留")
        try await waitForDelayCondition { sends > 0 }
        XCTAssertEqual(sends, 1)
        XCTAssertNil(store.pending)
    }

    func testModeRoundAndHandledCancelDelayWithoutReplacement() async throws {
        for change in ["mode", "round", "handled", "clear", "stop"] {
            let store = LiqiOperationStore()
            let current = discardSnapshot(store)
            let sender = LiqiActionSender()
            var sends = 0
            sender.sendHandler = { _ in sends += 1; return self.ok() }
            var t = timing(maxAttempts: 1, poll: 4)
            t.actionDelay = { _, _, _ in 1.5 }
            let engine = AutoPlayEngine(store: store, sender: sender, timing: t, context: {
                .init(mode: .auto, recommendations: self.discardRecommendation, seat: 0,
                      recommendationsOplistSequence: current.sequence)
            })
            let run = Task { await engine.runCycle() }
            defer { run.cancel(); engine.stop() }
            try await waitForDelayCondition { engine.state != .idle }
            switch change {
            case "mode": engine.modeDidChange(wakeImmediately: false)
            case "round": engine.roundDidBegin()
            case "handled": store.markCurrentHandled()
            case "clear": store.clear()
            default: engine.stop()
            }
            let start = ProcessInfo.processInfo.systemUptime
            let result = await run.value
            let expired = change == "handled" || change == "clear"
            XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 0.65, change)
            XCTAssertEqual(result.outcome, .notSent(reason: expired ? "stale_oplist" : "cancelled"), change)
            XCTAssertEqual(sends, 0, change)
            XCTAssertEqual(engine.state, .idle)
            XCTAssertEqual(store.pending == nil, expired)
        }
    }

    func testRetryDelayYieldsToReplacementWithoutReplayingOldAction() async throws {
        for pass in [false, true] {
            let store = LiqiOperationStore()
            let sender = LiqiActionSender()
            let original = pass
                ? store.record(seat: 0, operations: [.init(type: .pon)], source: "ActionDiscardTile")
                : discardSnapshot(store)
            var sends = 0
            sender.sendHandler = { _ in sends += 1; return .failure("transient_failure") }
            var t = timing(maxAttempts: 2, poll: 5)
            t.retry = 1.5
            t.passRetry = 1.5
            let engine = AutoPlayEngine(store: store, sender: sender, timing: t, context: {
                .init(mode: .auto, recommendations: pass ? [] : self.discardRecommendation, seat: 0,
                      recommendationsOplistSequence: original.sequence)
            })
            let run = Task { await engine.runCycle(now: original.capturedAt.addingTimeInterval(30)) }
            defer { run.cancel(); engine.stop() }
            try await waitForDelayCondition { sends == 1 }
            try await Task.sleep(nanoseconds: 30_000_000)
            let next = tsumoSnapshot(store)
            let changed = ProcessInfo.processInfo.systemUptime
            let result = await run.value
            XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - changed, 0.65)
            XCTAssertEqual(result.outcome, pass ? .passSuperseded : .notSent(reason: "stale_oplist"))
            XCTAssertEqual(sends, 1)
            XCTAssertEqual(store.pending?.sequence, next.sequence)
        }
    }

    func testTimeoutPassRechecksSeatModeAndDecisionOnEveryAttempt() async {
        for change in ["other", "mode", "seat", "sanma", "recommendation", "sequence"] {
            let store = LiqiOperationStore()
            let op = store.record(seat: change == "other" ? 1 : 0,
                                  operations: [.init(type: .pon)], source: "ActionDiscardTile")
            var context = AutoPlayEngine.Context()
            let sender = LiqiActionSender()
            var attempts = 0
            sender.sendHandler = { _ in
                attempts += 1
                switch change {
                case "mode": context.mode = .off
                case "seat": context.seat = 2
                case "sanma": context.isSanma = true
                case "recommendation": context.recommendations = self.discardRecommendation
                case "sequence": self.discardSnapshot(store)
                default: break
                }
                return .failure("temporary")
            }
            let engine = AutoPlayEngine(store: store, sender: sender, timing: timing(), context: { context })
            let run = await engine.runCycle(now: op.capturedAt.addingTimeInterval(30))
            XCTAssertEqual(run.outcome, .passSuperseded, change)
            XCTAssertEqual(attempts, change == "other" ? 0 : 1, change)
            XCTAssertNotNil(store.pending)
        }
    }

    func testSelfPromptFallbackFromMappedRecommendations() async throws {
        for primary in [true, false] {
            let store = LiqiOperationStore()
            let offer = store.record(seat: 0, operations: [.init(type: .ankan, combination: ["7p|7p|7p|7p"])],
                                     contextTile: "7p", source: "ActionDealTile")
            let rows = try XCTUnwrap(CloudDecisionMapper.recommendations(
                reaction: ["type": "ankan", "consumed": ["3m", "3m", "3m", "3m"]],
                candidates: [.init(action: "kan", prob: 0.7), .init(action: "dahai:7p", prob: 0.3)],
                reachDiscard: nil))
            XCTAssertEqual(rows.count, 2)
            let sender = LiqiActionSender()
            var packets: [Data] = []
            sender.sendHandler = { wire in
                if let data = Data(base64Encoded: wire) { packets.append(data) }
                return self.ok()
            }
            let engine = makeEngine(store: store, sender: sender,
                                    recommendations: primary ? Array(rows.suffix(1)) : rows, maxAttempts: 1)
            let run = await engine.runCycle(now: offer.capturedAt.addingTimeInterval(30))
            XCTAssertEqual(run.outcome, .sent(action: .none, tile: "", attempts: 1))
            XCTAssertEqual(sender.lastResult?.method, ".lq.FastTest.inputOperation")
            XCTAssertTrue(packets.allSatisfy { Array($0.suffix(2)) == [0x20, 1] })
            XCTAssertEqual(packets.count, 1)
            XCTAssertNil(store.pending)
        }
    }

    func testFallbackDeclineRequiresSameBatchAndPureSelfPrompt() {
        let store = LiqiOperationStore()
        let kan = LiqiOperation(type: .ankan, combination: ["7p|7p|7p|7p"])
        let offer = store.record(seat: 0, operations: [kan], contextTile: "7p", source: "ActionDealTile")
        let wrong = Recommendation(tile: "kan", probability: 0.7, actionType: .kan, kanKind: .ankan,
                                   consumed: Array(repeating: "3m", count: 4))
        let discard = Recommendation(tile: "7p", probability: 0.3, actionType: .discard)
        func resolve(_ op: LiqiOperationSnapshot, _ seq: UInt64?, _ mode: AutoPlayMode) -> AutoPlayDecision {
            AutoPlayDecisionResolver.resolve(snapshot: op, recommendations: [wrong, discard], mode: mode,
                                             seat: 0, isSanma: false, recommendationsOplistSequence: seq)
        }
        XCTAssertEqual(resolve(offer, offer.sequence, .recommend), .surfaceOnly(action: .none, tile: ""))
        XCTAssertEqual(resolve(offer, offer.sequence, .off), .none(reason: "mode_off"))
        XCTAssertEqual(resolve(offer, offer.sequence + 1, .auto), .none(reason: "recommendations_stale"))
        if case .none = resolve(offer, nil, .auto) {} else { XCTFail("無批號不可用次選") }
        let mixed = store.record(seat: 0, operations: [kan, .init(rawType: 99)], source: "ActionDealTile")
        if case .none = resolve(mixed, mixed.sequence, .auto) {} else { XCTFail("未知提示不可取消") }
        let choice = store.record(seat: 0, operations: [kan, .init(type: .discard)], source: "ActionDealTile")
        XCTAssertEqual(resolve(choice, choice.sequence, .auto), .send(action: .discard, tile: "7p"))
    }

    func testOptionalSelfPromptCancelsOnSelfChannelWhenDeclined() async throws {
        let pass = [Recommendation(tile: "none", probability: 1, actionType: .none)]
        for type in [LiqiOperationType.ankan, .babei] {
            for choices in [discardRecommendation, pass, []] {
                let store = LiqiOperationStore()
                let op = store.record(seat: 0, operations: [.init(type: type)], source: "ActionDealTile")
                let sender = LiqiActionSender()
                var payload: Data?
                sender.sendHandler = { payload = Data(base64Encoded: $0); return self.ok() }
                let engine = makeEngine(store: store, sender: sender, recommendations: choices,
                                        isSanma: type == .babei, sanmaCapableDecision: type == .babei)
                let result = await engine.runCycle(now: op.capturedAt.addingTimeInterval(30))
                if choices.isEmpty {
                    XCTAssertEqual(result.outcome, .passed(attempts: 1, handled: true))
                } else {
                    XCTAssertEqual(result.outcome, .sent(action: .none, tile: "", attempts: 1))
                }
                XCTAssertEqual(sender.lastResult?.method, ".lq.FastTest.inputOperation")
                let bytes = try XCTUnwrap(payload)
                XCTAssertEqual(Array(bytes.suffix(2)), [0x20, 1])
                XCTAssertNil(store.pending)
            }
        }
    }

    func testSelfCancelNeverAppliesToUnknownOrMixedPrompts() {
        for ops in [[UInt32(4), 1], [4, 7], [4, 8], [11, 9], [4, 6], [4, 99], []] {
            let op = LiqiOperationStore().record(seat: 0, operations: ops.map { .init(rawType: $0) },
                                                 source: "ActionDealTile")
            XCTAssertFalse(op.canDecline)
        }
        let op = LiqiOperationStore().record(seat: 0, operations: [.init(type: .ankan)], source: "ActionDiscardTile")
        XCTAssertFalse(op.canDecline)
    }

    func testProceedRejectsRecommendationFromADifferentOplist() async {
        let store = LiqiOperationStore()
        discardSnapshot(store)                    // 先墊一批，讓下一批 sequence >= 1
        let snapshot = discardSnapshot(store)     // sequence = S (>= 1)
        var sends = 0
        let sender = LiqiActionSender()
        sender.sendHandler = { _ in sends += 1; return self.ok() }

        // 推薦是為「更早的機會」（S-1）算的——比當前 snapshot 舊 → 明確 stale
        let stale = AutoPlayEngine(
            store: store, sender: sender, timing: timing(),
            context: {
                AutoPlayEngine.Context(mode: .auto,
                                       recommendations: self.discardRecommendation,
                                       seat: 0, isSanma: false, tsumoTile: nil,
                                       recommendationsOplistSequence: snapshot.sequence - 1)
            })
        let staleRun = await stale.runCycle()
        XCTAssertEqual(staleRun.outcome, .notSent(reason: "recommendations_stale"))
        XCTAssertEqual(sends, 0, "推薦是為更早的機會算的，一個 byte 都不該送")

        // 對照：推薦標的正是這批 oplist → 正常送出（證明擋的是不對源，不是全擋）
        let fresh = AutoPlayEngine(
            store: store, sender: sender, timing: timing(),
            context: {
                AutoPlayEngine.Context(mode: .auto,
                                       recommendations: self.discardRecommendation,
                                       seat: 0, isSanma: false, tsumoTile: nil,
                                       recommendationsOplistSequence: snapshot.sequence)
            })
        let freshRun = await fresh.runCycle()
        guard case .sent(let action, _, _) = freshRun.outcome else {
            return XCTFail("sequence 對上就該送出，實際: \(freshRun.outcome)")
        }
        XCTAssertEqual(action, .discard)
        XCTAssertEqual(sends, 1)
    }

    /// provenance 未知（nil）時**放行**，不是全擋。strict 等號版本會在 nil 時擋掉，
    /// 造成「整局不自動打」的 live regression——這條測試鎖住不再退回那個行為（p5 #1）。
    func testProceedAllowsWhenRecommendationProvenanceIsUnknown() async {
        let store = LiqiOperationStore()
        let snapshot = discardSnapshot(store)
        var sends = 0
        let sender = LiqiActionSender()
        sender.sendHandler = { _ in sends += 1; return self.ok() }

        let engine = AutoPlayEngine(
            store: store, sender: sender, timing: timing(),
            context: {
                AutoPlayEngine.Context(mode: .auto,
                                       recommendations: self.discardRecommendation,
                                       seat: 0, isSanma: false, tsumoTile: nil,
                                       recommendationsOplistSequence: nil)   // provenance 未知
            })
        _ = snapshot
        let run = await engine.runCycle()
        guard case .sent = run.outcome else {
            return XCTFail("provenance 未知不該擋，實際: \(run.outcome)")
        }
        XCTAssertEqual(sends, 1, "provenance 未知時放行，避免整局不自動打")
    }

    /// p5 #1c（Codex 復核）：手動／MCP `bot_trigger` 也要擋已知 stale——bot_trigger
    /// 可能由自動化呼叫，把屬於舊機會的推薦套到新機會同樣是不可逆錯誤。nil 仍放行。
    func testManualTriggerAlsoRejectsKnownStaleRecommendation() async {
        let store = LiqiOperationStore()
        discardSnapshot(store)
        let snapshot = discardSnapshot(store)   // sequence S >= 1
        var sends = 0
        let sender = LiqiActionSender()
        sender.sendHandler = { _ in sends += 1; return self.ok() }

        let engine = AutoPlayEngine(
            store: store, sender: sender, timing: timing(),
            context: {
                AutoPlayEngine.Context(mode: .auto,
                                       recommendations: self.discardRecommendation,
                                       seat: 0, isSanma: false, tsumoTile: nil,
                                       recommendationsOplistSequence: snapshot.sequence - 1)
            })
        let run = await engine.runManualCycle()
        XCTAssertEqual(run.outcome, .notSent(reason: "recommendations_stale"))
        XCTAssertEqual(sends, 0, "手動觸發也不該把舊推薦套到新機會")
    }

    /// `.forceHora`／`.sendPass` 是不看推薦內容的 server-authoritative 防護，
    /// **不受** sequence 閘門限制——否則漏自摸防護會被這個閘門一起關掉。
    func testForceHoraIgnoresRecommendationSequence() async {
        let store = LiqiOperationStore()
        tsumoSnapshot(store)                        // oplist 有和牌、推薦為空
        let sender = LiqiActionSender()
        sender.sendHandler = { _ in self.ok() }
        // 推薦為空、sequence 也不對（極端情況）——forceHora 仍必須送
        let engine = AutoPlayEngine(
            store: store, sender: sender, timing: timing(),
            context: {
                AutoPlayEngine.Context(mode: .auto,
                                       recommendations: [],
                                       seat: 0, isSanma: false, tsumoTile: nil,
                                       recommendationsOplistSequence: 999_999)
            })
        let run = await engine.runCycle()
        XCTAssertEqual(run.outcome, .sent(action: .hora, tile: "5p", attempts: 1),
                       "forceHora 是漏自摸防護，不能被 recommendation sequence 閘門擋掉")
    }

    // MARK: - 執行位：一定歸零

    /// 舊實作用一個裸 `currentExecutionId` + `clearExecutionIfCurrent`，靠註解要求
    /// 8 條 return 路徑各自歸零；漏一條，1 秒輪詢（以 `== nil` 為前提）就**永久停用**。
    ///
    /// 現在進出執行位只有 `occupy(...)` 一個作用域（`defer { state = .idle }`）。
    /// 這條測試把四種結束方式各走一次，每次都要求回到 `.idle`。
    func testExecutionSlotAlwaysReturnsToIdle() async {
        // ① 成功送出
        let sent = LiqiOperationStore()
        let okSender = LiqiActionSender()
        okSender.sendHandler = { _ in self.ok() }
        tsumoSnapshot(sent)
        let engineA = makeEngine(store: sent, sender: okSender)
        let runA = await engineA.runCycle()
        XCTAssertEqual(runA.outcome, .sent(action: .hora, tile: "5p", attempts: 1))
        XCTAssertEqual(engineA.state, .idle, "送出成功之後執行位必須歸零")

        // ② 一路送出失敗
        let failed = LiqiOperationStore()
        let badSender = LiqiActionSender()
        badSender.sendHandler = { _ in .failure("no_gateway") }
        tsumoSnapshot(failed)
        let engineB = makeEngine(store: failed, sender: badSender, maxAttempts: 2)
        let runB = await engineB.runCycle()
        XCTAssertEqual(runB.outcome, .sendFailed(action: .hora, attempts: 2))
        XCTAssertEqual(engineB.state, .idle, "放棄之後執行位必須歸零（殘留＝輪詢永久停用）")

        // ③ resolver 說不送（模式閘門；手動觸發才看得到）
        let surfaced = LiqiOperationStore()
        let quietSender = LiqiActionSender()
        quietSender.sendHandler = { _ in self.ok() }
        tsumoSnapshot(surfaced)
        let engineC = makeEngine(store: surfaced, sender: quietSender,
                                 mode: .recommend, recommendations: discardRecommendation)
        let runC = await engineC.runManualCycle()
        XCTAssertEqual(runC.outcome, .surfaced(.hora))
        XCTAssertEqual(engineC.state, .idle)

        // ④ 閘門直接擋下（連執行位都不該碰）
        let skipped = LiqiOperationStore()
        let engineD = makeEngine(store: skipped, sender: LiqiActionSender(), mode: .off)
        let runD = await engineD.runCycle()
        XCTAssertEqual(runD.outcome, .skipped(.notAutoMode))
        XCTAssertEqual(engineD.state, .idle)
    }

    // MARK: - TOCTOU：決策綁在閘門看到的那一批 oplist

    /// 舊實作在閘門讀一次 `store.pending`、延遲之後**再讀一次**才交給 resolver。
    /// 中間換批的話，「因為 A 批而觸發」的動作會落在 B 批上——而 `isStillValid`
    /// 比對的是它自己剛讀的那一份，補救不到。
    ///
    /// 現在同一份 snapshot 一路傳到 resolver 與 executor，換批只能放棄。
    func testDecisionStaysBoundToTheSnapshotTheGateSaw() async {
        let store = LiqiOperationStore()
        let sender = LiqiActionSender()
        var sends = 0
        sender.sendHandler = { _ in
            sends += 1
            // 第一次送出失敗，而且在重試之前對局往前走了一批（新的 oplist 到達）
            if sends == 1 {
                store.record(seat: 0,
                             operations: [LiqiOperation(type: .discard)],
                             contextTile: "9p",
                             source: "ActionDealTile")
            }
            return .failure("no_gateway")
        }

        let first = tsumoSnapshot(store)
        let engine = makeEngine(store: store, sender: sender, maxAttempts: 5)
        let run = await engine.runCycle()

        XCTAssertEqual(sends, 1, "換批之後不可以再送一次——那等於替下一個決策做主")
        XCTAssertEqual(run.outcome, .notSent(reason: "stale_oplist"))
        XCTAssertTrue(run.log.contains { $0.contains("oplist 已更新") })
        XCTAssertNotEqual(store.pending?.sequence, first.sequence)
        XCTAssertNotNil(store.pending, "新到的那批要留給下一輪，不能被這次決策消化")
    }

    // MARK: - 去抖

    /// 同一個推薦在窗口內只觸發一次（窗口 = 動作延遲 + 0.5 秒）。
    ///
    /// 這份狀態原本由「1 秒輪詢」與「推薦更新」兩個觸發源共用，而兩者一個經閘門、
    /// 一個不經，時序耦合到無從單測。現在只有一條路。
    func testDebounceBlocksTheSameRecommendationWithinTheWindow() async {
        let store = LiqiOperationStore()
        let sender = LiqiActionSender()
        var sends = 0
        sender.sendHandler = { _ in
            sends += 1
            return .failure("no_gateway")   // 失敗才會保留 oplist，第二輪才有東西可擋
        }
        store.record(seat: 0,
                     operations: [LiqiOperation(type: .discard)],
                     contextTile: "3s",
                     source: "ActionDealTile")

        let now = Date()
        let engine = makeEngine(store: store, sender: sender,
                                recommendations: discardRecommendation, maxAttempts: 1)

        let first = await engine.runCycle(now: now)
        XCTAssertEqual(first.outcome, .sendFailed(action: .discard, attempts: 1))
        XCTAssertEqual(sends, 1)

        let second = await engine.runCycle(now: now)
        XCTAssertEqual(second.outcome, .notSent(reason: "debounced"))
        XCTAssertEqual(sends, 1, "窗口內同一個推薦不可以再送一次")

        // 切模式是明確的使用者意圖，不該被「剛才才觸發過」擋住
        engine.modeDidChange()
        let third = await engine.runCycle(now: now)
        XCTAssertEqual(third.outcome, .sendFailed(action: .discard, attempts: 1))
        XCTAssertEqual(sends, 2)
    }

    // MARK: - 延遲 stepper 的讀取端（p2-6）

    /// 引擎必須把 `Context.actionDelayScale` 讀出來、傳進延遲計算。
    ///
    /// 這正是 p1-3 抓到那批假控制的根因：stepper 寫得進值卻**沒有任何讀取端**。
    /// seam 帶著 scale，這條測試證明「引擎確實從 context 取了那個值並往下傳」——
    /// 換句話說，UI 上調 stepper 不會像從前一樣石沉大海。
    func testEngineThreadsContextDelayScaleIntoTheDelaySeam() async {
        let store = LiqiOperationStore()
        store.record(seat: 0,
                     operations: [LiqiOperation(type: .discard)],
                     contextTile: "1m",
                     source: "ActionDealTile")
        let sender = LiqiActionSender()
        sender.sendHandler = { _ in self.ok() }

        final class Box { var scale: Double = -1 }
        let box = Box()

        var t = timing()
        t.actionDelay = { _, scale, _ in box.scale = scale; return 0 }

        let engine = AutoPlayEngine(
            store: store, sender: sender, timing: t,
            context: {
                AutoPlayEngine.Context(mode: .auto,
                                       recommendations: self.discardRecommendation,
                                       seat: 0,
                                       isSanma: false,
                                       tsumoTile: nil,
                                       actionDelayScale: 2.5,
                                       recommendationsOplistSequence: store.pending?.sequence)
            })

        let run = await engine.runCycle()

        guard case .sent(let action, _, _) = run.outcome else {
            return XCTFail("應該走到 .proceed 並送出，實際: \(run.outcome)")
        }
        XCTAssertEqual(action, .discard)
        XCTAssertEqual(box.scale, 2.5, accuracy: 1e-9,
                       "引擎沒有把 stepper 的係數讀出來傳給延遲計算——又變回假控制")
    }

    // MARK: - 手動觸發（不經閘門，三道自己擋）

    func testManualTriggerFailsClosedOnSanma() async {
        let store = LiqiOperationStore()
        let sender = LiqiActionSender()
        var sends = 0
        sender.sendHandler = { _ in
            sends += 1
            return self.ok()
        }
        discardSnapshot(store)

        let engine = makeEngine(store: store, sender: sender,
                                recommendations: discardRecommendation, isSanma: true)
        let run = await engine.runManualCycle()

        XCTAssertEqual(run.outcome, .notSent(reason: "sanma_unsupported"),
                       "內建模型只有四麻一份；手動觸發不經閘門，得自己擋")
        XCTAssertEqual(sends, 0)
        XCTAssertNotNil(store.pending)
    }

    /// 三麻引擎（本地 Akagi 三麻）算的那一手：手動觸發放行
    func testManualTriggerSendsOnSanmaWhenDecisionIsSanmaCapable() async {
        let store = LiqiOperationStore()
        let sender = LiqiActionSender()
        var sends = 0
        sender.sendHandler = { _ in
            sends += 1
            return self.ok()
        }
        discardSnapshot(store)

        let engine = makeEngine(store: store, sender: sender,
                                recommendations: discardRecommendation,
                                isSanma: true, sanmaCapableDecision: true)
        let run = await engine.runManualCycle()

        guard case .sent = run.outcome else {
            return XCTFail("三麻引擎的決策應放行，實際: \(run.outcome)")
        }
        XCTAssertEqual(sends, 1)
    }

    func testManualTriggerWithoutOplistDoesNotSchedule() async {
        let store = LiqiOperationStore()
        let sender = LiqiActionSender()
        var sends = 0
        sender.sendHandler = { _ in
            sends += 1
            return self.ok()
        }

        let engine = makeEngine(store: store, sender: sender,
                                recommendations: discardRecommendation)
        let run = await engine.runManualCycle()

        XCTAssertEqual(run.outcome, .notSent(reason: "no_oplist"),
                       "合法性的權威在 oplist，沒有它就沒有伺服器授權")
        XCTAssertEqual(sends, 0)
    }

    // MARK: - 迴圈（取代 Timer 的那一個 Task）

    /// 沒有 `Timer`、沒有 `asyncAfter`：輪詢是同一個 Task 迴圈裡的 `Task.sleep`。
    ///
    /// 這條測試只證明「迴圈真的會自己動起來並收工」，不證明 1 秒節奏——
    /// 節奏是 live soak 的事（未驗證）。
    func testLoopDrivesACycleWithoutAnyTimer() async {
        let store = LiqiOperationStore()
        let sender = LiqiActionSender()
        var sends = 0
        sender.sendHandler = { _ in
            sends += 1
            return self.ok()
        }
        tsumoSnapshot(store)

        let engine = makeEngine(store: store, sender: sender, poll: 0.01)
        engine.start()

        let deadline = Date().addingTimeInterval(3)
        while sends == 0, Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        engine.stop()

        XCTAssertEqual(sends, 1, "迴圈要自己跑出一輪並送出和牌")
        XCTAssertNil(store.pending, "送出成功才消化 oplist")
        XCTAssertEqual(engine.state, .idle)
    }

    /// `stop()` 之後迴圈不再送任何東西（App 收掉／測試結束都靠它）
    func testStopEndsTheLoop() async {
        let store = LiqiOperationStore()
        let sender = LiqiActionSender()
        var sends = 0
        sender.sendHandler = { _ in
            sends += 1
            return .failure("no_gateway")   // 一直失敗 → oplist 一直在 → 迴圈一直有事做
        }
        tsumoSnapshot(store)

        let engine = makeEngine(store: store, sender: sender, maxAttempts: 1, poll: 0.01)
        engine.start()
        let deadline = Date().addingTimeInterval(3)
        while sends == 0, Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        engine.stop()

        let afterStop = sends
        try? await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(sends, afterStop, "stop() 之後不可以再送出任何 request")
    }

    // MARK: - 停滯回報（`onStallChanged`）

    /// 引擎所有的失敗與略過原本只走 log，而 `finish` 對同一個原因只印一行
    /// ——故障越持久，log 裡的痕跡越少。同時側欄綠點讀的是推論層狀態，照樣亮著。
    /// 這條通道是「該動而沒動」唯一能上畫面的路。
    @MainActor
    func testStallIsReportedAfterConsecutiveTicksWithPendingOplist() async {
        let store = LiqiOperationStore()
        let sender = LiqiActionSender()
        sender.sendHandler = { _ in LiqiRawSendResult(success: false, detail: "no channel") }

        var reported: [AutoPlayStall?] = []
        let engine = AutoPlayEngine(
            store: store, sender: sender, timing: timing(maxAttempts: 1),
            context: {
                AutoPlayEngine.Context(mode: .auto,
                                       recommendations: [],
                                       seat: 0, isSanma: false, tsumoTile: nil,
                                       recommendationsOplistSequence: nil)
            },
            onStallChanged: { reported.append($0) })

        // 伺服器給了打牌機會（不是和牌，所以不會走 forceHora），但模型沒有推薦，
        // 而且已經過了寬限期 → 每一拍都「有機會卻沒送出」。
        store.record(seat: 0,
                     operations: [LiqiOperation(type: .discard)],
                     timeFixed: 300_000, contextTile: "5p", source: "test")

        let afterGrace = Date().addingTimeInterval(timing().callPassGrace + 1)   // 讓寬限期已過（now 往後推）
        for _ in 0..<5 { _ = await engine.runCycle(now: afterGrace) }

        let stalls = reported.compactMap { $0 }
        XCTAssertFalse(stalls.isEmpty, "連續沒送出必須回報停滯")
        XCTAssertGreaterThanOrEqual(stalls.first?.consecutiveTicks ?? 0, 4,
                                    "門檻要在 callPassGrace 之上，不能一拍就叫")
        XCTAssertEqual(stalls.last?.sinceSequence, store.pending?.sequence)
    }

    func testStallTicksAndWarningDoNotFollowTheNextDecisionIntoItsGracePeriod() async {
        let store = LiqiOperationStore()
        var alerts: [AutoPlayStall?] = []
        let engine = AutoPlayEngine(store: store, sender: LiqiActionSender(), timing: timing(),
                                    context: { .init(mode: .auto) },
                                    onStallChanged: { alerts.append($0) })
        let late = Date().addingTimeInterval(30)
        for _ in 0..<5 {
            discardSnapshot(store)
            _ = await engine.runCycle(now: late)
        }
        XCTAssertTrue(alerts.isEmpty)
        for _ in 0..<3 { _ = await engine.runCycle(now: late) }
        XCTAssertEqual(alerts.last??.sinceSequence, store.pending?.sequence)
        let new = discardSnapshot(store)
        _ = await engine.runCycle(now: new.capturedAt)
        XCTAssertEqual(alerts.count, 2)
        XCTAssertNil(alerts.last ?? nil)
    }

    /// 沒有決策機會時不算停滯——那多半只是還沒輪到自己，一直亮警告會變成雜訊。
    @MainActor
    func testNoStallWhenThereIsNoPendingOplist() async {
        let store = LiqiOperationStore()
        let sender = LiqiActionSender()

        var reported: [AutoPlayStall?] = []
        let engine = AutoPlayEngine(
            store: store, sender: sender, timing: timing(),
            context: {
                AutoPlayEngine.Context(mode: .auto, recommendations: [],
                                       seat: 0, isSanma: false, tsumoTile: nil,
                                       recommendationsOplistSequence: nil)
            },
            onStallChanged: { reported.append($0) })

        for _ in 0..<8 { _ = await engine.runCycle() }

        XCTAssertTrue(reported.compactMap { $0 }.isEmpty,
                      "沒有 oplist 就不是停滯（還沒輪到自己）")
    }

    /// 送出成功要把停滯清掉，否則警告會一直掛著。
    @MainActor
    func testSuccessfulSendClearsStall() async {
        let store = LiqiOperationStore()
        let sender = LiqiActionSender()
        var failNext = true
        sender.sendHandler = { _ in
            failNext ? LiqiRawSendResult(success: false, detail: "no channel")
                     : LiqiRawSendResult(success: true, detail: "socket=0 bytes=26")
        }

        var reported: [AutoPlayStall?] = []
        let engine = AutoPlayEngine(
            store: store, sender: sender, timing: timing(maxAttempts: 1),
            context: {
                AutoPlayEngine.Context(mode: .auto,
                                       recommendations: [Recommendation(tile: "5p", probability: 0.9,
                                                                        actionType: .discard)],
                                       seat: 0, isSanma: false, tsumoTile: nil,
                                       recommendationsOplistSequence: store.pending?.sequence)
            },
            onStallChanged: { reported.append($0) })

        store.record(seat: 0, operations: [LiqiOperation(type: .discard)],
                     timeFixed: 300_000, contextTile: "5p", source: "test")

        let start = Date()
        for _ in 0..<5 { _ = await engine.runCycle(now: start) }
        XCTAssertFalse(reported.compactMap { $0 }.isEmpty, "先要真的進入停滯")

        // 送出成功那一拍要避開去抖：同一個「動作＋牌」在 window 內只准觸發一次，
        // 而上面連跑五拍已經把它用掉了。推進時間讓 window 過期，測的才是
        // 「送出成功會不會清掉停滯」而不是「去抖有沒有擋住」。
        failNext = false
        _ = await engine.runCycle(now: start.addingTimeInterval(30))

        XCTAssertNil(reported.last ?? nil,
                     "送出成功之後必須回報「停滯結束」（nil），實際：\(String(describing: reported.last))")
    }

    // MARK: - P3 自動打牌修補

    /// C7：三麻（非雲端決策）伺服器授權的和牌照送，輪詢與手動兩條路都是
    func testSanmaLocalDecisionStillSendsHora() async {
        let store = LiqiOperationStore()
        let sender = LiqiActionSender()
        var sends = 0
        sender.sendHandler = { _ in sends += 1; return self.ok() }
        tsumoSnapshot(store)

        let polled = await makeEngine(store: store, sender: sender, isSanma: true).runCycle()
        guard case .sent(let action, _, _) = polled.outcome else {
            return XCTFail("三麻和牌不得被擋，實際: \(polled.outcome)")
        }
        XCTAssertEqual(action, .hora)
        XCTAssertEqual(sends, 1)

        tsumoSnapshot(store)
        let manual = await makeEngine(store: store, sender: sender,
                                      recommendations: discardRecommendation, isSanma: true)
            .runManualCycle()
        guard case .sent(let manualAction, _, _) = manual.outcome else {
            return XCTFail("手動觸發的三麻和牌不得被擋，實際: \(manual.outcome)")
        }
        XCTAssertEqual(manualAction, .hora)
    }

    /// CR#7：手動觸發在推薦為空時，伺服器授權的和牌照送（四麻、三麻都是）；沒有和牌仍不送
    func testManualTriggerSendsHoraWithoutRecommendation() async {
        for sanma in [false, true] {
            let store = LiqiOperationStore()
            let sender = LiqiActionSender()
            var sends = 0
            sender.sendHandler = { _ in sends += 1; return self.ok() }
            tsumoSnapshot(store)

            let run = await makeEngine(store: store, sender: sender, isSanma: sanma).runManualCycle()
            guard case .sent(let action, _, _) = run.outcome else {
                return XCTFail("推薦為空但有和牌，手動觸發要送和牌（sanma=\(sanma)），實際: \(run.outcome)")
            }
            XCTAssertEqual(action, .hora)
            XCTAssertEqual(sends, 1)
        }

        let store = LiqiOperationStore()
        let sender = LiqiActionSender()
        sender.sendHandler = { _ in self.ok() }
        discardSnapshot(store)
        let run = await makeEngine(store: store, sender: sender).runManualCycle()
        XCTAssertEqual(run.outcome, .notSent(reason: "no_recommendation"))
    }

    /// C6：引擎要把伺服器的時限（毫秒）換成秒傳給延遲計算——單位錯或沒傳都會讓上限失效
    func testEngineThreadsServerDeadlineInSecondsIntoTheDelaySeam() async {
        let store = LiqiOperationStore()
        store.record(seat: 0,
                     operations: [LiqiOperation(type: .discard)],
                     timeAdd: 20_000, timeFixed: 5_000,
                     contextTile: "1m", source: "ActionDealTile")
        let sender = LiqiActionSender()
        sender.sendHandler = { _ in self.ok() }

        final class Box { var deadline: TimeInterval = -1 }
        let box = Box()
        var t = timing()
        t.actionDelay = { _, _, deadline in box.deadline = deadline; return 0 }

        let engine = AutoPlayEngine(
            store: store, sender: sender, timing: t,
            context: {
                AutoPlayEngine.Context(mode: .auto, recommendations: self.discardRecommendation,
                                       seat: 0, isSanma: false, tsumoTile: nil,
                                       recommendationsOplistSequence: store.pending?.sequence)
            })

        _ = await engine.runCycle(now: store.pending?.capturedAt)

        XCTAssertEqual(box.deadline, 25, accuracy: 1e-9, "timeFixed 5000ms + timeAdd 20000ms = 25 秒")
    }

    /// CR#5：副露寬限期不得超過視窗本身——段位場固定 5 秒，等 8 秒等於每次都逾時
    func testCallPassGraceShrinksToShortWindows() async {
        func outcome(timeFixed: UInt32, after seconds: TimeInterval) async -> AutoPlayCycleOutcome {
            let store = LiqiOperationStore()
            let sender = LiqiActionSender()
            sender.sendHandler = { _ in self.ok() }
            store.record(seat: 0, operations: [LiqiOperation(type: .pon)],
                         timeFixed: timeFixed, contextTile: "5p", source: "test")
            let run = await makeEngine(store: store, sender: sender)
                .runCycle(now: Date().addingTimeInterval(seconds))
            return run.outcome
        }

        let shortWindow = await outcome(timeFixed: 5_000, after: 4.5)
        XCTAssertEqual(shortWindow, .passed(attempts: 1, handled: true),
                       "5 秒視窗的寬限期是 4 秒，4.5 秒時該送過")
        let longWindow = await outcome(timeFixed: 300_000, after: 4.5)
        XCTAssertEqual(longWindow, .skipped(.awaitingInference), "長視窗維持 8 秒寬限")
        let unknownWindow = await outcome(timeFixed: 0, after: 4.5)
        XCTAssertEqual(unknownWindow, .skipped(.awaitingInference), "時限未知時用預設寬限")
    }

    /// C4：新副露視窗、推薦是舊的非空推薦——過了寬限期要送過，不能永遠停在 stale
    func testStaleRecommendationOnCallWindowEventuallyPasses() async {
        let store = LiqiOperationStore()
        let sender = LiqiActionSender()
        var sends = 0
        sender.sendHandler = { _ in sends += 1; return self.ok() }
        store.record(seat: 0, operations: [LiqiOperation(type: .discard)],
                     timeFixed: 300_000, contextTile: "5p", source: "test")
        let snapshot = store.record(seat: 0, operations: [LiqiOperation(type: .pon)],
                                    timeFixed: 300_000, contextTile: "5p", source: "test")
        let engine = AutoPlayEngine(
            store: store, sender: sender, timing: timing(),
            context: {
                AutoPlayEngine.Context(
                    mode: .auto,
                    recommendations: [Recommendation(tile: "1m", probability: 0.9,
                                                     actionType: .discard)],
                    seat: 0, isSanma: false, tsumoTile: nil,
                    recommendationsOplistSequence: snapshot.sequence - 1)
            })

        let run = await engine.runCycle(now: Date().addingTimeInterval(60))
        XCTAssertEqual(run.outcome, .passed(attempts: 1, handled: true))
        XCTAssertEqual(sends, 1)
    }

    /// C16：延遲期間被取消，不得在 sleep 提早返回後把動作送出去
    func testCancelDuringDelayDoesNotSend() async {
        let store = LiqiOperationStore()
        let sender = LiqiActionSender()
        var sends = 0
        sender.sendHandler = { _ in sends += 1; return self.ok() }
        discardSnapshot(store)
        var slow = timing()
        slow.actionDelay = { _, _, _ in 5 }
        let engine = AutoPlayEngine(
            store: store, sender: sender, timing: slow,
            context: {
                AutoPlayEngine.Context(mode: .auto, recommendations: self.discardRecommendation,
                                       seat: 0, isSanma: false, tsumoTile: nil,
                                       recommendationsOplistSequence: store.pending?.sequence)
            })

        let task = Task { await engine.runCycle() }
        try? await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()
        let run = await task.value

        XCTAssertEqual(run.outcome, .notSent(reason: "cancelled"))
        XCTAssertEqual(sends, 0)
        XCTAssertNotNil(store.pending, "沒送出就不能消化 oplist")
    }

    /// C14：和牌重試用盡立刻走停滯通道，不等 4 拍
    func testHoraRetriesExhaustedReportsStallImmediately() async {
        let store = LiqiOperationStore()
        let sender = LiqiActionSender()
        sender.sendHandler = { _ in LiqiRawSendResult(success: false, detail: "no channel") }
        tsumoSnapshot(store)
        var reported: [AutoPlayStall?] = []
        let engine = AutoPlayEngine(
            store: store, sender: sender, timing: timing(maxAttempts: 3),
            context: {
                AutoPlayEngine.Context(mode: .auto, recommendations: [],
                                       seat: 0, isSanma: false, tsumoTile: nil,
                                       recommendationsOplistSequence: nil)
            },
            onStallChanged: { reported.append($0) })

        let run = await engine.runCycle()

        XCTAssertEqual(run.outcome, .sendFailed(action: .hora, attempts: 3))
        let stall = reported.compactMap { $0 }.last
        XCTAssertEqual(stall?.consecutiveTicks, 1, "第一拍就要出聲")
        XCTAssertTrue(stall?.reason.contains("手動操作") == true, "訊息要叫人手動操作: \(String(describing: stall))")
    }

    /// C17：推薦／關閉模式不累計停滯；自動模式顯示實際經過秒數
    func testStallOnlyInAutoModeAndReportsElapsedSeconds() async {
        func runCycles(mode: AutoPlayMode) async -> [AutoPlayStall] {
            let store = LiqiOperationStore()
            let sender = LiqiActionSender()
            var reported: [AutoPlayStall?] = []
            var t = timing(maxAttempts: 1)
            var capturedAt = Date()
            // 報出停滯時已是 oplist 到達後 8 秒；秒數要從 oplist 到達起算，不是從第一個計入的拍
            t.clock = { capturedAt.addingTimeInterval(8) }
            let engine = AutoPlayEngine(
                store: store, sender: sender, timing: t,
                context: {
                    AutoPlayEngine.Context(mode: mode, recommendations: [],
                                           seat: 0, isSanma: false, tsumoTile: nil,
                                           recommendationsOplistSequence: nil)
                },
                onStallChanged: { reported.append($0) })
            store.record(seat: 0, operations: [LiqiOperation(type: .discard)],
                         timeFixed: 300_000, contextTile: "5p", source: "test")
            capturedAt = store.pending!.capturedAt
            for _ in 0..<6 { _ = await engine.runCycle(now: Date().addingTimeInterval(timing().callPassGrace + 1)) }
            return reported.compactMap { $0 }
        }

        for mode in [AutoPlayMode.off, .recommend] {
            let stalls = await runCycles(mode: mode)
            XCTAssertTrue(stalls.isEmpty, "\(mode.rawValue) 不會自動送，不該報停滯")
        }
        let stalls = await runCycles(mode: .auto)
        XCTAssertEqual(stalls.first?.consecutiveTicks, 4)
        XCTAssertEqual(stalls.first?.elapsedSeconds, 8, "從 oplist 到達起算，不是從第一個計入的拍")
    }

    /// C18：「過」送出失敗用盡的紀錄要如實寫失敗
    func testPassGiveUpIsLoggedAsFailure() async {
        let store = LiqiOperationStore()
        let sender = LiqiActionSender()
        sender.sendHandler = { _ in LiqiRawSendResult(success: false, detail: "no channel") }
        store.record(seat: 0, operations: [LiqiOperation(type: .pon)],
                     timeFixed: 300_000, contextTile: "5p", source: "test")
        let engine = AutoPlayEngine(
            store: store, sender: sender, timing: timing(maxAttempts: 2),
            context: {
                AutoPlayEngine.Context(
                    mode: .auto,
                    recommendations: [Recommendation(tile: "none", probability: 0.9, actionType: .none)],
                    seat: 0, isSanma: false, tsumoTile: nil,
                    recommendationsOplistSequence: store.pending?.sequence)
            })

        let run = await engine.runCycle()

        XCTAssertEqual(run.outcome, .sendFailed(action: .none, attempts: 2))
        XCTAssertFalse(run.log.contains { $0.contains("Pass 已發送") })
        XCTAssertTrue(run.log.contains { $0.contains("Pass 送出失敗") })
    }

    /// 主動送「過」每輪上限看 `passAttempts`，不是 `maxAttempts`（夾具刻意讓兩者不同）
    func testPassAttemptsPerCycleUseOwnLimit() async {
        let store = LiqiOperationStore()
        let sender = LiqiActionSender()
        var sends = 0
        sender.sendHandler = { _ in sends += 1; return .failure("no channel") }
        ponSnapshot(store)
        let afterGrace = store.pending!.capturedAt.addingTimeInterval(timing().callPassGrace + 1)
        var t = timing(maxAttempts: 15)
        t.passAttempts = 3
        t.clock = { afterGrace }
        let engine = AutoPlayEngine(
            store: store, sender: sender, timing: t,
            context: {
                AutoPlayEngine.Context(mode: .auto, recommendations: [], seat: 0,
                                       isSanma: false, tsumoTile: nil,
                                       recommendationsOplistSequence: store.pending?.sequence)
            })

        let run = await engine.runCycle()

        XCTAssertEqual(run.outcome, .passed(attempts: 3, handled: false))
        XCTAssertEqual(sends, 3, "一輪內恰送 passAttempts 次")
    }

    // MARK: - K1：跨輪退避與斷線（live 房 30887：拔北 5 分鐘重送 1246 次）

    private func backoffEngine(store: LiqiOperationStore,
                               sender: LiqiActionSender,
                               recommendations: [Recommendation],
                               clock: @escaping () -> Date,
                               maxAttempts: Int = 15,
                               cap: TimeInterval = 30,
                               onStall: @escaping (AutoPlayStall?) -> Void = { _ in }) -> AutoPlayEngine {
        var t = timing(maxAttempts: maxAttempts)
        t.failureBackoff = 2
        t.failureBackoffCap = cap
        t.clock = clock
        return AutoPlayEngine(
            store: store, sender: sender, timing: t,
            context: {
                AutoPlayEngine.Context(mode: .auto, recommendations: recommendations,
                                       seat: 0, isSanma: false, tsumoTile: "N",
                                       recommendationsOplistSequence: store.pending?.sequence)
            },
            onStallChanged: onStall)
    }

    private func babeiSnapshot(_ store: LiqiOperationStore) {
        store.record(seat: 0, operations: [LiqiOperation(type: .babei)],
                     timeFixed: 300_000, contextTile: "4z", source: "test")
    }

    /// 送出通道不存在：本輪立刻停手、停滯立刻上畫面、退避期間一個 byte 都不送；
    /// 重連後的新 oplist 立刻恢復，送出成功清掉停滯。
    func testOfflineStopsRetryingFlagsStallAndResumesOnNewOplist() async {
        let store = LiqiOperationStore()
        let sender = LiqiActionSender()
        var sends = 0
        var online = false
        sender.sendHandler = { _ in
            sends += 1
            return online ? self.ok() : .failure("no_open_majsoul_connection")
        }
        var now = Date()
        var reported: [AutoPlayStall?] = []
        let engine = backoffEngine(
            store: store, sender: sender,
            recommendations: [Recommendation(tile: "kita", probability: 0.99, actionType: .kita)],
            clock: { now }, onStall: { reported.append($0) })
        babeiSnapshot(store)

        let first = await engine.runCycle(now: now)
        XCTAssertEqual(first.outcome, .sendFailed(action: .kita, attempts: 1))
        XCTAssertEqual(sends, 1, "沒有連線就不在本輪重送")
        XCTAssertEqual(reported.last??.reason, "no_open_majsoul_connection")
        XCTAssertEqual(reported.last??.consecutiveTicks, 1, "斷線不等 4 拍門檻")

        for _ in 0..<3 {
            now += 0.6
            let blocked = await engine.runCycle(now: now)
            XCTAssertEqual(blocked.outcome, .notSent(reason: "backoff"))
        }
        XCTAssertEqual(sends, 1, "退避期間不送")
        XCTAssertEqual(reported.last??.reason, "no_open_majsoul_connection", "退避期間停滯照亮")

        now += 0.3   // 2.1 秒：第一段退避（2 秒）到期，探一次
        _ = await engine.runCycle(now: now)
        XCTAssertEqual(sends, 2)
        now += 3.9   // 第二段退避加倍成 4 秒
        let doubled = await engine.runCycle(now: now)
        XCTAssertEqual(doubled.outcome, .notSent(reason: "backoff"))
        XCTAssertEqual(sends, 2)

        online = true
        babeiSnapshot(store)   // 重連後 resync 帶來新的一批 oplist
        let resumed = await engine.runCycle(now: now)
        XCTAssertEqual(resumed.outcome, .sent(action: .kita, tile: "kita", attempts: 1))
        XCTAssertEqual(sends, 3)
        XCTAssertEqual(reported.last, .some(nil), "送出成功要清掉停滯")
    }

    /// 非斷線的失敗（例如受理但沒回音）：本輪照舊重試，跨輪退避加倍到上限
    func testFailedCycleBacksOffDoublingUpToCap() async {
        let store = LiqiOperationStore()
        let sender = LiqiActionSender()
        var sends = 0
        sender.sendHandler = { _ in sends += 1; return .failure("no channel") }
        var now = Date()
        var reported: [AutoPlayStall?] = []
        let engine = backoffEngine(store: store, sender: sender,
                                   recommendations: discardRecommendation,
                                   clock: { now }, maxAttempts: 2, cap: 5,
                                   onStall: { reported.append($0) })
        discardSnapshot(store)

        let first = await engine.runCycle(now: now)
        XCTAssertEqual(first.outcome, .sendFailed(action: .discard, attempts: 2))
        XCTAssertEqual(sends, 2)
        XCTAssertTrue(first.log.contains { $0.contains("2 秒後再試") }, "退避要留下痕跡")
        XCTAssertTrue(reported.compactMap { $0 }.isEmpty, "非斷線失敗照 4 拍門檻，不立刻報停滯")

        var expectedSends = 2
        for delay in [2.0, 4.0, 5.0, 5.0] {
            now += delay - 0.1
            let blocked = await engine.runCycle(now: now)
            XCTAssertEqual(blocked.outcome, .notSent(reason: "backoff"), "退避 \(delay) 秒內")
            XCTAssertEqual(sends, expectedSends)
            now += 0.2
            _ = await engine.runCycle(now: now)
            expectedSends += 2
            XCTAssertEqual(sends, expectedSends, "退避 \(delay) 秒到期要再試一輪")
        }
    }

    /// 和牌例外：伺服器拒絕之類的失敗不退避（漏和不可逆）；斷線時本輪仍重送，
    /// 用完才退避。
    func testHoraBacksOffOnlyWhenOffline() async {
        for (detail, nextOutcomeIsBackoff) in [("no channel", false), ("no_open_majsoul_connection", true)] {
            let store = LiqiOperationStore()
            let sender = LiqiActionSender()
            var sends = 0
            sender.sendHandler = { _ in sends += 1; return .failure(detail) }
            let now = Date()
            let engine = backoffEngine(store: store, sender: sender, recommendations: [],
                                       clock: { now }, maxAttempts: 2)
            tsumoSnapshot(store)

            let first = await engine.runCycle(now: now)
            XCTAssertEqual(first.outcome, .sendFailed(action: .hora, attempts: 2), detail)
            XCTAssertEqual(sends, 2, "\(detail)：和牌在本輪要重送")

            let next = await engine.runCycle(now: now)
            if nextOutcomeIsBackoff {
                XCTAssertEqual(next.outcome, .notSent(reason: "backoff"), detail)
                XCTAssertEqual(sends, 2)
            } else {
                XCTAssertEqual(next.outcome, .sendFailed(action: .hora, attempts: 2), detail)
                XCTAssertEqual(sends, 4)
            }
        }
    }

    // MARK: - 「過」送不出去：停滯與跨輪退避（BT-01／BT-02）

    private func ponSnapshot(_ store: LiqiOperationStore) {
        store.record(seat: 0, operations: [LiqiOperation(type: .pon)],
                     timeFixed: 300_000, contextTile: "5p", source: "test")
    }

    /// BT-18：只注入 clock、不傳 now，副露寬限期也跟著同一條時間軸走
    func testCallPassGraceFollowsInjectedClockWhenNowIsOmitted() async {
        let store = LiqiOperationStore()
        let sender = LiqiActionSender()
        sender.sendHandler = { _ in self.ok() }
        ponSnapshot(store)
        let captured = store.pending!.capturedAt
        var clockNow = captured.addingTimeInterval(1)
        let engine = backoffEngine(store: store, sender: sender, recommendations: [],
                                   clock: { clockNow })

        let early = await engine.runCycle()
        XCTAssertEqual(early.outcome, .skipped(.awaitingInference))
        clockNow = captured.addingTimeInterval(60)
        let late = await engine.runCycle()
        XCTAssertEqual(late.outcome, .passed(attempts: 1, handled: true))
    }

    /// BT-01：`.passed(handled: false)` 不是「送出成功」，不可把停滯歸零
    func testFailedPassIsNotMistakenForASentAction() async {
        let store = LiqiOperationStore()
        let sender = LiqiActionSender()
        sender.sendHandler = { _ in .failure("no channel") }
        var reported: [AutoPlayStall?] = []
        ponSnapshot(store)
        let afterGrace = store.pending!.capturedAt.addingTimeInterval(timing().callPassGrace + 1)
        var t = timing(maxAttempts: 2)
        t.clock = { afterGrace }
        let engine = AutoPlayEngine(
            store: store, sender: sender, timing: t,
            context: {
                AutoPlayEngine.Context(mode: .auto, recommendations: [], seat: 0,
                                       isSanma: false, tsumoTile: nil,
                                       recommendationsOplistSequence: store.pending?.sequence)
            },
            onStallChanged: { reported.append($0) })

        var outcomes: [AutoPlayCycleOutcome] = []
        for _ in 0..<5 { outcomes.append(await engine.runCycle().outcome) }

        XCTAssertEqual(outcomes.first, .passed(attempts: 2, handled: false))
        let stall = reported.compactMap { $0 }.last
        XCTAssertNotNil(stall, "「過」連續送不出去必須上畫面")
        XCTAssertEqual(stall?.reason, "passFailed:2")
        XCTAssertEqual(stall?.consecutiveTicks, 5)
    }

    /// BT-01 的反向鎖：「過」送出成功就清掉停滯
    func testSuccessfulPassClearsStall() async {
        let store = LiqiOperationStore()
        let sender = LiqiActionSender()
        var online = false
        sender.sendHandler = { _ in online ? self.ok() : .failure("no channel") }
        var reported: [AutoPlayStall?] = []
        ponSnapshot(store)
        let afterGrace = store.pending!.capturedAt.addingTimeInterval(timing().callPassGrace + 1)
        var t = timing(maxAttempts: 1)
        t.clock = { afterGrace }
        let engine = AutoPlayEngine(
            store: store, sender: sender, timing: t,
            context: {
                AutoPlayEngine.Context(mode: .auto, recommendations: [], seat: 0,
                                       isSanma: false, tsumoTile: nil,
                                       recommendationsOplistSequence: store.pending?.sequence)
            },
            onStallChanged: { reported.append($0) })

        for _ in 0..<4 { _ = await engine.runCycle() }
        XCTAssertNotNil(reported.compactMap { $0 }.last)
        online = true
        let run = await engine.runCycle()

        XCTAssertEqual(run.outcome, .passed(attempts: 1, handled: true))
        XCTAssertEqual(reported.last, .some(nil))
    }

    /// BT-02：「過」送不出去也走跨輪退避；斷線時停滯立刻上畫面
    func testFailedPassBacksOffAcrossCyclesAndFlagsOffline() async {
        for (detail, offline) in [("no_open_majsoul_connection", true), ("no channel", false)] {
            let store = LiqiOperationStore()
            let sender = LiqiActionSender()
            var sends = 0
            sender.sendHandler = { _ in sends += 1; return .failure(detail) }
            let base = Date()
            var clockNow = base
            var reported: [AutoPlayStall?] = []
            let engine = backoffEngine(store: store, sender: sender, recommendations: [],
                                       clock: { clockNow }, maxAttempts: 2,
                                       onStall: { reported.append($0) })
            ponSnapshot(store)
            let gateNow = base.addingTimeInterval(timing().callPassGrace + 1)

            let first = await engine.runCycle(now: gateNow)
            let perCycle = offline ? 1 : 2   // BT-02：斷線只送一次
            XCTAssertEqual(first.outcome, .passed(attempts: perCycle, handled: false), detail)
            XCTAssertEqual(sends, perCycle, detail)
            if offline {
                XCTAssertEqual(reported.compactMap { $0 }.last?.reason, "no_open_majsoul_connection")
                XCTAssertEqual(reported.compactMap { $0 }.last?.consecutiveTicks, 1, "斷線不等 4 拍門檻")
            }

            clockNow = base.addingTimeInterval(1.9)
            let blocked = await engine.runCycle(now: gateNow)
            XCTAssertEqual(blocked.outcome, .notSent(reason: "backoff"), detail)
            XCTAssertEqual(sends, perCycle, "\(detail)：退避期間不再送")

            clockNow = base.addingTimeInterval(2.1)
            _ = await engine.runCycle(now: gateNow)
            XCTAssertEqual(sends, perCycle * 2, "\(detail)：退避到期才再試一輪")
        }
    }

    // MARK: - BT-06：「過」與其他動作同一個成功判準（同 msgId RESPONSE 且無 error）

    private func passEngine(sender: LiqiActionSender, store: LiqiOperationStore) -> AutoPlayEngine {
        var t = timing(maxAttempts: 2)
        t.actionAwaitResponseMs = 300
        return AutoPlayEngine(
            store: store, sender: sender, timing: t,
            context: {
                AutoPlayEngine.Context(mode: .auto, recommendations: [], seat: 0, isSanma: false,
                                       tsumoTile: nil, recommendationsOplistSequence: store.pending?.sequence)
            })
    }

    private func responding(hasError: Bool) -> LiqiActionSender {
        let sender = LiqiActionSender()
        sender.sendHandler = { base64 in
            if let data = Data(base64Encoded: base64), data.count >= 3 {
                let msgId = Int(data[1]) | (Int(data[2]) << 8)
                let fields: [String: Any] = hasError ? ["field1": Data([0x08, 0xEC, 0x07])] : [:]
                LiqiResponseStore.shared.recordResponse(
                    msgId: msgId, method: ".lq.FastTest.inputChiPengGang", fields: fields)
            }
            return self.ok()
        }
        return sender
    }

    func testPassRejectedByServerIsNotHandled() async {
        LiqiResponseStore.shared.reset()
        let store = LiqiOperationStore()
        ponSnapshot(store)
        let engine = passEngine(sender: responding(hasError: true), store: store)

        let cycle = await engine.runCycle(now: Date().addingTimeInterval(timing().callPassGrace + 1))

        XCTAssertEqual(cycle.outcome, .passed(attempts: 2, handled: false))
        XCTAssertNotNil(store.pending, "伺服器拒絕就保留 oplist")
        LiqiResponseStore.shared.reset()
    }

    func testPassAcceptedByServerIsHandled() async {
        LiqiResponseStore.shared.reset()
        let store = LiqiOperationStore()
        ponSnapshot(store)
        let engine = passEngine(sender: responding(hasError: false), store: store)

        let cycle = await engine.runCycle(now: Date().addingTimeInterval(timing().callPassGrace + 1))

        XCTAssertEqual(cycle.outcome, .passed(attempts: 1, handled: true))
        XCTAssertNil(store.pending)
        LiqiResponseStore.shared.reset()
    }
}

// MARK: - 結構鎖（p3-2 的驗收條件之一）

/// 「組裝點內無 Timer／asyncAfter 殘留」是結構性約束，型別系統看不見。
///
/// p3-4：掃描對象從 `ViewModels/WebViewModel.swift` 換成 `App/NakiRuntime.swift`
/// （view model 已刪除，自動打牌引擎的建立與轉發點搬到組裝點）。
///
/// 掃法與 `SingleGameStoreSourceTests` / `PlatformDivergenceTests` 同一套：
/// 跳過純註解行（檔案裡刻意留了說明搬走了什麼的註解），只看會被編譯的程式碼。
final class AutoPlayEngineSourceTests: XCTestCase {

    private func commandSourceRoot() throws -> URL {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // NakiTests/
            .deletingLastPathComponent()   // repo root
            .appendingPathComponent("command")
        guard FileManager.default.fileExists(atPath: root.path) else {
            throw XCTSkip("找不到原始碼目錄 \(root.path)（repo 被搬走時這個鎖失效）")
        }
        return root
    }

    private func codeLines(in file: URL) throws -> [(line: Int, text: String)] {
        let source = try String(contentsOf: file, encoding: .utf8)
        return source.split(separator: "\n", omittingEmptySubsequences: false)
            .enumerated()
            .filter { !$0.element.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .map { ($0.offset + 1, String($0.element)) }
    }

    /// 自動打牌的併發原語只剩 `AutoPlayEngine` 的那一個 Task 迴圈
    func testRuntimeHasNoTimerOrAsyncAfter() throws {
        let file = try commandSourceRoot()
            .appendingPathComponent("App/NakiRuntime.swift")
        let banned = ["Timer(", "Timer.scheduledTimer", "asyncAfter", "currentExecutionId"]

        let hits = try codeLines(in: file).filter { line in
            banned.contains { line.text.contains($0) }
        }

        XCTAssertTrue(
            hits.isEmpty,
            "輪詢與延遲已收進 `AutoPlayEngine`（單一 Task 迴圈 + Task.sleep）；實際: "
                + hits.map { "NakiRuntime.swift:\($0.line)" }.joined(separator: ", "))
    }

    /// 送出的決策順序只准有一份：組裝點不得再自己呼叫 gate／resolver／executor
    func testRuntimeDoesNotReimplementTheDecisionOrder() throws {
        let file = try commandSourceRoot()
            .appendingPathComponent("App/NakiRuntime.swift")
        let banned = ["AutoPlayGate.evaluate",
                      "AutoPlayDecisionResolver.resolve",
                      "AutoPlayActionExecutor.execute",
                      "AutoPassDispatcher.send",
                      "AutoConfirmDispatcher.send"]

        let hits = try codeLines(in: file).filter { line in
            banned.contains { line.text.contains($0) }
        }

        XCTAssertTrue(
            hits.isEmpty,
            "閘門 → resolver → executor 的順序只准存在於 `AutoPlayEngine`；實際: "
                + hits.map { "NakiRuntime.swift:\($0.line)" }.joined(separator: ", "))
    }

    /// p2-2 路線 A 的回歸鎖：Legacy path **不得**自己實作一條送出決策。
    ///
    /// 先前 `LegacyWebViewModel.triggerAutoPlayNow` 抄了一份 resolver → executor
    /// （沒有閘門、沒有重試），現在兩條 path 共用同一個 `AutoPlayEngine`，
    /// 而「Legacy 不自動送出」由 `AutoPlayAvailability.commit` 的模式收斂達成。
    func testNoSecondDecisionPathOutsideTheEngine() throws {
        let root = try commandSourceRoot()
        let banned = ["AutoPlayGate.evaluate",
                      "AutoPlayDecisionResolver.resolve",
                      "AutoPlayActionExecutor.execute",
                      "AutoPassDispatcher.send",
                      "AutoConfirmDispatcher.send"]

        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        else { return XCTFail("無法列舉 \(root.path)") }

        var hits: [String] = []
        for case let url as URL in walker where url.pathExtension == "swift" {
            let relative = url.path.replacingOccurrences(of: root.path + "/", with: "")
            guard relative != "Services/Bot/AutoPlayEngine.swift" else { continue }
            for line in try codeLines(in: url) where banned.contains(where: { line.text.contains($0) }) {
                hits.append("\(relative):\(line.line)")
            }
        }

        XCTAssertTrue(
            hits.isEmpty,
            "閘門 → resolver → executor 的順序只准存在於 `AutoPlayEngine`；實際: "
                + hits.joined(separator: ", "))
    }
}

extension AutoPlayEngineTests {
    func testMissingGameAndMissingAllSocketsBothBackOffForEveryAction() async throws {
        for reason in ["no_open_majsoul_connection", "no_game_gateway_connection"] {
            for path in ["discard","pass","hora"] {
                let store = LiqiOperationStore()
                let sender = LiqiActionSender()
                var calls = 0, alerts: [String] = []
                sender.sendHandler = { _ in
                    calls += 1
                    return NakiWebSocketScript.sendResult(from: "{\"success\":false,\"reason\":\"\(reason)\"}")
                }
                if path == "discard" { discardSnapshot(store) }
                if path == "pass" { ponSnapshot(store) }
                if path == "hora" { tsumoSnapshot(store) }
                let offer = try XCTUnwrap(store.pending)
                let clock = offer.capturedAt.addingTimeInterval(10)
                var cfg = AutoPlayEngine.Timing.live
                cfg.actionDelay = { _,_,_ in 0 }
                cfg.horaRetry = 0; cfg.passRetry = 0; cfg.retry = 0; cfg.clock = { clock }
                let rows = path == "discard" ? discardRecommendation : []
                let engine = AutoPlayEngine(store: store, sender: sender, timing: cfg, context: {
                    .init(mode: .auto, recommendations: rows, seat: 0, recommendationsOplistSequence: offer.sequence)
                }, onStallChanged: { if let value = $0 { alerts.append(value.reason) } })
                _ = await engine.runCycle()
                let first = calls
                let alerted = !alerts.isEmpty
                let result = try XCTUnwrap(sender.lastResult)
                XCTAssertEqual(result.detail, reason)
                XCTAssertTrue(result.isOffline)
                XCTAssertEqual(first, path == "hora" ? 15 : 1)
                XCTAssertTrue(alerted)
                XCTAssertEqual(store.pending?.sequence, offer.sequence)
                _ = await engine.runCycle()
                XCTAssertEqual(calls - first, 0)
                sender.sendHandler = { _ in calls += 1; return .failure(reason) }
                let new = tsumoSnapshot(store)
                XCTAssertNotEqual(new.sequence, offer.sequence)
                let was = calls
                _ = await engine.runCycle()
                XCTAssertEqual(calls - was, 15)
                engine.stop()
            }
        }
    }
    func testDelayBudgetExcludesElapsedInferenceAndDistinguishesUnknownFromExpired() async throws {
        struct Generator: RandomNumberGenerator {
            var value: UInt64 = 3649
            mutating func next() -> UInt64 {
                value ^= value << 13; value ^= value >> 7; value ^= value << 17
                return value
            }
        }
        for (fixed,extra,elapsed) in [(5000,0,-1.0),(5000,0,0.0),(5000,0,3.8),(5000,2000,3.8),(5000,0,5.1),(0,0,1.0)] {
            let store = LiqiOperationStore()
            let snap = store.record(seat: 0, operations: [.init(type: .discard), .init(type: .riichi, combination: ["1m"])],
                                    timeAdd: UInt32(extra), timeFixed: UInt32(fixed), contextTile: "1m", source: "ActionDealTile")
            let sender = LiqiActionSender()
            var deadlines: [Double] = []
            var cfg = timing(maxAttempts: 1)
            cfg.clock = { snap.capturedAt.addingTimeInterval(elapsed) }
            cfg.actionDelay = { action, _, deadline in
                XCTAssertEqual(action, .riichi)
                deadlines.append(deadline)
                return 0
            }
            sender.sendHandler = { _ in self.ok() }
            let rows = [Recommendation(tile: "1m", probability: 1, actionType: .riichi),
                        Recommendation(tile: "1m", probability: 0.9, actionType: .discard)]
            let engine = AutoPlayEngine(store: store, sender: sender, timing: cfg, context: {
                .init(mode: .auto, recommendations: rows, seat: 0, recommendationsOplistSequence: snap.sequence)
            })
            _ = await engine.runCycle()
            if fixed > 0 && elapsed >= Double(fixed + extra) / 1000 {
                XCTAssertTrue(deadlines.isEmpty, "過期的明確時限不可當作未知，不能抽樣")
                XCTAssertNil(store.pending)
                continue
            }
            XCTAssertEqual(deadlines.count, 1)
            let budget = try XCTUnwrap(deadlines.first)
            let total = Double(fixed + extra) / 1000.0
            XCTAssertEqual(budget, max(0, total - max(0, elapsed)), accuracy: 0.001)
            var g = Generator()
            let samples = (0..<512).map { _ in
                ActionDelayModel.delay(for: .riichi, tile: "1m", deadline: budget, using: &g)
            }
            let tooLong = samples.filter { $0 + elapsed > total && total > 0 }.count
            XCTAssertEqual(tooLong, 0)
        }
    }
}
