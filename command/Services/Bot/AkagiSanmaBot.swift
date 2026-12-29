//
//  AkagiSanmaBot.swift
//  Naki
//
//  三麻本地引擎：MortalSwift 的 `AkagiSanma`（Akagi v3 三麻 BC 權重，純 Swift）。
//  模仿天鳳人類，強度不是 Mortal 等級；用途是雲端不可用時三麻仍有推薦與自動送出。
//
//  和牌只看形狀、不判役，動作類別由伺服器 oplist 授權（`authorizedKinds`）。
//  pending 不存在或不是本家時授權為空，只剩捨牌與 pass（fail-closed）。
//

import Foundation
import AkagiSanma

@MainActor
final class AkagiSanmaBot: MahjongBot {

    /// `BotReaction.source`；`BotStatus.isSanmaCapableDecision` 以它放行三麻自動打牌
    nonisolated static let source = DecisionSource.akagiSanma

    /// 模型隨 app 打包，本地三麻引擎永遠可建（建構失敗另有退路，見 `NativeBotController.createBot`）
    nonisolated static let isBundled = true

    private let engine: SanmaEngine
    private let seat: Int
    private var acceptedRiichi = Set<Int>()
    private let snapshot: () -> LiqiOperationSnapshot?

    // 套件 0.6.0 的 drawable/currentPlayer 只能由逐筆 feed 改變。快照沒有過去的
    // 摸牌序，不能為了改計數捏造一串摸牌。用伺服器值約束下一次決策。
    private var restoredWall: Int?
    private var restoredTurn: Int?
    private(set) var restoredFuriten = false
    var tilesLeft: Int { restoredWall ?? engine.state.drawable }
    var currentPlayer: Int? { restoredTurn ?? engine.state.currentPlayer }

    /// 按座位補牌河不能推斷全桌最後捨牌。到第一張真實捨牌前隱去模型的這一格。
    private final class History {
        var unknownLastDiscard = false
        func observation(_ input: [Float]) -> [Float] {
            guard unknownLastDiscard else { return input }
            var result = input
            let start = SanmaEncInput.lastDiscardChannel * SanmaTiles.count
            for index in start..<(start + SanmaTiles.count) { result[index] = 0 }
            return result
        }
    }
    private let history = History()

    init(playerId: UInt8, snapshot: @escaping () -> LiqiOperationSnapshot?,
         engine: SanmaEngine? = nil, forward: (([Float]) -> [Float])? = nil) throws {
        guard playerId < 3 else { throw NativeBotError.invalidEvent }
        seat = Int(playerId)
        self.snapshot = snapshot
        if let engine {
            self.engine = engine
        } else {
            let predict = try forward ?? SanmaModel.bundled().forward
            self.engine = SanmaEngine(seat: Int(playerId)) { [history] input in
                predict(history.observation(input))
            }
        }
    }

    /// `@MainActor` class 在 NakiTests host 釋放會 SIGABRT（見 CLAUDE.md「專案結構的坑」）
    nonisolated deinit {}

    var identity: BotIdentity {
        BotIdentity(name: "akagi-sanma-bc",
                    displayName: "Akagi 三麻（default strength：模仿天鳳人類，非 Mortal 等級）",
                    supports3P: true,
                    isLocal: true)
    }

    func reset() {
        engine.reset()
        clearRound()
    }

    private func clearRound() {
        acceptedRiichi.removeAll()
        restoredWall = nil
        restoredTurn = nil
        restoredFuriten = false
        history.unknownLastDiscard = false
    }

    /// oplist 型別 → 引擎動作類別。chi（三麻沒有）與 none 不授權任何類別。
    nonisolated static func authorizedKinds(_ snapshot: LiqiOperationSnapshot?,
                                            seat: Int) -> Set<SanmaAction.Kind> {
        guard let snapshot, snapshot.seat == seat else { return [] }
        return Set(snapshot.operations.compactMap { op -> SanmaAction.Kind? in
            guard let type = op.type else { return nil }
            return switch type {
            case .discard: .discard
            case .riichi: .riichi
            case .pon: .pon
            case .ankan: .ankan
            case .minkan: .daiminkan
            case .kakan: .kakan
            case .tsumo: .tsumo
            case .ron: .ron
            case .kyushu: .kyushu
            case .babei: .kita
            case .chi, .none: nil
            }
        })
    }

