//
//  GameStoreTests.swift
//  NakiTests
//
//  p3-1 回歸鎖：牌局資料只准有一份，而且寫入必須在**同一個 main runloop turn** 內就讀得到。
//
//  這批 test 取代 `GameStateManagerTests`。原本的問題有兩層：
//
//  1.（p0-3）`GameStateManager` 的每個 mutator 各包一層 `DispatchQueue.main.async`，
//     而呼叫端本來就在 MainActor 上——SwiftUI 讀 VM 鏡像拿到「這一幀」，
//     `/bot/status`、`/game/state` 讀 `GameStateManager` 拿到「上一幀」。
//  2.（p3-1）就算兩邊同幀，寫進去的東西本來就不一樣：VM 鏡像抄 `controller.botState`
//     （`isActive` = bot 物件是否存在），`GameStateManager.syncFrom` 硬寫 `isActive = true`；
//     `deleteNativeBot()` 也只重置其中一份的 `gameState`。同一個問題兩個答案。
//
//  所以這裡鎖三件事：合併後只剩一份（原始碼掃描）、寫入立即可讀（沒有 await 的斷言）、
//  以及「寫進去的值來自 controller，不是硬編的樂觀值」。
//
//  ⚠️ 驗不到的：SwiftUI 真的重畫了沒有、live 對局中兩個面是否逐幀一致（要實機對局）。
//

import XCTest

@testable import Naki

@MainActor
final class GameStoreTests: XCTestCase {

    // MARK: - apply（Bot 回應後的唯一寫入點）

    /// 新建的 `NativeBotController` 沒有 bot、kyoku 仍是 0，而 `GameState()` 的預設 kyoku 是 1。
    /// 這個差異讓「有沒有真的同步過」可被區分——不是兩邊剛好都是預設值的假綠燈。
    func testApplyIsReadableImmediately() {
        let store = GameStore()
        let controller = NativeBotController()

        // 前置：初始狀態確實是「還沒同步過」
        XCTAssertEqual(store.gameState.kyoku, 1, "GameState() 預設 kyoku 應為 1")
        XCTAssertFalse(store.botStatus.isActive)

        store.apply(controller: controller)

        // 沒有 await、沒有等下一個 runloop：呼叫回來就必須看得到
        XCTAssertEqual(store.gameState, controller.gameState)
        XCTAssertEqual(store.gameState.kyoku, 0,
                       "同步後應是 controller 的 kyoku(0)，不是 GameState() 預設的 1")
        XCTAssertEqual(store.tehaiTiles, controller.tehaiMjai)
        XCTAssertEqual(store.tsumoTile, controller.lastTsumo)
        XCTAssertEqual(store.recommendationCount, controller.lastRecommendations.count)
    }

    /// `isActive` 必須來自 controller（bot 物件是否存在），不得硬寫 true。
    ///
    /// 合併前 `/bot/status` 讀的 `GameStateManager.syncFrom` 就是硬寫 `true`：
    /// 只要同步過一次，Bot 就永遠「活著」，即使 bot 根本沒建立起來。
    /// 側欄讀的 VM 鏡像抄的是 `controller.botState`，於是兩邊講不同的話。
    func testApplyTakesIsActiveFromControllerNotOptimism() {
        let store = GameStore()
        let controller = NativeBotController()   // 沒有 createBot → bot == nil

        store.apply(controller: controller)

        XCTAssertFalse(controller.isInitialized, "前置：這個 controller 還沒有 bot")
        XCTAssertFalse(store.botStatus.isActive,
                       "isActive 是「bot 物件存在嗎」，不能因為同步過就宣稱 true")
        XCTAssertFalse(store.isInGame, "沒有 bot、kyoku 也還是 0，不可能在對局中")
    }

