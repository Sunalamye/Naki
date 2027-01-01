#!/usr/bin/env python3
"""Seven-sample developer benchmark. Independent of release.sh and formal scoring."""
import argparse
from collections import Counter
from statistics import median
from tempfile import TemporaryDirectory
from types import SimpleNamespace

from probes import CLOCK, MANUAL, POLICY, RULES, Path, asdict, digest
from probes import elapsed, hash_file, json, m, os, project, raw_sources, re, record, require, samples, schema, time
import cache_probe
import isolated
import recipes


def timed_pure(out, work, items):
    raw = raw_sources(items)
    original = isolated.original(work/"literal", out/"literal", raw, items)
    record(out/"reference.json", original)
    print("Literal replacements", original["mutations"], "s", flush=True)
    bundle, switches = isolated.compiled(work/"compiled", out/"compiled", raw, items, original)
    record(out/"schema.json", switches)
    print("One build", switches["build"]["seconds"], "s, warm", switches["full"]["wall"], "s", flush=True)
    runs = original["runs"]
    cached = cache_probe.exercise(bundle, out/"cache", items, runs)
    record(out/"cache.json", cached)
    print("Cache", len(cached["hot"]["reused"]), "hits,", len(cached["resumed"]["executed"]), "rerun", flush=True)
    workers = {}
    for n in (1,2):
        row = isolated.workers(bundle, out/("workers-"+str(n)), items, runs, n)
        record(out/("workers-"+str(n)+".json"), row)
        workers[n] = dict(median=row["median"], wall=row["setupChecksAndRuns"], rounds=[x["wall"] for x in row["rounds"]])
    bundle.check()
    require(raw_sources(items) == raw and bundle.files == schema(project(raw), items), "Source drift")
    return dict(literal=original["mutations"], literalTotal=original["total"], coverage=original["coverage_seconds"],
                compiled=switches["totalIncludingBuild"], warm=switches["full"]["wall"],
                wallClock=switches["wallClock"]["wall"], selected=switches["selected"]["wall"],
                selectedCases=switches["selected"]["count"], fullCases=switches["full"]["count"],
                cacheCold=cached["cold"]["wall"], cacheHot=cached["hot"]["wall"], cacheHotTotal=cached["fullHot"],
                cacheResume=cached["resumed"]["wall"], fingerprint=cached["fingerprint"], workers=workers)


def developer(out, work, items, previous):
    """Read old evidence without modifying it. Stage each new successful result separately."""
    raw = raw_sources(items)
    files = schema(project(raw), items)
    current = out/"entries"
    current.mkdir()
    start = time.monotonic()
    context = cache_probe.inputs(files)
    record(out/"inputs.json", context)
    need = [p.id for p in items if not any(cache_probe.read(path, context, p) for path in previous)]
    bundle = None
    if need:
        bundle = isolated.Bundle(work/"compiled", out/"compiled", files)
        bundle.compile("schema")
        require(bundle.run("before")["status"] == "survived", "Failed baseline")
    runs = cache_probe.batch(bundle, current, context, items, previous=previous)
    if bundle:
        require(bundle.run("after")["status"] == "survived", "Failed restored baseline")
        bundle.check()
        require(context == cache_probe.inputs(files), "Cache inputs changed")
    require(need == runs["executed"], "Cache changed")
    record(out/"development.json", runs)
    return dict(wall=elapsed(start), fresh=runs["executed"], reused=runs["reused"], built=bool(bundle))


