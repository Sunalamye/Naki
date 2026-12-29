//
//  DebugServerFramingTests.swift
//  NakiTests
//
//  DebugServer 的 request 邊界判斷（411）：用 loopback 上真的 server 與原始 socket 驗證。
//  port 固定在 8765 以外的高位區，不碰正在執行的 App。
//

import Darwin
import Network
import XCTest

@testable import Naki

@MainActor
final class DebugServerFramingTests: XCTestCase {

    private var server: DebugServer?
    private var store = GameStore()
    private var port: UInt16 = 0

    override func setUp() async throws {
        store = GameStore()
        let deps = makeTestDependencies(store: store)
        let server = DebugServer(port: UInt16.random(in: 40000...49000), dependencies: deps)
        server.start()
        self.server = server
        for _ in 0..<100 where !store.isDebugServerRunning { try await Task.sleep(for: .milliseconds(50)) }
        _ = try XCTUnwrap(store.isDebugServerRunning ? true : nil, "server 沒有起來")
        port = store.debugServerPort
    }

    override func tearDown() async throws {
        server?.stop()
        server = nil
    }

    /// 送原始 bytes，回第一行狀態列。
    private func statusLine(_ raw: String) async throws -> String {
        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        defer { connection.cancel() }
        return try await withCheckedThrowingContinuation { cont in
            var resumed = false
            func finish(_ r: Result<String, Error>) { if !resumed { resumed = true; cont.resume(with: r) } }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    connection.send(content: Data(raw.utf8), completion: .contentProcessed { _ in })
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, error in
                        if let data, let text = String(data: data, encoding: .utf8) {
                            finish(.success(String(text.prefix(while: { $0 != "\r" }))))
                        } else { finish(.failure(error ?? URLError(.badServerResponse))) }
                    }
                case .failed(let e): finish(.failure(e))
                default: break
                }
            }
            connection.start(queue: .main)
        }
    }

    private func request(_ method: String, _ path: String, headers: [String] = [], body: String = "") -> String {
        (["\(method) \(path) HTTP/1.1", "Host: 127.0.0.1:\(port)"] + headers + ["", body]).joined(separator: "\r\n")
    }

    func testPlainGetIsServed() async throws {
        let line = try await statusLine(request("GET", "/"))
        XCTAssertTrue(line.contains(" 200 "), line)
    }

    func testChunkedRequestIsRejectedEvenWithContentLength() async throws {
        let line = try await statusLine(request("POST", "/", headers: ["Transfer-Encoding: chunked", "Content-Length: 0"]))
        XCTAssertTrue(line.contains(" 411 "), line)
    }

    func testBodyWithoutContentLengthIsRejected() async throws {
        let line = try await statusLine(request("POST", "/", body: "return 1"))
        XCTAssertTrue(line.contains(" 411 "), line)
    }

    func testBodylessPostPassesFraming() async throws {
        let line = try await statusLine(request("POST", "/bot/trigger"))
        XCTAssertFalse(line.contains(" 411 "), line)
    }

    func testBodyWithContentLengthPassesFraming() async throws {
        let line = try await statusLine(request("POST", "/", headers: ["Content-Length: 8"], body: "return 1"))
        XCTAssertFalse(line.contains(" 411 "), line)
    }
    #if DEBUG
    func testDebugUIRejectsUnknownScreenWith400() async throws {
        let body = #"{"screen":"bogus"}"#
        let line = try await statusLine(request("POST", "/debug/ui", headers: ["Content-Length: \(body.utf8.count)"], body: body))
        XCTAssertTrue(line.contains(" 400 "), line)
    }

    func testDebugUIRejectsUnknownLanguageWith400() async throws {
        let body = #"{"language":"fr"}"#
        let line = try await statusLine(request("POST", "/debug/ui", headers: ["Content-Length: \(body.utf8.count)"], body: body))
        XCTAssertTrue(line.contains(" 400 "), line)
    }

    func testDebugUIGetIsServed() async throws {
        let line = try await statusLine(request("GET", "/debug/ui"))
        XCTAssertTrue(line.contains(" 200 "), line)
    }
    #endif
}

