/*
 * Crane Mock Engine C ABI (`crane_mock.h`)
 *
 * Shared Zig 0.16.0 implementation of the dialect-agnostic Fyre VML 2.0 &
 * VSS 1.0 Core mock engine for SwiftUI, Jetpack Compose, Qt Quick, Ratatui,
 * Bubble Tea, and future Fyre clients.
 *
 * Conventions (aligned with Crane's `include/crane.h`):
 *  - Every options struct starts with `struct_size` for ABI evolution.
 *  - Every API call is thread-safe; host delegate callbacks are ALWAYS
 *    dispatched after releasing internal locks (FIFO ordered, deadlock-free).
 *  - Borrowed byte slices passed into callbacks are valid for the duration
 *    of the callback only.
 *  - Owned byte slices returned via `crane_owned_bytes_t` MUST be freed with
 *    `crane_bytes_free`.
 *  - Recursive/variable-length payloads use the `FYRE_WIRE_V2` deterministic
 *    little-endian binary format (lossless u64/f64, zero external deps).
 */
#ifndef CRANE_MOCK_H
#define CRANE_MOCK_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define CRANE_MOCK_WIRE_MAGIC 0x46595202u /* "FYR\x02" */

typedef struct crane_mock_host crane_mock_host_t;
typedef struct crane_geometry  crane_geometry_t;
typedef uint64_t crane_tab_id;
typedef uint64_t crane_node_id;

typedef enum {
    CRANE_MOCK_OK = 0,
    CRANE_MOCK_ERR_INVALID_ARGUMENT = 1,
    CRANE_MOCK_ERR_NO_SUCH_TAB = 2,
    CRANE_MOCK_ERR_OUT_OF_MEMORY = 3,
    CRANE_MOCK_ERR_PARSE_FAILED = 4,
    CRANE_MOCK_ERR_NAVIGATION_FAILED = 5,
    CRANE_MOCK_ERR_SHUTDOWN = 6,
    CRANE_MOCK_ERR_INTERNAL = 7
} crane_mock_status;

typedef struct {
    const uint8_t *ptr;
    size_t len;
} crane_bytes_t;

typedef struct {
    uint8_t *ptr;
    size_t len;
} crane_owned_bytes_t;

/* Free any owned byte buffer returned by crane_mock_* functions. Safe on {NULL, 0}. */
void crane_bytes_free(crane_owned_bytes_t bytes);

/* ---- Stateless VML 2.0, VSS 1.0, RFC 9110 Accept & Wire Helpers ------- */

/*
 * Parse a VML document or fragment (VML 9, rejects DTD/ENTITY/cycles). An attribute without a value is an empty text.
 * - `manifest_wire`: the `DialectManifest` (see `crane_mock_host_register_dialect_manifest`). Its
 *   `value_alias` and `value_attributes` say where the value of an element is. With len == 0, no element has a value.
 *   A manifest that cannot be read gives `CRANE_MOCK_ERR_INVALID_ARGUMENT`.
 *   There is no user here, so a date with a time zone is written in UTC, and `now` is the moment of the call.
 * - `io_next_node_id`: starting node ID cursor (updated in-place on success; unchanged on error).
 * - `extract_envelope`: if true, extracts `<vml>`/`<head>`/`<body>` metadata (title, stylesheets,
 *   every `<FontFace>`, lifecycle templates) alongside the `<body>`. The stylesheets are each `<link>` and
 *   `<style>` in the order of the document, without those that have `disabled`: { kind: u8 (0 = link,
 *   1 = style), text: str (the `href` or the rules), type: opt_str, media: opt_str }. A page without a
 *   `<body>` gets one around its elements. Text directly in `<vml>` or `<head>` is not in the result. If false,
 *   parses a part of a page (matching `LocalVMLParser.parse`): a document node whose children can be several
 *   elements, with no text beside them.
 * - `out_wire`: receives `FYRE_WIRE_V2` encoded `VMLParseResult` (if extract_envelope) or `SubtreeNode`.
 * - `out_err`: optional; receives UTF-8 error message on `CRANE_MOCK_ERR_PARSE_FAILED`.
 */
crane_mock_status crane_vml_parse(
    crane_bytes_t vml,
    crane_bytes_t manifest_wire,
    crane_node_id *io_next_node_id,
    bool extract_envelope,
    crane_owned_bytes_t *out_wire,
    crane_owned_bytes_t *out_err
);

/* Extended VML parser also returning 1-based line and column on parse failure. */
crane_mock_status crane_vml_parse_ex(
    crane_bytes_t vml,
    crane_bytes_t manifest_wire,
    crane_node_id *io_next_node_id,
    bool extract_envelope,
    crane_owned_bytes_t *out_wire,
    crane_owned_bytes_t *out_err,
    uint32_t *out_err_line,
    uint32_t *out_err_col
);

/* Iteratively serialize a `FYRE_WIRE_V2` `SubtreeNode` back to VML as UTF-8 bytes. */
crane_mock_status crane_vml_serialize(
    crane_bytes_t node_wire,
    crane_owned_bytes_t *out_vml
);

/* Strip UTF-8 BOM and CSS comments from a VSS source buffer. */
crane_mock_status crane_vss_strip_comments(
    crane_bytes_t css,
    crane_owned_bytes_t *out_clean
);

/*
 * Read an address with the WHATWG URL algorithm (https://url.spec.whatwg.org/), relative to `base`, which is the
 * address of the page. It needs no tab, and works on every thread. If `base` is empty or not valid, only a full
 * address has a result.
 *
 * `out_wire` receives { url: str, scheme: str, host: str, port: opt_i32, has_credentials: bool }:
 * - `url` is the full address in its normal form, such as `https://app.example/logo.png`.
 * - `scheme` is in lower case and has no colon.
 * - `host` is as DNS knows it (`xn--mnchen-3ya.example`), or an IPv4 address with four numbers, or an IPv6 address
 *   in brackets. It is empty if there is none, as in `mailto:`.
 * - `port` is null if it is the usual one of the scheme.
 * - `has_credentials` says that there is a user name or a password, which can hide where the address leads.
 *
 * Returns `CRANE_MOCK_ERR_PARSE_FAILED` if the address is not valid. The function does not say whether an address is
 * allowed for its purpose (client-spec 5.3): that is up to the client. A host name can only have the letters of Latin,
 * Greek, Cyrillic, Chinese, Japanese and Korean, because this engine only stands in for a real one.
 */
crane_mock_status crane_resolve_url(
    crane_bytes_t address,
    crane_bytes_t base,
    crane_owned_bytes_t *out_wire
);

/*
 * Resolve the address of a stylesheet with the WHATWG URL algorithm, relative to `base_url`, and check
 * the result (VSS §2.3). Only `https` is allowed, and `http` if `base_url` is `http` on this computer.
 * Everything else gives `CRANE_MOCK_ERR_INVALID_ARGUMENT`, and so does an address with a user name or
 * a password (client-spec 5.3). If `base_url` is empty or only a path, the result of a relative address
 * is a path, too.
 */
crane_mock_status crane_vss_resolve_url(
    crane_bytes_t raw_url,
    crane_bytes_t base_url,
    crane_owned_bytes_t *out_resolved
);

/* The same, but it also allows `data:font/...` if `allow_data_scheme` is true (`@font-face`). */
crane_mock_status crane_vss_resolve_url_ex(
    crane_bytes_t raw_url,
    crane_bytes_t base_url,
    bool allow_data_scheme,
    crane_owned_bytes_t *out_resolved
);

/*
 * Parse a VSS 1.0 stylesheet into `FYRE_WIRE_V2` `VSSParsedStylesheet`
 * (items, fontFaces, diagnostics).
 */
crane_mock_status crane_vss_parse(
    crane_bytes_t css,
    crane_bytes_t base_url,
    crane_owned_bytes_t *out_wire
);

/* Parse an inline `style="..."` string into custom properties + modifier statements (`FYRE_WIRE_V2`). */
crane_mock_status crane_vss_parse_inline_style(
    crane_bytes_t style_text,
    crane_owned_bytes_t *out_wire
);

/* Signature-level `@supports (...)` probe callback supplied by native dialect renderers. */
typedef bool (*crane_supports_probe_fn)(void *ctx, crane_bytes_t modifier_statement);

/*
 * Run the full VSS 1.0 two-pass cascade engine on a `FYRE_WIRE_V2` `VSSResolveRequest`
 * (root subtree, registered stylesheets, inline styles, media environment, dialect capabilities)
 * and return `FYRE_WIRE_V2` `VSSResolveResult` (interned styleTable, per-node indices,
 * fontFaces, diagnostics). `manifest_wire` is the `DialectManifest`, or len == 0 for none. It says which
 * attributes hold a password, so that no style sees them, and which arguments take the name of an attribute.
 */
crane_mock_status crane_vss_resolve(
    crane_bytes_t request_wire,
    crane_bytes_t manifest_wire,
    crane_supports_probe_fn probe_fn,
    void *probe_ctx,
    crane_owned_bytes_t *out_wire
);

/* Parse an RFC 9110 `Accept` header (multiple media ranges, quality weights, quoted params). */
crane_mock_status crane_accept_parse(
    crane_bytes_t header,
    crane_bytes_t dialect_filter, /* e.g. "swiftui" or empty for any text/<d>+vml */
    crane_owned_bytes_t *out_profile_wire
);

/* Extended RFC 9110 Accept parser also returning the matched media range's `q` quality weight. */
crane_mock_status crane_accept_parse_detailed(
    crane_bytes_t header,
    crane_bytes_t dialect_filter,
    crane_owned_bytes_t *out_profile_wire,
    double *out_quality
);

/* Format a `FYRE_WIRE_V2` `ClientProfile` into an RFC 9110 `Accept` header value. */
crane_mock_status crane_accept_format(
    crane_bytes_t profile_wire,
    crane_owned_bytes_t *out_header
);

/* Format a `FYRE_WIRE_V2` payload into human-readable JSON for diagnostics/DevTools. */
typedef enum {
    CRANE_WIRE_KIND_SUBTREE_NODE = 1,
    CRANE_WIRE_KIND_RENDER_COMMIT = 2,
    CRANE_WIRE_KIND_INPUT_EVENT = 3,
    CRANE_WIRE_KIND_NAVIGATION_EVENT = 4,
    CRANE_WIRE_KIND_CLIENT_PROFILE = 5,
    CRANE_WIRE_KIND_DIALECT_MANIFEST = 6
} crane_wire_kind;

crane_mock_status crane_wire_to_json(
    uint32_t kind,
    crane_bytes_t wire,
    crane_owned_bytes_t *out_json
);

/* ---- Thread-Safe GeometrySnapshot ------------------------------------- */

typedef struct {
    double x;
    double y;
    double width;
    double height;
} crane_rect_t;

