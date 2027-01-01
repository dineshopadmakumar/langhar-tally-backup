#!/usr/bin/env python3
"""Build the Tally Backup Windows installer (Inno Setup 6).

The installer packages the built Tally-Backup.ps1, the runtime assets allowlist,
the default config template and the tray-stop helper into a single per-user
Setup .exe (dist/Tally-Backup-Setup-<version>.exe).

Inno Setup 6 (ISCC.exe) is required to compile. It runs on Windows, so the
canonical build is the GitHub Actions workflow (.github/workflows/build-installer.yml);
locally on Windows use:
    python tools/build-installer.py

Release builds use the pushed v<version> tag as the source of truth: the tag
version is stamped into Tally-Backup.ps1 and passed to Inno Setup. Local
builds without --tag use the nearest reachable v<version> git tag, falling back
to $script:AppVersion in src/00-entry.ps1 when no tags exist.

Usage:
    python3 tools/build-installer.py                # rebuild script, then compile installer
    python3 tools/build-installer.py --tag v1.2.3  # build the installer for a release tag
    python3 tools/build-installer.py --check        # validate inputs without compiling
    python3 tools/build-installer.py --iscc PATH    # use a specific ISCC.exe
"""

from __future__ import annotations

import argparse
import hashlib
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SRC_DIR = ROOT / "src"
INSTALLER_DIR = ROOT / "installer"
ISS_PATH = INSTALLER_DIR / "Tally-Backup.iss"
OUT_DIR = ROOT / "dist"

# Runtime files copied into %LOCALAPPDATA%\Programs\Tally Backup. Keep in sync
# with the [Files] section of installer/Tally-Backup.iss (verified by --check).
RUNTIME_ASSETS = [
    "assets/tally-backup.ico",
    "assets/brand-mark.png",
    "assets/tray/tray-error.ico",
    "assets/tray/tray-idle.ico",
    "assets/tray/tray-ok.ico",
    "assets/tray/tray-paused.ico",
    "assets/tray/tray-running.ico",
    "assets/fonts/NexaTextPro-Regular.ttf",
    "assets/fonts/NexaTextPro-Bold.ttf",
]

VERSION_PATTERN = re.compile(r"^\d+\.\d+\.\d+(?:[-+][0-9A-Za-z.-]+)?$")


def fail(message: str) -> None:
    print(f"build-installer: {message}", file=sys.stderr)
    raise SystemExit(1)


def read_version() -> str:
    entry = SRC_DIR / "00-entry.ps1"
    if not entry.exists():
        fail(f"missing {entry}")
    text = entry.read_text(encoding="ascii")
    matches = re.findall(r"^\$script:AppVersion\s*=\s*'([^']+)'\s*$", text, re.MULTILINE)
    if len(matches) != 1:
        fail(f"{entry.relative_to(ROOT)}: expected exactly one $script:AppVersion assignment, found {len(matches)}")
    version = matches[0]
    if not VERSION_PATTERN.match(version):
        fail(f"{entry.relative_to(ROOT)}: AppVersion '{version}' is not a dotted version like 1.0.0")
    return version


def parse_release_tag(tag: str) -> str:
    tag_text = (tag or "").strip()
    if not tag_text.startswith("v"):
        fail(f"release tag '{tag_text}' must start with 'v' (for example v1.2.3)")
    version = tag_text[1:]
    if not VERSION_PATTERN.match(version):
        fail(f"release tag '{tag_text}' does not contain a valid version like v1.2.3")
    return version


def latest_git_version() -> str | None:
    try:
        result = subprocess.run(
            ["git", "-C", str(ROOT), "describe", "--tags", "--abbrev=0", "--match", "v*", "HEAD"],
            capture_output=True,
            text=True,
            check=False,
        )
    except OSError:
        return None
    if result.returncode != 0:
        return None
    tag = result.stdout.strip()
    if not tag.startswith("v"):
        return None
    version = tag[1:]
    if not VERSION_PATTERN.match(version):
        return None
    return version


def check_text_file(path: Path, kind: str) -> str:
    if not path.exists():
        fail(f"missing {path.relative_to(ROOT)}")
    raw = path.read_bytes()
    try:
        text = raw.decode("ascii")
    except UnicodeDecodeError as exc:
        fail(f"{path.relative_to(ROOT)}: non-ASCII byte at offset {exc.start}; {kind} must stay ASCII")
    if "\r" in text:
        fail(f"{path.relative_to(ROOT)}: CR line endings found; use LF")
    return text


