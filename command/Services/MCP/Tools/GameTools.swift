//
//  GameTools.swift
//  Naki
//
//  Created by Claude on 2025/12/05.
//  Updated 2026-07-31：Unity 遷移，整檔改寫。
//
//  舊實作全部呼叫 `window.__nakiGameAPI.*`，那層讀的是 Laya 的
//  `window.view.DesktopMgr.Inst`（手牌、oplist、打牌）。Unity WebGL 客戶端下
//  這個物件**實測不存在**，所以舊工具是靜默失敗（回 `{"error":"API not loaded"}`
//  或 `success:false`），不是「偶爾失敗」。
//
//  新分工：
//  - 狀態（state / hand / ops）→ Swift 協定層（`NakiMCPContext.getGameSnapshot()`，
//    資料來自 MajsoulBridge → GameStore + LiqiOperationStore）
//  - 動作（discard / action / action_verify）→ Liqi protobuf（`LiqiActionSender`）
//

import Foundation
import MCPKit

// MARK: - 動作解析（純函式，可單元測試）

/// 把 MCP 的動作名稱 + 參數解析成 Liqi 請求。
///
/// 需要 oplist 快照的地方（槓型、和牌型、pass 走哪個方法）都由參數傳入，
/// 讓這一層保持無狀態、可對拍。
enum NakiGameAction {

    /// 支援的動作名稱（同時給 schema 描述與錯誤訊息用）
    static let supported = [
        "discard", "riichi", "chi", "pon", "kan",
        "tsumo", "ron", "hora", "kyushu", "babei", "pass"
    ]

    /// 牌字串正規化：接受 MJAI（`5mr` / `E`）或雀魂（`0m` / `1z`），一律轉成雀魂格式。
    /// - Returns: 雀魂格式牌字串；無法辨識回 nil
    static func majsoulTile(from input: String) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        // 先當 MJAI 解（5mr → 0m、E → 1z）
        if let converted = LiqiTile.majsoul(fromMJAI: trimmed) { return converted }
        // 再確認是不是本來就是合法的雀魂牌字串
        if LiqiTile.mjai(fromMajsoul: trimmed) != nil { return trimmed }
        return nil
    }

    /// 解析槓型：未指定時由 oplist 推導，再退回暗槓；指定了卻無法辨識則報錯，不當成沒給。
    static func kanType(explicit: String?, snapshot: LiqiOperationSnapshot?) throws -> LiqiOperationType {
        switch explicit?.lowercased() {
        case nil: return snapshot?.defaultKanType ?? .ankan
        case "ankan": return .ankan
        case "minkan", "daiminkan": return .minkan
        case "kakan": return .kakan
        default: throw MCPToolError.invalidParameter("kanType", expected: "ankan / kakan / minkan")
        }
    }

    /// 依動作名稱組出 Liqi 請求
    /// - Parameters:
    ///   - action: 動作名稱（見 `supported`）
    ///   - arguments: MCP 參數
    ///   - snapshot: 目前的可用操作快照（可為 nil）
    static func spec(action: String,
                     arguments: [String: Any],
                     snapshot: LiqiOperationSnapshot?) throws -> LiqiRequestSpec {
        let name = action.lowercased()
        let timeuse = try MCPArguments.uint32(arguments, "timeuse")
        let index = try MCPArguments.uint32(arguments, "index")

        func requiredTile() throws -> String {
            guard let raw = arguments["tile"] as? String else {
                throw MCPToolError.missingParameter("tile")
            }
            guard let tile = majsoulTile(from: raw) else {
                throw MCPToolError.invalidParameter("tile", expected: "MJAI（5mr / E）或雀魂（0m / 1z）格式牌字串")
            }
            return tile
        }

        switch name {
        case "discard":
            let tile = try requiredTile()
            let moqie = arguments["moqie"] as? Bool ?? false
            return LiqiRequestBuilder.discard(tile: tile, moqie: moqie, timeuse: timeuse)

        case "riichi":
            // ReqSelfOperation(type=7) 必須同時帶上宣言時打出的牌
            let tile = try requiredTile()
            let moqie = arguments["moqie"] as? Bool ?? false
            return LiqiRequestBuilder.riichi(tile: tile, moqie: moqie, timeuse: timeuse)

        case "chi":
            return LiqiRequestBuilder.chi(index: index, timeuse: timeuse)

        case "pon":
            return LiqiRequestBuilder.pon(index: index, timeuse: timeuse)

        case "kan":
            let given = { (key: String) in arguments[key].flatMap { $0 is NSNull ? nil : $0 } }
            let type = try kanType(explicit: given("kanType").map { $0 as? String ?? "" }, snapshot: snapshot)
            let tile = given("tile") == nil ? nil : try requiredTile()
            return LiqiRequestBuilder.kan(type: type, index: index, tile: tile, timeuse: timeuse)

        case "tsumo":
            return LiqiRequestBuilder.tsumo(timeuse: timeuse)

        case "ron":
            return LiqiRequestBuilder.ron(timeuse: timeuse)

        case "hora":
            // 由伺服器授權的 oplist 決定自摸還是榮和；沒有快照或沒有和牌授權就不送
            guard let spec = snapshot?.horaRequest(timeuse: timeuse) else {
                throw MCPToolError.notAvailable("hora 授權（game_ops 沒有自摸／榮和機會）")
            }
            return spec

        case "kyushu":
            return LiqiRequestBuilder.kyushu(timeuse: timeuse)

        case "babei":
            return LiqiRequestBuilder.babei(moqie: arguments["moqie"] as? Bool ?? false, timeuse: timeuse)

        case "pass", "none", "cancel":
            // 回應他家打牌走 inputChiPengGang，自家回合的選項走 inputOperation
            let channel = snapshot?.passChannel ?? .chiPengGang
            return LiqiRequestBuilder.cancel(channel: channel, timeuse: timeuse)

        default:
            throw MCPToolError.invalidParameter("action", expected: supported.joined(separator: " / "))
        }
    }
}

