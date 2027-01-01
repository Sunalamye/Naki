import Foundation

/// Rule of the entire match. The prevailing wind can change in overtime.
nonisolated enum MatchLength: String, Codable, CaseIterable, Sendable {
    case east, south

    init?(mode: Int, is3P: Bool) {
        switch (mode, is3P) {
        case (1, false), (11, true): self = .east
        case (2, false), (12, true): self = .south
        default: return nil
        }
    }

    static func read(_ opening: [String: Any]) -> Self? {
        (opening[MJAIEventKey.matchLength] as? String).flatMap(Self.init(rawValue:))
    }
}

/// ResAuthGame.game_config → GameConfig.mode.mode or GameConfig.meta.mode_id.
/// These are two distinct namespaces. A ranked id of 2 denotes four-player East,
/// whereas a direct GameMode of 2 denotes four-player South.
nonisolated struct AuthGameRules: Equatable {
    let mode: Int?
    let modeID: Int?

    var isMissing: Bool { mode == nil && modeID == nil }

    // Unsupported room modes are valid metadata. A known table mismatch or
    // two conflicting server fields must revoke any previous answer instead.
    func conflicts(is3P: Bool) -> Bool {
        if let ranked = modeID.flatMap(MatchModeTable.entry(id:)) {
            if ranked.is3P != is3P { return true }
            if let mode, ranked.mode != mode { return true }
        }
        if let mode { return MatchLength(mode: mode, is3P: !is3P) != nil }
        return false
    }

    func length(is3P: Bool) -> MatchLength? {
        guard !conflicts(is3P: is3P) else { return nil }
        if let mode { return MatchLength(mode: mode, is3P: is3P) }
        let ranked = modeID.flatMap(MatchModeTable.entry(id:))
        return ranked.flatMap { MatchLength(mode: $0.mode, is3P: is3P) }
    }

    static func decode(_ auth: [ProtobufBlock]) throws -> Self {
        let config = try message(auth, 5)
        let direct = try message(config, 2)
        let meta = try message(config, 3)
        return Self(mode: try number(direct, 1), modeID: try number(meta, 2))
    }

    private enum Failure: Error { case invalid }

    private static func field(_ blocks: [ProtobufBlock], _ id: Int, wire: Int) throws -> Data? {
        let matches = blocks.filter { $0.fieldId == id }
        guard let first = matches.first else { return nil }
        guard matches.count == 1, first.wireType == wire else { throw Failure.invalid }
        return first.data
    }

    private static func message(_ fields: [ProtobufBlock], _ id: Int) throws -> [ProtobufBlock] {
        guard let data = try field(fields, id, wire: 2) else { return [] }
        var complete = true
        let blocks = decodeProtobufBlocks(data, keepFixed: true) { _ in complete = false }
        guard complete else { throw Failure.invalid }
        return blocks
    }

    private static func number(_ fields: [ProtobufBlock], _ id: Int) throws -> Int? {
        guard let data = try field(fields, id, wire: 0) else { return nil }
        guard let (value, end) = parseVarint(data, offset: 0), end == data.count,
              UInt32(exactly: value) != nil else { throw Failure.invalid }
        return value
    }
}
