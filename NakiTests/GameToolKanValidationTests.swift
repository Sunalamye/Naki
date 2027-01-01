import XCTest

@testable import Naki

@MainActor
final class GameToolKanValidationTests: XCTestCase {

    override func setUp() {
        super.setUp()
        isolateAutoPlayDefaults()
    }

    nonisolated deinit {}

    private func context(sent: @escaping () -> Void) -> DefaultNakiMCPContext {
        let send = SendActionAction(stub: { _, _ in sent(); return .unavailable("test_spy") })
        return context(action: send)
    }

    private func context(action: SendActionAction, settings: SettingsStore = .init(),
                         passAccepted: @escaping (UInt64) -> Void = { _ in }) -> DefaultNakiMCPContext {
        DefaultNakiMCPContext(dependencies: NakiMCPDependencies(
            store: GameStore(), ui: UIState(), settings: settings,
            executeJavaScript: .unavailable, captureScreenshot: .unavailable,
            sendAction: action, passAccepted: passAccepted,
            startUnifiedMatch: StartUnifiedMatchAction(send: action),
            cancelUnifiedMatch: CancelUnifiedMatchAction(send: action),
            triggerAutoPlay: .unavailable, setAntiIdle: .unavailable,
            gameSnapshot: GameSnapshotAction(store: GameStore(), accountSource: nil),
            forceReconnect: .unavailable))
    }

    func testInvalidExplicitKanArgumentsAreRejectedWithoutSending() async {
        let cases: [[String: Any]] = [
            ["action": "kan", "kanType": "kakan2"],
            ["action": "kan", "tile": "zz"],
            ["action": "kan", "tile": ""],
        ]
        for arguments in cases {
            var sent = 0
            let tool = GameActionTool(context: context { sent += 1 })
            do {
                _ = try await tool.execute(arguments: arguments)
                XCTFail("應該回錯誤: \(arguments)")
            } catch {
                XCTAssertTrue("\(error)".contains("kanType") || "\(error)".contains("tile"), "\(error)")
            }
            XCTAssertEqual(sent, 0, "無效輸入不得送出任何動作: \(arguments)")
        }
    }

    func testOmittedKanArgumentsStillFallBackToDerivedValues() throws {
        let spec = try NakiGameAction.spec(action: "kan", arguments: [:], snapshot: nil)
        XCTAssertFalse(spec.payload.isEmpty)
        let kakan = try NakiGameAction.spec(action: "kan", arguments: ["kanType": "KAKAN", "tile": "5mr"], snapshot: nil)
        XCTAssertEqual(kakan.payload, try NakiGameAction.spec(action: "kan", arguments: ["kanType": "kakan", "tile": "5mr"], snapshot: nil).payload)
        XCTAssertNotEqual(kakan.payload, spec.payload, "KAKAN 應與預設暗槓不同")
    }

    func testJSONNullKanArgumentsAreTreatedAsOmitted() throws {
        let omitted = try NakiGameAction.spec(action: "kan", arguments: [:], snapshot: nil)
        let nulls = try NakiGameAction.spec(action: "kan", arguments: ["kanType": NSNull(), "tile": NSNull()], snapshot: nil)
        XCTAssertEqual(nulls.payload, omitted.payload)
    }
}

