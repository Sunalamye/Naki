//
//  CloudBotTests.swift
//  NakiTests
//
//  `CloudBot` 裝飾器的整合測試：stub 本地引擎＋mock HTTP，驗整條 overlay
//  流程——本地閘門、覆蓋、fallback、斷路器、立直兩段、null reaction、
//  重連重放抑制。這是 protocol 抽象的直接紅利：前一版 overlay 住在
//  `NativeBotController` 裡時，這些路徑只能拆成元件各測一角。
//

import XCTest

@testable import Naki

// MARK: - Stub 本地引擎

@MainActor
private final class StubEngine: MahjongBot {
    var identity = BotIdentity(name: "stub", displayName: "Stub",
                               supports3P: false, isLocal: true)
    /// 依呼叫順序回放；用完回 nil（非決策點）
    var script: [BotReaction] = []
    var failNext = false
    private(set) var reactCalls = 0
    private(set) var resetCalls = 0

    func react(events: [[String: Any]]) async throws -> BotReaction? {
        reactCalls += 1
        if failNext {
            failNext = false
            throw NativeBotError.invalidEvent
        }
        return script.isEmpty ? nil : script.removeFirst()
    }

    func reset() { resetCalls += 1 }

    nonisolated deinit {}
}

/// 讓 URLProtocol 的回呼（背景執行緒）拿得到測試建立的 Task
private final class TaskBox: @unchecked Sendable {
    var task: Task<BotReaction?, Error>?
}

// MARK: - Tests

@MainActor
final class CloudBotTests: XCTestCase {

    private var sequence: UInt64 = 0

