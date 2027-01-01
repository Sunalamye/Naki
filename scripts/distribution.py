"""Create and inspect a macOS disk image, zip and device archive in private directories."""
from contextlib import contextmanager
from hashlib import sha256
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
from tempfile import TemporaryDirectory
import zipfile

import miai_mutations as m
from host_checks import BUNDLE, LOCK, hash_file, require

NAMES = ("Naki.dmg", "Naki.zip", "Naki-M.ipa")
PLATFORMS = {
    "mac": ("Naki", "org.39c154f25912233a.akagi", "macosx", "LSMinimumSystemVersion", "26.0"),
    "ios": ("Naki-M", "org.39c154f25912233am.Naki-M", "iphoneos", "MinimumOSVersion", "17.0"),
}


def check_version(root, version):
    require(re.fullmatch(r"(?:0|[1-9]\d*)(?:\.(?:0|[1-9]\d*)){2}", version), "Expected X.Y.Z without v")
    project = (root/BUNDLE/"project.pbxproj").read_text()
    numbers = re.findall(r"^\s*MARKETING_VERSION = ([^;]+);", project, re.M)
    require(len(numbers) >= 4 and set(numbers) == {version}, "Bump all configurations before freezing the candidate")
    require("badge/version-"+version+"-green" in (root/"README.md").read_text() and
            re.search(r"^\| App version \| "+re.escape(version)+r"(?=[^.\d])", (root/"CLAUDE.md").read_text(), re.M),
            "Version documentation does not match the project")


def output(*cmd, allow_error=False):
    run = subprocess.run(cmd, capture_output=True, timeout=180)
    text = (run.stdout + run.stderr).decode(errors="replace")
    if not allow_error:
        require(run.returncode == 0, f"{cmd[0]} failed ({run.returncode}): {text[-320:]}")
    return run.returncode, text


def check_production_binary(binary):
    content = binary.read_bytes()
    require(not any(key in content for key in (b"PROBE_MUTANT", b"PROBE_ACTIVE ", b"PROBE_RUN ", b"PROBE_TIME", b"CLOCK_TRACE ")),
            "Test-only mutation or clock code linked into the app")


def check_payload_path(relative):
    path = Path(relative.casefold())
    require(path.suffix not in {".aar", ".env", ".p8", ".p12", ".pem", ".xctest", ".xctestrun", ".xcresult",
                                ".profraw", ".profdata"}
            and path.name not in {".env", "catalog-v1.cache", "v1.sig", "catalog.json", "network.mlmodelc", "recipes.json"}
            and path.parts[-2:] != ("catalog", "v1.json") and not path.name.endswith(".debug.dylib"),
            "Unexpected model, credential or test content in "+relative)


def app_manifest(app, platform, version):
    name, bundle, sdk, key, minimum = PLATFORMS[platform]
    mac = platform == "mac"
    require(app.name == name+".app" and app.is_dir() and not app.is_symlink(), "Unexpected app")
    contents = app/"Contents" if mac else app
    info = plistlib.loads((contents/"Info.plist").read_bytes())
    for k, expected in (("CFBundleIdentifier", bundle), ("CFBundleShortVersionString", version),
                        ("CFBundleExecutable", name), ("DTPlatformName", sdk), (key, minimum)):
        require(info.get(k) == expected, f"{name} {k} expected {expected}, got {info.get(k)}")
    binary = (contents/"MacOS" if mac else contents)/name
    require(os.access(binary, os.X_OK), "Missing app executable")
    check_production_binary(binary)
    archs = output("lipo", "-archs", binary)[1].split()
    require("arm64" in archs, "Not an Apple Silicon/device build")
    status, signing = output("codesign", "-dv", "--verbose=4", app, allow_error=True)
    if mac:
        require(status == 0 and "Signature=adhoc" in signing, "Expected ad-hoc signing")
        output("codesign", "--verify", "--deep", "--strict", app)
    else:
        require(status == 1 and not (app/"embedded.mobileprovision").exists() and
                not (app/"_CodeSignature").exists() and "LC_CODE_SIGNATURE" not in output("otool", "-l", binary)[1],
                "Expected an unsigned iOS archive")
    # The built-in Akagi and Mortal models come from the verified MortalSwift checkout.
    # The separate Miai distribution must never enter the application archive.
    pinned = Path(os.environ["NAKI_QA_PACKAGES"])/"checkouts/MortalSwift/Sources"
    resources = "Contents/Resources/" if mac else ""
    builtin = {
        resources+"MortalSwift_AkagiSanma.bundle/"+resources+"akagi3p.safetensors":
            pinned/"AkagiSanma/Resources/akagi3p.safetensors",
        resources+"MortalSwift_MortalSwift.bundle/"+resources+"mortal.mlmodelc/weights/weight.bin":
            pinned/"MortalSwift/Resources/mortal.mlmodelc/weights/weight.bin",
    }
    files = {}
    for item in app.rglob("*"):
        relative = item.relative_to(app).as_posix()
        if item.suffix.lower() in {".safetensors", ".mlmodelc"}:
            require(relative in builtin or relative+"/weights/weight.bin" in builtin, "Unexpected model "+relative)
        check_payload_path(relative)
        if item.is_symlink():
            require(item.resolve(strict=True).is_relative_to(app.resolve()), "Link outside application")
            files[relative] = ["link", os.readlink(item)]
        elif item.is_file():
            files[relative] = ["file", hash_file(item), bool(item.stat().st_mode & 0o111)]
        else:
            require(item.is_dir(), "Unknown file type in app")
    for item, source in builtin.items():
        require(item in files and files[item][:2] == ["file", hash_file(source)], "Missing or changed "+item)
    digest = sha256(json.dumps(files, sort_keys=True).encode()).hexdigest()
    return dict(version=version, build=info["CFBundleVersion"], bundle=bundle, minimum=minimum, archs=archs,
                signature="adhoc" if mac else "unsigned", binarySHA256=hash_file(binary), filesSHA256=digest)