/// listener 失敗或被取消後，`store.isDebugServerRunning` 必須歸零；
/// 否則 `NakiRuntime.startDebugServer` 的 guard 會一直回「已在運行」，使用者無法重啟。
@MainActor
final class DebugServerLifecycleTests: XCTestCase {

    /// 以沒有 SO_REUSEADDR 的 IPv6 loopback socket 佔住連續 `count` 個 port，
    /// 讓 `DebugServer` 對這些 port 的 bind 一律 EADDRINUSE。回傳 nil 代表這段區間有 port 已被別人用。
    private func occupyPorts(from base: UInt16, count: Int) -> [Int32]? {
        var fds: [Int32] = []
        for offset in 0..<count {
            let fd = socket(AF_INET6, SOCK_STREAM, 0)
            var address = sockaddr_in6()
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_port = (base + UInt16(offset)).bigEndian
            address.sin6_addr = in6addr_loopback
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) == 0 && listen(fd, 1) == 0
                }
            }
            fds.append(fd)
            if !bound { fds.forEach { close($0) }; return nil }
        }
        return fds
    }

    func testFailedBindOnEveryRetryResetsRunningFlag() async throws {
        var occupied: (base: UInt16, fds: [Int32])?
        for _ in 0..<20 where occupied == nil {
            let base = UInt16.random(in: 50000...60000)
            if let fds = occupyPorts(from: base, count: 10) { occupied = (base, fds) }
        }
        guard let held = occupied else { throw XCTSkip("無法佔用連續 10 個 loopback port（機器可能沒有 IPv6 loopback）") }
        defer { held.fds.forEach { close($0) } }

        // 模擬「曾經 ready 後失敗」留下的旗標：fix 前它永遠不會被改回 false
        let store = GameStore()
        store.isDebugServerRunning = true
        let server = DebugServer(port: held.base, dependencies: makeTestDependencies(store: store))
        server.start()
        defer { server.stop() }

        for _ in 0..<100 where store.isDebugServerRunning { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(store.isDebugServerRunning, "10 個 port 全部綁定失敗後旗標仍為 true")
    }

    /// listener 身分 guard：換 port 重試期間，舊 listener 遲到的 `.cancelled` 不得歸零旗標。
    ///
    /// 舊 `.cancelled` 與新 `.ready` 的先後 Network.framework 不保證，只看最終旗標鎖不住這道 guard；
    /// 改看「第一次歸零」的時間點：有 guard 時，只有十次重試都失敗、listener 變 nil 之後才會歸零，
    /// 所以必定晚於最後一個 port 的失敗 log。
    func testStaleCancelDuringRetriesDoesNotResetFlagEarly() async throws {
        var occupied: (base: UInt16, fds: [Int32])?
        for _ in 0..<20 where occupied == nil {
            let base = UInt16.random(in: 50000...60000)
            if let fds = occupyPorts(from: base, count: 10) { occupied = (base, fds) }
        }
        guard let held = occupied else { throw XCTSkip("無法佔用連續 10 個 loopback port（機器可能沒有 IPv6 loopback）") }
        defer { held.fds.forEach { close($0) } }

        final class FirstReset: @unchecked Sendable { var at: Date? }
        let firstReset = FirstReset()
        let store = GameStore()
        store.isDebugServerRunning = true
        withObservationTracking { _ = store.isDebugServerRunning } onChange: { firstReset.at = Date() }

        let server = DebugServer(port: held.base, dependencies: makeTestDependencies(store: store))
        server.start()
        defer { server.stop() }

        for _ in 0..<100 where store.isDebugServerRunning { try await Task.sleep(for: .milliseconds(50)) }

        let resetAt = try XCTUnwrap(firstReset.at, "旗標從未被歸零")
        let lastFailure = try XCTUnwrap(
            LogManager.shared.entries.last { $0.message.hasPrefix("Server failed on port \(held.base + 9):") }?.timestamp,
            "沒有最後一個 port 的失敗 log")
        XCTAssertGreaterThanOrEqual(resetAt, lastFailure,
                                    "重試還沒用完就被舊 listener 的 .cancelled 歸零（身分 guard 失效）")
    }

    /// 前幾個 port 被佔、後面成功：舊 listener 遲到的 `.cancelled` 不能把新 listener 的 ready 蓋成 false
    func testRetryAfterFailedBindEndsUpRunningOnNextFreePort() async throws {
        var occupied: (base: UInt16, fds: [Int32])?
        for _ in 0..<20 where occupied == nil {
            let base = UInt16.random(in: 50000...60000)
            if let fds = occupyPorts(from: base, count: 2) { occupied = (base, fds) }
        }
        guard let held = occupied else { throw XCTSkip("無法佔用連續 2 個 loopback port（機器可能沒有 IPv6 loopback）") }
        defer { held.fds.forEach { close($0) } }

        let store = GameStore()
        let server = DebugServer(port: held.base, dependencies: makeTestDependencies(store: store))
        server.start()
        defer { server.stop() }

        for _ in 0..<100 where !store.isDebugServerRunning { try await Task.sleep(for: .milliseconds(50)) }
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertTrue(store.isDebugServerRunning)
        // 只斷言前兩個 port 綁定失敗；base+2 之後可能被其他程序佔用，確切落點不可預期
        XCTAssertGreaterThanOrEqual(store.debugServerPort, held.base + 2)
    }

    func testStopResetsRunningFlagImmediately() async throws {
        let store = GameStore()
        let server = DebugServer(port: UInt16.random(in: 40000...49000), dependencies: makeTestDependencies(store: store))
        server.start()
        for _ in 0..<100 where !store.isDebugServerRunning { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(store.isDebugServerRunning, "server 沒有起來")

        server.stop()

        XCTAssertFalse(store.isDebugServerRunning)
    }
}

extension DebugServerLifecycleTests {
    private func listener(_ server: DebugServer) -> NWListener? {
        Mirror(reflecting: server).children.first { $0.label == "listener" }?.value as? NWListener
    }

    func testMaxPortFailureStopsWithoutRetryingAtZero() throws {
        let store = GameStore()
        let server = DebugServer(port: UInt16.max, dependencies: makeTestDependencies(store: store))
        defer { server.stop() }
        store.isDebugServerRunning = true
        server.start()
        // 在主佇列交還控制權前送入失敗，無需等待或占用固定埠。
        let pending = try XCTUnwrap(listener(server))
        let deliver = try XCTUnwrap(pending.stateUpdateHandler)
        deliver(.failed(.posix(.EADDRINUSE)))
        XCTAssertNil(listener(server))
        XCTAssertFalse(store.isDebugServerRunning)
    }

    func testRetiredListenerCannotPublishAfterRestart() async throws {
        let store = GameStore()
        func start(_ port: UInt16) async throws -> DebugServer {
            let server = DebugServer(port: port, dependencies: makeTestDependencies(store: store))
            server.start()
            for _ in 0..<100 where !store.isDebugServerRunning {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(store.isDebugServerRunning)
            return server
        }
        let old = try await start(.random(in: 40000...44000))
        defer { old.stop() }
        let retired = try XCTUnwrap(listener(old))
        let delayed = try XCTUnwrap(retired.stateUpdateHandler)
        old.stop()
        XCTAssertFalse(store.isDebugServerRunning)
        let live = try await start(.random(in: 45000...49000))
        defer { live.stop() }
        let expected = live.actualPort
        // 實際重啟通常先釋放舊 server。保留舊實例及已排入佇列的回呼，固定此排序。
        delayed(.cancelled)
        old.stop()
        XCTAssertTrue(store.isDebugServerRunning)
        delayed(.ready)
        XCTAssertEqual(store.debugServerPort, expected)
        delayed(.failed(.posix(.EADDRINUSE)))
        XCTAssertNil(listener(old), "停用後的失敗回呼不得另開 listener")
        XCTAssertTrue(store.isDebugServerRunning)
        XCTAssertEqual(store.debugServerPort, expected)
    }
}
