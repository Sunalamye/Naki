import Foundation
import MiaiCoreML
import MiaiReplay

/// 每個完整局首建立一個實例。投影、模型載入和 KV 都留在同一個 actor。
private actor MiaiRound {
    private let store: MiaiModelStore
    private let modelID: String
    private let players: Int
    private let seat: Int
    private let eastOnly: Bool
    private var model: MiaiModel?
    private var stream: MiaiAnalyzer?

    init(store: MiaiModelStore, modelID: String, players: Int, seat: Int, eastOnly: Bool) {
        self.store = store
        self.modelID = modelID
        self.players = players
        self.seat = seat
        self.eastOnly = eastOnly
    }

    func consume(_ event: Data) throws -> (MiaiDecision?, LoadedModel) {
        try Task.checkCancellation()
        if stream == nil {
            let loaded = try store.open(modelID: modelID)
            guard loaded.variant.players == players else { throw MiaiError.wrongModel }
            let analysis = try MiaiAnalyzer(model: loaded, seat: seat, eastOnly: eastOnly, topK: 8)
            let opening: [String: Any] = ["type": "start_game", "id": seat, "is3P": players == 3,
                                         "names": Array(repeating: "", count: players)]
            _ = try analysis.consume(JSONSerialization.data(withJSONObject: opening))
            model = loaded
            stream = analysis
        }
        guard let stream, let model else { throw ReplayError.invalidSession }
        let frame = try stream.consume(event)
        return (frame?.decision, LoadedModel(model))
    }
}

/// 共用本機引擎。內建引擎持續接收事件，快照或失敗時能立即接手。
/// 這一層不讀取或授予伺服器操作權限。所有結果仍由 NativeBotController 核對。
@MainActor
final class MiaiBot: MahjongBot {
    private let bundled: (any MahjongBot)?
    private let config: LocalModelConfiguration
    private let seat: Int
    private let is3P: Bool
    private var round: MiaiRound?
    private var revision: UInt64 = 0
    private var requested: String?
    private(set) var length: MatchLength?
    private var healthy = true
    private typealias Output = (MiaiDecision?, LoadedModel)
    private var pending: Task<Output, Error>?
    private(set) var state = LocalAnalysisState.waitingForRound

    init(bundled: (any MahjongBot)?, config: LocalModelConfiguration, seat: Int, is3P: Bool) {
        self.bundled = bundled
        self.config = config
        self.seat = seat
        self.is3P = is3P
    }

    var hasLocalEngine: Bool {
        if case .active = state { return true }
        return bundled != nil && healthy
    }

    var identity: BotIdentity {
        guard case .active(let loaded) = state else {
            return bundled?.identity ?? BotIdentity(name: BotStatus.cloudOnlyModelName,
                displayName: "本機引擎無法使用", supports3P: false, isLocal: true)
        }
        return BotIdentity(name: "miai-" + loaded.info.modelID, displayName: loaded.info.displayName,
                           supports3P: is3P, isLocal: true)
    }

    private func close() {
        revision &+= 1
        pending?.cancel()
        pending = nil
        round = nil
    }

    func invalidateRound() {
        close()
        if let requested { state = .unavailable(requested) }
    }

    func reset() {
        close()
        requested = nil
        length = nil
        state = .waitingForRound
        healthy = true
        bundled?.reset()
    }

