"""Replay only unambiguous Swift token ranges in the same declaration."""
import argparse
from functools import lru_cache
from tempfile import TemporaryDirectory

from probes import HERE, Path, asdict, digest, elapsed, environment, json, m, os, raw_sources, record
from probes import replace, require, samples, subprocess, time

BASE = "438eed8f3ee805b4efcec1b398384fc063d74aaf"
BOOK = HERE/"recipes.json"


class SwiftTokens:
    def __init__(self, work, log):
        self.env = environment(work)
        self.bin = work/"anchor"
        compiler = Path(subprocess.check_output(["xcrun", "--find", "swiftc"], text=True, env=self.env).strip())
        host = compiler.parents[1]/"lib/swift/host"
        require((host/"SwiftSyntax.swiftmodule").exists(), "Xcode SwiftSyntax is required")
        cmd = ["xcrun", "--sdk", "macosx", "swiftc", "-I", host, "-L", host, "-Xlinker", "-rpath", "-Xlinker",
               host, "-module-cache-path", work/"modules", HERE/"Anchor.swift", "-o", self.bin]
        run, _ = m.engine._process(cmd, work, log, 90, self.env)
        require(run["code"] == 0, "SwiftSyntax compile failed")
        self.build = run

    @lru_cache(maxsize=16)
    def parse(self, data):
        return json.loads(subprocess.check_output([self.bin], input=data, env=self.env, timeout=10))

    def locations(self, data, before, radius):
        tokens = self.parse(data)
        ends = {r["end"]: i for i, r in enumerate(tokens)}
        left, right = len(before) - len(before.lstrip()), len(before) - len(before.rstrip())
        require(before.strip(), "No token in recipe")
        for i, token in enumerate(tokens):
            start = token["start"] - left
            end = start + len(before) - right
            if (start < 0 or not data.startswith(before, start) or end not in ends
                    or not token["scope"] or "string" in token["scope"]):
                continue
            after = ends[end]+1
            nearby = tokens[max(i-radius, 0):i] + tokens[after:after+radius]
            context = [data[r["start"]:r["end"]].decode() for r in nearby]
            yield start, dict(scope=token["scope"], nearby=context, radius=radius)

    def apply(self, rows, raw):
        seen = set()
        for row in rows:
            change = m.engine.Mutation(**row["probe"])
            source = raw[change.file]
            data = source.encode()
            found = self.locations(data, change.before.encode(), row["anchor"]["radius"])
            possible = [start for start, anchor in found if anchor == row["anchor"]]
            require(len(possible) == 1, "Missing or ambiguous site "+change.id)
            prefix = data[:possible[0]].decode()
            item = replace(change, line=prefix.count("\n")+1, column=len(prefix.split("\n")[-1])+1)
            altered = item.apply(source)
            key = item.file, m.engine.digest(altered.encode())
            if key in seen:
                continue
            seen.add(key)
            yield item, key[1]

    def capture(self, changes, raw):
        for item in changes:
            source = raw[item.file]
            index = sum(map(len, source.splitlines(keepends=True)[:item.line-1]))+item.column-1
            data = source.encode()
            position = len(source[:index].encode())
            for radius in (3, 8, 16):
                sites = list(self.locations(data, item.before.encode(), radius))
                anchors = [a for start,a in sites if start == position]
                require(len(anchors) == 1 and item.apply(source) != source, "Not a Swift token range")
                if sum(a == anchors[0] for _,a in sites) == 1:
                    break
            else:
                raise ValueError("Ambiguous source declaration "+item.id)
            row = dict(probe=asdict(item), anchor=anchors[0], sourceSHA256=m.engine.digest(data))
            if item.id == "lifecycle-manual":
                old = subprocess.check_output(["git", "show", BASE+":"+item.file], cwd=m.ROOT, text=True)
                body = old.split("func beginAttempt(", 1)[1].split("\n    }", 1)[0]
                require(item.after in body and item.before not in body, "Recheck the historical fix")
                row["regression"] = dict(commit=BASE, scope="beginAttempt", previousStatement=item.after,
                                         test=item.test, previousBodySHA256=m.engine.digest(body.encode()))
            yield row


def exercise(out, work, create=False):
    started = time.monotonic()
    parser = SwiftTokens(work, out/"parser.log")
    if create:
        items = samples()
        record(out/"recipes.json", list(parser.capture(items, raw_sources(items))))
    rows = json.loads(((out/"recipes.json") if create else BOOK).read_bytes())
    raw = {r["probe"]["file"]: (m.ROOT/r["probe"]["file"]).read_text() for r in rows}
    # Duplicate the first recipe with another name, as a discovery tool can do.
    duplicate = {**rows[0], "probe":{**rows[0]["probe"], "id":"duplicate"}}
    start = time.monotonic()
    first = list(parser.apply(rows+[duplicate], raw))
    cold = elapsed(start)
    require(len(first) == len(rows), "Duplicate edits")
    start = time.monotonic()
    require(first == list(parser.apply(rows, raw)), "Nondeterministic replay")
    hot = elapsed(start)
    shifted = list(parser.apply(rows, {k:"// shifted\n"+v for k, v in raw.items()}))
    require([replace(a, line=a.line+1) for a,_ in first] == [b for b,_ in shifted], "Relocation failed")
    example = first[0][0]
    src = raw[example.file]
    rejected = []
    for key, text in (("changed", example.apply(src)), ("ambiguous", src+"\n"+src),
                      ("comment", "// "+example.before+"\n"+example.apply(src))):
        try:
            list(parser.apply(rows[:1], {example.file:text}))
        except ValueError:
            rejected.append(key)
    require(len(rejected) == 3, "Stale edit applied")
    record(out/"replayed.json", [dict(probe=asdict(p), mutantSHA256=h) for p,h in first])
    result = dict(build=parser.build, cold=cold, hot=hot, total=elapsed(started), shifted=len(shifted),
                  rejected=rejected, duplicates=1, unique=len(first), recipes=digest(rows))
    record(out/"anchors.json", result)
    return [item for item,_ in first]


if __name__ == "__main__":
    os.umask(0o077)
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("out", type=Path)
    ap.add_argument("--capture", action="store_true")
    args = ap.parse_args()
    m.safe_environment()
    folder = args.out.resolve()
    require(not any(folder.is_relative_to(x) for x in [m.ROOT, m.SDK]), "Use a separate experiment directory")
    folder.mkdir(parents=True)
    with m.engine.interruption_guard(), TemporaryDirectory(dir=folder) as tmp:
        items = exercise(folder, Path(tmp), args.capture)
    print("Replayed", len(items), "distinct recipes, no source writes")
