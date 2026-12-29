//
//  AutoPlayActionExecutorTests.swift
//  NakiTests
//
//  7-case 動作 switch 收斂成單一 executor 之後的回歸鎖（p2-1）。
//
//  收斂前這個 switch 有三份拷貝，而且已經漂移——Legacy 那份沒有任何診斷輸出、
//  沒有「吃的組合對照不到」的警告。要防止它再度分岔，唯一有效的手段是讓
//  **兩條路徑呼叫的是同一個有測試的函式**，而不是「請下次記得同步改」。
//
//  斷言刻意落在**位元組**上：「呼叫過 sender」不等於「送出的是那個動作」。
//  payload hex 對照 docs/protocol/liqi.json 的欄位編號（與 LiqiActionSenderTests 同一組）。
//

import XCTest

@testable import Naki

final class AutoPlayActionExecutorTests: XCTestCase {

    // MARK: - 共用

    /// 送出成功時 JS 端的回報形狀（實測 `{success:true, bytes, socketId}`）
    private func ok() -> LiqiRawSendResult {
        LiqiRawSendResult(success: true, detail: "socket=0 bytes=26")
    }

    /// base64 → hex。吃 optional：一個 request 都沒送出去時不要 index out of range
    /// 把 test host 打掉，那會讓「哪一條斷言先破」看不出來。
    private func hex(_ base64: String?) -> String {
        guard let base64 else { return "(未送出)" }
        return LiqiEncoder.hexString([UInt8](Data(base64Encoded: base64) ?? Data()))
    }

    /// 建一個會記下每次送出 base64 的 sender
    @MainActor
    private func recordingSender(success: Bool = true,
                                 captured: @escaping (String) -> Void) -> LiqiActionSender {
        let sender = LiqiActionSender()
        sender.sendHandler = { base64 in
            captured(base64)
            return success ? self.ok() : .failure("no_open_majsoul_connection")
        }
        return sender
    }

    /// 吃的推薦：executor 從 `chiVariant` 讀變體，不再解析 `tile` 字串
    private func chiRecommendation(_ variant: Int?) -> Recommendation {
        Recommendation(tile: variant.map { "chi_\($0)" } ?? "chi", probability: 1,
                       actionType: .chi, chiVariant: variant)
    }

    @MainActor
    func testExactCloudMeldMapsToWireIndexIncludingRedAndKanChoices() async throws {
        typealias Case = (LiqiOperationType, [String], [String: Any], String, String?)
        let cases: [Case] = [
            (.chi, ["4m|5m", "0m|4m"], ["type": "chi", "pai": "3m", "consumed": ["4m", "5mr"]], "08021001", "3m"),
            (.pon, ["0p|5p", "5p|5p"], ["type": "pon", "pai": "5p", "consumed": ["5p", "5p"]], "08031001", "5p"),
            (.pon, ["5p|5p", "0p|5p"], ["type": "pon", "pai": "5p", "consumed": ["5p", "5pr"]], "08031001", "5p"),
            (.ankan, ["1m|1m|1m|1m", "5s|5s|0s|5s"],
             ["type": "ankan", "consumed": ["5sr", "5s", "5s", "5s"]], "08041001", nil),
            (.minkan, ["5s|5s|5s", "0s|5s|5s"],
             ["type": "daiminkan", "pai": "5s", "consumed": ["5s", "5sr", "5s"]], "08051001", "5s"),
            (.kakan, ["1m", "0p"], ["type": "kakan", "pai": "5pr", "consumed": ["5p", "5p", "5p"]], "08061001", nil),
            (.kakan, ["1z|1z|1z|1z", "2z|2z|2z|2z"],
             ["type": "kakan", "pai": "S", "consumed": ["S", "S", "S"]], "08061001", nil)
        ]
        for (type, choices, reaction, suffix, tile) in cases {
            let store = LiqiOperationStore()
            let op = store.record(seat: 0, operations: [.init(type: type, combination: choices)], contextTile: tile)
            let row = try XCTUnwrap(CloudDecisionMapper.recommendations(reaction: reaction, candidates: [],
                                                                        reachDiscard: nil)?.first)
            XCTAssertEqual(row.consumed, reaction["consumed"] as? [String])
            var sent: [String] = []
            let sender = recordingSender { sent.append($0) }
            let result = await AutoPlayActionExecutor.execute(
                action: row.actionType, tile: row.displayTile, snapshot: op, recommendations: [row],
                sender: sender, store: store, awaitResponseMs: 0, echoTimeoutMs: 0)
            XCTAssertEqual(result?.success, true, "\(type)")
            XCTAssertEqual(sent.count, 1)
            XCTAssertTrue(hex(sent.first).hasSuffix(suffix), "\(type) \(hex(sent.first))")
            XCTAssertEqual(sender.lastResult?.method, type.channel.method)
            XCTAssertNil(store.pending)
        }
    }