typedef struct {
    double offset_x;
    double offset_y;
    double content_width;
    double content_height;
    double viewport_width;
    double viewport_height;
} crane_scroll_metrics_t;

typedef struct {
    double width;
    double height;
    double scale_factor;
    double refresh_rate_hz;
} crane_viewport_metrics_t;

crane_geometry_t *crane_geometry_create(void);
/* After this, the client must not use `g` any more. A tab that has it (`crane_mock_host_set_geometry`) can still do so. */
void crane_geometry_destroy(crane_geometry_t *g);
void crane_geometry_reset(crane_geometry_t *g);

void crane_geometry_update_node(
    crane_geometry_t *g,
    crane_node_id node_id,
    crane_rect_t frame,
    bool is_rendered,
    int64_t z_order,
    bool has_scroll,
    crane_scroll_metrics_t scroll,
    bool has_rendered_text,
    crane_bytes_t rendered_text
);

/* `is_from_user` says that the user scrolls this view right now, with a finger, a wheel, a key or a scroll bar. It is false
 * if the page, the client or a new layout has moved it. */
void crane_geometry_update_scroll(
    crane_geometry_t *g,
    crane_node_id node_id,
    crane_scroll_metrics_t metrics,
    bool is_from_user
);

/* Says that `row` is the first row of a list on the screen, or 0 if there is none. The client calls it when a list comes to
 * rest, after its last `crane_geometry_update_scroll`, because it costs too much for every step. The next step makes it out
 * of date. */
void crane_geometry_update_first_row(crane_geometry_t *g, crane_node_id scroll_view, crane_node_id row);

void crane_geometry_remove_node(crane_geometry_t *g, crane_node_id node_id);
void crane_geometry_update_viewport(crane_geometry_t *g, crane_viewport_metrics_t viewport);
crane_viewport_metrics_t crane_geometry_get_viewport(crane_geometry_t *g);
bool crane_geometry_hit_test(crane_geometry_t *g, double x, double y, crane_node_id *out_node_id);
bool crane_geometry_get_layout_box(crane_geometry_t *g, crane_node_id node_id, crane_rect_t *out_rect);
bool crane_geometry_is_rendered(crane_geometry_t *g, crane_node_id node_id);
bool crane_geometry_get_scroll(crane_geometry_t *g, crane_node_id node_id, crane_scroll_metrics_t *out_scroll);
bool crane_geometry_get_rendered_text(crane_geometry_t *g, crane_node_id node_id, crane_owned_bytes_t *out_text);
size_t crane_geometry_tracked_count(crane_geometry_t *g);

/* ---- Stateful Mock Host Engine (LocalVML + Programmatic) -------------- */

typedef enum {
    CRANE_HOST_MODE_LOCAL_VML = 0,
    CRANE_HOST_MODE_PROGRAMMATIC = 1
} crane_host_mode;

/* The payload of each event is one `FYRE_WIRE_V2` record. */
typedef enum {
    CRANE_EVENT_RENDER_COMMIT = 1,       /* RenderCommit */
    CRANE_EVENT_NAVIGATION = 2,          /* { tab_id: u64, kind: u8, url: str, title: opt_str, entry_index: i32, entry_key: str, presentation_hint: u8, is_restored: bool, source_node_id: opt_u64 }
                                          * `is_restored` says that this is the page that the user has left, with the same
                                          * elements (see `crane_mock_host_go_history`). An entry that comes back from outside of
                                          * the history has the same key as before, but another index (see
                                          * `crane_mock_host_return_to_entry`).
                                          * `presentation_hint` says how the client shows a new entry: 0 = in place, 1 = push, 2 = replace,
                                          * 3 = sheet, 4 = fullScreenCover, 5 = popToRoot. In place, there is no transition and no native
                                          * page of its own. The native page that is there stands for the new entry, too, and the client
                                          * remembers that by the key. Everything comes in place, unless a link is one for a push, or a
                                          * script or the app asks for something else. A later step has no hint, except for the sheet or the
                                          * cover in which an entry is.
                                          * With `kind = 2` and a hint of 1, 3, 4 or 5, a script says only now how the entry in front opens.
                                          * The client has shown it in place, and the page has not changed since. So the client does with it
                                          * now what it does with a new entry that has this hint. If the user has gone back from this entry
                                          * already, the client does nothing.
                                          * `source_node_id` is the link or the button of a form that has led to a new entry, on the page
                                          * before. So a client with several stacks knows where the entry belongs. It is also there if a
                                          * script has stopped the `click` of a link and then makes the entry itself, maybe much later. It is
                                          * null if a script or the app has done it alone, and for a step through the history. */
    CRANE_EVENT_DIALOG_REQUEST = 3,      /* { id: u64, tab_id: u64, kind: u8, origin: str, message: str, default_text: str }
                                          * `kind` is 0 = alert, 1 = confirm, 2 = prompt, 3 = beforeunload or 4 = send a form again. With
                                          * 3 and 4, `message` and `default_text` are empty, and the client asks in its own words: with 3,
                                          * whether to leave the page although changes can be lost (see `crane_mock_host_go_history`), and
                                          * with 4, whether to send the data of a form a second time. `accepted` means yes. */
    CRANE_EVENT_CONSOLE = 4,             /* { tab_id: u64 (0=none), level: u8, message: str }
                                          * The engine sends a warning (level 3) for each value of a control that it cannot read, such
                                          * as `isOn="yes"`. It names the element with its `id`, the attribute, the value and what
                                          * counts instead. A secret is not in it. A `pattern` that it cannot read is ignored and gets a
                                          * warning, too. It comes once for each value, and not again with a full copy of the page.
                                          * After 100 of them on one page, a last one says that there are more.
                                          * There is also a warning if a page wants to ask before the user leaves it, but nobody is asked.
                                          * An error (level 4) says why the engine does not do what the page has asked for, such as
                                          * sending a form. */
    CRANE_EVENT_NAVIGATION_FAILURE = 5,  /* { tab_id: u64, url: str, message: str, status_code: opt_i32, is_offline: bool } */
    CRANE_EVENT_CONNECTION_STATE = 6,    /* { tag: u8 (0=launch, 1=connecting, 2=connected, 3=disconnected(opt_str), 4=error(NavigationFailure)) } */
    CRANE_EVENT_FONT_FACE = 7,           /* { tab_id: u64, node_id: u64, family: str, weight: u16, style: u8, display: u8, src_url: opt_str, font_bytes: opt_bytes }
                                          * The font of a `<FontFace>`, or of a stylesheet if node_id is 0.
                                          * It comes after the commit that adds the element, and after each one that changes its
                                          * `family`, `src`, `weight`, `fontStyle` or `display`. The new font then replaces the old one
                                          * of this element. An element that a commit only moves gets no event and keeps its font. When
                                          * an element goes for good, its font goes with it, and no event says so.
                                          * The font of a stylesheet comes when its rule starts to apply, also if the rule has only
                                          * been away for a while, for example because the window was too narrow for it.
                                          * src_url is the full address. It is null if there is none, or if it is not valid. family is
                                          * empty if the page has written none. Without one of the two there is no font, and the client
                                          * sends `error` to the element.
                                          * A full copy of the page repeats no font. But if the page comes back from the history
                                          * (`is_restored`), all its fonts come again, because the client can have dropped them with
                                          * the page. A client that still has the same font for this node_id does nothing. */
    CRANE_EVENT_OPEN_URL = 8,            /* { tab_id: u64, url: str, target: u8 (0=browser, 1=new window), has_user_activation: bool, window_name: opt_str,
                                          *   window_features: str }
                                          * window_name is the `target` of a form or of `window.open`. If a window that the app has
                                          * opened with this name is still there, it shows the address and comes to the front. It is
                                          * null for `_blank`, which is a new window each time, and for the browser.
                                          * window_features is the third argument of `window.open` as the script has written it, such as
                                          * `width=400,height=600`, and empty if there was none. The client passes it on to the app, which
                                          * decides how a new window looks. A window that is there already stays as it is.
                                          * Without `has_user_activation`, nobody has tapped for it, and the client opens nothing. After a
                                          * redirect, the tap has to come before the start of the navigation, and it does not matter how
                                          * long the server needs. Each tap is only good for one address, or for one file. */
    CRANE_EVENT_CALL = 9,                /* { id: u64, tab_id: u64, node_id: u64, origin: str, url: str, has_user_activation: bool, target: str, method: str, argument_json: str } */
    CRANE_EVENT_MEASURE = 10,            /* { tab_id: u64, mode: u8 (0=stop, 1=once, 2=until stopped) } */
    CRANE_EVENT_REQUEST_CANCELLED = 11,  /* { tab_id: u64, kind: u8 (0=dialog, 1=call), id: u64 }: nobody waits for the answer any more,
                                          * because the page is gone. A dialog is also cancelled when another page covers its page. */
    CRANE_EVENT_HOVER = 12,              /* { tab_id: u64, is_wanted: bool }
                                          * Whether the page needs to know where the pointer is. Only then the client sends a
                                          * `hover` for every element that the pointer enters or leaves. Each
                                          * `reset_document` starts with false, and this event comes after it. It is true
                                          * while a rule has `:hover`, also in a media query that does not match. After
                                          * false, the engine forgets where the pointer was. */
    CRANE_EVENT_INVALID_CONTROLS = 13,   /* { tab_id: u64, count: u32, count times { node_id: u64, message: str } }
                                          * The controls with a wrong value, in the order of the page, and what to say about each. The
                                          * client goes to the first one that it can show. With count = 0, the message on the screen
                                          * goes. */
    CRANE_EVENT_DISMISS = 14,            /* { tab_id: u64, node_id: u64, return_value: opt_str }
                                          * A form with `method="dialog"` closes the sheet or the dialog around it. `node_id` is the
                                          * form, and `return_value` the `value` of its submit button. */
    CRANE_EVENT_BEFOREUNLOAD = 15,       /* { tab_id: u64, entry_index: i32 }
                                          * A page can ask before the user leaves it. `entry_index` is its first entry in the history. If
                                          * several pages can ask, it is the one nearest to the user, and -1 means that none can, as at
                                          * the start. 2147483647 stands for a page outside of the history (see
                                          * `crane_mock_host_return_to_entry`).
                                          * It comes whenever this changes, after a navigation event if there is one.
                                          * While a page can ask, the client moves nothing by itself when the user goes back from this
                                          * entry or closes the window: it calls the engine first, and waits for what the engine sends.
                                          * With 2147483647, that goes for every entry that is not in the history. */
    CRANE_EVENT_TAB_DESTROYED = 16,      /* { tab_id: u64 }
                                          * The tab is closed: after `crane_mock_host_close_tab`, or because a script has called
                                          * `window.close()`. Nothing more comes for this tab, and its files have ended, too. */
    CRANE_EVENT_FILE = 17,               /* { id: u64, tab_id: u64, url: str, name: str, type: str, size: opt_u64, is_attachment: bool, has_user_activation: bool }
                                          * The server has answered with a file. The page stays as it is and hears nothing of it. The client
                                          * answers with `crane_mock_host_respond_file`, at once, because a server does not wait for long.
                                          * `name` can be empty. It is only a name, without a folder, and without signs that nobody sees.
                                          * `size` is null if the server does not say it, or if it compresses the content. With
                                          * `is_attachment`, the server wants the user to save the file. Without `has_user_activation`,
                                          * nobody has tapped for it, and the client refuses it. Each tap is for one file only. */
    CRANE_EVENT_FILE_PROGRESS = 18,      /* { id: u64, tab_id: u64, received: u64, state: u8 (0=loading, 1=complete, 2=broken off, 3=cannot be written) }
                                          * How many bytes are in the file. It comes at most ten times a second while the file loads, and
                                          * once at the end. The number can get smaller, if the server has to start again.
                                          * After `broken off`, what has come stays on the disk, and the client says what to do:
                                          * `crane_mock_host_retry_file` goes on, and `crane_mock_host_respond_file` without a `path`
                                          * deletes it. After `cannot be written`, nothing stays. */
    CRANE_EVENT_NAVIGATION_STARTED = 19, /* { tab_id: u64, url: str, entry_key: opt_str, presentation_hint: u8, source_node_id: opt_u64 }
                                          * The tab begins to load another page, whoever wants that: the user with a link or a form, a
                                          * script, or the client. The page in front has agreed to be left, and stays usable meanwhile.
                                          * Now comes the request to the server.
                                          * A tab loads one page at a time. If this one comes, a CRANE_EVENT_NAVIGATION with `kind = 0` is
                                          * next. If not, a CRANE_EVENT_NAVIGATION_ABORTED says why.
                                          * `presentation_hint` and `source_node_id` are the same as in CRANE_EVENT_NAVIGATION, so the client
                                          * can show the next screen at once. The page can have another address, after a redirect.
                                          * `entry_key` is the entry of a step through the history, or that of a page that is loaded again.
                                          * It is null for a new page.
                                          * There is no such event if nothing has to be loaded: for a place or another entry of the same page,
                                          * for a page that the engine has kept, and for an address that opens outside of the app. */
    CRANE_EVENT_NAVIGATION_ABORTED = 20, /* { tab_id: u64, reason: u8 }
                                          * No page comes, and the one in front stays. `reason` is 0 = something newer takes its place,
                                          * 1 = the client or a script has stopped it (see `crane_mock_host_stop`), 2 = the server has nothing
                                          * to show, for example with 204, 3 = it has sent a file, 4 = a failure, or 5 = it leads to another
                                          * website. The event that says more comes first: CRANE_EVENT_FILE, CRANE_EVENT_NAVIGATION_FAILURE or
                                          * CRANE_EVENT_OPEN_URL.
                                          * Something newer is another page, a step of the user through the history, and an address that opens
                                          * in the browser. If the user is asked first whether to leave the page, the older one goes on until
                                          * then, as in most browsers. After a yes, it does not come any more. After a no, it comes after all,
                                          * because the page had agreed to be left for it. What a script does on the page itself changes
                                          * nothing here, such as `pushState`. */
    CRANE_EVENT_RESOURCE = 21,           /* { id: u64, tab_id: u64, part: u8, and what belongs to this part }
                                          * What becomes of a file that the client loads with `crane_mock_host_load_resource`. `part` is
                                          * - 0 = what the server says before the bytes: { url: str, status: u16, type: str, size: opt_u64,
                                          *   offset: u64, version: opt_str, can_be_kept: bool }
                                          * - 1 = the next bytes: { bytes: bytes }. There are at most 256 KB in an event.
                                          * - 2 = the end: the file is complete.
                                          * - 3 = the end without a file, or with only a part of it: { reason: u8 }. 0 = nobody answers, or the
                                          *   connection has broken, 1 = the page may not load it, and the console says why, 2 = it has more
                                          *   than `max_bytes`, 3 = a font that is damaged, and the console says where.
                                          * `url` is where the redirects have led. An address in the file is relative to it, for example in the
                                          * playlist of a stream. It is empty for a `data:` address.
                                          * The client decides what a `status` means. Browsers also show an image that comes with 404. With 304,
                                          * the client still has the same file, and no bytes come.
                                          * `type` is the one of the content, in lower case and without parameters.
                                          * A font can be a way into a program. So the engine takes each one apart and writes it anew
                                          * (client-spec 10.1). Nothing comes until that is done, and then always an SFNT file with the type
                                          * `font/ttf` or `font/otf`. Its tables for layout, variations and color, and the programs of its
                                          * hints, are the ones of the server. This engine reads SFNT and WOFF, and no WOFF2. If the status is
                                          * not 2xx, no bytes of a font come.
                                          * `size` is the size of the whole file, or null if the server does not say it. `offset` is the place
                                          * of the first byte that comes. If the client has asked for a part, and the status is 200 and not 206,
                                          * the server only sends whole files.
                                          * `version` stands for exactly this file (see `known_version`). It is null if the server does not say
                                          * which one it is. Without `can_be_kept`, the client must not keep the file for another page
                                          * (`Cache-Control: no-store`). */
    CRANE_EVENT_ACTIVATED = 22,          /* { tab_id: u64, node_id: u64 }
                                          * The page has heard the `click` of an `activate`, and what comes of it has begun. `node_id` is what
                                          * the user has pressed. There is exactly one for each `activate`, also if a script has stopped the
                                          * click, if the link has no address, or if the element is disabled or gone. So a client can show a
                                          * row as pressed until then, and longer if a CRANE_EVENT_NAVIGATION_STARTED names it.
                                          * What the click itself has caused comes first: the commits of its scripts, and every event that the
                                          * engine can send at once, such as CRANE_EVENT_NAVIGATION, CRANE_EVENT_NAVIGATION_STARTED,
                                          * CRANE_EVENT_OPEN_URL or CRANE_EVENT_INVALID_CONTROLS.
                                          * If a script opens a dialog during the click, this event waits for the answer and for the rest of
                                          * the script. If another page comes instead, it follows right after the CRANE_EVENT_NAVIGATION. The
                                          * questions of the engine itself, with the kinds 3 and 4, do not hold it up.
                                          * If a script clicks something by itself, there is no such event, and none comes after
                                          * CRANE_EVENT_TAB_DESTROYED. In the programmatic mode, a test sends it with `emit_event`. */
    CRANE_EVENT_REFRESHED = 23           /* { tab_id: u64, node_id: u64, has_waited: bool }
                                          * The page is done with a `refresh`, which the client sends as a `custom_event` when the user pulls a
                                          * view down. `node_id` is the element of that event. There is exactly one for each `refresh`.
                                          * With `has_waited`, a script has called `event.waitUntil(promise)`, maybe several times, and now the
                                          * last of these promises has ended, whether it has worked or not. So the spinner goes now.
                                          * Without it, no script has called that. Then this comes as soon as the page has heard the event, and
                                          * the client decides by itself when the spinner goes.
                                          * The commits that the scripts have caused until then come first. If a script opens a dialog while the
                                          * page hears the event, this waits for the answer and for the rest of the script. If another page
                                          * comes, nobody waits any more, and this follows right after the CRANE_EVENT_NAVIGATION. None comes
                                          * after CRANE_EVENT_TAB_DESTROYED. In the programmatic mode, a test sends it with `emit_event`. */
} crane_mock_event_kind;

