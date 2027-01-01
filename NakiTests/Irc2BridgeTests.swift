//
//  Irc2BridgeTests.swift
//  NakiTests
//
//  IRC 第二輪 Bridge 修正（BR-03／04／05／07／08／09）的回歸鎖。
//

import XCTest
import AkagiSanma
import MortalSwift

@testable import Naki

@MainActor
final class Irc2BridgeTests: XCTestCase {

    private let accountId = 123456
    private static let ownSeat = 2
    private static let hand13 = ["1m", "2m", "3m", "4m", "6m", "7m", "8m", "9m", "1p", "2p", "3p", "4p", "5s"]

    // MARK: - Frames

    private func packed(_ values: [Int]) -> [UInt8] {
        values.flatMap { LiqiEncoder.encodeVarint(UInt64($0)) }
    }

    private func response(msgId: UInt16, fields: [LiqiField]) -> Data {
        Data(LiqiEncoder.encodeEnvelope(type: .response, msgId: msgId, method: "",
                                        payload: LiqiEncoder.encodeFields(fields)))
    }

    private func authGameRequest(msgId: UInt16, uuid: String = "game-uuid") -> Data {
        Data(LiqiEncoder.encodeRequest(
            method: ".lq.FastTest.authGame",
            fields: [.varint(field: 1, value: UInt64(accountId)), .string(field: 2, value: "token"),
                     .string(field: 3, value: uuid)],
            msgId: msgId))
    }

    private func prototype(_ name: String, _ fields: [LiqiField]) -> Data {
        var out: [UInt8] = [LiqiMsgType.notify.rawValue]
        out += LiqiEncoder.encodeStringField(field: 1, value: ".lq.ActionPrototype")
        let proto = LiqiEncoder.encodeFields([
            .varint(field: 1, value: 7), .string(field: 2, value: name),
            .bytes(field: 3, value: Array(liqiDecode(Data(LiqiEncoder.encodeFields(fields)))))
        ])
        out += LiqiEncoder.encodeLengthDelimited(field: 2, bytes: proto)
        return Data(out)
    }

    private func newRound(dora: String? = nil, doras: [String] = [], hand: [String]? = nil) -> Data {
        var fields: [LiqiField] = [.varint(field: 1, value: 0), .varint(field: 2, value: 0), .varint(field: 3, value: 0)]
        fields += (hand ?? Self.hand13).map { .string(field: 4, value: $0) }
        if let dora { fields.append(.string(field: 5, value: dora)) }
        fields.append(.bytes(field: 6, value: packed([25000, 25000, 25000, 25000])))
        fields.append(.varint(field: 8, value: 0))
        fields += doras.map { .string(field: 14, value: $0) }
        return prototype("ActionNewRound", fields)
    }

    private func discard(seat: Int, tile: String, doras: [String] = []) -> Data {
        prototype("ActionDiscardTile", [.varint(field: 1, value: UInt64(seat)), .string(field: 2, value: tile)]
                  + doras.map { .string(field: 8, value: $0) })
    }

    private func pon(seat: Int, tiles: [String], froms: [Int]) -> Data {
        prototype("ActionChiPengGang", [.varint(field: 1, value: UInt64(seat)), .varint(field: 2, value: 1)]
                  + tiles.map { .string(field: 3, value: $0) } + [.bytes(field: 4, value: packed(froms))])
    }

    private func kakan(seat: Int, tile: String) -> Data {
        prototype("ActionAnGangAddGang",
                  [.varint(field: 1, value: UInt64(seat)), .varint(field: 2, value: 2), .string(field: 3, value: tile)])
    }

    private func startedBridge(sanma: Bool = false) -> MajsoulBridge {
        let bridge = MajsoulBridge(faultState: LiqiParseFaultState(), operations: LiqiOperationStore())
        _ = authenticate(bridge, sanma: sanma)
        return bridge
    }

    private func authenticate(_ bridge: MajsoulBridge, sanma: Bool) -> [[String: Any]]? {
        _ = bridge.observeOutgoing(Data(LiqiEncoder.encodeRequest(method: ".lq.Lobby.oauth2Login", fields: [], msgId: 1)))
        _ = bridge.parse(response(msgId: 1, fields: [.varint(field: 2, value: UInt64(accountId))]))
        _ = bridge.observeOutgoing(authGameRequest(msgId: 41))
        return bridge.parse(response(msgId: 41, fields: [
            .bytes(field: 3, value: packed(sanma ? [3, 4, accountId] : [3, 4, accountId, 5]))]))
    }

    private func doraMarkers(_ events: [[String: Any]]?) -> [String] {
        (events ?? []).filter { $0["type"] as? String == "dora" }.compactMap { $0["dora_marker"] as? String }
    }

    private func eventTypes(_ events: [[String: Any]]?) -> [String] {
        (events ?? []).compactMap { $0["type"] as? String }
    }

    private func kan(_ type: UInt64, doras: [String] = []) -> Data {
        prototype("ActionAnGangAddGang", [.varint(field: 1, value: 0), .varint(field: 2, value: type),
                                         .string(field: 3, value: "1p")] + doras.map { .string(field: 6, value: $0) })
    }

    private func draw(_ doras: [String] = []) -> Data {
        prototype("ActionDealTile", [.varint(field: 1, value: 0)] + doras.map { .string(field: 6, value: $0) })
    }

    // 真實 Liqi 解碼、內建四麻模型與 HTTP 內容串接。用 URLProtocol 截取，沒有外部服務。
    func testHybridDaiminkanOnlyUploadsOnAuthorizedDrawAndDefersMarkerUntilDiscard() async throws {
        let operations = LiqiOperationStore()
        let bridge = MajsoulBridge(faultState: LiqiParseFaultState(), operations: operations)
        let start = try XCTUnwrap(authenticate(bridge, sanma: false))
        let seat = Self.ownSeat
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudMockURLProtocol.self]
        let answer = #"{"reaction":{"type":"dahai","actor":2,"pai":"6s"},"model":"4p-test"}"#
        CloudMockURLProtocol.reset(script: [(200, answer, [:]), (200, answer, [:])])
        defer { CloudMockURLProtocol.reset(script: []) }
        let local = try BundledCoreMLBot(playerId: UInt8(seat), hand: { ([], nil) })
        let cloud = CloudBot(local: local, playerId: UInt8(seat), is3P: false, configProvider: {
            CloudInferenceConfig(enabled: true, baseURL: "https://mock.invalid", apiKey: "isolated-fixture",
                                 model4P: "4p-test", model3P: "")
        }, serverAuthorization: { seq in
            operations.pending?.seat == seat && operations.pending?.sequence == seq
        }, clientConfiguration: config)
        @discardableResult
        func forward(_ frame: Data) async throws -> BotReaction? {
            let batch = try XCTUnwrap(bridge.parse(frame))
            var reaction: BotReaction?
            for event in batch { reaction = try await cloud.react(events: [event]) }
            return reaction
        }
        func uploaded(_ index: Int) throws -> [[String: Any]] {
            guard CloudMockURLProtocol.captured.indices.contains(index) else {
                XCTFail("缺少第 \(index + 1) 次請求")
                return []
            }
            let body = CloudMockURLProtocol.captured[index].body
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(json["player_id"] as? Int, seat)
            let events = try XCTUnwrap(json["events"] as? [[String: Any]])
            XCTAssertTrue(events.allSatisfy { $0[MJAIEventKey.oplistSequence] == nil })
            XCTAssertEqual(events.first?["names"] as? [String], (0..<4).map { "Player\($0)" })
            return events
        }

