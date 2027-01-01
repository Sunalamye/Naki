#!/usr/bin/env python3
"""Time one isolated Naki debug build with the same seven developer switches."""
import argparse
from collections import Counter
from tempfile import TemporaryDirectory
from pathlib import Path
from probes import IDS, asdict, elapsed, hash_file, json, m, os, raw_sources, re, record, require
from probes import samples, schema, time, unique
import acceptance
from host_checks import clean, SCHEME
from host_isolation import snapshot, profile


def inject(folder, items):
    # Only the copy made by m.prepare may receive the additional branches.
    require(folder.resolve() == folder and folder.name == "Naki" and folder != m.ROOT
            and not folder.is_relative_to(m.ROOT) and not (folder/".git").exists(), "Not a throwaway source copy")
    raw = raw_sources(items)
    content = schema({Path(path).name:text for path,text in raw.items()},items)
    helper = unique(content.pop("Probe.swift"), "enum Probe {", "nonisolated enum Probe {")
    helper = unique(helper,'static let selected = ProcessInfo.processInfo.environment["PROBE_MUTANT"] ?? ""',
        '''static let selected: String = {
        let env = ProcessInfo.processInfo.environment
        print("PROBE_RUN " + (env["NAKI_TEST_RUN_ID"] ?? "unset"))
        return env["PROBE_MUTANT"] ?? ""
    }()''')
    require(len(content)==len(raw), "Unexpected generated file")
    content["MatchLength.swift"] += '\n#if DEBUG\n'+helper+'\n#else\n#error("Disposable experiment")\n#endif\n'
    for name,text in raw.items():
        target = folder/name
        require(target.read_text()==text and target.is_file() and not target.is_symlink(), "Wrong source")
        target.write_text(content[target.name])
    return {name:hash_file(folder/name) for name in raw}


def product(build):
    app = build/"Build/Products/Debug/Naki.app"
    bundle = app/"Contents/PlugIns/NakiTests.xctest"
    paths = [p for top in (app,bundle) for p in (top/"Contents/MacOS").iterdir() if p.is_file()]
    require(len(paths)>=2 and any(b"PROBE_MUTANT" in p.read_bytes() for p in paths), "Missing Debug schema")
    return {str(p.relative_to(app)):hash_file(p) for p in paths}


def verdict_for_execution(result, raw, tests):
    # Verify test-without-building's sole terminator before passing its phase to
    # the common classifier. The original log, digest and exit code are retained.
    terminals = re.findall(r"^\*\* TEST (?:EXECUTE )?(SUCCEEDED|FAILED) \*\*$", raw, re.M)
    phase = {0:"SUCCEEDED",65:"FAILED"}.get(result["code"])
    require(phase and terminals == [phase] and f"** TEST EXECUTE {phase} **" in raw,
            "Incomplete test-without-building invocation")
    canonical = unique(raw, f"** TEST EXECUTE {phase} **", f"** TEST {phase} **")
    return m.classify_tests(result, canonical, tests)


def launch(folder,setup,build,out,change,selectors,hashes,matching):
    active = change.id if change else None
    name = active or matching
    log = out/(name+".log")
    params = m.isolated_scheme(folder,setup,log)
    token = params["NAKI_TEST_RUN_ID"]
    require(active is None or active in IDS, "Not in the seven approved probes")
    xml = folder/SCHEME
    marker = '<EnvironmentVariable key="PROBE_MUTANT" value="'+(active or "")+'" isEnabled="YES" />'
    xml.write_text(unique(xml.read_text(),"</EnvironmentVariables>",marker+"</EnvironmentVariables>"))
    selected = [change.test] if active else selectors
    filters = [s.replace("/", "/test") if "/" in s else "MiaiIntegrationTests/test"+s for s in selected]
    command = m.host_command(setup,build,"NakiTests",filters)
    command[1] = "test-without-building"
    require(hashes==product(build),"Stale binary")
    with m.host_run(setup,params,log):
        result,raw = m.engine._process(command,folder,log,240,m.host_env(setup))
    m.verify_inputs(folder,setup)
    verdict=verdict_for_execution(result,raw,sorted("test"+t for t in selected))
    record(out/(name+".json"),verdict)
    require(hashes==product(build), "Xcode changed the binary")
    require(re.findall(r"^PROBE_RUN (\S+)$",raw,re.M)==[token],"Unexpected test process")
    require(set(re.findall(r"^PROBE_ACTIVE (\S+)$",raw,re.M))==({active} if active else set()),
            "Wrong mutation activated")
    require(verdict["status"]==("detected" if active else "survived"), "Failed baseline or missed mutant")
    if active:
        entries=re.findall(r"error: -\[NakiTests\.(\w+) (test\w+)\] : (XCT\w+|failed)\b",raw)
        signature=Counter(s+"/"+case+" "+kind for s,case,kind in entries)
        require(signature and signature==matching["signature"],"Wrong assertion")
    else:
        signature={}
    print(name,verdict["status"],result["seconds"],flush=True)
    return dict(id=name,signature=signature,**verdict)


