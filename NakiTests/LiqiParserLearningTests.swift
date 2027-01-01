//
//  LiqiParserLearningTests.swift
//  NakiTests
//
//  LiqiParser 的 REQUEST 側副作用：取消匹配清待回填、憑證類 trace 遮蔽。
//

import XCTest

@testable import Naki

@MainActor
final class LiqiParserLearningTests: XCTestCase {

    private func parseRequest(_ method: String, payload: [UInt8], msgId: UInt16 = 142) async {
        _ = LiqiParser().parse(Data(LiqiEncoder.encodeRequest(method: method, payload: payload, msgId: msgId)))
        for _ in 0..<8 { await Task.yield() }
    }

    // MARK: 取消匹配

    func testCancelRequestsClearAwaitingGameKindForBothMethods() async {
        isolateSharedObservedMatchSids(self)
        for spec in [LiqiRequestBuilder.cancelUnifiedMatch(matchSid: "ranked"), LiqiRequestBuilder.cancelMatch(matchMode: 2)] {
            ObservedMatchSids.shared.record(sid: "ranked", clientVersionString: "v1")
            await parseRequest(spec.method, payload: spec.payload)
            ObservedMatchSids.shared.gameDidStart(is3P: true)
            XCTAssertNil(ObservedMatchSids.shared.observations[0].is3P, spec.method)
            ObservedMatchSids.shared.reset()
        }
    }

    /// 取消匹配在 `parse` 內同步生效（WP6 時序）：不 yield 直接斷言
    func testCancelTakesEffectWithoutYield() {
        isolateSharedObservedMatchSids(self)
        let parser = LiqiParser()

        ObservedMatchSids.shared.record(sid: "ranked", clientVersionString: "v1")
        let cancel = LiqiRequestBuilder.cancelUnifiedMatch(matchSid: "ranked")
        _ = parser.parse(Data(LiqiEncoder.encodeRequest(method: cancel.method, payload: cancel.payload, msgId: 142)))
        ObservedMatchSids.shared.gameDidStart(is3P: true)
        XCTAssertNil(ObservedMatchSids.shared.observations[0].is3P)
    }

    func testOtherRequestsKeepAwaitingGameKind() async {
        isolateSharedObservedMatchSids(self)
        ObservedMatchSids.shared.record(sid: "ranked", clientVersionString: "v1")
        await parseRequest(".lq.Lobby.fetchServerTime", payload: [])
        ObservedMatchSids.shared.gameDidStart(is3P: true)
        XCTAssertEqual(ObservedMatchSids.shared.observations[0].is3P, true)
    }

    /// BR-01：遊戲自己的 startUnifiedMatch 被伺服器拒絕 → 不會有對局開出來，之後的友人房不得回填到該 sid
    func testGameSentStartUnifiedMatchErrorResponseClearsAwaitingGameKind() async {
        isolateSharedObservedMatchSids(self)
        let parser = LiqiParser()
        let start = LiqiRequestBuilder.startUnifiedMatch(matchSid: "ranked")
        _ = parser.parse(Data(LiqiEncoder.encodeRequest(method: start.method, payload: start.payload, msgId: 142)))
        let error = LiqiEncoder.encodeLengthDelimited(field: 1, bytes: LiqiEncoder.encodeVarintField(field: 1, value: 1303))
        _ = parser.parse(Data(LiqiEncoder.encodeEnvelope(type: .response, msgId: 142, method: "", payload: error)))

        ObservedMatchSids.shared.gameDidStart(is3P: true)
        XCTAssertNil(ObservedMatchSids.shared.observations[0].is3P)

        // An overlapping identifier provides no trustworthy association to a later game.
        let outgoing = Data(LiqiEncoder.encodeRequest(method: start.method, payload: start.payload, msgId: 144))
        let reply = Data(LiqiEncoder.encodeEnvelope(type: .response, msgId: 144, method: "", payload: []))
        XCTAssertNotNil(parser.parse(outgoing))
        XCTAssertNotNil(parser.parse(outgoing))
        XCTAssertNil(parser.parse(reply))
        XCTAssertNil(parser.parse(reply))
        ObservedMatchSids.shared.gameDidStart(is3P: true)
        XCTAssertNil(ObservedMatchSids.shared.observations[0].is3P)
        XCTAssertNotNil(parser.parse(outgoing))
        XCTAssertNotNil(parser.parse(reply))
        ObservedMatchSids.shared.gameDidStart(is3P: true)
        XCTAssertEqual(ObservedMatchSids.shared.observations[0].is3P, true)
    }

