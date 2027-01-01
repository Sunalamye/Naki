#!/usr/bin/env python3
"""Verify remote pins or run the whole test inventory in a private copy."""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
from tempfile import TemporaryDirectory
from uuid import UUID

import miai_mutations as m
import resource_checks
from evidence import classify_host, host_case, provenance
from host_checks import (BUNDLE, LOCK, clean, expand, git, hash_file, inventory,
                         pins_at, public_tags, require, safe_environment, verify_checkouts)


def record(path, doc):
    with path.open("x") as f:
        json.dump(doc, f, indent=2, sort_keys=True)
        f.write("\n")


def resolve(out):
    # The caller owns the new directory. Publish the checkouts only after verification.
    clean(m.ROOT)
    clean(m.SDK)
    pins = pins_at(m.ROOT)
    public_tags(m.ROOT, pins)
    with TemporaryDirectory(dir=out) as tmp:
        dest = Path(tmp)
        folder = dest/"Naki"
        folder.mkdir()
        home = dest/"home"
        home.mkdir()
        subprocess.run(["git", "archive", "--format=tar", "-o", dest/"tree.tar", "HEAD"],
                       cwd=m.ROOT, check=True)
        subprocess.run(["tar", "-xf", dest/"tree.tar", "-C", folder], check=True)
        repo = dest/"SourcePackages"
        cmd = ["xcodebuild", "-resolvePackageDependencies", "-project", BUNDLE, "-scheme", "Naki",
               "-clonedSourcePackagesDirPath", repo, "-disablePackageRepositoryCache", "-scmProvider", "system",
               "-derivedDataPath", dest/"Derived", "-onlyUsePackageVersionsFromResolvedFile"]
        env = dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(home))
        run, _ = m.engine._process(cmd, folder, out/"resolve.log", 600, env)
        require(run["code"] == 0 and (folder/LOCK).read_bytes() == (m.ROOT/LOCK).read_bytes(),
                "Remote resolution failed or changed the lock")
        trees = verify_checkouts(repo, pins, m.SDK)
        m.engine.check_cancelled()
        permanent = out/"SourcePackages"
        require(not permanent.exists() and not permanent.is_symlink(), "Package destination exists")
        repo.rename(permanent)
        try:
            m.retarget_private_packages(repo, permanent, pins)
            require(verify_checkouts(permanent, pins, m.SDK) == trees, "Moved package cache changed")
            m.engine.check_cancelled()
        except BaseException:
            permanent.rename(repo)
            raise
        return dict(pins=pins, trees=trees, **run)


def verify_ui(run, text, expected):
    require(run["code"] == 0 and "** TEST SUCCEEDED **" in text and "** TEST FAILED **" not in text,
            "UI test command failed")
    require(not re.search(r"(QA_TIMEOUT|crashed|unexpected signal|Fatal error:|error: -\[NakiUITests\.)", text, re.I),
            "UI test error or timeout")
    def cases(phase):
        return sorted(a+"/"+b for a, b in re.findall(
            r"Test Case '-\[NakiUITests\.(\w+) (test\w+)\]' "+phase, text))
    require(not cases("skipped") and not cases("failed") and cases("started") == cases("passed") == expected,
            "Missing, skipped, repeated or unexpected UI cases")
    run["started"] = len(expected)
    run["cases"] = expected


def verify_ui_suites(folder, count):
    receipts = folder/"receipts"
    params = json.loads((receipts/"test.isolation.json").read_bytes())
    audit = json.loads((receipts/"test.clean.json").read_bytes())
    reserved = "naki.tests.ui."+str(UUID(params["NAKI_TEST_RUN_ID"])).upper()
    private = [n for n in audit["tracked"] if n.startswith("naki.tests.ui.") and n != reserved]
    require(reserved in audit["tracked"] and len(set(private)) == len(private) == count and
            all(n == "naki.tests.ui."+str(UUID(n.removeprefix("naki.tests.ui."))).upper() for n in private),
            "Expected one isolated preference suite for each UI test")


def test(out, filters, ui=False):
    target = "NakiUITests" if ui else "NakiTests"
    expected = expand(inventory(m.ROOT, target), filters)
    record(out/"inventory.json", expected)
    with TemporaryDirectory(prefix="naki-host-") as temp:
        folder = Path(temp)/"Naki"
        folder.mkdir()
        setup = m.prepare(folder)
        if ui:
            # The settings window must be keyboard-addressable in the isolated UI runner.
            config = setup["config"]
            config.write_text(config.read_text().replace("LSUIElement = YES", "LSUIElement = NO"))
        log = out/"test.log"
        params = m.isolated_scheme(folder, setup, log)
        cmd = m.host_command(setup, folder.parent/"Derived", target, filters)
        with m.host_run(setup, params, log):
            run, text = m.engine._process(cmd, folder, log, 1800, m.host_env(setup))
        m.verify_inputs(folder, setup, deep=True)
        if ui:
            verify_ui(run, text, expected)
            verify_ui_suites(out, len(expected))
        else:
            status = classify_host(run, text)
            keys = sorted(host_case(*token.split("/")) for token in expected)
            if status != "survived" or run.get("cases") != keys:
                record(out/"failure.json", dict(status=status, missing=sorted(set(keys)-set(run.get("cases", []))),
                       extra=sorted(set(run.get("cases", []))-set(keys)), **run))
                raise RuntimeError("Host test failure or incomplete inventory")
        return dict(target=target, full=not filters, fixture=setup["seed_hash"],
                    trees=setup["trees"], inventory=hash_file(out/"inventory.json"), **run)


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("action", choices=("resolve", "test", "ui", "resources"))
    ap.add_argument("output", type=Path, help="new directory outside the SDK and app")
    ap.add_argument("--only", action="append", default=[], metavar="Suite[/testMethod]")
    ap.add_argument("--release", action="store_true", help="clean full run with remote tag verification")
    args = ap.parse_args()
    safe_environment()
    strict = args.release or args.action == "resolve"
    if strict:
        require(not args.only, "A release run requires the full target")
        clean(m.ROOT)
        clean(m.SDK)
    out = args.output.resolve()
    require(not any(out.is_relative_to(r) for r in (m.ROOT, m.SDK)), "Evidence outside source directories required")
    out.mkdir(exist_ok=False, parents=True)
    source = provenance(m.ROOT, release=strict)
    lock = hash_file(m.ROOT/LOCK)
    with m.engine.interruption_guard():
        if args.action == "resolve":
            detail = resolve(out)
        elif args.action == "resources":
            require(not args.only, "Resource checks must be complete")
            detail = resource_checks.run(m.ROOT, out, m.engine._process)
        else:
            if strict:
                public_tags(m.ROOT, pins_at(m.ROOT))
            with m.batch(out):
                detail = test(out, args.only, ui=args.action == "ui")
        require(source == provenance(m.ROOT, release=strict) and hash_file(m.ROOT/LOCK) == lock, "Input drift")
        if strict:
            clean(m.ROOT)
            clean(m.SDK)
    record(out/"passed.json", dict(action=args.action, release=strict, source=source, lock=lock, **detail))
    print(args.action, "verified", detail.get("started", len(detail.get("pins", []))), "in", detail["seconds"], "s")


if __name__ == "__main__":
    os.umask(0o077)
    main()
