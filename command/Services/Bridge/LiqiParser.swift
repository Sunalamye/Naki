//
//  LiqiParser.swift
//  Naki
//
//  Created by Suoie on 2025/11/30.
//  雀魂 Protobuf 消息解析器 - 純 Swift 實現
//

import Foundation

// 使用 LogManager 的 liqiLog 函數
//
// wire 格式（varint / protobuf block / envelope）在 `LiqiEnvelope.swift`；
// 本檔只負責「這則訊息在說什麼」——欄位語意與 liqi.json 的對照。

// MARK: - Credential Methods

/// 會帶密碼／token／驗證碼的方法：payload 只記長度，不落 hex 與字串值
/// （`verfifyCodeForSecure` 是雀魂原本的拼字；誤傷只是少記 payload，可接受）
nonisolated enum LiqiCredentialMethods {
    private static let markers = ["ogin", "uth", "oken", "Beat", "assword", "ignup", "bind",
                                  "erify", "erfify", "ecure", "Code"]

    static func matches(_ method: String) -> Bool {
        markers.contains { method.contains($0) }
    }
}

// MARK: - XOR Decode Keys

/// 雀魂 XOR 解碼密鑰
private let xorKeys: [UInt8] = [0x84, 0x5e, 0x4e, 0x42, 0x39, 0xa2, 0x1f, 0x60, 0x1c]

/// bytes 的 hex 前綴（診斷用）。
///
/// **一律寫在 log 呼叫的括號裡面**：`liqiLog` 收 `@autoclosure`，trace 關掉時
/// 這個函式根本不會被呼叫。寫在呼叫之前先算好就沒有這個保護——
/// 每個 ActionPrototype 都會白做兩次 30 byte 的 `String(format:)` 迴圈。
func liqiHexPreview(_ data: Data, limit: Int = 30, separator: String = " ") -> String {
    let head = data.prefix(limit).map { String(format: "%02x", $0) }.joined(separator: separator)
    return data.count > limit ? head + "…" : head
}

/// XOR 解碼函數（用於解碼 action data）
func liqiDecode(_ data: Data) -> Data {
    var result = [UInt8](data)
    let len = result.count

    // 調試：顯示原始數據（trace 關掉時不會格式化）
    liqiLog("[XOR] Input (\(len) bytes): \(liqiHexPreview(data))")

    for i in 0..<len {
        let u = (23 ^ len) + 5 * i + Int(xorKeys[i % xorKeys.count])
        result[i] ^= UInt8(u & 0xFF)
    }

    // 調試：顯示解碼後數據
    liqiLog("[XOR] Output (\(len) bytes): \(liqiHexPreview(Data(result)))")

    return Data(result)
}

// MARK: - Liqi Parser

/// 雀魂協議解析器
///
/// ## 失敗不偽裝成資料
///
/// 解不開的欄位一律**不寫進結果**，同時往 `faults` 記一筆帶上下文的
/// `LiqiParseFault`（解析點、liqi.json 欄位編號、bytes 長度、原因）。
/// 呼叫端（`MajsoulBridge`）看得到「這個 key 不存在」，也拿得到「為什麼不存在」，
/// 才有辦法決定要 log 跳過還是讓整局停下來。預設值一律不再產生。
///
/// 欄位編號一律來自 `docs/protocol/liqi.json`（見各 case 的註解），不憑記憶。
class LiqiParser {

    /// msgId → 方法名。**全 Swift 只有這一份。**
    ///
    /// RESPONSE 的 envelope 不帶方法名，只能靠 msgId 對回當初的 REQUEST。
    /// 送出面的 frame 會經過 JS 的 `ws.send` hook 回到 `MajsoulBridge.observeOutgoing`，
    /// 所以遊戲自己送的與 Naki 自己送的（`LiqiMsgIdAllocator` 配發、含插件）都會登記在這裡；
    /// `LiqiResponseStore` 拿得到方法名正是因為如此。
    /// REQUEST 依「連線＋msgId」登記：RESPONSE 只會回到送出它的那條連線。不分連線時，
    /// 另一條連線同 msgId 的本地回應（插件送出守衛）會消耗掉這條的登記（docs/archive/plan/plugin-v2-b2.md §1.3）。
    private struct PendingKey: Hashable { let socketId: Int; let msgId: Int }
    private struct PendingRequest {
        let method: String
        let gameUUID: String?
        let matchID: UUID?
        let passSequence: UInt64?
    }
    // 回覆沒有方法名。重號和已失效的同步只保留待排空筆數，
    // 不保留可被下一手誤用的座位、牌局或操作授權。
    private enum PendingReply {
        case request(PendingRequest)
        case draining(Int)
    }
    private(set) var acceptedPass: UInt64?
    private var pendingRequests: [PendingKey: PendingReply] = [:]

    /// 僅供橋接器比對本次 authGame 回覆。不把對局識別碼加進回覆、MJAI 或錄影。
    private(set) var matchedGameUUID: String?

    /// 自上次 `reset()` 起，所有雀魂 socket 配不到 request 的 RESPONSE 累計。
    private(set) var unmatchedResponseCount = 0

    /// **這一次 `parse(_:)` 期間**累積的解析失敗。
    ///
    /// 刻意不直接寫進 `LiqiParseFaultState.shared`：解析器不知道少了某個欄位
    /// 會不會讓整局不工作，那是呼叫端的判斷。呼叫端 `parse` 完把這裡讀走
    /// （`MajsoulBridge.drainParserFaults`），決定升級成 blocking 或維持 degraded。
    private(set) var faults: [LiqiParseFault] = []

    /// `@MainActor` 隔離的 class 在 NakiTests host 釋放會 SIGABRT（見 CLAUDE.md「專案結構的坑」）
    nonisolated deinit { }

    /// 重置解析器狀態
    func reset() {
        pendingRequests.removeAll()
        ObservedMatchSids.shared.cancelAwaitingGameKind()
        matchedGameUUID = nil
        acceptedPass = nil
        unmatchedResponseCount = 0
        faults.removeAll()
        lastEnvelopeFailure = nil
    }

    /// 記一筆解析失敗（嚴重度先一律 degraded，由呼叫端升級）
    private func recordFault(site: String,
                             fieldId: Int? = nil,
                             byteCount: Int,
                             reason: String) {
        let fault = LiqiParseFault(site: site,
                                   fieldId: fieldId,
                                   byteCount: byteCount,
                                   reason: reason)
        faults.append(fault)
        liqiLog("[LiqiParser] ⚠️ 解析失敗 \(fault.text)")
    }

    /// bytes 的 hex 前綴（失敗訊息用；沒有這個就只知道「失敗」不知道「失敗在什麼上面」）
    private func hexPreview(_ data: Data, limit: Int = 16) -> String {
        liqiHexPreview(data, limit: limit, separator: "")
    }

    /// 最近一次 `parse` 解不開 envelope 的原因（帶得出 bytes 長度與訊息類型）。
    ///
    /// 存下來是為了讓呼叫端**不必再解一次**就寫得出診斷 log。
    private(set) var lastEnvelopeFailure: LiqiEnvelopeDecodeFailure?

    /// 解析雀魂消息
    /// - Parameter data: 原始二進制消息
    /// - Returns: 解析後的消息字典，包含 type, method, data 等字段
    func parse(_ data: Data, socketId: Int = 0, offer: LiqiOperationSnapshot? = nil) -> [String: Any]? {
        // 每則訊息各自結帳：呼叫端讀到的 faults 只屬於剛剛那一則
        matchedGameUUID = nil
        acceptedPass = nil
        faults.removeAll()
        lastEnvelopeFailure = nil

        // envelope 的形狀只有 `LiqiEnvelope` 知道（編碼端走同一份定義）
        let envelope: LiqiEnvelope
        switch LiqiEnvelope.decode(data) {
        case .success(let decoded):
            envelope = decoded
        case .failure(let failure):
            lastEnvelopeFailure = failure
            liqiLog("[LiqiParser] envelope 解不開：\(failure)｜preview: \(liqiHexPreview(data, limit: 20))")
            return nil
        }

        liqiLog("[LiqiParser] Message type: \(envelope.type), size: \(data.count)")

        switch envelope.type {
        case .notify:
            return parseNotify(method: envelope.method ?? "", payload: envelope.payload)

        case .request:
            return parseRequest(msgId: Int(envelope.msgId ?? 0),
                                method: envelope.method ?? "",
                                payload: envelope.payload,
                                socketId: socketId, offer: offer)

        case .response:
            return parseResponse(msgId: Int(envelope.msgId ?? 0), payload: envelope.payload, socketId: socketId)
        }
    }

    // MARK: - Private Methods

    private func parseNotify(method: String, payload: Data) -> [String: Any]? {
        liqiLog("[LiqiParser] parseNotify method: \(method)，payload \(payload.count) bytes")

        // 解析內部數據
        var result: [String: Any] = [
            "id": -1,
            "type": "notify",
            "method": method
        ]

        // 嘗試解析內部 protobuf
        if let parsedData = parseInnerMessage(methodName: method, data: payload) {
            result["data"] = parsedData
        } else {
            // 返回原始數據
            result["rawData"] = payload.base64EncodedString()
        }

        return result
    }

