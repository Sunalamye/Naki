//
//  MajsoulBridge.swift
//  Naki
//
//  Created by Suoie on 2025/11/30.
//  雀魂協議橋接器 - 將 Majsoul Protobuf 消息轉換為 MJAI 格式
//  Updated: 2025/12/01 - 使用 MortalSwift 強類型 API
//

import Foundation
import MortalSwift

// 使用 LogManager 的 bridgeLog 函數

// MARK: - Constants

// 牌碼轉換（雀魂 ⇄ MJAI）與牌序都在 `LiqiTile`，不要在這裡另立一份。

/// 風牌名稱
private let BAKAZE_NAMES = ["E", "S", "W", "N"]

/// MJAI event 字典裡 Naki 自己附加的 key（非 MJAI 協定欄位）。
nonisolated enum MJAIEventKey {
    /// 產生這個 event 的那批 oplist 的 sequence（`UInt64`）。
    /// 讓「推薦」能綁定「它所根據的那批決策機會」，避免用舊推薦回應新 oplist。
    static let oplistSequence = "__nakiOplistSequence"
    static let matchLength = "__nakiMatchLength"
    static let temporaryLength = "__nakiTemporaryLength"
    static let invalidLength = "__nakiInvalidLength"
    static let resumesGame = "__nakiResumesGame"
    /// 純快照的副露已從手牌扣除，也沒有當時的操作權與完整牌序。
    static let fromSnapshot = "__nakiFromSnapshot"
    static let snapshotConsumed = "__nakiSnapshotConsumed"
    static let snapshotState = "__nakiSnapshotState"
}

/// 純快照提供的局中事實。只存絕對座位和 MJAI 牌名，JSONL 可讀回，雲端不傳。
/// 這些資訊不包含逐巡時序、摸切或操作授權。
nonisolated struct RoundSnapshot: Sendable {
    let turn: Int
    let tilesLeft: Int?
    let furiten: Bool
    let rivers: [[String]]
    let riichi: [Int]

    // NSNumber bridges JSON true/false to 1/0. Never accept either as a seat or tile count.
    static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return value as? Int
    }

    init?(_ raw: [String: Any], players: Int) {
        guard players == 3 || players == 4,
              let turn = Self.integer(raw["indexPlayer"]), (0..<players).contains(turn),
              let rivers = raw["rivers"] as? [[String]], rivers.count == players,
              rivers.allSatisfy({ $0.count <= 70 && $0.allSatisfy { LiqiTile.majsoul(fromMJAI: $0) != nil } }),
              let seats = raw["riichiSeats"] as? [Any], seats.allSatisfy({ Self.integer($0) != nil }),
              let riichi = seats as? [Int], Set(riichi).count == riichi.count,
              riichi.allSatisfy({ rivers.indices.contains($0) && !rivers[$0].isEmpty }),
              let flag = raw["zhenting"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { return nil }
        let furiten = flag.boolValue
        let left = Self.integer(raw["leftTileCount"])
        if raw["leftTileCount"] != nil {
            guard let left, (0...(players == 3 ? 55 : 70)).contains(left) else { return nil }
        }
        self.turn = turn
        self.tilesLeft = left
        self.furiten = furiten
        self.rivers = rivers
        self.riichi = riichi
    }

    var dictionary: [String: Any] {
        var value: [String: Any] = ["indexPlayer": turn, "zhenting": furiten,
                                    "rivers": rivers, "riichiSeats": riichi]
        value["leftTileCount"] = tilesLeft
        return value
    }

    static func read(_ event: [String: Any], players: Int) throws -> Self? {
        guard event[MJAIEventKey.snapshotState] != nil else { return nil } // 舊錄影
        guard event["type"] as? String == "start_kyoku", event[MJAIEventKey.fromSnapshot] as? Bool == true,
              let raw = event[MJAIEventKey.snapshotState] as? [String: Any],
              let value = Self(raw, players: players) else { throw NativeBotError.invalidEvent }
        return value
    }
}

// MARK: - MajsoulBridge

/// 雀魂協議橋接器
class MajsoulBridge {

    // MARK: - Properties

    /// Liqi 協議解析器
    private let liqiParser = LiqiParser()

    /// 解析失敗的去處（UI 橫幅、`/status`、`get_status` 都讀這一份）。
    ///
    /// 解析器只負責「這段 bytes 解不開」，**後果由這裡判定**。
    /// 少一個未知欄位是 degraded；拿不到座位或開不出 start_kyoku 是 blocking
    /// ——後者代表這一局 Naki 不會工作，必須讓使用者看見，而不是只留一行 log。
    ///
    /// 測試注入獨立實例，避免跨測試互相汙染。
    let faultState: LiqiParseFaultState

    /// 自動打牌的 oplist 授權來源。測試注入獨立實例，正式路徑一律用 `.shared`。
    private let operations: LiqiOperationStore

    init(faultState: LiqiParseFaultState = .shared, operations: LiqiOperationStore = .shared) {
        self.faultState = faultState
        self.operations = operations
    }

    /// `@MainActor` 隔離的 class 在 NakiTests host 釋放會 SIGABRT（見 CLAUDE.md「專案結構的坑」）
    nonisolated deinit { }

    /// 帳號 ID
    private(set) var accountId: Int = 0

    /// 座位號
    private var seat: Int = 0

    /// 只有緊接在捨牌之後的吃碰槓可以使用這筆資料，赤五必須精確對應。
    private var lastDiscard: (actor: Int, tile: String)?

    // 已收的清單包含尚未翻出的牌，累計清單重送時不能再排一次。
    private var kanDoras = KanDoras()

    /// 是否為三麻
    private var is3P: Bool = false

    private var playerCount: Int { is3P ? 3 : 4 }

    /// 待處理的立直接受消息
    private var pendingReachAccepted: [String: Any]? = nil

    /// syncGame／enterGame 重放期間；重放的歷史動作不計入回音
    private var syncing: Bool = false

    /// 本局已發出的碰（pai＋consumed 共三張，含赤五與否），加槓時據此查原碰的牌
    private var ponMelds: [(actor: Int, tiles: [String])] = []

    // 離線解析可以沒有 authGame。已知授權失敗時，不可沿用前一場的座位或預設東家。
    private enum SeatBinding { case unknown, bound, rejected }
    private var seatBinding = SeatBinding.unknown

    /// 換連線仍可能是同一場。只有確定對局、帳號、座位與人數都相同才重用歷史。
    private struct GameIdentity: Equatable {
        let uuid: String
        let accountId: Int
        let seat: Int
        let is3P: Bool
    }
    private var activeGame: GameIdentity? {
        didSet { if oldValue != activeGame { activeRules = nil } }
    }
    private var activeRules: AuthGameRules?

    /// 本局的 start_kyoku 被 blocking fault 擋下。
    ///
    /// 此時 bot 還留著**上一局**的狀態；後續牌局內事件照常轉給它，推薦就是拿舊牌況推出來的，
    /// 畫面上看起來完全正常。所以擋住期間不發牌局內事件，直到下一次 start_kyoku／start_game
    /// 成功。僅保留已確認座位的伺服器和牌授權。
    private var roundBlocked = false

    /// 局首已到但牌況無法建立。只通知局間控制，不產生能進入錄影或模型的假 MJAI。
    var onBlockedRoundStart: (() -> Void)?
    var onPassAccepted: ((UInt64) -> Void)?