        _ = try await cloud.react(events: start)
        let hand = ["1m", "1m", "1m", "2m", "3m", "4m", "1s", "2s", "3s", "5p", "6p", "7p", "9p"]
        try await forward(newRound(dora: "9s", hand: hand))
        try await forward(discard(seat: 0, tile: "1m"))
        let kan: [LiqiField] = [.int(field: 1, value: seat), .int(field: 2, value: 2)]
            + Array(repeating: .string(field: 3, value: "1m"), count: 4)
            + [.bytes(field: 4, value: packed([0, seat, seat, seat]))]
        let noDecision = try await forward(prototype("ActionChiPengGang", kan))
        XCTAssertNil(noDecision)
        XCTAssertTrue(CloudMockURLProtocol.captured.isEmpty)
        let draw = prototype("ActionDealTile", [
            .int(field: 1, value: seat), .string(field: 2, value: "6s"),
            .message(field: 4, fields: [.int(field: 1, value: seat),
                        .message(field: 2, fields: [.int(field: 1, value: 1)])]),
            .string(field: 6, value: "9s"), .string(field: 6, value: "4p")])
        let rinshan = try await forward(draw)
        XCTAssertEqual(rinshan?.source, "cloud:4p-test")
        XCTAssertEqual(CloudMockURLProtocol.captured.count, 1)
        let first = try uploaded(0)
        XCTAssertEqual(eventTypes(first), ["start_game", "start_kyoku", "tsumo", "dahai", "daiminkan", "tsumo"])
        XCTAssertEqual(first.dropFirst(2).first?["pai"] as? String, "?")
        XCTAssertEqual(first.dropFirst(2).first?["actor"] as? Int, 0)
        try await forward(discard(seat: seat, tile: "6s", doras: ["9s", "4p"]))
        for seat in [3, 0, 1] {
            try await forward(prototype("ActionDealTile", [.int(field: 1, value: seat)]))
            try await forward(discard(seat: seat, tile: "8p"))
        }
        try await forward(draw)
        XCTAssertEqual(CloudMockURLProtocol.captured.count, 2)
        let second = try uploaded(1)
        XCTAssertEqual(Array(eventTypes(second).dropFirst(6).prefix(2)), ["dora", "dahai"])
        XCTAssertEqual(doraMarkers(second), ["4p"])
    }

    func testNonDealerSeesOneUnknownDealerDrawInBothGameSizes() throws {
        for sanma in [false, true] {
            let bridge = startedBridge(sanma: sanma)
            let events = try XCTUnwrap(bridge.parse(newRound(dora: "1m")))
            XCTAssertEqual(eventTypes(events), ["start_kyoku", "tsumo"])
            XCTAssertEqual(events.last?["actor"] as? Int, 0)
            XCTAssertEqual(events.last?["pai"] as? String, "?")
            XCTAssertEqual((events.first?["tehais"] as? [[String]])?.count, sanma ? 3 : 4)
            XCTAssertEqual(eventTypes(bridge.parse(discard(seat: 0, tile: "3p"))), ["dahai"])
        }
    }

    func testConsecutiveKansPreserveMarkerOrderRegardlessOfFirstArrival() {
        for kind in ["kakan", "daiminkan"] {
            for next: UInt64 in [3, 2] {
                for arrival in ["draw1", "kan2", "draw2"] {
                    let bridge = startedBridge()
                    _ = bridge.parse(newRound(dora: "1m"))
                    let opening: Data
                    if kind == "kakan" {
                        _ = bridge.parse(pon(seat: 0, tiles: ["1s", "1s", "1s"], froms: [3, 0, 0]))
                        opening = kakan(seat: 0, tile: "1s")
                    } else {
                        _ = bridge.parse(discard(seat: 3, tile: "1s"))
                        let body: [LiqiField] = [.int(field: 1, value: 0), .int(field: 2, value: 2)]
                            + Array(repeating: .string(field: 3, value: "1s"), count: 4)
                            + [.bytes(field: 4, value: packed([3, 0, 0, 0]))]
                        opening = prototype("ActionChiPengGang", body)
                    }
                    let first = bridge.parse(opening) ?? []
                    let rinshan = bridge.parse(draw(arrival == "draw1" ? ["1m", "2s"] : [])) ?? []
                    var fields: [LiqiField] = [
                        .int(field: 1, value: 0), .varint(field: 2, value: next), .string(field: 3, value: "9s")
                    ]
                    if arrival == "kan2" { fields += ["1m", "2s"].map { .string(field: 6, value: $0) } }
                    let second = bridge.parse(prototype("ActionAnGangAddGang", fields)) ?? []
                    let markers = ["1m", "2s", "3s"]
                    let replacement = bridge.parse(draw(markers)) ?? []
                    let commit = bridge.parse(discard(seat: 0, tile: "5p", doras: markers)) ?? []
                    let before = first + rinshan + second + replacement
                    let all = before + commit
                    let detail = all.map { ($0["dora_marker"] ?? $0["type"]) as? String ?? "?" }
                    let action = next == 3 ? "ankan" : "kakan"
                    let prefix = arrival == "draw2" ? [action, "2s"] : ["2s", action]
                    let tail = prefix + (next == 3 ? ["3s", "tsumo"] : ["tsumo", "3s"])
                    XCTAssertEqual(doraMarkers(second), arrival == "draw2" ? [] : ["2s"])
                    XCTAssertEqual(detail, [kind, "tsumo"] + tail + ["dahai"])
                    XCTAssertEqual(eventTypes(first + rinshan), [kind, "tsumo"])
                    XCTAssertEqual(doraMarkers(all), ["2s", "3s"])
                    if next == 3 {
                        XCTAssertEqual(doraMarkers(before), ["2s", "3s"])
                        XCTAssertEqual(eventTypes(commit), ["dahai"])
                    }
                }
            }
        }
    }

    func testEarlyOpenMarkerAndNextAnkanPacketReleaseExactlyOnce() {
        let bridge = startedBridge()
        _ = bridge.parse(newRound(dora: "1m"))
        _ = bridge.parse(kakan(seat: 0, tile: "7p"))
        XCTAssertEqual(eventTypes(bridge.parse(draw(["1m", "2p"]))), ["tsumo"])
        let markers = ["1m", "2p", "3s"]
        let closed = bridge.parse(kan(3, doras: markers))
        XCTAssertEqual(eventTypes(closed), ["dora", "ankan", "dora"])
        XCTAssertEqual(doraMarkers(closed), ["2p", "3s"])
        XCTAssertEqual(eventTypes(bridge.parse(draw(markers))), ["tsumo"])
        XCTAssertEqual(eventTypes(bridge.parse(discard(seat: 0, tile: "5s", doras: markers))), ["dahai"])
    }

    func testKanMarkersOnOnlyTheKanPacketAreNotLost() {
        let closed = startedBridge()
        _ = closed.parse(newRound(dora: "1m"))
        let early = closed.parse(kan(3, doras: ["1m", "2s"]))
        XCTAssertEqual(eventTypes(early), ["ankan", "dora"])
        XCTAssertEqual(doraMarkers(early), ["2s"])
        XCTAssertEqual(eventTypes(closed.parse(draw())), ["tsumo"])

        let open = startedBridge()
        _ = open.parse(newRound(dora: "1m"))
        XCTAssertEqual(eventTypes(open.parse(kan(2, doras: ["1m", "2s"]))), ["kakan"])
        XCTAssertEqual(eventTypes(open.parse(draw())), ["tsumo"])
        let commit = open.parse(discard(seat: 0, tile: "5p"))
        XCTAssertEqual(eventTypes(commit), ["dora", "dahai"])
        XCTAssertEqual(doraMarkers(commit), ["2s"])
    }

    func testAnkanRevealsOnceBeforeReplacementDrawOnEitherPacket() {
        for early in [false, true] {
            let bridge = startedBridge()
            _ = bridge.parse(newRound(dora: "1m"))
            let markers = ["1m", "2s"]
            let a = bridge.parse(kan(3, doras: early ? markers : [])) ?? []
            let b = bridge.parse(draw(markers)) ?? []
            XCTAssertEqual(eventTypes(a + b), ["ankan", "dora", "tsumo"])
            XCTAssertEqual(doraMarkers(a + b), ["2s"])
            XCTAssertEqual(eventTypes(bridge.parse(discard(seat: 0, tile: "7p", doras: markers))), ["dahai"])
        }
    }

    func testOpenKansHoldEarlyMarkersUntilCommitAndBeforeReach() {
        for frame in [kan(2, doras: ["1m", "2s"]), kan(2),
                      prototype("ActionChiPengGang", [.int(field: 1, value: 0), .int(field: 2, value: 2)]
                        + Array(repeating: .string(field: 3, value: "1p"), count: 4)
                        + [.bytes(field: 4, value: packed([1, 0, 0, 0]))])] {
            let bridge = startedBridge()
            _ = bridge.parse(newRound(dora: "1m"))
            XCTAssertEqual(bridge.parse(frame)?.count, 1)
            XCTAssertEqual(eventTypes(bridge.parse(draw(["1m", "2s"]))), ["tsumo"])
            let commit = bridge.parse(prototype("ActionDiscardTile", [
                .int(field: 1, value: 0), .string(field: 2, value: "5p"), .int(field: 3, value: 1),
                .string(field: 8, value: "1m"), .string(field: 8, value: "2s")]))
            XCTAssertEqual(eventTypes(commit), ["dora", "reach", "dahai"])
            XCTAssertEqual(doraMarkers(commit), ["2s"])
        }
    }

    func testKakanDoraOnKitaAndRoundReset() {
        let bridge = startedBridge(sanma: true)
        _ = bridge.parse(newRound(dora: "1m"))
        _ = bridge.parse(kan(2))
        _ = bridge.parse(draw())
        let kita = bridge.parse(prototype("ActionBaBei", [
            .int(field: 1, value: 0), .string(field: 6, value: "1m"), .string(field: 6, value: "2p")]))
        XCTAssertEqual(eventTypes(kita), ["dora", "nukidora"])
        XCTAssertEqual(doraMarkers(kita), ["2p"])
        _ = bridge.parse(kan(2, doras: ["1m", "2p", "4p"]))
        _ = bridge.parse(newRound(dora: "1s"))
        XCTAssertEqual(eventTypes(bridge.parse(discard(seat: 0, tile: "1p"))), ["dahai"])
    }

    func testMissingRoundEndDoesNotLeakDeclarationOrDiscarder() {
        let bridge = startedBridge()
        _ = bridge.parse(newRound(dora: "1m"))
        _ = bridge.parse(prototype("ActionDiscardTile", [
            .int(field: 1, value: 1), .string(field: 2, value: "5p"), .int(field: 3, value: 1)]))
        XCTAssertEqual(eventTypes(bridge.parse(newRound(dora: "2m"))), ["start_kyoku", "tsumo"])
        let pon = bridge.parse(pon(seat: 0, tiles: ["5p","5p","5p"], froms: []))
        XCTAssertNil(pon, "跨局不得沿用上一局捨牌，也不得猜測來源")
    }

    // MARK: - BR-03

    func testNewRoundWithBothDoraAndDorasKeepsNextKanDora() {
        let bridge = startedBridge()
        _ = bridge.parse(newRound(dora: "3p", doras: ["3p"]))

        let events = bridge.parse(discard(seat: 1, tile: "5p", doras: ["3p", "4p"]))

        XCTAssertEqual(doraMarkers(events), ["4p"], "field 5 與 field 14 並存時首張只算一次")
    }

    func testNewRoundWithOnlySingularDoraStillSeedsDoraList() {
        let bridge = startedBridge()
        let start = bridge.parse(newRound(dora: "3p"))
        XCTAssertEqual(start?.first?["dora_marker"] as? String, "3p")

        let events = bridge.parse(discard(seat: 1, tile: "5p", doras: ["3p", "4p"]))

        XCTAssertEqual(doraMarkers(events), ["4p"])
    }

    func testInvalidFirstDoraResetsPreviousRoundKanDoraCount() {
        let bridge = startedBridge()
        _ = bridge.parse(newRound(doras: ["1m"]))
        XCTAssertEqual(doraMarkers(bridge.parse(discard(seat: 1, tile: "5p", doras: ["1m", "2m", "3m"]))), ["2m", "3m"])

        let start = bridge.parse(newRound(doras: ["8z"]))
        XCTAssertEqual(start?.first?["type"] as? String, "start_kyoku", "測試前提：首張非法仍開局")
        let events = bridge.parse(discard(seat: 1, tile: "5p", doras: ["8z", "4p"]))

        XCTAssertEqual(doraMarkers(events), ["4p"], "上一局累積的 3 張不得讓這局的槓寶牌被吞掉")
    }

    func testNewRoundWithoutAnyDoraResetsPreviousRoundKanDoraCount() {
        let bridge = startedBridge()
        _ = bridge.parse(newRound(doras: ["1m"]))
        XCTAssertEqual(doraMarkers(bridge.parse(discard(seat: 1, tile: "5p", doras: ["1m", "2m", "3m"]))), ["2m", "3m"])

        _ = bridge.parse(newRound())
        let events = bridge.parse(discard(seat: 1, tile: "5p", doras: ["4p"]))

        XCTAssertEqual(doraMarkers(events), ["4p"], "新局沒帶任何寶牌時也要清掉上一局的清單")
    }

    func testNewRoundWithConflictingDoraAndDorasUsesDoras() {
        let bridge = startedBridge()

        let start = bridge.parse(newRound(dora: "3p", doras: ["5p"]))

        XCTAssertEqual(start?.first?["dora_marker"] as? String, "5p", "field 14（doras）為準")
    }

    // MARK: - BR-04

    func testAuthGameRequestParsedDataHasNoCredentials() {
        let bridge = MajsoulBridge(faultState: LiqiParseFaultState(), operations: LiqiOperationStore())

        _ = bridge.observeOutgoing(authGameRequest(msgId: 41))

        let data = bridge.lastParsed?["data"] as? [String: Any] ?? [:]
        XCTAssertNil(data["token"], "session token 不得留在 lastParsed")
        XCTAssertNil(data["accountId"], "ReqAuthGame.account_id 沒有讀取端，不解析")
        XCTAssertEqual(data["gameUuid"] as? String, "game-uuid")
    }

    // MARK: - BR-05

    func testGameIdentityMatchesSocketRequestAndNeverUsesSeatAlone() throws {
        let bridge = startedBridge()
        let normal = [3, 4, accountId, 5]
        func auth(_ uuid: String, _ socket: Int) {
            _ = bridge.observeOutgoing(authGameRequest(msgId: 91, uuid: uuid), socketId: socket)
        }
        func resume(_ players: [Int], _ socket: Int) throws -> Bool {
            let result = try XCTUnwrap(bridge.parse(response(msgId: 91, fields: [
                .bytes(field: 3, value: packed(players))]), socketId: socket)?.first)
            XCTAssertEqual(result["type"] as? String, "start_game")
            XCTAssertNil(result["gameUuid"])
            XCTAssertNil(result["token"])
            return result[MJAIEventKey.resumesGame] as? Bool == true
        }
        bridge.reset()
        auth("game-uuid", 2)
        auth("another", 3)
        XCTAssertTrue(try resume(normal, 2))
        XCTAssertFalse(try resume(normal, 3))
        auth("another", 1)
        XCTAssertFalse(try resume([3, accountId, 4, 5], 1), "座位已換")
        auth("another", 1)
        XCTAssertFalse(try resume([3, accountId, 4], 1), "人數已換")
        auth("", 1)
        XCTAssertFalse(try resume(normal, 1))
        auth("", 1)
        XCTAssertFalse(try resume(normal, 1), "空識別碼不能合併兩場")
        for _ in 0..<2 {
            auth("   ", 1)
            XCTAssertFalse(try resume(normal, 1), "空白字串也不代表同一場")
        }
        _ = authenticate(bridge, sanma: false)
        bridge.fullReset()
        XCTAssertNil(authenticate(bridge, sanma: false)?.first?[MJAIEventKey.resumesGame])
        _ = bridge.observeOutgoing(Data(LiqiEncoder.encodeRequest(method: ".lq.Lobby.oauth2Login",
                                                                  fields: [], msgId: 6)))
        _ = bridge.parse(response(msgId: 6, fields: [.int(field: 2, value: 765432)]))
        auth("game-uuid", 1)
        XCTAssertFalse(try resume([3, 4, 765432, 5], 1), "帳號已換")
    }

    func testReplayedRoundAfterResyncAndRepeatedGameOpening() async throws {
        let state = GameStore()
        let coordinator = NakiWebCoordinator(store: state)
        let bridge = MajsoulBridge(faultState: LiqiParseFaultState(), operations: LiqiOperationStore())
        defer { coordinator.eventStream.stopConsumer(); coordinator.deleteBot() }
        let send = try XCTUnwrap(coordinator.websocketHandler.onMJAIEvent)
        func waitFor(_ condition: () -> Bool) async throws {
            let limit = ProcessInfo.processInfo.systemUptime + 3
            while !condition() && ProcessInfo.processInfo.systemUptime < limit {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            XCTAssertTrue(condition(), "入口未完成指定階段")
        }
        func restore(_ id: UInt16) -> [[String: Any]] {
            var fields: [LiqiField] = [.int(field: 1, value: 0), .int(field: 2, value: 1)]
            fields += Self.hand13.map { .string(field: 4, value: $0) }
            fields += [.string(field: 5, value: "9s"), .bytes(field: 6, value: packed([25000, 25000, 25000, 25000]))]
            let actions: [(String, [LiqiField])] = [
                ("ActionNewRound", fields),
                ("ActionDiscardTile", [.int(field: 1, value: 1), .string(field: 2, value: "1p")])
            ]
            let restored: [LiqiField] = actions.map { name, data in
                .message(field: 2, fields: [.int(field: 1, value: 1), .string(field: 2, value: name),
                                            .bytes(field: 3, value: LiqiEncoder.encodeFields(data))])
            }
            _ = bridge.observeOutgoing(Data(LiqiEncoder.encodeRequest(method: ".lq.FastTest.syncGame", fields: [], msgId: id)))
            return bridge.parse(response(msgId: id, fields: [.message(field: 4, fields: restored)])) ?? []
        }
        let opening = try XCTUnwrap(authenticate(bridge, sanma: false))
        let first = try XCTUnwrap(bridge.parse(newRound(dora: "1s")))
        let end = try XCTUnwrap(bridge.parse(prototype("ActionNoTile", [])))
        let current = restore(122)
        XCTAssertEqual(eventTypes(opening), ["start_game"])
        XCTAssertEqual(eventTypes(current), ["start_kyoku", "tsumo", "dahai"])
        let pre = opening + first + end + current
        for e in pre { send(e) }
        try await waitFor { coordinator.eventStream.eventCount == pre.count && state.gameState.kyoku == 2 }
        let before = coordinator.eventStream.eventCount
        coordinator.websocketHandler.onWebSocketStatusChanged?(false)
        try await waitFor { !coordinator.eventStream.hasActiveConsumer }
        coordinator.websocketHandler.onWebSocketStatusChanged?(true)
        try await waitFor { coordinator.eventStream.hasActiveConsumer && state.isConnected }
        let replay = restore(123)
        XCTAssertEqual(eventTypes(replay), eventTypes(current))
        for e in replay { send(e) }
        // 一個新的非重播事件放在同一個序列入口末尾，作為消費完成的標記。
        send(["type": "reach_accepted", "actor": 1])
        try await waitFor { state.gameState.kyotaku == 1 }
        let afterRestore = coordinator.eventStream.eventCount
        let repeated = try XCTUnwrap(authenticate(bridge, sanma: false))
        XCTAssertEqual(eventTypes(repeated), ["start_game"])
        let priorGeneration = coordinator.bot.generation
        for e in repeated { send(e) }
        try await waitFor { coordinator.bot.generation != priorGeneration }
        let afterAuth = coordinator.eventStream.eventCount
        XCTAssertEqual(afterRestore, before + 1)
        XCTAssertEqual(afterAuth, afterRestore)
        try await waitFor { state.gameState.kyotaku == 1 && state.gameState.kyoku == 2 }
        _ = bridge.observeOutgoing(authGameRequest(msgId: 42, uuid: "another-game"))
        let newGame = try XCTUnwrap(bridge.parse(response(msgId: 42, fields: [
            .bytes(field: 3, value: packed([3, 4, accountId, 5]))])))
        for e in newGame { send(e) }
        try await waitFor { coordinator.eventStream.eventCount == 1 }
        XCTAssertEqual(state.gameState.kyoku, 0)
        XCTAssertEqual(state.autoPlaySeat, Self.ownSeat)
    }

    func testSyncGameReplayOfOwnActionsDoesNotCountAsEcho() {
        let bridge = startedBridge()
        _ = bridge.parse(newRound())
        let restore: [LiqiField] = [.message(field: 2, fields: [
            .varint(field: 1, value: 1), .string(field: 2, value: "ActionDiscardTile"),
            .bytes(field: 3, value: LiqiEncoder.encodeFields([
                .varint(field: 1, value: UInt64(Self.ownSeat)), .string(field: 2, value: "5p")]))])]
        let before = SelfActionEchoTracker.shared.count

        _ = bridge.observeOutgoing(Data(LiqiEncoder.encodeRequest(method: ".lq.FastTest.syncGame", fields: [], msgId: 120)))
        let events = bridge.parse(response(msgId: 120, fields: [.message(field: 4, fields: restore)]))

        XCTAssertEqual(events?.last?["type"] as? String, "dahai", "測試前提：歷史動作照常轉成事件")
        XCTAssertEqual(SelfActionEchoTracker.shared.count, before, "重放的歷史自家動作不是伺服器對這次送出的回音")

        _ = bridge.parse(discard(seat: Self.ownSeat, tile: "6p"))
        XCTAssertEqual(SelfActionEchoTracker.shared.count, before + 1, "重放結束後的即時動作照常計數")
    }

    // MARK: - BR-07

    private func kakanConsumed(ponTiles: [String], froms: [Int], kakanTile: String) -> [String]? {
        let bridge = startedBridge()
        _ = bridge.parse(newRound())
        _ = bridge.parse(pon(seat: 1, tiles: ponTiles, froms: froms))
        let events = bridge.parse(kakan(seat: 1, tile: kakanTile))
        return events?.first { $0["type"] as? String == "kakan" }?["consumed"] as? [String]
    }

    func testKakanConsumedComesFromRecordedPonWithoutRedFive() {
        let consumed = kakanConsumed(ponTiles: ["5m", "5m", "5m"], froms: [1, 1, 0], kakanTile: "5m")
        XCTAssertEqual(consumed, ["5m", "5m", "5m"], "原碰沒有赤五就不得推定有")
    }

    func testKakanConsumedKeepsRedFiveOfRecordedPon() {
        let consumed = kakanConsumed(ponTiles: ["0m", "5m", "5m"], froms: [1, 1, 0], kakanTile: "5m")
        XCTAssertEqual(consumed?.sorted(), ["5m", "5m", "5mr"])
    }

    func testKakanOfRedFiveAfterPlainPonKeepsPlainConsumed() {
        let consumed = kakanConsumed(ponTiles: ["5p", "5p", "5p"], froms: [1, 1, 0], kakanTile: "0p")
        XCTAssertEqual(consumed, ["5p", "5p", "5p"])
    }

    func testKakanUsesThePonOfTheSameActorAndTile() {
        let bridge = startedBridge()
        _ = bridge.parse(newRound())
        _ = bridge.parse(pon(seat: 0, tiles: ["0m", "5m", "5m"], froms: [0, 0, 3]))
        _ = bridge.parse(pon(seat: 1, tiles: ["5m", "5m", "5m"], froms: [1, 1, 0]))

        let events = bridge.parse(kakan(seat: 1, tile: "5m"))

        XCTAssertEqual(events?.first?["consumed"] as? [String], ["5m", "5m", "5m"])
    }

    func testKakanWithoutRecordedPonFallsBackToInference() {
        let bridge = startedBridge()
        _ = bridge.parse(newRound())

        let events = bridge.parse(kakan(seat: 1, tile: "5m"))

        XCTAssertEqual(events?.first?["consumed"] as? [String], ["5mr", "5m", "5m"], "沒有碰紀錄（例如重連）維持舊推定")
    }

    func testKakanAfterPonWithoutFromsUsesExactDiscardAndRecordedTiles() {
        let bridge = startedBridge()
        _ = bridge.parse(newRound())
        _ = bridge.parse(discard(seat: 0, tile: "5m"))
        let ponEvents = bridge.parse(pon(seat: 1, tiles: ["0m", "5m", "5m"], froms: []))
        XCTAssertEqual(ponEvents?.first?["pai"] as? String, "5m")
        XCTAssertEqual(ponEvents?.first?["consumed"] as? [String], ["5mr", "5m"])
        let events = bridge.parse(kakan(seat: 1, tile: "5m"))
        XCTAssertEqual(events?.first?["consumed"] as? [String], ["5mr", "5m", "5m"])
    }

    private func snapshotSync(_ bridge: MajsoulBridge) {
        let snapshot = LiqiEncoder.encodeFields(
            [.varint(field: 1, value: 0), .varint(field: 2, value: 0)]
            + Self.hand13.map { .string(field: 6, value: $0) }
            + (0..<4).map { _ in .message(field: 9, fields: [.int(field: 1, value: 25000)]) })
        _ = bridge.observeOutgoing(Data(LiqiEncoder.encodeRequest(method: ".lq.FastTest.syncGame", fields: [], msgId: 121)))
        _ = bridge.parse(response(msgId: 121, fields: [.message(field: 4, fields: [.bytes(field: 1, value: snapshot)])]))
    }

    private func staleKakanConsumed(afterPonBy seat: Int = 1, _ clear: (MajsoulBridge) -> Void) -> [String]? {
        let bridge = startedBridge()
        _ = bridge.parse(newRound())
        _ = bridge.parse(pon(seat: seat, tiles: ["5m", "5m", "5m"], froms: [1, 1, 0]))
        clear(bridge)
        let events = bridge.parse(kakan(seat: seat, tile: "5m"))
        return events?.first { $0["type"] as? String == "kakan" }?["consumed"] as? [String]
    }

    private let inferred = ["5mr", "5m", "5m"]

    func testKakanConsumesTheRecordedPonOnlyOnce() {
        let consumed = staleKakanConsumed { bridge in _ = bridge.parse(self.kakan(seat: 1, tile: "5m")) }

        XCTAssertEqual(consumed, inferred, "原碰已被上一次加槓用掉，不得再被查到")
    }

    func testNewRoundClearsRecordedPons() {
        XCTAssertEqual(staleKakanConsumed { _ = $0.parse(self.newRound()) }, inferred)
    }

    func testResetClearsRecordedPons() {
        XCTAssertEqual(staleKakanConsumed { $0.reset() }, inferred)
    }

    private func snapshotMeld(_ kind: Int?, _ tiles: [String], _ sources: [Int],
                              unpacked: Bool = false) -> LiqiField {
        var fields: [LiqiField] = []
        if let kind { fields.append(.int(field: 1, value: kind)) }
        fields += tiles.map { .string(field: 2, value: $0) }
        fields += unpacked ? sources.map { .int(field: 3, value: $0) }
                           : [.bytes(field: 3, value: packed(sources))]
        return .message(field: 5, fields: fields)
    }

    private func snapshot(_ bridge: MajsoulBridge, hand: [String], melds: [Int: [LiqiField]],
                          turn: Int = 2, players: Int = 4) -> [[String: Any]] {
        var frame: [LiqiField] = [.int(field: 4, value: turn)]
        frame += hand.map { .string(field: 6, value: $0) }
        frame.append(.string(field: 7, value: "9s"))
        for player in 0..<players {
            frame.append(.message(field: 9, fields: [.int(field: 1, value: players == 3 ? 35000 : 25000)]
                + (melds[player] ?? [])))
        }
        _ = bridge.observeOutgoing(Data(LiqiEncoder.encodeRequest(method: ".lq.FastTest.syncGame",
                                                                  fields: [], msgId: 122)))
        return bridge.parse(response(msgId: 122, fields: [
            .message(field: 4, fields: [.message(field: 1, fields: frame)])
        ])) ?? []
    }

    func testSnapshotNeverInventsDrawAfterPossibleCall() throws {
        for count in [14, 11, 8, 5, 2] {
            let bridge = startedBridge()
            let tiles = Array((Self.hand13 + ["9p"]).prefix(count))
            let melds = (14 - count) / 3
            let pons = ["1s", "2s", "3s", "4s"].prefix(melds).map {
                snapshotMeld(1, [$0, $0, $0], [1, 2, 2])
            }
            let result = snapshot(bridge, hand: tiles, melds: [2: pons])
            let allHands = try XCTUnwrap(result.first?["tehais"] as? [[String]])
            let expected = ["start_kyoku"] + Array(repeating: "pon", count: melds)
            if melds == 0 {
                XCTAssertEqual(allHands[Self.ownSeat], Array(tiles.dropLast()))
                XCTAssertEqual(result.last?["pai"] as? String, tiles.last)
                XCTAssertEqual(eventTypes(result), expected + ["tsumo"])
            } else {
                XCTAssertEqual(allHands[Self.ownSeat], tiles)
                XCTAssertEqual(eventTypes(result), expected)
            }
            let waiting = snapshot(bridge, hand: Array(tiles.dropLast()), melds: [2: pons], turn: 1)
            XCTAssertEqual(eventTypes(waiting), expected)
        }
    }

    func testSnapshotMeldsRebuildYonmaWaitsAndNeverConsumeStandingTiles() async throws {
        let bridge = startedBridge()
        let hand = ["1p", "2p", "3p", "4p", "5p", "6p", "1s", "2s", "3s", "1z"]
        let pon = snapshotMeld(1, ["0s", "5s", "5s"], [2, 1, 2], unpacked: true)
        let other = snapshotMeld(1, ["7s", "7s", "7s"], [0, 0, 3])
        let events = snapshot(bridge, hand: hand, melds: [0: [other], 2: [pon]], turn: 0)
        XCTAssertEqual(eventTypes(events), ["start_kyoku", "pon", "pon"])
        XCTAssertEqual(events.last?["consumed"] as? [String], ["5sr", "5s"])
        XCTAssertEqual(events.last?["target"] as? Int, 1)
        let position = YonmaPosition(playerId: Self.ownSeat)
        for e in events {
            let decoded = try JSONDecoder().decode(MJAIEvent.self, from: JSONSerialization.data(withJSONObject: e))
            let decision = try position.apply(decoded, restoring: e[MJAIEventKey.fromSnapshot] as? Bool == true)
            XCTAssertNil(decision)
        }
        let state = position.state
        XCTAssertEqual(state.tehai.reduce(0, +), 10)
        XCTAssertEqual(state.tehaiLenDiv3, 3)
        XCTAssertEqual(state.shanten, 0)
        XCTAssertTrue(state.waits[27], "重建副露後必須重算聽東")
        XCTAssertEqual(state.pons, [22])
        XCTAssertEqual(state.tilesSeen[22], 3)
        XCTAssertEqual(state.tilesSeen[24], 3)
        XCTAssertTrue(state.akasSeen[2])
        XCTAssertFalse(state.akasInHand[2])
        XCTAssertFalse(state.isMenzen)
        XCTAssertFalse(state.lastCans.canDiscard)
        XCTAssertFalse(state.atRinshan)
        let upgraded = bridge.parse(kakan(seat: 2, tile: "5s"))
        XCTAssertEqual(upgraded?.first?["consumed"] as? [String], ["5sr", "5s", "5s"])

        // 已碰的牌仍可有第四張留在手中。三層都不得再扣一次。
        var same = hand
        same[0] = "5s"
        let red = snapshot(bridge, hand: same + ["6s"], melds: [2: [pon]])
        let controller = NativeBotController(operations: LiqiOperationStore())
        try controller.createBot(playerId: 2, is3P: false)
        defer { controller.deleteBot() }
        for event in red {
            let reply = try await controller.react(event: event)
            XCTAssertNil(reply)
            XCTAssertTrue(controller.lastRecommendations.isEmpty)
        }
        XCTAssertEqual(controller.tehaiMjai.count, 11)
        XCTAssertTrue(controller.tehaiMjai.contains("5s"))
        XCTAssertTrue(controller.tehaiMjai.contains("6s"))
        XCTAssertNil(controller.lastTsumo)
        _ = try await controller.react(event: ["type": "dahai", "actor": 2, "pai": "6s", "tsumogiri": false])
        XCTAssertEqual(controller.tehaiMjai.count, 10)
        XCTAssertFalse(controller.tehaiMjai.contains("6s"))
        XCTAssertNil(controller.lastRecommendationsOplistSequence)
    }

    func testSnapshotMeldsRebuildSanmaAndDisableIncompleteCloudWindow() async throws {
        let bridge = startedBridge(sanma: true)
        let engine = SanmaEngine(seat: 2, forward: { _ in
            XCTFail("重建時不能推論")
            return [Float](repeating: 0, count: SanmaActionCodec.count)
        })
        let bot = try AkagiSanmaBot(playerId: 2, snapshot: { nil }, engine: engine)
        let hand = ["1p", "2p", "3p", "4p", "5p", "6p", "1s", "2s", "5s", "1z", "6s"]
        let pon = snapshotMeld(1, ["5s", "0s", "5s"], [2, 1, 2])
        let events = snapshot(bridge, hand: hand, melds: [2: [pon]], players: 3)
        XCTAssertEqual(eventTypes(events), ["start_kyoku", "pon"])
        var stream = KyokuStreamAccumulator()
        stream.accumulate(["type": "start_game", "id": 2, "is3P": true])
        for event in events {
            stream.accumulate(event)
            let reply = try await bot.react(events: [event])
            XCTAssertNil(reply)
        }
        XCTAssertEqual(engine.state.players[2].melds.count, 1)
        XCTAssertEqual(engine.state.players[2].hand.count, 11)
        XCTAssertTrue(engine.state.players[2].hand.contains(try XCTUnwrap(SanmaTiles.tid(mjai: "5s"))))
        XCTAssertNil(engine.state.drawnTile)
        XCTAssertEqual(engine.state.drawable, 55)
        XCTAssertFalse(engine.state.legalActions().contains { $0.kind == .discard && $0.tile == SanmaTiles.tid(mjai: "5s") })
        XCTAssertFalse(stream.hasUploadableWindow)
        stream.accumulate(["type": "dahai", "actor": 2, "pai": "6s"])
        XCTAssertEqual(stream.events.count, 1)
        stream.accumulate(["type": "start_kyoku", "kyoku": 2, "honba": 0])
        XCTAssertTrue(stream.hasUploadableWindow)
        XCTAssertEqual(stream.events.count, 2)
    }

    func testSnapshotSequenceAndBothKansRespectOwnershipAndVisibility() throws {
        let bridge = startedBridge()
        let chi = snapshotMeld(nil, ["4p", "0p", "6p"], [2, 2, 1])
        let open = snapshotMeld(2, Array(repeating: "7p", count: 4), [2, 2, 0, 2])
        let closed = snapshotMeld(3, Array(repeating: "8p", count: 4), [2, 2, 2, 2])
        let events = snapshot(bridge, hand: ["1p", "2p", "3p", "1z"], melds: [2: [chi, open, closed]])
        XCTAssertEqual(eventTypes(events), ["start_kyoku", "chi", "daiminkan", "ankan"])
        let position = YonmaPosition(playerId: 2)
        for e in events {
            let decoded = try JSONDecoder().decode(MJAIEvent.self, from: JSONSerialization.data(withJSONObject: e))
            _ = try position.apply(decoded, restoring: true)
        }
        XCTAssertEqual(position.state.chis, [12])
        XCTAssertEqual(position.state.minkans, [15])
        XCTAssertEqual(position.state.ankans, [16])
        XCTAssertEqual(position.state.tilesSeen[16], 4)
        XCTAssertEqual(position.state.tehaiLenDiv3, 1)
        XCTAssertTrue(position.state.waits[27])
        XCTAssertFalse(position.state.atRinshan)
        XCTAssertFalse(position.state.canWRiichi)
    }

    func testBrokenSnapshotMeldRevokesOldOfferAndCannotLeakPartialPons() throws {
        let ops = LiqiOperationStore()
        let faults = LiqiParseFaultState()
        let bridge = MajsoulBridge(faultState: faults, operations: ops)
        _ = authenticate(bridge, sanma: false)
        let hand = Array(Self.hand13.prefix(10))
        let triplet = ["5p", "5p", "5p"]
        let good = snapshotMeld(1, triplet, [1, 2, 2])
        let invalid = [
            snapshotMeld(1, triplet, [1, 2]), snapshotMeld(1, triplet, [2, 2, 2]),
            snapshotMeld(1, triplet, [4, 2, 2]), snapshotMeld(1, triplet, [1, 1, 2]),
            snapshotMeld(98, triplet, [1, 2, 2]), snapshotMeld(1, ["1p", "2p", "3p"], [1, 2, 2]),
            snapshotMeld(1, ["5p", "8z", "5p"], [1, 2, 2]),
            snapshotMeld(0, ["1p", "2p", "3p"], [0, 2, 2]),
            snapshotMeld(0, ["1p", "2s", "3p"], [1, 2, 2])
        ]
        for bad in invalid {
            ops.record(seat: 2, operations: [.init(type: .discard)])
            XCTAssertTrue(snapshot(bridge, hand: hand, melds: [2: [bad]]).isEmpty)
            XCTAssertNil(ops.pending)
            XCTAssertEqual(faults.blocking?.site, "GameSnapshot.players.mings")
            XCTAssertEqual(eventTypes(snapshot(bridge, hand: hand, melds: [2: [good]])), ["start_kyoku", "pon"])
            XCTAssertNil(faults.blocking)
        }
        XCTAssertTrue(snapshot(bridge, hand: hand + ["7p"], melds: [2: [good]], turn: 1).isEmpty)
        XCTAssertTrue(snapshot(bridge, hand: hand + ["7p", "8p"], melds: [2: [good]]).isEmpty)
        XCTAssertTrue(snapshot(bridge, hand: hand, melds: [2: [good, good]]).isEmpty)
        XCTAssertTrue(snapshot(bridge, hand: hand + ["broken"], melds: [2: [good]]).isEmpty)
        let sanma = startedBridge(sanma: true)
        let chi = snapshotMeld(0, ["1p", "2p", "3p"], [1, 2, 2])
        XCTAssertTrue(snapshot(sanma, hand: hand, melds: [2: [chi]], players: 3).isEmpty)
    }

    func testSnapshotRestartClearsRecordedPons() {
        XCTAssertEqual(staleKakanConsumed { self.snapshotSync($0) }, inferred)
    }

    func testSnapshotWithoutDorasResetsPreviousKanDoraCount() {
        let bridge = startedBridge()
        _ = bridge.parse(newRound(doras: ["1m"]))
        XCTAssertEqual(doraMarkers(bridge.parse(discard(seat: 1, tile: "5p", doras: ["1m", "2m", "3m"]))), ["2m", "3m"])

        snapshotSync(bridge)
        let events = bridge.parse(discard(seat: 1, tile: "5p", doras: ["4p"]))

        XCTAssertEqual(doraMarkers(events), ["4p"], "快照沒帶寶牌時不得沿用上一局的清單")
    }

    // MARK: - BR-08

    func testFailedSendRevokesMsgIdRegistration() async {
        let sender = LiqiActionSender()
        sender.sendHandler = { _ in .failure("no_open_majsoul_connection") }

        let failed = await sender.send(LiqiRequestBuilder.pon())

        XCTAssertFalse(failed.success)
        XCTAssertFalse(LiqiMsgIdAllocator.shared.isIssued(failed.msgId))
    }

    func testMissingSendHandlerRevokesMsgIdRegistration() async {
        let result = await LiqiActionSender().send(LiqiRequestBuilder.pon())

        XCTAssertEqual(result.detail, "no_send_handler")
        XCTAssertFalse(LiqiMsgIdAllocator.shared.isIssued(result.msgId))
    }

    func testSuccessfulSendKeepsMsgIdRegistration() async {
        let sender = LiqiActionSender()
        sender.sendHandler = { _ in LiqiRawSendResult(success: true, detail: nil) }

        let result = await sender.send(LiqiRequestBuilder.pon())

        XCTAssertTrue(LiqiMsgIdAllocator.shared.isIssued(result.msgId))
        _ = LiqiMsgIdAllocator.shared.claim(result.msgId)
    }

    func testDefiniteFailuresRevokeMsgIdRegistration() async {
        for detail in ["no_game_gateway_connection", "invalid_base64", "decode_failed: x", "empty_payload", "send_failed: y"] {
            let sender = LiqiActionSender()
            sender.sendHandler = { _ in .failure(detail) }

            let result = await sender.send(LiqiRequestBuilder.pon())

            XCTAssertFalse(LiqiMsgIdAllocator.shared.isIssued(result.msgId), detail)
        }
    }

    func testAmbiguousFailuresKeepMsgIdRegistration() async {
        for detail in ["js_error: boom", "unparsable_js_result", "runtime_deallocated"] {
            let sender = LiqiActionSender()
            sender.sendHandler = { _ in .failure(detail) }

            let result = await sender.send(LiqiRequestBuilder.pon())

            XCTAssertTrue(LiqiMsgIdAllocator.shared.isIssued(result.msgId), "\(detail)：JS 可能已送出，不得撤銷")
            _ = LiqiMsgIdAllocator.shared.claim(result.msgId)
        }
    }

    // MARK: - BR-09

    func testRecordedStartGameUsesCloudPlaceholderNames() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("irc2-recorder-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let recorder = GameRecorder(directory: dir)
        let event: [String: Any] = ["type": "start_game", "id": 2, "is3P": false,
                                    "names": ["NickA", "NickB", "NickC", "NickD"]]

        recorder.startGame()
        recorder.record(event)
        recorder.record(["type": "end_game"])
        let url = try XCTUnwrap(recorder.finishGame())

        let recorded = try XCTUnwrap(GameRecorder.load(url).first)
        let cloud = KyokuStreamAccumulator.apiEvent(event, is3P: false)
        XCTAssertEqual(recorded["names"] as? [String], cloud["names"] as? [String])
        XCTAssertEqual(recorded["names"] as? [String], ["Player0", "Player1", "Player2", "Player3"])
        XCTAssertEqual(recorded["id"] as? Int, 2, "座位與三麻旗標照舊，replay 要用")
        XCTAssertEqual(recorded["is3P"] as? Bool, false)
        XCTAssertFalse(String(data: try Data(contentsOf: url), encoding: .utf8)!.contains("Nick"))
    }
}

