# Ghostty Fork Changes (manaflow-ai/ghostty)

This repo uses a fork of Ghostty for local patches that aren't upstream yet.
When we change the fork, update this document and the parent submodule SHA.

## Fork update checklist

`origin` in `ghostty/` is **`JINWOO-J/ghostty`** — that is the fork we push to.
`manaflow-ai/ghostty` is `upstream` and is read-only for us.
`ghostty-org/ghostty` is the `ghostty-org` remote. Since 2026-11 the fork
merges it directly in dated stages. See "ghostty-org sync".

1) Make changes in `ghostty/`, on the `main` branch. Never on a detached HEAD:
   a commit made there is orphaned the moment anything re-checks-out the
   submodule, and `setup.sh` does exactly that.
2) Commit and push to `origin` (`JINWOO-J/ghostty`), and confirm it landed:
   `git merge-base --is-ancestor HEAD origin/main`.
3) Update this file with the new change summary + conflict notes.
4) In the parent repo: write the new submodule SHA to
   `daemon/ghostty-vt/GHOSTTY_SHA`, then `git add ghostty` and that file and
   commit them together. The daemon links the libghostty-vt build for the SHA
   in that file. If the file and the submodule SHA are different,
   `scripts/fetch-libghostty-vt.sh` stops with an error.
5) **Only then** run `scripts/setup.sh`. It checks the submodule out at the
   SHA the parent pins, so running it before step 4 quietly reverts the
   submodule to the old commit and builds the old library.
6) No prebuilt artifact exists for a brand-new fork SHA, so that build is a
   local `zig build -Doptimize=ReleaseFast` and takes a while. CI publishes a
   `ghostty-prebuilt-<sha>` release once the parent commit reaches
   `main`/`feat/**`, which is what makes later clones fast.
7) The same gap applies to libghostty-vt. `scripts/setup.sh` builds it from
   the submodule when no prebuilt asset exists, and puts a `BUILT_LOCALLY`
   file in the cache entry. CI publishes a `libghostty-vt-prebuilt-<sha>`
   release for the same branches. The Linux release build downloads that
   asset and does not build the library. Confirm that the release exists
   before you start a release.

## Current fork changes

This list has fallen behind before. Trust the diff against `upstream/main`
over this summary.

### PTY tap output-sequence bridge

- Commit: `f33047ed9` (refactor: add PTY output sequence callback)
- Files: `include/ghostty.h`, `src/apprt/embedded.zig`, `src/termio/Termio.zig`, `src/renderer/State.zig`
- Adds `ghostty_surface_set_pty_data_callback_with_output_sequence` and its
  paired clear function. Registration holds `renderer_state.mutex`, installs
  the tap, then emits a zero-length baseline carrying
  `processed_output_bytes`; later callbacks run under the same lock after
  their bytes are applied. This gives embedders an exact modulo-`uint64` raw
  output boundary without an output gap between baseline and callback.
- The callback is on Ghostty's reader path under the renderer lock and must
  remain bounded and nonblocking. The term-mesh bridge records every callback
  boundary, including output fully removed by its query filter, before mapping
  an atomic VT-tail sequence to its filtered byte space.
- Parent `ghostty.h` is a synchronized copy of `ghostty/include/ghostty.h`.

### 1) OSC 99 (kitty) notification parser

- Commit: `4713b7e23` (Add OSC 99 notification parser)
- Files:
  - `src/terminal/osc.zig`
  - `src/terminal/osc/parsers.zig`
  - `src/terminal/osc/parsers/kitty_notification.zig`
- Summary:
  - Adds a parser for kitty OSC 99 notifications and wires it into the OSC dispatcher.

### 2) macOS display link restart on display changes

- Commit: `7c2562cbe` (macos: restart display link after display ID change)
- Files:
  - `src/renderer/generic.zig`
- Summary:
  - Restarts the CVDisplayLink when `setMacOSDisplayID` updates the current CGDisplay.
  - Prevents a rare state where vsync is "running" but no callbacks arrive, which can look like a frozen surface until focus/occlusion changes.

### 3) `ghostty_sync_environ` — let an embedder re-read the environment

- Commit: `5284f731b` (feat(embedded): let an embedder re-read the environment)
- Files:
  - `src/main_c.zig`
  - `include/ghostty.h`
