//
//  YonmaInference.swift
//  Naki
//

import CoreML
import MortalSwift

/// MortalSwift 0.6.0 的 MortalBot 不公開局面。直接使用同版的規則、編碼器與解碼器，
/// 讓宣言牌試算、公開牌與搶槓共用同一份局面，不需要第二個模型或重播歷史。
nonisolated struct YonmaPosition {
    let state: PlayerState

    init(playerId: Int) {
        state = PlayerState(playerId: playerId, version: 4)
    }

    enum Decision { case reaction, afterCall }

    func apply(_ event: MJAIEvent, restoring: Bool = false, snapshot: RoundSnapshot? = nil) throws -> Decision? {
        // 套件會直接索引座位、牌種及 consumed；在任何寫入前檢查重播事件的形狀。
        guard canApply(event) else { throw NativeBotError.invalidEvent }
        if restoring {
            try restore(event, snapshot: snapshot)
            return nil
        }
        if case .reachAccepted(let accepted) = event, state.riichiAccepted[state.toRelative(accepted.actor)] {
            return nil
        }
        let reacts = state.update(event: event)
        switch event {
        case .startKyoku:
            state.atTurn = 0
        case .tsumo(let draw):
            if !kanAllowed {
                state.ankanCandidates.removeAll()
                state.kakanCandidates.removeAll()
                state.lastCans.canAnkan = false
                state.lastCans.canKakan = false
            }
            if draw.actor == state.playerId, state.riichiAccepted[0], state.lastCans.canAnkan {
                let drawn = draw.pai.deaka.index
                state.ankanCandidates.removeAll { $0.deaka.index != drawn }
                if !state.ankanCandidates.isEmpty && !keepsWaitsAfterAnkan(drawn) {
                    state.ankanCandidates.removeAll()
                }
                state.lastCans.canAnkan = !state.ankanCandidates.isEmpty
            }
        case .dahai(let discard) where discard.actor != state.playerId:
            restrictCalls(on: discard.pai)
            return state.lastCans.canAct ? .reaction : nil
        case .chi, .pon:
            return state.lastCans.canDiscard ? .afterCall : nil
        case .ankan(let kan) where kan.actor != state.playerId:
            // 只有國士可搶暗槓。四張明示後再查已見張數會錯過原本的聽牌。
            let tile = kan.consumed[0].deaka
            guard completesOrphans(with: tile) else { return nil }
            return robKan(tile: tile, actor: kan.actor) ? .reaction : nil
        case .kakan(let kan):
            return applyKakan(kan) ? .reaction : nil
        case .dora(let dora):
            // 首張已在 start_kyoku 計數。0.6.0 追加時只更新倍率。
            witness(dora.doraMarker)
        default: break
        }
        return reacts ? .reaction : nil
    }

    /// 純快照的起手已是副露後的手牌。只補公開資訊與面子數，沒有當時的出牌、
    /// 過水、嶺上與食替窗口，不能再觸發推論或從現在手牌扣一次。
    private func restore(_ event: MJAIEvent, snapshot: RoundSnapshot?) throws {
        let actor: Int
        let tiles: [Tile]
        switch event {
        case .startKyoku:
            _ = state.update(event: event)
            state.canWRiichi = false
            state.atTurn = snapshot.map { state.toRelative($0.turn) } ?? 0
            guard let snapshot else { return }
            if let left = snapshot.tilesLeft { state.tilesLeft = left }
            state.atFuriten = snapshot.furiten
            for seat in snapshot.riichi {
                let relative = state.toRelative(seat)
                state.riichiDeclared[relative] = true
                state.riichiAccepted[relative] = true // 分數和供託已含這次立直
            }
            for (seat, river) in snapshot.rivers.enumerated() {
                let relative = state.toRelative(seat)
                for name in river {
                    guard let tile = Tile(mjaiString: name) else { throw NativeBotError.invalidEvent }
                    witness(tile)
                    if relative == 0 { state.discardedTiles[tile.deaka.index] = true }
                    state.kawaOverview[relative].append(tile)
                    // 不推定手切、立直宣言牌或全桌最後一張捨牌。
                    let discard = Sutehai(tile: tile, isDora: state.doraFactor[tile.deaka.index] > 0,
                                          isTedashi: false)
                    state.kawa[relative].append(KawaItem(sutehai: discard))
                }
            }
            refreshRestoredWaits()
            return
        case .tsumo:
            // left_tile_count 已是摸牌後的值。只拆出摸牌，不再消耗牌山。
            let remaining = state.tilesLeft
            _ = state.update(event: event)
            state.tilesLeft = remaining
            state.lastCans = ActionCandidate()
            state.ankanCandidates.removeAll()
            state.kakanCandidates.removeAll()
            return
        case .dora(let dora):
            _ = state.update(event: event)
            witness(dora.doraMarker)
            refreshRestoredWaits()
            return
        case .chi(let e): actor = e.actor; tiles = [e.pai] + e.consumed
        case .pon(let e): actor = e.actor; tiles = [e.pai] + e.consumed
        case .daiminkan(let e): actor = e.actor; tiles = [e.pai] + e.consumed
        case .ankan(let e): actor = e.actor; tiles = e.consumed
        default: throw NativeBotError.invalidEvent
        }
        let relative = state.toRelative(actor)
        guard let base = tiles.map({ $0.deaka.index }).min(),
              state.fuuroOverview[relative].count + state.ankanOverview[relative].count < 4,
              relative != 0 || state.tehaiLenDiv3 > 0 else { throw NativeBotError.invalidEvent }
        state.canWRiichi = false
        if case .ankan = event {
            state.ankanOverview[relative].append(tiles.map { $0.deaka })
        } else {
            state.fuuroOverview[relative].append(tiles)
        }
        for tile in tiles { witness(tile) }
        if relative == 0 {
            state.tehaiLenDiv3 -= 1
            switch event {
            case .chi: state.chis.append(base)
            case .pon: state.pons.append(base)
            case .daiminkan: state.minkans.append(base)
            case .ankan: state.ankans.append(base)
            default: break
            }
            state.isMenzen = state.fuuroOverview[0].isEmpty
            state.updateShanten()
        }
        refreshRestoredWaits()
    }

    private func refreshRestoredWaits() {
        state.updateWaits()
        if state.tehai.reduce(0, +) == 3 * state.tehaiLenDiv3 + 1,
           (0..<34).contains(where: { state.waits[$0] && state.discardedTiles[$0] }) {
            state.atFuriten = true
        }
    }

    private func witness(_ tile: Tile) {
        let index = tile.deaka.index
        if state.tilesSeen.indices.contains(index) {
            state.tilesSeen[index] = min(4, state.tilesSeen[index] + 1)
            if tile != tile.deaka, index < 27 { state.akasSeen[index / 9] = true }
        }
    }

    /// 立直後只能用剛摸到的第四張暗槓，且不可改變聽牌形。
    /// 比較牌形時不扣牌河已見張數，避免被「已摸完」遮掉變化。實際送出仍須符合 oplist。
    private func keepsWaitsAfterAnkan(_ drawn: Int) -> Bool {
        let n = state.tehaiLenDiv3
        guard n > 0, state.tehai[drawn] == 4 else { return false }
        var before = state.tehai
        before[drawn] -= 1
        var after = before
        after[drawn] -= 3
        var tenpai = false
        for tile in 0..<34 where before[tile] < 4 {
            before[tile] += 1
            after[tile] += 1
            let wasWait = ShantenCalculator.calcAll(tehai: before, lenDiv3: n) == -1
            let staysWait = tile != drawn && ShantenCalculator.calcAll(tehai: after, lenDiv3: n - 1) == -1
            guard wasWait == staysWait else { return false }
            tenpai = tenpai || wasWait
            before[tile] -= 1
            after[tile] -= 1
        }
        return tenpai
    }

    private func canApply(_ event: MJAIEvent) -> Bool {
        let seats = 0..<4
        func known(_ tile: Tile) -> Bool { (0..<34).contains(tile.deaka.index) }
        func meld(_ actor: Int, _ target: Int, _ pai: Tile, _ consumed: [Tile], _ count: Int) -> Bool {
            seats.contains(actor) && seats.contains(target) && actor != target
                && known(pai) && consumed.count == count && consumed.allSatisfy(known)
        }
        switch event {
        case .startKyoku(let e):
            return e.scores.count == 4 && e.scores.allSatisfy { Int32(exactly: $0) != nil }
                && e.tehais.count == 4 && e.tehais.allSatisfy { $0.count <= 13 }
                && seats.contains(e.oya) && (1...4).contains(e.kyoku)
                && UInt32(exactly: e.honba) != nil && UInt32(exactly: e.kyotaku) != nil
        case .tsumo(let e): return seats.contains(e.actor) && (e.actor != state.playerId || known(e.pai))
        case .dahai(let e): return seats.contains(e.actor) && known(e.pai)
        case .reach(let e): return seats.contains(e.actor)
        case .reachAccepted(let e): return seats.contains(e.actor)
        case .chi(let e): return meld(e.actor, e.target, e.pai, e.consumed, 2)
        case .pon(let e): return meld(e.actor, e.target, e.pai, e.consumed, 2)
        case .daiminkan(let e): return meld(e.actor, e.target, e.pai, e.consumed, 3)
        case .ankan(let e): return seats.contains(e.actor) && e.consumed.count == 4 && e.consumed.allSatisfy(known)
        case .kakan(let e):
            return seats.contains(e.actor) && known(e.pai) && e.consumed.count == 3 && e.consumed.allSatisfy(known)
        case .dora(let e): return known(e.doraMarker)
        case .nukidora(let e): return seats.contains(e.actor) && known(e.pai)
        case .hora(let e): return seats.contains(e.actor) && seats.contains(e.target)
        case .startGame, .endGame, .endKyoku, .ryukyoku: return true
        @unknown default: return false
        }
    }

    private func applyKakan(_ kan: KakanEvent) -> Bool {
        let relative = state.toRelative(kan.actor)
        let tile = kan.pai.deaka
        // 加槓是把同一副碰補到四張，不能再建一組，也不能把同牌開頭的吃當碰。
        if let index = state.fuuroOverview[relative].firstIndex(where: {
            $0.count == 3 && $0.allSatisfy { $0.deaka == tile }
        }) {
            state.fuuroOverview[relative][index].append(kan.pai)
        }
        return robKan(tile: kan.pai, actor: kan.actor)
    }

    private var kanAllowed: Bool {
        guard state.tilesLeft > 0 else { return false }
        let closed = state.ankanOverview.reduce(0) { $0 + $1.count }
        let open = state.fuuroOverview.reduce(0) { $0 + $1.filter { $0.count == 4 }.count }
        return closed + open < 4
    }

    /// 保留榮和。叫牌除了手上有牌，還要留得下至少一張合法捨牌。
    private func restrictCalls(on tile: Tile) {
        let canCall = state.tilesLeft > 0
        let target = tile.deaka.index
        func canDiscard(after used: [Tile]) -> Bool {
            var remaining = state.tehai
            for tile in used { remaining[tile.deaka.index] -= 1 }
            remaining[target] = 0
            if used.count == 2, abs(used[0].deaka.index - used[1].deaka.index) == 1 {
                let other = target < used[0].deaka.index ? target + 3 : target - 3
                if (0..<27).contains(other), other / 9 == target / 9 { remaining[other] = 0 }
            }
            return remaining.contains { $0 > 0 }
        }
        if !canCall || !state.lastCans.canChi {
            state.chiCandidates.removeAll()
        } else {
            state.chiCandidates.removeAll { !canDiscard(after: $0) }
        }
        let types = state.chiCandidates.map { ChiType.from(consumed: $0, target: tile) }
        state.lastCans.canChiLow = types.contains(.low)
        state.lastCans.canChiMid = types.contains(.mid)
        state.lastCans.canChiHigh = types.contains(.high)
        if !canCall || !state.lastCans.canPon {
            state.ponCandidates.removeAll()
        } else {
            state.ponCandidates.removeAll { !canDiscard(after: $0) }
        }
        state.lastCans.canPon = !state.ponCandidates.isEmpty
        if !kanAllowed { state.lastCans.canDaiminkan = false }
    }

    private func completesOrphans(with tile: Tile) -> Bool {
        let terminals = [0, 8, 9, 17, 18, 26, 27, 28, 29, 30, 31, 32, 33]
        guard state.tehaiLenDiv3 == 4, terminals.contains(tile.index), state.tehai[tile.index] == 0,
              state.tehai.reduce(0, +) == 13, terminals.reduce(0, { $0 + state.tehai[$1] }) == 13 else { return false }
        return terminals.allSatisfy { $0 == tile.index || state.tehai[$0] > 0 }
    }

    private func robKan(tile: Tile, actor: Int) -> Bool {
        let relative = state.toRelative(actor)
        guard relative != 0 else { return false }
        state.lastKawaTile = tile
        let index = tile.deaka.index
        guard !state.atFuriten, state.waits.indices.contains(index), state.waits[index] else { return false }
        state.lastCans.targetActor = relative
        state.lastCans.canRonAgari = true
        state.pendingSameCycleFuriten = true
        return true
    }

    typealias Encoding = (obs: [Float], mask: [UInt8])

    /// 一般 mask 的槓只有一格；多組暗槓／加槓才需要用同一模型的選牌 mask 再選牌種。
    var needsKanSelection: Bool {
        let cans = state.lastCans
        let concealed = cans.canAnkan ? state.ankanCandidates.count : 0
        let added = cans.canKakan ? state.kakanCandidates.count : 0
        return !cans.canDaiminkan && concealed + added > 1
    }

    func decode(index: Int, chooseKan: (Encoding) throws -> Int?) throws -> MJAIAction? {
        guard index == PlayerState.ActionIndex.kan, needsKanSelection else {
            return ActionDecoder.decode(actionIdx: index, state: state)
        }
        let encoding = ObsEncoder.encode(state: state, atKanSelect: true)
        guard let selected = try chooseKan(encoding), encoding.mask.indices.contains(selected),
              encoding.mask[selected] != 0 else { throw NativeBotError.invalidEvent }

        // 0.6.0 的解碼器取候選首項。限定為選中的一組，讓套件負責還原紅五與原碰。
        let concealed = state.ankanCandidates
        let added = state.kakanCandidates
        defer {
            state.ankanCandidates = concealed
            state.kakanCandidates = added
        }
        state.ankanCandidates = concealed.filter { $0.deaka.index == selected }
        state.kakanCandidates = added.filter { $0.deaka.index == selected }
        return ActionDecoder.decode(actionIdx: index, state: state)
    }

    /// 只取立直後的張量，沒有合成事件、版本推進或暫停點。模型即使失敗也已還原。
    func declarationEncoding() -> Encoding {
        let declared = state.riichiDeclared[0]
        let actions = state.lastCans
        defer {
            state.riichiDeclared[0] = declared
            state.lastCans = actions
        }
        state.riichiDeclared[0] = true
        state.lastCans = ActionCandidate()
        state.lastCans.canDiscard = true
        return ObsEncoder.encode(state: state)
    }
}

