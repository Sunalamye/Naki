"""Negative checks for acceptance, distribution and the handoff to GitHub. No network or uploads."""
from copy import deepcopy
import hashlib
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch
from uuid import uuid4

import acceptance
import distribution
import host_checks as checks
import qa
import release
import resource_checks as resources


class GateTests(unittest.TestCase):
    def test_duplicate_renamed_and_skipped_javascript(self):
        body = "ok 1 - A\nok 2 - B\n1..2\n# tests 2\n# pass 2\n# fail 0\n# cancelled 0\n# skipped 0\n# todo 0\n"
        expected = dict(count=2, caseSHA256=hashlib.sha256(b"A\nB\n").hexdigest())
        resources.check_tap(body, expected)
        for wrong in [body.replace("2 - B", "1 - A"), body.replace(" - A", " - C"), body+"# fail 0\n",
                      body.replace("skipped 0", "skipped 1"), body.replace("B", "B # TODO"),
                      body.replace("ok 1", "not ok 1"), body.replace("1..2", "1..3")]:
            with self.assertRaises(ValueError):
                resources.check_tap(wrong, expected)

    def test_unexpected_ui_test_skip_timeout_and_crash(self):
        case = "Test Case '-[NakiUITests.SettingsTests testLocal]' "
        valid = case+"started.\n"+case+"passed (1 second).\n** TEST SUCCEEDED **\n"
        expected = ["SettingsTests/testLocal"]
        qa.verify_ui({"code": 0}, valid, expected)
        for code, bad in [(0, valid.replace("passed", "skipped")), (0, valid.replace("started", "passed")),
                          (0, valid+valid), (0, valid+"QA_TIMEOUT"), (0, valid+"Fatal error:"),
                          (0, valid+"** TEST FAILED **"), (124, valid)]:
            with self.assertRaises(ValueError):
                qa.verify_ui({"code": code}, bad, expected)

    def test_ui_requires_a_fresh_journaled_suite_for_every_case(self):
        with TemporaryDirectory() as temp:
            root = Path(temp)
            receipts = root/"receipts"
            receipts.mkdir()
            token = str(uuid4())
            prefix = "naki.tests.ui."
            base = prefix+token.upper()
            x, y = [prefix+str(uuid4()).upper() for _ in range(2)]
            (receipts/"test.isolation.json").write_text(json.dumps(dict(NAKI_TEST_RUN_ID=token)))
            clean = receipts/"test.clean.json"
            clean.write_text(json.dumps(dict(tracked=[base, x, y])))
            qa.verify_ui_suites(root, 2)
            for bad in ([x, y], [base], [base, x], [base, x, x], [base, x, y, y], [base, x, prefix+"other"]):
                clean.write_text(json.dumps(dict(tracked=bad)))
                with self.subTest(bad=bad), self.assertRaises(ValueError):
                    qa.verify_ui_suites(root, 2)

    def test_reused_domain_or_missing_receipt_invalidates_a_successful_run(self):
        with TemporaryDirectory() as temp:
            root = Path(temp).resolve()
            receipts = root/"receipts"
            receipts.mkdir()
            token = str(uuid4())
            service = "org.naki.miai.qa."+uuid4().hex
            suite = "naki.tests.host."+token.upper()
            paths = [root/"before.log", root/"after.log"]
            for log in paths:
                (receipts/(log.stem+".isolation.json")).write_text(json.dumps(
                    dict(NAKI_TEST_RUN_ID=token, NAKI_UI_TEST_KEYCHAIN_SERVICE=service)))
                (receipts/(log.stem+".clean.json")).write_text(json.dumps(dict(tracked=[suite], testKeyAbsent=True)))
                log.with_suffix(".suite").write_text(suite)
            (root/"settled.json").write_text(json.dumps(dict(tracked=[suite])))
            acceptance.check_domains(root, paths[:1])
            with self.assertRaises(ValueError):
                acceptance.check_domains(root, paths)
            (root/"settled.json").unlink()
            with self.assertRaises(ValueError):
                acceptance.check_domains(root, paths[:1])
            self.assertFalse((root/"settled.json").exists())

    def test_read_only_swiftpm_metadata_does_not_mutate_input(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            p = root/"alternates"
            p.write_text("old")
            p.chmod(0o400)
            with patch.object(Path, "replace", side_effect=PermissionError):
                with self.assertRaises(PermissionError):
                    checks.replace_metadata(p, "new")
            self.assertEqual(p.read_text(), "old")
            self.assertEqual(list(root.iterdir()), [p])
            checks.replace_metadata(p, "new")
            self.assertEqual(p.read_text(), "new")
            self.assertEqual(p.stat().st_mode & 0o777, 0o400)
            with self.assertRaises(ValueError):
                checks.retarget_private_packages(root, root, [])

    def test_git_and_version_preflight(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            checks.git(root, "init", "-q")
            checks.clean(root)
            other = root/"another-developer"
            other.write_text("unchanged")
            with self.assertRaises(ValueError):
                checks.clean(root)
            self.assertEqual(other.read_text(), "unchanged")
            (root/checks.BUNDLE).mkdir()
            project = root/checks.BUNDLE/"project.pbxproj"
            project.write_text("MARKETING_VERSION = 1.2.3;\n"*4)
            (root/"README.md").write_text("badge/version-1.2.3-green")
            (root/"CLAUDE.md").write_text("| App version | 1.2.3 |\n")
            distribution.check_version(root, "1.2.3")
            for version in ["v1.2.3", "1.2.4", "1.2", "01.2.3"]:
                with self.assertRaises(ValueError):
                    distribution.check_version(root, version)
            project.write_text(project.read_text()+"MARKETING_VERSION = 1.2.2;\n")
            with self.assertRaises(ValueError):
                distribution.check_version(root, "1.2.3")

    def test_exploration_switches_cannot_ship(self):
        with TemporaryDirectory() as temp:
            binary = Path(temp)/"Naki"
            binary.write_bytes(b"Contents/MacOS/Naki")
            distribution.check_production_binary(binary)
            for marker in (b"PROBE_MUTANT", b"PROBE_ACTIVE ", b"PROBE_RUN ", b"PROBE_TIME", b"CLOCK_TRACE "):
                binary.write_bytes(b"\x00"+marker+b"\x00")
                with self.assertRaises(ValueError):
                    distribution.check_production_binary(binary)

    def test_payload_blocks_remote_catalog_and_disposable_test_outputs(self):
        for relative in ("ai/Catalog/V1.json", "Model/catalog-v1.cache", "Resources/v1.sig", "Data/Miai.aar",
                         "Code/Build.xctestrun", "Naki.debug.dylib", "Debug/foo.xcresult", "Data/.env", "user.env"):
            with self.subTest(relative=relative), self.assertRaises(ValueError):
                distribution.check_payload_path(relative)
        for relative in ("Data/Config/v1.json", "Resources/Info.plist", "Contents/MacOS/Naki"):
            distribution.check_payload_path(relative)

    def test_mount_always_detaches_after_failure_or_signal(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            for index, exception in enumerate([ValueError, KeyboardInterrupt, SystemExit]):
                point = root/str(index)
                with patch.object(distribution, "output") as run, \
                        patch.object(distribution.os.path, "ismount", side_effect=[True, True, False]):
                    with self.assertRaises(exception):
                        with distribution.mount(root/"test.dmg", point):
                            raise exception()
                    self.assertEqual(run.call_args.args, ("hdiutil", "detach", point))
            with patch.object(distribution, "output") as run, \
                    patch.object(distribution.os.path, "ismount", return_value=False):
                with self.assertRaises(ValueError):
                    with distribution.mount(root/"test.dmg", root/"missing"):
                        self.fail("Not mounted")
                self.assertFalse(any("detach" in call.args for call in run.call_args_list))

    def test_release_notes_match_the_delivered_files_and_deployment_targets(self):
        body = ("## 下載\n| 平台 | 檔案 | 說明 |\n|---|---|---|\n"
                "| macOS 26+ | `Naki.dmg`、`Naki.zip` | 安裝 |\n"
                "| iOS 17+ | `Naki-M.ipa` | 需簽署 |\n\n## 完整變更\n")
        release.check_downloads(body)
        for src,dst in [("Naki.dmg","Naki.zip"), ("Naki-M.ipa","Naki.ipa"), ("macOS 26+","macOS 13+"),
                        ("iOS 17+","macOS 26+"), ("Naki.zip","Naki.zip Naki.pkg"),("Naki.dmg","")]:
            with self.assertRaises(ValueError):
                release.check_downloads(body.replace(src,dst))

    def test_publication_only_accepts_exact_description_and_digests(self):
        hashes = {name: hashlib.sha256(name.encode()).hexdigest() for name in distribution.NAMES}
        info = dict(name="Naki v1.2.3", tagName="v1.2.3", isPrerelease=False, body="notes",
                    assets=[dict(name=name, state="uploaded", digest="sha256:"+value, size=1)
                            for name, value in hashes.items()])
        release.check_assets(info, "1.2.3", hashes, "notes")
        for bad in [dict(body="old"), dict(tagName="v1.2.2"), dict(isPrerelease=True),
                    dict(assets=info["assets"][:2]), dict(assets=info["assets"]*2)]:
            with self.assertRaises(ValueError):
                release.check_assets(info | bad, "1.2.3", hashes, "notes")
        for bad in [dict(size=0), dict(digest=None), dict(state="new")]:
            broken = deepcopy(info)
            broken["assets"][0].update(bad)
            with self.assertRaises(ValueError):
                release.check_assets(broken, "1.2.3", hashes, "notes")


if __name__ == "__main__":
    unittest.main()
