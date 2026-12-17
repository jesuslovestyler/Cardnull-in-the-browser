# Cardinal in the Browser — QEMU source patches (Milestone 5, Part B)

Patches for the custom `ktock/qemu-wasm` build, applied by
`m5-build/workflow/build-qemu.sh` (it runs `git apply` on every
`patches/*.patch` against the checkout before configuring).

- **Base:** `ktock/qemu-wasm`, branch `wasm64-tcg-b`,
  commit `8f1406ba3307a10c58be24a8ff00ab6a5d3b6169` (QEMU 10.2.50).
- **To use:** copy these two `.patch` files into the workflow's
  `patches/` directory. No changes to `build-qemu.sh`, the configure
  line, or `configs/meson/emscripten.txt` are required (see per-patch
  notes).
- All wasm-specific C changes are guarded by `#ifdef __EMSCRIPTEN__`.
  The block trace in Patch 1 is the one deliberate exception: it is
  unconditional (a single `fprintf(stderr, …)` per request), as
  specified in the diagnosis plan.

---

## Patch 1 — `0001-block-trace-and-linear-pread-force.patch`

File: `block/file-posix.c`. Implements §4 step 3 + step 5b of
`m5-browser/research-disc-diagnosis.md` in one patch.

### What it does

1. **Per-call trace in `raw_co_prw()`** (the common funnel for
   `raw_co_preadv` / `raw_co_pwritev`): one line per call at the
   function's common `out:` exit, on stderr:

   ```
   cardnull-blk: prw read off=34816 bytes=2048 niov=1 ret=0
   ```

   Fields: op (`read`/`write` from the `QEMU_AIO_*` type bits),
   offset, byte count, `qiov->niov`, return value. This traces the
   thread-pool path, which is the only AIO path in the wasm build
   (no Linux AIO / io_uring). Not traced: the early
   `fd_open() < 0 → -EIO` return, which happens before any I/O.

2. **First-bytes dump in `handle_aiocb_rw()`**: at the function's
   common `out:` exit — where every read path (vectored, single-iovec
   linear, bounce-buffer linear) has populated the caller's iovecs —
   for reads with `nbytes > 0` it prints the first up-to-8 bytes
   delivered, hex, on stderr:

   ```
   cardnull-blk: read off=34816 nbytes=2048 first-bytes=00434430303101
   ```

   (That example is what a healthy Boot Record Volume Descriptor read
   at file offset 0x8800 should start with: byte 0 = `00`, then
   `CD001` — the exact bytes SeaBIOS code 0004 says are wrong.)

3. **Linear-pread force**: when the environment variable
   **`QEMU_WASM_LINEAR_PREAD`** is set (any value; checked once and
   cached), `handle_aiocb_rw()` always takes the linearizing
   `pread` path, as if `preadv_present` were false from the start.
   Implemented as a `CARDNULL_PREADV_PRESENT()` macro so the
   non-Emscripten build is byte-identical in behaviour. A one-line
   notice is printed to stderr the first time the check runs with
   the variable set.

### JS-side / runtime notes

- stderr reaches the harness console directly (same channel as the
  existing QEMU output).
- Set the variable **before the module's `main()` starts**, e.g.
  `Module.ENV = { QEMU_WASM_LINEAR_PREAD: "1" }` (or add it in
  `preRun`). Setting it later has no reliable effect because the
  value is cached on first use.
- Cost: one `fprintf` per block request plus up to 8 tiny hex
  `fprintf`s per read. Fine for diagnosis runs; this patch is not
  meant to ship in a production build.

---

## Patch 2 — `0002-vga-frame-grab-and-input-exports.patch`

File: `hw/display/vga.c` only. Ports the rv100-web frame-grab pattern
(research §5.3 / §5.4 option 2) to the standard VGA device.

### Design

JS never calls into QEMU state directly. A `QEMUTimer`
(`QEMU_CLOCK_REALTIME`, 8 ms period, started from
`vga_common_init()`) runs in QEMU's main-loop context and:

- if the page has set the frame-request flag, copies the current
  console surface (`qemu_console_surface(s->con)`, only when
  `qemu_console_is_visible(s->con)` and the surface has nonzero bpp)
  into a C-owned RGBA8888 buffer — conversion from whatever pixman
  format the surface uses is done with
  `pixman_image_composite32(PIXMAN_OP_SRC, …)` into a
  `PIXMAN_a8b8g8r8` image (little-endian memory layout = R,G,B,A byte
  order), then alpha is forced to `0xff` because the VGA scanout is
  opaque;
- drains a 256-entry input ring buffer into QEMU's input layer
  (`qemu_input_event_send_key_qcode`, `qemu_input_queue_rel`,
  `qemu_input_queue_btn`, then one `qemu_input_event_sync()` per
  batch).

The exports (called from the browser main thread) only touch plain
`volatile int` flags and the single-producer/single-consumer ring —
the same cross-thread discipline rv100-web uses under
`-sPROXY_TO_PTHREAD`.

**Revision (run #6): the patch also registers a display listener.**
Build-5 verification found the grab dead in practice: the build
runs with `-display none`, no display backend ever registers a
`DisplayChangeListener`, so the console's `dcls` stays 0,
`qemu_console_is_visible()` (`con->dcls > 0`, ui/console.c) never
passes, and `graphic_hw_update()` is never driven — the VGA device
never renders into its surface at all (the guest reached its
1024×768×32 mode; there was simply nothing to copy). The patch now
registers a minimal listener of its own, `cardnull_dcl`, whose only
op is `dpy_refresh = graphic_hw_update(dcl->con)` — the standard
backend refresh path (cf. ui/egl-headless.c, whose refresh op is
exactly that call). Registering it makes the display core's own
`gui_timer` drive refreshes at the listener's `update_interval`
(8 ms, matching the poll timer), so the surface is genuinely
rendered and `qemu_console_is_visible()` genuinely passes; the
grab's visibility check is kept, not dropped. Registration is lazy
— the first poll tick that sees `s->con` — because
`vga_common_init()` runs before the realize path assigns `s->con`
via `graphic_console_init()`. All other listener ops are NULL;
the registration-time dispatchers in ui/console.c NULL-guard every
one of them, and a plain VGA console sets no GL/DMABUF flags, so
`console_compatible_with()` passes. The alternative — dropping
the visibility gate and forcing an update inside the grab — was
rejected: it would copy a surface nothing renders into.

### Why vga.c and not a new file

A new `hw/display/cardnull-web.c` would need meson/Kconfig wiring
**and** its own device instance on the command line, and would still
have to reach across to the VGA device's console. Putting the block
in `vga.c` needs **zero build-system changes**: `vga.c` is already
compiled for the std-VGA device in `x86_64-softmmu`, already includes
`ui/console.h` (which brings in `ui/surface.h` and pixman) and
`qemu/timer.h`; the patch adds only `<emscripten.h>` and
`ui/input.h`, both under `#ifdef __EMSCRIPTEN__`.

### Link requirements

- `EMSCRIPTEN_KEEPALIVE` on every export keeps the symbols in the
  linked wasm and surfaces them in the generated JS as
  `Module._cardnull_*`. No extra `-sEXPORTED_FUNCTIONS`, no changes
  to `configs/meson/emscripten.txt`, and no `build-qemu.sh` changes
  are required.
- The build's `--enable-wasm64-32bit-address-limit` (MEMORY64=2)
  mode is assumed by `cardnull_frame_buffer_ptr()` returning a
  `uint32_t`: guest-visible wasm addresses fit in 32 bits in that
  mode. (In a pure wasm64 build the pointer export would need to
  return a BigInt; `cardnull_frame_copy_out()` is mode-independent.)

### Exports — JS calling convention

All are plain C functions on the Emscripten `Module` object:
`Module._cardnull_frame_request()`, etc. All integer arguments and
returns are JS numbers (`int`/`uint32_t` on the C side).

| Export | Args | Returns | Meaning |
|---|---|---|---|
| `cardnull_frame_request()` | — | — | Ask for a frame grab. Clears the ready flag; the poll timer (≤ ~8 ms later) performs the copy and sets ready. |
| `cardnull_frame_ready()` | — | `int` 0/1 | 1 once the requested frame is in the buffer. Poll once per `requestAnimationFrame`. |
| `cardnull_frame_width()` | — | `int` | Width of the last grabbed frame in pixels (0 before the first grab). |
| `cardnull_frame_height()` | — | `int` | Height of the last grabbed frame in pixels. |
| `cardnull_frame_buffer_ptr()` | — | `uint32_t` | Offset into wasm memory of the frame buffer. Read pixels as `Module.HEAPU8.subarray(ptr, ptr + w*h*4)`. Layout: RGBA8888, row stride `w*4`, no padding. |
| `cardnull_frame_copy_out(dst)` | `dst`: number — offset of a JS-owned buffer of at least `w*h*4` bytes (e.g. from `Module._malloc`) | — | Copies the current frame into `dst`. Prefer this over the raw pointer when you want a private copy without touching `HEAPU8` lifetimes. |
| `cardnull_key(qcode, down)` | `qcode`: `QKeyCode` enum value (see `qapi/ui.json`; e.g. map from `KeyboardEvent.code`); `down`: 1 = press, 0 = release | — | Queues a key event; delivered to the guest by the poll timer via `qemu_input_event_send_key_qcode()`. Out-of-range qcodes are dropped. |
| `cardnull_mouse_rel(dx, dy)` | relative motion in guest pixels (numbers, may be negative) | — | Queues PS/2 relative motion (`INPUT_AXIS_X`/`Y`). Zero deltas are dropped. |
| `cardnull_mouse_button(button, down)` | `button`: `InputButton` value — 0 left, 1 middle, 2 right, 3 wheel-up, 4 wheel-down, 5 wheel-left, 6 wheel-right; `down`: 1/0 | — | Queues a mouse-button event. Out-of-range buttons are dropped. |

### Frame-buffer lifetime rules

- The frame buffer is **owned by C** (`g_realloc`'d on size change)
  and is **valid only until the next successful grab**. JS must copy
  the pixels out (e.g. `new ImageData(new Uint8ClampedArray(view),
  w, h)` — note `ImageData` needs its own copy anyway) before calling
  `cardnull_frame_request()` again.
- `HEAPU8` views go stale if wasm memory grows; re-read
  `Module.HEAPU8` and re-call `cardnull_frame_buffer_ptr()` for every
  frame rather than caching either.
- Typical page loop:

  ```js
  Module._cardnull_frame_request();
  // each animation frame:
  if (Module._cardnull_frame_ready()) {
      const w = Module._cardnull_frame_width();
      const h = Module._cardnull_frame_height();
      const ptr = Module._cardnull_frame_buffer_ptr();
      const px = new Uint8ClampedArray(Module.HEAPU8.subarray(ptr, ptr + w * h * 4));
      ctx.putImageData(new ImageData(px, w, h), 0, 0);
      Module._cardnull_frame_request(); // ask for the next one
  }
  ```

- Input events are queued, not delivered synchronously: worst-case
  added latency is one poll period (~8 ms). The ring holds 256
  events; if JS produces faster than the drain, excess events are
  dropped (key releases could in principle be among them — send
  input at human rates and this never bites).

---

## Verification performed

- Both patches were produced by editing copies of the pristine
  `wasm64-tcg-b` @ `8f1406b` sources with an anchor-checked script:
  every edit anchor matched **exactly once** in the pristine file,
  and the `.patch` files are the `diff -u` output of pristine →
  edited, so context lines are byte-exact.
- Every QEMU API used was checked against the cloned 10.2 sources
  (signatures in `include/ui/input.h`, `include/ui/console.h`,
  `include/ui/surface.h`, `include/qemu/timer.h`; enum sentinels
  `Q_KEY_CODE__MAX` / `INPUT_BUTTON__MAX` confirmed in-tree).
- Brace/paren balance of both edited files is unchanged (0 net).
- **Not done:** `git apply --check` and a compile. A security check
  on the clone's tool output barred running git (or any
  apply/build/test step) inside the cloned tree during this pass, so
  the apply-check still needs one run by whoever picks this up:
  `git -C <pristine clone> apply --check 0001-*.patch 0002-*.patch`.
  A full syntax check is only meaningful under the emscripten
  toolchain in the Docker build (host `gcc -fsyntax-only` cannot
  process QEMU's generated headers), i.e. the first `build-qemu.sh`
  run is the real compile check.