    func testGameSentStartUnifiedMatchSuccessResponseKeepsAwaitingGameKind() async {
        isolateSharedObservedMatchSids(self)
        let parser = LiqiParser()
        let start = LiqiRequestBuilder.startUnifiedMatch(matchSid: "ranked")
        _ = parser.parse(Data(LiqiEncoder.encodeRequest(method: start.method, payload: start.payload, msgId: 142)))
        _ = parser.parse(Data(LiqiEncoder.encodeEnvelope(type: .response, msgId: 142, method: "", payload: [])))

        ObservedMatchSids.shared.gameDidStart(is3P: true)
        XCTAssertEqual(ObservedMatchSids.shared.observations[0].is3P, true)
    }

    /// 成功回應帶空 error 或 code=0：不是被拒，不得清除
    func testGameSentStartUnifiedMatchEmptyOrZeroErrorKeepsAwaitingGameKind() async {
        let zeroCode = LiqiEncoder.encodeLengthDelimited(field: 1, bytes: LiqiEncoder.encodeVarintField(field: 1, value: 0))
        let empty = LiqiEncoder.encodeLengthDelimited(field: 1, bytes: [])
        for payload in [zeroCode, empty] {
            isolateSharedObservedMatchSids(self)
            let parser = LiqiParser()
            let start = LiqiRequestBuilder.startUnifiedMatch(matchSid: "ranked")
            _ = parser.parse(Data(LiqiEncoder.encodeRequest(method: start.method, payload: start.payload, msgId: 142)))
            _ = parser.parse(Data(LiqiEncoder.encodeEnvelope(type: .response, msgId: 142, method: "", payload: payload)))

            ObservedMatchSids.shared.gameDidStart(is3P: true)
            XCTAssertEqual(ObservedMatchSids.shared.observations[0].is3P, true)
        }
    }

    // MARK: trace 遮蔽

    private func traceLog() -> String {
        (try? String(contentsOfFile: LogManager.shared.categoryLogPaths[LogCategory.liqi.rawValue] ?? "", encoding: .utf8)) ?? ""
    }

