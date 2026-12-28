<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/fyre-project/fyre-brand/main/svg/fyre-lockup-dark.svg" />
    <source media="(prefers-color-scheme: light)" srcset="https://raw.githubusercontent.com/fyre-project/fyre-brand/main/svg/fyre-lockup-light.svg" />
    <img alt="fyre" src="https://raw.githubusercontent.com/fyre-project/fyre-brand/main/svg/fyre-lockup-dark.svg" height="64" />
  </picture>
</p>

# Crane Mock (`crane-mock`)

This engine stands in for the real **Crane**, to find out what Crane has to offer to a client. It parses VML and VSS, keeps the tree of a page and sends it to the client, and it passes on what the user does. Clients call it through C (`include/crane_mock.h`) or JNI.

It grows together with [`fyre-swiftui`](https://github.com/fyre-project/fyre-swiftui), and anything can change at any time. So it has **no versions and no releases**: a client names the commit that it uses. The other clients wait until the SwiftUI client is done, and stay on the build of 14 December 2026.

## Highlights

- **Pure Zig 0.16.0, Zero External Dependencies** — Uses Zig's stdlib (`std.heap.smp_allocator`, OS-futex `std.Io.Mutex`) with zero C/C++ third-party libraries and zero Android NDK or JDK header requirements.
- **VML Parser & Serializer** — Strict case-sensitive VML parser with attributes without a value, raw text in `<style>` and `<script>`, rejecting DTD/ENTITY/ATTLIST/ELEMENT/NOTATION/PI-DTD bypasses, supporting `<vml>`/`<head>`/`<body>` extraction, `<FontFace>`, `<head>` lifecycle templates, strict boolean attributes, numeric newline entities, `u64.max` node ID wraparound, and iterative 2,000+ depth traversal.
- **VSS Cascade Engine** — Complete `@import` (cycle detection + max depth 8), `@layer`, `@media`, `@supports` (O(1) capability checks + memoized signature probes), `@font-face`, CSS Nesting (`&`), `:is()`/`:where()`/`:not()`/`:has()`/`:nth-child()`/interactive pseudo-classes, inherited `--*` custom properties, `var()`/`attr()` substitution with anti-billion-laughs caps, `reset;`, resolved `style="..."` attributes with and without a stylesheet, the styles that the server of a page allows (`style-src`), addresses resolved with the WHATWG URL algorithm, those in the modifiers of a stylesheet relative to that stylesheet, and interned `styleTable` diffs.
- **Lossless Binary Wire Codec (`FYRE_WIRE_V2`)** — Compact little-endian TLV wire format preserving exact `uint64_t` IDs (`UInt64.max`), IEEE-754 doubles, and iterative pre-order trees with `crane_wire_to_json()` debug formatting.
- **Boot-Time Dialect Manifests & DevTools/MCP** — Dynamic `DialectManifest` custom element registry (with O(1) exact lookup, case-insensitive suggestions, VSS `@supports` sync, the attributes that hold the value, the range and the states of a control or a password, the value that counts without them, arguments in which `attr()` stays as it is written, and modifiers for which a client has to prepare an element, so that the engine says which elements a rule can give them) and mock DevTools / MCP lifecycle endpoints.
- **Everything a Page Asks of a Client** — Tests emit calls of a page to native code (`emit_call`, answered with `respond_call`), addresses for the browser (`emit_open_url`), requests to measure (`emit_measure`) or to follow the pointer (`emit_hover`), and commits inside an animation (`emit_ops`). If a page goes away while it waits for an answer, the client hears that, too.
- **Forms as in a Browser** — `<WebForm>` works like `<form>` in the HTML Standard, and the engine does all of it: which control belongs to which form, the data in three encodings, the checks with their texts and selectors such as `:invalid`, the Return key, `reset`, files, redirects, the addresses that a server allows with `form-action`, and never the same order twice without asking. A route of a test gets the method, the address and the data, and answers with a status, a page or a redirect. This engine runs no JavaScript, so a test stands in for the scripts of a page with `set_event_hook` and `run_script`.
- **Values Written in One Way** — A date, a number and a color always reach the client in the same form, in the time zone of the user and inside their range. For every value that the engine cannot read, there is a warning in the console.
- **One Profile per Tab, and Only the App's Own Sites** — Each tab has its own `ClientProfile` for media queries and the `Accept` header. After `set_sites`, an address of any other site becomes a `CRANE_EVENT_OPEN_URL`.
- **Pages That Wait** — The last 8 pages stay for ten minutes after another page has covered them. "Back" brings the same elements back, with everything that was typed, also without a network. A page that has to be built again later gets back what was typed, too, apart from passwords. The history also knows where each scroll view was, for a page that has to be built again and for a step within one page.
- **After a Restart** — A system often ends an app in the background. The client saves each tab before, and opens it again after the next start: the whole history with the state of each entry, what was typed and where the pages were scrolled, and `sessionStorage`, as in a browser. The page in front loads at once, and every other one when somebody goes there.
- **Several Back Stacks, One History** — An app can have a back stack in each of its tabs. A new page in one of them drops entries from the history, as in a browser, but not from the other stacks: their pages wait outside of the history and come back as they were. The client names the entry to which the user goes and those that the user leaves, and scripts see nothing of it.
- **Links** — A tap on a link is a `click` for the page, as in a browser. If no script stops it, the engine follows the link, and the client shows the next page as a push or in the browser, as it has said for each element. Everything else comes in place, without a transition. If the router of a framework opens the page itself, that is the same push, however long it takes. Each new entry names the link that has led to it. A script says how its page opens with `document.startViewTransition({ types: ["push"], update })`, as on the web. `sheet`, `fullScreenCover` and `popToRoot` work in the same way.
- **Places on a Page** — A link to `#prices` leads to the element with this ID, as in a browser: the page scrolls there and gives it the focus, its scripts hear `popstate` and `hashchange`, `:target` finds it, and "Back" leads to where the user was. A new page opens at the place that its address names. Without such a place, the first element with `autofocus` has the focus.
- **While a Page Loads** — The client hears when a tab begins to load a page, whoever wants that, and why a page does not come. So it can show the next screen of a push at once. It can also stop the loading, and something newer takes its place, as in a browser.
- **Leaving a Page** — A page hears `beforeunload` and can ask the user to stay, before the server gets the next request. The engine asks once for all pages, waits at most one second for a script, and tells the client beforehand which page can ask. A page below a push or a sheet is not left, and stays longer than the others if it can ask.
- **Files From a Server** — An answer that is no page, such as a PDF, is a file. The client says where it goes, and the engine writes it there as it comes. After a broken connection, it asks for the rest, by itself and again when the client wants it. A route of a test can answer with headers, in pieces, and with an end in the middle.
- **Images, Fonts, 3D Models and Videos** — The client asks the engine for each of them, and gets the bytes piece by piece. The engine checks what the server of the page allows (`Content-Security-Policy`), what another website allows (CORS), and each redirect. A file that the client still has does not come again, and a video comes in the parts that the player wants. If the player loads the parts of a stream itself, the client asks first which of them the page may load. A font is taken apart, checked and written anew first, by the rules of Chrome and Firefox, because a broken one can be a way into the client.
- **Websites Inside of a Page** — A client can show a website as a browser does in an `<iframe>`, with a web view of its system. The engine says whether the page may show it, and gives the web view what the server of the page says about websites (`frame-src`, `sandbox`, `Referrer-Policy`), so that a redirect or a link inside goes by the same rules.
- **A Server That Takes Its Time** — A route can answer later, on any thread, for pages and for files. The route `*` answers everything that no other one does. So a test, or an app that only has this engine, can ask a real server.
- **Addresses for Every Client** — `crane_resolve_url` reads an address with the WHATWG URL algorithm, so that a client and the engine always agree where it leads.
- **Offline Screens** — Every page comes with its address, its title and the lifecycle templates of its `<head>`, already styled by the page's stylesheets. It says whether it comes from a cache, so that a client can tell how old they are.

## Compiled Libraries (`dist/`)

| Client | Files | Built from |
| --- | --- | --- |
| [`fyre-swiftui`](https://github.com/fyre-project/fyre-swiftui) | `dist/apple/CraneMock.xcframework` | the source next to it |
| `fyre-winui3` | `dist/windows/win-x64/crane_mock.dll`, `dist/windows/win-arm64/crane_mock.dll` | the source next to it |
| Clients in C, C++, Rust and Go | `dist/native`, `dist/include` | the source of 14 December 2026 |
| [`fyre-jetpack`](https://github.com/fyre-project/fyre-jetpack) | `dist/android`, `dist/jvm` | the source of 14 December 2026 |

## Building & Testing from Source

Requires **Zig 0.16.0**:

```bash
# Run all tests
zig build test

# Build host static library + header into zig-out/
zig build

# Build host JNI-enabled dynamic library
zig build dylib -Djni=true

# Build dist/apple for the SwiftUI client. With `windows`, build dist/windows for the WinUI 3 client. With `all`, build for
# every platform
./scripts/build-dist.sh
```

## Specifications & Ecosystem

- **[VML Specification](https://github.com/fyre-project/vml-spec)** — View Markup Language Core & Dialect Profiles
- **[VSS Specification](https://github.com/fyre-project/vss-spec)** — View Style Sheets Core Cascade & Modifier Composition
- **[Fyre Client Specification & Skill](https://github.com/fyre-project/client-spec)** — Architecture guide & interactive Agent Skill for building new Fyre clients