    /// `botStatus` 的可用動作旗標（最多七個）來自協定層 oplist（`/bot/status` 的 canXxx 資料面）
    func testApplyCarriesAvailableActionFlags() {
        let opStore = LiqiOperationStore.shared
        opStore.reset()
        defer { opStore.reset() }

        opStore.record(seat: 0,
                       operations: [LiqiOperation(type: .discard), LiqiOperation(type: .riichi)],
                       source: "test")

        let store = GameStore()
        store.apply(controller: NativeBotController())

        XCTAssertTrue(store.botStatus.canDiscard)
        XCTAssertTrue(store.botStatus.canRiichi)
        XCTAssertFalse(store.botStatus.canAgari)
        XCTAssertEqual(store.botStatus.modelName, "", "操作授權不代表本機模型已載入")
        XCTAssertNil(store.botStatus.loadedModel)
        XCTAssertNil(store.botStatus.inference)
    }

    // MARK: - 導出值

    /// `recommendationCount` 是 computed，不可能與列表長度漂移。
    ///
    /// 合併前 VM 與 `GameStateManager` 各存一份 stored `recommendationCount`，
    /// 都靠「寫完 recommendations 之後記得再寫一次」維持一致。
    func testRecommendationCountFollowsList() {
        let store = GameStore()
        XCTAssertEqual(store.recommendationCount, 0)

        store.recommendations = [
            Recommendation(tile: "5m", probability: 0.7, actionType: .discard),
            Recommendation(tile: "1p", probability: 0.2, actionType: .discard),
        ]
        XCTAssertEqual(store.recommendationCount, 2)

        store.recommendations = []
        XCTAssertEqual(store.recommendationCount, 0)
    }

    /// `isInGame`＝「Bot 存在 **且** 真的有局在跑」；只有 bot 不算（authGame 當下還沒發牌）
    func testIsInGameNeedsBothBotAndKyoku() {
        let store = GameStore()

        store.botStatus.isActive = true
        store.gameState.kyoku = 0
        XCTAssertFalse(store.isInGame, "kyoku 仍為 0（尚未 start_kyoku）時不算在局中")

        store.gameState.kyoku = 3
        XCTAssertTrue(store.isInGame)

        store.botStatus.isActive = false
        XCTAssertFalse(store.isInGame)
    }

    // MARK: - highlight（模式閘門）

    func testUpdateHighlightFollowsMode() {
        let store = GameStore()
        store.autoPlayMode = .recommend
        store.recommendations = [Recommendation(tile: "reach", probability: 0.9, actionType: .riichi)]
        let first = store.invalidateHighlight()
        XCTAssertNil(store.highlightedTile)
        store.acceptHighlight(["reach", "5m", "chi_0", "pon", "kan"], revision: first)
        XCTAssertEqual(store.highlightedTile, "5m")

        let latest = store.invalidateHighlight()
        store.acceptHighlight(["4m", "5mr"], revision: latest)
        store.acceptHighlight(["9p"], revision: first)
        XCTAssertEqual(store.highlightedTiles, ["4m", "5mr"])
        XCTAssertNil(store.highlightedTile)

        store.autoPlayMode = .off
        let hidden = store.invalidateHighlight()
        store.acceptHighlight(["2p"], revision: hidden)
        XCTAssertTrue(store.highlightedTiles.isEmpty)
    }

    func testApplyClearsHighlightWhenRecommendationHidden() {
        let store = GameStore()
        store.autoPlayMode = .recommend
        store.recommendations = [Recommendation(tile: "5m", probability: 0.9, actionType: .discard)]
        let first = store.invalidateHighlight()
        store.acceptHighlight(["5m"], revision: first)
        XCTAssertEqual(store.highlightedTile, "5m")
        store.apply(controller: NativeBotController())
        store.recommendations = [Recommendation(tile: "6m", probability: 0.9, actionType: .discard)]
        store.acceptHighlight(["5m"], revision: first)
        XCTAssertNil(store.highlightedTile)
    }

    // MARK: - clearAfterBotDeleted（deleteNativeBot 會直接呼叫）