    private func flushed(_ marker: String) async -> String {
        liqiLog("flush-\(marker)")
        for _ in 0..<100 {
            let log = traceLog()
            if log.contains("flush-\(marker)") { return log }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return traceLog()
    }

    func testTraceRedactsCredentialPayloadButKeepsOrdinaryStrings() async {
        let manager = LogManager.shared
        let previous = manager.traceToCategoryFiles
        manager.traceToCategoryFiles = true
        addTeardownBlock { @MainActor in manager.traceToCategoryFiles = previous }
        isolateSharedObservedMatchSids(self)

        let secret = "SECRET\(UUID().uuidString.prefix(8))"
        let ordinary = "ORDINARY\(UUID().uuidString.prefix(8))"
        let preview = { (payload: [UInt8]) in "raw: " + liqiHexPreview(Data(payload), limit: 80) }
        let secretPayload = LiqiRequestBuilder.loginBeat(contract: secret).payload
        let ordinaryPayload = LiqiRequestBuilder.cancelUnifiedMatch(matchSid: ordinary).payload
        await parseRequest(LiqiRequestBuilder.loginBeatMethod, payload: secretPayload, msgId: 143)
        await parseRequest(LiqiRequestBuilder.cancelUnifiedMatchMethod, payload: ordinaryPayload, msgId: 144)

        let marker = UUID().uuidString
        let log = await flushed(marker)
        XCTAssertTrue(log.contains("string: \(ordinary)"), "一般字串照記")
        XCTAssertTrue(log.contains(preview(ordinaryPayload)), "一般 hex 照記")
        XCTAssertFalse(log.contains(secret), "憑證字串不得進 log")
        XCTAssertFalse(log.contains(preview(secretPayload).prefix(30)), "憑證 hex 不得進 log")
        XCTAssertTrue(log.contains("method=\(LiqiRequestBuilder.loginBeatMethod), dataSize="), "method 與長度仍記")
    }

    /// D22：Naki 在別條連線用過同號，不影響遊戲自己這條線上的學習
    func testGameStartUnifiedMatchOnAnotherSocketIsLearnedDespiteSameMsgId() {
        isolateSharedObservedMatchSids(self)
        let issued = LiqiMsgIdAllocator.shared.next()
        defer { LiqiMsgIdAllocator.shared.revoke(issued) }
        LiqiMsgIdAllocator.shared.bind(issued, socketId: 3)
        let game = LiqiRequestBuilder.startUnifiedMatch(matchSid: "ranked")
        let naki = LiqiRequestBuilder.startUnifiedMatch(matchSid: "guess")
        _ = LiqiParser().parse(Data(LiqiEncoder.encodeRequest(method: game.method, payload: game.payload, msgId: issued)), socketId: 4)
        _ = LiqiParser().parse(Data(LiqiEncoder.encodeRequest(method: naki.method, payload: naki.payload, msgId: issued)), socketId: 3)
        XCTAssertEqual(ObservedMatchSids.shared.observations.map(\.sid), ["ranked"], "Naki 自己這條線上的不學")
    }

    /// D22 殘留（設計 §8）：Swift 沒有插件登記，插件號段整段當 Naki。遊戲在號段內的 startUnifiedMatch 不學，被拒也不清待回填
    func testGameStartUnifiedMatchInPluginRangeIsTreatedAsNaki() {
        isolateSharedObservedMatchSids(self)
        ObservedMatchSids.shared.record(sid: "ranked", clientVersionString: "v1")
        let parser = LiqiParser()
        let start = LiqiRequestBuilder.startUnifiedMatch(matchSid: "other")
        let msgId = LiqiMsgIdAllocator.pluginRangeStart
        _ = parser.parse(Data(LiqiEncoder.encodeRequest(method: start.method, payload: start.payload, msgId: msgId)), socketId: 4)
        let error = LiqiEncoder.encodeLengthDelimited(field: 1, bytes: LiqiEncoder.encodeVarintField(field: 1, value: 1303))
        _ = parser.parse(Data(LiqiEncoder.encodeEnvelope(type: .response, msgId: msgId, method: "", payload: error)), socketId: 4)

        XCTAssertEqual(ObservedMatchSids.shared.observations.map(\.sid), ["ranked"])
        ObservedMatchSids.shared.gameDidStart(is3P: true)
        XCTAssertEqual(ObservedMatchSids.shared.observations[0].is3P, true)
    }

    /// BR-01 × D22：Naki 自送（已綁定 socket 3）的 startUnifiedMatch 在同線被拒，不是遊戲被拒，不得清待回填
    func testNakiSentStartUnifiedMatchRejectedOnItsSocketKeepsAwaitingGameKind() {
        isolateSharedObservedMatchSids(self)
        ObservedMatchSids.shared.record(sid: "ranked", clientVersionString: "v1")
        let issued = LiqiMsgIdAllocator.shared.next()
        defer { LiqiMsgIdAllocator.shared.revoke(issued) }
        LiqiMsgIdAllocator.shared.bind(issued, socketId: 3)
        let parser = LiqiParser()
        let start = LiqiRequestBuilder.startUnifiedMatch(matchSid: "guess")
        _ = parser.parse(Data(LiqiEncoder.encodeRequest(method: start.method, payload: start.payload, msgId: issued)), socketId: 3)
        let error = LiqiEncoder.encodeLengthDelimited(field: 1, bytes: LiqiEncoder.encodeVarintField(field: 1, value: 1303))
        _ = parser.parse(Data(LiqiEncoder.encodeEnvelope(type: .response, msgId: issued, method: "", payload: error)), socketId: 3)

        ObservedMatchSids.shared.gameDidStart(is3P: true)
        XCTAssertEqual(ObservedMatchSids.shared.observations.map(\.sid), ["ranked"])
        XCTAssertEqual(ObservedMatchSids.shared.observations[0].is3P, true)
    }
}

extension LiqiParserLearningTests {
    private func queue(_ sid: String, parser: LiqiParser, id: UInt16, socket: Int = 1) {
        let spec = LiqiRequestBuilder.startUnifiedMatch(matchSid: sid, clientVersionString: "fixture")
        _ = parser.parse(Data(spec.encoded(msgId: id)), socketId: socket)
    }