// MARK: - Game State Tool

/// 獲取當前遊戲狀態（Swift 協定層）
struct GameStateTool: MCPTool {
    static let name = "game_state"
    static let description = """
        獲取當前遊戲狀態（場風/局/本場/供託/分數/寶牌/座位 + Bot 狀態 + 可用操作）。\
        資料由 Liqi 封包在 Swift 端重建，**不是**向伺服器查詢，也不再依賴任何 JS 遊戲物件。
        """
    static let inputSchema = MCPInputSchema.empty

    private let context: MCPContext

    init(context: MCPContext) {
        self.context = context
    }

    func execute(arguments: [String: Any]) async throws -> Any {
        guard let snapshot = (try? context.naki())?.getGameSnapshot() else {
            throw MCPToolError.notAvailable("Game snapshot")
        }
        return snapshot
    }
}

// MARK: - Game Hand Tool

/// 獲取手牌資訊（Swift 協定層）
struct GameHandTool: MCPTool {
    static let name = "game_hand"
    static let description = "獲取手牌資訊（MJAI 記法）與目前的 AI 推薦。資料來自 Swift 協定層，不依賴 JS 遊戲物件"
    static let inputSchema = MCPInputSchema.empty

    private let context: MCPContext

    init(context: MCPContext) {
        self.context = context
    }

    func execute(arguments: [String: Any]) async throws -> Any {
        guard let snapshot = (try? context.naki())?.getGameSnapshot() else {
            throw MCPToolError.notAvailable("Game snapshot")
        }

        var result: [String: Any] = [
            "source": snapshot["source"] ?? "swift-protocol-layer"
        ]
        result["hand"] = snapshot["hand"] ?? NSNull()
        result["recommendations"] = snapshot["recommendations"] ?? []
        result["seat"] = (snapshot["gameState"] as? [String: Any])?["seat"] ?? NSNull()
        return result
    }
}

// MARK: - Game Ops Tool