    /// `deleteNativeBot()` 呼叫完就緊接著 `syncGameHighlight()`，中間沒有 await：
    /// 清除若被延後，那一輪高亮還會拿到上一局的推薦。
    func testClearAfterBotDeletedIsVisibleImmediately() {
        let store = GameStore()
        store.apply(controller: NativeBotController())
        store.botStatus.isActive = true
        store.recommendations = [Recommendation(tile: "5m", probability: 0.9, actionType: .discard)]
        store.tehaiTiles = ["1m", "2m"]
        store.tsumoTile = "3m"
        store.autoPlayMode = .recommend
        store.acceptHighlight(["5m"], revision: store.invalidateHighlight())
        XCTAssertEqual(store.highlightedTile, "5m")

        store.clearAfterBotDeleted()

        XCTAssertEqual(store.botStatus, BotStatus())
        XCTAssertTrue(store.recommendations.isEmpty)
        XCTAssertEqual(store.recommendationCount, 0)
        XCTAssertTrue(store.tehaiTiles.isEmpty)
        XCTAssertNil(store.tsumoTile)
        XCTAssertNil(store.highlightedTile)
        XCTAssertFalse(store.isInGame)
    }

    /// **`gameState` 不清**：它是 `autoPlaySeat` 的唯一來源，`deleteNativeBot()` 與
    /// 「下一個 bot 建好」之間隔著 await，那段期間把座位打回 0 會讓 resolver 的
    /// `seat_mismatch`（fail-closed）誤判整批 oplist。
    func testClearAfterBotDeletedKeepsSeatAndRound() {
        let store = GameStore()
        store.gameState.playerId = 2
        store.gameState.kyoku = 5
        store.gameState.honba = 3

        store.clearAfterBotDeleted()

        XCTAssertEqual(store.gameState.playerId, 2, "座位是 autoPlaySeat 的唯一來源，不得歸零")
        XCTAssertEqual(store.gameState.kyoku, 5)
        XCTAssertEqual(store.gameState.honba, 3)
    }

    /// 連線狀態與狀態列不屬於「一局的資料」，Bot 被刪不該把它們一起吃掉
    func testClearAfterBotDeletedKeepsConnectionAndStatusLine() {
        let store = GameStore()
        store.isConnected = true
        store.statusMessage = "已連線到雀魂服务器"

        store.clearAfterBotDeleted()

        XCTAssertTrue(store.isConnected)
        XCTAssertEqual(store.statusMessage, "已連線到雀魂服务器")
    }
}

// MARK: - 局況顯示與 controller 顯示狀態

/// `kyoku` 是場風內的局序（ju + 1，`MajsoulBridge.parseNewRound`），南場也是 1-4。
@MainActor
final class NativeBotDisplayStateTests: XCTestCase {

    func testKyokuDisplayNameFollowsBakaze() {
        var state = GameState()
        XCTAssertEqual(state.kyokuDisplayName, "東1局")
        state.kyoku = 3
        state.bakaze = .south
        XCTAssertEqual(state.kyokuDisplayName, "南3局", "南場 kyoku 仍是 1-4，不得顯示成東N局")
        state.bakaze = .west
        XCTAssertEqual(state.kyokuDisplayName, "西3局")
    }

    func testChiDisplayLabelClampsNegativeIndex() {
        let rec = Recommendation(actionType: .chi, probability: 0.5, label: "chi_-1")
        XCTAssertEqual(rec.displayLabel, "吃①")
    }

    /// 三麻 controller（雲端-only，不需要模型檔）並開一局，玩家 0 的起手為 `hand`
    private func makeController(hand: [String]) async throws -> NativeBotController {
        let controller = NativeBotController()
        try controller.createBot(playerId: 0, is3P: true)
        let filler = [String](repeating: "?", count: 13)
        _ = try await controller.react(event: [
            "type": "start_kyoku", "bakaze": "E", "kyoku": 1, "honba": 0, "kyotaku": 0,
            "scores": [35000, 35000, 35000], "dora_marker": "C", "oya": 0,
            "tehais": [hand, filler, filler]])
        return controller
    }