def check_installer_inputs() -> None:
    for asset in RUNTIME_ASSETS:
        if not (ROOT / asset).is_file():
            fail(f"missing runtime asset: {asset}")

    check_text_file(INSTALLER_DIR / "sync-tally-backups.config.json", "the default config template")
    if not ISS_PATH.is_file():
        fail("missing installer/Tally-Backup.iss")

    iss_text = check_text_file(ISS_PATH, "the Inno Setup script")
    referenced = {
        (INSTALLER_DIR / match.replace("\\", "/")).resolve()
        for match in re.findall(r'^Source:\s*"([^"]+)"', iss_text, re.MULTILINE)
    }
    expected = {(ROOT / asset).resolve() for asset in RUNTIME_ASSETS}
    expected.add((ROOT / "Tally-Backup.ps1").resolve())
    expected.add((INSTALLER_DIR / "sync-tally-backups.config.json").resolve())

    missing = sorted(str(path.relative_to(ROOT)) for path in expected - referenced)
    if missing:
        fail("installer/Tally-Backup.iss [Files] is missing: " + ", ".join(missing))
    extra = sorted(str(path.relative_to(ROOT)) for path in referenced - expected)
    if extra:
        fail("installer/Tally-Backup.iss [Files] references unexpected files: " + ", ".join(extra))


def run_build_script(*args: str) -> None:
    result = subprocess.run([sys.executable, str(ROOT / "tools" / "build.py"), *args], check=False)
    if result.returncode != 0:
        raise SystemExit(result.returncode)


def find_iscc(explicit: str | None) -> Path:
    if explicit:
        candidate = Path(explicit)
        if candidate.is_file():
            return candidate
        fail(f"ISCC not found at {explicit}")

    env_value = os.environ.get("INNO_SETUP_ISCC") or os.environ.get("ISCC")
    if env_value:
        candidate = Path(env_value)
        if candidate.is_file():
            return candidate
        fail(f"ISCC not found at {env_value} (from environment)")

    for name in ("ISCC.exe", "iscc"):
        found = shutil.which(name)
        if found:
            return Path(found)

    program_files = Path(os.environ.get("ProgramFiles", r"C:\Program Files"))
    program_files_x86 = Path(os.environ.get("ProgramFiles(x86)", r"C:\Program Files (x86)"))
    local_app_data = os.environ.get("LOCALAPPDATA")
    candidates = [
        program_files_x86 / "Inno Setup 6" / "ISCC.exe",
        program_files / "Inno Setup 6" / "ISCC.exe",
    ]
    if local_app_data:
        candidates.append(Path(local_app_data) / "Programs" / "Inno Setup 6" / "ISCC.exe")

    for candidate in candidates:
        if candidate.is_file():
            return candidate

    fail(
        "Inno Setup 6 (ISCC.exe) was not found. Install Inno Setup 6 on Windows "
        "(https://jrsoftware.org/isdl.php) or pass --iscc PATH; on macOS/Linux "
        "use the GitHub Actions workflow (.github/workflows/build-installer.yml)."
    )
    raise AssertionError("unreachable")


def sha256_of(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def main() -> int:
    parser = argparse.ArgumentParser(description="Build the Tally Backup Windows installer with Inno Setup 6.")
    parser.add_argument("--check", action="store_true", help="validate installer inputs without compiling")
    parser.add_argument("--iscc", metavar="PATH", help="path to ISCC.exe (default: search PATH and Program Files)")
    parser.add_argument("--tag", metavar="TAG", help="use this release tag (for example v1.2.3) as the app version")
    parser.add_argument("--no-build", action="store_true", help="do not rebuild Tally-Backup.ps1 from src/ (use an already stamped/signed copy)")
    parser.add_argument("--print-version", action="store_true", help="print the resolved app version and exit")
    args = parser.parse_args()

    source_version = read_version()
    if args.tag is not None:
        version = parse_release_tag(args.tag)
    else:
        version = latest_git_version() or source_version

    if args.print_version:
        print(version)
        return 0

    if args.check:
        run_build_script("--check")
        check_installer_inputs()
        print(f"build-installer: inputs are valid (version {version})")
        return 0

    if not args.no_build:
        run_build_script("--version", version)
    check_installer_inputs()

    iscc = find_iscc(args.iscc)
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    expected_output = OUT_DIR / f"Tally-Backup-Setup-{version}.exe"

    command = [
        str(iscc),
        f"/DAppVersion={version}",
        f"/O{OUT_DIR}",
        str(ISS_PATH),
    ]
    print(f"build-installer: compiling with {iscc}")
    result = subprocess.run(command, check=False)
    if result.returncode != 0:
        fail(f"ISCC failed with exit code {result.returncode}")
    if not expected_output.is_file():
        fail(f"ISCC succeeded but {expected_output.relative_to(ROOT)} was not created")

    size_kb = expected_output.stat().st_size / 1024
    print(f"build-installer: wrote {expected_output.relative_to(ROOT)} ({size_kb:.1f} KiB, sha256 {sha256_of(expected_output)})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
