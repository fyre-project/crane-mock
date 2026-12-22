#!/usr/bin/env bash
# Builds the libraries in dist/, which the clients link.
#
#   scripts/build-dist.sh           dist/apple, for fyre-swiftui
#   scripts/build-dist.sh windows   dist/windows, for fyre-winui3
#   scripts/build-dist.sh all       for all platforms
#
# Only these two clients follow the source for now. The other files in dist/ stay as the other clients know them.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

DIST_DIR="$ROOT_DIR/dist"
TMP_DIR="$(mktemp -d /tmp/crane-mock-dist.XXXXXX)"
trap 'rm -rf "$TMP_DIR"' EXIT
# The libraries for Linux and Windows contain the path of the cache.
export ZIG_GLOBAL_CACHE_DIR="$TMP_DIR/cache"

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

# Builds a library for each of these targets, four at a time.
build_apple() {
  local target job jobs=()
  for target in "$@"; do
    build_static "$target" "$TMP_DIR/apple/$target.a" &
    jobs+=($!)
    if ((${#jobs[@]} == 4)); then
      for job in "${jobs[@]}"; do wait "$job"; done
      jobs=()
    fi
  done
  for job in ${jobs[@]+"${jobs[@]}"}; do wait "$job"; done
}

# Puts the library $1 into the framework. It is for all the targets that follow.
add_to_framework() {
  local library="$TMP_DIR/apple/$1" target files=()
  shift
  for target in "$@"; do files+=("$TMP_DIR/apple/$target.a"); done
  if (($# == 1)); then
    cp "${files[0]}" "$library"
  else
    lipo -create "${files[@]}" -output "$library"
  fi
  framework+=(-library "$library" -headers include)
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

build_apple_framework() {
  echo "=== Apple XCFramework (macOS, iOS, tvOS, watchOS, visionOS + Simulators) ==="
  mkdir -p "$TMP_DIR/apple" "$DIST_DIR/apple"
  build_apple \
    aarch64-macos x86_64-macos \
    aarch64-ios aarch64-ios-simulator x86_64-ios-simulator \
    aarch64-tvos aarch64-tvos-simulator x86_64-tvos-simulator \
    aarch64-watchos aarch64-watchos-ilp32 aarch64-watchos-simulator x86_64-watchos-simulator \
    aarch64-visionos aarch64-visionos-simulator
  framework=()
  add_to_framework libcrane_mock-macos.a aarch64-macos x86_64-macos
  add_to_framework libcrane_mock-ios.a aarch64-ios
  add_to_framework libcrane_mock-ios-sim.a aarch64-ios-simulator x86_64-ios-simulator
  add_to_framework libcrane_mock-tvos.a aarch64-tvos
  add_to_framework libcrane_mock-tvos-sim.a aarch64-tvos-simulator x86_64-tvos-simulator
  # The second one is arm64_32, for watches before Series 9.
  add_to_framework libcrane_mock-watchos.a aarch64-watchos aarch64-watchos-ilp32
  add_to_framework libcrane_mock-watchos-sim.a aarch64-watchos-simulator x86_64-watchos-simulator
  add_to_framework libcrane_mock-visionos.a aarch64-visionos
  add_to_framework libcrane_mock-visionos-sim.a aarch64-visionos-simulator
  rm -rf "$DIST_DIR/apple/CraneMock.xcframework"
  xcodebuild -create-xcframework "${framework[@]}" -output "$DIST_DIR/apple/CraneMock.xcframework"
}

# The folders have the names that .NET uses for the two platforms.
build_windows() {
  echo "=== Windows DLLs ==="
  local platform
  for platform in x64:x86_64 arm64:aarch64; do
    zig build dylib -Dtarget="${platform#*:}-windows-gnu" -Doptimize=ReleaseSafe -Dstrip=true --prefix "$TMP_DIR/stage-windows-${platform%:*}"
    mkdir -p "$DIST_DIR/windows/win-${platform%:*}"
    cp "$TMP_DIR/stage-windows-${platform%:*}/bin/crane_mock.dll" "$DIST_DIR/windows/win-${platform%:*}/"
  done
}

case "${1:-}" in
  "") built="$DIST_DIR/apple" ;;
  windows) built="$DIST_DIR/windows" ;;
  all) built="$DIST_DIR" ;;
  *) echo "build-dist.sh [windows|all]" >&2; exit 2 ;;
esac
[[ "${1:-}" == windows ]] || build_apple_framework
[[ -z "${1:-}" ]] || build_windows

if [[ "${1:-}" == all ]]; then
  rm -rf "$DIST_DIR"/{include,native,android,jvm}
  mkdir -p "$DIST_DIR"/include "$DIST_DIR"/android/jniLibs/{arm64-v8a,x86_64} \
    "$DIST_DIR"/jvm/{macos-arm64,macos-x86_64,linux-x86_64,linux-aarch64} \
    "$DIST_DIR"/native/{macos-arm64,macos-x86_64,linux-x86_64,linux-aarch64,windows-x86_64,windows-aarch64}
  cp include/crane_mock.h include/module.modulemap "$DIST_DIR/include"

  echo "=== Native static libraries (Qt / Ratatui / Bubble Tea / C) ==="
  build_static "aarch64-macos"   "$DIST_DIR/native/macos-arm64/libcrane_mock.a"
  build_static "x86_64-macos"    "$DIST_DIR/native/macos-x86_64/libcrane_mock.a"
  build_static "x86_64-linux-gnu"   "$DIST_DIR/native/linux-x86_64/libcrane_mock.a"
  build_static "aarch64-linux-gnu"  "$DIST_DIR/native/linux-aarch64/libcrane_mock.a"
  build_static "x86_64-windows-gnu" "$DIST_DIR/native/windows-x86_64/libcrane_mock.a"
  build_static "aarch64-windows-gnu" "$DIST_DIR/native/windows-aarch64/libcrane_mock.a"

  echo "=== Android JNI & Desktop JVM dynamic libraries ==="
  build_dylib_jni "aarch64-linux-android" "so"    "$DIST_DIR/android/jniLibs/arm64-v8a/libcrane_mock.so"
  build_dylib_jni "x86_64-linux-android"  "so"    "$DIST_DIR/android/jniLibs/x86_64/libcrane_mock.so"
  build_dylib_jni "aarch64-macos"         "dylib" "$DIST_DIR/jvm/macos-arm64/libcrane_mock.dylib"
  install_name_tool -id "@rpath/libcrane_mock.dylib" "$DIST_DIR/jvm/macos-arm64/libcrane_mock.dylib"
  build_dylib_jni "x86_64-macos"          "dylib" "$DIST_DIR/jvm/macos-x86_64/libcrane_mock.dylib"
  install_name_tool -id "@rpath/libcrane_mock.dylib" "$DIST_DIR/jvm/macos-x86_64/libcrane_mock.dylib"
  build_dylib_jni "x86_64-linux-gnu"      "so"    "$DIST_DIR/jvm/linux-x86_64/libcrane_mock.so"
  build_dylib_jni "aarch64-linux-gnu"     "so"    "$DIST_DIR/jvm/linux-aarch64/libcrane_mock.so"

  echo "=== Verifying Android 16 KB ELF alignment (p_align == 0x4000) & DT_SONAME ==="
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
fi

echo "=== Looking for paths of this computer ==="
if grep -rlF -e "$HOME" -e "$ROOT_DIR" "$built"; then
  echo "ERROR: these files name a folder of this computer" >&2
  exit 1
fi

echo "=== Writing dist/SHA256SUMS ==="
(cd "$DIST_DIR" && find . -type f ! -name SHA256SUMS | sort | xargs shasum -a 256 > SHA256SUMS)
ls -lR "$built" | head -40