    @MainActor
    func testMeldMismatchAndAmbiguityNeverConsumeTheOffer() async throws {
        let store = LiqiOperationStore()
        var sent = 0
        let sender = recordingSender { _ in sent += 1 }
        let exact = Recommendation(tile: "pon", probability: 1, actionType: .pon, consumed: ["5p", "5pr"])
        let chi = chiRecommendation(0)
        let pon = Recommendation(actionType: .pon, probability: 1)
        let kan = Recommendation(tile: "kan", probability: 1, actionType: .kan, kanKind: .ankan)
        let cases: [(Recommendation, LiqiOperationType, [String])] = [
            (exact, .pon, ["5p|5p"]),
            (Recommendation(tile: "pon", probability: 1, actionType: .pon,
                            consumed: ["5p", "5s"]), .pon, []),
            (Recommendation(tile: "kan", probability: 1, actionType: .kan,
                            consumed: ["5p", "5p", "5p"]), .ankan, ["5p"]),
            (pon, .pon, ["5p|0p", "5p|5p"]),
            (chi, .chi, ["4m|5m", "4m|0m"]),
            (chi, .chi, ["4p|5m"]),
            (kan, .ankan, ["1m|1m|1m|1m", "2s|2s|2s|2s"])
        ]
        for (row, type, choices) in cases {
            let op = store.record(seat: 0, operations: [.init(type: type, combination: choices)],
                                  contextTile: type == .chi ? "3m" : nil)
            let result = await AutoPlayActionExecutor.execute(
                action: row.actionType, tile: row.displayTile, snapshot: op, recommendations: [row],
                sender: sender, store: store, awaitResponseMs: 0, echoTimeoutMs: 0)
            XCTAssertNil(result)
            XCTAssertEqual(store.pending, op)
        }
        XCTAssertEqual(sent, 0)
        let equivalent = store.record(seat: 0, operations: [.init(type: .pon, combination: ["5p|0p", "0p|5p"])])
        XCTAssertEqual(equivalent.meldChoice(for: exact)?.index, 0)
    }

    // MARK: - 每一個 case 送出的是哪一種 request

    /// 打牌：MJAI `5m` → 雀魂 `5m`；tsumoTile 相同時 moqie=true（field 5 = `28 01`）
    @MainActor
    func testDiscardSendsSelfOperationAndHonoursMoqie() async {
        let store = LiqiOperationStore()
        var captured: [String] = []
        let sender = recordingSender { captured.append($0) }
        let snapshot = store.record(seat: 0,
                                    operations: [LiqiOperation(type: .discard)],
                                    source: "test")

        let result = await AutoPlayActionExecutor.execute(
            action: .discard, tile: "5m", snapshot: snapshot, recommendations: [],
            tsumoTile: "5m", sender: sender, store: store, awaitResponseMs: 0, echoTimeoutMs: 0)

        XCTAssertEqual(result?.success, true)
        XCTAssertEqual(sender.lastResult?.method, ".lq.FastTest.inputOperation")
        XCTAssertTrue(hex(captured.first).hasSuffix("08011a02356d2801"),
                      "摸切必須帶 moqie=true，實際 bytes=\(hex(captured.first))")
        XCTAssertNil(store.pending, "送出成功才消化這批 oplist")
    }

    /// 拔北兩種情境：剛摸到北（含嶺上、立直後）要帶 moqie=true——只帶 type 的 `080b`
    /// 在房 30887／13364 都沒被執行；北早已在手（摸到別張或沒有摸牌）不帶 moqie，
    /// 這是 13364 三次成功的形狀。
    @MainActor
    func testKitaSendsBabeiWithMoqieFromTsumo() async {
        for (tsumo, payload) in [("N", "080b2801"), ("5p", "080b"), (nil, "080b")] {
            let store = LiqiOperationStore()
            var captured: [String] = []
            let sender = recordingSender { captured.append($0) }
            let snapshot = store.record(seat: 0, operations: [LiqiOperation(type: .babei)], source: "test")

            let result = await AutoPlayActionExecutor.execute(
                action: .kita, tile: "kita", snapshot: snapshot, recommendations: [],
                tsumoTile: tsumo, sender: sender, store: store, awaitResponseMs: 0, echoTimeoutMs: 0)

            XCTAssertEqual(result?.success, true)
            XCTAssertEqual(sender.lastResult?.method, ".lq.FastTest.inputOperation")
            XCTAssertTrue(hex(captured.first).hasSuffix("12\(String(format: "%02x", payload.count / 2))\(payload)"),
                          "tsumo=\(tsumo ?? "nil") 實際 bytes=\(hex(captured.first))")
        }
    }

    /// 九種九牌：ReqSelfOperation type=10（kyushu），成功才消化 oplist
    @MainActor
    func testRyukyokuGoesThroughExecutor() async {
        let store = LiqiOperationStore()
        var captured: [String] = []
        let sender = recordingSender { captured.append($0) }
        let snapshot = store.record(seat: 0, operations: [LiqiOperation(type: .kyushu)], source: "test")

        let result = await AutoPlayActionExecutor.execute(
            action: .ryukyoku, tile: "", snapshot: snapshot, recommendations: [],
            sender: sender, store: store, awaitResponseMs: 0, echoTimeoutMs: 0)

        XCTAssertEqual(result?.success, true)
        XCTAssertEqual(sender.lastResult?.method, ".lq.FastTest.inputOperation")
        XCTAssertTrue(hex(captured.first).hasSuffix("1202080a"),
                      "九種九牌是 type=10，實際 bytes=\(hex(captured.first))")
        XCTAssertNil(store.pending, "送出成功才消化這批 oplist")
    }

    /// 非摸切：tsumoTile 不同就不能帶 moqie（proto3 省略 false）
    @MainActor
    func testDiscardWithoutMoqieOmitsField() async {
        let store = LiqiOperationStore()
        var captured: [String] = []
        let sender = recordingSender { captured.append($0) }
        let snapshot = store.record(seat: 0,
                                    operations: [LiqiOperation(type: .discard)],
                                    source: "test")

        await AutoPlayActionExecutor.execute(
            action: .discard, tile: "5m", snapshot: snapshot, recommendations: [],
            tsumoTile: "1p", sender: sender, store: store, awaitResponseMs: 0, echoTimeoutMs: 0)

        XCTAssertTrue(hex(captured.first).hasSuffix("08011a02356d"),
                      "手切不可以宣稱摸切，實際 bytes=\(hex(captured.first))")
    }