/* Called outside internal host locks in strict FIFO order. Payload is `FYRE_WIRE_V2`. */
typedef void (*crane_mock_event_fn)(
    void *ctx,
    uint32_t kind,          /* crane_mock_event_kind */
    crane_tab_id tab_id,
    crane_bytes_t payload
);

/* Stands in for a server. It gets a request: { id: u64, method: str (GET or POST), url: str, content_type: opt_str, body: bytes,
 * accept: str, headers: kv_list, profile: ClientProfile }. The address has everything that the engine asks for, also a password.
 * The profile is the one in the `Accept` header. `headers` has all others, such as `Range` after a broken connection.
 *
 * It returns the answer: { status: u16, content_type: opt_str, location: opt_str, headers: kv_list, body: bytes, ending: u8 },
 * allocated with `crane_alloc_bytes`. `headers` has all others, such as `Content-Disposition` or `Content-Length`. `ending` is
 * 0 if the body is complete, 1 if more follows, and 2 if the connection breaks after these bytes (see
 * `crane_mock_host_send_body`). With 3, the whole answer comes later (see `crane_mock_host_send_answer`), and nothing else in this one
 * counts. Nothing at all means that the server does not answer.
 * Most tests answer with a page, so a missing `content_type` means VML. If it is empty, the server sends none, and the engine finds
 * out from these bytes what the content is.
 *
 * If the request is for a page, the first line that fits says what the answer is:
 * - With 204 and 205, nothing changes.
 * - With 301, 302, 303, 307 and 308, the engine goes on to `location`, at most 20 times.
 * - A 2xx with `Content-Disposition: attachment` is a CRANE_EVENT_FILE, whatever its type is.
 * - A page in the VML of the client is shown, whatever its status is.
 * - An error status, HTML, VML of another dialect, or nothing at all is a CRANE_EVENT_NAVIGATION_FAILURE with the status.
 * - Everything else is a CRANE_EVENT_FILE, such as a PDF, a picture, a text or JSON. */
typedef crane_owned_bytes_t (*crane_dynamic_route_fn)(void *ctx, crane_bytes_t request_wire);

/* Helper allocator for embedder callbacks returning owned bytes to crane-mock. */
crane_owned_bytes_t crane_alloc_bytes(size_t len);

/* Optional destructor called when the context of a dynamic route, hook or probe is evicted/destroyed. */
typedef void (*crane_destroy_ctx_fn)(void *ctx);

/* Input / Dialog / Call / Profile notification callbacks. */
typedef void (*crane_input_hook_fn)(void *ctx, crane_tab_id tab_id, crane_bytes_t input_event_wire);
typedef void (*crane_dialog_hook_fn)(void *ctx, uint64_t request_id, crane_bytes_t dialog_response_wire);
typedef void (*crane_call_hook_fn)(void *ctx, uint64_t call_id, crane_bytes_t call_response_wire);
typedef void (*crane_profile_hook_fn)(void *ctx, crane_tab_id tab_id, crane_bytes_t profile_wire);

typedef struct {
    uint32_t struct_size;
    uint32_t mode;                  /* crane_host_mode */
    crane_bytes_t dialect;          /* e.g. "swiftui", "jetpack", "qt", "ratatui", "bubbletea" */
    crane_mock_event_fn on_event;
    void *event_ctx;
} crane_mock_host_options_t;

