//
//  BundledCoreMLBotTests.swift
//  NakiTests
//
//  自己副露後沒有 MJAI 事件可觸發推論，推薦要對當前狀態重新推論（用內建模型）。
//

import MortalSwift
import XCTest

@testable import Naki

@MainActor
final class BundledCoreMLBotTests: XCTestCase {

    func testOwnPonRefreshesDiscardRecommendationsFromCurrentState() async throws {
        let afterPon = ["2m", "3m", "4p", "5p", "6p", "7s", "8s", "9s", "E", "E", "S"].compactMap { Tile(mjaiString: $0) }
        let bot = try BundledCoreMLBot(playerId: 0, hand: { (afterPon, nil) })
        let hand = ["1m", "1m", "2m", "3m", "4p", "5p", "6p", "7s", "8s", "9s", "E", "E", "S"]
        let unknown = [String](repeating: "?", count: 13)
        let events: [[String: Any]] = [
            ["type": "start_game", "id": 0, "names": ["A", "B", "C", "D"]],
            ["type": "start_kyoku", "bakaze": "E", "kyoku": 1, "honba": 0, "kyotaku": 0, "oya": 1,
             "scores": [25000, 25000, 25000, 25000], "dora_marker": "C", "tehais": [hand, unknown, unknown, unknown]],
            ["type": "tsumo", "actor": 1, "pai": "?"],
            ["type": "dahai", "actor": 1, "pai": "1m", "tsumogiri": false],
            ["type": "pon", "actor": 0, "target": 1, "pai": "1m", "consumed": ["1m", "1m"]],
        ]
        var last: BotReaction?
        for event in events { last = try await bot.react(events: [event]) }

        XCTAssertNil(last?.action, "副露後只刷新推薦，沒有動作要回")
        XCTAssertFalse(last?.recommendations.isEmpty ?? true)
        XCTAssertTrue(last?.recommendations.allSatisfy { $0.actionType == .discard } ?? false)
    }

    private typealias Event = [String: Any]
    private let opening = ["1m", "2m", "3m", "4m", "5m", "6m", "7m", "8m", "9m", "1p", "2p", "3p", "4p"]

    private func start(hand: [String], dealer: Int = 0) -> [Event] {
        let unknown = Array(repeating: "?", count: 13)
        return [
            ["type": "start_game", "id": 0, "names": ["A", "B", "C", "D"]],
            ["type": "start_kyoku", "bakaze": "E", "kyoku": dealer + 1, "honba": 0, "kyotaku": 0,
             "oya": dealer, "scores": Array(repeating: 25000, count: 4), "dora_marker": "1s",
             "tehais": [hand, unknown, unknown, unknown]]
        ]
    }

    private func decode(_ event: Event) throws -> MJAIEvent {
        try JSONDecoder().decode(MJAIEvent.self, from: JSONSerialization.data(withJSONObject: event))
    }

    func testRiichiPreviewMatchesADeclaredCopyAndLeavesLivePositionIntact() throws {
        let position = YonmaPosition(playerId: 0)
        let copy = PlayerState(playerId: 0)
        let draw: Event = ["type": "tsumo", "actor": 0, "pai": "9s"]
        for event in start(hand: opening) + [draw] {
            _ = try position.apply(decode(event))
            _ = copy.update(event: try decode(event))
        }
        let revision = position.state.revision
        let live = ObsEncoder.encode(state: position.state)
        _ = copy.update(event: .reach(.init(actor: 0)))
        let expected = ObsEncoder.encode(state: copy)
        let preview = position.declarationEncoding()
        XCTAssertEqual(preview.mask, expected.mask)
        XCTAssertTrue(preview.obs == expected.obs)
        XCTAssertEqual(preview.mask.prefix(37).filter { $0 == 1 }.count, 3)
        XCTAssertEqual(position.state.revision, revision)
        XCTAssertFalse(position.state.riichiDeclared[0])
        XCTAssertEqual(live.mask.prefix(37).filter { $0 == 1 }.count, 14)
        XCTAssertEqual(live.mask, ObsEncoder.encode(state: position.state).mask)
        XCTAssertTrue(live.obs == ObsEncoder.encode(state: position.state).obs)
    }