    // MARK: - Public Methods

    private func resetRound() {
        lastDiscard = nil
        kanDoras = KanDoras()
        ponMelds = []
        pendingReachAccepted = nil
        operations.clear()
    }

    /// 重置橋接器狀態（保留 accountId 與 seat／is3P）
    func reset() {
        SelfActionEchoTracker.shared.invalidate()
        liqiParser.reset()
        // 注意：不重置 accountId，因為它在整個遊戲會話中應該保持不變
        // accountId 只在登入時設置
        //
        // seat／is3P 同理**必須保留**（2026-08-05 live 422 事故）：這個 reset
        // 走的是「局中重連」路徑，重連回的是**同一局**，座位不可能變；而
        // syncGame 重連不會再送 seatList，歸零的 seat 永遠恢復不了 →
        // 之後每個新 kyoku 的 parseNewRound 都把自家手牌放到 tehais[0]，
        // 本地模型狀態壞掉（退化成摸切）、雲端伺服器整局 422 拒收。
        // 換帳號／換對局的歸零由 fullReset()（頁面重載）與 authGame
        // （重新推導座位）負責，不靠這裡。
        resetRound()
        lastParsed = nil
        syncing = false
        // 連上 Socket 並不代表已拿到有效局面。等成功還原或開局才解除封鎖。
        bridgeLog("[MajsoulBridge] 局中重連，保留身分與座位")
    }

    /// 完整重置橋接器狀態（包括 accountId，用於頁面重新載入）
    func fullReset() {
        reset()
        accountId = 0
        seatBinding = .unknown
        activeGame = nil
        roundBlocked = false
        seat = 0
        is3P = false
        LiqiResponseStore.shared.reset()
        // 頁面重新載入＝重新開始：上一次載入留下的解析失敗不該掛在新頁面上
        faultState.reset()
        reportedSites.removeAll()
        bridgeLog("[MajsoulBridge] 完整重置 (accountId 已清除)")
    }

    /// 最近一次 `parse` / `observeOutgoing` 的**原始**解析結果（轉不成 MJAI 事件時仍然有值）。
    ///
    /// 呼叫端要在 `parse` 回 nil 時 log 方法名，一律讀這個欄位，不要另建 `LiqiParser`
    /// 重解一次：新實例沒有 `pendingRequests`，每一則 RESPONSE 都必然配不上，
    /// 等於製造一份**錯的**解析結果，而且同一個 frame 會被解三次
    /// （send 面一次、receive 面一次、失敗重解一次）。
    private(set) var lastParsed: [String: Any]?

    /// 最近一次連 envelope 都解不開的原因（`lastParsed == nil` 時才有意義）
    var lastEnvelopeFailure: LiqiEnvelopeDecodeFailure? { liqiParser.lastEnvelopeFailure }

    /// 解析雀魂消息並返回原始解析結果（用於調試和請求跟蹤）
    func observeOutgoing(_ data: Data, socketId: Int = 0) -> [String: Any]? {
        let offer = operations.pending
        let parsed = liqiParser.parse(data, socketId: socketId, offer: offer?.seat == seat ? offer : nil)
        lastParsed = parsed
        drainParserFaults()
        return parsed
    }

    /// 把解析器這一則訊息累積的失敗收進 `faultState`。
    ///
    /// 解析器報上來的一律是 degraded；要升級成 blocking 的地方（座位、start_kyoku）
    /// 由 `convertToMJAI` 自己判斷後另外記一筆。
    private func drainParserFaults() {
        for fault in liqiParser.faults {
            faultState.record(fault)
        }
    }

    /// 取一則 action 的 `seat`，並確認它落在這一局的座位範圍內。
    ///
    /// `seat` 是沒有上界的 parsed varint，而它會原樣變成 MJAI 事件的 `actor`。
    /// 下游 MortalSwift 拿它算 `(seat - playerId + 4) % 4` 之後**直接索引**固定
    /// 4 格的 `kawa`：
    ///
    /// - 負值 → 負索引 → Swift 陣列越界是 trap，接不住，整個 App 當場結束。
    /// - 範圍外的正值（例如三麻收到 seat=3）→ 被 `% 4` 折回 0 → 不崩，但把別人的
    ///   動作**靜默記到自己頭上**，污染 observation 而且畫面上完全看不出來。
    ///
    /// 兩種都比「丟掉這一個事件」糟。丟棄記成 degraded：UI 會掛出可查的說明，
    /// 而不是靜默或崩潰。parser 把型別錯的 seat 記成 -1，同樣在這裡丟棄。
    ///
    /// seat **缺席**才補 0（proto3 不送預設值，U2 用戶裁決）。若伺服器省略它的語意其實不是 0，
    /// 座位會錯記而畫面看不出來，所以補 0 一定要留 fault——那是唯一可觀察的訊號。
    private func actorSeat(_ data: [String: Any], site: String) -> Int? {
        guard let value = data["seat"] else {
            recordDegradedOnce(site: "\(site).absent", fieldId: 1, reason: "seat 缺席 → 依 proto3 視為 0")
            return 0
        }

        guard let actor = value as? Int, (0..<playerCount).contains(actor) else {
            // parser 對型別錯的 seat 給 -1（合法 varint 不會是負數），文字要分得出不是越界
            let problem = (value as? Int).map { $0 < 0 } == true
                ? "座位型別錯誤（parser 標記 seat=-1）"
                : "座位超出範圍（seat=\(value)，本局 \(playerCount) 家）"
            let fault = LiqiParseFault(site: site,
                                       fieldId: 1,
                                       byteCount: 0,
                                       reason: problem + " → 丟棄這一個事件",
                                       severity: .degraded)
            faultState.record(fault)
            eventLog("[MajsoulBridge] ⚠️ \(fault.text)")
            return nil
        }
        return actor
    }

    /// 已經回報過的 degraded site（同一個 site 只記一次，避免每局洗版）
    private var reportedSites: Set<String> = []

    /// 丟棄點與缺席補 0 的 fault：同一個 site 只記一次
    private func recordDegradedOnce(site: String, fieldId: Int?, reason: String) {
        guard reportedSites.insert(site).inserted else { return }
        let fault = LiqiParseFault(site: site, fieldId: fieldId, byteCount: 0, reason: reason, severity: .degraded)
        faultState.record(fault)
        eventLog("[MajsoulBridge] ⚠️ \(fault.text)")
    }

    /// 記一筆「收到了但不認得的 action」。
    ///
    /// 靜默丟棄是最糟的選項：表象只是「某個情況下 Naki 不給推薦」，log 裡什麼都沒有。
    /// `liqi.json` 有 24 個 `Action*` 而這裡處理 9 個——沒處理的多屬活動場，
    /// 而活動場正是雀魂最常改動的部分。
    private func recordUnknownAction(_ name: String) {
        recordDegradedOnce(site: "ActionPrototype.\(name)",
                           fieldId: 2,
                           reason: "收到未處理的 action「\(name)」→ 這個事件不進 MJAI 事件流。"
                               + "若它會改變牌局狀態，Naki 之後的推薦會與實際牌局不一致")
    }

