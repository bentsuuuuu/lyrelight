#!/usr/bin/env bash
# Build lyrelight-ffi and generate gitignored UniFFI Swift bindings.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PROFILE="${LYRELIGHT_CARGO_PROFILE:-debug}"
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-26.0}"
export PATH="${HOME}/.cargo/bin:/usr/local/cargo/bin:${PATH}"

cd "$ROOT"

CARGO_ARGS=(build -p lyrelight-ffi -p uniffi-bindgen --locked)
LIB_DIR="$ROOT/target/debug"
if [[ "$PROFILE" == "release" ]]; then
  CARGO_ARGS+=(--release)
  LIB_DIR="$ROOT/target/release"
fi

cargo "${CARGO_ARGS[@]}"

DYLIB="$LIB_DIR/liblyrelight_ffi.dylib"
if [[ ! -f "$DYLIB" ]]; then
  DYLIB="$LIB_DIR/liblyrelight_ffi.so"
fi
if [[ ! -f "$DYLIB" ]]; then
  echo "error: bindgen cdylib not found under $LIB_DIR" >&2
  exit 1
fi

STATICLIB="$LIB_DIR/liblyrelight_ffi.a"
if [[ ! -f "$STATICLIB" ]]; then
  echo "error: staticlib not found at $STATICLIB" >&2
  exit 1
fi

GEN_DIR="$ROOT/macos/Generated"
mkdir -p "$GEN_DIR"
find "$GEN_DIR" -mindepth 1 ! -name '.gitkeep' -delete

cargo run -p uniffi-bindgen --locked -- generate \
  --library "$DYLIB" \
  --language swift \
  --out-dir "$GEN_DIR"

mkdir -p "$ROOT/macos/build/lib"
cp "$STATICLIB" "$ROOT/macos/build/lib/liblyrelight_ffi.a"

if [[ ! -f "$GEN_DIR/LyrelightCore.swift" || ! -f "$GEN_DIR/LyrelightCoreFFI.h" || ! -f "$GEN_DIR/LyrelightCoreFFI.modulemap" ]]; then
  echo "error: UniFFI did not emit LyrelightCore.swift, LyrelightCoreFFI.h, and LyrelightCoreFFI.modulemap" >&2
  ls -la "$GEN_DIR" >&2
  exit 1
fi
if ! grep -q 'public func productName()' "$GEN_DIR/LyrelightCore.swift"; then
  echo "error: generated Swift is missing productName(); UniFFI metadata was not exported" >&2
  exit 1
fi

echo "Generated UniFFI Swift in $GEN_DIR"
ls -la "$GEN_DIR"
