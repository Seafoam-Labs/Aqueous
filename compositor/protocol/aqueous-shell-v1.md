# Aqueous shell protocol, version 1

The MIT-licensed [Wayland XML](aqueous-shell-v1.xml) and
[JSON schema](aqueous-shell-v1.schema.json) describe the shell interface.
`aqueousctl` remains the supported Wayland command/stream adapter. Shells can
also use [IPC v1](aqueous-ipc-v1.md) directly through `AQUEOUS_SOCKET`; both
transports share state and command handling. No external window manager is needed.

## Discovery and compatibility

Bind `aqueous_shell_manager_v1` on the current Wayland display. Its capabilities
JSON includes `schema: 1`, a random 128-bit session token, maximum batch size,
and independent `state`, `commands`, `keyboard`, `overview`,
`semantic_state_v1`, `accessibility` and `shortcut_inhibition` booleans. The token changes on
compositor restart. `semantic_state_v1` advertises the additive semantic state
fields described below.
Commands/keyboard control/overview control require integrated internal policy;
external and comparison diagnostic modes expose observation only. Locked
sessions remain observable to trusted shell clients but reject every mutation.
The shell global is hidden from Wayland security-context clients. Shortcut
inhibition is available to ordinary application surfaces, scoped to focus/seat.

Use capability discovery rather than assuming that installing `aqueousctl`
means the running compositor supports this protocol. Schema 1 permits additive
fields. Ignore unknown optional fields; reject unsupported schema versions.

```sh
aqueousctl shell capabilities --json
aqueousctl shell snapshot --json
aqueousctl shell watch --json
```

The first command prints capabilities, the second prints one complete snapshot,
and the third prints a snapshot followed by deltas, one JSON object per line.
The CLI allows five seconds for connection/initial state or command completion.
An established watch has no idle timeout, heartbeat or polling subprocess.
Malformed/truncated input or a broken sequence terminates the CLI with a nonzero
exit code. A consumer restarts it with bounded backoff and replaces its old model
with the new snapshot. Do not automatically retry a timed-out mutation: it may
already have executed; inspect fresh state first.

## Identity and entities

All IDs and sequences are JSON strings. IDs are scoped to the session token;
never interpret them as pointers, indices or persistent configuration keys.
Managed window IDs are the exact `ext_foreign_toplevel_handle_v1.identifier` values.
Output, workspace, keyboard group and keyboard device IDs are monotonically
allocated runtime identities. Seats use their names. Removal/recreation gives
outputs/devices/groups new IDs even if their names are reused.

Workspace identity survives rename, renumbering and output migration while the
workspace exists. `number` is a one-based display position. The optional
ext-workspace persistent ID remains absent: Aqueous does not promise identity
across sessions. Native Wayland clients can send `identify_workspace` with their
own ext-workspace handle and receive the corresponding runtime ID; removed
handles return an empty string.

| Kind | Principal fields |
| --- | --- |
| `output` | `id`, connector `name`, `enabled`, `powered`, `bounds`, `usable_bounds`, `scale`, `transform`, `active_workspace` |
| `workspace` | `id`, `output`, `name`, `number`, `active`, `urgent` |
| `window` | `id`, `backend`, `app_id`, `class`, `title`, `workspace`, `output`, `geometry`, `outer_geometry`, presentation/visibility flags and per-window capabilities |
| `seat` | name as `id`, selected `output`, focused `window`, `focus_kind`, active `keyboard` group |
| `keyboard` | group `id`, `seat`, layout names in `layouts`, zero-based effective `index` |
| `keyboard_device` | `id`, `name`, `seat`, `group`, `virtual` |
| `session` | fixed `id: "session"`, `locked`, unambiguous `default_seat`, overview and switcher presentation state |

The optional `window_order` capability advertises `window.layout_index`, a
nullable zero-based position in the layout of that output and workspace. Compare
scope before index; scrolling order is column-major. The existing layout order
is read directly, so reorder deltas update affected windows and focus alone does
not reorder them. Inactive workspaces retain their last arranged order. Floating,
minimized, maximized, fullscreen, unmanaged, game-mode and composable windows,
and handles not yet arranged, have no index. Older servers may omit the field.
This is an additive schema-1 field on both shell transports.