extension GameToolKanValidationTests {
    func testManualAcknowledgementCancelsOnlyItsOwnAutomaticAction() async throws {
        let store = LiqiOperationStore.shared
        let cache = LiqiResponseStore(allocator: LiqiMsgIdAllocator())
        defer { store.reset(); cache.reset() }
        for path in ["discard","action","verify","pon","chi","fullAuto","echo","rejected","noReply","nextBatch"] {
            store.reset(); cache.reset()
            let sender = LiqiActionSender(responses: cache)
            var sends = 0
            let isCall = path == "pon" || path == "chi"
            let kind: LiqiOperationType = path == "pon" ? .pon : path == "chi" ? .chi : .discard
            let operations = [LiqiOperation(type: kind, combination: isCall ? [kind == .chi ? "3p|4p" : "5p|5p"] : [])]
            let snapshot = store.record(seat: 0, operations: operations, timeFixed: 5000, contextTile: "5p",
                                        source: isCall ? "ActionDiscardTile" : "ActionDealTile")
            sender.sendHandler = { encoded in
                sends += 1
                guard let bytes = Data(base64Encoded: encoded), bytes.count > 3 else { return .failure("fixture") }
                let msgID = Int(bytes[1]) + Int(bytes[2]) * 256
                if sends == 2 {
                    let spec = isCall ? LiqiRequestBuilder.cancel(channel: snapshot.passChannel)
                                      : LiqiRequestBuilder.discard(tile: "5p", moqie: false)
                    let expected = LiqiEncoder.encodeRequest(method:spec.method,fields:spec.fields,msgId:UInt16(msgID))
                    XCTAssertEqual(bytes, Data(expected))
                }
                if sends == 1 && path != "noReply" {
                    let method = isCall ? LiqiRequestBuilder.pon(index: 0).method : LiqiRequestBuilder.discard(tile: "5p", moqie: false).method
                    let fields: [String:Any] = path == "rejected" ? ["field1":Data([8,1]).base64EncodedString()] : [:]
                    cache.recordResponse(msgId: msgID, method: method, fields: fields)
                }
                return .init(success: true, detail: "fixture")
            }
            let c = context(action: SendActionAction(sender: sender))
            var timing = AutoPlayEngine.Timing()
            timing.actionDelay = { _,_,_ in 0.20 }
            timing.actionAwaitResponseMs = 0
            timing.maxAttempts = 1
            let rows: [Recommendation] = isCall
                ? [Recommendation(tile: "none", probability: 1, actionType: .none)]
                : [Recommendation(tile: "5p", probability: 1, actionType: .discard)]
            let engine = AutoPlayEngine(store: store, sender: sender, timing: timing, context: {
                .init(mode: path == "fullAuto" ? .fullAuto : .auto, recommendations: rows, seat: 0, recommendationsOplistSequence: snapshot.sequence)
            })
            defer { engine.stop() }
            let scheduled = try await startDecision(engine) { await engine.runCycle() }
            defer { scheduled.cancel() }
            guard case .waiting = engine.state else { XCTFail("automatic attempt must be waiting before manual action"); return }
            let args: [String:Any] = ["action":"discard","tile":"5p","awaitResponseMs":path == "noReply" ? 0 : 100,"timeout":2]
            let raw: Any
            switch path {
            case "action": raw = try await GameActionTool(context: c).execute(arguments: args)
            case "verify": raw = try await GameActionVerifyTool(context: c).execute(arguments: args)
            case "pon": raw = try await BotPonTool(context: c).execute(arguments: args)
            case "chi": raw = try await BotChiTool(context: c).execute(arguments: args)
            default: raw = try await GameDiscardTool(context: c).execute(arguments: args)
            }
            let result = try XCTUnwrap(raw as? [String:Any])
            let ack = result["serverAccepted"] as? Bool
            XCTAssertEqual(ack, path == "noReply" ? nil : path != "rejected")
            XCTAssertEqual(sends, 1)
            let stillPending = store.pending?.sequence == snapshot.sequence
            XCTAssertEqual(stillPending, ack != true)
            if path == "verify" {
                XCTAssertEqual(result["verified"] as? Bool, true)
                XCTAssertEqual(result["opsAdvanced"] as? Bool, false)
            }
            if path == "echo" { store.clear() }
            if path == "nextBatch" { store.record(seat: 0, operations: [.init(type:.discard)], source:"ActionDealTile") }
            _ = await scheduled.value
            let advanced = path == "echo" || path == "nextBatch"
            XCTAssertEqual(sends, advanced || ack == true ? 1 : 2)
            if path == "nextBatch" { XCTAssertNotNil(store.pending); XCTAssertNotEqual(store.pending?.sequence, snapshot.sequence) }
        }
    }
    func testGameSnapshotIncludesKitaPermission() throws {
        let store = GameStore()
        let ops = LiqiOperationStore()
        let batch = ops.record(seat: 0, operations: [.init(type:.discard),.init(type:.babei)], source:"ActionDealTile")
        store.botStatus.is3P = true
        store.botStatus.applyAvailableActions(BotAvailableActions(snapshot: batch))
        XCTAssertTrue(store.botStatus.canKita)
        let payload = NakiStatePayload.gameSnapshot(store: store, accountId: 0)
        let status = try XCTUnwrap(payload["bot"] as? [String:Any])
        XCTAssertEqual(status["canDiscard"] as? Bool, true)
        XCTAssertEqual(status.keys.filter { $0.hasPrefix("can") }.count, 7)
        XCTAssertEqual(status["canKita"] as? Bool, true)
    }
}

