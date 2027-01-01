#!/usr/bin/env python3
"""One mutation per Naki XCTest run, using pinned package checkouts and isolated settings."""
import json
import os
from pathlib import Path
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
from host_isolation import batch, host_run, receipt_path
from mutantkit import supplement
from engine import arguments, edit
from evidence import classify_host
from host_checks import (BUNDLE, LOCK, SCHEME, hash_file, inventory, pins_at, require,
                         retarget_private_packages, safe_environment, seed_digest, verify_checkouts)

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

INVALID = "SelectionFailsWhenInstalledReceiptDisappears"
BLOCK = "AutoPlayEngineTests/CancelledDecisionCannotBypassSenders"
RACE = "AutoPlayEngineTests/CancelAndClaimHaveExactlyOneWinner"
MANUAL = "AutoPlayEngineTests/ManualReplacesSameOfferDelayButRecommendationWakeDoesNot"
RUNTIME = "AutoPlayEngineTests/RuntimeCancelsOnlyTheDisplayedOffer"
BRIDGE = "command/Services/Bridge/"
RULE = BRIDGE+"MatchLength.swift"
LENGTH = "AuthenticatedGameModesAndMalformedConfig"
RECONNECT = "BridgeRuleResetsAndReconnect"
SCOPE = "MatchScopeAndRecording"
TEMPORARY = "TemporaryLengthBelongsOnlyToLiveGame"
REVIEW_RULE = "ReviewRuleSnapshotCannotBeReplaced"
SELECT = "LibrarySelectionSeparationAndCancellation"
IDENTITY = "ModelIdentityPerDecisionAndHardware"
AUTO = BOT+"AutoPlayEngine.swift"
POLICY = BOT+"AutoPlayCountdown.swift"
OPERATIONS = BRIDGE+"LiqiOperationStore.swift"
SIDEBAR = "command/Views/DecisionSidebar.swift"
DELAY = "AutoPlayEngineTests/CountdownPolicyUsesAnimationAgeAndDeadline"
CANCEL = "AutoPlayEngineTests/CountdownCancellationLocksOnlyThisOffer"
CLEAR = "AutoPlayEngineTests/CountdownEndsWithOfferAndDoesNotCancelAReplacement"
SEND = "AutoPlayEngineTests/CountdownExpiresBeforeSendAndCannotRecallOrRetryAsFresh"
CHANGED = "AutoPlayEngineTests/CountdownRefusesChangedDecisionAndStalePass"
DEADLINE = "AutoPlayEngineTests/DeadlineProtectionSkipsFalseCountdownForEveryPath"
HEADING = "UISnapshotTests/CountdownHeadingInRegularAndNarrowSidebars"
PREFS = "Preferences"
PANEL_LAYOUT = "SettingsKeepPickersVisibleWithoutGlobalRule"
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
    dirs = ["Naki", "Naki-M", "Naki-MUITests", BUNDLE, "NakiTests", "NakiUITests", "command", "scripts",
            "docs/ui-reference/app-baseline"]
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
    pins = pins_at(folder)
    trees = verify_checkouts(packages, pins, SDK)
    isolated = folder.parent/"SourcePackages"
    subprocess.run(["cp", "-cR", packages, isolated], check=True)
    retarget_private_packages(packages, isolated, pins)
    seed = Path(os.environ["MIAI_SEED"]).resolve()
    seed_hash = seed_digest(seed)
    fixture = folder.parent/"models"
    subprocess.run(["cp", "-cR", seed, fixture], check=True)
    require(seed_digest(fixture) == seed_hash and verify_checkouts(isolated, pins, SDK) == trees,
            "Copy changed the fixture or dependency graph")
    home = folder.parent/"test-home"
    home.mkdir()
    # Keep Xcode's SwiftPM resolution records separate from both the user's
    # library and the per-test model cache cleared after each invocation.
    resolver = folder.parent/"resolve-home"
    resolver.mkdir()
    xml = (folder/SCHEME).read_text()
    assert "NAKI_UI_TEST_KEYCHAIN_SERVICE" not in xml and xml.count("</TestAction>") == 1
    xml = xml.replace('shouldUseLaunchSchemeArgsEnv = "YES"', 'shouldUseLaunchSchemeArgsEnv = "NO"')
    config = folder.parent/"host.xcconfig"
    config.write_text("PRODUCT_BUNDLE_IDENTIFIER = org.naki.miai.qa.t"+uuid4().hex+
                      ".$(TARGET_NAME:rfc1034identifier)\nINFOPLIST_KEY_LSUIElement = YES\n")
    return dict(packages=isolated, home=home, pins=pins, resolver=resolver, config=config,
                trees=trees, lock=hash_file(folder/LOCK), seed=seed, seed_hash=seed_hash,
                scheme=xml, fixture=fixture)


def isolated_scheme(folder, setup, log):
    # cfprefsd can outlive a process. Never let a previous mutation supply
    # another process's autoplay mode, even if the previous test crashed.
    run_id = uuid4()
    params = {"CFFIXED_USER_HOME": str(setup["home"]), "NAKI_UI_TEST_KEYCHAIN_SERVICE": "org.naki.miai.qa."+uuid4().hex,
              "NAKI_MIAI_FIXTURE_DIR": str(setup["fixture"]), "NAKI_TEST_RUN_ID": str(run_id),
              "NAKI_QA_DOMAINS": str(setup["home"]/("domains-"+str(run_id).upper()))}
    variables = "".join(f'<EnvironmentVariable key={quoteattr(k)} value={quoteattr(v)} isEnabled="YES" />'
                        for k, v in params.items())
    xml = setup["scheme"].replace("</TestAction>", f"<EnvironmentVariables>{variables}</EnvironmentVariables></TestAction>")
    with log.with_suffix(".suite").open("x") as suite:
        suite.write("naki.tests.host."+str(run_id).upper()+"\n")
    with receipt_path(log, ".isolation.json").open("x") as audit:
        json.dump(params, audit, indent=2)
    (folder/SCHEME).write_text(xml)
    return params