- Summary:
  - Exports `void ghostty_sync_environ(void)`, a thin wrapper over the existing
    `global.syncEnviron()`.
  - `ghostty_init` records where the process environment block lives, and libc
    moves that block whenever `setenv` adds a name that was not already there.
    Every later `global.environMap()` then reads an address that no longer holds
    the environment — which since the Zig 0.16 port includes XDG path
    resolution, so config lookup goes with it. The GTK apprt already calls
    `global.syncEnviron` for this; the embedded apprt had no way to, because the
    writes happen in the host application.
  - This shipped as term-mesh v0.174.0 and cost a release: "Ghostty Settings…"
    returned an empty path, Reload Configuration rebuilt the config without the
    user's file, and surface creation crashed in `ghostty_surface_new` with a
    faulting address of `0x415441445f474458` — `XDG_DATA` in little-endian
    bytes, environment string read as a pointer.
  - Deliberately not automatic. Re-reading inside `environMap` would hide the
    ordering mistake instead of surfacing it, and the environment has no
    concurrency control, so only the embedder knows when its writes are done.
  - Caller contract: after `ghostty_init`, from the thread that made the change,
    with no other ghostty call in flight.
- Since the 2026-10-28 upstream sync, `global.syncEnviron()` returns
  `error.OutOfMemory`. The export keeps its `void` signature, logs the error,
  and keeps the previous environment snapshot.
- Upstreamable: yes, in principle — it adds an export and changes no behavior
  for anyone who does not call it.

### 4) Shorter subprocess teardown deadlines on top of upstream

- History: commits `c495aadb2`, `3f755ee80`, `e3854c249` and `54d11c14c` held
  a fork-only bounded teardown. In the 2026-10-28 upstream sync, upstream
  `manaflow-ai` had its own bounded teardown (`KillTimeouts`, `SIGHUP` to
  `SIGTERM` to `SIGKILL`). The sync took the upstream implementation whole and
  dropped the fork version.
- Files:
  - `src/termio/Exec.zig`
- What the fork keeps:
  - Shorter `KillTimeouts` defaults: `sighup_grace` 200 ms and `sigkill_grace`
    200 ms. Upstream uses 12 s and 3 s. `sigterm_grace` (250 ms) and
    `poll_interval` (10 ms) match upstream.
  - A failed `childPreExec` exits the child with status 1. Upstream logs the
    error and continues to exec.
- Why the defaults are shorter:
  - `stop()` runs in `Exec.threadExit` on the IO thread. `Surface.deinit`
    joins that thread, and term-mesh calls `ghostty_surface_free` on the main
    actor. Each grace period therefore blocks the UI.
  - Upstream sizes `sighup_grace` for the 10 s Claude `SessionEnd` hook. That
    size assumes that the embedder calls
    `ghostty_surface_request_process_termination` before it frees the surface.
    term-mesh does not call it yet.
  - With 200 ms, a `SIGHUP` handler that is slower than that can be cut short.
    Shell history writes, `zshexit` hooks and a Claude `SessionEnd` hook are in
    that group. If a user reports lost shell history on close, check this first.
- The fork version signaled only the group of the direct child (`login`). A
  term-mesh pane runs `login`, then `zsh` in its own group, then the
  foreground job in a third group. After a close, `zsh` and the foreground job
  survived. Upstream also signals the terminal foreground group, and
  `tests_v2/test_surface_teardown_latency.py` now fails if the child survives.
- The same test guards the shorter defaults. Its `slow_hup` workload handles
  `SIGHUP` for 5 s, so the free waits out `sighup_grace`. If the sync step for
  item 4 is missed, that free takes about 12 s and the test fails.
- Upstream covers the earlier fork invariants with its own tests: the
  embedder's own process group never gets a signal, the direct child gets
  `SIGKILL` when `setsid` did not happen yet, same-group descendants are
  reaped, and a reaped child's cached process group is not signaled.
- Upstreamable: no. The defaults are specific to an embedder that frees on
  the UI thread.

### 5) Surface teardown must not wait on the consumers it stops

- Commits:
  - `e9c86d177` (fix(termio): bound mailbox pushes so surface teardown cannot
    deadlock) — first attempt, insufficient. See below.
  - `d4a838026` (fix(termio): drop surface messages once teardown starts, do
    not wait)