    func testDecliningRecommendedReachKeepsNextTurnEqualToExternalEventsOnly() async throws {
        let controller = NativeBotController(operations: LiqiOperationStore())
        try controller.createBot(playerId: 0)
        let neutral = try MortalBot(playerId: 0)
        let draw: Event = ["type": "tsumo", "actor": 0, "pai": "9s"]
        let begin = start(hand: opening) + [draw]
        var next: [Event] = [["type": "dahai", "actor": 0, "pai": "9s", "tsumogiri": true]]
        for (seat, tile) in [(1, "E"), (2, "S"), (3, "W")] {
            next.append(["type": "tsumo", "actor": seat, "pai": "?"])
            next.append(["type": "dahai", "actor": seat, "pai": tile, "tsumogiri": true])
        }
        next.append(draw)
        for batch in [begin, next] {
            for event in batch {
                _ = try await controller.react(event: event)
                _ = try await neutral.react(event: decode(event))
            }
            let mask = await neutral.getLastMask()
            let probs = await neutral.getLastProbs()
            XCTAssertEqual(mask.prefix(37).filter { $0 == 1 }.count, 14)
            XCTAssertEqual(mask[37], 1)
            let reach = try XCTUnwrap(controller.lastRecommendations.first { $0.actionType == .riichi })
            XCTAssertEqual(reach.probability, Double(probs[37]), accuracy: 0.000001)
            if batch.count == begin.count {
                XCTAssertEqual(controller.lastRecommendations.first?.actionType, .riichi)
            }
        }
    }

    func testDaiminkanHasNoDecisionUntilReplacementDraw() async throws {
        let hand = ["1m", "1m", "1m", "2m", "3m", "4m", "1s", "2s", "3s", "5p", "6p", "7p", "9p"]
        let bot = try BundledCoreMLBot(playerId: 0, hand: { ([], nil) })
        let events: [Event] = start(hand: hand, dealer: 1) + [
            ["type": "tsumo", "actor": 1, "pai": "?"],
            ["type": "dahai", "actor": 1, "pai": "1m", "tsumogiri": true],
            ["type": "daiminkan", "actor": 0, "target": 1, "pai": "1m", "consumed": ["1m", "1m", "1m"]]
        ]
        let reaction = try await bot.react(events: events)
        XCTAssertNil(reaction)
        let replacement = try await bot.react(events: [["type": "tsumo", "actor": 0, "pai": "9p"]])
        XCTAssertFalse(replacement?.recommendations.isEmpty ?? true)
    }

    func testKakanUpdatesOnlyMatchingPonAndOpensRonForRelativeOpponent() throws {
        let tile = try XCTUnwrap(Tile(mjaiString: "5p"))
        let red = try XCTUnwrap(Tile(mjaiString: "5pr"))
        for (actor, furiten, waiting) in [(0, false, true), (0, true, true), (0, false, false), (2, false, true)] {
            let position = YonmaPosition(playerId: 2)
            let state = position.state
            let other = state.toRelative(actor)
            state.fuuroOverview[other] = [[tile, .east, .west], [tile, tile, tile]]
            state.atFuriten = furiten
            state.waits[tile.index] = waiting
            let kan = MJAIEvent.kakan(.init(actor: actor, pai: red, consumed: [tile, tile, tile]))
            let decision = try position.apply(kan)
            XCTAssertEqual(state.fuuroOverview[other][0].count, 3)
            XCTAssertEqual(state.fuuroOverview[other][1], [tile, tile, tile, red])
            let ron = actor != 2 && !furiten && waiting
            XCTAssertEqual(state.lastCans.canRonAgari, ron)
            XCTAssertEqual(state.pendingSameCycleFuriten, ron)
            XCTAssertEqual(decision == .reaction, ron)
            guard ron else { continue }
            let action = ActionDecoder.decode(actionIdx: PlayerState.ActionIndex.hora, state: state)
            guard case .hora(let win) = action else { return XCTFail("搶槓缺少和牌動作") }
            XCTAssertEqual(win.target, actor)
            XCTAssertEqual(win.pai, red)
            _ = try position.apply(.tsumo(.init(actor: actor, pai: .unknown)))
            XCTAssertTrue(state.atFuriten)
            XCTAssertFalse(state.lastCans.canRonAgari)
        }
    }

