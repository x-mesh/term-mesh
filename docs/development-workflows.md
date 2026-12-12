# Development workflows

This document contains procedures that are useful while developing or
diagnosing term-mesh but do not need to be loaded into every agent session.
Project-wide invariants remain in [`CLAUDE.md`](../CLAUDE.md).

## Local dev

After making code changes, always run the reload script with a tag to launch the Debug app:

```bash
./scripts/reload.sh --tag fix-zsh-autosuggestions
```

After making code changes, always run the build:

```bash
xcodebuild -project GhosttyTabs.xcodeproj -scheme term-mesh -configuration Debug -destination 'platform=macOS' -clonedSourcePackagesDirPath "$HOME/Library/Caches/term-mesh/SourcePackages" build
```

This build does not put `term-meshd` in the app bundle. If you run it without a
tag, the app uses the daemon that already runs on the socket. It does not start
or replace a daemon unless `TERMMESH_DAEMON_BINARY_PATH`, `TERMMESH_PROJECT_DIR`,
or `~/bin/term-meshd` supplies a binary. To test a daemon change, use
`./scripts/reload.sh --tag <tag>`. If you set `TERMMESH_DAEMON_BINARY_PATH`,
also set an isolated `TERMMESH_DAEMON_UNIX_PATH`. Otherwise, the app can replace
the production daemon.

Swift unit tests belong to the `term-mesh-unit` scheme; the `term-mesh` scheme contains
`termMeshUITests`, not `termMeshTests`. Use `term-mesh-unit` with
`-only-testing:termMeshTests/...`. A new test file must also be registered in
`GhosttyTabs.xcodeproj/project.pbxproj` before it counts as complete: Xcode can silently run zero
tests when `-only-testing` names an unregistered file, without reporting an error. Confirm both the
project registration and the executed test count.

When rebuilding GhosttyKit.xcframework, always use Release optimizations.
Clean any xcframework-* tags first to avoid zig build crashes:

```bash
cd ghostty && git tag -l 'xcframework-*' | while read -r t; do git tag -d "$t"; done 2>/dev/null; zig build -Demit-xcframework=true -Doptimize=ReleaseFast
```

When rebuilding term-meshd (the Rust daemon):

```bash
cd daemon && cargo build --release
```

term-meshd links the libghostty-vt static library. `scripts/setup.sh`, `scripts/reload.sh` and
`scripts/reloads.sh` put it in `~/.cache/term-mesh/libghostty-vt/`. If `cargo` stops with
"libghostty-vt.a not found", run `./scripts/fetch-libghostty-vt.sh`. Add `--build-if-missing` when
the ghostty submodule is at a commit that CI did not build yet.

`TERMMESH_PEER_SCREEN_ENGINE` selects the engine for the screen model of a peer PTY surface:
`ghostty` (the default) or `vt100`. The daemon does not start with a different value. Run the daemon
tests with each value before you change code in `daemon/term-meshd/src/peer/surface.rs`.

With the `ghostty` engine, the daemon compresses the scrollback of a surface that has no output for
250 ms. `tm-agent daemon surface-memory` prints the memory of each PTY surface: the scrollback rows,
the resident bytes and compressed bytes of the screen model, and the bytes in the replay buffer. The
`vt100` engine does not report the screen model bytes, and the table shows `-` for them. Add `--json`
for the raw `peer.surface_memory` result. `TERMMESH_PEER_SCROLLBACK_ROWS` sets the scrollback rows of
each new surface (default and maximum 10,000).

Run build and test commands so their own exit status is visible. Do not use pipelines such as
`cargo build | tail` without `set -o pipefail`: a successful `tail` masks a missing or failed
`cargo` as exit 0. Check tool availability (including `~/.cargo/bin`) and the build/test command's
exit code directly before reporting success.

## Relay prevention gate

The incident-shaped output gate is a required mac-sub check for a staged candidate. Run its contract
path locally with `python3 tests_v2/test_peer_output_backpressure_recovery.py --dry-run`; the real
path must use `scripts/run-tests-v2.sh` over `ssh mac-sub`, with
`TERMMESH_E2E_REQUIRE_REMOTE_PROJECT=1`, `TERMMESH_E2E_REATTACH_PHASE=full`,
`TERMMESH_E2E_STAGE_REMOTE_FIXTURE=1`, an exact candidate SHA, and a receipt path. Set
`TERMMESH_E2E_REQUIRE_SESSION_OWNER_REDIRECT=1` when the topology is expected to be a GUI serving
socket plus a distinct daemon session-owner socket. A daemon-only endpoint is a diagnostic route,
not a Project-capable GUI route, and must fail that gate. The result records the app PID and binary,
GUI peer socket ownership, state directory, serving/session-owner endpoints, Project/workspace/pane/
surface identities, relay counters, FD bounds, and cleanup receipt.
Set `TERMMESH_E2E_PEER_RELAY_READ_DELAY_MS=5` in the remote shell for a controlled reader stall.
The Debug app forwards this value to `term-mesh-peer-relay`.
The helper adds the delay before each frame read.
The helper adds no delay when the variable is absent.

