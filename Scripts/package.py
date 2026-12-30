#!/usr/bin/env python3
"""Export a reviewed source tree, then test and build only that tree on macOS."""
import argparse
import hashlib
from pathlib import Path
import platform
import plistlib
import re
import subprocess
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parent.parent
# The public project name is independent of the installed app and its bundle ID.
NAME = "EventRelay"


def run(*args, cwd):
    subprocess.run([str(a) for a in args], check=True, cwd=cwd)


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def sources():
    # Explicit manifest. Never copy user settings, home files, development logs
    # or the working tree wholesale. Review the list before making a release.
    manifest = ROOT / "Scripts/source-files.txt"
    entries = manifest.read_text(encoding="utf-8").splitlines()
    if len(entries) != len(set(entries)) or "Scripts/source-files.txt" not in entries:
        raise ValueError("Invalid source manifest")
    members = []
    for item in entries:
        p = ROOT / item
        if (not item or p != p.resolve() or not p.is_relative_to(ROOT)
                or p.is_symlink() or not p.is_file() or item.startswith(".build/")
                or p.stat().st_size > 2_500_000):
            raise ValueError(f"Unexpected file {item!r}")
        members.append(p)
    for folder in ("Sources", "Tests"):
        if any(p not in members for p in (ROOT / folder).rglob("*.swift")):
            raise ValueError("Review new Swift files and update Scripts/source-files.txt")
    for folder in ("Resources/Friday","Tests/Friday","Components"):
        for path in (ROOT / folder).rglob("*"):
            if path.suffix in {".py",".swift",".plist"} and path not in members:
                raise ValueError("Update the component source manifest")
    prototype = (ROOT / "Components/hook_template.py").read_text()
    if not all((field+"='UNCONFIGURED'") in prototype.splitlines() for field in ("SOURCE","SIGNER")):
        raise ValueError("Refusing to package a configured phone approval hook")
    return members


def package(out):
    out = out.resolve()
    with open(ROOT / "Resources/Info.plist", "rb") as info:
        version = plistlib.load(info)["CFBundleShortVersionString"]
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        raise ValueError("Invalid bundle version")
    prefix = f"{NAME}-{version}"
    names = (f"{prefix}-source.zip", f"{prefix}-macOS-{platform.machine()}.zip", "SHA256SUMS.txt")
    if any((out / name).exists() for name in names):
        raise FileExistsError("Use a fresh output directory")
    with tempfile.TemporaryDirectory(prefix="Mac Event Hub ") as directory:
        base = Path(directory).resolve()
        folder = base / NAME
        source, binary, checks = (base / name for name in names)
        files = sources()
        with zipfile.ZipFile(source, "x", compression=zipfile.ZIP_DEFLATED) as archive:
            for p in files:
                archive.write(p, NAME + "/" + p.relative_to(ROOT).as_posix())
        run("/usr/bin/ditto", "-x", "-k", source, base, cwd=base)
        if any(sha256(folder / p.relative_to(ROOT)) != sha256(p) for p in files):
            raise ValueError("Source archive mismatch")
        print(f"Verified {len(files)} source files. Testing clean extract.", flush=True)
        run("./Scripts/test.sh", cwd=folder)
        run("./Scripts/test-friday.sh", cwd=folder)
        run("./Scripts/test-verifier.sh", cwd=folder)
        run("./Scripts/build.sh", "release", cwd=folder)
        app = folder / ".build/MacEventHub.app"
        if any((app / name).exists() for name in ("Contents/Resources/FridayProfile.json",
                "Contents/MacOS/dot-tunnel","Contents/Resources/Friday")):
            raise ValueError("Private runtime may not be included in the portable application")
        run("/usr/bin/ditto", "-c", "-k", "--norsrc", "--noextattr", "--keepParent", app, binary, cwd=base)
        unpack = base / "binary"
        run("/usr/bin/ditto", "-x", "-k", binary, unpack, cwd=base)
        run("/usr/bin/codesign", "--verify", "--deep", "--strict", unpack / app.name, cwd=base)
        checks.write_text("".join(f"{sha256(p)}  {p.name}\n" for p in (source, binary)), encoding="ascii")
        out.mkdir(exist_ok=True, parents=True)
        for p in (source, binary, checks):
            with (out / p.name).open("xb") as f:
                f.write(p.read_bytes())
        run("/usr/bin/shasum", "-a", "256", "-c", checks.name, cwd=out)
        print(out)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path, help="directory for two archives and SHA256SUMS.txt")
    package(parser.parse_args().destination)

