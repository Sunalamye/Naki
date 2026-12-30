"""Regression cases for Naki's interpretation of completed XCTest failures."""
import unittest

from miai_mutations import classify_tests


class MutationEvidenceTests(unittest.TestCase):
    case = "-[NakiTests.AutoPlayEngineTests testCountdown]"
    selector = "testAutoPlayEngineTests/Countdown"

    def report(self, *failures, code=65, trailer="", selected=None):
        lines = [f"Test Case '{self.case}' started."]
        lines.extend(f"error: {self.case} : {failure}" for failure in failures)
        lines.extend([f"Test Case '{self.case}' failed (0.1 seconds).",
                      "Test Suite 'Selected tests' failed at 12:00:00.", trailer, "** TEST FAILED **"])
        return classify_tests({"code": code}, "\n".join(lines), [selected or self.selector])["status"]

    def test_wait_and_missing_countdown_in_the_same_case(self):
        for reason in ("未及時進入預期狀態", "延遲未開始", "等待逾時", "等待超時",
                       "Model state did not settle", "Asynchronous wait failed",
                       "Timed out waiting for bot responses", "Time limit exceeded"):
            with self.subTest(reason=reason):
                self.assertEqual(self.report("XCTAssertTrue failed - " + reason,
                                             "XCTUnwrap failed: expected non-nil value"), "timeout")

    def test_completed_cycle_without_countdown_is_an_assertion(self):
        self.assertEqual(self.report("XCTUnwrap failed: expected non-nil value"), "detected")

    def test_shutdown_message_does_not_supply_an_assertion(self):
        trailer = "[client] Timed out waiting for the exit barrier block. activeSendTransactions=1"
        self.assertEqual(self.report(trailer=trailer), "error")
        self.assertEqual(self.report("XCTAssertEqual failed", trailer=trailer), "detected")

    def test_incomplete_run_or_wrong_test_cannot_count(self):
        for code in (124, -9, 0):
            self.assertNotEqual(self.report("XCTAssertEqual failed", code=code), "detected")
        self.assertEqual(self.report("XCTAssertEqual failed", selected="testOther/Countdown"), "not-run")


if __name__ == "__main__":
    unittest.main()
