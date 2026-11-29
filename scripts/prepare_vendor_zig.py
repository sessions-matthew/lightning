#!/usr/bin/env python3
"""
Prepare curated `assets/zig/lib/` and optional `vendor/zig/src/` from Zig 0.17.0
with Lightning's embedded-compiler & stdlib patches applied on demand.

Usage:
    python3 scripts/prepare_vendor_zig.py --lib-only
    python3 scripts/prepare_vendor_zig.py --compiler-src
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DEFAULT_OUT_LIB = ROOT / "assets" / "zig" / "lib"
DEFAULT_OUT_SRC = ROOT / "vendor" / "zig" / "src"
PATCHES_ZIG = ROOT / "patches" / "zig"
CACHED_TARBALL = ROOT / ".zig-cache" / "vendor-tarballs" / "zig-0.17.0.tar.xz"

ZIG_VERSION = "0.17.0"
ZIG_TARBALL_URL = f"https://ziglang.org/download/{ZIG_VERSION}/zig-{ZIG_VERSION}.tar.xz"
ZIG_TARBALL_SHA256 = "b6c7f1728f043700d6529bac980800792f824256a9d2f1839b3d62beed0b8abd"

CURATED_TOP_ITEMS = (
    "c.zig",
    "compiler",
    "compiler_rt",
    "compiler_rt.zig",
    "std",
    "ubsan_rt.zig",
    "zig.h",
)
CURATED_LIBC_ITEMS = ("darwin", "wasi")
CURATED_MINGW_ITEMS = ("def-include", "lib-common", "lib32", "lib64")
PRUNED_LIB_SUBDIRS = (
    "compiler/Maker/Fetch/git",
    "std/compress/flate/testdata",
    "std/compress/lzma/testdata",
    "std/compress/xz/testdata",
    "std/tar/testdata",
    "std/tz",
    "std/zip",
)


def verify_sha256(path: Path, expected: str) -> None:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while True:
            chunk = f.read(1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
    actual = h.hexdigest()
    if actual != expected:
        raise RuntimeError(
            f"SHA-256 mismatch for {path}: expected {expected}, got {actual}"
        )


def ensure_tarball() -> Path:
    if CACHED_TARBALL.is_file():
        verify_sha256(CACHED_TARBALL, ZIG_TARBALL_SHA256)
        return CACHED_TARBALL

    CACHED_TARBALL.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = CACHED_TARBALL.with_suffix(".xz.tmp")
    print(f"Downloading {ZIG_TARBALL_URL}...", file=sys.stderr)
    urllib.request.urlretrieve(ZIG_TARBALL_URL, tmp_path)
    verify_sha256(tmp_path, ZIG_TARBALL_SHA256)
    tmp_path.replace(CACHED_TARBALL)
    return CACHED_TARBALL


def find_local_zig_lib_dir() -> Path | None:
    zig_bin = shutil.which("zig")
    if not zig_bin:
        return None
    try:
        ver = subprocess.check_output([zig_bin, "version"], text=True, stderr=subprocess.DEVNULL).strip()
        if ver != ZIG_VERSION:
            return None
        env_out = subprocess.check_output([zig_bin, "env"], text=True, stderr=subprocess.DEVNULL)
    except (subprocess.CalledProcessError, OSError):
        return None

    lib_dir_str: str | None = None
    stripped = env_out.strip()
    if stripped.startswith("{"):
        try:
            data = json.loads(stripped)
            if isinstance(data, dict) and isinstance(data.get("lib_dir"), str):
                lib_dir_str = data["lib_dir"]
        except json.JSONDecodeError:
            pass
    if lib_dir_str is None:
        m = re.search(r'\.lib_dir\s*=\s*"((?:[^"\\]|\\.)*)"', env_out)
        if m:
            lib_dir_str = bytes(m.group(1), "utf-8").decode("unicode_escape")
    if not lib_dir_str:
        return None

    cand = Path(lib_dir_str)
    if (cand / "std" / "std.zig").is_file():
        return cand
    return None


def make_writable_tree(root: Path) -> None:
    for dirpath, dirnames, filenames in os.walk(root):
        dp = Path(dirpath)
        try:
            dp.chmod(dp.stat().st_mode | stat.S_IWUSR | stat.S_IRUSR | stat.S_IXUSR)
        except OSError:
            pass
        for name in filenames:
            fp = dp / name
            if not fp.is_symlink():
                try:
                    fp.chmod(fp.stat().st_mode | stat.S_IWUSR)
                except OSError:
                    pass


def stage_curated_lib(src_lib: Path, out_lib: Path) -> None:
    tmp_out = out_lib.parent / f".{out_lib.name}.staging"
    if tmp_out.exists():
        shutil.rmtree(tmp_out)
    tmp_out.mkdir(parents=True, exist_ok=True)

    for item in CURATED_TOP_ITEMS:
        src = src_lib / item
        dst = tmp_out / item
        if src.is_dir():
            shutil.copytree(src, dst)
        else:
            shutil.copy2(src, dst)

    (tmp_out / "libc" / "mingw").mkdir(parents=True, exist_ok=True)
    for item in CURATED_LIBC_ITEMS:
        shutil.copytree(src_lib / "libc" / item, tmp_out / "libc" / item)
    for item in CURATED_MINGW_ITEMS:
        shutil.copytree(src_lib / "libc" / "mingw" / item, tmp_out / "libc" / "mingw" / item)

    make_writable_tree(tmp_out)

    for rel_prune in PRUNED_LIB_SUBDIRS:
        p = tmp_out / rel_prune
        if p.exists():
            shutil.rmtree(p)

    # Match Zig's release packaging where *_test.zig and test.zig files in lib/ are truncated.
    for p in tmp_out.rglob("*.zig"):
        if p.name == "test.zig" or p.name.endswith("_test.zig"):
            p.write_bytes(b"")

    apply_patch(tmp_out, PATCHES_ZIG / f"zig-{ZIG_VERSION}-lib.patch")

    if out_lib.exists():
        shutil.rmtree(out_lib)
    out_lib.parent.mkdir(parents=True, exist_ok=True)
    tmp_out.replace(out_lib)


def stage_compiler_src(src_dir: Path, out_src: Path) -> None:
    tmp_out = out_src.parent / f".{out_src.name}.staging"
    if tmp_out.exists():
        shutil.rmtree(tmp_out)
    shutil.copytree(src_dir, tmp_out)
    make_writable_tree(tmp_out)
    apply_patch(tmp_out, PATCHES_ZIG / f"zig-{ZIG_VERSION}-compiler.patch")

    if out_src.exists():
        shutil.rmtree(out_src)
    out_src.parent.mkdir(parents=True, exist_ok=True)
    tmp_out.replace(out_src)


def apply_patch(target_dir: Path, patch_path: Path) -> None:
    if not patch_path.is_file() or patch_path.stat().st_size == 0:
        return
    res = subprocess.run(
        ["patch", "-p1", "-s", "-f", "-d", str(target_dir), "-i", str(patch_path)],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    if res.returncode != 0:
        print(res.stdout, file=sys.stderr)
        raise subprocess.CalledProcessError(res.returncode, res.args)
    for orig in target_dir.rglob("*.orig"):
        orig.unlink()
    rejs = list(target_dir.rglob("*.rej"))
    if rejs:
        raise RuntimeError(f"Patch {patch_path} left reject files: {rejs}")


def extract_from_tarball(tarball: Path, extract_dir: Path, want_lib: bool, want_src: bool) -> tuple[Path | None, Path | None]:
    prefixes: list[str] = []
    if want_lib:
        prefixes.append(f"zig-{ZIG_VERSION}/lib/")
    if want_src:
        prefixes.append(f"zig-{ZIG_VERSION}/src/")

    with tarfile.open(tarball, mode="r:xz") as tf:
        members = [
            m for m in tf.getmembers()
            if any(m.name.startswith(p) for p in prefixes)
        ]
        tf.extractall(path=extract_dir, members=members, filter="data")

    root = extract_dir / f"zig-{ZIG_VERSION}"
    return (root / "lib" if want_lib else None), (root / "src" if want_src else None)


def main() -> None:
    parser = argparse.ArgumentParser(description="Prepare vendored Zig 0.17.0 lib & compiler src")
    parser.add_argument("--lib-only", action="store_true", help="Prepare only assets/zig/lib")
    parser.add_argument("--compiler-src", action="store_true", help="Prepare both assets/zig/lib and vendor/zig/src")
    parser.add_argument("--output-lib", type=Path, default=DEFAULT_OUT_LIB, help="Output directory for Zig lib")
    parser.add_argument("--output-src", type=Path, default=DEFAULT_OUT_SRC, help="Output directory for Zig compiler src")
    parser.add_argument("--force-tarball", action="store_true", help="Always extract lib from zig-0.17.0.tar.xz")
    args = parser.parse_args()

    want_src = args.compiler_src
    out_lib = args.output_lib.resolve()
    out_src = args.output_src.resolve()

    local_lib = None if args.force_tarball else find_local_zig_lib_dir()

    if local_lib is not None and not want_src:
        print(f"Preparing {out_lib} from local Zig {ZIG_VERSION} ({local_lib})...", file=sys.stderr)
        stage_curated_lib(local_lib, out_lib)
        print(f"Prepared {out_lib}.", file=sys.stderr)
        return

    tarball = ensure_tarball()
    with tempfile.TemporaryDirectory() as td:
        need_tar_lib = local_lib is None
        print(f"Extracting Zig {ZIG_VERSION} from {tarball.name}...", file=sys.stderr)
        tar_lib, tar_src = extract_from_tarball(
            tarball, Path(td), want_lib=need_tar_lib, want_src=want_src
        )
        src_lib = local_lib if local_lib is not None else tar_lib
        assert src_lib is not None
        stage_curated_lib(src_lib, out_lib)
        print(f"Prepared {out_lib}.", file=sys.stderr)
        if want_src:
            assert tar_src is not None
            stage_compiler_src(tar_src, out_src)
            print(f"Prepared {out_src}.", file=sys.stderr)


if __name__ == "__main__":
    main()
