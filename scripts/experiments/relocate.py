#!/usr/bin/env python3
"""Compare a previous plan to the current matrix in memory. Never transfers a verdict."""
import argparse
from collections import Counter
from tempfile import TemporaryDirectory

from probes import Path, elapsed, json, m, os, record, require, time
from recipes import SwiftTokens


def verified_sources(root, hashes):
    raw = {}
    require(hashes, "Empty source list")
    for name, expected in hashes.items():
        path = root / name
        require(path.is_relative_to(root) and path.resolve() == path and str(path.relative_to(root)) == name
                and path.suffix == ".swift" and path.is_file(), "Unexpected source path")
        data = path.read_bytes()
        require(m.engine.digest(data) == expected, "Source hash mismatch for "+name)
        raw[name] = data.decode()
    return raw


def compare(parser, original, previous, current, samples):
    index = {}
    for item in samples:
        key = item.file, m.engine.digest(item.apply(current[item.file]).encode())
        require(key not in index, "Duplicate in current matrix")
        index[key] = item
    seen = {}
    for item in original:
        row = dict(old=item.id, status="review")
        if item.file not in current:
            yield dict(row, reason="Not in current plan")
            continue
        try:
            recipe, = parser.capture([item], previous)
            row["recipe"] = recipe
            (new, checksum), = parser.apply([recipe], current)
        except ValueError as error:
            yield dict(row, reason=str(error))
            continue
        key = new.file, checksum
        if key not in index:
            yield dict(row, reason="Different from current matrix")
            continue
        target = index[key]
        row.update(new=target.id, sha=checksum, test=target.test)
        if key in seen:
            yield dict(row, status="duplicate", first=seen[key])
            continue
        seen[key] = item.id
        yield dict(row, status="matched" if target.test == item.test else "new tests")


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    for name in ("manifest", "original", "out"):
        ap.add_argument(name, type=Path)
    args = ap.parse_args()
    m.safe_environment()
    source = args.original.resolve(strict=True)
    out = args.out.resolve()
    require(not any(out.is_relative_to(x) for x in [source, m.ROOT, m.SDK]), "Choose an external output directory")
    raw = args.manifest.read_bytes()
    plan = json.loads(raw)
    original = [m.engine.Mutation(**row) for row in plan["items"]]
    require(original and len(original) == len({item.id for item in original}), "Missing or duplicate IDs")
    previous = verified_sources(source, plan["files"])
    for item in original:
        item.apply(previous[item.file])
    current_plan = list(m.matrix())
    current = {name:(m.ROOT/name).read_text() for name in {p.file for p in current_plan}}
    out.mkdir(parents=True)
    with m.engine.interruption_guard(), TemporaryDirectory(dir=out) as tmp:
        parser = SwiftTokens(Path(tmp),out/"parser.log")
        start = time.monotonic()
        rows = list(compare(parser, original, previous, current, current_plan))
        elapsed_checks = elapsed(start)
        require(all((m.ROOT/file).read_text() == raw for file,raw in current.items()), "Input drift")
        require(previous == verified_sources(source,plan["files"]), "Originals changed")
    require(raw == args.manifest.read_bytes(), "Input manifest changed")
    record(out/"sites.json",rows)
    summary = dict(release=False, old=len(original), current=len(current_plan), counts=Counter(r["status"] for r in rows),
                   groups=len({p.test for p in original}), build=parser.build["seconds"], check=elapsed_checks,
                   manifest=m.engine.digest(raw), source=m.engine.provenance(m.ROOT))
    record(out/"summary.json",summary)
    print(summary["counts"], summary["groups"], "groups,", elapsed_checks, "s")


if __name__ == "__main__":
    os.umask(0o077)
    main()