    func testRiichiKanAndSecondDiscardAtSelfPrompt() throws {
        let hand = ["3m", "3m", "3m", "3m", "4m", "5m", "7p", "7p", "7p", "1s", "2s", "3s", "E"]
        let position = YonmaPosition(playerId: 0)
        let events = start(hand: hand) + [
            ["type": "tsumo", "actor": 0, "pai": "9s"],
            ["type": "reach", "actor": 0],
            ["type": "dahai", "actor": 0, "pai": "9s", "tsumogiri": true],
            ["type": "reach_accepted", "actor": 0],
            ["type": "tsumo", "actor": 0, "pai": "7p"]
        ]
        for e in events { _ = try position.apply(decode(e)) }
        XCTAssertTrue(position.state.riichiAccepted[0])
        let threes = try XCTUnwrap(Tile(mjaiString: "3m"))
        let sevens = try XCTUnwrap(Tile(mjaiString: "7p"))
        let choices = position.state.ankanCandidates.map { $0.index }
        let mask = ObsEncoder.encode(state: position.state).mask
        XCTAssertNotEqual(mask[PlayerState.ActionIndex.kan], 0)
        XCTAssertTrue(choices.contains(sevens.index))
        XCTAssertFalse(choices.contains(threes.index), "立直前已持有的四張仍列入暗槓")
        let store = LiqiOperationStore()
        let offer = store.record(seat: 0, operations: [.init(type: .ankan, combination: ["7p|7p|7p|7p"])],
                                 contextTile: "7p", source: "ActionDealTile")
        let wrong = Recommendation(tile: "kan", probability: 0.7, actionType: .kan, kanKind: .ankan,
                                   consumed: Array(repeating: "3m", count: 4))
        let discard = Recommendation(tile: "7p", probability: 0.3, actionType: .discard)
        func resolve(_ rows: [Recommendation]) -> AutoPlayDecision {
            AutoPlayDecisionResolver.resolve(snapshot: offer, recommendations: rows, mode: .auto,
                                             seat: 0, isSanma: false, recommendationsOplistSequence: offer.sequence)
        }
        XCTAssertTrue(offer.isOptionalSelfPrompt)
        XCTAssertNil(offer.meldChoice(for: wrong))
        let primary = resolve([discard])
        let secondary = resolve([wrong, discard])
        XCTAssertEqual(primary, .send(action: .none, tile: ""))
        XCTAssertEqual(secondary, primary, "同一批合法的次選摸切也應轉為取消")
    }

    func testRiichiQuadRequiresUnchangedWaitsAndAcceptsRedFourthTile() throws {
        let changed = ["1m", "1m", "1m", "2m", "3m", "4m", "5m", "6m", "7m", "8m", "9m", "9m", "9m"]
        let valid = ["1m", "2m", "3m", "4m", "5m", "6m", "5p", "5p", "5p", "1s", "2s", "3s", "E"]
        for (hand, tile, allowed) in [(changed, "1m", false), (valid, "5pr", true)] {
            let position = YonmaPosition(playerId: 0)
            let events = start(hand: hand) + [
                ["type": "tsumo", "actor": 0, "pai": "9s"],
                ["type": "reach", "actor": 0],
                ["type": "dahai", "actor": 0, "pai": "9s", "tsumogiri": true],
                ["type": "reach_accepted", "actor": 0],
                ["type": "tsumo", "actor": 0, "pai": tile]
            ]
            for event in events { _ = try position.apply(decode(event)) }
            let state = position.state
            XCTAssertEqual(state.lastCans.canAnkan, allowed, tile)
            XCTAssertEqual(state.ankanCandidates.count, allowed ? 1 : 0, tile)
            XCTAssertEqual(ObsEncoder.encode(state: state).mask[PlayerState.ActionIndex.kan] != 0, allowed, tile)
            if allowed { XCTAssertTrue(state.akasInHand[1]) }
            else { XCTAssertTrue(state.lastCans.canTsumoAgari, "禁止暗槓不影響自摸") }
        }
    }

