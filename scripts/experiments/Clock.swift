// Compiled only into the disposable SwiftPM test bundle. Wall and logical
// runs use identical offers, callbacks, deadline comparisons and assertions.
import Foundation
import XCTest

final class ClockTests: XCTestCase {
    func testCountdownTransitions() async throws {
        let live = ProcessInfo.processInfo.environment["PROBE_TIME"] == "wall"
        let clock = ContinuousClock()
        let store = LiqiOperationStore()
        var trace: [String] = []
        for cancel in [true, false] {
            let offer = store.record(seat: 0, operations: [.init(type: .ron)], timeFixed: 2_350)
            let window = AutoPlayWaitPolicy().duration(for: offer, now: offer.capturedAt, requested: 1.5, manual: false)
            XCTAssertEqual(window, 0.35, accuracy: 1e-6)
            let start = clock.now
            let prompt = AutoPlayCountdown(id: UUID(), sequence: offer.sequence, action: .discard, tile: "1m",
                                           duration: window, start: start)
            func advance(_ ms: Int) async throws -> ContinuousClock.Instant {
                let due = start.advanced(by: .milliseconds(ms))
                if live {
                    try await clock.sleep(until: due, tolerance: .milliseconds(2))
                    return clock.now
                }
                return due
            }
            let manual = try XCTUnwrap(store.beginAttempt(offer.sequence))
            XCTAssertTrue(store.finishAttempt(manual, accepted: false))
            let now = try await advance(80)
            guard now < start.advanced(by: .milliseconds(250)) else { XCTFail("QA_TIMEOUT"); return }
            XCTAssertGreaterThan(prompt.progress(at: now), 0)
            XCTAssertLessThan(prompt.progress(at: now), 0.84)
            if cancel { XCTAssertTrue(store.cancelAutomatic(offer.sequence)) }
            let end = try await advance(355)
            XCTAssertEqual(prompt.remaining(at: end), 0)
            XCTAssertEqual(prompt.progress(at: end), 0)
            let attempt = store.beginAttempt(offer.sequence, automatic: true)
            if let attempt {
                XCTAssertTrue(store.finishAttempt(attempt, accepted: !cancel))
                if !cancel { XCTAssertFalse(store.cancelAutomatic(offer.sequence)) }
            }
            XCTAssertEqual(attempt == nil, cancel)
            trace.append(attempt == nil ? "cancelled" : "sent")
        }
        XCTAssertEqual(trace, ["cancelled", "sent"])
        print("CLOCK_TRACE " + trace.joined(separator: ","))
    }
}