    /// 立直：宣言牌取推薦裡機率最高的打牌（type=7 + tile）
    @MainActor
    func testRiichiUsesTopDiscardRecommendationAsDeclarationTile() async {
        let store = LiqiOperationStore()
        var captured: [String] = []
        let sender = recordingSender { captured.append($0) }
        let snapshot = store.record(seat: 0,
                                    operations: [LiqiOperation(type: .discard),
                                                 LiqiOperation(type: .riichi)],
                                    source: "test")

        let result = await AutoPlayActionExecutor.execute(
            action: .riichi, tile: "riichi", snapshot: snapshot,
            recommendations: [Recommendation(tile: "3s", probability: 0.9, actionType: .discard)],
            sender: sender, store: store, awaitResponseMs: 0, echoTimeoutMs: 0)

        XCTAssertEqual(result?.success, true)
        XCTAssertTrue(hex(captured.first).hasSuffix("08071a023373"),
                      "立直必須帶宣言牌 3s，實際 bytes=\(hex(captured.first))")
        XCTAssertNil(store.pending)
    }

    /// 吃：`chi_1`（被吃的牌在中間）要對到 combination 裡的正確索引，不是照 mortal 的序號
    @MainActor
    func testChiMapsMortalVariantToMajsoulCombinationIndex() async {
        let store = LiqiOperationStore()
        var captured: [String] = []
        let sender = recordingSender { captured.append($0) }
        // 吃 3m：索引 0 是 chi_high(1m|2m)、索引 1 是 chi_mid(2m|4m)
        let snapshot = store.record(
            seat: 0,
            operations: [LiqiOperation(type: .chi, combination: ["1m|2m", "2m|4m"])],
            contextTile: "3m",
            source: "test")

        await AutoPlayActionExecutor.execute(
            action: .chi, tile: "chi_1", snapshot: snapshot, recommendations: [chiRecommendation(1)],
            sender: sender, store: store, awaitResponseMs: 0, echoTimeoutMs: 0)

        XCTAssertEqual(sender.lastResult?.method, ".lq.FastTest.inputChiPengGang")
        XCTAssertTrue(hex(captured.first).hasSuffix("08021001"),
                      "chi_1 必須對到 index=1，實際 bytes=\(hex(captured.first))")
    }

    /// 變體讀推薦的 `chiVariant`，不解析 `tile` 字串：兩者不一致時以欄位為準
    @MainActor
    func testChiReadsVariantFromRecommendationNotTileString() async {
        let store = LiqiOperationStore()
        var captured: [String] = []
        let sender = recordingSender { captured.append($0) }
        let snapshot = store.record(
            seat: 0,
            operations: [LiqiOperation(type: .chi, combination: ["1m|2m", "2m|4m"])],
            contextTile: "3m",
            source: "test")

        await AutoPlayActionExecutor.execute(
            action: .chi, tile: "chi_0", snapshot: snapshot, recommendations: [chiRecommendation(1)],
            sender: sender, store: store, awaitResponseMs: 0, echoTimeoutMs: 0)

        XCTAssertTrue(hex(captured.first).hasSuffix("08021001"),
                      "chiVariant=1 必須對到 index=1，實際 bytes=\(hex(captured.first))")
    }

    /// 推薦清單開頭不是吃（例如先有一列打牌）時，仍從吃的那一列取變體
    @MainActor
    func testChiVariantIsTakenFromTheChiRowNotTheFirstRow() async {
        let store = LiqiOperationStore()
        var captured: [String] = []
        let sender = recordingSender { captured.append($0) }
        let snapshot = store.record(
            seat: 0,
            operations: [LiqiOperation(type: .chi, combination: ["1m|2m", "2m|4m"])],
            contextTile: "3m",
            source: "test")
        let recommendations = [Recommendation(tile: "5m", probability: 0.6, actionType: .discard),
                               chiRecommendation(1)]

        await AutoPlayActionExecutor.execute(
            action: .chi, tile: "chi_1", snapshot: snapshot, recommendations: recommendations,
            sender: sender, store: store, awaitResponseMs: 0, echoTimeoutMs: 0)

        XCTAssertTrue(hex(captured.first).hasSuffix("08021001"),
                      "吃的那一列 chiVariant=1 必須對到 index=1，實際 bytes=\(hex(captured.first))")
    }

    /// 已知變體與唯一組合相反時不能改吃另一組。
    @MainActor
    func testChiWithAnExplicitlyDifferentVariantDoesNotSendOrConsume() async {
        let store = LiqiOperationStore()
        var captured: [String] = []
        let sender = recordingSender { captured.append($0) }
        let snapshot = store.record(seat: 0, operations: [.init(type: .chi, combination: ["1m|2m"])],
                                    contextTile: "3m", source: "test")
        let result = await AutoPlayActionExecutor.execute(
            action: .chi, tile: "chi_1", snapshot: snapshot, recommendations: [chiRecommendation(1)],
            sender: sender, store: store, awaitResponseMs: 0, echoTimeoutMs: 0)
        XCTAssertNil(result)
        XCTAssertTrue(captured.isEmpty)
        XCTAssertEqual(store.pending?.sequence, snapshot.sequence)
    }