    /// 復原已知的牌河和立直。只在引擎副本還回它稍後會扣的牌。
    /// 用 reach + 既有捨牌設宣言旗標，不能再用 reach_accepted 扣一次點數。
    private func restoreOpening(_ event: [String: Any]) throws {
        let info = try RoundSnapshot.read(event, players: 3)
        let consumed = event[MJAIEventKey.snapshotConsumed] as? [String] ?? []
        guard var hands = event["tehais"] as? [[String]], hands.indices.contains(seat),
              consumed.count <= 16, consumed.allSatisfy({ SanmaTiles.tid(mjai: $0) != nil })
        else { throw NativeBotError.invalidEvent }
        var input = event
        hands[seat] += consumed + (info?.rivers[seat] ?? [])
        input["tehais"] = hands
        guard engine.feed(input) else { throw NativeBotError.invalidEvent }
        guard let info else { return }
        restoredWall = info.tilesLeft
        restoredTurn = info.turn
        restoredFuriten = info.furiten
        acceptedRiichi = Set(info.riichi)
        // 先移除自家暫放的棄牌，再處理他家的牌河，避免用過大的手牌計算吃碰。
        for index in 0..<3 {
            let actor = (seat + index) % 3
            let river = info.rivers[actor]
            for (i, tile) in river.enumerated() {
                if i == river.count - 1, acceptedRiichi.contains(actor) {
                    guard engine.feed(["type": "reach", "actor": actor]) else { throw NativeBotError.invalidEvent }
                }
                guard engine.feed(["type": "dahai", "actor": actor, "pai": tile])
                else { throw NativeBotError.invalidEvent }
                history.unknownLastDiscard = true
            }
        }
    }

    private func observeLive(_ event: [String: Any]) {
        switch event["type"] as? String {
        case "tsumo":
            if let left = restoredWall { restoredWall = max(0, left - 1) }
            if event["actor"] as? Int == seat, !acceptedRiichi.contains(seat) { restoredFuriten = false }
            restoredTurn = nil
        case "dahai":
            history.unknownLastDiscard = false
            restoredTurn = nil
        case "pon", "ankan", "kakan", "daiminkan", "kita", "nukidora":
            restoredTurn = nil
        default: break
        }
    }

    func react(events: [[String: Any]]) async throws -> BotReaction? {
        for event in events {
            let restoring = event[MJAIEventKey.fromSnapshot] as? Bool == true
            switch event["type"] as? String {
            case "start_game", "end_game": reset()
            case "start_kyoku":
                clearRound()
                if restoring { try restoreOpening(event); continue }
            case "reach_accepted":
                if let actor = event["actor"] as? Int, !acceptedRiichi.insert(actor).inserted { continue }
            default: break
            }
            guard engine.feed(event) else { throw NativeBotError.invalidEvent }
            if !restoring { observeLive(event) }
        }
        guard let last = events.last, last[MJAIEventKey.fromSnapshot] as? Bool != true,
              MahjongDecisionPoint.isDecision(last, seat: seat) else { return nil }
        let pending = snapshot()
        if let sequence = last[MJAIEventKey.oplistSequence] as? UInt64, sequence != pending?.sequence {
            // 事件仍要進規則引擎重建手牌，不可套用下一筆授權。
            return nil
        }
        if let pending, pending.seat != seat { return nil }
        var allowed = Self.authorizedKinds(pending, seat: seat)
        if restoredFuriten { allowed.remove(.ron) }
        if tilesLeft == 0 { allowed.subtract([.pon, .daiminkan, .riichi, .ankan, .kakan, .kita]) }
        guard let decision = engine.decide(authorized: allowed) else { return nil }

        // 自家碰完 mjai 不再送事件，但需要新的捨牌建議（同 BundledCoreMLBot）
        let isMyPon = last["type"] as? String == "pon"
        return BotReaction(action: isMyPon ? nil : mjai(decision.action, actor: last["actor"] as? Int),
                           recommendations: recommendations(decision),
                           source: Self.source,
                           forced: decision.forced)
    }

