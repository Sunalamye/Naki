#!/usr/bin/env python3
"""One mutation per Naki XCTest run, using pinned package checkouts and isolated settings."""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
from uuid import uuid4
from xml.sax.saxutils import quoteattr

ROOT = Path(__file__).resolve().parents[1]
SDK = Path(os.environ.get("MIAI_SDK_ROOT", ROOT.parent/"MiaiCoreML")).resolve()
sys.path.insert(0, str(SDK/"scripts/quality"))
import engine
import swift_matrix
from engine import arguments, edit, execute

engine.ROOT = swift_matrix.ROOT = ROOT
BOT = "command/Services/Bot/"
PLAY = BOT+"MiaiBot.swift"
CONTROLLER = BOT+"NativeBotController.swift"
CLOUD = BOT+"CloudBot.swift"
CHOICE = BOT+"LocalModels.swift"
REPLAY = "command/Services/MCP/Tools/ReplayTools.swift"
RECORDER = "command/Services/Bridge/GameRecorder.swift"
SETTINGS = "command/App/SettingsStore.swift"
PANEL = "command/Views/LocalModelSettings.swift"
MODELS = "command/Models/GameModels.swift"
BUNDLE = "Naki.xcodeproj"
SCHEME = BUNDLE+"/xcshareddata/xcschemes/Naki.xcscheme"
LOCK = BUNDLE+"/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"

PREFS = "Preferences"
PANEL_LAYOUT = "SettingsShowsRulesOnlyWithASelectedModel"
LIVE = "LiveSelectionAndAuthorization"
MAP = "Mapper"
RESET = "PendingWorkResetAndCancellation"
AVAIL = "IndependentEnginesAndRecovery"
VIEWER = "ExplicitReplaySeatAndSources"
LOADER = "ReviewLoaderFailureCancelAndReuse"
DAMAGED = "DamagedAndPartialRoundRecovery"
YONMA = "YonmaIndependentLoadAndStatusLabels"
WRITE = "RecorderRejectsUnencodableEventWithoutPublishingPartialFile"


def prepare(folder):
    # No reset, in-place mutation, package update, development server, or real keychain.
    dirs = ["Naki", "Naki-M", "Naki-MUITests", BUNDLE, "NakiTests", "NakiUITests", "command", "scripts"]
    paths = subprocess.check_output(["git", "ls-files", "-co", "--exclude-standard", "-z", "--",
                                     *dirs], cwd=ROOT).split(b"\0")
    for item in paths:
        if not item:
            continue
        name = os.fsdecode(item)
        origin, target = ROOT/name, folder/name
        if not origin.exists():
            continue
        if origin.is_symlink() or not origin.is_file():
            raise RuntimeError(f"Unexpected source {name}")
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(origin, target)
    # Preserve the production project and Package.resolved, including the SDK pin.
    # Require an explicit, populated Xcode SourcePackages directory.
    packages = Path(os.environ.get("NAKI_QA_PACKAGES", ROOT/"build-test/SourcePackages")).resolve()
    pins = json.loads((folder/LOCK).read_text())["pins"]
    sdk_pin = next(dep["state"] for dep in pins if dep["identity"] == "miaicoreml")
    sdk_head = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=SDK, text=True).strip()
    if sdk_pin != {"revision": sdk_head, "version": "0.1.1"}:
        raise RuntimeError("Use Naki's exact MiaiCoreML dependency commit for integration mutations")
    for dep in pins:
        package = packages/"checkouts"/dep["location"].split("/")[-1].removesuffix(".git")
        if (subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=package, text=True).strip()
            != dep["state"]["revision"] or subprocess.check_output(["git", "status", "--porcelain"], cwd=package)):
            raise RuntimeError(f"Unverified dependency {package.name}")
    isolated = folder.parent/"SourcePackages"
    subprocess.run(["cp", "-cR", packages, isolated], check=True)
    state = isolated/"workspace-state.json"
    # Xcode records absolute paths for binary targets. Retarget only this copy.
    state.write_text(state.read_text().replace(str(packages)+"/", str(isolated)+"/"))
    seed = Path(os.environ["MIAI_SEED"]).resolve()
    assert len(list(seed.glob("*/active/receipt.json"))) == 3
    fixture = folder.parent/"models"
    subprocess.run(["cp", "-cR", seed, fixture], check=True)
    home = folder.parent/"test-home"
    home.mkdir()
    # Keep Xcode's SwiftPM resolution records separate from both the user's
    # library and the per-test model cache cleared after each invocation.
    resolver = folder.parent/"resolve-home"
    resolver.mkdir()
    params = {"CFFIXED_USER_HOME": str(home), "NAKI_UI_TEST_KEYCHAIN_SERVICE": "org.naki.miai.qa."+uuid4().hex,
              "NAKI_MIAI_FIXTURE_DIR": str(fixture)}
    variables = "".join(f'<EnvironmentVariable key={quoteattr(k)} value={quoteattr(v)} isEnabled="YES" />'
                        for k, v in params.items())
    scheme = folder/SCHEME
    xml = scheme.read_text()
    assert "NAKI_UI_TEST_KEYCHAIN_SERVICE" not in xml and xml.count("</TestAction>") == 1
    xml = xml.replace('shouldUseLaunchSchemeArgsEnv = "YES"', 'shouldUseLaunchSchemeArgsEnv = "NO"')
    scheme.write_text(xml.replace("</TestAction>", f"<EnvironmentVariables>{variables}</EnvironmentVariables></TestAction>"))
    return dict(packages=isolated, home=home, pins=pins, resolver=resolver)