    /// 這筆請求是不是 Naki（自送或插件注入）發的，而非遊戲自己。自送以 (連線, msgId) 登記判斷（D22）；
    /// 插件號段 Swift 沒有登記可查，仍整段排除：寧可少學一次遊戲的 sid，也不學插件猜的值。
    nonisolated static func isNakiSent(msgId: Int, socketId: Int) -> Bool {
        guard let id = UInt16(exactly: msgId) else { return false }
        return LiqiMsgIdAllocator.shared.isIssued(id, socketId: socketId)
            || (LiqiMsgIdAllocator.pluginRangeStart...LiqiMsgIdAllocator.pluginRangeEnd).contains(id)
    }

    // Bind the client's manual pass to the offer at request time. Naki's own
    // senders bind their attempt before dispatch and process their own reply.
    private func passSequence(_ offer: LiqiOperationSnapshot?, method: String, payload: Data,
                              msgId: Int, socketId: Int) -> UInt64? {
        guard let offer, method == offer.passChannel.method,
              !Self.isNakiSent(msgId: msgId, socketId: socketId),
              offer.permitsManualAction(LiqiRequestBuilder.cancel(channel: offer.passChannel)) else { return nil }
        let cancelField = offer.passChannel == .chiPengGang ? 3 : 4
        var valid = true
        let fields = decodeProtobufBlocks(payload, keepFixed: true) { _ in valid = false }
        let flags = fields.filter { $0.fieldId == cancelField }
        let types = fields.filter { $0.fieldId == 1 }
        guard valid, flags.count == 1, let flag = flags.first, flag.wireType == 0,
              parseVarint(flag.data, offset: 0)?.value == 1, types.count <= 1,
              types.allSatisfy({ $0.wireType == 0 && parseVarint($0.data, offset: 0)?.value == 0 })
        else { return nil }
        return offer.sequence
    }

    private func parseRequest(msgId: Int, method: String, payload: Data, socketId: Int,
                              offer: LiqiOperationSnapshot?) -> [String: Any]? {
        liqiLog("[LiqiParser] parseRequest msgId=\(msgId), method: \(method)")

        let key = PendingKey(socketId: socketId, msgId: msgId)
        // 請求有方法名。即使回覆會撞號，仍能辨認客戶端實際選的場次、
        // 取消排隊與進房。自送登記在回應時可能已被領走，須在這裡檢查。
        var matchID: UUID?
        if method == LiqiSideEffectMethods.matchStart,
           !(Int(LiqiMsgIdAllocator.pluginRangeStart)...Int(LiqiMsgIdAllocator.pluginRangeEnd)).contains(msgId) {
            matchID = ObservedMatchSids.shared.record(
                sid: parseStringField(payload, field: 1) ?? "",
                clientVersionString: parseStringField(payload, field: 2) ?? "",
                socketId: socketId, fromNaki: Self.isNakiSent(msgId: msgId, socketId: socketId))
        }
        if LiqiSideEffectMethods.matchCancel.contains(method) || LiqiSideEffectMethods.roomEntry.contains(method) {
            ObservedMatchSids.shared.cancelAwaitingGameKind()
        }

        var result: [String: Any] = [
            "id": msgId,
            "type": "request",
            "method": method
        ]

        let parsedData = parseInnerMessage(methodName: method, data: payload)
        result["data"] = parsedData
        if let pending = pendingRequests[key] {
            // 不得用無法歸屬的回覆，替任一筆請求推定三麻或四麻。
            switch pending {
            case .request(let previous):
                if let id = previous.matchID { ObservedMatchSids.shared.matchReplied(id, accepted: false) }
                pendingRequests[key] = .draining(2)
            case .draining(let remaining):
                pendingRequests[key] = .draining(remaining + 1)
            }
            if let id = matchID { ObservedMatchSids.shared.matchReplied(id, accepted: false) }
            return result
        }
        let uuid = method == LiqiSideEffectMethods.authGame ? parsedData?["gameUuid"] as? String : nil
        let pass = passSequence(offer, method: method, payload: payload, msgId: msgId, socketId: socketId)
        pendingRequests[key] = .request(PendingRequest(method: method, gameUUID: uuid, matchID: matchID, passSequence: pass))
        return result
    }

    private func parseResponse(msgId: Int, payload: Data, socketId: Int) -> [String: Any]? {
        liqiLog("[LiqiParser] parseResponse socket=\(socketId) msgId=\(msgId), pending=\(pendingRequests.keys.map { "\($0.socketId):\($0.msgId)" }.sorted())")

        // RESPONSE 的 envelope 不帶方法名，只能靠 msgId 對回 REQUEST；對不上就沒得解。
        let key = PendingKey(socketId: socketId, msgId: msgId)
        guard let pending = pendingRequests.removeValue(forKey: key) else {
            liqiLog("[LiqiParser] parseResponse: no pending request for msgId=\(msgId)"
                    + "，payload \(payload.count) bytes")
            // 重連後在途的回應可能成串到達：info 只報首次與 2 的冪次，fault 只記首次，避免洗版 /logs 與 recent
            unmatchedResponseCount += 1
            let count = unmatchedResponseCount
            if count & (count - 1) == 0 {
                liqiLog("[LiqiParser] RESPONSE 配不到 request：msgId=\(msgId)，自上次 reset 起所有雀魂 socket 累計 \(count) 次", level: .info)
            }
            if count == 1 {
                recordFault(site: "LiqiParser.unmatchedResponse",
                            byteCount: payload.count,
                            reason: "RESPONSE msgId=\(msgId) 沒有對應的 REQUEST → 這則回應不解析")
            }
            return nil
        }

        let request: PendingRequest
        switch pending {
        case .draining(let remaining):
            if remaining > 1 { pendingRequests[key] = .draining(remaining - 1) }
            return nil
        case .request(let active):
            request = active
        }

        let methodName = request.method
        matchedGameUUID = request.gameUUID
        var result: [String: Any] = [
            "id": msgId,
            "socketId": socketId,
            "type": "response",
            "method": methodName
        ]

        if let parsedData = parseInnerMessage(methodName: methodName, data: payload, isResponse: true) {
            result["data"] = parsedData
        }

        if request.matchID != nil || request.passSequence != nil {
            let record = LiqiResponseRecord(msgId: msgId, method: methodName,
                                            fields: result["data"] as? [String: Any] ?? [:], receivedAt: Date())
            if let id = request.matchID {
                ObservedMatchSids.shared.matchReplied(id, accepted: !record.hasError)
            }
            if !record.hasError { acceptedPass = request.passSequence }
        }

        return result
    }

    /// 取出某個 field 的字串值（proto3 `string` 是 wire type 2）
    ///
    /// 只取第一個符合的 block：`match_sid`／`client_version_string` 都是 singular，
    /// 重複出現代表對方送了不該送的東西，取第一個比合併起來更接近原意。
    private func parseStringField(_ data: Data, field: Int) -> String? {
        parseProtobufBlocks(data)
            .first { $0.fieldId == field && $0.wireType == 2 }?
            .stringValue
    }