- Files:
  - `src/Surface.zig`
  - `src/datastruct/blocking_queue.zig`
  - `src/termio/Options.zig`
  - `src/termio/Termio.zig`
  - `src/termio/mailbox.zig`
  - `src/termio/stream_handler.zig`
- The defect:
  - `Surface.deinit` joins the IO thread from the app thread. The app thread is
    also the only drainer of the app mailbox. The IO thread's parse stage pushes
    surface messages into that mailbox, and a `.forever` push waits for space.
    Each side then waits for the other.
  - A production app froze for 69 hours in this cycle. The main thread sat in
    `freeGhosttySurface` and `pthread_join`. The blocked producer was
    `StreamHandler.windowTitle` -> `apprt.surface.Mailbox.push`.
  - A peer-relay pane triggers it reliably. Its producer is a socket, so bytes
    keep arriving through the whole teardown. A local shell pane did not
    reproduce it in 95 rounds.
- Why the first attempt failed:
  - `e9c86d177` replaced `.forever` with a 2 second timeout and dropped the
    message after it. The budget applies per message, and a torn-down surface
    can hold thousands of queued title changes, so teardown still takes hours.
    A 2 second build stayed stalled for over 70 minutes with no recovery, the
    same as the unbounded build.
- The fix:
  - `Surface.deinit` raises a per-surface `tearing_down` flag before it stops
    any consumer, then calls `wakeWaiters` on the app mailbox, the renderer
    mailbox and the termio mailbox.
  - `BlockingQueue.wakeWaiters` broadcasts `cond_not_full`. A `.forever` push
    rechecks `full` once after a wakeup and returns 0, so one broadcast
    releases every parked producer. The shared app mailbox keeps no sticky
    state, so other surfaces are unaffected.
  - While the flag is set, `surfaceMessageWriter` and `messageWriter` push
    `.instant` and discard on failure. A discard frees the memory the message
    owns: `clipboard_write.req`, `pwd_change.pwd`, `tmux_control.data`,
    `change_config` and `write_alloc`.
  - Outside teardown the unbounded wait stays. For a live surface that wait is
    correct backpressure, and dropping a keystroke or a VT reply there is worse
    than a slow pane close.
- Measured on mac-sub, Debug app, DEBUG loopback relay pane plus an OSC title
  flood on the mirrored source:
  - pre-fix: 8 of 8 rounds deadlock.
  - with the fix: 0 of 8 rounds, pane close 2.76 s to 2.95 s.
- Still true after this change: `Surface.deinit` keeps joining the renderer and
  IO threads on the app thread. This change removes the wait that can make
  those joins permanent. It does not move them off the app thread.
- Upstreamable: yes. Upstream `ghostty-org` and `manaflow-ai` both keep the
  `.forever` push, so the defect exists there too.

### 6) Clear mouse tracking when the shell draws a prompt

- Commit: `ac5c1c33d` (fix(termio): clear mouse tracking when the shell draws a prompt)
- File: `src/termio/stream_handler.zig`
- A full-screen program that dies without sending its DECRST leaves mouse
  tracking enabled. The common way to reach that state is a dropped
  connection: ssh to a host, run a TUI, lose the network. The remote program
  never turns the modes off, so from then on every scroll or mouse move
  writes an SGR mouse report onto the prompt line and the shell echoes it as
  text.
- `prompt_start` and `fresh_line_new_prompt` (OSC 133) now clear
  `mouse_event_x10/normal/button/any`, reset `flags.mouse_event`, and put the
  pointer shape back to `.text`. The guard runs only when tracking is on, so
  an ordinary prompt costs one comparison.
- The encodings (1005/1006/1015/1016) are deliberately left alone: they
  select a report format and emit nothing on their own.
- A program that both drives a prompt marker and wants the mouse would lose
  tracking at its prompt. Shell integration is what emits these markers, so
  that combination is not expected.
- Upstream handles the same two markers for OSC 7501 program status
  (`programStatusPromptStart`). Zig rejects a duplicate switch value, so both
  actions are in one switch arm. Keep them together.

### 7) Detach the macOS layer display callback before the renderer is freed

- Commit: `de35a51a7` (fix(renderer): detach IOSurfaceLayer display callback before freeing renderer (macOS))
- Files: `src/renderer/Metal.zig`, `src/renderer/metal/IOSurfaceLayer.zig`
- `IOSurfaceLayer` keeps raw renderer pointers in the `display_cb` and
  `display_ctx` ivars. Commit `adee7043f` cleared them before renderer free on
  iOS only.