    func testKanSelectionUsesSecondMaskAndRestoresBothCandidateLists() throws {
        let position = YonmaPosition(playerId: 0)
        let state = position.state
        let red = try XCTUnwrap(Tile(mjaiString: "5pr"))
        let five = red.deaka
        state.lastCans.canAnkan = true
        state.lastCans.canKakan = true
        state.ankanCandidates = [.east, .west]
        state.kakanCandidates = [five]
        state.fuuroOverview[0] = [[five, five, five]]
        state.addTile(red)
        for _ in 0..<4 {
            state.addTile(.east)
            state.addTile(.west)
        }
        let kan = PlayerState.ActionIndex.kan
        let add: MJAIAction?
        do {
            add = try position.decode(index: kan) { encoded in
                XCTAssertEqual(encoded.mask.indices.filter { encoded.mask[$0] != 0 }, [five.index, Tile.east.index, Tile.west.index])
                return five.index
            }
        } catch {
            return XCTFail("選擇合法加槓時解碼失敗 \(error)")
        }
        guard case .kakan(let kakan) = add else { return XCTFail("模型選了加槓卻送暗槓") }
        XCTAssertEqual(kakan.pai, red)
        XCTAssertEqual(kakan.consumed, [five, five, five])
        let closed = try position.decode(index: kan) { _ in Tile.west.index }
        guard case .ankan(let ankan) = closed else { return XCTFail("沒有選到第二組暗槓") }
        XCTAssertEqual(ankan.consumed, [.west, .west, .west, .west])
        XCTAssertThrowsError(try position.decode(index: kan) { _ in Tile.north.index })
        XCTAssertEqual(state.ankanCandidates, [.east, .west])
        XCTAssertEqual(state.kakanCandidates, [five])
        XCTAssertTrue(state.akasInHand[1])
    }

    func testBundledRiichiKanAgainstSinglePermittedQuad() async throws {
        var tsumo: Tile?
        var holding: [Tile] = []
        let bot = try BundledCoreMLBot(playerId: 0, hand: { (holding, tsumo) })
        var checked = 0
        for quad in [3, 1, 9, 2, 7, 8] {
            let neighbors = quad <= 3 ? [quad + 1, quad + 2] : [quad - 2, quad - 1]
            for draw in [7, 1, 9, 4, 3, 2, 6, 8] {
                bot.reset()
                let old = "\(quad)m"
                let current = "\(draw)p"
                var hand = Array(repeating: old, count: 4)
                hand += neighbors.map { "\($0)m" }
                hand += Array(repeating: current, count: 3)
                hand += ["1s", "2s", "3s", "E"]
                holding = hand.compactMap { Tile(mjaiString: $0) }
                tsumo = Tile(mjaiString: current)
                var events = start(hand: hand)
                events += [
                    ["type": "tsumo", "actor": 0, "pai": "9s"],
                    ["type": "reach", "actor": 0],
                    ["type": "dahai", "actor": 0, "pai": "9s", "tsumogiri": true],
                    ["type": "reach_accepted", "actor": 0]
                ]
                for seat in 1...3 {
                    events.append(["type": "tsumo", "actor": seat, "pai": "?"])
                    events.append(["type": "dahai", "actor": seat, "pai": "\(seat + 5)s", "tsumogiri": false])
                }
                events.append(["type": "tsumo", "actor": 0, "pai": current])
                let result = try await bot.react(events: events)
                let rows = try XCTUnwrap(result?.recommendations)
                let offer = LiqiOperationStore().record(seat: 0, operations: [
                    .init(type: .ankan, combination: [Array(repeating: current, count: 4).joined(separator: "|")])
                ], contextTile: current, source: "ActionDealTile")
                let decision = AutoPlayDecisionResolver.resolve(
                    snapshot: offer, recommendations: rows, mode: .auto, seat: 0, isSanma: false,
                    recommendationsOplistSequence: offer.sequence)
                checked += 1
                if rows.first?.actionType == .kan {
                    XCTAssertEqual(rows.first?.consumed, Array(repeating: current, count: 4))
                }
                if case .none = decision { XCTFail("原有 \(old) 四張，摸 \(current) 後無法處理提示") }
            }
        }
        XCTAssertEqual(checked, 48)
    }

