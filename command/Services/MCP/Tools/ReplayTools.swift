//
//  ReplayTools.swift
//  Naki
//
//  對局錄影的列出與離線 replay。
//

import Foundation
import MiaiCoreML
import MiaiReplay
import MCPKit

// MARK: - 列出錄影

/// 列出已錄下的對局
struct ListRecordingsTool: MCPTool {
    static let name = "replay_list"
    static let description = """
        列出已錄下的對局（每局一個 .mjai.jsonl）。錄影存在當次 session 的 log 目錄下 \
        games/，只有產生 end_game 的完整對局才會落盤——中途斷線的半截緩衝直接丟棄。
        """
    static let inputSchema = MCPInputSchema(
        properties: ["session": .string("要看哪一次執行的錄影目錄（預設當次）")],
        required: []
    )

    private let context: MCPContext
    init(context: MCPContext) { self.context = context }

    func execute(arguments: [String: Any]) async throws -> Any {
        let dir = try ReplaySupport.gamesDirectory(session: arguments["session"] as? String)
        let games: [[String: Any]] = GameRecorder.recordedGames(in: dir).map { name in
            let url = dir.appendingPathComponent(name)
            let count = (try? GameRecorder.load(url).count) ?? -1
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int ?? 0
            return ["file": name, "events": count, "bytes": size, "path": url.path]
        }

        return [
            "directory": dir.path,
            "count": games.count,
            "games": games,
            "note": games.isEmpty
                ? "還沒有完整對局。錄影在收到 end_game 時才寫檔。"
                : "用 replay_game 把某一局餵回 Bot 重跑決策"
        ]
    }
}

// MARK: - Replay

/// 把錄下的一局重新餵給 Bot，輸出每一步的決策
///
/// 用途是**離線重現**：不必真的打一局就能驗證 encoder／resolver 的改動。
/// 2026-08-01 那輪查「莊家第一打不會自動」時，正是因為沒有這個能力，
/// 只能加診斷等 bug 下次自己發生。
struct ReplayGameTool: MCPTool {
    static let name = "replay_game"
    static let description = """
        把錄下的一局重新餵給 Bot，回傳每一步的決策。不會送出任何 Liqi 請求，\
        純離線重跑。⚠️ 會建立一個獨立的 replay Bot，不影響正在進行的對局。
        """
    static let inputSchema = MCPInputSchema(
        properties: [
            "file": .string("錄影檔名或完整路徑（用 replay_list 取得）"),
            "session": .string("錄影所在的 session 目錄（預設當次）"),
            "length": .string("牌譜缺少賽制或只記錄了臨時選擇時，可指定 east 或 south"),
            "viewer": .integer("舊牌譜缺少 id 時指定觀看座位，從 0 起算"),
            "limit": .integer("最多回傳幾步決策（預設 40）")
        ],
        required: ["file"]
    )

    private let context: MCPContext
    init(context: MCPContext) { self.context = context }

    func execute(arguments: [String: Any]) async throws -> Any {
        guard let file = arguments["file"] as? String, !file.isEmpty else {
            throw MCPToolError.missingParameter("file")
        }
        let limit = arguments["limit"] as? Int ?? 40
        let viewer = try ReplaySupport.seat(arguments["viewer"])
        let length = try ReplaySupport.rule(arguments["length"])

        let url: URL
        if file.hasPrefix("/") {
            url = URL(fileURLWithPath: file)
        } else {
            let dir = try ReplaySupport.gamesDirectory(session: arguments["session"] as? String)
            url = dir.appendingPathComponent(file)
        }
        guard ReplaySupport.isInsideLogsRoot(url) else {
            throw MCPToolError.invalidParameter("file", expected: "~/Library/Logs/Naki/ 底下的錄影檔")
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw MCPToolError.invalidParameter("file", expected: "存在的錄影檔；用 replay_list 確認")
        }

        let events = try GameRecorder.load(url)
        guard !events.isEmpty else {
            throw MCPToolError.invalidParameter("file", expected: "非空的錄影")
        }

        return try await ReplaySupport.run(events: events, limit: limit, source: url.lastPathComponent,
            models: .replay(LocalModelChoice.load(from: SettingsStore.standard)), viewer: viewer, length: length)
    }
}