- On macOS the NSView keeps its hosted layer after `ghostty_surface_free`. A
  later Core Animation commit called `display` with the freed renderer. The
  crash was `object_getClass` in `drawFrame`. It occurred on a screen change,
  95 minutes after the last pane close.
- `prepareDeinit` now calls `detachFromHostIfDisplayCallbackOwned` on all
  platforms. On macOS the call clears the ivars and the update flag only. It
  does not clear `contents` and does not remove the layer, because the view
  owns the layer.
- term-mesh calls `ghostty_surface_free` on the main actor, so the detach runs
  inline and does not wait on the main queue.
- Upstream `e2a26bc94` fixes the same crash in a different location: it clears
  the same ivars when `invalidateSurfaceUpdates` runs on main. After the
  2026-10-28 sync both clears are present. Clearing twice is harmless. Both
  paths run inline on the main thread and use `dispatch_sync` only from other
  threads.
- Upstreamable: yes, if upstream also lets the host view outlive the renderer.

### 8) End a link before Hangul that follows an ASCII letter or digit

- Commit: `2d93bd277` (fix(link): end a link before Hangul that follows an ASCII letter or digit)
- Files: `src/config/url.zig`
- Korean prose attaches particles directly to a path or URL, for example
  `/tmp/demo.gif에`. Oniguruma `\w` matches Hangul in UTF-8, so the link
  included the particle and opening it failed.
- The URL and path character classes now accept a non-ASCII word character
  only when it does not directly follow `[A-Za-z0-9]`. Names such as
  `보고서.pdf`, `한글폴더/notes.md` and `report_최종.pdf` still match.
- Known limit: a particle that follows a Hangul file name, for example
  `보고서.pdf를`, stays part of the link.
- Merge note: if upstream changes these character classes, keep them built
  with `linkChars`.
- Upstreamable: maybe. Mixed names such as `v2한글.txt` now split at the
  Hangul character.

### 9) Keep a shell prompt's text on resize (`resize-keep-prompt`)

