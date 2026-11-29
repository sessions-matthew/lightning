#!/usr/bin/env bash
set -euo pipefail

# Cross-compiles Lightning for WebAssembly / HTML5 (wasm32-emscripten)
# and packages `zig-out/web/` with SkiaSharp WebGL2 + preloaded icons & .wasm plugins.

CMD="${1:-build}"
PARAM="${2:-}"

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

if ! command -v em++ >/dev/null 2>&1; then
    echo "Error: Emscripten compiler 'em++' not found in PATH."
    echo "Install via Homebrew: brew install emscripten"
    exit 1
fi

SKIA_WASM_LIB="vendor/skiasharp/lib/web/libSkiaSharp.a"
if [[ ! -f "$SKIA_WASM_LIB" ]]; then
    echo "==> Fetching WebAssembly SkiaSharp prebuilt library..."
    ./scripts/fetch_web_skiasharp.sh
fi

WEB_OUT_DIR="zig-out/web"
mkdir -p "$WEB_OUT_DIR"

EXTRA_LINK_FLAGS=()
ZIG_OPT="-Doptimize=${OPTIMIZE:-ReleaseFast}"
EM_OPT="-O3"

if [[ "$CMD" == "debug" || "$CMD" == "profile" || "${DEBUG:-0}" == "1" ]]; then
    EXTRA_LINK_FLAGS=("-g2" "--profiling-funcs")
    if [[ "$CMD" == "debug" ]]; then
        ZIG_OPT="-Doptimize=Debug"
        EM_OPT="-O2"
    fi
fi

if [[ "$CMD" != "bench" || ! -f "${WEB_OUT_DIR}/lightning_engine.js" ]]; then
    echo "==> Building portable WebAssembly editor plugins..."
    zig build wasm-plugins

    echo "==> Cross-compiling Lightning Zig static library for wasm32-emscripten (${ZIG_OPT})..."
    zig build -Dtarget=wasm32-emscripten "$ZIG_OPT"

    PRELOAD_ARGS=()
    if [[ -d "assets/icons" ]]; then
        PRELOAD_ARGS+=(--preload-file "assets/icons@/assets/icons")
    fi
    if [[ -d "zig-out/wasm-plugins" ]]; then
        PRELOAD_ARGS+=(--preload-file "zig-out/wasm-plugins@/assets/wasm-plugins")
    fi

    echo "==> Linking WebAssembly module with em++ (${EM_OPT})..."
    em++ "$EM_OPT" \
        "${EXTRA_LINK_FLAGS[@]}" \
        "zig-out/lib/liblightning_web.a" \
        "$SKIA_WASM_LIB" \
        -o "${WEB_OUT_DIR}/lightning_engine.js" \
        -sSUPPORT_LONGJMP=wasm \
        -sSTACK_SIZE=8388608 \
        -sINITIAL_MEMORY=134217728 \
        -sALLOW_MEMORY_GROWTH=1 \
        -sFORCE_FILESYSTEM=1 \
        -sNO_EXIT_RUNTIME=1 \
        -sMAX_WEBGL_VERSION=2 \
        -sUSE_WEBGL2=1 \
        -sEXPORTED_FUNCTIONS="['_main','_lightning_web_init','_lightning_web_resize','_lightning_web_frame','_lightning_web_is_gpu','_lightning_web_get_buffer','_lightning_web_get_buffer_size','_lightning_web_get_phys_width','_lightning_web_get_phys_height','_lightning_web_pointer','_lightning_web_wheel','_lightning_web_key','_lightning_web_text','_lightning_web_alloc','_lightning_web_free','_lightning_web_install_wasm_plugin','_lightning_web_deinit']" \
        -sEXPORTED_RUNTIME_METHODS="['ccall','cwrap','HEAPU8']" \
        "${PRELOAD_ARGS[@]}"

    cp "web/index.html" "${WEB_OUT_DIR}/index.html"
    cp "web/style.css" "${WEB_OUT_DIR}/style.css"
    cp "web/lightning_web.js" "${WEB_OUT_DIR}/lightning_web.js"

    echo "==> Web build complete: ${ROOT_DIR}/${WEB_OUT_DIR}/"
fi

if [[ "$CMD" == "serve" ]]; then
    PORT="${PARAM:-8080}"
    echo "==> Serving Lightning Web on http://localhost:${PORT} ..."
    exec python3 -m http.server "$PORT" --directory "$WEB_OUT_DIR"
elif [[ "$CMD" == "bench" ]]; then
    FRAMES="${PARAM:-20}"
    echo "==> Running headless Emscripten smoke/benchmark (${FRAMES} frames)..."
    (cd "$WEB_OUT_DIR" && node -e "
const Module = require('./lightning_engine.js');
Module.onRuntimeInitialized = () => {
    const ok = Module._lightning_web_init(1280, 800, 1.0);
    if (!ok) {
        console.error('lightning_web_init failed');
        process.exit(1);
    }
    const frames = ${FRAMES};
    const times = [];
    for (let i = 0; i < frames; i++) {
        const t0 = performance.now();
        Module._lightning_web_frame(i * 16.666);
        times.push(performance.now() - t0);
    }
    times.sort((a, b) => a - b);
    const p50 = times[Math.floor(times.length * 0.5)] || 0;
    const p95 = times[Math.floor(times.length * 0.95)] || 0;
    console.log('Emscripten headless smoke OK:', frames, 'frames | P50=' + p50.toFixed(2) + 'ms | P95=' + p95.toFixed(2) + 'ms');
    Module._lightning_web_deinit();
};
")
fi