    /// 解析內部消息（根據方法名）
    private func parseInnerMessage(methodName: String, data: Data, isResponse: Bool = false) -> [String: Any]? {
        // 調試：顯示內部消息原始數據
        liqiLog("[LiqiParser] parseInnerMessage: method=\(methodName), dataSize=\(data.count)")
        // 登入類訊息的 payload 帶 access_token／oauth code：trace 只記 method 與長度，
        // 不落 hex 與字串值（liqi.log 會被用戶貼去回報問題）。REQUEST 與其 RESPONSE 同一個 method 名。
        let isCredential = LiqiCredentialMethods.matches(methodName)
        var complete = true
        let innerBlocks = decodeProtobufBlocks(data, keepFixed: isResponse) { detail in
            complete = false
            liqiLog(detail)
        }
        if isResponse && !complete { return ["invalidError": true] }
        if !isCredential {
            liqiLog("[LiqiParser] parseInnerMessage raw: \(liqiHexPreview(data, limit: 80))")
        }
        liqiLog("[LiqiParser] parseInnerMessage: \(innerBlocks.count) inner blocks")

        // 顯示每個內部塊。
        //
        // 這整個迴圈**只為了寫 log 而存在**：每個 block 兩行、`stringValue` 還會多做一次
        // UTF-8 解碼。trace 關掉時連迴圈都不該進去——`@autoclosure` 只擋得住單一行訊息，
        // 擋不住「跑一圈迴圈」。一局 liqi.log 191KB 裡絕大多數就是這裡產生的。
        if isTraceLogging {
            for (i, block) in innerBlocks.enumerated() {
                liqiLog("[LiqiParser] innerBlock[\(i)]: fieldId=\(block.fieldId), wireType=\(block.wireType), size=\(block.data.count)")
                if block.wireType == 2 && !isCredential {
                    if let str = block.stringValue, str.count < 50 {
                        liqiLog("[LiqiParser] innerBlock[\(i)] string: \(str)")
                    } else {
                        liqiLog("[LiqiParser] innerBlock[\(i)] bytes: \(liqiHexPreview(block.data, limit: 40))")
                    }
                }
            }
        }

        // 根據消息類型進行特定解析
        if methodName == LiqiSideEffectMethods.actionPrototype {
            // Notify/request/response 路徑的 ActionPrototype 來自 WebSocket，需要 XOR 解碼
            return parseActionPrototype(innerBlocks, xorDecode: true)
        }

        if methodName == LiqiSideEffectMethods.authGame {
            if isResponse {
                return parseAuthGameResponse(innerBlocks)
            } else {
                return parseAuthGameRequest(innerBlocks)
            }
        }

        if isResponse && LiqiSideEffectMethods.gameSync.contains(methodName) {
            return parseSyncGame(innerBlocks)
        }

        // 只有 ResLogin 形狀（liqi.json responseType == ResLogin）才有 account_id
        if LiqiSideEffectMethods.loginResponses.contains(methodName) && isResponse {
            return parseLoginResponse(innerBlocks)
        }

        // ResOauth2Auth 只有 error 與 access_token：token 不進 parsed dict，也不得被當成 account_id
        if methodName == LiqiSideEffectMethods.oauth2Auth && isResponse {
            return [:]
        }

        // 通用回應的 Error 一定是子訊息。固定寬度、重複欄位都不是空的 Error，
        // 也不能讓通用字串猜測把一段剛好是 ASCII 的子訊息當作 base64。
        var result = blocksToDict(innerBlocks)
        if isResponse {
            let number = LiqiResponseRecord.errorFieldNumbers[methodName] ?? 1
            let errors = innerBlocks.filter { $0.fieldId == number }
            if let first = errors.first {
                if errors.count == 1 && first.wireType == 2 {
                    result["field\(number)"] = first.data.base64EncodedString()
                } else {
                    result["invalidError"] = true
                }
            }
        }
        return result
    }

    /// 解析 ActionPrototype 消息
    /// - Parameter xorDecode: 是否需要 XOR 解碼。**契約：所有 caller 必須顯式傳入，不提供 default 值**，
    ///   以防未來新增 caller 忘記指定 flag 而導致靜默的雙重解碼 / 未解碼。
    ///   - Notify/request/response 訊息的 ActionPrototype 需要 XOR 解碼 (true)
    ///   - SyncGame/GameRestore 的 actions 已解碼，不可再次 XOR (false)
    private func parseActionPrototype(_ blocks: [ProtobufBlock], xorDecode: Bool) -> [String: Any]? {
        var result: [String: Any] = [:]
        var actionName: String = ""
        var actionData: Data? = nil

        liqiLog("[LiqiParser] parseActionPrototype: \(blocks.count) blocks, xorDecode=\(xorDecode)")

        // 欄位編號依 docs/protocol/liqi.json 的 `.lq.ActionPrototype`：
        // - field 1: step (uint32)
        // - field 2: name (string) - e.g., "ActionDealTile"
        // - field 3: data (bytes) - 可能需要 XOR 解碼（取決於來源）
        for block in blocks {
            liqiLog("[LiqiParser] ActionPrototype field \(block.fieldId), wireType \(block.wireType), size \(block.data.count)")

            switch block.fieldId {
            case 1: // step
                if let (value, _) = parseVarint(block.data, offset: 0) {
                    result["step"] = value
                    liqiLog("[LiqiParser] ActionPrototype step: \(value)")
                }

            case 2: // name
                if let str = block.stringValue {
                    if !xorDecode && (block.wireType != 2 || !actionName.isEmpty || str.isEmpty) { return nil }
                    actionName = str
                    result["name"] = str
                    liqiLog("[LiqiParser] ActionPrototype name: \(str)")
                } else {
                    recordFault(site: "ActionPrototype.name",
                                fieldId: 2,
                                byteCount: block.data.count,
                                reason: "name 不是合法 UTF-8：\(hexPreview(block.data))")
                    if !xorDecode { return nil }
                }

            case 3: // data
                if !xorDecode && (block.wireType != 2 || actionData != nil) { return nil }
                actionData = block.data
                liqiLog("[LiqiParser] ActionPrototype data (raw): \(liqiHexPreview(block.data, limit: 40))")

            default:
                // 其他欄位只記錄。**不再拿它頂替 field 3**——
                // 舊版「找不到 data 就抓任何一個 wireType 2 的 block 當 data」，
                // schema 一改（多一個字串欄位）就會安靜地把別的東西 XOR 解碼後
                // 當成動作內容餵給 Bot，而 log 裡看起來一切正常。
                if block.wireType == 2 {
                    liqiLog("[LiqiParser] ActionPrototype 未知欄位 \(block.fieldId): "
                            + "\(liqiHexPreview(block.data, limit: 40))")
                }
            }
        }

        // name 是 `parseActionData` 的分派依據，沒有它整則動作無法解讀 → 顯式失敗
        guard !actionName.isEmpty else {
            recordFault(site: "ActionPrototype.name",
                        fieldId: 2,
                        byteCount: 0,
                        reason: "缺少 name 欄位，無法判斷這是哪一種動作（blocks=\(blocks.count)）")
            return nil
        }

        // data 缺席與 data 為空是兩件事：前者是 schema 對不上（顯式失敗），
        // 後者是伺服器真的沒帶內容（合法，交給呼叫端處理空 dict）。
        guard let data = actionData else {
            recordFault(site: "ActionPrototype.data",
                        fieldId: 3,
                        byteCount: 0,
                        reason: "'\(actionName)' 沒有 field 3（blocks=\(blocks.count)）")
            return nil
        }

        liqiLog("[LiqiParser] ActionPrototype: name='\(actionName)', data size=\(data.count) bytes")

        if data.isEmpty {
            liqiLog("[LiqiParser] WARNING: ActionPrototype '\(actionName)' has empty data!")
            result["data"] = [String: Any]()
            return result
        }

        // 根據 xorDecode 參數決定是否進行 XOR 解碼
        let decodedData: Data
        if xorDecode {
            decodedData = liqiDecode(data)
            liqiLog("[LiqiParser] ActionPrototype '\(actionName)' XOR decoded: "
                    + "\(liqiHexPreview(decodedData, limit: 50))")
        } else {
            decodedData = data
            liqiLog("[LiqiParser] ActionPrototype '\(actionName)' raw (no XOR): "
                    + "\(liqiHexPreview(decodedData, limit: 50))")
        }

        let settlement = actionName == "ActionHule" || actionName == "ActionLiuJu"
        var complete = true
        let actionBlocks = decodeProtobufBlocks(decodedData, keepFixed: settlement) { issue in
            liqiLog(issue)
            complete = false
        }
        // 同步重播缺一段就不能套用前半段。即時結算仍要通知局末。
        if !xorDecode && !complete { return nil }
        if settlement && !complete {
            // 仍然結束本局，但不能拿截斷的資料確認本人的動作。
            recordFault(site: "ActionPrototype.data", fieldId: 3, byteCount: data.count, reason: "結算資料不完整")
            result["data"] = [String: Any]()
            return result
        }
        liqiLog("[LiqiParser] ActionPrototype parsed \(actionBlocks.count) action blocks")

        result["data"] = parseActionData(name: actionName, blocks: actionBlocks)
        return result
    }

    /// 解析具體的 Action 數據
    private func parseActionData(name: String, blocks: [ProtobufBlock]) -> [String: Any] {
        var result: [String: Any] = [:]

        switch name {
        case "ActionNewRound":
            result = parseActionNewRound(blocks)
        case "ActionDealTile":
            result = parseActionDealTile(blocks)
        case "ActionDiscardTile":
            result = parseActionDiscardTile(blocks)
        case "ActionChiPengGang":
            result = parseActionChiPengGang(blocks)
        case "ActionAnGangAddGang":
            result = parseActionAnGangAddGang(blocks)
        case "ActionHule":
            result = parseActionHule(blocks)
        case "ActionNoTile":
            result["type"] = "no_tile"
        case "ActionLiuJu":
            result["type"] = "liu_ju"
            // 只有九種九牌有宣告者。四風連打等也可能明寫 seat=0。
            guard settlementValue(blocks, field: 1) == 1 else { break }
            let tiles = blocks.filter { $0.fieldId == 4 }
            let hasHand = !tiles.isEmpty && tiles.allSatisfy(isSettlementTile)
            if let seat = settlementValue(blocks, field: 3, defaultValue: hasHand ? 0 : nil),
               (0...3).contains(seat) {
                result["seat"] = seat
            }
        case "ActionBaBei":
            result = parseActionBaBei(blocks)
        default:
            result = blocksToDict(blocks)
        }

        return result
    }

    // MARK: - Action Parsers

