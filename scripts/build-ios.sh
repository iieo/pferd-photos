#!/usr/bin/env bash
# Builds PhotoClientFFI.xcframework (device and simulator, both arm64) and PhotoClient.swift
# into ios/Generated. In Xcode both belong to the app target.
set -euo pipefail
cd "$(dirname "$0")/.."

out=ios/Generated
build=target/photo-ffi-ios
targets=(aarch64-apple-ios aarch64-apple-ios-sim)
export IPHONEOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-17.0}"

rustup target add "${targets[@]}" >/dev/null 2>&1
libraries=()
rm -rf "$build"
mkdir -p "$build/bindings" "$build/headers/PhotoClientFFI" "$out"

# Debug symbols of Rust are left out and the build path is not part of the app.
export CFLAGS_aarch64_apple_ios="-ffile-prefix-map=$HOME=" CFLAGS_aarch64_apple_ios_sim="-ffile-prefix-map=$HOME="
export CARGO_PROFILE_RELEASE_STRIP=debuginfo
export CARGO_PROFILE_RELEASE_LTO=thin
for target in "${targets[@]}"; do
    RUSTFLAGS="--remap-path-prefix=$PWD= --remap-path-prefix=${CARGO_HOME:-$HOME/.cargo}=cargo --remap-path-prefix=$(rustc --print sysroot)/lib/rustlib/src/rust=rust" \
        cargo rustc -p photo-ffi --release --locked --target "$target" -j 3 --crate-type staticlib
    libraries+=(-library "target/$target/release/libphoto_ffi.a" -headers "$build/headers")
done

cargo run -p photo-ffi --features bindgen --bin bindgen-swift --locked -j 3 -- \
    --swift-sources --headers --modulemap \
    --module-name PhotoClientFFI --modulemap-filename module.modulemap \
    target/aarch64-apple-ios/release/libphoto_ffi.a "$build/bindings"
# In a folder of its own, so that the module map does not collide with another framework's.
mv "$build/bindings/"*.h "$build/bindings/module.modulemap" "$build/headers/PhotoClientFFI/"

xcodebuild -create-xcframework "${libraries[@]}" \
    -output "$build/PhotoClientFFI.xcframework" >/dev/null

# Only now, by renaming, so that a build in Xcode never sees half of it.
if [[ -e "$out/PhotoClientFFI.xcframework" ]]; then
    mv "$out/PhotoClientFFI.xcframework" "$build/previous.xcframework"
fi
mv "$build/PhotoClientFFI.xcframework" "$out/PhotoClientFFI.xcframework"
mv "$build/bindings/PhotoClient.swift" "$out/PhotoClient.swift"
rm -rf "$build"
du -sh "$out"/*
