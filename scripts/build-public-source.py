#!/usr/bin/env python3
"""Create a deterministic, allowlisted source archive without Git history."""

import argparse
import gzip
import hashlib
import io
import os
from pathlib import Path
import re
import stat
import tarfile
import tempfile


ROOT = Path(__file__).resolve().parents[1]
FILES = (
    ".gitattributes",
    ".github/workflows/smoke.yml",
    ".gitignore",
    ".pre-commit-config.yaml",
    "CONTRIBUTING.md",
    "LICENSE",
    "README.md",
    "RELEASING.md",
    "SECURITY.md",
    "assets/hats-add.png",
    "hats",
    "install.sh",
    "requirements-dev.txt",
    "rotation/config.yaml",
    "rotation/decision.py",
    "rotation/emit_event.py",
    "rotation/events.schema.json",
    "rotation/pool_status.py",
    "rotation/test_decision.py",
    "scripts/build-public-source.py",
    "scripts/cursus-headless-adapter.py",
    "scripts/hats-e2e-probe",
    "scripts/hats-fleet-symmetry-check",
    "share/codex/codex_tools_translator.py",
    "share/kimi-cli/wake_drain.sh",
    "tests/smoke.sh",
    "tests/test_add_wizard.py",
    "tests/test_kimi_permission_defaults.py",
    "tests/test_public_safety.py",
)
TAILNET_HOST = re.compile(rb"[A-Za-z0-9-]+\.tail[A-Za-z0-9-]+\.ts\.net")
HOME_PATH = re.compile(rb"/(?:home|Users)/([A-Za-z0-9_-]+)(?=[/'\" \t\b]|$)")
EXAMPLE_HOME_NAMES = {b"example", b"user", b"runner", b"test"}


def source_files():
    for relative in FILES:
        path = ROOT / relative
        mode = path.lstat().st_mode
        if not stat.S_ISREG(mode) or ROOT not in path.resolve().parents:
            raise ValueError(f"{relative} must be a regular file inside the source checkout.")
        content = path.read_bytes()
        if TAILNET_HOST.search(content):
            raise ValueError(f"{relative} contains a private network hostname.")
        if any(match[1] not in EXAMPLE_HOME_NAMES for match in HOME_PATH.finditer(content)):
            raise ValueError(f"{relative} contains a user-specific home path.")
        yield relative, content, (0o755 if mode & 0o111 else 0o644)


def build_file(destination):
    files = list(source_files())
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=destination.parent, delete=False) as staging:
        path = Path(staging.name)
        try:
            with gzip.GzipFile(filename="", mode="wb", fileobj=staging, mtime=0) as stream:
                with tarfile.open(fileobj=stream, mode="w") as archive:
                    for name, content, mode in files:
                        info = tarfile.TarInfo(f"hats/{name}")
                        info.mode = mode
                        info.size = len(content)
                        archive.addfile(info, io.BytesIO(content))
            staging.flush()
            os.replace(path, destination)
        finally:
            path.unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, default=ROOT / "dist" / "hats-public-source.tar.gz")
    args = parser.parse_args()
    destination = args.out.absolute()
    if not destination.name.endswith(".tar.gz"):
        parser.error("--out must end in .tar.gz")
    try:
        build_file(destination)
    except (OSError, ValueError) as error:
        parser.exit(1, f"Public source build failed: {error}\n")
    print(f"{hashlib.sha256(destination.read_bytes()).hexdigest()}  {destination}")


if __name__ == "__main__":
    main()
