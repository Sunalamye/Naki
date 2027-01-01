"""Dependency and inventory checks shared by tests, mutations and distribution."""
from hashlib import sha256
import json
import os
from pathlib import Path
import re
import subprocess
from tempfile import NamedTemporaryFile

BUNDLE = "Naki.xcodeproj"
SCHEME = BUNDLE+"/xcshareddata/xcschemes/Naki.xcscheme"
LOCK = BUNDLE+"/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
PACKAGES = {n.lower(): "https://github.com/Sunalamye/"+n for n in ("MiaiCoreML", "MCPKit", "MortalSwift")}
MODELS = {"3p-fp32", "4p-fp32", "4p-H-fp32"}


def require(predicate, message):
    if not predicate:
        raise ValueError(message)


def safe_environment():
    """Reject inherited process overrides before creating any run or archive."""
    require(__debug__, "Run without -O")
    keys = {"GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "NAKI_TEST_RUN_ID", "NAKI_QA_DOMAINS",
            "NAKI_MIAI_FIXTURE_DIR", "XCTestConfigurationFilePath"}
    for name in os.environ:
        require(name not in keys and not name.startswith(("TEST_RUNNER_", "NAKI_UI_TEST_", "NAKI_SNAPSHOT_RECORD",
                "XCODE_XCCONFIG_FILE", "SWIFTPM_MIRROR")), "Unset test override "+name)


def git(root, *args):
    return subprocess.check_output(["git", "--no-replace-objects", *args], cwd=root, text=True, timeout=90).strip()


def clean(root):
    require(not git(root, "status", "--porcelain=v1", "--untracked-files=all"), f"Dirty checkout {root}")


def hash_file(path):
    with path.open("rb") as src:
        h = sha256()
        for block in iter(lambda: src.read(1024*1024), b""):
            h.update(block)
        return h.hexdigest()


def seed_digest(root):
    # Require an independent signed three-model fixture. Never copy a user's library.
    require(root.is_absolute() and root.is_dir() and not root.is_symlink(), "Use an absolute test model directory")
    require({p.name for p in root.iterdir()} == MODELS | {"catalog-v1.cache"}, "Unexpected fixture contents")
    files = {}
    for item in root.rglob("*"):
        require(not item.is_symlink(), "Fixture must not contain symlinks")
        if item.is_dir():
            continue
        require(item.is_file() and item.stat().st_nlink == 1, "Unexpected fixture file")
        files[str(item.relative_to(root))] = hash_file(item)
    require("catalog-v1.cache" in files and all(name+"/active/receipt.json" in files for name in MODELS),
            "Missing signed catalog or model receipt")
    return sha256(json.dumps(files, sort_keys=True).encode()).hexdigest()


def validate_pins(project, lock):
    refs = [o for o in project["objects"].values() if o.get("isa") == "XCRemoteSwiftPackageReference"]
    require(not any(o.get("isa") == "XCLocalSwiftPackageReference" for o in project["objects"].values()),
            "Local dependency in release project")
    require(len(refs) == len(PACKAGES) and {o["repositoryURL"] for o in refs} == set(PACKAGES.values()),
            "Review new, missing or duplicate project dependencies")
    require(lock["version"] == 3 and re.fullmatch("[a-f0-9]{64}", lock["originHash"]), "Invalid lockfile")
    pins = {p["identity"]: p for p in lock["pins"]}
    require(pins.keys() == PACKAGES.keys() and len(pins) == len(lock["pins"]), "Unexpected lockfile inventory")
    for identity, url in PACKAGES.items():
        pin = pins[identity]
        require(pin["kind"] == "remoteSourceControl" and pin["location"] == url, "Wrong origin for "+identity)
        state = pin["state"]
        require(set(state) == {"revision", "version"} and re.fullmatch("[a-f0-9]{40}", state["revision"])
                and re.fullmatch(r"\d+\.\d+\.\d+", state["version"]), "Invalid pin for "+identity)
        req = next(o["requirement"] for o in refs if o["repositoryURL"] == url)
        version = state["version"]
        if req["kind"] == "exactVersion":
            require(version == req["version"], "Exact version mismatch for "+identity)
        else:
            require(identity != "miaicoreml" and req["kind"] == "upToNextMinorVersion",
                    "Unsupported dependency requirement for "+identity)
            a, b = (tuple(map(int, v.split("."))) for v in (version, req["minimumVersion"]))
            require(a[:2] == b[:2] and a >= b, "Version outside requirement for "+identity)
    return lock["pins"]


def pins_at(root):
    pbx = Path(root)/BUNDLE/"project.pbxproj"
    project = json.loads(subprocess.check_output(["plutil", "-convert", "json", "-o", "-", pbx]))
    return validate_pins(project, json.loads((root/LOCK).read_bytes()))


def public_tags(root, pins):
    require(not any(key.startswith(("GIT_CONFIG_", "SWIFTPM_MIRROR")) for key in os.environ),
            "Disable temporary repository redirection before public checks")
    for p in pins:
        url, state = p["location"], p["state"]
        tag = "refs/tags/v"+state["version"]
        require(git(root, "ls-remote", "--get-url", url) == url, "Git URL redirected for "+p["identity"])
        listing = git(root, "ls-remote", "--exit-code", url, tag, tag+"^{}")
        refs = {key: value for value, key in (line.split() for line in listing.splitlines())}
        require(refs.get(tag+"^{}", refs[tag]) == state["revision"], "Remote tag mismatch for "+p["identity"])


