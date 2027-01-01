"""Track only test-owned preference domains. Preserve test plists outside the user profile."""
from contextlib import contextmanager, nullcontext
from threading import Lock
from hashlib import sha256
import json
import os
from pathlib import Path
import pwd
import re
import signal
import stat
import subprocess
import time
from uuid import UUID

from host_checks import require


# Older tests create and then tear down these non-random suites.
LEGACY = {"naki.tests.ui", "naki.tests.fullauto",
          "naki.test.sids.cancel", "naki.test.sids.backfill", "naki.test.sids.latest"}


def owned(domain):
    return domain in LEGACY or bool(re.fullmatch(
        r"naki\.tests?\.(?:[\w-]+\.)+[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}"
        r"|org\.naki\.miai\.qa\.t[0-9a-f]{32}\.Naki(?:Tests|UITests(?:\.xctrunner)?)?", domain))


def snapshot(folder):
    return {f.name: stamp(f) for f in folder.iterdir()
            if f.name.endswith(".plist") and f.name.startswith(("naki.test.", "naki.tests.", "org.naki.miai.qa."))}


def stamp(path):
    info = path.lstat()
    return info.st_dev, info.st_ino, info.st_mode, info.st_nlink, info.st_size, info.st_mtime_ns


def preserve(prefs, before, domains, backup):
    """Only move new, explicitly owned single-link files after complete preflight."""
    require(prefs.resolve() == prefs and prefs.is_dir(), "Unexpected preferences path")
    require(backup.parent.resolve() == backup.parent and not backup.is_symlink() and not backup.exists(),
            "Choose a new private receipt directory")
    require(backup.parent.stat().st_dev == prefs.stat().st_dev, "Test evidence must be on the same volume")
    current = snapshot(prefs)
    require(all(current.get(k) == v for k, v in before.items()), "A pre-existing test domain changed")
    items = {}
    for name in sorted(set(domains)):
        require(owned(name), "Non-test preference domain")
        path = prefs/(name+".plist")
        require(path.name not in before, "Existing test preferences must not be touched")
        if path.name not in current:
            continue
        st = current[path.name]
        require(stat.S_ISREG(st[2]) and st[3] == 1 and path.lstat().st_uid == os.getuid(),
                "Not a private regular file")
        items[path.name] = dict(stat=st, sha256=sha256(path.read_bytes()).hexdigest())
    if not items:
        return []
    moved = []
    backup.mkdir(mode=0o700)
    with (backup/"domains.json").open("x") as f:
        json.dump(items, f, indent=2)
    try:
        for name, item in items.items():
            a, b = prefs/name, backup/name
            require(stamp(a) == item["stat"] and sha256(a.read_bytes()).hexdigest() == item["sha256"],
                    "Concurrent domain change")
            old = signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGINT, signal.SIGTERM})
            try:
                require(not b.exists() and not b.is_symlink(), "Backup name already taken")
                a.rename(b)
                moved.append((a, b))
            finally:
                signal.pthread_sigmask(signal.SIG_SETMASK, old)
        require(all(sha256(b.read_bytes()).hexdigest() == items[b.name]["sha256"] for _, b in moved),
                "Backup verification failed")
    except BaseException:
        for a, b in reversed(moved):
            if not a.exists() and not a.is_symlink():
                b.rename(a)
        raise
    return sorted(items)


def no_test_key(service):
    require(re.fullmatch(r"org\.naki\.miai\.qa\.[a-f0-9]{32}", service), "Unsafe keychain service")
    command = ["/usr/bin/security", "find-generic-password", "-s", service, "-a", "api-key"]
    status = subprocess.run(command, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=10)
    require(status.returncode == 44, "Test key exists or test keychain unavailable")


def receipt_path(log, suffix):
    # Keep result JSON and machine-verifiable isolation receipts separate.
    store = log.parent/"receipts"
    store.mkdir(exist_ok=True, mode=0o700)
    require(store.resolve() == store.absolute(), "Unsafe receipt directory")
    return store/(log.stem+suffix)


def profile():
    return Path(pwd.getpwuid(os.getuid()).pw_dir)/"Library/Preferences"


_active = None


def lock_path():
    # TMPDIR is per invocation. These legacy suites are shared across checkouts.
    parent = Path(subprocess.check_output(["/usr/bin/getconf", "DARWIN_USER_TEMP_DIR"], text=True,
                                          timeout=5).strip()).resolve(strict=True)
    require(parent.is_dir() and parent.stat().st_uid == os.getuid(), "Missing private user temporary directory")
    return parent/"org.naki.miai.qa.xctest.lock"


