#!/usr/bin/env python3
"""
Prepare a self-contained, static-only vendored zsh 5.9 C tree under `vendor/zsh/`
suitable for native compilation in `build.zig` across macOS, iOS, Linux, and Android
without external autoconf/make, ncurses, libiconv, or dynamic modules.
"""

from __future__ import annotations

import argparse
import os
import re
import shutil
import subprocess
import sys
import tempfile
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
VENDOR_ZSH = ROOT / "vendor" / "zsh"
PATCHES_ZSH = ROOT / "patches" / "zsh"
CACHED_TARBALL = ROOT / ".zig-cache" / "vendor-tarballs" / "zsh-5.9.tar.gz"
ZSH_TARBALL_URL = "https://codeload.github.com/zsh-users/zsh/tar.gz/refs/tags/zsh-5.9"

STATIC_MODULES = {
    "zsh/main",
    "zsh/rlimits",
    "zsh/sched",
    "zsh/datetime",
    "zsh/files",
    "zsh/langinfo",
    "zsh/mapfile",
    "zsh/mathfunc",
    "zsh/nearcolor",
    "zsh/param/private",
    "zsh/parameter",
    "zsh/regex",
    "zsh/stat",
    "zsh/system",
    "zsh/termcap",
    "zsh/zprof",
    "zsh/zselect",
    "zsh/zutil",
    "zsh/compctl",
    "zsh/complete",
    "zsh/complist",
    "zsh/computil",
    "zsh/deltochar",
    "zsh/zle",
    "zsh/zleparameter",
}