def host_command(setup, build, target, filters=()):
    cmd = ["xcodebuild", "test", "-project", BUNDLE, "-scheme", "Naki", "-derivedDataPath", build,
           "-clonedSourcePackagesDirPath", setup["packages"], "-disablePackageRepositoryCache", "-skipPackageUpdates",
           "-disableAutomaticPackageResolution", "-onlyUsePackageVersionsFromResolvedFile", "-jobs", "4",
           "-destination", "platform=macOS,arch=arm64", "-parallel-testing-enabled", "NO", "CODE_SIGN_IDENTITY=-",
           "-scmProvider", "system", "COMPILER_INDEX_STORE_ENABLE=NO"]
    if setup.get("without_diagnostics") is True:
        require(target == "NakiTests", "Only unit-test mutation probes can opt out of verbose diagnostics")
        cmd += ["-collect-test-diagnostics", "never"]
    cmd.extend("-only-testing:"+target+("/"+name if name else "") for name in (filters or [""]))
    return cmd


def verify_inputs(folder, setup, deep=False):
    require(hash_file(folder/LOCK) == setup["lock"], "Xcode changed Package.resolved")
    if deep:
        require(verify_checkouts(setup["packages"], setup["pins"], SDK) == setup["trees"], "Dependency drift")
        require(seed_digest(setup["seed"]) == seed_digest(setup["fixture"]) == setup["seed_hash"], "Fixture drift")


def host_env(setup):
    return dict(os.environ, XCODE_XCCONFIG_FILE=str(setup["config"]), HOME=str(setup["resolver"]),
                CFFIXED_USER_HOME=str(setup["resolver"]))


def run_tests(folder, setup, log, selection):
    params = isolated_scheme(folder, setup, log)
    build = folder.parent/"DerivedData"
    tests = sorted({"test"+x for x in selection})
    tokens = []
    for token in sorted(set(selection)):
        suite, _, name = token.rpartition("/")
        tokens.append(f"{suite or 'MiaiIntegrationTests'}/test{name}")
    require(tokens and set(tokens).issubset(inventory(folder)), "Missing XCTest selector")
    cmd = host_command(setup, build, "NakiTests", tokens)
    with host_run(setup, params, log):
        run, text = engine._process(cmd, folder, log, 420, host_env(setup))
    verify_inputs(folder, setup, deep=log.stem.startswith(("before-", "after-")))
    for directory in (setup["home"]/"Library/Caches", build/"Logs/Test"):
        if directory.exists():
            shutil.rmtree(directory)
    return classify_tests(run, text, tests)


def classify_tests(run, text, tests):
    status = classify_host(run, text)
    if status in ("survived", "detected") and run["cases"] != tests:
        status = "not-run"
    return dict(status=status, **run)


def check(folder, setup, log, mutation):
    # Each mutation still runs xcodebuild test with its own full text log. Expected
    # assertion failures need no sysdiagnose. Keep the normal baselines untouched.
    options = {"without_diagnostics": True, **setup}
    return run_tests(folder, options, log, mutation.test.split("|"))


def baseline(folder, setup, output, probes):
    environment = dict(fixture=setup["seed_hash"], trees=setup["trees"], lock=setup["lock"])
    audit = output.parent/"environment.json"
    if output.name == "before-0":
        with audit.open("x") as file:
            json.dump(environment, file, indent=2)
    else:
        require(json.loads(audit.read_bytes()) == environment, "Test environment changed")
    tests = {t for m in probes for t in m.test.split("|")}
    result = run_tests(folder, setup, output.with_suffix(".log"), tests)
    output.with_suffix(".json").write_text(json.dumps(result, indent=2))
    if result["status"] != "survived":
        raise RuntimeError(f"Naki baseline failed: {result}")


def selection(n):
    if n >= 185: return MAP
    if n in (102, 110, 158, 169): return RESET
    if n in (105, 106): return RESET
    if n == 122: return "ReplayThroughNakiMatchesAllSDKDecisions"
    if n == 176: return DAMAGED
    return AVAIL


def panel_selection(n):
    if n in (98, 117, 125, 132, 133, 146): return SELECT
    if n == 139: return INVALID
    if n in (309, 311, 330, 354): return REVIEW_RULE
    if n in (305, 306, 307, 319, 349, 350, 380, 384, 387, 390, 394): return LOADER


