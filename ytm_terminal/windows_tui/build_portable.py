"""Builds a self-contained portable Windows folder for YTM Terminal."""

from __future__ import annotations

import hashlib
import shutil
import subprocess
import sys
from pathlib import Path


def _verify_pe_header(path: Path) -> None:
    with open(path, "rb") as f:
        magic = f.read(2)
    if magic != b"MZ":
        raise RuntimeError(f"Invalid Windows PE executable (missing MZ header): {path}")


def _sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            chunk = f.read(65536)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest().lower()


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
    _verify_pe_header(exe_src)
    exe_dst = portable_dir / "YTM_Terminal.exe"
    shutil.copy2(exe_src, exe_dst)

    bundled_files: list[Path] = [exe_dst]
    ffplay_sys = shutil.which("ffplay")
    if ffplay_sys and Path(ffplay_sys).exists():
        ffplay_src = Path(ffplay_sys)
        _verify_pe_header(ffplay_src)
        ffplay_dst = portable_dir / "ffplay.exe"
        shutil.copy2(ffplay_src, ffplay_dst)
        bundled_files.append(ffplay_dst)

    checksum_lines = [f"{_sha256_file(p)}  {p.name}" for p in bundled_files]
    (portable_dir / "SHA256SUMS.txt").write_text(
        "\n".join(checksum_lines) + "\n", encoding="utf-8"
    )

    if build_dir.exists():
        shutil.rmtree(build_dir, ignore_errors=True)
    spec_file = root / "YTM_Terminal.spec"
    if spec_file.exists():
        spec_file.unlink()

    print(f"Portable build ready at: {portable_dir}")


if __name__ == "__main__":
    main()
