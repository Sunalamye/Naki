"""Isolated SwiftPM + XCTest runner used for measurements only."""
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import shutil
from tempfile import TemporaryDirectory

from probes import ALL, CLOCK, IDS, PACKAGE, SUITE, Path, digest, elapsed, environment, hash_file
from probes import json, m, materialize, os, project, re, record, require, schema, time


def evidence(build, run, text, expected, active=None):
    """The toolchain emits the compile marker in the build log, never the test log."""
    require(build["code"] == 0 and "Build complete!" in build["text"], "Missing successful build")
    require(run["logSHA256"] == m.engine.digest(text.encode()), "Test log changed")
    info = {"code":run["code"]}
    status = m.engine.classify_xctest(info, build["text"]+"\n"+text)
    names = sorted(SUITE+"."+name.replace("/", " ") for name in expected)
    require(status in ("survived", "detected") and info.get("cases") == names,
            "Non-scoring or incomplete run "+str((status, info)))
    reached = set(re.findall(r"^PROBE_ACTIVE (.+)$", text, re.M))
    require(reached == ({active} if active else set()), "Wrong enabled mutation "+str(reached))
    errors = re.findall(r"error: -\[(\w+)\.(\w+) (test\w+)\] : (XCT\w+|failed)\b", text)
    signature = Counter(c+"/"+case+" "+kind for _,c,case,kind in errors)
    failed = sorted(k.removeprefix(SUITE+".").replace(" ", "/") for k in info.get("assertionCases", []))
    require((status == "survived" and not signature) or
            (signature and set(info["failedCases"]) == set(info["assertionCases"])), "Non-assertion failure")
    return dict(status=status, cases=sorted(expected), assertions=failed, signature=dict(signature),
                trace=re.findall(r"^CLOCK_TRACE (.*)$", text, re.M))


class Bundle:
    def __init__(self, directory, out, files):
        self.work, self.out = directory, out
        self.src = directory/"Tests"/SUITE
        self.src.mkdir(parents=True)
        out.mkdir()
        self.env = environment(directory)
        self.env["LLVM_PROFILE_FILE"] = str(directory/"build-%p.profraw")
        self.files = files
        (directory/"Package.swift").write_text(PACKAGE)
        for key, data in files.items():
            (self.src/key).write_text(data)
        self.builds = []

    def compile(self, label):
        log = self.out/(label+".build")
        cmd = ["xcrun", "--sdk", "macosx", "swift", "build", "--build-tests", "--enable-code-coverage", "-j", "1"]
        run, text = m.engine._process(cmd, self.work, log, 180, self.env)
        require(run["code"] == 0 and "Build complete!" in text, "Compilation failed "+str(log))
        bundles = list((self.work/".build").rglob("*.xctest"))
        require(len(bundles) == 1, "Missing or ambiguous test bundle")
        self.bundle = bundles[0]
        self.exe = self.bundle/"Contents/MacOS"/self.bundle.stem
        self.built = {**run, "executable":hash_file(self.exe), "label":label}
        self.builds.append(self.built)
        return self.built

    def check(self):
        require({p.name:p.read_text() for p in self.src.iterdir()} == self.files, "Unrestored temporary input")
        require(hash_file(self.exe) == self.built["executable"], "Test binary changed")

    def run(self, label, tests=ALL, active=None, wall=False, profile=False, dest=None):
        require(tests and len(set(tests)) == len(tests) and set(tests) <= set(ALL), "Invalid test selection")
        require(active is None or active in IDS, "Enable exactly one registered mutation")
        require(hash_file(self.exe) == self.built["executable"], "Wrong executable")
        logfile = (dest or self.out)/(label+".log")
        env = dict(self.env, PROBE_TIME="wall" if wall else "virtual", PROBE_MUTANT=active or "",
                   LLVM_PROFILE_FILE=str(self.work/(label+"-%p.profraw")))
        selection = ",".join(SUITE+"."+name for name in tests)
        run, text = m.engine._process(["xcrun", "xctest", "-XCTest", selection, self.bundle],
                                      self.work, logfile, 20, env)
        built = self.built
        log = self.out/(built["label"]+".build")
        require(hash_file(log) == built["logSHA256"], "Compile evidence changed")
        info = evidence(dict(built, text=log.read_text()), run, text, tests, active)
        result = dict(run=run, build=built, name=label, **info)
        if profile:
            result["coverage"] = self.coverage(label)
        record(logfile.with_suffix(".json"), result)
        return result

    def coverage(self, label):
        raw = list(self.work.glob(label+"-*.profraw"))
        require(len(raw) == 1, "Need exactly one new profile per case")
        prof = self.work/(label+".profdata")
        commands = [["llvm-profdata", "merge", "-sparse", raw[0], "-o", prof],
                    ["llvm-cov", "export", self.exe, "-instr-profile="+str(prof)]]
        for i, command in enumerate(commands):
            result, text = m.engine._process(["xcrun"]+command, self.work, self.work/(label+str(i)+".txt"), 30, self.env)
            require(result["code"] == 0, "Invalid coverage data")
        hits = {}
        for file in json.loads(text)["data"][0]["files"]:
            path = Path(file["filename"])
            if path.parent.resolve() != self.src.resolve():
                continue
            segments = file["segments"]
            visited = set()
            for a,b in zip(segments, segments[1:]):
                if a[2] and a[3] and not a[5]:
                    visited.update(range(a[0], b[0]+int(b[1] > 1)))
            hits[path.name] = sorted(visited)
        require(any(hits.values()), "Missing per-test coverage")
        return hits