    /// 欄位編號依 `docs/protocol/liqi.json` 的 `.lq.ActionNewRound`
    /// （1=chang, 2=ju, 3=ben, 4=tiles, 5=dora, 6=scores, 7=operation, 8=liqibang,
    ///  11=al, 12=md5, 13=left_tile_count, 14=doras）。
    private func parseActionNewRound(_ blocks: [ProtobufBlock]) -> [String: Any] {
        var result: [String: Any] = [:]
        var tiles: [String] = []  // 累積所有手牌
        var scores: [Int] = []    // field 6 可能是 packed，也可能逐筆出現
        var scoresFailed = false

        liqiLog("[LiqiParser] parseActionNewRound: \(blocks.count) blocks")

        for block in blocks {
            switch block.fieldId {
            case 1: // chang (場)；缺席 = 0（proto3 預設值不上線），由呼叫端補
                result["chang"] = varintOrInvalid(block, site: "ActionNewRound.chang", fieldId: 1)
            case 2: // ju (局)
                result["ju"] = varintOrInvalid(block, site: "ActionNewRound.ju", fieldId: 2)
            case 3: // ben (本場)
                if let (v, _) = parseVarint(block.data, offset: 0) { result["ben"] = v }
            case 4: // tiles (手牌) - repeated string，每個 block 都是一張牌
                if let tile = block.stringValue {
                    tiles.append(tile)
                }
            case 5: // dora（單數，與 field 14 的 doras 分開存，由呼叫端決定以誰為準）
                if let tile = block.stringValue { result["dora"] = tile }
            case 6: // scores（liqi.json：`repeated int32`）
                // 調試: 打印原始數據
                liqiLog("[LiqiParser] NewRound field 6 (scores) raw bytes: "
                        + "\(liqiHexPreview(block.data, limit: block.data.count))")
                liqiLog("[LiqiParser] NewRound field 6 wireType: \(block.wireType), size: \(block.data.count)")

                // packed（wireType 2）與逐筆（wireType 0）兩種編碼都收；
                // 解不開就標記失敗、**不寫 scores**。
                // 舊版在這裡回 [25000, 25000, 25000, 25000]，於是「起手就是 25000」
                // 與「這段 bytes 解不開」在呼叫端長得一模一樣。
                if let parsed = parseRepeatedVarintField(block,
                                                         site: "ActionNewRound.scores",
                                                         fieldId: 6,
                                                         signed: true) {
                    scores.append(contentsOf: parsed)
                } else {
                    scoresFailed = true
                }
            // 依 liqi.json 的 ActionNewRound：7=operation、8=liqibang。
            // 舊版把 7 當 liqibang 用 varint 硬解 operation 的訊息位元組 → kyotaku 是垃圾值，
            // 且開局第一巡的可用操作（親家打牌／天和）永遠拿不到。
            case 7: // operation (OptionalOperationList)
                // 帶上原始長度：莊家第一打拿不到 oplist 時，要能分辨
                // 「blob 本身是空的（伺服器沒給）」與「blob 有內容但解錯」。
                // 只看解析結果都是 seat=-1/list=0，兩者無法區分。
                var op = parseOperation(block.data)
                op["_rawBytes"] = block.data.count
                op["_rawHex"] = block.data.prefix(24).map { String(format: "%02x", $0) }.joined()
                result["operation"] = op
            case 8: // liqibang (立直棒)
                if let (v, _) = parseVarint(block.data, offset: 0) { result["liqibang"] = v }
            case 11: // al (是否有操作)
                if let (v, _) = parseVarint(block.data, offset: 0) { result["al"] = v != 0 }
            case 12: // md5
                if let md5 = block.stringValue { result["md5"] = md5 }
            case 13: // left_tile_count
                if let (v, _) = parseVarint(block.data, offset: 0) { result["leftTileCount"] = v }
            case 14: // doras (repeated)
                appendDora(block, to: &result)
            default:
                break
            }
        }

        // 設置累積的手牌
        result["tiles"] = tiles

        // 有一個 block 解不開就整個 scores 不給：半份分數比沒有分數更難查。
        if !scoresFailed && !scores.isEmpty {
            result["scores"] = scores
            liqiLog("[LiqiParser] NewRound scores parsed: \(scores)")
        }

        liqiLog("[LiqiParser] NewRound tiles=\(tiles.count): \(tiles)")
        liqiLog("[LiqiParser] NewRound result: \(result)")
        return result
    }

    private func parseActionDealTile(_ blocks: [ProtobufBlock]) -> [String: Any] {
        var result: [String: Any] = [:]

        liqiLog("[LiqiParser] parseActionDealTile: \(blocks.count) blocks")

        for block in blocks {
            liqiLog("[LiqiParser] DealTile field \(block.fieldId), wireType \(block.wireType), size \(block.data.count)")

            switch block.fieldId {
            case 1: // seat
                result["seat"] = varintOrInvalid(block, site: "ActionDealTile.seat", fieldId: 1)
            case 2: // tile
                if let tile = block.stringValue {
                    result["tile"] = tile
                    liqiLog("[LiqiParser] DealTile tile: \(tile)")
                } else {
                    // 顯示原始數據用於調試
                    liqiLog("[LiqiParser] DealTile tile field not a valid string, raw: "
                            + "\(liqiHexPreview(block.data, limit: 20))")
                }
            case 3: // left_tile_count
                if let (v, _) = parseVarint(block.data, offset: 0) {
                    result["leftTileCount"] = v
                    liqiLog("[LiqiParser] DealTile leftTileCount: \(v)")
                }
            // 欄位編號依 docs/protocol/liqi.json 的 ActionDealTile（唯一事實來源）。
            // 舊版把 operation 當 field 11、doras 當 field 8，是 Laya 時代的猜測，
            // 結果 oplist 永遠是空的 → 自動打牌無從判斷是否輪到自己。
            case 4: // operation (OptionalOperationList)
                result["operation"] = parseOperation(block.data)
                liqiLog("[LiqiParser] DealTile has operation data")
            case 5: // liqi (LiQiSuccess)
                result["liqi"] = parseProtobufBlocks(block.data).count > 0
            case 6: // doras (repeated string)
                appendDora(block, to: &result)
            case 7: // zhenting (bool)
                if let (v, _) = parseVarint(block.data, offset: 0) { result["zhenting"] = v != 0 }
            default:
                // 記錄未知字段
                liqiLog("[LiqiParser] DealTile unknown field \(block.fieldId): "
                        + "\(liqiHexPreview(block.data, limit: 20))")
            }
        }

        liqiLog("[LiqiParser] DealTile result: \(result)")
        return result
    }

    private func parseActionDiscardTile(_ blocks: [ProtobufBlock]) -> [String: Any] {
        var result: [String: Any] = [:]

        for block in blocks {
            switch block.fieldId {
            case 1: // seat
                result["seat"] = varintOrInvalid(block, site: "ActionDiscardTile.seat", fieldId: 1)
            case 2: // tile
                if let tile = block.stringValue { result["tile"] = tile }
            // 欄位編號依 docs/protocol/liqi.json 的 ActionDiscardTile。
            // 舊版 operation 誤標 field 11（實為 muyu），doras 誤標 field 8 之外還漏了 is_wliqi 位置。
            case 3: // is_liqi (是否立直)
                if let (v, _) = parseVarint(block.data, offset: 0) { result["isLiqi"] = v != 0 }
            case 4: // operation (OptionalOperationList)
                result["operation"] = parseOperation(block.data)
            case 5: // moqie (是否摸切)
                if let (v, _) = parseVarint(block.data, offset: 0) { result["moqie"] = v != 0 }
            case 6: // zhenting
                if let (v, _) = parseVarint(block.data, offset: 0) { result["zhenting"] = v != 0 }
            case 8: // doras (repeated string)
                appendDora(block, to: &result)
            case 9: // is_wliqi (是否 W 立直)
                if let (v, _) = parseVarint(block.data, offset: 0) { result["isWliqi"] = v != 0 }
            default:
                break
            }
        }

        return result
    }

    /// 欄位編號依 `docs/protocol/liqi.json` 的 `.lq.ActionChiPengGang`
    /// （1=seat, 2=type, 3=tiles[repeated string], 4=froms[repeated uint32],
    ///  5=liqi, 6=operation）。
    private func parseActionChiPengGang(_ blocks: [ProtobufBlock]) -> [String: Any] {
        var result: [String: Any] = [:]
        var tiles: [String] = []  // ⭐ 累積所有 tiles
        var froms: [Int] = []

        for block in blocks {
            switch block.fieldId {
            case 1: // seat
                result["seat"] = varintOrInvalid(block, site: "ActionChiPengGang.seat", fieldId: 1)
            case 2: // type (0=chi, 1=pon, 2=daiminkan)
                result["type"] = varintOrInvalid(block, site: "ActionChiPengGang.type", fieldId: 2)
            case 3: // tiles（repeated string：一個 block 就是一張牌）
                // schema 已經說清楚一個 block 一張牌，解不出牌就是解錯了——
                // 舊版在這裡退回 `parseTileList` 的逐 byte 掃描，掃出來的東西
                // 與真的牌無法區分。現在直接記一筆失敗，讓呼叫端看得到。
                if let tile = block.stringValue, isTileString(tile) {
                    tiles.append(tile)
                    liqiLog("[LiqiParser] ChiPengGang tile: \(tile)")
                } else {
                    result["invalidMeld"] = true
                    recordFault(site: "ActionChiPengGang.tiles",
                                fieldId: 3,
                                byteCount: block.data.count,
                                reason: "不是合法的牌字串：\(hexPreview(block.data))")
                }
            case 4: // froms（repeated uint32；packed 與逐筆都要接住並累積）
                // 空的 packed repeated 欄位等同沒有來源。非空但解碼失敗則不可當成缺席。
                if block.wireType == 2 && block.data.isEmpty { continue }
                if let parsed = parseRepeatedVarintField(block,
                                                         site: "ActionChiPengGang.froms",
                                                         fieldId: 4) {
                    froms.append(contentsOf: parsed)
                } else {
                    result["invalidMeld"] = true
                }
            case 6: // operation (OptionalOperationList)
                result["operation"] = parseOperation(block.data)
            default:
                break
            }
        }

        // ⭐ 設置累積的 tiles
        result["tiles"] = tiles
        if !froms.isEmpty { result["froms"] = froms }
        liqiLog("[LiqiParser] ChiPengGang tiles accumulated: \(tiles), froms=\(froms)")

        return result
    }

