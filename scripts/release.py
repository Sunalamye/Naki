#!/usr/bin/env python3
"""Package, verify or publish an already versioned, tested Naki commit."""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from tempfile import TemporaryDirectory

import acceptance
import distribution as dist
import miai_mutations as m
import qa
from host_checks import clean, git, hash_file, require

REPO = "Sunalamye/Naki"
ROOT = m.ROOT
LINT = ROOT/".claude/skills/release-notes/scripts/lint-notes.py"


def capture(*cmd, timeout=90):
    m.engine.check_cancelled()
    return subprocess.check_output(cmd, cwd=ROOT, timeout=timeout, text=True).strip()


def gh(*args, timeout=90):
    return capture("gh", "release", *args, "--repo", REPO, timeout=timeout)


def check_assets(info, version, hashes, notes):
    require(info["name"] == "Naki v"+version and info["tagName"] == "v"+version and
            not info["isPrerelease"] and info["body"].strip() == notes.strip(), "Wrong release description")
    assets = {a["name"]: a for a in info["assets"]}
    require(set(assets) == set(hashes) == set(dist.NAMES) and len(assets) == len(info["assets"]),
            "Wrong GitHub assets")
    for name, digest in hashes.items():
        a = assets[name]
        require(a["state"] == "uploaded" and a["digest"] == "sha256:"+digest and a["size"] > 0,
                "Unverified GitHub asset "+name)


def fetch_info(tag):
    return json.loads(gh("view", tag, "--json", "name,tagName,url,isDraft,isPrerelease,assets,body"))


def ref_info():
    lines = git(ROOT, "ls-remote", "origin", "refs/heads/main", "refs/tags/v*").splitlines()
    return {ref: value for value, ref in (s.split() for s in lines)}


def release_target(version, sha):
    """Only fast-forward the public main branch and create a previously unused tag."""
    tag = "v"+version
    require(git(ROOT, "branch", "--show-current") == "main", "Publish from main")
    allowed = {f"git@github.com:{REPO}.git", f"https://github.com/{REPO}.git", f"https://github.com/{REPO}"}
    for mode in ([], ["--push"]):
        require(git(ROOT, "remote", "get-url", *mode, "--all", "origin") in allowed, "Wrong origin")
    user = json.loads(capture("gh", "api", "user", "--jq", "{id:.id,login:.login}"))
    require(user["login"] == REPO.split("/")[0], "Wrong publishing account")
    refs = ref_info()
    old = refs["refs/heads/main"]
    git(ROOT, "merge-base", "--is-ancestor", old, sha)
    ref = "refs/tags/"+tag
    current = refs.get(ref+"^{}", refs.get(ref))
    require(current is None or (current == sha and old == sha), "Refusing to change a published tag")
    previous = [key.removeprefix("refs/tags/") for key in refs
                if re.fullmatch(r"refs/tags/v\d+\.\d+\.\d+", key) and key != ref]
    prev = max(previous, key=lambda s: tuple(map(int, s[1:].split("."))))
    require(tuple(map(int, version.split("."))) > tuple(map(int, prev[1:].split("."))), "Release order mismatch")
    prev_ref = "refs/tags/"+prev
    base = refs.get(prev_ref+"^{}", refs[prev_ref])
    require(git(ROOT, "rev-parse", prev_ref+"^{commit}") == base, "Previous tag differs")
    git(ROOT, "merge-base", "--is-ancestor", base, sha)
    emails = git(ROOT, "log", "--format=%ae%n%ce", base+".."+sha).splitlines()
    require(emails and all(e.endswith("@users.noreply.github.com") for e in emails),
            "Review commit identity before publication")
    return prev, current, f"{user['id']}+{user['login']}@users.noreply.github.com"


def check_downloads(text):
    table = text.partition("## 下載\n")[2].partition("## 完整變更")[0]
    rows = [row.split("|") for row in table.splitlines() if row.startswith("|")][2:]
    files = []
    for cells in rows:
        require(len(cells) == 5, "Use the three-column download table")
        names = re.findall(r"[\w-]+\.\w+", cells[2])
        require(names, "Missing release filename")
        for name in names:
            platform = "ios" if name.endswith(".ipa") else "mac"
            minimum = dist.PLATFORMS[platform][-1].removesuffix(".0")
            label = ("iOS" if platform == "ios" else "macOS")+" "+minimum+"+"
            require(label in cells[1], f"Expected {label} for {name}")
            files.append(name)
    require(sorted(files) == sorted(dist.NAMES), "Release notes must list each delivered file once")


def lint_notes(version, prev, file):
    """Check adjacent tags without leaving a local tag if the release text fails."""
    text = file.read_text()
    require(text.strip().endswith(f"https://github.com/{REPO}/compare/{prev}...v{version}"),
            "Use the previous public tag in the comparison link")
    with TemporaryDirectory(prefix="naki-notes-") as tmp:
        # The linter reads tags from the repository containing itself.
        root = Path(tmp)/"Naki"
        capture("git", "clone", "--quiet", "--no-checkout", "--local", str(ROOT), str(root))
        script = root/"lint-notes.py"
        script.write_bytes(LINT.read_bytes())
        if not git(root, "tag", "-l", "v"+version):
            git(root, "-c", "tag.gpgSign=false", "tag", "v"+version, "HEAD")
        try:
            capture(sys.executable, "-B", script, file)
        except subprocess.CalledProcessError as error:
            raise ValueError(error.output.strip() or "Invalid release notes") from error
    check_downloads(text)
    return text


