#!/usr/bin/env bash
# Build QEMU (ktock/qemu-wasm @ wasm64-tcg-b, QEMU 10.2.50) to WebAssembly
# for Cardinal in the Browser — road two: the real emulator in the page.
#
# Documented upstream flow (ktock/qemu-wasm-sample @ tcgdev64 + the
# branch's own GitLab CI), adapted for GitHub Actions:
#   1. docker build the branch's emsdk-wasm-cross.docker (emsdk 4.0.23,
#      deps cross-built with -sMEMORY64=1)
#   2. emconfigure --cpu=wasm64 --enable-wasm64-32bit-address-limit
#      (= -sMEMORY64=2: wasm32 binary, Safari-safe) --static
#      --disable-tools --target-list=x86_64-softmmu
#   3. emmake make
#   4. file_packager: ROM set -> qemu-system-x86_64.data + load.js
#      (the guest disc image is NOT packed; the page fetches it and
#      stages it into MEMFS at runtime, so the emulator artifact
#      stays guest-agnostic)
#
# Expects: ./qemu (upstream checkout), ./patches (may be empty),
# writes: ./out (out.js, qemu-system-x86_64.wasm,
# qemu-system-x86_64.data, load.js) and ./build (intermediate).
set -euo pipefail

QEMU_DIR="${QEMU_DIR:-$PWD/qemu}"
PATCH_DIR="${PATCH_DIR:-$PWD/patches}"
BUILD_DIR="${BUILD_DIR:-$PWD/build}"
OUT_DIR="${OUT_DIR:-$PWD/out}"
BASE_IMAGE="build-qemu-wasm64-base"
BASE_TAR="${BASE_TAR:-$PWD/docker-base.tar}"

mkdir -p "$BUILD_DIR" "$OUT_DIR"