The optional `icon_metadata` capability advertises a window `icon` field:
`null` uses the application's default icon; otherwise it contains `revision`
(a decimal string), `name` (nullable theme name), and `has_pixels` (boolean).
Only committed assignments are published. Repeated assignment of the same icon
keeps its revision; a reset or a different icon changes it. Key caches by session,
window ID, revision, and requested size/scale, and clear them on removal or reset.
Xwayland records currently report `icon: null`.

Pixel data is fetched through the optional socket `window.icon` operation,
not included in state batches or the Wayland shell interface. Consumers without
socket icon access can use the theme name and their existing app-icon fallback.
See [the IPC contract](aqueous-ipc-v1.md).

Cleared optional values are `null`. Full entity replacements are sent on change;
missing optional values must not preserve an earlier value. Backend `xwayland`
uses `class` for application identity when `app_id` is null.

`enabled` includes temporarily powered-off outputs; `powered` reports whether
the output is currently on. `can_activate` reflects focus eligibility.

`visible` means mapped on an active workspace and not policy-hidden, not that
pixels are unoccluded. `can_minimize` and `can_maximize` describe eligibility for
client requests in floating presentations; tiled layouts generally reject these
requests. A compositor-owned maximize may not be undone by a client request.
`focused` means focused by at least one seat; consult the seat entities for the
specific seat. Selected output is independent of window focus and persists while
layer-shell surfaces have focus. No keyboard or ambiguous seat defaults use null.

## Geometry and capture

`geometry` is the committed global logical content box (`Window.box` after a
render transaction). Negative coordinates are valid. `outer_geometry` adds the
compositor-owned enabled border edges; it does not invent client shadow extents.
Client-side decorations included in the client's content geometry remain there.
Fullscreen suppresses compositor borders.

During movement animations these boxes describe the committed destination. The
compositor's frozen visual clone may still be moving. Per-frame clone geometry
is intentionally not streamed; there is no animation timer or rendered-pixel
claim in this interface. A screenshot consumer must choose composed-output crop
versus isolated toplevel capture explicitly. Output crop includes occluders.
For a crop, subtract output logical origin, apply scale and output transform,
round crop edges outward, and intersect with the output pixel extent. Do not
assume an unrotated scale-1 origin or include another workspace's hidden window.
Use existing wlr output management for full modes/transform information and
standard capture protocols for pixels.

## Atomic batches and flow control

`subscribe` is allowed once per manager. The server sends `begin(serial)`, one
or more `data(bytes)` fragments, then `done(serial)`. Concatenate fragments before
UTF-8 decoding and JSON parsing: fragment boundaries can split codepoints.
Maximum complete JSON size is 4 MiB. Entity state is limited to 2 MiB including
accounting overhead. A compositor permits at most 16 bound shell managers.

A complete batch has this envelope (the entity list below is abbreviated):

```json
{"schema":1,"session":"6b94a179d09456846b94a179d0945684","sequence":"12","base_sequence":null,"type":"snapshot","upsert":[{"kind":"workspace","id":"7","output":"2","name":"Code","number":1,"active":true,"urgent":false}],"removed":[]}
```

Deltas contain changed full entities and removal keys in `kind:id` form:

```json
{"schema":1,"session":"6b94a179d09456846b94a179d0945684","sequence":"15","base_sequence":"12","type":"delta","upsert":[{"kind":"workspace","id":"7","output":"2","name":"Review","number":1,"active":true,"urgent":false}],"removed":["window:closed-window-id"]}
```

Apply all replacements/removals atomically, regardless of their order in the
arrays. A real initial snapshot contains all current entities, including empty
workspaces and outputs. Two outputs may both have a workspace named `1`; use
runtime associations. A delta can move a workspace to a surviving output and
remove the old output in the same batch. A layer-focus delta clears the seat's
window but retains its selected output. After restart, discard all old IDs.

Acknowledge the exact `done` serial only after accepting the batch. One batch
can be in flight per manager. A slow consumer pauses delivery rather than
accumulating an unbounded queue. Changes meanwhile coalesce into the next delta
against the client's acknowledged baseline. Sequence numbers can jump;
`base_sequence` must exactly match the consumer's previous sequence. Duplicate
subscriptions or invalid acknowledgements are protocol errors. State size and
client limits fail explicitly rather than truncating data. A paused connection
is bounded; it is released normally on disconnect.