def selection(profiles, item, inputs, changed=None):
    path = Path(item.file).name
    if (not isinstance(profiles, dict) or set(profiles) != set(ALL) or path not in inputs
            or item.file not in (m.RULE, m.OPERATIONS, m.POLICY)
            or (changed is not None and changed != {item.file})):
        return ALL
    found = []
    expected = digest(inputs)
    limit = len(inputs[path].splitlines())
    for name in ALL:
        profile = profiles[name]
        if not isinstance(profile, dict) or profile.get("digest") != expected:
            return ALL
        coverage = profile.get("coverage")
        lines = coverage.get(path) if isinstance(coverage, dict) else None
        if not isinstance(lines, list) or any(type(n) is not int or not 1 <= n <= limit for n in lines):
            return ALL
        if item.line in lines:
            found.append(name)
    # No dynamic coverage, no evidence to prune.
    return found or ALL


def measured(fn, items):
    start = time.monotonic()
    runs = {p.id:fn(p) for p in items}
    return dict(wall=elapsed(start), seconds=round(sum(r["run"]["seconds"] for r in runs.values()), 4),
                count=sum(len(r["cases"]) for r in runs.values()), runs=runs)


def compare(reference, trial, ids):
    for key in ids:
        a,b = reference[key], trial[key]
        require(a["status"] == b["status"] == "detected" and a["signature"] == b["signature"] and
                a["assertions"] == b["assertions"] and a["assertions"], "Changed verdict or assertion "+key)


def original(work, out, raw, items):
    """Physical edits with incremental builds and a green baseline on each side."""
    start = time.monotonic()
    files = project(raw)
    bundle = Bundle(work, out, files)
    bundle.compile("before")
    require(bundle.run("before")["status"] == "survived", "Original baseline failed")
    profiles = {}
    cover_start = time.monotonic()
    for i,name in enumerate(ALL):
        row = bundle.run("cover-"+str(i), [name], profile=True)
        require(row["status"] == "survived", "Coverage baseline failed")
        profiles[name] = dict(coverage=row["coverage"], digest=digest(files))
    cover_seconds = elapsed(cover_start)
    start_mutations = time.monotonic()
    seen = set()
    rows = {}
    for item in items:
        name = Path(item.file).name
        source = materialize(raw, item)
        require([p for p in files if files[p] != source[p]] == [name], "Not a single-file mutation")
        path = bundle.src/name
        require(path.read_text() == files[name], "Overlapping mutations")
        try:
            path.write_text(source[name])
            build = bundle.compile(item.id)
            require(build["executable"] not in seen, "Binary reused after mutation")
            seen.add(build["executable"])
            run = bundle.run(item.id)
            require(run["status"] == "detected", "Baseline edit missed "+item.id)
            rows[item.id] = run
        finally:
            path.write_text(files[name])
        bundle.check()
    duration = elapsed(start_mutations)
    bundle.compile("after")
    require(bundle.run("after")["status"] == "survived", "Normal code failed after edits")
    bundle.check()
    return dict(profiles=profiles, coverage_seconds=cover_seconds, builds=bundle.builds,
                mutations=duration, total=elapsed(start), runs=rows)