The delay does not guarantee that the GUI output queue reaches capacity. Read the queue measurements
in the receipt before you claim overflow recovery.

Set `TERMMESH_E2E_PEER_SERVER_WRITE_DELAY_MS=1000` for the Debug GUI loopback host.
The peer server delays writes for 10 seconds after the first attach, then resumes normal writes.
The gate requires an outbound queue watermark and output completion.
The completion marker is absent from the echoed command.
The gate also holds the exact remote Project leader attachment for 15 seconds.
The leader pane runs an agent CLI. Do not send shell commands to it.

For the strict session-owner gate, set `TERMMESH_E2E_GUI_SESSION_OWNER_FIXTURE=1` and
`TERMMESH_E2E_REMOTE_FIXTURE_SSH_TARGET` to a second test Mac, for example `mac-sub2`.
Do not use the development Mac as the fixture host.
The runner stages the candidate GUI app and daemon on that Mac host.
The GUI app serves the peer socket and claims its paired daemon.

To run every test that needs a staged remote fixture, use `scripts/e2e-relay-suite.sh`.
It sets these variables for each test group and runs the groups through `scripts/e2e-remote.sh`.

The peer-server log records queue watermarks and one final observation per attachment.
`queue-watermark` reports current and peak queue bytes and items at capacity thresholds.
`queue-observation` reports peak items, peak bytes, dropped totals, and snapshot count.

`reload` = kill and launch the Debug app only (tag required):

```bash
./scripts/reload.sh --tag <tag>
```

`reloadp` = kill and launch the Release app:

```bash
./scripts/reloadp.sh
```

`reloads` = kill and launch the Release app as "term-mesh STAGING" (isolated from production term-mesh):

```bash
./scripts/reloads.sh
```

`reload2` = reload both Debug and Release (tag required for Debug reload):

```bash
./scripts/reload2.sh --tag <tag>
```

For parallel/isolated builds (e.g., testing a feature alongside the main app), use `--tag` with a short descriptive name:

```bash
./scripts/reload.sh --tag fix-blur-effect
```

The tag gives the app its own name, bundle ID, socket, and DerivedData path.
Both `reload.sh` and `reloads.sh` store the app's session, projects, and host profiles in `<peer state dir>/app`.
A new tag starts with empty state. If you reuse a tag, the app can restore its saved session and host profiles.

For Debug, run `./scripts/reload.sh --tag <tag> --cleanup` to stop the app and remove its managed files.
For Release, run `./scripts/reloads.sh --tag <tag> --cleanup`.
Both commands remove the tag's app state together with its peer state, sockets, and managed build files.
To start the same tag with empty state, run its cleanup command first.
Use a DerivedData path outside `/tmp` if you need Xcode to resolve XCFrameworks.


## Debug event log

All debug events (keys, mouse, focus, splits, tabs) go to a unified log in DEBUG builds:

```bash
tail -f "$(cat /tmp/term-mesh-last-debug-log-path 2>/dev/null || echo /tmp/term-mesh-debug.log)"
```

- Untagged Debug app: `/tmp/term-mesh-debug.log`
- Tagged Debug app (`./scripts/reload.sh --tag <tag>`): `/tmp/term-mesh-debug-<tag>.log`
- `reload.sh` writes the current path to `/tmp/term-mesh-last-debug-log-path`

- Implementation: `vendor/bonsplit/Sources/Bonsplit/Public/DebugEventLog.swift`
- Free function `dlog("message")` — logs with timestamp and appends to file in real time
- Entire file is `#if DEBUG`; all call sites must be wrapped in `#if DEBUG` / `#endif`
- 500-entry ring buffer; `DebugEventLog.shared.dump()` writes full buffer to file
- Key events logged in `AppDelegate.swift` (monitor, performKeyEquivalent)
- Mouse/UI events logged inline in views (ContentView, BrowserPanelView, etc.)
- Focus events: `focus.panel`, `focus.bonsplit`, `focus.firstResponder`, `focus.moveFocus`
- Bonsplit events: `tab.select`, `tab.close`, `tab.dragStart`, `tab.drop`, `pane.focus`, `pane.drop`, `divider.dragStart`
- Enter-swallow / IME instrumentation patterns:
  - `key.PRESS_ignored keycode=36` — synthetic send_key rejected by Ghostty (from sendKeyEvent); Rust retry not triggered
  - `ime.return_with_markedText` — Return pressed during IME composition (not swallowed)
  - `ime.resignFirstResponder hadMarkedText=true` — normal IME resign on focus loss
  - `ime.ghosttyKey path=accumulated.text keycode=0` — composed text sent via UTF-8 fallback