Publication is event-driven after policy/render transactions and workspace
publication settle. No repeating scan is scheduled. At each dirty publication
Aqueous constructs/diffs committed entity state; unchanged entities generate no
wire traffic. This favors a consistent whole-desktop transaction over per-field
invalidation caches. Future optimization can narrow reconstruction without
changing the wire contract.

## Typed commands

```sh
aqueousctl window activate --id ID [--seat SEAT] --json
aqueousctl window close --id ID --json
aqueousctl window state --id ID --minimized true --json
aqueousctl window state --id ID --maximized false --json
aqueousctl window state --id ID --fullscreen true --json
aqueousctl window move --id ID --workspace-id ID --json
aqueousctl window move --id ID --output CONNECTOR --json
aqueousctl workspace activate --id ID [--seat SEAT] --json
aqueousctl workspace rename --id ID --name NAME --json
aqueousctl keyboard query --json
aqueousctl keyboard set [--seat SEAT] [--group ID] --index 1 --json
aqueousctl keyboard next [--seat SEAT] [--group ID] --json
aqueousctl overview show --output CONNECTOR --json
aqueousctl overview hide --json
aqueousctl overview toggle --output CONNECTOR --json
aqueousctl pinboard show [--seat SEAT] --json
aqueousctl pinboard hide [--seat SEAT] --json
aqueousctl pinboard toggle [--seat SEAT] --json
aqueousctl pinboard pin --id WINDOW_ID --json
aqueousctl pinboard unpin --json
aqueousctl session exit --json
aqueousctl session reload --json
```

`session reload` requires manager version 2 and runs the normal configuration
reload path, including rules, input, output policy, and reload commands.
`config_reload` advertises availability. The JSON socket equivalent is
`session.reload` with empty fields. As with other mutations, it is unavailable
while locked or under external/comparison policy. An `applied` result follows
policy settlement; startup-only options still require a compositor restart.

Omit `--seat` only when exactly one seat exists; omit `--group` to target that
seat's active keyboard group. Keyboard query returns the complete atomic shell
snapshot, including keyboard groups, devices and seat associations. Group
indices are zero-based; next wraps. Switching changes live XKB state, not TOML.
Physical/client-origin layout changes and hotplug/reload produce normal deltas.

Moving by output selects its currently active workspace. Moving does not request
workspace activation or focus-following; ordinary policy repairs focus when the
source window becomes hidden. Activation reveals the target workspace and
restores eligible minimized windows. Move/state/activation cancels the existing
overview. Rename changes the display name without identity changes. Names are
UTF-8, at most 1024 bytes and cannot contain newline characters.

Overview is the existing compositor-owned modal overview. Show/hide are
idempotent. Show on a different output cancels the old overview first. Empty
workspaces or policy conditions that prohibit overview return `unavailable`.
The overview is global, and its output/selection is reported in the session
entity. Lock and normal compositor cancellation rules remain authoritative.

The optional `semantic_state_v1` capability advertises these additive schema-1
session fields:

- `overview_cards` is the ordered array of window IDs in the normal overview's
  visual/navigation order. It is empty when no normal overview is active.
- `overview_window` remains the authoritative selected normal-overview window
  ID. `overview_index` is its zero-based position in `overview_cards`, or null
  when there is no selected exported card.
- `overview_kind` is `"overview"` for a normal overview, `"switcher"` while a
  switcher presentation is active, and null otherwise.
- `overview_serial` is a monotonic card-selection serial for normal overviews.
  It advances on selection changes, including keyboard, pointer, command and
  validation changes, and is not reset when an overview is hidden.
- `switcher_ring` is the ordered window-ID ring for the active workspace or
  global switcher, or an empty array after dismissal. `switcher_index` is the
  selected zero-based ring position, or null when no ring is active. The
  existing `switcher_position` remains one-based and `switcher_serial` remains
  the switcher selection serial.