    func testMalformedEventsAreRejectedBeforeChangingMortalState() throws {
        let position = YonmaPosition(playerId: 0)
        _ = try position.apply(decode(start(hand: opening)[1]))
        let initial = position.state.revision
        let bad: [Event] = [
            ["type": "tsumo", "actor": 0, "pai": "?"],
            ["type": "dahai", "actor": 1, "pai": "?", "tsumogiri": true],
            ["type": "reach", "actor": -1],
            ["type": "pon", "actor": 4, "target": 0, "pai": "1m", "consumed": ["1m", "1m"]],
            ["type": "chi", "actor": 0, "target": 3, "pai": "3m", "consumed": ["1m"]],
            ["type": "daiminkan", "actor": 0, "target": 3, "pai": "E", "consumed": ["E", "E"]],
            ["type": "ankan", "actor": 2, "consumed": [String]()],
            ["type": "kakan", "actor": 1, "pai": "S", "consumed": ["S", "S", "?"]]
        ]
        for raw in bad {
            let event = try decode(raw)
            XCTAssertThrowsError(try position.apply(event), event.typeName)
            XCTAssertEqual(position.state.revision, initial)
        }
        XCTAssertNil(try position.apply(.tsumo(.init(actor: 1, pai: .unknown))))
    }

    func testTurnDoraVisibilityAndAcceptedRiichiAreScopedToOneRound() throws {
        let position = YonmaPosition(playerId: 0)
        let start = try decode(start(hand: opening)[1])
        _ = try position.apply(start)
        _ = try position.apply(.tsumo(.init(actor: 1, pai: .unknown)))
        XCTAssertEqual(position.state.atTurn, 1)
        XCTAssertEqual(position.state.tilesLeft, 69)
        let red = try XCTUnwrap(Tile(mjaiString: "5sr"))
        _ = try position.apply(.dora(.init(doraMarker: red)))
        XCTAssertEqual(position.state.tilesSeen[red.deaka.index], 1)
        XCTAssertTrue(position.state.akasSeen[2])
        XCTAssertEqual(position.state.doraFactor[red.next.index], 1)
        for _ in 0..<2 { _ = try position.apply(.reachAccepted(.init(actor: 1))) }
        XCTAssertEqual(position.state.scores[1], 24000)
        XCTAssertEqual(position.state.kyotaku, 1)
        _ = try position.apply(start)
        XCTAssertEqual(position.state.atTurn, 0)
        XCTAssertEqual(position.state.tilesLeft, 70)
        XCTAssertEqual(position.state.tilesSeen[red.deaka.index], 0)
        XCTAssertFalse(position.state.akasSeen[2])
        XCTAssertEqual(position.state.scores[1], 25000)
    }
}

extension BundledCoreMLBotTests {
    private func positionWith(_ hand: [String]) throws -> YonmaPosition {
        let position = YonmaPosition(playerId: 0)
        for event in start(hand: hand) { _ = try position.apply(decode(event)) }
        return position
    }

    func testCallMaskRejectsKuikaeDeadEndsAndKeepsOnlyPlayableVariants() throws {
        for (hand, index, allows): ([String], Int, Bool) in [
            (["3m", "4m", "5m", "6m"], PlayerState.ActionIndex.chiLow, false),
            (["1m", "2m", "3m", "3m"], PlayerState.ActionIndex.chiHigh, false),
            (["2m", "3m", "3m", "4m"], PlayerState.ActionIndex.chiMid, false),
            (["2m", "4m", "5m", "6m"], PlayerState.ActionIndex.chiLow, true),
            (["3m", "3m", "3m", "7m"], PlayerState.ActionIndex.pon, true)
        ] {
            let position = try positionWith(hand)
            for tile in ["1p", "2p", "3p"] {
                _ = try position.apply(decode(["type": "pon", "actor": 0, "target": 3, "pai": tile,
                                               "consumed": [tile, tile]]), restoring: true)
            }
            _ = try position.apply(decode(["type": "dahai", "actor": 3, "pai": "3m", "tsumogiri": false]))
            let mask = ObsEncoder.encode(state: position.state).mask
            XCTAssertEqual(mask[index] != 0, allows, "\(hand)")
            if !allows { XCTAssertTrue(position.state.chiCandidates.isEmpty) }
        }
    }