## Verifying UI behavior yourself (do this instead of asking the user)

A tagged Debug app can be driven over its own socket, so **an agent can
reproduce and verify a UI bug without a human clicking anything.** Reach for
this before asking the user to try something — it is faster, repeatable, and
it separates "the data is wrong" from "the view is stale", which guessing
never does.

Launch with `--allow-all` so the socket accepts external callers:

```bash
./scripts/reload.sh --tag <tag> --allow-all
```

Then speak JSON-RPC to `/tmp/term-mesh-debug-<tag>.sock`:

```bash
S=/tmp/term-mesh-debug-<tag>.sock
q(){ printf '%s\n' "$1" | nc -U "$S"; }

W=$(q '{"jsonrpc":"2.0","id":1,"method":"window.list"}' \
     | python3 -c "import sys,json;print(json.load(sys.stdin)['result']['windows'][0]['id'])")

q '{"jsonrpc":"2.0","id":2,"method":"debug.app.activate"}'
q '{"jsonrpc":"2.0","id":3,"method":"debug.shortcut.simulate","params":{"combo":"cmd+shift+o"}}'
q '{"jsonrpc":"2.0","id":4,"method":"debug.type","params":{"text":"jw-server"}}'
q '{"jsonrpc":"2.0","id":5,"method":"debug.shortcut.simulate","params":{"combo":"return"}}'
q "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"debug.command_palette.results\",\"params\":{\"window_id\":\"$W\",\"limit\":9}}"
```