def run(cmd: list[str], cwd: Path) -> str:
    res = subprocess.run(cmd, cwd=str(cwd), stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    if res.returncode != 0:
        print(res.stdout)
        raise subprocess.CalledProcessError(res.returncode, cmd)
    return res.stdout


def rewrite_config_modules(path: Path) -> None:
    lines = path.read_text().splitlines()
    out = []
    for line in lines:
        if line.startswith("name="):
            parts = line.split()
            name = parts[0].split("=", 1)[1]
            target_link = "static" if name in STATIC_MODULES else "no"
            target_load = "yes" if name in STATIC_MODULES else "no"
            new_parts = []
            for p in parts:
                if p.startswith("link="):
                    new_parts.append("link=" + target_link)
                elif p.startswith("load="):
                    new_parts.append("load=" + target_load)
                elif p.startswith("auto="):
                    new_parts.append("auto=no")
                else:
                    new_parts.append(p)
            out.append(" ".join(new_parts))
        else:
            out.append(line)
    path.write_text("\n".join(out) + "\n")


def find_linux_header(zig_bin: str, header: str) -> str:
    code = f"#include <{header}>\n"
    res = subprocess.run(
        [zig_bin, "cc", "-target", "aarch64-linux-gnu", "-E", "-H", "-x", "c", "-"],
        input=code,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
        text=True,
    )
    for line in res.stderr.splitlines():
        cand = line.lstrip(". ").strip()
        if cand.endswith("/" + header) or cand.endswith(header):
            if os.path.isfile(cand):
                return cand
    raise RuntimeError(f"Could not locate Linux header <{header}> via {zig_bin}")


def generate_dual_signames(src_root: Path, darwin_signames: Path, zig_bin: str) -> tuple[str, str]:
    darwin_txt = darwin_signames.read_text()
    darwin_body = re.sub(r'^/\*\* signames\.c.*?\*/\n/\*\* .*?\*/\n+', "", darwin_txt, flags=re.S)
    darwin_count_m = re.search(r"#define\s+SIGCOUNT\s+(\d+)", darwin_txt)
    darwin_count = darwin_count_m.group(1) if darwin_count_m else "31"

    linux_sig_h = find_linux_header(zig_bin, "signal.h")
    with tempfile.TemporaryDirectory() as td:
        td_p = Path(td)
        sigtmp_c = td_p / "sigtmp.c"
        sigtmp_c.write_text(
            run(["awk", "-f", str(src_root / "Src" / "signames1.awk"), linux_sig_h], td_p)
        )
        sigtmp_out = td_p / "sigtmp.out"
        sigtmp_out.write_text(
            run([zig_bin, "cc", "-target", "aarch64-linux-gnu", "-E", str(sigtmp_c)], td_p)
        )
        linux_txt = run(["awk", "-f", str(src_root / "Src" / "signames2.awk"), str(sigtmp_out)], td_p)

    linux_count_m = re.search(r"#define\s+SIGCOUNT\s+(\d+)", linux_txt)
    linux_count = linux_count_m.group(1) if linux_count_m else "64"

    # Strip header includes from linux fragment so zsh.mdh is included once at top
    linux_body = re.sub(r'^#include\s+"zsh\.mdh"\s*\n', "", linux_txt, flags=re.M)
    linux_body = re.sub(r"^#define\s+SIGCOUNT.*?\n", "", linux_body, flags=re.M)
    darwin_body = re.sub(r'^#include\s+"zsh\.mdh"\s*\n', "", darwin_body, flags=re.M)
    darwin_body = re.sub(r"^#define\s+SIGCOUNT.*?\n", "", darwin_body, flags=re.M)

    sigcount_h = (
        "#ifdef __APPLE__\n"
        f"#define SIGCOUNT\t{darwin_count}\n"
        "#else\n"
        f"#define SIGCOUNT\t{linux_count}\n"
        "#endif\n"
        '#define sigmsg(sig) ((sig) <= SIGCOUNT ? sig_msg[sig] : "unknown signal")\n'
    )

    signames_c = (
        "/** signames.c (generated for Darwin & Linux/Android) **/\n"
        "#ifdef __APPLE__\n"
        f"#define SIGCOUNT\t{darwin_count}\n"
        "#else\n"
        f"#define SIGCOUNT\t{linux_count}\n"
        "#endif\n\n"
        '#include "zsh.mdh"\n\n'
        "#ifdef __APPLE__\n"
        + darwin_body
        + "\n#else\n"
        + linux_body
        + "\n#endif\n"
    )
    return sigcount_h, signames_c


def generate_dual_errnames(src_root: Path, darwin_errnames: Path, zig_bin: str) -> tuple[str, str]:
    darwin_txt = darwin_errnames.read_text()
    darwin_count_m = re.search(r"#define\s+ERRCOUNT\s+(\d+)", darwin_txt)
    darwin_count = darwin_count_m.group(1) if darwin_count_m else "107"

    linux_err_h = find_linux_header(zig_bin, "errno.h")
    with tempfile.TemporaryDirectory() as td:
        td_p = Path(td)
        errtmp_c = td_p / "errtmp.c"
        errtmp_c.write_text(
            run(["awk", "-f", str(src_root / "Src" / "Modules" / "errnames1.awk"), linux_err_h], td_p)
        )
        errtmp_out = td_p / "errtmp.out"
        errtmp_out.write_text(
            run([zig_bin, "cc", "-target", "aarch64-linux-gnu", "-E", str(errtmp_c)], td_p)
        )
        linux_txt = run(
            ["awk", "-f", str(src_root / "Src" / "Modules" / "errnames2.awk"), str(errtmp_out)], td_p
        )

    linux_count_m = re.search(r"#define\s+ERRCOUNT\s+(\d+)", linux_txt)
    linux_count = linux_count_m.group(1) if linux_count_m else "133"

    darwin_body = re.sub(r'^#include\s+"system\.mdh"\s*\n', "", darwin_txt, flags=re.M)
    darwin_body = re.sub(r"^#define\s+ERRCOUNT.*?\n", "", darwin_body, flags=re.M)
    linux_body = re.sub(r'^#include\s+"system\.mdh"\s*\n', "", linux_txt, flags=re.M)
    linux_body = re.sub(r"^#define\s+ERRCOUNT.*?\n", "", linux_body, flags=re.M)

    errcount_h = (
        "#ifdef __APPLE__\n"
        f"#define ERRCOUNT\t{darwin_count}\n"
        "#else\n"
        f"#define ERRCOUNT\t{linux_count}\n"
        "#endif\n"
    )
    errnames_c = (
        "/** errnames.c (generated for Darwin & Linux/Android) **/\n"
        "#ifdef __APPLE__\n"
        f"#define ERRCOUNT\t{darwin_count}\n"
        "#else\n"
        f"#define ERRCOUNT\t{linux_count}\n"
        "#endif\n\n"
        '#include "system.mdh"\n\n'
        "#ifdef __APPLE__\n"
        + darwin_body
        + "\n#else\n"
        + linux_body
        + "\n#endif\n"
    )
    return errcount_h, errnames_c


def make_cross_platform_config_h(raw_config_h: str) -> str:
    # Undefine dynamic loading, ncurses/terminfo, iconv, and /dev/ptmx
    undefs = [
        "DYNAMIC",
        "AIXDYNAMIC",
        "HPUX10DYNAMIC",
        "HAVE_DLOPEN",
        "HAVE_DLCLOSE",
        "HAVE_DLSYM",
        "HAVE_DLERROR",
        "HAVE_DLFCN_H",
        "HAVE_LIBDL",
        "HAVE_CURSES_H",
        "HAVE_NCURSES_H",
        "HAVE_TERM_H",
        "HAVE_TERMCAP_H",
        "ZSH_HAVE_CURSES_H",
        "ZSH_HAVE_TERM_H",
        "HAVE_SETUPTERM",
        "HAVE_TIGETFLAG",
        "HAVE_TIGETNUM",
        "HAVE_TIGETSTR",
        "HAVE_RESIZE_TERM",
        "HAVE_USE_DEFAULT_COLORS",
        "HAVE_GETCCHAR",
        "HAVE_SETCCHAR",
        "HAVE_WADDWSTR",
        "HAVE_WGET_WCH",
        "HAVE_WIN_WCH",
        "HAVE_INITSCR",
        "HAVE_BOOLCODES",
        "HAVE_BOOLNAMES",
        "HAVE_NUMCODES",
        "HAVE_NUMNAMES",
        "HAVE_STRCODES",
        "HAVE_STRNAMES",
        "HAVE_OSPEED",
        "HAVE_ICONV",
        "HAVE_ICONV_H",
        "ICONV_FROM_LIBICONV",
        "HAVE_POSIX_OPENPT",
        "HAVE_GRANTPT",
        "HAVE_UNLOCKPT",
        "HAVE_PTSNAME",
        "USE_DEV_PTMX",
        "HAVE_LIBC_H",
        "HAVE_GETUTENT",
        "HAVE_GETUTXENT",
        "HAVE_ENDUTXENT",
        "HAVE_SETUTXENT",
        "HAVE_STRUCT_UTMP",
        "HAVE_STRUCT_UTMPX",
        "HAVE_STRUCT_UTMPX_UT_HOST",
        "HAVE_STRUCT_UTMPX_UT_TV",
        "HAVE_STRUCT_UTMP_UT_HOST",
        "HAVE_UTMP_H",
        "HAVE_UTMPX_H",
        "PATH_UTMPX_FILE",
        "PATH_UTMP_FILE",
        "PATH_WTMPX_FILE",
        "PATH_WTMP_FILE",
        "HAVE_SYS_FILIO_H",
        "HAVE_SYS_XATTR_H",
        "HAVE_GETXATTR",
        "XATTR_EXTRA_ARGS",
        "HAVE_GETIPNODEBYNAME",
        "HAVE_STRUCT_STAT_ST_ATIMENSEC",
        "HAVE_STRUCT_STAT_ST_ATIMESPEC_TV_NSEC",
        "HAVE_STRUCT_STAT_ST_ATIM_TV_NSEC",
        "HAVE_STRUCT_STAT_ST_CTIMENSEC",
        "HAVE_STRUCT_STAT_ST_CTIMESPEC_TV_NSEC",
        "HAVE_STRUCT_STAT_ST_CTIM_TV_NSEC",
        "HAVE_STRUCT_STAT_ST_MTIMENSEC",
        "HAVE_STRUCT_STAT_ST_MTIMESPEC_TV_NSEC",
        "HAVE_STRUCT_STAT_ST_MTIM_TV_NSEC",
        "GWINSZ_IN_SYS_IOCTL",
        "HAVE_OPEN_MEMSTREAM",
        "HAVE_PRCTL",
        "RLIMIT_RSS_IS_AS",
        "HAVE_SYS_CAPABILITY_H",
        "MACHTYPE",
        "OSTYPE",
        "VENDOR",
        "DEFAULT_TMPPREFIX",
    ]

    txt = raw_config_h
    for sym in undefs:
        txt = re.sub(
            rf"^#define\s+{re.escape(sym)}\b.*$",
            f"/* #undef {sym} */",
            txt,
            flags=re.M,
        )

    # Enable built-in termcap symbols provided by lightning_zsh_shim.c
    for sym in ("HAVE_TGETENT", "TGETENT_ACCEPTS_NULL", "TGETENT_SUCCESS", "TGOTO_PROTO_MISSING", "MUST_DEFINE_OSPEED"):
        txt = re.sub(
            rf"^/\*\s*#undef\s+{re.escape(sym)}\s*\*/$",
            f"#define {sym} 1",
            txt,
            flags=re.M,
        )

    # Undefine global /etc/z* rc paths so embedded zsh never probes host /etc or path_helper
    for gsym in ("GLOBAL_ZLOGIN", "GLOBAL_ZLOGOUT", "GLOBAL_ZPROFILE", "GLOBAL_ZSHENV", "GLOBAL_ZSHRC"):
        txt = re.sub(
            rf"^#define\s+{gsym}\b.*$",
            f"/* #undef {gsym} */",
            txt,
            flags=re.M,
        )

    # Guard global rc files so we don't try to open inaccessible paths unnecessarily (they still safely ENOENT if present)
    trailer = """
/* === Lightning Cross-Platform Embedded Zsh Additions === */
#define USE_GETCWD 1
#define USE_SET_UNSET_ENV 1
#define DEFAULT_TMPPREFIX "/tmp/zsh"
#define TGOTO_PROTO_MISSING 1
#define MUST_DEFINE_OSPEED 1
#define TGETENT_ACCEPTS_NULL 1
#define TGETENT_SUCCESS 1
#define HAVE_TGETENT 1

#if defined(__aarch64__) || defined(__arm64__)
# define MACHTYPE "arm64"
#elif defined(__x86_64__)
# define MACHTYPE "x86_64"
#else
# define MACHTYPE "arm"
#endif

#if defined(__APPLE__)
# define VENDOR "apple"
# define OSTYPE "darwin"
# define HAVE_SYS_FILIO_H 1
# define HAVE_SYS_XATTR_H 1
# define HAVE_GETXATTR 1
# define XATTR_EXTRA_ARGS 1
# define HAVE_STRUCT_STAT_ST_ATIMESPEC_TV_NSEC 1
# define HAVE_STRUCT_STAT_ST_CTIMESPEC_TV_NSEC 1
# define HAVE_STRUCT_STAT_ST_MTIMESPEC_TV_NSEC 1
# define HAVE_OPEN_MEMSTREAM 1
# define RLIMIT_RSS_IS_AS 1
#elif defined(__linux__)
# define VENDOR "unknown"
# if defined(__ANDROID__)
#  define OSTYPE "linux-android"
# else
#  define OSTYPE "linux-gnu"
# endif
# define GWINSZ_IN_SYS_IOCTL 1
# define HAVE_PRCTL 1
# define HAVE_STRUCT_STAT_ST_ATIM_TV_NSEC 1
# define HAVE_STRUCT_STAT_ST_CTIM_TV_NSEC 1
# define HAVE_STRUCT_STAT_ST_MTIM_TV_NSEC 1
# if !defined(__ANDROID__)
#  define HAVE_OPEN_MEMSTREAM 1
# endif
# if defined(__GLIBC__)
/* GLIBC defines struct stat64 helpers cleanly */
# else
#  define LIBC_MUSL 1
# endif
#endif
"""
    return txt + "\n" + trailer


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


def main() -> None:
    parser = argparse.ArgumentParser(description="Prepare vendored zsh 5.9 C tree")
    parser.add_argument("--output", type=Path, default=VENDOR_ZSH, help="Target output directory")
    parser.add_argument("--no-patch", action="store_true", help="Skip applying patches/zsh/zsh-5.9-lightning.patch")
    args = parser.parse_args()

    out_dir = args.output.resolve()
    zig_bin = shutil.which("zig") or "zig"

    with tempfile.TemporaryDirectory() as tmp_work:
        tmp_path = Path(tmp_work)
        if not CACHED_TARBALL.is_file():
            CACHED_TARBALL.parent.mkdir(parents=True, exist_ok=True)
            print(f"Downloading {ZSH_TARBALL_URL}...", file=sys.stderr)
            tmp_tgz = CACHED_TARBALL.with_suffix(".gz.tmp")
            urllib.request.urlretrieve(ZSH_TARBALL_URL, tmp_tgz)
            tmp_tgz.replace(CACHED_TARBALL)
        run(["tar", "-xzf", str(CACHED_TARBALL)], tmp_path)
        src_copy = tmp_path / "zsh-zsh-5.9"

        run(["sh", "./.preconfig"], src_copy)

        bld = tmp_path / "zsh-build"
        bld.mkdir(parents=True, exist_ok=True)
        run(
            [
                str(src_copy / "configure"),
                "--disable-dynamic",
                "--enable-multibyte",
                "--disable-gdbm",
                "--disable-pcre",
                "--with-tcsetpgrp",
                "CC=clang",
                "CFLAGS=-O2 -std=gnu11 -Wno-implicit-int -Wno-implicit-function-declaration -Wno-int-conversion -Wno-deprecated-non-prototype",
            ],
            bld,
        )

        rewrite_config_modules(bld / "config.modules")

        run(["make", "-C", "Src", "prep", "headers", "signames.c", "modules.stamp"], bld)
        run(["make", "-C", "Src", "-f", "Makemod", "bltinmods.list", "zshxmods.h", "zshpaths.h", "version.h", "patchlevel.h"], bld)
        run(["make", "-C", "Src/Modules", "errnames.c", "errcount.h"], bld)
        run(["make", "-C", "Src/Zle", "zle_things.h", "zle_widget.h"], bld)

        # Prepare clean target directory without wiping existing lightning_zsh_shim.* or zsh_slot_remap.h if already present
        saved_shims: dict[str, bytes] = {}
        for shim_name in ("lightning_zsh_shim.h", "lightning_zsh_shim.c", "zsh_slot_remap.h"):
            patch_shim = PATCHES_ZSH / shim_name
            sp = out_dir / shim_name
            if patch_shim.is_file():
                saved_shims[shim_name] = patch_shim.read_bytes()
            elif sp.is_file():
                saved_shims[shim_name] = sp.read_bytes()

        if out_dir.exists():
            shutil.rmtree(out_dir)
        out_dir.mkdir(parents=True, exist_ok=True)

        shutil.copy2(src_copy / "LICENCE", out_dir / "LICENCE")
        cross_cfg = make_cross_platform_config_h((bld / "config.h").read_text())
        (out_dir / "config.h").write_text(cross_cfg)

        # Determine exact object->c source list from selected modules + core
        c_and_h_exts = {".c", ".h", ".pro", ".epro", ".mdh", ".list"}
        src_dst = out_dir / "Src"
        for sub in ("", "Builtins", "Modules", "Zle"):
            d_src = src_copy / "Src" / sub if sub else src_copy / "Src"
            d_bld = bld / "Src" / sub if sub else bld / "Src"
            d_out = src_dst / sub if sub else src_dst
            d_out.mkdir(parents=True, exist_ok=True)

            for p in d_src.iterdir():
                if p.is_file() and not p.name.startswith(".") and p.suffix in c_and_h_exts:
                    shutil.copy2(p, d_out / p.name)
            for p in d_bld.iterdir():
                if p.is_file() and not p.name.startswith(".") and (p.suffix in c_and_h_exts or p.name in ("signames.c", "errnames.c")):
                    shutil.copy2(p, d_out / p.name)

        # Remove unused module C files to keep vendor/zsh clean and small
        unused_modules_c = {
            "attr.c", "cap.c", "clone.c", "curses.c", "db_gdbm.c", "example.c",
            "newuser.c", "pcre.c", "socket.c", "tcp.c", "terminfo.c", "watch.c",
            "zftp.c", "zpty.c",
        }
        for name in unused_modules_c:
            p = src_dst / "Modules" / name
            if p.exists():
                p.unlink()
        for top_unused in ("main.c", "modentry.c"):
            p = src_dst / top_unused
            if p.exists():
                p.unlink()

        # Replace curses/term headers with empty stubs
        (src_dst / "zshcurses.h").write_text("/* empty: Lightning built-in termcap */\n")
        (src_dst / "zshterm.h").write_text("/* empty: Lightning built-in termcap */\n")
        (src_dst / "patchlevel.h").write_text('#define ZSH_PATCHLEVEL "lightning-5.9"\n')

        # Dual Darwin + Linux/Android signames & errnames
        sigcount_h, signames_c = generate_dual_signames(src_copy, bld / "Src" / "signames.c", zig_bin)
        (src_dst / "sigcount.h").write_text(sigcount_h)
        (src_dst / "signames.c").write_text(signames_c)

        errcount_h, errnames_c = generate_dual_errnames(src_copy, bld / "Src" / "Modules" / "errnames.c", zig_bin)
        (src_dst / "Modules" / "errcount.h").write_text(errcount_h)
        (src_dst / "Modules" / "errnames.c").write_text(errnames_c)

        for shim_name, data in saved_shims.items():
            (out_dir / shim_name).write_bytes(data)

        if not args.no_patch:
            apply_patch(out_dir, PATCHES_ZSH / "zsh-5.9-lightning.patch")

        c_files = sorted(str(p.relative_to(out_dir)) for p in out_dir.rglob("*.c"))
        print(f"Prepared {out_dir} with {len(c_files)} C files.", file=sys.stderr)


def generate_zsh_slot_remap_h(archive_paths: list[Path], out_path: Path | None = None) -> Path:
    """Extract defined global symbols from single-slot libzsh_embedded.a archives and emit zsh_slot_remap.h."""
    target = out_path or (VENDOR_ZSH / "zsh_slot_remap.h")
    syms: set[str] = set()
    for arch in archive_paths:
        if not arch.is_file():
            continue
        out = subprocess.check_output(["nm", "-gU", str(arch)], text=True)
        for line in out.splitlines():
            parts = line.split()
            if len(parts) >= 3:
                s = parts[2].lstrip("_")
                if re.match(r"^[A-Za-z_][A-Za-z0-9_]*$", s):
                    syms.add(s)

    shim_syms = sorted(s for s in syms if s == "zsh_main" or s.startswith("lightning_zsh_"))
    zsh_syms = sorted(s for s in syms if s != "zsh_main" and not s.startswith("lightning_zsh_"))

    lines = [
        "/* Auto-generated multi-slot symbol isolation table for embedded Zsh slots (0..8). */",
        "#ifndef ZSH_SLOT_REMAP_H",
        "#define ZSH_SLOT_REMAP_H",
        "",
        "#ifdef LIGHTNING_ZSH_SLOT_ID",
        "# define LZSH_PASTE2(a, b) a##b",
        "# define LZSH_PASTE(a, b) LZSH_PASTE2(a, b)",
        "# define LZSH_SYM(sym) LZSH_PASTE(LZSH_PASTE(lzsh_s, LIGHTNING_ZSH_SLOT_ID), _##sym)",
        "",
        "/* Shim + entrypoint symbols remapped across BOTH shim.c and Zsh translation units */",
    ]
    for s in shim_syms:
        lines.append(f"# define {s} LZSH_SYM({s})")
    lines += [
        "",
        "/* Zsh internal symbols remapped only in Zsh translation units (never in shim.c) */",
        "# ifndef LIGHTNING_ZSH_SHIM_IMPL",
    ]
    for s in zsh_syms:
        lines.append(f"#  define {s} LZSH_SYM({s})")
    lines += [
        "# endif /* !LIGHTNING_ZSH_SHIM_IMPL */",
        "#endif /* LIGHTNING_ZSH_SLOT_ID */",
        "",
        "#endif /* ZSH_SLOT_REMAP_H */",
        "",
    ]
    target.write_text("\n".join(lines))
    return target


if __name__ == "__main__":
    main()