    private let hand = ["1m", "1m", "1m", "1m", "2m", "3m", "4p", "5p", "6p", "7s", "8s", "9s", "E"]

    /// 暗槓用的是手裡四張、剛摸的是別張：摸的那張要併回手牌，不能被嶺上牌蓋掉
    func testAnkanFromHandKeepsDrawnTile() async throws {
        let controller = try await makeController(hand: hand)
        _ = try await controller.react(event: ["type": "tsumo", "actor": 0, "pai": "S"])
        _ = try await controller.react(event: [
            "type": "ankan", "actor": 0, "consumed": ["1m", "1m", "1m", "1m"]])
        XCTAssertNil(controller.tsumo)
        XCTAssertEqual(controller.tehai.count, 10)
        XCTAssertTrue(controller.tehaiMjai.contains("S"), "剛摸的 S 不得消失")

        _ = try await controller.react(event: ["type": "tsumo", "actor": 0, "pai": "P"])
        XCTAssertEqual(controller.lastTsumo, "P")
        XCTAssertTrue(controller.tehaiMjai.contains("S"))
        XCTAssertEqual(controller.tehai.count, 10)
    }

    /// 剛摸的就是槓的第四張：tsumo 要清掉，不殘留
    func testAnkanUsingDrawnTileClearsTsumo() async throws {
        let controller = try await makeController(hand: [
            "1m", "1m", "1m", "2m", "3m", "4p", "5p", "6p", "7s", "8s", "9s", "E", "E"])
        _ = try await controller.react(event: ["type": "tsumo", "actor": 0, "pai": "1m"])
        _ = try await controller.react(event: [
            "type": "ankan", "actor": 0, "consumed": ["1m", "1m", "1m", "1m"]])
        XCTAssertNil(controller.tsumo)
        XCTAssertEqual(controller.tehai.count, 10)
        XCTAssertFalse(controller.tehaiMjai.contains("1m"))
    }

    /// 加槓：離開手牌的只有加上去的那張，consumed（先前碰出的三張）不在手裡
    func testKakanRemovesOnlyAddedTile() async throws {
        let controller = try await makeController(hand: [
            "1m", "2m", "3m", "4p", "5p", "6p", "7s", "8s", "9s", "E", "E", "S", "S"])
        _ = try await controller.react(event: ["type": "tsumo", "actor": 0, "pai": "P"])
        _ = try await controller.react(event: [
            "type": "kakan", "actor": 0, "pai": "1m", "consumed": ["1m", "1m", "1m"]])
        XCTAssertNil(controller.tsumo)
        XCTAssertFalse(controller.tehaiMjai.contains("1m"))
        XCTAssertTrue(controller.tehaiMjai.contains("P"))
        XCTAssertEqual(controller.tehai.count, 13)

        // 加上去的就是剛摸的那張
        _ = try await controller.react(event: ["type": "tsumo", "actor": 0, "pai": "2m"])
        _ = try await controller.react(event: [
            "type": "kakan", "actor": 0, "pai": "2m", "consumed": ["2m", "2m", "2m"]])
        XCTAssertNil(controller.tsumo)
        XCTAssertEqual(controller.tehai.count, 13)
        XCTAssertEqual(controller.tehaiMjai.filter { $0 == "2m" }.count, 1, "手裡原有的那張 2m 不能被一起移除")
    }

    func testDoraAndReachAcceptedUpdateDisplayState() async throws {
        let controller = try await makeController(hand: hand)
        XCTAssertEqual(controller.doraMarkers.map(\.mjaiString), ["C"])

        _ = try await controller.react(event: ["type": "dora", "dora_marker": "2m"])
        XCTAssertEqual(controller.doraMarkers.map(\.mjaiString), ["C", "2m"])

        _ = try await controller.react(event: ["type": "reach_accepted", "actor": 1])
        XCTAssertEqual(controller.scores[1], 34000)
        XCTAssertEqual(controller.kyotaku, 1)
    }