    /// 多組 combination 且對照不到：猜 0 會吃錯牌 → 不送、不消化 oplist、留下 event
    @MainActor
    func testChiWithMultipleCombinationsAndNoMatchDoesNotSend() async {
        let store = LiqiOperationStore()
        var sendCount = 0
        var events: [String] = []
        let sender = recordingSender { _ in sendCount += 1 }
        // 吃 3m：兩組都是 chi_2／chi_1 變體，沒有 chi_0（above==2）可對
        let snapshot = store.record(
            seat: 0,
            operations: [LiqiOperation(type: .chi, combination: ["1m|2m", "2m|4m"])],
            contextTile: "3m",
            source: "test")

        let result = await AutoPlayActionExecutor.execute(
            action: .chi, tile: "chi_0", snapshot: snapshot, recommendations: [chiRecommendation(0)],
            sender: sender, store: store, awaitResponseMs: 0, echoTimeoutMs: 0, event: { events.append($0) })

        XCTAssertNil(result)
        XCTAssertEqual(sendCount, 0)
        XCTAssertEqual(store.pending?.sequence, snapshot.sequence, "沒送出就不能消化這批 oplist")
        XCTAssertTrue(events.contains { $0.contains("保留 oplist") })
    }

    /// 沒有任何候選組合（無快照）：沒有可猜的對象 → 不送
    @MainActor
    func testChiWithoutAnyCombinationDoesNotSend() async {
        let store = LiqiOperationStore()
        var sendCount = 0
        let sender = recordingSender { _ in sendCount += 1 }

        let result = await AutoPlayActionExecutor.execute(
            action: .chi, tile: "chi_0", snapshot: nil, recommendations: [chiRecommendation(0)],
            sender: sender, store: store, awaitResponseMs: 0, echoTimeoutMs: 0)

        XCTAssertNil(result)
        XCTAssertEqual(sendCount, 0)
    }

    /// 可達路徑：oplist 有 chi 但 combination 為空（例如解析缺陷）→ 沒有可猜的對象，不送、不消化 oplist
    @MainActor
    func testChiOperationWithEmptyCombinationDoesNotSend() async {
        let store = LiqiOperationStore()
        var sendCount = 0
        var events: [String] = []
        let sender = recordingSender { _ in sendCount += 1 }
        let snapshot = store.record(seat: 0,
                                    operations: [LiqiOperation(type: .chi, combination: [])],
                                    contextTile: "3m", source: "test")

        let result = await AutoPlayActionExecutor.execute(
            action: .chi, tile: "chi_0", snapshot: snapshot, recommendations: [chiRecommendation(0)],
            sender: sender, store: store, awaitResponseMs: 0, echoTimeoutMs: 0, event: { events.append($0) })

        XCTAssertNil(result)
        XCTAssertEqual(sendCount, 0)
        XCTAssertEqual(store.pending?.sequence, snapshot.sequence, "沒送出就不能消化這批 oplist")
        XCTAssertTrue(events.contains { $0.contains("[-]") }, "event 要標出沒有任何組合，實際: \(events)")
    }

    /// 推薦沒有 chiVariant：照舊以 chi_0 對照，但必須留下一行 log
    @MainActor
    func testChiWithoutVariantLogs() async {
        let store = LiqiOperationStore()
        var logs: [String] = []
        let sender = recordingSender { _ in }
        let snapshot = store.record(
            seat: 0,
            operations: [LiqiOperation(type: .chi, combination: ["4m|5m"])],
            contextTile: "3m",
            source: "test")

        await AutoPlayActionExecutor.execute(
            action: .chi, tile: "chi", snapshot: snapshot, recommendations: [chiRecommendation(nil)],
            sender: sender, store: store, awaitResponseMs: 0, echoTimeoutMs: 0, log: { logs.append($0) })

        XCTAssertTrue(logs.contains { $0.contains("推薦沒有吃的變體") })
    }

    /// 槓型由 oplist 決定：只有加槓可用時就送加槓（type=6），不是預設的暗槓
    @MainActor
    func testKanTypeComesFromOplistNotDefault() async {
        let store = LiqiOperationStore()
        var captured: [String] = []
        let sender = recordingSender { captured.append($0) }
        let snapshot = store.record(seat: 0,
                                    operations: [LiqiOperation(type: .kakan)],
                                    source: "test")

        await AutoPlayActionExecutor.execute(
            action: .kan, tile: "", snapshot: snapshot, recommendations: [],
            sender: sender, store: store, awaitResponseMs: 0, echoTimeoutMs: 0)

        XCTAssertEqual(sender.lastResult?.method, ".lq.FastTest.inputOperation")
        XCTAssertTrue(hex(captured.first).hasSuffix("12020806"),
                      "加槓是 type=6，實際 bytes=\(hex(captured.first))")
    }

    /// 暗槓與加槓並存：依推薦的槓種送 type，不是固定優先序的第一個
    @MainActor
    func testKanKindSelectsTypeWhenAnkanAndKakanCoexist() async {
        for (kind, suffix) in [(LiqiOperationType.kakan, "12020806"), (.ankan, "12020804")] {
            let store = LiqiOperationStore()
            var captured: [String] = []
            let sender = recordingSender { captured.append($0) }
            let snapshot = store.record(seat: 0,
                                        operations: [LiqiOperation(type: .ankan), LiqiOperation(type: .kakan)],
                                        source: "test")

            let result = await AutoPlayActionExecutor.execute(
                action: .kan, tile: "kan", snapshot: snapshot,
                recommendations: [Recommendation(tile: "kan", probability: 0.9, actionType: .kan, kanKind: kind)],
                sender: sender, store: store, awaitResponseMs: 0, echoTimeoutMs: 0)

            XCTAssertEqual(result?.success, true)
            XCTAssertTrue(hex(captured.first).hasSuffix(suffix),
                          "\(kind) 應送 \(suffix)，實際 bytes=\(hex(captured.first))")
            XCTAssertNil(store.pending)
        }
    }

