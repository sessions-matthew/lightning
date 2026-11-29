#!/usr/bin/env python3
"""
Prepare a self-contained, App-Store-safe, thread-safe vendored Toybox 0.8.15 tree
under `vendor/toybox/` suitable for native static compilation across macOS, iOS,
Linux, and Android via `build.zig`.

Usage:
    python3 scripts/prepare_vendor_toybox.py
"""

from __future__ import annotations

import argparse
import io
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
VENDOR_TOYBOX = ROOT / "vendor" / "toybox"
PATCHES_TOYBOX = ROOT / "patches" / "toybox"
TOYBOX_VERSION = "0.8.15"
TOYBOX_URL = f"https://codeload.github.com/landley/toybox/tar.gz/refs/tags/{TOYBOX_VERSION}"
CACHED_TARBALL = ROOT / ".zig-cache" / "vendor-tarballs" / f"toybox-{TOYBOX_VERSION}.tar.gz"

# Exclusions: Linux-kernel/daemon/unsafe/missing-header applets
EXCLUDED_CONFIGS = {
    "ICONV",       # Bionic / iOS iconv incompatibilities
    "WHO",         # <utmpx.h> missing on Android / sandbox
    "W",           # <utmpx.h>
    "KILL",        # Process signaling handled by Zsh/OS shell builtins
    "KILLALL5",
    "LOGGER",      # syslog daemon
    "PWDX",        # /proc/<pid>/cwd
    "SETSID",      # fork/setsid daemon
    "WATCH",       # interactive process polling/fork
    "FTPGET",
    "FTPPUT",
    "HTTPD",
    "MICROCOM",
    "NETCAT",
    "HEXEDIT",     # full-screen raw termios editor
    "FALLOCATE",
    "FLOCK",
    "READAHEAD",
    "CHOWN",       # root-only sandboxed operations
    "CHGRP",
    "NICE",
    "RENICE",
    "ULIMIT",
    "PS",
    "SH",
    "SULOGIN",
    "LOGIN",
    "PASSWD",
    "SU",
    "MOUNT",
    "UMOUNT",
    "DMESG",
    "MKNOD",
    "PIDOF",
    "SYNC",
    "TOYBOX_SUID",
    "TOYBOX_SELINUX",
    "TOYBOX_SMACK",
    "TOYBOX_LIBCRYPTO",
    "TOYBOX_LIBZ",
    "TOYBOX_ZHELP",
    "TOYBOX_FREE",
    "TOYBOX_DEBUG",
    "TOYBOX_FORCE_NOMMU",
    "TOYBOX_UID_SYS",
    "TOYBOX_UID_USR",
}

EXTRA_ENABLED_CONFIGS = {
    # Framework settings
    "TOYBOX",
    "TOYBOX_LSM_NONE",
    "TOYBOX_FLOAT",
    "TOYBOX_HELP",
    "TOYBOX_HELP_DASHDASH",
    "TOYBOX_NORECURSE",
    "TOYBOX_FORK",
    # Aliases & sub-options for enabled applets
    "DNSDOMAINNAME",
    "BUNZIP2",
    "EGREP",
    "FGREP",
    "TEST_GLUE",
    "ARCH",
    "GZIP",
    "GUNZIP",
    "ZCAT",
    "HD",
    "RESET",
    "TSORT",
    "DD",
    # Selected curated pending / other applets
    "AWK",
    "BC",
    "CSPLIT",
    "DIFF",
    "EXPR",
    "HEXDUMP",
    "SHUF",
    "TR",
    "XZCAT",
}


def must_replace(text: str, old: str, new: str, label: str) -> str:
    if old not in text:
        raise RuntimeError(f"Patch anchor missing for {label}: {old[:120]!r}")
    return text.replace(old, new, 1)


def must_sub(pattern: str, repl: str, text: str, label: str, flags: int = 0) -> str:
    new_text, count = re.subn(pattern, repl, text, flags=flags)
    if count == 0:
        raise RuntimeError(f"Regex anchor missing for {label}: {pattern!r}")
    return new_text


def fetch_tarball_bytes() -> bytes:
    if CACHED_TARBALL.is_file():
        return CACHED_TARBALL.read_bytes()
    print(f"Downloading Toybox {TOYBOX_VERSION} from {TOYBOX_URL}...", file=sys.stderr)
    data = urllib.request.urlopen(TOYBOX_URL).read()
    try:
        CACHED_TARBALL.parent.mkdir(parents=True, exist_ok=True)
        tmp_tgz = CACHED_TARBALL.with_suffix(".gz.tmp")
        tmp_tgz.write_bytes(data)
        tmp_tgz.replace(CACHED_TARBALL)
    except OSError:
        pass
    return data


def compile_host_tool(zig_bin: str, src: Path, out_bin: Path, include_dir: Path) -> None:
    cmd = [zig_bin, "cc", "-O2", "-I", str(include_dir), str(src), "-o", str(out_bin)]
    res = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    if res.returncode != 0:
        raise RuntimeError(f"Failed compiling {src}:\n{res.stdout}")


