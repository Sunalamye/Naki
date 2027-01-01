"""Development-only replay cache. Incomplete and foreign evidence cannot become hits."""
import multiprocessing
import signal
import shutil
from tempfile import TemporaryDirectory

from probes import ALL, HERE, IDS, PACKAGE, Path, asdict, digest, elapsed, hash_file
from probes import json, m, os, record, require, subprocess, time
from host_checks import pins_at, seed_digest, verify_checkouts
from isolated import compare, evidence


def inputs(files):
    def command(*args):
        return subprocess.check_output(args, text=True, timeout=30, stderr=subprocess.STDOUT).strip()
    host = m.ROOT
    sdk = m.SDK
    packages = Path(os.environ["NAKI_QA_PACKAGES"]).resolve()
    tools = {tool:hash_file(Path(command("xcrun", "--find", tool))) for tool in ("swiftc", "xctest", "llvm-cov")}
    return dict(
        code=m.engine.provenance(host), package=PACKAGE, compiledInputs=digest(files),
        tests={k:digest(v) for k,v in files.items() if k in ("Automation.swift","RulesTests.swift","Clock.swift")},
        selectors=ALL, fixtures=seed_digest(Path(os.environ["MIAI_SEED"]).resolve()),
        dependencies={"lock":hash_file(host/m.LOCK), "trees":verify_checkouts(packages, pins_at(host), sdk)},
        toolchain={"swift":command("xcrun","swift","--version"), "xcode":command("xcodebuild","-version"),
                   "os":command("sw_vers","-buildVersion"), "arch":os.uname().machine,
                   "sdk":command("xcrun","--show-sdk-build-version"), "tools":tools},
        configuration={"optimization":"debug", "coverage":True, "time":"virtual", "env":"isolated-v1"},
        judge={f.name:hash_file(f) for f in [HERE/"isolated.py", HERE/"cache_probe.py",
               sdk/"scripts/quality/evidence.py", sdk/"scripts/quality/engine.py"]})


def key(context, item):
    return digest([context, asdict(item)])


def read(root, context, item):
    folder = root/key(context, item)
    if not folder.exists():
        return None
    require(folder.is_dir() and not folder.is_symlink() and root.resolve() == root, "Unsafe cache entry")
    require({p.name for p in folder.iterdir()} == {"case.json","case.log","complete.json","build.log","before.log","before.json"}
            and all(p.is_file() and not p.is_symlink() for p in folder.iterdir()), "Incomplete evidence")
    meta = json.loads((folder/"complete.json").read_bytes())
    require(meta == dict(key=folder.name, context=digest(context), row=hash_file(folder/"case.json"),
                         recipe=asdict(item)), "Inconsistent evidence")
    stored = json.loads((folder/"case.json").read_bytes())
    build_path = folder/"build.log"
    before = json.loads((folder/"before.json").read_bytes())
    require(before["build"] == stored["build"] and stored["build"]["logSHA256"] == hash_file(build_path),
            "Changed build evidence")
    build = dict(stored["build"], text=build_path.read_text())
    baseline = evidence(build, before["run"], (folder/"before.log").read_text(), ALL)
    require(baseline["status"] == "survived" and baseline["trace"] == ["cancelled,sent"], "Missing baseline")
    verified = evidence(build, stored["run"],
                        (folder/"case.log").read_text(), ALL, item.id)
    require(all(stored[k] == v for k,v in verified.items()) and verified["status"] == "detected",
            "Cached status not reproducible")
    return stored


def batch(bundle, root, context, items, stop_at=None, previous=()):
    start = time.monotonic()
    hits = []
    fresh = []
    runs = {}
    for item in items:
        cached = next((row for path in (root, *previous) if (row := read(path, context, item))), None)
        if cached is not None:
            hits.append(item.id)
            runs[item.id] = cached
            continue
        # Stage beside the destination so publishing one complete receipt is atomic.
        with TemporaryDirectory(dir=root, prefix=".partial-") as temp:
            tmp = Path(temp)
            require(bundle is not None, "Expected a cache hit")
            for src,dest in (("schema.build","build.log"), ("before.log","before.log"), ("before.json","before.json")):
                shutil.copyfile(bundle.out/src, tmp/dest)
            trial = bundle.run("case", active=item.id, dest=tmp)
            require(trial["status"] == "detected", "Unclassified results are not cacheable")
            if item.id == stop_at:
                os.kill(os.getpid(), signal.SIGTERM)
            m.engine.check_cancelled()
            dirname = key(context, item)
            record(tmp/"complete.json", dict(key=dirname, context=digest(context),
                                             row=hash_file(tmp/"case.json"), recipe=asdict(item)))
            require(not (root/dirname).exists(), "Cache collision")
            tmp.rename(root/dirname)
        runs[item.id] = read(root, context, item)
        fresh.append(item.id)
    return dict(wall=elapsed(start), reused=hits, executed=fresh, runs=runs)


def interrupted(bundle, root, context, items):
    with m.engine.interruption_guard():
        batch(bundle, root, context, items, items[2].id)


def exercise(bundle, out, items, reference):
    out.mkdir()
    start = time.monotonic()
    context = inputs(bundle.files)
    record(out/"inputs.json", context)
    fingerprint = elapsed(start)
    primary = out/"cold"
    primary.mkdir()
    cold = batch(bundle, primary, context, items)
    hot_start = time.monotonic()
    hot = batch(None, primary, inputs(bundle.files), items)
    full_hot = elapsed(hot_start)
    require(hot["reused"] == cold["executed"] == list(IDS) and not hot["executed"] and not cold["reused"],
            "Cold/hot mismatch")
    # Deliberately vary one field at a time on the measured fingerprint. Never edit the system toolchain.
    misses = {}
    for field in context:
        changed = {**context,field:{"invalidated":context[field]}}
        misses[field] = sum(read(primary, changed, p) is None for p in items)
        require(misses[field] == len(items), "Invalidation failed "+field)
    changed = {**context,"configuration":{**context["configuration"],"probe":"different"}}
    invalidated = batch(bundle, primary, changed, items[:1])
    require(invalidated["executed"] == [items[0].id], "Did not execute stale item")
    resume = out/"resume"
    resume.mkdir()
    proc = multiprocessing.get_context("spawn").Process(target=interrupted, args=(bundle,resume,context,items))
    proc.start()
    proc.join(45)
    if proc.is_alive():
        proc.kill()
        proc.join()
        raise ValueError("Interruption test exceeded deadline")
    require(proc.exitcode == 143 and {p.name for p in resume.iterdir()} ==
            {key(context,x) for x in items[:2]}, "Partial or missing interrupted entries")
    resumed = batch(bundle, resume, context, items)
    require(resumed["reused"] == list(IDS[:2]) and resumed["executed"] == list(IDS[2:]), "Bad resume")
    for run in (cold,hot,resumed):
        compare(reference, run["runs"], IDS)
    # Corrupt a private copy of a raw log. A status in JSON alone may never supply evidence.
    entry = primary/key(changed, items[0])/"case.log"
    old = entry.read_bytes()
    try:
        entry.write_bytes(old+b"\ntruncated")
        try:
            read(primary, changed, items[0])
        except ValueError:
            pass
        else:
            raise ValueError("Damaged cache trusted")
    finally:
        entry.write_bytes(old)
    bundle.check()
    return dict(fingerprint=fingerprint, fullHot=full_hot, cold=cold, hot=hot, interruption=proc.exitcode,
                invalidated=misses, reexecuted=invalidated["executed"], resumed=resumed, changedLogRejected=True)
