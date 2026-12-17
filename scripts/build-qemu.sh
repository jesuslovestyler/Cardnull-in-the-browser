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
