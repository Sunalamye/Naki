"""Small common sample for developer experiments. Never creates release evidence."""
from dataclasses import asdict, replace
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
import miai_mutations as m
from host_checks import hash_file, require
from quick_rules import declaration, sources

IDS = ("rules-corrupt", "MatchLength-027-039", "lifecycle-manual", "lifecycle-preserve",
       "delay-margin", "delay-deadline", "delay-progress")
RULES = "MiaiIntegrationTests/test"+m.LENGTH
MANUAL = "AutoPlayEngineTests/testManualAttemptDoesNotClaimAutomaticCancellation"
POLICY = "AutoPlayEngineTests/testCountdownPolicyUsesAnimationAgeAndDeadline"
CLOCK = "ClockTests/testCountdownTransitions"
ALL = [RULES, MANUAL, POLICY, CLOCK]
SUITE = "NakiProbeTests"
PACKAGE = """// swift-tools-version: 6.2
import PackageDescription
let package = Package(name: "NakiProbe", platforms: [.macOS(.v26)], targets: [.testTarget(name: "NakiProbeTests")])
"""


def samples():
    plan = {p.id: p for p in m.matrix()}
    selected = [plan[k] for k in IDS]
    # Use the exact same store assertion for both variants in both harnesses.
    # The official matrix also exercises the former bug via the MCP command.
    selected[2] = replace(selected[2], test=selected[3].test)
    for probe, case in zip(selected, [RULES]*2+[MANUAL]*2+[POLICY]*3, strict=True):
        require(probe.test == case.replace("MiaiIntegrationTests/", "").replace("test", "", 1), "Selector drift")
    return selected


def digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def record(path, data):
    with path.open("x") as file:
        json.dump(data, file, indent=2, sort_keys=True)
        file.write("\n")


def elapsed(start):
    return round(time.monotonic() - start, 4)


def unique(text, old, new):
    require(text.count(old) == 1, "Missing or ambiguous fragment "+old)
    return text.replace(old, new)


def project(raw):
    """Keep production functions intact. Exclude UI, meld resolution, network and model loading."""
    files = sources()
    files["RulesTests.swift"] = unique(files["RulesTests.swift"], "class RulesTests", "class MiaiIntegrationTests")
    files["MatchLength.swift"] = raw[m.RULE]
    files["AutoPlayCountdown.swift"] = raw[m.POLICY]
    src = raw[m.OPERATIONS]
    # Retain line numbers for syntax checks and source coverage.
    start = src.index("    var rawTypes:")
    end = src.index("nonisolated final class LiqiOperationStore:")
    files["LiqiOperationStore.swift"] = src[:start] + "}" + "\n"*src[start:end].count("\n") + src[end:]
    delay = (m.ROOT/m.BOT/"ActionDelayModel.swift").read_text()
    constants = re.findall(r"^    static let (?:maximum|deadlineMargin): TimeInterval = [\d.]+$", delay, re.M)
    require(len(constants) == 2, "Delay constants changed")
    engine = (m.ROOT/m.AUTO).read_text()
    require(re.search(r"static let live = Timing\(.*waitPolicy: \.init\(\)\)", engine), "Inspect live policy")
    models = (m.ROOT/m.MODELS).read_text()
    start = models.index("    enum ActionType: String, CaseIterable {")
    enum = models[start:models.index("        var displayName:", start)]
    files["Types.swift"] = ("import Foundation\nenum ActionDelayModel {\n" + "\n".join(constants) +
        "\n}\nstruct Recommendation {\n"+enum+"    }\n}\n" +
        "enum AutoPlayEngine { struct Timing { static let live = Timing(); let waitPolicy: AutoPlayWaitPolicy? = .init() } }\n")
    source = (m.ROOT/"NakiTests/AutoPlayEngineTests.swift").read_text()
    starts = ["    private func tsumoSnapshot(", *["    func "+x.split("/")[1]+"(" for x in (MANUAL, POLICY)]]
    files["Automation.swift"] = ("import XCTest\nfinal class AutoPlayEngineTests: XCTestCase {\n" +
        "".join(declaration(source, s, "    ") for s in starts) + "}\n")
    files["Clock.swift"] = (HERE/"Clock.swift").read_text()
    return files


def schema(inputs, items):
    """Compile seven reviewed alternatives. All other expressions must remain the originals."""
    output = inputs.copy()
    for i, item in enumerate(items):
        require(item.id == IDS[i], "Unexpected specimen")
        probe = 'Probe.enabled("'+item.id+'")'
        old, new = item.before, item.after
        if i == 0:
            new = "guard ("+probe+" ? !complete : complete) else"
        elif i == 1:
            old = "mode == nil && modeID == nil"
            new = "("+probe+" ? (mode == nil || modeID == nil) : ("+old+"))"
        elif i == 2:
            require(old == items[3].before, "Expected one store statement")
            new = "if "+probe+" { "+new+' } else if Probe.enabled("'+IDS[3]+'") { '+items[3].after+" } else "+old
        elif i == 3:
            continue
        elif i == 5:
            new = ".seconds("+probe+" ? duration + 1 : duration)"
        else:
            new = "("+probe+" ? ("+new+") : ("+old+"))"
        key = Path(item.file).name
        output[key] = unique(output[key], old, new)
    output["Probe.swift"] = """
import Foundation
enum Probe {
    static let selected = ProcessInfo.processInfo.environment["PROBE_MUTANT"] ?? ""
    static func enabled(_ key: String) -> Bool {
        guard selected == key else { return false }
        print("PROBE_ACTIVE " + key)
        return true
    }
}
"""
    return output


def raw_sources(items):
    return {item.file: (m.ROOT/item.file).read_text() for item in items}


def materialize(raw, change):
    return project({**raw, change.file: change.apply(raw[change.file])})


def environment(folder):
    env = {"PATH":"/usr/bin:/bin:/usr/sbin:/sbin", "LANG":"en_US.UTF-8", "LC_ALL":"en_US.UTF-8"}
    if "DEVELOPER_DIR" in os.environ:
        env["DEVELOPER_DIR"] = os.environ["DEVELOPER_DIR"]
    for key in ("HOME", "TMPDIR", "CFFIXED_USER_HOME", "CLANG_MODULE_CACHE_PATH"):
        path = folder/key
        path.mkdir(exist_ok=True)
        env[key] = str(path)
    return env