    /// 推薦的槓種不在 oplist → 不送、回 nil、保留 oplist、留下 event
    @MainActor
    func testUnauthorizedKanKindSendsNothingAndKeepsOplist() async {
        let store = LiqiOperationStore()
        var sendCount = 0
        var events: [String] = []
        let sender = recordingSender { _ in sendCount += 1 }
        let snapshot = store.record(seat: 0,
                                    operations: [LiqiOperation(type: .ankan)],
                                    source: "test")

        let result = await AutoPlayActionExecutor.execute(
            action: .kan, tile: "kan", snapshot: snapshot,
            recommendations: [Recommendation(tile: "kan", probability: 0.9, actionType: .kan, kanKind: .kakan)],
            sender: sender, store: store, awaitResponseMs: 0, echoTimeoutMs: 0, event: { events.append($0) })

        XCTAssertNil(result)
        XCTAssertEqual(sendCount, 0)
        XCTAssertEqual(store.pending?.sequence, snapshot.sequence)
        XCTAssertTrue(events.contains { $0.contains("保留 oplist") }, "不能靜默吃掉這批機會")
    }

    /// 同時可暗槓和加槓時，粗標籤不足以授權任一種。
    @MainActor
    func testKanWithoutKindDoesNotGuessBetweenKinds() async {
        let store = LiqiOperationStore()
        var captured: [String] = []
        let sender = recordingSender { captured.append($0) }
        let snapshot = store.record(seat: 0,
                                    operations: [LiqiOperation(type: .kakan), LiqiOperation(type: .ankan)],
                                    source: "test")

        await AutoPlayActionExecutor.execute(
            action: .kan, tile: "kan", snapshot: snapshot,
            recommendations: [Recommendation(tile: "kan", probability: 0.9, actionType: .kan)],
            sender: sender, store: store, awaitResponseMs: 0, echoTimeoutMs: 0)

        XCTAssertTrue(captured.isEmpty)
        XCTAssertEqual(store.pending, snapshot)
    }

    /// 和牌型也由 oplist 決定：oplist 只給榮和就送 type=9
    @MainActor
    func testHoraSendsRonWhenOplistOffersRon() async {
        let store = LiqiOperationStore()
        var captured: [String] = []
        let sender = recordingSender { captured.append($0) }
        let snapshot = store.record(seat: 0,
                                    operations: [LiqiOperation(type: .ron)],
                                    source: "test")

        await AutoPlayActionExecutor.execute(
            action: .hora, tile: "5p", snapshot: snapshot, recommendations: [],
            sender: sender, store: store, awaitResponseMs: 0, echoTimeoutMs: 0)

        XCTAssertTrue(hex(captured.first).hasSuffix("12020809"),
                      "榮和是 type=9，實際 bytes=\(hex(captured.first))")
    }

    /// 沒有和牌授權就不送（與 MCP `game_action hora` 同一條規則）：不猜自摸
    @MainActor
    func testHoraWithoutAuthorizationSendsNothingAndKeepsOplist() async {
        let store = LiqiOperationStore()
        var captured: [String] = []
        let sender = recordingSender { captured.append($0) }
        var events: [String] = []
        store.record(seat: 0, operations: [LiqiOperation(type: .discard)], source: "test")

        let result = await AutoPlayActionExecutor.execute(
            action: .hora, tile: "", snapshot: store.pending, recommendations: [],
            sender: sender, store: store, awaitResponseMs: 0, echoTimeoutMs: 0,
            event: { events.append($0) })

        XCTAssertNil(result)
        XCTAssertTrue(captured.isEmpty, "沒有和牌授權不得送出，實際 bytes=\(hex(captured.first))")
        XCTAssertNotNil(store.pending, "沒送出就不能消化 oplist")
        XCTAssertTrue(events.contains { $0.contains("沒有和牌授權") })
    }

    /// 「過」的通道由這批機會的類型決定：副露機會走 inputChiPengGang
    @MainActor
    func testPassChannelFollowsCallOpportunity() async {
        let store = LiqiOperationStore()
        var captured: [String] = []
        let sender = recordingSender { captured.append($0) }
        let call = store.record(seat: 0,
                                operations: [LiqiOperation(type: .pon, combination: ["5m|5m"])],
                                source: "test")

        await AutoPlayActionExecutor.execute(
            action: .none, tile: "", snapshot: call, recommendations: [],
            sender: sender, store: store, awaitResponseMs: 0, echoTimeoutMs: 0)
        XCTAssertEqual(sender.lastResult?.method, ".lq.FastTest.inputChiPengGang")
        XCTAssertTrue(hex(captured.first).hasSuffix("12021801"),
                      "ReqChiPengGang.cancel_operation 是 field 3，實際 bytes=\(hex(captured.first))")

        // 自家回合的選項（例如只有暗槓可做）則走 inputOperation
        let selfTurn = store.record(seat: 0,
                                    operations: [LiqiOperation(type: .ankan)],
                                    source: "test")
        await AutoPlayActionExecutor.execute(
            action: .none, tile: "", snapshot: selfTurn, recommendations: [],
            sender: sender, store: store, awaitResponseMs: 0, echoTimeoutMs: 0)
        XCTAssertEqual(sender.lastResult?.method, ".lq.FastTest.inputOperation")
        XCTAssertTrue(hex(captured.last).hasSuffix("12022001"),
                      "ReqSelfOperation.cancel_operation 是 field 4，實際 bytes=\(hex(captured.last))")
    }

    // MARK: - 沒送出去的路徑不可以消化 oplist（p0-1 的語意）

