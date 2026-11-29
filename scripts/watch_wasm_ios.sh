#!/usr/bin/env bash
set -euo pipefail

# Watches Lightning's `src/`, `plugins/`, and `build.zig`, recompiles
# `zig-out/wasm/lightning_guest.wasm` (`"ZWHM"`) and/or `zig-out/wasm-plugins/*.wasm`
# (`"ZWPL"`), and pushes live updates over TCP port 4949 to iOS / Android / desktop hosts.

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

exec python3 - "$ROOT_DIR" "$@" <<'PY'
import argparse
import os
import pathlib
import socket
import struct
import subprocess
import sys
import time

DEFAULT_PORT = 4949
MAGIC_APP = b"ZWHM"
MAGIC_PLUGIN = b"ZWPL"


def scan_mtimes(dirs, exts):
    state = {}
    for d in dirs:
        p = pathlib.Path(d)
        if p.is_file():
            try:
                state[str(p)] = p.stat().st_mtime_ns
            except OSError:
                pass
            continue
        if not p.exists():
            continue
        for root, _, files in os.walk(p):
            if ".zig-cache" in root or "zig-out" in root:
                continue
            for fn in files:
                if any(fn.endswith(ext) for ext in exts):
                    fp = os.path.join(root, fn)
                    try:
                        state[fp] = os.stat(fp).st_mtime_ns
                    except OSError:
                        pass
    return state


def scan_plugin_bins():
    out = {}
    pdir = pathlib.Path("zig-out/wasm-plugins")
    if not pdir.exists():
        return out
    for fp in sorted(pdir.glob("*.wasm")):
        try:
            out[fp.name] = (fp.stat().st_mtime_ns, fp.stat().st_size, fp)
        except OSError:
            pass
    return out


def pack_app_frame(wasm_bytes: bytes) -> bytes:
    return MAGIC_APP + struct.pack("<I", len(wasm_bytes)) + wasm_bytes


def pack_plugin_frame(filename: str, wasm_bytes: bytes) -> bytes:
    name_b = filename.encode("utf-8")
    return MAGIC_PLUGIN + struct.pack("<H", len(name_b)) + name_b + struct.pack("<I", len(wasm_bytes)) + wasm_bytes


def recv_reply(sock: socket.socket):
    sock.settimeout(5.0)
    hdr = b""
    while len(hdr) < 3:
        chunk = sock.recv(3 - len(hdr))
        if not chunk:
            return (1, "connection closed")
        hdr += chunk
    status = hdr[0]
    msg_len = struct.unpack("<H", hdr[1:3])[0]
    msg = b""
    while len(msg) < msg_len:
        chunk = sock.recv(msg_len - len(msg))
        if not chunk:
            break
        msg += chunk
    return (status, msg.decode("utf-8", errors="replace"))


def push_frames_direct(host: str, port: int, frames: list[bytes]) -> bool:
    try:
        with socket.create_connection((host, port), timeout=5.0) as s:
            for idx, frame in enumerate(frames):
                s.sendall(frame)
                status, msg = recv_reply(s)
                if status != 0:
                    print(f"[watch-wasm] Target error on frame {idx}: {msg}", file=sys.stderr, flush=True)
                    return False
            return True
    except OSError as exc:
        print(f"[watch-wasm] Connect to {host}:{port} failed: {exc}", file=sys.stderr, flush=True)
        return False


def build_guest() -> bytes | None:
    t0 = time.monotonic()
    print("[watch-wasm] Building zig-out/wasm/lightning_guest.wasm...", flush=True)
    res = subprocess.run(["zig", "build", "wasm-guest"])
    if res.returncode != 0:
        print("[watch-wasm] zig build wasm-guest failed", file=sys.stderr, flush=True)
        return None
    wasm_path = pathlib.Path("zig-out/wasm/lightning_guest.wasm")
    data = wasm_path.read_bytes()
    dt = (time.monotonic() - t0) * 1000.0
    print(f"[watch-wasm] Built lightning_guest.wasm ({len(data)} bytes) in {dt:.0f} ms", flush=True)
    return data


def build_plugins() -> dict[str, tuple[int, int, pathlib.Path]]:
    t0 = time.monotonic()
    print("[watch-wasm] Building zig-out/wasm-plugins/*.wasm...", flush=True)
    res = subprocess.run(["zig", "build", "wasm-plugins"])
    if res.returncode != 0:
        print("[watch-wasm] zig build wasm-plugins failed", file=sys.stderr, flush=True)
        return {}
    dt = (time.monotonic() - t0) * 1000.0
    bins = scan_plugin_bins()
    print(f"[watch-wasm] Built {len(bins)} .wasm plugins in {dt:.0f} ms", flush=True)
    return bins


