#!/usr/bin/env python3
"""Explore a Swift diff through the same isolated XCTest runner as the release matrix."""
import argparse
import hashlib
import os
from pathlib import Path
import re
import subprocess
import tempfile

from host_checks import expand, inventory, require

ROOT = Path(__file__).resolve().parents[1]
REL = {"==": "!=", "!=": "==", ">=": "<=", "<=": ">=", "<": ">", ">": "<"}
LOG = {"&&": "||", "||": "&&"}
TOKEN = re.compile(r"(?<=\s)(==|!=|>=|<=|&&|\|\||<|>)(?=\s)")
SRC = ["command/*.swift"]

def sh(*a):
    return subprocess.check_output(a, text=True, cwd=ROOT)

def changed(base_head):
    require(base_head and not base_head.startswith("-"), "Invalid diff revision")
    out, cur = {}, None
    for l in sh("git", "-c", "core.quotePath=false", "diff", "--no-ext-diff", "-U0", base_head, "--", *SRC).split("\n"):
        if l.startswith("+++ b/"): cur = out.setdefault(l[6:], [])
        elif l.startswith("@@") and cur is not None:
            m = re.search(r"\+(\d+)(?:,(\d+))?", l)
            s, c = int(m.group(1)), int(m.group(2) or 1)
            if c: cur.append((s, s + c - 1))
    return out

def ternary(rest):
    depth, colon = 0, None
    for i, ch in enumerate(rest):
        if ch in "([{": depth += 1
        elif ch in ")]}":
            if depth == 0: break
            depth -= 1
        elif ch == ":" and depth == 0 and colon is None and rest[i - 1] == " " and rest[i + 1:i + 2] == " ": colon = i
        elif ch == "," and depth == 0 and colon is not None: break
    else: i = len(rest)
    return (None, None) if colon is None else (rest[:colon].strip(), rest[colon + 1:i].strip())

def mutants(ranges):
    out = []
    for f, rs in ranges.items():
        src = ROOT/f
        require(src.resolve().is_relative_to(ROOT/"command") and src.is_file() and not src.is_symlink(),
                "Unexpected Swift source path")
        for n, line in enumerate(src.read_text().split("\n"), 1):
            code = line.split("//")[0]
            if not any(a <= n <= b for a, b in rs) or not code.strip(): continue
            def add(op, col, frm, to):
                out.append(dict(id=f"{os.path.basename(f)}:{n}:{col}:{op}", file=f, line=n, col=col, op=op, frm=frm, to=to, text=line.strip()))
            for m in TOKEN.finditer(code):
                o = m.group(1)
                if o in "<>" and "->" in code[max(0, m.start() - 1):m.end() + 1]: continue
                if o in LOG: add("ChangeLogicalConnector", m.start(), o, LOG[o])
                else: add("RelationalOperatorReplacement", m.start(), o, REL[o])
            q = code.find(" ? ")
            if q >= 0:
                a, b = ternary(code[q + 3:])
                if a: add("SwapTernary", q + 1, f"? {a} : {b}", f"? {b} : {a}")
            for m in re.finditer(r"(?<![=!<>&|\w])!(?=[a-zA-Z(])", code): add("RemoveNegation", m.start(), "!", "")
            g = re.match(r"(\s*)(if|guard|\} else if) (.+?)( else \{| \{)\s*$", code)
            if g and "let " not in g.group(3):
                add("NegateCondition", len(g.group(1)) + len(g.group(2)) + 1, g.group(3), f"!({g.group(3)})")
    return out

def default_tests(f):
    name = os.path.basename(f)[:-6]
    files = (ROOT/"NakiTests").rglob("*.swift")
    return sorted({suite for src in files if re.search(r"\b"+re.escape(name)+r"\b", src.read_text())
                   for suite in re.findall(r"class (\w+): XCTestCase", src.read_text())})


def probes(edits, tests):
    from engine import Mutation
    available = inventory(ROOT)
    seen = set()
    for row in edits:
        source = (ROOT/row["file"]).read_text()
        selected = expand(available, tests if tests is not None else default_tests(row["file"]))
        methods = []
        for token in selected:
            suite, name = token.split("/test", 1)
            methods.append(("" if suite == "MiaiIntegrationTests" else suite+"/")+name)
        mutation = Mutation(row["id"], "diff", row["file"], row["line"], row["col"]+1,
                            row["frm"], row["to"], "|".join(methods))
        digest = hashlib.sha256(mutation.apply(source).encode()).hexdigest()
        if (row["file"], digest) not in seen:
            seen.add((row["file"], digest))
            yield mutation


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--diff", required=True)
    ap.add_argument("--files", nargs="*", default=[])
    ap.add_argument("--tests", nargs="*", help="class or class/testMethod")
    ap.add_argument("--list", action="store_true")
    ap.add_argument("--range", nargs=2, type=int)
    ap.add_argument("--limit", type=int)
    ap.add_argument("--offset", type=int, default=0)
    ap.add_argument("--out", type=Path, help="new evidence directory outside the working tree")
    a = ap.parse_args()
    require(a.offset >= 0 and (a.limit is None or a.limit > 0), "Invalid slice")
    ranges = {f: r for f, r in changed(a.diff).items()
              if not a.files or Path(f).stem in a.files or Path(f).name in a.files}
    ms = mutants(ranges)
    if a.range:
        ms = [m for m in ms if a.range[0] <= m["line"] <= a.range[1]]
    ms = ms[a.offset:a.offset+a.limit if a.limit else None]
    if a.list:
        for i, m in enumerate(ms, start=a.offset):
            print(i, m["id"], m["frm"], "->", m["to"], "|", m["text"][:90])
        return
    import miai_mutations as host
    planned = list(probes(ms, a.tests))
    require(planned, "No applicable mutations")
    out = a.out or Path(tempfile.mkdtemp(prefix="naki-diff-"))/"evidence"
    print("Evidence", out, flush=True)
    args = argparse.Namespace(output=out, only=".*", plan_only=False, release=False, workers=1)
    host.execute(args, planned, host.prepare, host.check, host.baseline)


if __name__ == "__main__":
    main()
