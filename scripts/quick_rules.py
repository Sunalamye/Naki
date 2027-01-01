#!/usr/bin/env python3
"""Run the actual rule decoder and XCTest in SwiftPM without the app. Exploratory only."""
import argparse
import json
import os
from pathlib import Path
from tempfile import TemporaryDirectory

import miai_mutations as m
from host_checks import require


def declaration(text, start, indent=""):
    require(text.count(start) == 1, "Missing or ambiguous Swift declaration "+start)
    pos = text.index(start)
    end = "\n"+indent+"}\n"
    return text[pos:text.index(end, pos)+len(end)]


def sources():
    bridge = m.ROOT/m.BRIDGE
    files = {name: (bridge/name).read_text() for name in ("MatchLength.swift", "LiqiEnvelope.swift", "LiqiEncoder.swift")}
    # The decoder uses its own error callback here. The unrelated logging wrapper
    # still needs a sink at link time, without creating real app logs.
    files["LogSink.swift"] = "func liqiLog(_ text: @autoclosure () -> String) { print(text()) }\n"
    table = (bridge/"MatchModeTable.swift").read_text()
    files["ModeTable.swift"] = "import Foundation\n" + "".join(declaration(table, "nonisolated "+name)
        for name in ("struct MatchModeEntry:", "enum RoomPreference:", "enum MatchModeTable {"))
    files["EventKey.swift"] = declaration((bridge/"MajsoulBridge.swift").read_text(), "nonisolated enum MJAIEventKey {")
    body = declaration((m.ROOT/"NakiTests/MiaiIntegrationTests.swift").read_text(), "    func test"+m.LENGTH+"(", "    ")
    files["RulesTests.swift"] = "import XCTest\nfinal class RulesTests: XCTestCase {\n"+body+"}\n"
    return files


def exercise(out, work, probe):
    suite = "NakiRulesTests"
    (work/"Package.swift").write_text(
        '// swift-tools-version: 6.2\nimport PackageDescription\n'
        'let package = Package(name: "NakiRules", platforms: [.macOS(.v26)], '
        'targets: [.testTarget(name: "NakiRulesTests")])\n')
    tests = work/"Tests"/suite
    tests.mkdir(parents=True)
    inputs = sources()
    for key, value in inputs.items():
        (tests/key).write_text(value)
    selected = suite+".RulesTests test"+m.LENGTH
    def check(label, expected):
        log = out/(label+".log")
        run, text = m.engine.process(["swift", "test", "-j", "1", "--filter", "RulesTests.test"+m.LENGTH], work, log)
        status = m.engine.classify_xctest(run, text)
        run["status"] = status
        log.with_suffix(".json").write_text(json.dumps(run, indent=2))
        require(status == expected and run["cases"] == [selected], "See "+str(log))
        print(label, status, run["seconds"], flush=True)
    check("before", "survived")
    if probe:
        change = next(mutation for mutation in m.plan() if mutation.id == "rules-corrupt")
        name = Path(change.file).name
        try:
            (tests/name).write_text(change.apply(inputs[name]))
            check("probe", "detected")
        finally:
            (tests/name).write_text(inputs[name])
        check("after", "survived")
    require(sources() == inputs and all((tests/f).read_text() == body for f, body in inputs.items()), "Input drift")
    return {name: m.engine.digest(body.encode()) for name, body in inputs.items()}


if __name__ == "__main__":
    os.umask(0o077)
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("output", type=Path)
    ap.add_argument("--probe", action="store_true", help="also flip the malformed wire guard and restore it")
    args = ap.parse_args()
    m.safe_environment()
    out = args.output.resolve()
    require(__debug__ and not out.is_relative_to(m.ROOT) and not out.is_relative_to(m.SDK),
            "Choose a fresh directory outside the repositories")
    out.mkdir(parents=True)
    with m.engine.interruption_guard(), TemporaryDirectory(prefix="naki-rules-") as tmp:
        digest = exercise(out, Path(tmp), args.probe)
    (out/"sources.json").write_text(json.dumps(digest, indent=2))
