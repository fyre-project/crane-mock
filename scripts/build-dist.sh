#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

DIST_DIR="$ROOT_DIR/dist"
TMP_DIR="$(mktemp -d /tmp/crane-mock-dist.XXXXXX)"
trap 'rm -rf "$TMP_DIR"' EXIT
# The libraries for Linux and Windows contain the path of the cache.
export ZIG_GLOBAL_CACHE_DIR="$TMP_DIR/cache"

echo "=== Cleaning previous dist/ ==="
rm -rf "$DIST_DIR"
mkdir -p \
  "$DIST_DIR/include" \
  "$DIST_DIR/apple" \
  "$DIST_DIR/android/jniLibs/arm64-v8a" \
  "$DIST_DIR/android/jniLibs/x86_64" \
  "$DIST_DIR/jvm/macos-arm64" \
  "$DIST_DIR/jvm/macos-x86_64" \
  "$DIST_DIR/jvm/linux-x86_64" \
  "$DIST_DIR/jvm/linux-aarch64" \
  "$DIST_DIR/native/macos-arm64" \
  "$DIST_DIR/native/macos-x86_64" \
  "$DIST_DIR/native/linux-x86_64" \
  "$DIST_DIR/native/linux-aarch64" \
  "$DIST_DIR/native/windows-x86_64" \
  "$DIST_DIR/native/windows-aarch64"

cp include/crane_mock.h "$DIST_DIR/include/crane_mock.h"
cp include/module.modulemap "$DIST_DIR/include/module.modulemap"

build_static() {
  local target="$1"
  local out_path="$2"
  echo "--- Building static libcrane_mock.a for $target ---"
  if [[ "$target" == *-ilp32 ]]; then
    zig build object -Dtarget="$target" -Doptimize=ReleaseSafe -Dstrip=true -Djni=false --prefix "$TMP_DIR/stage-$target"
    libtool -static -o "$out_path" "$TMP_DIR/stage-$target/lib/crane_mock.o"
    return
  fi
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
    if [[ -f "$TMP_DIR/stage-$target/lib/libcrane_mock.a" ]]; then
      cp "$TMP_DIR/stage-$target/lib/libcrane_mock.a" "$out_path"
    elif [[ -f "$TMP_DIR/stage-$target/lib/crane_mock.lib" ]]; then
      cp "$TMP_DIR/stage-$target/lib/crane_mock.lib" "$out_path"
    else
      echo "ERROR: static archive not found for $target in $TMP_DIR/stage-$target/lib" >&2
      exit 1
    fi
  fi
}