    /// 記一筆「這一局不會運作」的失敗（UI 會掛出常駐錯誤）
    private func recordBlockingFault(site: String,
                                     fieldId: Int? = nil,
                                     byteCount: Int = 0,
                                     reason: String) {
        let fault = LiqiParseFault(site: site,
                                   fieldId: fieldId,
                                   byteCount: byteCount,
                                   reason: reason,
                                   severity: .blocking)
        faultState.record(fault)
        eventLog("[MajsoulBridge] ⛔️ \(fault.text)")
    }

    /// 解析雀魂消息並返回 MJAI 事件 (字典格式，保持兼容性)
    func parse(_ data: Data, socketId: Int = 0) -> [[String: Any]]? {
        let parsedOrNil = liqiParser.parse(data, socketId: socketId)
        lastParsed = parsedOrNil
        drainParserFaults()

        guard let parsed = parsedOrNil else {
            return nil
        }

        // Unity 時代唯一能看到「自送請求的回應」與「表情廣播」的地方：
        // 這兩類訊息轉不成 MJAI 事件，若不在這裡接住就會被 convertToMJAI 丟掉。
        LiqiResponseStore.shared.capture(parsed)
        if let sequence = liqiParser.acceptedPass, operations.acceptManualPass(sequence) {
            onPassAccepted?(sequence)
        }

        return convertToMJAI(parsed)
    }

    // MARK: - Private Methods

    /// 將解析後的消息轉換為 MJAI 格式
    private func convertToMJAI(_ msg: [String: Any]) -> [[String: Any]]? {
        guard let method = msg["method"] as? String else {
            return nil
        }

        let msgType = msg["type"] as? String ?? ""
        let msgData = msg["data"] as? [String: Any] ?? [:]
        let responseOK = msgData["invalidError"] == nil && (msgData["error"] as? Int ?? 0) == 0

        var results: [[String: Any]] = []

        // 處理登入響應 - 獲取帳號 ID
        if LiqiSideEffectMethods.loginResponses.contains(method) && msgType == "response" && responseOK {
            bridgeLog("[MajsoulBridge] 偵測到登入回應: \(method)")
            bridgeLog("[MajsoulBridge] 登入資料鍵: \(msgData.keys)")

            // 嘗試從不同結構獲取 account_id
            if let accId = msgData["accountId"] as? Int, accId > 0 {
                accountId = accId
                bridgeLog("[MajsoulBridge] 從直接欄位獲取 accountId: \(accountId)")
            } else if let account = msgData["account"] as? [String: Any],
                      let accId = account["accountId"] as? Int {
                accountId = accId
                bridgeLog("[MajsoulBridge] 從 account.accountId 獲取 accountId: \(accountId)")
            }
        }

        // 處理 authGame 響應
        if method == LiqiSideEffectMethods.authGame && msgType == "response" {
            bridgeLog("[MajsoulBridge] 偵測到 authGame 回應")
            bridgeLog("[MajsoulBridge] 目前 accountId: \(accountId)")
            bridgeLog("[MajsoulBridge] authGame 資料鍵: \(msgData.keys)")

            SelfActionEchoTracker.shared.invalidate()
            resetRound()
            seatBinding = .rejected
            defer {
                // 這次未辨認出本家就放棄回填，不能由另一場的開局補上桌型。
                if seatBinding == .rejected { ObservedMatchSids.shared.cancelAwaitingGameKind() }
            }

            guard responseOK else {
                if let code = msgData["error"] as? Int {
                    bridgeLog("[MajsoulBridge] 伺服器拒絕 authGame，code \(code)")
                } else {
                    recordBlockingFault(site: "ResAuthGame.error", fieldId: 1, reason: "無法確認 authGame 回應")
                }
                return nil
            }
            if let seatList = msgData["seatList"] as? [Int] {
                bridgeLog("[MajsoulBridge] 座位列表: \(seatList)")
                is3P = seatList.count == 3

                // 座位是查出來的還是猜出來的，要說清楚。
                // heuristic = 沒有 seat_list，拿 players 的順序頂替；
                // 座位猜錯的後果是 resolver 的 `seat_mismatch` fail-closed 整批不動作，
                // 表象是「自動打牌完全不動」——不寫下來就查不到根因。
                if msgData["seatListConfidence"] as? String == LiqiParseConfidence.heuristic.rawValue {
                    eventLog("[MajsoulBridge] ⚠️ seatList 是從 players 順序推出來的（heuristic），"
                             + "座位可能是錯的：\(seatList)")
                }

                if accountId > 0, (3...4).contains(seatList.count),
                   let index = seatList.firstIndex(of: accountId), seatList.lastIndex(of: accountId) == index {
                    seatBinding = .bound
                    seat = index
                    bridgeLog("[MajsoulBridge] 找到座位索引: \(seat)")

                    // MortalSwift 的 StartGameEvent.names 是必填（decode 時 keyNotFound 會讓
                    // bot.react 直接拋錯、整局無法初始化）。優先用 authGame 回應裡的玩家暱稱，
                    // 取不到就補佔位名——Mortal 不用 names 做推論，只要求欄位存在。
                    let playerCount = seatList.count
                    var names: [String] = []
                    if let players = msgData["players"] as? [[String: Any]] {
                        names = players.compactMap {
                            ($0["nickname"] as? String) ?? ($0["accountId"] as? Int).map { "Player\($0)" }
                        }
                    }
                    if names.count != playerCount {
                        names = (0..<playerCount).map { $0 == seat ? "Naki" : "Player\($0)" }
                    }

                    // 帶上三麻旗標（bridge 由 seatList.count 判斷），供下游建立對應 bot
                    roundBlocked = false
                    var opening: [String: Any] = [
                        "type": "start_game", "id": seat, "is3P": is3P, "names": names
                    ]
                    if let uuid = liqiParser.matchedGameUUID, !uuid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        let game = GameIdentity(uuid: uuid, accountId: accountId, seat: seat, is3P: is3P)
                        if game == activeGame { opening[MJAIEventKey.resumesGame] = true }
                        activeGame = game
                    } else {
                        activeGame = nil
                    }
                    let rules = AuthGameRules(mode: msgData["gameMode"] as? Int,
                                              modeID: msgData["rankedModeID"] as? Int)
                    let resumed = opening[MJAIEventKey.resumesGame] as? Bool == true
                    // A blank UUID cannot establish continuity, even between two anonymous tables.
                    if !resumed { activeRules = nil }
                    if msgData["invalidGameRules"] != nil || rules.conflicts(is3P: is3P) {
                        activeRules = nil
                        if resumed { opening[MJAIEventKey.invalidLength] = true }
                    } else {
                        if !rules.isMissing {
                            if let prior = activeRules, prior != rules, rules.length(is3P: is3P) == nil {
                                opening[MJAIEventKey.invalidLength] = true
                            }
                            activeRules = rules
                        }
                        if let length = activeRules?.length(is3P: is3P) {
                            opening[MJAIEventKey.matchLength] = length.rawValue
                        }
                    }
                    // 和排隊請求同在解析端依序處理。若等 FIFO 消費時才回填，可能寫入下一筆排隊。
                    if opening[MJAIEventKey.resumesGame] as? Bool == true {
                        ObservedMatchSids.shared.cancelAwaitingGameKind()
                    } else {
                        liqiParser.discardPendingGameSync()
                        ObservedMatchSids.shared.gameDidStart(is3P: is3P)
                    }
                    results.append(opening)

                    // 這一局的前提（座位）拿到了 → 只收掉座位系列的常駐錯誤
                    faultState.clearBlocking(matchingSitePrefixes: ["ResAuthGame"])
                } else {
                    recordBlockingFault(site: "ResAuthGame.seat_list", fieldId: 3,
                                        reason: "座位數不符或無法唯一決定自家座位（\(seatList.count) 家）→ 不建立 Bot")
                }
            } else {
                // 只 log 一行不夠：start_game 不發、整局靜默不工作，
                // 畫面上完全看不出來（側欄仍顯示「已連線」）。
                bridgeLog("[MajsoulBridge] 錯誤: authGame 回應中找不到 seatList!")
                recordBlockingFault(site: "ResAuthGame.seat_list",
                                    fieldId: 3,
                                    reason: "authGame 回應沒有 seatList（keys=\(msgData.keys.sorted())）"
                                        + "，無法決定自家座位 → 不建立 Bot")
            }
        }