    /// 送出失敗 → oplist 必須仍然 pending，才可能重試
    @MainActor
    func testFailedSendKeepsOplistPending() async {
        let store = LiqiOperationStore()
        var captured: [String] = []
        let sender = recordingSender(success: false) { captured.append($0) }
        let snapshot = store.record(seat: 0,
                                    operations: [LiqiOperation(type: .discard)],
                                    source: "test")

        let result = await AutoPlayActionExecutor.execute(
            action: .discard, tile: "5m", snapshot: snapshot, recommendations: [],
            sender: sender, store: store, awaitResponseMs: 0, echoTimeoutMs: 0)

        XCTAssertEqual(result?.success, false)
        XCTAssertEqual(captured.count, 1, "失敗也要真的送過一次")
        XCTAssertEqual(store.pending?.sequence, snapshot.sequence,
                       "送出失敗不可以把這批機會當成處理完")
    }

    /// 牌字串轉不了 → 一個 request 都沒送出，回 nil、保留 oplist、留下 event
    @MainActor
    func testUnconvertibleDiscardTileSendsNothingAndKeepsOplist() async {
        let store = LiqiOperationStore()
        var sendCount = 0
        var events: [String] = []
        let sender = recordingSender { _ in sendCount += 1 }
        let snapshot = store.record(seat: 0,
                                    operations: [LiqiOperation(type: .discard)],
                                    source: "test")

        let result = await AutoPlayActionExecutor.execute(
            action: .discard, tile: "not-a-tile", snapshot: snapshot, recommendations: [],
            sender: sender, store: store, awaitResponseMs: 0, echoTimeoutMs: 0, event: { events.append($0) })

        XCTAssertNil(result, "組不出 request 與送出失敗要分得開")
        XCTAssertEqual(sendCount, 0)
        XCTAssertEqual(store.pending?.sequence, snapshot.sequence)
        XCTAssertTrue(events.contains { $0.contains("保留 oplist") }, "不能靜默吃掉這批機會")
    }

    /// 立直找不到宣言牌 → 同上（Legacy 那份原本是直接 return，連 log 都沒有）
    @MainActor
    func testRiichiWithoutDiscardRecommendationSendsNothingAndKeepsOplist() async {
        let store = LiqiOperationStore()
        var sendCount = 0
        var events: [String] = []
        let sender = recordingSender { _ in sendCount += 1 }
        let snapshot = store.record(seat: 0,
                                    operations: [LiqiOperation(type: .riichi)],
                                    source: "test")

        let result = await AutoPlayActionExecutor.execute(
            action: .riichi, tile: "riichi", snapshot: snapshot,
            recommendations: [Recommendation(actionType: .pon, probability: 0.5)],
            sender: sender, store: store, awaitResponseMs: 0, echoTimeoutMs: 0, event: { events.append($0) })

        XCTAssertNil(result)
        XCTAssertEqual(sendCount, 0)
        XCTAssertEqual(store.pending?.sequence, snapshot.sequence)
        XCTAssertTrue(events.contains { $0.contains("立直") })
    }

    /// 未知動作 → 不送、不消化，而且要出聲（舊版只寫進 bridgeLog，events.log 看不到）
    @MainActor
    func testUnknownActionSendsNothing() async {
        let store = LiqiOperationStore()
        var sendCount = 0
        var events: [String] = []
        let sender = recordingSender { _ in sendCount += 1 }
        let snapshot = store.record(seat: 0,
                                    operations: [LiqiOperation(type: .discard)],
                                    source: "test")

        let result = await AutoPlayActionExecutor.execute(
            action: .unknown, tile: "", snapshot: snapshot, recommendations: [],
            sender: sender, store: store, awaitResponseMs: 0, echoTimeoutMs: 0, event: { events.append($0) })

        XCTAssertNil(result)
        XCTAssertEqual(sendCount, 0)
        XCTAssertEqual(store.pending?.sequence, snapshot.sequence)
        XCTAssertFalse(events.isEmpty)
    }

    /// 沒有 snapshot 時仍可送出（手動觸發），但沒有任何一批機會可以被消化
    @MainActor
    func testSendWithoutSnapshotDoesNotTouchStore() async {
        let store = LiqiOperationStore()
        let sender = recordingSender { _ in }
        let snapshot = store.record(seat: 0,
                                    operations: [LiqiOperation(type: .discard)],
                                    source: "test")

        let result = await AutoPlayActionExecutor.execute(
            action: .discard, tile: "5m", snapshot: nil, recommendations: [],
            sender: sender, store: store, awaitResponseMs: 0, echoTimeoutMs: 0)

        XCTAssertEqual(result?.success, true)
        XCTAssertEqual(store.pending?.sequence, snapshot.sequence,
                       "沒有指名快照就不可以順手消化現有的那批")
    }

    // MARK: - 第 2 層驗證（RESPONSE）：送成功但伺服器拒絕 ≠ 打成（p5-verify）

    /// 從送出的 base64 envelope 解出 msgId（[type][msgId LE][protobuf]），
    /// 注入一筆 RESPONSE 到 shared store，讓 `sendAwaitingResponse` 的輪詢查得到。
    @MainActor
    private func injectResponseForSend(hasError: Bool) -> LiqiActionSender {
        let sender = LiqiActionSender()
        sender.sendHandler = { base64 in
            if let data = Data(base64Encoded: base64),
               case .success(let request) = LiqiEnvelope.decode(data),
               let msgId = request.msgId, let method = request.method {
                // 非零 Error.code 代表拒絕。
                let fields: [String: Any] = hasError ? ["field1": Data([0x08, 0xEC, 0x07])] : [:]
                LiqiResponseStore.shared.recordResponse(
                    msgId: Int(msgId), method: method, fields: fields)
            }
            return self.ok()
        }
        return sender
    }