    func testLastDiscardRemovesCallsButPreservesRon() throws {
        let hand = ["3m", "3m", "3m", "4m", "5m", "1p", "2p", "3p", "1s", "2s", "3s", "E", "E"]
        for left in [1, 0] {
            let position = try positionWith(hand)
            position.state.tilesLeft = left
            _ = try position.apply(decode(["type": "dahai", "actor": 3, "pai": "3m", "tsumogiri": false]))
            let mask = ObsEncoder.encode(state: position.state).mask
            for i in [PlayerState.ActionIndex.chiLow, PlayerState.ActionIndex.pon, PlayerState.ActionIndex.kan] {
                XCTAssertEqual(mask[i] != 0, left > 0)
            }
            if left == 0 { XCTAssertEqual(mask[PlayerState.ActionIndex.hora], 1) }
        }
    }

    func testNoFifthKanOrKanOnLastDrawIncludingKakanAndDaiminkan() throws {
        func table(kans: Int, left: Int) throws -> YonmaPosition {
            let hand = ["1m", "1m", "1m", "2p", "3p", "4p", "5p", "1s", "2s", "3s"]
            let position = try positionWith(hand)
            _ = try position.apply(decode(["type": "pon", "actor": 0, "target": 3,
                                            "pai": "2p", "consumed": ["2p", "2p"]]), restoring: true)
            // 同一家四槓，使用四種不同的牌，分別涵蓋明槓與暗槓。
            for (i, tile) in ["W", "N", "P", "F"].prefix(kans).enumerated() {
                let event: Event = i == 0
                    ? ["type": "daiminkan", "actor": 1, "target": 2, "pai": tile,
                       "consumed": Array(repeating: tile, count: 3)]
                    : ["type": "ankan", "actor": 1, "consumed": Array(repeating: tile, count: 4)]
                _ = try position.apply(decode(event), restoring: true)
            }
            position.state.tilesLeft = left
            return position
        }
        for (left, kans, allowed) in [(2, 3, true), (1, 0, false), (2, 4, false)] {
            let position = try table(kans: kans, left: left)
            let state = position.state
            _ = try position.apply(decode(["type": "tsumo", "actor": 0, "pai": "1m"]))
            XCTAssertEqual(state.lastCans.canAnkan, allowed)
            XCTAssertEqual(state.lastCans.canKakan, allowed)
            XCTAssertEqual(!state.kakanCandidates.isEmpty, allowed)
            XCTAssertEqual(!state.ankanCandidates.isEmpty, allowed)
            XCTAssertEqual(ObsEncoder.encode(state: state).mask[PlayerState.ActionIndex.kan] != 0, allowed)
            let other = try table(kans: kans, left: left)
            _ = try other.apply(decode(["type": "tsumo", "actor": 2, "pai": "?"]))
            _ = try other.apply(decode(["type": "dahai", "actor": 2, "pai": "1m", "tsumogiri": false]))
            XCTAssertEqual(other.state.lastCans.canDaiminkan, allowed)
        }
    }

    func testRobbingAnkanRequiresKokushiWaitAndAppliesFuriten() throws {
        let kokushi = ["1m", "9m", "1p", "9p", "1s", "E", "E", "S", "W", "N", "P", "F", "C"]
        let normal = ["1m", "2m", "3m", "1p", "2p", "3p", "1s", "2s", "3s", "7s", "8s", "E", "E"]
        for (hand, furiten, canRon) in [(kokushi, false, true), (kokushi, true, false), (normal, false, false)] {
            let position = try positionWith(hand)
            let state = position.state
            state.atFuriten = furiten
            let kan = try decode(["type": "ankan", "actor": 1, "consumed": Array(repeating: "9s", count: 4)])
            let decision = try position.apply(kan)
            XCTAssertEqual(decision == .reaction, canRon)
            XCTAssertEqual(state.lastCans.canRonAgari, canRon)
            XCTAssertEqual(state.pendingSameCycleFuriten, canRon)
            guard canRon else { continue }
            XCTAssertEqual(ObsEncoder.encode(state: state).mask[PlayerState.ActionIndex.hora], 1)
            guard case .hora(let win) = ActionDecoder.decode(actionIdx: PlayerState.ActionIndex.hora, state: state)
            else { return XCTFail("國士搶暗槓") }
            XCTAssertEqual(win.target, 1)
            XCTAssertEqual(win.pai, Tile(mjaiString: "9s"))
            _ = try position.apply(.tsumo(.init(actor: 1, pai: .unknown)))
            XCTAssertTrue(state.atFuriten)
        }
    }
}
