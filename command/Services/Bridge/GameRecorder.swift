//
//  GameRecorder.swift
//  Naki
//
//  把一局的 MJAI 事件流落盤成 JSONL，供離線 replay。
//

import Foundation

/// 對局錄影：一局一個 `.mjai.jsonl`
///
/// 為什麼需要這個：
///
/// 2026-08-01 那輪查「莊家第一打不會自動」時，追到 `ActionNewRound` 帶了
/// `operation` 但建不出 oplist 快照——然後**沒有那個封包可以再看一次**，
/// 只能加診斷等它下次發生。同一輪的 soak test 只跑完 5 局，因為每次驗證
/// 都要真的打一局 12–14 分鐘。
///
/// 有了錄影，bug 可以重現、回歸測試從「跑 10 局看看」變成
/// 「replay 20 局錄影，diff 決策」。
///
/// **只有產生 `end_game` 的完整對局才落盤。** 中途斷線留下的半截緩衝直接丟棄——
/// 半局的錄影 replay 出來的結果無法解讀，留著只會讓人以為有資料可用。
@MainActor
final class GameRecorder {

    /// 錄影存放目錄（當次 session 的 log 目錄下）
    private let directory: URL

    /// 當前這局累積的事件；`end_game` 之前不寫檔
    private var buffer: [[String: Any]] = []

    /// 這局的識別碼（開局時間戳）
    private var gameId: String?

    init(directory: URL) {
        self.directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// MainActor class 在 NakiTests host 釋放會 SIGABRT（見 CLAUDE.md「專案結構的坑」）
    nonisolated deinit { }

    func startGame() {
        // 上一局若沒收到 end_game，這裡直接丟棄——見類型註解
        if let id = gameId, !buffer.isEmpty {
            systemLog("[錄影] 丟棄未完成的對局 \(id)（\(buffer.count) 個事件，沒有 end_game）")
        }
        buffer = []
        // 時間戳只到秒，同一秒內可能終止再開局。
        gameId = LogManager.sessionStampFormatter.string(from: Date()) + "-" + UUID().uuidString
    }

    func record(_ event: [String: Any]) {
        guard gameId != nil else { return }
        var event = event
        // 只保存重建牌局需要的快照資料，連線當下的操作權與重連訊號不寫入錄影。
        event.removeValue(forKey: MJAIEventKey.oplistSequence)
        event.removeValue(forKey: MJAIEventKey.resumesGame)
        event.removeValue(forKey: MJAIEventKey.invalidLength)
        if event["type"] as? String == "start_game" {
            // 與雲端上傳同一套佔位名；錄影會被 replay、分享，不留他人暱稱
            event["names"] = KyokuStreamAccumulator.apiEvent(event, is3P: false)["names"]
        }
        buffer.append(event)
    }

    func updateOpening(length: MatchLength?, temporary: Bool) {
        guard buffer.first?["type"] as? String == "start_game" else { return }
        buffer[0][MJAIEventKey.matchLength] = length?.rawValue
        buffer[0][MJAIEventKey.temporaryLength] = temporary && length != nil ? true : nil
    }

    /// 重新收到完整局首時，與歷史一起撤回這一局的舊版本，保留已結束的各局。
    func truncate(to count: Int) {
        guard gameId != nil, (0..<buffer.count).contains(count) else { return }
        buffer.removeSubrange(count...)
    }

    /// 收到 `end_game` 時呼叫；把整局寫成一個 JSONL 檔
    /// - Returns: 寫出的檔案路徑，沒有東西可寫時回 nil
    @discardableResult
    func finishGame() -> URL? {
        guard let id = gameId else { return nil }
        defer { gameId = nil; buffer = [] }
        guard buffer.first?["type"] as? String == "start_game",
              buffer.last?["type"] as? String == "end_game" else { return nil }

        let url = directory.appendingPathComponent("\(id).mjai.jsonl")
        var text = ""
        for event in buffer {
            // 先完整編碼才原子寫入，以免遺失單一局首或結算。
            guard JSONSerialization.isValidJSONObject(event),
                  let data = try? JSONSerialization.data(withJSONObject: event,
                                                         options: [.sortedKeys]),
                  let line = String(data: data, encoding: .utf8)
            else {
                systemLog("[錄影] 事件序列化失敗，取消寫入不完整的對局")
                return nil
            }
            text += line + "\n"
        }

        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            systemLog("[錄影] 對局已存檔: \(url.lastPathComponent)（\(buffer.count) 個事件）")
            return url
        } catch {
            systemLog("[錄影] 存檔失敗: \(error.localizedDescription)")
            return nil
        }
    }

    /// 列出某個 games 目錄下已錄下的對局檔名
    static func recordedGames(in directory: URL) -> [String] {
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return entries.filter { $0.hasSuffix(".mjai.jsonl") }.sorted()
    }

    /// 讀回一局的事件（replay 用）
    static func load(_ url: URL) throws -> [[String: Any]] {
        try decode(Data(contentsOf: url))
    }

    /// 一筆壞資料就拒絕整份檔案，不能靜默跳過事件再用錯誤的手牌分析。
    nonisolated static func decode(_ data: Data) throws -> [[String: Any]] {
        var lines = data.split(separator: 10, omittingEmptySubsequences: false)
        if lines.last?.isEmpty == true { lines.removeLast() }
        return try lines.map { line in
            guard let event = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  event["type"] is String else { throw NativeBotError.invalidEvent }
            return event
        }
    }
}
