#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

DIST_DIR="$ROOT_DIR/dist"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/crane-mock-dist.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "=== Cleaning previous dist/ ==="
rm -rf "$DIST_DIR"
mkdir -p \
  "$DIST_DIR/include" \
  "$DIST_DIR/apple" \
  "$DIST_DIR/android/jniLibs/arm64-v8a" \
  "$DIST_DIR/android/jniLibs/x86_64" \
  "$DIST_DIR/jvm/macos-arm64" \
  "$DIST_DIR/jvm/linux-x86_64" \
  "$DIST_DIR/jvm/linux-aarch64" \
  "$DIST_DIR/native/macos-arm64" \
  "$DIST_DIR/native/macos-x86_64" \
  "$DIST_DIR/native/linux-x86_64" \
  "$DIST_DIR/native/linux-aarch64"

cp include/crane_mock.h "$DIST_DIR/include/crane_mock.h"
cp include/module.modulemap "$DIST_DIR/include/module.modulemap"

build_static() {
  local target="$1"
  local out_path="$2"
  echo "--- Building static libcrane_mock.a for $target ---"
  zig build -Dtarget="$target" -Doptimize=ReleaseSafe -Dstrip=true -Dlinkage=static -Djni=false --prefix "$TMP_DIR/stage-$target"
  if [[ "$target" == *macos* || "$target" == *ios* || "$target" == *tvos* || "$target" == *watchos* || "$target" == *visionos* ]]; then
    # Repack bundled compiler_rt object with Apple libtool for strict 8-byte Mach-O alignment in ld64
    local repack_dir="$TMP_DIR/repack-$target"
    mkdir -p "$repack_dir"
    (
      cd "$repack_dir"
      ar x "$TMP_DIR/stage-$target/lib/libcrane_mock.a"
      chmod 644 *.o
      libtool -static -o "$out_path" *.o
    )
  else
    cp "$TMP_DIR/stage-$target/lib/libcrane_mock.a" "$out_path"
  fi
}

build_dylib_jni() {
  local target="$1"
  local ext="$2"
  local out_path="$3"
  echo "--- Building JNI dynamic libcrane_mock.$ext for $target ---"
  zig build dylib -Dtarget="$target" -Doptimize=ReleaseSafe -Dstrip=true -Djni=true --prefix "$TMP_DIR/stage-jni-$target"
  local src
  src="$(find "$TMP_DIR/stage-jni-$target/lib" -maxdepth 1 -type f -name "libcrane_mock*${ext}*" | head -n 1)"
  cp "$src" "$out_path"
}

echo "=== 1. Native static libraries (Qt / Ratatui / Bubble Tea / C) ==="
build_static "aarch64-macos"   "$DIST_DIR/native/macos-arm64/libcrane_mock.a"
build_static "x86_64-macos"    "$DIST_DIR/native/macos-x86_64/libcrane_mock.a"
build_static "x86_64-linux-gnu"  "$DIST_DIR/native/linux-x86_64/libcrane_mock.a"
build_static "aarch64-linux-gnu" "$DIST_DIR/native/linux-aarch64/libcrane_mock.a"

echo "=== 2. Apple XCFramework (macOS, iOS, tvOS, watchOS, visionOS + Simulators) ==="
mkdir -p "$TMP_DIR/apple"
lipo -create \
  "$DIST_DIR/native/macos-arm64/libcrane_mock.a" \
  "$DIST_DIR/native/macos-x86_64/libcrane_mock.a" \
  -output "$TMP_DIR/apple/libcrane_mock-macos.a"

build_static "aarch64-ios"                "$TMP_DIR/apple/libcrane_mock-ios.a"
build_static "aarch64-ios-simulator"      "$TMP_DIR/apple/libcrane_mock-ios-sim.a"
build_static "aarch64-tvos"               "$TMP_DIR/apple/libcrane_mock-tvos.a"
build_static "aarch64-tvos-simulator"     "$TMP_DIR/apple/libcrane_mock-tvos-sim.a"
build_static "aarch64-watchos"            "$TMP_DIR/apple/libcrane_mock-watchos.a"
build_static "aarch64-watchos-simulator"  "$TMP_DIR/apple/libcrane_mock-watchos-sim.a"
build_static "aarch64-visionos"           "$TMP_DIR/apple/libcrane_mock-visionos.a"
build_static "aarch64-visionos-simulator" "$TMP_DIR/apple/libcrane_mock-visionos-sim.a"

xcodebuild -create-xcframework \
  -library "$TMP_DIR/apple/libcrane_mock-macos.a"        -headers "$DIST_DIR/include" \
  -library "$TMP_DIR/apple/libcrane_mock-ios.a"          -headers "$DIST_DIR/include" \
  -library "$TMP_DIR/apple/libcrane_mock-ios-sim.a"      -headers "$DIST_DIR/include" \
  -library "$TMP_DIR/apple/libcrane_mock-tvos.a"         -headers "$DIST_DIR/include" \
  -library "$TMP_DIR/apple/libcrane_mock-tvos-sim.a"     -headers "$DIST_DIR/include" \
  -library "$TMP_DIR/apple/libcrane_mock-watchos.a"      -headers "$DIST_DIR/include" \
  -library "$TMP_DIR/apple/libcrane_mock-watchos-sim.a"  -headers "$DIST_DIR/include" \
  -library "$TMP_DIR/apple/libcrane_mock-visionos.a"     -headers "$DIST_DIR/include" \
  -library "$TMP_DIR/apple/libcrane_mock-visionos-sim.a" -headers "$DIST_DIR/include" \
  -output "$DIST_DIR/apple/CraneMock.xcframework"

echo "=== 3. Android JNI & Desktop JVM dynamic libraries ==="
build_dylib_jni "aarch64-linux-android" "so"    "$DIST_DIR/android/jniLibs/arm64-v8a/libcrane_mock.so"
build_dylib_jni "x86_64-linux-android"  "so"    "$DIST_DIR/android/jniLibs/x86_64/libcrane_mock.so"
build_dylib_jni "aarch64-macos"         "dylib" "$DIST_DIR/jvm/macos-arm64/libcrane_mock.dylib"
install_name_tool -id "@rpath/libcrane_mock.dylib" "$DIST_DIR/jvm/macos-arm64/libcrane_mock.dylib"
build_dylib_jni "x86_64-linux-gnu"      "so"    "$DIST_DIR/jvm/linux-x86_64/libcrane_mock.so"
build_dylib_jni "aarch64-linux-gnu"     "so"    "$DIST_DIR/jvm/linux-aarch64/libcrane_mock.so"

echo "=== 4. Writing dist/SHA256SUMS ==="
(
  cd "$DIST_DIR"
  find . -type f ! -name "SHA256SUMS" | sort | xargs shasum -a 256 > SHA256SUMS
)

echo "=== dist/ build complete! ==="
ls -lh "$DIST_DIR/native/macos-arm64/libcrane_mock.a" \
       "$DIST_DIR/android/jniLibs/arm64-v8a/libcrane_mock.so" \
       "$DIST_DIR/jvm/macos-arm64/libcrane_mock.dylib"
ls -la "$DIST_DIR/apple/CraneMock.xcframework"
