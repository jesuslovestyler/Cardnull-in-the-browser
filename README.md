# Cardnull in the Browser

The real **Cardnull OS 2** (Cardinal), booted in a web page by a
WebAssembly build of the QEMU emulator (ktock/qemu-wasm @
`wasm64-tcg-b`, QEMU 10.2.50). Nothing to install and nothing runs on
a server: the visitor's browser is the computer.

- `page/` — the page itself (house rules: Home pill, GoatCounter,
  share-preview set). `og-image.png` is generated from
  `page/make-og-image.py`.
- `scripts/build-qemu.sh` — the emulator build recipe.
- `patches/` — our patches against the emulator source (disc-read
  instrumentation, frame-grab display, PS/2 input).
- `.github/workflows/build.yml` — builds the emulator on GitHub
  Actions, assembles the site, and attaches it to a `build-N` release
  for verification. Publishing to GitHub Pages happens only after the
  build is verified to boot Cardinal.

Cardinal and Cardnull OS 2 are public domain. QEMU is GPLv2; the
emulator's corresponding source is the upstream tree above plus the
patches in this repo.