crane_mock_host_t *crane_mock_host_create(const crane_mock_host_options_t *options);

/* Free the host. Any thread can call this, but only when nothing uses the host any more:
 * - Not inside a callback of the same host, such as `on_event` or a hook. The host still uses its memory after
 *   `on_event`. And this function waits until every hook has returned, so inside a hook it would never end.
 * - Not while another thread is in a function of the same host. Every callback runs inside such a function, on the
 *   thread that has called it.
 * After this, no thread may use the host, and no callback comes any more. */
void crane_mock_host_destroy(crane_mock_host_t *host);

void crane_mock_host_set_delegate(
    crane_mock_host_t *host,
    crane_mock_event_fn on_event,
    void *event_ctx
);

crane_mock_status crane_mock_host_start(crane_mock_host_t *host);
void crane_mock_host_shutdown(crane_mock_host_t *host);

/* Route & Stylesheet Registration
 * What is registered is what the server answers. It stays when the engine shuts down, and also a shut down engine takes it. So after
 * the next `crane_mock_host_start`, the engine is like a new one, with no tab, hook or capability from before, and with all of this.
 * An address counts with or without its query. Another website only gets the data of a form (see set_sites), and the requests for
 * files of a page (see `crane_mock_host_load_resource`). Such an address has to be registered in full, with its query.
 * The dynamic route `*` answers everything that no other route does, also for other websites. So it can stand in for the network (see
 * `crane_mock_host_send_answer`). It hands on each redirect and does not follow it, because the engine has to check where it leads.
 * This engine does not know the address of a host name. So the route itself refuses one that leads into the network of the user
 * (client-spec 5.3).
 * With `offline_cached`, the page is in a cache. It loads if there is no network, or if no other route has its
 * address, and `is_from_cache` in its `reset_document` is true. So it is for a page that
 * `crane_mock_host_go_history` brings back. */
crane_mock_status crane_mock_host_register_route(
    crane_mock_host_t *host,
    crane_bytes_t path_or_url,
    crane_bytes_t vml,
    bool offline_cached
);

crane_mock_status crane_mock_host_register_dynamic_route(
    crane_mock_host_t *host,
    crane_bytes_t path_or_url,
    crane_dynamic_route_fn handler,
    void *handler_ctx,
    crane_destroy_ctx_fn destroy_ctx,
    bool offline_cached
);

crane_mock_status crane_mock_host_register_failing_route(
    crane_mock_host_t *host,
    crane_bytes_t path_or_url,
    bool has_status_code,
    int32_t status_code,
    crane_bytes_t message,
    bool is_offline
);

/* A stylesheet for the `<link>` or the `@import` of a page. The page only gets it if its server allows that: `style-src-elem`,
 * `style-src` or `default-src` in its `Content-Security-Policy` (VSS 2.3). A `<style>` and a `style` attribute follow the same header,
 * but not `default-src`. The console says once for each page what does not count. */
crane_mock_status crane_mock_host_register_stylesheet(
    crane_mock_host_t *host,
    crane_bytes_t path_or_url,
    crane_bytes_t content_type,
    crane_bytes_t body,
    bool offline_cached
);

crane_mock_status crane_mock_host_register_failing_stylesheet(
    crane_mock_host_t *host,
    crane_bytes_t path_or_url,
    int32_t status_code,
    crane_bytes_t message
);

void crane_mock_host_unregister_stylesheet(crane_mock_host_t *host, crane_bytes_t path_or_url);

/* Hooks. The input hook runs before the engine does what follows from an input, such as sending a form. The dialog hook gets each
 * answer, as the script does that has asked, and what it does belongs to the same click (see CRANE_EVENT_ACTIVATED). */
void crane_mock_host_set_input_hook(
    crane_mock_host_t *host,
    crane_input_hook_fn hook,
    void *ctx,
    crane_destroy_ctx_fn destroy_ctx
);

void crane_mock_host_set_dialog_hook(
    crane_mock_host_t *host,
    crane_dialog_hook_fn hook,
    void *ctx,
    crane_destroy_ctx_fn destroy_ctx
);

/* Gets the answer to each call of a page, as the page would. */
void crane_mock_host_set_call_hook(
    crane_mock_host_t *host,
    crane_call_hook_fn hook,
    void *ctx,
    crane_destroy_ctx_fn destroy_ctx
);

void crane_mock_host_set_profile_hook(
    crane_mock_host_t *host,
    crane_profile_hook_fn hook,
    void *ctx,
    crane_destroy_ctx_fn destroy_ctx
);

/* The origins of the app's own sites, as a str_list. From then on, no address of another site loads into a tab:
 * the tab stays as it is, and the client gets a CRANE_EVENT_OPEN_URL. A relative address is always the app's own.
 * Both are read as `crane_resolve_url` does it, so it does not matter how a site or an address is written. A site that is
 * not a valid address counts for nothing.
 * Before the first call, every address loads. */
void crane_mock_host_set_sites(crane_mock_host_t *host, crane_bytes_t sites_wire);

/* Says what time it is, in seconds since 1970. This is what `now` means as the date of a control. From then on, the time only
 * passes with `crane_mock_host_advance_clock`, for everything that this engine measures. Without this function, the clock of the
 * computer counts. */
void crane_mock_host_set_time(crane_mock_host_t *host, int64_t seconds);

/* Moves the clock forward, so that a test does not have to wait. `has_user_activation` in a CRANE_EVENT_OPEN_URL is true for
 * five seconds after the last input of the tab that counts as a tap: `activate`, `key`, or an `edit_control` or a `custom_event`
 * with `is_from_user`. After a redirect, the start of the navigation counts. After one such event or a file, the tap is used up.
 * This engine has no timers. What waits for a time, such as a page that does not answer, only goes on inside this function,
 * also if `milliseconds` is 0. */
void crane_mock_host_advance_clock(crane_mock_host_t *host, uint64_t milliseconds);

/* Tabs & Navigation */
/* `is_script_closable` says that a script can close the tab with `window.close()`. It is true for a window that the client
 * opens after CRANE_EVENT_OPEN_URL with `target = 1`, and for others that the client can close. Everywhere else,
 * `window.close()` does nothing, and the console says so. */
crane_mock_status crane_mock_host_create_tab(
    crane_mock_host_t *host,
    crane_bytes_t initial_url,  /* len == 0 for none */
    crane_bytes_t profile_wire, /* len == 0 for the default profile */
    bool is_script_closable,
    crane_tab_id *out_tab_id
);

/* Closes a tab. CRANE_EVENT_TAB_DESTROYED says when that is done.
 * With `prompt_unload`, its pages can ask the user first, as in `crane_mock_host_go_history`. If the user wants to stay, nothing
 * comes. Without it, the tab closes at once, for example because its window is already gone. */
void crane_mock_host_close_tab(crane_mock_host_t *host, crane_tab_id tab_id, bool prompt_unload);

/* A tab that is there again after a restart
 * A system often ends an app that waits in the background, and opens its windows again later. As in a browser, a tab then has its whole
 * history again. The client saves it whenever the user could leave the app, and keeps the bytes until the next start. Only the engine
 * reads them, and only the same version of it.
 *
 * For each entry, in the history and outside of it, they have the key, the address, the title, the hint, `history.state`,
 * `history.scrollRestoration`, the places of the scroll views, what the user has typed or chosen, and which entries show the same
 * document. `sessionStorage` is there, too. The page in front is taken as it is right now, or as it was if it has not come back yet. No
 * script runs for that, and no server is asked.
 *
 * What the user has typed follows the rules for a page that the engine builds again (see `crane_mock_host_go_history`). Passwords never
 * get there, also not in an address, and neither do files. The same goes for a control whose `autocomplete` has `current-password`,
 * `new-password`, `one-time-code` or a name that starts with `cc-`. The answer to a form with `post` comes back by its address alone.
 *
 * `out_saved` never has more than `max_bytes`. What counts most goes first. What does not fit is left out, and something smaller that
 * comes after it can still be there. But no entry is missing between two others.
 * 1. the page in front: its address, what is typed there, its state, and its scroll views
 * 2. the other entries: those before it, from the last one on, then those outside of the history, and then those after it
 * 3. the states of these entries
 * 4. `sessionStorage`. Each site has everything there or nothing, first the one in front.
 * 5. the scroll views of the other pages, and then what is typed there
 * It is empty (len == 0) if there is nothing to save, or if not even the address of the page in front fits. */
crane_mock_status crane_mock_host_save_tab(
    crane_mock_host_t *host,
    crane_tab_id tab_id,
    size_t max_bytes,
    crane_owned_bytes_t *out_saved
);

/* Puts the history of a saved tab in place of the one that the tab has. Then it loads the page of `entry_key`, like a step through the
 * history: CRANE_EVENT_NAVIGATION_STARTED names the key, and CRANE_EVENT_NAVIGATION has the same key and the same index as before, with
 * `is_restored = false`. Without a key (len == 0), it is the page that was in front. If that one was on a sheet, a client loads the page
 * below first, and then calls `crane_mock_host_return_to_entry` for the sheet, so that nobody sees an empty window behind it.
 *
 * Every other page only loads when the user or a script goes there. What the tab has shown so far is gone at once, and nobody is asked.
 * If the page does not come, `crane_mock_host_retry` tries it again, and the history stays.
 *
 * An address that does not belong to the app (see `crane_mock_host_set_sites`) is left out. If the bytes are damaged or from another
 * version, nothing changes, and the answer is CRANE_MOCK_ERR_PARSE_FAILED. It is CRANE_MOCK_ERR_INVALID_ARGUMENT if there is no such
 * entry. Then the client opens a page as in a new tab. */
crane_mock_status crane_mock_host_restore_tab(
    crane_mock_host_t *host,
    crane_tab_id tab_id,
    crane_bytes_t saved,
    crane_bytes_t entry_key
);

/* Opens an address for the app, such as a deep link. A link on a page only needs an `activate` (see `crane_mock_host_dispatch_input`).
 * `presentation_hint` says how the client wants to show the page, and comes back with CRANE_EVENT_NAVIGATION. If it is the address
 * of the page itself, the new page takes the place of the old one in the history (`presentation_hint = 2`).
 *
 * The page in front hears `beforeunload` first. If it has to make room (0, 2 and 5), it can ask the user, as in
 * `crane_mock_host_go_history`. The server only gets the request after a yes. The same goes for links, forms and scripts. Below a
 * push, a sheet or a cover, the page is still there, so nobody asks.
 *
 * If the address names a place on the page, such as `#prices`, nothing is loaded. The page gets one more entry in the history
 * (CRANE_EVENT_NAVIGATION with `kind = 1`), or none if this is its address already (`kind = 2`). Then one commit leads there:
 * - `scroll_into_view` with `anchor = 0` and `set_focus` for the element with this ID. If it cannot have the keyboard, the control
 *   that has it loses it, and only the cursor of a screen reader goes to the element.
 * - `scroll_to` with 0, 0 for the root, if the fragment is empty or `top`.
 * - No commit, if no element has this ID.
 * A client carries out these commands even if it still has the views. A new page gets the same commit right after its navigation
 * event, if its address names a place. It does not after a reload and when the user comes back, because then the page goes back to
 * where it was. */