/// 獲取當前可用操作（協定層 oplist）
struct GameOpsTool: MCPTool {
    static let name = "game_ops"
    static let description = """
        獲取當前可用操作（協定層 OptionalOperationList）。\
        type 對照：1=打牌 2=吃 3=碰 4=暗槓 5=大明槓 6=加槓 7=立直 8=自摸 9=榮和 10=九種九牌 11=拔北。\
        runtime 已驗 discard / pon / riichi / tsumo request / ron；chi variants、赤五組合與三種槓仍待驗。
        """
    static let inputSchema = MCPInputSchema.empty

    private let context: MCPContext

    init(context: MCPContext) {
        self.context = context
    }

    func execute(arguments: [String: Any]) async throws -> Any {
        OperationsSnapshotPayload.current()
    }
}

// MARK: - Game Discard Tool

/// 打牌（Liqi protobuf）
struct GameDiscardTool: MCPTool {
    static let name = "game_discard"
    static let description = """
        打出指定的牌。送出 .lq.FastTest.inputOperation (type=1)。\
        tile 接受 MJAI（5m / 5mr / E）或雀魂（5m / 0m / 1z）記法。\
        ⚠️ 不再使用手牌索引：Unity 客戶端沒有 UI 手牌陣列，索引沒有對應對象。
        """
    static let inputSchema = MCPInputSchema(
        properties: [
            "tile": .string("要打出的牌，MJAI（5mr / E）或雀魂（0m / 1z）記法"),
            "moqie": .boolean("是否為摸切（預設 false）"),
            "awaitResponseMs": .integer("等待伺服器回應的毫秒數（預設 \(MCPArguments.inGameAwaitMs)，0 = 不等）")
        ],
        required: ["tile"]
    )

    private let context: MCPContext

    init(context: MCPContext) {
        self.context = context
    }

    func execute(arguments: [String: Any]) async throws -> Any {
        let nakiContext = try context.naki()

        let snapshot = LiqiOperationStore.shared.pending
        let spec = try NakiGameAction.spec(action: "discard",
                                           arguments: arguments,
                                           snapshot: snapshot)
        let awaitMs = arguments["awaitResponseMs"] as? Int ?? MCPArguments.inGameAwaitMs
        let outcome = await nakiContext.sendGameAction(spec, for: snapshot, awaitResponseMs: awaitMs)
        return LiqiToolResult.dictionaryLoggingRejection(outcome, spec: spec,
                                                         extra: ["tile": arguments["tile"] as? String ?? "",
                                                                 "moqie": arguments["moqie"] as? Bool ?? false])
    }
}

// MARK: - Game Action Tool

/// 執行遊戲動作（Liqi protobuf）
struct GameActionTool: MCPTool {
    static let name = "game_action"
    static let description = """
        執行遊戲動作，送出對應的 Liqi REQUEST。\
        action: discard / riichi（需 tile）、chi / pon / kan（可帶 index）、\
        tsumo / ron / hora / kyushu / babei / pass。hora 只在 game_ops 有自摸／榮和授權時送出，\
        全部動作都須符合當前待處理操作，已受理的同批不得重送。\
        kan 未指定 kanType 時依 game_ops 推導（暗槓→加槓→大明槓）；\
        pass 依 game_ops 判斷送 inputChiPengGang 或 inputOperation。
        """
    static let inputSchema = MCPInputSchema(
        properties: [
            "action": .string("動作名稱：discard / riichi / chi / pon / kan / tsumo / ron / hora / kyushu / babei / pass"),
            "tile": .string("discard / riichi 必填；kan 可選。MJAI 或雀魂記法"),
            "moqie": .boolean("discard / riichi：是否摸切；babei：剛摸到的北要 true（預設 false）"),
            "index": .integer("chi / pon / kan：組合索引（預設 0）"),
            "kanType": .string("kan：ankan（暗槓）/ kakan（加槓）/ minkan（大明槓）；不填則由 game_ops 推導"),
            "timeuse": .integer("思考秒數（預設 0）"),
            "awaitResponseMs": .integer("等待伺服器回應的毫秒數（預設 \(MCPArguments.inGameAwaitMs)，0 = 不等）")
        ],
        required: ["action"]
    )