def main():
    root_dir = sys.argv[1]
    os.chdir(root_dir)

    parser = argparse.ArgumentParser(description="Watch Lightning sources & plugins and push .wasm over TCP")
    parser.add_argument("--host", default=os.environ.get("LIGHTNING_WASM_TARGET", "127.0.0.1"))
    parser.add_argument("--port", type=int, default=int(os.environ.get("LIGHTNING_WASM_PORT", str(DEFAULT_PORT))))
    parser.add_argument("--listen", action="store_true", help="Listen for reverse connections from iOS/Android")
    parser.add_argument("--once", action="store_true", help="Build and push once, then exit")
    parser.add_argument("--plugins-only", action="store_true", help="Only build/watch plugins/")
    parser.add_argument("--interval", type=float, default=0.35)
    args = parser.parse_args(sys.argv[2:])

    listen_sock = None
    clients: list[socket.socket] = []
    if args.listen:
        listen_sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        listen_sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        listen_sock.bind(("0.0.0.0", args.port))
        listen_sock.listen(4)
        listen_sock.setblocking(False)
        print(f"[watch-wasm] Reverse-listen mode active on 0.0.0.0:{args.port}", flush=True)

    def broadcast_frames(frames: list[bytes]):
        if not frames:
            return
        if args.listen:
            alive = []
            for c in clients:
                try:
                    c.setblocking(True)
                    for fr in frames:
                        c.sendall(fr)
                        st, msg = recv_reply(c)
                        if st != 0:
                            print(f"[watch-wasm] Device error: {msg}", file=sys.stderr, flush=True)
                    c.setblocking(False)
                    alive.append(c)
                except OSError:
                    try:
                        c.close()
                    except OSError:
                        pass
            clients[:] = alive
        else:
            ok = push_frames_direct(args.host, args.port, frames)
            if ok:
                print(f"[watch-wasm] Pushed {len(frames)} module(s) to {args.host}:{args.port}", flush=True)

    def build_initial_frames():
        frames = []
        pbins = build_plugins()
        for name, (_, _, fp) in pbins.items():
            frames.append(pack_plugin_frame(name, fp.read_bytes()))
        if not args.plugins_only:
            gbytes = build_guest()
            if gbytes:
                frames.append(pack_app_frame(gbytes))
        return frames, pbins

    init_frames, prev_pbins = build_initial_frames()
    if args.once:
        if not args.listen:
            sys.exit(0 if push_frames_direct(args.host, args.port, init_frames) else 1)
        return

    if not args.listen and init_frames:
        broadcast_frames(init_frames)

    prev_app_src = {} if args.plugins_only else scan_mtimes(["src", "build.zig"], [".zig"])
    prev_plug_src = scan_mtimes(["plugins", "build.zig"], [".zig"])

    print("[watch-wasm] Watching src/ and plugins/ for changes (Ctrl+C to stop)...", flush=True)
    while True:
        if listen_sock is not None:
            while True:
                try:
                    conn, addr = listen_sock.accept()
                    print(f"[watch-wasm] Device connected from {addr[0]}:{addr[1]}", flush=True)
                    conn.setblocking(True)
                    frames = []
                    for name, (_, _, fp) in scan_plugin_bins().items():
                        frames.append(pack_plugin_frame(name, fp.read_bytes()))
                    if not args.plugins_only:
                        gp = pathlib.Path("zig-out/wasm/lightning_guest.wasm")
                        if gp.exists():
                            frames.append(pack_app_frame(gp.read_bytes()))
                    try:
                        for fr in frames:
                            conn.sendall(fr)
                            recv_reply(conn)
                        conn.setblocking(False)
                        clients.append(conn)
                    except OSError:
                        conn.close()
                except BlockingIOError:
                    break

        cur_plug_src = scan_mtimes(["plugins", "build.zig"], [".zig"])
        if cur_plug_src != prev_plug_src:
            prev_plug_src = cur_plug_src
            new_bins = build_plugins()
            plug_frames = []
            for name, meta in new_bins.items():
                if name not in prev_pbins or meta[0] != prev_pbins[name][0] or meta[1] != prev_pbins[name][1]:
                    plug_frames.append(pack_plugin_frame(name, meta[2].read_bytes()))
            if not plug_frames and new_bins:
                for name, meta in new_bins.items():
                    plug_frames.append(pack_plugin_frame(name, meta[2].read_bytes()))
            prev_pbins = new_bins
            broadcast_frames(plug_frames)

        if not args.plugins_only:
            cur_app_src = scan_mtimes(["src", "build.zig"], [".zig"])
            if cur_app_src != prev_app_src:
                prev_app_src = cur_app_src
                gbytes = build_guest()
                if gbytes:
                    broadcast_frames([pack_app_frame(gbytes)])

        time.sleep(args.interval)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        print("\n[watch-wasm] Stopped.")
PY