    private func enqueue(_ event: [String: Any]) -> Task<Output, Error>? {
        let kind = event["type"] as? String
        if kind == "start_game" || kind == "end_game" || kind == "end_kyoku" {
            close()
            requested = nil
            if kind == "start_game" { length = MatchLength.read(event) }
            if kind == "end_game" { length = nil }
            state = .waitingForRound
            return nil
        }
        if kind == "start_kyoku" {
            close()
            healthy = true
            state = .waitingForRound
            let choice = config.current()
            requested = choice.modelID(is3P: is3P)
            guard let requested else { state = .bundled; return nil }
            guard let length else {
                state = .needsLength(requested)
                return nil
            }
            round = MiaiRound(store: config.store, modelID: requested, players: is3P ? 3 : 4,
                              seat: seat, eastOnly: length == .east)
        }
        guard let round, let requested else { return nil }
        if event[MJAIEventKey.fromSnapshot] as? Bool == true || event[MJAIEventKey.snapshotState] != nil ||
           event[MJAIEventKey.snapshotConsumed] != nil {
            close()
            state = .snapshot(requested)
            return nil
        }
        guard JSONSerialization.isValidJSONObject(event),
              let data = try? JSONSerialization.data(withJSONObject: event) else {
            invalidateRound()
            return nil
        }
        // Reentrant calls may overlap while Core ML is loading. Always consume
        // chronologically, and propagate a failed predecessor to its successors.
        let job = Task { [previous = pending] in
            try await withTaskCancellationHandler {
                _ = try await previous?.value
            } onCancel: { previous?.cancel() }
            try Task.checkCancellation()
            return try await round.consume(data)
        }
        pending = job
        return job
    }

    func react(events: [[String: Any]]) async throws -> BotReaction? {
        guard let last = events.last else { return nil }
        var job: Task<Output, Error>?
        for event in events { job = enqueue(event) }
        revision &+= 1
        let token = revision
        let local: Result<BotReaction?, Error>
        do { local = .success(try await bundled?.react(events: events)) }
        catch { local = .failure(error) }
        guard revision == token else { return nil }
        if case .failure = local { healthy = false }
        if Task.isCancelled {
            invalidateRound()
            throw CancellationError()
        }
        if let job {
            do {
                let (decision, loaded) = try await withTaskCancellationHandler {
                    try await job.value
                } onCancel: { job.cancel() }
                guard revision == token else { return nil }
                try Task.checkCancellation()
                pending = nil
                state = .active(loaded)
                guard let decision, MahjongDecisionPoint.isDecision(last, seat: seat) else { return nil }
                return try Self.reaction(decision, last: last, seat: seat, is3P: is3P)
            } catch {
                guard revision == token else { return nil }
                invalidateRound()
                try Task.checkCancellation()
            }
        }
        let result = try local.get()
        return healthy ? result : nil
    }

    static func reaction(_ decision: MiaiDecision, last: [String: Any], seat: Int,
                         is3P: Bool) throws -> BotReaction {
        var rows = [Recommendation]()
        var seen = Set<String>()
        var response: [String: Any]?
        for option in decision.options {
            guard var action = try JSONSerialization.jsonObject(with: Data(option.actionJSON.utf8)) as? [String: Any],
                  let kind = action["type"] as? String,
                  kind == "none" || action["actor"] as? Int == seat,
                  kind != "kita" || is3P, kind != "chi" || !is3P,
                  (0...1).contains(option.probability) else { throw MiaiError.invalidOutput }
            var discard: String?
            if kind == "reach_dahai" {
                discard = action["pai"] as? String
                action = ["type": "reach", "actor": seat]
            }
            guard let mapped = CloudDecisionMapper.reactionRows(action, prob: Double(option.probability),
                                                                reachDiscard: discard) else {
                throw MiaiError.invalidOutput
            }
            if response == nil {
                if kind == "kita" { action["type"] = "nukidora" }
                response = action
            }
            for row in mapped where seen.insert(row.id).inserted { rows.append(row) }
        }
        guard !rows.isEmpty else { throw MiaiError.invalidOutput }
        let afterCall = ["pon", "chi"].contains(last["type"] as? String ?? "") && last["actor"] as? Int == seat
        return BotReaction(action: afterCall ? nil : response, recommendations: rows,
                           source: is3P ? DecisionSource.miaiSanma : DecisionSource.miaiYonma,
                           forced: decision.legalCount == 1)
    }
}