void crane_mock_host_navigate(crane_mock_host_t *host, crane_tab_id tab_id, crane_bytes_t url, uint8_t presentation_hint);
/* Builds the page again from its route, with new node IDs. So `is_restored` is false. The scroll views go back to where they
 * were, as after "back" (see `crane_mock_host_set_geometry`). The page can ask the user first. */
void crane_mock_host_reload(crane_mock_host_t *host, crane_tab_id tab_id);

/* The user does not want to wait any longer for the page that the tab loads (see CRANE_EVENT_NAVIGATION_STARTED). The page in front
 * stays. The server can have the data of a form already. If the tab loads nothing, nothing happens.
 * The client also calls this if the user goes back from a screen whose page is not there yet. The history has no entry for it, so
 * `crane_mock_host_go_history` would go too far.
 *
 * `window.stop()` does the same. But what the client has begun, such as a reload, is the wish of the user. So a script does not end
 * that by itself, neither with `window.stop()` nor with another address, but only if the user has done something on the page since. */
void crane_mock_host_stop(crane_mock_host_t *host, crane_tab_id tab_id);

/* Repeats the last navigation that has failed. If none has, it reloads the page. `is_from_user` says that the user has asked
 * for it. That counts like a tap if the server then leads to another website (see CRANE_EVENT_OPEN_URL). It is false if the
 * client tries it by itself, because the network is back. Then the engine never sends the data of a form again, and never asks
 * anything. A page that would have to ask stays. For a file that has broken off, there is `crane_mock_host_retry_file`. */
void crane_mock_host_retry(crane_mock_host_t *host, crane_tab_id tab_id, bool is_from_user);

/* Goes back or forward in the history. The user leaves every page that a step back goes over. A client that shows several back stacks
 * uses `crane_mock_host_return_to_entry` for them, because another stack can still show such a page.
 *
 * A step counts from the entry to which the one before it leads, also if that one still loads or waits for a page to answer. So two
 * quick steps back lead two pages back, whatever thread calls this.
 *
 * If the step is too long, it goes as far as it can, because the client can have gone back already. If that is nowhere, a
 * CRANE_EVENT_NAVIGATION with `kind = 3` names the page that stays. For the step of a script, nothing happens then, as in a browser.
 * There are at most 200 entries. A script only sees the last 50, or the 50 from the one in front on if the user has gone back
 * further. An older page than that only comes back with `crane_mock_host_return_to_entry`.
 *
 * A page that the user leaves can ask first (client-spec 9.5). It hears `beforeunload`. If it cancels that, and the user has done
 * something on it, a CRANE_EVENT_DIALOG_REQUEST with the kind 3 comes. The engine asks once for all pages that the user leaves,
 * also for those below that have cancelled the event when another page covered them. A script that does not answer within one
 * second holds nobody (see `crane_mock_host_advance_clock`). Until the user has answered, the engine ignores everything else that
 * leads out of the page, but not `crane_mock_host_close_tab` without `prompt_unload`.
 *
 * If the page there is the answer to a form with `post`, and the engine does not have it any more, the user is asked, too
 * (the kind 4). The same goes for a reload and for `retry`.
 *
 * If the user says no, if the server sends no page, or if something newer takes the place of the step, a CRANE_EVENT_NAVIGATION with
 * `kind = 3` names the page that stays. A client that has gone back already shows it again.
 *
 * The engine keeps the last 8 pages of all tabs for ten minutes after the user has left them. A page that can ask does not count
 * among them: it stays until memory is critical. Such a page comes back as it was: `reset_document` has the same root and the
 * same node IDs, and the values have the numbers of their last edits. No route is asked, so this also works without a network.
 * While the page waits, nothing in it changes, but its calls go on, and it gets the answers when it comes back. Then its styles fit
 * the window and the stylesheets of that moment. No element is hovered or pressed any more, but the same one has the focus. All its
 * fonts come again, too (see CRANE_EVENT_FONT_FACE).
 * A page also goes with its last entry: when the tab closes, when another page replaces it, and when a new page drops an entry that
 * the user has left. The engine builds a page that it does not have any more from its source, with new node IDs. What the user has
 * typed or chosen is still there, apart from passwords, files, open sections and controls with `autocomplete="off"`. The answer to a
 * form that is sent again starts anew, and so does a page after a redirect. */
void crane_mock_host_go_history(crane_mock_host_t *host, crane_tab_id tab_id, int64_t delta);

/* The user goes to an entry that one of the client's back stacks shows: back in this stack, or to another stack, such as that of
 * another tab. All stacks share one history. As in a browser, a new page drops all entries after the current one from it. The
 * engine keeps those that the user has not left outside of the history, because another stack can still show them. No script
 * knows of them. Their pages wait as in `crane_mock_host_go_history`. There are at most 100 of them for each tab. If a page makes
 * more, its oldest ones go. The first entries of a history with more than 200 stay in the same way.
 *
 * - `entry_key` is the key of the entry. It never changes.
 * - `left_wire` is a str_list with the keys of the entries that no stack shows any more after this, because the user goes back
 *   from them. It is empty (or len == 0) after a step to another stack. Their pages can ask first, as in
 *   `crane_mock_host_go_history`, all with one question. If the user stays, nothing has moved. An unknown key is ignored.
 * - An entry that is in the history stays where it is, and the history goes to it. The entries behind it stay, too, until a new
 *   page comes.
 * - An entry from outside comes to the end of the history, right after the last one that the user has not left. So `history.back()`
 *   does not lead to a page from which the user has just gone back. The event has `kind = 0`, or 1 if this page is in front already,
 *   because `pushState` has made the entry.
 * - If the engine does not have the entry any more, it makes a new one with this key from `url`, and asks the server.
 *
 * A client that shows only one stack never needs this function. */
void crane_mock_host_return_to_entry(
    crane_mock_host_t *host,
    crane_tab_id tab_id,
    crane_bytes_t entry_key,
    crane_bytes_t url,
    crane_bytes_t left_wire
);

/* Says that no stack of the client shows an entry any more, although the user has not gone back from it. For example, a page without
 * tabs has taken the place of the one with the stacks. So the engine does not keep this entry outside of the history. Nobody asks
 * about its page, but if this one has cancelled `beforeunload`, the console says so. The entry in front stays. */
void crane_mock_host_forget_entry(crane_mock_host_t *host, crane_tab_id tab_id, crane_bytes_t entry_key);

/* Tells the engine where the client reports the positions of a tab, so that "back", "forward" and a reload can scroll each
 * view back to where it was. Without this, they cannot. The tab becomes one more owner of `g`. NULL takes it away again.
 *
 * When the user leaves a page, the engine writes the position and the first row of each scroll view into the entry of the
 * history, for 100 of them at most. When the page is there again, the commit with `reset_document` ends with a `scroll_to`
 * for each one, or with a `scroll_into_view` that puts the first row at the top. They are not animated. A client that still
 * has the views of the page leaves them out, because they are where the user has left them.
 *
 * The content of a view can still be too short, or its row can be missing. Then the engine sends the command again when the
 * content has got longer and the client has called `crane_mock_host_notify_layout_updated`, or in the commit that adds the
 * row. It stops when the view is there, when the user scrolls anything on the page, when the page itself scrolls, and when
 * the user leaves the page. In that case the view keeps its place in the history.
 *
 * After a step to another entry of the same page, such as one that `history.pushState` has made, the commands come in a commit of their
 * own, once the page has heard `popstate`. The same goes for a page that has waited, if it comes back for another entry than the one at
 * which it was. A client carries them out even if it still has the views.
 *
 * An element is found again by its `id`, if no other element has the same one. Otherwise it is found by the way to it: the
 * name of each element, and which one of that name it is among its siblings.
 *
 * If a script has set `history.scrollRestoration` to "manual" for an entry, the engine only does this for a page that has waited and
 * comes back for the same entry. */
crane_mock_status crane_mock_host_set_geometry(crane_mock_host_t *host, crane_tab_id tab_id, crane_geometry_t *g);

void crane_mock_host_request_resync(crane_mock_host_t *host, crane_tab_id tab_id);

/* Input, Dialogs & Programmatic Emissions
 * InputEvent tags are strictly 0..7: activate=0, edit_control=1 ({ node_id, control_state, edit_revision: u64, is_final: bool,
 * is_from_user: bool }), key=2, ime=3 (phase: 0=start, 1=update, 2=end, 3=cancel), focus=4, hover=5,
 * custom_event=6 ({ node_id, name, detail_json: opt_str, is_from_user: bool }), set_validity=7 ({ node_id, message: opt_str }).
 * A control sends `set_validity` when it knows that what the user has entered is wrong, as with `setValidity()` of a browser, and
 * without a message when that is over. A form treats it as one with `setCustomValidity()`, whose message counts first if both
 * have said something. The engine forgets it when the page, a script or a reset changes the value, and then the control says
 * again what it thinks. As with a script, it counts for nothing while the control is disabled or read-only.
 * `activate` presses a button or follows a link. The page hears `click` first, and a script can stop it. After that, a link leads to
 * a page, to a place on this one, to a file, or out of the app with CRANE_EVENT_OPEN_URL. A client calls nothing else for it, and
 * sends `activate` for a link inside of a text, too. If an address leads nowhere, such as a `javascript:` one, the console says why.
 * Whatever comes of it, a CRANE_EVENT_ACTIVATED says that the click is over.
 * An `edit_control` without `is_from_user` only says what a control shows already, such as the tab that has stayed selected when another
 * page came. A script finds the value there from then on, but the page hears no event, and this is no tap. If the page has set another
 * value since its CRANE_EVENT_NAVIGATION, that one stays, and the answer has it.
 * After `selectionchange` with `selectionStart` and `selectionEnd`, the engine keeps both as the selection of the control. It
 * sends no answer, but the next full copy of the page has them.
 * Selection offsets are UTF-16 code units. */
void crane_mock_host_dispatch_input(crane_mock_host_t *host, crane_tab_id tab_id, crane_bytes_t input_wire);

/* Answers a CRANE_EVENT_DIALOG_REQUEST. A second answer is dropped, and so is one for a page that is gone. If the page
 * or its tab goes away first, or if another page covers it, the client gets a CRANE_EVENT_REQUEST_CANCELLED. A
 * `reset_document` that a test emits by itself cancels nothing, because it can also be a copy of the same page. */
void crane_mock_host_respond_dialog(crane_mock_host_t *host, uint64_t request_id, crane_bytes_t response_wire);