def plan():
    yield from swift_matrix.operators(PLAY, "inference", selection)
    yield from swift_matrix.operators(CHOICE, "preferences", lambda n: PREFS if n < 40 else None)
    yield from swift_matrix.operators(PANEL, "review", panel_selection)
    yield from swift_matrix.operators(REPLAY, "recording", lambda n:
        VIEWER if n in (142, 143, 152, 187, 188, 190, 194, 198, 216, 236)
        else REVIEW_RULE if n in (202, 206, 230) else None)
    yield from swift_matrix.operators(RECORDER, "recording", lambda n: LOADER if n == 128 else None)
    yield from swift_matrix.operators(CONTROLLER, "controller", lambda n:
        YONMA if n == 193 else AVAIL if n in (199, 272, 273, 274, 664) else LIVE if n == 660 else None)
    yield from swift_matrix.operators(MODELS, "source", lambda n: VIEWER if n == 217 else None)
    yield from swift_matrix.operators(CLOUD, "cloud", lambda n: AVAIL if n == 107 else None)
    yield from swift_matrix.operators(POLICY, "countdown", lambda n: DELAY)
    yield from swift_matrix.operators(OPERATIONS, "authorization", lambda n:
        CANCEL if n in (433, 457) else SEND if n in (432, 434, 448) else None)
    yield from swift_matrix.operators(RULE, "rules", lambda n: LENGTH)
    yield from swift_matrix.operators(AUTO, "countdown", lambda n:
        CLEAR if n == 849 else SEND if n == 810 else DEADLINE if n == 798 else None)
    reset = "AutoPlayEngineTests/DeletingBotCannotDeliverTheHiddenCountdown"
    refreshed = "AutoPlayEngineTests/ResetBlocksOnlyUntilTheNewBotRecomputesThisOffer"
    resync = "LengthResyncReplacesTimerAndConsultsOnlyCurrentLiveOffer"
    tail = "OnlyMatchingTailCanRemainLiveDuringRuleChange"
    receipt = "Irc2BridgeTests/ManualPassRequiresExactLiveRequestAndSuccessfulReply"
    collision = "LiqiParserLearningTests/OverlappingRequestsKeepObservationsWithoutAssigningAGame"
    cancelled = "LiqiParserLearningTests/OverlappingCancelOrRoomEntryStillEndsQueueWaiting"
    stale_sync = "LiqiParserLearningTests/DiscardedGameSyncCannotAnswerANewManualPass"
    sidebar = "ManualPassClearsOnlyTheMatchingCancelledSidebar"
    manual = "GameToolKanValidationTests/ManualMCPPassNotifiesOnlyForConfirmedCurrentOffer"
    restored = "RestoredHandsRequireCompatibleMeldsAndAvailableTiles"
    damaged = "ReviewRejectsBrokenRestorationBeforeAnyDecision"
    snapshot = "LocalReviewFallsBackForSnapshotThenResumesAtCompleteHand"
    provisional = "ReviewReasksTemporaryLengthAndRefusesMalformedMetadata"
    for path, group, cases in (
        (BRIDGE+"MajsoulBridge.swift", "acknowledgment", [
            ("dispatch", sidebar, "onPassAccepted?(sequence)", "_ = sequence"),
            ("bind", receipt, "operations.acceptManualPass(sequence)", "false"),
            ("source", receipt, "offer: offer?.seat == seat ? offer : nil", "offer: offer"),
        ]),
        (BRIDGE+"LiqiParser.swift", "correlation", [
            ("observe", collision+"|ObservedMatchSidsParserTests/DoesNotLearnFromNakiOwnRequest",
             "if method == LiqiSideEffectMethods.matchStart,", "if pendingRequests[key] == nil, method == LiqiSideEffectMethods.matchStart,"),
            ("cancel", cancelled, "if LiqiSideEffectMethods.matchCancel.contains(method)",
             "if pendingRequests[key] == nil, LiqiSideEffectMethods.matchCancel.contains(method)"),
            ("retired", stale_sync, "pendingRequests[key] = .draining(1)", "pendingRequests[key] = nil"),
            ("scope", stale_sync, "LiqiSideEffectMethods.gameSync.contains(request.method)", "true"),
            ("overlap", collision+"|"+receipt, "pendingRequests[key] = .draining(2)", "pendingRequests[key] = .draining(1)"),
            ("append", stale_sync+"|"+receipt, ".draining(remaining + 1)", ".draining(remaining)"),
            ("drain", stale_sync+"|"+receipt, ".draining(remaining - 1)", ".draining(remaining)"),
        ]),
        (BRIDGE+"LiqiParser.swift", "acknowledgment", [
            ("authorize", receipt, "offer.permitsManualAction(LiqiRequestBuilder.cancel(channel: offer.passChannel))", "true"),
            ("valid", receipt, "guard valid, flags.count", "guard !valid, flags.count"),
            ("notify", receipt, "acceptedPass = request.passSequence", "acceptedPass = nil"),
        ]),
        (OPERATIONS, "acknowledgment", [
            ("advance", receipt, "handledSequence = sequence\n        return true", "_ = sequence\n        return true"),
        ]),
        (CONTROLLER, "acknowledgment", [
            ("revoke", sidebar, "eventRevision &+= 1\n        clearDecision()\n        return true",
             "eventRevision &+= 1\n        return true"),
        ]),
        (BRIDGE+"NakiWebCoordinator.swift", "acknowledgment", [
            ("refresh", sidebar, "store.apply(controller: bot)\n        if store.autoPlayCountdown",
             "if store.autoPlayCountdown"),
            ("timer", sidebar, "store.autoPlayCountdown = nil", "_ = store.autoPlayCountdown"),
        ]),
        ("command/Services/MCP/MCPContext.swift", "manualPass", [
            ("sent", manual, "sent.success, let response = outcome.response", "let response = outcome.response"),
            ("server", manual, "LiqiToolResult.serverAccepted(response) else", "true else"),
            ("notice", manual, "passAccepted(snapshot.sequence)", "_ = snapshot.sequence"),
        ]),
        (REPLAY, "snapshot", [
            ("skip", damaged, "try ReplaySnapshot.validate(events, players: is3P ? 3 : 4, seat: playerId)", "_ = is3P"),
            ("prefix", damaged, "try validatePrefix(events[first..<index], players: players, seat: seat)", "_ = first"),
            ("line", restored, "lines.insert(index + 1)", "lines.insert(index)"),
            ("tail", damaged, "try MiaiReplay.validateForHost(recording, players: players, viewer: seat, restoredLines: lines)", "_ = recording"),
            ("consume", restored, "consumed == own.flatMap(\\.consumed)", "consumed == melds.flatMap(\\.consumed)"),
            ("rivers", restored, "known += rivers.flatMap { $0 }", "_ = rivers"),
            ("called", restored, "rivers[target].remove(at: index)", "_ = index"),
            ("target", restored, "rivers[target].firstIndex(of: meld.tiles[called])", "rivers[target].firstIndex(of: meld.tiles[called] + \"?\")"),
            ("dora", restored, "known += doras", "_ = doras"),
            ("draw", restored, "if let draw { known.append(draw) }", "if let draw { _ = draw }"),
            ("unify", restored, "replacingOccurrences(of: \"r\", with: \"\")", "replacingOccurrences(of: \"r\", with: \"r\")"),
            ("hands", restored, "let standing = 13 - 3 * own.count", "let standing = 13 - 3 * melds.count"),
            ("resolved", provisional, "let recorded = try recordedRule(in: events)", "let recorded = try rule(startGame[MJAIEventKey.matchLength])"),
        ]),
        (PANEL, "snapshot", [
            ("file", damaged, "try ReplaySnapshot.validate(rows, players: players, seat: seat, data: data)", "_ = seat"),
            ("reader", snapshot, "catch ReplayError.unsupportedSnapshot", "catch ReplayError.invalidRecording"),
            ("recorded-seat", snapshot, 'viewer ?? RoundSnapshot.integer(start["id"])', "viewer ?? Int(exactly: 0)"),
            ("explicit-seat", snapshot, 'viewer ?? RoundSnapshot.integer(start["id"])', 'RoundSnapshot.integer(start["id"])'),
            ("temporary", provisional, "let length = try ReplaySupport.recordedRule(in: events)", "let length = MatchLength.read(opening)"),
            ("preferences", "PreferenceDamageIsSeparateFromModelFailure", "catch MiaiError.unreadablePreferences", "catch MiaiError.invalidFrame"),
        ]),
        (OPERATIONS, "lifecycle", [
            ("manual", "GameToolKanValidationTests/FailedManualRequestsLeaveVisibleCountdownCancellable",
             "if automatic { attemptedSequence = sequence }", "attemptedSequence = sequence"),
            ("preserve", "AutoPlayEngineTests/ManualAttemptDoesNotClaimAutomaticCancellation",
             "if automatic { attemptedSequence = sequence }", "attemptedSequence = automatic ? sequence : nil"),
        ]),
        ("command/App/NakiRuntime.swift", "lifecycle", [
            ("observer", reset, "autoPlayEngine?.botDidReset()", "_ = autoPlayEngine"),
        ]),
        (AUTO, "lifecycle", [
            ("invalidate", reset, "rebuildingSequence = store.pending?.sequence\n        invalidateActions()",
             "rebuildingSequence = store.pending?.sequence"),
            ("sequence", refreshed, "rebuildingSequence = store.pending?.sequence", "rebuildingSequence = nil"),
            ("offer", refreshed, "guard rebuildingSequence == offer.sequence", "guard rebuildingSequence != offer.sequence"),
            ("same", refreshed, "ctx.recommendationsOplistSequence == offer.sequence", "true"),
            ("recommendation", refreshed, "offer.sequence, !ctx.recommendations.isEmpty", "offer.sequence, true"),
            ("previous", refreshed, "store.automaticState(offer.sequence) == .available", "true"),
            ("poll", reset, "|| waitingForBot(snapshot, ctx)", ""),
            ("trigger", reset, "|| waitingForBot(pending, ctx)", ""),
        ]),
        (BRIDGE+"NakiWebCoordinator.swift", "lifecycle", [
            ("reconsider", resync, "await resyncBot(reconsidering: LiqiOperationStore.shared.pending)", "await resyncBot()"),
            ("suppress", resync, "eventStream.historyCount(reconsidering: offer)", "eventStream.eventCount - 1"),
        ]),
        (BRIDGE+"MJAIEventStream.swift", "lifecycle", [
            ("seat", tail, "offer.seat == getPlayerId()", "true"),
            ("tail", tail, "as? UInt64 == offer.sequence", "as? UInt64 != offer.sequence"),
            ("history", tail, "return eventCount - 1", "return eventCount"),
        ]),
        (RULE, "rules", [
            ("east", LENGTH, "(11, true): self = .east", "(11, true): self = .south"),
            ("south", LENGTH, "(12, true): self = .south", "(12, true): self = .east"),
            ("unspecified", LENGTH, "default: return nil", "default: self = .east"),
            ("ranked", LENGTH, "return ranked.flatMap { MatchLength(mode: $0.mode, is3P: is3P) }", "return nil"),
            ("direct", LENGTH, "MatchLength(mode: mode, is3P: is3P)", "MatchLength(mode: mode, is3P: !is3P)"),
            ("field", LENGTH, "message(auth, 5)", "message(auth, 3)"),
            ("mode", LENGTH, "message(config, 2)", "message(config, 1)"),
            ("meta", LENGTH, "message(config, 3)", "message(config, 1)"),
            ("code", LENGTH, "number(direct, 1)", "number(direct, 2)"),
            ("identifier", LENGTH, "number(meta, 2)", "number(meta, 1)"),
            ("corrupt", LENGTH, "guard complete else", "guard !complete else"),
            ("decode", LENGTH, "wire: 2) else", "wire: 0) else"),
            ("varint", LENGTH, "wire: 0) else", "wire: 2) else"),
            ("opening", LIVE, "opening[MJAIEventKey.matchLength]", 'opening["bakaze"]'),
        ]),
        (BRIDGE+"LiqiParser.swift", "authentication", [
            ("correlation", RECONNECT, "matchedGameUUID = request.gameUUID", "matchedGameUUID = nil"),
            ("direct", RECONNECT, 'result["gameMode"] = rules.mode', 'result["gameMode"] = rules.modeID'),
            ("rank", RECONNECT, 'result["rankedModeID"] = rules.modeID', 'result["rankedModeID"] = rules.mode'),
            ("malformed", RECONNECT, 'result["invalidGameRules"] = true', 'result["invalidGameRules"] = nil'),
            ("request", RECONNECT, 'parsedData?["gameUuid"] as? String', 'parsedData?["unused"] as? String'),
        ]),
        (BRIDGE+"MajsoulBridge.swift", "reconnect", [
            ("empty", RECONNECT, "!uuid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty", "true"),
            ("identity", RECONNECT, "if game == activeGame", "if game != activeGame"),
            ("remember", RECONNECT, "activeGame = game", "activeGame = nil"),
            ("table", RECONNECT, "accountId: accountId, seat: seat, is3P: is3P)", "accountId: accountId, seat: seat, is3P: false)"),
            ("mode", RECONNECT, "activeRules?.length(is3P: is3P)", "activeRules?.length(is3P: !is3P)"),
            ("invalid", RECONNECT, 'msgData["invalidGameRules"] != nil || ', ""),
            ("inherit", RECONNECT, "if !rules.isMissing {", "if true {"),
            ("correction", RECONNECT, "activeRules = rules", "_ = rules"),
            ("clear", RECONNECT, "if let prior = activeRules, prior != rules,", "if let prior = activeRules, prior == rules,"),
            ("record", RECONNECT, "opening[MJAIEventKey.matchLength] = length.rawValue", "_ = length"),
        ]),
        (BRIDGE+"MJAIEventStream.swift", "scope", [
            ("start", SCOPE, "matchScope = UUID()", "matchScope = nil"),
            ("end", SCOPE, "matchScope = nil", "_ = matchScope"),
            ("id", SCOPE, "matchScope == scope", "matchScope != scope"),
            ("header", SCOPE, 'eventHistory.first?["type"] as? String == "start_game"',
             'eventHistory.first?["type"] as? String == "end_game"'),
            ("temporary", SCOPE, "if temporary && (matchLength != nil", "if !temporary && (matchLength != nil"),
            ("lock", SCOPE, "(matchLength != nil || length == nil)", "(matchLength != nil && length == nil)"),
            ("change", SCOPE, "let changed = matchLength != length", "let changed = matchLength == length"),
            ("update", SCOPE, "eventHistory[0][MJAIEventKey.matchLength] = length?.rawValue", "_ = length"),
            ("persist", SCOPE, "recorder.updateOpening(length: length, temporary: temporary)", "_ = length"),
            ("source", SCOPE, "recorder.updateOpening(length: length, temporary: temporary)",
             "recorder.updateOpening(length: length, temporary: !temporary)"),
            ("replay", "MJAIEventStreamTests/SameRoundReconnectDoesNotDropOrDuplicateHistory",
             "recorder.truncate(to: start)", "_ = start"),
        ]),
        (BRIDGE+"NakiWebCoordinator.swift", "match", [
            ("resume", TEMPORARY, 'if resume, eventStream.isGameInProgress', 'if !resume, eventStream.isGameInProgress'),
            ("invalid", TEMPORARY, "invalid || rule != nil", "rule != nil"),
            ("authority", TEMPORARY, "invalid || rule != nil", "invalid"),
            ("amend", TEMPORARY, "setMatchLength(rule, for: scope, temporary: false)",
             "setMatchLength(rule, for: scope, temporary: true)"),
            ("session", TEMPORARY, "store.matchScope = eventStream.matchScope", "store.matchScope = UUID()"),
            ("finish", TEMPORARY, "            store.matchScope = nil", "            _ = store.matchScope"),
            ("reload", TEMPORARY, "store.matchScope = nil\n        deleteBot()", "_ = store.matchScope\n        deleteBot()"),
            ("connected", TEMPORARY, "guard store.isConnected, bot.isInitialized", "guard bot.isInitialized"),
            ("temporary", TEMPORARY, "setMatchLength(length, for: scope, temporary: true)",
             "setMatchLength(length, for: scope, temporary: false)"),
            ("resync", TEMPORARY, "await resyncBot(reconsidering: LiqiOperationStore.shared.pending)", "return"),
        ]),
        (RECORDER, "recorder", [
            ("resume", SCOPE, "event.removeValue(forKey: MJAIEventKey.resumesGame)", "_ = event"),
            ("invalid", SCOPE, "event.removeValue(forKey: MJAIEventKey.invalidLength)", "_ = event"),
            ("op", SCOPE, "event.removeValue(forKey: MJAIEventKey.oplistSequence)", "_ = event"),
            ("update", SCOPE, "buffer[0][MJAIEventKey.matchLength] = length?.rawValue", "_ = length"),
            ("fallback", SCOPE, "temporary && length != nil", "temporary || length != nil"),
            ("opening", SCOPE, 'guard buffer.first?["type"] as? String == "start_game",',
             'guard buffer.first?["type"] as? String != "start_game",'),
            ("closing", SCOPE, 'buffer.last?["type"] as? String == "end_game"', "true"),
        ]),
        (CHOICE, "identity", [
            ("fallback", IDENTITY, "requested != configured && configured == .cpuOnly", "requested != configured"),
            ("cpu", IDENTITY, "requested != configured && configured == .cpuOnly", "configured == .cpuOnly"),
            ("requested", IDENTITY, "self.requested = requested", "self.requested = configured"),
            ("configured", IDENTITY, "self.configured = configured", "self.configured = requested"),
            ("version", IDENTITY, 'let version = "0.6.0"', 'let version = "unknown"'),
            ("table", IDENTITY, 'let name = is3P ?', 'let name = !is3P ?'),
            ("device", IDENTITY, 'let hardware: MiaiHardware = is3P ?', 'let hardware: MiaiHardware = !is3P ?'),
            ("identifier", IDENTITY, 'MiaiModelInfo(modelID: is3P ?', 'MiaiModelInfo(modelID: !is3P ?'),
            ("players", IDENTITY, 'players: is3P ? 3 : 4', 'players: is3P ? 4 : 3'),
            ("local", IDENTITY, 'return model.info.displayName', 'return model.info.modelID'),
            ("title", IDENTITY, 'return model.info.title', 'return model.info.displayName'),
            ("cloud", IDENTITY, 'source.hasPrefix(DecisionSource.cloudPrefix)', 'false'),
            ("host", IDENTITY, 'cloudPrefix.count)), host: host', 'cloudPrefix.count)), host: nil'),
            ("source", IDENTITY, 'return loaded.map(Self.local)', 'return nil'),
        ]),
        (MODELS, "origin", [
            ("idle", IDENTITY, 'return "尚未入局"', 'return "Mortal"'),
            ("standby", LIVE, 'return "等待下一局"', 'return "Mortal"'),
            ("loaded", IDENTITY, 'if let downloaded = localAnalysis.downloaded { return downloaded }', 'if false { return nil }'),
            ("live", IDENTITY, 'guard isActive else { return nil }\n        if let downloaded', 'if let downloaded'),
            ("visible", IDENTITY, 'guard isActive else { return nil }\n        if let inference', 'if let inference'),
            ("decision", IDENTITY, 'if let inference { return inference.title }', 'if let inference { return inference.name }'),
            ("default", IDENTITY, 'return .builtin(is3P: is3P)', 'return .builtin(is3P: !is3P)'),
        ]),
        (PLAY, "lifecycle", [
            ("opening", RESET, "state = .waitingForRound\n            let choice", "state = .bundled\n            let choice"),
            ("between", LIVE, "state = .waitingForRound\n            return nil", "state = .bundled\n            return nil"),
            ("reset", RESET, "state = .waitingForRound\n        healthy", "state = .bundled\n        healthy"),
            ("request", TEMPORARY, "state = .needsLength(requested)", "state = .bundled"),
            ("forget", RESET, "length = nil\n        state", "length = .south\n        state"),
            ("model", RESET, "displayName: loaded.info.displayName", "displayName: loaded.info.modelID"),
            ("no-selection", LIVE, "state = .bundled; return nil", "state = .waitingForRound; return nil"),
        ]),
        (CONTROLLER, "tracking", [
            ("received", LIVE, "loaded: botState.loadedModel", "loaded: nil"),
            ("clear", LIVE, "lastInference = nil", "_ = lastInference"),
            ("inference", LIVE, "status.inference = lastInference", "status.inference = nil"),
            ("name", LIVE, 'status.modelName = ""', 'status.modelName = BotStatus.bundledModelName'),
            ("length", LIVE, "status.matchLength = localAnalysis?.length", "status.matchLength = nil"),
            ("offline", AVAIL, "status.modelName = BotStatus.cloudOnlyModelName", 'status.modelName = ""'),
            ("manual", BLOCK, "operations.automaticState(offer.sequence) == .cancelled",
             "operations.automaticState(offer.sequence) != .cancelled"),
        ]),
        ("command/Services/MCP/NakiMCPDependencies.swift", "api", [
            ("model", IDENTITY, "bot.inference?.name ?? bot.modelName", "bot.modelName"),
            ("local", IDENTITY, "bot.loadedModel?.info.title", "bot.inference?.title"),
            ("origin", IDENTITY, "bot.inference?.title as Any?", "bot.loadedModel?.info.title as Any?"),
            ("length", IDENTITY, "bot.matchLength?.rawValue", "bot.inference?.name"),
        ]),
        (PANEL, "selection", [
            ("cancel", SELECT, "        verifying = nil", "        _ = verifying"),
            ("failure", SELECT, "                failed = true\n                return", "                failed = false\n                return"),
            ("clear", SELECT, "        failed = false\n    }", "        _ = failed\n    }"),
            ("builtin", SELECT, "settings.localModels.useBundled(is3P: is3P)", "settings.localModels.useBundled(is3P: !is3P)"),
            ("filter", SELECT, "library.installed(players: is3P ? 3 : 4).first", "library.installed(players: is3P ? 4 : 3).first"),
            ("verify", INVALID, "let verified = try await library.verifySelection(candidate)", "let verified = candidate"),
            ("report", INVALID, "self?.failed = true", "self?.failed = false"),
            ("save", SELECT, "settings.localModels.use(verified)", "_ = verified"),
            ("lock", SELECT, "verifying = id", "verifying = nil"),
            ("unlock", SELECT, "self?.verifying = nil", "_ = self?.verifying"),
            ("picker", PANEL_LAYOUT, "LocalModelPicker(store: store)", "EmptyView()"),
        ]),
        (PANEL, "format", [
            ("replace", REVIEW_RULE, "epoch &+= 1", "epoch &+= 0"),
            ("prompt", REVIEW_RULE, "self.pending = input", "self.pending = nil"),
            ("release", REVIEW_RULE, "self.pending = nil\n        analyze", "_ = pending\n        analyze"),
            ("recorded", REVIEW_RULE, "self.analyze(input, length: length)", "self.analyze(input, length: nil)"),
            ("temporary", REVIEW_RULE, "analyze(pending, length: length)", "analyze(pending, length: nil)"),
            ("clear", REVIEW_RULE, "pending = nil\n        task?.cancel()", "_ = pending\n        task?.cancel()"),
            ("output", REVIEW_RULE, "matchLength = length\n        task =", "matchLength = nil\n        task ="),
            ("inject", REVIEW_RULE, "viewer: input.viewer, length: length)", "viewer: input.viewer, length: nil)"),
            ("position", REVIEW_RULE, "guard let players else", "guard let players, players == 3 else"),
        ]),
        (POLICY, "delay", [
            ("allowance", DELAY, "animationAllowance: TimeInterval = 1.0", "animationAllowance: TimeInterval = 0"),
            ("visible", DELAY, "cancellationWindow: TimeInterval = 1.5", "cancellationWindow: TimeInterval = 0"),
            ("age", DELAY, "max(0, now.timeIntervalSince(snapshot.capturedAt))", "now.timeIntervalSince(snapshot.capturedAt)"),
            ("fixed", DELAY, "Double(snapshot.timeFixed)", "Double(0)"),
            ("extra", DELAY, "Double(snapshot.timeAdd)", "Double(0)"),
            ("millis", DELAY, ") / 1000", ") / 100"),
            ("margin", DELAY, "total - elapsed - ActionDelayModel.deadlineMargin", "total - elapsed"),
            ("elapsed", DELAY, "total - elapsed - ActionDelayModel.deadlineMargin", "total - ActionDelayModel.deadlineMargin"),
            ("unknown", DELAY, "0 ? ActionDelayModel.maximum", "0 ? 0"),
            ("finite", DELAY, "requested.isFinite ?", "true ?"),
            ("negative", DELAY, "max(0, requested)", "requested"),
            ("manual", DELAY, "manual ? delay", "!manual ? delay"),
            ("animation", DELAY, "animationAllowance - elapsed", "animationAllowance"),
            ("minimum", DELAY, "max(cancellationWindow, delay)", "min(cancellationWindow, delay)"),
            ("limit", DELAY, "min(budget, interval)", "max(budget, interval)"),
            ("deadline", DELAY, ".seconds(duration)", ".seconds(duration + 1)"),
            ("remaining", DELAY, "now.duration(to: deadline)", "deadline.duration(to: now)"),
            ("rounding", DELAY, "/ 1e18", "/ 1e17"),
            ("progress", DELAY, "remaining(at: now) / duration", "1 - remaining(at: now) / duration"),
        ]),
        (OPERATIONS, "claim", [
            ("cancel", CANCEL, "cancelledSequence = sequence", "cancelledSequence = nil"),
            ("mark", SEND, "attemptedSequence = sequence", "attemptedSequence = nil"),
            ("concurrent", RACE, "guard sending == nil, snapshot?.sequence", "guard snapshot?.sequence"),
            ("identity", RACE, "guard sending == attempt", "guard sending != nil"),
            ("accept", RACE, "if accepted { handledSequence = attempt.sequence }", "if !accepted { handledSequence = attempt.sequence }"),
            ("reset", SEND, "        cancelledSequence = nil", "        _ = cancelledSequence"),
            ("reset-attempt", SEND, "        attemptedSequence = nil", "        _ = attemptedSequence"),
        ]),
        (BOT+"AutoPlayActionExecutor.swift", "executor", [
            ("gate", BLOCK, "beginAttempt($0.sequence, automatic: true)", "beginAttempt($0.sequence)"),
            ("claim", BLOCK, "guard snapshot == nil || attempt != nil", "guard true"),
        ]),
        (BOT+"AutoPassDispatcher.swift", "passthrough", [
            ("gate", BLOCK, "beginAttempt(sequence, automatic: true)", "beginAttempt(sequence)"),
        ]),
        (AUTO, "countdown", [
            ("live", RUNTIME, "failureBackoff: 2, waitPolicy: .init()", "failureBackoff: 2, waitPolicy: nil"),
            ("notification", CANCEL, "onCountdown(countdown)", "onCountdown(nil)"),
            ("outdated", CANCEL, "current.id == id,", "current.id != id,"),
            ("state", CANCEL, "waitingID == id else", "waitingID != id else"),
            ("cancel", CANCEL, "guard store.cancelAutomatic(current.sequence)", "guard !store.cancelAutomatic(current.sequence)"),
            ("invalid", CLEAR, "            countdown = nil\n            return false",
             "            _ = countdown\n            return false"),
            ("manual", MANUAL, "            executionGeneration &+= 1\n            activeDelay?.cancel()",
             "            executionGeneration &+= 0\n            activeDelay?.cancel()"),
            ("supersede", CLEAR, "        executionGeneration &+= 1\n        countdown = nil",
             "        executionGeneration &+= 0\n        countdown = nil"),
            ("clear", CLEAR, "        countdown = nil\n        activeDelay?.cancel()", "        _ = countdown\n        activeDelay?.cancel()"),
            ("poll", CANCEL, "store.automaticState(snapshot.sequence) == .cancelled", "store.automaticState(snapshot.sequence) != .cancelled"),
            ("blocked", CANCEL, "store.automaticState(pending.sequence) == .cancelled", "store.automaticState(pending.sequence) != .cancelled"),
            ("hora", CANCEL, "delay: wait(for: snapshot, requested: 0, now: now),\n", "delay: 0,\n"),
            ("pass", CANCEL, "delay: wait(for: snapshot, requested: 0, now: now), gate: gate", "delay: 0, gate: gate"),
            ("discard", CANCEL, "let delay = wait(for: snapshot, requested: sampled, now: now)", "let delay = sampled"),
            ("budget", DEADLINE, "now: now ?? timing.clock(), manual: true", "now: $0.capturedAt, manual: true"),
            ("manual-duration", CANCEL, "now: now ?? timing.clock(), manual: true", "now: now ?? timing.clock(), manual: false"),
            ("available", SEND, "store.automaticState(sequence) == .available", "store.automaticState(sequence) != .cancelled"),
            ("preview", CANCEL, "case .send(let action, let tile) = preview,", "case .send(let action, let tile) = AutoPlayDecision.send(action: .none, tile: \"\"),"),
            ("duration", CANCEL, "tile: tile, duration: delay, start: .now", "tile: tile, duration: delay + 1, start: .now"),
            ("instance", CANCEL, "AutoPlayCountdown(id: id, sequence: sequence", "AutoPlayCountdown(id: UUID(), sequence: sequence"),
            ("sequence", CANCEL, "AutoPlayCountdown(id: id, sequence: sequence", "AutoPlayCountdown(id: id, sequence: sequence + 1"),
            ("expiry", SEND, "if countdown?.id == id { countdown = nil }", "if countdown?.id != id { countdown = nil }"),
            ("replace", CHANGED, "preview: delay > 0 ? preview : nil", "preview: nil"),
            ("decision", CHANGED, "let preview, preview != decision", "let preview, preview == decision"),
            ("retry", SEND, "guard executionGeneration == generation, !Task.isCancelled else", "guard executionGeneration != generation, !Task.isCancelled else"),
            ("stale-pass", CHANGED, "&& (ctx.recommendations.isEmpty", "&& (true"),
            ("pass-cancel", CANCEL, "guard self.executionGeneration == generation else", "guard self.executionGeneration != generation else"),
            ("safety", DEADLINE, "let delay = policy.duration(for: snapshot, now: now", "let delay = policy.duration(for: snapshot, now: snapshot.capturedAt"),
        ]),
        ("command/App/NakiRuntime.swift", "runtime", [
            ("start", RUNTIME, "self?.store.autoPlayCountdown = value", "self?.store.autoPlayCountdown = nil"),
            ("cancel", RUNTIME, "self.autoPlayEngine?.cancelCountdown(id) == true",
             "self.autoPlayEngine?.cancelCountdown(UUID()) == true"),
            ("status", RUNTIME, "self.store.awaitingPlayer = self.coordinator.bot.awaitingPlayer",
             "self.store.awaitingPlayer = false"),
        ]),
        ("command/ViewModels/GameStore.swift", "gameview", [
            ("notice", RUNTIME, 'L10n.text("已取消本次自動操作，請手動操作。")', '"unchanged"'),
            ("dismiss", RUNTIME, 'if statusMessage == cancellationNotice', 'if false'),
            ("preserve", BLOCK, 'if statusMessage == cancellationNotice', 'if true'),
            ("apply", BLOCK, "awaitingPlayer = controller.awaitingPlayer", "awaitingPlayer = false"),
            ("reset", BLOCK, "        awaitingPlayer = false", "        _ = awaitingPlayer"),
            ("clear", BLOCK, "        autoPlayCountdown = nil", "        _ = autoPlayCountdown"),
        ]),
        (SIDEBAR, "sidebar", [
            ("initial", "UISnapshotTests/DecisionSidebar", "@State private var detailsExpanded = false",
             "@State private var detailsExpanded = true"),
            ("countdown", HEADING, "countdown: store.autoPlayCountdown", "countdown: nil"),
            ("cancelled", HEADING, "cancelled: store.awaitingPlayer", "cancelled: false"),
            ("control", HEADING, "if let countdown {\n            ViewThatFits", "if let countdown, false {\n            ViewThatFits"),
        ]),
        (CHOICE, "preferences", [
            ("lookup", PREFS, "is3P ? sanma : yonma", "is3P ? yonma : sanma"),
            ("sanma", PREFS, "sanma = verified.modelID", "sanma = nil"),
            ("yonma", PREFS, "yonma = verified.modelID", "yonma = nil"),
            ("reset", PREFS, "if is3P { sanma = nil }", "if !is3P { sanma = nil }"),
            ("erase", PREFS, "defaults.removeObject(forKey: Self.key)", "_ = defaults"),
            ("read", PREFS, "return saved", "return Self()"),
            ("persist", PREFS, "defaults.set(data, forKey: Self.key)", "_ = data"),
            ("load-live", "RuntimeWiring", "settings?.localModels ?? LocalModelChoice()", "LocalModelChoice()"),
            ("load-replay", "RuntimeWiring", "store: store) { choice }", "store: store) { LocalModelChoice() }"),
        ]),
        (SETTINGS, "preferences", [
            ("cloud-always", "LocalSelectionDoesNotReadCloudKey", 'cloudInferenceEnabled ? cloudAPIKey : ""', 'cloudAPIKey'),
            ("cloud-never", "LocalSelectionDoesNotReadCloudKey", 'cloudInferenceEnabled ? cloudAPIKey : ""', '""'),
            ("cloud-reload", "LocalSelectionDoesNotReadCloudKey", 'return cachedCloudKey', 'return readCloudKey()'),
            ("settings-store", PREFS, "didSet { localModels.save(to: defaults) }", "didSet {}"),
            ("settings-init", PREFS, "_localModels = LocalModelChoice.load(from: defaults)", "_localModels = LocalModelChoice()"),
        ]),
        ("command/App/NakiRuntime.swift", "preferences", [
            ("wiring", "RuntimeWiring", "coordinator.bot.localModels = .live(settings)", "coordinator.bot.localModels = nil"),
        ]),
        (PLAY, "inference", [
            ("store", AVAIL, "store.open(modelID: modelID)", 'store.open(modelID: "absent")'),
            ("seat", RESET, "loaded, seat: seat", "loaded, seat: seat + 1"),
            ("round-identity", RESET, 'name: "miai-" + loaded.info.modelID', 'name: loaded.info.modelID'),
            ("reset", RESET, "bundled?.reset()", "_ = bundled"),
            ("abort", AVAIL, "state = .unavailable(requested)", "state = .bundled"),
            ("snapshot", AVAIL, "state = .snapshot(requested)", "state = .unavailable(requested)"),
            ("round-retire", RESET, "round = nil", "_ = round"),
            ("generation", RESET, "        revision &+= 1\n        pending?.cancel()",
             "        revision &+= 0\n        pending?.cancel()"),
            ("fallback", AVAIL, "if case .failure = local { healthy = false }",
             "if case .failure = local { healthy = true }"),
            ("activation", RESET, "state = .active(loaded)", "state = .bundled"),
            ("idle", RESET, 'if kind == "end_game" { length = nil }', 'if kind == "end_game" { length = .east }'),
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
            ("name", LIVE, 'status.modelName = model.info.displayName', 'status.modelName = model.info.modelID'),
        ]),
        (BOT+"MahjongBot.swift", "source", [
            ("sanma", MAP, 'miaiSanma = "local-miai3p"', 'miaiSanma = "local"'),
            ("yonma", MAP, 'miaiYonma = "local-miai4p"', 'miaiYonma = "local"'),
        ]),
        (MODELS, "display", [
            ("cloud", YONMA, 'if isCloudDecision { return is3P ?', 'if !isCloudDecision { return is3P ?'),
            ("hardware", YONMA, 'return loaded.cpuFallback ?', 'return !loaded.cpuFallback ?'),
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
            ("inject", VIEWER, "var offline = offlineEvent(event, playerId: playerId)", "var offline = event"),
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
            ("failure", LOADER, "self.failed = true\n                self.task = nil",
             "self.failed = false\n                self.task = nil"),
            ("analysis-failure", REVIEW_RULE, "self.failed = true\n            }", "self.failed = false\n            }"),
            ("stop", LOADER, "        running = false\n    }", "        running = true\n    }"),
            ("finish", LOADER, "self?.running = false", "self?.running = true"),
            ("preflight", LOADER, "try MiaiReplay.validate(data, players: players, viewer: viewer)", "_ = players"),
        ]),
    ):
        for name, test, before, after in cases:
            yield edit(path, group, group+"-"+name, before, after, test)


def execute(args, *steps):
    safe_environment()
    out = args.output.resolve()
    require(not out.is_relative_to(SDK), "Evidence must be outside the SDK")
    require(args.workers == 1, "One test host per batch")
    if args.release:
        from host_checks import clean, public_tags
        clean(ROOT)
        clean(SDK)
        public_tags(ROOT, pins_at(ROOT))
    if args.plan_only:
        return engine.execute(args, *steps)
    with batch(out):
        engine.execute(args, *steps)
    if args.release:
        clean(ROOT)
        clean(SDK)


def matrix():
    return supplement(ROOT, ROOT/"scripts/quality/mutantkit.json", list(plan()))


if __name__ == "__main__":
    os.umask(0o077)
    parser = arguments(__doc__)
    parser.set_defaults(workers=1)
    args = parser.parse_args()
    if args.workers != 1:
        parser.error("Use one worker to give the Xcode test host exclusive access to the app identifier")
    execute(args, list(matrix()), prepare, check, baseline)