    private func parseActionAnGangAddGang(_ blocks: [ProtobufBlock]) -> [String: Any] {
        var result: [String: Any] = [:]

        for block in blocks {
            switch block.fieldId {
            case 1: // seat
                result["seat"] = varintOrInvalid(block, site: "ActionAnGangAddGang.seat", fieldId: 1)
            case 2: // type (2=kakan, 3=ankan)
                if let (v, _) = parseVarint(block.data, offset: 0) { result["type"] = v }
            case 3: // tiles
                if let tile = block.stringValue { result["tiles"] = tile }
            case 4: // operation（liqi.json ActionAnGangAddGang：operation 是 field 4）
                result["operation"] = parseOperation(block.data)
            case 6:
                appendDora(block, to: &result)
            default:
                break
            }
        }

        return result
    }

    /// 欄位編號依 `docs/protocol/liqi.json` 的 `.lq.ActionHule`
    /// （1=hules[repeated HuleInfo], 2=old_scores, 3=delta_scores, 4=wait_timeout,
    ///  5=scores, 6=gameend, 7=doras）。
    ///
    /// 舊版把 field 1 的**塊數**存成 `hules`（和牌詳情整個丟掉），
    /// 又把 field 3（delta_scores）當成 `scores`——兩個欄位編號都沒對過 schema。
    private func parseActionHule(_ blocks: [ProtobufBlock]) -> [String: Any] {
        var result: [String: Any] = ["type": "hule"]
        var hules: [[String: Any]] = []
        var oldScores: [Int] = []
        var deltaScores: [Int] = []
        var scores: [Int] = []
        var doras: [String] = []

        for block in blocks {
            switch block.fieldId {
            case 1: // hules（repeated HuleInfo：一個 block 一筆和牌）
                hules.append(parseHuleInfo(block.data))
            case 2: // old_scores（repeated int32）
                if let parsed = parseRepeatedVarintField(block,
                                                         site: "ActionHule.old_scores",
                                                         fieldId: 2,
                                                         signed: true) {
                    oldScores.append(contentsOf: parsed)
                }
            case 3: // delta_scores（repeated int32）
                if let parsed = parseRepeatedVarintField(block,
                                                         site: "ActionHule.delta_scores",
                                                         fieldId: 3,
                                                         signed: true) {
                    deltaScores.append(contentsOf: parsed)
                }
            case 5: // scores（repeated int32；和牌後的點數）
                if let parsed = parseRepeatedVarintField(block,
                                                         site: "ActionHule.scores",
                                                         fieldId: 5,
                                                         signed: true) {
                    scores.append(contentsOf: parsed)
                }
            case 7: // doras（repeated string）
                if let tile = block.stringValue { doras.append(tile) }
            default:
                break
            }
        }

        result["hules"] = hules
        if !oldScores.isEmpty { result["oldScores"] = oldScores }
        if !deltaScores.isEmpty { result["deltaScores"] = deltaScores }
        if !scores.isEmpty { result["scores"] = scores }
        // 刻意**不叫** `doras`：`MajsoulBridge.parseAction` 看到 `doras` 就會補一個
        // MJAI `dora` 事件，而 ActionHule 已經產生 `end_kyoku`——局結束後再補 dora
        // 會讓 Bot 收到一個屬於上一局的事件。這裡只是把資料保留下來給診斷看。
        if !doras.isEmpty { result["huleDoras"] = doras }

        return result
    }

    /// 只在欄位確實省略時才套用 proto3 預設值，重複或型別錯誤都不能確認動作。
    private func settlementValue(_ blocks: [ProtobufBlock], field: Int, defaultValue: Int? = nil) -> Int? {
        let values = blocks.filter { $0.fieldId == field }
        guard let block = values.first else { return defaultValue }
        guard values.count == 1, block.wireType == 0 else { return nil }
        return parseVarint(block.data, offset: 0)?.value
    }

    private func isSettlementTile(_ block: ProtobufBlock) -> Bool {
        block.wireType == 2 && block.stringValue.flatMap { LiqiTile.mjai(fromMajsoul: $0) } != nil
    }

    /// 解析單筆 `HuleInfo`（欄位編號依 `docs/protocol/liqi.json` 的 `.lq.HuleInfo`）
    ///
    /// 只取「事後看得懂這局怎麼結束」需要的欄位；`fans`（FanInfo）等巢狀結構暫不展開。
    private func parseHuleInfo(_ data: Data) -> [String: Any] {
        var info: [String: Any] = [:]
        var hand: [String] = []
        var ming: [String] = []
        var doras: [String] = []
        var liDoras: [String] = []

        var complete = true
        let blocks = decodeProtobufBlocks(data, keepFixed: true) { _ in complete = false }
        for block in blocks {
            switch block.fieldId {
            case 1: // hand（repeated string）
                if let tile = block.stringValue { hand.append(tile) }
            case 2: // ming（repeated string，副露表記如 "shunzi(1m,2m,3m)"）
                if let str = block.stringValue { ming.append(str) }
            case 3: // hu_tile
                if let tile = block.stringValue { info["huTile"] = tile }
            case 6: // qinjia（是否親家）
                if let (v, _) = parseVarint(block.data, offset: 0) { info["qinjia"] = v != 0 }
            case 7: // liqi
                if let (v, _) = parseVarint(block.data, offset: 0) { info["liqi"] = v != 0 }
            case 8: // doras（repeated string）
                if let tile = block.stringValue { doras.append(tile) }
            case 9: // li_doras（裏寶牌，repeated string）
                if let tile = block.stringValue { liDoras.append(tile) }
            case 10: // yiman
                if let (v, _) = parseVarint(block.data, offset: 0) { info["yiman"] = v != 0 }
            case 11: // count（飜數／役滿倍數）
                if let (v, _) = parseVarint(block.data, offset: 0) { info["count"] = v }
            case 13: // fu
                if let (v, _) = parseVarint(block.data, offset: 0) { info["fu"] = v }
            case 14: // title（滿貫／跳滿…）
                if let str = block.stringValue { info["title"] = str }
            case 15: // point_rong
                if let (v, _) = parseVarint(block.data, offset: 0) { info["pointRong"] = v }
            case 16: // point_zimo_qin
                if let (v, _) = parseVarint(block.data, offset: 0) { info["pointZimoQin"] = v }
            case 17: // point_zimo_xian
                if let (v, _) = parseVarint(block.data, offset: 0) { info["pointZimoXian"] = v }
            case 19: // point_sum
                if let (v, _) = parseVarint(block.data, offset: 0) { info["pointSum"] = v }
            default:
                break
            }
        }

        if !hand.isEmpty { info["hand"] = hand }
        if !ming.isEmpty { info["ming"] = ming }
        if !doras.isEmpty { info["doras"] = doras }
        if !liDoras.isEmpty { info["liDoras"] = liDoras }

        // seat=0 經常省略。至少有一張合法和牌張才能區分它和空的 HuleInfo。
        let winningTiles = blocks.filter { $0.fieldId == 3 }
        let hasTile = winningTiles.count == 1 && winningTiles.allSatisfy(isSettlementTile)
        if complete, winningTiles.isEmpty || hasTile,
           let seat = settlementValue(blocks, field: 4, defaultValue: hasTile ? 0 : nil),
           (0...3).contains(seat),
           let zimo = settlementValue(blocks, field: 5, defaultValue: 0), (0...1).contains(zimo) {
            info["seat"] = seat
            if blocks.contains(where: { $0.fieldId == 5 }) { info["zimo"] = zimo == 1 }
        } else {
            recordFault(site: "HuleInfo.seat", fieldId: 4, byteCount: data.count,
                        reason: "無法辨認和牌者或和牌方式：\(hexPreview(data))")
        }

        return info
    }