extension GameToolKanValidationTests {
    func testInFlightManualSendBlocksRacingAutoAndPassButNotTheNextOffer() async throws {
        let store = LiqiOperationStore.shared
        store.reset()
        defer { store.reset() }
        let old = store.record(seat: 0, operations: [.init(type: .pon)], source: "ActionDiscardTile")
        let spec = LiqiRequestBuilder.pon()
        var sends = 0
        let sender = LiqiActionSender { _ in
            XCTFail("同批手動操作還在傳送")
            return .failure("unexpected")
        }
        let action = SendActionAction(stub: { request, _ in
            sends += 1
            let result = await AutoPlayActionExecutor.execute(
                action: .none, tile: "", snapshot: old, recommendations: [],
                sender: sender, store: store, awaitResponseMs: 0, echoTimeoutMs: 0)
            XCTAssertNil(result)
            let autoPass = await AutoPassDispatcher.send(sequence: old.sequence, store: store, send: {
                XCTFail("同批不可送過")
                return .init(method: request.method, msgId: 1, byteCount: 0, success: false, detail: nil)
            })
            XCTAssertEqual(autoPass, .superseded)
            let current = store.record(seat: 0, operations: [.init(type: .discard)])
            XCTAssertNotNil(store.beginAttempt(current.sequence))
            return .init(sent: .init(method: request.method, msgId: 2, byteCount: 4, success: true, detail: nil),
                         response: .init(msgId: 2, method: request.method, fields: [:], receivedAt: Date()))
        })
        let c = context(action: action)
        _ = await c.sendGameAction(spec, for: old, awaitResponseMs: 20)
        XCTAssertEqual(sends, 1)
        let new = try XCTUnwrap(store.pending)
        XCTAssertNotEqual(new.sequence, old.sequence)
        XCTAssertNil(store.beginAttempt(new.sequence), "舊回覆不能解除新批次的占用")
        let conflict = await c.sendGameAction(spec, for: new, awaitResponseMs: 20)
        XCTAssertEqual(conflict.unavailableReason, "operation_busy_or_superseded")
        XCTAssertEqual(sends, 1)
    }
}

