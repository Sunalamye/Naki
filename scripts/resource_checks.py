"""Validate the shipped JavaScript with its real plugin fixtures, strings and UI rules."""
from hashlib import sha256
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from tempfile import TemporaryDirectory

from host_checks import clean, git, hash_file, require

MANIFEST = Path(__file__).with_name("quality")/"javascript.json"
TOKENS = ["spacing-padding", "cornerRadius", "opacity", "colors",
          "motion-duration", "motion-reduce-branch", "motion-webview-subtree"]


def check_tap(text, expected):
    rows = re.findall(r"^ok (\d+) - (.*)$", text, re.M)
    count = expected["count"]
    require(count > 0 and [int(i) for i, _ in rows] == list(range(1, count+1)), "Unexpected JS case numbers")
    names = [name for _, name in rows]
    require(len(set(names)) == count and
            sha256(("\n".join(names)+"\n").encode()).hexdigest() == expected["caseSHA256"],
            "Missing, renamed or repeated JS cases")
    require(not re.search(r"^not ok |^Bail out!|^ok .*# (?:SKIP|TODO)", text, re.M | re.I), "JS did not pass")
    require(re.findall(r"^1\.\.(\d+)$", text, re.M) == [str(count)], "JS inventory mismatch")
    for phase in ("tests", "pass", "fail", "cancelled", "skipped", "todo"):
        number = count if phase in ("tests", "pass") else 0
        require(re.findall(r"^# "+phase+r" (\d+)$", text, re.M) == [str(number)], "Invalid JS summary "+phase)


def verify(root, out, runs):
    plan = json.loads(MANIFEST.read_bytes())
    require({p.name for p in (root/"scripts").glob("*-regression.cjs")} == set(plan["suites"]),
            "Review the JavaScript test inventory")
    require(set(runs) == {"ui-tokens", "translations", *plan["suites"]}, "Incomplete static checks")
    for key, run in runs.items():
        path = out/(key+".log")
        require(run["code"] == 0 and hash_file(path) == run["logSHA256"], "Failed or changed "+key)
        text = path.read_text()
        if key == "ui-tokens":
            require(text.splitlines() == ["PASS "+k+" (0 hit)" for k in TOKENS], "Incomplete UI token checks")
        elif key == "translations":
            n = len(json.loads((root/"command/Resources/Localizable.xcstrings").read_bytes())["strings"])
            require(n > 0 and text.strip() == f"{n} keys, 0 failures", "Incomplete translation checks")
        else:
            check_tap(text, plan["suites"][key])
    return sum(row["count"] for row in plan["suites"].values())


def run(root, out, process):
    plan = json.loads(MANIFEST.read_bytes())
    plugins = Path(os.environ.get("NAKI_PLUGINS_DIR", root.parent/"naki-plugins")).resolve(strict=True)
    def check_plugins():
        clean(plugins)
        require(git(plugins, "rev-parse", "HEAD") == plan["plugins"], "Unexpected plugin fixture commit")
    check_plugins()
    # Resolve version-manager shims before replacing HOME. Child processes use the same binary.
    node = Path(subprocess.check_output(["node", "-p", "process.execPath"], text=True, timeout=20).strip())
    require(node.is_absolute() and node.is_file(), "Missing Node executable")
    jobs = {"ui-tokens": ["bash", "scripts/ui-token-gate.sh"], "translations": [sys.executable, "scripts/xcstrings-gate.py"]}
    for name in plan["suites"]:
        jobs[name] = [node, "--test-reporter=tap", "scripts/"+name, plugins]
    runs = {}
    with TemporaryDirectory(prefix="naki-resources-") as tmp:
        env = dict(PATH=str(node.parent)+os.pathsep+os.environ["PATH"], TMPDIR=tmp, HOME=tmp, CFFIXED_USER_HOME=tmp,
                   PYTHONDONTWRITEBYTECODE="1", LC_ALL="en_US.UTF-8", NAKI_PLUGINS_DIR=str(plugins))
        for key, cmd in jobs.items():
            runs[key], _ = process(cmd, root, out/(key+".log"), 180, env)
    check_plugins()
    return dict(runs=runs, plugins=plan["plugins"], started=verify(root, out, runs),
                seconds=round(sum(r["seconds"] for r in runs.values()), 3))
