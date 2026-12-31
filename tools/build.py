#!/usr/bin/env python3
"""Build Tally-Backup.ps1 from the modular sources in src/.

The shipped app is a single script (Tally-Backup.ps1): the Windows installer
(tools/build-installer.py) packages it with the runtime assets and installs it
into %LOCALAPPDATA%\\Programs\\Tally Backup, where it runs as the tray app, sync
child and cloud-log flush worker. This script concatenates the numbered sources
in src/ into that single file, so the source can stay modular without changing
the runtime or deployment contract.

Source files are concatenated in filename order and must stay ASCII with LF
line endings (Windows PowerShell 5.1 misreads non-ASCII .ps1 files without a
BOM). Mode blocks belong in 90-modes.ps1, which is always last because its
if/elseif/else chain must parse as one sequence.

Usage:
    python3 tools/build.py           # rebuild Tally-Backup.ps1
    python3 tools/build.py --check   # verify Tally-Backup.ps1 matches src/
"""

from __future__ import annotations

import argparse
import os
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SRC_DIR = ROOT / "src"
OUT_PATH = ROOT / "Tally-Backup.ps1"
FIRST_SOURCE = "00-entry.ps1"
LAST_SOURCE = "90-modes.ps1"


def fail(message: str) -> None:
    print(f"build: {message}", file=sys.stderr)
    raise SystemExit(1)


def source_files() -> list[Path]:
    files = sorted(SRC_DIR.glob("*.ps1"))
    if not files:
        fail(f"no .ps1 sources found in {SRC_DIR}")
    names = [path.name for path in files]
    if names[0] != FIRST_SOURCE:
        fail(f"{FIRST_SOURCE} must be the first source file (found {names[0]})")
    if names[-1] != LAST_SOURCE:
        fail(f"{LAST_SOURCE} must be the last source file (found {names[-1]})")
    for path in files:
        if not path.name[:2].isdigit():
            fail(f"{path.name}: expected a two-digit ordering prefix")
    return files


def read_source(path: Path) -> str:
    raw = path.read_bytes()
    try:
        text = raw.decode("ascii")
    except UnicodeDecodeError as exc:
        fail(f"{path.name}: non-ASCII byte at offset {exc.start}; keep sources ASCII or add a UTF-8 BOM deliberately")
    if "\r" in text:
        fail(f"{path.name}: CR line endings found; use LF")
    if not text.strip():
        fail(f"{path.name}: source file is empty")
    return text.rstrip("\n")


def build_text(files: list[Path]) -> str:
    parts: list[str] = []
    for index, path in enumerate(files):
        content = read_source(path)
        if index == 0:
            # No banner before the first source: the comment-based help must
            # stay at the very top of the built script.
            parts.append(content)
        else:
            parts.append(f"\n# ===== src/{path.name} =====\n\n{content}")
    return "".join(parts) + "\n"


def write_atomic(path: Path, text: str) -> None:
    fd, temp_name = tempfile.mkstemp(prefix=path.name + ".", suffix=".tmp", dir=str(path.parent))
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(text.encode("ascii"))
        os.replace(temp_name, path)
    except BaseException:
        try:
            os.unlink(temp_name)
        except OSError:
            pass
        raise


def main() -> int:
    parser = argparse.ArgumentParser(description="Build or check Tally-Backup.ps1 from src/*.ps1.")
    parser.add_argument("--check", action="store_true", help="verify the built script is up to date without writing")
    args = parser.parse_args()

    files = source_files()
    expected = build_text(files)

    if args.check:
        actual = OUT_PATH.read_bytes() if OUT_PATH.exists() else b""
        if actual == expected.encode("ascii"):
            print(f"build: {OUT_PATH.name} is up to date ({len(files)} sources, {len(expected.splitlines())} lines)")
            return 0
        actual_text = actual.decode("ascii", errors="replace")
        for number, (want, got) in enumerate(zip(expected.splitlines(), actual_text.splitlines()), start=1):
            if want != got:
                print(f"build: {OUT_PATH.name} is out of date (first difference at line {number})", file=sys.stderr)
                break
        else:
            print("build: Tally-Backup.ps1 is out of date (line count differs)", file=sys.stderr)
        print("build: run 'python3 tools/build.py' to regenerate it", file=sys.stderr)
        return 1

    write_atomic(OUT_PATH, expected)
    print(f"build: wrote {OUT_PATH.name} ({len(files)} sources, {len(expected.splitlines())} lines)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