extension GameToolKanValidationTests {
    func testManualToolsDoNotResendAConsumedOrClearedOffer() async throws {
        let store = LiqiOperationStore.shared
        store.reset()
        defer { store.reset() }
        for tool in ["discard", "action", "verify", "chi", "pon"] {
            let kind: LiqiOperationType = tool == "chi" ? .chi : tool == "pon" ? .pon : .discard
            var sends = 0
            let c = context(action: SendActionAction(stub: { spec, _ in
                sends += 1
                return .init(sent: .init(method: spec.method, msgId: 9, byteCount: 4, success: true, detail: nil),
                             response: .init(msgId: 9, method: spec.method, fields: [:], receivedAt: Date()))
            }))
            let args: [String: Any] = ["action": "discard", "tile": "5p", "timeout": 0]
            for phase in ["empty", "pending", "accepted", "cleared", "new"] {
                if phase == "empty" || phase == "cleared" { store.clear() }
                if phase == "pending" || phase == "new" {
                    let op = LiqiOperation(type: kind, combination: kind == .chi ? ["3p|4p"] : [])
                    store.record(seat: 0, operations: [op], contextTile: "5p")
                }
                let label = "\(tool) \(phase)"
                let before = sends
                let raw: Any
                switch tool {
                case "action": raw = try await GameActionTool(context: c).execute(arguments: args)
                case "verify": raw = try await GameActionVerifyTool(context: c).execute(arguments: args)
                case "chi": raw = try await BotChiTool(context: c).execute(arguments: args)
                case "pon": raw = try await BotPonTool(context: c).execute(arguments: args)
                default: raw = try await GameDiscardTool(context: c).execute(arguments: args)
                }
                let result = try XCTUnwrap(raw as? [String: Any])
                let shouldSend = phase == "pending" || phase == "new"
                XCTAssertEqual(sends - before, shouldSend ? 1 : 0, label)
                XCTAssertEqual(result["success"] as? Bool, shouldSend, label)
                if !shouldSend {
                    XCTAssertEqual(result["reason"] as? String, "no_oplist", label)
                    XCTAssertNil(result["serverAccepted"], label)
                }
                if tool == "verify" { XCTAssertEqual(result["verified"] as? Bool, shouldSend, label) }
                XCTAssertNil(store.pending, label)
            }
        }
    }

    func testExplicitRejectionOutranksOfferChangeAndImmediateAdvanceIsVisible() async throws {
        let store = LiqiOperationStore.shared
        store.reset()
        defer { store.reset() }
        for phase in ["rejected", "rejectedNext", "malformed", "cleared", "next", "absent", "accepted"] {
            let original = store.record(seat: 0, operations: [.init(type: .discard)])
            var sends = 0
            let c = context(action: SendActionAction(stub: { spec, _ in
                sends += 1
                if ["malformed", "cleared"].contains(phase) { store.clear() }
                if ["rejectedNext", "next"].contains(phase) {
                    store.record(seat: 0, operations: [.init(type: .pon)])
                }
                let fields: [String: Any] = phase == "malformed" ? ["field1": Data([8,128])]
                    : phase.hasPrefix("rejected") ? ["field1": Data([8,1])] : [:]
                let noReply = ["absent", "cleared", "next"].contains(phase)
                return .init(sent: .init(method: spec.method, msgId: 2, byteCount: 4, success: true, detail: nil),
                             response: noReply ? nil : .init(msgId: 2, method: spec.method, fields: fields, receivedAt: Date()))
            }))
            let tool = GameActionVerifyTool(context: c)
            let ms = ["rejectedNext", "malformed"].contains(phase) ? 100 : 0
            let raw = try await tool.execute(arguments: ["action": "discard", "tile": "5p", "timeout": ms])
            let result = try XCTUnwrap(raw as? [String: Any])
            let advanced = ["next", "cleared", "rejectedNext", "malformed"].contains(phase)
            let refused = phase.hasPrefix("rejected") || phase == "malformed"
            XCTAssertEqual(sends, 1)
            XCTAssertEqual(result["opsAdvanced"] as? Bool, advanced, phase)
            XCTAssertEqual(result["verified"] as? Bool, !refused && (advanced || phase == "accepted"), phase)
            XCTAssertEqual(result["beforeSequence"] as? Int, Int(original.sequence), phase)
            if refused {
                XCTAssertEqual(result["serverAccepted"] as? Bool, false, phase)
                XCTAssertEqual(result["verifyReason"] as? String, "server_not_accepted", phase)
            }
            if ["rejectedNext", "next"].contains(phase) {
                XCTAssertEqual(store.pending?.sequence, original.sequence + 1, phase)
            } else if !advanced && phase != "accepted" {
                XCTAssertEqual(store.pending?.sequence, original.sequence, phase)
            }
        }
    }
}