// MARK: - 快照的牌數與後續操作

extension Irc2BridgeTests {
    func testRestoredPlainPonIsNotReplacedByAnInferredRedFive() throws {
        let bridge = startedBridge()
        let hand = Array(Self.hand13.prefix(10))
        let plain = ["5s", "5s", "5s"]
        let pon = snapshotMeld(1, plain, [1, 2, 2])
        XCTAssertEqual(eventTypes(snapshot(bridge, hand: hand, melds: [2: [pon]])), ["start_kyoku", "pon"])
        let upgraded = try XCTUnwrap(bridge.parse(kakan(seat: 2, tile: "5s"))?.first)
        XCTAssertEqual(upgraded["consumed"] as? [String], plain, "快照已有三張普通五，不可自行補赤五")
        let repeated = try XCTUnwrap(bridge.parse(kakan(seat: 2, tile: "5s"))?.first)
        XCTAssertEqual(repeated["consumed"] as? [String], ["5sr", "5s", "5s"], "原碰記錄只使用一次")
    }

    func testRestoredSanmaWaitsAndNextAuthorizedDrawForEveryMeldCount() async throws {
        let bridge = startedBridge(sanma: true)
        let store = LiqiOperationStore()
        let engine = SanmaEngine(seat: 2, forward: { _ in
            var logits = [Float](repeating: 0, count: SanmaActionCodec.count)
            logits[56] = 10
            return logits
        })
        let bot = try AkagiSanmaBot(playerId: 2, snapshot: { store.pending }, engine: engine)
        let runs = ["1p", "2p", "3p", "4p", "5p", "6p", "1s", "2s", "3s"]
        for n in 1...4 {
            store.clear()
            let hand = Array(runs.prefix(12 - 3 * n)) + ["1z"]
            let pons = ["4s", "5s", "6s", "7s"].prefix(n).map { snapshotMeld(1, [$0, $0, $0], [1, 2, 2]) }
            let events = snapshot(bridge, hand: hand, melds: [2: pons], turn: 1, players: 3)
            let restored = try await bot.react(events: events)
            XCTAssertNil(restored)
            XCTAssertEqual(engine.state.players[2].melds.count, n)
            XCTAssertEqual(engine.state.encInput().waits, [27], "副露 \(n) 組後仍應聽東")
            let live = store.record(seat: 2, operations: [.init(type: .tsumo)], contextTile: "1z", source: "ActionDealTile")
            let reply = try await bot.react(events: [["type": "tsumo", "actor": 2, "pai": "E",
                                                      MJAIEventKey.oplistSequence: live.sequence]])
            XCTAssertEqual(reply?.action?["type"] as? String, "hora")
            XCTAssertEqual(reply?.action?["target"] as? Int, 2)
        }
    }