# One library for several kinds of processors.
build_fat() {
  local out_path="$1" target libraries=()
  shift
  for target in "$@"; do
    build_static "$target" "$TMP_DIR/apple/$target.a"
    libraries+=("$TMP_DIR/apple/$target.a")
  done
  lipo -create "${libraries[@]}" -output "$out_path"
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
build_static "x86_64-linux-gnu"   "$DIST_DIR/native/linux-x86_64/libcrane_mock.a"
build_static "aarch64-linux-gnu"  "$DIST_DIR/native/linux-aarch64/libcrane_mock.a"
build_static "x86_64-windows-gnu" "$DIST_DIR/native/windows-x86_64/libcrane_mock.a"
build_static "aarch64-windows-gnu" "$DIST_DIR/native/windows-aarch64/libcrane_mock.a"

echo "=== 2. Apple XCFramework (macOS, iOS, tvOS, watchOS, visionOS + Simulators) ==="
mkdir -p "$TMP_DIR/apple"
lipo -create \
  "$DIST_DIR/native/macos-arm64/libcrane_mock.a" \
  "$DIST_DIR/native/macos-x86_64/libcrane_mock.a" \
  -output "$TMP_DIR/apple/libcrane_mock-macos.a"

build_static "aarch64-ios"                "$TMP_DIR/apple/libcrane_mock-ios.a"
build_fat "$TMP_DIR/apple/libcrane_mock-ios-sim.a" aarch64-ios-simulator x86_64-ios-simulator
build_static "aarch64-tvos"               "$TMP_DIR/apple/libcrane_mock-tvos.a"
build_fat "$TMP_DIR/apple/libcrane_mock-tvos-sim.a" aarch64-tvos-simulator x86_64-tvos-simulator
# The second one is arm64_32, for watches before Series 9.
build_fat "$TMP_DIR/apple/libcrane_mock-watchos.a" aarch64-watchos aarch64-watchos-ilp32
build_fat "$TMP_DIR/apple/libcrane_mock-watchos-sim.a" aarch64-watchos-simulator x86_64-watchos-simulator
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
build_dylib_jni "x86_64-macos"          "dylib" "$DIST_DIR/jvm/macos-x86_64/libcrane_mock.dylib"
install_name_tool -id "@rpath/libcrane_mock.dylib" "$DIST_DIR/jvm/macos-x86_64/libcrane_mock.dylib"
build_dylib_jni "x86_64-linux-gnu"      "so"    "$DIST_DIR/jvm/linux-x86_64/libcrane_mock.so"
build_dylib_jni "aarch64-linux-gnu"     "so"    "$DIST_DIR/jvm/linux-aarch64/libcrane_mock.so"

echo "=== 3b. Verifying Android 16 KB ELF alignment (p_align == 0x4000) & DT_SONAME ==="
python3 - "$DIST_DIR/android/jniLibs/arm64-v8a/libcrane_mock.so" "$DIST_DIR/android/jniLibs/x86_64/libcrane_mock.so" <<'PY'
import struct, sys
for path in sys.argv[1:]:
    data = open(path, "rb").read()
    assert data[:4] == b"\x7fELF" and data[4] == 2, f"Not 64-bit ELF: {path}"
    e_phoff, = struct.unpack_from("<Q", data, 32)
    e_phentsize, e_phnum = struct.unpack_from("<HH", data, 54)
    e_shoff, = struct.unpack_from("<Q", data, 40)
    e_shentsize, e_shnum = struct.unpack_from("<HH", data, 58)
    aligns = []
    for i in range(e_phnum):
        p_type, _, _, _, _, _, _, p_align = struct.unpack_from("<IIQQQQQQ", data, e_phoff + i * e_phentsize)
        if p_type == 1:
            aligns.append(p_align)
    assert aligns and all(a == 0x4000 for a in aligns), f"Expected all PT_LOAD p_align == 0x4000 in {path}, got {[hex(a) for a in aligns]}"
    soname = None
    for i in range(e_shnum):
        _, sh_type, _, _, sh_offset, sh_size, sh_link = struct.unpack_from("<IIQQQQI", data, e_shoff + i * e_shentsize)
        if sh_type == 6:
            str_off, str_sz = struct.unpack_from("<QQ", data, e_shoff + sh_link * e_shentsize + 24)
            dynstr = data[str_off:str_off + str_sz]
            for j in range(0, sh_size, 16):
                d_tag, d_val = struct.unpack_from("<qQ", data, sh_offset + j)
                if d_tag == 14:
                    soname = dynstr[d_val:dynstr.index(0, d_val)].decode()
    assert soname == "libcrane_mock.so", f"Expected DT_SONAME=libcrane_mock.so in {path}, got {soname}"
    print(f"OK {path}: PT_LOAD p_align={[hex(a) for a in aligns]}, DT_SONAME={soname}")
PY

echo "=== 4. Looking for paths of this computer ==="
if grep -rlF -e "$HOME" -e "$ROOT_DIR" "$DIST_DIR"; then
  echo "ERROR: these files name a folder of this computer" >&2
  exit 1
fi

echo "=== 5. Writing & verifying dist/SHA256SUMS ==="
(
  cd "$DIST_DIR"
  find . -type f ! -name "SHA256SUMS" | sort | xargs shasum -a 256 > SHA256SUMS
  shasum -a 256 -c SHA256SUMS > /dev/null
)

echo "=== dist/ build complete! ==="
ls -lh "$DIST_DIR/native/macos-arm64/libcrane_mock.a" \
       "$DIST_DIR/native/windows-x86_64/libcrane_mock.a" \
       "$DIST_DIR/native/windows-aarch64/libcrane_mock.a" \
       "$DIST_DIR/android/jniLibs/arm64-v8a/libcrane_mock.so" \
       "$DIST_DIR/android/jniLibs/x86_64/libcrane_mock.so" \
       "$DIST_DIR/jvm/macos-arm64/libcrane_mock.dylib" \
       "$DIST_DIR/jvm/macos-x86_64/libcrane_mock.dylib"
ls -la "$DIST_DIR/apple/CraneMock.xcframework"