@contextmanager
def mount(image, point):
    output("hdiutil", "verify", image)
    point.mkdir()
    try:
        # Handle a signal after a successful attach but before the first read.
        output("hdiutil", "attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", point, image)
        require(os.path.ismount(point), "Disk image did not mount")
        m.engine.check_cancelled()
        yield
    finally:
        if os.path.ismount(point):
            output("hdiutil", "detach", point)
            require(not os.path.ismount(point), "Could not detach private disk image")


def read_archives(artifacts, version, scratch):
    for name in NAMES:
        path = artifacts/name
        require(path.is_file() and not path.is_symlink(), "Missing release asset "+name)
    for name, prefix in (("Naki.zip", "Naki.app/"), ("Naki-M.ipa", "Payload/Naki-M.app/")):
        archive = artifacts/name
        with zipfile.ZipFile(archive) as source:
            paths = source.namelist()
            require(paths and len(paths) == len(set(paths)) and
                    all((p.startswith(prefix) and ".." not in Path(p).parts) or
                        (p == "Payload/" and name.endswith(".ipa")) for p in paths),
                    "Unrecognized archive paths")
            require(source.testzip() is None, "CRC error")
        output("ditto", "-x", "-k", archive, scratch/name)
    mac = app_manifest(scratch/"Naki.zip/Naki.app", "mac", version)
    ios = app_manifest(scratch/"Naki-M.ipa/Payload/Naki-M.app", "ios", version)
    point = scratch/"volume"
    with mount(artifacts/"Naki.dmg", point):
        require((point/"Applications").is_symlink() and os.readlink(point/"Applications") == "/Applications",
                "Missing Applications link")
        require(app_manifest(point/"Naki.app", "mac", version) == mac, "DMG and ZIP applications differ")
    return {"mac": mac, "ios": ios}


def make_archives(mac, ios, artifacts, scratch):
    volume = scratch/"dmg"
    payload = scratch/"Payload"
    volume.mkdir()
    payload.mkdir()
    output("ditto", "--norsrc", mac, volume/mac.name)
    (volume/"Applications").symlink_to("/Applications")
    output("ditto", "--norsrc", ios, payload/ios.name)
    m.engine.check_cancelled()
    output("ditto", "-c", "-k", "--norsrc", "--keepParent", mac, artifacts/"Naki.zip")
    output("ditto", "-c", "-k", "--norsrc", "--keepParent", payload, artifacts/"Naki-M.ipa")
    output("hdiutil", "create", "-volname", "Naki", "-srcfolder", volume, "-format", "UDZO", artifacts/"Naki.dmg")


def package(version, out):
    with TemporaryDirectory(prefix="naki-build-", dir=out) as temp:
        path = Path(temp)
        root = path/"Naki"
        root.mkdir()
        setup = m.prepare(root)
        env = dict(os.environ, HOME=str(setup["resolver"]), CFFIXED_USER_HOME=str(setup["resolver"]),
                   TMPDIR=str(setup["resolver"]))
        mac, ios = path/"mac", path/"ios"
        archive = path/"Naki-M.xcarchive"
        builds = {
            "mac": ["build", "-scheme", "Naki", "-destination", "platform=macOS,arch=arm64",
                    "-derivedDataPath", mac, "CODE_SIGN_IDENTITY=-", "CODE_SIGNING_REQUIRED=NO"],
            "ios": ["archive", "-scheme", "Naki-M", "-destination", "generic/platform=iOS",
                    "-archivePath", archive, "-derivedDataPath", ios, "CODE_SIGN_IDENTITY=",
                    "CODE_SIGNING_REQUIRED=NO", "CODE_SIGNING_ALLOWED=NO"],
        }
        logs = {}
        for platform, flags in builds.items():
            cmd = ["xcodebuild", *flags, "-configuration", "Release", "-project", BUNDLE,
                   "-clonedSourcePackagesDirPath", setup["packages"], "-disablePackageRepositoryCache",
                   "-skipPackageUpdates", "-disableAutomaticPackageResolution", "-onlyUsePackageVersionsFromResolvedFile",
                   "-scmProvider", "system", "-jobs", "4", "COMPILER_INDEX_STORE_ENABLE=NO"]
            run, text = m.engine._process(cmd, root, out/(platform+".log"), 1800, env)
            marker = "** BUILD SUCCEEDED **" if platform == "mac" else "** ARCHIVE SUCCEEDED **"
            require(run["code"] == 0 and marker in text, platform+" build failed")
            logs[platform] = run
            m.verify_inputs(root, setup, deep=True)
        mac_app = mac/"Build/Products/Release/Naki.app"
        ios_app = archive/"Products/Applications/Naki-M.app"
        expected = dict(mac=app_manifest(mac_app, "mac", version), ios=app_manifest(ios_app, "ios", version))
        files = path/"artifacts"
        files.mkdir()
        make_archives(mac_app, ios_app, files, path)
        require(read_archives(files, version, path) == expected, "App changed during archive creation")
        hashes = {name: hash_file(files/name) for name in NAMES}
        m.engine.check_cancelled()
        dest = out/"artifacts"
        require(not dest.exists() and not dest.is_symlink(), "Existing distribution")
        files.rename(dest)
        return dict(artifacts=hashes, apps=expected, logs=logs, trees=setup["trees"], lock=hash_file(root/LOCK))