def generate_config_in(src_root: Path) -> str:
    out_lines = [
        "config IS_ANDROID\n\tbool\n\tdefault n\n",
        "config IS_FDPIC\n\tbool\n\tdefault n\n",
    ]
    toy_dirs = sorted(
        [p.parent for p in src_root.glob("toys/*/README")],
        key=lambda p: p.name,
        reverse=True,
    )
    for d in toy_dirs:
        c_files = sorted(d.glob("*.c"))
        if not c_files:
            continue
        readme_title = (d / "README").read_text(encoding="utf-8", errors="replace").splitlines()[0]
        out_lines.append(f'menu "{readme_title}"\n\n')
        for cf in c_files:
            out_lines.append(f"# toys/{d.name}/{cf.name}\n")
            txt = cf.read_text(encoding="utf-8", errors="replace")
            # Extract lines from first `^config [A-Z]` until `*/` (mimicking scripts/genconfig.sh)
            collecting = False
            block: list[str] = []
            for line in txt.splitlines():
                if not collecting and re.match(r"^config [A-Z]", line):
                    collecting = True
                if collecting:
                    if line.strip().startswith("*/"):
                        break
                    block.append(line)
            out_lines.append("\n".join(block) + "\n\n")
        out_lines.append("endmenu\n")
    return "".join(out_lines)


def collect_all_config_symbols(src_root: Path) -> list[str]:
    syms: list[str] = []
    seen: set[str] = set()
    files = [src_root / "Config.in"] + sorted(src_root.glob("toys/*/*.c"))
    for f in files:
        txt = f.read_text(encoding="utf-8", errors="replace")
        for m in re.finditer(r"^config\s+([A-Z0-9_]+)\b", txt, re.M):
            sym = m.group(1)
            if sym not in seen:
                seen.add(sym)
                syms.append(sym)
    for sym in ["IS_ANDROID", "IS_FDPIC"]:
        if sym not in seen:
            seen.add(sym)
            syms.append(sym)
    return syms


def generate_config_h(all_syms: list[str], enabled_syms: set[str], all_on: bool = False) -> str:
    lines: list[str] = []
    for sym in all_syms:
        is_on = (sym in enabled_syms) if not all_on else True
        if sym in ("TOYBOX_SELINUX", "TOYBOX_SMACK") and all_on:
            # Never turn on mutually exclusive LSM flags simultaneously unless safe
            is_on = (sym == "TOYBOX_LSM_NONE")
        if is_on:
            lines.append(f"#define CFG_{sym} 1")
            lines.append(f"#define USE_{sym}(...) __VA_ARGS__")
            lines.append(f"#define SKIP_{sym}(...)")
        else:
            lines.append(f"#define CFG_{sym} 0")
            lines.append(f"#define USE_{sym}(...)")
            lines.append(f"#define SKIP_{sym}(...) __VA_ARGS__")
    return "\n".join(lines) + "\n"


def generate_newtoys_h(src_root: Path) -> str:
    entries: list[tuple[str, str]] = []
    pat = re.compile(r"^(USE_[^(]+\((?:NEW|OLD)TOY\(\s*([^,\s]+)\s*,.*\))\s*$", re.M)
    for cf in sorted(src_root.glob("toys/*/*.c")):
        txt = cf.read_text(encoding="utf-8", errors="replace")
        for m in pat.finditer(txt):
            full_macro = m.group(1)
            toy_name = m.group(2)
            entries.append((toy_name, full_macro))
    # Sort strictly by ASCII / C strcmp byte order
    entries.sort(key=lambda item: item[0].encode("utf-8"))
    lines = ["USE_TOYBOX(NEWTOY(toybox, 0, TOYFLAG_STAYROOT|TOYFLAG_NOHELP))"]
    for _, full_macro in entries:
        lines.append(full_macro)
    return "\n".join(lines) + "\n"