/* Answers a CRANE_EVENT_CALL with a CallResponse: u8 tag, then 0 = { json: str }, 1 = { name: str, message: str },
 * 2 = { data: bytes }. A second answer is dropped, and so is one for a page that is gone. The client gets a
 * CRANE_EVENT_REQUEST_CANCELLED when the page goes. If another page only covers it, its calls go on, and it gets the answers when it
 * comes back. The engine itself calls `fyre.files` `read` for each part of a file that a form sends. */
void crane_mock_host_respond_call(crane_mock_host_t *host, uint64_t call_id, crane_bytes_t response_wire);

/* Answers a CRANE_EVENT_FILE with a FileResponse: { path: opt_str }. The engine writes the file to `path` as it comes. This is a
 * full path where nothing is yet, in a folder that the client has made for this file alone. If something is there, also a symbolic
 * link, the file cannot be written.
 * Without a `path`, the client refuses the file. A second answer without a `path` cancels a file that is still loading or that has
 * broken off: what is on the disk is deleted, and no event comes for it any more. Once a file is complete, it belongs to the client.
 * If the connection breaks, the engine asks for the rest with `Range`, if the server has sent an `ETag` or a `Last-Modified`. */
void crane_mock_host_respond_file(crane_mock_host_t *host, uint64_t file_id, crane_bytes_t response_wire);

/* Loads a file for a page: an image, a font, a 3D model or a video. The client never loads them by itself. Only the engine knows what the
 * server of the page allows, and a real one also has the cookies, the cache and the Service Worker of the page. This one has none of
 * them, apart from the routes with `offline_cached`.
 *
 * `request_wire` is a ResourceRequest: { id: u64, node_id: u64, kind: u8, url: str, accept: str, max_bytes: opt_u64,
 * known_version: opt_str, has_range: bool }, and with a range { offset: u64, length: opt_u64 }.
 * - `id` is a number of the client, such as the next one of a counter. No other file that still loads can have it. CRANE_EVENT_RESOURCE
 *   says with this number what becomes of the file. The first one can come before this function returns.
 * - `node_id` is the element that shows the file. So the engine knows which page wants it, also if another page covers that one. For the
 *   font of a stylesheet, it is the root of the page. If no page of the tab has the element any more, nothing loads. It is 0 for a
 *   screen of the app. Then the page in front counts, if there is one.
 * - `kind` is 0 = image, 1 = font, 2 = 3D model, 3 = video, also for the playlist of a stream (HLS), or 4 = what a playlist names: a part,
 *   its start, a key or another playlist. If the player loads the parts itself, see `crane_mock_host_check_resources`.
 * - `url` is the address as the page has written it, or the full one.
 * - `accept` says which types the client can use, as in the header `Accept`. If it is empty, that is everything. For a font, it does not
 *   matter what the client can read, because it always gets SFNT.
 * - `max_bytes`: a file with more bytes than that ends.
 * - `known_version` is the `version` of the file that the client still has from this address. If the server has no other one, the
 *   status is 304.
 * - A range is for a video. Only `length` bytes from `offset` on come, or all of them from there if `length` is null. The client compares
 *   the `version` of the parts, because the file can change meanwhile.
 *
 * Each address has to pass all of these checks, also after a redirect. Otherwise nothing loads, and the console says why:
 * - It starts with `https:`, or with `http:` if the page itself comes from there on this computer. An image, a font and what a playlist
 *   names can also be in a `data:` address. There is no user name in it, and it does not lead into the network of the user, unless the
 *   page comes from the same host (client-spec 5.3).
 * - `Content-Security-Policy` of the page allows it: `img-src`, `font-src`, `media-src`, and for a 3D model `connect-src`. If one is not
 *   there, `default-src` counts. For a `data:` address in a playlist, the policy does not count, as in browsers.
 * - For a font and a 3D model, another website allows it with `Access-Control-Allow-Origin` (CORS).
 *
 * A file goes on until the client cancels it, or until the tab closes. It also goes on if its page goes away. After
 * CRANE_MOCK_ERR_INVALID_ARGUMENT, nothing comes: the request cannot be read, the `id` still has a file, `length` is 0, or somebody wants
 * a part of a font. */
crane_mock_status crane_mock_host_load_resource(crane_mock_host_t *host, crane_tab_id tab_id, crane_bytes_t request_wire);

/* The client needs a file no longer. From now on, no event comes about it, apart from one that another thread is just delivering. */
void crane_mock_host_cancel_resource(crane_mock_host_t *host, uint64_t id);

/* Says for each address in a list whether a page may load from there. Nothing loads, and nobody hears of the question. This is for the parts
 * of a stream (HLS), if the player of the system loads them itself. The client gets the playlists with `crane_mock_host_load_resource`, and
 * asks for all parts in them before the player hears of any.
 * - `node_id` and `kind` are the same as in a ResourceRequest.
 * - `base_url` is the document in which the addresses are written, for example the `url` that has come with the playlist. It can be relative
 *   to the page. If it is empty, it is the page itself. If a playlist is in a `data:` address, it is that one. Then only full addresses
 *   in the playlist lead somewhere.
 * - `urls_wire` is a list of addresses: u32 count, then { url: str } for each.
 * - `out_answers` has one byte for each address, in the same order: 1 if the page may load from there, and 0 if not.
 *
 * Each answer is the one that `crane_mock_host_load_resource` gives before it asks a server, by the same rules. What only a server or the
 * network knows is not in it: where a name or a redirect leads, and whether another website allows it (CORS).
 * The console says the same as for a load, but only once for each website and each reason, and at most 100 times for one page. A playlist
 * can have thousands of parts, and that of a live stream comes again every few seconds.
 *
 * If no page of the tab has the element any more, all answers are 0. In the programmatic mode, all are 1. After an error there is no answer,
 * and the client loads none of them. It is CRANE_MOCK_ERR_INVALID_ARGUMENT if the list or the `kind` cannot be read. */
crane_mock_status crane_mock_host_check_resources(
    crane_mock_host_t *host,
    crane_tab_id tab_id,
    crane_node_id node_id,
    uint8_t kind,
    crane_bytes_t base_url,
    crane_bytes_t urls_wire,
    crane_owned_bytes_t *out_answers
);

/* Says how a client shows a website inside of a page, as a browser does in an <iframe> (client-spec 8.2). A web view of the client loads and shows
 * it, because this engine only knows VML. Nothing goes out for the question.
 * - `node_id` is the element that shows the website, such as a <WebView>. If no page of the tab has it any more, there is no website, and on a
 *   screen of the app there is none either.
 * - `url` is the address as the page has written it.
 *
 * `out_web_frame_wire` is a WebFrame: { url: str, policy: str, referrer_policy: str }. It is empty if the page may not show the website, and then the
 * console says why. The rules for the address are the same as in `crane_mock_host_load_resource`, but it is never a `data:` address. Of
 * `Content-Security-Policy`, `frame-src` counts, or else `child-src`, or else `default-src`. With `upgrade-insecure-requests`, `http:` becomes `https:`.
 * - `url` is the full address.
 * - `policy` is the text of a `Content-Security-Policy` for the empty page that the client puts around the <iframe>. The web view then checks each
 *   redirect and each link inside by itself. It only holds `frame-src`, `sandbox` and `upgrade-insecure-requests`, and nothing else that the server of the
 *   page has written, such as a `nonce`. `'self'` in it is the origin of the page, so the empty page needs the same one.
 * - `referrer_policy` is the one of the page, as in the header `Referrer-Policy`, or empty.
 *
 * In the programmatic mode, the client gets every address back as it is. */
crane_mock_status crane_mock_host_web_frame(
    crane_mock_host_t *host,
    crane_tab_id tab_id,
    crane_node_id node_id,
    crane_bytes_t url,
    crane_owned_bytes_t *out_web_frame_wire
);

/* Loads a file again that has broken off, with the same ID and to the same `path`, so no second CRANE_EVENT_FILE comes. The engine
 * goes on where it has stopped, if the server has sent an `ETag` or a `Last-Modified`. Otherwise it starts again. If the server
 * no longer sends such a file, it has broken off once more.
 * If the file is the answer to a form with `post`, the user is asked first (CRANE_EVENT_DIALOG_REQUEST with the kind 4). */
void crane_mock_host_retry_file(crane_mock_host_t *host, uint64_t file_id);

/* Shows a page as if a server had sent it. If the page before it can ask (see CRANE_EVENT_BEFOREUNLOAD) and the user has to answer
 * first, the commit comes after that, and `out_commit_wire` stays empty. Nothing is loaded for it, so there is no
 * CRANE_EVENT_NAVIGATION_STARTED. It takes the place of what the tab loads.
 * Returns CRANE_MOCK_ERR_NAVIGATION_FAILED for an address of another site (see set_sites). */
crane_mock_status crane_mock_host_load_vml(
    crane_mock_host_t *host,
    crane_tab_id tab_id,
    crane_bytes_t url,
    crane_bytes_t vml,
    crane_owned_bytes_t *out_commit_wire /* may be NULL */
);

/* The same with a presentation hint (see CRANE_EVENT_NAVIGATION). */
crane_mock_status crane_mock_host_load_vml_ex(
    crane_mock_host_t *host,
    crane_tab_id tab_id,
    crane_bytes_t url,
    crane_bytes_t vml,
    uint8_t presentation_hint,
    crane_owned_bytes_t *out_commit_wire /* may be NULL */
);

/* Reserve `count` contiguous non-zero node IDs from `tab_id`'s monotonic node ID cursor. */
crane_mock_status crane_mock_host_allocate_node_ids(
    crane_mock_host_t *host,
    crane_tab_id tab_id,
    uint64_t count,
    crane_node_id *out_base_id
);

/*
 * Emit a commit with these operations. If an attribute or a new row changes the state of a control, a local VML
 * host adds a `set_control_state` with `acknowledged_edit_revision = 0` to the end of the same commit,
 * unless the operations have one for that node. A `set_control_state` stands for a script that sets the value.
 * The client gets it as the engine writes it. A commit that gets too long is refused with
 * `CRANE_MOCK_ERR_INVALID_ARGUMENT`. So is one with a `set_attribute` whose name `setAttribute` of a browser refuses:
 * an empty one, or one with white space, U+0000, `/`, `=` or `>`. After the commit come the fonts of new and changed elements, and a warning
 * for each value that the engine cannot read.
 * A `reset_document` with another root ID is a new page, so the stylesheets and the fonts of the old one go. With the same
 * root ID, it is a copy of the same page, which keeps them.
 */
crane_mock_status crane_mock_host_emit_ops(
    crane_mock_host_t *host,
    crane_tab_id tab_id,
    crane_bytes_t ops_wire,
    crane_bytes_t animation, /* such as ".bouncy"; len == 0 for none */
    bool has_explicit_sequence,
    uint64_t explicit_sequence,
    crane_owned_bytes_t *out_commit_wire /* may be NULL */
);