    func testRestoredYonmaWaitsAndNextAuthorizedDrawForEveryMeldCount() async throws {
        let ops = LiqiOperationStore()
        let bridge = MajsoulBridge(faultState: LiqiParseFaultState(), operations: ops)
        let start = try XCTUnwrap(authenticate(bridge, sanma: false)?.first)
        let controller = NativeBotController(operations: ops)
        try controller.createBot(playerId: 2, is3P: false)
        defer { controller.deleteBot() }
        _ = try await controller.react(event: start, requireLiveAuthorization: true)
        let runs = ["1p", "2p", "3p", "4p", "5p", "6p", "1s", "2s", "3s"]
        for n in 1...4 {
            let hand = Array(runs.prefix(12 - 3 * n)) + ["1z"]
            let pons = ["5z", "4s", "6s", "7s"].prefix(n).map { snapshotMeld(1, [$0, $0, $0], [1, 2, 2]) }
            let events = snapshot(bridge, hand: hand, melds: [2: pons], turn: 1)
            let position = YonmaPosition(playerId: 2)
            for event in events {
                let decoded = try JSONDecoder().decode(MJAIEvent.self, from: JSONSerialization.data(withJSONObject: event))
                _ = try position.apply(decoded, restoring: true)
                _ = try await controller.react(event: event, requireLiveAuthorization: true)
            }
            XCTAssertNil(ops.pending)
            XCTAssertNil(controller.lastRecommendationsOplistSequence)
            XCTAssertEqual(controller.tehaiMjai.count, 13 - 3 * n)
            XCTAssertEqual(position.state.tehaiLenDiv3, 4 - n)
            XCTAssertEqual(position.state.shanten, 0)
            XCTAssertTrue(position.state.waits[27], "副露 \(n) 組後仍應聽東")
            let next = prototype("ActionDealTile", [
                .int(field: 1, value: 2), .string(field: 2, value: "1z"),
                .message(field: 4, fields: [.int(field: 1, value: 2),
                                           .message(field: 2, fields: [.int(field: 1, value: 8)])])
            ])
            let draw = try XCTUnwrap(bridge.parse(next)?.first)
            let offer = try XCTUnwrap(ops.pending)
            _ = try await controller.react(event: draw, requireLiveAuthorization: true)
            XCTAssertEqual(controller.lastTsumo, "E")
            XCTAssertEqual(controller.lastRecommendationsOplistSequence, offer.sequence)
            XCTAssertFalse(controller.lastRecommendations.isEmpty)
            XCTAssertEqual(AutoPlayDecisionResolver.resolve(snapshot: offer, recommendations: controller.lastRecommendations,
                            mode: .auto, seat: 2, isSanma: false, recommendationsOplistSequence: offer.sequence),
                           .send(action: .hora, tile: "1z"))
        }
    }

    func testValidHandSizeCannotHideFiveCopiesAcrossHandsAndMelds() {
        let bridge = startedBridge()
        let plain = snapshotMeld(1, ["5s", "5s", "5s"], [1, 2, 2])
        let foreign = snapshotMeld(1, ["5s", "5s", "0s"], [1, 0, 0])
        let ten = Array(Self.hand13.prefix(10))
        // 張數與副露數一致，單獨驗牌種與赤五合算後的實體上限。
        XCTAssertTrue(snapshot(bridge, hand: Array(ten.prefix(7)), melds: [2: [plain, plain]]).isEmpty)
        XCTAssertTrue(snapshot(bridge, hand: ten, melds: [0: [foreign], 2: [plain]]).isEmpty)
        XCTAssertTrue(snapshot(bridge, hand: Array(ten.prefix(8)) + ["5s", "0s"], melds: [2: [plain]]).isEmpty)
        let four = snapshot(bridge, hand: Array(ten.prefix(9)) + ["0s"], melds: [2: [plain]])
        XCTAssertEqual(eventTypes(four), ["start_kyoku", "pon"])
    }
}

extension Irc2BridgeTests {
    @MainActor private final class FlowProbe: BotResponseObserving {
        let engine: AutoPlayEngine
        var begins = 0
        var ends = 0
        var sessions = 0
        init(_ engine: AutoPlayEngine) { self.engine = engine }
        nonisolated deinit {}
        func botDidRespond() { engine.recommendationsDidChange() }
        func botDidReset() {}
        func sessionDidChange() { sessions += 1; engine.gameDidEnd() }
        func roundDidBegin() { begins += 1; engine.roundDidBegin() }
        func roundDidEnd() { ends += 1; engine.roundDidEnd() }
        func gameDidEnd() { engine.gameDidEnd() }
    }
    private func waitProbe(_ name: String, _ condition: () -> Bool) async throws {
        let limit = ProcessInfo.processInfo.systemUptime + 20
        while !condition(), ProcessInfo.processInfo.systemUptime < limit {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        guard condition() else { XCTFail(name); throw CancellationError() }
    }
    private func probeOffer(_ types: [Int], field: Int = 4) -> LiqiField {
        var fields: [LiqiField] = [.int(field: 1, value: Self.ownSeat), .int(field: 5, value: 5000)]
        fields += types.map { .message(field: 2, fields: [.int(field: 1, value: $0)]) }
        return .message(field: field, fields: fields)
    }
    /// Exercise the real serial intake, including a non-MJAI boundary from the attached bridge.
    func testRejectedOpeningsRetirePreviousAckWithoutFabricatingARoundOrLosingHora() async throws {
        for kind in ["bad-start", "bad-dealer", "bad-sync"] {
            let store = LiqiOperationStore.shared
            store.reset()
            let state = GameStore()
            let coordinator = NakiWebCoordinator(store: state)
            let bridge = coordinator.websocketHandler.majsoulBridge
            let forward = try XCTUnwrap(coordinator.websocketHandler.onMJAIEvent)
            let sender = LiqiActionSender()
            var hora = 0, confirmations = 0
            sender.sendHandler = { _ in
                hora += 1
                return .init(success: true, detail: "fixture")
            }
            var timing = AutoPlayEngine.Timing()
            timing.poll = 0.01
            timing.actionAwaitResponseMs = 0
            timing.confirmGrace = 0
            timing.confirmSend = {
                confirmations += 1
                let method = ".lq.FastTest.confirmNewRound"
                return .init(sent: .init(method: method, msgId: 60001, byteCount: 20,
                                         success: true, detail: "fixture"),
                             response: .init(msgId: 60001, method: method, fields: [:], receivedAt: Date()))
            }
            let engine = AutoPlayEngine(store: store, sender: sender, timing: timing, context: {
                .init(mode: kind == "bad-dealer" ? .fullAuto : .auto, recommendations: state.recommendations,
                      seat: state.autoPlaySeat, recommendationsOplistSequence: state.recommendationsOplistSequence)
            })
            let probe = FlowProbe(engine)
            coordinator.observer = probe
            defer {
                engine.stop()
                coordinator.eventStream.stopConsumer()
                coordinator.deleteBot()
                bridge.fullReset()
                store.reset()
            }
            for event in try XCTUnwrap(authenticate(bridge, sanma: false)) { forward(event) }
            try await waitProbe("bot ready") { coordinator.eventStream.hasActiveConsumer && probe.sessions == 1 }
            for event in try XCTUnwrap(bridge.parse(newRound(dora: "9s"))) { forward(event) }
            for event in try XCTUnwrap(bridge.parse(prototype("ActionNoTile", []))) { forward(event) }
            try await waitProbe("first hand ended") { probe.begins == 1 && probe.ends == 1 }
            let ack = await engine.runConfirmCycle()
            XCTAssertEqual(ack, .dispatched(.confirmed(attempts: 1)))
            XCTAssertEqual(confirmations, 1)
            XCTAssertNil(bridge.parse(prototype("ActionNotRecognized", [])))
            XCTAssertTrue(engine.confirmPending)
            let ready = ["5z","5z","5z","4m","5m","6m","1p","2p","3p","2s","3s","4s","5s"]
            if kind == "bad-sync" {
                let invalid = snapshotMeld(99, ["1s","1s","1s"], [0,0,1])
                XCTAssertTrue(snapshot(bridge, hand: ready, melds: [0: [invalid]], turn: 1).isEmpty)
            } else {
                let dealer = kind == "bad-dealer"
                var fields: [LiqiField] = [.int(field: 2, value: dealer ? Self.ownSeat : 1),
                                          .string(field: 5, value: "9s")]
                fields += (ready + (dealer ? ["5s"] : [])).map { .string(field: 4, value: $0) }
                fields.append(.bytes(field: 6, value: packed([25000,25000,25000])))
                if dealer { fields.append(probeOffer([1,8], field: 7)) }
                XCTAssertNil(bridge.parse(prototype("ActionNewRound", fields)))
            }
            if kind != "bad-dealer" {
                let offer = prototype("ActionDiscardTile", [.int(field: 1, value: 1),
                                      .string(field: 2, value: "5s"), probeOffer([9])])
                XCTAssertNil(bridge.parse(offer))
            }
            // 只等同一條 FIFO 排空，不把待驗的 begins 數值當成完成條件。
            let intake = try XCTUnwrap(coordinator.intake)
            var drained = false
            intake.afterPendingEvents { drained = true }
            try await waitProbe("blocked opening drained") { drained }
            XCTAssertEqual(probe.begins, 2, kind)
            XCTAssertNotNil(bridge.faultState.blockingByDomain["round"])
            XCTAssertFalse(engine.confirmPending, kind)
            XCTAssertEqual(store.pending?.rawTypes, kind == "bad-dealer" ? [8] : [9])
            guard !engine.confirmPending, store.pending != nil else { continue }
            engine.start()
            try await waitProbe("winning attempt") { hora == 1 }
            XCTAssertNil(store.pending)
            for event in try XCTUnwrap(bridge.parse(prototype("ActionHule", []))) { forward(event) }
            try await waitProbe("next confirmation") { probe.ends == 2 && confirmations == 2 }
            XCTAssertEqual(coordinator.eventStream.eventCount, 4, "前一局的 start_game、局首、莊家摸牌、局末")
            XCTAssertEqual(hora, 1)
        }
    }
}

extension Irc2BridgeTests {
    private func probeCloud(_ store: LiqiOperationStore) -> CloudBot {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudMockURLProtocol.self]
        return CloudBot(local: nil, playerId: UInt8(Self.ownSeat), is3P: false, configProvider: {
            .init(enabled: true, baseURL: "https://mock.invalid", apiKey: "fixture", model4P: "4p-test", model3P: "")
        }, serverAuthorization: { seq in
            store.pending?.seat == Self.ownSeat && store.pending?.sequence == seq
        }, clientConfiguration: config)
    }
    private func probeRequest() throws -> [[String: Any]] {
        XCTAssertEqual(CloudMockURLProtocol.captured.count, 1)
        let request = try XCTUnwrap(CloudMockURLProtocol.captured.first)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: request.body) as? [String: Any])
        return try XCTUnwrap(json["events"] as? [[String: Any]])
    }
    private func decodeProbe(_ e: [String: Any]) throws -> MJAIEvent {
        try JSONDecoder().decode(MJAIEvent.self, from: JSONSerialization.data(withJSONObject: e))
    }
    func testPriorKanIsVisibleAtOwnRinshanLocallyAndInCloud() async throws {
        try await verifyPriorKan(indicatorOnDraw: false)
        try await verifyPriorKan(indicatorOnDraw: true)
    }

    private func verifyPriorKan(indicatorOnDraw: Bool) async throws {
        let store = LiqiOperationStore()
        let bridge = MajsoulBridge(faultState: LiqiParseFaultState(), operations: store)
        let cloud = probeCloud(store)
        let answer = #"{"reaction":{"type":"dahai","actor":2,"pai":"5p"},"model":"4p-test"}"#
        CloudMockURLProtocol.reset(script: [(200, answer, [:])])
        defer { CloudMockURLProtocol.reset(script: []) }
        let position = YonmaPosition(playerId: Self.ownSeat)
        _ = try await cloud.react(events: try XCTUnwrap(authenticate(bridge, sanma: false)))
        func feed(_ frame: Data) async throws {
            for e in try XCTUnwrap(bridge.parse(frame)) {
                _ = try position.apply(decodeProbe(e))
                _ = try await cloud.react(events: [e])
            }
        }
        let hand = ["6s","6s","1p","1p","1p","2p","3p","4p","7m","8m","9m","3s","4s"]
        try await feed(newRound(dora: "9s", hand: hand))
        try await feed(discard(seat: 0, tile: "6s"))
        try await feed(pon(seat: 2, tiles: ["6s","6s","6s"], froms: [0,2,2]))
        try await feed(discard(seat: 2, tile: "4s"))
        try await feed(prototype("ActionDealTile", [.int(field: 1, value: 3)]))
        try await feed(discard(seat: 3, tile: "1p"))
        let open: [LiqiField] = [.int(field: 1, value: 2), .int(field: 2, value: 2)]
            + Array(repeating: .string(field: 3, value: "1p"), count: 4)
            + [.bytes(field: 4, value: packed([3,2,2,2]))]
        try await feed(prototype("ActionChiPengGang", open))
        try await feed(prototype("ActionDealTile", [.int(field: 1, value: 2), .string(field: 2, value: "6s")]))
        let markers: [LiqiField] = [.string(field: 6, value: "9s"), .string(field: 6, value: "4p")]
        let second: [LiqiField] = [.int(field: 1, value: 2), .int(field: 2, value: 2), .string(field: 3, value: "6s")]
        try await feed(prototype("ActionAnGangAddGang", second + (indicatorOnDraw ? [] : markers)))
        XCTAssertTrue(CloudMockURLProtocol.captured.isEmpty)
        let ownDraw: [LiqiField] = [.int(field: 1, value: 2), .string(field: 2, value: "5p"), probeOffer([1])]
        try await feed(prototype("ActionDealTile", ownDraw + (indicatorOnDraw ? markers + [.string(field: 6, value: "7s")] : [])))
        let request = try probeRequest()
        let local = position.state.doraIndicators.count
        XCTAssertEqual(local, 2, "Second draw includes the previous kan indicator")
        let middle = indicatorOnDraw ? ["kakan", "dora"] : ["dora", "kakan"]
        XCTAssertEqual(Array(eventTypes(request).suffix(5)), ["daiminkan", "tsumo"] + middle + ["tsumo"])
        XCTAssertEqual(doraMarkers(request), ["4p"], "The previous kan indicator is visible at this decision")
        XCTAssertTrue(request.allSatisfy { $0[MJAIEventKey.oplistSequence] == nil })
        try await feed(discard(seat: 2, tile: "5p", doras: ["9s","4p","7s"]))
        XCTAssertEqual(position.state.doraIndicators.count, 3)
    }
    func testPriorKanIsVisibleBeforeRobbingSecondKan() async throws {
        for kind in [2,3] {
            let store = LiqiOperationStore()
            let bridge = MajsoulBridge(faultState: LiqiParseFaultState(), operations: store)
            let cloud = probeCloud(store)
            let answer = #"{"reaction":{"type":"hora","actor":2,"target":0,"pai":"9s"},"model":"4p-test"}"#
            CloudMockURLProtocol.reset(script: [(200, answer, [:])])
            defer { CloudMockURLProtocol.reset(script: []) }
            _ = try await cloud.react(events: try XCTUnwrap(authenticate(bridge, sanma: false)))
            func feed(_ frame: Data) async throws {
                for e in try XCTUnwrap(bridge.parse(frame)) { _ = try await cloud.react(events: [e]) }
            }
            let kokushi = ["1m","9m","1p","9p","1s","1z","1z","2z","3z","4z","5z","6z","7z"]
            let beforeWait = ["1m","2m","3m","1p","2p","3p","1s","2s","3s","1z","1z","8s","4p"]
            try await feed(newRound(dora: "8p", hand: kind == 2 ? beforeWait : kokushi))
            try await feed(discard(seat: 0, tile: "2p"))
            if kind == 2 {
                try await feed(prototype("ActionDealTile", [.int(field: 1, value: 1)]))
                try await feed(discard(seat: 1, tile: "9s"))
                try await feed(pon(seat: 0, tiles: ["9s","9s","9s"], froms: [1,0,0]))
                try await feed(discard(seat: 0, tile: "3p"))
                try await feed(prototype("ActionDealTile", [.int(field: 1, value: 1)]))
                try await feed(discard(seat: 1, tile: "2p"))
                try await feed(prototype("ActionDealTile", [.int(field: 1, value: 2), .string(field: 2, value: "7s")]))
                try await feed(discard(seat: 2, tile: "4p"))
                for actor in [3,0] {
                    try await feed(prototype("ActionDealTile", [.int(field: 1, value: actor)]))
                    try await feed(discard(seat: actor, tile: "5m"))
                }
            }
            try await feed(prototype("ActionDealTile", [.int(field: 1, value: 1)]))
            try await feed(discard(seat: 1, tile: "6p"))
            let open: [LiqiField] = [.int(field: 1, value: 0), .int(field: 2, value: 2)]
                + Array(repeating: .string(field: 3, value: "6p"), count: 4)
                + [.bytes(field: 4, value: packed([1,0,0,0]))]
            try await feed(prototype("ActionChiPengGang", open))
            try await feed(draw())
            try await feed(prototype("ActionAnGangAddGang", [.int(field: 1, value: 0), .int(field: 2, value: kind),
                .string(field: 3, value: "9s"), probeOffer([9]), .string(field: 6, value: "8p"), .string(field: 6, value: "4p")]))
            let request = try probeRequest()
            XCTAssertEqual(eventTypes(request).last, kind == 2 ? "kakan" : "ankan")
            XCTAssertEqual(doraMarkers(request), ["4p"], "The previous kan indicator is visible at this decision")
        }
    }
}