    private func parseActionBaBei(_ blocks: [ProtobufBlock]) -> [String: Any] {
        var result: [String: Any] = [:]

        for block in blocks {
            switch block.fieldId {
            case 1: // seat
                result["seat"] = varintOrInvalid(block, site: "ActionBaBei.seat", fieldId: 1)
            case 4: // operation（liqi.json ActionBaBei：operation 是 field 4）
                result["operation"] = parseOperation(block.data)
            case 6:
                appendDora(block, to: &result)
            case 9: // moqie
                if let (v, _) = parseVarint(block.data, offset: 0) { result["moqie"] = v != 0 }
            default:
                break
            }
        }

        return result
    }

    // MARK: - Auth Game Response

    /// 欄位編號依 `docs/protocol/liqi.json` 的 `.lq.ResAuthGame`
    /// （1=error, 2=players[repeated PlayerGameView], 3=seat_list[repeated uint32],
    ///  4=is_game_start, 5=game_config）。
    private func parseAuthGameResponse(_ blocks: [ProtobufBlock]) -> [String: Any]? {
        var result: [String: Any] = [:]
        var seatList: [Int] = []
        var seatListFailed = false
        var playersValid = true
        var players: [[String: Any]] = []  // PlayerGameView（順序即座位順序）

        liqiLog("[LiqiParser] parseAuthGameResponse: \(blocks.count) blocks")

        for block in blocks {
            liqiLog("[LiqiParser] authGame field \(block.fieldId), wireType \(block.wireType), size \(block.data.count)")

            switch block.fieldId {
            case 1: // error（.lq.Error：1=code）
                readError(block, into: &result)
            case 2: // players (repeated PlayerGameView) - 每個玩家依座位順序排列
                if let player = parsePlayerGameView(block) {
                    players.append(player)
                } else {
                    // 不完整的玩家清單不能拿來排座位。獨立的 seat_list 仍可使用。
                    playersValid = false
                }
            case 3: // seat_list（repeated uint32）— ⭐ 座位的權威來源
                // seatList[座位] = accountId；自家座位 = seatList.firstIndex(of: accountId)
                if block.wireType == 2 && block.data.isEmpty { continue }
                if let parsed = parseRepeatedVarintField(block,
                                                         site: "ResAuthGame.seat_list",
                                                         fieldId: 3),
                   parsed.allSatisfy({ UInt32(exactly: $0) != nil }) {
                    seatList.append(contentsOf: parsed)
                } else {
                    seatListFailed = true
                }
            case 4: // is_game_start
                if let (v, _) = parseVarint(block.data, offset: 0) { result["isGameStart"] = v != 0 }
            case 5: // game_config
                result["gameConfig"] = blocksToDict(parseProtobufBlocks(block.data))
            default:
                break
            }
        }

        if playersValid && !players.isEmpty { result["players"] = players }
        do {
            let rules = try AuthGameRules.decode(blocks)
            result["gameMode"] = rules.mode
            result["rankedModeID"] = rules.modeID
        } catch {
            result["invalidGameRules"] = true
        }

        // seatList 的來源要**標在結果裡**：field 3 是 schema 說的權威來源（exact）；
        // 拿 players 的順序頂替只是「通常也對」（heuristic）。舊版兩者都寫進同一個
        // key、不留痕跡，於是「座位是查出來的還是猜出來的」在呼叫端無法分辨。
        if !seatListFailed && !seatList.isEmpty {
            result["seatList"] = seatList
            result["seatListConfidence"] = LiqiParseConfidence.exact.rawValue
            liqiLog("[LiqiParser] ⭐ seatList（field 3, exact）: \(seatList)")
        } else if result["invalidError"] == nil && (result["error"] as? Int ?? 0) == 0 {
            // proto3 省略零值仍佔一席。compactMap 會把四麻變三麻，後方座位跟著移動。
            let accountIds = players.map { $0["accountId"] as? Int ?? 0 }
            if !seatListFailed && playersValid && !accountIds.isEmpty {
                result["seatList"] = accountIds
                result["seatListConfidence"] = LiqiParseConfidence.heuristic.rawValue
                recordFault(site: "ResAuthGame.seat_list",
                            fieldId: 3,
                            byteCount: 0,
                            reason: "缺少 seat_list，改用 players 的順序推座位（heuristic，可能是錯的）")
            } else {
                recordFault(site: "ResAuthGame.seat_list",
                            fieldId: 3,
                            byteCount: 0,
                            reason: "沒有可用的座位表或玩家順序（blocks=\(blocks.count)）")
            }
        }

        return result
    }

    /// 解析單筆 `PlayerGameView`（liqi.json：1=account_id, 4=nickname）
    private func parsePlayerGameView(_ message: ProtobufBlock) -> [String: Any]? {
        guard let fields = completeFields(message) else { return nil }
        var player: [String: Any] = [:]

        for block in fields {
            switch block.fieldId {
            case 1: // account_id
                guard player["accountId"] == nil, block.wireType == 0,
                      let (accountId, _) = parseVarint(block.data, offset: 0),
                      UInt32(exactly: accountId) != nil else { return nil }
                player["accountId"] = accountId
            case 4: // nickname
                if let name = block.stringValue { player["nickname"] = name }
            default:
                break
            }
        }

        return player
    }

    /// 解析 authGame 請求。account_id 與 token 沒有讀取端：座位只認登入回應的 accountId，
    /// token 是 session 憑證，不留在 `lastParsed`。
    private func parseAuthGameRequest(_ blocks: [ProtobufBlock]) -> [String: Any]? {
        var result: [String: Any] = [:]

        for block in blocks {
            switch block.fieldId {
            // 解不出字串就不寫 key，讓呼叫端分得出「沒給」與「給了但解不開」
            case 3: // game_uuid
                if let uuid = block.stringValue {
                    result["gameUuid"] = uuid
                } else {
                    recordFault(site: "ReqAuthGame.game_uuid",
                                fieldId: 3,
                                byteCount: block.data.count,
                                reason: "game_uuid 不是合法 UTF-8")
                }
            default:
                break
            }
        }

        return result
    }

    /// 解析一個 `repeated` 數值欄位的單一 block（packed 或逐筆都接）。
    ///
    /// protobuf 的 repeated 標量可以 packed（wireType 2，一個 block 裝全部）
    /// 也可以逐筆（wireType 0，每個值一個 block），解碼端兩種都必須接住。
    /// 呼叫端把多個 block 的結果**累積**起來，才不會像舊版那樣被最後一個 block 覆蓋掉。
    ///
    /// - Returns: 解出來的值；**解不完整就回 nil**（不回半份、不回預設值），
    ///            同時記一筆 `LiqiParseFault`。
    private func parseRepeatedVarintField(_ block: ProtobufBlock,
                                          site: String,
                                          fieldId: Int,
                                          signed: Bool = false) -> [Int]? {
        let decode = signed ? LiqiWire.decodeSignedVarint : LiqiWire.decodeVarint
        if block.wireType == 0 {
            guard let (value, _) = decode(block.data, 0) else {
                recordFault(site: site,
                            fieldId: fieldId,
                            byteCount: block.data.count,
                            reason: "varint 解不出來：\(hexPreview(block.data))")
                return nil
            }
            guard !signed || Int32(exactly: value) != nil else {
                recordFault(site: site,
                            fieldId: fieldId,
                            byteCount: block.data.count,
                            reason: "int32 超出範圍：\(value)")
                return nil
            }
            return [value]
        }

        guard block.wireType == 2 else {
            recordFault(site: site,
                        fieldId: fieldId,
                        byteCount: block.data.count,
                        reason: "預期 varint(0) 或 packed(2)，實際 wireType \(block.wireType)")
            return nil
        }

        guard let values = parsePackedVarints(block.data, decode: decode) else {
            recordFault(site: site,
                        fieldId: fieldId,
                        byteCount: block.data.count,
                        reason: "packed varint 解不出來：\(hexPreview(block.data))")
            return nil
        }
        guard !signed || values.allSatisfy({ Int32(exactly: $0) != nil }) else {
            recordFault(site: site,
                        fieldId: fieldId,
                        byteCount: block.data.count,
                        reason: "packed int32 超出範圍：\(hexPreview(block.data))")
            return nil
        }
        return values
    }

    /// packed repeated 數值：整段 bytes 必須剛好解成一串 varint。
    ///
    /// 有任何一個 byte 落單就代表這段不是我們以為的東西 → 回 nil。
    /// 負數（int32）在 wire 上是 10 bytes 的 64-bit 二補數，只有 `decodeSignedVarint` 解得出來；
    /// 無號欄位（seat_list 等）維持 `decodeVarint` 的非負契約。
    private func parsePackedVarints(_ data: Data,
                                    decode: (Data, Int) -> (value: Int, newOffset: Int)?) -> [Int]? {
        guard !data.isEmpty else { return nil }

        var values: [Int] = []
        var offset = 0
        while offset < data.count {
            guard let (value, newOffset) = decode(data, offset) else {
                return nil
            }
            values.append(value)
            offset = newOffset
        }
        return values
    }

    // MARK: - Login Response

    private func readError(_ block: ProtobufBlock, into result: inout [String: Any]) {
        guard block.wireType == 2, result["error"] == nil, let code = LiqiWire.errorCode(block.data) else {
            result["invalidError"] = true
            return
        }
        result["error"] = code
    }

