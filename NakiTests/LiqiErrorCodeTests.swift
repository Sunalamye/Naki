//
//  LiqiErrorCodeTests.swift
//  NakiTests
//
//  `LiqiResponseRecord.errorCode` 的解碼測試。
//
//  下面的 base64 取自 2026-08-01 的實際伺服器回應。當時每一個都是人工
//  base64 → hex → varint 解出來的，而且在解出來之前，`sendRaw` 回的是
//  `success: true`——完全看不出伺服器拒絕了請求。
//

import XCTest

@testable import Naki

final class LiqiErrorCodeTests: XCTestCase {

    private func record(field1: String?,
                        method: String = ".lq.Lobby.matchGame") -> LiqiResponseRecord {
        var fields: [String: Any] = [:]
        if let field1 { fields["field1"] = field1 }
        return LiqiResponseRecord(msgId: 60001, method: method, fields: fields, receivedAt: Date())
    }

    private func b64(_ bytes: [UInt8]) -> String {
        Data(bytes).base64EncodedString()
    }

    /// live 回應：08 ec 07 → 1004、08 9a 0a → 1306
    func testDecodesRealErrorCodes() {
        XCTAssertEqual(record(field1: "COwH").errorCode, 1004)
        XCTAssertEqual(record(field1: "CJoK").errorCode, 1306)
    }

    func testDecodesSingleByteVarint() {
        XCTAssertEqual(record(field1: b64([0x08, 0x01])).errorCode, 1)
    }

    /// 跨越 7-bit 邊界的多位元組 varint
    func testDecodesMultiByteVarint() {
        XCTAssertEqual(record(field1: b64([0x08, 0xff, 0x07])).errorCode, 1023)
        XCTAssertEqual(record(field1: b64([0x08, 0xd1, 0x08])).errorCode, 1105)
    }

    func testNoErrorFieldMeansNoCode() {
        let r = record(field1: nil)
        XCTAssertFalse(r.hasError)
        XCTAssertNil(r.errorCode)
        XCTAssertNil(r.errorDescription)
    }

    /// error 不在 field 1 的 Res：field 1 是資料欄位，不能被當成錯誤
    func testHasErrorFollowsPerMethodErrorField() {
        func rec(_ method: String, _ fields: [String: Any]) -> LiqiResponseRecord {
            LiqiResponseRecord(msgId: 60001, method: method, fields: fields, receivedAt: Date())
        }
        // ResServerTime: server_time = 1, error = 2
        XCTAssertFalse(rec(".lq.Lobby.fetchServerTime", ["field1": 1_700_000_000]).hasError)
        XCTAssertTrue(rec(".lq.Lobby.fetchServerTime", ["field2": b64([0x08, 0x01])]).hasError)
        XCTAssertEqual(rec(".lq.Lobby.fetchServerTime", ["field2": "COwH"]).errorCode, 1004)
        // ResGameEndVote: success = 1, error = 3
        XCTAssertFalse(rec(".lq.FastTest.voteGameEnd", ["field1": 1]).hasError)
        XCTAssertTrue(rec(".lq.FastTest.voteGameEnd", ["field3": "COwH"]).hasError)
        // 沒有 error 欄位的 Res 一律非錯誤
        XCTAssertFalse(rec(".lq.FastTest.startObserve", ["field1": "AA=="]).hasError)
        // 不在表內的方法維持 field 1
        XCTAssertTrue(rec(".lq.Lobby.matchGame", ["field1": "COwH"]).hasError)
    }

    /// 壞資料不能當掉，也不能亂猜出一個碼
    func testMalformedDataYieldsNil() {
        XCTAssertNil(record(field1: "").errorCode)
        XCTAssertNil(record(field1: "!!!not-base64!!!").errorCode)
        // 只有 tag 沒有 payload
        XCTAssertNil(record(field1: b64([0x08])).errorCode)
        // field1 不是 varint（length-delimited）
        XCTAssertNil(record(field1: b64([0x0a, 0x02, 0x41, 0x42])).errorCode)
        // varint 永遠不結束
        XCTAssertNil(record(field1: b64(Array(repeating: 0x80, count: 12))).errorCode)
    }

    func testDescribesKnownCode() {
        let desc = record(field1: "COwH").errorDescription
        XCTAssertNotNil(desc)
        XCTAssertTrue(desc!.contains("1004"))
        XCTAssertTrue(desc!.contains("登入"))
    }

    /// 不在表內的碼必須明說未知——編一個語意出來比不解碼更糟
    func testUnknownCodeSaysUnknown() {
        let desc = record(field1: b64([0x08, 0x8f, 0x4e])).errorDescription   // 9999
        XCTAssertNotNil(desc)
        XCTAssertTrue(desc!.contains("9999"))
        XCTAssertTrue(desc!.contains("未收錄"))
    }
}

extension LiqiErrorCodeTests {
    func testEmptyOrZeroErrorIsSuccessButUndecodableOrNonzeroIsRejected() {
        for raw in ["", b64([0x08, 0]), b64([0x10, 3, 0x08, 0])] {
            let reply = record(field1: raw)
            XCTAssertFalse(reply.hasError)
            XCTAssertNil(reply.errorDescription)
            XCTAssertEqual(reply.dictionary["hasError"] as? Bool, false)
        }
        let empty = LiqiResponseRecord(msgId: 1, method: ".lq.Lobby.matchGame",
                                       fields: ["field1": Data()], receivedAt: Date())
        XCTAssertFalse(empty.hasError)
        for raw in ["!!!", b64([0x08]), b64([0x08, 0, 0x18]), b64([0x08, 1]), b64([0x0a, 0]),
                    b64([0x0d, 0, 0, 0, 0]), b64([0x09] + [UInt8](repeating: 0, count: 8)),
                    b64([0x08, 1, 0x08, 0])] {
            XCTAssertTrue(record(field1: raw).hasError)
        }
        XCTAssertEqual(record(field1: b64([0x10, 3, 0x08, 1])).errorCode, 1)
        let reply = LiqiResponseRecord(msgId: 22, method: ".lq.Lobby.fetchServerTime",
                                       fields: ["field1": 1234, "field2": "CAA="], receivedAt: Date())
        XCTAssertFalse(reply.hasError)
    }
}

extension LiqiErrorCodeTests {
    @MainActor
    func testMalformedOuterErrorCannotTurnIntoSuccess() throws {
        let method = LiqiRequestBuilder.confirmNewRoundMethod
        let parser = LiqiParser()
        for (payload, rejected): ([UInt8], Bool) in [
            ([], false), ([0x0a, 0], false), ([0x0a, 2, 0x08, 0], false),
            ([0x0d, 0, 0, 0, 0], true), ([0x08, 0], true),
            ([0x0a, 2, 0x08, 1, 0x0a, 0], true), ([0x0a, 0, 0x0a, 2, 0x08, 1], true),
            ([0x0a, 1], true),
            ([0x0a, 1, 0x08], true), ([0x0a, 2, 0x08, 0, 0x10], true)
        ] {
            _ = parser.parse(Data(LiqiEncoder.encodeRequest(method: method, fields: [], msgId: 62)))
            let frame = LiqiEncoder.encodeEnvelope(type: .response, msgId: 62, method: "", payload: payload)
            let parsed = try XCTUnwrap(parser.parse(Data(frame)))
            let fields = try XCTUnwrap(parsed["data"] as? [String: Any])
            let reply = LiqiResponseRecord(msgId: 62, method: method, fields: fields, receivedAt: Date())
            XCTAssertEqual(reply.hasError, rejected, "\(payload)")
        }
    }
}