    private let context: MCPContext

    init(context: MCPContext) {
        self.context = context
    }

    func execute(arguments: [String: Any]) async throws -> Any {
        guard let action = arguments["action"] as? String else {
            throw MCPToolError.missingParameter("action")
        }
        let nakiContext = try context.naki()

        let snapshot = LiqiOperationStore.shared.pending
        let spec = try NakiGameAction.spec(action: action,
                                           arguments: arguments,
                                           snapshot: snapshot)
        let awaitMs = arguments["awaitResponseMs"] as? Int ?? MCPArguments.inGameAwaitMs
        let outcome = await nakiContext.sendGameAction(spec, for: snapshot, awaitResponseMs: awaitMs)
        return LiqiToolResult.dictionaryLoggingRejection(outcome, spec: spec,
                                                         extra: ["action": action])
    }
}

// MARK: - Game Action Verify Tool

/// 執行遊戲動作並在協定層驗證
struct GameActionVerifyTool: MCPTool {
    static let name = "game_action_verify"
    static let description = """
        執行遊戲動作並驗證是否真的生效。驗證訊號改為協定層：\
        (1) 伺服器對該 msgId 的 RESPONSE；(2) 可用操作快照的 sequence 是否被推進／清空\
        （代表伺服器已推播新的對局動作）。明確拒絕時 verified 一律為 false。\
        取代舊的「等 oplist 清空 + 手牌數變化」JS 驗證（依賴已不存在的 DesktopMgr）。
        """
    static let inputSchema = MCPInputSchema(
        properties: [
            "action": .string("動作名稱（同 game_action）"),
            "tile": .string("discard / riichi 必填；kan 可選"),
            "moqie": .boolean("是否摸切（預設 false）"),
            "index": .integer("chi / pon / kan 的組合索引（預設 0）"),
            "kanType": .string("ankan / kakan / minkan"),
            "timeout": .integer("驗證逾時毫秒（預設 2000）")
        ],
        required: ["action"]
    )

    private let context: MCPContext

    init(context: MCPContext) {
        self.context = context
    }

    func execute(arguments: [String: Any]) async throws -> Any {
        guard let action = arguments["action"] as? String else {
            throw MCPToolError.missingParameter("action")
        }
        let nakiContext = try context.naki()

        let store = LiqiOperationStore.shared
        let before = store.pending
        let previousSequence = before?.sequence
        let timeout = max(0, arguments["timeout"] as? Int ?? 2000)

        let spec = try NakiGameAction.spec(action: action,
                                           arguments: arguments,
                                           snapshot: before)
        // 一半時間用來等 RESPONSE，另一半等對局動作推進
        let outcome = await nakiContext.sendGameAction(spec, for: before, awaitResponseMs: timeout / 2)

        var result = LiqiToolResult.dictionaryLoggingRejection(outcome, spec: spec, extra: ["action": action])

        guard outcome.sent?.success == true else {
            result["verified"] = false
            result["verifyReason"] = "not_sent"
            return result
        }

        // 等可用操作被推進（新 sequence）或清空
        let deadlineMs = timeout - timeout / 2
        let serverAccepted = outcome.response.map(LiqiToolResult.serverAccepted)
        // 回覆抵達前就可能換批。即使不等待，也要觀察一次，且不得用後來的局況推翻明確拒絕。
        var remaining = deadlineMs
        var after = store.latest?.sequence
        while after == previousSequence, remaining > 0, serverAccepted != false, !Task.isCancelled {
            let interval = min(remaining, 50)
            do { try await Task.sleep(for: .milliseconds(interval)) } catch { break }
            remaining -= interval
            after = store.latest?.sequence
        }

        let advanced = after != previousSequence
        result["verified"] = serverAccepted ?? advanced
        result["opsAdvanced"] = advanced
        result["beforeSequence"] = before.map { Int($0.sequence) } ?? NSNull()
        result["afterSequence"] = after.map { Int($0) } ?? NSNull()
        if serverAccepted == false {
            result["verifyReason"] = "server_not_accepted"
        } else if advanced {
            result["verifyReason"] = "ops_snapshot_advanced"
        } else if serverAccepted == true {
            result["verifyReason"] = "server_response_without_error"
        } else {
            result["verifyReason"] = Task.isCancelled ? "cancelled" : "no_signal_within_timeout"
        }
        result["verifyNote"] = "opsAdvanced=false 不代表失敗：若這個動作不會立刻產生新的可用操作"
            + "（例如打牌後輪到他家），只能靠 RESPONSE 判斷。"
        return result
    }
}