def compiled(work, out, raw, items, original_run):
    """Only the test target receives the test switches, never the Naki source tree."""
    files = project(raw)
    start = time.monotonic()
    bundle = Bundle(work, out, schema(files, items))
    build = bundle.compile("schema")
    begin = bundle.run("before")
    require(begin["status"] == "survived" and begin["trace"] == ["cancelled,sent"], "Schema default changed")
    results = measured(lambda p:bundle.run("full-"+p.id, active=p.id), items)
    total = elapsed(start)
    ref = original_run["runs"]
    compare(ref, results["runs"], IDS)
    profiles = original_run["profiles"]
    projected_paths = {Path(key).name:key for key in raw}
    require(len(projected_paths) == len(raw), "Ambiguous projected file")
    selected = {}
    for p in items:
        edited = materialize(raw, p)
        changed = {projected_paths.get(name, name) for name in files.keys() | edited.keys()
                   if edited.get(name) != files.get(name)}
        selected[p.id] = selection(profiles, p, files, changed)
    filtered = measured(lambda p:bundle.run("selected-"+p.id, selected[p.id], active=p.id), items)
    compare(ref, filtered["runs"], IDS)
    real = measured(lambda p:bundle.run("wall-"+p.id, active=p.id, wall=True), items)
    compare(ref, real["runs"], IDS)
    for p in items:
        require(real["runs"][p.id]["trace"] == results["runs"][p.id]["trace"], "Different timer events")
    # Missing, stale, unrelated and uncovered data must run the entire small suite.
    item = items[0]
    fallback = [selection({}, item, files),
                selection(profiles, item, {**files, "New.swift":""}),
                selection(profiles, item, files, {item.file,"other.swift"}),
                selection({k:dict(v,coverage={}) for k,v in profiles.items()}, item, files),
                selection({**profiles,ALL[-1]:None}, item, files)]
    require(all(x == ALL for x in fallback), "Unsafe coverage fallback")
    unknown = bundle.run("unknown", fallback[-1], active=item.id)
    compare(ref, {item.id:unknown}, [item.id])
    try:
        bundle.run("combined", active=",".join(IDS[:2]))
    except ValueError:
        pass
    else:
        raise ValueError("Double selection allowed")
    end = bundle.run("after", wall=True)
    require(end["status"] == "survived" and begin["trace"] == end["trace"], "Schema baseline drift")
    bundle.check()
    return bundle, dict(build=build, full=results, totalIncludingBuild=total, selected=filtered, wallClock=real,
                         fallbackChecks=len(fallback), fallbackExecuted=unknown["cases"])


def workers(template, out, items, reference, count, repeats=3):
    """Independent bundles, processes, homes, caches and profiles. No application host."""
    from statistics import median
    out.mkdir()
    started = time.monotonic()
    rounds = []
    with TemporaryDirectory(prefix="bundle-workers-", dir=out) as root:
        home = Path(root)
        copies = []
        for index in range(count):
            label = "worker-"+str(index)
            current = Bundle(home/label, out/label, template.files)
            current.bundle = current.work/template.bundle.name
            shutil.copytree(template.bundle, current.bundle, symlinks=True)
            current.exe = current.bundle/template.exe.relative_to(template.bundle)
            current.built = template.built
            shutil.copyfile(template.out/"schema.build", current.out/"schema.build")
            current.check()
            copies.append(current)
        for key in ("HOME","TMPDIR","CLANG_MODULE_CACHE_PATH","CFFIXED_USER_HOME"):
            require(len({b.env[key] for b in copies}) == count, "Workers share "+key)
        require(len({b.exe.stat().st_ino for b in copies}) == count, "Shared executable")
        with ThreadPoolExecutor(max_workers=count) as pool:
            def baseline(label):
                runs = list(pool.map(lambda b:b.run(label), copies))
                require(all(v["status"] == "survived" for v in runs), "Worker baseline failed")
            baseline("before")
            for index in range(repeats):
                def invoke(number):
                    results = {}
                    for p in items[number::count]:
                        start = time.monotonic()
                        row = copies[number].run(str(index)+"-"+p.id, active=p.id)
                        results[p.id] = dict(row, span=[start, time.monotonic()], worker=number)
                    return results
                start = time.monotonic()
                per_worker = list(pool.map(invoke, range(count)))
                delta = elapsed(start)
                runs = {k:v for part in per_worker for k,v in part.items()}
                require(len(runs) == sum(map(len, per_worker)) == len(items), "Duplicated or missing edits")
                compare(reference, runs, IDS)
                overlap = any(a["worker"] != b["worker"] and a["span"][0] < b["span"][1] and
                              b["span"][0] < a["span"][1] for a in runs.values() for b in runs.values())
                require(overlap == (count > 1), "Unexpected worker overlap")
                rounds.append(dict(wall=delta, overlap=overlap, runs=runs))
            baseline("after")
        for b in copies:
            b.check()
    require(not home.exists(), "Worker directory cleanup failed")
    return dict(workers=count, rounds=rounds, median=median(row["wall"] for row in rounds),
                setupChecksAndRuns=elapsed(started), cleaned=True)