extension Irc2BridgeTests {
    func testConsecutiveKansCountIdenticalIndicatorsBySlot() {
        let bridge = startedBridge()
        _ = bridge.parse(newRound(dora: "1m"))
        _ = bridge.parse(kan(2))
        _ = bridge.parse(draw())
        let markers = ["1m", "2s", "2s"]
        let next = bridge.parse(kan(2, doras: markers))
        XCTAssertEqual(eventTypes(next), ["dora", "kakan"])
        XCTAssertEqual(doraMarkers(next), ["2s"])
        XCTAssertEqual(eventTypes(bridge.parse(draw(markers))), ["tsumo"])
        let commit = bridge.parse(discard(seat: 0, tile: "5p", doras: markers))
        XCTAssertEqual(eventTypes(commit), ["dora", "dahai"])
        XCTAssertEqual(doraMarkers(commit), ["2s"])
    }
}

extension Irc2BridgeTests {
    func testLiveMeldAccountsForRedDiscardOnceAndLeavesHandUntouchedOnConflict() async throws {
        let operations = LiqiOperationStore()
        let controller = NativeBotController(operations: operations)
        try controller.createBot(playerId: 2, is3P: false)
        defer { controller.deleteBot() }
        for (isKan, sources, valid) in [
            (false, [0, 2, 2], true), (true, [0, 2, 2, 2], true),
            (false, [], true), (false, [0, 2], true), (true, [], true),
            (false, [2, 2, 2], false), (false, [0, 1, 2], false), (true, [2, 2, 0, 2], false),
            (false, [1, 2, 2], false), (false, [2], false), (false, [0, 2, 2, 2], false)
        ] {
            operations.reset()
            let faults = LiqiParseFaultState()
            let bridge = MajsoulBridge(faultState: faults, operations: operations)
            let start = try XCTUnwrap(authenticate(bridge, sanma: false))
            let n = isKan ? 3 : 2
            let fives = Array(repeating: "5p", count: n)
            let hand = fives + Array(["1p", "2p", "3p", "1s", "2s", "3s", "4s", "6s", "7s", "8s", "1z"].prefix(13 - n))
            let new = try XCTUnwrap(bridge.parse(newRound(dora: "9s", hand: hand)))
            let dropped = try XCTUnwrap(bridge.parse(discard(seat: 0, tile: "0p")))
            for event in start + new + dropped {
                _ = try await controller.react(event: event, requireLiveAuthorization: true)
            }
            let original = controller.tehaiMjai
            XCTAssertEqual(original.count, 13)
            var fields: [LiqiField] = [.int(field: 1, value: 2), .int(field: 2, value: isKan ? 2 : 1)]
            fields += (["0p"] + fives).map { .string(field: 3, value: $0) }
            if !sources.isEmpty { fields.append(.bytes(field: 4, value: packed(sources))) }
            if !valid { fields.append(probeOffer([1], field: 6)) }
            let batch = bridge.parse(prototype("ActionChiPengGang", fields))
            for event in batch ?? [] { _ = try await controller.react(event: event, requireLiveAuthorization: true) }
            guard valid else {
                XCTAssertNil(batch)
                XCTAssertNil(operations.pending)
                XCTAssertEqual(controller.tehaiMjai, original)
                XCTAssertEqual(faults.blocking?.site, "ActionChiPengGang.meld")
                XCTAssertEqual(faults.blockingByDomain["round"]?.site, "ActionChiPengGang.meld")
                XCTAssertNil(bridge.parse(draw()))
                // 同一個局況前提只佔一格，下一份損壞的局首應該取代舊的副露訊息。
                XCTAssertNil(bridge.parse(newRound(hand: [])))
                XCTAssertEqual(faults.blockingByDomain.count, 1)
                XCTAssertTrue(faults.blocking?.site.hasPrefix("ActionNewRound") == true)
                XCTAssertEqual(eventTypes(bridge.parse(newRound(dora: "9s"))).first, "start_kyoku")
                XCTAssertNil(faults.blocking)
                continue
            }
            let event = try XCTUnwrap(batch?.first)
            XCTAssertEqual(event["type"] as? String, isKan ? "daiminkan" : "pon")
            XCTAssertEqual(event["pai"] as? String, "5pr")
            XCTAssertEqual(event["consumed"] as? [String], fives)
            XCTAssertEqual(event["target"] as? Int, 0)
            XCTAssertNil(event[MJAIEventKey.fromSnapshot])
            XCTAssertEqual(KyokuStreamAccumulator.apiEvent(event, is3P: false)["consumed"] as? [String], fives)
            XCTAssertEqual(controller.tehaiMjai.count, 13 - n)
            XCTAssertFalse(controller.tehaiMjai.contains("5p"))
        }
    }

    func testMeldRequiresConsistentShapeAndFreshDiscardWhenSourceIsMissing() {
        for tiles in [["0p", "0p", "5p"], ["0p", "5s", "5p"], ["0p", "5p"], ["0p", "5p", "5p", "bad"]] {
            let bridge = startedBridge()
            _ = bridge.parse(newRound())
            _ = bridge.parse(discard(seat: 0, tile: "0p"))
            XCTAssertNil(bridge.parse(pon(seat: 2, tiles: tiles, froms: [0, 2, 2])), "\(tiles)")
        }
        let bridge = startedBridge()
        _ = bridge.parse(newRound())
        _ = bridge.parse(discard(seat: 0, tile: "0p"))
        _ = bridge.parse(draw())
        XCTAssertNil(bridge.parse(pon(seat: 2, tiles: ["0p", "5p", "5p"], froms: [])))
    }
}

extension Irc2BridgeTests {
    private typealias ProbeEvents = [[String: Any]]
    @MainActor private final class ReplayProbe: BotResponseObserving {
        var responses = 0, sessions = 0, begins = 0, ends = 0
        nonisolated deinit {}
        func botDidRespond() { responses += 1 }
        func botDidReset() {}
        func sessionDidChange() { sessions += 1 }
        func roundDidBegin() { begins += 1 }
        func roundDidEnd() { ends += 1 }
        func gameDidEnd() {}
    }
    private func resumeRound(_ bridge: MajsoulBridge, ju: Int, honba: Int = 0, id: UInt16) throws -> ProbeEvents {
        var fields: [LiqiField] = [.int(field: 2, value: ju), .int(field: 3, value: honba)]
        fields += (Self.hand13 + (ju == Self.ownSeat ? ["1s"] : [])).map { .string(field: 4, value: $0) }
        fields += [.string(field: 5, value: "9s"), .bytes(field: 6, value: packed([25000,25000,25000,25000]))]
        let actions: [(String, [LiqiField])] = [
            ("ActionNewRound", fields),
            ("ActionDiscardTile", [.int(field: 1, value: ju), .string(field: 2, value: "1s"), .int(field: 5, value: 1)])
        ]
        let restore: [LiqiField] = actions.enumerated().map { step, entry in
            .message(field: 2, fields: [.int(field: 1, value: step + 1), .string(field: 2, value: entry.0),
                                        .bytes(field: 3, value: LiqiEncoder.encodeFields(entry.1))])
        }
        _ = bridge.observeOutgoing(Data(LiqiEncoder.encodeRequest(method: ".lq.FastTest.syncGame", fields: [], msgId: id)))
        let batch = try XCTUnwrap(bridge.parse(response(msgId: id, fields: [.message(field: 4, fields: restore)])))
        XCTAssertEqual(eventTypes(batch), ["start_kyoku","tsumo","dahai"])
        XCTAssertEqual(batch.first?["kyoku"] as? Int, ju + 1)
        return batch
    }
    private func probeDisk(_ before: ProbeEvents, _ after: ProbeEvents, exportTo url: URL? = nil) throws -> ProbeEvents {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let recorder = GameRecorder(directory: folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let stream = MJAIEventStream(recorder: recorder)
        stream.startNewGame()
        for event in before { stream.emit(event) }
        stream.stopConsumer()
        XCTAssertTrue(stream.canResync())
        XCTAssertTrue(GameRecorder.recordedGames(in: folder).isEmpty)
        for event in after { stream.emit(event) }
        let count = stream.eventCount
        stream.endGame()
        XCTAssertEqual(stream.eventCount, 0)
        let files = GameRecorder.recordedGames(in: folder)
        XCTAssertEqual(files.count, 1)
        let file = try folder.appendingPathComponent(XCTUnwrap(files.first))
        if let url { try FileManager.default.copyItem(at: file, to: url) }
        let loaded = try GameRecorder.load(file)
        XCTAssertEqual(loaded.count, count)
        return loaded
    }
    private func replayErrors(_ events: ProbeEvents) async throws -> Int {
        let result = try await ReplaySupport.run(events: events, limit: 10, source: "synthetic")
        let data = try XCTUnwrap(result as? [String: Any])
        XCTAssertEqual(data["events"] as? Int, events.count)
        return try XCTUnwrap(data["errors"] as? [[String: Any]]).count
    }
    func testRestoredRecordingOnlyReplacesUnfinishedRoundIncludingDifferentHandAndHonba() async throws {
        for (label, ju, honba, closed) in [("same",1,0,false), ("next",2,0,false), ("honba",1,1,false),
                                            ("closed",2,0,true)] {
            let bridge = MajsoulBridge(faultState: LiqiParseFaultState(), operations: LiqiOperationStore())
            var before = try XCTUnwrap(authenticate(bridge, sanma: false))
            before += try resumeRound(bridge, ju: 0, id: 101)
            before += try XCTUnwrap(bridge.parse(prototype("ActionHule", [])))
            before += try resumeRound(bridge, ju: 1, id: 102)
            if closed { before += try XCTUnwrap(bridge.parse(prototype("ActionNoTile", []))) }
            bridge.reset()
            let auth = try XCTUnwrap(authenticate(bridge, sanma: false))
            XCTAssertEqual(auth.first?[MJAIEventKey.resumesGame] as? Bool, true)
            var after = try resumeRound(bridge, ju: ju, honba: honba, id: 103)
            after += try XCTUnwrap(bridge.parse(prototype("ActionHule", [])))
            after.append(["type":"end_game"])
            let loaded = try probeDisk(before, after)
            let boundaries = eventTypes(loaded).filter { $0 == "start_kyoku" || $0 == "end_kyoku" }
            let expected = Array(repeating: ["start_kyoku", "end_kyoku"], count: closed ? 3 : 2).flatMap { $0 }
            let hands = loaded.filter { $0["type"] as? String == "start_kyoku" }
            XCTAssertEqual(hands.compactMap { $0["kyoku"] as? Int }, (closed ? [1, 2] : [1]) + [ju + 1], label)
            XCTAssertEqual(hands.last?["honba"] as? Int, honba)
            XCTAssertEqual(boundaries, expected)
            XCTAssertEqual(boundaries.filter { $0 == "start_kyoku" }.count, boundaries.filter { $0 == "end_kyoku" }.count, label)
            let errors = try await replayErrors(loaded)
            XCTAssertEqual(errors, 0)
        }
    }
    func testSameGameAuthAfterSocketReconnectReplaysExactlyOnce() async throws {
        let probe = ReplayProbe()
        let state = GameStore()
        let coordinator = NakiWebCoordinator(store: state)
        coordinator.observer = probe
        defer { coordinator.eventStream.stopConsumer(); coordinator.deleteBot() }
        let send = try XCTUnwrap(coordinator.websocketHandler.onMJAIEvent)
        let change = try XCTUnwrap(coordinator.websocketHandler.onWebSocketStatusChanged)
        let bridge = MajsoulBridge(faultState: LiqiParseFaultState(), operations: LiqiOperationStore())
        let start = try XCTUnwrap(authenticate(bridge, sanma: false))
        let old = try resumeRound(bridge, ju: 1, id: 114)
        let size = start.count + old.count
        for event in start + old { send(event) }
        try await waitProbe("live history") { probe.responses == size && coordinator.bot.kyoku == 2 }
        let g0 = coordinator.bot.generation
        change(false)
        bridge.reset()
        try await waitProbe("offline") { !coordinator.eventStream.hasActiveConsumer }
        change(true)
        bridge.reset()
        try await waitProbe("socket resync") { state.isConnected && probe.responses == size * 2 }
        let g1 = coordinator.bot.generation
        let auth = try XCTUnwrap(authenticate(bridge, sanma: false))
        XCTAssertEqual(auth.first?[MJAIEventKey.resumesGame] as? Bool, true)
        for e in auth { send(e) }
        // 以同一入口的下一局作為完成屏障，避免重播數目不對時只得到 timeout。
        let current = try resumeRound(bridge, ju: 2, id: 115)
        for event in current { send(event) }
        try await waitProbe("crossed hand") { coordinator.bot.kyoku == 3 && probe.responses >= size * 2 + current.count }
        XCTAssertEqual(g1, g0 + 2)
        XCTAssertEqual(coordinator.bot.generation, g1)
        XCTAssertEqual(probe.responses, size * 2 + current.count)
        XCTAssertEqual(probe.sessions, 1)
        XCTAssertEqual(probe.begins, 2)
        XCTAssertEqual(probe.ends, 0)
        XCTAssertNil(state.botFailure)
        XCTAssertEqual(coordinator.bot.kyoku, 3)
        XCTAssertTrue(state.recommendations.isEmpty)
        XCTAssertEqual(coordinator.eventStream.eventCount, start.count + current.count)
    }
    func testRecordingRemovesLiveAuthorizationAndPreservesOfflineSnapshot() async throws {
        for n in [3,4] {
            let store = LiqiOperationStore()
            let bridge = MajsoulBridge(faultState: LiqiParseFaultState(), operations: store)
            let start = try XCTUnwrap(authenticate(bridge, sanma: n == 3))
            let hand = ["1p","2p","3p","4p","5p","6p","1s","2s","3s","1z"]
            let old = snapshot(bridge, hand: hand, melds: [2:[snapshotMeld(1, ["5z","5z","5z"], [1,2,2])]], turn: 1, players: n)
            let draw = try XCTUnwrap(bridge.parse(prototype("ActionDealTile", [
                .int(field: 1, value: 2), .string(field: 2, value: "1z"), probeOffer([8])])))
            var after = draw + (bridge.parse(prototype("ActionHule", [])) ?? [])
            after.append(["type":"end_game"])
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: url) }
            let loaded = try probeDisk(start + old, after, exportTo: url)
            let original = try Data(contentsOf: url)
            do {
                let bytes = try await LocalReview.read(url, viewer: nil)
                XCTAssertEqual(bytes, original)
            } catch {
                XCTFail("Local reader rejected the recorder's \(n)-player snapshot with a pon: \(error)")
            }
            let review = LocalReview()
            review.start(url: url, models: nil)
            await review.waitUntilIdle()
            XCTAssertTrue(review.complete)
            XCTAssertFalse(review.failed)
            XCTAssertEqual(try Data(contentsOf: url), original)
            XCTAssertNotNil(draw.first?[MJAIEventKey.oplistSequence])
            let keys = Set(loaded.flatMap { Array($0.keys) }.filter { $0.hasPrefix("__naki") || $0 == "is3P" })
            XCTAssertEqual(keys, [MJAIEventKey.fromSnapshot,
                                  MJAIEventKey.snapshotConsumed, MJAIEventKey.snapshotState, "is3P"])
            XCTAssertEqual(loaded.first?["names"] as? [String], (0..<n).map { "Player\($0)" })
            let errors = try await replayErrors(loaded)
            XCTAssertEqual(errors, 0)
            for e in loaded where ["start_kyoku","pon","tsumo"].contains(e["type"] as? String ?? "") {
                XCTAssertNoThrow(try decodeProbe(e))
            }
        }
    }
}