    /// 前一場未回覆的同步請求不能在下一場補發局首或終局。
    func discardPendingGameSync() {
        for (key, pending) in pendingRequests {
            guard case .request(let request) = pending,
                  LiqiSideEffectMethods.gameSync.contains(request.method) else { continue }
            // 同一連線日後可能重用編號。舊回覆抵達前不能釋出這個位置。
            pendingRequests[key] = .draining(1)
        }
    }

    private func parseLoginResponse(_ blocks: [ProtobufBlock]) -> [String: Any]? {
        var result: [String: Any] = [:]

        liqiLog("[LiqiParser] parseLoginResponse: \(blocks.count) blocks")

        for block in blocks {
            liqiLog("[LiqiParser] Login field \(block.fieldId), wireType \(block.wireType), size \(block.data.count)")

            switch block.fieldId {
            case 1: // error（.lq.Error：1=code）
                readError(block, into: &result)
            case 2: // account_id (直接的帳號 ID)
                if let v = loginAccountId(block) {
                    result["accountId"] = v
                    liqiLog("[LiqiParser] Found accountId: \(v)")
                }
            case 3: // account (嵌套的帳號結構)
                let accountResult = parseAccountInfo(block.data)
                result["account"] = accountResult
                if let accId = accountResult["accountId"] as? Int {
                    result["accountId"] = accId
                    liqiLog("[LiqiParser] Found accountId from account: \(accId)")
                }
            default:
                break
            }
        }

        return result
    }

    /// accountId 是座位判定的單一來源：非 varint 的欄位（例如字串）首 byte 會被誤當成 id，
    /// 所以寧可缺席（authGame 會顯性 blocking）也不採用，並留下 degraded fault。
    private func loginAccountId(_ block: ProtobufBlock) -> Int? {
        guard block.wireType == 0 else {
            recordFault(site: "LiqiParser.loginResponse.wireType",
                        fieldId: block.fieldId,
                        byteCount: block.data.count,
                        reason: "account_id 預期 varint，實際 wireType \(block.wireType)")
            return nil
        }
        return parseVarint(block.data, offset: 0)?.0
    }

    /// 解析帳號信息
    private func parseAccountInfo(_ data: Data) -> [String: Any] {
        var result: [String: Any] = [:]
        let blocks = parseProtobufBlocks(data)

        for block in blocks {
            switch block.fieldId {
            case 1: // account_id
                if let v = loginAccountId(block) {
                    result["accountId"] = v
                    liqiLog("[LiqiParser] Account.accountId: \(v)")
                }
            case 2: // nickname
                if let str = block.stringValue {
                    result["nickname"] = str
                }
            case 3: // login_time
                if let (v, _) = parseVarint(block.data, offset: 0) { result["loginTime"] = v }
            case 4: // logout_time
                if let (v, _) = parseVarint(block.data, offset: 0) { result["logoutTime"] = v }
            case 5: // room_id
                if let (v, _) = parseVarint(block.data, offset: 0) { result["roomId"] = v }
            default:
                break
            }
        }

        return result
    }

    // MARK: - Sync Game

    /// 座位及重連資料必須完整。一般診斷用的解碼器會保留前綴，這裡不能沿用。
    private func completeFields(_ block: ProtobufBlock) -> [ProtobufBlock]? {
        guard block.wireType == 2 else { return nil }
        var valid = true
        let fields = decodeProtobufBlocks(block.data, keepFixed: true) { detail in
            liqiLog(detail)
            valid = false
        }
        return valid ? fields : nil
    }

    private func parseSyncGame(_ blocks: [ProtobufBlock]) -> [String: Any]? {
        var result: [String: Any] = [:]

        liqiLog("[LiqiParser] parseSyncGame: \(blocks.count) blocks")

        for block in blocks {
            liqiLog("[LiqiParser] syncGame field \(block.fieldId), wireType \(block.wireType), size \(block.data.count)")

            switch block.fieldId {
            case 1: // error
                readError(block, into: &result)
            case 2: // is_end
                if block.wireType == 0, let (v, _) = parseVarint(block.data, offset: 0), v <= 1 {
                    result["isEnd"] = v == 1
                } else {
                    result["invalidError"] = true
                }
            case 3: // step
                if let (v, _) = parseVarint(block.data, offset: 0) { result["step"] = v }
            case 4: // game_restore (GameRestore message)
                guard result["gameRestore"] == nil, let gameRestoreBlocks = completeFields(block) else {
                    result["gameRestore"] = ["invalidRestore": true]
                    continue
                }
                liqiLog("[LiqiParser] syncGame game_restore: \(gameRestoreBlocks.count) blocks")
                result["gameRestore"] = parseGameRestore(gameRestoreBlocks)
            default:
                break
            }
        }

        return result
    }

    /// 解析遊戲恢復數據 (GameRestore message)
    /// Proto定義:
    ///   message GameRestore {
    ///     GameSnapshot snapshot = 1;
    ///     repeated ActionPrototype actions = 2;
    ///     uint32 passed_waiting_time = 3;
    ///     uint32 game_state = 4;
    ///     uint32 start_time = 5;
    ///     uint32 last_pause_time_ms = 6;
    ///   }
    private func parseGameRestore(_ blocks: [ProtobufBlock]) -> [String: Any] {
        var result: [String: Any] = [:]
        var actions: [[String: Any]] = []  // 在外部聲明以累積所有 actions

        liqiLog("[LiqiParser] parseGameRestore: \(blocks.count) blocks")

        for block in blocks {
            liqiLog("[LiqiParser] gameRestore field \(block.fieldId), wireType \(block.wireType), size \(block.data.count)")

            switch block.fieldId {
            case 1: // snapshot (GameSnapshot)
                guard result["gameState"] == nil, let stateBlocks = completeFields(block) else {
                    result["invalidSnapshot"] = true
                    continue
                }
                result["gameState"] = parseGameStateProto(stateBlocks)
            case 2: // actions (repeated ActionPrototype)
                // 每個 field 2 block 包含一個 ActionPrototype
                // repeated 字段會有多個 field 2 blocks
                // 重要：gameRestore 中的 actions 不需要 XOR 解碼！
                guard let innerBlocks = completeFields(block),
                      let actionData = parseActionPrototype(innerBlocks, xorDecode: false) else {
                    result["invalidRestore"] = true
                    continue
                }
                liqiLog("[LiqiParser] gameRestore parsed action: \(actionData["name"] ?? "unknown")")
                actions.append(actionData)
            case 4: // game_state
                if let (v, _) = parseVarint(block.data, offset: 0) {
                    result["game_state"] = v
                }
            default:
                break
            }
        }

        if !actions.isEmpty {
            result["actions"] = actions
            liqiLog("[LiqiParser] gameRestore total actions: \(actions.count)")
        }

        return result
    }