# --- 0. Patches (ours: display export, disc instrumentation, ...) ----
if compgen -G "$PATCH_DIR/*.patch" > /dev/null; then
  for p in "$PATCH_DIR"/*.patch; do
    echo "Applying patch: $p"
    git -C "$QEMU_DIR" apply --verbose "$p"
  done
else
  echo "No patches — vanilla upstream build."
fi

# --- 0b. Export the memory surface the page is documented to use -----
# PATCHES.md's frame-read contract reads pixels as
# Module.HEAPU8.subarray(ptr, ptr + w*h*4), and its copy_out escape
# hatch takes a destination from Module._malloc. Neither is exported
# by default: the fork's Meson cross file (configs/meson/
# emscripten.txt — the one place the wasm link surface is defined;
# configure adds it as a machine file for host_os=emscripten) lists
# EXPORTED_RUNTIME_METHODS=addFunction,removeFunction,TTY,FS and no
# EXPORTED_FUNCTIONS at all, so build 7's module instance carried
# FS but no HEAPU8 and no _malloc/_free, and the page's frame loop
# threw on every frame. Fix the list itself, here on the host
# checkout (the same treatment as the zlib URL fix in step 1):
# append HEAPU8 to EXPORTED_RUNTIME_METHODS and add
# EXPORTED_FUNCTIONS=_malloc,_free,_main, in both the C and C++
# link args. (Passing a second -sEXPORTED_RUNTIME_METHODS via
# configure's --extra-ldflags instead would collide with this
# list: configure's generated config-meson.cross is ordered
# before this file, and emcc resolves a repeated -s list setting
# last-one-wins — upstream's list would silently drop HEAPU8.)
# The greps make the build FAIL LOUDLY if upstream ever changes
# the anchor line, rather than silently shipping a module with no
# memory view again.
#
# _main MUST ride along in EXPORTED_FUNCTIONS (build 8's lesson):
# setting EXPORTED_FUNCTIONS at all REPLACES Emscripten's default
# export list, whose only entry is _main. Build 8 set the list to
# _malloc,_free without it, so the link dropped the
# __main_argc_argv wasm export through which the generated glue
# forwards Module.arguments (Emscripten's own tools/emscripten.py
# warns about exactly this: "`main` is defined in the input files,
# but `_main` is not in `EXPORTED_FUNCTIONS`"), and the generated
# callMain degenerated to argc=0 — QEMU started with NO command
# line at all: no -L /pack (SeaBIOS not found), no -drive (zero
# block reads). The EXPORTED_FUNCTIONS spelling for the entry
# export is _main; Emscripten maps it to __main_argc_argv
# internally. Step 4b below guards the generated glue so this
# cannot slip through silently again.
CROSS_FILE="$QEMU_DIR/configs/meson/emscripten.txt"
EXPORT_ANCHOR="-sEXPORTED_RUNTIME_METHODS=addFunction,removeFunction,TTY,FS'"
if ! grep -qF -- "$EXPORT_ANCHOR" "$CROSS_FILE"; then
  echo "ERROR: $CROSS_FILE no longer carries the expected" >&2
  echo "EXPORTED_RUNTIME_METHODS line; refusing to build a module" >&2
  echo "whose memory surface cannot be verified." >&2
  exit 1
fi
sed -i "s/-sEXPORTED_RUNTIME_METHODS=addFunction,removeFunction,TTY,FS'/-sEXPORTED_RUNTIME_METHODS=addFunction,removeFunction,TTY,FS,HEAPU8','-sEXPORTED_FUNCTIONS=_malloc,_free,_main'/" "$CROSS_FILE"
grep -qF "TTY,FS,HEAPU8" "$CROSS_FILE" \
  && grep -qF -- "-sEXPORTED_FUNCTIONS=_malloc,_free,_main" "$CROSS_FILE" \
  || { echo "ERROR: memory-surface export edit did not land in $CROSS_FILE" >&2; exit 1; }
echo "Memory surface exported (HEAPU8 + _malloc/_free + _main):"
grep "EXPORTED" "$CROSS_FILE"

# --- 0b (continued). Halve the fixed memory reservation --------------
# The fork's cross file declares -sTOTAL_MEMORY=2GB with NO
# ALLOW_MEMORY_GROWTH: the module instantiates a fixed 2 GiB shared
# memory at Start. On a computer that is merely generous; on an
# iPhone it sits at (Safari) or above (an app-embedded WKWebView)
# the web-content process's memory allowance, so the phone kills
# the page mid-boot — consistently in the app window, and in
# Safari all but one fluke attempt (Tyler's witness, Dec 17; the
# full evidence is in DIAGNOSIS-LOG.md, "App-webview diagnosis").
# The page guard cannot catch it: the capability check PASSES on
# the phone, and no web API exposes a process's memory headroom.
# Halve the reservation to 1 GiB — still FIXED, deliberately:
# growing a shared wasm memory mid-run is the fragile path, so do
# NOT add ALLOW_MEMORY_GROWTH. The page now pairs this with
# 256 MB of guest RAM and a 128 MB TCG translation-cache cap, for
# a worst-case touched footprint of roughly 450–550 MB. Same
# fail-loud anchor discipline as the export edit above: if
# upstream ever changes the declaration, the build dies here
# rather than silently shipping the 2 GiB reservation again.
MEM_ANCHOR="-sTOTAL_MEMORY=2GB"
if ! grep -qF -- "$MEM_ANCHOR" "$CROSS_FILE"; then
  echo "ERROR: $CROSS_FILE no longer carries the expected" >&2
  echo "-sTOTAL_MEMORY=2GB declaration; refusing to guess the" >&2
  echo "module's memory reservation." >&2
  exit 1
fi
sed -i "s/-sTOTAL_MEMORY=2GB/-sTOTAL_MEMORY=1GB/g" "$CROSS_FILE"
grep -qF -- "-sTOTAL_MEMORY=1GB" "$CROSS_FILE" \
  && ! grep -qF -- "-sTOTAL_MEMORY=2GB" "$CROSS_FILE" \
  || { echo "ERROR: TOTAL_MEMORY halving did not land in $CROSS_FILE" >&2; exit 1; }
echo "Memory reservation halved to a fixed 1 GiB (no memory growth):"
grep "TOTAL_MEMORY" "$CROSS_FILE"

# --- 1. Base toolchain image (cached as a tar by the workflow) -------
# zlib.net keeps only the newest zlib; take the pinned 1.3.1 from
# zlib's GitHub releases instead (the fix rubyos/cf-blog use).
DOCKERFILE="$BUILD_DIR/emsdk-wasm-cross.docker"
cp "$QEMU_DIR/tests/docker/dockerfiles/emsdk-wasm-cross.docker" "$DOCKERFILE"
sed -i 's|https://zlib.net/zlib-$ZLIB_VERSION.tar.xz|https://github.com/madler/zlib/releases/download/v$ZLIB_VERSION/zlib-$ZLIB_VERSION.tar.xz|' "$DOCKERFILE"

if [ -f "$BASE_TAR" ]; then
  echo "Loading cached base image from $BASE_TAR"
  docker load -i "$BASE_TAR"
else
  docker build -t "$BASE_IMAGE" - < "$DOCKERFILE"
  docker save -o "$BASE_TAR" "$BASE_IMAGE"
fi

# --- 2. Configure + build QEMU ----------------------------------------
# NOTE: /qemu is mounted read-WRITE on purpose. Meson materialises
# wrap subprojects inside the source tree during configure (dtc for
# libfdt, keycodemapdb for the UI keymaps — both wrap-git, both
# required), and a read-only mount fails configure with
# "fatal: cannot mkdir dtc: Read-only file system" (runs #2–#4).
# Upstream's own CI builds in a writable checkout; the checkout here
# is ephemeral, and our patches are already applied on the host
# before this step, so nothing needs the tree frozen.
docker run --rm \
  -v "$QEMU_DIR":/qemu \
  -v "$BUILD_DIR":/build \
  -w /build \
  "$BASE_IMAGE" \
  bash -c "emconfigure /qemu/configure --cpu=wasm64 \
             --enable-wasm64-32bit-address-limit \
             --static --disable-tools \
             --target-list=x86_64-softmmu \
           && emmake make -j\$(nproc)"

# --- 3. Pack the ROM set ----------------------------------------------
# Minimal x86 ROM set the x86 workflows ship (~0.45 MB), not all of
# pc-bios/. SeaBIOS is bios-256k.bin; std-VGA BIOS is required for the
# guest's VESA mode.
mkdir -p "$BUILD_DIR/pack"
for rom in bios-256k.bin vgabios-stdvga.bin kvmvapic.bin linuxboot_dma.bin multiboot_dma.bin; do
  cp "$QEMU_DIR/pc-bios/$rom" "$BUILD_DIR/pack/"
done

docker run --rm \
  -v "$BUILD_DIR":/build \
  -w /build \
  "$BASE_IMAGE" \
  bash -c "/emsdk/upstream/emscripten/tools/file_packager.py \
             qemu-system-x86_64.data --preload pack --export-es6 > load.js"

# --- 4. Collect ---------------------------------------------------------
cp "$BUILD_DIR/qemu-system-x86_64.js"   "$OUT_DIR/out.js"
cp "$BUILD_DIR/qemu-system-x86_64.wasm" "$OUT_DIR/"
cp "$BUILD_DIR/qemu-system-x86_64.data" "$OUT_DIR/"
cp "$BUILD_DIR/load.js"                 "$OUT_DIR/"
ls -la "$OUT_DIR"

# --- 4b. Guard: the glue must forward the command line to main --------
# Build 8 shipped a module whose surface probe PASSED (HEAPU8,
# _malloc, _free all present) while its generated callMain had
# degenerated to `function callMain(){ … var argc=0;var argv=0; … }`
# — QEMU ran with no arguments at all (no -L, no -drive; see step
# 0b's comment). A module-surface probe cannot see that; the
# glue's shape can. Require the argument-forwarding shape build
# 7's working glue has, and refuse the degenerate one:
#   * the entry export is wired in:  wasmExports["__main_argc_argv"]
#   * callMain builds argc/argv from its argument list:
#         args.unshift(thisProgram)   and   var argc=args.length
#   * the argc=0 stub shape is absent:  var argc=0;var argv=0
# (Grepping for Module["arguments"] would NOT discriminate:
# build 8's glue still assigns arguments_=Module["arguments"];
# its run()/callMain() simply never consume it.)
GLUE="$OUT_DIR/out.js"
glue_fail=0
grep -qF 'wasmExports["__main_argc_argv"]' "$GLUE" \
  || { echo "ERROR: $GLUE does not wire the __main_argc_argv entry export; the command line would never reach main." >&2; glue_fail=1; }
grep -qF 'args.unshift(thisProgram)' "$GLUE" \
  || { echo "ERROR: $GLUE callMain does not build argv from its arguments." >&2; glue_fail=1; }
grep -qF 'var argc=args.length' "$GLUE" \
  || { echo "ERROR: $GLUE callMain does not take argc from the argument list." >&2; glue_fail=1; }
if grep -qF 'var argc=0;var argv=0' "$GLUE"; then
  echo "ERROR: $GLUE callMain is the degenerate argc=0 stub; QEMU would start with no command line." >&2
  glue_fail=1
fi
[ "$glue_fail" -eq 0 ] \
  || { echo "Refusing to ship a module whose glue drops QEMU's command line (build 8's regression)." >&2; exit 1; }
echo "Glue guard passed: callMain forwards Module.arguments to main."