extension GameToolKanValidationTests {
    func testManualChoiceChecksTheCurrentOperationChannelAndExplicitIndex() async throws {
        let store = LiqiOperationStore.shared
        store.reset()
        defer { store.reset() }
        let cases: [(LiqiOperationType, [String], LiqiRequestSpec, Bool)] = [
            (.discard, [], LiqiRequestBuilder.pon(), false),
            (.pon, [], LiqiRequestBuilder.discard(tile: "2m", moqie: false), false),
            (.discard, [], LiqiRequestBuilder.riichi(tile: "5p", moqie: false), false),
            (.discard, [], LiqiRequestBuilder.ron(), false),
            (.ron, [], LiqiRequestBuilder.tsumo(), false),
            (.tsumo, [], LiqiRequestBuilder.ron(), false),
            (.discard, [], LiqiRequestBuilder.cancel(channel: .selfOperation), false),
            (.pon, [], LiqiRequestBuilder.cancel(channel: .selfOperation), false),
            (.pon, [], LiqiRequestBuilder.cancel(channel: .chiPengGang), true),
            (.ron, [], LiqiRequestBuilder.cancel(channel: .chiPengGang), true),
            (.babei, [], LiqiRequestBuilder.cancel(channel: .selfOperation), true),
            (.tsumo, [], LiqiRequestBuilder.tsumo(), true),
            (.ron, [], LiqiRequestBuilder.ron(), true),
            (.babei, [], LiqiRequestBuilder.babei(moqie: true), true),
            (.kyushu, [], LiqiRequestBuilder.kyushu(), true),
            (.riichi, ["3p"], LiqiRequestBuilder.riichi(tile: "3p", moqie: false), true),
            (.chi, [], LiqiRequestBuilder.chi(index: 0), false),
            (.chi, ["3p|4p"], LiqiRequestBuilder.chi(index: 1), false),
            (.chi, ["3p|4p", "8m|9m"], LiqiRequestBuilder.chi(index: 1), false),
            (.chi, ["3p|4p", "4p|6p"], LiqiRequestBuilder.chi(index: 1), true),
            (.pon, [], LiqiRequestBuilder.pon(index: .max), false),
            (.pon, ["5p|5p", "0p|5p"], LiqiRequestBuilder.pon(index: 2), false),
            (.pon, ["5p|5p", "0p|5p"], LiqiRequestBuilder.pon(index: 1), true),
            (.pon, ["3p|3p"], LiqiRequestBuilder.pon(), false),
            (.ankan, ["3p"], LiqiRequestBuilder.kan(type: .kakan), false),
            (.ankan, ["3p"], LiqiRequestBuilder.kan(type: .ankan, index: 2), false),
            (.ankan, ["3p"], LiqiRequestBuilder.kan(type: .ankan, tile: "4p"), false),
            (.ankan, ["3p"], LiqiRequestBuilder.kan(type: .ankan, tile: "3p"), true),
            (.minkan, ["5p|5p|0p"], LiqiRequestBuilder.kan(type: .minkan), true),
            (.kakan, ["0p"], LiqiRequestBuilder.kan(type: .kakan, tile: "5p"), false),
            (.kakan, ["0p"], LiqiRequestBuilder.kan(type: .kakan, tile: "0p"), true),
            (.pon, [], LiqiRequestBuilder.selfOperation(type: LiqiOperationType.pon.rawValue), false),
            (.discard, [], LiqiRequestBuilder.selfOperation(type: 123), false)
        ]
        for (id, row) in cases.enumerated() {
            let (kind, combinations, spec, allowed) = row
            let source = kind.isCallOpportunity ? "ActionDiscardTile" : "ActionDealTile"
            let offer = store.record(seat: 0, operations: [.init(type: kind, combination: combinations)],
                                     contextTile: "5p", source: source)
            var sends = 0
            let c = context(sent: { sends += 1 })
            let result = await c.sendGameAction(spec, for: offer, awaitResponseMs: 0)
            let label = "\(id) \(kind) \(combinations)"
            XCTAssertEqual(sends, allowed ? 1 : 0, label)
            XCTAssertEqual(result.unavailableReason, allowed ? "test_spy" : "operation_not_offered", label)
            XCTAssertEqual(store.pending?.sequence, offer.sequence, label)
            let retry = try XCTUnwrap(store.beginAttempt(offer.sequence), label)
            XCTAssertTrue(store.finishAttempt(retry, accepted: false))
        }
    }