// MARK: - 共用

enum ReplaySupport {

    /// 錄影目錄。`session` 給 nil 代表當次執行。
    @MainActor
    static func gamesDirectory(session: String?) throws -> URL {
        let current = LogManager.shared.logDirectory
        guard let session, !session.isEmpty else {
            return current.appendingPathComponent("games", isDirectory: true)
        }
        // session 是同一層的兄弟目錄；不接受路徑分隔與 `..` 避免跳出去
        guard !session.contains("/"), session != "..", session != "." else {
            throw MCPToolError.invalidParameter("session", expected: "目錄名稱，不含 / 或 ..")
        }
        return current.deletingLastPathComponent()
            .appendingPathComponent(session, isDirectory: true)
            .appendingPathComponent("games", isDirectory: true)
    }

    /// 錄影只能從 log 根目錄讀：`file` 收絕對路徑、相對名稱可含 `..`，
    /// 不擋的話 `replay_game` 能拿去解析任意檔案。解析 symlink 與 `..` 之後再比前綴。
    nonisolated static func isInsideLogsRoot(_ url: URL, root: URL = LogManager.logsRoot) -> Bool {
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path
        return resolved.hasPrefix(root.resolvingSymlinksInPath().standardizedFileURL.path + "/")
    }

    /// 用一個獨立的 Bot 重跑事件流
    ///
    /// **不重用正在對局的 controller**：replay 會把狀態機從頭走一遍，
    /// 混進 live 對局會直接毀掉當前那局。
    nonisolated static func seat(_ value: Any?, fromRecording: Bool = false) throws -> Int? {
        guard let value else { return nil }
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let id = value as? Int, fromRecording || (0...3).contains(id) else {
            throw MCPToolError.invalidParameter("viewer", expected: "從 0 起算的有效座位")
        }
        return id
    }

    // 舊錄影會漏掉觀看座位，只在局首補上。錄影的操作序號無法對應即時操作表。
    static func offlineEvent(_ event: [String: Any], playerId: Int) -> [String: Any] {
        var offline = event
        if event["type"] as? String == "start_game" { offline["id"] = playerId }
        offline.removeValue(forKey: MJAIEventKey.oplistSequence)
        return offline
    }

    static func rule(_ value: Any?) throws -> MatchLength? {
        guard let value else { return nil }
        guard let name = value as? String, let length = MatchLength(rawValue: name) else {
            throw MCPToolError.invalidParameter("length", expected: "east 或 south")
        }
        return length
    }