def main():
    os.umask(0o077)
    ap=argparse.ArgumentParser(description=__doc__)
    ap.add_argument("out",type=Path)
    ap.add_argument("--reference",type=Path,required=True,help="Completed host benchmark with one worker")
    ap.add_argument("--without-diagnostics",action="store_true",help="Omit Xcode verbose failure diagnostics only")
    args=ap.parse_args()
    m.safe_environment()
    clean(m.ROOT)
    clean(m.SDK)
    before=m.engine.provenance(m.ROOT,release=True)
    reference=json.loads((args.reference/"experiment.json").read_bytes())
    require(not reference["release"] and reference["action"]=="host" and reference["result"]["workers"]==1
            and reference["source"]==before and reference["cleaned"],"Repeat original edits on the same source")
    samples_by_id={p["id"]:p for p in reference["result"]["edits"]}
    items=samples()
    plan=json.loads((args.reference/"host/manifest.json").read_bytes())
    require(plan["items"]==[asdict(p) for p in items],"Changes differ from physical experiment")
    out=args.out.resolve()
    require(not any(out.is_relative_to(r)for r in [m.ROOT,m.SDK,args.reference.resolve()]),"Choose a private directory")
    out.mkdir(parents=True)
    start=time.monotonic()
    prefs=snapshot(profile())
    selectors=sorted({p.test for p in items})
    with m.engine.interruption_guard(), m.batch(out), TemporaryDirectory(prefix="naki-schema-") as tmp:
        folder=Path(tmp)/"Naki"
        folder.mkdir()
        setup=m.prepare(folder)
        setup["without_diagnostics"]=args.without_diagnostics
        identity=acceptance.read(args.reference/"host/environment-0.json")
        require(all(setup[a]==identity[b] for a,b in (("seed_hash","fixture"),("trees","trees"),("lock","lock"))),
                "Test fixture or packages differ")
        files=inject(folder,items)
        build=Path(tmp)/"DerivedData"
        command=m.host_command(setup,build,"NakiTests")
        command[1]="build-for-testing"
        result,raw=m.engine._process(command,folder,out/"build.log",540,m.host_env(setup))
        require(result["code"]==0 and "** TEST BUILD SUCCEEDED **" in raw,"Build for testing failed")
        hashes=product(build)
        record(out/"build.json",dict(products=hashes,sources=files,**result))
        def run(item,name):
            return launch(folder,setup,build,out,item,selectors,hashes,samples_by_id[item.id] if item else name)
        first=run(None,"before")
        tick=time.monotonic()
        batch=[run(p,p.id) for p in items]
        changes=elapsed(tick)
        last=run(None,"after")
        require(first["cases"]==last["cases"],"Baseline changed")
        m.verify_inputs(folder,setup,deep=True)
        require({n:hash_file(folder/n) for n in files}==files,"Source drift")
    wall=elapsed(start)
    require(not Path(tmp).exists() and prefs==snapshot(profile()) and before==m.engine.provenance(m.ROOT,release=True),
            "Environment drift")
    acceptance.check_domains(out,[out/(k+".log") for k in ["before",*IDS,"after"]])
    doc=dict(action="debug-schema",release=False,source=before,cleaned=True,wall=wall,editsWall=changes,
             compiled=result["seconds"],entries=batch,after=last,before=first,products=hashes,
             program=hash_file(Path(__file__)),withoutDiagnostics=args.without_diagnostics)
    record(out/"experiment.json",doc)
    print("Time in seconds",wall,changes)


if __name__=="__main__":
    main()