def preprocess_flags_pass(
    zig_bin: str,
    src_root: Path,
    pass_label: str,
    config_h_text: str,
    newtoys_h_text: str,
) -> dict[str, str]:
    toy_input = (
        f"#define NEWTOY(aa,bb,cc) LTB_FLAG_ROW aa {pass_label} bb\n"
        "#define OLDTOY(...)\n"
        '#include "lib/toyflags.h"\n'
        + config_h_text
        + "\n"
        + newtoys_h_text
    )
    res = subprocess.run(
        [zig_bin, "cc", "-E", "-P", "-I", str(src_root), "-x", "c", "-"],
        input=toy_input,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    if res.returncode != 0:
        raise RuntimeError(f"zig cc -E failed during flags pass {pass_label}:\n{res.stderr}")

    out: dict[str, str] = {}
    for line in res.stdout.splitlines():
        line = line.strip()
        if not line.startswith("LTB_FLAG_ROW "):
            continue
        marker = f" {pass_label}"
        idx = line.find(marker)
        if idx < 0:
            continue
        cmd_name = line[len("LTB_FLAG_ROW "):idx].strip()
        rest = line[idx + len(marker):].strip()
        # Concatenate adjacent quoted string literals like `"a" "b"` -> `"ab"`, else `" "`
        parts = re.findall(r'"((?:\\.|[^"\\])*)"', rest)
        joined = "".join(parts)
        out[cmd_name] = f'"{joined}"' if joined else '" "'
    return out


def generate_flags_h(
    zig_bin: str,
    src_root: Path,
    all_syms: list[str],
    enabled_syms: set[str],
    config_h_text: str,
    newtoys_h_text: str,
) -> bytes:
    # Match scripts/make.sh: sed -E '/(USE|SKIP)_.*\([^)]*\)$/s/$/ __VA_ARGS__/'
    all_config_h_compat = re.sub(
        r"^#define\s+(USE|SKIP)_([A-Z0-9_]+)\(\.\.\.\).*$",
        lambda m: (
            f"#define USE_{m.group(2)}(...) __VA_ARGS__"
            if m.group(1) == "USE"
            else f"#define SKIP_{m.group(2)}(...) __VA_ARGS__"
        ),
        config_h_text,
        flags=re.M,
    )
    pass_a = preprocess_flags_pass(zig_bin, src_root, "A", config_h_text, newtoys_h_text)
    pass_b = preprocess_flags_pass(zig_bin, src_root, "B", all_config_h_compat, newtoys_h_text)

    triplets = []
    for cmd_name in sorted(pass_b.keys(), key=lambda s: s.encode("utf-8")):
        fa = pass_a.get(cmd_name, '" "')
        fb = pass_b[cmd_name]
        triplets.append(f"{cmd_name} {fa} {fb}\n")
    mkflags_input = "".join(triplets).encode("utf-8")

    with tempfile.TemporaryDirectory() as td:
        mkflags_bin = Path(td) / "mkflags"
        compile_host_tool(zig_bin, src_root / "scripts" / "mkflags.c", mkflags_bin, src_root)
        res = subprocess.run(
            [str(mkflags_bin)],
            input=mkflags_input,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        if res.returncode != 0:
            raise RuntimeError(f"mkflags failed:\n{res.stderr.decode('utf-8', 'replace')}")
        return res.stdout


def generate_globals_h(toy_files: list[Path]) -> str:
    structs: list[str] = []
    union_fields: list[str] = []
    for cf in toy_files:
        txt = cf.read_text(encoding="utf-8", errors="replace")
        m_for = re.search(r"^#define[ \t]+FOR_([^\s]+)", txt, re.M)
        if not m_for:
            continue
        cmd = m_for.group(1)
        m_glob = re.search(r"^GLOBALS\(([\s\S]*?)^\)", txt, re.M)
        if not m_glob:
            continue
        body = m_glob.group(1)
        structs.append(f"struct {cmd}_data {{{body}}};\n")
        union_fields.append(f"\tstruct {cmd}_data {cmd};")

    return (
        "".join(structs)
        + "\nextern _Thread_local union global_union {\n"
        + "\n".join(union_fields)
        + "\n} this;\n"
    )


def generate_tags_h(src_root: Path) -> str:
    out_lines: list[str] = []
    pat = re.compile(r"TAGGED_ARRAY\(\s*([^,\s]+)\s*,([\s\S]*?)^\)", re.M)
    for cf in sorted(src_root.glob("toys/*/*.c")):
        txt = cf.read_text(encoding="utf-8", errors="replace")
        for m in pat.finditer(txt):
            head = m.group(1)
            body = m.group(2)
            names = re.findall(r'\{\s*"([^"]+)"', body)
            for idx, nm in enumerate(names):
                clean = re.sub(r"[^A-Za-z0-9_]", "_", nm)
                macro = f"{head}_{clean}"
                ll = "LL" if idx >= 31 else ""
                out_lines.append(f"#define {macro:<32s} {idx}")
                out_lines.append(f"#define _{macro:<31s} (1{ll}<<{idx})")
    return "\n".join(out_lines) + ("\n" if out_lines else "")


def generate_help_h(zig_bin: str, src_root: Path, config_in_text: str) -> str:
    # Write temporary Config.in under generated/ inside scratch copy of config files
    with tempfile.TemporaryDirectory() as td:
        td_p = Path(td)
        (td_p / "generated").mkdir(parents=True, exist_ok=True)
        shutil.copy2(src_root / "Config.in", td_p / "Config.in")
        (td_p / "generated" / "Config.in").write_text(config_in_text, encoding="utf-8")
        kconfig_bin = td_p / "kconfig"
        compile_host_tool(zig_bin, src_root / "scripts" / "kconfig.c", kconfig_bin, src_root)
        res = subprocess.run(
            [str(kconfig_bin), "-h"],
            cwd=str(td_p),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        if res.returncode != 0:
            raise RuntimeError(f"kconfig -h failed:\n{res.stderr}")
        return res.stdout


def patch_vendor_sources(dst: Path, copied_toy_files: list[Path]) -> None:
    # 1. toys.h
    toys_h = dst / "toys.h"
    t = toys_h.read_text(encoding="utf-8")
    t = must_replace(
        t,
        '#include "lib/lib.h"',
        '#include "lightning_toybox_shim.h"\n#include "lib/lib.h"',
        "toys.h include shim",
    )
    t = must_replace(
        t,
        "extern struct toy_context {",
        "extern _Thread_local struct toy_context {",
        "toys.h TLS toys",
    )
    t = must_replace(
        t,
        "extern char **environ, toybuf[4096], libbuf[4096];",
        "extern _Thread_local char toybuf[4096], libbuf[4096];",
        "toys.h TLS toybuf/libbuf",
    )
    toys_h.write_text(t, encoding="utf-8")

    # 2. main.c
    main_c = dst / "main.c"
    t = main_c.read_text(encoding="utf-8")
    t = must_replace(
        t,
        "struct toy_list toy_list[] = {\n#include \"generated/newtoys.h\"\n};",
        "struct toy_list toy_list[] = {\n#include \"generated/newtoys.h\"\n};\nconst int ltb_toy_list_count = ARRAY_LEN(toy_list);",
        "main.c ltb_toy_list_count",
    )
    t = must_replace(
        t,
        "struct toy_context toys;\nunion global_union this;\nchar toybuf[4096], libbuf[4096];",
        "_Thread_local struct toy_context toys;\n_Thread_local union global_union this;\n_Thread_local char toybuf[4096], libbuf[4096];",
        "main.c _Thread_local globals",
    )
    t = must_replace(
        t,
        "    // Try user's locale, but if that isn't UTF-8 merge in a UTF-8 locale's\n"
        "    // character type data. (Fall back to en_US for MacOS.)\n"
        '    setlocale(LC_CTYPE, "");\n'
        '    if (strcmp("UTF-8", nl_langinfo(CODESET)))\n'
        '      uselocale(newlocale(LC_CTYPE_MASK, "C.UTF-8", 0) ? :\n'
        '        newlocale(LC_CTYPE_MASK, "en_US.UTF-8", 0));',
        "    ltb_apply_utf8_locale();",
        "main.c ltb_apply_utf8_locale",
    )
    t = must_replace(
        t,
        "int main(int argc, char *argv[])\n{\n"
        "  // Nommu has special reentry path, !stacktop = \"vfork/exec self happened\"\n"
        "  if (!CFG_TOYBOX_FORK && (0x80 & **argv)) **argv &= 0x7f;",
        "int ltb_toybox_main_entry(int argc, char *argv[])\n{\n"
        "  // Nommu has special reentry path, !stacktop = \"vfork/exec self happened\"\n"
        "  if (0x80 & **argv) **argv &= 0x7f;",
        "main.c ltb_toybox_main_entry",
    )
    main_c.write_text(t, encoding="utf-8")

    # 3. lib/env.c
    env_c = dst / "lib" / "env.c"
    t = env_c.read_text(encoding="utf-8")
    t = must_replace(
        t,
        "extern char **environ;\n",
        "/* environ provided by lightning_toybox_shim.h */\n",
        "lib/env.c remove extern environ",
    )
    env_c.write_text(t, encoding="utf-8")

    # 4. lib/portability.c
    port_c = dst / "lib" / "portability.c"
    t = port_c.read_text(encoding="utf-8")
    t = must_replace(
        t,
        "#if CFG_TOYBOX_FORK\npid_t xfork(void)\n{\n  pid_t pid = fork();\n\n  if (pid < 0) perror_exit(\"fork\");\n\n  return pid;\n}\n#endif",
        "#if CFG_TOYBOX_FORK\npid_t xfork(void)\n{\n  errno = ENOSYS;\n  perror_exit(\"fork\");\n  return -1;\n}\n#endif",
        "lib/portability.c stub xfork",
    )
    t = must_replace(
        t,
        "#if defined(__APPLE__)\n#include <sys/disk.h>\nint get_block_device_size(int fd, unsigned long long* size)\n{\n"
        "  unsigned long block_size, block_count;\n\n"
        "  if (!ioctl(fd, DKIOCGETBLOCKSIZE, &block_size) &&\n"
        "      !ioctl(fd, DKIOCGETBLOCKCOUNT, &block_count)) {\n"
        "    *size = block_count * block_size;\n    return 1;\n  }\n  return 0;\n}",
        "#if defined(__APPLE__) && (!defined(TARGET_OS_IPHONE) || !TARGET_OS_IPHONE)\n#include <sys/disk.h>\n"
        "int get_block_device_size(int fd, unsigned long long* size)\n{\n"
        "  unsigned long block_size, block_count;\n\n"
        "  if (!ioctl(fd, DKIOCGETBLOCKSIZE, &block_size) &&\n"
        "      !ioctl(fd, DKIOCGETBLOCKCOUNT, &block_count)) {\n"
        "    *size = block_count * block_size;\n    return 1;\n  }\n  return 0;\n}",
        "lib/portability.c guard sys/disk.h on macOS",
    )
    # Also ensure TargetConditionals.h is included on __APPLE__ at top of portability.c
    t = must_replace(
        t,
        '#include "toys.h"\n',
        '#include "toys.h"\n#ifdef __APPLE__\n#include <TargetConditionals.h>\n#endif\n',
        "lib/portability.c TargetConditionals.h",
    )
    # Remove __APPLE__ setitimer-based timer_create / timer_settime if present
    t = must_replace(
        t,
        "  return setitimer(ITIMER_REAL, &mangled, NULL);",
        "  (void)mangled;\n  return 0;",
        "lib/portability.c remove setitimer",
    )
    port_c.write_text(t, encoding="utf-8")

    # 5. lib/lib.c
    lib_c = dst / "lib" / "lib.c"
    t = lib_c.read_text(encoding="utf-8")
    for old_decl, new_decl in [
        ("static void (*do_lines_bridge)(char **pline, long len);",
         "static _Thread_local void (*do_lines_bridge)(char **pline, long len);"),
        ("static char *tempfile2zap;",
         "static _Thread_local char *tempfile2zap;"),
        ("  static struct pwuidbuf_list *pwuidbuf;\n  static time_t passtime;",
         "  static _Thread_local struct pwuidbuf_list *pwuidbuf;\n"
         "  static _Thread_local time_t passtime;\n"
         "  static _Thread_local unsigned ltb_ep = 0;\n"
         "  if (ltb_ep != ltb_tls_epoch) { ltb_ep = ltb_tls_epoch; pwuidbuf = 0; passtime = 0; }"),
        ("  static struct grgidbuf_list *grgidbuf;\n  static time_t grptime;",
         "  static _Thread_local struct grgidbuf_list *grgidbuf;\n"
         "  static _Thread_local time_t grptime;\n"
         "  static _Thread_local unsigned ltb_ep = 0;\n"
         "  if (ltb_ep != ltb_tls_epoch) { ltb_ep = ltb_tls_epoch; grgidbuf = 0; grptime = 0; }"),
        ("static char unum[12];",
         "static _Thread_local char unum[12];"),
        ("static char gnum[12];",
         "static _Thread_local char gnum[12];"),
    ]:
        t = must_replace(t, old_s if False else old_decl, new_decl, f"lib/lib.c TLS {old_decl}")
    t += (
        "\nvoid ltb_reset_lib_tls(void)\n"
        "{\n"
        "  do_lines_bridge = 0;\n"
        "  tempfile2zap = 0;\n"
        "}\n"
    )
    lib_c.write_text(t, encoding="utf-8")

    # 6. lib/xwrap.c
    xwrap_c = dst / "lib" / "xwrap.c"
    t = xwrap_c.read_text(encoding="utf-8")
    t = must_replace(
        t,
        "void _xexit(void)\n{\n  if (toys.rebound) siglongjmp(*toys.rebound, 1);\n\n  _exit(toys.exitval);\n}",
        "void _xexit(void)\n{\n  if (toys.rebound) {\n    sigjmp_buf *jb = toys.rebound;\n    toys.rebound = 0;\n    siglongjmp(*jb, 1);\n  }\n\n  ltb_abort_thread(toys.exitval);\n}",
        "lib/xwrap.c _xexit",
    )
    # Replace xvdaemon() body cleanly
    t = must_sub(
        r"void xvdaemon\(void\)\s*\{[\s\S]*?\n  dup2\(0, 2\);\n\}",
        "void xvdaemon(void)\n{\n  error_exit(\"daemonize unsupported on this platform\");\n}",
        t,
        "lib/xwrap.c xvdaemon",
    )
    # Replace xexec() body
    t = must_sub(
        r"void xexec\(char \*\*argv\)\s*\{[\s\S]*?\n  xexit\(\);\n\}",
        "void xexec(char **argv)\n{\n  ltb_xexec(argv);\n}",
        t,
        "lib/xwrap.c xexec",
    )
    # Replace xpopen_setup() body
    t = must_sub(
        r"pid_t xpopen_setup\(char \*\*argv, int \*pipes, void \(\*callback\)\(char \*\*argv\)\)\s*\{[\s\S]*?\n  return pid;\n\}",
        "pid_t xpopen_setup(char **argv, int *pipes, void (*callback)(char **argv))\n{\n  return ltb_xpopen_setup(argv, pipes, callback);\n}",
        t,
        "lib/xwrap.c xpopen_setup",
    )
    # Route xabspath() via sandbox-safe ltb_xabspath()
    t = must_sub(
        r"char \*xabspath\(char \*path, int flags\)\s*\{[\s\S]*?\nerror:[\s\S]*?\n  return 0;\n\}",
        "char *xabspath(char *path, int flags)\n{\n  return ltb_xabspath(path, flags);\n}",
        t,
        "lib/xwrap.c xabspath",
    )
    xwrap_c.write_text(t, encoding="utf-8")

    # 7. toys/pending/awk.c
    awk_c = dst / "toys" / "pending" / "awk.c"
    if awk_c.is_file():
        t = awk_c.read_text(encoding="utf-8")
        for old_s, new_s in [
            ("static struct zvalue uninit_zvalue = ZVINIT(0, 0.0, 0);",
             "static _Thread_local struct zvalue uninit_zvalue = ZVINIT(0, 0.0, 0);"),
            ("static struct zvalue uninit_string_zvalue = ZVINIT(0, 0.0, 0);",
             "static _Thread_local struct zvalue uninit_string_zvalue = ZVINIT(0, 0.0, 0);"),
            ("static struct symtab_slot locals_ent;",
             "static const struct symtab_slot locals_ent;"),
            ("static struct symtab_slot global_ent;",
             "static const struct symtab_slot global_ent;"),
            ("static struct functab_slot func_ent;",
             "static const struct functab_slot func_ent;"),
            ("static int recovering = 0;",
             "static _Thread_local int recovering = 0;"),
            ("  static double prev_seed;\n  double r = prev_seed;",
             "  static _Thread_local double prev_seed;\n"
             "  static _Thread_local unsigned ltb_ep = 0;\n"
             "  if (ltb_ep != ltb_tls_epoch) { ltb_ep = ltb_tls_epoch; prev_seed = 0.0; }\n"
             "  double r = prev_seed;"),
            ("static struct zfile badfile_obj, *badfile = &badfile_obj;",
             "static _Thread_local struct zfile badfile_obj;\n#define badfile (&badfile_obj)"),
            ('  setlocale(LC_NUMERIC, "");\n',
             "  /* keep host LC_NUMERIC untouched in multi-threaded embed */\n"),
            ("  TT.pbuf = toybuf;",
             "  uninit_string_zvalue = uninit_zvalue;\n"
             "  recovering = 0;\n"
             "  memset(&badfile_obj, 0, sizeof(badfile_obj));\n"
             "  TT.pbuf = toybuf;"),
        ]:
            t = must_replace(t, old_s, new_s, f"awk.c {old_s[:40]}")
        awk_c.write_text(t, encoding="utf-8")

    # 8. toys/other/readelf.c
    readelf_c = dst / "toys" / "other" / "readelf.c"
    if readelf_c.is_file():
        t = readelf_c.read_text(encoding="utf-8")
        t = must_replace(
            t,
            "static char unknown[20];",
            "static _Thread_local char unknown[20];",
            "readelf.c TLS unknown",
        )
        readelf_c.write_text(t, encoding="utf-8")

    # 9. toys/pending/xzcat.c
    xzcat_c = dst / "toys" / "pending" / "xzcat.c"
    if xzcat_c.is_file():
        t = xzcat_c.read_text(encoding="utf-8")
        for old_s, new_s in [
            ("static unsigned xz_crc32_table[256];", "static _Thread_local unsigned xz_crc32_table[256];"),
            ("static uint64_t xz_crc64_table[256];", "static _Thread_local uint64_t xz_crc64_table[256];"),
            ("static char out[BUFSIZ];", "static _Thread_local char out[BUFSIZ];"),
        ]:
            t = must_replace(t, old_s, new_s, f"xzcat.c {old_s}")
        xzcat_c.write_text(t, encoding="utf-8")

    # 10. Ternary function-pointer `(cond ? stat : lstat)` / `(cond ? lstat : stat)` sites
    for rel in [
        "toys/other/stat.c",
        "toys/pending/diff.c",
        "toys/posix/cpio.c",
        "toys/posix/file.c",
        "toys/posix/ln.c",
        "toys/posix/test.c",
    ]:
        fp = dst / rel
        if not fp.is_file():
            continue
        t = fp.read_text(encoding="utf-8")
        t2 = re.sub(r"\?\s*stat\s*:\s*lstat\b", "? ltb_stat : ltb_lstat", t)
        t2 = re.sub(r"\?\s*lstat\s*:\s*stat\b", "? ltb_lstat : ltb_stat", t2)
        if t2 == t:
            raise RuntimeError(f"Expected (? stat : lstat) ternary replacement in {rel}")
        fp.write_text(t2, encoding="utf-8")

    # 11. toys/posix/xargs.c: replace XVFORK child block
    xargs_c = dst / "toys" / "posix" / "xargs.c"
    if xargs_c.is_file():
        t = xargs_c.read_text(encoding="utf-8")
        t = must_sub(
            r"if \(!\(pid = XVFORK\(\)\)\) \{\n"
            r"\s*if \(!TT\.a\) close\(0\);\n"
            r"\s*if \(TT\.process_slot_var\)\n"
            r"\s*xsetenv\(xmprintf\(\"%s=%d\", TT\.process_slot_var, slot\), 0\);\n"
            r"\s*xopen_stdio\(FLAG\(o\) \? \"/dev/tty\" : \"/dev/null\", O_RDONLY\|O_CLOEXEC\);\n"
            r"\s*xexec\(out\);\n\s*\}",
            "if (TT.process_slot_var) xsetenv(xmprintf(\"%s=%d\", TT.process_slot_var, slot), 0);\n"
            "    pid = ltb_xargs_spawn(out, TT.a ? 1 : 0, FLAG(o) ? 1 : 0);\n"
            "    if (pid < 0) perror_exit(\"exec %s\", *out);",
            t,
            "xargs.c XVFORK replacement",
        )
        xargs_c.write_text(t, encoding="utf-8")

    # 12. toys/posix/time.c: replace XVFORK child block
    time_c = dst / "toys" / "posix" / "time.c"
    if time_c.is_file():
        t = time_c.read_text(encoding="utf-8")
        t = must_replace(
            t,
            "if (!(pid = XVFORK())) xexec(toys.optargs);",
            "if ((pid = xpopen_both(toys.optargs, 0)) < 0) perror_exit(\"exec %s\", *toys.optargs);",
            "time.c XVFORK replacement",
        )
        time_c.write_text(t, encoding="utf-8")

    # 13. toys/posix/env.c: replace execve() calls
    env_toy = dst / "toys" / "posix" / "env.c"
    if env_toy.is_file():
        t = env_toy.read_text(encoding="utf-8")
        t = t.replace("execve(sl->str, ev, ee ? : environ);", "ltb_execve_and_exit(sl->str, ev, ee ? : environ);")
        t = t.replace("} else execve(ex, ev, ee ? : environ);", "} else ltb_execve_and_exit(ex, ev, ee ? : environ);")
        if "execve(" in t:
            raise RuntimeError("Residual execve() in toys/posix/env.c")
        env_toy.write_text(t, encoding="utf-8")

    # 14. toys/other/timeout.c: replace SIGCHLD/sigsetjmp loop with monotonic waitpid polling
    timeout_c = dst / "toys" / "other" / "timeout.c"
    if timeout_c.is_file():
        t = timeout_c.read_text(encoding="utf-8")
        new_body = """void timeout_main(void)
{
  int ii, nextsig = SIGTERM, killed_first = 0;
  struct timespec tts, kts, now_ts, end_ts;
  long long deadline_ns, kill_ns = 0;

  toys.exitval = 125;
  xparsetimespec(*toys.optargs, &tts);
  if (TT.k) xparsetimespec(TT.k, &kts);
  if (TT.s && -1==(nextsig = sig_to_num(TT.s))) error_exit("bad -s: '%s'",TT.s);

  toys.exitval = 0;
  TT.fds[0] = 0;
  TT.fds[1] = -1;
  TT.pid = xpopen_setup(toys.optargs+1, FLAG(i) ? TT.fds : 0, 0);
  if (TT.pid < 0) perror_exit("exec %s", toys.optargs[1]);

  clock_gettime(CLOCK_MONOTONIC, &now_ts);
  deadline_ns = (long long)now_ts.tv_sec*1000000000LL + now_ts.tv_nsec +
    (long long)tts.tv_sec*1000000000LL + tts.tv_nsec;

  for (;;) {
    int status = 0;
    pid_t wp = waitpid(TT.pid, &status, WNOHANG);
    if (wp == TT.pid) {
      TT.rc = WIFEXITED(status) ? WEXITSTATUS(status) : WTERMSIG(status)+128;
      break;
    }

    if (FLAG(i) && TT.fds[1] >= 0) {
      TT.pfd.fd = TT.fds[1];
      TT.pfd.events = POLLIN;
      if (poll(&TT.pfd, 1, 10) > 0 && (TT.pfd.revents & POLLIN)) {
        ii = read(TT.fds[1], toybuf, sizeof(toybuf));
        if (ii > 0) {
          writeall(1, toybuf, ii);
          clock_gettime(CLOCK_MONOTONIC, &now_ts);
          deadline_ns = (long long)now_ts.tv_sec*1000000000LL + now_ts.tv_nsec +
            (long long)tts.tv_sec*1000000000LL + tts.tv_nsec;
          continue;
        }
      }
    } else {
      struct timespec slp = { 0, 10000000L };
      nanosleep(&slp, 0);
    }

    clock_gettime(CLOCK_MONOTONIC, &end_ts);
    long long cur_ns = (long long)end_ts.tv_sec*1000000000LL + end_ts.tv_nsec;
    if (!killed_first && cur_ns >= deadline_ns) {
      if (FLAG(v))
        perror_msg("sending signal %s to command %s", num_to_sig(nextsig),
          toys.optargs[1]);
      toys.exitval = (nextsig==9) ? 137 : 124;
      kill(TT.pid, nextsig);
      killed_first = 1;
      if (!TT.k || nextsig==SIGKILL) {
        int st = 0;
        if (waitpid(TT.pid, &st, 0) == TT.pid)
          TT.rc = WIFEXITED(st) ? WEXITSTATUS(st) : WTERMSIG(st)+128;
        break;
      }
      kill_ns = cur_ns + (long long)kts.tv_sec*1000000000LL + kts.tv_nsec;
    } else if (killed_first && cur_ns >= kill_ns) {
      kill(TT.pid, SIGKILL);
      int st = 0;
      if (waitpid(TT.pid, &st, 0) == TT.pid)
        TT.rc = WIFEXITED(st) ? WEXITSTATUS(st) : WTERMSIG(st)+128;
      break;
    }
  }

  if (FLAG(i) && TT.fds[1] >= 0) close(TT.fds[1]);
  if (FLAG(preserve_status) || !toys.exitval) toys.exitval = TT.rc;
}
"""
        t = must_sub(
            r"void timeout_main\(void\)\s*\{[\s\S]*$",
            new_body,
            t,
            "timeout.c replace timeout_main",
        )
        timeout_c.write_text(t, encoding="utf-8")

    _ = copied_toy_files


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
    parser = argparse.ArgumentParser(description="Prepare vendored Toybox 0.8.15 C tree")
    parser.add_argument("--output", type=Path, default=VENDOR_TOYBOX, help="Target output directory")
    parser.add_argument("--no-patch", action="store_true", help="Skip applying patches/toybox/toybox-0.8.15-lightning.patch")
    args = parser.parse_args()

    out_dir = args.output.resolve()
    zig_bin = shutil.which("zig")
    if not zig_bin:
        raise RuntimeError("`zig` binary not found in PATH")

    raw_tar = fetch_tarball_bytes()
    tf = tarfile.open(fileobj=io.BytesIO(raw_tar), mode="r:gz")

    with tempfile.TemporaryDirectory() as stage_td:
        stage_root = Path(stage_td) / f"toybox-{TOYBOX_VERSION}"
        # Extract full source into stage_td
        tf.extractall(path=stage_td, filter="data")

        macos_cfg = (stage_root / "scripts" / "macos_miniconfig").read_text(encoding="utf-8")
        macos_enabled = {
            m.group(1) for m in re.finditer(r"^CONFIG_([A-Z0-9_]+)=y\b", macos_cfg, re.M)
        }
        enabled_syms = (macos_enabled | EXTRA_ENABLED_CONFIGS) - EXCLUDED_CONFIGS

        all_syms = collect_all_config_symbols(stage_root)
        config_in_text = generate_config_in(stage_root)
        config_h_text = generate_config_h(all_syms, enabled_syms, all_on=False)
        newtoys_h_text = generate_newtoys_h(stage_root)
        flags_h_bytes = generate_flags_h(
            zig_bin, stage_root, all_syms, enabled_syms, config_h_text, newtoys_h_text
        )
        tags_h_text = generate_tags_h(stage_root)
        help_h_text = generate_help_h(zig_bin, stage_root, config_in_text)

        # Preserve lightning_toybox_shim.{h,c} across rebuilds
        preserved: dict[str, bytes] = {}
        for keep_name in ("lightning_toybox_shim.h", "lightning_toybox_shim.c"):
            patch_shim = PATCHES_TOYBOX / keep_name
            kp = out_dir / keep_name
            if patch_shim.is_file():
                preserved[keep_name] = patch_shim.read_bytes()
            elif kp.is_file():
                preserved[keep_name] = kp.read_bytes()

        if out_dir.exists():
            shutil.rmtree(out_dir)
        (out_dir / "lib").mkdir(parents=True, exist_ok=True)
        (out_dir / "generated").mkdir(parents=True, exist_ok=True)

        # Copy license, top-level headers & main.c, lib/*.{c,h}
        for top_name in ("LICENSE", "toys.h", "main.c"):
            shutil.copy2(stage_root / top_name, out_dir / top_name)
        for lp in sorted((stage_root / "lib").iterdir()):
            if lp.suffix in (".c", ".h"):
                shutil.copy2(lp, out_dir / "lib" / lp.name)

        # Copy only C files defining enabled NEWTOY/OLDTOY configs
        copied_toy_files: list[Path] = []
        rel_toy_files: list[str] = []
        for cf in sorted(stage_root.glob("toys/*/*.c")):
            txt = cf.read_text(encoding="utf-8", errors="replace")
            defined = set(re.findall(r"USE_([A-Z0-9_]+)\((?:NEW|OLD)TOY", txt))
            if defined & enabled_syms:
                rel = cf.relative_to(stage_root)
                dest_file = out_dir / rel
                dest_file.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(cf, dest_file)
                copied_toy_files.append(dest_file)
                rel_toy_files.append(str(rel))

        # Copy any .h files in toys/ if present
        for hf in sorted(stage_root.glob("toys/*/*.h")):
            rel = hf.relative_to(stage_root)
            dest_file = out_dir / rel
            dest_file.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(hf, dest_file)

        globals_h_text = generate_globals_h(copied_toy_files)

        (out_dir / "generated" / "config.h").write_text(config_h_text, encoding="utf-8")
        (out_dir / "generated" / "newtoys.h").write_text(newtoys_h_text, encoding="utf-8")
        (out_dir / "generated" / "flags.h").write_bytes(flags_h_bytes)
        (out_dir / "generated" / "globals.h").write_text(globals_h_text, encoding="utf-8")
        (out_dir / "generated" / "tags.h").write_text(tags_h_text, encoding="utf-8")
        (out_dir / "generated" / "help.h").write_text(help_h_text, encoding="utf-8")

        for keep_name, data in preserved.items():
            (out_dir / keep_name).write_bytes(data)

        patch_vendor_sources(out_dir, copied_toy_files)

        if not args.no_patch:
            apply_patch(out_dir, PATCHES_TOYBOX / f"toybox-{TOYBOX_VERSION}-lightning.patch")

        lib_c_files = sorted(f"lib/{p.name}" for p in (out_dir / "lib").glob("*.c"))
        all_c_files = ["lightning_toybox_shim.c", "main.c"] + lib_c_files + sorted(rel_toy_files)
        print(f"Prepared {out_dir} ({len(all_c_files)} C files).", file=sys.stderr)


if __name__ == "__main__":
    main()