def run_tests(folder, setup, log, selection):
    build = folder.parent/"DerivedData"
    tests = sorted({"test"+x for x in selection})
    cmd = ["xcodebuild", "test", "-project", BUNDLE, "-scheme", "Naki", "-derivedDataPath", build,
           "-clonedSourcePackagesDirPath", setup["packages"], "-disablePackageRepositoryCache", "-skipPackageUpdates", "-disableAutomaticPackageResolution",
           "-onlyUsePackageVersionsFromResolvedFile", "-jobs", "4", "-destination", "platform=macOS,arch=arm64",
           "-parallel-testing-enabled", "NO", "CODE_SIGN_IDENTITY=-"]
    cmd.extend("-only-testing:NakiTests/MiaiIntegrationTests/"+test for test in tests)
    env = dict(os.environ)
    env["CFFIXED_USER_HOME"] = str(setup["resolver"])
    run, text = engine._process(cmd, folder, log, 420, env)
    if json.loads((folder/LOCK).read_text())["pins"] != setup["pins"]:
        raise RuntimeError("The test host changed dependency revisions")
    # Keep the xctest stdout and its digest. Never retain compiled test models.
    for directory in (setup["home"]/"Library/Caches", build/"Logs/Test"):
        if directory.exists():
            shutil.rmtree(directory)
    def observed(result):
        return set(re.findall(r"Test Case '-\[NakiTests.MiaiIntegrationTests (\w+)\]' "+result, text))
    started, passed, failed = map(observed, ("started", "passed", "failed"))
    run["started"] = len(started)
    run["cases"] = sorted(started)
    if run["code"] == 124:
        status = "timeout"
    elif run["code"] < 0 or re.search(r"Fatal error:|crashed|unexpected signal|exited with signal", text, re.I):
        status = "crash"
    elif not started and ("BUILD FAILED" in text or "error:" in text):
        status = "build-failed"
    elif started != set(tests) or started != passed | failed or observed("skipped"):
        status = "not-run"
    elif run["code"] == 0 and started == passed and "** TEST SUCCEEDED **" in text:
        status = "survived"
    elif (run["code"] == 65 and failed and "** TEST FAILED **" in text and
          re.search(r"error: -\[NakiTests\.MiaiIntegrationTests .* : (XCT|.*threw error|failed)", text)):
        status = "detected"
        run["failedCases"] = sorted(failed)
    else:
        status = "error"
    return dict(status=status, **run)


def check(folder, setup, log, mutation):
    return run_tests(folder, setup, log, mutation.test.split("|"))


def baseline(folder, setup, output, probes):
    tests = {t for m in probes for t in m.test.split("|")}
    result = run_tests(folder, setup, output.with_suffix(".log"), tests)
    output.with_suffix(".json").write_text(json.dumps(result, indent=2))
    if result["status"] != "survived":
        raise RuntimeError(f"Naki baseline failed: {result}")


