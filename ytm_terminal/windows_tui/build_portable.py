"""Builds a self-contained portable Windows folder for YTM Terminal."""

from __future__ import annotations

import shutil
import subprocess
import sys
from pathlib import Path


def main() -> None:
    root = Path(__file__).resolve().parent
    entry = root / "ytm_gui.py"
    dist_dir = root / "dist"
    build_dir = root / "build"
    portable_dir = root / "dist_portable"

    cmd = [
        sys.executable,
        "-m",
        "PyInstaller",
        "--noconfirm",
        "--clean",
        "--onefile",
        "--windowed",
        "--name",
        "YTM_Terminal",
        "--collect-all",
        "ytmusicapi",
        str(entry),
    ]
    subprocess.run(cmd, cwd=root, check=True)

    if portable_dir.exists():
        shutil.rmtree(portable_dir)
    portable_dir.mkdir(parents=True, exist_ok=True)

    exe_src = dist_dir / "YTM_Terminal.exe"
    shutil.copy2(exe_src, portable_dir / "YTM_Terminal.exe")

    ffplay_sys = shutil.which("ffplay")
    if ffplay_sys and Path(ffplay_sys).exists():
        shutil.copy2(ffplay_sys, portable_dir / "ffplay.exe")

    if build_dir.exists():
        shutil.rmtree(build_dir, ignore_errors=True)
    spec_file = root / "YTM_Terminal.spec"
    if spec_file.exists():
        spec_file.unlink()

    print(f"Portable build ready at: {portable_dir}")


if __name__ == "__main__":
    main()