    // MARK: - 轉換

    nonisolated static func mjai(tile tid: UInt8) -> String {
        switch tid {
        case 16: return "5mr"
        case 52: return "5pr"
        case 88: return "5sr"
        default:
            let t = Int(tid / 4)
            if t >= 27 { return LiqiTile.honors[t - 27] }
            return "\(t % 9 + 1)\(["m", "p", "s"][t / 9])"
        }
    }

    private func mjai(_ a: SanmaAction, actor: Int?) -> [String: Any] {
        var e: [String: Any] = ["actor": seat]
        if let t = a.tile { e["pai"] = Self.mjai(tile: t) }
        if !a.consumed.isEmpty { e["consumed"] = a.consumed.map(Self.mjai(tile:)) }
        let lastDiscarder = engine.state.lastDiscard?.seat
        switch a.kind {
        case .discard:
            e["type"] = "dahai"
            e["tsumogiri"] = a.tile == engine.state.drawnTile
        case .riichi: e["type"] = "reach"
        case .pon, .daiminkan:
            e["type"] = a.kind == .pon ? "pon" : "daiminkan"
            e["target"] = lastDiscarder
        case .ankan: e["type"] = "ankan"
        case .kakan: e["type"] = "kakan"
        case .ron:
            e["type"] = "hora"
            // 榮和也可能來自拔北或加槓，上一張捨牌者不一定是放銃者。
            e["target"] = actor
        case .tsumo:
            e["type"] = "hora"
            e["target"] = seat
        case .kyushu: e["type"] = "ryukyoku"
        case .kita:
            e["type"] = "nukidora"
            e["pai"] = "N"
        case .pass, .chi: e["type"] = "none"
        }
        return e
    }

    private func recommendations(_ decision: SanmaDecision) -> [Recommendation] {
        var rows: [Recommendation] = []
        var seen = Set<String>()
        func add(_ row: Recommendation) { if seen.insert(row.id).inserted { rows.append(row) } }

        for (index, (action, prob)) in decision.candidates.enumerated() {
            let p = Double(prob)
            let consumed = action.consumed.isEmpty ? nil : action.consumed.map(Self.mjai(tile:))
            let detail = consumed?.joined(separator: "·")
            let meldTile = action.tile.map(Self.mjai(tile:))
            switch action.kind {
            case .discard:
                action.tile.map { add(Recommendation(tile: Self.mjai(tile: $0), probability: p, actionType: .discard)) }
            case .riichi:
                add(Recommendation(tile: "reach", probability: p, actionType: .riichi))
                // 立直宣言牌：executor 取清單順序第一個 discard 列（同 CloudDecisionMapper）
                if index == 0, let t = action.tile {
                    add(Recommendation(tile: Self.mjai(tile: t), probability: p, actionType: .discard))
                }
            case .pon:
                add(Recommendation(tile: "pon", probability: p, actionType: .pon, detail: detail,
                                   consumed: consumed, meldTile: meldTile))
            case .daiminkan, .ankan, .kakan:
                let kind: LiqiOperationType = switch action.kind {
                case .ankan: .ankan
                case .kakan: .kakan
                default: .minkan
                }
                add(Recommendation(tile: "kan", probability: p, actionType: .kan, detail: detail, kanKind: kind,
                                   consumed: consumed, meldTile: meldTile))
            case .ron, .tsumo: add(Recommendation(tile: "hora", probability: p, actionType: .hora))
            case .kyushu: add(Recommendation(tile: "ryukyoku", probability: p, actionType: .ryukyoku))
            case .kita: add(Recommendation(tile: "kita", probability: p, actionType: .kita))
            case .pass: add(Recommendation(tile: "none", probability: p, actionType: .none))
            case .chi: break
            }
        }
        return rows
    }
}
