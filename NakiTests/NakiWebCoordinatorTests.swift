//
//  NakiWebCoordinatorTests.swift
//  NakiTests
//
//  連線狀態文案，以及消費者對重複錯誤只記第一次 log。
//

import XCTest

@testable import Naki

@MainActor
final class NakiWebCoordinatorTests: XCTestCase {

    private var store: GameStore!
    private var coordinator: NakiWebCoordinator!

    override func setUp() async throws {
        store = GameStore()
        coordinator = NakiWebCoordinator(store: store)
    }

    override func tearDown() async throws {
        coordinator.eventStream.stopConsumer()
        coordinator = nil
        store = nil
    }

    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return condition()
    }

    func testNewBotAndGameStateAreConsistentBeforeConsumingOpening() async throws {
        try coordinator.createBot(playerId: 2, is3P: true)
        _ = try await coordinator.process(event: ["type": "start_game", "id": 2, "is3P": true, "names": ["A", "B", "C"]])
        let hand = ["1p", "2p", "3p", "4p", "5p", "6p", "7p", "8p", "9p", "1s", "2s", "3s", "E"]
        let unknown = Array(repeating: "?", count: 13)
        _ = try await coordinator.process(event: [
            "type": "start_kyoku", "kyoku": 3, "oya": 2, "bakaze": "E", "honba": 0, "kyotaku": 0,
            "scores": [35000, 35000, 35000], "dora_marker": "9s", "tehais": [unknown, unknown, hand]
        ])
        XCTAssertTrue(store.isInGame)
        XCTAssertEqual(store.autoPlaySeat, 2)
        let offer = LiqiOperationStore().record(seat: 1, operations: [.init(type: .tsumo)],
                                                contextTile: "7p", source: "ActionDealTile")
        func decision() -> AutoPlayDecision {
            AutoPlayDecisionResolver.resolve(snapshot: offer, recommendations: [], mode: .auto,
                                             seat: store.autoPlaySeat, isSanma: store.gameState.is3P)
        }
        coordinator.deleteBot()
        XCTAssertFalse(store.isInGame)
        try coordinator.createBot(playerId: 1, is3P: false)
        defer { coordinator.deleteBot() }
        XCTAssertEqual(store.botStatus.playerId, 1)
        XCTAssertFalse(store.botStatus.is3P)
        let before = decision()
        XCTAssertEqual(before, .send(action: .hora, tile: "7p"))
        XCTAssertEqual(store.gameState.kyoku, 0)
        XCTAssertEqual(store.autoPlaySeat, store.botStatus.playerId)
        XCTAssertEqual(store.gameState.is3P, store.botStatus.is3P)
        XCTAssertFalse(store.isInGame)
        _ = try await coordinator.process(event: ["type": "start_game", "id": 1, "names": ["A", "B", "C", "D"]])
        XCTAssertEqual(before, decision())
        XCTAssertEqual(store.autoPlaySeat, 1)
        XCTAssertFalse(store.gameState.is3P)
        XCTAssertFalse(store.isInGame)
    }

    func testStatusMessageFollowsConnectionState() async {
        coordinator.websocketHandler.onWebSocketStatusChanged?(true)
        let connected = await waitUntil { self.store.statusMessage == L10n.text("已連線到雀魂伺服器") }
        XCTAssertTrue(connected, store.statusMessage)

        coordinator.websocketHandler.onWebSocketStatusChanged?(false)
        let disconnected = await waitUntil { self.store.statusMessage == L10n.text("已斷開連線") }
        XCTAssertTrue(disconnected, store.statusMessage)
    }

    private func errorLogCount(_ eventType: String) -> Int {
        LogManager.shared.entries.filter { $0.message.contains("處理 \(eventType) 時發生錯誤") }.count
    }

    /// 同一個錯誤連續出現只記一次；換了錯誤訊息就再記
    func testConsumerLogsRepeatedErrorOnlyOnce() async {
        let a = "bogus_a_\(UUID().uuidString.prefix(6))", b = "bogus_b_\(UUID().uuidString.prefix(6))"
        let emit = { (type: String) in self.coordinator.websocketHandler.onMJAIEvent?(["type": type]) }
        coordinator.websocketHandler.onMJAIEvent?(["type": "start_game", "id": 0, "names": ["A", "B", "C", "D"]])
        let ready = await waitUntil { self.store.botStatus.isActive }
        XCTAssertTrue(ready)

        emit(a); emit(a); emit(b)
        let done = await waitUntil { self.errorLogCount(b) >= 1 }
        XCTAssertTrue(done)
        XCTAssertEqual(errorLogCount(a), 1, "第二次同樣的錯誤不再記")
        XCTAssertEqual(errorLogCount(b), 1, "換了錯誤訊息要再記")
    }

    /// BR-01：排隊中重載頁面 → 待回填的 sid 作廢；之後的友人房 start_game 不得改寫段位場 sid 的人數
    private final class Observer: BotResponseObserving {
        var ended = 0
        var changed = 0
        var responded = 0
        func botDidRespond() { responded += 1 }
        func botDidReset() {}
        func sessionDidChange() { changed += 1 }
        func roundDidEnd() { ended += 1 }
        func roundDidBegin() {}
        func gameDidEnd() { ended += 1 }
        nonisolated deinit {}
    }

    func testLiveUntaggedDecisionStillFeedsTheHandButCannotBePublished() async throws {
        let gated = GatedBot(outcome: .success(BotReaction(
            action: ["type": "dahai", "actor": 0, "pai": "1p"],
            recommendations: [.init(tile: "1p", probability: 1, actionType: .discard)], source: "local")))
        coordinator.bot.injectBotForTesting(gated)
        let pending = Task { try await self.coordinator.process(event: ["type": "tsumo", "actor": 0, "pai": "1p"]) }
        let entered = await waitUntil { gated.isWaiting }
        guard entered else { pending.cancel(); gated.open(); return XCTFail("推論沒有開始") }
        gated.open()
        let response = try await pending.value
        XCTAssertNil(response)
        XCTAssertEqual(store.tsumoTile, "1p")
        XCTAssertTrue(coordinator.bot.lastRecommendations.isEmpty)
        XCTAssertTrue(store.recommendations.isEmpty)
        XCTAssertNil(store.recommendationsOplistSequence)
    }

    func testNavigationDropsInFlightInferenceWithoutRepublishingOrClearingNewError() async throws {
        let observer = Observer()
        coordinator.observer = observer
        let gated = GatedBot(outcome: .success(BotReaction(action: nil, recommendations: [
            .init(tile: "5p", probability: 1, actionType: .discard)
        ], source: "local")))
        coordinator.bot.injectBotForTesting(gated)
        let pending = Task { try await self.coordinator.process(event: ["type": "tsumo", "actor": 0, "pai": "1p"]) }
        let entered = await waitUntil { gated.isWaiting }
        guard entered else { pending.cancel(); gated.open(); return XCTFail("推論沒有開始") }
        coordinator.webNavigationDidStart()
        store.botFailure = "new-page"
        gated.open()
        let response = try await pending.value
        XCTAssertNil(response)
        XCTAssertEqual(store.botFailure, "new-page")
        XCTAssertTrue(store.recommendations.isEmpty)
        XCTAssertEqual(observer.responded, 0)
        XCTAssertEqual(observer.changed, 1)
    }

    func testBadResyncSeatReturnsErrorWithoutReplacingLiveBot() throws {
        let generation = coordinator.bot.generation
        for (id, sanma) in [(Int.min, false), (256, true), (3, true), (4, false)] {
            XCTAssertThrowsError(try coordinator.createBot(playerId: id, is3P: sanma))
            XCTAssertEqual(coordinator.bot.generation, generation)
        }
    }

    func testNavigationDiscardsQueuedAndRetainedCallbacksIncludingStatus() async {
        let observer = Observer()
        coordinator.observer = observer
        let oldEvent = coordinator.websocketHandler.onMJAIEvent
        let oldStatus = coordinator.websocketHandler.onWebSocketStatusChanged
        oldStatus?(true)
        oldEvent?(["type": "end_kyoku"])
        coordinator.webNavigationDidStart()
        oldStatus?(true)
        oldEvent?(["type": "end_game"])
        // 新入口的事件作為屏障，避免在消費者還沒啟動時就作斷言。
        coordinator.websocketHandler.onMJAIEvent?(["type": "start_kyoku"])
        let delivered = await waitUntil { self.coordinator.eventStream.eventCount > 0 }
        XCTAssertTrue(delivered)
        XCTAssertFalse(store.isConnected)
        XCTAssertEqual(coordinator.eventStream.eventCount, 1)
        XCTAssertEqual(observer.ended, 0)
        XCTAssertEqual(observer.changed, 1)
        XCTAssertEqual(observer.responded, 0)
    }

    func testReconnectInfersThreePlayersFromNamesWhenFlagIsOmitted() async {
        coordinator.websocketHandler.onWebSocketStatusChanged?(true)
        coordinator.websocketHandler.onMJAIEvent?(["type": "start_game", "names": ["A", "B", "C"], "id": 1])
        coordinator.websocketHandler.onWebSocketStatusChanged?(false)
        coordinator.websocketHandler.onWebSocketStatusChanged?(true)
        let ready = await waitUntil { self.store.statusMessage == L10n.text("Bot 已重新同步 (Player \(1))") }
        XCTAssertTrue(ready, store.statusMessage)
        XCTAssertTrue(store.isConnected)
        XCTAssertTrue(coordinator.bot.is3P)
        XCTAssertEqual(coordinator.eventStream.eventCount, 1)
        XCTAssertTrue(coordinator.eventStream.hasActiveConsumer)
    }

    func testNavigationStartClearsAwaitingGameKind() {
        isolateSharedObservedMatchSids(self)
        ObservedMatchSids.shared.record(sid: "ranked", clientVersionString: "v1")

        coordinator.webNavigationDidStart()
        ObservedMatchSids.shared.gameDidStart(is3P: true)

        XCTAssertNil(ObservedMatchSids.shared.observations[0].is3P)
    }
}