        // 處理遊戲動作
        if method == LiqiSideEffectMethods.actionPrototype, seatBinding != .rejected {
            if let name = msgData["name"] as? String,
               let actionData = msgData["data"] as? [String: Any] {
                if let events = parseAction(name: name, data: actionData) {
                    results.append(contentsOf: events)
                }
            }
        }

        // 處理遊戲同步（活動模式、斷線重連等）
        // 重要：只處理 gameRestore.actions，不發送額外的 start_game（與 Akagi 行為一致）
        let isSync = msgType == "response" && LiqiSideEffectMethods.gameSync.contains(method)
        if isSync && !responseOK { return nil }
        let endedDuringSync = isSync && msgData["isEnd"] as? Bool == true
        if isSync, !endedDuringSync, seatBinding != .rejected {
            bridgeLog("[MajsoulBridge] 偵測到 syncGame/enterGame, seatBinding=\(seatBinding)")
            syncing = true
            if let gameRestore = msgData["gameRestore"] as? [String: Any] {
                if let events = parseSyncGameRestore(gameRestore) {
                    results.append(contentsOf: events)
                }
            }
            syncing = false
        }

        // 處理遊戲結束
        if (endedDuringSync || LiqiSideEffectMethods.gameEnd.contains(method)), seatBinding == .bound {
            liqiParser.discardPendingGameSync()
            activeGame = nil
            resetRound()
            // 牌局結束後的遲到封包不可重建操作表。下一場由 authGame 重新綁定。
            seatBinding = .rejected
            results.append(["type": "end_game"])
        }

