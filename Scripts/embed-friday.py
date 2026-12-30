#!/usr/bin/env python3
"""Build-time validation for an existing, operator-verified private deployment."""
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys


def checked(path):
    p = Path(path).absolute()
    if p.resolve() != p or not p.is_file():
        raise ValueError("Expected a regular file without symlinks")
    return p


def embed(app, profile, transport):
    app = Path(app).resolve(strict=True)
    root = Path(__file__).resolve().parents[1]
    if not app.is_relative_to(root / ".build") or app.name != "MacEventHub.app":
        raise ValueError("Use Scripts/build.sh private")
    if not app.parent.name.startswith("stage."):
        raise ValueError("Can only add resources before signing")
    profile, transport = checked(profile), checked(transport)
    if any(x.is_relative_to(root) for x in (profile, transport)):
        raise ValueError("Keep private assets outside the source tree")
    if profile.stat().st_size > 1024:
        raise ValueError("Unexpected private profile")
    pins = json.loads(profile.read_bytes())
    fields = {"accountDigest", "workerDigest", "hookDigest", "verifierDigest"}
    if not isinstance(pins, dict) or set(pins) != fields or not all(
        isinstance(p, str) and re.fullmatch("[0-9a-f]{64}", p) for p in pins.values()
    ):
        raise ValueError("Only the four expected SHA-256 digests are accepted")
    dest = app / "Contents/MacOS/dot-tunnel"
    shutil.copyfile(transport, dest)
    dest.chmod(0o700)
    if hashlib.sha256(dest.read_bytes()).hexdigest() != pins["workerDigest"]:
        raise ValueError("Unrecognized transport")
    subprocess.run(["/usr/bin/codesign","--verify","--strict",str(dest)],check=True)
    folder = app / "Contents/Resources"
    (folder / "FridayProfile.json").write_text(json.dumps(pins, sort_keys=True))
    modules = folder / "Friday"
    modules.mkdir()
    for line in (root / "Scripts/source-files.txt").read_text().splitlines():
        if re.fullmatch(r"Resources/Friday/[a-z_]+\.py", line):
            shutil.copyfile(checked(root / line), modules / Path(line).name)
    if not (modules / "service.py").is_file():
        raise ValueError("Missing Friday runtime")


if __name__ == "__main__":
    embed(*sys.argv[1:])

