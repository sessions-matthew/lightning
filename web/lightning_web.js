// Browser runtime bootstrap & input bridge for Lightning (wasm32-emscripten)

(() => {
  const canvas = document.getElementById("lightning-canvas");
  const overlay = document.getElementById("loading-overlay");
  const statusEl = document.getElementById("loader-status");
  const dropBanner = document.getElementById("drop-banner");

  let ready = false;
  let useGpu = false;
  let ctx2d = null;
  let needRedraw = true;

  function mapKeyToCode(ev) {
    switch (ev.key) {
      case "ArrowLeft": return 1;
      case "ArrowRight": return 2;
      case "ArrowUp": return 3;
      case "ArrowDown": return 4;
      case "Home": return 5;
      case "End": return 6;
      case "PageUp": return 7;
      case "PageDown": return 8;
      case "Backspace": return 9;
      case "Delete": return 10;
      case "Enter": return 11;
      case "Tab": return 12;
      case "Escape": return 13;
      case "\\": return 27;
      case "/": return 38;
      case "[": return 52;
      case "]": return 53;
      case "-": return 54;
      case " ": return 55;
      case "F1": return 56;
      case "F2": return 57;
      case "F3": return 58;
      case "F4": return 59;
      case "F5": return 60;
      case "F6": return 61;
      case "F7": return 62;
      case "F8": return 63;
      case "F9": return 64;
      case "F10": return 65;
      case "F11": return 66;
      case "F12": return 67;
    }
    const lower = ev.key && ev.key.length === 1 ? ev.key.toLowerCase() : "";
    const letters = {
      a: 14, c: 15, x: 16, v: 17, z: 18, s: 19, d: 20, f: 21, g: 22,
      b: 23, p: 24, j: 25, w: 26,
      "0": 28, "1": 29, "2": 30, "3": 31, "4": 32, "5": 33, "6": 34, "7": 35, "8": 36, "9": 37,
      e: 39, h: 40, i: 41, k: 42, l: 43, m: 44, n: 45, o: 46,
      q: 47, r: 48, t: 49, u: 50, y: 51,
    };
    if (lower in letters) return letters[lower];
    return 0;
  }

  function resizeCanvas() {
    const rect = canvas.getBoundingClientRect();
    const dpr = Math.max(1, window.devicePixelRatio || 1);
    const w = Math.max(1, Math.round(rect.width));
    const h = Math.max(1, Math.round(rect.height));
    const pw = Math.max(1, Math.round(w * dpr));
    const ph = Math.max(1, Math.round(h * dpr));
    if (canvas.width !== pw || canvas.height !== ph) {
      canvas.width = pw;
      canvas.height = ph;
    }
    if (ready) {
      Module._lightning_web_resize(w, h, dpr);
      needRedraw = true;
    }
    return { w, h, dpr };
  }

  function sendText(str) {
    if (!ready || !str) return;
    const encoded = new TextEncoder().encode(str);
    const ptr = Module._lightning_web_alloc(encoded.length);
    if (!ptr) return;
    Module.HEAPU8.set(encoded, ptr);
    Module._lightning_web_text(ptr, encoded.length);
    Module._lightning_web_free(ptr, encoded.length);
    needRedraw = true;
  }

  function renderLoop(ts) {
    if (ready) {
      const painted = Module._lightning_web_frame(ts);
      if (!useGpu && painted && ctx2d) {
        const ptr = Module._lightning_web_get_buffer();
        const pw = Module._lightning_web_get_phys_width();
        const ph = Module._lightning_web_get_phys_height();
        const size = Module._lightning_web_get_buffer_size();
        if (ptr && pw > 0 && ph > 0 && size >= pw * ph * 4) {
          const view = new Uint8ClampedArray(Module.HEAPU8.buffer, ptr, pw * ph * 4);
          ctx2d.putImageData(new ImageData(view, pw, ph), 0, 0);
        }
      }
      needRedraw = false;
    }
    requestAnimationFrame(renderLoop);
  }

  function bindEvents() {
    window.addEventListener("resize", resizeCanvas);

    const pointerPos = (ev) => {
      const rect = canvas.getBoundingClientRect();
      return { x: ev.clientX - rect.left, y: ev.clientY - rect.top };
    };

    canvas.addEventListener("pointermove", (ev) => {
      if (!ready) return;
      const p = pointerPos(ev);
      Module._lightning_web_pointer(
        0, p.x, p.y, ev.button | 0, 0,
        ev.shiftKey ? 1 : 0, ev.ctrlKey ? 1 : 0, ev.altKey ? 1 : 0, ev.metaKey ? 1 : 0
      );
      needRedraw = true;
    });

    canvas.addEventListener("pointerdown", (ev) => {
      canvas.focus();
      if (!ready) return;
      canvas.setPointerCapture(ev.pointerId);
      const p = pointerPos(ev);
      Module._lightning_web_pointer(
        1, p.x, p.y, ev.button | 0, Math.max(1, ev.detail | 0),
        ev.shiftKey ? 1 : 0, ev.ctrlKey ? 1 : 0, ev.altKey ? 1 : 0, ev.metaKey ? 1 : 0
      );
      needRedraw = true;
    });

    canvas.addEventListener("pointerup", (ev) => {
      if (!ready) return;
      const p = pointerPos(ev);
      Module._lightning_web_pointer(
        2, p.x, p.y, ev.button | 0, Math.max(1, ev.detail | 0),
        ev.shiftKey ? 1 : 0, ev.ctrlKey ? 1 : 0, ev.altKey ? 1 : 0, ev.metaKey ? 1 : 0
      );
      needRedraw = true;
    });

    canvas.addEventListener("contextmenu", (ev) => ev.preventDefault());

    canvas.addEventListener("wheel", (ev) => {
      ev.preventDefault();
      if (!ready) return;
      Module._lightning_web_wheel(-ev.deltaX * 0.25, -ev.deltaY * 0.25, ev.ctrlKey ? 1 : 0);
      needRedraw = true;
    }, { passive: false });

    canvas.addEventListener("keydown", (ev) => {
      if (!ready) return;
      const kc = mapKeyToCode(ev);
      const hasShortcut = ev.metaKey || ev.ctrlKey || ev.altKey;
      if (kc !== 0) {
        if (kc === 12 || kc === 9 || hasShortcut) ev.preventDefault();
        Module._lightning_web_key(
          kc, 1,
          ev.shiftKey ? 1 : 0, ev.ctrlKey ? 1 : 0, ev.altKey ? 1 : 0, ev.metaKey ? 1 : 0
        );
      }
      if (!ev.metaKey && !ev.ctrlKey && !ev.altKey && ev.key && ev.key.length === 1) {
        sendText(ev.key);
      }
      needRedraw = true;
    });

    // Drag-and-drop hot-install `.wasm` plugins directly into `/documents/plugins`
    window.addEventListener("dragover", (ev) => {
      ev.preventDefault();
      dropBanner.classList.remove("hidden");
    });
    window.addEventListener("dragleave", (ev) => {
      if (ev.relatedTarget === null) dropBanner.classList.add("hidden");
    });
    window.addEventListener("drop", async (ev) => {
      ev.preventDefault();
      dropBanner.classList.add("hidden");
      if (!ready || !ev.dataTransfer) return;
      for (const file of ev.dataTransfer.files) {
        if (!file.name.endsWith(".wasm")) continue;
        const buf = new Uint8Array(await file.arrayBuffer());
        const nameBytes = new TextEncoder().encode(file.name);
        const np = Module._lightning_web_alloc(nameBytes.length);
        const bp = Module._lightning_web_alloc(buf.length);
        if (np && bp) {
          Module.HEAPU8.set(nameBytes, np);
          Module.HEAPU8.set(buf, bp);
          Module._lightning_web_install_wasm_plugin(np, nameBytes.length, bp, buf.length);
          Module._lightning_web_free(np, nameBytes.length);
          Module._lightning_web_free(bp, buf.length);
        }
      }
    });
  }

  window.Module = {
    canvas,
    setStatus(msg) {
      if (statusEl && msg) statusEl.textContent = msg;
    },
    onRuntimeInitialized() {
      const dims = resizeCanvas();
      const ok = Module._lightning_web_init(dims.w, dims.h, dims.dpr);
      if (!ok) {
        if (statusEl) statusEl.textContent = "Failed to initialize Skia runtime";
        return;
      }
      useGpu = Module._lightning_web_is_gpu() !== 0;
      if (!useGpu) {
        ctx2d = canvas.getContext("2d");
      }
      ready = true;
      overlay.classList.add("fade-out");
      bindEvents();
      canvas.focus();
      requestAnimationFrame(renderLoop);
    },
  };
})();