        return results.isEmpty ? nil : results
    }

    /// 解析遊戲動作
    private func parseAction(name: String, data: [String: Any]) -> [[String: Any]]? {
        var results: [[String: Any]] = []

        bridgeLog("[MajsoulBridge] 解析動作: name=\(name)")

        // 新局可直接取代未收到局末的舊局，不能先替上一局補發受理。
        if name == "ActionNewRound" {
            if !syncing { SelfActionEchoTracker.shared.invalidate() }
            resetRound()
        }

        // 若立直宣言牌立即被榮和（下個 action 為 ActionHule），立直棒實際未放置，
        // 應丟棄 pending 不發 reach_accepted；其他情況才正常補發。
        if let pending = pendingReachAccepted {
            pendingReachAccepted = nil
            if name == "ActionHule" {
                bridgeLog("[MajsoulBridge] 立直宣言牌被榮和，丟棄待處理 reach_accepted（立直棒未放置）")
            } else {
                results.append(pending)
            }
        }

        if name != "ActionChiPengGang" { lastDiscard = nil }
        let actionStart = results.count
        switch name {
        case "ActionNewRound":
            bridgeLog("[MajsoulBridge] 解析動作: ActionNewRound 資料鍵: \(data.keys)")
            if let events = parseNewRound(data) {
                bridgeLog("[MajsoulBridge] 解析動作: ActionNewRound 產生了 \(events.count) events")
                results.append(contentsOf: events)
            } else {
                if seatBinding == .bound && roundBlocked { onBlockedRoundStart?() }
                bridgeLog("[MajsoulBridge] 解析動作: ActionNewRound 返回 nil!")
            }

        case "ActionDealTile":
            if let event = parseDealTile(data) {
                results.append(event)
            }

        case "ActionDiscardTile":
            if let events = parseDiscardTile(data) {
                results.append(contentsOf: events)
            }

        case "ActionChiPengGang":
            if let event = parseChiPengGang(data) {
                results.append(event)
            }

        case "ActionAnGangAddGang":
            if let event = parseAnGangAddGang(data) {
                results.append(event)
            }

        case "ActionHule", "ActionNoTile", "ActionLiuJu":
            resetRound()
            results.append(["type": "end_kyoku"])

        case "ActionBaBei":
            if let actor = actorSeat(data, site: "ActionBaBei.seat") {
                results.append([
                    "type": "nukidora",
                    "actor": actor,
                    "pai": "N"
                ])
            }

        default:
            // **不要改回 `break`。**
            //
            // 這裡曾經是整套 `LiqiParseFault` 機制唯一逃得掉的路徑：未知的 action
            // 完全靜默丟棄——不記 fault、不上報、不掛橫幅。表象只是「某個情況下
            // Naki 不給推薦」，而 log 裡一個字都沒有。
            //
            // 這不是理論問題：`liqi.json` 有 24 個 `Action*`，這裡處理 9 個。
            // 沒處理的多屬活動場（`ActionChangeTile`／`ActionSelectGap`／
            // `ActionUnveilTile`…），而活動場正是雀魂最常改動的部分
            // （Akagi #47 就是「活動場輪到自己當莊時讀牌與 autoplay 失效」）。
            //
            // degraded 而非 blocking：多數未知 action 與牌局進行無關，
            // 擋掉整局太重；但它必須留下可查的記錄。
            recordUnknownAction(name)
        }

        if results.indices.contains(actionStart), let type = results[actionStart]["type"] as? String {
            let markers = kanDoras.update(type, list: data["doras"] as? [String])
            results.insert(contentsOf: markers.before, at: actionStart)
            results.append(contentsOf: markers.after)
        }
        // 先判定新局是否有效，再保存本批授權，避免把舊推薦套到被擋的新局。
        let oplistSequence: UInt64?
        let validAction = results.indices.contains(actionStart) && results[actionStart]["type"] as? String != "end_kyoku"
        if validAction || (roundBlocked && name == "ActionNewRound") {
            oplistSequence = recordOperationSnapshot(name: name, data: data)
        } else {
            // 未知動作、壞牌和局末都不可授權。前一筆 reach_accepted 也不算本次動作。
            operations.clear()
            oplistSequence = nil
        }

        // start_kyoku 被擋住：bot 手上是上一局的牌況，這批牌局內事件一律不發
        // `end_kyoku` 不丟：協調器靠它推進流程（沒有它全自動會卡在結算畫面），
        // 沒有對應 start_kyoku 的 end_kyoku 下游 bot 也不會出錯。
        let produced = results
        if roundBlocked {
            results.removeAll { $0["type"] as? String != "end_kyoku" }
            if results.count != produced.count {
                bridgeLog("[MajsoulBridge] 本局 start_kyoku 被擋，丟棄 \(produced.count - results.count) 個 \(name) 事件")
            }
        }

        // 把這批 action 的 oplist sequence 標到每個 event 上（見 recordOperationSnapshot）。
        // 消費端（NakiWebCoordinator.process）用它讓推薦綁定它所根據的那批 oplist。
        if let oplistSequence {
            for i in results.indices {
                results[i][MJAIEventKey.oplistSequence] = oplistSequence
            }
        }

        // 送出層第 3 層驗證的事實來源（見 `SelfActionEchoTracker`）
        // 用丟棄前的事件登記：被擋的局裡自家送出的動作（forceHora 等）仍要有回音
        if !syncing {
            for event in produced {
                SelfActionEchoTracker.shared.record(event, action: name, data: data, seat: seat)
            }
        }

        return results.isEmpty ? nil : results
    }

    /// 依指示牌的位置計數，兩張同牌也必須各翻一次。先前明槓的牌最遲在下一槓前翻，
    /// 若名單晚到，在收到時補發已到期的部分，不能連同最新一槓一起延後。
    private struct KanDoras {
        private var known: [String]
        private var published: Int
        private var expected: Int
        private var deferLatest = false

        init(opening: [String] = []) {
            known = opening
            published = opening.count
            expected = opening.count
        }

        private mutating func reveal(upTo count: Int) -> [[String: Any]] {
            let end = min(known.count, count)
            guard end > published else { return [] }
            defer { published = end }
            return known[published..<end].compactMap { raw in
                guard let marker = LiqiTile.mjai(fromMajsoul: raw) else { return nil }
                return ["type": "dora", "dora_marker": marker]
            }
        }

        mutating func update(_ type: String, list: [String]?)
            -> (before: [[String: Any]], after: [[String: Any]]) {
            if let list, list.count > known.count { known = list }
            switch type {
            case "ankan", "daiminkan", "kakan":
                let previous = reveal(upTo: expected)
                expected += 1
                deferLatest = type != "ankan"
                return (previous, deferLatest ? [] : reveal(upTo: expected))
            case "tsumo" where deferLatest:
                return (reveal(upTo: expected - 1), [])
            case "reach", "dahai", "nukidora", "tsumo":
                deferLatest = false
                expected = max(expected, known.count)
                return (reveal(upTo: known.count), [])
            default:
                return ([], [])
            }
        }
    }

    @discardableResult
    private func recordOperationSnapshot(name: String, data: [String: Any]) -> UInt64? {
        guard var operation = data["operation"] as? [String: Any] else {
            operations.clear()
            return nil
        }

        // 與 action 的 seat 同一條規則（U2）：缺席補 0 並記 fault；壞掉的 seat 是 parser 給的 -1，
        // 原樣交給 store（resolver 以 seat_mismatch 不動作）。空清單用不到 seat，不補也不報。
        if operation["seat"] == nil, let list = operation["operationList"] as? [[String: Any]], !list.isEmpty {
            operation["seat"] = 0
            recordDegradedOnce(site: "OptionalOperationList.seat.absent", fieldId: 1,
                               reason: "oplist 的 seat 缺席 → 依 proto3 視為 0")
        }

        if roundBlocked {
            // 局面不可用時，僅接受已綁定自家座位的明確和牌授權，不准用上局資料叫牌或出牌。
            guard seatBinding == .bound, operation["seat"] as? Int == seat,
                  let list = operation["operationList"] as? [[String: Any]] else {
                operations.clear()
                return nil
            }
            operation["operationList"] = list.filter { entry in
                guard let raw = entry["type"] as? Int else { return false }
                return raw == Int(LiqiOperationType.tsumo.rawValue) || raw == Int(LiqiOperationType.ron.rawValue)
            }
        }
        let contextTile = data["tile"] as? String
        if let snapshot = operations.record(fromParsed: operation, contextTile: contextTile, source: name) {
            eventLog("[MajsoulBridge] oplist 更新: \(name) seat=\(snapshot.seat) "
                      + "types=\(snapshot.rawTypes) tile=\(contextTile ?? "-") seq=\(snapshot.sequence)")
            return snapshot.sequence
        }

        // 沒有可做的操作：上一批機會一律作廢，不論下面是正常還是解析出問題
        operations.clear()

        // 動作**帶了** operation 卻建不出快照。空清單是正常的（別家摸牌時伺服器也會附，實測一局 14 次），
        // 只有 ActionNewRound 例外：莊家第一打的授權就在這裡，實測發生過空的，自動打牌因此整巡不送、
        // 直到伺服器逾時代打。有內容卻建不出快照（每筆都缺 type）則是解析出問題；兩者都把內容印出來。
        let list = operation["operationList"] as? [[String: Any]] ?? []
        if list.isEmpty {
            guard name == "ActionNewRound" else { return nil }
            eventLog("[MajsoulBridge] ⚠️ ActionNewRound 的 operation 是空的"
                     + "（莊家第一打會因此拿不到 oplist）: "
                     + "rawBytes=\(operation["_rawBytes"] as? Int ?? -1) "
                     + "rawHex=\(operation["_rawHex"] as? String ?? "-") "
                     + "keys=\(operation.keys.sorted())")
        } else {
            eventLog("[MajsoulBridge] ⚠️ \(name) 帶了 operation 但無法建立快照: "
                     + "seat=\(operation["seat"] as? Int ?? -1) "
                     + "list=\(list.count) keys=\(operation.keys.sorted()) "
                     + "rawBytes=\(operation["_rawBytes"] as? Int ?? -1) "
                     + "rawHex=\(operation["_rawHex"] as? String ?? "-") "
                     + "list3=\(String(describing: list.prefix(3)))")
        }
        return nil
    }

    /// 兩條開局路徑（`ActionNewRound`、重連快照）共用的場風／莊家守衛；不過就記 blocking、讓本局不餵 bot。
    ///
    /// `chang` 直接拿去索引 `BAKAZE_NAMES`（4 個元素），`ju` 會變成 `oya` 與 `kyoku` 進 MJAI 事件流。
    /// 兩者都是沒有上界的 parsed varint——畸形封包、或 XOR 規則變了導致解出近似隨機 bytes 時可以是任意數；
    /// Swift 陣列越界是 trap，整個 App 當場結束連 log 都留不下。開不出這一局遠比崩掉好。
    private func acceptKyokuRange(chang: Int, ju: Int, fromSnapshot: Bool) -> Bool {
        if (0..<4).contains(chang), (0..<playerCount).contains(ju) { return true }
        recordBlockingFault(site: fromSnapshot ? "GameSnapshot.chang/ju" : "ActionNewRound.chang/ju", fieldId: 1,
                            reason: fromSnapshot
                                ? "重連快照的場風或莊家座位超出範圍（chang=\(chang), ju=\(ju)）→ 不發 start_kyoku"
                                : "場風或莊家座位超出範圍（chang=\(chang), ju=\(ju)） → 不發 start_kyoku，這一局不做推薦")
        roundBlocked = true
        return false
    }

    /// 兩條開局路徑共用的點數／手牌守衛與組裝；呼叫前須先過 `acceptKyokuRange`。
    ///
    /// 守衛不過就記 blocking、讓本局不餵 bot、回 nil；通過則收掉 start_kyoku 系列的常駐錯誤並回事件
    /// （authGame／座位若仍未解決，那個 blocking 要留著——Bot 根本沒建，橫幅不能消失）。
    private func makeStartKyoku(fromSnapshot: Bool, chang: Int, ju: Int, honba: Int, kyotaku: Int,
                                rawScores: Any?, hand: [String], validHandSize: (Int) -> Bool,
                                doraMarker: String) -> [String: Any]? {
        let prefix = fromSnapshot ? "GameSnapshot" : "ActionNewRound"
        let tail = fromSnapshot ? " → 不發 start_kyoku" : " → 不發 start_kyoku，這一局不做推薦"

        // 分數解不出來就**不開這一局**：補假分數的話，「解析失敗」與「大家都還是起始分」在 Bot 眼裡一樣，
        // 而 Mortal 的決策吃順位與點差——推薦看起來正常，只是錯的，且不留任何痕跡。
        // 個數要與人數一致：四麻 4 個、三麻 3 個（或已含補位的 4 個）。
        guard var scores = rawScores as? [Int], scores.count == 4 || (is3P && scores.count == 3) else {
            recordBlockingFault(site: fromSnapshot ? "GameSnapshot.players.score" : "ActionNewRound.scores",
                                fieldId: fromSnapshot ? 9 : 6,
                                reason: (fromSnapshot ? "重連快照拿不到點數" : "拿不到本局起始點數")
                                    + "（scores=\(rawScores ?? "nil")，is3P=\(is3P)）" + tail)
            roundBlocked = true
            return nil
        }
        if is3P && scores.count == 3 {
            scores.append(0)
        }

        // 包括第十四張。compactMap 略過壞牌會讓點數正常的局面少一張牌。
        let tiles = hand.compactMap { LiqiTile.mjai(fromMajsoul: $0) }
        guard validHandSize(hand.count), tiles.count == hand.count else {
            let reason: String
            if tiles.count != hand.count {
                reason = "手牌含無效牌（共 \(hand.count) 張，可辨識 \(tiles.count) 張）"
            } else if fromSnapshot {
                reason = hand.isEmpty ? "重連快照沒有手牌" : "重連快照手牌張數不對（tiles.count=\(hand.count)）"
            } else {
                reason = "起手牌張數不對（tiles.count=\(hand.count)）"
            }
            recordBlockingFault(site: "\(prefix).tiles", fieldId: fromSnapshot ? 6 : 4,
                                reason: reason + tail)
            roundBlocked = true
            return nil
        }

        var tehais = [[String]](repeating: [String](repeating: "?", count: 13), count: playerCount)
        if seat >= 0 && seat < playerCount {
            tehais[seat] = tiles.prefix(13).sorted(by: LiqiTile.compare)
        }

        roundBlocked = false
        faultState.clearBlocking(matchingSitePrefixes: ["ActionNewRound", "GameSnapshot", "ActionChiPengGang"])
        return [
            "type": "start_kyoku",
            "bakaze": BAKAZE_NAMES[chang % 4],
            "dora_marker": doraMarker,
            "honba": honba,
            "kyoku": ju + 1,
            "kyotaku": kyotaku,
            "oya": ju,
            "scores": scores,
            "tehais": tehais
        ]
    }

    /// 解析新一局開始
    private func parseNewRound(_ data: [String: Any]) -> [[String: Any]]? {
        bridgeLog("[MajsoulBridge] parseNewRound 調用, 資料鍵: \(data.keys)")

        // proto3 預設值不上線（代理重新序列化也會省略 0）：缺席 = 東場／東一局
        let chang = data["chang"] as? Int ?? 0
        let ju = data["ju"] as? Int ?? 0
        guard acceptKyokuRange(chang: chang, ju: ju, fromSnapshot: false) else { return nil }
        let tiles = data["tiles"] as? [String] ?? []
        bridgeLog("[MajsoulBridge] parseNewRound: 場=\(chang), ju=\(ju), tiles.count=\(tiles.count)")

        // field 14（doras）為準；只有舊式單張 field 5（dora）時才用它，兩者並存不重複計首張
        let doraList = (data["doras"] as? [String]) ?? (data["dora"] as? String).map { [$0] }
        let doraMarker = doraList?.first.flatMap { LiqiTile.mjai(fromMajsoul: $0) }
        guard let startKyoku = makeStartKyoku(fromSnapshot: false, chang: chang, ju: ju,
                                              honba: data["ben"] as? Int ?? 0,
                                              kyotaku: data["liqibang"] as? Int ?? 0,
                                              rawScores: data["scores"], hand: tiles,
                                              validHandSize: { count in
                                                  guard seatBinding == .bound else { return (13...14).contains(count) }
                                                  return count == (seat == ju ? 14 : 13)
                                              },
                                              doraMarker: doraMarker ?? "?") else { return nil }
        kanDoras = KanDoras(opening: doraList ?? [])
        var results = [startKyoku]
        if tiles.count == 14, let mjaiTile = LiqiTile.mjai(fromMajsoul: tiles[13]) {
            results.append(["type": "tsumo", "actor": seat, "pai": mjaiTile])
        } else if tiles.count == 13, ju != seat {
            // 新局莊家已有第十四張，下一包可能直接捨牌、暗槓或拔北。
            results.append(["type": "tsumo", "actor": ju, "pai": "?"])
        }

        return results
    }

    /// 解析摸牌
    private func parseDealTile(_ data: [String: Any]) -> [String: Any]? {
        guard let actor = actorSeat(data, site: "ActionDealTile.seat") else { return nil }

        let tile = data["tile"] as? String ?? ""
        let mjaiTile = tile.isEmpty ? "?" : (LiqiTile.mjai(fromMajsoul: tile) ?? "?")

        // 自家摸牌卻沒有牌是解析錯誤：送給 Bot 會讓手牌狀態壞掉，丟棄
        if actor == seat && mjaiTile == "?" {
            bridgeLog("[MajsoulBridge] parseDealTile 資料: \(data)")
            recordDegradedOnce(site: "ActionDealTile.tile", fieldId: 2,
                               reason: "自家摸牌沒有可用的牌（tile=\(data["tile"] ?? "缺席")）→ 丟棄這一個 tsumo")
            return nil
        }

        bridgeLog("[MajsoulBridge] parseDealTile: 玩家=\(actor), tile=\(tile), mjaiTile=\(mjaiTile)")

        return [
            "type": "tsumo",
            "actor": actor,
            "pai": mjaiTile
        ]
    }

    /// 解析打牌
    private func parseDiscardTile(_ data: [String: Any]) -> [[String: Any]]? {
        var results: [[String: Any]] = []

        guard let actor = actorSeat(data, site: "ActionDiscardTile.seat") else { return nil }
        guard let tile = data["tile"] as? String, let mjaiTile = LiqiTile.mjai(fromMajsoul: tile) else {
            recordDegradedOnce(site: "ActionDiscardTile.tile", fieldId: 2,
                               reason: "打出的牌缺席或轉不出 MJAI 牌碼（tile=\(data["tile"] ?? "缺席")）→ 丟棄這一個 dahai")
            return nil
        }

        lastDiscard = (actor, mjaiTile)

        let tsumogiri = data["moqie"] as? Bool ?? false
        // W 立直（is_wliqi）同樣是立直；不確定伺服器是否兩個旗標都設，取 OR 兩種都對
        let isLiqi = (data["isLiqi"] as? Bool ?? false) || (data["isWliqi"] as? Bool ?? false)

        // 如果是立直，先發送立直事件
        if isLiqi {
            results.append([
                "type": "reach",
                "actor": actor
            ])
        }

        results.append([
            "type": "dahai",
            "actor": actor,
            "pai": mjaiTile,
            "tsumogiri": tsumogiri
        ])

        // 儲存立直接受事件
        if isLiqi {
            pendingReachAccepted = [
                "type": "reach_accepted",
                "actor": actor
            ]
        }

        return results
    }

    private func parseChiPengGang(_ data: [String: Any]) -> [String: Any]? {
        defer { lastDiscard = nil }
        guard let actor = actorSeat(data, site: "ActionChiPengGang.seat") else { return nil }
        let typeAbsent = data["type"] == nil
        guard let kind = typeAbsent ? 0 : data["type"] as? Int, (0...2).contains(kind) else {
            recordDegradedOnce(site: "ActionChiPengGang.type", fieldId: 2,
                               reason: "鳴牌種類超出範圍 → 丟棄")
            return nil
        }

        guard let meld = liveMeld(data, actor: actor, kind: kind) else {
            roundBlocked = true
            recordBlockingFault(site: "ActionChiPengGang.meld", fieldId: 3,
                                reason: "牌組或來源不符，暫停本局推薦，等待重新同步或下一局")
            return nil
        }

        if typeAbsent {
            recordDegradedOnce(site: "ActionChiPengGang.type.absent", fieldId: 2,
                               reason: "type 缺席 → 依 proto3 視為 0（chi）")
        }
        if meld.type == "pon" { ponMelds.append((actor, meld.tiles)) }
        return meld.event(fromSnapshot: false)
    }

    private func liveMeld(_ data: [String: Any], actor: Int, kind: Int) -> ValidatedMeld? {
        guard data["invalidMeld"] == nil, let raw = data["tiles"] as? [String],
              raw.count == (kind == 2 ? 4 : 3) else { return nil }
        var froms = data["froms"] as? [Int] ?? []
        if froms.count < raw.count {
            // 缺漏只可按緊鄰捨牌補齊，保留已有來源。相同牌的不同位置產生相同的消耗牌組。
            guard let lastDiscard, lastDiscard.actor != actor,
                  let called = raw.indices.first(where: { index in
                      LiqiTile.mjai(fromMajsoul: raw[index]) == lastDiscard.tile &&
                      froms.indices.allSatisfy { froms[$0] == ($0 == index ? lastDiscard.actor : actor) }
                  }) else { return nil }
            froms = raw.indices.map { $0 == called ? lastDiscard.actor : actor }
        }
        guard let meld = ValidatedMeld(["seat": actor, "type": kind, "tiles": raw, "froms": froms],
                                       players: playerCount), let called = meld.called else { return nil }
        if let lastDiscard, meld.target != lastDiscard.actor || meld.tiles[called] != lastDiscard.tile { return nil }
        return meld
    }

    private func parseAnGangAddGang(_ data: [String: Any]) -> [String: Any]? {
        guard let actor = actorSeat(data, site: "ActionAnGangAddGang.seat") else { return nil }
        guard let tile = data["tiles"] as? String, let opType = data["type"] as? Int else {
            recordDegradedOnce(site: "ActionAnGangAddGang.tiles/type", fieldId: nil,
                               reason: "暗槓／加槓缺少牌或種類（keys=\(data.keys.sorted())）→ 丟棄")
            return nil
        }

        let mjaiTile = LiqiTile.mjai(fromMajsoul: tile) ?? tile
        let baseTile = mjaiTile.replacingOccurrences(of: "r", with: "")

        switch opType {
        case 3: // Ankan
            var consumed = [String](repeating: baseTile, count: 4)
            if mjaiTile.first == "5" && !mjaiTile.hasSuffix("z") {
                consumed[0] = baseTile + "r"
            }
            return [
                "type": "ankan",
                "actor": actor,
                "consumed": consumed
            ]

        case 2: // Kakan
            let consumed = kakanConsumed(actor: actor, baseTile: baseTile, mjaiTile: mjaiTile)
            return [
                "type": "kakan",
                "actor": actor,
                "pai": mjaiTile,
                "consumed": consumed
            ]

        default:
            return nil
        }
    }

    /// 加槓的 consumed：優先取同 actor 同底牌的原碰（並移除該筆）；沒有碰紀錄
    /// （重連從局中開始），或紀錄含重複赤五（封包降級所致，實體不可能）就退回推定，假設原碰含赤五。
    private func kakanConsumed(actor: Int, baseTile: String, mjaiTile: String) -> [String] {
        if let index = ponMelds.firstIndex(where: {
            $0.actor == actor && $0.tiles.allSatisfy { $0.replacingOccurrences(of: "r", with: "") == baseTile }
        }) {
            let recorded = ponMelds.remove(at: index).tiles
            if recorded.filter({ $0.hasSuffix("r") }).count <= 1 { return recorded }
        }
        var consumed = [String](repeating: baseTile, count: 3)
        if baseTile.first == "5" && !mjaiTile.hasSuffix("r") {
            consumed[0] = baseTile + "r"
        }
        return consumed
    }

    // MARK: - Sync Game Restore

    /// 解析遊戲恢復數據（用於活動模式、斷線重連等）
    /// 重要：與 Akagi 行為一致，不發送額外的 start_game
    /// start_game 應該由 authGame 響應觸發
    private func parseSyncGameRestore(_ gameRestore: [String: Any]) -> [[String: Any]]? {
        var results: [[String: Any]] = []

        bridgeLog("[MajsoulBridge] 解析 gameRestore: \(gameRestore.keys)")

        // ⚠️ 不發送額外的 start_game！authGame 響應已經發送過 start_game。

        // 重連時 start_kyoku 只保留單一來源，避免重複 start_kyoku 破壞局狀態。
        //   - actions 含 ActionNewRound：只重放 actions，由它發 start_kyoku。
        //   - 否則（無 actions，或 actions 從局中開始）：由 snapshot 的 parseGameState
        //     發 start_kyoku，再接著重放 actions（Akagi 982ff48）。
        // kan-dora 同樣只來自一邊：snapshot 先跑會把 doras 設成完整清單，
        // 之後重放的 action 帶的 doras 不會再多於它，parseAction 不會重複補發。
        let actions = gameRestore["actions"] as? [[String: Any]] ?? []
        let hasNewRound = actions.contains { $0["name"] as? String == "ActionNewRound" }
        if gameRestore["invalidRestore"] != nil || (!hasNewRound && gameRestore["invalidSnapshot"] != nil) {
            // 不能把不完整的重連歷史貼到舊的局面，也不能繼續用斷線前的操作表。
            resetRound()
            roundBlocked = true
            recordBlockingFault(site: "GameSnapshot.restore", fieldId: 4, reason: "重連資料不完整，等待完整快照或下一局")
            if seatBinding == .bound { onBlockedRoundStart?() }
            return nil
        }
        if !hasNewRound, let gameState = gameRestore["gameState"] as? [String: Any] {
            bridgeLog("[MajsoulBridge] actions 無 ActionNewRound（\(actions.count) 個），由 snapshot 發 start_kyoku: \(gameState.keys)")
            if let events = parseGameState(gameState) {
                results.append(contentsOf: events)
            } else if seatBinding == .bound && roundBlocked {
                onBlockedRoundStart?()
            }
        }
        for action in actions {
            if let name = action["name"] as? String,
               let data = action["data"] as? [String: Any],
               let events = parseAction(name: name, data: data) {
                results.append(contentsOf: events)
            }
        }

        return results.isEmpty ? nil : results
    }

    /// 即時與快照共用牌形及來源驗證，先完整驗過再寫入碰牌記錄。
    nonisolated struct ValidatedMeld {
        let actor: Int
        let type: String
        let tiles: [String]
        let target: Int?
        let called: Int?

        init?(_ data: [String: Any], players: Int) {
            guard let actor = data["seat"] as? Int, (0..<players).contains(actor),
                  let kind = data["type"] as? Int, let raw = data["tiles"] as? [String],
                  let froms = data["froms"] as? [Int], froms.count == raw.count,
                  froms.allSatisfy({ (0..<players).contains($0) }) else { return nil }
            let tiles = raw.compactMap { LiqiTile.mjai(fromMajsoul: $0) }
            guard tiles.count == raw.count, tiles.filter({ $0.hasSuffix("r") }).count <= 1 else { return nil }
            let outside = froms.indices.filter { froms[$0] != actor }
            let bases = tiles.map { $0.replacingOccurrences(of: "r", with: "") }
            // 對照 ActionChiPengGang／ActionAnGangAddGang 的代碼，並用整組牌和來源交叉驗證。
            switch (kind, tiles.count, outside.count) {
            case (0, 3, 1):
                let ranks = bases.compactMap { $0.first?.wholeNumberValue }.sorted()
                guard players == 4, froms[outside[0]] == (actor + 3) % 4,
                      Set(bases.map { $0.last }).count == 1, ranks.count == 3,
                      ranks[0] + 1 == ranks[1], ranks[1] + 1 == ranks[2] else { return nil }
                type = "chi"
            case (1, 3, 1) where Set(bases).count == 1: type = "pon"
            case (2, 4, 1) where Set(bases).count == 1: type = "daiminkan"
            case (3, 4, 0) where Set(bases).count == 1: type = "ankan"
            default: return nil
            }
            self.actor = actor
            self.tiles = tiles
            called = outside.first
            target = outside.first.map { froms[$0] }
        }

        var consumed: [String] { tiles.indices.filter { $0 != called }.map { tiles[$0] } }

        func event(fromSnapshot: Bool) -> [String: Any] {
            var result: [String: Any] = ["type": type, "actor": actor, "consumed": consumed]
            if fromSnapshot { result[MJAIEventKey.fromSnapshot] = true }
            if let called, let target {
                result["pai"] = tiles[called]
                result["target"] = target
            }
            return result
        }
    }

    private func parseGameState(_ gameState: [String: Any]) -> [[String: Any]]? {
        resetRound()
        let chang = gameState["chang"] as? Int ?? 0
        let ju = gameState["ju"] as? Int ?? 0
        guard acceptKyokuRange(chang: chang, ju: ju, fromSnapshot: true) else { return nil }
        let myTiles = gameState["tiles"] as? [String] ?? []
        let doraList = gameState["doras"] as? [String]
        let raw = gameState["mings"] as? [[String: Any]] ?? []
        let melds = raw.compactMap { ValidatedMeld($0, players: playerCount) }
        let byActor = Dictionary(grouping: melds, by: \.actor)
        let own = byActor[seat] ?? []
        let standing = 13 - 3 * own.count
        let turn = gameState["indexPlayer"] as? Int ?? 0
        let known = myTiles.compactMap { LiqiTile.mjai(fromMajsoul: $0) } + melds.flatMap(\.tiles)
        let counts = Dictionary(grouping: known) { $0.replacingOccurrences(of: "r", with: "") }
        guard gameState["invalidMeld"] == nil, melds.count == raw.count,
              byActor.values.allSatisfy({ $0.count <= 4 }),
              melds.isEmpty || counts.values.allSatisfy({ $0.count <= 4 })
        else {
            roundBlocked = true
            recordBlockingFault(site: "GameSnapshot.players.mings", fieldId: 9,
                                reason: "快照副露的牌組、牌數或來源不一致，無法還原這一局")
            return nil
        }
        // 11/8/5/2 張可能是吃碰後待打，不能把末張當摸牌，否則會消掉食替限制。
        // 留在手牌中，直到真正的捨牌才扣除。沒有吃碰時仍可保留已知的摸牌。
        let extra = myTiles.count == standing + 1 && (own.isEmpty || turn == seat)
        let afterCall = extra && own.contains { $0.type == "chi" || $0.type == "pon" }
        let hasDraw = extra && !afterCall
        let hand = hasDraw ? Array(myTiles.dropLast()) : myTiles
        let drawn = hasDraw ? myTiles.last.flatMap { LiqiTile.mjai(fromMajsoul: $0) } : nil
        guard var opening = makeStartKyoku(fromSnapshot: true, chang: chang, ju: ju,
                                           honba: gameState["ben"] as? Int ?? 0,
                                           kyotaku: gameState["liqibang"] as? Int ?? 0,
                                           rawScores: gameState["scores"], hand: hand,
                                           validHandSize: { size in
                                               gameState["invalidHand"] == nil && (!hasDraw || drawn != nil)
                                                   && (melds.isEmpty ? (1...13).contains(size)
                                                       : size == standing + (afterCall ? 1 : 0))
                                           },
                                           doraMarker: doraList?.first.flatMap { LiqiTile.mjai(fromMajsoul: $0) } ?? "?")
        else { return nil }
        var history = gameState
        history["indexPlayer"] = turn
        history["zhenting"] = gameState["zhenting"] as? Bool ?? false
        if is3P, let rivers = history["rivers"] as? [[String]], rivers.count == 4, rivers[3].isEmpty {
            history["rivers"] = Array(rivers.prefix(3))
        }
        guard gameState["invalidHistory"] == nil,
              let snapshot = RoundSnapshot(history, players: playerCount) else {
            roundBlocked = true
            recordBlockingFault(site: "GameSnapshot.history", fieldId: 9,
                                reason: "快照的座位、剩餘牌數、振聽或牌河無效")
            return nil
        }
        kanDoras = KanDoras(opening: doraList ?? [])
        opening[MJAIEventKey.fromSnapshot] = true
        opening[MJAIEventKey.snapshotState] = snapshot.dictionary
        if !melds.isEmpty {
            // 三麻套件只提供逐筆 feed，先還回消耗牌讓套件逐組扣除。
            opening[MJAIEventKey.snapshotConsumed] = own.flatMap(\.consumed)
        }
        var results = [opening]
        for meld in melds {
            if meld.type == "pon" { ponMelds.append((meld.actor, meld.tiles)) }
            results.append(meld.event(fromSnapshot: true))
        }
        for extraDora in doraList?.dropFirst() ?? [] {
            if let tile = LiqiTile.mjai(fromMajsoul: extraDora) {
                results.append(["type": "dora", "dora_marker": tile, MJAIEventKey.fromSnapshot: true])
            }
        }
        if let drawn {
            results.append(["type": "tsumo", "actor": seat, "pai": drawn, MJAIEventKey.fromSnapshot: true])
        }
        return results
    }
}