@contextmanager
def exclusive(path):
    """Any pre-existing lock, including an interrupted third-party run, must be left alone."""
    old = signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGINT, signal.SIGTERM})
    owner = None
    try:
        path.mkdir(mode=0o700)
        owner = stamp(path)[:2]
        signal.pthread_sigmask(signal.SIG_SETMASK, old)
        yield
    finally:
        signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGINT, signal.SIGTERM})
        try:
            if owner is not None:
                require(stamp(path)[:2] == owner, "Exclusive test lock replaced")
                path.rmdir()
        finally:
            signal.pthread_sigmask(signal.SIG_SETMASK, old)


@contextmanager
def batch(out):
    # The mutation engine owns signals only between setup and its final
    # baseline. Before/after it, a default SIGTERM would bypass lock cleanup.
    def stop(number, _):
        raise SystemExit(128 + number)

    previous = signal.getsignal(signal.SIGTERM)
    if previous == signal.SIG_DFL:
        signal.signal(signal.SIGTERM, stop)
    try:
        with exclusive(lock_path()), settle(out):
            yield
    finally:
        if previous == signal.SIG_DFL:
            signal.signal(signal.SIGTERM, previous)


@contextmanager
def settle(out):
    """Recheck cfprefsd once per exclusive test batch, even on failure or interruption."""
    global _active
    require(_active is None, "Nested host test batches are unsupported")
    prefs = profile()
    before = snapshot(prefs)
    tracked = _active = set()
    try:
        yield
    finally:
        _active = None
        if tracked:
            # Do not trust a path or list of domains from an old evidence directory.
            blocked = signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGINT, signal.SIGTERM})
            try:
                time.sleep(10)
                archived = preserve(prefs, before, tracked, out/"delayed-preferences")
                time.sleep(1)
                after = snapshot(prefs)
                require(all(after.get(k) == v for k, v in before.items()) and
                        not any(n+".plist" in after for n in tracked), "Test preference cleanup incomplete")
                with (out/"settled.json").open("x") as f:
                    json.dump(dict(tracked=sorted(tracked), archived=archived), f, indent=2)
            finally:
                signal.pthread_sigmask(signal.SIG_SETMASK, blocked)


class ConcurrentDomains:
    """Only the two-host benchmark registers domains with a shared starting snapshot."""
    def __init__(self, before):
        self.lock = Lock()
        self.original = dict(before)
        self.owners = {}

    def reserve(self, current, owner, domains):
        require(all(current.get(k) == v for k, v in self.original.items()), "Initial preferences changed")
        for name in domains:
            require(owned(name) and name not in LEGACY and name+".plist" not in self.original
                    and self.owners.get(name,owner) == owner, "Unexpected or shared test domain")
        for path in current.keys()-self.original.keys():
            name = path.removesuffix(".plist")
            require(name in self.owners and self.owners[name] != owner, "Unexpected preference outside peer")
        self.owners.update(dict.fromkeys(domains, owner))
        return dict(self.original)


@contextmanager
def host_run(setup, params, log):
    """Refuse pre-existing domains before Xcode, including after signals and failures."""
    prefs = profile()
    cohort = setup.get("cohort")
    mutex = cohort.lock if cohort is not None else nullcontext()
    token = str(UUID(params["NAKI_TEST_RUN_ID"])).upper()
    service = params["NAKI_UI_TEST_KEYCHAIN_SERVICE"]
    config = setup["config"].read_text()
    bundle = re.search(r"PRODUCT_BUNDLE_IDENTIFIER = (org\.naki\.miai\.qa\.t[0-9a-f]{32})\.\$\(TARGET_NAME:rfc1034identifier\)", config)
    require(bundle is not None, "Missing private app identifier")
    domains = {"naki.tests.host."+token, "naki.tests.ui."+token}
    domains.update(bundle[1]+suffix for suffix in (".Naki", ".NakiTests", ".NakiUITests", ".NakiUITests.xctrunner"))
    with mutex:
        before = snapshot(prefs)
        require(not any(name+".plist" in before for name in domains | LEGACY), "Reserved test domain already exists")
        if cohort is not None:
            before = cohort.reserve(before, setup["config"], domains)
    journal = setup["home"]/("domains-"+token)
    journal.mkdir(mode=0o700)
    no_test_key(service)
    try:
        yield
    finally:
        # cfprefsd may still be completing a test process's last writes.
        time.sleep(0.3)
        try:
            with mutex:
                extra = {f.name for f in journal.iterdir()}
                if cohort is not None:
                    require(extra <= domains, "The parallel probes must use only their private defaults")
                domains.update(extra)
                if _active is not None:
                    _active.update(domains)
                names = preserve(prefs, before, domains, log.with_suffix(".preferences"))
                require(not any((prefs/name).exists() for name in names), "Test preferences reappeared")
        finally:
            no_test_key(service)
        with receipt_path(log, ".clean.json").open("x") as audit:
            json.dump(dict(testKeyAbsent=True, tracked=sorted(domains), archived=names), audit, indent=2)