    /// 解析 `GameSnapshot`（重連時的局面快照）。
    ///
    /// 欄位編號依 `docs/protocol/liqi.json` 的 `.lq.GameSnapshot`：
    /// 1=chang, 2=ju, 3=ben, 4=index_player, 5=left_tile_count,
    /// 6=hands[repeated string], 7=doras[repeated string], 8=liqibang,
    /// 9=players[repeated PlayerSnapshot], 10=zhenting。
    ///
    /// 舊版的對照是 4=tiles、5=doras、6=scores、7=liqibang——沒有一個對。
    /// 於是這條後備路徑（重連且沒有 actions 可重放）產出的手牌是空的、
    /// 分數是把牌字串當 varint 解出來的垃圾，而畫面上看起來只是「重連後怪怪的」。
    private func parseGameStateProto(_ blocks: [ProtobufBlock]) -> [String: Any] {
        var result: [String: Any] = [:]
        var hands: [String] = []
        var doras: [String] = []
        var scores: [Int] = []
        var mings: [[String: Any]] = []
        var rivers: [[String]] = []
        var riichi: [Int] = []
        var player = 0

        for block in blocks {
            switch block.fieldId {
            case 1: // chang
                result["chang"] = varintOrInvalid(block, site: "GameSnapshot.chang", fieldId: 1)
            case 2: // ju
                result["ju"] = varintOrInvalid(block, site: "GameSnapshot.ju", fieldId: 2)
            case 3: // ben
                if let (v, _) = parseVarint(block.data, offset: 0) { result["ben"] = v }
            case 4: // index_player
                result["indexPlayer"] = varintOrInvalid(block, site: "GameSnapshot.index_player", fieldId: 4)
            case 5: // left_tile_count
                result["leftTileCount"] = varintOrInvalid(block, site: "GameSnapshot.left_tile_count", fieldId: 5)
            case 6: // hands（repeated string：自家手牌，一個 block 一張）
                if let tile = block.stringValue, isTileString(tile) {
                    hands.append(tile)
                } else {
                    result["invalidHand"] = true
                    recordFault(site: "GameSnapshot.hands",
                                fieldId: 6,
                                byteCount: block.data.count,
                                reason: "不是合法的牌字串：\(hexPreview(block.data))")
                }
            case 7: // doras（repeated string）
                if let tile = block.stringValue, isTileString(tile) {
                    doras.append(tile)
                } else {
                    recordFault(site: "GameSnapshot.doras",
                                fieldId: 7,
                                byteCount: block.data.count,
                                reason: "不是合法的牌字串：\(hexPreview(block.data))")
                }
            case 8: // liqibang
                if let (v, _) = parseVarint(block.data, offset: 0) { result["liqibang"] = v }
            case 9: // players（repeated PlayerSnapshot；score 是 field 1）
                guard let fields = completeFields(block) else {
                    result["invalidHistory"] = true
                    player += 1
                    continue
                }
                if let score = parsePlayerSnapshotScore(fields, data: block.data) {
                    scores.append(score)
                } else {
                    result["invalidScore"] = true
                }
                // 只保留各家自己的牌河順序，沒有足夠資訊把它們交錯成完整事件流。
                let discards = fields.filter { $0.fieldId == 4 }
                let river = discards.compactMap { field -> String? in
                    guard field.wireType == 2, let tile = field.stringValue else { return nil }
                    return LiqiTile.mjai(fromMajsoul: tile)
                }
                if river.count != discards.count { result["invalidHistory"] = true }
                rivers.append(river)
                // liqiposition 是 int32。只有在河內的正值可確定已宣言；
                // 0、缺席與 -1 不推測索引，也不據此合成一張立直宣言牌。
                if let position = fields.last(where: { $0.fieldId == 2 }) {
                    if position.wireType == 0,
                       let (value, _) = LiqiWire.decodeSignedVarint(position.data, offset: 0),
                       Int32(exactly: value) != nil {
                        if value > 0 && value <= river.count { riichi.append(player) }
                    } else {
                        result["invalidHistory"] = true
                    }
                }
                for meld in fields where meld.fieldId == 5 {
                    if let entry = parseSnapshotMeld(meld, actor: player) {
                        mings.append(entry)
                    } else {
                        result["invalidMeld"] = true
                    }
                }
                player += 1
            case 10: // zhenting
                let flag = varintOrInvalid(block, site: "GameSnapshot.zhenting", fieldId: 10)
                if flag == 0 || flag == 1 { result["zhenting"] = flag == 1 }
                else { result["invalidHistory"] = true }
            default:
                break
            }
        }

        // 手牌／寶牌用 `MajsoulBridge` 既有的 key 名，避免呼叫端跟著改
        result["tiles"] = hands
        result["doras"] = doras
        if !scores.isEmpty, result["invalidScore"] == nil { result["scores"] = scores }
        result["rivers"] = rivers
        result["riichiSeats"] = riichi
        if !mings.isEmpty { result["mings"] = mings }

        return result
    }

    /// GameSnapshot.PlayerSnapshot.mings = 5，Fulu 內的 tile、from 按索引對齊。
    /// 任一欄位解碼失敗不能只丟掉一張，否則會把來源座位配給別張牌。
    private func parseSnapshotMeld(_ block: ProtobufBlock, actor: Int) -> [String: Any]? {
        guard let fields = completeFields(block) else { return nil }
        var type = 0
        var tiles: [String] = []
        var froms: [Int] = []
        for field in fields {
            switch field.fieldId {
            case 1:
                type = varintOrInvalid(field, site: "GameSnapshot.mings.type", fieldId: 1)
            case 2:
                guard field.wireType == 2, let tile = field.stringValue,
                      LiqiTile.mjai(fromMajsoul: tile) != nil else { return nil }
                tiles.append(tile)
            case 3:
                guard let seats = parseRepeatedVarintField(field, site: "GameSnapshot.mings.from", fieldId: 3)
                else { return nil }
                froms.append(contentsOf: seats)
            default: break
            }
        }
        guard (3...4).contains(tiles.count), tiles.count == froms.count else { return nil }
        return ["seat": actor, "type": type, "tiles": tiles, "froms": froms]
    }

    /// 從 `PlayerSnapshot` 取點數（liqi.json `.lq.GameSnapshot.PlayerSnapshot`：1=score int32）
    ///
    /// proto3 預設值不上線：score 為 0 時欄位會被省略（代理重新序列化同理），缺席解讀為 0；
    /// 只有型別錯誤或超出 int32 才算失敗。
    private func parsePlayerSnapshotScore(_ fields: [ProtobufBlock], data: Data) -> Int? {
        guard let block = fields.last(where: { $0.fieldId == 1 }) else { return 0 }

        if block.wireType == 0,
           let (score, _) = LiqiWire.decodeSignedVarint(block.data, offset: 0),
           Int32(exactly: score) != nil {
            return score
        }

        recordFault(site: "GameSnapshot.players.score",
                    fieldId: 9,
                    byteCount: data.count,
                    reason: "PlayerSnapshot score 不是合法 int32：\(hexPreview(data))")
        return nil
    }

    // MARK: - Helper Methods

    /// 缺席會被呼叫端當成 0 的 singular uint32（場風、局數、座位、鳴牌種類）：型別錯誤回 -1
    /// 並記 fault，讓「欄位缺席」（key 不存在）與「欄位壞掉」分得開，-1 由呼叫端的範圍守衛擋下
    private func varintOrInvalid(_ block: ProtobufBlock, site: String, fieldId: Int) -> Int {
        if block.wireType == 0, let (v, _) = parseVarint(block.data, offset: 0) { return v }
        recordFault(site: site, fieldId: fieldId, byteCount: block.data.count,
                    reason: "預期 varint，實際 wireType \(block.wireType)")
        return -1
    }

    /// repeated `doras` 逐 block 累積（開局、摸打、暗加槓、拔北共用）
    private func appendDora(_ block: ProtobufBlock, to result: inout [String: Any]) {
        guard let tile = block.stringValue else { return }
        result["doras"] = (result["doras"] as? [String] ?? []) + [tile]
    }

    private func parseOperation(_ data: Data) -> [String: Any] {
        let blocks = parseProtobufBlocks(data)
        var result: [String: Any] = [:]

        // operation_list 是 repeated OptionalOperation：wire 上會出現多個 field 2 block，
        // 每個 block 本身就是一筆 OptionalOperation。舊版每遇到一個就覆寫 result，
        // 且把單筆訊息再拆一層當成清單，導致可用操作永遠解不出來。
        var operations: [[String: Any]] = []

        for block in blocks {
            switch block.fieldId {
            case 1: // seat
                result["seat"] = varintOrInvalid(block, site: "OptionalOperationList.seat", fieldId: 1)
            case 2: // operation_list（repeated，逐筆累積）
                operations.append(parseOptionalOperation(block.data))
            case 4: // timeAdd
                if let (v, _) = parseVarint(block.data, offset: 0) { result["timeAdd"] = v }
            case 5: // timeFixed
                if let (v, _) = parseVarint(block.data, offset: 0) { result["timeFixed"] = v }
            default:
                break
            }
        }

        result["operationList"] = operations
        return result
    }

    /// 解析單筆 `OptionalOperation`（1=type, 2=combination, 3=change_tiles）
    private func parseOptionalOperation(_ data: Data) -> [String: Any] {
        var op: [String: Any] = [:]
        var combination: [String] = []

        for block in parseProtobufBlocks(data) {
            switch block.fieldId {
            case 1: // type
                if let (v, _) = parseVarint(block.data, offset: 0) { op["type"] = v }
            case 2: // combination（repeated string，如 "1m|2m"）
                if let str = block.stringValue { combination.append(str) }
            case 3: // change_tiles（repeated string）
                if let str = block.stringValue {
                    var changes = op["changeTiles"] as? [String] ?? []
                    changes.append(str)
                    op["changeTiles"] = changes
                }
            default:
                break
            }
        }

        op["combination"] = combination
        return op
    }

    // tiles／hands／doras 一律照 `docs/protocol/liqi.json` 逐 block 解
    // （這些欄位是 `repeated string`，一個 block 就是一張牌），解不出來就記 fault。
    // 不要退回猜格式的 heuristic，尤其是逐 byte 掃 ASCII 找 `[0-9][mpsz]`：
    // 任何一段二進位資料都可能「掃出」幾張牌，掃出來的東西與真手牌無法區分。

    /// 檢查字符串是否為有效的牌表示
    private func isTileString(_ str: String) -> Bool {
        // 有效格式: [0-9][mps], [0-9][mps]r, [1-7]z
        let pattern = "^[0-9][mpsz]r?$"
        return str.range(of: pattern, options: .regularExpression) != nil
    }

    private func blocksToDict(_ blocks: [ProtobufBlock]) -> [String: Any] {
        var result: [String: Any] = [:]

        for block in blocks {
            let key = "field\(block.fieldId)"

            if block.wireType == 0 {
                // Varint
                if let (v, _) = parseVarint(block.data, offset: 0) {
                    result[key] = v
                }
            } else if block.wireType == 2 {
                // String or nested
                if let str = block.stringValue, str.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "." || $0 == "-") }) {
                    result[key] = str
                } else {
                    result[key] = block.data.base64EncodedString()
                }
            }
        }

        return result
    }
}