    /// sendRaw 成功但 RESPONSE 帶 error（模擬 1004 靜默拒絕）→ 不算成功、**不**消化 oplist。
    /// 這正是「東1莊家第一打送出去卻沒打成、要手動點」的根因。
    @MainActor
    func testServerRejectedDiscardIsNotConfirmedAndKeepsOplist() async {
        LiqiResponseStore.shared.reset()
        let store = LiqiOperationStore()
        let snapshot = store.record(seat: 0, operations: [LiqiOperation(type: .discard)], source: "test")
        let sender = injectResponseForSend(hasError: true)

        let result = await AutoPlayActionExecutor.execute(
            action: .discard, tile: "5m", snapshot: snapshot, recommendations: [],
            tsumoTile: "5m", sender: sender, store: store, awaitResponseMs: 500, echoTimeoutMs: 0)

        XCTAssertEqual(result?.success, false, "sendRaw 成功但伺服器拒絕，不能算打成")
        XCTAssertNotNil(store.pending, "被拒絕就保留 oplist，交給重試框架再送")
        LiqiResponseStore.shared.reset()
    }

    /// sendRaw 成功且 RESPONSE 無 error → 第 2 層達成 → 消化 oplist。
    @MainActor
    func testServerAcceptedDiscardIsConfirmedAndConsumesOplist() async {
        LiqiResponseStore.shared.reset()
        let store = LiqiOperationStore()
        let snapshot = store.record(seat: 0, operations: [LiqiOperation(type: .discard)], source: "test")
        let sender = injectResponseForSend(hasError: false)

        let result = await AutoPlayActionExecutor.execute(
            action: .discard, tile: "5m", snapshot: snapshot, recommendations: [],
            tsumoTile: "5m", sender: sender, store: store, awaitResponseMs: 500, echoTimeoutMs: 0)

        XCTAssertEqual(result?.success, true, "RESPONSE 無 error＝伺服器受理")
        XCTAssertNil(store.pending, "受理才消化這批 oplist")
        LiqiResponseStore.shared.reset()
    }

    // MARK: - 第 3 層：伺服器有沒有**真的執行**（權威回音）

    /// 可控的回音觀測面：`echoed = false` 模擬伺服器丟單（RESPONSE 說好、動作沒發生）。
    @MainActor
    private final class StubEcho: SelfActionEchoObserving {
        var count: UInt64 = 0
        var echoed: Bool
        private(set) var waitCalls = 0
        private(set) var lastTimeoutMs: Int?
        init(echoed: Bool) { self.echoed = echoed }
        func waitForEcho(_ expected: SelfActionEcho, after baseline: UInt64, timeoutMs: Int) async -> Bool {
            waitCalls += 1
            lastTimeoutMs = timeoutMs
            return echoed
        }
        nonisolated deinit {}
    }

    /// 2026-08-06 東家開局事故的回歸鎖：sendRaw ✅、RESPONSE 無 error，
    /// 但伺服器**沒有廣播我方動作**＝它根本沒執行 → 不算成功、保留 oplist 重送。
    @MainActor
    func testAcceptedButNoAuthoritativeEchoIsNotConfirmed() async {
        LiqiResponseStore.shared.reset()
        let store = LiqiOperationStore()
        let snapshot = store.record(seat: 0, operations: [LiqiOperation(type: .discard)], source: "test")
        let echo = StubEcho(echoed: false)

        let result = await AutoPlayActionExecutor.execute(
            action: .discard, tile: "5m", snapshot: snapshot, recommendations: [],
            tsumoTile: "5m", sender: injectResponseForSend(hasError: false), store: store,
            awaitResponseMs: 500, echoTimeoutMs: 300, echo: echo)

        XCTAssertEqual(result?.success, false, "沒有權威回音＝伺服器沒執行，不能算打成")
        XCTAssertEqual(result?.detail, "no_echo")
        XCTAssertNotNil(store.pending, "保留 oplist，交給重試框架再送（重送前會驗 isStillValid，不會雙送）")
        LiqiResponseStore.shared.reset()
    }

    /// 回音到達 → 三層全綠 → 才消化 oplist
    @MainActor
    func testAuthoritativeEchoConfirmsAndConsumesOplist() async {
        LiqiResponseStore.shared.reset()
        let store = LiqiOperationStore()
        let snapshot = store.record(seat: 0, operations: [LiqiOperation(type: .discard)], source: "test")
        let echo = StubEcho(echoed: true)

        let result = await AutoPlayActionExecutor.execute(
            action: .discard, tile: "5m", snapshot: snapshot, recommendations: [],
            tsumoTile: "5m", sender: injectResponseForSend(hasError: false), store: store,
            awaitResponseMs: 500, echoTimeoutMs: 300, echo: echo)

        XCTAssertEqual(result?.success, true)
        XCTAssertEqual(result?.detail, "confirmed")
        XCTAssertNil(store.pending)
        LiqiResponseStore.shared.reset()
    }

    /// 拔北回音窗至少 1.5 秒（live 實測回音 0.98 秒，700ms 會重送）；其他動作維持原窗
    @MainActor
    func testKitaWaitsLongerForEchoThanOtherActions() async {
        for (action, tile, op, expected) in [(Recommendation.ActionType.kita, "kita", LiqiOperationType.babei, 1500),
                                             (.discard, "5m", .discard, 700)] {
            LiqiResponseStore.shared.reset()
            let store = LiqiOperationStore()
            let snapshot = store.record(seat: 0, operations: [LiqiOperation(type: op)], source: "test")
            let echo = StubEcho(echoed: true)

            await AutoPlayActionExecutor.execute(
                action: action, tile: tile, snapshot: snapshot, recommendations: [],
                tsumoTile: "N", sender: injectResponseForSend(hasError: false), store: store,
                awaitResponseMs: 500, echoTimeoutMs: 700, echo: echo)

            XCTAssertEqual(echo.lastTimeoutMs, expected, action.rawValue)
        }
        LiqiResponseStore.shared.reset()
    }