When `accessibility` is present, the session also carries `a11y_manager`
(`active`, `unavailable`, or `disabled`), `a11y_monitoring_enabled`,
`a11y_grab_active`, `a11y_watcher_count`, `a11y_pointer_requester_count`,
`a11y_screen_reader` (`auto`, `enabled`, or `disabled`), and
`a11y_screen_reader_owner` (`disabled`, `starting`, `running`, `backoff`,
`gave_up`, `unavailable`, or `stopped`) for the session owner's Orca process.
These fields contain status only, never key events or key payloads.

The direct semantic actions `overview.select`, `overview.activate`,
`overview.cancel` and `switcher.select` are IPC v1 commands, not new Wayland
action enumeration values. Their fields and policy rules are specified in
[the IPC contract](aqueous-ipc-v1.md). Existing `window.activate` and
`overview.hide` behavior is unchanged.

Pinboard commands require manager version 5, advertised by the `pinboard`
capability. The pinboard holds exactly one pinned window detached from
workspace layout; visibility is per seat. `pinboard.pin` takes a shell window
ID and leaves the overlay hidden; pinning replaces any previous occupant.
`pinboard.show`/`hide`/`toggle` accept the usual seat selection and are
idempotent; toggle with an empty slot has no effect. `pinboard.unpin` returns
the window to its home workspace and is idempotent. The JSON socket equivalents
are `pinboard.show`, `pinboard.hide`, `pinboard.toggle` (optional `seat`),
`pinboard.pin` (`id`) and `pinboard.unpin` (empty fields). The dedicated
`aqueous-pinboard-v1` protocol remains the source of truth for pin state; the
shell stream does not mirror it in version 1.

One outstanding command is allowed per manager. Requests are queued until a
settled transaction and their targets are resolved then, so disappearing objects
produce `not_found`. Pending command storage is bounded. Results contain the
request ID, status and current committed state sequence. `applied` is sent after
committing the operation. Close and exit return `accepted`: close requests do
not force a client to exit; session exit flushes its acknowledgement before
orderly compositor termination. EOF without that acknowledgement is an error.

The CLI prints `{ "ok": true, "status": "applied", "sequence": "15" }` or a
corresponding error object. Errors include `invalid`, `not_found`, `locked`,
`unsupported`, `busy`, `ambiguous_seat` and `unavailable`. JSON goes to stdout;
diagnostics go to stderr. Exit status is 0 on success, 2 for malformed CLI
arguments and 1 for protocol/operation failure. There is no arbitrary command
execution or public raw internal action dispatcher.

## Shortcut inhibition policy

The focused surface's inhibitor is active only for its seat, while unlocked and
outside compositor overview. Focus loss, client destruction and lock deactivate
it. Normal policy and external XKB bindings are bypassed while active. Built-in
VT switching remains reserved; inhibition does not disable secure session lock.
Each key release retains the consumer chosen for its press, including when the
inhibitor disappears between press and release. Existing XWayland grab policy
remains in place. Starting overview refreshes inhibitor eligibility immediately.

## Validation

`zig build test` includes CLI parsing and batch continuity checks. Run
`python3 scripts/test-shell-integration.py` with a Pixman-compatible diagnostic
compositor (or the binary overrides described by the test) for isolated two-output
state/actions, keyboard layout, inhibition, flow control, lock, and frame tests.
No test connects to the user's Wayland display. Hardware capture, DPMS and
suspend/resume remain desktop release checks; this protocol alone does not add
an upstream DMS consumer.


## Unmanaged XWayland surfaces (manager version 3)

The `unmanaged_windows` capability advertises `subscribe_unmanaged`, which
includes `unmanaged_window` entities. Updated `aqueousctl shell snapshot` and
`watch` select this subscription automatically. The original `subscribe`
retains its managed-only contract, even on version 3. Socket clients opt in
with `{"include_unmanaged": true}` in `snapshot` or `subscribe` parameters.

These entities represent mapped X11 override-redirect surfaces, including
application notification bubbles, menus and tooltips. They remain outside
foreign-toplevel lists, taskbars, workspaces and managed-window commands.
Their opaque `unmanaged-…` IDs are scoped to the compositor session, stable
through metadata changes and unmap/remap, and replaced when the underlying
surface is destroyed or transitions between managed and unmanaged roles.