    private func reply(_ id: UInt16, parser: LiqiParser, accepted: Bool = true, socket: Int = 1) {
        let error = LiqiEncoder.encodeLengthDelimited(field: 1, bytes: LiqiEncoder.encodeVarintField(field: 1, value: 1303))
        _ = parser.parse(Data(LiqiEncoder.encodeEnvelope(type: .response, msgId: id,
                                                          method: "", payload: accepted ? [] : error)), socketId: socket)
    }

    func testDiscardedGameSyncCannotAnswerANewManualPass() {
        for method in LiqiSideEffectMethods.gameSync {
            for earlierCollision in [false, true] {
                let parser = LiqiParser()
                let store = LiqiOperationStore()
                let offer = store.record(seat: 2, operations: [.init(type: .pon)], source: "ActionDiscardTile")
                let pass = Data(LiqiRequestBuilder.cancel(channel: offer.passChannel).encoded(msgId: 111))
                let sync = Data(LiqiEncoder.encodeRequest(method: method, fields: [], msgId: 111))
                let reply = Data(LiqiEncoder.encodeEnvelope(type: .response, msgId: 111, method: "", payload: []))
                XCTAssertNotNil(parser.parse(sync, socketId: 3))
                if earlierCollision { XCTAssertNotNil(parser.parse(sync, socketId: 3)) }
                parser.discardPendingGameSync()
                parser.discardPendingGameSync()
                XCTAssertNotNil(parser.parse(pass, socketId: 3, offer: offer))
                // We cannot know which one is the old sync. No response may accept the pass.
                for _ in 0..<(earlierCollision ? 3 : 2) {
                    XCTAssertNil(parser.parse(reply, socketId: 3))
                    XCTAssertNil(parser.acceptedPass)
                }
                XCTAssertEqual(parser.unmatchedResponseCount, 0)
                XCTAssertNotNil(parser.parse(pass, socketId: 3, offer: offer))
                XCTAssertNotNil(parser.parse(reply, socketId: 3))
                XCTAssertEqual(parser.acceptedPass, offer.sequence)

                // A pending pass on another connection is independent of the discarded sync.
                XCTAssertNotNil(parser.parse(sync, socketId: 3))
                XCTAssertNotNil(parser.parse(pass, socketId: 4, offer: offer))
                parser.discardPendingGameSync()
                XCTAssertNotNil(parser.parse(reply, socketId: 4))
                XCTAssertEqual(parser.acceptedPass, offer.sequence)
                XCTAssertNil(parser.parse(reply, socketId: 3))
                XCTAssertNil(parser.acceptedPass)
                XCTAssertEqual(parser.unmatchedResponseCount, 0)
            }
        }
    }