    /// A provisional answer only applied to the original live game. Validate
    /// its shape before discarding it, including in the MCP path.
    static func recordedRule(in events: [[String: Any]]) throws -> MatchLength? {
        let key = MJAIEventKey.temporaryLength
        guard let start = events.first, !events.dropFirst().contains(where: {
            $0[key] != nil || $0[MJAIEventKey.matchLength] != nil
        }) else {
            throw MCPToolError.invalidParameter("file", expected: "賽制只能寫在 start_game")
        }
        let length = try rule(start[MJAIEventKey.matchLength])
        guard let flag = start[key] else { return length }
        guard length != nil, let number = flag as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
            throw MCPToolError.invalidParameter("file", expected: "臨時賽制須有賽制和布林標記")
        }
        return number.boolValue ? nil : length
    }

    @MainActor
    static func run(events: [[String: Any]], limit: Int, source: String,
                    models: LocalModelConfiguration? = nil, viewer: Int? = nil, length: MatchLength? = nil,
                    observe: ((Int, BotStatus, [Recommendation]) -> Void)? = nil) async throws -> Any {
        // 舊牌譜允許明確指定缺少的座位，不能覆寫已有的座位。
        guard let startGame = events.first, startGame["type"] as? String == "start_game",
              !events.dropFirst().contains(where: { $0["type"] as? String == "start_game" }),
              let playerId = try seat(startGame["id"], fromRecording: true) ?? viewer,
              viewer == nil || viewer == playerId else {
            throw MCPToolError.invalidParameter("file", expected: "start_game 的 id 或一致的觀看座位")
        }
        if let raw = startGame["is3P"] {
            guard let flag = raw as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else {
                throw MCPToolError.invalidParameter("file", expected: "is3P 布林值")
            }
        }
        let is3P = (startGame["is3P"] as? Bool) ?? ((startGame["names"] as? [String])?.count == 3)

        try ReplaySnapshot.validate(events, players: is3P ? 3 : 4, seat: playerId)
        let recorded = try recordedRule(in: events)
        guard recorded == nil || length == nil || length == recorded else {
            throw MCPToolError.invalidParameter("length", expected: "不可覆寫牌譜已知的賽制")
        }
        let resolved = recorded ?? length
        if resolved == nil, models?.current().modelID(is3P: is3P) != nil {
            throw MCPToolError.invalidParameter("length", expected: "牌譜未確認賽制，請指定 east 或 south")
        }

        // 錄影沒有 oplist：全新空 store，不讀 live 牌局的授權
        let controller = NativeBotController(operations: LiqiOperationStore())
        controller.localModels = models
        guard let seat = UInt8(exactly: playerId) else {
            throw MCPToolError.invalidParameter("file", expected: "start_game.id 在 0–255 的錄影")
        }
        guard seat < (is3P ? 3 : 4) else {
            throw MCPToolError.invalidParameter("file", expected: "start_game.id 在該局座位範圍內的錄影")
        }
        try controller.createBot(playerId: seat, is3P: is3P)
        defer { controller.deleteBot() }

        var decisions: [[String: Any]] = []
        var totalDecisions = 0
        var errors: [[String: Any]] = []

        for (index, event) in events.enumerated() {
            try Task.checkCancellation()
            do {
                var offline = offlineEvent(event, playerId: playerId)
                if index == 0 {
                    offline[MJAIEventKey.temporaryLength] = nil
                    offline[MJAIEventKey.matchLength] = resolved?.rawValue
                }
                let response = try await controller.react(event: offline)
                try Task.checkCancellation()
                if MahjongDecisionPoint.isDecision(offline, seat: playerId), !controller.lastRecommendations.isEmpty {
                    observe?(index, controller.botState, controller.lastRecommendations)
                }
                guard let response else { continue }
                totalDecisions += 1
                if decisions.count < limit {
                    let status = controller.botState
                    var step: [String: Any] = [
                        "index": index, "event": event["type"] as? String ?? "?",
                        "engine": status.inference?.name ?? status.modelName, "action": response
                    ]
                    if case .local(let result) = status.inference {
                        step["modelID"] = result.info.modelID
                        step["version"] = result.info.version
                        step["source"] = result.info.source.name
                        step["requestedHardware"] = result.requested.rawValue
                        step["configuredHardware"] = result.configured.rawValue
                    }
                    decisions.append(step)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                errors.append([
                    "index": index,
                    "event": event["type"] as? String ?? "?",
                    "error": "\(error)"
                ])
            }
        }

        var result: [String: Any] = [
            "source": source,
            "events": events.count,
            "playerId": playerId,
            "is3P": is3P,
            "decisions": decisions,
            "decisionCount": decisions.count,
            "truncated": totalDecisions > decisions.count,
            "errors": errors,
            "note": "純離線重跑，沒有送出任何 Liqi 請求。"
                + "決策是模型對錄影中該局面的回應，可與當時的實際送出比對。"
        ]
        if let resolved { result["length"] = resolved.rawValue }
        if is3P { result["sanmaAuthorization"] = "unavailable_no_oplist_in_recording" }
        return result
    }
}
/// Only the bridge knows how a restoration prefix was built. The SDK checks the
/// full timeline after we have accounted for the private part of each prefix.
nonisolated enum ReplaySnapshot {
    private typealias Event = [String: Any]

    private static func marked(_ event: Event) -> Bool {
        event[MJAIEventKey.fromSnapshot] != nil || event[MJAIEventKey.snapshotState] != nil ||
            event[MJAIEventKey.snapshotConsumed] != nil
    }

    static func validate(_ events: [[String: Any]], players: Int, seat: Int, data: Data? = nil) throws {
        guard events.contains(where: marked) else { return }
        guard (3...4).contains(players), (0..<players).contains(seat) else { throw NativeBotError.invalidEvent }
        var lines = Set<Int>()
        var start: Int?
        for (index, event) in events.enumerated() {
            if marked(event) {
                if start == nil { start = index }
                lines.insert(index + 1)
            } else if let first = start {
                try validatePrefix(events[first..<index], players: players, seat: seat)
                start = nil
            }
        }
        // No marked event can end a completed hand or the recording.
        guard start == nil else { throw NativeBotError.invalidEvent }
        var recording = data ?? Data()
        if data == nil {
            for event in events {
                try Task.checkCancellation()
                recording.append(try JSONSerialization.data(withJSONObject: event))
                recording.append(10)
            }
        }
        try MiaiReplay.validateForHost(recording, players: players, viewer: seat, restoredLines: lines)
    }

    private static func validatePrefix(_ prefix: ArraySlice<Event>, players: Int, seat: Int) throws {
        guard let opening = prefix.first,
              let state = try RoundSnapshot.read(opening, players: players),
              let hands = opening["tehais"] as? [[String]], hands.indices.contains(seat),
              let dora = opening["dora_marker"] as? String else { throw NativeBotError.invalidEvent }

        var melds = [MajsoulBridge.ValidatedMeld]()
        var doras = [dora]
        var draw: String?
        for event in prefix.dropFirst() {
            guard draw == nil, let type = event["type"] as? String else { throw NativeBotError.invalidEvent }
            switch type {
            case "dora":
                guard let tile = event["dora_marker"] as? String, doras.count < 5 else { throw NativeBotError.invalidEvent }
                doras.append(tile)
            case "tsumo":
                guard RoundSnapshot.integer(event["actor"]) == seat,
                      let tile = event["pai"] as? String else { throw NativeBotError.invalidEvent }
                draw = tile
            default:
                guard doras.count == 1, let meld = meld(event, type: type, players: players) else {
                    throw NativeBotError.invalidEvent
                }
                melds.append(meld)
            }
        }

        let own = melds.filter { $0.actor == seat }
        let standing = 13 - 3 * own.count
        let afterCall = state.turn == seat && draw == nil && own.contains { $0.type == "chi" || $0.type == "pon" }
        guard Dictionary(grouping: melds, by: \.actor).values.allSatisfy({ $0.count <= 4 }),
              hands[seat].count == standing || (afterCall && hands[seat].count == standing + 1) else {
            throw NativeBotError.invalidEvent
        }
        let restored = opening[MJAIEventKey.snapshotConsumed]
        if !melds.isEmpty || restored != nil {
            guard let consumed = restored as? [String], consumed == own.flatMap(\.consumed) else {
                throw NativeBotError.invalidEvent
            }
        }
        // Some snapshots keep a called discard in its original river. Deduct
        // at most one exact match from the named target for each open meld.
        var rivers = state.rivers
        for meld in melds {
            if let target = meld.target, let called = meld.called,
               let index = rivers[target].firstIndex(of: meld.tiles[called]) {
                rivers[target].remove(at: index)
            }
        }
        var known = hands[seat] + melds.flatMap(\.tiles)
        known += rivers.flatMap { $0 }
        known += doras
        if let draw { known.append(draw) }
        let counts = Dictionary(grouping: known) { $0.replacingOccurrences(of: "r", with: "") }
        guard known.allSatisfy({ LiqiTile.majsoul(fromMJAI: $0) != nil }),
              counts.values.allSatisfy({ $0.count <= 4 }) else { throw NativeBotError.invalidEvent }
    }

    private static func meld(_ event: Event, type: String, players: Int) -> MajsoulBridge.ValidatedMeld? {
        guard let actor = RoundSnapshot.integer(event["actor"]),
              let kind = ["chi":0, "pon":1, "daiminkan":2, "ankan":3][type],
              let consumed = event["consumed"] as? [String] else { return nil }
        var tiles = consumed
        var froms = Array(repeating: actor, count: tiles.count)
        if type == "ankan" {
            guard event["pai"] == nil, event["target"] == nil else { return nil }
        } else {
            guard let tile = event["pai"] as? String, let target = RoundSnapshot.integer(event["target"]) else { return nil }
            tiles.append(tile)
            froms.append(target)
        }
        let raw = tiles.compactMap { LiqiTile.majsoul(fromMJAI: $0) }
        return MajsoulBridge.ValidatedMeld(["seat": actor, "type": kind, "tiles": raw, "froms": froms], players: players)
    }
}
