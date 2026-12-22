<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/fyre-project/fyre-brand/main/svg/fyre-lockup-dark.svg" />
    <source media="(prefers-color-scheme: light)" srcset="https://raw.githubusercontent.com/fyre-project/fyre-brand/main/svg/fyre-lockup-light.svg" />
    <img alt="fyre" src="https://raw.githubusercontent.com/fyre-project/fyre-brand/main/svg/fyre-lockup-dark.svg" height="64" />
  </picture>
</p>

# Crane Mock (`crane-mock`)

Shared **Zig 0.16.0** dialect-agnostic mock **Crane** engine for the **Fyre** native UI ecosystem — implementing **VML 2.0 Core**, **VSS 1.0 Core**, **RFC 9110 `Accept` negotiation**, **thread-safe `GeometrySnapshot` hit-testing**, and both **`LocalVMLMockHost`** and **`ProgrammaticMockHost`** behind one stable **C ABI (`include/crane_mock.h`)** and built-in **JNI bindings**.

Every Fyre client links the exact same compiled Zig engine instead of duplicating VML/VSS parsers and mock host state machines across languages.

## Highlights

- **Pure Zig 0.16.0, Zero External Dependencies** — Uses Zig's stdlib (`std.heap.smp_allocator`, OS-futex `std.Io.Mutex`) with zero C/C++ third-party libraries and zero Android NDK or JDK header requirements.
- **VML 2.0 Core Parser & Serializer** — Strict case-sensitive XML 1.0 parser with raw text in `<style>` and `<script>`, rejecting DTD/ENTITY/ATTLIST/ELEMENT/NOTATION/PI-DTD bypasses, supporting `<vml>`/`<head>`/`<body>` extraction, `<FontFace>`, `<head>` lifecycle templates, strict boolean attributes, numeric newline entities, `u64.max` node ID wraparound, and iterative 2,000+ depth traversal.
- **VSS 1.0 Core Cascade Engine** — Complete `@import` (cycle detection + max depth 8), `@layer`, `@media`, `@supports` (O(1) capability checks + memoized signature probes), `@font-face`, CSS Nesting (`&`), `:is()`/`:where()`/`:not()`/`:has()`/`:nth-child()`/interactive pseudo-classes, inherited `--*` custom properties, `var()`/`attr()` substitution with anti-billion-laughs caps, `reset;`, resolved `style="..."` attributes with and without a stylesheet, addresses resolved with the WHATWG URL algorithm, and interned `styleTable` diffs.
- **Lossless Binary Wire Codec (`FYRE_WIRE_V2`)** — Compact little-endian TLV wire format preserving exact `uint64_t` IDs (`UInt64.max`), IEEE-754 doubles, and iterative pre-order trees with `crane_wire_to_json()` debug formatting.
- **Boot-Time Dialect Manifests & DevTools/MCP** — Dynamic `DialectManifest` custom element registry (with O(1) exact lookup, case-insensitive suggestions, VSS `@supports` sync, schema-driven `ControlState` inference, and arguments in which `attr()` stays as it is written) and mock DevTools / MCP lifecycle endpoints.
- **Everything a Page Asks of a Client** — Tests emit calls of a page to native code (`emit_call`, answered with `respond_call`), addresses for the browser (`emit_open_url`), requests to measure (`emit_measure`), and commits inside an animation (`emit_ops`).
- **One Profile per Tab, and Only the App's Own Sites** — Each tab has its own `ClientProfile` for media queries and the `Accept` header. After `set_sites`, an address of any other site becomes a `CRANE_EVENT_OPEN_URL`.
- **Offline Screens** — Every page comes with its address, its title and the lifecycle templates of its `<head>`, already styled by the page's stylesheets.
- **Pre-Built Multi-Platform Assets (`dist/`)** — Ready-to-link compiled libraries for Apple (`CraneMock.xcframework`), Android (`jniLibs/*.so`), Desktop JVM (`.dylib`/`.so`), and C/C++/Rust/Go (`.a`).

## Pre-Built Compiled Assets (`dist/`)

| Consumer | Compiled Asset Path | Targets Included |
| --- | --- | --- |
| **Apple / SwiftUI** ([`fyre-swiftui`](https://github.com/fyre-project/fyre-swiftui)) | `dist/apple/CraneMock.xcframework` | macOS (`arm64`+`x86_64`), iOS + Sim, tvOS + Sim, watchOS + Sim, visionOS + Sim |
| **Android / Jetpack** ([`fyre-jetpack`](https://github.com/fyre-project/fyre-jetpack)) | `dist/android/jniLibs/{arm64-v8a,x86_64}/libcrane_mock.so` | Android JNI (`arm64-v8a`, `x86_64`) |
| **JVM Unit Tests** ([`fyre-jetpack`](https://github.com/fyre-project/fyre-jetpack)) | `dist/jvm/{macos-arm64,linux-x86_64,linux-aarch64}/libcrane_mock.*` | Host Gradle/JUnit JNI |
| **Qt / Ratatui / Bubble Tea / C** | `dist/native/{macos-arm64,macos-x86_64,linux-x86_64,linux-aarch64}/libcrane_mock.a` | Static archive + `dist/include/crane_mock.h` |

## Building & Testing from Source

Requires **Zig 0.16.0**:

```bash
# Run all Zig unit, security, VSS 1.0, geometry & concurrency tests
zig build test

# Build host static library + header into zig-out/
zig build

# Build host JNI-enabled dynamic library
zig build dylib -Djni=true

# Cross-compile all Apple XCFramework, Android JNI, JVM, and native static assets into dist/
./scripts/build-dist.sh

# Publish dist/ as a release on GitHub, with every file that a client downloads
./scripts/release.sh notes.md
```

## Specifications & Ecosystem

- **[VML 2.0 Specification](https://github.com/fyre-project/vml-spec)** — View Markup Language Core & Dialect Profiles
- **[VSS 1.0 Specification](https://github.com/fyre-project/vss-spec)** — View Style Sheets Core Cascade & Modifier Composition
- **[Fyre Client Specification & Skill](https://github.com/fyre-project/client-spec)** — Architecture guide & interactive Agent Skill for building new Fyre clients