extension Irc2BridgeTests {
    func testAcceptedAuthErrorDefaultsAllowPlayerFallbackButRejectionNeverBinds() {
        for error: LiqiField in [.message(field: 1, fields: []), .message(field: 1, fields: [.int(field: 1, value: 0)])] {
            let bridge = startedBridge()
            let players = [3, 4, accountId, 5].map { LiqiField.message(field: 2, fields: [.int(field: 1, value: $0)]) }
            _ = bridge.observeOutgoing(authGameRequest(msgId: 45))
            let start = bridge.parse(response(msgId: 45, fields: [error] + players))
            XCTAssertEqual(start?.first?["id"] as? Int, Self.ownSeat)
            _ = bridge.observeOutgoing(authGameRequest(msgId: 46))
            XCTAssertNil(bridge.parse(response(msgId: 46, fields: [error])))
            XCTAssertEqual(bridge.faultState.blocking?.site, "ResAuthGame.seat_list")
        }
        let bridge = startedBridge()
        _ = bridge.observeOutgoing(authGameRequest(msgId: 47))
        let rejected = bridge.parse(response(msgId: 47, fields: [
            .message(field: 1, fields: [.int(field: 1, value: 1004)]),
            .bytes(field: 3, value: packed([3, 4, accountId, 5]))]))
        XCTAssertNil(rejected)
        XCTAssertNil(bridge.parse(newRound()))
    }

    func testSuccessfulTerminalSyncClosesExactlyOnceAndIgnoresStaleActions() {
        for method in [".lq.FastTest.syncGame", ".lq.FastTest.enterGame"] {
            let bridge = startedBridge()
            _ = bridge.parse(newRound())
            func send(_ id: UInt16, fields: [LiqiField]) -> [[String: Any]]? {
                _ = bridge.observeOutgoing(Data(LiqiEncoder.encodeRequest(method: method, fields: [], msgId: id)))
                return bridge.parse(response(msgId: id, fields: fields))
            }
            let end = LiqiField.int(field: 2, value: 1)
            XCTAssertNil(send(50, fields: [.message(field: 1, fields: [.int(field: 1, value: 1)]), end]))
            XCTAssertNil(send(51, fields: [.bytes(field: 1, value: [0x08]), end]))
            XCTAssertNil(send(52, fields: [.int(field: 2, value: 0)]))
            XCTAssertNotNil(bridge.parse(discard(seat: 0, tile: "1m")))
            XCTAssertEqual(eventTypes(send(53, fields: [.message(field: 1, fields: []), end])), ["end_game"])
            XCTAssertNil(send(54, fields: [end]))
            XCTAssertNil(bridge.parse(discard(seat: 1, tile: "2s")))
            let late = Data(LiqiEncoder.encodeEnvelope(type: .notify, msgId: 0, method: ".lq.NotifyGameEndResult", payload: []))
            XCTAssertNil(bridge.parse(late))
            let next = authenticate(bridge, sanma: false)
            XCTAssertEqual(eventTypes(next), ["start_game"])
            XCTAssertNil(next?.first?[MJAIEventKey.resumesGame])
        }
    }
}

extension Irc2BridgeTests {
    func testExecutorConfirmsOnlyFirstMatchingActionIncludingTileAndSeat() async throws {
        let normal = discard(seat: 2, tile: "5p")
        let red = discard(seat: 2, tile: "0p")
        let reach = prototype("ActionDiscardTile", [.int(field: 1, value: 2), .string(field: 2, value: "5p"),
                                                   .int(field: 3, value: 1)])
        let kan = prototype("ActionAnGangAddGang", [.int(field: 1, value: 2), .int(field: 2, value: 3),
                                                   .string(field: 3, value: "1m")])
        let kita = prototype("ActionBaBei", [.int(field: 1, value: 2)])
        func win(_ actor: Int, selfDraw: Bool) -> Data {
            prototype("ActionHule", [.message(field: 1, fields: [
                .int(field: 4, value: actor), .int(field: 5, value: selfDraw ? 1 : 0)])])
        }
        let tsumo = win(2, selfDraw: true)
        let pon = pon(seat: 2, tiles: ["5p", "0p", "5p"], froms: [0, 2, 2])
        typealias Sample = (Recommendation.ActionType, LiqiOperationType, [Data], Bool)
        let samples: [Sample] = [
            (.hora, .tsumo, [normal], false), (.hora, .tsumo, [normal, tsumo], false),
            (.hora, .tsumo, [win(1, selfDraw: true)], false), (.hora, .ron, [tsumo], false),
            (.hora, .tsumo, [tsumo], true), (.hora, .ron, [win(2, selfDraw: false)], true),
            (.hora, .ron, [prototype("ActionNoTile", [])], false),
            (.discard, .discard, [normal], true), (.discard, .discard, [red], false),
            (.discard, .discard, [reach], false), (.riichi, .riichi, [normal], false),
            (.riichi, .riichi, [reach], true), (.kan, .ankan, [normal], false), (.kan, .ankan, [kan], true),
            (.kita, .babei, [normal], false), (.kita, .babei, [kita], true), (.pon, .pon, [pon], true)
        ]
        for (action, kind, frames, expected) in samples {
            let bridge = startedBridge(sanma: kind == .babei)
            let cache = LiqiResponseStore(allocator: LiqiMsgIdAllocator())
            let sender = LiqiActionSender(responses: cache)
            let store = LiqiOperationStore()
            let combos = kind == .ankan ? ["1m"] : kind == .pon ? ["5p|0p"] : []
            let offer = store.record(seat: 2, operations: [.init(type: kind, combination: combos)],
                                     contextTile: "5p", source: "test")
            sender.sendHandler = { base64 in
                guard let data = Data(base64Encoded: base64), case .success(let request) = LiqiEnvelope.decode(data),
                      let id = request.msgId, let method = request.method else { return .failure("bad fixture") }
                for frame in frames { _ = bridge.parse(frame) }
                cache.recordResponse(msgId: Int(id), method: method, fields: ["field1": "CAA="])
                return .init(success: true, detail: "fixture")
            }
            let choice = Recommendation(tile: "5p", probability: 1, actionType: .discard)
            let result = await AutoPlayActionExecutor.execute(
                action: action, tile: "5p", snapshot: offer, recommendations: [choice],
                sender: sender, store: store, awaitResponseMs: 250, echoTimeoutMs: 10,
                echo: SelfActionEchoTracker.shared)
            XCTAssertEqual(result?.detail, expected ? "confirmed" : "no_echo", "\(kind)")
            XCTAssertEqual(store.pending == nil, expected, "\(kind)")
        }
    }

    func testEchoRequiresExactMeldAndDoesNotCrossResetOrCancellation() async {
        let tracker = SelfActionEchoTracker()
        let expected = SelfActionEcho(.pon, tile: "5p", consumed: ["5pr", "5p"])
        let baseline = tracker.count
        tracker.record(["type": "pon", "actor": 2, "pai": "5p", "consumed": ["5p", "5p"]],
                       action: "ActionChiPengGang", data: [:], seat: 2)
        let wrong = await tracker.waitForEcho(expected, after: baseline, timeoutMs: 50)
        XCTAssertFalse(wrong)
        let beforeReset = tracker.count
        tracker.invalidate()
        tracker.record(["type": "pon", "actor": 2, "pai": "5p", "consumed": ["5p", "5pr"]],
                       action: "ActionChiPengGang", data: [:], seat: 2)
        let crossed = await tracker.waitForEcho(expected, after: beforeReset, timeoutMs: 50)
        XCTAssertFalse(crossed)
        let wait = Task { await tracker.waitForEcho(expected, after: tracker.count, timeoutMs: 5000) }
        wait.cancel()
        let cancelled = await wait.value
        XCTAssertFalse(cancelled)
    }
}

extension Irc2BridgeTests {
    private func snapshotWithHistory(_ bridge: MajsoulBridge, players: Int, fields: Set<Int>,
                                     extra: Bool = false, position: Int = 2, river: [String] = ["1z", "8p", "7s"],
                                     turn: Int = 1, draw: String? = nil, wall: Int = 2) throws -> ProbeEvents {
        let ready = ["1p","2p","3p","4p","5p","6p","1s","2s","3s","4s","5s","6s","1z"]
        var frame: [LiqiField] = [.int(field: 4, value: turn), .int(field: 8, value: 1), .string(field: 7, value: "9s")]
        frame += ready.map { .string(field: 6, value: $0) }
        if let draw { frame.append(.string(field: 6, value: draw)) }
        if fields.contains(7) { frame.append(.string(field: 7, value: "8s")) }
        if fields.contains(5) { frame.append(.int(field: 5, value: wall)) }
        if fields.contains(10) { frame.append(.int(field: 10, value: 1)) }
        for player in 0..<players {
            let score = (players == 3 ? 35000 : 25000) - (player == 2 ? 1000 : 0)
            var values: [LiqiField] = [.int(field: 1, value: score), .int(field: 3, value: 13)]
            if player == 2 {
                if fields.contains(92) { values.append(.int(field: 2, value: position)) }
                if fields.contains(94) { values += river.map { .string(field: 4, value: $0) } }
            } else if player == 1, fields.contains(94) {
                values.append(.string(field: 4, value: "0p"))
            }
            if player == 0 && extra { values.append(snapshotMeld(1, ["6z","6z","6z"], [0,0,1])) }
            frame.append(.message(field: 9, fields: values))
        }
        _ = bridge.observeOutgoing(Data(LiqiEncoder.encodeRequest(method: ".lq.FastTest.syncGame", fields: [], msgId: 134)))
        let events = try XCTUnwrap(bridge.parse(response(msgId: 134, fields: [
            .message(field: 4, fields: [.message(field: 1, fields: frame)])])))
        let data = try XCTUnwrap(bridge.lastParsed?["data"] as? [String: Any])
        let restore = try XCTUnwrap(data["gameRestore"] as? [String: Any])
        let parsed = try XCTUnwrap(restore["gameState"] as? [String: Any])
        if fields.contains(5) { XCTAssertEqual(parsed["leftTileCount"] as? Int, wall) }
        if fields.contains(10) { XCTAssertEqual(parsed["zhenting"] as? Bool, true) }
        XCTAssertEqual(events.first?["kyotaku"] as? Int, 1)
        return events
    }

    func testCloudNeedsFullHistoryEvenWithoutMelds() async throws {
        for meld in [false,true] {
            let store = LiqiOperationStore()
            let bridge = MajsoulBridge(faultState: LiqiParseFaultState(), operations: store)
            let cloud = probeCloud(store)
            let answer = #"{"reaction":{"type":"dahai","actor":2,"pai":"8s"},"model":"4p-test"}"#
            CloudMockURLProtocol.reset(script: [(200, answer, [:])])
            defer { CloudMockURLProtocol.reset(script: []) }
            _ = try await cloud.react(events: try XCTUnwrap(authenticate(bridge, sanma: false)))
            let events = try snapshotWithHistory(bridge, players: 4, fields: [5,10,92,94], extra: meld)
            for e in events { _ = try await cloud.react(events: [e]) }
            XCTAssertNil(store.pending)
            XCTAssertTrue(CloudMockURLProtocol.captured.isEmpty)
            XCTAssertEqual(events.first?[MJAIEventKey.fromSnapshot] as? Bool, true)
            for e in try XCTUnwrap(bridge.parse(discard(seat: 1, tile: "9p"))) { _ = try await cloud.react(events: [e]) }
            let frame = prototype("ActionDealTile", [.int(field: 1, value: 2), .string(field: 2, value: "8s"), probeOffer([1])])
            for e in try XCTUnwrap(bridge.parse(frame)) { _ = try await cloud.react(events: [e]) }
            XCTAssertEqual(store.pending?.rawTypes, [1])
            XCTAssertTrue(CloudMockURLProtocol.captured.isEmpty, "Do not consult an incomplete snapshot-only window")
            for e in try XCTUnwrap(bridge.parse(newRound(dora: "9s"))) { _ = try await cloud.react(events: [e]) }
            for e in try XCTUnwrap(bridge.parse(frame)) { _ = try await cloud.react(events: [e]) }
            XCTAssertEqual(CloudMockURLProtocol.captured.count, 1)
            let body = try probeRequest()
            XCTAssertEqual(eventTypes(body), ["start_game", "start_kyoku", "tsumo", "tsumo"])
            XCTAssertEqual(body[2]["actor"] as? Int, 0)
            XCTAssertEqual(body[3]["actor"] as? Int, 2)
            XCTAssertFalse(body.contains { event in event.keys.contains { $0.hasPrefix("__naki") } })
        }
    }
}

