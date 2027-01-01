"""Re-read source-bound Naki acceptance evidence before distribution."""
import json
import os
from pathlib import Path
import re
import sys
from tempfile import TemporaryDirectory
from uuid import UUID

import miai_mutations as m
import qa
import resource_checks
from evidence import classify_host, host_case, provenance
from host_checks import LOCK, clean, hash_file, inventory, pins_at, public_tags, require, seed_digest, verify_checkouts
from host_isolation import owned


def read(path):
    require(path.is_file() and not path.is_symlink(), "Missing evidence "+path.name)
    return json.loads(path.read_bytes())


def validate_run(run, path):
    require(run["code"] == 0 and path.is_file() and not path.is_symlink()
            and hash_file(path) == run["logSHA256"], "Changed or failed run "+path.name)
    return path.read_bytes().decode(errors="replace")


def check_domains(folder, logs):
    tracked, keys, ids = set(), set(), set()
    for log in logs:
        store = log.parent/"receipts"
        require(store.resolve() == store, "Unsafe receipt path")
        params = read(store/(log.stem+".isolation.json"))
        audit = read(store/(log.stem+".clean.json"))
        key = params["NAKI_UI_TEST_KEYCHAIN_SERVICE"]
        token = str(UUID(params["NAKI_TEST_RUN_ID"])).upper()
        suite = "naki.tests.host."+token
        require(audit["testKeyAbsent"] is True and re.fullmatch(r"org\.naki\.miai\.qa\.[a-f0-9]{32}", key)
                and key not in keys and token not in ids, "Missing or reused isolation identifier")
        require(log.with_suffix(".suite").read_text().strip() == suite and suite in audit["tracked"] and
                all(owned(n) for n in audit["tracked"]), "Missing, invalid or mismatched isolation domain")
        ids.add(token)
        keys.add(key)
        tracked.update(audit["tracked"])
    require(tracked and sorted(tracked) == read(folder/"settled.json")["tracked"], "Incomplete final cleanup")


def verify_target(folder, run, ui):
    target = "NakiUITests" if ui else "NakiTests"
    cases = inventory(m.ROOT, target)
    require(run["target"] == target and run["full"] is True and read(folder/"inventory.json") == cases and
            hash_file(folder/"inventory.json") == run["inventory"], "Wrong inventory for "+target)
    log = folder/"test.log"
    raw = validate_run(run, log)
    seen = {"code": 0}
    if ui:
        qa.verify_ui(seen, raw, cases)
        qa.verify_ui_suites(folder, len(cases))
    else:
        require(classify_host(seen, raw) == "survived" and
                seen["cases"] == sorted(host_case(*case.split("/")) for case in cases), "Incomplete host tests")
    require(run["cases"] == seen["cases"] and run["started"] == seen["started"] == len(cases), "Case count mismatch")
    check_domains(folder, [log])


def inputs(proof, check_remote=True):
    clean(m.ROOT)
    clean(m.SDK)
    source = provenance(m.ROOT, release=True)
    lock = hash_file(m.ROOT/LOCK)
    packages = proof/"resolve/SourcePackages"
    require(packages.resolve() == Path(os.environ["NAKI_QA_PACKAGES"]).resolve(), "Use the verified public checkout")
    pins = pins_at(m.ROOT)
    if check_remote:
        public_tags(m.ROOT, pins)
    trees = verify_checkouts(packages, pins, m.SDK)
    run = read(proof/"resolve/passed.json")
    validate_run(run, proof/"resolve/resolve.log")
    require(run["action"] == "resolve" and run["release"] is True and run["source"] == source and
            run["pins"] == pins and run["lock"] == lock and run["trees"] == trees, "Unverified package resolution")
    return dict(source=source, lock=lock, trees=trees)


def full(proof, expected):
    seed = seed_digest(Path(os.environ["MIAI_SEED"]).resolve())
    for name in ("test", "ui", "resources"):
        folder = proof/name
        run = read(folder/"passed.json")
        require(run["action"] == name and run["release"] is True and run["source"] == expected["source"] and
                run["lock"] == expected["lock"], "Mismatched release evidence for "+name)
        if name == "resources":
            require(run["started"] == resource_checks.verify(m.ROOT, folder, run["runs"]) and
                    run["plugins"] == read(resource_checks.MANIFEST)["plugins"], "Invalid resource report")
        else:
            require(run["fixture"] == seed and run["trees"] == expected["trees"], "Fixture or package mismatch")
            verify_target(folder, run, name == "ui")
    location = proof/"mutations"
    with TemporaryDirectory(prefix="naki-verify-") as tmp:
        cmd = [sys.executable, "-B", m.SDK/"scripts/quality/results.py", location, "--app", m.ROOT]
        run, text = m.engine._process(cmd, m.SDK, Path(tmp)/"review.log", 300,
                                      dict(os.environ, MIAI_SDK_ROOT=str(m.SDK), PYTHONDONTWRITEBYTECODE="1"))
        require(run["code"] == 0, "Mutation review failed\n"+text[-980:])
    host = location/"naki"
    manifest = read(host/"manifest.json")
    require(manifest["source"] == expected["source"] and manifest["workers"] == 1 and manifest["full"] is True,
            "Wrong mutation commit or partial coverage")
    check_domains(host, [host/"before-0.log", host/"after-0.log"] +
                  [host/"runs"/(item["id"]+".log") for item in manifest["items"]])
    require(read(host/"environment.json") == dict(fixture=seed, trees=expected["trees"], lock=expected["lock"]),
            "Wrong mutation inputs")
    return hash_file(location/"combined.jsonl")