// MARK: - Confirm New Round Tool

/// 局間確認：手動送 `confirmNewRound`（進下一局）
///
/// 自動模式下這個由 `AutoPlayEngine` 在 `end_kyoku` 後自動送；本工具是手動觸發，
/// 便於除錯與驗證（`.off`/`.recommend`/三麻等不自動送的情境下手動推進）。
struct GameConfirmNewRoundTool: MCPTool {
    static let name = "game_confirm_new_round"
    static let description = """
        送出 .lq.FastTest.confirmNewRound（ReqCommon，空 payload），確認局間結算並進下一局。\
        走 game-gateway。成功判準：sendRaw 成功 → 同 msgId RESPONSE 無 error → \
        下一局 ActionNewRound 到達。⚠️ 這是會改變對局狀態的動作，只在測試帳號使用。\
        自動模式下 end_kyoku 後會由引擎自動送，本工具供手動除錯。
        """
    static let inputSchema = MCPInputSchema(
        properties: [
            "awaitResponseMs": .integer("等待伺服器回應的毫秒數（預設 \(MCPArguments.inGameAwaitMs)，0 = 不等）")
        ],
        required: []
    )

    private let context: MCPContext

    init(context: MCPContext) {
        self.context = context
    }

    func execute(arguments: [String: Any]) async throws -> Any {
        let nakiContext = try context.naki()
        let spec = LiqiRequestBuilder.confirmNewRound()
        let awaitMs = arguments["awaitResponseMs"] as? Int ?? MCPArguments.inGameAwaitMs
        let outcome = await nakiContext.sendLiqi(spec, awaitResponseMs: awaitMs)
        return LiqiToolResult.dictionaryLoggingRejection(outcome, spec: spec)
    }
}

// MARK: - Vote Game End Tool

/// 投票提前結束對局：送 `voteGameEnd`
///
/// ⚠️ **破壞性**：發起「中途結束對局」的投票，不是唯讀查詢，也**不接進任何自動路徑**。
struct GameVoteEndTool: MCPTool {
    static let name = "game_vote_game_end"
    static let description = """
        送出 .lq.FastTest.voteGameEnd（ReqVoteGameEnd { yes }），投票提前結束對局。\
        ⚠️ 破壞性操作：會發起中途結束對局的投票，非唯讀查詢。只在測試帳號使用。\
        不接進任何自動路徑，需手動呼叫。yes 預設 true（投贊成票）。
        """
    static let inputSchema = MCPInputSchema(
        properties: [
            "yes": .boolean("是否投贊成票（預設 true）"),
            "awaitResponseMs": .integer("等待伺服器回應的毫秒數（預設 \(MCPArguments.inGameAwaitMs)，0 = 不等）")
        ],
        required: []
    )

    private let context: MCPContext

    init(context: MCPContext) {
        self.context = context
    }

    func execute(arguments: [String: Any]) async throws -> Any {
        let nakiContext = try context.naki()
        let yes = arguments["yes"] as? Bool ?? true
        let spec = LiqiRequestBuilder.voteGameEnd(yes: yes)
        let awaitMs = arguments["awaitResponseMs"] as? Int ?? MCPArguments.inGameAwaitMs
        let outcome = await nakiContext.sendLiqi(spec, awaitResponseMs: awaitMs)
        return LiqiToolResult.dictionaryLoggingRejection(outcome, spec: spec, extra: ["yes": yes])
    }
}