- Commit: `3341fca6c` (fix(terminal): keep a shell prompt's text on resize with resize-keep-prompt)
- Files: `src/config/Config.zig`, `src/termio/Termio.zig`,
  `src/terminal/Terminal.zig`, `src/terminal/Screen.zig`,
  `src/terminal/PageList.zig`
- On a resize with the cursor at an OSC 133 prompt, upstream reflows the
  prompt rows as blank rows (`Resize.blank`) and clears them, so the shell
  can redraw the prompt over the same rows. A prompt that takes about
  100 ms to render (starship reading git status) then shows blank on every
  step of a split drag, which looks like flicker.
- With `resize-keep-prompt = true` the prompt rows keep their row count and
  still end their lines, but `reflowClippedRow` copies each row's text cut
  to the new width, and `Screen.resize` skips `clearPromptForRedraw`. A wide
  character cut at the edge is dropped. The shell's redraw replaces the old
  text.
- The option defaults to false, so upstream behavior and tests are
  unchanged. term-mesh turns it on in `loadTermMeshBaselineDefaults`.
- Turning off the clear in the shell instead (`redraw=0`, or no shell
  integration) is not equivalent: the prompt then reflows, its row count
  changes, and zsh's redraw overwrote the output line above it.
- Merge note: if upstream changes `Resize.blank` or `reflowBlankRow`, keep
  `reflowClippedRow` in step with them.
- Upstreamable: maybe, as a config option.

### 10) Let a cursor effect finish on an unfocused surface

- Commits: `0db9f40ea` (fix(renderer): let a cursor effect finish on an unfocused surface),
  `1a0b1e714` (refactor(renderer): pull out and test the cursor shader timer decisions)
- Files: `src/renderer/Thread.zig`, `src/renderer/generic.zig`
- With `custom-shader-animation = true`, only the focused surface animates.
  A cursor shader fades on the frame clock, so an unfocused surface whose
  cursor moved kept the first frame of the effect, a full trail, until its
  next output. A TUI such as Claude Code moves the cursor when it redraws
  its status line, so the trail stayed in background panes.
- The renderer keeps a `ShaderSettle` deadline, `shader_settle_ms` (500 ms)
  after the cursor moves on an unfocused surface or the surface loses focus.
  The longest bundled cursor effect is 0.35 s. Until the deadline,
  `animationWake` asks for frames, so `drawFrame` redraws instead of
  presenting the last target.
- The thread runs its draw timer only for that deadline, every
  `UNFOCUSED_RENDER_INTERVAL_MS`, the pace of the other unfocused frames.
  After each draw, `noteShaderFrame` starts the timer when the renderer is
  settling.
- Focused surfaces are unchanged. They animate on the display link. Upstream
  `aee7bf3475` replaced the renderer's `hasAnimations` with `animationWake`,
  so the fork's `syncDrawTimer` check for `hasAnimations` was always false
  and never started the timer. `wantsDrawTimer` replaces that check and keeps
  the timer off for focused surfaces.
- Tests: `shaderAnimationDelay` (generic.zig) and `wantsShaderDrawTimer`
  (Thread.zig) are the two decisions; the tests named `shader settle`,
  `shader animation delay` and `shader draw timer` cover them, including the
  timer stopping at the deadline.
- Cost: a background pane that prints every 0.3 s keeps the timer running.
  With three such panes the tagged Debug app used 4.7-5.1% CPU against
  4.3-4.5% before the change; at one line every 0.05 s the two were the same.
  GPU time was not measured.
- Known limit: the fork thread does not arm `animationWake`, so Kitty
  graphics animation does not get its own timer. This change does not
  address it.
- Merge note: if upstream changes `Thread.zig` timers again, keep
  `wantsDrawTimer` and `noteShaderFrame`, or move them onto the upstream
  animation timer. Keep the `shaderSettling()` term in `animationWake`.
- Upstreamable: maybe.

### 11) Keep compiled link regexes across a config reload

- Commit: `8b1170a0c` (config: keep compiled link regexes when a reload leaves links alone)
- Files: `src/Surface.zig`, `src/renderer/generic.zig`, `src/renderer/link.zig`,
  `src/renderer/message.zig`
- Each config reload compiled the link regexes two times for each surface.
  `Surface.DerivedConfig` compiled them, and the renderer `DerivedConfig` in
  the change-config message compiled them again. Both ran on the thread that
  changed the config. In term-mesh, that thread is the main thread.
- The default URL regex is large. A dark/light switch does not change links,
  but it is a full reload. A sample of four switches with seven terminals
  showed 85% of `ghostty_app_update_config` in `onig_compile`.
- `Surface.updateConfig` now calls `DerivedConfig.initReusing`. When the link
  patterns are the same and in the same order, the previous regexes move to
  the new config. The previous config gives them up only after the new config
  is complete.
- `Message.initChangeConfig` now calls `DerivedConfig.initDeferLinks`, which
  copies the link config and does not compile it. The renderer thread's
  `changeConfig` calls `link.Set.fromConfigReusing` before it changes other
  state. It keeps its own regexes when the patterns are the same, and it
  compiles new ones on the renderer thread when they are not.
- A regex stays with its owner. No regex moves to a different thread.
- Measured in a tagged Debug app with seven terminals, six switches for each
  run, as the longest main-thread wait after each switch. Median: 351 ms and
  363 ms before the change, 124 ms and 129 ms after it.
- Tests: `fromConfigReusing keeps the compiled regexes while the patterns match`
  (renderer/link.zig) and `Surface: a config reload with the same links keeps
  their compiled regexes` (Surface.zig).
- Merge note: if upstream changes `Surface.DerivedConfig.init` or the renderer
  `DerivedConfig.init`, keep the `source` field on each link and the reuse
  paths. A test `DerivedConfig.Link` literal needs `.source`.
- Upstreamable: yes. Upstream compiles the regexes on each reload in the same
  way.

## ghostty-org sync

manaflow-ai stopped full syncs after 2026-07-22. The fork keeps the cmux
patches and merges `ghostty-org/main` in dated stages.

| Stage | ghostty-org commit | Zig | Fork merge |
|---|---|---|---|
| 1 | `d4d8f62262` (2026-08-31) | 0.16 | `69d58eec8` + fixes |
| 2 | `b58ef1d678` (2026-10-20, before #14519) | 0.16 | `e29bd7968` |
| 3 | `cf5519b22f` (2026-11-08) | 0.17 | `2b65b2e243` |
| 4 | `d4cf6ec225` (2026-11-16) | 0.17.1 | `f274207bd` |
| 5 | `19da8d4c75` (2026-11-26) | 0.17.1 | `3c9f85e09` |
| 6 | `67dd25c5bd` (2026-12-08) | 0.17.1 | `241d5f3ed` |

Stage 1 resolution rules. Use the same rules in later stages.

- Renderer (`src/renderer/generic.zig`, `src/renderer/Thread.zig`): keep the
  cmux swap chain, lease and frame-generation lifecycle. term-mesh calls
  `ghostty_surface_set_renderer_realized` and `rebuild_renderer` on it.
  Apply upstream renderer commits one at a time on top of it.
  Stage 1 leaves out #14017 (GPU release for hidden surfaces), #14035 and
  #14068 (display link parking), and the `Thread.zig` half of the kitty
  animation driver (`aee7bf3475`). Kitty image animation does not advance.
- Kitty graphics (`src/terminal/kitty/graphics_{storage,image,exec}.zig`):
  use the upstream files. The cmux image and placement count limits are
  removed. `executeTracked` is ported for replay tracking.
  `ghostty_surface_restore_kitty_replay` always returns false. term-mesh does
  not call it.
- libghostty-vt C API (`src/terminal/c/terminal.zig`,
  `include/ghostty/vt/terminal.h`): use the upstream files. Only
  `ghostty_terminal_vt_stream_is_ground` is kept from cmux.
  `GHOSTTY_OSC_COMMAND_PROGRAM_STATUS` moves to 27.
- OSC 99: the upstream parser returns raw chunks.
  `src/terminal/osc/parsers/kitty_notification.zig` joins them in
  `stream.zig` and emits `show_desktop_notification`.
- Sentry: use the upstream environ snapshot. The cmux pre-spawn cache
  directory code is removed.
- `Surface.occlusionCallback`: dedupe only the mode 2033 report. The cmux
  renderer publish stays unconditional.
- Formatter: the cmux cursor restore runs after the screen formatter, and
  only in origin mode without pending wrap.
- `src/config/url.zig`: keep the cmux trailing spaces at end of line.
- Clipboard: the embedder API is MIME-aware. `Sources/GhosttyApp.swift`
  serves `text/plain` only and approves read confirmations without a dialog.

Known gap: term-mesh opens `GHOSTTY_ACTION_OPEN_URL_KIND_OSC8` links with its
own opener. Upstream blocks the generic opener for OSC 8 links. This gap
existed before stage 1.

Test reference for stage 1: `zig build test -Demit-macos-app=false` gives
4122 passed, 23 skipped, 1 failed. The failed test
(`OpenGL acknowledges only after successful present and GPU completion`)
also fails on the fork before the merge.

Stage 2 adds these rules:

- Display link: the cmux renderer uses the upstream
  `src/renderer/DisplayLink.zig` (#14691). Start, stop and display changes
  run on the main thread, because a CVDisplayLink stop on the render thread
  can deadlock against CoreVideo's own reconfiguration on display sleep and
  wake. The link is created lazily and bound to the surface's initial
  display. `Surface.deinit` closes it before the renderer thread is freed,
  also when it skips the GPU teardown. This also fixes a stage 1 leak of the
  eagerly created per-display link.
- Renderer: stage 2 leaves out #14446 (shared render device), the OpenGL and
  EGL rework, and the upstream RenderState overscan. cmux keeps its own
  pixel-scroll overscan in `src/terminal/render.zig`, so the libghostty-vt
  render API (`src/terminal/c/render.zig`, `vt/render.h`) stays at stage 1.
  The wide-char selection fix #14651 depends on that overscan and is left
  out.
- OSC 7501 program status: use the upstream parser and stream wiring. The
  cmux `GHOSTTY_ACTION_PROGRAM_STATUS` app action stays.
- DECSCUSR defaults: use upstream `Terminal.setCursorStyle`. The cmux
  handler keeps only its cursor activity counter.
- Formatter: upstream steps over gaps with CUF and erases background-only
  cells with ECH. The cmux blank-cell tests now check the replayed cells.
- `src/os/open.zig`: keep the cmux `drainStderr`, which also reaps the child.

Test reference for stage 2: `zig build test -Demit-macos-app=false` gives
4312 passed, 30 skipped, 1 failed (the same OpenGL test).
`zig build test-lib-vt` passes.

Stage 3 adds these rules:

- Zig 0.17: `@hasDecl` only finds `pub` declarations. A check against a
  private declaration is false without a compile error. cmux tests that
  chose between a fix and the pre-fix path with `@hasDecl` now call the
  fix directly, and test mocks that stand in for renderer types declare
  their methods `pub`. Keep every declaration that a `@hasDecl` checks
  `pub`.
- Zig 0.17 also removes `**` array repetition (use `@splat`) and
  `@cImport`. C headers come from build modules: `ghostty-h` for
  `include/ghostty.h`, and `pty-c` for `sys/ioctl.h` and `sys/sysctl.h`
  in `src/termio/Exec.zig`.
- `include/ghostty.h` is `assume_nonnull` upstream. Every pointer in a
  cmux declaration is non-null unless it is marked `GHOSTTY_NULLABLE`.
- Action enum: upstream added `GHOSTTY_ACTION_SET_WINDOW_THEME`, so the
  cmux actions move again. The ABI test now checks that the cmux actions
  are last, not their numbers.
- Render state: the upstream Kitty image placements read rows through
  `RenderState.rowDataRange` and `viewportY`. cmux implements both for its
  own overscan layout: the top band, the viewport, then the bottom rows.
- libghostty-vt render API (`src/terminal/c/render.zig`, `vt/render.h`):
  use the upstream files again. The stage 1 copy only added one cmux test,
  which is kept. The C overscan option and data map to the cmux fields
  through `RenderState.setOverscanRequest` and `overscanCaptured`.
- `src/Surface.zig` exec path: use the upstream env ownership fix
  inside the cmux manual-IO branch.

- Wide-char selection #14651: ported after stage 3 (fork `4a79b29f28`).
  The cmux render state loops over every `row_data` entry, so the change
  applies without the upstream overscan range.

Test reference for stage 3: `zig build test -Demit-macos-app=false` gives
4557 passed, 31 skipped, 1 failed (the same OpenGL test).
`zig build test-lib-vt` passes. The macOS app test step
(`xcodebuild test -scheme Ghostty`) also fails
`KeyboardLayoutTests.characterAppliesModifiers` when the active input
source is Korean 2-Set, because Shift does not change that layout's key A.

Stage 4 adds these rules:

- `build.zig`: upstream adds the test dependencies inside the loop that
  builds the normal and the valgrind test executables. The cmux Metal
  link for Darwin test executables is in that loop too.
- `src/termio/stream_handler.zig`: upstream logs VT action errors in
  `vtFailed`. The cmux `vt()` calls `failKittyReplayIfTracking` before it.
- `src/quirks_memset.zig`: upstream does not export `memset` on Darwin.
  Before stage 4, `ghostty-internal.a` exported a strong `_memset`, and
  the term-mesh app used it in place of the libSystem `memset`.
- `copy-on-select` defaults to `primary` on macOS. term-mesh writes
  `GHOSTTY_CLIPBOARD_SELECTION` to its private selection pasteboard, so
  the general pasteboard does not change when you select text.

Test reference for stage 4: `zig build test -Demit-macos-app=false` gives
4569 passed, 32 skipped, 1 failed (the same OpenGL test).
`zig build test-lib-vt` passes.

Stage 5 adds these rules:

- `src/Surface.zig` mouse mods: upstream `805b44a11` and `f07c80a7c` fix
  the same bug as the cmux binding-mods comparison. Use the upstream code.
- `src/font/shaper/run.zig`: keep the cmux bidi run iterator. Upstream's
  trimming (`5749a0f67`, `7f8b1c956`, `6874ea6dd`) moved the row end into
  `RunIterator.init`; the cmux iterator uses that `max` and no longer
  computes its own in `resolveRowLayout`. The skin tone rule from
  `7a1dbc215` is in `presentationForCell`; the fallback retry merged as is.
- `src/font/shaper/coretext.zig`: keep the cmux tests and add upstream's
  grid replacement test. `testGridWithFont` also maps the cmux `arabic` and
  `julia_mono` test fonts.
- `src/config/url.zig`: keep the cmux path branches. From `ff61ef60d`,
  a path no longer ends in `;`, `!` or `?`, keeps the dots of a final `.`
  or `..` segment, and does not continue across a space after `:`, `;`,
  `!` or `?`. `no_trailing_colon` stays separate. The cmux exception that
  lets a path end in `.` or `,` at the end of a line stays, so upstream's
  cases that end a line with a period (`See /etc/hosts.`) run mid-line
  here. At the end of a line the fork still matches `/etc/hosts.`.

Test reference for stage 5: `zig build test -Demit-macos-app=false` gives
4605 passed, 32 skipped, 1 failed (the same OpenGL test). The step also
runs `xcodebuild test -scheme Ghostty`, which fails
`KeyboardLayoutTests.characterAppliesModifiers` with the Korean 2-Set
input source, as in stage 3. `zig build test-lib-vt` passes.

Stage 6 adds these rules:

- `src/datastruct/blocking_queue.zig`: upstream `a69f4562bc` makes a
  `.forever` push wait until there is room, so a wakeup without room no
  longer ends it. That stops the cmux `wakeWaiters` from releasing a
  producer during surface teardown (item 5), and the merge has no text
  conflict here. The queue now counts `wakeWaiters` calls in
  `wake_generation`. A `.forever` push keeps waiting while the queue is
  full and the count is unchanged, and returns 0 when it changed. The
  cmux `termio/mailbox.zig` keeps its check for a failed forever push.
- `src/App.zig`: use the upstream surface ID in `surface_message`
  (`f842791021`) and free left-over messages in `deinit`. Upstream removed
  the app messages it no longer sends. The fork keeps `open_config` (the
  bounded drain tests queue it) and `redraw_surface` (the cmux renderer
  sends it), and drops `close`, `quit` and `new_window`, which nothing
  sends. The cmux bounded `drainMailbox` stays. The shared render device
  stays out, as in stage 2.
- `src/Surface.zig`: upstream added a private `clearSelection` that needs
  the renderer mutex held. It is `clearSelectionLocked` here, because the
  cmux `pub fn clearSelection` takes the lock itself and is called from
  `src/apprt/embedded.zig`. The scroll path keeps the cmux copy-mode
  check.
- `src/termio/Termio.zig`: keep the cmux `clearScreen`, which calls
  `Terminal.clearScreen`. That already erases the scrollback after the
  screen (`431f5fea06`), the same fix as upstream `b3210e27a3`.
- `src/renderer/OpenGL.zig`, `src/renderer/opengl/Frame.zig`: keep the
  cmux files. The upstream DMABUF export and CPU readback work is part of
  the OpenGL rework that stage 2 left out.
- `src/apprt/embedded.zig`: keep the cmux IO mode and action lifetime
  declarations and add the upstream `validateWorkingDirectory`.

Test reference for stage 6: `zig build test -Demit-macos-app=false` gives
4732 passed, 33 skipped, 1 failed (the same OpenGL test).
`zig build test-lib-vt` passes. The cmux tmux `active_window` test in
`src/termio/stream_handler.zig` now gives its surface mailbox a real
surface, because the mailbox reads the surface ID on every push.

## Merge conflict notes

These files change frequently upstream; be careful when rebasing the fork:

- `src/terminal/osc/parsers.zig`
  - Upstream uses `std.testing.refAllDecls(@This())` in `test {}`.
  - Ensure `iterm2` import stays, and keep `kitty_notification` import added by us.

- `src/terminal/osc.zig`
  - OSC dispatch logic moves often. Re-check the integration points for the OSC 99 parser.

- `src/termio/Exec.zig`
  - Take the upstream teardown implementation. Then apply the shorter
    `KillTimeouts` defaults from item 4 again.

- `src/termio/stream_handler.zig`
  - Keep the fork `tearing_down` checks next to the upstream
    `kitty_replay_tracking` checks in `surfaceMessageWriter` and
    `messageWriter`. They are separate conditions.
  - Use the upstream `discardSurfaceMessage`. It also frees `program_status`.
  - For a dropped termio message, call `termio.mailbox.discard` in both
    branches. Upstream `discardTermioMessage` frees only `write_alloc` and
    leaks `change_config`, so the fork removes it.

- `src/Surface.zig`
  - In `deinit`, set `tearing_down` and call `wakeWaiters` before the upstream
    renderer stop and `requestProcessTermination` calls.

If you resolve a conflict, update this doc with what changed.