    /// 「過」不驗回音：伺服器不會為 cancel 廣播我方動作，等它必然逾時 →
    /// 每次副露放棄都會白等一個 timeout 並誤判成失敗。
    @MainActor
    func testPassSkipsEchoVerification() async {
        LiqiResponseStore.shared.reset()
        let store = LiqiOperationStore()
        let snapshot = store.record(seat: 0, operations: [LiqiOperation(type: .chi)], source: "test")
        let echo = StubEcho(echoed: false)

        let result = await AutoPlayActionExecutor.execute(
            action: .none, tile: "none", snapshot: snapshot, recommendations: [],
            sender: injectResponseForSend(hasError: false), store: store,
            awaitResponseMs: 500, echoTimeoutMs: 300, echo: echo)

        XCTAssertEqual(result?.success, true, "過不需要權威回音")
        XCTAssertEqual(echo.waitCalls, 0, "根本不該去等回音")
        LiqiResponseStore.shared.reset()
    }

    /// 停用（echoTimeoutMs = 0）時完全不碰回音層——舊語意與既有測試不受影響
    @MainActor
    func testEchoLayerDisabledByDefault() async {
        LiqiResponseStore.shared.reset()
        let store = LiqiOperationStore()
        let snapshot = store.record(seat: 0, operations: [LiqiOperation(type: .discard)], source: "test")
        let echo = StubEcho(echoed: false)

        let result = await AutoPlayActionExecutor.execute(
            action: .discard, tile: "5m", snapshot: snapshot, recommendations: [],
            tsumoTile: "5m", sender: injectResponseForSend(hasError: false), store: store,
            awaitResponseMs: 500, echoTimeoutMs: 0, echo: echo)

        XCTAssertEqual(result?.success, true)
        XCTAssertEqual(echo.waitCalls, 0)
        LiqiResponseStore.shared.reset()
    }

    // MARK: - 哪些事件算回音

    /// 和牌的權威回音是 `ActionHule`，而 bridge 把它轉成**不帶 actor 的 `end_kyoku`**
    /// ——2026-08-06 live 首次誤報就是這條沒接上（和牌其實成功，卻被判丟單重送）。
    @MainActor
    func testEchoRecognisesOwnActionsAndRoundEnd() {
        XCTAssertTrue(SelfActionEchoTracker.isEcho(type: "dahai", actor: 2, seat: 2))
        XCTAssertTrue(SelfActionEchoTracker.isEcho(type: "kita", actor: 2, seat: 2))
        XCTAssertTrue(SelfActionEchoTracker.isEcho(type: "end_kyoku", actor: nil, seat: 2),
                      "局已結束＝送出結果已定案，重送必錯")
        XCTAssertFalse(SelfActionEchoTracker.isEcho(type: "dahai", actor: 1, seat: 2),
                       "別家的動作不是我方回音")
        XCTAssertFalse(SelfActionEchoTracker.isEcho(type: "tsumo", actor: 2, seat: 2),
                       "摸牌是發牌不是回應，算進去會把「剛好摸到牌」誤判成送出成功")
    }

    // MARK: - 立直宣言牌對照伺服器 combination

    @MainActor
    private func riichiHex(combination: [String]) async -> (hex: String, events: [String]) {
        let store = LiqiOperationStore()
        var captured: [String] = []
        var events: [String] = []
        let sender = recordingSender { captured.append($0) }
        let snapshot = store.record(seat: 0,
                                    operations: [LiqiOperation(type: .discard),
                                                 LiqiOperation(type: .riichi, combination: combination)],
                                    source: "test")
        await AutoPlayActionExecutor.execute(
            action: .riichi, tile: "riichi", snapshot: snapshot,
            recommendations: [Recommendation(tile: "9m", probability: 0.9, actionType: .discard),
                              Recommendation(tile: "3s", probability: 0.5, actionType: .discard)],
            sender: sender, store: store, awaitResponseMs: 0, echoTimeoutMs: 0, event: { events.append($0) })
        return (hex(captured.first), events)
    }

    /// combination 可解析：只在伺服器可宣言的牌裡挑機率最高的（9m 不在其中，選 3s）
    @MainActor
    func testRiichiPicksHighestProbabilityWithinCombination() async {
        let bytes = await riichiHex(combination: ["3s", "1p"]).hex
        XCTAssertTrue(bytes.hasSuffix("08071a023373"), "應宣言 3s，實際 bytes=\(bytes)")
    }

    /// combination 為空、解析不出來、或推薦都不在其中：維持取最高機率的行為
    @MainActor
    func testRiichiKeepsTopDiscardWhenCombinationUnusable() async {
        for combination in [[], ["??"], ["1p"]] {
            let bytes = await riichiHex(combination: combination).hex
            XCTAssertTrue(bytes.hasSuffix("08071a02396d"),
                          "combination=\(combination) 應退回 9m，實際 bytes=\(bytes)")
        }
    }

    /// 只有 combination 可解析卻沒有任何推薦落在其中時，才留下退回事件
    @MainActor
    func testRiichiFallbackEventOnlyWhenCombinationParsedButNoRecommendationInside() async {
        let outside = await riichiHex(combination: ["1p"]).events
        XCTAssertTrue(outside.contains { $0.contains("退回取最高機率") })
        for combination in [["3s"], [], ["??"]] {
            let events = await riichiHex(combination: combination).events
            XCTAssertFalse(events.contains { $0.contains("退回取最高機率") }, "combination=\(combination)")
        }
    }
}