Useful probes (all `#if DEBUG`, see `TerminalController+Debug.swift`):
`debug.app.activate`, `debug.type`, `debug.shortcut.simulate` (`combo`:
`down` / `up` / `return` / `cmd+shift+p` …), `debug.command_palette.toggle`,
`debug.command_palette.visible`, `debug.command_palette.selection`,
`debug.command_palette.results` (returns `mode`, `query`, `selected_index`,
and each row's `command_id` / `title` / `trailing_label`). It also reports
whether the palette owns keyboard input right now — `first_responder_in_palette`,
the AppKit answer and the one to assert on. It is true only when the search or
rename field holds the first responder, not the overlay container that holds it
first. It comes alongside the SwiftUI focus flags
`search_focused` / `rename_focused`, which lag and read false through runs that
pass. The rest is navigation diagnostics: `nav_candidate_key_count`
(n/p/j/k reaching the palette handler — typing those letters counts, arrows do
not — and process-wide, not per window),
`nav_modifier_reject_count`, `nav_last_event_modifiers_raw` (SwiftUI
`EventModifiers`, null until a navigation key arrives), `nav_ignored_empty_count`
(drops against an empty list, reset each open) and `last_focus_wait_ms` (how long
the last open waited for input focus; null when unmeasured or when it gave up).

Rules learned the hard way:

- **Read the pixels too.** `screencapture -x -o <path>` and open the PNG. A
  debug snapshot can be correct while the rendered view is stale — that gap
  IS the bug in SwiftUI-hosted surfaces, and only a screenshot shows it.
- **`debug.type` inserts text literally.** A `\u0008` in the payload lands
  as a control character, not a delete. To reset a field, close and reopen the surface.
- **`debug.shortcut.simulate` needs the app frontmost, every time.** When the
  app is not active the combo never reaches the shortcut handler — it arrives
  through the IME as text, so `cmd+]` types `ㄴ` into the focused terminal. That
  reads exactly like "the shortcut did nothing", and the probe silently measures
  the wrong thing. Call `debug.app.activate` before *each* simulate (not once
  before a loop — focus is lost in between) and allow ~1s before reading state.
- **`screencapture -R` takes physical pixels.** On Retina, coordinates read off a
  downscaled screenshot are wrong by the backing scale factor and capture the
  wrong region. Prefer a full-screen capture.
- **Identify panes by planting markers, not by reading the layout.**
  `surface.send_text` a unique string into each surface first, then screenshot:
  that maps surface ids to on-screen positions, so a later `debug.type` can be
  attributed to a specific surface instead of eyeballed.
- **`debug.command_palette.results`' `query` is the prefix-stripped matching
  string**, not the raw field. Read `mode` to know the real scope.
- **Instrumentation can kill the instrument.** `dlog` from a computed
  property runs on every body evaluation and trips DebugEventLog's rate
  breaker, which then swallows the lines you are looking for. Log only when
  the value changes.
- Driving the app calls `debug.app.activate`, which **steals focus from the
  user**. Batch the probes, and stop once verified.

## Relay telemetry after release

`peer.pane.status` exposes `relay_telemetry` only after both viewer and GUI host
advertise `relay.telemetry.v1`. `host_aggregate_dropped_*` is host-wide across
all attachments, not a per-viewer causal counter; compare it with the current
viewer's `receiver_gap_*` and transport waits in the same time window. Do not restart
or update a production host solely to enable an in-development measurement.

## Measuring "the app feels slow" (`scripts/perf-sample.sh`)

### Relay input latency

`peer.pane.status` returns `result.status.pane_sessions[].input_latency`;
`peer.mirror.status` includes the same field in each mirrored pane's diagnostic
row. These snapshots are read-only and do not reset the measurements.

The helper input pump retains the most recent 512 **input frames**, not physical
keypresses. Each stage reports its own `n`, `p50_ms`, `p95_ms`, `p99_ms`, and
`max_ms` (nearest-rank percentiles). An unvisited stage returns only `n: 0`.

| Stage | Measured interval |
| --- | --- |
| `queue` | Complete frame read from the helper socket → pump dequeues it |
| `session_access` | Before `await self.session` → return to the pump; includes MainActor access and task resumption |
| `browse_exit` | Optional scrollback exit request submission; not its rendered response |
| `send` | `sendInput` call → transport completion or failure; not remote acknowledgement |
| `total` | Complete frame read → send completion, failure, or early exit |

`outcomes_total` counts completed/dequeued samples over this relay object's
lifetime (`sent`, `failed`, `cancelled`, `no_session`). Stage distributions
include failed attempts if the stage was visited; they use the recent window,
not the lifetime counts. Buffered frames abandoned during teardown are not
counted as cancelled, and an in-flight stall appears only after it completes.
Callback delivery via `sendRemoteKeys` does not traverse the helper pump and
therefore does not populate these measurements.

`backlog.current_frames` is the current count of key-input frames yielded by
the local relay helper but not yet dequeued by its input pump;
`backlog.high_water_frames` is its non-resetting lifetime maximum. Both values
are read-only local counters, preserve the existing unbounded helper-stream
behavior, and contain no input bytes. Callback delivery has no helper stream,
so both values remain zero there.

No input contents are recorded. Memory is bounded, collection adds no tasks or
timers, and percentiles are computed only on explicit diagnostic reads, outside
the collection lock. Avoid polling on every key: read after a typing interval.
These metrics exclude helper-side Escape disambiguation, network RTT, remote
shell/TUI processing, and rendering. Compare them with peer wire RTT and host
input-injection diagnostics before attributing a delay to MainActor.

### Main-thread sampling

"Slow" here has almost always meant *the main thread is busy in SwiftUI*, not
that a log is large or a daemon is looping. Sample it rather than reasoning
about it:

```bash
./scripts/perf-sample.sh                 # 3 runs of 8s against /Applications
./scripts/perf-sample.sh --tag observable    # a reloads.sh --tag staging app
./scripts/perf-sample.sh -n 1 -d 5 --keep    # one run, keep the raw samples
./scripts/perf-sample.sh --label A --json    # name a condition, emit a summary
./scripts/perf-sample.sh --replay DIR        # re-judge a kept set, sample nothing
```

It reports per run: streaming state, main-thread idle %, the SwiftUI update
cycle, `AG::Graph::UpdateStack::update`, `propagate_dirty`, and how many
term-mesh view bodies ran inside the cycle.

| symbol | what a high number means |
|---|---|
| `UpdateStack::update` | AttributeGraph is *walking* a large graph |
| `propagate_dirty` | one change is invalidating far too much |
| term-mesh bodies in cycle | app views are re-evaluating — **0 is the goal** |

Reference points (ten agents streaming, two windows, Review Board open):

| | v0.175.1 | after PR #180 + #182 |
|---|---|---|
| `UpdateStack::update` | 1017 | ~400 |
| SwiftUI update cycle | 1242 | ~470 |
| main-thread idle | 46% | 74% |
| `propagate_dirty` | 40 | 6–13 |
| app view bodies in cycle | many | 0–2 |

**Every number here is a ratio against a workload the script does not control**,
so a run can look perfectly usable and mean nothing. Four ways that happened,
each now a per-run verdict rather than something you have to remember:

| verdict | what actually happened | exit |
|---|---|---|
| `IDLE` | nothing was streaming; ~86% idle regardless of the code. Four measurements were discarded for this | 2 |
| `DIRTY` | the pointer crossed the window. One pass near a split divider put `termMesh_sendEvent` at 31% of the main thread and dragged in 51 view bodies. That run is excluded from the median | — |
| `DECAYING` | agents finished mid-set: 751 → 619 → 452 across three runs. Whatever you measure *next* wins for that reason alone | 3 |
| `DRIFTED` | the app changed underneath — workspaces 3→5, relays 16→22 between sets. Those are not the same app | 3 |

**A non-zero exit means "no data", never "a bad result".** Two rules the script
cannot enforce for you:

- **`grep -c` is the wrong statistic.** A line count reflects recursion depth,
  not cost: `StackLayout.placeChildren` appeared 167 times while costing 11
  samples. Read the sample count on the branch (the script does).
- **Keep your hands off the machine while it samples.** That is what `DIRTY`
  catches after the fact, and it costs you the run.

To compare two conditions, **interleave — never A then B.** Decay alone will
hand you a result:

```bash
./scripts/perf-sample.sh --tag t --label A-expanded
# change the condition
./scripts/perf-sample.sh --tag t --label B-collapsed
# change it back
./scripts/perf-sample.sh --tag t --label A2-expanded
```

B is real only if it sits below the line from A to A2.

For a before/after on the same machine, prefer `reloads.sh --tag <name>`: it
builds Release into an isolated app so production keeps its workspaces and
peers, and both can be sampled in the same 8-second window. `reload.sh --tag`
is Debug (`-Onone`) and will understate any optimisation that adds a comparison.

VERIFY: the verdicts fire only under conditions nobody can reproduce on demand,
so they are tested against synthetic sample sets carrying the numbers above.

```bash
./scripts/test-perf-sample.sh
```

### Window resize drags (`debug.window.drag_resize`)

A hand drag cannot be repeated, and a sample of one says nothing about the
next. A tagged Debug app can drag its own window edge:

```bash
S=/tmp/term-mesh-debug-<tag>.sock
printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"debug.window.drag_resize","params":{"delta":-300,"steps":40}}' | nc -U -w 180 "$S"
```

It moves the width of the window holding native agent panes one step per
`interval_ms` (default 16) with main free in between, reports per-step
`median_ms`/`p90_ms`/`max_ms` and the drag's `total_ms`, then restores the
frame. The pointer reads as held throughout, so the transcript width policy
behaves as it does under a real drag. Pair it with `debug.agent.render_stats`:
each pane's `transcript_width_applies` rises by at most one per drag, and a rise
of one per step means the policy is re-wrapping mid-drag. That one apply writes
back the pre-drag width, because the command restores the frame before the
deferred width lands, so it does not exercise the re-wrap at the dragged width;
a hand drag in the tagged app does. Numbers are Debug; compare conditions
A/B/A2 in the same app, not against a Release build.

### Divider drags (`debug.pane.divider_drag`)

A tagged Debug app can also drag the divider between two panes:

```bash
S=/tmp/term-mesh-debug-<tag>.sock
printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"debug.pane.divider_drag","params":{"delta":-200,"steps":40,"orientation":"side_by_side"}}' | nc -U -w 180 "$S"
```

Select the workspace first. The command finds the outermost visible divider of
that orientation in the active main window. If no main window is active, it
uses any main window. `orientation` is `side_by_side` (the default, a divider
between a left pane and a right pane) or `stacked`.

The divider moves `delta` points in `steps` steps, one step per `interval_ms`
(default 16), and then goes back to its start position. `steps` must be 2 to
600, `interval_ms` 0 to 100, and `delta` at most 4000 points in either
direction. If the main thread does not run a step in time, the command
returns a `timeout` error with `skipped_steps` instead of timings. The split view handles
each step as a step of a pointer drag: it writes the divider position to the
model and reports a drag geometry change. A split inside one of the two panes
resizes passively, as it does when a pointer drags the outer divider.

The result has the fields of `debug.window.drag_resize`, with `split_extent`
and `start_position` in points. In the debug log, each step adds one
`divider.dragUpdate` line for the dragged split.

Before you compare two apps, give them the same workspaces and panes. A
workspace that is not selected stays mounted, and its splits add to the cost
of each step.