Fields include `managed: false`, `backend: "xwayland"`,
`scope: "override_redirect"`, nullable `class`/`title`, `window_types` (all
recognized EWMH types), `geometry` (global logical content coordinates),
nullable output ID and `output_name`, and nullable managed `owner` ID.
`opacity` is the effective compositor opacity. `focus_suppressed` reports the
explicit rule restriction. `matched_rule` is a nullable decimal semantic
fingerprint; `supported_rule_effects` lists supported popup effects.
Metadata changes produce ordinary entity replacements; unmapping removes the
entity. Coalescing can omit a popup whose entire lifetime occurs between
acknowledged snapshots, just as it can omit a short-lived managed window.

Window-info manager version 9 adds `get_unmanaged_snapshot`, a bounded JSON
array of the same entities. This lets `aqueousctl windows --json` and
`inspect --rule` discover surfaces without manufacturing foreign toplevels.
Managed records in `windows --json` carry `managed: true`; unmanaged records
use the entity shape above (including output ID plus `output_name`, and no
workspace/layout state). Older compositors retain managed-only discovery.


## Shell-drawn server-side decorations (manager version 4)

The `window_decorations` capability advertises shell-rendered SSD support.
It requires integrated internal policy and a Wayland-bound manager object;
socket clients observe the state but cannot create decoration surfaces.

With `[decoration] renderer = "shell"` in `wm.toml` and a version-4 shell
client connected, the integrated policy configures server-side decorations
for xdg-decoration clients which prefer SSD (and for all capable clients when
`[layout] force_ssd` is set). CSD-only clients are never forced. Each window
entity then carries:

- `decoration`: `{capability, requested, effective, configure_pending}`,
  mirroring `aqueous_window_info_v1.decoration`.
- `ssd_renderer`: `"shell"` when the shell is expected to draw this window's
  decorations, otherwise `"compositor"` (built-in borders).
- `operation`: `"none"`, `"move"` or `"resize"` — the interactive pointer
  operation in progress. Shells use it to request `sync_next_commit` for
  decoration updates which must land atomically with the drag.

`get_window_decoration(request_id, window_id, placement, surface, id)` creates
an `aqueous_shell_decoration_v1` attached to a managed window. `placement` is
`above` (titlebar layer) or `below` (shadow/backdrop layer). The decoration
follows the window through moves, resizes, transitions and hiding. The shell
owns all drawing and theming; while a mapped above-placement decoration exists
the compositor suppresses its own borders for that window, and restores them
if the decoration or the shell client goes away. The `result` event reports a
recoverable status; on any non-`applied` status the created object is inert
and must be destroyed. Limits: 64 decorations per client, 512 total.

`aqueous_shell_decoration_v1` mirrors `aqueous_decoration_v1` (`destroy`,
`set_offset`, `sync_next_commit`) without the external window manager render
sequence: requests may be sent at any time. `sync_next_commit` still requires
a surface commit before the compositor's next render finishes, so decoration
updates can land atomically with workspace slides and interactive resizes.

`window_interactive_move(request_id, window_id, seat, serial)` and
`window_interactive_resize(request_id, window_id, seat, serial, edges)` start
pointer operations, typically from a titlebar press/drag. The serial must
match the seat's current pointer grab serial (the button press on the
decoration surface); `edges` uses xdg_toplevel resize edge bits. Both report
through `result`. Pressing a decoration surface also activates its window
through the normal interaction path.

Decoration creation and interactive requests are rejected while the session
is locked and under external/comparison policy.


To run the isolated regression matrix (legacy coordinates, fractional legacy,
and fractional native coordinates with negative output origins), build with
XWayland enabled and the Pixman test renderer:

```sh
cd compositor
PKG_CONFIG_PATH="$PWD/.deps/wlroots-render-hook/lib/pkgconfig" \
LD_LIBRARY_PATH="$PWD/.deps/wlroots-render-hook/lib" \
zig build test-unmanaged-xwayland -Dxwayland -Dvulkan-effects=false -Dllvm
```

The fixtures create temporary configuration, state and display sockets. They
also check compatibility with a version-2 shell client and default socket
subscriptions, rule reloads, resize/remap restoration, and role transitions.
