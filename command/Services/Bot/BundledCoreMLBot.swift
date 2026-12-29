//
//  BundledCoreMLBot.swift
//  Naki
//

import Foundation
import MortalSwift

/// 四麻模型介面。局面與推論在 YonmaInference 內，這裡只轉換 MJAI 和 Naki 的推薦。
@MainActor
final class BundledCoreMLBot: MahjongBot {
    private let inference: YonmaInference
    private let mapper: MortalActionMapper
    private var generation: UInt64 = 0

    init(playerId: UInt8,
         hand: @escaping () -> (tehai: [Tile], tsumo: Tile?)) throws {
        inference = try YonmaInference(playerId: playerId)
        mapper = MortalActionMapper(hand: hand)
    }

    nonisolated deinit {}

    let identity = BotIdentity(name: "mortal-bundled", displayName: "Mortal (4P)",
                               supports3P: false, isLocal: true)

    func reset() {
        generation &+= 1
    }

    func react(events: [[String: Any]]) async throws -> BotReaction? {
        let epoch = generation
        let decoded = try events.map { event in
            let data = try JSONSerialization.data(withJSONObject: event)
            return try YonmaInference.Input(event: JSONDecoder().decode(MJAIEvent.self, from: data),
                                            restoring: event[MJAIEventKey.fromSnapshot] as? Bool == true,
                                            snapshot: RoundSnapshot.read(event, players: 4))
        }
        guard let result = try await inference.react(events: decoded, generation: epoch),
              epoch == generation, !Task.isCancelled else { return nil }
        let action = try result.action.map { action in
            let data = try JSONEncoder().encode(action)
            guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw NativeBotError.invalidEvent
            }
            return value
        }
        var recommendations = map(result.choices)
        // mask 只有粗動作，ActionDecoder 才知道實際使用哪幾張牌。
        if let action, let first = recommendations.first,
           let consumed = action["consumed"] as? [String] {
            let kanKind: LiqiOperationType? = switch action["type"] as? String {
            case "daiminkan": .minkan
            case "kakan": .kakan
            case "ankan": .ankan
            default: nil
            }
            recommendations[0] = Recommendation(tile: first.label, probability: first.probability,
                                                 actionType: first.actionType, detail: consumed.joined(separator: "·"),
                                                 kanKind: kanKind, chiVariant: first.chiVariant,
                                                 consumed: consumed, meldTile: action["pai"] as? String)
        }
        if case .reach = result.action {
            let declaration = map(result.declaration ?? [])
            if declaration.isEmpty { eventLog("[Bot] 立直試算無可用宣言牌，保留原推薦") }
            recommendations = Self.mergingDeclaration(declaration, into: recommendations)
        }
        return BotReaction(action: action, recommendations: recommendations,
                           source: DecisionSource.local, forced: result.forced)
    }

    private func map(_ choices: [YonmaInference.Choice]) -> [Recommendation] {
        choices.compactMap { mapper.actionIndexToRecommendation($0.index, probability: $0.probability) }
    }

    nonisolated static func mergingDeclaration(_ declaration: [Recommendation],
                                   into base: [Recommendation]) -> [Recommendation] {
        guard !declaration.isEmpty else { return base }
        return base.filter { $0.actionType == .riichi } + declaration
    }
}
