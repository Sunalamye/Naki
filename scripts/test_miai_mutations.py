"""Regression cases for Naki's interpretation of completed XCTest failures."""
from copy import deepcopy
import json
import os
import signal
import subprocess
import sys
from pathlib import Path
from uuid import uuid4
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import host_checks as checks
import host_isolation as isolation
import miai_mutations as host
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

    def test_only_individual_mutations_skip_verbose_xcode_failure_diagnostics(self):
        from types import SimpleNamespace
        change = SimpleNamespace(test="Countdown|Skip")
        setup = dict(packages="packages")
        with patch.object(host,"run_tests") as run:
            host.check("root",setup,"log",change)
            _,configured,_,tests = run.call_args.args
            self.assertIs(configured.get("without_diagnostics"), True)
            self.assertEqual(tests, ["Countdown", "Skip"])
            self.assertNotIn("without_diagnostics",setup)
            host.check("root",{**setup,"without_diagnostics":False},"probe",change)
            self.assertIs(run.call_args.args[1]["without_diagnostics"],False)
        # Normal baselines, regression and UI keep Xcode's default diagnostics.
        for target in ("NakiTests","NakiUITests"):
            cmd=host.host_command(setup,"build",target)
            self.assertNotIn("-collect-test-diagnostics",cmd)

    def test_wait_and_missing_countdown_in_the_same_case(self):
        for reason in ("QA_TIMEOUT", "QA_TIMEOUT: 延遲未開始", "QA_TIMEOUT: waiting for a callback",
                       "Asynchronous wait failed",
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

    def test_unexpected_throw_crash_and_partial_suite_do_not_count(self):
        self.assertEqual(self.report('failed: caught error: "invalid"'), "error")
        self.assertEqual(self.report("XCTAssertEqual failed", trailer="unexpected signal 6"), "crash")
        self.assertEqual(self.report("XCTAssertEqual failed", trailer="** BUILD FAILED **"), "build-failed")
        self.assertEqual(self.report("XCTAssertEqual failed", trailer=f"Test Case '{self.case}' skipped"), "not-run")
        self.assertEqual(self.report("XCTAssertEqual failed", trailer=f"Test Case '{self.case}' started."), "not-run")
        self.assertEqual(self.report("XCTAssertEqual failed", code=1), "error")

    def test_full_inventory_including_extensions(self):
        with TemporaryDirectory() as temp:
            root = Path(temp)
            folder = root/"NakiTests"
            folder.mkdir()
            body = ("final class SampleTests: XCTestCase {\n    func testOne() throws {}\n}\n"
                    "extension SampleTests {\n    func testTwo() async {}\n}\n")
            (folder/"test.swift").write_text(body)
            result = checks.inventory(root)
            self.assertEqual(checks.expand(result, ["SampleTests"]), ["SampleTests/testOne", "SampleTests/testTwo"])
            self.assertEqual(checks.expand(result, ["SampleTests/testTwo"]), ["SampleTests/testTwo"])
            with self.assertRaises(ValueError):
                checks.expand(result, ["SampleTests", "OtherTests"])
            (folder/"duplicate.swift").write_text(body)
            with self.assertRaises(ValueError):
                checks.inventory(root)


class IsolationTests(unittest.TestCase):
    def setUp(self):
        self.lock = json.loads((host.ROOT/host.LOCK).read_bytes())
        self.project = {"objects": {p["identity"]: {
            "isa": "XCRemoteSwiftPackageReference", "repositoryURL": p["location"],
            "requirement": {"kind": "exactVersion", "version": p["state"]["version"]}}
            for p in self.lock["pins"]}}

    def test_reject_dependency_drift_and_extra_entries(self):
        self.assertEqual(checks.validate_pins(self.project, self.lock), checks.pins_at(host.ROOT))
        for i in range(len(self.lock["pins"])):
            for key, wrong in (("location", "file:///local"), ("kind", "localSourceControl"),
                               ("identity", "new"), ("state", {"revision":"0"*40, "version":"9.0.0"})):
                broken = deepcopy(self.lock)
                broken["pins"][i][key] = wrong
                with self.assertRaises(ValueError):
                    checks.validate_pins(self.project, broken)
        for pins in [self.lock["pins"][:2], self.lock["pins"]*2]:
            with self.assertRaises(ValueError):
                checks.validate_pins(self.project, dict(self.lock, pins=pins))
        self.project["objects"]["local"] = {"isa": "XCLocalSwiftPackageReference"}
        with self.assertRaises(ValueError):
            checks.validate_pins(self.project, self.lock)

    def test_verify_every_public_tag_even_for_matching_semver(self):
        pins = self.lock["pins"]
        for bad in [None, *checks.PACKAGES]:
            verified = set()
            def remote(root, *args):
                url = args[2]
                if args[1] == "--get-url":
                    return url
                p = next(p for p in pins if p["location"] == url)
                verified.add(p["identity"])
                revision = "1"*40 if p["identity"] == bad else p["state"]["revision"]
                return "0"*40 + "\t" + args[3] + "\n" + revision + "\t" + args[4]
            with patch.dict("os.environ", {}, clear=True), patch.object(checks, "git", remote):
                if bad:
                    with self.assertRaises(ValueError):
                        checks.public_tags(host.ROOT, pins)
                else:
                    checks.public_tags(host.ROOT, pins)
                    self.assertEqual(verified, checks.PACKAGES.keys())

    def test_model_seed_additions_links_and_modifications(self):
        with TemporaryDirectory() as temp:
            base = Path(temp).resolve()
            seed = base/"seed"
            seed.mkdir()
            for name in checks.MODELS:
                folder = seed/name/"active"
                folder.mkdir(parents=True)
                (folder/"receipt.json").write_bytes(b"catalog")
            with self.assertRaises(ValueError):
                checks.seed_digest(seed)
            catalog = seed/"catalog-v1.cache"
            catalog.write_text("original")
            digest = checks.seed_digest(seed)
            catalog.write_text("changed")
            self.assertNotEqual(checks.seed_digest(seed), digest)
            (seed/"preferences").write_text("private")
            with self.assertRaises(ValueError):
                checks.seed_digest(seed)
            (seed/"preferences").unlink()
            other = base/"untouched"
            other.write_text("outside")
            (folder/"unsafe").symlink_to(other)
            with self.assertRaises(ValueError):
                checks.seed_digest(seed)
            self.assertEqual(other.read_text(), "outside")

    def test_only_new_registered_domains_can_move_and_failures_restore(self):
        with TemporaryDirectory() as temp:
            root = Path(temp).resolve()
            prefs = root/"Preferences"
            prefs.mkdir()
            fixed = prefs/"naki.tests.ui.plist"
            fixed.write_bytes(b"untouched")
            before = isolation.snapshot(prefs)
            names = ["naki.tests.host."+str(uuid4()).upper() for _ in range(2)]
            for name in names:
                (prefs/(name+".plist")).write_bytes(name.encode())
            with self.assertRaises(ValueError):
                isolation.preserve(prefs, before, names+[fixed.stem], root/"dirty")
            with self.assertRaises(ValueError):
                isolation.preserve(prefs, before, names+["../../outside"], root/"unsafe")
            original = Path.rename
            for i, failure in enumerate((PermissionError(), KeyboardInterrupt())):
                def inject(path, target):
                    if path.parent == prefs and path.stem == max(names):
                        raise failure
                    return original(path, target)
                with patch.object(Path, "rename", inject), self.assertRaises(type(failure)):
                    isolation.preserve(prefs, before, names, root/("interrupted"+str(i)))
                self.assertTrue(all((prefs/(k+".plist")).read_text() == k for k in names))
            moved = isolation.preserve(prefs, before, names, root/"backup")
            self.assertEqual(moved, sorted(x+".plist" for x in names))
            self.assertTrue(all((root/"backup"/name).read_text() == Path(name).stem for name in moved))
            self.assertEqual(before, isolation.snapshot(prefs))
            self.assertEqual(fixed.read_bytes(), b"untouched")

    def test_reject_linked_preference_and_unknown_keychain(self):
        with TemporaryDirectory() as temp:
            root = Path(temp).resolve()
            prefs = root/"Preferences"
            prefs.mkdir()
            path = root/"outside"
            path.write_bytes(b"original")
            name = "naki.tests.host."+str(uuid4())
            entry = prefs/(name+".plist")
            for link in (os.link, os.symlink):
                link(path, entry)
                with self.assertRaises(ValueError):
                    isolation.preserve(prefs, {}, [name], root/"saved")
                entry.unlink()
                self.assertEqual(path.read_bytes(), b"original")
            with patch.object(isolation.subprocess, "run") as run:
                with self.assertRaises(ValueError):
                    isolation.no_test_key("org.naki.cloud-inference")
                run.assert_not_called()

    def test_two_registered_hosts_can_finish_in_launch_order(self):
        from contextlib import ExitStack
        with TemporaryDirectory() as temp, ExitStack() as guards:
            root = Path(temp).resolve()
            prefs = root/"Preferences"
            prefs.mkdir()
            historic = prefs/("naki.tests.host."+str(uuid4()).upper()+".plist")
            historic.write_bytes(b"preserve me")
            initial = isolation.snapshot(prefs)
            group = isolation.ConcurrentDomains(initial)
            guards.enter_context(patch.object(isolation,"profile",return_value=prefs))
            guards.enter_context(patch.object(isolation.time,"sleep"))
            guards.enter_context(patch.object(isolation,"no_test_key"))
            guards.enter_context(patch.object(isolation,"lock_path",return_value=root/"lock"))
            blocks = []
            with isolation.batch(root), ExitStack() as cleanups:
                for name in ("first","second"):
                    folder = root/name
                    (folder/host.SCHEME).parent.mkdir(parents=True)
                    config = folder/"host.xcconfig"
                    config.write_text("PRODUCT_BUNDLE_IDENTIFIER = org.naki.miai.qa.t"+uuid4().hex+
                                      ".$(TARGET_NAME:rfc1034identifier)\n")
                    setup = dict(config=config, home=folder, fixture=folder/"models",
                                 scheme="<TestAction></TestAction>", cohort=group)
                    log = folder/"run.log"
                    params = host.isolated_scheme(folder,setup,log)
                    stack = cleanups.enter_context(ExitStack())
                    stack.enter_context(isolation.host_run(setup,params,log))
                    target = prefs/("naki.tests.host."+params["NAKI_TEST_RUN_ID"].upper()+".plist")
                    target.write_bytes(name.encode())
                    blocks.append((stack,target))
                # First host removes only its own plist after the other host has started.
                blocks[0][0].close()
                self.assertFalse(blocks[0][1].exists())
                self.assertEqual(blocks[1][1].read_bytes(),b"second")
                blocks[1][0].close()
            self.assertEqual(isolation.snapshot(prefs),initial)
            self.assertEqual(historic.read_bytes(),b"preserve me")
            self.assertFalse((root/"lock").exists())

    def test_shared_host_cannot_claim_unregistered_or_existing_files(self):
        name = "naki.tests.ui."+str(uuid4()).upper()
        other = "naki.tests.host."+str(uuid4()).upper()
        original = {name+".plist":1}
        group = isolation.ConcurrentDomains(original)
        for current,files in (({}, {other}),({name+".plist":2},{other}),
                              (original,{name}),({**original,other+".plist":2},{other})):
            with self.assertRaises(ValueError):
                group.reserve(current,"one",files)
        self.assertEqual(group.reserve(original,"one",{other}), original)
        with self.assertRaises(ValueError):
            group.reserve(original,"two",{other})

    def test_settlement_and_individual_receipts_on_real_host_context_exit(self):
        with TemporaryDirectory() as temp:
            root = Path(temp).resolve()
            prefs = root/"Preferences"
            prefs.mkdir()
            (root/host.SCHEME).parent.mkdir(parents=True)
            config = root/"host.xcconfig"
            config.write_text("PRODUCT_BUNDLE_IDENTIFIER = org.naki.miai.qa.t"+uuid4().hex+
                              ".$(TARGET_NAME:rfc1034identifier)\n")
            setup = dict(config=config, home=root, fixture=root/"models", scheme="<TestAction></TestAction>")
            log = root/"runs"/"mutation.log"
            log.parent.mkdir()
            params = host.isolated_scheme(root, setup, log)
            with patch.object(isolation, "profile", return_value=prefs), patch.object(isolation.time, "sleep"), \
                    patch.object(isolation, "no_test_key") as key:
                with patch.object(isolation, "lock_path", return_value=root/"lock"), \
                        isolation.batch(root), isolation.host_run(setup, params, log):
                    name = "naki.tests.host."+params["NAKI_TEST_RUN_ID"].upper()
                    (prefs/(name+".plist")).write_text("example")
            self.assertEqual(key.call_count, 2)
            self.assertFalse(list(log.parent.glob("*.json")))
            self.assertEqual(json.loads(isolation.receipt_path(log, ".isolation.json").read_bytes()), params)
            audit = json.loads(isolation.receipt_path(log, ".clean.json").read_bytes())
            self.assertEqual(audit["tracked"], json.loads((root/"settled.json").read_bytes())["tracked"])
            self.assertEqual(audit["archived"], [name+".plist"])
            self.assertEqual(isolation.snapshot(prefs), {})

    def test_batch_settles_late_rewrite_after_failed_test(self):
        with TemporaryDirectory() as temp:
            root = Path(temp).resolve()
            prefs = root/"Preferences"
            prefs.mkdir()
            name = "naki.tests.miai."+str(uuid4())
            untouched = prefs/("naki.tests.miai."+str(uuid4())+".plist")
            untouched.write_bytes(b"preserve")
            before = isolation.snapshot(prefs)
            def late(seconds):
                if seconds == 10:
                    (prefs/(name+".plist")).write_bytes(b"delayed")
            with patch.object(isolation, "profile", return_value=prefs), patch.object(isolation.time, "sleep", late):
                with self.assertRaises(InterruptedError), patch.object(isolation, "lock_path", return_value=root/"lock"), \
                        isolation.batch(root):
                    isolation._active.add(name)
                    raise InterruptedError()
            self.assertEqual(before, isolation.snapshot(prefs))
            self.assertEqual((root/"delayed-preferences"/(name+".plist")).read_bytes(), b"delayed")
            self.assertEqual(json.loads((root/"settled.json").read_bytes())["tracked"], [name])
            self.assertIsNone(isolation._active)

    def test_all_host_entrypoints_reject_ambient_test_overrides(self):
        from types import SimpleNamespace
        with TemporaryDirectory() as tmp:
            args = SimpleNamespace(output=Path(tmp)/"out", workers=1, release=False, plan_only=False)
            with patch.object(host.engine, "execute") as attempted:
                for key in ("TEST_RUNNER_FOO", "XCODE_XCCONFIG_FILE", "SWIFTPM_MIRROR_CONFIG",
                            "NAKI_SNAPSHOT_RECORD", "NAKI_UI_TEST_DEFAULTS_SUITE", "NAKI_TEST_RUN_ID",
                            "NAKI_UI_TEST_KEYCHAIN_SERVICE", "NAKI_QA_DOMAINS", "NAKI_MIAI_FIXTURE_DIR",
                            "XCTestConfigurationFilePath", "GIT_INDEX_FILE", "GIT_DIR", "GIT_WORK_TREE"):
                    with self.subTest(key=key), patch.dict(os.environ, {key: "forbidden"}):
                        with self.assertRaises(ValueError):
                            host.execute(args)
                attempted.assert_not_called()
                self.assertFalse(args.output.exists())
        with patch.dict(os.environ, {"NAKI_QA_PACKAGES":"fixtures", "NAKI_PLUGINS_DIR":"plugins"}, clear=True):
            checks.safe_environment()

    def test_legacy_shared_suites_have_an_exclusive_interruptible_owner(self):
        with TemporaryDirectory() as temp:
            root = Path(temp).resolve()
            lock = root/"naki-host.lock"
            with self.assertRaises(KeyboardInterrupt), isolation.exclusive(lock):
                self.assertTrue(lock.is_dir())
                with self.assertRaises(FileExistsError), isolation.exclusive(lock):
                    self.fail("Second runner should stop before calling XCTest")
                raise KeyboardInterrupt()
            self.assertFalse(lock.exists())
            with isolation.exclusive(lock):
                self.assertTrue(lock.exists())
            self.assertFalse(lock.exists())
            lock.symlink_to(root/"unrelated")
            with self.assertRaises(FileExistsError), isolation.exclusive(lock):
                self.fail("Do not replace a dangling link")
            self.assertTrue(lock.is_symlink())

    def test_signals_around_engine_start_leave_no_batch_lock(self):
        child = """
from pathlib import Path
import sys, os, signal, host_isolation as h
root = Path(sys.argv[1])
h.profile = lambda: root
h.lock_path = lambda: root/'guard'
try:
    with h.batch(root):
        assert h.lock_path().is_dir()
        os.kill(os.getpid(), int(sys.argv[2]))
except KeyboardInterrupt:
    sys.exit(130)
"""
        for sig in (signal.SIGTERM, signal.SIGINT):
            with self.subTest(signal=sig), TemporaryDirectory() as root:
                run = subprocess.run([sys.executable, "-B", "-c", child, root, str(int(sig))],
                                     cwd=Path(__file__).parent, timeout=6)
                self.assertEqual(list(Path(root).iterdir()), [])
                self.assertEqual(run.returncode, 128+int(sig))

    def test_separate_credentials_homes_and_run_ids(self):
        with TemporaryDirectory() as temp:
            root = Path(temp)
            scheme = root/host.SCHEME
            scheme.parent.mkdir(parents=True)
            setup = dict(home=root/"private&home", fixture=root/"fixtures", scheme="<TestAction></TestAction>")
            a, b = [host.isolated_scheme(root, setup, root/(key+".log")) for key in ("first", "second")]
            for key in ["NAKI_UI_TEST_KEYCHAIN_SERVICE", "NAKI_TEST_RUN_ID"]:
                self.assertNotEqual(a[key], b[key])
            self.assertTrue(b["NAKI_UI_TEST_KEYCHAIN_SERVICE"].startswith("org.naki.miai.qa."))
            self.assertNotIn(a["NAKI_TEST_RUN_ID"], scheme.read_text())
            self.assertIn("private&amp;home", scheme.read_text())


if __name__ == "__main__":
    unittest.main()