extension Irc2BridgeTests {
    private func restoredYonma(_ events: ProbeEvents) throws -> YonmaPosition {
        let position = YonmaPosition(playerId: 2)
        for event in events {
            XCTAssertEqual(event[MJAIEventKey.fromSnapshot] as? Bool, true)
            let info = try RoundSnapshot.read(event, players: 4)
            XCTAssertNil(try position.apply(decodeProbe(event), restoring: true, snapshot: info))
        }
        return position
    }

    func testSnapshotRestoresRiversRiichiWallAndFuritenWithoutChargingAgain() async throws {
        for n in [3, 4] {
            let bridge = startedBridge(sanma: n == 3)
            let batch = try snapshotWithHistory(bridge, players: n, fields: [5, 10, 92, 94])
            XCTAssertEqual(eventTypes(batch), ["start_kyoku"])
            let info = try XCTUnwrap(try RoundSnapshot.read(batch[0], players: n))
            XCTAssertEqual(info.riichi, [2])
            XCTAssertEqual(info.rivers[1], ["5pr"])
            XCTAssertEqual(info.rivers[2], ["E", "8p", "7s"])
            let accepted: [String: Any] = ["type": "reach_accepted", "actor": 2]
            let score = n == 4 ? 24000 : 34000
            let controller = NativeBotController(operations: LiqiOperationStore())
            try controller.createBot(playerId: 2, is3P: n == 3)
            defer { controller.deleteBot() }
            for event in batch + [accepted] {
                let response = try await controller.react(event: event)
                XCTAssertNil(response)
            }
            XCTAssertEqual(controller.scores[2], score)
            XCTAssertEqual(controller.kyotaku, 1)
            if n == 4 {
                let position = try restoredYonma(batch)
                let state = position.state
                XCTAssertEqual(state.tilesLeft, 2)
                XCTAssertEqual(state.atTurn, 3)
                XCTAssertTrue(state.atFuriten)
                XCTAssertFalse(state.canWRiichi)
                XCTAssertTrue(state.riichiDeclared[0])
                XCTAssertTrue(state.riichiAccepted[0])
                XCTAssertEqual(state.kawaOverview[0].map(\.mjaiString), ["E", "8p", "7s"])
                XCTAssertEqual(state.kawaOverview[3].map(\.mjaiString), ["5pr"])
                XCTAssertEqual(state.kawa[0].compactMap { $0 }.count, 3)
                XCTAssertTrue(state.discardedTiles[27])
                XCTAssertEqual(state.tilesSeen[16], 1)
                XCTAssertTrue(state.akasSeen[1])
                XCTAssertTrue(state.waits[27])
                XCTAssertNil(try position.apply(decodeProbe(accepted)))
                XCTAssertEqual(state.scores[0], score)
                XCTAssertEqual(state.kyotaku, 1)
            } else {
                let engine = SanmaEngine(seat: 2, forward: { _ in
                    XCTFail("恢復快照不得推論")
                    return [Float](repeating: 0, count: SanmaActionCodec.count)
                })
                let bot = try AkagiSanmaBot(playerId: 2, snapshot: { nil }, engine: engine)
                for event in batch + [accepted] {
                    let response = try await bot.react(events: [event])
                    XCTAssertNil(response)
                }
                XCTAssertEqual(bot.tilesLeft, 2)
                XCTAssertEqual(bot.currentPlayer, 1)
                XCTAssertTrue(bot.restoredFuriten)
                let input = engine.state.encInput()
                XCTAssertTrue(input.selfRiichi)
                XCTAssertEqual(input.seats[0].discards.map(AkagiSanmaBot.mjai(tile:)), ["E", "8p", "7s"])
                XCTAssertEqual(input.seats[2].discards.map(AkagiSanmaBot.mjai(tile:)), ["5pr"])
                XCTAssertEqual(input.waits, [27])
                XCTAssertEqual(Int(input.seats[0].score), score)
                XCTAssertEqual(input.riichiSticks, 1)
                bot.reset()
                XCTAssertFalse(bot.restoredFuriten)
                XCTAssertNil(bot.currentPlayer)
            }
        }
    }

    func testSnapshotKnownDrawAndAdditionalDoraAreNotAnotherTurn() async throws {
        for n in [3, 4] {
            let bridge = startedBridge(sanma: n == 3)
            let batch = try snapshotWithHistory(bridge, players: n, fields: [5, 7], turn: 2, draw: "9p", wall: 0)
            XCTAssertEqual(eventTypes(batch), ["start_kyoku", "dora", "tsumo"])
            XCTAssertTrue(batch.allSatisfy { $0[MJAIEventKey.fromSnapshot] as? Bool == true })
            XCTAssertTrue(batch.allSatisfy { e in
                !KyokuStreamAccumulator.apiEvent(e, is3P: n == 3).keys.contains { $0.hasPrefix("__naki") }
            })
            if n == 4 {
                let state = try restoredYonma(batch).state
                XCTAssertEqual(state.tilesLeft, 0)
                XCTAssertEqual(state.doraIndicators.map(\.mjaiString), ["9s", "8s"])
                XCTAssertEqual(state.tilesSeen[25], 1)
                XCTAssertEqual(state.lastSelfTsumo?.mjaiString, "9p")
                XCTAssertFalse(state.lastCans.canAct)
            } else {
                let engine = SanmaEngine(seat: 2, forward: { _ in
                    XCTFail("純快照摸牌不觸發模型")
                    return []
                })
                let bot = try AkagiSanmaBot(playerId: 2, snapshot: { nil }, engine: engine)
                let response = try await bot.react(events: batch)
                XCTAssertNil(response)
                XCTAssertEqual(bot.tilesLeft, 0)
                XCTAssertEqual(engine.state.doraIndicators.count, 2)
                XCTAssertEqual(engine.state.drawnTile, SanmaTiles.tid(mjai: "9p"))
            }
        }
    }

    func testSnapshotFuritenAndRiverAreIndependentAndUncertainRiichiIsNotCharged() throws {
        let bridge = startedBridge()
        for (fields, expected) in [(Set([10]), true), (Set([94]), true), (Set<Int>(), false)] {
            let batch = try snapshotWithHistory(bridge, players: 4, fields: fields)
            XCTAssertEqual(try restoredYonma(batch).state.atFuriten, expected)
        }
        for position in [0, 10] {
            let batch = try snapshotWithHistory(bridge, players: 4, fields: [92, 94], position: position)
            XCTAssertFalse(try restoredYonma(batch).state.riichiAccepted[0])
        }
        let missingRiver = try snapshotWithHistory(bridge, players: 4, fields: [92])
        XCTAssertFalse(try restoredYonma(missingRiver).state.riichiDeclared[0])
    }
}

extension Irc2BridgeTests {
    func testSanmaUsesSnapshotWallAndMasksUnknownLastDiscardOnlyUntilLiveDiscard() async throws {
        let bridge = startedBridge(sanma: true)
        let store = LiqiOperationStore()
        var observations: [[Float]] = []
        let bot = try AkagiSanmaBot(playerId: 2, snapshot: { store.pending }, forward: { input in
            observations.append(input)
            var logits = [Float](repeating: 0, count: SanmaActionCodec.count)
            logits[SanmaActionCodec.kita] = 20
            return logits
        })
        let channel = SanmaEncInput.lastDiscardChannel * SanmaTiles.count
        for wall in [1, 2] {
            observations.removeAll()
            let batch = try snapshotWithHistory(bridge, players: 3, fields: [5, 94], turn: 2, wall: wall)
            _ = try await bot.react(events: batch)
            XCTAssertTrue(observations.isEmpty)
            let first = store.record(seat: 2, operations: [.init(type: .babei), .init(type: .discard)],
                                     contextTile: "4z", source: "ActionDealTile")
            let draw: [String: Any] = ["type": "tsumo", "actor": 2, "pai": "N",
                                       MJAIEventKey.oplistSequence: first.sequence]
            let reply = try await bot.react(events: [draw])
            XCTAssertEqual(bot.tilesLeft, wall - 1)
            XCTAssertEqual(reply?.action?["type"] as? String, wall == 1 ? "dahai" : "nukidora")
            let obs = try XCTUnwrap(observations.last)
            XCTAssertEqual(obs[channel..<(channel + SanmaTiles.count)].reduce(0, +), 0)
            if wall == 2 {
                _ = try await bot.react(events: [["type": "dahai", "actor": 2, "pai": "N", "tsumogiri": true]])
                _ = try await bot.react(events: [draw])
                let live = try XCTUnwrap(observations.last)
                let north = try XCTUnwrap(SanmaTiles.index(120))
                XCTAssertEqual(live[channel + north], 1)
            }
        }
    }

    func testSanmaRestoredTemporaryFuritenBlocksOnlyRonAndExpiresOnOwnDraw() async throws {
        let bridge = startedBridge(sanma: true)
        let store = LiqiOperationStore()
        let bot = try AkagiSanmaBot(playerId: 2, snapshot: { store.pending }, forward: { _ in
            var logits = [Float](repeating: 0, count: SanmaActionCodec.count)
            logits[SanmaActionCodec.agari] = 20
            return logits
        })
        let win: [String: Any] = ["type": "dahai", "actor": 1, "pai": "E", "tsumogiri": false]
        for riichi in [false, true] {
            let batch = try snapshotWithHistory(bridge, players: 3, fields: riichi ? [10, 92, 94] : [10, 94],
                                                river: ["8p", "7s"])
            _ = try await bot.react(events: batch)
            _ = store.record(seat: 2, operations: [.init(type: .ron)], contextTile: "1z", source: "ActionDiscardTile")
            let pass = try await bot.react(events: [win])
            XCTAssertEqual(pass?.action?["type"] as? String, "none")
            _ = store.record(seat: 2, operations: [.init(type: .discard)], contextTile: "8s", source: "ActionDealTile")
            _ = try await bot.react(events: [["type": "tsumo", "actor": 2, "pai": "8s"],
                                              ["type": "dahai", "actor": 2, "pai": "8s", "tsumogiri": true]])
            XCTAssertEqual(bot.restoredFuriten, riichi)
            _ = store.record(seat: 2, operations: [.init(type: .ron)], contextTile: "1z", source: "ActionDiscardTile")
            let reply = try await bot.react(events: [win])
            XCTAssertEqual(reply?.action?["type"] as? String, riichi ? "none" : "hora")
        }
    }

    func testMalformedHistoryCannotTurnIntoPlayableSnapshot() throws {
        let bridge = startedBridge()
        for bad: LiqiField in [.string(field: 4, value: "8z"), .string(field: 2, value: "x")] {
            XCTAssertTrue(snapshot(bridge, hand: Self.hand13, melds: [1: [bad]]).isEmpty)
            XCTAssertEqual(snapshot(bridge, hand: Self.hand13, melds: [:]).count, 1)
        }
        let base = try snapshotWithHistory(bridge, players: 4, fields: [5, 94])
        for (key, value): (String, Any) in [("leftTileCount", 71), ("indexPlayer", 4), ("riichiSeats", [9]),
                                            ("rivers", [["E"]]), ("zhenting", "false")] {
            var event = base[0]
            var info = try XCTUnwrap(event[MJAIEventKey.snapshotState] as? [String: Any])
            info[key] = value
            event[MJAIEventKey.snapshotState] = info
            XCTAssertThrowsError(try RoundSnapshot.read(event, players: 4))
        }
    }
}

extension Irc2BridgeTests {
    func testTerminalSyncCannotEndNewGameOrKeepOpenRoundInRecording() async throws {
        let bridge = MajsoulBridge(faultState: LiqiParseFaultState(), operations: LiqiOperationStore())
        var events = try XCTUnwrap(authenticate(bridge, sanma: false))
        events += try resumeRound(bridge, ju: 0, id: 101)
        events += try XCTUnwrap(bridge.parse(prototype("ActionHule", [])))
        events += try resumeRound(bridge, ju: 1, id: 102)
        func expectSync(_ id: UInt16) {
            _ = bridge.observeOutgoing(Data(LiqiEncoder.encodeRequest(method: ".lq.FastTest.syncGame",
                                                                      fields: [], msgId: id)))
        }
        let end = [LiqiField.int(field: 2, value: 1)]
        expectSync(55)
        let finish = try XCTUnwrap(bridge.parse(response(msgId: 55, fields: end)))
        let loaded = try probeDisk(events, finish)
        let rounds = eventTypes(loaded).filter { $0.hasSuffix("_kyoku") }
        XCTAssertEqual(rounds, ["start_kyoku", "end_kyoku"])
        XCTAssertEqual(eventTypes(loaded).last, "end_game")
        let errors = try await replayErrors(loaded)
        XCTAssertEqual(errors, 0)

        _ = authenticate(bridge, sanma: false)
        expectSync(56)
        _ = bridge.observeOutgoing(authGameRequest(msgId: 57, uuid: "new-game"))
        let fresh = bridge.parse(response(msgId: 57, fields: [.bytes(field: 3, value: packed([3, 4, accountId, 5]))]))
        XCTAssertEqual(eventTypes(fresh), ["start_game"])
        XCTAssertNil(bridge.parse(response(msgId: 56, fields: end)))
        XCTAssertNotNil(bridge.parse(newRound()))
    }
}

extension Irc2BridgeTests {
    func testResumedAuthDiscardsPendingMatchInsteadOfLearningItsSeatCount() throws {
        isolateSharedObservedMatchSids(self)
        let bridge = startedBridge()
        let store = ObservedMatchSids.shared
        store.record(sid: "fixture", clientVersionString: "v1")
        let resumed = try XCTUnwrap(authenticate(bridge, sanma: false))
        XCTAssertEqual(resumed.first?[MJAIEventKey.resumesGame] as? Bool, true)
        store.gameDidStart(is3P: true)
        XCTAssertNil(store.observations.first?.is3P)
        store.record(sid: "fixture", clientVersionString: "v1")
        _ = bridge.observeOutgoing(authGameRequest(msgId: 107, uuid: "second"))
        let fresh = bridge.parse(response(msgId: 107, fields: [.bytes(field: 3, value: packed([3, 4, accountId]))]))
        XCTAssertEqual(eventTypes(fresh), ["start_game"])
        XCTAssertEqual(store.observations.first?.is3P, true)
    }
}

extension Irc2BridgeTests {
    func testZeroSeatEchoNeedsValidWinnerOrNineTerminals() async {
        let bridge = startedBridge()
        defer { bridge.fullReset() }
        _ = bridge.observeOutgoing(authGameRequest(msgId: 42, uuid: "seat-zero"))
        _ = bridge.parse(response(msgId: 42, fields: [.bytes(field: 3, value: packed([accountId, 3, 4, 5]))]))
        let tracker = SelfActionEchoTracker.shared
        func check(_ name: String, _ fields: [LiqiField], _ kind: LiqiOperationType, _ valid: Bool,
                   line: UInt = #line) async {
            let baseline = tracker.count
            _ = bridge.parse(prototype(name, fields))
            let echoed = await tracker.waitForEcho(SelfActionEcho(kind), after: baseline, timeoutMs: 10)
            XCTAssertEqual(echoed, valid, line: line)
        }
        let tile: LiqiField = .string(field: 3, value: "5p")
        let zero: LiqiField = .int(field: 4, value: 0)
        await check("ActionHule", [.message(field: 1, fields: [tile])], .ron, true)
        await check("ActionHule", [.message(field: 1, fields: [tile, .bool(field: 5, value: true)])], .tsumo, true)
        for invalid: [LiqiField] in [[], [.string(field: 3, value: "?")], [tile, zero, zero],
                                    [tile, .bytes(field: 4, value: [0])], [tile, .int(field: 5, value: 2)]] {
            await check("ActionHule", [.message(field: 1, fields: invalid)], .ron, false)
        }
        await check("ActionHule", [.bytes(field: 1, value: LiqiEncoder.encodeFields([tile]) + [0x20])], .ron, false)
        let hand: LiqiField = .string(field: 4, value: "9m")
        await check("ActionLiuJu", [.int(field: 1, value: 2), .int(field: 3, value: 0)], .kyushu, false)
        await check("ActionLiuJu", [hand], .kyushu, false)
        await check("ActionLiuJu", [.int(field: 1, value: 1), hand], .kyushu, true)
    }
}