/* The other functions that emit something read it first, and drop it if it is broken. This one sends the bytes as they
 * are, with any number as their kind. So a test can check what a client does with a broken commit. The engine does not
 * read them: the page and the number of the next commit stay as they are. */
void crane_mock_host_emit_event(crane_mock_host_t *host, uint32_t kind, crane_tab_id tab_id, crane_bytes_t payload);

/* Sends this commit as it is. A `reset_document` means the same as in `crane_mock_host_emit_ops`. */
void crane_mock_host_emit_commit(crane_mock_host_t *host, crane_bytes_t commit_wire);
void crane_mock_host_emit_navigation(crane_mock_host_t *host, crane_bytes_t nav_wire);
void crane_mock_host_emit_navigation_failure(crane_mock_host_t *host, crane_tab_id tab_id, crane_bytes_t failure_wire);
void crane_mock_host_emit_dialog(crane_mock_host_t *host, crane_bytes_t dialog_wire);
void crane_mock_host_emit_call(crane_mock_host_t *host, crane_bytes_t call_wire);
void crane_mock_host_emit_open_url(crane_mock_host_t *host, crane_bytes_t open_url_wire);
void crane_mock_host_emit_measure(crane_mock_host_t *host, crane_tab_id tab_id, uint8_t mode);
/* Sends a CRANE_EVENT_HOVER, as if a script had started or stopped to listen for the pointer. */
void crane_mock_host_emit_hover(crane_mock_host_t *host, crane_tab_id tab_id, bool is_wanted);
/* The message is what a script or the client writes, and stays as it is. The engine leaves the user names and passwords of
 * addresses out of its own messages. */
void crane_mock_host_emit_console(crane_mock_host_t *host, crane_tab_id tab_id, uint8_t level, crane_bytes_t message);
void crane_mock_host_emit_font_face(crane_mock_host_t *host, crane_bytes_t font_face_wire);
void crane_mock_host_simulate_connection_state(crane_mock_host_t *host, crane_tab_id tab_id, crane_bytes_t state_wire);

/* Environment, Capabilities, Offline & Maintenance */
/* Says what the window of `tab_id` looks like. Its media queries and its `Accept` header come from this.
 * With tab 0, it sets the default for tabs that are opened later. */
void crane_mock_host_set_client_profile(crane_mock_host_t *host, crane_tab_id tab_id, crane_bytes_t profile_wire);
void crane_mock_host_set_dialect_capabilities(
    crane_mock_host_t *host,
    crane_bytes_t capabilities_wire,
    crane_supports_probe_fn probe_fn,
    void *probe_ctx,
    crane_destroy_ctx_fn destroy_ctx
);

/*
 * Register the `DialectManifest` (client-spec 3.4). The engine knows no element by its name. For each one:
 * - `form_role` says what it is in a form: 0 = nothing, 1 = the form itself, 2 = a control or 3 = a button. If
 *   `form_role_attributes` is not empty, the element only has this role with one of these attributes. So a `<List>` without a
 *   `selection`, which only arranges its rows, is no control.
 * - `control_state_schema` says what kind of value it has: 0 = none, 1 = text, 2 = checked, 3 = selection, 4 = numeric,
 *   5 = date, 6 = multi_date, 7 = color, 8 = files or 9 = json. With files, the user chooses them with it, as with an
 *   `<input type="file">`. The client sends `change` with them in its `detail` (client-spec 8.2), and its ControlState lists
 *   their ids. The engine sends it with `set_control_state` when they change, also after `reset`. A page or the client cannot
 *   set them that way.
 *   A ControlState has the same numbers: 0 = none to 7 = color, 8 = files ({ str_list ids }) and 9 = json ({ str }).
 * - `value_alias` is the other word of a form control for `value`, such as `isOn` or `selection`. A control has its value in
 *   `value`, and then in the alias. `value` counts first, and the alias does all that `value` does, also as a property of a
 *   script. It is empty if the control has none. A control declares no `value_attributes` and no `presence_attributes`.
 * - `value_attributes` lists the attributes of any other element with a state, such as `isExpanded`. The first one that the
 *   element has counts, and a script sets the first one.
 *   A selection or several dates can be a JSON list of texts, such as `["a", "b"]`. Without a selection, the element inside
 *   with `tag=""` is selected, if there is one. A date is `2026-12-24` or `2026-12-24T18:30:00Z`, where the seconds and the
 *   time zone can be missing. A color is one that CSS knows, but not `currentcolor`, `color-mix()` or `light-dark()`. JSON is
 *   nested no more than 64 deep, and an empty text and `null` are no value.
 * - `presence_attributes` names those of the value attributes that only have to be there to mean true, such as `checked`. All
 *   others of an element with the schema `checked` have to say `true`, `1`, `false` or `0` (VML 3.4). `True` and `False` count,
 *   too.
 * - `default_value` is the value of an element that has none of these attributes, as the first one would write it. So a
 *   `<Section>` without `isExpanded` can be open. Without it, the value is empty or false, and a number is the lowest one of
 *   its range, or 0. For a date, `now` is the moment when the element came into the page. The default also counts if the
 *   attribute cannot be read (see CRANE_EVENT_CONSOLE), and again when the page takes the attribute away, unless the user or
 *   a script has set another value since.
 * - `value_is_secret` hides these attributes from styles and selectors. They are also hidden if the element has `hidden`.
 * - `sends_each_member`: a form sends a field for each member of a JSON value, not one with all of it. A control named `price`
 *   with `{"low": 20, "tags": ["a"]}` sends `price[low]` and `price[tags][]`. An object in a list sends `price[0][low]`, and
 *   `null` sends nothing.
 * - `min_attributes`, `max_attributes` and `step_attributes` list the attributes for the range of a number or a date. Here,
 *   too, the first one that the element has counts. `default_min` and `default_max` are the ends of the range without such an
 *   attribute, such as `0` and `1`.
 * - `state_attributes` lists the attributes that say something about the element: { state: u8, name: str, value: opt_str }.
 *   `state` is 0 = disabled, 1 = required, 2 = multiline, 3 = checked, 4 = selected, 5 = multiple, 6 = read_only,
 *   7 = placeholder, 8 = day_only, 9 = time_only, 10 = opaque (a color that is never translucent) or 11 = seconds (a control
 *   that is time_only also shows seconds, and it means nothing for any other one). With a `value`, the attribute counts if it
 *   has this value, in upper or lower case. So `IsEnabled` with `False` means disabled. Without one, the attribute only has
 *   to be there (VML 3.4), and `True` counts, too. Only a placeholder is a text, which counts if it is not empty. An
 *   attribute can be there several times, and one that applies is enough. An empty name says that the element is always in
 *   this state. `disabled` and `aria-disabled` mean the same for every element without the manifest, and `required`,
 *   `readonly` and `multiple` for every control. Selectors such as `:disabled`, `:checked` and `:placeholder-shown` follow
 *   from this, and so do the `interaction_states` of a node.
 * - `link_attributes` lists the attributes that hold the address of a link. The first one that is not blank counts. `link_opens` says
 *   how the next page comes: 0 = in place, 1 = push, 2 = in the browser. The addresses of other websites always go to the browser.
 *   If a script stops the `click` of a link with 1, the next new entry that a script makes is the push of this link, whatever its
 *   address is. Once the user has done something else, only an entry with the address of the link still is. A link with 1 can also
 *   have no address, if only a script knows where it leads.
 * - `selection_start_attribute` and `selection_end_attribute` hold where the selection of a text starts and ends.
 *
 * The engine writes every value in one way, also one that the client or a script has sent (client-spec 3.4):
 * - A date is `2026-12-24T18:30`, in the time zone of the user (`tz` in the profile). With `day_only` it is `2026-12-24`, with
 *   `time_only` it is `18:30`, and with `seconds` as well, `18:30:15`. The time zones come from the system. If it does not know
 *   this one, the time is UTC.
 * - A color is `#1a2b3c`, or `color(srgb 1 0.501961 0 / 0.4)` if it is translucent.
 * - A number or a date outside of its range is moved to the nearest end. Several days are in the order of the calendar,
 *   without those outside. If the lowest value is above the highest one, the engine swaps them and sends a warning.
 * - A text with one line has no line breaks. With `type="email"` or `type="url"`, the engine takes the spaces around the text
 *   away when the page or a script sets it, but not while the user types.
 * If an edit of the client is no value of this control, the old value stays, and the answer has it.
 *
 * `prepared_modifiers` lists the modifiers that the client can only apply smoothly if it has prepared the element from the
 * start, at most 8. The engine tells the client which elements can get them: every node has a `u8` in which bit n stands
 * for the name with index n in this list. A bit is set if a rule has the modifier and can apply to the element without a
 * change of the page: now, in another state such as `:hover`, or when a media query or `@supports` answers differently.
 * If a class or a stylesheet changes, the client gets a `set_prepared_modifiers` with the new value.
 *
 * `file_modifiers` lists the modifiers with which the user chooses files, such as `fileImporter`. An element that has one of
 * them in its `style` attribute, a `name`, and no value of its own is a file field in its form. A control for files is one
 * without a modifier.
 *
 * `validation_messages` says what is wrong with a value, in the language of the user (client-spec 4.5). It is a list of
 * { key: str, text: str }, such as `tooShort` with `Enter at least {minlength} characters.` The engine replaces the names in
 * braces.
 *
 * The engine refuses a manifest that says something wrong about the value of an element with `CRANE_MOCK_ERR_INVALID_ARGUMENT`.
 * Then `out_err`, which can be null, says which element and why, in words for the author of an app. Free it with
 * `crane_bytes_free`.
 */
crane_mock_status crane_mock_host_register_dialect_manifest(
    crane_mock_host_t *host,
    crane_bytes_t manifest_wire,
    crane_owned_bytes_t *out_err
);

/* The servers of a debug build, for DevTools and for MCP (client-spec 11.3). This engine has none. It only makes up their addresses.
 * `options_wire` is `DevToolsOptions`: { enabled: bool, host: str, port: u16, enable_mcp: bool, mcp_port: u16 }.
 * `host` is `127.0.0.1`, `::1` or `localhost`, and empty stands for the first one. Others could reach a server at any other address, so
 * the answer is CRANE_MOCK_ERR_INVALID_ARGUMENT.
 * `out_info_wire` is `DevToolsInfo`: { active: bool, inspector_url: str, frontend_url: str, mcp_url: str, bearer_token: str, port: u16 }.
 * Every request to `mcp_url` needs the header `Authorization: Bearer <bearer_token>`. Each start makes a new token. Without MCP, it is
 * empty. DevTools need no token, because the ones of Chrome cannot send it. */