def selection(n):
    if n >= 176: return MAP
    if n in (99, 105, 149, 160): return RESET
    if n == 167: return DAMAGED
    return AVAIL


def plan():
    yield from swift_matrix.operators(PLAY, "inference", selection)
    yield from swift_matrix.operators(CHOICE, "preferences", lambda n: PREFS if n < 40 else None)
    yield from swift_matrix.operators(PANEL, "review", lambda n: PANEL_LAYOUT if n == 22 else LOADER if 113 < n < 197 else None)
    yield from swift_matrix.operators(REPLAY, "recording",
                                      lambda n: VIEWER if 136 < n <= 177 or n in (192, 193) else None)
    yield from swift_matrix.operators(RECORDER, "recording", lambda n: LOADER if n >= 118 else None)
    yield from swift_matrix.operators(CONTROLLER, "controller", lambda n:
                                      YONMA if n == 186 else AVAIL if n in (192, 265, 266, 267, 642) else None)
    yield from swift_matrix.operators(MODELS, "source", lambda n: VIEWER if n == 200 else None)
    yield from swift_matrix.operators(CLOUD, "cloud", lambda n: AVAIL if n == 107 else None)
    for path, group, cases in (
        (CHOICE, "preferences", [
            ("lookup", PREFS, "is3P ? sanma : yonma", "is3P ? yonma : sanma"),
            ("sanma", PREFS, "sanma = verified.modelID", "sanma = nil"),
            ("yonma", PREFS, "yonma = verified.modelID", "yonma = nil"),
            ("reset", PREFS, "if is3P { sanma = nil }", "if !is3P { sanma = nil }"),
            ("east", PREFS, "var eastOnly = false", "var eastOnly = true"),
            ("read", PREFS, "return saved", "return Self()"),
            ("persist", PREFS, "defaults.set(data, forKey: Self.key)", "_ = data"),
            ("load-live", "RuntimeWiring", "settings?.localModels ?? LocalModelChoice()", "LocalModelChoice()"),
            ("load-replay", "RuntimeWiring", "store: store) { choice }", "store: store) { LocalModelChoice() }"),
        ]),
        (SETTINGS, "preferences", [
            ("settings-store", PREFS, "didSet { localModels.save(to: defaults) }", "didSet {}"),
            ("settings-init", PREFS, "_localModels = LocalModelChoice.load(from: defaults)", "_localModels = LocalModelChoice()"),
        ]),
        ("command/App/NakiRuntime.swift", "preferences", [
            ("wiring", "RuntimeWiring", "coordinator.bot.localModels = .live(settings)", "coordinator.bot.localModels = nil"),
        ]),
        (PLAY, "inference", [
            ("store", AVAIL, "store.open(modelID: modelID)", 'store.open(modelID: "absent")'),
            ("seat", RESET, "loaded, seat: seat", "loaded, seat: seat + 1"),
            ("round-identity", RESET, 'name: "miai-" + name', 'name: name'),
            ("reset", RESET, "bundled?.reset()", "_ = bundled"),
            ("abort", AVAIL, "state = .unavailable(requested)", "state = .bundled"),
            ("snapshot", AVAIL, "state = .snapshot(requested)", "state = .unavailable(requested)"),
            ("round-retire", RESET, "round = nil", "_ = round"),
            ("generation", RESET, "        revision &+= 1\n        pending?.cancel()",
             "        revision &+= 0\n        pending?.cancel()"),
            ("fallback", AVAIL, "if case .failure = local { healthy = false }",
             "if case .failure = local { healthy = true }"),
            ("activation", RESET, "state = .active(requested, cpuFallback: fallback)", "state = .bundled"),
            ("retry-report", RESET, "cpuFallback: fallback)", "cpuFallback: !fallback)"),
            ("fallback-filter", AVAIL, "return healthy ? result : nil", "return result"),
            ("table", AVAIL, "players: is3P ? 3 : 4", "players: is3P ? 4 : 3"),
            ("selection", AVAIL, "choice.modelID(is3P: is3P)", "choice.modelID(is3P: !is3P)"),
            ("active-engine", AVAIL, "if case .active = state { return true }", "if case .active = state { return false }"),
            ("post-cancel", RESET, "if Task.isCancelled {", "if false {"),
        ]),
        (PLAY, "mapping", [
            ("sanma", MAP, "source: is3P ? DecisionSource.miaiSanma", "source: !is3P ? DecisionSource.miaiSanma"),
            ("probability", MAP, "prob: Double(option.probability)", "prob: 0"),
            ("range", MAP, "(0...1).contains(option.probability)", "true"),
            ("dedup", MAP, "where seen.insert(row.id).inserted", "where true"),
            ("post-call", MAP, "action: afterCall ? nil : response", "action: response"),
            ("riichi", MAP, 'action = ["type": "reach", "actor": seat]', 'action = ["type": "none"]'),
            ("red", MAP, 'discard = action["pai"] as? String', 'discard = "1m"'),
            ("north", MAP, 'action["type"] = "nukidora"', 'action["type"] = "kita"'),
        ]),
        (CONTROLLER, "controller", [
            ("config", AVAIL, "let local = configured(base)", "let local = base"),
            ("store", AVAIL, "localAnalysis = engine", "localAnalysis = nil"),
            ("status", AVAIL, "status.localAnalysis = localAnalysis?.state ?? .bundled", "status.localAnalysis = .bundled"),
            ("name", LIVE, 'status.modelName = "Miai " + id', 'status.modelName = id'),
        ]),
        (BOT+"MahjongBot.swift", "source", [
            ("sanma", MAP, 'miaiSanma = "local-miai3p"', 'miaiSanma = "local"'),
            ("yonma", MAP, 'miaiYonma = "local-miai4p"', 'miaiYonma = "local"'),
        ]),
        (MODELS, "display", [
            ("cloud", YONMA, 'if isCloudDecision { return is3P ?', 'if !isCloudDecision { return is3P ?'),
            ("hardware", YONMA, 'return cpuFallback ? "Miai', 'return !cpuFallback ? "Miai'),
            ("unavailable", YONMA, 'localAnalysis, !is3P && modelName', 'localAnalysis, is3P && modelName'),
        ]),
        (RECORDER, "recording", [
            ("partial", WRITE, 'systemLog("[錄影] 事件序列化失敗，取消寫入不完整的對局")\n                return nil',
             'continue'),
        ]),
        (REPLAY, "recording", [
            ("model", VIEWER, "controller.localModels = models", "controller.localModels = nil"),
            ("offer", VIEWER, "offline.removeValue(forKey: MJAIEventKey.oplistSequence)", "_ = offline"),
            ("decision", VIEWER, "observe?(index, controller.botState", "observe?(index + 1, controller.botState"),
            ("source", VIEWER, 'offline["id"] = playerId', 'offline["id"] = playerId + 1'),
            ("inject", VIEWER, "let offline = offlineEvent(event, playerId: playerId)", "let offline = event"),
        ]),
        (PANEL, "review", [
            ("link", LOADER, "O_RDONLY | O_NOFOLLOW | O_NONBLOCK", "O_RDONLY | O_NONBLOCK"),
            ("cap", LOADER, "handle.read(upToCount: size + 1)", "handle.read(upToCount: size - 1)"),
            ("viewer", VIEWER, "models: models, viewer: viewer", "models: models, viewer: nil"),
            ("model", VIEWER, "models: models, viewer: viewer", "models: nil, viewer: viewer"),
            ("position", VIEWER, "Step(id: index + 1", "Step(id: index"),
            ("steps", LOADER, "self.steps = results", "self.steps = []"),
            ("start", LOADER, "        steps = []", "        _ = steps"),
            ("complete", LOADER, "self.complete = true", "self.complete = false"),
            ("failure", LOADER, "self.failed = true", "self.failed = false"),
            ("stop", LOADER, "        running = false\n    }", "        running = true\n    }"),
            ("finish", LOADER, "self?.running = false", "self?.running = true"),
            ("preflight", LOADER, "try MiaiReplay.validate(data, players: players, viewer: viewer)", "_ = players"),
        ]),
    ):
        for name, test, before, after in cases:
            yield edit(path, group, group+"-"+name, before, after, test)


if __name__ == "__main__":
    parser = arguments(__doc__)
    parser.set_defaults(workers=1)
    args = parser.parse_args()
    if args.workers != 1:
        parser.error("Use one worker to give the Xcode test host exclusive access to the app identifier")
    execute(args, list(plan()), prepare, check, baseline)