def paired_host(out, items, reference, workers, without_diagnostics=False):
    """Use only three tests without GUI, keychain, network or model requests for this experiment."""
    from host_isolation import ConcurrentDomains, profile, snapshot
    expected = {RULES, MANUAL, POLICY}
    require([asdict(p) for p in items] == [asdict(p) for p in samples()], "Unexpected test plan")
    require({"MiaiIntegrationTests/test"+p.test if "/" not in p.test else p.test.replace("/", "/test")
             for p in items} == expected, "Host experiment requires the approved test set")
    require(json.loads((reference/"replayed.json").read_bytes()) == json.loads((out/"replayed.json").read_bytes()),
            "Different mutation plan")
    ref = json.loads((reference/"reference.json").read_bytes())["runs"]
    evidence = out/"host"
    args = SimpleNamespace(output=evidence, workers=workers, release=False, only=".*", plan_only=False)
    directories = set()
    def prepare(folder):
        directories.add(folder.parent)
        setup = m.prepare(folder)
        setup["without_diagnostics"] = without_diagnostics
        if cohort is not None:
            setup["cohort"] = cohort
        return setup

    def baseline(folder, setup, dest, probes):
        # Separate receipts and verification per worker. No shared build directory.
        worker = int(dest.stem.split("-")[1])
        file = dest.parent/f"environment-{worker}.json"
        env = dict(lock=setup["lock"], fixture=setup["seed_hash"], trees=setup["trees"],
                   configuration=hash_file(setup["config"]))
        if dest.name.startswith("before"):
            record(file,env)
        else:
            require(json.loads(file.read_bytes()) == env, "Worker environment changed")
        result = m.run_tests(folder, setup, dest.with_suffix(".log"), {p.test for p in probes})
        record(dest.with_suffix(".json"),result)
        require(result["status"] == "survived" and result["code"] == 0, "Failed host baseline")

    def trial(folder, setup, log, change):
        start = time.monotonic()
        row = m.check(folder, setup, log, change)
        return dict(row, span=[start, time.monotonic()])

    start = time.monotonic()
    # Exclusive access to the profile remains held until both workers finish.
    # Never route these partial measurements through release/acceptance.
    with m.batch(evidence):
        fingerprints = snapshot(profile())
        cohort = ConcurrentDomains(fingerprints) if workers == 2 else None
        m.engine.execute(args, items, prepare, trial, baseline)
    wall = elapsed(start)
    require(len(directories) == workers and all(not d.exists() for d in directories), "Host cleanup incomplete")
    require(snapshot(profile()) == fingerprints, "Host preferences changed")
    configurations = [json.loads((evidence/f"environment-{i}.json").read_bytes()) for i in range(workers)]
    require(len({v["configuration"] for v in configurations}) == workers, "Shared test identity")
    require(len({digest({k:v for k,v in row.items() if k!="configuration"}) for row in configurations}) == 1,
            "Mismatched inputs")
    import acceptance
    logs = [evidence/(label+"-"+str(i)+".log") for label in ["before","after"] for i in range(workers)]
    rows = []
    for n, item in enumerate(items):
        run = json.loads((evidence/"runs"/(item.id+".json")).read_bytes())
        log = evidence/"runs"/(item.id+".log")
        require(run["logSHA256"] == hash_file(log) and run["worker"] == n % workers, "Host log mismatch")
        logs.append(log)
        entries = re.findall(r"error: -\[NakiTests\.(\w+) (test\w+)\] : (XCT\w+|failed)\b",log.read_text())
        errors = Counter(s+"/"+case+" "+kind for s,case,kind in entries)
        matching = {k:v for k,v in ref[item.id]["signature"].items() if not k.startswith(CLOCK+" ")}
        require(errors and errors == matching and run["status"] == "detected" and len(run["cases"]) == 1,
                "Host assertion differs for "+item.id)
        rows.append(dict(id=item.id, seconds=run["seconds"],worker=run["worker"],signature=dict(errors),span=run["span"]))
    overlap = any(a["worker"] != b["worker"] and a["span"][0] < b["span"][1] and
                  b["span"][0] < a["span"][1] for a in rows for b in rows)
    require(overlap == (workers == 2), "Unexpected scheduling")
    acceptance.check_domains(evidence, logs)
    return dict(wall=wall, workers=workers, overlap=overlap, withoutDiagnostics=without_diagnostics,
                medianPerEdit=median(x["seconds"] for x in rows),
                sumSeconds=sum(x["seconds"] for x in rows), edits=rows, cleaned=True)


def main():
    os.umask(0o077)
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("action", choices=("pure","dev","host"))
    ap.add_argument("out", type=Path)
    ap.add_argument("--reference", type=Path, help="complete pure comparison for host parity")
    ap.add_argument("--reuse", type=Path, action="append", default=[], help="prior dev entries to read only")
    ap.add_argument("--workers", type=int, choices=(1,2), default=1)
    ap.add_argument("--without-diagnostics", action="store_true", help="Omit Xcode verbose failure diagnostics only")
    args = ap.parse_args()
    m.safe_environment()
    require((args.action == "host") == bool(args.reference), "Only --reference for host")
    require(args.workers == 1 or args.action == "host", "Only host takes --workers")
    require(not args.without_diagnostics or args.action == "host", "Xcode option requires host")
    require(not args.reuse or args.action == "dev", "No cache for comparative benchmarks")
    out = args.out.resolve()
    require(not any(out.is_relative_to(v) for v in [m.ROOT, m.SDK]), "Evidence outside source required")
    out.mkdir(parents=True)
    source = m.engine.provenance(m.ROOT)
    start = time.monotonic()
    with TemporaryDirectory(dir=out) as temp:
        work = Path(temp)
        with m.engine.interruption_guard():
            if args.action == "dev":
                book = json.loads(recipes.BOOK.read_bytes())
                items = [m.engine.Mutation(**x["probe"]) for x in book]
                if any(hash_file(m.ROOT/x["probe"]["file"]) != x["sourceSHA256"] for x in book):
                    items = recipes.exercise(out, work)
                else:
                    require(items == samples(), "Recipe or official sample changed")
                result = developer(out,work,items,[x.resolve(strict=True) for x in args.reuse])
            else:
                items = recipes.exercise(out,work)
                require(items == samples(), "Update and review the sample against the current plan")
                if args.action == "pure":
                    result = timed_pure(out,work,items)
        if args.action == "host":
            reference = args.reference.resolve(strict=True)
            summary = json.loads((reference/"experiment.json").read_bytes())
            require(summary["source"] == source and summary["action"] == "pure", "Repeat the pure run on this source")
            result = paired_host(out,items,reference,args.workers,args.without_diagnostics)
    require(not work.exists() and m.engine.provenance(m.ROOT) == source, "Cleanup or source drift")
    report = dict(action=args.action, release=False, source=source, elapsed=elapsed(start), result=result,
                  experiments=len(items), cleaned=True)
    record(out/"experiment.json",report)
    print(json.dumps(result,sort_keys=True))


if __name__ == "__main__":
    main()