extension Irc2BridgeTests {
    func testYonmaBotReadsSnapshotMetadataAndDoesNotPlayReconstructedDraw() async throws {
        let bot = try BundledCoreMLBot(playerId: 2, hand: { ([], nil) })
        let bridge = startedBridge()
        defer { bridge.fullReset() }
        let batch = try snapshotWithHistory(bridge, players: 4, fields: [5, 7], turn: 2, draw: "9p", wall: 0)
        let result = try await bot.react(events: batch)
        XCTAssertNil(result)
        var broken = try XCTUnwrap(batch.first)
        var meta = try XCTUnwrap(broken[MJAIEventKey.snapshotState] as? [String: Any])
        meta["leftTileCount"] = 71
        broken[MJAIEventKey.snapshotState] = meta
        do {
            _ = try await bot.react(events: [broken])
            XCTFail("無效牌山不應送進推論")
        } catch NativeBotError.invalidEvent { }
    }
}

extension Irc2BridgeTests {
    func testIncompleteRestoreNeverPublishesItsValidPrefixOrKeepsTheOldOffer() throws {
        let operations = LiqiOperationStore()
        let bridge = MajsoulBridge(faultState: LiqiParseFaultState(), operations: operations)
        _ = authenticate(bridge, sanma: false)
        defer { bridge.fullReset() }

        func restore(_ id: UInt16, _ fields: [LiqiField]) -> ProbeEvents {
            _ = bridge.observeOutgoing(Data(LiqiEncoder.encodeRequest(
                method: ".lq.FastTest.syncGame", fields: [], msgId: id)))
            return bridge.parse(response(msgId: id, fields: fields)) ?? []
        }
        func message(_ field: Int, _ items: [LiqiField], trailing: Bool = false) -> LiqiField {
            let bytes = LiqiEncoder.encodeFields(items) + (trailing ? [0x08] : [])
            return .bytes(field: field, value: bytes)
        }
        let sites = ["restore", "snapshot", "player", "meld", "action", "body", "missing",
                     "restoreTwice", "snapshotTwice", "wrongWire", "repeatedName", "repeatedBody"]
        for (index, site) in sites.enumerated() {
            var frame: [LiqiField] = Self.hand13.map { .string(field: 6, value: $0) }
            frame.append(.string(field: 7, value: "9s"))
            for player in 0..<4 {
                var fields: [LiqiField] = [.int(field: 1, value: 25000)]
                if player == 0 {
                    let pon: [LiqiField] = [.int(field: 1, value: 1)] +
                        Array(repeating: .string(field: 2, value: "8s"), count: 3) +
                        [.bytes(field: 3, value: packed([3, 0, 0]))]
                    fields.append(message(5, pon, trailing: site == "meld"))
                }
                frame.append(message(9, fields, trailing: site == "player" && player == 1))
            }
            let draw: [LiqiField] = [.int(field: 1, value: 1)]
            var action: [LiqiField] = [.string(field: 2, value: "ActionDealTile")]
            if site != "missing" { action.append(message(3, draw, trailing: site == "body")) }
            if site == "repeatedName" { action.append(.string(field: 2, value: "ActionDealTile")) }
            if site == "repeatedBody" { action.append(message(3, draw)) }
            var changes = [message(1, frame, trailing: site == "snapshot"),
                           message(2, action, trailing: site == "action")]
            if site == "snapshotTwice" { changes.append(message(1, frame)) }
            var content = [message(4, changes, trailing: site == "restore")]
            if site == "restoreTwice" { content.append(message(4, changes)) }
            if site == "wrongWire" { content = [.int(field: 4, value: 1)] }
            _ = operations.record(seat: 2, operations: [.init(type: .discard)], source: "old")
            let events = restore(UInt16(200 + index), content)
            XCTAssertTrue(events.isEmpty, site)
            XCTAssertNil(operations.pending, site)
            XCTAssertNotNil(bridge.faultState.blockingByDomain["round"], site)
            XCTAssertNil(bridge.parse(prototype("ActionDealTile", draw)), site)
            XCTAssertEqual(eventTypes(bridge.parse(newRound())).first, "start_kyoku", site)
            XCTAssertNil(bridge.faultState.blocking, site)
        }
        // 完整局首獨立於不用的快照，明示終局也不依賴舊的還原資料。
        let fields: [LiqiField] = [.int(field: 2, value: 1), .bytes(field: 6, value: packed([25000, 25000, 25000, 25000]))]
            + Self.hand13.map { .string(field: 4, value: $0) }
        let opening: [LiqiField] = [.string(field: 2, value: "ActionNewRound"), message(3, fields)]
        let recovery = message(4, [message(1, [], trailing: true), message(2, opening)])
        XCTAssertEqual(eventTypes(restore(220, [recovery])), ["start_kyoku", "tsumo"])
        XCTAssertEqual(eventTypes(restore(221, [.int(field: 2, value: 1), message(4, [], trailing: true)])), ["end_game"])
    }
}

extension Irc2BridgeTests {
    func testPlayerFallbackPreservesEmptySeatsAndRejectsUnreliableOrder() throws {
        let bridge = startedBridge()
        defer { bridge.fullReset() }
        func player(_ id: Int) -> LiqiField { .message(field: 2, fields: [.int(field: 1, value: id)]) }
        func start(_ fields: [LiqiField]) -> [String: Any]? {
            _ = bridge.observeOutgoing(authGameRequest(msgId: 51, uuid: "fallback"))
            return bridge.parse(response(msgId: 51, fields: fields))?.first
        }
        let omitted = LiqiField.message(field: 2, fields: [])
        let rest = [player(4), player(accountId), player(5)]
        let first = try XCTUnwrap(start([omitted] + rest))
        XCTAssertEqual(first["id"] as? Int, Self.ownSeat)
        XCTAssertEqual(first["is3P"] as? Bool, false)
        let three = start([omitted, player(4), player(accountId)])
        XCTAssertEqual(three?["id"] as? Int, Self.ownSeat)
        XCTAssertEqual(three?["is3P"] as? Bool, true)
        let explicitEmpty = start([omitted] + rest + [.bytes(field: 3, value: [])])
        XCTAssertEqual(explicitEmpty?["id"] as? Int, Self.ownSeat)
        XCTAssertEqual(explicitEmpty?["is3P"] as? Bool, false)

        let badPlayers: [LiqiField] = [
            .bytes(field: 2, value: [8, 3, 8]),
            .message(field: 2, fields: [.bytes(field: 1, value: [3])]),
            .message(field: 2, fields: [.int(field: 1, value: 3), .int(field: 1, value: 9)]),
            player(Int(UInt32.max) + 1)
        ]
        for bad in badPlayers {
            XCTAssertNil(start([bad] + rest))
            // 可用的明確座位表優先於不完整的玩家資料。
            let exact = try XCTUnwrap(start([bad] + rest + [.bytes(field: 3, value: packed([accountId, 3, 4, 5]))]))
            XCTAssertEqual(exact["id"] as? Int, 0)
        }
        XCTAssertNil(start([player(3)] + rest + [.bytes(field: 3, value: [0x80])]))
        XCTAssertNil(start([.bytes(field: 3, value: packed([3, 4, accountId, Int(UInt32.max) + 1]))]))
    }

    func testUnboundGameCannotTeachLaterMatchAndRebindingCutsOffOldEcho() async throws {
        isolateSharedObservedMatchSids(self)
        let store = ObservedMatchSids.shared
        let tracker = SelfActionEchoTracker.shared
        let bridge = startedBridge()
        defer { bridge.fullReset() }
        for (index, failure) in [[LiqiField.message(field: 1, fields: [.int(field: 1, value: 1)])],
                                 [.bytes(field: 3, value: packed([3, 3, 4, 5]))]].enumerated() {
            store.reset()
            store.record(sid: "fixture", clientVersionString: "v1")
            let baseline = tracker.count
            _ = bridge.observeOutgoing(authGameRequest(msgId: 71, uuid: "bad-\(index)"))
            XCTAssertNil(bridge.parse(response(msgId: 71, fields: failure)))
            _ = bridge.observeOutgoing(authGameRequest(msgId: 72, uuid: "good-\(index)"))
            let game = bridge.parse(response(msgId: 72, fields: [.bytes(field: 3, value: packed([3,4,accountId,5]))]))
            XCTAssertEqual(eventTypes(game), ["start_game"])
            XCTAssertNil(store.observations.first?.is3P)
            let fresh = tracker.count
            _ = bridge.parse(discard(seat: Self.ownSeat, tile: "1p"))
            let event = SelfActionEcho(.discard, tile: "1p")
            let stale = await tracker.waitForEcho(event, after: baseline, timeoutMs: 10)
            let current = await tracker.waitForEcho(event, after: fresh, timeoutMs: 10)
            XCTAssertFalse(stale)
            XCTAssertTrue(current)
        }
    }
}
extension Irc2BridgeTests {
    func testManualPassRequiresExactLiveRequestAndSuccessfulReply() throws {
        let store = LiqiOperationStore()
        let bridge = MajsoulBridge(faultState: LiqiParseFaultState(), operations: store)
        _ = try XCTUnwrap(authenticate(bridge, sanma: false))
        func offer(_ kind: LiqiOperationType = .pon, seat: Int = 2) -> LiqiOperationSnapshot {
            store.record(seat: seat, operations: [.init(type: kind)],
                         source: kind == .ankan || kind == .discard ? "ActionDealTile" : "ActionDiscardTile")
        }
        func send(_ spec: LiqiRequestSpec, fields: [LiqiField]? = nil, socket: Int = 4, id: UInt16 = 144) {
            let frame = Data(LiqiEncoder.encodeRequest(method: spec.method, fields: fields ?? spec.fields, msgId: id))
            XCTAssertEqual(bridge.observeOutgoing(frame, socketId: socket)?["type"] as? String, "request")
        }
        func reply(_ fields: [LiqiField] = [], socket: Int = 4, id: UInt16 = 144) {
            XCTAssertNil(bridge.parse(response(msgId: id, fields: fields), socketId: socket))
        }
        for kind: LiqiOperationType in [.pon, .ron, .ankan] {
            let current = offer(kind)
            XCTAssertTrue(store.cancelAutomatic(current.sequence))
            let pass = LiqiRequestBuilder.cancel(channel: current.passChannel, timeuse: 12)
            send(pass)
            reply(socket: 9)
            reply(id: 143)
            XCTAssertEqual(store.pending?.sequence, current.sequence)
            send(LiqiRequestBuilder.pon(index: 0), socket: 8)
            reply(socket: 8)
            XCTAssertEqual(store.pending?.sequence, current.sequence)
            reply()
            XCTAssertNil(store.pending, "Manual pass has no subsequent action event")
            XCTAssertEqual(store.automaticState(current.sequence), .expired)
            XCTAssertEqual(store.latest?.sequence, current.sequence)
        }
        let pass = LiqiRequestBuilder.cancel(channel: .chiPengGang)
        for fields: [LiqiField] in [[.message(field: 1, fields: [.int(field: 1, value: 17)])],
                                    [.int(field: 1, value: 0)], [.bytes(field: 1, value: [0x80])]] {
            let current = offer()
            send(pass)
            reply(fields)
            reply()
            XCTAssertEqual(store.pending?.sequence, current.sequence)
        }
        for fields: [LiqiField] in [[], [.int(field: 3, value: 0)], [.int(field: 3, value: 2)],
                                    [.int(field: 1, value: 3), .int(field: 3, value: 1)],
                                    [.int(field: 3, value: 1), .int(field: 3, value: 1)],
                                    [.string(field: 3, value: "1")]] {
            let current = offer()
            send(pass, fields: fields)
            reply()
            XCTAssertEqual(store.pending?.sequence, current.sequence)
        }
        for current in [offer(seat: 1)] {
            send(pass)
            reply()
            XCTAssertEqual(store.pending?.sequence, current.sequence)
        }
        // Explicit protobuf defaults are legal. Fixed-width or repeated fields are not.
        _ = offer()
        send(pass, fields: [.int(field: 1, value: 0), .int(field: 3, value: 1)])
        reply()
        XCTAssertNil(store.pending, "A pass can carry an explicit operation type of zero")
        for field: UInt8 in [0x0d, 0x1d] {
            let snapshot = offer()
            let fixed = Data(LiqiEncoder.encodeEnvelope(type: .request, msgId: 144, method: pass.method,
                payload: [field, 0, 0, 0, 0] + LiqiEncoder.encodeFields([.int(field: 3, value: 1)])))
            _ = bridge.observeOutgoing(fixed, socketId: 4)
            reply()
            XCTAssertEqual(store.pending?.sequence, snapshot.sequence)
        }
        let same = offer()
        send(pass)
        send(pass)
        reply()
        reply()
        XCTAssertEqual(store.pending?.sequence, same.sequence, "Ambiguous request identifiers cannot clear a pass")
        // A third request reusing this key must not consume either previous response.
        send(pass)
        send(pass)
        reply()
        let following = offer()
        send(pass)
        reply()
        XCTAssertEqual(store.pending?.sequence, following.sequence, "A late reply consumed the newer offer")
        reply()
        XCTAssertEqual(store.pending?.sequence, following.sequence)
        send(pass)
        reply()
        XCTAssertNil(store.pending, "A fresh request is valid after draining all ambiguous replies")
        let another = offer()
        let truncated = Data(LiqiEncoder.encodeEnvelope(type: .request, msgId: 144, method: pass.method,
            payload: LiqiEncoder.encodeFields([.int(field: 3, value: 1)]) + [0x80]))
        _ = bridge.observeOutgoing(truncated, socketId: 4)
        reply()
        XCTAssertEqual(store.pending?.sequence, another.sequence)
        send(pass, id: LiqiMsgIdAllocator.pluginRangeStart)
        reply(id: LiqiMsgIdAllocator.pluginRangeStart)
        XCTAssertEqual(store.pending?.sequence, another.sequence)
        send(LiqiRequestBuilder.cancel(channel: .selfOperation))
        reply()
        XCTAssertEqual(store.pending?.sequence, another.sequence)
        for fields: [LiqiField] in [
            [.int(field: 1, value: 0), .int(field: 1, value: 0), .int(field: 3, value: 1)],
            [.string(field: 1, value: "0"), .int(field: 3, value: 1)]
        ] {
            send(pass, fields: fields)
            reply()
            XCTAssertEqual(store.pending?.sequence, another.sequence)
        }
        send(pass)
        reply([.message(field: 1, fields: []), .message(field: 1, fields: [])])
        XCTAssertEqual(store.pending?.sequence, another.sequence)
        send(pass)
        let badReply = Data(LiqiEncoder.encodeEnvelope(type: .response, msgId: 144, method: "", payload: [0x80]))
        _ = bridge.parse(badReply, socketId: 4)
        XCTAssertEqual(store.pending?.sequence, another.sequence)
        send(pass, fields: [.int(field: 1, value: 0), .int(field: 3, value: 1)])
        reply()
        XCTAssertNil(store.pending)
        let own = offer(.discard)
        send(LiqiRequestBuilder.cancel(channel: .selfOperation))
        reply()
        XCTAssertEqual(store.pending?.sequence, own.sequence)
        _ = offer()
        send(pass)
        let newer = offer()
        reply()
        XCTAssertEqual(store.pending?.sequence, newer.sequence)
        send(pass)
        bridge.reset()
        let reconnected = offer()
        reply()
        XCTAssertEqual(store.pending?.sequence, reconnected.sequence)
        send(pass)
        reply([.message(field: 1, fields: [])])
        XCTAssertNil(store.pending)
    }
}