    func testManualActionPreservesLegacyReasonAndCancelledTaskDoesNotSend() async throws {
        let store = LiqiOperationStore.shared
        store.reset()
        defer { store.reset() }
        let spec = LiqiRequestBuilder.pon()
        let settings = SettingsStore()
        settings.adoptAutoPlaySupport(false)
        var sends = 0
        let c = context(action: .init(stub: { _, _ in sends += 1; return .unavailable("unexpected") }),
                        settings: settings)
        let disabled = await c.sendGameAction(spec, for: nil, awaitResponseMs: 0)
        XCTAssertEqual(disabled.unavailableReason, LiqiToolResult.legacySendDisabled)
        let offer = store.record(seat: 0, operations: [.init(type: .pon)])
        let disabledPending = await c.sendGameAction(spec, for: offer, awaitResponseMs: 0)
        XCTAssertEqual(disabledPending.unavailableReason, LiqiToolResult.legacySendDisabled)
        settings.adoptAutoPlaySupport(true)
        let task = Task { @MainActor in
            await c.sendGameAction(spec, for: offer, awaitResponseMs: 0)
        }
        task.cancel()
        let cancelled = await task.value
        XCTAssertEqual(cancelled.unavailableReason, "cancelled")
        XCTAssertEqual(store.pending?.sequence, offer.sequence)
        XCTAssertEqual(sends, 0)
    }
}