    private func makeCloudBot(local: StubEngine, enabled: Bool = true,
                              model4P: String = "4p-x", now: @escaping () -> Date = Date.init,
                              canDecline: @escaping () -> Bool = { false }) -> CloudBot {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudMockURLProtocol.self]
        return CloudBot(
            local: local, playerId: 0, is3P: false,
            configProvider: {
                CloudInferenceConfig(enabled: enabled,
                                     baseURL: "http://mock.test",
                                     apiKey: "SECRETKEY",
                                     model4P: model4P, model3P: "")
            },
            serverAuthorization: { _ in true }, canDecline: canDecline,
            clientConfiguration: config, now: now)
    }

    private func localDahai(_ pai: String) -> BotReaction {
        BotReaction(action: ["type": "dahai", "actor": 0, "pai": pai, "tsumogiri": false],
                    recommendations: [Recommendation(tile: pai, probability: 0.5,
                                                     actionType: .discard)],
                    source: "local")
    }

    /// 餵開局（start_game + start_kyoku）讓視窗可上傳；stub 對它們回 nil
    private func feedOpening(_ bot: CloudBot) async throws {
        _ = try await bot.react(events: [["type": "start_game", "id": 0,
                                          "names": ["A", "B", "C", "D"]]])
        _ = try await bot.react(events: [["type": "start_kyoku", "kyoku": 1,
                                          "bakaze": "E"]])
    }

    private func decide(_ bot: CloudBot, local: StubEngine,
                        reaction: BotReaction? = nil) async throws -> BotReaction? {
        if let reaction { local.script.append(reaction) }
        sequence += 1
        return try await bot.react(events: [
            ["type": "tsumo", "actor": 0, "pai": "1m", MJAIEventKey.oplistSequence: sequence]
        ])
    }

    // MARK: identity

    /// 設定生效後：本地引擎支援三麻就維持 true；否則只看雲端是否選了 3p 模型
    func test_identity_supports3P_followsLocalOrCloud3pModel() async throws {
        for (localSupports, model3P, expected) in [(true, "", true), (false, "", false),
                                                    (false, "3p-x", true), (false, "\n", false)] {
            CloudMockURLProtocol.reset(script: [(500, "", [:])])
            let local = StubEngine()
            local.identity = BotIdentity(name: "stub", displayName: "Stub",
                                         supports3P: localSupports, isLocal: true)
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [CloudMockURLProtocol.self]
            let bot = CloudBot(
                local: local, playerId: 0, is3P: false,
                configProvider: {
                    CloudInferenceConfig(enabled: true, baseURL: "http://mock.test",
                                         apiKey: "SECRETKEY", model4P: "4p-x", model3P: model3P)
                },
                serverAuthorization: { _ in true },
                clientConfiguration: config)
            try await feedOpening(bot)
            _ = try await decide(bot, local: local, reaction: localDahai("1m"))
            XCTAssertEqual(bot.identity.supports3P, expected, "local=\(localSupports) model3P=\(model3P)")
        }
    }

    // MARK: 閘門

    func test_nonDecisionPoints_neverCallAPI() async throws {
        CloudMockURLProtocol.reset(script: [])
        let local = StubEngine()
        let bot = makeCloudBot(local: local)
        try await feedOpening(bot)
        XCTAssertTrue(CloudMockURLProtocol.captured.isEmpty,
                      "本地回 nil＝非決策點，連 API 都不該打")
    }

    func test_disabledConfig_staysFullyLocal() async throws {
        CloudMockURLProtocol.reset(script: [])
        let local = StubEngine()
        let bot = makeCloudBot(local: local, enabled: false)
        try await feedOpening(bot)
        let result = try await decide(bot, local: local, reaction: localDahai("1m"))
        XCTAssertEqual(result?.source, "local")
        XCTAssertTrue(CloudMockURLProtocol.captured.isEmpty)
        XCTAssertNil(bot.cloudHost)
    }

    /// 強制手（完整合法集單元素，最常見＝立直後的摸切）：本地回答、零 API
    /// 呼叫、斷路器與 fallback 可視化全不動；下一個非強制決策照常問雲端
    ///（Akagi #227/#228）
    func test_forcedMove_answersLocally_withoutAPICall() async throws {
        CloudMockURLProtocol.reset(script: [
            (200, #"{"reaction":{"type":"dahai","actor":0,"pai":"5p","tsumogiri":true},"#
                + #""candidates":[],"model":"4p-x"}"#, [:]),
        ])
        let local = StubEngine()
        let bot = makeCloudBot(local: local)
        try await feedOpening(bot)

        let forced = try await decide(
            bot, local: local,
            reaction: BotReaction(
                action: ["type": "dahai", "actor": 0, "pai": "1m", "tsumogiri": true],
                recommendations: [Recommendation(tile: "1m", probability: 1.0,
                                                 actionType: .discard)],
                source: "local", forced: true))
        XCTAssertEqual(forced?.source, "local")
        XCTAssertEqual(forced?.recommendations.first?.displayTile, "1m")
        XCTAssertTrue(CloudMockURLProtocol.captured.isEmpty, "強制手不得花 API call")
        XCTAssertEqual(bot.cloudFallbackStreak, 0, "本地回答強制手不是 fallback")
        XCTAssertFalse(bot.cloudDegraded)

        // 跳過只限強制手本身：下一個非強制決策照常問雲端
        let normal = try await decide(bot, local: local, reaction: localDahai("2m"))
        XCTAssertEqual(normal?.source, "cloud:4p-x")
        XCTAssertEqual(CloudMockURLProtocol.captured.count, 1)
    }

    func test_incompleteWindow_neverCallsAPI() async throws {
        CloudMockURLProtocol.reset(script: [])
        let local = StubEngine()
        let bot = makeCloudBot(local: local)
        // 局中途啟動：沒有 start_game
        _ = try await bot.react(events: [["type": "start_kyoku", "kyoku": 3]])
        let result = try await decide(bot, local: local, reaction: localDahai("1m"))
        XCTAssertEqual(result?.source, "local", "殘缺視窗寧可本地，不上傳偽裝完整的流")
        XCTAssertTrue(CloudMockURLProtocol.captured.isEmpty)
    }

    // MARK: 覆蓋與請求塑形

    func test_decisionPoint_overridesWithCloudDecision() async throws {
        CloudMockURLProtocol.reset(script: [
            (200, #"{"reaction":{"type":"dahai","actor":0,"pai":"5p","tsumogiri":false},"#
                + #""candidates":[{"action":"dahai:5p","prob":0.9}],"model":"4p-x"}"#, [:]),
        ])
        let local = StubEngine()
        let bot = makeCloudBot(local: local)
        try await feedOpening(bot)
        let result = try await decide(bot, local: local, reaction: localDahai("1m"))

        XCTAssertEqual(result?.source, "cloud:4p-x")
        XCTAssertEqual(result?.recommendations.first?.displayTile, "5p")
        XCTAssertEqual(result?.action?["type"] as? String, "dahai")
        XCTAssertEqual(bot.cloudHost, "mock.test")

        // 請求塑形：內部欄位被剝除、批次含決策點、bearer 在 header
        let (request, body) = CloudMockURLProtocol.captured[0]
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"),
                       "Bearer SECRETKEY")
        let json = try JSONSerialization.jsonObject(with: body) as? [String: Any]
        let events = json?["events"] as? [[String: Any]]
        XCTAssertEqual(events?.count, 3, "start_game + start_kyoku + tsumo")
        XCTAssertNil(events?[0]["id"], "start_game 的 Naki 內部座位欄位不上傳")
        XCTAssertEqual(events?[2]["type"] as? String, "tsumo")
    }

    // MARK: fallback 與斷路器

    func test_apiFailure_fallsBackToLocal_andBreakerSuppressesNextDecision() async throws {
        CloudMockURLProtocol.reset(script: [
            (500, #"{"error":"boom"}"#, [:]),
        ])
        let local = StubEngine()
        let bot = makeCloudBot(local: local)
        try await feedOpening(bot)

        let first = try await decide(bot, local: local, reaction: localDahai("1m"))
        XCTAssertEqual(first?.source, "local", "API 失敗必須沿用本地決策")
        XCTAssertEqual(first?.recommendations.first?.displayTile, "1m")
        XCTAssertEqual(CloudMockURLProtocol.captured.count, 1)

        // 斷路器（5s 視窗）內的下一個決策：不再打 API、照走本地
        let second = try await decide(bot, local: local, reaction: localDahai("2m"))
        XCTAssertEqual(second?.source, "local")
        XCTAssertEqual(CloudMockURLProtocol.captured.count, 1,
                       "退避視窗內不得再付一次逾時")
    }

    /// 層級：CloudBot 整條 overlay（mock HTTP）。雲端回 `0m` 這類非 MJAI 牌的吃 → 沿用本地決策
    func test_chiReactionWithNonMJAITile_fallsBackToLocal() async throws {
        CloudMockURLProtocol.reset(script: [
            (200, #"{"reaction":{"type":"chi","actor":0,"pai":"0m","consumed":["6m","7m"],"target":3},"#
                + #""candidates":[{"action":"chi_low","prob":0.9}],"model":"4p-x"}"#, [:]),
        ])
        let local = StubEngine()
        let bot = makeCloudBot(local: local)
        try await feedOpening(bot)

        let result = try await decide(bot, local: local, reaction: localDahai("1m"))
        XCTAssertEqual(result?.source, "local", "無法映射的雲端 chi 必須沿用本地決策")
        XCTAssertEqual(result?.recommendations.first?.displayTile, "1m")
        XCTAssertEqual(CloudMockURLProtocol.captured.count, 1)
    }

    func test_nullReaction_fallsBackToLocal_withoutTrippingBreaker() async throws {
        CloudMockURLProtocol.reset(script: [
            (200, "{}", [:]),
            (200, #"{"reaction":{"type":"dahai","actor":0,"pai":"5p","tsumogiri":true},"#
                + #""candidates":[],"model":"4p-x"}"#, [:]),
        ])
        let local = StubEngine()
        let bot = makeCloudBot(local: local)
        try await feedOpening(bot)

        let first = try await decide(bot, local: local, reaction: localDahai("1m"))
        XCTAssertEqual(first?.source, "local", "null reaction＝事件流不同步 → 本地")

        // HTTP 有來回＝伺服器可達，不開斷路器：下一個決策照打 API
        let second = try await decide(bot, local: local, reaction: localDahai("2m"))
        XCTAssertEqual(second?.source, "cloud:4p-x")
        XCTAssertEqual(CloudMockURLProtocol.captured.count, 2)
    }

    /// 決策被取消（換局／重連）＝沒問到雲端，不是雲端壞了：斷路器與 fallback 計數都不動，
    /// 下一個正常決策照問雲端
    func testCancelledReactDoesNotTripBreaker() async throws {
        let cloud = (200, #"{"reaction":{"type":"dahai","actor":0,"pai":"5p","tsumogiri":true},"#
            + #""candidates":[],"model":"4p-x"}"#, [String: String]())
        CloudMockURLProtocol.reset(script: [cloud, cloud])
        let local = StubEngine()
        let bot = makeCloudBot(local: local)
        try await feedOpening(bot)

        // MainActor 上建立的 Task 在本測試下一次 await 才開跑，此時已是取消狀態
        let cancelled = Task { try await decide(bot, local: local, reaction: localDahai("1m")) }
        cancelled.cancel()
        let first = try await cancelled.value
        XCTAssertEqual(first?.source, "local", "取消的決策沿用本地，不採雲端結果")
        XCTAssertEqual(bot.cloudFallbackStreak, 0, "取消不是 fallback")
        XCTAssertFalse(bot.cloudDegraded)

        let second = try await decide(bot, local: local, reaction: localDahai("2m"))
        XCTAssertEqual(second?.source, "cloud:4p-x", "斷路器未開：下一個決策照問雲端")
    }

    // MARK: 立直兩段式

    func test_reachTwoStep_insertsCloudDiscard() async throws {
        CloudMockURLProtocol.reset(script: [
            (200, #"{"reaction":{"type":"reach","actor":0},"#
                + #""candidates":[{"action":"reach","prob":0.9}],"model":"4p-x"}"#, [:]),
            (200, #"{"reaction":{"type":"dahai","actor":0,"pai":"9p","tsumogiri":false},"#
                + #""candidates":[{"action":"dahai:9p","prob":0.8}],"model":"4p-x"}"#, [:]),
        ])
        let local = StubEngine()
        let bot = makeCloudBot(local: local)
        try await feedOpening(bot)
        let result = try await decide(bot, local: local, reaction: localDahai("1m"))

        XCTAssertEqual(result?.source, "cloud:4p-x")
        XCTAssertEqual(result?.recommendations.first?.actionType, .riichi)
        let firstDiscard = result?.recommendations.first { $0.actionType == .discard }
        XCTAssertEqual(firstDiscard?.displayTile, "9p",
                       "executor 的宣言牌取第一個 discard——必須是第二段解出的那張")

        // 第二段請求：事件流尾端附上裸 reach
        XCTAssertEqual(CloudMockURLProtocol.captured.count, 2)
        let (_, body) = CloudMockURLProtocol.captured[1]
        let json = try JSONSerialization.jsonObject(with: body) as? [String: Any]
        let last = (json?["events"] as? [[String: Any]])?.last
        XCTAssertEqual(last?["type"] as? String, "reach")
        XCTAssertEqual(last?["actor"] as? Int, 0)
    }

    func test_reachSecondCallFailure_abandonsCloudEntirely() async throws {
        CloudMockURLProtocol.reset(script: [
            (200, #"{"reaction":{"type":"reach","actor":0},"candidates":[],"model":"4p-x"}"#, [:]),
            (500, #"{"error":"flaky"}"#, [:]),
        ])
        let local = StubEngine()
        let bot = makeCloudBot(local: local)
        try await feedOpening(bot)
        let result = try await decide(bot, local: local, reaction: localDahai("1m"))
        XCTAssertEqual(result?.source, "local",
                       "第二段失敗＝整個決策退回本地（不做半雲半本地拼裝，decisions D3）")
        XCTAssertEqual(result?.recommendations.first?.displayTile, "1m")

        // 非 429 的第二段失敗＝伺服器不穩：斷路器要開，退避視窗內不再打 API
        XCTAssertTrue(bot.cloudDegraded, "500 跟進失敗必須開斷路器")
        let second = try await decide(bot, local: local, reaction: localDahai("2m"))
        XCTAssertEqual(second?.source, "local")
        XCTAssertEqual(CloudMockURLProtocol.captured.count, 2,
                       "退避視窗內不得再付一次逾時")
    }

    /// 立直兩段是毫秒內連發：第二段 429＝burst rate-limit，不是伺服器掛
    ///（Akagi #227）。短暫等待重試一次，成功則雲端決策照用、不留退化痕跡。
    func test_reachSecondCall429_retriesOnce_andKeepsCloudDecision() async throws {
        CloudMockURLProtocol.reset(script: [
            (200, #"{"reaction":{"type":"reach","actor":0},"#
                + #""candidates":[{"action":"reach","prob":0.9}],"model":"4p-x"}"#, [:]),
            (429, #"{"error":"rate limited"}"#, ["Retry-After": "0"]),
            (200, #"{"reaction":{"type":"dahai","actor":0,"pai":"9p","tsumogiri":false},"#
                + #""candidates":[{"action":"dahai:9p","prob":0.8}],"model":"4p-x"}"#, [:]),
        ])
        let local = StubEngine()
        let bot = makeCloudBot(local: local)
        try await feedOpening(bot)
        let result = try await decide(bot, local: local, reaction: localDahai("1m"))

        XCTAssertEqual(result?.source, "cloud:4p-x")
        let firstDiscard = result?.recommendations.first { $0.actionType == .discard }
        XCTAssertEqual(firstDiscard?.displayTile, "9p", "重試成功＝第二段解出的捨牌照用")
        XCTAssertEqual(CloudMockURLProtocol.captured.count, 3, "429 之後恰重試一次")
        XCTAssertFalse(bot.cloudDegraded, "burst 429 不是伺服器掛，不得留下退化痕跡")
    }

    /// 二連 429：這一手退回本地（D3 不變），但斷路器不開——rate limit 的
    /// 伺服器是可達的，開退避會把接下來幾手一起賠進去（Akagi #227 的損害鏈）
    func test_reachSecondCallDouble429_fallsBackLocally_withoutTrippingBreaker() async throws {
        CloudMockURLProtocol.reset(script: [
            (200, #"{"reaction":{"type":"reach","actor":0},"candidates":[],"model":"4p-x"}"#, [:]),
            (429, #"{"error":"rate limited"}"#, ["Retry-After": "0"]),
            (429, #"{"error":"rate limited"}"#, ["Retry-After": "0"]),
            (200, #"{"reaction":{"type":"dahai","actor":0,"pai":"5p","tsumogiri":true},"#
                + #""candidates":[],"model":"4p-x"}"#, [:]),
        ])
        let local = StubEngine()
        let bot = makeCloudBot(local: local)
        try await feedOpening(bot)

        let first = try await decide(bot, local: local, reaction: localDahai("1m"))
        XCTAssertEqual(first?.source, "local", "二連 429＝這一手退回本地（D3）")
        XCTAssertFalse(bot.cloudDegraded, "429 不得開斷路器")

        let second = try await decide(bot, local: local, reaction: localDahai("2m"))
        XCTAssertEqual(second?.source, "cloud:4p-x", "下一手照常問雲端——斷路器沒開的直接證據")
        XCTAssertEqual(CloudMockURLProtocol.captured.count, 4)
    }

    /// 第二段在 429 退避期間被取消（換局／重連）：取消不是雲端故障，不得開斷路器。
    /// 取消後再發一次請求會因 Task 已取消而失敗，舊寫法會把那次失敗記成 `recordFailure`。
    func testCancelledReachDiscardDoesNotTripBreaker() async throws {
        CloudMockURLProtocol.reset(script: [
            (200, #"{"reaction":{"type":"reach","actor":0},"candidates":[],"model":"4p-x"}"#, [:]),
            (429, #"{"error":"rate limited"}"#, ["Retry-After": "1"]),
            (200, #"{"reaction":{"type":"dahai","actor":0,"pai":"5p","tsumogiri":true},"#
                + #""candidates":[],"model":"4p-x"}"#, [:]),
        ])
        let local = StubEngine()
        let bot = makeCloudBot(local: local)
        try await feedOpening(bot)

        local.script.append(localDahai("1m"))
        let decision = Task { try await decide(bot, local: local) }
        for _ in 0..<400 where CloudMockURLProtocol.captured.count < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(CloudMockURLProtocol.captured.count, 2, "第二段請求（回 429）還沒送出")
        decision.cancel()
        let cancelled = try await decision.value

        XCTAssertEqual(cancelled?.source, "local", "取消的第二段＝這一手退回本地")
        XCTAssertFalse(bot.cloudDegraded, "取消不得開斷路器")
        XCTAssertEqual(CloudMockURLProtocol.captured.count, 2, "取消後不得再發第三次請求")
        let next = try await decide(bot, local: local, reaction: localDahai("2m"))
        XCTAssertEqual(next?.source, "cloud:4p-x", "下一手照常問雲端——斷路器沒開的直接證據")
    }

    /// 同上，但取消落在第二段請求飛行中：失敗走 catch-all，不得記進斷路器
    func testCancelledReachDiscardInFlightDoesNotTripBreaker() async throws {
        CloudMockURLProtocol.reset(script: [
            (200, #"{"reaction":{"type":"reach","actor":0},"candidates":[],"model":"4p-x"}"#, [:]),
            (200, #"{"reaction":{"type":"dahai","actor":0,"pai":"9p","tsumogiri":false},"candidates":[],"model":"4p-x"}"#, [:]),
            (200, #"{"reaction":{"type":"dahai","actor":0,"pai":"5p","tsumogiri":true},"#
                + #""candidates":[],"model":"4p-x"}"#, [:]),
        ])
        let local = StubEngine()
        let bot = makeCloudBot(local: local)
        try await feedOpening(bot)

        let box = TaskBox()
        CloudMockURLProtocol.onRequest = { count in if count == 2 { box.task?.cancel() } }
        local.script.append(localDahai("1m"))
        let decision = Task { try await decide(bot, local: local) }
        box.task = decision
        let cancelled = try await decision.value
        CloudMockURLProtocol.onRequest = nil

        XCTAssertEqual(cancelled?.source, "local", "第二段被取消＝這一手退回本地")
        XCTAssertFalse(bot.cloudDegraded, "取消不得開斷路器")
        let next = try await decide(bot, local: local, reaction: localDahai("2m"))
        XCTAssertEqual(next?.source, "cloud:4p-x", "下一手照常問雲端——斷路器沒開的直接證據")
    }

    /// Retry-After 是第三方可控的輸入：負數／NaN／Inf 曾讓 `UInt64(seconds * 1e9)` trap
    func test_reachSecondCall429_hostileRetryAfter_doesNotCrash() async throws {
        for header in ["-1", "nan", "-inf", "inf", "1e300"] {
            CloudMockURLProtocol.reset(script: [
                (200, #"{"reaction":{"type":"reach","actor":0},"candidates":[],"model":"4p-x"}"#, [:]),
                (429, #"{"error":"rate limited"}"#, ["Retry-After": header]),
                (200, #"{"reaction":{"type":"dahai","actor":0,"pai":"9p","tsumogiri":false},"#
                    + #""candidates":[{"action":"dahai:9p","prob":0.8}],"model":"4p-x"}"#, [:]),
            ])
            let local = StubEngine()
            let bot = makeCloudBot(local: local)
            try await feedOpening(bot)
            let result = try await decide(bot, local: local, reaction: localDahai("1m"))
            XCTAssertEqual(result?.source, "cloud:4p-x", "Retry-After: \(header) 應視同缺席並重試")
            XCTAssertEqual(CloudMockURLProtocol.captured.count, 3)
        }
    }

    func testReplayBudgetIsConsumedEvenIfLocalThrows() async throws {
        CloudMockURLProtocol.reset(script: [(200, #"{"reaction":{"type":"dahai","pai":"5p"}}"#, [:])])
        let local = StubEngine()
        let bot = makeCloudBot(local: local)
        try await feedOpening(bot)
        bot.suppressCloud(forNextEvents: 1)
        local.failNext = true
        do {
            _ = try await decide(bot, local: local)
            XCTFail("本地錯誤必須往上傳")
        } catch NativeBotError.invalidEvent {}
        XCTAssertTrue(CloudMockURLProtocol.captured.isEmpty)
        let live = try await decide(bot, local: local, reaction: localDahai("1m"))
        XCTAssertEqual(live?.source, "cloud:4p-x")
        XCTAssertEqual(CloudMockURLProtocol.captured.count, 1)
    }

    func testHybridWithoutSequenceKeepsLocalDecisionButNeverCallsCloud() async throws {
        CloudMockURLProtocol.reset(script: [])
        let local = StubEngine()
        let bot = makeCloudBot(local: local)
        try await feedOpening(bot)
        local.script = [localDahai("1m")]
        let result = try await bot.react(events: [["type": "tsumo", "actor": 0, "pai": "1m"]])
        XCTAssertEqual(result?.source, "local")
        XCTAssertTrue(CloudMockURLProtocol.captured.isEmpty)
        XCTAssertEqual(bot.fallbackStreak, 0)
    }

    func testOwnDaiminkanAndEmptyDecisionCannotTriggerCloud() async throws {
        CloudMockURLProtocol.reset(script: [])
        let local = StubEngine()
        let bot = makeCloudBot(local: local)
        try await feedOpening(bot)
        local.script = [localDahai("5p")]
        let empty = BotReaction(action: nil, recommendations: [], source: "local")
        let first = try await bot.react(events: [
            ["type": "dahai", "actor": 1, "pai": "1m", MJAIEventKey.oplistSequence: UInt64(7)],
            ["type": "daiminkan", "actor": 0, "pai": "1m", "consumed": ["1m", "1m", "1m"]]
        ])
        XCTAssertNil(first)
        let second = try await decide(bot, local: local, reaction: empty)
        XCTAssertNil(second)
        XCTAssertTrue(CloudMockURLProtocol.captured.isEmpty)
        XCTAssertFalse(bot.cloudDegraded)
        XCTAssertEqual(bot.fallbackStreak, 0)
    }

    func testMissingReactionWithRankedNoneKeepsLocalDecision() async throws {
        let missing = #"{"candidates":[{"action":"none","prob":1.0}]}"#
        let explicit = #"{"reaction":null,"candidates":[{"action":"none","prob":1.0}]}"#
        CloudMockURLProtocol.reset(script: [(200, missing, [:]), (200, explicit, [:])])
        let local = StubEngine()
        let bot = makeCloudBot(local: local, canDecline: { true })
        try await feedOpening(bot)
        local.script = [localDahai("5p"), localDahai("5p")]
        var claim: [[String: Any]] = [
            ["type": "dahai", "actor": 1, "pai": "5p", "tsumogiri": true,
             MJAIEventKey.oplistSequence: UInt64(9)]
        ]
        let absent = try await bot.react(events: claim)
        XCTAssertEqual(absent?.source, "local")
        claim[0][MJAIEventKey.oplistSequence] = UInt64(10)
        let valid = try await bot.react(events: claim)
        XCTAssertEqual(valid?.source, "cloud:4p-x")
        XCTAssertEqual(valid?.action?["type"] as? String, "none")
        XCTAssertEqual(CloudMockURLProtocol.captured.count, 2)
    }

    func testNullWithRankedPassOnlyWorksForARealClaim() async throws {
        let response = #"{"reaction":null,"candidates":[{"action":"none","prob":0.82},{"action":"pon","prob":0.18}]}"#
        CloudMockURLProtocol.reset(script: [(200, response, [:]), (200, response, [:]),
            (200, #"{"reaction":null,"candidates":[{"action":"pon","prob":0.82},{"action":"none","prob":0.18}]}"#, [:])])
        let local = StubEngine()
        var mayPass = true
        let bot = makeCloudBot(local: local, canDecline: { mayPass })
        try await feedOpening(bot)
        var claim: [[String: Any]] = [["type": "dahai", "actor": 1, "pai": "5p", "tsumogiri": true,
                                       MJAIEventKey.oplistSequence: UInt64(9)]]
        local.script = [localDahai("5p")]
        let passed = try await bot.react(events: claim)
        XCTAssertEqual(passed?.source, "cloud:4p-x")
        XCTAssertEqual(passed?.action?["type"] as? String, "none")
        XCTAssertEqual(passed?.recommendations.first?.actionType, Recommendation.ActionType.none)
        XCTAssertEqual(passed?.recommendations.first?.probability, 0.82)
        mayPass = false
        let own = try await decide(bot, local: local, reaction: localDahai("1m"))
        XCTAssertEqual(own?.source, "local")
        mayPass = true
        claim[0][MJAIEventKey.oplistSequence] = UInt64(10)
        local.script = [localDahai("5p")]
        let ambiguous = try await bot.react(events: claim)
        XCTAssertEqual(ambiguous?.source, "local")
        XCTAssertEqual(CloudMockURLProtocol.captured.count, 3)
    }

    func testModelChangedDuringRequestDiscardsPreviousAnswer() async throws {
        let reply = #"{"reaction":{"type":"dahai","pai":"1p"}}"#
        CloudMockURLProtocol.reset(script: [(200, reply, [:]), (200, reply, [:])])
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudMockURLProtocol.self]
        let local = StubEngine()
        let bot = CloudBot(local: local, playerId: 0, is3P: false, configProvider: {
            CloudInferenceConfig(enabled: true, baseURL: "http://mock.test", apiKey: "TESTONLY",
                                 model4P: CloudMockURLProtocol.captured.isEmpty ? "old" : "new", model3P: "")
        }, serverAuthorization: { $0 == 8 || $0 == 9 }, clientConfiguration: config)
        try await feedOpening(bot)
        local.script = [localDahai("5p"), localDahai("5p")]
        let stale = try await bot.react(events: [
            ["type": "tsumo", "actor": 0, "pai": "5p", MJAIEventKey.oplistSequence: UInt64(8)]
        ])
        XCTAssertEqual(stale?.source, "local")
        XCTAssertEqual(bot.fallbackStreak, 0)
        XCTAssertFalse(bot.cloudDegraded)
        let current = try await bot.react(events: [
            ["type": "tsumo", "actor": 0, "pai": "5p", MJAIEventKey.oplistSequence: UInt64(9)]
        ])
        XCTAssertEqual(current?.source, "cloud:new")
        XCTAssertEqual(CloudMockURLProtocol.captured.count, 2)
    }

    func testAuthorizationLostDuringReachSkipsFollowUpAndDoesNotTripBreaker() async throws {
        CloudMockURLProtocol.reset(script: [(200, #"{"reaction":{"type":"reach"}}"#, [:])])
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudMockURLProtocol.self]
        let local = StubEngine()
        let bot = CloudBot(local: local, playerId: 0, is3P: false, configProvider: {
            CloudInferenceConfig(enabled: true, baseURL: "http://mock.test",
                                 apiKey: "TESTONLY", model4P: "4p-x", model3P: "")
        }, serverAuthorization: { $0 == 8 && CloudMockURLProtocol.captured.isEmpty }, clientConfiguration: config)
        try await feedOpening(bot)
        local.script = [localDahai("5p")]
        let result = try await bot.react(events: [
            ["type": "tsumo", "actor": 0, "pai": "5p", MJAIEventKey.oplistSequence: UInt64(8)]
        ])
        XCTAssertEqual(result?.source, "local")
        XCTAssertEqual(CloudMockURLProtocol.captured.count, 1)
        XCTAssertEqual(bot.fallbackStreak, 0)
        XCTAssertFalse(bot.cloudDegraded)
    }

    func testAnonymousValidationReportAndNoticeDeduplication() async throws {
        let code = "quota_" + UUID().uuidString
        let body = #"{"reaction":{"type":"dahai","pai":"5p"},"message":{"code":"\#(code)","level":"warn","text":"PrivateEcho SECRETKEY"}}"#
        CloudMockURLProtocol.reset(script: [
            (200, body, [:]), (200, body, [:]), (200, body, [:]),
            (422, #"{"error":"PrivateEcho SECRETKEY"}"#, [:])
        ])
        let local = StubEngine()
        let bot = makeCloudBot(local: local)
        // 記憶體日誌以 main.async 發佈，等同一佇列的屏障再讀，不能用固定 sleep 猜時序。
        func flushLog() async {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        func notices() -> Int { LogManager.shared.entries.filter { $0.message.contains(code) }.count }
        try await feedOpening(bot)
        for _ in 0..<2 { _ = try await decide(bot, local: local, reaction: localDahai("1m")) }
        await flushLog()
        XCTAssertEqual(notices(), 1)
        try await feedOpening(bot)
        _ = try await decide(bot, local: local, reaction: localDahai("1m"))
        await flushLog()
        XCTAssertEqual(notices(), 2)
        let value = try await decide(bot, local: local, reaction: localDahai("1m"))
        XCTAssertEqual(value?.source, "local")
        XCTAssertTrue(bot.cloudDegraded)
        await flushLog()
        let logs = LogManager.shared.entries.suffix(35).map(\.message)
        XCTAssertTrue(logs.contains { $0.contains("HTTP 422 events=4 tail=start_game start_kyoku tsumo tsumo") })
        XCTAssertFalse(logs.contains { $0.contains("PrivateEcho") })
        XCTAssertEqual(CloudBot.eventSummary([["type": "tsumo", "actor": 2, "pai": "5pr"],
                                              ["type": "PrivateEcho", "name": "sensitive"]]), "events=2 tail=tsumo ?")
        XCTAssertNil(CloudServerNotice(["code": "bad\nline"], key: ""))
        XCTAssertNil(CloudServerNotice(["code": "echoSECRETKEY"], key: "SECRETKEY"))
    }

    // MARK: 重連重放抑制

    func test_resyncSuppression_skipsCloudForReplayedEvents_thenResumes() async throws {
        CloudMockURLProtocol.reset(script: [
            (200, #"{"reaction":{"type":"dahai","actor":0,"pai":"5p","tsumogiri":true},"#
                + #""candidates":[],"model":"4p-x"}"#, [:]),
        ])
        let local = StubEngine()
        let bot = makeCloudBot(local: local)
        try await feedOpening(bot)

        // 接下來 1 個事件是重放：即使是決策點也不打 API
        bot.suppressCloud(forNextEvents: 1)
        let replayed = try await decide(bot, local: local, reaction: localDahai("1m"))
        XCTAssertEqual(replayed?.source, "local")
        XCTAssertTrue(CloudMockURLProtocol.captured.isEmpty,
                      "重放期間的決策不得重問伺服器")

        // 重放結束：下一個 live 決策恢復雲端
        let live = try await decide(bot, local: local, reaction: localDahai("2m"))
        XCTAssertEqual(live?.source, "cloud:4p-x")
        XCTAssertEqual(CloudMockURLProtocol.captured.count, 1)
    }

    // MARK: fallback 可視化（cloudDegraded / cloudFallbackStreak）

    /// 失敗→streak 累加＋degraded 亮；恢復→雙雙歸零（rollback 狀態要讓人看得到）。
    /// 恢復路徑用「改設定＝明確重試」觸發（reconcile 會 reset 斷路器），
    /// 不能靠真的等 5 秒退避視窗。
    func test_fallbackStreak_countsFailures_andResetsOnSuccess() async throws {
        CloudMockURLProtocol.reset(script: [
            (500, #"{"error":"boom"}"#, [:]),
            (200, #"{"reaction":{"type":"dahai","actor":0,"pai":"5p","tsumogiri":true},"#
                + #""candidates":[],"model":"4p-x"}"#, [:]),
        ])
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudMockURLProtocol.self]
        var model = "4p-x"
        let local = StubEngine()
        let bot = CloudBot(
            local: local, playerId: 0, is3P: false,
            configProvider: {
                CloudInferenceConfig(enabled: true, baseURL: "http://mock.test",
                                     apiKey: "SECRETKEY",
                                     model4P: model, model3P: "")
            },
            serverAuthorization: { _ in true },
            clientConfiguration: config)
        try await feedOpening(bot)
        XCTAssertEqual(bot.cloudFallbackStreak, 0)

        _ = try await decide(bot, local: local, reaction: localDahai("1m"))
        XCTAssertEqual(bot.cloudFallbackStreak, 1, "雲端失敗的決策要累計")
        XCTAssertTrue(bot.cloudDegraded, "斷路器開了＝退化中")

        // 斷路器 5s 視窗內的下一手：不打 API、照樣算 fallback
        _ = try await decide(bot, local: local, reaction: localDahai("2m"))
        XCTAssertEqual(bot.cloudFallbackStreak, 2)

        // 改設定＝明確的「現在再試一次」→ 斷路器歸零 → 下一手成功 → 全部復位
        model = "4p-y"
        _ = try await decide(bot, local: local, reaction: localDahai("3m"))
        XCTAssertEqual(bot.cloudFallbackStreak, 0, "雲端恢復後 streak 歸零")
        XCTAssertFalse(bot.cloudDegraded)
    }

    /// 雲端未設定（disabled）不算 fallback——streak 恆 0、無退化警示
    func test_fallbackStreak_staysZeroWhenCloudNotConfigured() async throws {
        CloudMockURLProtocol.reset(script: [])
        let local = StubEngine()
        let bot = makeCloudBot(local: local, enabled: false)
        try await feedOpening(bot)
        _ = try await decide(bot, local: local, reaction: localDahai("1m"))
        XCTAssertEqual(bot.cloudFallbackStreak, 0)
        XCTAssertFalse(bot.cloudDegraded)
    }

    // MARK: 雲端-only（三麻，2026-08-05：本地模型不啟動）

    private func makeCloudOnlyBot(authorized: Bool = true) -> CloudBot {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudMockURLProtocol.self]
        return CloudBot(
            local: nil, playerId: 0, is3P: true,
            configProvider: {
                CloudInferenceConfig(enabled: true,
                                     baseURL: "http://mock.test",
                                     apiKey: "SECRETKEY",
                                     model4P: "", model3P: "3p-x")
            },
            serverAuthorization: { _ in authorized },
            clientConfiguration: config)
    }

    private func feedSanmaOpening(_ bot: CloudBot) async throws {
        _ = try await bot.react(events: [["type": "start_game", "id": 0,
                                          "names": ["A", "B", "C"]]])
        _ = try await bot.react(events: [["type": "start_kyoku", "kyoku": 1]])
    }

    /// 決策點由 oplist 驅動：帶 oplistSequence 的事件恰觸發一次雲端；
    /// 同授權 pending 期間的後續事件不重複觸發
    func test_cloudOnly_consultsExactlyOncePerOplistSequence() async throws {
        CloudMockURLProtocol.reset(script: [
            (200, #"{"reaction":{"type":"kita","actor":0,"pai":"N"},"#
                + #""candidates":[{"action":"nukidora","prob":0.5}],"model":"3p-x"}"#, [:]),
        ])
        let bot = makeCloudOnlyBot()
        try await feedSanmaOpening(bot)
        XCTAssertTrue(CloudMockURLProtocol.captured.isEmpty,
                      "沒有伺服器授權的事件不觸發雲端")

        let reaction = try await bot.react(events: [
            ["type": "tsumo", "actor": 0, "pai": "N",
             MJAIEventKey.oplistSequence: UInt64(7)]])
        XCTAssertEqual(reaction?.source, "cloud:3p-x")
        XCTAssertEqual(reaction?.recommendations.first?.actionType, .kita)
        XCTAssertEqual(CloudMockURLProtocol.captured.count, 1)

        // 同一批授權（同 seq）不重問；無 seq 的事件也不問
        _ = try await bot.react(events: [
            ["type": "tsumo", "actor": 0, "pai": "1m",
             MJAIEventKey.oplistSequence: UInt64(7)]])
        _ = try await bot.react(events: [["type": "dahai", "actor": 1, "pai": "2m",
                                          "tsumogiri": true]])
        XCTAssertEqual(CloudMockURLProtocol.captured.count, 1)
    }

    /// 同一批事件共用同一個 seq，決策事件不是第一個：非決策事件不得消耗 seq，
    /// 否則雲端被問在 `start_kyoku`／`reach_accepted` 上（視窗尾巴不是決策點），
    /// 真正的決策事件被「同 seq 已問過」跳過。
    func test_cloudOnly_nonDecisionEventsDoNotConsumeSequence() async throws {
        let seq = UInt64(9)
        for prefix in [["type": "start_kyoku", "kyoku": 1] as [String: Any],
                       ["type": "reach_accepted", "actor": 1]] {
            CloudMockURLProtocol.reset(script: [
                (200, #"{"reaction":{"type":"kita","actor":0,"pai":"N"},"#
                    + #""candidates":[{"action":"nukidora","prob":0.5}],"model":"3p-x"}"#, [:]),
            ])
            let bot = makeCloudOnlyBot()
            _ = try await bot.react(events: [["type": "start_game", "id": 0,
                                              "names": ["A", "B", "C"]]])
            _ = try await bot.react(events: [["type": "start_kyoku", "kyoku": 1]])

            var first = prefix
            first[MJAIEventKey.oplistSequence] = seq
            let skipped = try await bot.react(events: [first])
            XCTAssertNil(skipped)
            XCTAssertTrue(CloudMockURLProtocol.captured.isEmpty,
                          "\(prefix["type"] ?? "?") 不是決策點，不得問雲端")

            let decision = try await bot.react(events: [
                ["type": "tsumo", "actor": 0, "pai": "N", MJAIEventKey.oplistSequence: seq]])
            XCTAssertEqual(decision?.source, "cloud:3p-x", "同批的 tsumo 才是決策點")
            XCTAssertEqual(CloudMockURLProtocol.captured.count, 1)

            // 同 seq 的後續事件仍只問一次
            _ = try await bot.react(events: [
                ["type": "tsumo", "actor": 0, "pai": "1m", MJAIEventKey.oplistSequence: seq]])
            XCTAssertEqual(CloudMockURLProtocol.captured.count, 1)
        }
    }

    /// 雲端-only 路徑的取消：沒問到雲端不是 fallback，斷路器也不動，下一批授權照問
    func testCancelledCloudOnlyReactDoesNotCountFallback() async throws {
        let kita = (200, #"{"reaction":{"type":"kita","actor":0,"pai":"N"},"#
            + #""candidates":[{"action":"nukidora","prob":0.5}],"model":"3p-x"}"#, [String: String]())
        CloudMockURLProtocol.reset(script: [kita, kita])
        let bot = makeCloudOnlyBot()
        try await feedSanmaOpening(bot)

        func tsumo(_ seq: UInt64) -> [[String: Any]] {
            [["type": "tsumo", "actor": 0, "pai": "N", MJAIEventKey.oplistSequence: seq]]
        }
        let cancelled = Task { try await bot.react(events: tsumo(5)) }
        cancelled.cancel()
        let first = try await cancelled.value
        XCTAssertNil(first, "取消的決策不採雲端結果")
        XCTAssertEqual(bot.cloudFallbackStreak, 0, "取消不是 fallback")
        XCTAssertFalse(bot.cloudDegraded)

        let second = try await bot.react(events: tsumo(6))
        XCTAssertEqual(second?.source, "cloud:3p-x", "斷路器未開：下一批授權照問雲端")
    }

    /// 雲端失敗＝本手誠實沒有推薦（不會有本地無效輸出頂上）
    func test_cloudOnly_failureYieldsNoRecommendation() async throws {
        CloudMockURLProtocol.reset(script: [(500, #"{"error":"boom"}"#, [:])])
        let bot = makeCloudOnlyBot()
        try await feedSanmaOpening(bot)
        let reaction = try await bot.react(events: [
            ["type": "tsumo", "actor": 0, "pai": "N",
             MJAIEventKey.oplistSequence: UInt64(3)]])
        XCTAssertNil(reaction, "三麻雲端失敗不得產生任何推薦")
    }

    /// 授權已被消化（autopass 競態）→ 不問雲端
    func test_cloudOnly_consumedAuthorizationSkipsCloud() async throws {
        CloudMockURLProtocol.reset(script: [])
        let bot = makeCloudOnlyBot(authorized: false)
        try await feedSanmaOpening(bot)
        let reaction = try await bot.react(events: [
            ["type": "tsumo", "actor": 0, "pai": "N",
             MJAIEventKey.oplistSequence: UInt64(3)]])
        XCTAssertNil(reaction)
        XCTAssertTrue(CloudMockURLProtocol.captured.isEmpty)
    }

    // MARK: syncGame 重放（授權已被取代的過期決策點）

    /// 重放的歷史決策：seq 早被後續動作取代（只有最新那批仍是 pending）→ 不問雲端，
    /// 只有最後一個（當前）決策點才問。四麻走本地引擎當閘門，三麻走雲端-only。
    func test_staleAuthorization_skipsCloud_onlyCurrentDecisionAsks() async throws {
        CloudMockURLProtocol.reset(script: [
            (200, #"{"reaction":{"type":"dahai","actor":0,"pai":"5p","tsumogiri":true},"#
                + #""candidates":[],"model":"4p-x"}"#, [:]),
        ])
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudMockURLProtocol.self]
        let local = StubEngine()
        let bot = CloudBot(
            local: local, playerId: 0, is3P: false,
            configProvider: {
                CloudInferenceConfig(enabled: true, baseURL: "http://mock.test",
                                     apiKey: "SECRETKEY", model4P: "4p-x", model3P: "")
            },
            serverAuthorization: { $0 == 9 },
            clientConfiguration: config)
        try await feedOpening(bot)

        func tsumo(seq: UInt64) -> [[String: Any]] {
            [["type": "tsumo", "actor": 0, "pai": "1m", MJAIEventKey.oplistSequence: seq]]
        }
        local.script = [localDahai("1m"), localDahai("2m")]
        let stale = try await bot.react(events: tsumo(seq: 5))
        XCTAssertEqual(stale?.source, "local", "過期授權的歷史決策沿用本地")
        XCTAssertTrue(CloudMockURLProtocol.captured.isEmpty)

        let current = try await bot.react(events: tsumo(seq: 9))
        XCTAssertEqual(current?.source, "cloud:4p-x")
        XCTAssertEqual(CloudMockURLProtocol.captured.count, 1)
    }

    func test_cloudOnly_staleAuthorizationSkipsCloud() async throws {
        CloudMockURLProtocol.reset(script: [])
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudMockURLProtocol.self]
        let bot = CloudBot(
            local: nil, playerId: 0, is3P: true,
            configProvider: {
                CloudInferenceConfig(enabled: true, baseURL: "http://mock.test",
                                     apiKey: "SECRETKEY", model4P: "", model3P: "3p-x")
            },
            serverAuthorization: { $0 == 9 },
            clientConfiguration: config)
        try await feedSanmaOpening(bot)
        let reaction = try await bot.react(events: [
            ["type": "tsumo", "actor": 0, "pai": "N", MJAIEventKey.oplistSequence: UInt64(5)]])
        XCTAssertNil(reaction)
        XCTAssertTrue(CloudMockURLProtocol.captured.isEmpty)
    }

    // MARK: reset

    func test_reset_forwardsToLocal_andClearsWindow() async throws {
        CloudMockURLProtocol.reset(script: [])
        let local = StubEngine()
        let bot = makeCloudBot(local: local)
        try await feedOpening(bot)
        bot.reset()
        XCTAssertEqual(local.resetCalls, 1)
        // 視窗清掉之後就是殘缺流：決策點不打 API
        let result = try await decide(bot, local: local, reaction: localDahai("1m"))
        XCTAssertEqual(result?.source, "local")
        XCTAssertTrue(CloudMockURLProtocol.captured.isEmpty)
    }
}

extension CloudBotTests {
    func testReachBackoffCountsWholeDecisionsAndResetsOnlyAfterSuccess() async throws {
        let reach = (200, #"{"reaction":{"type":"reach","actor":0},"candidates":[],"model":"4p-x"}"#, [String: String]())
        let failure = (503, #"{"error":"fixture"}"#, [String: String]())
        let discard = (200, #"{"reaction":{"type":"dahai","actor":0,"pai":"1m"},"model":"4p-x"}"#, [String: String]())
        defer { CloudMockURLProtocol.reset(script: []) }
        let local = StubEngine()
        var instant = Date(timeIntervalSince1970: 100)
        let bot = makeCloudBot(local: local, now: { instant })
        try await feedOpening(bot)

        func attempt(after seconds: TimeInterval, _ responses: [(Int, String, [String: String])],
                     success: Bool = false) async throws {
            instant.addTimeInterval(seconds)
            CloudMockURLProtocol.reset(script: responses)
            let answer = try await decide(bot, local: local, reaction: localDahai("1m"))
            XCTAssertEqual(CloudMockURLProtocol.captured.count, responses.count)
            XCTAssertEqual(answer?.source.hasPrefix("cloud:"), success)
            XCTAssertEqual(bot.cloudDegraded, !success)
        }

        try await attempt(after: 0, [reach, failure])
        try await attempt(after: 4, [])
        try await attempt(after: 1, [reach, failure])
        try await attempt(after: 9, [])
        try await attempt(after: 1, [reach, discard], success: true)
        XCTAssertEqual(bot.fallbackStreak, 0)
        try await attempt(after: 0, [failure])
        try await attempt(after: 5, [discard], success: true)
    }
}
extension CloudBotTests {
    func testRuleRebuildSendsOnlyTheAuthorizedTailOnce() async throws {
        let operations = LiqiOperationStore()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let stream = MJAIEventStream(recorder: GameRecorder(directory: dir))
        stream.startNewGame()
        defer { stream.stopConsumer() }
        let offer = operations.record(seat: 0, operations: [.init(type: .discard)])
        let events: [[String: Any]] = [
            ["type":"start_game", "id":0, "names":["a","b","c","d"], MJAIEventKey.matchLength:"east",
             MJAIEventKey.temporaryLength:true],
            ["type":"start_kyoku", "kyoku":1, "bakaze":"E"],
            ["type":"tsumo", "actor":0, "pai":"1m", MJAIEventKey.oplistSequence:offer.sequence]
        ]
        for event in events { stream.emit(event) }
        for phase in ["history", "temporary", "expired"] {
            let local = StubEngine()
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [CloudMockURLProtocol.self]
            let bot = CloudBot(local: local, playerId: 0, is3P: false, configProvider: {
                .init(enabled: true, baseURL: "http://mock.test", apiKey: "fixture", model4P: "4p-x", model3P: "")
            }, serverAuthorization: { operations.pending?.sequence == $0 }, canDecline: { false },
               clientConfiguration: config)
            CloudMockURLProtocol.reset(script: [(200, #"{"reaction":{"type":"dahai","pai":"5p"},"model":"4p-x"}"#, [:])])
            defer { CloudMockURLProtocol.reset(script: []) }
            let history = stream.historyCount(reconsidering: phase == "history" ? nil : offer)
            bot.suppressCloud(forNextEvents: history)
            for event in events.dropLast() { _ = try await bot.react(events: [event]) }
            XCTAssertTrue(CloudMockURLProtocol.captured.isEmpty)
            if phase == "expired" { operations.markCurrentHandled() }
            local.script = [localDahai("1m"), localDahai("1m")]
            let last = try XCTUnwrap(events.last)
            let result = try await bot.react(events: [last])
            XCTAssertEqual(result?.source, phase == "temporary" ? "cloud:4p-x" : "local")
            if phase == "temporary" {
                let request = try XCTUnwrap(CloudMockURLProtocol.captured.first)
                let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: request.body) as? [String: Any])
                let history = try XCTUnwrap(body["events"] as? [[String: Any]])
                XCTAssertEqual(history.map { $0["type"] as? String }, ["start_game","start_kyoku","tsumo"])
                XCTAssertFalse(history.flatMap(\.keys).contains { $0.hasPrefix("__naki") })
                _ = try await bot.react(events: [last])
            }
            XCTAssertEqual(CloudMockURLProtocol.captured.count, phase == "temporary" ? 1 : 0, phase)
        }
    }
}
