#!/usr/bin/env bash
# Builds libphoto_ffi.so for arm64-v8a and x86_64 and the Kotlin file into
# android/core-bindings/generated: jniLibs and kotlin are source folders for Gradle.
# The Kotlin code needs net.java.dev.jna:jna (aar) and kotlinx-coroutines.
set -euo pipefail
cd "$(dirname "$0")/.."

out=android/core-bindings/generated
# At most minSdk in android/app/build.gradle.kts.
api=29
ndk="${ANDROID_NDK_HOME:-/opt/homebrew/share/android-commandlinetools/ndk/27.1.12297006}"
tools=("$ndk"/toolchains/llvm/prebuilt/*/bin)
tools="${tools[0]}"
[[ -x "$tools/llvm-ar" ]] || {
    echo "No NDK at $ndk, set ANDROID_NDK_HOME" >&2
    exit 1
}

rustup target add aarch64-linux-android x86_64-linux-android >/dev/null 2>&1
export PATH="$tools:$PATH" ANDROID_NDK_ROOT="$ndk"
export CARGO_PROFILE_RELEASE_STRIP=debuginfo CARGO_PROFILE_RELEASE_LTO=thin
# Android 15 and later have devices with memory pages of 16 KiB.
export RUSTFLAGS="-C link-arg=-Wl,-z,max-page-size=16384 --remap-path-prefix=$PWD= --remap-path-prefix=${CARGO_HOME:-$HOME/.cargo}=cargo --remap-path-prefix=$(rustc --print sysroot)/lib/rustlib/src/rust=rust"

build() {
    local target="$1" abi="$2" name="${1//-/_}"
    local upper
    upper="$(tr '[:lower:]' '[:upper:]' <<<"$name")"
    export "CARGO_TARGET_${upper}_LINKER=$tools/$target$api-clang"
    export "CC_$name=$tools/$target$api-clang" "AR_$name=$tools/llvm-ar" \
        "RANLIB_$name=$tools/llvm-ranlib"
    cargo rustc -p photo-ffi --release --locked --target "$target" -j 4 --crate-type cdylib
    mkdir -p "$out/jniLibs/$abi"
    "$tools/llvm-strip" --strip-unneeded -o "$out/jniLibs/$abi/libphoto_ffi.so" \
        "target/$target/release/libphoto_ffi.so"
}
build aarch64-linux-android arm64-v8a
build x86_64-linux-android x86_64

unset RUSTFLAGS
cargo run -p photo-ffi --features bindgen --bin bindgen-kotlin --locked -j 4 -- \
    generate --language kotlin --no-format --out-dir "$out/kotlin" \
    target/aarch64-linux-android/release/libphoto_ffi.so
du -sh "$out"/jniLibs/* "$out/kotlin"