def check_published(tag, version, assets, notes):
    info = fetch_info(tag)
    check_assets(info, version, assets, notes)
    require(not info["isDraft"] and info["url"] == f"https://github.com/{REPO}/releases/tag/{tag}" and
            gh("view", "--json", "tagName", "--jq", ".tagName") == tag, "Not the public latest release")
    with TemporaryDirectory(prefix="naki-public-") as folder:
        for name, digest in assets.items():
            path = Path(folder)/name
            url = f"https://github.com/{REPO}/releases/download/{tag}/{name}"
            response = capture("curl", "-qfsSL", "--proto", "=https", "--proto-redir", "=https",
                               "--max-time", "240", "--retry", "3", "--output", path, "--write-out",
                               "%{http_code} %{num_redirects}", url, timeout=1020)
            status, hops = response.split()
            require(status == "200" and int(hops) > 0 and hash_file(path) == digest, "Download mismatch "+name)
    print("Verified public release", info["url"])


def publish(version, sha, out, file, confirm):
    prev, current, email = release_target(version, sha)
    text = lint_notes(version, prev, file)
    tag = "v"+version
    names = [out/"artifacts"/name for name in dist.NAMES]
    assets = {name.name: hash_file(name) for name in names}
    submitted = acceptance.read(out/"package.json")
    require(submitted["artifacts"] == assets and submitted["source"]["app"]["commit"] == sha, "Assets changed")
    if not confirm:
        require(input(f"Publish {tag} at {sha} to {REPO}? [y/N] ").lower() == "y", "Publication cancelled")
    clean(ROOT)
    require(git(ROOT, "rev-parse", "HEAD") == sha, "Commit changed during review")
    m.engine.check_cancelled()
    if current is None:
        if not git(ROOT, "tag", "-l", tag):
            # Scope the identity to this tag. Leave global and repository defaults intact.
            git(ROOT, "-c", "user.name=Sunalamye", "-c", "user.email="+email,
                "tag", "-a", tag, "-m", "Naki "+tag, sha)
        ref = "refs/tags/"+tag
        require(git(ROOT, "rev-parse", ref+"^{commit}") == sha and
                git(ROOT, "for-each-ref", "--format=%(taggeremail)", ref) == "<"+email+">",
                "Review the existing local tag")
        capture("git", "push", "--atomic", "origin", sha+":refs/heads/main", ref+":"+ref, timeout=300)
        refs = ref_info()
        require(refs.get(ref+"^{}") == refs.get("refs/heads/main") == sha, "Public refs differ")
    releases = json.loads(gh("list", "--limit", "100", "--json", "tagName"))
    if tag not in {r["tagName"] for r in releases}:
        gh("create", tag, "--verify-tag", "--draft", "--title", "Naki "+tag, "--notes", text, *names, timeout=1200)
    info = fetch_info(tag)
    check_assets(info, version, assets, text)
    if info["isDraft"]:
        gh("edit", tag, "--draft=false", "--latest")
    check_published(tag, version, assets, text)


def prepare(version, proof, out, inputs):
    out.mkdir(mode=0o700, exist_ok=False, parents=True)
    package = dist.package(version, out)
    require(package["trees"] == inputs["trees"] and package["lock"] == inputs["lock"] and
            acceptance.inputs(proof, check_remote=False) == inputs, "Changed build inputs")
    m.engine.check_cancelled()
    qa.record(out/"package.json", dict(version=version, source=inputs["source"], **package))
    print("Packaged", out/"artifacts", package["artifacts"])


def verify(version, proof, out, inputs):
    data = acceptance.read(out/"package.json")
    require(data["version"] == version and all(data[k] == value for k, value in inputs.items()),
            "Wrong package version or inputs")
    files = out/"artifacts"
    require(not files.is_symlink() and {p.name for p in files.iterdir()} == set(dist.NAMES), "Unexpected assets")
    for platform, phase in (("mac", "BUILD"), ("ios", "ARCHIVE")):
        raw = acceptance.validate_run(data["logs"][platform], out/(platform+".log"))
        require(f"** {phase} SUCCEEDED **" in raw, "Incomplete build log")
    require({name: hash_file(files/name) for name in dist.NAMES} == data["artifacts"], "Changed assets")
    with TemporaryDirectory(prefix="naki-assets-") as tmp:
        require(dist.read_archives(files, version, Path(tmp)) == data["apps"], "Unverified application")
    report = acceptance.full(proof, inputs)
    require(acceptance.inputs(proof, check_remote=False) == inputs, "Changed verification inputs")
    print("Verified", version, inputs["source"]["app"]["commit"], "combined report SHA-256", report)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("version")
    action = parser.add_mutually_exclusive_group(required=True)
    for option in ("prepare", "verify", "publish"):
        action.add_argument("--"+option, action="store_true")
    parser.add_argument("--evidence", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--notes-file", type=Path)
    parser.add_argument("--yes", action="store_true", help="skip the terminal confirmation for an authorized publication")
    args = parser.parse_args()
    qa.safe_environment()
    dist.check_version(ROOT, args.version)
    require(not args.publish or args.notes_file, "Publishing requires a release notes file")
    proof = args.evidence.resolve(strict=True)
    out = args.out.resolve()
    require(not any(p.is_relative_to(r) for p in (proof, out) for r in (ROOT, m.SDK)),
            "Keep evidence and packages outside both repositories")
    with m.engine.interruption_guard():
        inputs = acceptance.inputs(proof)
        if args.prepare:
            prepare(args.version, proof, out, inputs)
        else:
            verify(args.version, proof, out, inputs)
            if args.publish:
                publish(args.version, inputs["source"]["app"]["commit"], out,
                        args.notes_file.resolve(strict=True), args.yes)


if __name__ == "__main__":
    os.umask(0o077)
    main()