extension GameToolKanValidationTests {
    func testVerifyCancellationAfterSendingKeepsUnconfirmedOffer() async {
        let store = LiqiOperationStore.shared
        store.reset()
        defer { store.reset() }
        let offer = store.record(seat: 0, operations: [.init(type: .discard)])
        var sends = 0
        let c = context(action: .init(stub: { spec, _ in
            sends += 1
            withUnsafeCurrentTask { $0?.cancel() }
            return .init(sent: .init(method: spec.method, msgId: 42, byteCount: 4, success: true, detail: nil))
        }))
        let result = await Task { @MainActor in
            let raw = try? await GameActionVerifyTool(context: c).execute(
                arguments: ["action": "discard", "tile": "3m", "timeout": 1000])
            let response = raw as? [String: Any]
            return (response?["verifyReason"] as? String, response?["verified"] as? Bool)
        }.value
        XCTAssertEqual(result.0, "cancelled")
        XCTAssertEqual(result.1, false)
        XCTAssertEqual(sends, 1)
        XCTAssertEqual(store.pending?.sequence, offer.sequence)
        XCTAssertNotNil(store.beginAttempt(offer.sequence))
    }
}
extension GameToolKanValidationTests {
    func testFailedManualRequestsLeaveVisibleCountdownCancellable() async throws {
        let store = LiqiOperationStore.shared
        store.reset()
        defer { store.reset() }
        var manualSends = 0
        let manual = context { manualSends += 1 }
        let sender = LiqiActionSender()
        var automaticSends = 0
        sender.sendHandler = { _ in
            automaticSends += 1
            return .init(success: true, detail: "test transport")
        }
        var timing = AutoPlayEngine.Timing()
        timing.actionDelay = { _, _, _ in 0 }
        timing.waitPolicy = .init(animationAllowance: 0, cancellationWindow: 0.25)
        timing.actionAwaitResponseMs = 0
        let engine = AutoPlayEngine(store: store, sender: sender, timing: timing,
                                    context: { .init(mode: .auto, seat: 0) })
        defer { engine.stop() }
        for valid in [false, true] {
            let offer = store.record(seat: 0, operations: [.init(type: .tsumo)], timeFixed: 60_000,
                                     contextTile: "5p", source: "ActionDealTile")
            let task = try await startDecision(engine) { await engine.runCycle(now: offer.capturedAt) }
            defer { task.cancel() }
            let timer = try XCTUnwrap(engine.countdown)
            let request = valid ? LiqiRequestBuilder.tsumo() : LiqiRequestBuilder.ron()
            let result = await manual.sendGameAction(request, for: offer, awaitResponseMs: 0)
            XCTAssertEqual(result.unavailableReason, valid ? "test_spy" : "operation_not_offered")
            XCTAssertEqual(manualSends, valid ? 1 : 0)
            XCTAssertEqual(store.automaticState(offer.sequence), .available)
            XCTAssertTrue(engine.cancelCountdown(timer.id))
            let cycle = await task.value
            XCTAssertEqual(cycle.outcome, .notSent(reason: "cancelled"))
            XCTAssertEqual(store.automaticState(offer.sequence), .cancelled)
            XCTAssertEqual(automaticSends, 0)
        }
        store.record(seat: 0, operations: [.init(type: .tsumo)], timeFixed: 60_000, contextTile: "5p")
        let next = await engine.runCycle()
        XCTAssertEqual(next.outcome, .sent(action: .hora, tile: "5p", attempts: 1))
        XCTAssertEqual(automaticSends, 1)
    }
}
extension GameToolKanValidationTests {
    func testManualMCPPassNotifiesOnlyForConfirmedCurrentOffer() async throws {
        let store = LiqiOperationStore.shared
        store.reset()
        defer { store.reset() }
        for path in ["accepted", "rejected", "noReply", "failedSend", "replaced", "wrongID", "wrongMethod", "discard"] {
            let skip = path != "discard"
            let offer = store.record(seat: 0, operations: [.init(type: skip ? .pon : .discard)])
            XCTAssertTrue(store.cancelAutomatic(offer.sequence))
            let spec = skip ? LiqiRequestBuilder.cancel(channel: .chiPengGang) :
                LiqiRequestBuilder.discard(tile: "1p", moqie: false)
            var notices: [UInt64] = []
            let sender = SendActionAction(stub: { request, _ in
                if path == "replaced" { store.record(seat: 0, operations: [.init(type: .pon)]) }
                let sent = LiqiSendResult(method: request.method, msgId: 60002, byteCount: 25,
                                          success: path != "failedSend", detail: nil)
                let record = LiqiResponseRecord(msgId: path == "wrongID" ? 60003 : 60002,
                    method: path == "wrongMethod" ? "other" : request.method,
                    fields: path == "rejected" ? ["error": 17] : [:], receivedAt: Date())
                return .init(sent: sent, response: path == "noReply" ? nil : record)
            })
            let ctx = context(action: sender, passAccepted: {
                XCTAssertNil(store.pending, "Publish after consuming the original offer")
                notices.append($0)
            })
            _ = await ctx.sendGameAction(spec, for: offer, awaitResponseMs: 100)
            XCTAssertEqual(notices, path == "accepted" ? [offer.sequence] : [], path)
            if path == "accepted" || !skip {
                XCTAssertNil(store.pending, path)
            } else if path == "replaced" {
                XCTAssertEqual(store.pending?.sequence, offer.sequence + 1)
            } else {
                XCTAssertEqual(store.pending?.sequence, offer.sequence, path)
                XCTAssertEqual(store.automaticState(offer.sequence), .cancelled)
            }
        }
    }
}