def package_repository(old, root, pin):
    """Check the local SwiftPM mirror and shared Git object store before using a checkout."""
    name = pin["location"].rsplit("/", 1)[1]
    repo = root/"checkouts"/name
    require(repo.resolve() == repo and repo.is_dir(), "Unsafe checkout path")
    cfg = repo/".git/config"
    storage = repo/".git/objects/info/alternates"
    for path in (cfg, storage):
        require(path.resolve() == path and path.is_file() and path.stat().st_nlink == 1, "Unsafe Git metadata")
    origin = Path(git(repo, "config", "--local", "--get", "remote.origin.url"))
    require(origin.parent == old/"repositories" and re.fullmatch(re.escape(name)+r"-[a-f0-9]+", origin.name),
            "External package mirror")
    mirror = root/"repositories"/origin.name
    require(mirror.resolve() == mirror and mirror.is_dir() and
            git(mirror, "config", "--local", "--get", "remote.origin.url") == pin["location"],
            "SwiftPM mirror origin mismatch")
    require(storage.read_text().splitlines() == [str(origin/"objects")], "Unexpected Git alternates")
    return repo, mirror, storage


def replace_metadata(path, value):
    # SwiftPM makes alternates read-only. Replace only the private copy, preserving its mode.
    with NamedTemporaryFile(dir=path.parent, delete=False) as handle:
        tmp = Path(handle.name)
        try:
            handle.write(value.encode())
            handle.flush()
            tmp.chmod(path.stat().st_mode & 0o777)
            tmp.replace(path)
        finally:
            tmp.unlink(missing_ok=True)


def retarget_private_packages(old, root, pins):
    """Only for newly created disposable copies, never an input package cache."""
    require(root != old and root.resolve() == root and root.is_dir(), "Use a private destination")
    state = root/"workspace-state.json"
    require(state.resolve() == state and state.is_file() and state.stat().st_nlink == 1, "Unsafe package metadata")
    changes = [package_repository(old, root, pin) for pin in pins]
    for repo, mirror, storage in changes:
        replace_metadata(storage, str(mirror/"objects")+"\n")
        git(repo, "config", "--local", "remote.origin.url", str(mirror))
    replace_metadata(state, state.read_text().replace(str(old)+"/", str(root)+"/"))


def verify_checkouts(packages, pins, sdk):
    require(packages.is_absolute() and packages.is_dir() and not packages.is_symlink(), "Use a clean package directory")
    workspace = json.loads((packages/"workspace-state.json").read_bytes())["object"]
    dependencies = {d["packageRef"]["identity"]: d for d in workspace["dependencies"]}
    require(set(dependencies) == {p["identity"] for p in pins} and len(workspace["dependencies"]) == len(pins),
            "Unexpected SwiftPM dependency")
    require({p.name for p in (packages/"checkouts").iterdir()} == {p["location"].split("/")[-1] for p in pins},
            "Unexpected checkout inventory")
    trees = {}
    for pin in pins:
        identity, state = pin["identity"], pin["state"]
        item = dependencies[identity]
        name = pin["location"].split("/")[-1]
        require(item["packageRef"]["location"] == pin["location"] and item["subpath"] == name
                and item["packageRef"]["kind"] == pin["kind"] and item["state"]["name"] == "sourceControlCheckout"
                and item["state"]["checkoutState"] == state, "SwiftPM state mismatch for "+identity)
        package, _, _ = package_repository(packages, packages, pin)
        require(package.resolve() == package and git(package, "rev-parse", "HEAD") == state["revision"],
                "Checkout mismatch for "+identity)
        clean(package)
        trees[identity] = git(package, "rev-parse", "HEAD^{tree}")
        if identity == "miaicoreml":
            clean(sdk)
            require(git(sdk, "rev-parse", "HEAD") == state["revision"]
                    and git(sdk, "rev-parse", "HEAD^{tree}") == trees[identity], "Use the SDK commit in Package.resolved")
    for artifact in workspace["artifacts"]:
        path = Path(artifact["path"]).resolve(strict=True)
        owner = artifact["packageRef"]["identity"]
        require(artifact["source"]["type"] == "local" and owner in dependencies
                and path.is_relative_to(packages/"checkouts"/dependencies[owner]["subpath"]),
                "Binary dependency outside the pinned source")
    return trees


def inventory(root, target="NakiTests"):
    """Cross-check the actual executed tests against source, including class extensions."""
    cases = set()
    for path in sorted((root/target).rglob("*.swift")):
        owner = None
        for line in path.read_text().splitlines():
            head = re.match(r"^(?:[\w@]+\s+)*(?:class|extension)\s+(\w+)", line)
            if head:
                owner = head[1]
            test = re.match(r"\s*(?:(?:@MainActor|nonisolated|final|public)\s+)*func (test\w+)\(\s*\)", line)
            if test:
                require(owner is not None and owner.endswith("Tests"), f"Unknown test class {path}")
                token = owner+"/"+test[1]
                require(token not in cases, "Duplicate test "+token)
                cases.add(token)
    require(cases, "Empty test target "+target)
    return sorted(cases)


def expand(cases, filters):
    if not filters:
        return cases
    selected = set()
    for selector in filters:
        rows = {row for row in cases if row == selector or row.startswith(selector+"/")}
        require(rows, "No such test "+selector)
        selected.update(rows)
    return sorted(selected)