    func testOverlappingRequestsKeepObservationsWithoutAssigningAGame() {
        isolateSharedObservedMatchSids(self)
        let table = ObservedMatchSids.shared
        let parser = LiqiParser()
        let allocator = LiqiMsgIdAllocator.shared
        let id = allocator.next()
        defer { allocator.revoke(id) }
        queue("not-a-client-choice", parser: parser, id: id)
        XCTAssertTrue(table.observations.isEmpty)
        allocator.revoke(id)
        queue("client-choice", parser: parser, id: id)
        XCTAssertEqual(table.observations.map(\.sid), ["client-choice"])
        let saved = ObservedMatchSids.makeForTesting(defaults: table.defaultsForTesting)
        XCTAssertEqual(saved.observations.first?.clientVersionString, "fixture")
        let ok = Data(LiqiEncoder.encodeEnvelope(type: .response, msgId: id, method: "", payload: []))
        XCTAssertNil(parser.parse(ok, socketId: 1))
        XCTAssertNil(parser.parse(ok, socketId: 1))
        table.gameDidStart(is3P: true)
        XCTAssertNil(table.latest?.is3P)
        queue("client-choice", parser: parser, id: id)
        XCTAssertNotNil(parser.parse(ok, socketId: 1))
        table.gameDidStart(is3P: false)
        XCTAssertEqual(table.latest?.count, 2)
        XCTAssertEqual(table.latest?.is3P, false)

        // Either side of the overlap can carry the queue, or both can.
        for pair in [(true, false), (false, true), (true, true)] {
            table.reset()
            let other = Data(LiqiEncoder.encodeRequest(method: ".lq.Lobby.fetchServerTime", fields: [], msgId: id))
            for (sid, matching) in [("first", pair.0), ("second", pair.1)] {
                if matching { queue(sid, parser: parser, id: id) }
                else { XCTAssertNotNil(parser.parse(other, socketId: 1)) }
            }
            XCTAssertEqual(table.observations.map(\.sid), (pair.0 ? ["first"] : []) + (pair.1 ? ["second"] : []))
            XCTAssertNil(parser.parse(ok, socketId: 1))
            XCTAssertNil(parser.parse(ok, socketId: 1))
            XCTAssertEqual(parser.unmatchedResponseCount, 0)
            table.gameDidStart(is3P: true)
            XCTAssertTrue(table.observations.allSatisfy { $0.is3P == nil })
        }
    }

    func testOverlappingCancelOrRoomEntryStillEndsQueueWaiting() {
        isolateSharedObservedMatchSids(self)
        let table = ObservedMatchSids.shared
        for method in LiqiSideEffectMethods.matchCancel.union(LiqiSideEffectMethods.roomEntry) {
            table.reset()
            let parser = LiqiParser()
            queue("ranked", parser: parser, id: 41)
            reply(41, parser: parser)
            for operation in [".lq.Lobby.fetchServerTime", method] {
                let frame = Data(LiqiEncoder.encodeRequest(method: operation, fields: [], msgId: 42))
                XCTAssertNotNil(parser.parse(frame, socketId: 1))
            }
            table.gameDidStart(is3P: true)
            XCTAssertEqual(table.observations.map(\.sid), ["ranked"])
            XCTAssertNil(table.latest?.is3P, method)
        }
    }

    func testInterruptedQueueCannotSupplyKindForAnotherGame() {
        isolateSharedObservedMatchSids(self)
        let table = ObservedMatchSids.shared
        for action in ["reset", "join", "create", "client", "pendingSelf", "self"] {
            table.reset()
            let parser = LiqiParser()
            queue("original", parser: parser, id: 40)
            reply(40, parser: parser)
            table.gameDidStart(is3P: true)
            queue("original", parser: parser, id: 41)
            reply(41, parser: parser)
            switch action {
            case "reset": parser.reset()
            case "join", "create":
                let room = action == "join" ? LiqiRequestBuilder.joinRoomMethod : LiqiRequestBuilder.createRoomMethod
                _ = parser.parse(Data(LiqiEncoder.encodeRequest(method: room, fields: [], msgId: 42)))
            case "client": queue("new", parser: parser, id: 43)
            default:
                let id = LiqiMsgIdAllocator.shared.next()
                defer { LiqiMsgIdAllocator.shared.revoke(id) }
                queue("1:8", parser: parser, id: id)
                if action == "self" { reply(id, parser: parser) }
            }
            table.gameDidStart(is3P: false)
            let reloaded = ObservedMatchSids.makeForTesting(defaults: table.defaultsForTesting)
            XCTAssertEqual(reloaded.latest(sanma: true)?.sid, "original", action)
            XCTAssertEqual(reloaded.latest(sanma: false)?.sid, action == "client" ? "new" : nil, action)
        }
    }