crane_mock_status crane_mock_host_start_devtools(
    crane_mock_host_t *host,
    crane_bytes_t options_wire,
    crane_owned_bytes_t *out_info_wire
);
void crane_mock_host_stop_devtools(crane_mock_host_t *host);
void crane_mock_host_set_simulated_offline(crane_mock_host_t *host, bool offline);
bool crane_mock_host_is_simulated_offline(crane_mock_host_t *host);
void crane_mock_host_set_network_reachability(crane_mock_host_t *host, crane_bytes_t reachability_wire);
void crane_mock_host_set_visibility(crane_mock_host_t *host, crane_tab_id tab_id, bool visible);
void crane_mock_host_set_viewport(crane_mock_host_t *host, crane_tab_id tab_id, crane_viewport_metrics_t metrics);
/* CSSEnv wire order: { safe_area_top: f64, safe_area_right: f64, safe_area_bottom: f64, safe_area_left: f64, keyboard_height: f64 } */
void crane_mock_host_set_css_env(crane_mock_host_t *host, crane_tab_id tab_id, crane_bytes_t css_env_wire);
/* The client calls this after it has measured (CRANE_EVENT_MEASURE), and each time a scroll view has a new position or a
 * new size of its content. */
void crane_mock_host_notify_layout_updated(crane_mock_host_t *host, crane_tab_id tab_id);
/* Level 0 means that memory is short: of the pages that wait in the history, the engine only keeps the last 3, and all that can
 * ask before the user leaves them. Level 1 means that it is critical: it keeps none. This is only for the pages that wait now,
 * because no client says when there is enough memory again. */
void crane_mock_host_notify_memory_pressure(crane_mock_host_t *host, uint8_t level);
void crane_mock_host_flush_storage(crane_mock_host_t *host);
void crane_mock_host_register_capability_id(crane_mock_host_t *host, crane_bytes_t capability_id);
void crane_mock_host_unregister_capability_id(crane_mock_host_t *host, crane_bytes_t capability_id);

/* ---- Only for tests of an engine: what the scripts of a page do ------- */

/* This engine runs no JavaScript. With these two functions, a test stands in for the scripts of a page. A client needs
 * neither of them.
 *
 * The hook hears the events of the page in their order: { name: str, node_id: u64, submitter: opt_u64, detail_json: opt_str }.
 * Only those about the focus, the pointer and input methods are missing. `submitter` is the button that sends the form, for
 * `submit`. If the hook returns true, the script has called `preventDefault()`. Meanwhile, it can call every function of the
 * host.
 *
 * Each new page hears `load`, with the `node_id` 0 of the window. Until the hook returns, the page still loads. So what it sends or
 * opens then takes its place in the history, as in a browser. */
typedef bool (*crane_page_event_fn)(void *ctx, crane_tab_id tab_id, crane_bytes_t event_wire);

void crane_mock_host_set_event_hook(
    crane_mock_host_t *host,
    crane_page_event_fn hook,
    void *ctx,
    crane_destroy_ctx_fn destroy_ctx
);

/* Runs a method of an element or of the window, or reads a property, or sets it with an argument. `arguments_wire` is a str_list,
 * or empty for none. `out_response_wire` is a CallResponse with a JSON value or with the exception, such as `TypeError`. It may be
 * NULL.
 * - Of a form: `submit`, `requestSubmit` (with the node ID of a button as a text, or without), `reset`.
 * - Of a form or a control: `checkValidity`, `reportValidity`.
 * - Of a control: `setCustomValidity`, `value`, `checked`, `files` (a JSON list of file records), `validationMessage`,
 *   `validity`, `willValidate`. The alias of its value is a property as well.
 * - Of every element: `click`, which also follows a link, and `dispatchEvent` with a name and with the interface of the event, such
 *   as `MouseEvent`. Without one, it is a plain `Event`. As in a browser, a `click` that is a `MouseEvent` or a `PointerEvent` does
 *   the same as `click()`.
 * - Of a form while the page hears `formdata`: `append` and `set` with a name and a value, `delete` with a name, and `entries`.
 * - Of an element that has heard `refresh`: `event.waitUntil`. The answer is a number for the promise. If the last of these events is over,
 *   and none of its promises runs any more, it is an `InvalidStateError`.
 * What a form sends goes out when the outermost script is done, as in a browser. An address that a script opens, a reload and a step
 * through the history wait for that, too. If several of them lead the tab elsewhere, only the last one counts. But a step to another
 * page nearly always counts more than all of them, and after a step within the page, a form still goes out (client-spec 4.5).
 *
 * With `node_id = 0`, it is a method of the window:
 * - `addEventListener` with `beforeunload`, and with what the listener does: `preventDefault`, `hang`, or nothing. After
 *   `preventDefault`, a third argument can say how many milliseconds the script needs. The event hook can cancel the event, too, but
 *   only if there is a listener. `removeEventListener` with `beforeunload` takes it away.
 * - `history.back`, `history.forward`, `window.close`, `window.stop` and `location.reload`.
 * - `window.open`, with an address, the name of the window and its features. Only the address has to be there.
 * - `history.go`, with a number, `history.scrollRestoration`, which is `auto` or `manual`, `history.length` and `history.state`.
 * - `location.assign` and `location.replace`, with an address, and `location.hash`, with a place on the page or without an argument.
 * - `history.pushState` and `history.replaceState`, with an address, and with the state as JSON if it is not null. A `popstate` has the
 *   state of its entry in `detail_json`, or null.
 * - `sessionStorage.getItem` and `sessionStorage.removeItem`, with a key, and `sessionStorage.setItem`, with a key and a value.
 * - `document.startViewTransition`, with its `types`. From now on, `update` runs. The answer is the number of the transition.
 *   `transition.types`, with this number and all types that it has now, says that a script has changed them.
 *   `transition.updateCallbackDone`, with this number, says that the promise of `update` has settled. The types `push`, `sheet`,
 *   `fullScreenCover` and `popToRoot` say how the next new entry opens. All others belong to the page.
 * - `promise.settled`, with the number of a promise from `event.waitUntil`, says that it has ended, whether it has worked or not (see
 *   CRANE_EVENT_REFRESHED). */
crane_mock_status crane_mock_host_run_script(
    crane_mock_host_t *host,
    crane_tab_id tab_id,
    crane_node_id node_id,
    crane_bytes_t name,
    crane_bytes_t arguments_wire,
    crane_owned_bytes_t *out_response_wire
);

typedef enum {
    CRANE_SENT = 0,
    CRANE_SEND_LATER = 1,   /* The client has not said yet where the file goes, or the route has not answered yet. So the engine takes
                             * nothing. Send it again. */
    CRANE_SEND_CLOSED = 2   /* Nobody wants it any more: it is complete, cancelled or broken off, or something newer has come. */
} crane_send_result;

/* The answer of a route that has returned `ending = 3`, for the `id` of the request. It can come at any time and on any thread, also
 * before the route has returned. So a route can ask a real server, for example, and does not block anybody. `response_wire` is what a
 * route returns, and nothing (len == 0) means that the server does not answer after all. */
crane_send_result crane_mock_host_send_answer(crane_mock_host_t *host, uint64_t request_id, crane_bytes_t response_wire);

/* A route can answer with a file in pieces: with the first bytes, and with `ending = 1`. The rest comes with this function, for the
 * `id` of the request, once the client has got the CRANE_EVENT_FILE, or at once for a file of a page. `ending` is 0 if these bytes are
 * the last ones, 1 if more follows, and 2 if the connection breaks after them. Then the engine asks the route again, with `Range`, but
 * not for a file of a page. */
crane_send_result crane_mock_host_send_body(crane_mock_host_t *host, uint64_t request_id, crane_bytes_t bytes, uint8_t ending);

/* From now on, the disk has only room for this many bytes. When a file needs more, it cannot be written. */
void crane_mock_host_set_disk_space(crane_mock_host_t *host, uint64_t bytes);

/* State Introspection Queries (for unit tests, showcase inspector & DevTools) */
typedef enum {
    CRANE_QUERY_SUMMARY = 1,            /* isStarted, isShutdown, isOffline, openTabs, counts */
    CRANE_QUERY_OPEN_TABS = 2,          /* u32 count + u64[] tabIDs */
    CRANE_QUERY_TAB_TREE = 3,           /* current MutableTree SubtreeNode for tab_id */
    CRANE_QUERY_TAB_HISTORY = 4,        /* { index: i32, first_entry_index: i32, urls: str_list }, as a script sees the history */
    CRANE_QUERY_LAST_ACCEPT_HEADER = 5, /* raw Accept header string */
    CRANE_QUERY_RECORDED_INPUTS = 6,    /* (tab_id, InputEvent)[] */
    CRANE_QUERY_RECORDED_NAVS = 7,      /* u32 count, then { tab_id: u64, action: u8 } with 0 = navigate (url: str, hint: u8), 1 = reload,
                                         * 2 = go_history (delta: i64), 3 = retry (is_from_user: bool), 4 = close_tab (prompt_unload:
                                         * bool), 5 = return_to_entry (entry_key: str, url: str, left: str_list), 6 = forget_entry
                                         * (entry_key: str), 7 = stop or 8 = restore_tab (saved: bytes, entry_key: str) */
    CRANE_QUERY_RECORDED_DIALOGS = 8,   /* recorded dialog responses */
    CRANE_QUERY_RECORDED_PROFILES = 9,  /* (tab_id, ClientProfile)[] history */
    CRANE_QUERY_RECORDED_REACHABILITY = 10, /* ReachabilityState[] */
                                        /* 11 is not used */
    CRANE_QUERY_RECORDED_MEMORY = 12,   /* u8[] memory pressure levels */
    CRANE_QUERY_CAPABILITY_IDS = 13,    /* str[] registered capability IDs */
    CRANE_QUERY_DIALECT_MANIFEST = 14,  /* FYRE_WIRE_V2 DialectManifest */
    CRANE_QUERY_DEVTOOLS_INFO = 15,     /* FYRE_WIRE_V2 DevToolsInfo */
    CRANE_QUERY_RECORDED_FILES = 16,    /* u32 count, then { id: u64, is_retry: bool, path: opt_str }: what the client has said about
                                         * files, with `respond_file` and `retry_file` */
    CRANE_QUERY_RECORDED_RESOURCES = 17 /* u32 count, then { action: u8 } with 0 = load_resource (tab_id: u64, ResourceRequest) or
                                         * 1 = cancel_resource (id: u64). Only in the programmatic mode, where nothing loads. A test sends
                                         * CRANE_EVENT_RESOURCE with `emit_event`. */
} crane_query_kind;

crane_mock_status crane_mock_host_query(
    crane_mock_host_t *host,
    uint32_t query_kind,
    crane_tab_id tab_id,
    crane_owned_bytes_t *out_wire
);

#ifdef __cplusplus
}
#endif

#endif /* CRANE_MOCK_H */