    /// 已有寶牌再連翻兩張（連槓）：每張都要累積，順序不變
    func testMultipleDoraFlipsAccumulate() async throws {
        let controller = try await makeController(hand: hand)
        _ = try await controller.react(event: ["type": "dora", "dora_marker": "2m"])
        _ = try await controller.react(event: ["type": "dora", "dora_marker": "3p"])
        _ = try await controller.react(event: ["type": "dora", "dora_marker": "4s"])
        XCTAssertEqual(controller.doraMarkers.map(\.mjaiString), ["C", "2m", "3p", "4s"])
    }
}

// MARK: - 結構鎖（合併後只准有一份）

/// 「四份拷貝 → 兩份」是結構性約束，型別系統看不見，只能掃原始碼。
///
/// 掃法與 `PlatformDivergenceTests` 同一套：跳過純註解行，只看會被編譯的程式碼。
final class SingleGameStoreSourceTests: XCTestCase {

    private func commandSourceRoot() throws -> URL {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // NakiTests/
            .deletingLastPathComponent()   // repo root
            .appendingPathComponent("command")
        guard FileManager.default.fileExists(atPath: root.path) else {
            throw XCTSkip("找不到原始碼目錄 \(root.path)（repo 被搬走時這個鎖失效）")
        }
        return root
    }

    private func codeLines(in root: URL) -> [(file: String, line: Int, text: String)] {
        var out: [(String, Int, String)] = []
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        else { return out }
        for case let url as URL in walker where url.pathExtension == "swift" {
            guard let source = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let relative = url.path.replacingOccurrences(of: root.path + "/", with: "")
            for (index, raw) in source.split(separator: "\n", omittingEmptySubsequences: false)
                .enumerated() {
                let trimmed = raw.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") { continue }
                out.append((relative, index + 1, String(raw)))
            }
        }
        return out
    }

    /// `GameStateManager` 整個型別已刪除，不得有任何殘留引用
    func testGameStateManagerIsGone() throws {
        let root = try commandSourceRoot()
        let hits = codeLines(in: root).filter { $0.text.contains("GameStateManager") }

        XCTAssertTrue(
            hits.isEmpty,
            "`GameStateManager` 已被 `GameStore` 取代，不該再出現；實際: "
                + hits.map { "\($0.file):\($0.line)" }.joined(separator: ", "))
    }

    /// 狀態層與組裝層不得再自己存一份牌局資料——鏡像屬性正是雙重真實來源的載體。
    ///
    /// p3-4：掃描範圍從 `ViewModels/` 擴到 `App/`（組裝點）與 `Services/Web/`
    /// （頁面 service）——view model 已刪除，鏡像如果要復活會長在這兩個地方。
    func testStateHoldersDeclareNoMirrorState() throws {
        let root = try commandSourceRoot()
        let scanned = ["ViewModels/", "App/", "Services/Web/"]
        let mirrors = ["statusMessage", "isConnected", "recommendationCount", "gameState",
                       "botStatus", "recommendations", "tehaiTiles", "tsumoTile",
                       "highlightedTile", "highlightedTiles"]
        let declaration = try NSRegularExpression(
            pattern: #"var\s+(\#(mirrors.joined(separator: "|")))\s*(:|=)"#)

        let hits = codeLines(in: root)
            .filter { line in scanned.contains { line.file.hasPrefix($0) } }
            .filter { $0.file != "ViewModels/GameStore.swift" }
            .filter { line in
                let range = NSRange(line.text.startIndex..., in: line.text)
                return declaration.firstMatch(in: line.text, range: range) != nil
            }

        XCTAssertTrue(
            hits.isEmpty,
            "牌局狀態只准宣告在 `GameStore`；實際: "
                + hits.map { "\($0.file):\($0.line)" }.joined(separator: ", "))
    }
}