    func testSelfQueueNeedsAcceptanceMatchingGroupAndActualGroupSize() throws {
        isolateSharedObservedMatchSids(self)
        let table = ObservedMatchSids.shared
        for scenario in ["success", "rejected", "cancelled", "noReply", "wrongKind", "wrongGroup", "unknownMode"] {
            table.reset()
            let parser = LiqiParser()
            queue("1:5", parser: parser, id: 1)
            reply(1, parser: parser)
            table.gameDidStart(is3P: false)
            func target(_ level: Int?) -> RematchTarget? {
                RematchTargetResolver.resolve(level: level, sanma: false, east: true, preference: .highest,
                                              observations: table.observations)
            }
            let candidate = try XCTUnwrap(target(10301))
            XCTAssertEqual(candidate.sid, "1:8")
            XCTAssertFalse(candidate.verified)
            let sid = scenario == "wrongGroup" ? "2:8" : (scenario == "unknownMode" ? "1:999" : candidate.sid)
            let id = LiqiMsgIdAllocator.shared.next()
            defer { LiqiMsgIdAllocator.shared.revoke(id) }
            queue(sid, parser: parser, id: id)
            if scenario == "cancelled" { table.cancelAwaitingGameKind() }
            if scenario != "noReply" { reply(id, parser: parser, accepted: scenario != "rejected") }
            XCTAssertEqual(table.knownSids, ["1:5"])
            table.gameDidStart(is3P: scenario == "wrongKind")
            let success = scenario == "success"
            XCTAssertEqual(table.knownSids, success ? ["1:5", "1:8"] : ["1:5"], scenario)
            XCTAssertEqual(target(10301)?.verified, success, scenario)
            XCTAssertEqual(target(nil)?.sid, success ? "1:8" : "1:5", scenario)
            XCTAssertEqual(ObservedMatchSids.makeForTesting(defaults: table.defaultsForTesting).latest(sanma: false)?.sid,
                           success ? "1:8" : "1:5", scenario)
        }
    }

    func testOldQueueRejectionDoesNotCancelNewQueueAndLegacyConflictCannotBeSelected() throws {
        isolateSharedObservedMatchSids(self)
        let table = ObservedMatchSids.shared
        let parser = LiqiParser()
        queue("1:21", parser: parser, id: 7, socket: 1)
        queue("1:8", parser: parser, id: 7, socket: 2)
        reply(7, parser: parser, accepted: false, socket: 1)
        reply(7, parser: parser, socket: 2)
        table.gameDidStart(is3P: false)
        XCTAssertEqual(table.latest(sanma: false)?.sid, "1:8")
        let old = ObservedMatchSids.Observation(sid: "1:21", clientVersionString: "v",
                                                seenAt: Date(), count: 1, is3P: false)
        let defaults = table.defaultsForTesting
        defaults.set(try JSONEncoder().encode([old]), forKey: ObservedMatchSids.storageKey)
        let loaded = ObservedMatchSids.makeForTesting(defaults: defaults)
        XCTAssertNil(loaded.latest(sanma: false))
        XCTAssertNil(loaded.latest(sanma: true))
        XCTAssertEqual(loaded.knownSids, ["1:21"])
        XCTAssertNil(RematchTargetResolver.resolve(level: nil, sanma: false, east: true,
                                                  preference: .highest, observations: [old]))
        loaded.record(sid: "1:21", clientVersionString: "v")
        loaded.gameDidStart(is3P: true)
        XCTAssertEqual(loaded.latest(sanma: true)?.sid, "1:21")
    }
}