/// 同一 actor 依序完成更新、編碼和推論。外部只拿到值型別的決策結果。
actor YonmaInference {
    nonisolated struct Choice: Sendable {
        let index: Int
        let probability: Double
    }

    nonisolated struct Result: Sendable {
        let action: MJAIAction?
        let choices: [Choice]
        let declaration: [Choice]?
        let forced: Bool
    }

    private let model: MLModel
    private let position: YonmaPosition
    private var generation: UInt64 = 0

    init(playerId: UInt8) throws {
        guard playerId < 4 else { throw NativeBotError.invalidEvent }
        guard let url = MortalBot.bundledModelURL else { throw NativeBotError.bundledModelMissing }
        let config = MLModelConfiguration()
        config.computeUnits = .all
        model = try MLModel(contentsOf: url, configuration: config)
        position = YonmaPosition(playerId: Int(playerId))
    }

    nonisolated struct Input: Sendable {
        let event: MJAIEvent
        let restoring: Bool
        let snapshot: RoundSnapshot?
    }

    func react(events: [Input], generation: UInt64) throws -> Result? {
        guard !Task.isCancelled, let last = events.last else { return nil }
        if self.generation != generation {
            position.state.reset()
            self.generation = generation
        }
        for input in events.dropLast() { _ = try position.apply(input.event, restoring: input.restoring, snapshot: input.snapshot) }
        guard let decision = try position.apply(last.event, restoring: last.restoring, snapshot: last.snapshot) else { return nil }
        let choices = try predict(ObsEncoder.encode(state: position.state))
        guard let top = choices.first else { return nil }
        let multipleKans = top.index == PlayerState.ActionIndex.kan && position.needsKanSelection
        let action = decision == .afterCall ? nil : try position.decode(index: top.index) { selection in
            try predict(selection).first?.index
        }
        let declaration: [Choice]?
        if case .reach = action {
            // 單獨試算失敗時仍保留原始推薦，交給送出層比對伺服器允許的宣言牌。
            declaration = try? predict(position.declarationEncoding())
        } else {
            declaration = nil
        }
        return Result(action: action, choices: choices, declaration: declaration,
                      forced: choices.count == 1 && !multipleKans)
    }

    private func predict(_ encoding: YonmaPosition.Encoding) throws -> [Choice] {
        let legal = encoding.mask.indices.filter { encoding.mask[$0] != 0 }
        guard !legal.isEmpty else { return [] }
        let width = PlayerState.obsWidth
        let channels = PlayerState.obsChannels
        let count = PlayerState.actionSpace
        guard encoding.obs.count == channels * width, encoding.mask.count == count else {
            throw NativeBotError.invalidEvent
        }
        if legal.count == 1 { return [Choice(index: legal[0], probability: 1)] }
        let obs = MLShapedArray<Float>(scalars: encoding.obs, shape: [1, channels, width])
        let mask = MLShapedArray<Float>(scalars: encoding.mask.map(Float.init), shape: [1, count])
        let input = try MLDictionaryFeatureProvider(dictionary: ["obs": MLMultiArray(obs), "mask": MLMultiArray(mask)])
        let result = try model.prediction(from: input)
        guard let values = result.featureValue(for: "q_values")?.multiArrayValue,
              values.count == count else { throw MortalError.inferenceOutputMissing }
        let scores = legal.map { values[$0].floatValue }
        guard let best = scores.max(), scores.allSatisfy(\.isFinite) else { throw MortalError.inferenceOutputMissing }
        let weights = scores.map { exp($0 - best) }
        let sum = weights.reduce(0, +)
        return zip(legal, weights).map { Choice(index: $0, probability: Double($1 / sum)) }
            .sorted { $0.probability > $1.probability }
    }
}
