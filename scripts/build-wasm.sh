#!/usr/bin/env bash
# Builds the WebAssembly module for the pages of shared links and televisions.
# Usage: build-wasm.sh [output directory], web/src/wasm by default.
set -euo pipefail
cd "$(dirname "$0")/.."

out="${1:-web/src/wasm}"
version="$(sed -n '/^name = "wasm-bindgen"$/{n;s/version = "\(.*\)"/\1/p;}' Cargo.lock)"
tool=target/tools/bin/wasm-bindgen
if [[ "$("$tool" --version 2>/dev/null || true)" != "wasm-bindgen $version" ]]; then
    cargo install wasm-bindgen-cli --version "$version" --locked --root target/tools -j 3
fi
rustup target add wasm32-unknown-unknown >/dev/null 2>&1

# Paths of this machine do not belong into a published file.
export RUSTFLAGS="--remap-path-prefix=$PWD= --remap-path-prefix=${CARGO_HOME:-$HOME/.cargo}=cargo --remap-path-prefix=$(rustc --print sysroot)/lib/rustlib/src/rust=rust"
cargo build -p photo-wasm --profile wasm --target wasm32-unknown-unknown --locked -j 3
mkdir -p "$out"
"$tool" --target web --out-name photo --out-dir "$out" \
    target/wasm32-unknown-unknown/wasm/photo_wasm.wasm
ls -l "$out"
