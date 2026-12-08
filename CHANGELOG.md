# Changelog

All notable changes to term-mesh are documented here.

## [Unreleased]

## [0.315.0] - 2026-12-08

### Added

- Settings › App has an Update Channel picker with Stable and Preview. Preview installs builds of the next version from the `term-mesh@preview` cask and replaces the stable app at once. Moving back to Stable waits, with preview updates paused, until a stable release reaches the installed preview version, so an older build is never installed over a newer one. When the other channel has no published build, the app stays as it is, and when its install fails, the previous app is installed again.

### Fixed

- A pane you type in keeps its size while another Mac shows it and sits idle. Before, the pane shrank to the idle viewer's width after you visited another workspace and came back, or after the viewer's connection dropped and returned. A viewer that was used last keeps the size across its own reconnect, and a different viewer does not inherit it. This applies to panes hosted by the term-mesh app on a Mac; the reconnect part needs this version on the viewer Mac too.
- The label on a pane shrunk for a viewer says why: `Sized for <viewer>` when that viewer was used last, `Sized to fit <viewer>` when neither window has been used, and `Smallest viewer rule` when the Shared terminal size setting holds it. The last one can no longer be clicked, because the click did nothing.
- The Trail cursor effect no longer flashes a block over each character you type. It draws only when the cursor jumps farther than one and a half cursor heights, and the tail slides toward the cursor. Warp, Sweep and Tail draw their trail in the cursor color; before, a `#333333` cursor left an almost black trail.
- After an update relaunched the app, a later update takes its lock again, so two updates cannot run at once.

## [0.314.0] - 2026-12-08

### Added

- The ⌘P switcher has five styles under Settings › App › Switcher Style. The default, Preview, lists workspaces and their panes and shows a colored map of the selected workspace's terminal panes, the last lines of the selected pane's output, and its folder, branch and ports. Click a cell in the map to switch to that pane. Layout map shows one card per workspace with its splits, Tree nests panes under their workspace, Host scopes adds host tabs, and Classic list keeps the old flat list. Any style can group by workspace or by host when more than one host is present.

### Changed

- Relay panes use less CPU on heavy output. The Mac app scans plain text faster when it places the color reset for remote output: a 150 MB colored log took about 18% less app CPU. A Linux or Mac host daemon now copies plain text through its terminal query filter in one step: on a Linux server the filter took about 80% less time on plain logs and about 43% less on colored logs.

### Fixed

- Zooming a remote pane in a mirrored workspace sends the pane's new size to the host once, when the slide ends. Before, the host resized the terminal several times during each slide and the remote program redrew each time.

## [0.313.0] - 2026-12-07

### Added

- Files can be copied between panes on any host. Drop a Finder file on a remote pane to save it into that pane's folder and paste its new path; before, only the Mac path was pasted. The pane menu has Send File to This Pane…, Copy Selected Path and, on remote panes, Get File from This Pane…. A copied path pasted into a pane on another host copies the file there first. `tm-agent file send` and `tm-agent file get` do the same from a shell. An existing file is never overwritten: the copy is saved as `name-1.ext`.

### Changed

- `claude` in a term-mesh pane now starts Claude Code directly. term-mesh hooks come from a Claude Code plugin in the app instead of a wrapper script, so hooks in your own `~/.claude/settings.json` keep running. The hooks need Claude Code 2.1.280 or later.
- The remote checkpoint and incoming-changes flow is removed, with the Changes Inspector, Checkpoint Now (⌃⌘K), Toggle Changes Inspector (⌃⌘I) and the Diagnostics History section. Closing a temporary remote pane no longer stops at a "Remote work has not been collected" sheet. The Remote Work section in the sidebar stays.

### Fixed

- A workspace dragged from the sidebar onto another term-mesh window moves into that window. Before, nothing happened. When it is dragged over another window's sidebar, the insertion line shows where it will land, and it lands there.
- The Diagnostics window no longer shows a failed host as healthy because one of its relay panes is attached. A daemon shows a problem when its peer socket does not accept connections, and relay panes are matched to a host by their full endpoint, so `root@box` and `alice@box` are separate.
- A Claude pane started through a script that execs into Claude is recognized as Claude, so Chat in the mobile viewer opens instead of failing with `session_unavailable`.
- `tm-agent gc` finds agent checkouts under the roots in `~/.term-mesh/gc.json`, and no longer blocks a checkout whose commits are kept by a tag or a remote branch. `--deep` also offers the Cargo `target` of primary repositories, but keeps one that a running build, a recent build, or an active session or task uses.

## [0.312.0] - 2026-12-06

### Added

- A remote pane in a relay window has a Ports button in its title bar. It lists the TCP ports that programs in the pane listen on. Forward locally… opens an SSH forward on this Mac, and Open HTTP or Open HTTPS opens it in the browser. A forward shows as ready only after both the local listener and the connection to the host's listener are confirmed. The pane must be hosted by the term-mesh app on a Mac running this version. The host's Docker-published ports are listed under Host Ports in the window sidebar, where they can be copied but not forwarded.
- A Mac host can let viewers share a pane's listening port on the tailnet through Tailscale Serve. Turn on Allow Tailnet port sharing on the host. The viewer confirms each share in the Ports menu and can revoke it there. Serve entries that term-mesh did not create are kept.

### Changed

- term-mesh no longer installs `/release` into `~/.claude/commands`. It releases term-mesh itself and works from the term-mesh repository, and the global copy hid the `/release` command of every other project. Copies installed by earlier versions are removed. Codex keeps `/release`.

### Fixed

- After you split a pane in a mirrored workspace or relay window, the new pane takes focus, also when you split twice in a row. Before, focus went back to the pane you split from.
- The Background tab now ends a Claude background job that was killed, or whose session exited, before Claude delivered its notification. Before, the job stayed running. A prompt typed while Claude is busy does not end a job, even when it quotes the job's notification.
- A host row in the sidebar no longer stays "Connection failed" after its tunnel and panes have come back. term-mesh reads the host's workspace list again on the open tunnel, with the same backoff as automatic reconnect.

## [0.311.0] - 2026-12-05

### Fixed

- Attaching to a named workspace on a peer daemon no longer fails with "Attach Failed: surface not found" after the workspace sat unattended for a minute. The daemon now keeps the last pane of a workspace, including when several abandoned panes are reclaimed at once.
- A remote pane whose host daemon restarted now notices it. The pane reattaches to the restarted shell from the start, or ends at once with a "restarted — the shell ended" banner when that shell is gone, instead of retrying.
- Reconnect reattaches a remote pane only to its own surface. Before, it could attach to a different shell that had the same title.
- The sweep and tail cursor effects no longer leave a hollow box around the cursor after the animation ends, and the prompt line on the last row is no longer clipped.

## [0.310.0] - 2026-12-04

### Fixed

- After a split with a shortcut, keyboard input goes to the new pane. Before, the new pane sometimes showed as selected while no pane took the keys.

## [0.309.0] - 2026-12-04

### Added

- The Background tab lists the background jobs of cursor-agent and agy sessions in a pane. Each job shows its own logo and opens its log.
- The Background tab lists the background jobs of codex, cursor-agent and agy sessions in remote panes.
  - A Mac host sends the jobs of all three. A Linux host sends codex jobs.
  - The host needs this version. On an older host the tab shows no jobs for its panes, and it shows them once the host is upgraded and the pane reconnects.

### Changed

- The Background tab groups jobs by session. A session with something running opens, an idle one folds to its header, and ended jobs fold below the running ones. Opening the tab from a task card selects that agent's first running job once.

### Fixed

- With a cursor effect on, a pane that is not focused no longer keeps the effect's trail on screen after its cursor moves.

## [0.308.0] - 2026-12-04

### Added

- Cursor Jump Between Panes in Settings › Terminal › Cursor has five more styles: Comet, Elastic, Sparks, Card Edge and Card Relay. Card Edge lights up the new pane's card, and Card Relay runs light from the old card across to the new one; when a pane has no card around it they fall back to a style that needs none.

### Fixed

- A remote viewer of a terminal pane hosted by a Mac now sees that pane's Claude background jobs and their logs in the Background tab. Until now only panes on a Linux host showed them. The Mac that hosts the pane needs this version; the viewer does not.

## [0.307.0] - 2026-12-03

### Added

- Settings › Peer › Shared terminal size picks how a terminal open in several windows sizes itself. Most recent viewer, the default and the behaviour so far, gives the terminal the size of the window that was last focused or typed in. Smallest viewer keeps it at the smallest attached window's size, so full-screen programs such as vim fit in every window; larger windows show empty margin. Smallest viewer needs a host on this version or later; older hosts ignore it.
- The review board's Background tab now lists the Claude background jobs of a Claude started in a remote terminal pane, including a pane of a mirrored workspace, and shows a job's log through that pane's connection.

### Changed

- Cursor Jump Between Panes in Settings › Terminal › Cursor is off by default, like Cursor Effect. A style you already picked stays as it is.

### Fixed

- The Background tab no longer keeps a Claude background job running after it finished while Claude was in the middle of a turn, or when the job's end was reported before its launch.
- With many remote Background tab requests in flight at once, an answer could be lost and its request waited until it timed out. Every answer now reaches its request.

## [0.306.0] - 2026-12-03

### Added

- Settings › Terminal › Cursor has a Cursor Effect option. Trail and Pulse are term-mesh's own; Warp, Sweep, Tail, Ripple, Ripple Rectangle, Sonic Boom and Rectangle Boom come from [sahaj-b/cursor-shaders](https://github.com/sahaj-b/cursor-shaders) (MIT). The last four play when the cursor changes shape, for example between block and bar in vim. An effect redraws the focused pane every frame, so it is off by default.
- When focus moves to another pane, the cursor travels from the old pane's cursor to the new one. With the Pulse, Ripple, Ripple Rectangle, Sonic Boom or Rectangle Boom cursor effect, a ring or rectangle also bursts where it lands. Settings › Terminal › Cursor › Cursor Jump Between Panes picks Trail, Lightning, Light Beam or Rainbow, or turns it off. It does not play with Reduce Motion on, or when switching tabs inside one pane.

### Changed

- Pane Transition Duration in Settings › Terminal defaults to 150 ms, so a split or zoom slide finishes sooner. Before, it was 320 ms. A duration you already chose stays as it is.

### Fixed

- In a team, a worker that a task was reassigned away from can no longer close that task. `tm-agent task done` from the old assignee is refused with a nonzero exit, and its result file is not written.
- A late report from an earlier attempt of the same task no longer completes the current attempt. Native and pipe agent turns are matched against the attempt they were dispatched for.

## [0.305.0] - 2026-12-03

### Added

- Dragging a pane tab outside every term-mesh window and letting go opens it in a new window. A tab with other tabs beside it moves alone and keeps its scrollback. The only tab of a workspace takes the workspace with it. The only tab of a window's only workspace stays where it is. A relay viewer tab stays, and the new window gets one more viewer of the same remote pane. A tab of a remote (mirror) workspace is refused. Before, letting go on the desktop or in Finder created a "Bonsplit Tab Transfer" file.
- Sidebar rows can be dragged out the same way. A workspace row dropped outside every window moves that workspace into a new window, unless it is the window's only workspace. A remote pane row opens one more viewer in a new window.
- While you drag a tab or a sidebar row, the drag image is a card with the pane's title and its latest screen lines. Outside every window the card says what the drop will do: Open in New Window, Can't Move a Window's Last Workspace, or Can't Open in a New Window.
- The Review Board's Background tab also lists the background jobs of Claude and codex sessions started by hand in ordinary terminal panes, not only those of team agents. A job ends as done or failed when the session reports it, stopped when the session exits with it, and lost when it can no longer be accounted for.

### Fixed

- Clicking Update for a Homebrew install now quits term-mesh and installs the new version. Before, if term-mesh had to clean up worktrees or stop agents on other machines before quitting, it never quit: the click seemed to do nothing, and the updater opened the old version again.
- A relay viewer keeps your font size when the host's terminal is larger than its pane. In 0.303.0 the viewer shrank its font, down to 6 pt, until the host's terminal fit. Full-screen programs such as vim can again look scrambled on a viewer that did not type last.
- A `claude` or `codex` typed into a pane runs term-mesh's own wrapper again, because the app's `bin` directory now comes first on `PATH`. Before, a copy in `~/.local/bin` or Homebrew ran instead: Claude ran without term-mesh's status and notifications, and codex ran on the shared app-server daemon.

Thanks to @JINWOO-J for these changes.

## [0.304.0] - 2026-12-02

### Added

- The Review Board has a Background tab that lists the background shells and subagents each team agent's Claude CLI is running, with running and failed counts. A task card shows its agent's counts, and clicking them opens the tab filtered to that agent. Selecting a running shell shows its log as it grows.

Thanks to @JINWOO-J for these changes.

## [0.303.0] - 2026-12-02

### Added

- A pane row under a remote workspace in the sidebar shows an attach button on hover and has an Open Pane in Current Workspace context menu item. Either one opens that pane beside the focused pane of the selected local workspace, without opening the remote workspace first. A hovered pane row is highlighted.
- Dragging a remote pane row shows a small copy of the pane with its title, host, and last screen lines.
- Holding a pane drag over a workspace row in the sidebar for half a second opens that workspace, so the pane can be dropped into its splits.
- Settings › Terminal › Focus has two switches, Bold Focused Pane Title and Light Focused Pane Top Edge, that make the focused pane easier to find. Both are off by default.
- Nodes in Diagnostics › Topology can be dragged, and Reset Layout puts them back. Edge labels no longer sit under the nodes, and hovering a node shows its full title.

### Fixed

- A relay viewer that is not the one that typed last no longer shows full-screen programs such as vim as scrambled text. The viewer shrinks its font so the host's terminal size fits, down to 6 pt, and returns to your font when it fits again. The host needs this version.
- Diagnostics › Topology no longer marks a relay pane that was never opened as a problem. It shows NOT OPENED with an Open Pane button.
- Updating through Homebrew runs one upgrade at a time. Before, several upgrades could run at once and leave `/Applications/term-mesh.app` empty, and the relaunch could start an old build. The app now relaunches only a complete bundle.

Thanks to @JINWOO-J for these changes.

## [0.302.0] - 2026-12-02

### Added

- Diagnostics › Topology shows the version of the app, the daemon, and each peer host, and marks a process that runs a different version than this app with VERSION DIFFERS. A Remote pane stops updating recording also records the host's version.

### Fixed

- Settings stays in front when you change a terminal setting such as font size or font smoothing. Before, the main window came in front after each change, so Settings looked closed.
- A relay tab for a pane served by a Mac app host shows the Claude or Codex logo, as a tab for a pane on a Linux daemon host already did. The Mac that serves the pane needs this version.
- A click or scroll on a remote pane lands on the cell under the pointer. Since the window padding grew past half a cell, each one landed one column to the left. While the remote pane is resizing and has no cell size, a click, drag, or scroll is dropped instead of landing on another cell.
- Replies a viewer's terminal sends on its own, such as its version or a kitty graphics answer, no longer reach a remote pane as Escape keys and typed text. Claude Code in that pane cleared its input on the second Escape.
- Diagnostics › Topology scrolls as one page. Connection tables show all their rows, columns with many surfaces no longer overlap, and with scroll bars always shown the last connection row is no longer cut off.
- A window opened with the `window.create` socket command no longer takes focus from the current window when its first terminal appears.
- A window selected with `window.focus` stays selected. The menu's next redraw moved the selection back to the key window, so a shortcut sent next went to the other window.
- Switching a remote Project leader's participation mode back to the previous one right after a change now reaches the leader. Before, the leader kept the newer mode until a later sync.

Thanks to @JINWOO-J for these changes.

## [0.301.0] - 2026-12-01

### Added

- `tm-agent daemon surface-memory` shows what each peer PTY surface holds in memory: scrollback rows, the screen model's resident and compressed bytes, and the replay buffer. `--json` prints the raw `peer.surface_memory` result.

### Changed

- The daemon's screen model for peer PTY surfaces now runs on libghostty-vt, the engine the Mac client renders with, instead of the `vt100` crate. A client that attaches or recovers from dropped output gets a snapshot that also carries the scroll region, custom tab stops and the mouse modes `vt100` did not track. Set `TERMMESH_PEER_SCREEN_ENGINE=vt100` and restart the daemon to go back to the previous engine; the daemon refuses to start on any other value.
- An idle surface holds less memory: its scrollback is compressed once it has had no output for 250 ms. In a test with 8 surfaces that had each printed 20,000 lines, the daemon held 39.7 MB against 92.0 MB with `vt100`.
- The daemon spends less CPU on a burst of output. In a test where 4 surfaces each printed 150,000 lines at once, it used 1.1 s of CPU against 2.5 s with `vt100`.

### Fixed

- A snapshot sent to a viewer that was left on the alternate screen, or in origin mode with a scroll region set, now brings that viewer back to the full primary screen. Before, stale rows could stay above the repainted area.
- On a Linux host, a pane's shell no longer inherits the PTY of another pane that opened at the same moment. A shell that inherited one kept that PTY allocated after its pane closed, until the shell exited.
- On a Linux host, a daemon that shuts down no longer risks removing a control socket that another daemon has since created at the same path. Linux reuses inode numbers, so the old daemon could take the new socket for its own.
- On Linux, `tm-agent gc` no longer risks taking a worktree directory that was deleted and created again after planning for the one it planned to remove. It now compares the directory's creation time as well as its inode number.
- A viewer attached to a pane now gets the last output a process wrote before it exited. The daemon could notice the exit first and end the stream before those bytes were read.
- A viewer attached to a pane whose process exited is now told so within about 2 seconds, even when a background process the shell started keeps writing to the pane. Before, the stream never ended.
- The Linux daemon holds less memory under sustained output. In a test where 8 surfaces kept printing for an hour, it held 378 MB against 473 MB before.

Thanks to @JINWOO-J for these changes.

## [0.300.0] - 2026-12-01

### Added

- Diagnostics › Investigate can record three more symptoms: Remote pane stops updating (Relay Connection), Blank pane or render stall (Surface & Render), and Resource usage grows (Process & Resource). Each card has Start, Stop, Preview, Export, and Delete like Input & Focus, and stops after 10 minutes or 8 MiB. While recording it samples counters once a second: for relays, bytes and chunks received, delivered, and dropped, connection state, and whether the relay ends at a daemon or an app; for terminals, whether a new frame landed, renderer state, blank-pane recovery, and a renderer check when output stays unpainted for 3 seconds; for processes, the app's and daemon's memory, CPU time, threads, and open files, plus peer host load. Traces hold counts and states only, never typed text, paths, host names, or titles, and are not attached to bug reports.

### Fixed

- The Diagnostics window shows Korean labels on a Korean system. Most labels had no Korean entry, and several that had one were drawn without looking it up. Finding summaries, evidence details, topology node text, and the Connections table are still in English.
- A remote workspace open in another window no longer pushes the sidebar past its card when that window's title is long. The status label now truncates, so rows keep their padding and rounded corners and host rows still show Offline.

Thanks to @JINWOO-J for these changes.

## [0.299.0] - 2026-11-30

### Changed

- Diagnostics opens with ⌃⌥⌘D. The old shortcut, ⌃⌘D, is also macOS's Look Up shortcut and can be taken system-wide, so on some Macs pressing it did nothing.
- The browser omnibar now edits with TextKit 1. Clicks and drags inside a focused omnibar go to its text editor rather than through the field, so they no longer reach the TextKit 2 selection tracking behind the omnibar hang fixed in 0.298.0. While a drag is in progress the omnibar's inline completion no longer rewrites the address under the selection.
- The checkpoint diff summary in the Changes Inspector and the release notes shown before an update are no longer drag-selectable, because dragging across a long text re-reads all of it on every mouse move. The diff summary has a Copy Diff Summary button, and the release notes link to GitHub.
- `browser wait` and `browser download wait` accept timeouts up to 10 minutes; a longer timeout is cut to 10 minutes.

### Fixed

- The app keeps taking clicks and keys while `browser wait` or `browser download wait` is pending. Both waits used to hold every input event until they finished, so a 15-second wait froze the window for 15 seconds.
- Diagnostics › Topology no longer shows a remote Project's leader as healthy when its leader process has exited. The row now reads Leader inactive, and a leader whose process state was not measured is shown as unknown.
- The address confirmation shown before opening an untrusted link stays responsive when the link is very long.

Thanks to @JINWOO-J for these changes.

## [0.298.0] - 2026-11-30

### Added

- A Diagnostics window (View › Diagnostics…, ⌃⌘D) shows the app's health in five sections. Overview states a problem only when current evidence supports it. Live shows relay pane traffic, drops, output latency and the remote-work log. Topology shows hosts, workspaces and surfaces with each host's load, memory and network rate, next to the relay connection tables. History shows the selected workspace's checkpoints and incoming changes. Investigate holds opt-in recordings.
- Investigate › Input & Focus records the shape of input and focus events to diagnose Korean text that separates after an input source switch. It is off by default, stops after 10 minutes or 8 MiB, and never records typed text, keys, clipboard data, terminal output or commands.
- Topology marks a saved host profile with no relay in this app as SAVED ONLY, and only a relay this app owns as LIVE RELAY.

### Changed

- The Activity window is gone. Its log is in Diagnostics › Live, its connections in Topology and its remote work in History, and every button that opened Activity opens the matching section. Copied log lines now hide home paths and host names.
- Side-by-side pane slides run at the display's refresh rate. On a 120 Hz display they ran at about half rate, because each frame re-laid out the whole tab bar.
- Resizing a window, or changing any setting, no longer re-evaluates the whole window. Settings whose key contains a period made every UserDefaults write look like a change to them.

### Fixed

- Clicking a browser omnibar that already has focus no longer pins the main thread at 100% CPU. A click there now keeps the current selection; mouse caret placement and drag selection inside the omnibar are disabled.

Thanks to @JINWOO-J for these changes.

## [0.297.0] - 2026-11-29

### Changed

- Settings › Terminal now groups font, themes, cursor, history, pane focus, layout and motion controls in one section. Pane spacing, padding, divider, inactive-pane dimming and transition controls no longer appear under a separate Workspace section.
- Terminal values now say whether they come from the Ghostty config, automatic behavior or an app override. Scrollback is shown as per-terminal MB or Unlimited, and smoothing and transition controls use clearer labels and only show their detail control when enabled.
- Terminal settings search now includes pane layout and motion terms, including Transition Speed.

Thanks to @JINWOO-J for these changes.

## [0.296.3]

### Fixed

- Restore the selected terminal responder after a terminal theme change reloads Ghostty configuration.
- Skip redundant terminal backing-layer state updates during pane resize when pixel geometry and scale are unchanged.

## [0.296.2]

### Changed

- Keep relay worker-proof lifecycle validation deterministic while preserving the real leader path.
- Natural split landing keeps terminal content stable during the slide.
- Remove close survivor landing motion so a closing pane commits directly to final geometry.
- Apply Pane Transition Animation settings consistently to close behavior.
- Set the default pane card gap to 6 pt for new installs and Settings reset.

## [0.296.1]

- Keep durable peer relay sessions alive across viewer detach and support empty remote sessions.
- Improve foreground terminal application icons and update latency.
- Fix Light mode pane resize chrome and remote agent tab presentation.
- Add payload-free relay output latency telemetry.
- A terminal tab shows an icon for the program running in that pane, and the terminal icon again once it exits. Claude and Codex show their logos; Kiro, Gemini, OpenCode, Neovim and Vim, tmux, Zellij, Lazygit, K9s, btop and htop, Python and Node show a matching symbol. The tab changes within about half a second. A pane shown from another Mac shows the icon for what runs on that Mac, when that Mac runs this version too.
- With Pane Transition Animation on, splitting a pane in a workspace mirrored from another Mac glows only the new pane. Before, several panes of the mirror glowed at once, because the mirror rebuilds its whole layout after each change on the host.

## [0.296.0] - 2026-11-26

### Changed

- Pane Transition Animation in Settings › Terminal is on by default. If you already turned it on or off, your choice is kept.

### Fixed

- Cursor Style in Settings › Terminal now shows at the shell prompt. Before, Ghostty's shell integration set a bar cursor at every prompt, so Block and Underline only appeared while a command ran. Choosing a style turns off that part of shell integration and keeps its other features; Default (from config) leaves it as before. Panes opened after the change use it.
- With Pane Transition Animation on, only the pane that glows after a split, close or zoom is outlined. The faint unread-notification rings on the other panes hide until the glow ends and then come back.
- Switching between light and dark now changes relay panes too. Before, a pane shown from another Mac kept that Mac's background and text colors. Areas a full-screen program painted in its own colors change when the program redraws.

## [0.295.0] - 2026-11-26

### Added

- Settings › Terminal has a Pane Transition Animation switch, off by default. With it on, a new pane slides in from the divider, a zoomed pane grows from its own place to fill the split area and shrinks back when you zoom out, and the pane left in focus after a split, close or zoom glows once in amber. The zoomed terminal moves with its pane instead of growing from the top-left corner. System Reduce Motion turns the slides off; the glow still plays.
- Pane Transition Duration sets how long the slides take, from 100 to 600 ms (200 ms by default). It is available while the switch is on.

### Changed

- Font Family and Fallback Font in Settings › Terminal are each one control now: a button that shows the current font and opens a list you can search. Type to filter, move with the arrow keys and press Return to choose. Before, a search field sat above a separate menu.
- The default Pane Padding (Bottom) is 6 px instead of 10 px. A value you already set in Settings is kept.
- The light that sweeps around a pane card on a new notification runs at 30 fps, and at most two panes sweep at once; the others show the faint ring without the sweep. On a 120 Hz display, notifications arriving in eight panes at once used to hold WindowServer at about 85% of a CPU core. With these limits it stays near 34%.

### Fixed

- Pane Padding in Settings now applies when your Ghostty config sets `window-padding-y`, `window-padding-x` or `window-padding-balance`. Before, those values took rows back out of every pane and left a gap under the prompt, even with the bottom padding at 0, and the sides slider had no effect. Inside term-mesh these three Ghostty keys are now ignored: set the padding in Settings › Pane Padding.
- Turning on Font Smoothing without moving the strength slider now applies the 255 that Settings shows. Before, a strength from your Ghostty config applied instead.
- Workspace cards in the sidebar that are not selected have a faint fill and edge, so rows no longer run together. Peer host rows keep their workspace and pane count and the Offline label on one line, and the host name is no longer cut short in a narrow sidebar.

## [0.293.0] - 2026-11-26

### Added

- Panes, the sidebar, the Review Board and the Remote Work panel are now rounded cards on one window background. Pane tabs are pills, the pane header shares the card surface, and pane tools show only on the focused or hovered pane (they fold into a menu on narrow panes). The titlebar groups the branch and status into chips.
- A pane with unread notifications gets a faint ring around its card, and a soft light sweeps around it once per notification.
- Settings has pane spacing and pane padding (sides, top and bottom). Padding changes apply live, and the terminal snaps to whole rows so the bottom padding stays fixed.
- Settings has Font Smoothing and Smoothing Strength controls for the terminal. Font Smoothing is off by default, and Smoothing Strength (0–255) applies only while it is on.

### Fixed

- A theme change now repaints the padding of every pane, not only the focused one.
- The pane spacing can no longer go negative, and the notification glow no longer spills onto the neighbouring cards.

## [0.292.0] - 2026-11-23

### Added

- Settings › Worktrees has a Disk Usage card. It shows the free space on the volumes agent builds fill: the home volume, and the worktree base directory's volume when that is a different one. It also lists what `tm-agent gc` can reclaim in each category. Measure sizes the build caches, and Reclaim… shows the folders it would remove and asks before it removes them. Only build caches are reclaimed from here; worktrees keep their own delete.
- The sidebar shows a low-disk line when a volume agent builds fill has less than 5 GiB or 10% free. Its Reclaim button opens the Disk Usage card.
- Agent Worker Builds in Settings › Worktrees can make agent workers build with `CARGO_INCREMENTAL=0` and line-table-only debug info, so each worker worktree's Cargo `target/` stays smaller. It is off by default, applies to workers started after the change, on this Mac and on remote hosts, and never overrides a value a CLI profile or a host's stored environment sets. In a measured fresh build of `term-meshd` the target went from 1.41 GiB to 1.11 GiB.
- A delegation is refused when the disk the chosen worker builds on has less free space than a minimum, 5 GB by default. The leader gets a `disk_low` error that names the free space and how to reclaim it, and no task is created. Set the minimum, or 0 to turn this off, in Settings › Worktrees.

### Changed

- `tm-agent gc sweep --category build_caches --deep` also reclaims the Cargo `target/` at the root of an inactive Rust worktree, not only `daemon/target`. A `target/` counts only when the worktree has a `Cargo.toml` and the directory carries cargo's `CACHEDIR.TAG` signature. Worktrees that a term-mesh session or task points at keep theirs.

### Fixed

- Open Settings in the command palette, the info button on the sidebar's resumable-teams line, and the menu bar's Preferences now open Settings. Before, they did nothing.
- Settings › Worktrees now shows and saves the worktree base directory and the Auto-Cleanup on Quit setting, and Clear History in Settings › Browser now clears history. Before, the Settings window always showed the default directory, and these edits and actions had no effect.
- Opening Settings at a section, for example from the sidebar, now lands on that section the first time the window opens. Before, the first open after launch could show the App section instead.

Thanks to @JINWOO-J for these changes.

## [0.291.0] - 2026-11-19

### Changed

- A team leader that dispatches work to only a few of its workers in a turn now gets a note in its next prompt that names the idle capacity. Before, one dispatch was enough to pass the delegation check, so a leader could leave most workers idle while it listed open items or ran long checks itself. Each leader turn now records how many workers it dispatched to and how many it could have used. Only the leader's own dispatches count, and several tasks to one worker count once.

### Fixed

- A mirrored remote pane now shows every tab of the host pane. Before, the mirror showed only the host's active tab, so a tab opened on the host or from the mirror could be hidden or missing. Selecting a tab in the mirror now selects it on the host, and closing a tab closes only that tab.
Thanks to @JINWOO-J for these changes.

## [0.290.0] - 2026-11-18

### Changed

- When a worker reports DONE, BLOCKED or NEEDS_REVIEW, its task now records the uncommitted files left in the task's checkout. `task get`, `wait`, `collect --headers`, the inbox and `status` show this as `uncommitted_check`. Before, a worker that stopped with unsaved edits looked like ordinary review-ready work. A checkout that cannot be checked is shown with a reason, never as clean.
- A task that a native agent turn settles now records the tool failures of that turn as `tool_failures`, with the count, the last tool and its error line. Leaders see it in `wait`, `collect --headers`, the inbox and `task get`. Before, these failures appeared only in `tm-agent status`.

### Fixed

- `tm-agent wait` now returns at `--timeout`. Before, it could wait one more poll interval past the timeout, and that interval grows with each poll: `--timeout 7` returned after about 10 seconds.
- `tm-agent runbook install` and `runbook init` no longer replace an edited `.agent-runbooks/<role>.md` with the built-in default. The Settings button "Update projections" ran the same code. An existing source runbook is now kept, and the projections are built from it. Use `--force`, or "Force repair" in the app, to reset sources to the defaults. An unedited source no longer picks up a newer default without `--force`.
- `tm-agent delegate --autonomous` now marks the task `failed` when `claude -p` exits with an error, when it cannot start, or when its output file cannot be created. Before, a failed run was marked `completed`, and a run that never started left its task assigned. `tm-agent` now prints a warning when the app does not record a task status update.
- `tm-agent wait` for autonomous tasks no longer treats a task list that it cannot read as "all done".
- `swarm` seed descriptions with quotes, backslashes or line breaks no longer break the task board file.

### Security

- Peer state backups in `term-meshd` and in `tm-agent daemon` reset no longer follow a symlink at the backup name. Another local user could plant a link there, mostly when the state directory falls back to `/tmp/term-meshd`, and the backup would overwrite the link's target with your permissions. Backups are now created only as new files.

Thanks to @JINWOO-J for these changes.

## [0.289.0] - 2026-11-17

### Changed

- The terminal engine is updated to Ghostty as of 2026-11-16, with term-mesh's own changes kept.
- Building GhosttyKit from source now needs Zig 0.17.1.
- Selecting text now also copies it to the selection clipboard that Paste Selection reads. The system clipboard does not change when you select text.

### Fixed

- Cmd-clicking a link that a program such as Claude Code prints as an OSC 8 hyperlink no longer opens the Korean particle after it, so `페이지(https://example.com/a)의` opens `https://example.com/a`. The program still sets the link color and underline, so they can cover the particle.
- A prompt that the shell redraws after you resize the pane no longer leaves copies of the old prompt above it.
- A character whose fallback font cannot be loaded now shows as a replacement character. Before, every row with that character went blank.
- A Kitty image that a program sends again in chunks keeps the old image on screen until the new one is complete.

Thanks to @JINWOO-J for these changes.

## [0.288.0] - 2026-11-13

### Fixed

- A pane you move to another workspace now closes when its shell exits. Before, the pane stayed open with nothing behind it: it took input and never answered. Close requests from the pane were also dropped after a move.
- Program status reports (OSC 7501) from a moved pane now reach the workspace that holds the pane. Before, the status was dropped and the sidebar did not show it.

Thanks to @JINWOO-J for these changes.

## [0.287.0] - 2026-11-11

### Fixed

- Remote panes from a Mac host no longer lose their colors when you connect, reconnect or resize. The host re-sent the screen as plain text whenever the viewer's size changed, which happens on every connection, so colored output stayed black and white until the program redrew it. The host now re-sends the screen with its colors. The Mac host must run this version. If the viewer's width differs and a wrapped line is on screen, the screen is still sent without colors.

Thanks to @JINWOO-J for these changes.

## [0.286.0] - 2026-11-09

### Security

- Cmd-clicking a link in terminal output no longer launches apps or executables. A program could print `file:///System/Applications/Calculator.app`, or hide it behind OSC 8 link text, and one click ran it. Links from terminal output now open web and mail addresses directly, ask before opening other schemes such as `vscode://`, and block app bundles, executable files and targets with hidden characters. Scripts such as `./build.sh` open in your source-code editor instead of their default app, which can be a terminal that runs them.

### Changed

- The terminal engine is updated to Ghostty as of 2026-11-08, with term-mesh's own changes kept.
- Building GhosttyKit from source now needs Zig 0.17. `scripts/setup.sh` and `make doctor` look for it.

### Fixed

- Cmd-clicking a path or URL followed by Korean text no longer pulls the Korean particle into the link, so `README.md에서` opens `README.md`.
- Selecting from the right half of a wide character (Korean, CJK, emoji) now highlights the whole character, so the highlight matches what is copied.
- The display link now starts and stops on the main thread. Doing it on the render thread could freeze the app when a display went to sleep or woke.

Thanks to @JINWOO-J for these changes.

## [0.285.0] - 2026-11-08

### Changed

- Agent panes now open with the newest part of the transcript, up to about 32 KB of text. A "Show earlier" link above it loads older events in that pane. The pane returns to the newest part when you leave its workspace. `tm-agent read` still returns the full transcript window.
- Hang reports now include MetricKit diagnostics, which cover the whole hang instead of one moment.

### Fixed

- Switching to or away from a workspace with long agent transcripts no longer freezes the app for several seconds. With four agents holding long answers, selecting their workspace took 15-32 s before and 3.5 s now.
- Adding an agent to a team no longer times out after 5 seconds, and opening a team workspace for the first time no longer pauses. The app read the whole shared turn log on the main thread for each Project. It now reads it in the background.
- After the app had been open for hours or woke from sleep, a team status refresh could freeze it while it re-read the turn log. It now keeps the last reading on screen while it refreshes in the background.

Thanks to @JINWOO-J for these changes.

## [0.284.0] - 2026-11-04

### Added

- Peer Connections now has an Incoming list of the machines viewing this Mac through a relay. Each row shows the workspace and pane that machine opened, the size it asked for, and which side the pane size follows. A Disconnect button ends every connection from that machine. A workspace mirror on that machine stops and marks its title "disconnected by host" until you choose Reconnect Host there.
- A pane drawn smaller than its window because a remote viewer's size won now shows "Sized for <machine> · Click to use this window". Click it to give the pane its full size again.

### Changed

- When another machine views a pane on this Mac, the pane size now follows the side you used last. Clicking a pane or returning to the app with a pane focused counts, as well as typing. Before, only a keystroke gave the size back to this Mac.

### Fixed

- Renaming a workspace in the sidebar no longer closes the name field after a second or two. A terminal redraw took focus from the field, so the rename kept the old name. This happened most often with workspaces opened through a peer relay.

Thanks to @JINWOO-J for these changes.

## [0.283.0] - 2026-11-03

### Changed

- Team leaders now give a worker its next task as soon as that worker finishes, instead of waiting for every task in the batch to finish. Before a leader asks you to approve something, it first starts the work that does not depend on your answer. When the next step is already part of what you asked for, the leader continues without waiting for you to type "next".

### Fixed

- The app icon no longer shows a light-blue frame on dark backgrounds such as the About window. The area around the icon is now transparent.
- A team leader now learns within about 90 seconds when a native agent ends its turn without reporting a result. Before, the leader waited until its wait timed out, which could take 30 minutes. `tm-agent wait --task` reports such a task with the outcome `stalled`.

Thanks to @JINWOO-J for these changes.

## [0.282.0] - 2026-11-02

### Added

- The README now shows native agent panes working in parallel and documents mobile remote control and recent team features.

### Changed

- The app icon now features a flowing mesh between terminal prompts, including in Debug and Nightly builds.

### Fixed

- Mobile Chat can display conversations from Claude and Codex panes connected through a peer relay.

Thanks to @JINWOO-J for these changes.

## [0.281.0] - 2026-10-29

### Fixed

- Double-clicking the title bar now zooms the window again on macOS 27.2. Before, nothing happened there, because macOS 27.2 no longer runs the double-click action for the area that term-mesh draws in the title bar. term-mesh now runs the action that you chose in System Settings > Desktop & Dock: zoom, minimize, or nothing. On earlier macOS versions the system still runs it, and term-mesh does not run it a second time.

### Changed

- The Review Board on the right side of the window now starts closed. Before, it opened every time term-mesh started. When you open or close it, term-mesh keeps that choice for the next start. After this update, the board starts closed once, even if you left it open before.

Thanks to @JINWOO-J for these changes.

## [0.280.0] - 2026-10-29

### Added

- Settings > Terminal has a new Fallback Font option. It draws the characters that the primary font does not have, such as Korean, Japanese, and Chinese text. Fonts that support your preferred macOS languages are listed first. Before, Korean text in a font without Hangul fell back to a macOS font that the updated Ghostty engine scales up, so it looked larger than the rest of the line. Choosing a primary font in term-mesh also removed the fallback fonts that you set in the Ghostty config. The option is available after you choose a primary font.
- The sidebar now shows what Claude Code or Codex is doing in a workspace: Working, Done, or a waiting state such as "Waiting for permission", "Waiting for an answer", or "Waiting for sign-in". term-mesh reads the status that these agents report through the terminal, so it also works in panes that the status hooks do not reach. The status clears when the agent exits or when you close the pane.
- Cmd-clicking a relative path in terminal output now opens the file. This covers paths from `git status`, `git diff --stat`, and compiler or test output such as `Sources/App.swift:12:5`. The path is resolved against the pane's current directory, so the shell must report its directory through shell integration. Before, term-mesh opened these paths as web addresses such as `https://Sources/App.swift:12:5`. A path that does not exist now opens nothing. Web addresses without a scheme, such as `example.com/docs`, still open in the browser.

### Fixed

- The agent panel no longer stops responding for several seconds when it shows a long transcript or when the app becomes active again. Text selection now covers only the 20 most recent rows and text up to 4 KB. To copy older or longer text, use Copy on the row or Copy Transcript in the transcript's context menu. Copy Transcript includes the file changes that the transcript shows. Long tool results and code blocks show their first and last 16 KB, and Copy still copies the full text.
- term-mesh no longer stops responding for up to 10 seconds while it looks up this Mac's host name on a slow network. The name is now read without a DNS lookup. The default peer name that other Macs see does not change.
- term-meshd uses less CPU while idle. It no longer reads every process on the Mac every 3 seconds, and it reads only the token usage files that changed.
- Agent team status no longer reads the whole team log again each time the log grows.
- Fixed a race in which a peer viewer that resynced a pane could read the pane after you closed it.

### Changed

- App hang reports sent to Sentry now include window, workspace, and pane counts, to help find the cause of a frequent hang. They do not include paths, titles, or commands.

Thanks to @JINWOO-J for these changes.

## [0.279.0] - 2026-10-29

### Fixed

- Closing a pane now ends the shell and the foreground job that run in it. Before, term-mesh stopped only the login process group, so the shell and its foreground job kept running as orphan processes after the pane closed. A program that ignores the hang-up and terminate signals is stopped about 0.3 seconds after you close its pane.
- `/rc on` in a Claude background session (`/bg`) no longer exposes a different pane to the mobile app. A background session has no pane of its own and inherited the surface of the pane that started the Claude daemon, so mobile input went to that pane. `tm-agent remote on/off/status` now refuses to run in a background session unless you give `--surface <id>`. A background session also no longer registers the leader inbox of that pane.
- Mobile Chat no longer shows skill bodies and system notices from Claude as messages that you typed.

### Changed

- The bundled Ghostty terminal engine now includes 265 upstream commits.

Thanks to @JINWOO-J for these changes.

## [0.278.0] - 2026-10-27

### Fixed

- A peer host that comes back after a long network outage now reconnects without a manual Retry. Before, an ssh tunnel that failed 12 reconnect attempts stopped for good, so the sidebar, mirrored workspaces, and panes stayed down until you pressed Retry. term-mesh now checks the host's ssh port with a plain TCP connect every 15 seconds and reconnects when the host answers. It starts no ssh process while the host stays away, and it stops the check while this Mac sleeps or has no network. A change in this Mac's network path now runs the same tunnel check as a wake. In an 8-minute outage, the sidebar, mirrors, and panes came back 10.8 seconds after the network returned.
- The sidebar now reads the host's workspace and Project lists again when a tunnel comes back on its own. Before, the lists stayed empty after the tunnel recovered, which blocked Project member restore and new Projects.
- Panes and mirrors now reattach as soon as their tunnel is up again, instead of waiting out a retry delay of up to 30 seconds. A pane no longer ends while its tunnel is still reconnecting, so a mirror does not replace it with a new pane that lost its scrollback. In a 60-second outage, a pane came back 0.7 seconds after the tunnel, down from 15.9 seconds.
- A remote Project keeps its layout when its tunnel fails. Before, the leader pane closed, the executor left, a local shell filled the empty workspace, and the restored panes landed beside it. Panes now wait in place and reattach to the same position when the host answers. A wake or network change while the host is still away no longer ends the waiting panes. Panes that you disconnect yourself are not reattached automatically.

Thanks to @JINWOO-J for these changes.

## [0.277.0] - 2026-10-26

### Fixed

- A Codex conversation in a host pane no longer disappears when a peer attaches with "Force TUI redraw on attach" turned on. Before, the host typed Ctrl-L into the pane on each attach. Codex then cleared its screen and drew only its banner and input box, and a program that does not redraw showed a stray `^L`. The host now sends a window-change signal to the foreground program instead. Programs that run inside ssh, mosh, or tmux are not redrawn by this signal, because the window size does not change.
- The first screen that a peer sees on attach now keeps the colors of the host pane. Before, the attach snapshot carried only text, so the output of a program that does not redraw lost its colors.
- Codex in a Mac host app pane now copies text to the viewer's clipboard when you view the pane over a relay. Before, an app pane had no `SSH_CONNECTION` marker, so Codex wrote only to the host's clipboard and still reported a successful copy. New panes in an app with peer hosting turned on now get the marker, so Codex copies through OSC 52. A value that the pane inherits is kept.

Thanks to @JINWOO-J for these changes.

## [0.276.4] - 2026-10-22

### Fixed

- A native worker that stops a task with BLOCKED or NEEDS_REVIEW and later resumes it on its own now closes that task when it reports DONE. Before, the DONE did not reach the task board and the task stayed open. Input from a person, a different task ID, or a replay of the session ends the link to the stopped task, so a later turn cannot close it by accident.
- Native Codex agents now run each task in that task's worktree. Before, a Codex pane worked in the directory where its session started, and the task's path existed only as text in the prompt. A task without a worktree, and a plain conversation, go back to the session's start directory. A path written inside the prompt text is never followed.
- A tool call that failed in a native Codex pane is now shown to the leader. Before, the results of function, dynamic, and MCP tool calls were dropped, so a script that failed to parse looked like a quiet turn.

### Added

- `tm-agent send <agent> <text> --task <task-id>` sends a follow-up for an existing open task. It checks that the task belongs to that agent and instance, and sends the follow-up with the same task ID, so the reply settles that task. Finished tasks and headless agents whose owner cannot be verified are refused.
- `team status` and the agent status now report `tool_failures` and a `health` value for native agents. After three tool failures in a row in one turn, `health` becomes `degraded`, the status adds a recovery hint, and the pane transcript ends with a warning.

Thanks to @JINWOO-J for this change.

## [0.276.3] - 2026-10-20

### Fixed

- Mobile remote control now finds the conversation of a Claude or Codex pane that you expose with the phone icon in the pane header. Before, the daemon matched panes to sessions by directory and start time. When another pane in the same directory had resumed an older session with `claude -c`, or a pane had started a new session with `/clear`, the phone could not show that pane's conversation. A Claude pane and a Codex pane in the same directory could also take each other's session. The daemon now uses the session that each Claude process records for itself and the rollout file that a Codex process holds open, and it falls back to the old matching only when neither is available. A Codex pane connected to the shared Codex app server still uses the old matching, so a Codex session resumed there can still go unmatched.

Thanks to @JINWOO-J for this change.

## [0.276.2] - 2026-10-19

### Fixed

- Remote native agent panes now keep large transcript snapshots while reconnecting. The host sends each model update only after the viewer receives the previous one, and releases the connection slot when a viewer disconnects. Repeated reconnects no longer exhaust the peer connection limit.

Thanks to @JINWOO-J for this change.

## [0.276.1] - 2026-10-19

### Fixed

- A team task now closes when the worker answers with `STATUS: DONE` in a turn that has more than one message. Before, if the worker wrote a short note, ran a tool, and then wrote its `STATUS:` header, the task stayed open: `tm-agent wait` kept waiting, and the task moved to blocked after 10 minutes. The footer still showed the verdict. The bridge for Codex, Kiro, and Gemini joined the messages on either side of a tool call into one line, so the header was not at the start of a line, where term-mesh looks for it. Claude Code reported only its last message, so a header written before a final tool call was not read. Each message now starts on its own line, and a Claude turn is read whole when its last message has no header.

- Applying a synced project no longer fails now and then with a "busy" project lock when nothing else holds the lock. While the daemon started another process, such as a terminal or an agent, the new process briefly held a copy of the lock that the daemon had already released. The daemon now waits up to 100ms for that copy to go away before it reports the project as busy.

### Changed

- The release process now runs the daemon test suite with four test threads, because timed terminal tests failed at the runner's default parallelism.

Thanks to @JINWOO-J for these changes.

## [0.276.0] - 2026-10-18

### Fixed

- Text you copy inside Codex in a remote pane now reaches your own Mac's clipboard. Before, Codex showed "copied" but only wrote the remote Mac's clipboard, so pasting on your Mac gave back the old text. Claude Code was not affected. Panes on a remote host now report that they are on a remote session, which makes Codex copy through the terminal. The fix runs on the remote host, so update `term-meshd` there; only panes opened after the update change.

### Changed

- The daemon's Rust source is now formatted with `rustfmt`. A commit hook and a CI check keep it that way, so later changes show only the lines that changed.
- The release process now runs the whole daemon test suite on the release candidate before the relay checks.
- A test that checks the leader-to-owner method list no longer fails on `team.events.wait`. A test of corrupted stored objects no longer fails about once in 190 runs, because it wrote a fixed byte that was sometimes already there.

Thanks to @JINWOO-J for these changes.

## [0.275.0] - 2026-10-17

### Fixed

- A remote terminal pane no longer loses its screen when you disconnect and reconnect the relay. After a reconnect the pane could come back empty, or with its top lines cut off and the bottom of a full-screen program, such as the input box of a coding agent, pushed out of view. The program on the remote host was still running and still had its context; only what the pane showed was gone. When a reconnect ended the last viewer of a pane, the host gave the pane back its own size, and nothing told it this viewer's size again. The host kept drawing for its own size and the pane showed a different size, so a host taller than the pane pushed the pane's bottom lines out of view. After a reconnect the pane now sends its size to the host again, so the host draws at the pane's size and the whole screen is visible.

Thanks to @JINWOO-J for these changes.

## [0.274.0] - 2026-10-16

### Added

- The title bar shows whether term-mesh is keeping this Mac awake for remote sessions. A cup icon sits next to the socket status icon. Green means keep-awake is on: a filled cup with a number (for example `2`) means it is holding the Mac awake right now for that many remote connections, and an empty cup means it will start as soon as a remote host connects. Orange means the last connection just ended and the Mac stays awake for one more minute, or the system refused the request. Grey means keep-awake is off, or it is waiting for the power adapter because you chose "On power adapter" and the Mac is on battery. Click the icon to see the state and switch the mode. The menu bar menu has the same choice under "Keep Mac Awake". Only sleep is prevented; the display can still turn off.
- A remote leader's `tm-agent wait` now wakes within a fraction of a second when a task changes on the Project's owner Mac, instead of checking again every few seconds. The owner app and the remote host's term-meshd both need this version. With an older one on either side, `wait` keeps polling as before.

### Fixed

- A worker that hands a long job to the background and ends its turn without a `STATUS:` line no longer leaves its task marked "review ready" with nobody told. In 0.273.0 that turn was read as a request for review, and the worker's real `STATUS: DONE` in the next turn, the one it starts by itself when the background job finishes, was dropped, so the Review Board and the leader never saw the task complete. Now only a turn that states a STATUS changes the task. The task stays open until the worker states one, and the same task is closed by the worker's later `STATUS: DONE`. A worker that never states one is marked blocked after 10 minutes without activity, or after 60 minutes while background work is still running. A new task for the same worker blocks the earlier one, and a session that ends does too.
- A reply such as `STATUS: DONE all tests pass` now counts as DONE. Before, any text after the word made the reply count as having no STATUS, and the task was blocked 10 minutes later. Lowercase, a leading space, and a copy of the instruction template such as `DONE | BLOCKED | NEEDS_REVIEW` still do not close a task.
- Rebuilding a peer agent pane (after a stream rewind, a host reconnect, or Repair) no longer blocks the task the agent was working on. The rebuilt pane skips the output it receives again from before the rebuild, so an old DONE cannot close the task, then takes the task over and closes it when the agent finishes. When it cannot take the task over, the task is blocked once, with the reason. A task sent to the agent while the old output is replayed waits until the replay ends.
- A remote leader is now woken for every kind of task change, not only some of them. `task done`, review, reassign, unblock, approve, reject and claim never woke it before, so the most common completion went unnoticed until the next check.
- When a long-poll waiter limit is reached, the owner app answers "busy" with a retry time. The remote `wait` backs off for that time instead of asking again every second, gives up on the long-poll after three failures in a row and falls back to polling, and no longer depends on error text to detect an older owner.
- Agents that the daemon runs without a window (headless) no longer finish a task from a status line that is not a verdict. Only `DONE`, `BLOCKED` and `NEEDS_REVIEW` count. Before, any other value, for example a copy of the instruction template, completed the task. The report is filed on the task the agent was sent, and the daemon no longer guesses a task when it knows which one it sent. A blocked or review-ready task is not picked by guessing. A failed report to the app is retried instead of being lost.
- `tm-agent wait --task` and `tm-agent batch` from a remote leader now go to the Project's owner Mac like every other command. Before, they asked the local app, which does not have the team, and `wait --task` waited until its time ran out. `tm-agent create` and `destroy` from a remote leader are now refused before they change anything, and the other commands that touch the team follow the same rule.
- `./scripts/reload.sh --tag <tag> --cleanup` no longer says "reclaimed" when it removed nothing. A build whose tag contains a dot, such as `release-0.273.0`, was never removed, and the list of old builds kept suggesting it. It now removes the build, its cargo target, and the leftover socket and log, and says "nothing to reclaim" when nothing is left. The Makefile's `/tmp/term-mesh-prod` is never treated as a tag.
- `cargo test -p term-mesh-cli --bin tm-agent` no longer stops with a stack overflow in the default test thread.

Thanks to @JINWOO-J for these changes.

## [0.273.0] - 2026-10-16

### Fixed

- Shrinking a window that shows native agent panes is fast again. In 0.272.0 a long transcript could still make every frame of the drag wrap the whole transcript again: one wrap took longer than the 0.15 second pause the pane waited for, so the next frame looked like a pause. Now the transcript keeps its line wrapping for as long as you hold the mouse button on a window edge or a split divider, and wraps once after you release it. While you hold still with the button down, the text keeps its old width and its right edge is cut off. Each resize step also costs less, because the pane no longer rebuilds every transcript row on each frame.
- Agent teams no longer start one `mgrep watch` process per agent when the mgrep Claude Code plugin is installed. Each agent is its own Claude session, and the plugin's session hook started a file watcher over the whole project for every one of them, so a six-agent team could use tens of gigabytes of memory. term-mesh now turns the mgrep plugin off for the agents it launches: native and terminal panes, agents on a peer host, and agents run by the daemon. The leader is your own session and keeps its plugins. Agents that a peer host's term-meshd runs get the fix once that host's term-meshd is updated.

Thanks to @JINWOO-J for these changes.

## [0.272.0] - 2026-10-15

### Added

- New Project can give each agent its own Git worktree when you pick an existing folder that is a Git repository. Before this change, Agent checkouts offered worktrees only when you chose the folder with Choose… and the repository had an `origin` remote. A typed path, a folder on a remote host, or a repository without `origin` always shared one folder. A folder that is not a Git repository still uses a shared folder.

### Changed

- In a Project where each agent has its own Git worktree, the leader no longer gives every task a list of owned and forbidden paths. Each task states its goal, its completion criteria, and one verification command, and a worker can change shared files when its task needs it. The leader merges each task branch with `git merge` and resolves conflicts in that merge. Projects whose agents share one checkout keep the strict ownership rules. A leader that is already running keeps its current instructions.

### Fixed

- Resizing a window that shows a native agent pane is no longer slow when the pane has a long transcript. Before this fix, every width change during the resize wrapped the whole transcript again. Now the transcript keeps its line wrapping while you drag, and it wraps again once, 0.15 seconds after you stop. A hidden agent pane wraps again when you show it.

Thanks to @JINWOO-J for these changes.

## [0.271.1] - 2026-10-14

### Fixed

- Cmd-clicking a link in a terminal no longer freezes the app when the link opens in the term-mesh browser, which is the default. Before this fix, the app stopped responding and had to be force quit.

Thanks to @JINWOO-J for these changes.

## [0.271.0] - 2026-10-14

### Added

- The Edit Peer Host window shows whether the term-meshd service on a Linux host is hardened. The status appears when you open the window, and again after Test Relay or an install. The install and update controls have a Service Hardening checkbox. When you update a hardened host, the checkbox starts selected, so clear it to remove the restrictions.

### Changed

- The Linux installer no longer applies systemd hardening to the system service by default. Before this change, every relay shell that the daemon opened inherited the restrictions: `/usr` and `/etc` were read-only and `sudo` did not work, also for root. To keep the restrictions, install with `TERMMESH_INSTALL_HARDEN=1`. The installer saves the choice in `/etc/term-mesh/peer.env`, and a later install without the variable keeps it. A host that you installed before this release loses the restrictions the next time you run the installer without the variable. User scope installs are not affected.

Thanks to @JINWOO-J for these changes.

## [0.270.7] - 2026-10-13

### Fixed

- The daemon now stops quickly when a peer is connected but idle. Before this fix, shutdown waited for every idle peer connection until the connection drain time ran out, so a restart took longer than needed. Update the host daemon to get this fix.

Thanks to @JINWOO-J for these changes.

## [0.270.6] - 2026-10-13

### Added

- The remote page can now answer a multiple-choice question that Claude Code asks with AskUserQuestion. The page shows each question with its options and supports single choice, several questions, multiple selection, and a typed "Other" answer. Before it sends keys, the host checks that the same question is still open in the pane, and it sends nothing if the question changed or closed. This release supports panes on the Mac that runs term-mesh. Panes on a relay host do not support it yet.

### Changed

- A remote native agent pane now receives only the new text of a streaming answer instead of the full answer on every update. In a test with a 20 KB answer sent in 100 updates, the data sent fell from about 1.2 MB to about 77 KB. Both the host and the viewer must run this version, and older peers keep the previous behavior.

### Fixed

- The peer connection no longer collects a large backlog of objects to release while a remote pane streams output, and it no longer keeps a 10-second timer for every write.
- The leader measurement in the team status no longer shows an older value when two refreshes overlap.

Thanks to @JINWOO-J for these changes.

## [0.270.5] - 2026-10-13

### Fixed

- The app uses less CPU when a Review Board is open or closed. The board no longer refreshes in a window where it is hidden, and it refreshes at once when it is shown again. An open board no longer redraws every two seconds when nothing changed. Before this fix, an elapsed-time value that changes on every read made each refresh look like new data.
- The app no longer reads the leader turn log on the main thread every three seconds. The leader measurement in the team status is now computed in the background and is at most 60 seconds old.

Thanks to @JINWOO-J for these changes.

## [0.270.4] - 2026-10-13

### Fixed

- Typing in a remote relay pane no longer lags behind. The host daemon sent the first output chunk after a keystroke at once, but held the next small chunks for up to 50 ms. A shell that writes the echo and a redraw separately, such as zsh with syntax highlighting, showed the redraw about 50 ms late. Output in the 50 ms after a keystroke is now sent at once, up to 4 KiB, and large output is still batched. Update the remote host daemon to get this fix.
- A leader request sent from the remote page no longer stays queued forever when its first notification fails. When the leader completes a request, the next request that was never delivered is now sent to the leader. The remote page now shows a preview, the age, and the status of each queued request. A request that waits for more than 30 minutes shows as expired and is not sent automatically.

### Changed

- The client now checks the team list of a remote Project every 60 seconds instead of every 15 seconds. Connecting, reconnecting, and explicit refreshes still update the list at once.

Thanks to @JINWOO-J for these changes.

## [0.270.3] - 2026-10-13

### Fixed

- Changing the appearance or a terminal setting now applies to the terminal panes after the first window is closed. Before this fix, a window opened later changed only the sidebar, and the terminal panes and Review Board kept the previous theme.
- The background daemon now keeps receiving team state when a team has many tasks. Before this fix, the update grew past the daemon's 64 KiB request limit and was rejected every three seconds, so the daemon's team list, worktree cleanup protection, and usage tracking stopped at the last accepted state. The update now always carries every team and agent and includes task summaries only as space permits. The dashboards still load full task details from the app.
- A host no longer runs out of remote session slots when a viewer disconnects while a pane is still detaching. Before this fix, these sessions stayed registered, and new connections to the host failed with `unexpectedEof`. The host now records a diagnostic line when it rejects a connection at the session limit.
- Opening a remote workspace now reports a connection failure as "Peer Connection Failed" instead of "Workspace List Failed".

Thanks to @JINWOO-J for these changes.

## [0.270.2] - 2026-10-12

### Fixed

- Closing a Project's workspace with the sidebar close button now keeps its leader and agents running, the same as closing the window. "Open live project" in the Projects sidebar restores the same workspace. Before this fix, the close stopped every pane but kept the Project record, so the Project could not be restored or deleted and its name could not be used again.
- The Projects sidebar can now delete a Project whose workspace is closed. A Project that cannot be reopened shows "Can't reopen · delete to clean up" and no longer claims that its processes are still running.

Thanks to @JINWOO-J for these changes.

## [0.270.1] - 2026-10-12

### Changed

- The Toggle Review Board menu command (⌃⌘B) now opens and closes the board in the active window only. It reopens a board that was closed in that window and turns the feature back on when it is disabled.

### Fixed

- Review Board now switches to a compact layout at narrow widths, so the status summary, scope picker, grouped tasks, and folded sections no longer break.
- Dragging the Review Board resizer back after passing the minimum width now widens the board immediately.
- Review Board now groups dispatched tasks and refreshes its derived state when the active team changes without a new snapshot.

Thanks to @JINWOO-J for these changes.

## [0.270.0] - 2026-10-12

### Added

- Review Board now shows project-aware dashboard summaries, attention groups, recent completion, and task details that include the request, context, acceptance criteria, dependencies, agent report, validation, changes, and risks.

### Changed

- Review Board windows now keep independent open and close state while the board retains Current Project and All Projects scopes.
- Leader panes remain the primary workspace for approval, correction, and issue resolution.

### Fixed

- Asynchronous agent delegation now preserves task descriptions and acceptance criteria through waits and coordinator merges.
- Task unblocking now stores a correction and delivers it once, while preserving prior correction text for blank input and rejecting invalid types.
- Wait results now exclude unrelated historical task results, and agent status reports the actual wave identifier.

Thanks to @JINWOO-J for these changes.

## [0.269.0] - 2026-10-12

### Added

- Leader turn records in `~/.term-mesh/logs/turns.log` now name the leader policy in force. Each `turn_route` record carries `leader_policy_version` and `leader_policy_digest`, the same values the leader prompt received. The existing `policy_version` field is unchanged.

### Changed

- A leader turn that states `--route direct --no-dispatch-reason` is now recorded with `delegation_floor: "waived"` instead of `"unmet"`, so a justified exemption no longer reads as a missed delegation floor.
- When the delegation floor stops a leader turn, the turn stays open. A reason the leader records after the stop is now joined to the same `turn_id`, and the final `turn_end` carries `"stop_blocked": true`. Before, the reason was recorded under `unstated` and the turn ended as `unknown`.
- A stopped turn that never finishes, for example because the leader was interrupted, now ends with `"end_reason": "abandoned"` at the next turn. The next turn keeps its own `turn_id`.

### Fixed

- Double-clicking the title bar now zooms the window and keeps it zoomed, also when the window fills the left or right half of the screen. 0.268.4 did not fix this: macOS zooms the window on a title-bar double-click by itself, and term-mesh zoomed it a second time, which undid the first zoom. term-mesh now leaves the double-click to macOS, in the title bar and at the top of the sidebar.

Thanks to @JINWOO-J for these changes.

## [0.268.4] - 2026-10-11

### Fixed

- Double-clicking the title bar now zooms the window and keeps it zoomed. The window grew to full width and then shrank back right away, because macOS took the second click as its own title-bar double-click and undid the zoom. Dragging now starts only once the mouse moves, so a click or a double-click no longer reaches the macOS window drag.

Thanks to @JINWOO-J for these changes.

## [0.268.3] - 2026-10-10

### Fixed

- `tm-agent gc sweep --apply` now reclaims the empty folders that removed worktrees leave in `~/.term-mesh/worktrees`. Deleting a team with isolated worktrees, or sweeping its worktrees, removed each worktree but kept its repository folder, so one empty folder stayed behind per repository. The sweep removes such a folder only if it is still empty, so a worktree created in it after the plan stays untouched.
- `tm-agent gc sweep --force` no longer shows a worktree as a removal that the sweep then refuses. A worktree folder whose `.git` link no longer pointed to a registered worktree appeared as "would remove" in the dry run and was then skipped. The plan now marks it blocked with `registration_missing` or `registration_mismatch`, and `--force` keeps it.

Thanks to @JINWOO-J for these changes.

## [0.268.2] - 2026-10-10

### Fixed

- `tm-agent gc` no longer offers the checkouts of a running team's members for reclaim. `gc plan` marked them `no_active_session`, so `gc sweep --apply` could delete the working directory of a worker that was still running. The app now tells the daemon which checkout each member uses, and gc keeps those checkouts while the team runs.

Thanks to @JINWOO-J for these changes.

## [0.268.1] - 2026-10-08

### Fixed

- The details button at the end of an agent turn in a native agent pane no longer breaks into one letter per line. In a narrow pane, or when the turn summary was long, the summary took the button's width. The summary is now cut short instead.
- `tm-agent wait` now refuses task arguments that name no task. An empty `--tasks ""` or a blank `--task` made it wait on every active task of the team, which a script with an empty variable could do without notice. It also refuses `--task` together with `--tasks`, because that pair ended the wait as soon as the `--task` id finished. Each case now exits with status 2 and says what to pass instead.
- `tm-agent wait --tasks` no longer runs until its timeout when a finished task leaves the task list.
- A team start that fails no longer leaves an old team branch under its `-legacy-` name. When creating the worktree fails after the rename, the branch gets its original name back.
- A Codex leader with `teamLeaderWake.codex.enabled` now wakes for cancelled tasks too. A wake that cannot be delivered, for example because the leader pane is not found, is tried again up to three times. A team created again under the same name no longer receives wakes meant for the earlier team.

Thanks to @JINWOO-J for these changes.

## [0.268.0] - 2026-10-08

### Added

- A team leader no longer stops while its workers run. The leader prompt now tells a Claude Code leader to start the result wait in the background, keep working or send a short status, and collect the results when the wait finishes. Other leaders still wait in the foreground. The Review Board's collaboration panel shows how long the leader sat blocked in waits and the peak number of workers that ran at once.
- A Codex leader can be woken when its workers finish. Turn on `teamLeaderWake.codex.enabled` before you create a team, and a finished task starts the leader's next turn with a `[term-mesh] task` line instead of making it wait. The setting is off by default and applies only to teams created after you change it.

### Fixed

- A team with isolated worktrees now starts when an older branch such as `team/<team>/executor` is left over. The old branch blocked the new `team/<team>/executor/<id>` branch, and the team failed with "path to reference collides with existing one". The old branch is renamed to `<name>-legacy-<sha>` instead of deleted, and it is left alone while a worktree, rebase, or bisect still uses it. Shared worktrees now use `team-shared/<team>`, which cannot collide with the per-agent branches.
- `tm-agent wait --mode any --tasks <ids>` no longer ends early when every agent has posted a message. It now ends only when every listed task is completed, in review, blocked, failed, or cancelled, so a failed or cancelled task no longer keeps it waiting until the timeout. When it times out, it lists the tasks that have not finished.

Thanks to @JINWOO-J for these changes.

## [0.267.1] - 2026-10-07

### Fixed

- The app no longer crashes when the screen changes after you closed terminal panes. A closed pane's view could keep its drawing layer, and a later screen change, such as the display going to sleep, made the app draw through memory that the pane had already freed. One app crashed 95 minutes after the panes closed.

Thanks to @JINWOO-J for these changes.

## [0.267.0] - 2026-10-06

### Added

- A Linux or other host that runs only the term-mesh daemon now serves its own terminals on its mobile page. You can open that host's page, read a terminal, and type into it, including the Chat view for an agent CLI that runs there. Before this, those terminals did not appear at all, and `remote on` refused to expose them.
- A remote terminal opened on your Mac now shows its Chat view on the Mac's mobile page too. The conversation lives on the host that owns the terminal, so the Mac asks that host for it over the same connection the pane already uses.

### Fixed

- Closing a remote terminal no longer freezes the whole app. A pane that was shutting down could stop the app for as long as it stayed open; one host left an app frozen for 69 hours.
- A dropped network connection no longer leaves the mouse reporting stray characters on your prompt. When a full-screen program over SSH dies with the connection, it cannot turn mouse tracking off, and every later scroll printed sequences like `35;77;30M` on the command line. The terminal now clears mouse tracking when the shell draws a new prompt.

Thanks to @JINWOO-J for these changes.

## [0.266.0] - 2026-10-05

### Fixed

- Typing into a Mac host's terminals from another computer no longer lags while that Mac sits unattended. macOS put the idle host's term-mesh to sleep in the background (App Nap), so each keystroke's echo took about 160ms to come back. While another computer is connected, the host now stays responsive. On a power adapter, the echo comes back in a few milliseconds; on battery, it stays under about 20ms to save power. Sleep still follows the "Keep Mac awake while connected" setting.
- The sidebar's folder name for a remote terminal now follows the shell when it changes folders. It used to show the folder the terminal started in until a pane was split or closed. Changing folders repeatedly on the host no longer makes every connected computer reconnect to refresh its team list.

Thanks to @JINWOO-J for these changes.

## [0.265.0] - 2026-10-05

### Added

- Settings › Peer Federation › "Keep Mac awake while connected" keeps the Mac from sleeping on its own while a remote host is connected or another computer is connected to it, and for a minute after the last connection ends. The display still turns off, and closing the lid or choosing Sleep still sleeps the Mac. Choose Don't keep awake, On power adapter (the default), or Even on battery. A sleeping Mac drops its SSH tunnels, so remote panes used to reconnect every few minutes while it was idle.

### Fixed

- A live workspace mirror no longer piles up duplicate tabs for the same remote terminal after repeated reconnects. Tabs left over from earlier reconnects close on the next sync, and closing one by hand no longer closes the remote terminal it pointed at.

Thanks to @JINWOO-J for these changes.

## [0.264.0] - 2026-10-05

### Fixed

- Remote panes keep their scrollback when host recovery replaces an SSH tunnel after sleep or a connection failure.
- Disconnect Host stops pending connections and prevents late responses from reconnecting the host.
- Cancel Connection stops only the current request. Other panes keep their shared connection attempt.
- Reconnect Host restarts the discovered connection, preserves waiting panes, and ignores responses from the previous tunnel.
- A surface that the replacement host refuses stays on its disconnected banner until the user selects Reconnect.
- Remote connections have bounded waits and show the connection phase. SSH recovery has enough time before its caller times out.
- IME Copy uses the focused terminal pane instead of another pane that still holds the previous selection.
- Mobile Chat prevents duplicate submissions and preserves retry identifiers after an uncertain response. A successful send clears only its unchanged draft.
- Mobile Chat and Terminal refresh their content immediately after a view switch, including when the page is in the background.
- Mobile model selection reports menu navigation failures and closes failed menus.

Thanks to @JINWOO-J for these changes.

## [0.263.0] - 2026-10-04

### Added

- Mobile Chat can answer a Claude Code or Codex approval question. When the agent asks before running a command, Chat shows the question with its options as buttons. A button answers only while that same question is still on the terminal.
- `/model` in mobile Chat opens a list of the models the CLI actually offers, with the current one marked, and switches the running session to the one you pick. Claude Code also lists the models that are scrolled out of its menu. The change applies to the current session only. A Codex model that has no reasoning step is saved as Codex's default, and Chat reports when that happens. Claude Code still accepts a model id that is not in the list, which it saves as the default.
- `/effort` in mobile Chat opens a list of Claude Code's reasoning levels and applies the chosen level to the current session.
- Commands that answer with a terminal menu, such as `/resume` or `/permissions`, switch the phone to the terminal view after they are sent. In Codex this applies to every built-in command except `/model`, `/compact` and `/init`.
- While a turn runs, Chat shows the last lines the agent is writing on the terminal. Claude Code adds an answer to its chat log only after the answer is complete.
- The output of a local command such as `/model` or `/cost` appears in Chat as a notice. Before, it was hidden or shown with raw tags.
- Code blocks in Chat have a copy button. A "new message" button appears when a message arrives while you read earlier messages.
- A turn that ends while the page is in a background browser tab adds ✓ to the tab title.
- A tagged Debug build names itself in the page header, so it can be told apart from the installed app.

### Fixed

- Chat no longer shows "idle" while the agent is still working between two tool calls. A turn now counts as running from the chat log, from the agent's working indicator on screen, or from an approval question that waits for an answer.
- A Claude Code or Codex session started again in the same folder no longer shows the previous session's conversation in Chat. The context-usage percentage also no longer counts the previous session.
- The command list no longer drops commands and skills after a command file of more than 16 KiB that contains Korean or other multi-byte text.
- The command list no longer warns that plugins could not be listed. The daemon now finds `claude` and `codex` in the user's install directories.
- The new session view no longer shows an error before the first message. It now says that the session is waiting for that message.
- Searching the command list now shows commands whose names match before commands whose descriptions match. For example, `/model` is listed first when you search for "model".

Thanks to @JINWOO-J for these changes.

## [0.262.0] - 2026-10-03

### Fixed

- A pane exposed with the mobile button now offers Chat as soon as Claude or Codex is running in it, instead of only after the first reply. Before this, a fresh session showed only the terminal until the agent answered once. The first message can now be sent from Chat.

Thanks to @JINWOO-J for these changes.

## [0.261.0] - 2026-10-03

### Added

- Mobile Chat includes a searchable command and skill picker. Open it with `/` or the list button, filter commands and skills, then select an item to insert its invocation without sending it. Codex skills use `$name`.
- Mobile Chat shows a spinner during an active turn or while the agent thinks. The spinner disappears when the turn ends and does not rotate when reduced motion is enabled.

### Fixed

- A pane exposed with the mobile button switches to Chat when its Claude or Codex session becomes available. An explicit Terminal selection stays selected.
- Message and skill-search inputs use a minimum font size of 16px to reduce automatic focus zoom on iPhone. Pinch zoom remains available.
- Error text in the new command picker has sufficient contrast in light and dark themes.

Thanks to @JINWOO-J for these changes.

## [0.260.0] - 2026-10-01

### Added

- A new opt-in setting delivers leader messages to a local Claude leader through Claude Code's own session inbox, instead of typing them into the leader's prompt. It covers requests sent from the phone or web, `@leader` mentions and `team.leader.send`. A half-typed draft in the leader's prompt is kept, and no message waits on a missing Return. Turn it on with `defaults write com.termmesh.app claudeInbox.leader.enabled -bool true`. A leader term-mesh launches uses it after the team is recreated. A leader adopted with `/team-up` uses it after it next runs `tm-agent create --adopt`, `tm-agent wait` or `tm-agent leader request take`. Remote leaders, Codex and other CLIs are unchanged.
- Mobile remote control gives the screen more room on a phone. The input starts at one line and grows as you type, Quick keys open from the ⌨ button, and the status line appears only when it has something to show. In Terminal mode, Send types the text and presses Enter in one step, and Send with an empty input presses Enter.

### Fixed

- A leader adopted with `/team-up` can take requests sent from the phone or web. These requests used to fail with `unauthorized`, because only leaders that term-mesh launches carried the request token. term-mesh now recognizes an adopted leader by its pane's terminal, also when the leader runs inside a shell wrapper or through Claude Code's tool runner. A leader started inside tmux or screen is not recognized.
- An adopted team created with `--team <name>` now names that team in its leader's instructions, so the leader's `tm-agent` commands reach it.
- Codex started by hand in a term-mesh pane keeps that pane's identity, so `$rc on` exposes the right pane. Codex workers that term-mesh starts are unchanged.
- A remote pane running Codex no longer freezes when the pane narrows, for example after zoom and unzoom, while a Korean, CJK or emoji character sits in its last column. A viewer only one column wide no longer freezes a pane that prints such a character. The host must run this version.
- A development build or a unit-test run no longer replaces the daemon of the installed app, which could leave mobile remote control unreachable until the next manual restart. term-mesh replaces a running daemon only when its owner has released it or exited, claims the daemon before it replaces it, and no longer falls back to a daemon built in a source checkout.
- The daemon log keeps the previous run as `term-meshd.log.1` instead of being emptied when it grows past 50 MB, so the reason a daemon stopped stays readable.
- Settings > Mobile Remote Control shows the listener that the running daemon actually serves. When it differs from the setting, for example after term-mesh adopts a daemon started without the listener or when the listener fails to start, the card shows a warning and a Restart Daemon button. The same address written differently no longer counts as a difference.
- Restart Daemon in Settings no longer reports the new daemon as unreadable, and repeated refreshes no longer queue behind a daemon that does not answer.
- A message sent from the phone to a terminal that has not started yet, such as one in a workspace that the Mac has not shown, now runs when the terminal starts. It used to wait for the next message.
- The first `browser.eval` right after a browser opens no longer waits 10 seconds and fails. A browser command that waits on its page no longer holds other clients' browser commands. It reports `not_found` if its browser closes in the meantime, and it keeps its result when its workspace moves to another window.

Thanks to @JINWOO-J for these changes.

## [0.259.0] - 2026-09-30

### Added

- A new opt-in setting delivers leader messages to local Claude workers through Claude Code's own session inbox, instead of typing them into the worker's prompt. A half-typed draft in the prompt is kept, and multi-line messages arrive unchanged. It applies when Settings > Agent Panes is set to Terminal. Native panes, Codex and other CLIs, and remote workers are unchanged. Turn it on with `defaults write com.termmesh.app claudeInbox.enabled -bool true`, then recreate the team. Tested with Claude Code 2.1.285.
- If Claude Code holds such a message for approval, term-mesh reports the send as failed and does not type it. That worker gets no more inbox messages until its Claude session restarts.

### Fixed

- A remote worker that ends a delegated task by printing its report header now closes that task. A remote worker cannot run `tm-agent reply` back to this app, so its tasks used to stay assigned after it reported. Local workers that print the header instead of running `tm-agent reply` are fixed the same way.
- When two workers share a role name, the second worker's printed report is no longer dropped.

Thanks to @JINWOO-J for these changes.

## [0.258.2] - 2026-09-29

### Fixed

- A remote pane showing a flood of output, such as a long `find .` or `yes`, no longer freezes or keeps disconnecting. The host now repaints the pane about twice a second while the flood runs, instead of closing the connection each time the viewer falls behind. The host must run this version.
- A remote pane no longer stays frozen with no error after the host stops sending its output. The viewer now reconnects within a fraction of a second.
- A remote pane no longer freezes for up to 30 seconds and then closes when the host drops it during a flood. Reconnecting backs off only when the host keeps failing, not after every brief drop.
- The Remote Work log no longer reports a routine pane repair as `Peer receive failed`. Repairs appear as `Peer heal swap`, and the warning is kept for real connection losses.

Thanks to @JINWOO-J for these changes.

## [0.258.1] - 2026-09-29

### Fixed

- Clicking a host workspace in the peer sidebar opens that workspace again, with all of its panes. A workspace that held a Project's leader used to open the Project instead, so its other panes never appeared. The Project row still opens the Project with its agents, and both can be open at once.
- Remote Project views no longer pile up as extra `[project] · host` workspaces after each relaunch. Workspaces left behind by earlier versions are ordinary local shells and must be closed once by hand.

Thanks to @JINWOO-J for these changes.

## [0.258.0] - 2026-09-29

### Added

- `tm-agent leader turn route --route direct --no-dispatch-reason <reason>` records why a delegated turn has no worker task. The leader Stop hook now continues a delegated turn once when the turn neither dispatched a worker nor recorded that reason.

### Changed

- Paste Shelf now opens over the whole window instead of inside the pane that opened it. Drag the corner grip to resize it, and double-click the grip to reset it. The size is saved.
- Paste Shelf puts the cursor in its search field when it opens, so typed keys no longer reach the shell. Arrow keys and Enter pick an item. j and k no longer move the selection.
- Paste Shelf moves a repeated text or image to the top instead of adding a duplicate. Multi-line items show their line count and a tooltip, and rows highlight on hover.
- Paste Shelf files are now readable only by your user account.
- Work Distribution set to Delegated now always sends eligible requests to workers. The Leader Participation and Route suggestion experiment settings, and the matching Review Board toggles, are removed.
- The ring on a pane that a remote viewer mirrors is now a thin line at the pane edge and no longer covers the first column. The viewer-count badge is smaller and sits in the top-right corner.

### Fixed

- Pasting a file into a remote pane works again in the released app. Every valid SSH host name was rejected with `Paste not sent: invalid SSH settings`.
- A file whose name has spaces, such as a default macOS screenshot, now pastes into a remote pane as one escaped path. The remote shell had split it into several arguments.
- A Paste Shelf image pasted into a local pane now has an escaped path.
- Enter pressed in another pane no longer pastes the selected Shelf item into the pane that opened the Shelf.
- Capturing a large image into Paste Shelf no longer freezes the app for up to half a second.

Thanks to @JINWOO-J for these changes.

## [0.257.2] - 2026-09-29

### Fixed

- A remote pane whose output queue overflowed no longer drops the other panes from the same host. The pane now reconnects over the existing SSH tunnel first, and the shared tunnel is reopened only when that reconnect fails.
- `tm-agent peer list` and `attach` against a Mac host now show the app's current panes instead of the daemon's surfaces. `tm-agent peer ensure` and `terminate` follow the daemon the app advertises, so ensured surfaces still outlive the app.

Thanks to @JINWOO-J for these changes.

## [0.257.1] - 2026-09-28

### Fixed

- Zooming a pane no longer leaves the split dividers drawn across it. Zooming any pane other than the first in a split showed a vertical and a horizontal line over the zoomed pane.

Thanks to @JINWOO-J for this change.

## [0.257.0] - 2026-09-28

### Added

- Test Relay in the peer host editor now says what the connected endpoint shows: a Mac app with its window panes and projects, a Mac daemon only, or a daemon host. A Mac profile pinned to the daemon's socket while the app is running gets a warning and a "Use the App Connection" button, because that route hides the app's window panes from the viewer.

### Fixed

- The mobile terminal view no longer drops spaces after the first multi-character word on a line, which made Korean output run together.
- term-meshd writes plain logs when its output goes to a file or the journal. Colour escapes had filled `/tmp/term-meshd.log` and split `key=value` fields, so searching the log by field value found nothing.
- Homebrew update checks and upgrades no longer write colour escapes into the update logs or the update error message. Setting `HOMEBREW_COLOR=0` had forced colour on.

Thanks to @JINWOO-J for these changes.

## [0.256.0] - 2026-09-23

### Fixed

- Peer relay output stalls now use bounded reconnects, with diagnostics for queue overflow and recovery.

Thanks to @JINWOO-J for this change.

## [0.255.0] - 2026-09-22

### Fixed

- A terminal pane no longer keeps its peer indicator and a shrunken grid after the remote viewer is gone. A connection that dropped while the host was still answering its attach was never accounted as closed, so the pane went on sizing its grid for a viewer that had already left and the screen looked clipped.
- Peer session diagnostics name the client that connected and its peer id. Repeated dropped connections can now be traced to the machine causing them.
- Development builds and the test suite write their peer diagnostics to their own files instead of the installed app's log.

### Changed

- The peer federation setting "Measure input latency" is now "Peer input & tunnel diagnostics". The old name covered only half of what the setting records, since it also logs shared-tunnel lifecycle events. The setting and both of its descriptions now appear in Korean.

Thanks to @JINWOO-J for these changes.

## [0.254.2] - 2026-09-21

- Fixed sidebar workspace-roster failures so they rebuild only the roster subscription instead of tearing down the shared SSH tunnel and reconnecting every remote pane.

## [0.254.1] - 2026-09-21

- Added opt-in peer input-latency lifecycle diagnostics for SSH tunnel EOF, shared transport refresh, reconnect generations, and pane recovery, without recording terminal input contents.
- Added bounded lifecycle logging to make shared peer reconnect waves diagnosable.

## [0.254.0] - 2026-09-21

### Added

- Relay input telemetry records bounded latency percentiles and backlog depth when the peer federation input-path setting is enabled. The measurement helps diagnose remote typing delay without recording keystroke content.

### Changed

- Mobile terminal rendering preserves the remote terminal grid width and keeps horizontal overflow inside the terminal screen. Narrow mobile viewports no longer expand the page width.

### Fixed

- Mobile Markdown quote borders use a thinner line for a tighter layout.

Thanks to @JINWOO-J for these changes.

## [0.253.0] - 2026-09-21

### Fixed

- A Project leader on a peer host no longer treats its workers' isolated checkouts as if they did not exist. The leader's briefing stated that checkout isolation was unknown, which its scheduling rules read as a reason to serialize every write, so it did the work itself while its workers stayed idle. The leader is now told the isolation the project actually has, and may hand out independent work again.
- Workers are briefed with the same checkout layout as their leader. A leader could be told its members held separate worktrees while each worker was told no isolation was active, so work the leader parallelized was refused or serialized on the other side.
- A worker's own checkout path and branch now appear in `tm-agent status`, so a leader that asks where a member is gets the directory the worker is really in rather than nothing.
- A leader's checkout table now says its paths are as of project creation and points at `tm-agent status` for the current ones. A worker that joins later takes its own checkout, and the leader's briefing cannot be rewritten afterwards.

Thanks to @JINWOO-J for this change.

## [0.252.3] - 2026-09-20

### Fixed

- Relay panes now remain open when a relay helper exits during session replacement, preserving the remote pane identity so the existing reconnect path can recover it instead of closing the pane.

Thanks to @JINWOO-J for this change.

## [0.252.2] - 2026-09-19

### Fixed

- Relay socket writes now wait for kernel write readiness instead of polling every millisecond under backpressure, while preserving the write timeout so stalled peers still reconnect safely.

Thanks to @JINWOO-J for this change.

## [0.252.1] - 2026-09-19

### Fixed

- Relay panes now recover with a fresh transport after a single attachment's outbound queue overflows during sustained output, instead of repeatedly healing a stalled connection.
- SSH relay forwarding now runs without allocating a pseudo-terminal.

Thanks to @JINWOO-J for this change.

## [0.252.0] - 2026-09-18

### Fixed

- Relay session lifecycle now records connection identity, peer/session state, attachment count, unexpected EOF/read errors, writer failures, tunnel refreshes, and reconnect attempts so heavy-output stalls can be diagnosed across host and viewer logs.

Thanks to @JINWOO-J for this change.

## [0.251.1] - 2026-09-18

### Fixed

- A single relay pane no longer remains stalled after sustained output overflows its outbound queue; the transport reconnects so the viewer can recover through the existing fresh-session path.

Thanks to @JINWOO-J for this change.

## [0.251.0] - 2026-09-18

### Fixed

- Remote relay output under sustained PTY flood no longer loses bytes when small PTY reads overrun the host broadcast queue.
- Relay reattach and snapshot healing now preserve exact output boundaries and recover from bounded queue pressure without replaying stale output.

### Changed

- PTY relay delivery batches contiguous output at the daemon boundary while keeping filtered, screen, replay, and sequence state exact.
- Ghostty PTY taps now expose atomic raw-output sequence boundaries for reliable relay resynchronization.

## [0.250.0] - 2026-09-18

### Added

- Expose relay transport backpressure counters alongside remote output-drop and viewer-gap telemetry.

## [0.249.0] - 2026-09-18

### Added

- Add opt-in relay telemetry for correlating remote PTY buffer drops, transport backpressure, and viewer-side output gaps.

### Fixed

- Keep relay diagnostics payload-free, bounded, and disabled for peers that do not opt in.

## [0.248.0] - 2026-09-17

### Fixed

- Remote Project roster polling now keeps the session-owner SSH tunnel alive across refreshes instead of tearing it down and recreating it every 15 seconds. Route changes and failed handshakes still invalidate the lease.

Thanks to @JINWOO-J for this change.

## [0.247.2] - 2026-09-17

### Fixed

- Peer relay output now applies a FIFO byte budget so sustained remote output cannot leave an unbounded stale tail queued behind a slow renderer. Cancelled output waiters no longer leave later frames blocked.

Thanks to @JINWOO-J for this change.

## [0.247.1] - 2026-09-17

### Fixed

- The macOS app builds again. 0.247.0 reached its tag and published its Linux daemon assets before the macOS build failed on a logging call that exists only in debug builds, so that version carries no DMG and Homebrew was never moved to it. Everything listed under 0.247.0 arrives here instead.

Thanks to @JINWOO-J for this change.

## [0.247.0] - 2026-09-17

### Fixed

- Titlebar buttons answer clicks again. The invisible view that lets you drag the window by its titlebar covered the whole strip, and since the buttons beside it are drawn by SwiftUI rather than as AppKit views of their own, every click in the titlebar went to that drag handle instead. The handle now takes only the gap between the two groups of controls, so dragging the window still works where there is nothing to press.
- The update banner no longer covers the controls at the trailing end of the titlebar. It was a separate titlebar element drawn on top of them; it now sits in the row and competes for space like everything else there.
- The Review Board toggle keeps a place of its own at the end of the titlebar. That row is clipped when the window is narrow and the toggle was last, so the only way back to a panel you dismissed could disappear. Hold Command to see its shortcut.
- Closing the Review Board no longer switches distributed workspaces off. The panel and the coordinator integration shared one stored setting, so dismissing the panel turned the feature off with no notice and left the Settings row reading as an opt-out you never made. A store left that way is repaired at launch, unless the Settings switch itself was used.
- One damaged line in the leader turn log no longer holds the promotion gate shut for every Project on the Mac. The turn hook could write a record with an empty value spliced into it, and because the log is append-only that line failed the gate until the log rotated away. The hook can no longer produce one, and lines no reader can decode are moved aside to `turns.log.corrupt` at launch so the readable history is measured on its own. Repeated turn starts left behind by the id collision fixed in 0.246.0 move with them.
- A leader session that sends the same short prompt twice is measured as two turns again. The turn id hashed only the session and the prompt, so the repeat reused one id and was counted as a damaged line instead of a second turn.

### Changed

- Settings drops the leader kill switch that duplicated the mode's Not used option. The two controls resolved to the same policy and were indistinguishable on screen; the mode now owns that behaviour and silences the turn hook's delegation directive as well. The switch remains available to `debug.leader_participation.configure`.

Thanks to @JINWOO-J for these changes.

## [0.246.0] - 2026-09-16

### Fixed

- Drag selection in Claude Code's `/tui fullscreen` now stays aligned with the pointer when the pane is viewed through a peer relay. Relay resize handling preserves the terminal grid's padding so the viewer and host use the same rows and columns.

Thanks to @JINWOO-J for this change.

## [0.245.0] - 2026-09-16

### Changed

- Settings separates the route suggestion experiment from Leader Overlap. The percentage sat inside the Leader Overlap card, but Leader Overlap never read it. It now has its own card, and that card says the mode and the stop switch still gate both.
- The stop switch names what it is instead of reading as an order: Pause leader experiments. The matching Review Board row reads Leader experiments: Running or Stopped.
- A repeated leader turn now counts as a damaged measurement line and blocks promotion on this Mac, as it already did on an execution host. One session that sends the same prompt twice produces the same turn id, and this Mac used to count it as a second turn — so the same history could read Ready here and Waiting there.

### Fixed

- Leader turn health counts the history that survives a log rotation again. The turn log is rotated once it passes 10 MB, and this Mac read only the newest file, so every rotation dropped the turn count and could hold the promotion gate shut while an execution host passed on the same history. A turn whose start and end fell either side of a rotation is also linked again.
- The waiting reason no longer shows an unknown-route percentage that reads as already met: 2.5% printed "2% (needs 2% or less)", and now prints 3%.
- The Review Board and the fleet view no longer re-read the rotated turn log on every refresh, so a Mac whose log has rotated no longer pays that cost on the main thread.

### Internal

- The reconnect path a remote pane takes when it loses its transport has its first test, covering a teardown that lands while a reconnect is still attaching. The test is verified by mutation.
- Daemon archive and resume now pin that an agent's own working directory survives the round trip.
- A wall-clock assertion that could fail on a loaded machine was removed from the SSH tunnel tests.

Thanks to @JINWOO-J for these changes.

## [0.244.0] - 2026-09-16

### Changed

- The leader's overlap feature now has a name on screen: Leader Overlap. Settings uses that name, and its three states read Not used, Record only, and In use instead of Off, Shadow, and Canary.
- The Review Board lists every condition Leader Overlap needs at once — work distribution, leader turn measurement, the stop switch, the mode, and the measurement so far — instead of naming only the first one that blocks. Fixing one condition no longer hides the next one.
- The kill switch now says what it stops: Stop all leader experiments.
- The Review Board toggle that adds a Project to the route suggestion experiment now says so. It sits beside the Leader Overlap status but never controlled it.

Thanks to @JINWOO-J for these changes.

## [0.243.0] - 2026-09-16

### Added

- The Review Board shows whether a Project's Overlap canary is running, and why it is not. The line names the reason the gate itself uses: work distribution level, leader measurement, kill switch, participation mode, or the turn-health numbers that are still short.
- Settings has Leader Participation controls: mode, canary percent, and the kill switch. A Project can opt into the canary from its Review Board.
- Relay panes record input stage timings and backlog depth, so remote typing latency can be read during diagnosis.

### Changed

- The Overlap canary now follows the Leader Participation mode. Off and shadow stop it; only canary mode runs it. A Project that relied on overlap while the mode was off or shadow must move the mode to canary.
- Leader turn health is measured per Project. One host's turn log carries every Project that ran on it, so turn counts, observed days, and unreadable lines are now counted for the Project being checked. A Mac that ran several Projects may show fewer turns than before, and a damaged measurement now blocks promotion on this Mac exactly as it already did on an execution host.

### Fixed

- Typing in a remote relay pane no longer stalls. Key input no longer waits on the main actor, and stopping an SSH tunnel no longer blocks the roster poll, so the periodic 60–80 ms pauses are gone.
- An SSH tunnel that was stopped while it was still starting could leave its ssh process and socket behind. The late process is now reaped by whichever side owns it.
- A leader no longer exits at startup. The trust prompt is answered one verified step at a time instead of sending every key at once.
- Remote Projects reopen after their viewer window closes, and remote workers recover after a peer daemon restarts.
- Resuming a Project with shared panes restores each worker's directory, and a resume that cannot start now says why instead of doing nothing.
- Leader turn health no longer counts task records as damaged lines, so an execution host with task history can pass the promotion gate.
- The canary percent value is visible in Settings again.

### Internal

- Unit tests that change process environment now share one lock, so full-suite runs no longer fail at random, and the test suite no longer rewrites the developer's own Codex runbook file.
- Build and test fixes for Xcode 27 and for the Python 3.9 runner on mac-sub.

Thanks to @JINWOO-J for these changes.

## [0.242.0] - 2026-09-12

### Added

- Mobile remote control now presents a compact Chat and Terminal switch while keeping the target selector and controls usable on narrow screens.
- Mobile agent answers now render Markdown and group consecutive tool calls into collapsible activity bundles.

### Changed

- The mobile header and quick-key controls use tighter layout and 44px touch targets.
- Remote mobile status updates keep their live region, and resolved terminal-backed panes use the same capability resolver for chat and interrupt actions.

Thanks to @JINWOO-J for these changes.

## [0.241.0] - 2026-09-11

### Added

- Review Board now works for Projects that run on a remote Mac. The viewer keeps the remote Project roster, native agent panes, live task state, and delegation controls after reconnect.

### Changed

- Relay input and output paths now record stage timings. These measurements make remote pane latency visible during diagnosis without changing the relay protocol.

Thanks to @JINWOO-J for these changes.

## [0.240.0] - 2026-09-10

### Changed

- Delegated Projects can use up to ten workers for independent tasks. The configured limit and available roster still apply. Serial tasks use one worker. Leader policy v13 now gives local leaders, peer leaders, hooks, and the CLI the same execution contract.
- The effectiveness benchmark now checks visible behavior instead of requiring the reference implementation's private helpers. It keeps candidate tests, waits for each worker estimate, and stops repeated corrections for the same failure.

### Fixed

- `tm-agent wait --task` and `--tasks` now keep the explicit task set closed. Unrelated active tasks can no longer delay the requested wait.
- Canary route directives now use each Project's delegation level and exact worker limit. They no longer disagree with the app and leader hook.

Thanks to @JINWOO-J for these changes.

## [0.239.0] - 2026-09-10

### Added

- The Host section of the sidebar now lists every Project a host holds, including Projects whose leader has stopped and Projects you already have open. It used to list only what could be attached at that moment, so a stopped Project disappeared from the machine that stores it and its record became unreachable. Each row now shows the Project's directory, names its Project ID and leader state, and counts the agents that are actually live. A record no live app on that host is serving offers deletion from its menu: "Stop and Delete Project" for a Project this installation published, and "Delete Stale Project" for a foreign record once the host confirms nothing is running. Project folders and repositories are never removed.
- `tm-agent daemon pp prune --force` retires Projects on the host that ordinary pruning refuses. It selects live records and records whose directory still exists, and with no Project ID it selects every record. It stops each selected leader, its agents, and the native CLI processes they started, while keeping any surface another Project still shares. A termination that fails keeps its record in place for a retry, names it in the report, and returns a failure status. Forced pruning still previews until you pass `--apply`, and an applied run backs the manifest file up first.

### Fixed

- A team preset no longer loses its reasoning effort. The forms have offered model and effort as separate controls for a while, but a preset recorded only the model — and a Codex effort used to travel inside the model name, where the tier `opus` meant high effort. Saving therefore kept the tier, and reading it back handed that tier to a form with its own effort control, so the two disagreed. A preset now records the effort as its own field, for each agent and for the leader, and a saved Codex tier is split into the model plus the effort it implied. An effort you set to Default on purpose stays the CLI default instead of reverting to the tier's level. Codex tiers also stop appearing in the model list, where they duplicated the model they resolve to. Without this, the Codex reviewer in most built-in presets silently dropped from high effort to the CLI default the first time you edited its team.
- The Project name field in New Project is visible without opening Advanced options, whichever source you pick. Cloning a repository showed no name until you expanded that section, which is where you needed it when the derived name collided with a Project you already had. The field now sits with the rest of the form and states that the name comes from the repository URL.

## [0.238.0] - 2026-09-10

### Fixed

- Zooming a pane no longer rebuilds the panes around it. Zoom used to render the zoomed branch alone, so every other pane was torn down on the way in and built again on the way out. A native agent pane came back as a fresh transcript, and the restore itself stalled while that work ran. The split tree and all pane content now stay mounted: the zoomed branch fills its ancestor split views, the other branches stay hidden, and your divider positions return on exit. A split animation that is still running when you zoom no longer reveals the pane it was animating in.

## [0.237.0] - 2026-09-10

### Added

- A Project created in the macOS app now opens in full on another Mac. Opening it used to show the leader terminal alone: the app never published its native worker panes, and a viewer listed Projects from the daemon only. Both halves are now connected. A viewer fetches the app roster and the daemon roster separately, keeps each one's origin and freshness, and lists every Project. An app-owned worker shares its current conversation, every later change, and your input, and a reconnect returns the same agent identity. The original app keeps the process and the team, so closing the viewer does not stop the worker and ownership never moves to the daemon — `App-owned` in the list means the original app has to be running. Both sides need the new live-presentation capability; an older viewer sees app-owned agents as unattachable rather than as an empty pane, and a read-only attachment cannot type into a shared pane.

### Fixed

- A release no longer dies minutes after it has already pushed the tag when `cargo` is missing from the release shell's PATH. That is how v0.236.0 ended, with `cargo: command not found`. The Makefile now resolves cargo the same two ways `/release` itself already did — PATH, then rustup's standard location — and every target that needs it fails up front, saying which toolchain is missing, instead of failing as a missing command inside a build two minutes later.
- `/release` no longer adopts a half-finished Release build. The build makes the app bundle first and the Rust daemon second, so a build that died between the two still looked complete: the resume skipped it and stopped several stages later at DMG packaging, with an error that named neither the stage that failed nor why. The check now requires the daemon binaries as well, and reads which ones from the exact declaration in the Makefile rather than from a second list that can drift. A declaration split across lines, or a longer name that merely starts the same way, is refused outright instead of yielding a partial list that would pass an incomplete build.
- `make clean` works on a machine with no Rust toolchain. It used to refuse the whole target; it now removes what it can and reports what it left.

## [0.236.0] - 2026-09-09

### Added

- Pick a model or an effort level from a list instead of typing its name. In a native agent pane, `/model ` and `/effort ` now offer the values the pane's CLI accepts, narrowing as you type; Return or a click completes the line. The space that used to dismiss the palette is what brings the values up. Commands that take no argument, such as `/cost` and `/help`, still suggest nothing.

### Fixed

- The context readout in a native agent pane works, on every CLI that can report one. It had shown nothing since it shipped: the daemon was its only source, and a native pane has no terminal for the daemon to match it by — and even matched, the daemon reads session files that a native pane never writes. The pane now reads the figures off each turn as it ends. Claude and Codex report token counts (Codex states its own window, so a model no table lists is still a percentage), Kiro states a percentage outright, and Cursor reports counts with no window to divide by, so it shows the raw total. agy reports nothing usable and its pane stays empty rather than guessing.
- x-kit panel runs appear on the Review Board as soon as they arrive, rather than up to two seconds later. Nothing published when one changed; the board only ever saw them because it rebuilt its whole snapshot on a timer.

### Changed

- The app uses far less CPU while it sits idle. Seven places recomputed the same answer from unchanged input, several of them on a timer: the leader turn log was re-read and JSON-decoded on every ask from three callers, a regular expression was compiled per redacted field, a date formatter was built per timestamp — six per task — a demangled type name and two locale-aware string searches ran per view node, and the Review Board rebuilt its entire snapshot every two seconds to discover that nothing had moved. Measured on an isolated runner with a forty-task board, the board's main-thread cost fell by 91%; on a CPU-time profile of a quiet app, the paths behind it accounted for 62% of main-thread work before the change. Nothing about how any of it works changed — only how often it repeats.
- `/release` resolves `cargo` from the usual install locations instead of failing with a stack trace when it is not on the release shell's PATH.

### Internal

- `CLAUDE.md` carries the current git-kit contract block.

## [0.235.0] - 2026-09-09

### Fixed

- New Project dialog: the leader row and each agent row stay on one line again. The effort picker had pushed the row past the dialog edge, which hid the "Delegation" and "Agents run" labels and cut off the last picker. Every picker is now sized to its longest option and the dialog is wider.
- Agent pane: markdown tables written by an agent render as tables again. A table with a compact divider such as `|:-:|:-:|`, or with any empty cell in a row, used to fall back to a paragraph of raw pipes.
- Leader turn hook: the delegation floor no longer trusts a participation control file left behind by another Project, or one written under a schema it does not recognize.

### Changed

- Agent pane: tool activity is folded by default. Reasoning between two tool calls no longer breaks the run, so a turn that alternates commands and thinking collapses into one "tool activity" row instead of dozens of lines. A running group no longer opens itself; its header still shows what is running and what failed.

## [0.234.0] - 2026-09-09

### Fixed
- Typing no longer lags while agents are working. Two paths were holding the main thread. Each terminal pane created a hosting view that published an intrinsic minimum size, so AppKit measured every pane's whole view tree on each layout pass — work the split view discards, because it already owns pane geometry. And the Review Board rebuilt the entire fleet snapshot every two seconds, deriving each agent's active task by scanning and sorting the team's whole task list twice per agent. The board now skips that tick while it is closed and derives every agent's task in a single pass, and it still refreshes the moment you open it. Measured with ten agents streaming across six panes: the SwiftUI update cycle fell from 672 to 448, graph traversal from 642 to 381, and main-thread idle rose from 62-66% to 70-79%.

## [0.233.0] - 2026-09-09

### Added
- Set a reasoning effort per agent and per leader. Team creation, the agent composer, and New Project gain an effort picker (`low`, `medium`, `high`, `xhigh`, `max`, or the CLI default) next to the model picker, and `tm-agent create --effort/--leader-effort` and `tm-agent add --effort` set it from the CLI. Claude and Kiro receive `--effort`, Codex receives `model_reasoning_effort`, and an explicit choice now overrides the tier guess that used to leave a Codex model named directly (for example `gpt-5.6-terra`) at the CLI default. The value reaches terminal panes, native agent panes, headless daemon agents, and remote agents alike; Gemini, Cursor, and agy ignore it because their model names carry the level. A value outside the list is rejected with `invalid_effort`, and a value picked for one CLI is dropped when the picker switches to a CLI that cannot use it.
- Run `/model`, `/effort`, `/cost`, and `/help` inside a native agent pane. `/model` switches a Codex agent without a restart and offers a confirmed restart for other CLIs, `/effort` changes a Codex agent's reasoning effort in place, `/cost` shows the agent's accumulated usage, and `/help` lists only the commands the pane's CLI can run. Any other `/command` still goes to the agent as text.
- Show how full an agent's context window is. A Claude native pane's header shows the share of the model's context window that the last request occupied, orange from 90%, and the raw token count when the model's window is unknown. Codex reports only session totals, so its pane shows nothing rather than a guess.
- `tm-agent leader turn route` reports `route_deviation` when the stated route differs from the policy suggestion, and the policy report splits deviations into more-parallel and less-parallel than suggested.

### Fixed
- Usage ticks read the daemon's own cache token field names, so cached input no longer shows as `0 in` on the sidebar.

## [0.232.0] - 2026-09-08

### Fixed

- Preserve active Project surfaces during a daemon upgrade. The daemon defers the upgrade and reports its state until every live Project surface closes.
- Retry peer delegation after a viewer reconnects, so a restored viewer can resume remote collaboration.
- Recover workspace mirrors after tunnel and subscription failures. Reconnect replaces stale tunnels, keeps a newer subscription alive, and clears a failed reconnect only when it still owns that subscription.
- Verify Project restart recovery when either side of a divider is the only valid resize direction.

## [0.231.0] - 2026-09-08

### Added
- `tm-agent daemon` gains short forms — `tm-agent d doctor`, `d pp ls`, `d pp prune <id> --apply`, `d replay <size>`, `d reset <scope> --apply` — and an interactive repair picker. `tm-agent d -i` diagnoses a host and offers each finding's repair as a numbered choice: dry run first, then `apply` on confirmation. Every long form still works.

### Fixed
- Chat no longer disappears from the mobile page for a Claude or Codex CLI started directly in a terminal pane. The daemon now resolves each pane's chat session the same way it already attributes token usage, instead of relying on a value only a CLI's own child process can see. A remote pane mirroring another host now explains why `/rc on` fails there and points to the pane-header mobile button instead.
- New Project explains and recovers three failures in the same sheet. A Project whose leader process had merely exited now offers **Repair collaboration** instead of an Open Existing button that could only fail, and the sheet reports which step declined — host disconnected, manifest gone, leader inactive, or attach failed. An unconfirmed host roster no longer blocks `Create` for a Project that no longer exists on that host, though the conflicting record is still shown so the user can see what holds the name. `Refresh` on a collision card now re-reads the host instead of its cache.

## [0.230.0] - 2026-09-07

### Fixed

- Repair macOS peer connections from the host editor. The repair now launches the installed app, verifies the peer handshake, and reconnects only after verification.
- Preserve explicit socket routes and rediscover automatic socket routes after an app restart.
- Prevent canceled or concurrent repairs from saving stale host settings.

## [0.229.0] - 2026-09-07

### Added
- `tm-agent daemon doctor` diagnoses a peer host. It reports whether more than one `term-meshd` is listening there, whether a Project manifest names a surface nothing holds, and whether a manifest names a surface older than itself — the case no surface count can express, where a re-minted id points at an orphan from an earlier run. The doctor is read-only and repairs nothing: each finding names the existing prune or reset command that fixes it.
- Resync a connected host from the sidebar. The host row gains a refresh button and a first context-menu item that re-read the host's capabilities, serving version, CLI directories and workspace roster, and re-arm both the subscription and the team poll. Work done on the host itself — `tm-agent` over ssh, a manifest another installation rewrote — used to stay invisible until the 15s poll caught it, and after session-owner discovery gave up it stayed invisible for the rest of the session. Resync is not a reconnect: the ssh tunnel, the relays and every open pane stay up.
- Copy the patch out of a review board patch pane. Dragging was the only way to get that text out before.
- Remove a stale Project without touching its files. A detached project row now offers `Delete Project…`, and the peer cleanup sheet lists Projects beside panes, marking each one dead, live, or closing with the panes you selected. Repositories, working folders, checkouts and worktrees are kept. The host proves at removal time that no declared surface is alive, so a stale row cannot remove a Project that came back.

### Fixed
- Dragging across a large block of text no longer freezes the app. TextKit 2 answered every mouse-moved event by laying out the document from the start, so the cost grew with the whole text rather than with what was on screen — a full second of main-thread work on a 256KB patch. The review board's patch pane and the Report an Issue bundle stop being selectable; the bundle already had Copy and Save, and the patch pane gains Copy Patch. Short strings elsewhere — an error message, a SHA, a path — stay selectable.
- A daemon restart no longer makes a Project's leader vanish from the sidebar. The counter naming split panes restarted with the process, so the first split of every run hashed to one id and could take it from an orphan an earlier run left behind. A viewer following the manifest's leader id then reached the wrong surface while the leader process kept running. Split ids now carry a per-process nonce.
- `tm-agent` finds the daemon on a Linux host with no environment set. The CLI probed `TMPDIR` and `/tmp` only, while the daemon binds `$XDG_RUNTIME_DIR/term-meshd.sock` or one of the installer's service paths, so a Linux host answered `DAEMON_UNAVAILABLE` until someone exported `TERMMESH_DAEMON_UNIX_PATH` by hand. The CLI now probes the same paths, in the same order, that remote discovery already probes over ssh, including the `peer.env` file the installer writes and a login shell never sees. An explicitly exported socket still wins, and macOS behaviour is unchanged.
- A failed log write no longer kills the app. `FileHandle`'s older API raises an Objective-C exception that Swift cannot catch, so a single append on a full disk terminated the process and took every terminal session and remote pane with it. File-backed writes and reads now drop the line instead. Closes #479.
- A daemon the app launched stops when its owner is gone, instead of outliving the app and holding its panes. Ownership belongs to the launching process and is claimed only when the peer listener is durable; a daemon started on its own is never adopted. An ownerless daemon confirms twice, 500ms apart, that no surface is live before it shuts down, and a surface arriving in that window cancels the shutdown.
- A daemon shutdown that runs out of time says how much of the connection drain was left — how many tasks it started with, how many were still running, and how long it spent. The message read the same whether one connection ignored the shutdown or forty drained slowly, and those are different faults.
- The systemd restart measurement can fail honestly. Three defects in it let a round pass for the wrong reason: a `grep -q` that killed `journalctl` mid-pipe and read a present line as absent, and a readiness check that accepted a socket connect before either server had started. Readiness is now all three facts — the relay accepts, the control server answers a ping, and the peer server has logged its listener.

## [0.228.0] - 2026-09-06

### Added
- Reclaim a Project name that a record from another installation still holds. New Project offers `Reclaim Name…` when the colliding record was published by an installation that is gone — a rotated peer identity, a reinstalled app — which the owner-authorized delete refuses by design. The host checks the record twice, seconds apart, refuses while anything behind it is still running, keeps a backup, and leaves workspaces, other Projects and files untouched.
- `tm-agent daemon reset --scope projects|workspaces|all` frees a name a dead leader still holds. An ordinary prune skips a record whose project folder still exists, so a leader that died leaves a name nothing reclaims. The dry run names how many shells a removal would stop before anything runs, and a live surface or the default workspace is reported as skipped rather than removed.
- `tm-agent daemon doctor` gains a peer-state section: the resolved directory, what each state file holds and whether it parses, every manifest with its live-surface count, the workspace names, and whether a reset is safe right now. It reads the files directly, so it still answers when no daemon is running.
- Diagnostics bundles now list the Project manifests behind a host's team count — name, project id, recorded directory, ownership and leader state. A bundle previously reported `teams: 3`, which cannot tell three running Projects from three records holding their names.

### Fixed
- A daemon restart no longer leaves pane shells behind. Its teardown used to spend the whole server-join budget draining connections, so the step that stops those shells and removes the peer socket never ran on a busy daemon. An unreaped shell outlives the daemon and keeps its PTY.
- Reclaiming a name never removes a Project that came back. The host identifies the exact record it was shown, not merely its revision — a deleted and republished Project repeats the revision of the one it replaced — and it refuses a pane a viewer revived while the removal was being decided.
- Cancelling a name reclaim now stops it. The wait before the second check swallowed the cancellation and went on to remove the record anyway.
- Removing a Project record also retires the panes it was the last to name, instead of leaving them in the workspace tree with nothing able to reach or revive them.
- `term-meshd` rejects arguments it does not understand instead of starting and ignoring them.
- An offline peer-state reset reports what it removed before the failure, rather than losing that with the error.
- `tm-agent daemon reset --scope all` finishes in the call that starts it.
- Reset safety on a Linux peer counts that host's sockets, so an owned state directory is no longer judged free.

## [0.227.0] - 2026-09-04

### Fixed
- Recover a mirrored pane whose remote output stopped after a reconnect or resume handoff, instead of leaving an attached pane that renders nothing. Pane health now reports output progress and startup state rather than calling an attached but unmounted pane healthy.
- Retry a partial workspace mirror spawn on its own after 0.5s, 1s, and 2s, and report the mirror as opening, degraded, ready, or failed instead of leaving pending panes unattached and unreported.
- Always resolve that mirror recovery. A layout update that failed used to leave the relay workspace window under a blocking "Opening mirror" overlay with no retry armed, and a failed resync left a permanent "Opening panes" title on the workspace.
- Stop showing the "Opening mirror" overlay over a working mirror on every incremental layout update from the host, including each tick of a host divider drag.
- Keep the focused relay pane's grid size authoritative, so a remote surface no longer stays a row or column behind and no longer redraws long wrapped prompts at a different width.
- Replace a same-name, provably inert remote repair placeholder only when the supplied host, team, and project identity match exactly. Corrupt boards, unsaved board changes, live routes, live panes, and focus-affecting state now fail closed and leave the displaced Project untouched.
- Keep `~/...` expandable in a launch command preview while quoting the rest of the path.
- Offer the Claude 1M context models. `sonnet[1m]`, `opus[1m]`, and `fable[1m]` now appear beside their tiers for agent panes and the leader, a stored `opus-1m` upgrades to `opus[1m]` instead of dropping to the standard context window, and headless agents follow the current model in each tier instead of a pinned older Opus.
- Quote a model alias in the launch command preview, so `opus[1m]` no longer fails the pasted line in zsh.
- Require explicit confirmation before a force disconnect closes every local pane, mirror, and relay window from a host. The CLI rejects a missing `--confirm` locally, before the request is sent.
- Make an unmounted screen read retryable instead of reporting it as an outright failure.

## [0.226.4] - 2026-09-03

### Fixed
- Allow one exact owner-socket repair call to reconstruct and recover a specific cold Project even when multiple inactive manifests make automatic name-based restoration ambiguous.
- Reject partial, malformed, or mismatched repair identities without changing local or remote Project state; existing in-app Repair actions remain compatible.
- Extend the release lifecycle test to prove `team.list=[]` → exact one-call repair → verified leader route and restored workers.

## [0.226.3] - 2026-09-03

### Fixed
- Verify repaired Project leader control through the authenticated session-owner endpoint, even when a saved Mac host profile still names an older serving socket.
- Safely reuse an exact, app-managed leader process left by an interrupted repair instead of spawning a duplicate, with strict Project identity and process-environment proof for legacy records.
- Terminate failed remote leader surfaces on their owning endpoint before local teardown, retaining an owner-aware durable cleanup record until the host confirms removal.

## [0.226.2] - 2026-09-03

### Fixed
- Restore an owned remote Project after both the owner app and session-host daemon restart, without automatically opening panes, changing focus, or duplicating the leader. One explicit **Repair collaboration** action now rebuilds the leader and restores the durable worker roster with the original agent identities.
- Keep collaboration route handovers transactional: verify the exact staged leader control route before replacing live route files, preserve old grants until commit, and roll back safely across concurrent viewers or interrupted repairs.

## [0.226.1] - 2026-09-03

### Fixed

- Made **Repair collaboration** recover a remote Project whose durable manifest survived but leader and worker surfaces disappeared, while preserving live processes and durable worker identities.
- Made repair reconnect the authoritative host route, verify the exact leader-side `team.status` proxy before reporting success, and roll back unverified route changes safely.
- Prevented delayed Project publication from resurrecting a manifest after successful deletion.

## [0.226.0] - 2026-09-03

### Fixed

- Restored reliable remote Project leader control when several viewer connections are open, and added a deterministic **Repair collaboration** action that refreshes routes, verifies the leader control path, and preserves live agent sessions.

## [0.225.0] - 2026-09-02

### Added

- Add a pane-header control that exposes or hides a terminal, agent, or Project leader on the mobile remote page without requiring the rc command in the pane.

### Fixed

- Keep the pane-header mobile state synchronized with command-line changes, TTL expiry, and pane closure, while preserving the pane's own working directory and the user's start/stop intent.
- Make peer pane cleanup remove stale and orphaned panes reliably, including force cleanup on a crowded host, instead of timing out after 25 seconds and showing the same dead panes again.

## [0.224.0] - 2026-09-02

### Added

- Add Work Distribution controls to the Review Board: pick how much of a Project the leader hands to workers, cap a parallel wave, and choose whether each turn states the floor.
- Show collaboration health for a Project beside those controls, with a Repair action that rebuilds its routes and replaces dead agent panes.
- Answer a remote agent's first-run trust prompt during startup so an adopted Project does not stall on it.
- Add a Restart Host Daemon action for a peer host.
- Recover a leader that launched before the route-file contract by discovering the adopted viewer's route file, so its running agent commands keep working without a restart.

### Changed

- Fold the Review Board's settings into two sections that remember whether they are open, and merge the delegation level and its evidence into one card. The folded header keeps the verdict, the Repair action, and Auto Pilot's limits on screen.
- State which scope each collaboration figure describes. The headline judges the newest record and the counts total recent history, so a Project can show "no dispatch" over four earlier dispatches without contradicting itself.
- Treat an unstated task shape as unstated rather than as work that cannot be split, so an unclassified turn no longer closes the parallel gate.

### Fixed

- Keep per-Project execution settings separate for Projects whose names hold no ASCII. Every such Project shared one entry and overwrote the others.
- Deliver a leader's participation settings reliably. A failed write used to leave the leader reading a stale file for the rest of the session, and a change made while a write was in flight could be dropped.
- Deliver a task to a named agent when a live one exists, instead of reporting the first unhealthy agent that shares its name.
- Retry an undelivered first-run prompt answer instead of leaving the pane waiting forever, and never repeat a partly delivered key sequence.
- Record delegation for a turn on a busy host. Turns that did delegate were reported as leader-only once the log outgrew the window the check read.
- Survive a peer host that reports two panes with the same surface id, which could end the app during recovery.
- Identify macOS processes by start time as well as pid, so a recycled pid is no longer mistaken for a live pane.

## [0.223.0] - 2026-09-01

### Added

- Add leader participation controls for Shadow, Canary, and kill-switch operation.
- Record privacy-safe leader turn routes, delegation waves, task completion, and cohort metrics.
- Inject one shared leader execution policy into local and remote Codex and Claude leaders.
- Add remote leader readiness checks and live participation control refresh.

### Changed

- Route non-trivial leader requests through explicit direct, probe, or parallel decisions.
- Require execution-host health evidence before Canary participation applies.
- Preserve remote Project state across create, restart, adopt, reconnect, and cleanup phases.

### Fixed

- Preserve E2E state across viewer adoption and owner cleanup while changing only ephemeral viewer identity.
- Keep runner pass, skip, and failure outcomes distinct.
- Verify real Codex leader delegation with durable worker task evidence in remote E2E.

## [0.222.0] - 2026-08-31

### Fixed

- Keep macOS peer Projects visible after restart, and preserve their identity across session restoration.
- Remove remote Project manifests, workspaces, panes, and checkouts before the same Project name is reused.
- Keep mobile Chat and Terminal views connected to live transcript and screen data across view switches.
- Fail socket E2E cleanup when its app or daemon process remains alive.

## [0.221.0] - 2026-08-31

### Added

- Detect stopped macOS term-mesh apps and explain when Homebrew-installed agent tools are hidden from terminal panes.
- Evaluate remote leader participation health on the execution host and reject duplicate turn starts before promotion.

### Changed

- Clarify that existing-folder Project names are independent from their selected folders, and let users choose a different name when a collision occurs.

### Fixed

- Avoid reporting an uninstalled macOS app as merely stopped, distinguish PATH visibility from version shadowing, and reveal the clone Project name field when resolving a collision.

## [0.220.0] - 2026-08-31

기존 remote Project와 이름이 겹칠 때 새 Project 이름을 만들도록 유도하지 않고, 현재 Project를 계속 열 수 있습니다.

### Changed

- 같은 이름의 remote Project를 New Project 화면에서 바로 엽니다. 기존 Project의 checkout 경로가 현재 입력한 경로와 다르더라도 정확한 Project ID가 있으면 Open Existing을 기본 행동으로 제공합니다. 별도 Project가 필요할 때만 새 이름을 선택합니다. (Sources/NewProjectView.swift, Sources/TeamOrchestrator.swift)

### Fixed

- 정확히 일치하는 기존 Project가 다른 same-name record에 가려지던 문제를 고쳤습니다. host와 path가 같은 live/detached Project가 있으면 stale 또는 별도 remote record보다 우선해 기존 workspace를 엽니다. socket 진단도 UI와 같은 open_existing action을 보고합니다. (Sources/TeamOrchestrator.swift, Sources/TerminalController+Debug.swift)

## [0.219.0] - 2026-08-31

피어 연결이 잠시 끊겨도 살아 있는 pane을 유지하고, 사라진 pane과 터널 실패 원인을 진단할 수 있습니다.

### Added

- 피어 레이아웃이 pane을 제거하면 호스트와 뷰어 양쪽에서 해당 pane 이름을 기록합니다. (Sources/PeerServerHost.swift, Sources/PeerWorkspaceMirror+Reconcile.swift)
- 로컬 surface로 들어온 비정상 입력의 출처를 opt-in 진단 로그로 남깁니다. 일반 텍스트는 기록하지 않고 사용자 전용 cache 경로를 사용합니다. (Sources/InputInjectionLog.swift, Sources/GhosttyTerminalView.swift, Sources/GhosttyPaneSurfaceProvider.swift)

### Fixed

- workspace subscription이 재연결될 때 이미 복구된 pane은 유지하고, 계속 복구되지 않는 pane만 제한 시간 뒤 다시 만듭니다. (Sources/PeerWorkspaceMirror.swift, Sources/PeerRelaySession.swift)
- SSH 연결 실패가 앱의 socket deadline에 먼저 잘리지 않고 OpenSSH의 원인을 남기도록 timeout 순서를 고쳤습니다. (Sources/PeerSSHTunnel.swift)
- relay가 terminal window/title 응답을 host 입력으로 되돌려 보내던 경로를 차단했습니다. (daemon/term-mesh-peer-relay/src/main.rs)
- 같은 이름의 Project가 여러 위치에 있을 때 실제 충돌 소유자와 정리 가능한 remote manifest를 우선 표시합니다. (Sources/TeamOrchestrator.swift)
- 반복되는 remote 작업 로그가 파일을 무한히 키우지 않도록 보존과 중복 억제를 적용했습니다. (Sources/RemoteWorkLog.swift)

## [0.218.0] - 2026-08-30

**자동화가 명령을 처리하는 동안 사용자가 연 창이 활성화되지 않던 문제를 고쳤습니다.**

### Fixed

- **자동화 명령이 처리되는 동안 새로 연 창이 앞으로만 나오고 활성화되지 않던 문제** — 앱은 자동화 명령이 실행되는 동안 창이 저절로 활성화되지 않도록 막습니다. 그런데 명령이 결과를 기다리는 시간까지 실행 중으로 세어, 그 사이 사용자가 직접 연 창도 자동화가 연 것처럼 취급됐습니다. 기다리는 동안에는 그 표시를 해제합니다. (`Sources/TerminalController.swift`)

## [0.217.0] - 2026-08-30

**명령 팔레트를 열자마자 입력해도 글자가 사라지지 않습니다.**

### Fixed

- **팔레트를 열고 바로 친 글자가 사라지던 문제** — 팔레트가 화면에 뜬 뒤 키보드 입력을 넘겨받기까지 평균 47밀리초, 길게는 96밀리초가 걸렸고, 그 사이에 친 글자는 팔레트가 아니라 직전에 입력을 받던 곳으로 갔습니다. 빠르게 치면 첫 글자가 들어가고도 남는 시간이라 실제로 사라졌습니다. 이제 그 사이에 도착한 입력을 모아 두었다가 팔레트가 키보드를 넘겨받는 순간 검색어에 넣습니다. (`Sources/AppDelegate.swift`, `Sources/ContentView.swift`)

- **방향키와 Ctrl+N·P·J·K가 이따금 선택을 옮기지 않던 문제** — 같은 원인입니다. 팔레트의 이동 키는 검색 입력란이 키보드를 가진 뒤에만 동작하는데, 그 전에 누른 키는 어디에도 도달하지 않았습니다. (`Sources/ContentView.swift`)

- **한글·일본어·중국어를 입력하는 중에 팔레트가 뜨면 조합이 깨지던 문제** — 조합 중인 키는 입력기 몫인데 팔레트가 가로채, 조합이 이어지지도 완성되지도 않은 채 낱자가 검색어에 들어갔습니다. (`Sources/AppDelegate.swift`)

- **이름 바꾸기 중에 친 글자가 나중에 검색어에 나타나던 문제** — 이름 바꾸기 칸이 뜬 직후 친 글자가 그 칸에 들어가지 않고 사라졌다가, 팔레트가 검색 모드로 돌아올 때 검색어에 붙었습니다. (`Sources/ContentView.swift`)

- **원격 판이 닫힐 때 마지막 입력이 사라지던 문제** — 상대가 연결을 닫았는데 이미 보낸 입력이 아직 남아 있으면, 그것을 읽지 않고 종료했습니다. (`daemon/term-mesh-peer-relay/src/main.rs`)

## [0.216.0] - 2026-08-29

**사이드바에서 사라진 것처럼 보이던 피어의 프로젝트를 호스트 목록에도 표시하고, 데몬이 종료될 때 릴레이가 끊겨 있는 시간을 줄였습니다.**

### Fixed

- **호스트별로 묶으면 보이지 않던 피어의 프로젝트** — Mac 피어는 워크스페이스를 앱 소켓에서 제공하지만 프로젝트 목록은 세션을 소유한 데몬만 발행합니다. 그래서 사이드바를 호스트별로 묶어 보면 그 머신의 워크스페이스만 나오고, 거기서 실행 중인 프로젝트는 어디에도 표시되지 않았습니다. 지워진 것처럼 보였지만 실제로는 프로젝트별 보기에 그대로 있었고, 그쪽을 가리키는 안내도 없었습니다. 이제 두 보기가 같은 기준으로 같은 목록을 보여줍니다. (`Sources/SidebarViews.swift`)

- **복원 중에 목록에서 빠지던 원격 프로젝트** — 복원이 진행되는 동안 상태가 유지되지 않아 행이 잠시 사라졌습니다. (`Sources/SidebarViews.swift`, `Sources/TeamOrchestrator+RemoteAgent.swift`)

- **묶는 기준을 알 수 없던 사이드바 설명** — "호스트별·프로젝트별로 묶기"는 같은 행을 다시 늘어놓는다는 뜻으로 읽혔고, 다른 경로로 넘긴 Mac의 프로젝트가 어느 목록에 나오는지는 설명이 없었습니다. 각 보기가 무엇을 기준으로 삼는지와 그 프로젝트가 어디에 표시되는지를 문구에 담았습니다. 동작은 그대로입니다. (`Sources/SidebarViews.swift`, `Sources/PeerHostEditorView.swift`)

- **데몬이 강제 종료될 때까지 멈춰 있던 종료 과정** — term-meshd가 종료 도중 진행을 멈춰, 최근 재시작 네 번 모두 시스템의 강제 종료를 기다렸습니다. 어느 단계에서 멈췄는지도 기록에 남지 않았습니다. 이제 각 단계에 이름과 제한 시간을 두고 별도 감시 스레드가 진행 상황을 지켜봅니다. 한 단계가 막혀도 제한 시간 안에 그 단계를 기록하고 종료하므로, 릴레이가 끊겨 있는 시간이 종료 제한시간 전체에서 몇 초로 줄어듭니다. (`daemon/term-meshd/src/shutdown.rs`)

- **재사용된 PID에 신호를 보내던 프로세스 감시** — 감시하던 프로세스가 끝나고 다른 프로세스가 같은 PID를 물려받으면 그 프로세스를 멈출 수 있었습니다. 또 한 번 감시에서 빠진 프로세스는 다시 등록되지 않아 남은 수명 내내 감시 밖에 있었고, 대시보드는 3초마다 등록과 해제를 반복하면서 실제로는 아무것도 감시하지 못했습니다. 이제 데몬의 목록을 기준으로 매번 대조하고, 신호를 보내기 직전에 대상이 같은 프로세스인지 다시 확인합니다. (`daemon/term-meshd/src/monitor.rs`)

- **진행 중인 턴에 프롬프트가 흡수되면 뒤집히던 리더 턴 기록** — 종료 신호가 가장 최근 항목을 닫도록 되어 있어, 흡수된 프롬프트가 닫히고 실제로 경로를 보고한 턴은 끝나지 않은 채 남았습니다. 그 결과 경로를 보고한 턴이 미완료로, 아무것도 보고하지 않은 턴이 정상으로 집계됐습니다. 이제 경로를 보고한 턴을 닫습니다. 또한 리더 판이 다른 호스트에서 돌면 기록이 그 호스트에 남는다는 사실을 함께 표시해, "여기서 읽을 수 없음"과 "보고된 턴이 없음"을 구분할 수 있습니다. (`Sources/LeaderTurnLog.swift`, `scripts/leader-turn-hook.sh`)

- **원격 판의 릴레이가 시작되지 않던 경우** — 양쪽 연결 중 나중에 완성되는 쪽을 기준으로 릴레이를 시작하도록 고쳤습니다. (`Sources/GhosttyTerminalView.swift`, `Sources/PeerPaneSession.swift`)

- **설정 화면에 영어로 남아 있던 셸 상태 요약과 라벨** — (`Sources/SettingsView.swift`, `Resources/Localizable.xcstrings`)

### Security

- **팀 데이터 명령의 권한 확인 보강** — 권한 검사를 거치지 않는 작업 지표 읽기 경로가 중복으로 남아 있어 제거했고, 원격에서 호출 가능한 메서드 목록이 실제 처리기와 일치하는지 확인하도록 했습니다. 목록에는 있지만 처리기가 없는 메서드가 검사를 통과한 뒤 상대편에서 실패하던 문제를 막습니다. (`Sources/TerminalController.swift`)

## [0.215.0] - 2026-08-26

**Mobile Remote Control 설정을 Settings에서 열 수 있고, 한국어 설정 화면에서 잘못 안내되거나 아예 표시되지 않던 문구를 바로잡았습니다.**

### Fixed

- **Mobile Remote Control 설정 화면 노출** — 0.214.0에 기능은 들어갔지만 Settings 사이드바에 항목이 없어 listener를 켜거나 포트·인증 방식을 바꿀 수 없었습니다. Network 그룹에 항목을 추가했습니다. (`Sources/SettingsView.swift`)

- **컴퓨터 ID 재생성 안내가 반대로 읽히던 문제** — 원문은 "진행 중인 연결을 직접 다시 시작하라"는 안내인데, 한국어에서는 앱이 알아서 다시 시작한다는 뜻으로 표시됐습니다. 실제로 앱은 세션을 다시 시작하지 않으므로, 안내를 믿고 아무것도 하지 않으면 진행 중인 연결이 무효해진 ID에 묶인 채 남았습니다. 확인 창과 완료 메시지 모두 고쳤습니다. (`Resources/Localizable.xcstrings`)

- **표시되지 않던 한국어 안내문 18개** — 설정 카드 아래 설명글이 번역 대신 항상 영어로 나왔습니다. Tailscale 연결 안내를 포함해 모든 카드 설명이 이제 한국어로 표시됩니다. (`Sources/SettingsView.swift`, `Sources/ProjectSyncPanelView.swift`)

- **화면에 반영되지 않던 문구 수정 2건** — 문자열 카탈로그에 같은 항목이 중복 선언되어 고친 문구가 표시되지 않았고, 편집기가 다음 저장에서 한쪽을 조용히 지울 수 있는 상태였습니다. (`Resources/Localizable.xcstrings`)

- **"모든 설정 초기화" 버튼 이름 복원** — 이름이 "초기화"로 줄어 항목별 초기화 버튼과 구분되지 않았습니다. 이 버튼은 확인 창 없이 전체 설정을 지웁니다. (`Resources/Localizable.xcstrings`)

- **Services 목록의 한국어·영어 혼용** — 서비스 상태가 "사용 안 함"·"알 수 없음"으로 번역되지 않고 영어로 남아, 한 줄은 한국어 다음 줄은 영어로 보였습니다. (`Sources/SettingsView.swift`)

- **브라우저 허용 목록의 입력 형식 안내 복원** — 한 줄에 하나씩 적는다는 설명과 와일드카드 예시가 빠져 있었습니다. 바로 옆 칸이 쉼표 구분을 안내하기 때문에 같은 방식으로 적기 쉬웠고, 그러면 목록이 어떤 주소와도 일치하지 않았습니다. (`Resources/Localizable.xcstrings`)

- **보안 경고 표시 복원** — "이 Mac의 모든 앱 허용"과 "0.0.0.0 바인딩" 안내에서 ⚠️가 빠져, 안전한 선택지와 똑같은 회색 설명으로 보였습니다. (`Resources/Localizable.xcstrings`)

- **Tailscale 설정 카드 정확도** — listener가 꺼져 있으면 카드를 감춥니다. 세 단계 어디에도 listener를 켜라는 안내가 없어 그대로 따라 해도 연결되지 않았습니다. 복사되는 명령도 실제로 사용되는 포트를 쓰도록 고쳤습니다. 범위를 벗어난 포트를 입력하면 안내된 명령이 아무것도 듣지 않는 포트를 가리켰습니다. (`Sources/SettingsView.swift`)

- **릴리즈 후 디스크 회수** — 릴리즈마다 쌓이던 체크아웃(버전당 약 725MB)과 로컬 릴리즈 브랜치를 정리합니다. 아직 태그가 나가지 않았거나 진행 중인 릴리즈, `git worktree lock`으로 보호했거나 `--keep-worktrees`로 남긴 체크아웃은 건드리지 않으며, 정리에 실패해도 이미 끝난 릴리즈를 실패로 만들지 않고 회수하지 못한 대상을 receipt에 남깁니다. (`scripts/release.py`)

- **`make install-commands`가 일부 커맨드를 빠뜨리던 문제** — 앱이 배포하는 8개 중 5개만 설치해 `tm`, `watch`, `rc`가 누락됐습니다. (`Makefile`)

### Thanks to 1 contributor!

## [0.214.0] - 2026-08-26

**터미널은 그대로 유지하면서, 휴대폰에서는 안전한 Terminal 또는 native-like Chat으로 원격 제어할 수 있습니다.**

### Added

- **Tailscale 기반 Mobile Remote Control** — Settings에서 listener를 켜고 `/rc on`을 실행하면 노출한 pane만 휴대폰에서 볼 수 있습니다. 일반 pane은 styled terminal 화면과 안전한 입력을 제공하고, terminal-backed Claude/Codex session은 같은 로컬 터미널을 바꾸지 않은 채 Chat과 Terminal 보기를 선택할 수 있습니다. Native Agent는 구조화된 대화와 turn 전송·interrupt를, Leader는 durable request board를 사용합니다. (`daemon/term-meshd/src/http_mobile.rs`, `Resources/mobile/`, `daemon/term-mesh-cli/src/tm_agent.rs`, `Sources/SettingsView.swift`)

- **Codex에서도 `$rc` 지원** — 실행 중인 앱의 `tm-agent`를 사용하도록 Claude command, Codex prompt, Codex skill을 함께 배포하며 tagged 개발 앱에서도 올바른 binary를 선택합니다. (`.claude/commands/rc.md`, `Resources/CodexPrompts/rc.md`, `Resources/CodexSkills/rc/SKILL.md`)

- **Project별 delegation level** — leader-first, guarded, delegated 정책을 Project에 저장하고 local·peer leader가 동일한 policy version과 digest를 사용합니다. (`Sources/LeaderParallelPolicy.swift`, `Sources/LeaderParticipationSettings.swift`, `Sources/TeamDataStore.swift`)

### Changed

- **Mobile Chat UI를 session 중심 transcript로 재설계** — assistant 답변은 일반 transcript block으로, 사용자 turn은 accent bubble로 표시하고, command 실행은 기본 접힌 timeline으로 정리했습니다. composer와 live 상태도 작은 화면에 맞춰 조정했습니다. (`Resources/mobile/index.html`, `Resources/mobile/app.css`, `Resources/mobile/app.js`)

- **Project manifest lifecycle을 실제 surface 상태와 일치** — host가 stale Project manifest를 prune하고, reopen 후 hosted layout을 다시 적용해 종료되거나 재연결된 pane 구성이 남지 않게 했습니다. (`daemon/term-meshd/src/peer/layout.rs`, `Sources/RemoteHostStore.swift`)

### Fixed

- **원격 Project 재시작·재연결 안정성** — hosted layout finalize/reapply, stale manifest cleanup, surface exit deadlock 회피로 app restart와 host disconnect/reconnect 뒤에도 exact leader surface와 pane layout을 유지합니다. (`Sources/PeerProjectBootstrap.swift`, `daemon/term-meshd/src/peer/connection.rs`, `daemon/term-meshd/src/peer/surface.rs`)

- **Mobile 입력과 transcript 보안 경계** — `keys=none`은 terminal-backed pane의 text/key/Chat turn/interrupt를 서버와 UI에서 차단하면서 읽기는 유지합니다. session transcript의 token, PEM/PGP private-key block, ANSI·malformed escape 변형을 redaction하고, tail window 경계에서도 key body가 노출되지 않게 했습니다. (`daemon/term-meshd/src/http_mobile.rs`, `daemon/term-meshd/tests/mobile_http.rs`)

- **managed command 설치 복구** — bundle content가 같은 version에서 바뀌거나 일부 component 설치가 실패해도 해당 component만 다음 launch에 재시도합니다. (`Sources/ClaudeCommandInstaller.swift`)

- **remote leader zsh cleanup** — zsh의 read-only `status` 변수와 충돌하지 않고 Claude/Codex 종료 code를 보존하면서 private hook 파일을 정리합니다. (`Sources/TeamOrchestrator+RemoteAgent.swift`)

### Performance

- **모바일 terminal redraw 비용 감소** — Ghostty render grid의 변경된 row만 다시 그리고 입력을 순서대로 전달해 휴대폰의 polling·typing 중 불필요한 DOM 재생성을 줄였습니다. (`Resources/mobile/app.js`, `Sources/TerminalController+Surface.swift`)

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.213.0] - 2026-08-24

### Added

- Added privacy-safe production leader-turn measurement for local and remote Claude leaders, including linked start/route/end health, explicit unsupported/degraded cohorts, and shadow-versus-applied reporting.
- Added versioned dynamic leader participation with shadow defaults, deterministic canary and holdout cohorts, health promotion gates, per-Project opt-in, observable dispatch bounds, and an immediate global kill switch.
- Added Agent Teams settings for participation mode, canary percentage, Project opt-in, and rollback.

### Fixed

- Restored a unique authenticated owner Project after a hard app relaunch even when the local leader-surface preference record had not flushed, while keeping ambiguous same-name restores fail-closed.
- Hardened the remote release gate to stage the exact candidate daemon in an isolated socket, pin serving version and liveness capability, reject invalid Git fixtures immediately, clean failed fixtures, and bundle the Rust CLIs used by installed-app E2E.

Thanks to Jinwoo Jeong for the production reproduction and verification.

## [0.212.0] - 2026-08-24

### Fixed

- Made duplicate Project names explicit and lossless. New Project now distinguishes an existing Project, an incomplete setup, and a different Project using the same name; it offers Open Existing, Resume Setup, Discard Existing, or Rename without silently closing the sheet or clearing existing task, message, result, checkout, or process state.
- Added commit-time Project name reservation across windows, detached presentations, and connected remote hosts, including deterministic regression coverage for concurrent submissions and remote relay cleanup.
- Constrained native agent pane titles so long labels no longer stretch or wrap the Project pane layout.

### Changed

- Recorded the leader's routing decision and timing so direct, probe, and parallel execution choices can be measured and reviewed.
- Hardened the required remote Project release test so checkout/bootstrap failures are reported immediately instead of timing out as a missing team.

Thanks to Jinwoo Jeong for this release.

## [0.211.0] - 2026-08-24

### Fixed

- **Peer host failures can be repaired in place** — New Project now opens the same host recovery screen as Edit Peer Host without discarding the form. Retry clears stale auto-detected socket data before reconnecting.
- **Stale remote processes can be cleaned up safely** — Edit Peer Host can stop detached `term-meshd` processes while protecting active clients, the verified Project route, and ambiguous socket owners.
- **Old shadowed binaries can be archived** — HOME-owned outdated copies can be moved into a recoverable backup without changing the binary currently selected by PATH.
- **Recovery results stay visible** — cleanup and archive outcomes remain on screen after diagnostics refresh, including partial failures and follow-up guidance.

## [0.210.0] - 2026-08-24

### Fixed

- Made New Project, New Agent Team, Watch configuration, Fleet restore, and Spawn CLI open from every main terminal window, including a replacement window after the original launch window has closed.
- Routed each presentation to the window that requested it, preventing dialogs from appearing in or leaking into another open window.
- Kept rapid sheet replacement and dismissal deterministic so an older queued dialog cannot reappear over a newer request.
- Added unit and mac-sub socket E2E coverage for secondary-window presentation and the initial-window-close topology.

Thanks to Jinwoo for the production reproduction and verification.

## [0.209.0] - 2026-08-23

### Fixed

- Prevented the Projects sidebar from listing an owner Project twice as a local group and a misleading remote Update row.
- Persisted the exact `team:<uuid>` identity after manifest publication so local and daemon-owned views compare the same Project ID and host.
- Changed remote Project action labels to use exact host/project identity instead of treating any same-named team as an update.
- Added unit and full relay E2E assertions that the owner Project ID and host equal the published manifest across create, restart, reconnect, and cleanup.

Thanks to Jinwoo for the production reproduction and verification.

## [0.208.0] - 2026-08-23

### Fixed

- Prevented Clean Up Daemons from terminating a Mac app child daemon or any daemon that exposes a peer listener, including session owners used by another Mac.
- Added kill-time parent and peer-listener checks so a stale cleanup dialog cannot terminate a daemon that became active after diagnosis.
- Expanded Test Relay into an end-to-end route diagnostic that shows configured, discovered, connected, and session-owner sockets, server identity and version, and owner PID when available.
- Made Test Relay fail closed: a reachable alternate socket never silently replaces a failed configured route, and an unreachable advertised session owner fails the test.
- Added an isolated split-route transport E2E that drives a real failed configured socket and a real healthy discovered daemon, verifies the failure UI contract, and confirms all fixture processes and sockets are removed.

Thanks to Jinwoo for the production reproduction and verification.

## [0.207.0] - 2026-08-23

### Fixed

- Prevented restored remote Projects from timing out their leader relay while still in the background; the exact leader surface now starts only after its terminal view mounts and recovers through one bounded path if the relay fails.
- Added process-level leader liveness so a durable surface that only contains an idle login shell is never mistaken for a live Claude or Codex leader.
- Made remote Project deletion transactional: the durable manifest is retired before workspace teardown, stale roster adoption is tombstoned, and cleanup completion is explicitly acknowledged.
- Hardened the mac-sub relay release gate to reproduce the 10-second background timeout, hold relay bytes for 15 seconds across restart and reconnect, and require exact-surface, live-process, and cleanup receipts.

Thanks to Jinwoo for the report and repeated production-topology verification.

## [0.206.0] - 2026-08-23

### Fixed

- Restored peer socket ownership after pathname loss or replacement without dropping live Project surfaces and connections.
- Prevented duplicate daemon startup from terminating agents owned by the active daemon generation.
- Reattached missing remote Project leaders automatically after a host reconnect without blocking other Project restoration.

Thanks to Jinwoo for the report and verification.

## [0.205.0] - 2026-08-22

**원격 Project의 leader와 agent pane을 의도한 grid로 복원하고, 저장된 focus와 사용자 layout을 안전하게 보존한다.**

### Fixed

- **relay Project에 다시 접속하면 agent pane이 가로 한 줄로 이어지고 divider 비율이 달라지던 문제** — 저장 layout이 없거나 Project 구성원이 바뀐 경우 leader와 agent pane을 canonical grid로 원자적으로 재구성하고, 선택된 pane과 새 layout snapshot을 함께 보존한다. 기존에 잘못 저장된 layout은 Project 메뉴의 `Reset Layout`으로 명시적으로 복구할 수 있으며, 정상 사용자 layout은 자동 판별로 덮어쓰지 않는다.

### Thanks

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.204.0] - 2026-08-22

**터미널 출력이 계속 이어지는 동안의 CPU 부하를 낮추고, 원격 pane 정리가 실제 host 상태와 일치하도록 고쳤다.**

### Fixed

- **foreground terminal 출력 중 term-mesh와 WindowServer CPU가 계속 높아지던 문제** — terminal title이 같은 값으로 반복되면 SwiftUI 갱신 전에 제거하고, 값이 계속 바뀌더라도 최신 title만 초당 4회 publish한다. title 최신성은 유지하면서 workspace graph의 반복 layout과 AttributeGraph traversal을 줄였다.

- **원격 pane 강제 정리가 성공으로 표시됐지만 host에는 pane이 남을 수 있던 문제** ([#353](https://github.com/x-mesh/term-mesh/pull/353)) — ordinary PTY와 마지막 pane도 host의 authoritative termination 경로로 제거하고, connection이 가득 찬 host에서는 이미 연결된 relay를 사용한다. cleanup 결과와 목록은 host의 최신 roster에서 실제 제거를 확인한 뒤에만 갱신한다.

### Thanks

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.203.0] - 2026-08-21

**native agent 명령 전달을 즉시 시작하고, 원격 Project의 agent pane 수명을 실제 process와 일치시킨다.**

### Performance

- **native agent 전송이 terminal paste용 지연과 불필요한 Return 왕복을 거치지 않는다** — native send·delegate·broadcast는 terminal 입력 혼잡을 막기 위한 stagger를 건너뛰고, text write가 turn 제출을 끝냈음을 acknowledgement에 명시한다. mac-sub A/B에서 단일 send p50은 283ms에서 13ms, p95는 296ms에서 40ms, 4-agent broadcast RPC는 385ms에서 4ms로 줄었다. terminal agent는 기존 paste+Return 계약을 그대로 유지한다. ([#349](https://github.com/x-mesh/term-mesh/pull/349)) — thanks @JINWOO-J!

### Fixed

- **peer-owned native agent의 전달 결과가 실제 remote transport 상태를 반영한다** — peer write 성공·실패·queue 인수를 구분해 응답하고, 느린 write가 뒤늦게 끝났을 때 caller retry가 같은 turn을 중복 제출하지 않게 했다. delegate 실패도 생성된 task 정보를 돌려줘 같은 request를 복구할 수 있다. ([#349](https://github.com/x-mesh/term-mesh/pull/349)) — thanks @JINWOO-J!

- **원격 agent surface와 실제 process가 서로 다른 생존 상태로 남던 문제** — surface 시작·종료에 PID/PGID와 exit·cleanup 영수증을 남기고, owner shell 뒤에 남은 agent process group을 정리한다. Linux의 `waitpid(ECHILD)`도 PID starttime이 같은 live process라면 죽었다고 오판하지 않는다. ([#348](https://github.com/x-mesh/term-mesh/pull/348), [#350](https://github.com/x-mesh/term-mesh/pull/350)) — thanks @JINWOO-J!

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.202.0] - 2026-08-21

**원격 Project에서 끝난 agent pane과 보호 중인 pane을 정확히 정리할 수 있다.**

### Fixed

- **끝난 remote agent가 기존 viewer에만 계속 보이던 문제** — daemon이 agent surface 종료를 확인하면 정확한 instance와 surface가 일치할 때만 owner roster에서 제거하고, 남은 Project 구성을 다시 배포한다. 새로 연결한 Mac에는 leader만 보이는데 기존 Mac에는 종료된 agent pane이 남던 불일치가 사라진다. 복구가 필요할 수 있는 checkout은 삭제하지 않는다. ([#343](https://github.com/x-mesh/term-mesh/pull/343)) — thanks @JINWOO-J!

- **Clean Up Panes에서 사용 중이거나 명령을 실행 중인 pane을 정리할 수 없던 문제** — 기본 보호는 유지하면서 명시적인 Force 옵션을 추가했다. Force로 원격 surface를 종료할 때 연결된 local pane도 함께 닫아 더 이상 출력이 오지 않는 pane이 남지 않는다. ([#344](https://github.com/x-mesh/term-mesh/pull/344), [#317](https://github.com/x-mesh/term-mesh/issues/317)) — thanks @JINWOO-J!

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.201.0] - 2026-08-21

**peer 연결 신뢰를 유지하고, 원격 Project의 pane 배치를 앱 재시작 뒤에도 그대로 복원한다.**

### Fixed

- **업데이트할 때마다 peer identity Keychain 승인을 다시 묻던 문제** — 장치 identity를 앱 전용 파일에 안전하게 보관하고, 일시적인 읽기 실패가 기존 identity를 덮어쓰지 않게 했다. 반복되는 Keychain prompt 없이 같은 peer로 계속 인식된다. ([#334](https://github.com/x-mesh/term-mesh/pull/334), [#320](https://github.com/x-mesh/term-mesh/issues/320)) — thanks @JINWOO-J!

- **원격 Project가 앱 재시작 뒤 pane 순서·split 방향·divider 위치·focus를 잃던 문제** — daemon에 남아 있는 leader와 agent surface를 다시 붙인 뒤 저장한 Bonsplit tree를 복원한다. 일시적인 attach 실패는 제한된 backoff로 재시도하고, 지원 범위를 벗어난 divider 값은 적용 전에 거부한다. ([#335](https://github.com/x-mesh/term-mesh/pull/335), [#337](https://github.com/x-mesh/term-mesh/pull/337), [#336](https://github.com/x-mesh/term-mesh/issues/336)) — thanks @JINWOO-J!

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.200.0] - 2026-08-21

**앱 안에서 안전한 진단 자료를 검토해 이슈를 열 수 있고, 원격 Project가 연결 변화와 실패 뒤에도 자기 session·checkout을 잃지 않는다.**

### Added

- **Help → Report an Issue** — 앱 버전, macOS, peer 상태, workspace 구성, health baseline, 최근 로그를 한 화면에서 검토한 뒤 GitHub issue form을 열 수 있다. credential·홈 경로·계정·host 주소와 사용자가 붙인 peer 이름은 공개 이슈로 나가기 전에 한 번의 redaction gate를 통과한다. 긴 자료는 전체 내용을 clipboard에 보존하고 URL에는 안전한 길이만 넣는다. host가 비정상이었던 순간의 snapshot도 최대 5개까지 메모리에 보관해, 이미 회복한 뒤에도 실패 당시 상태를 고를 수 있다. 알려진 failure signature는 관련 이슈와 즉시 적용할 workaround를 먼저 보여준다. ([#318](https://github.com/x-mesh/term-mesh/pull/318)) — thanks @JINWOO-J!

### Fixed

- **원격 Project 생성·복원·삭제가 실제 소유권을 끝까지 따른다** — sidebar가 session owner를 시작하는 동안 막히던 문제, 늦게 끝난 owner discovery가 새 연결을 덮던 문제, 사용자가 만든 checkout과 앱이 만든 checkout을 경로 모양만 보고 잘못 구분하던 문제를 고쳤다. 연결 재시도와 rollback도 자신이 만든 transport·workspace·checkout만 정리해, 두 writer가 한 checkout을 공유하거나 실패 뒤 빈 team route가 고정되지 않는다. ([#329](https://github.com/x-mesh/term-mesh/pull/329)) — thanks @JINWOO-J!

- **SSH로 띄운 native agent pane이 선택한 CLI profile 환경을 잃지 않는다** — Claude gateway 주소·token·model discovery 같은 profile 설정이 daemon-owned pane에는 들어가지만 SSH-owned pane에서는 빠지던 두 갈래 merge를 하나로 합쳤다. host override와 term-mesh identity의 우선순위는 그대로 유지된다. ([#322](https://github.com/x-mesh/term-mesh/pull/322)) — thanks @JINWOO-J!

- **peer host와 relay pane이 reconnect·resize 뒤에도 안정적으로 유지된다** — 공유 host connection과 relay geometry 갱신이 오래된 연결·frame을 새 pane에 적용하지 않도록 수명과 배치 순서를 고정했다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.199.0] - 2026-08-19

**앱을 다시 켜도 Project workspace의 정체성과 배치가 그대로 유지된다.**

### Fixed

- **앱을 다시 켤 때마다 같은 Project workspace가 하나씩 더 생기던 문제** ([#326](https://github.com/x-mesh/term-mesh/pull/326)) — `session.json`이 workspace를 복원하면서 그 정체성(ID)까지는 저장하지 않아, 복원된 workspace는 매번 새 ID를 받았다. Project 선언은 그 ID로 보관돼 있어서 재시작 후에는 조회가 항상 실패했고, 그때마다 term-mesh는 "이 Project를 담은 workspace가 아직 없다"고 판단해 `[project]` workspace를 새로 만들었다. team 3개를 쓰는 호스트에서 재시작 한 번에 3개씩 늘어났다. 이제 workspace ID를 세션에 함께 저장하고, ID가 없는 기존 세션은 workspace 제목으로 Project를 알아본다. workspace를 닫으면 그 선언도 함께 지운다. — thanks @JINWOO-J!

- **headless agent를 붙인 팀의 workspace가 중복으로 열리던 문제** — 팀 workspace 제목은 `[project] 3 headless`인데 Project 이름을 알아보는 규칙이 제목이 `]`로 끝나야만 인정해서, headless 팀을 다시 열면 매번 workspace가 하나 더 생겼다. 이제 앞의 `[project]` 부분만 보고 판단한다.

- **창이 두 개일 때 Project workspace가 중복으로 생기던 문제** — 원격 세션을 어디에 붙일지 고를 때 활성 창만 살펴서, 같은 Project의 workspace가 다른 창에 열려 있으면 그걸 못 보고 활성 창에 하나 더 만들었다. 이제 모든 창을 함께 본다.

- **세션 파일이 손상되면 workspace가 전부 사라지던 문제** — 저장된 workspace 식별자 하나만 깨져도 세션 전체를 못 읽고 빈 터미널로 시작했다. 이제 깨진 식별자 하나만 버리고 나머지는 그대로 복원한다.

- **개발용 빌드와 정식 빌드를 함께 띄우면 서로의 workspace를 같은 것으로 취급하던 문제** — 두 빌드가 같은 세션 파일을 공유하는데 workspace 식별자까지 그대로 가져가, CLI 명령이 엉뚱한 쪽 workspace에 적용될 수 있었다. 이제 자기 빌드가 저장한 식별자만 이어받는다.

- 더 이상 존재할 수 없는 workspace의 Project 기록이 계속 쌓이던 것을 앱 시작 때 정리한다.

- **workspace 목록이 재시작할 때마다 거꾸로 뒤집히던 문제** — 새 workspace를 어디에 놓을지 정하는 설정(`Top`)이 복원에도 적용돼, 저장된 순서와 반대로 쌓이고 선택된 workspace도 어긋났다. 이제 복원은 저장된 순서를 그대로 따르고, 선택은 위치가 아니라 workspace 자체를 따라간다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.198.0] - 2026-08-19

**원격 Project pane이 엉뚱한 workspace에 섞이지 않고, 큰 세션과 긴 활동 로그도 앱을 멈추지 않는다.**

### Fixed

- **Mac peer의 daemon session이 현재 보고 있던 다른 Project에 열리던 문제** ([#324](https://github.com/x-mesh/term-mesh/pull/324)) — session owner가 보유한 worker pane을 복원할 때 project identity 대신 선택된 workspace를 사용해 `term-mesh` worker가 `xm`에 섞일 수 있었다. 이제 manifest의 surface ID로 Project를 찾아 배치하고, 이전 버전에서 잘못 열린 live pane도 session을 끊지 않고 올바른 workspace로 옮긴다. Project에 속하지 않은 daemon shell은 `Host Sessions`에 분리하며, 이미 죽은 surface만 가리키는 Project 항목은 자동으로 사라진다.

- **Live Activity에서 로그를 drag-select하면 CPU가 100%로 고정되고 앱이 멈추던 문제** ([#321](https://github.com/x-mesh/term-mesh/issues/321), [#324](https://github.com/x-mesh/term-mesh/pull/324)) — 긴 로그를 TextKit 2 selection으로 추적하는 경로를 제거했다. 대신 행을 click·Command-click·Shift-click으로 선택해 `Copy Selected`하거나 한 행만 `Copy Event`할 수 있고, 전체 복사는 계속 `Copy All`로 제공한다.

- **큰 복원 세션에서 macOS native window restoration과 term-mesh 복원이 동시에 실행돼 메모리가 폭증하던 문제** ([#323](https://github.com/x-mesh/term-mesh/pull/323)) — term-mesh가 `session.json`에서 pane graph를 복원한 뒤 AppKit/SwiftUI가 같은 창을 다시 복원하며 focus graph 순환을 만들 수 있었다. 이제 launch 전부터 native restoration을 차단하고, 모든 main window를 non-restorable로 등록한다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.197.0] - 2026-08-19

**원격 Project가 실제 session owner의 능력을 확인한 뒤 시작하고, 실패하면 기다리게 두지 않고 바로 이유를 보여준다.**

### Fixed

- **Mac peer의 New Project 화면이 쓸 수 있는 daemon을 두고도 업데이트가 필요하다고 막던 문제** ([#316](https://github.com/x-mesh/term-mesh/pull/316)) — workspace를 보여주는 GUI socket의 능력만 보고 Project 생성 여부를 판단해, 실제 team 작업을 맡는 daemon이 준비돼 있어도 생성 버튼이 막혔다. 이제 GUI가 알려 준 session-owner endpoint를 직접 확인하고, 그 endpoint의 인증된 결과가 준비된 뒤에만 Project를 시작한다.

- **원격 Project 리더와 worker가 연결 중인 짧은 틈에 실패하던 문제** ([#316](https://github.com/x-mesh/term-mesh/pull/316)) — host가 연결됨으로 표시된 직후 team route 인증이 아직 끝나지 않으면 생성이 영구 실패할 수 있었다. 이제 제한 시간 안에서 route 준비를 기다리고, worker attach 실패도 Project 상태에 즉시 노출한다.

- **Linux system daemon의 control socket을 앱이 찾지 못하던 문제** ([#316](https://github.com/x-mesh/term-mesh/pull/316)) — system service로 실행한 daemon이 control socket 경로를 publish하지 않아 관리 명령이 연결되지 않았다. 이제 system daemon도 자신의 socket을 정확히 알린다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.196.0] - 2026-08-19

**앱을 업데이트하면 daemon도 같이 새 버전으로 바뀌고, 빠르게 끊었다 다시 붙어도 방금 살아난 pane이 옛 시도에 지워지지 않는다.**

### Fixed

- **Homebrew로 업데이트해도 이전 버전 daemon이 계속 돌던 문제** ([#309](https://github.com/x-mesh/term-mesh/pull/309)) — 새 앱이 버전이 다른 옛 daemon을 그대로 이어받아, 업데이트에 담긴 daemon 쪽 수정이 앱을 껐다 켜도 적용되지 않았다. 이제 버전이 다르면 daemon을 교체한다. 다만 교체할 daemon이 실제로 실행 가능한지 먼저 확인한 뒤에만 옛 것을 정리하므로, 실행 파일이 없는 상황에서 멀쩡히 돌던 daemon과 그 아래 원격 session을 잃는 일은 없다 ([#310](https://github.com/x-mesh/term-mesh/pull/310)).

- **원격 Project를 여는 중 terminal pane 하나가 막히면 Project 전체가 열리지 않던 문제** ([#309](https://github.com/x-mesh/term-mesh/pull/309)) — relay helper를 찾지 못한 pane 하나 때문에 이미 붙은 agent pane까지 전부 되돌아갔다. 이제 helper를 설치본과 checkout에서도 찾고, 복원이 실패하면 어떤 session이 왜 실패했는지 정확한 사유를 화면에 보여준다.

- **끊었다 다시 연결하는 중에 방금 복구된 pane이 다시 죽던 문제** ([#310](https://github.com/x-mesh/term-mesh/pull/310), [#311](https://github.com/x-mesh/term-mesh/pull/311)) — 빠르게 재연결하면 뒤늦게 끝난 이전 시도가 새 연결이 막 세운 session·workspace mirror·수신 loop를 자기 것으로 착각해 정리해 버렸다. 이제 늦게 끝난 시도는 자신이 이미 교체됐음을 알아채고 조용히 물러난다. Disconnect Host를 누른 직후 진행 중이던 재연결이 끝까지 밀고 들어와 다시 붙던 것도 함께 막는다.

- **team 작업이 SSH 재연결 후 이전 연결로 잘못 전달되던 문제** ([#308](https://github.com/x-mesh/term-mesh/pull/308)) — 새 tunnel이 열려도 이전 연결의 session owner를 계속 가리켜, 새 handshake가 끝나기 전까지 `send`·`inbox`·`reply`가 엉뚱한 곳으로 갔다.

- **원격 pane을 정리해도 host에 tm-agent-bridge 프로세스가 남던 문제** ([#308](https://github.com/x-mesh/term-mesh/pull/308), [#310](https://github.com/x-mesh/term-mesh/pull/310)) — 정리 요청이 "지금 team 작업이 가는 곳"에 물었는데, 그 사이 연결이 바뀌면 새 host는 모르는 surface에 대해 "없다"고 답했고 앱은 이를 정리 완료로 받아들였다. 이제 각 기록이 실제로 만들어진 host를 함께 들고 다니며 그쪽에 확인하므로, bridge가 영원히 남는 일이 없다.

- **host 진단이 agent pane의 환경변수를 실제와 다르게 보고하던 문제** ([#308](https://github.com/x-mesh/term-mesh/pull/308)) — 같은 host의 pane인데 하나는 gateway 키가 있다고, 다른 하나는 없다고 나왔다. 또 macOS에서는 계정에 설정된 shell 대신 앱을 띄운 shell을 기준으로 profile을 읽어, 계정 shell이 다른 Mac에서 환경이 조용히 어긋났다.

### Changed

- **relay 정체 로그가 host 쪽에서 폭주하지 않는다** ([#311](https://github.com/x-mesh/term-mesh/pull/311)) — 지금까지 정체 보고의 빈도 제한이 host helper 쪽에만 있어, helper가 비정상 동작하면 릴리스 로그가 프레임마다 한 줄씩 쌓일 수 있었다. 이제 앱에서도 같은 제한을 한 번 더 적용한다.

### Thanks to 2 contributors!

- [@JINWOO-J](https://github.com/JINWOO-J)
- [@lkasa5546](https://github.com/lkasa5546)

## [0.195.0] - 2026-08-18

**Project 삭제가 host의 leader까지 정리하고, 죽은 daemon은 15초 안에 스스로 돌아온다.**

### Fixed

- **다른 client에서 이어받은 Project를 삭제해도 host에 leader 프로세스가 남던 문제** ([#305](https://github.com/x-mesh/term-mesh/pull/305)) — 이어받은(adopt) Project는 전용 workspace 정보가 없어 삭제가 host의 workspace를 건너뛰었고, leader 프로세스가 daemon 아래 계속 살아 있었다. 이제 삭제 시 host의 workspace 목록에서 이 Project의 것을 다시 찾아 leader까지 확실히 정리한다.

- **함께 실행되는 daemon이 죽으면 앱이 알아채지 못하던 문제** ([#305](https://github.com/x-mesh/term-mesh/pull/305)) — 업데이트 직후처럼 daemon이 조용히 사라지면 원격 Project 생성이 계속 거부되고 앱을 재시작해야만 복구됐다. 이제 daemon이 응답을 멈추면 15초 안에 자동으로 다시 시작하거나 다시 붙는다. Settings에서 직접 정지한 daemon은 되살리지 않는다.

- **연결 화면이 앱이 서비스하는 host를 "debug-server"로 표시하던 문제** ([#304](https://github.com/x-mesh/term-mesh/pull/304)) — 버전 자리에 placeholder가 박혀 있어 어떤 버전이 서비스 중인지 알 수 없었다. 이제 실제 앱 버전(예: v0.195.0)이 표시되고, 너무 오래된 host 안내 문구도 daemon과 앱을 구분해 정확히 알려준다.

### Changed

- **daemon 로그가 앱을 다시 열 때마다 지워지지 않는다** ([#305](https://github.com/x-mesh/term-mesh/pull/305)) — `/tmp/term-meshd.log`가 실행마다 초기화돼 문제 조사 근거가 사라졌다. 이제 이어서 기록하고, 50MB를 넘으면 한 번에 비운다.

### Thanks to 2 contributors!

- [@JINWOO-J](https://github.com/JINWOO-J)
- [@lkasa5546](https://github.com/lkasa5546)

## [0.194.0] - 2026-08-18

**Disconnect Host 후 재연결이 보존된 pane을 실제로 되살리고, relay가 잠깐 멈추면 그 이유가 로그에 남는다.**

### Added

- **원격 pane이 잠깐 멈추면 그 이유가 릴리스 빌드 로그에 남는다** ([#301](https://github.com/x-mesh/term-mesh/pull/301)) — 지금까지 relay 정체 계측은 개발 빌드에만 있어서, 릴리스 앱에서 pane이 잠깐 얼었다 풀리면 아무 기록도 남지 않았다. 이제 출력이 막힌 구간(앱→relay 쓰기 정체, relay helper가 로컬 터미널에 쓰는 지연)과 입력이 밀린 구간(키 전송 지연, host 쪽 주입 지연)이 각각 지속시간과 함께 Remote Work 로그에 남아, 네 구간 중 어디가 병목이었는지 로그만으로 가릴 수 있다. 200ms 미만은 기록하지 않고 5초당 한 줄로 제한해 로그가 넘치지 않는다.

### Fixed

- **Disconnect Host 후 다시 연결하면 보존된 pane과 workspace mirror가 되살아난다** ([#300](https://github.com/x-mesh/term-mesh/pull/300)) — 이전에는 host 연결을 끊으면 남겨둔 terminal pane과 mirror가 이미 은퇴한 socket에 재시도를 반복하거나 죽은 채로 남았다. 이제 재연결하면 terminal·agent pane은 교체된 lease로 다시 붙고, mirror는 구독을 교체해 host의 현재 layout대로 pane을 재구성한다.

- **peer host의 번들 CLI 도구를 찾지 못하던 문제** ([#297](https://github.com/x-mesh/term-mesh/pull/297)) — macOS host에서 앱 번들의 `Resources/bin`을 우선 탐색해 peer 도구를 찾고, macOS에는 해당 없는 Linux 전용 bridge 설치 안내가 더 이상 뜨지 않는다.

- **New Project에서 브랜치 이름을 끝까지 입력하면 제안 목록에서 사라지던 문제** ([#298](https://github.com/x-mesh/term-mesh/pull/298)) — "develop"을 다 치면 develop만 목록에서 빠져 그런 브랜치가 없는 것처럼 보였다. 이제 정확히 일치하는 브랜치가 체크 표시와 함께 목록 맨 위에 남는다.

### Thanks to 2 contributors!

- [@JINWOO-J](https://github.com/JINWOO-J)
- [@lkasa5546](https://github.com/lkasa5546)

## [0.193.0] - 2026-08-18

**원격 Project와 agent가 이제 viewer의 수명에 묶이지 않는다.** 앱을 종료하거나 다른 Mac에서 다시 열어도 leader와 worker를 그대로 이어가고, relay 복구 중인 명령 응답과 duplicate agent의 격리 checkout도 잃지 않는다.

### Added

- **native agent pane에서 텍스트를 드래그해 복사할 수 있다** ([#291](https://github.com/x-mesh/term-mesh/pull/291)) — 일반 답변, 지시문, 도구 출력과 코드까지 macOS 표준 텍스트 선택으로 긁을 수 있다. 연속된 도구 호출은 한 활동 묶음으로 접혀 긴 작업 기록도 훨씬 짧게 훑는다.

### Fixed

- **원격 Project를 다른 client에서 열어도 같은 leader와 worker가 그대로 이어진다** ([#291](https://github.com/x-mesh/term-mesh/pull/291)) — Project manifest가 모든 surface와 agent instance를 보존하고, 원래 viewer가 종료돼도 host daemon이 작업을 계속 소유한다. 다른 인증된 client가 Project를 열면 worker의 team route도 새 viewer의 grant로 넘겨져 `send`, `inbox`, `reply`가 계속 동작한다. 정확히 복원할 수 없는 multi-host 배치나 구버전 daemon은 Project 생성 전에 막는다.

- **relay가 화면을 복구하는 동안 원격 leader 응답이 사라지던 문제** ([#293](https://github.com/x-mesh/term-mesh/pull/293)) — 출력 누락을 복구하려고 peer session을 교체할 때 진행 중인 leader command의 응답 연결까지 닫혀 timeout이 날 수 있었다. 이제 응답이 원래 연결로 돌아갈 때까지 session 교체를 직렬화하고, 끊긴 요청 ID는 즉시 풀어 새 연결에서 안전하게 재시도한다.

- **같은 역할의 agent를 여러 명 만들면 서로의 isolated worktree를 덮거나 고아 checkout을 남기던 문제** ([#294](https://github.com/x-mesh/term-mesh/pull/294)) — branch identity에 durable agent instance를 포함하고 모든 checkout을 process 시작 전에 준비한다. live worktree는 절대 stale로 오인해 지우지 않으며, pane 생성이 중간에 실패하면 아직 roster가 소유하지 않은 checkout과 branch를 역순으로 되돌린다.

### Thanks to 2 contributors!

- [@JINWOO-J](https://github.com/JINWOO-J)
- [@lkasa5546](https://github.com/lkasa5546)

## [0.192.0] - 2026-08-18

### Fixed

- **pane을 닫을 때 앱이 수 초간 멈추던 문제** ([#287](https://github.com/x-mesh/term-mesh/pull/287)) — 종료를 거부하는 shell이나 자식 프로세스가 있어도 Ghostty의 renderer·IO thread를 기다리는 시간이 길어지지 않도록 종료 대기 상한을 줄였다. 닫힌 terminal surface가 view 정리 중 다시 생성돼 teardown을 두 번 수행하던 경로도 막아, 관측된 pane close 지연을 약 2.9초에서 0.3초대로 줄였다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.191.0] - 2026-08-17

### Fixed

- **원격 pane에 다시 붙을 때 지난 출력이 화면에 다시 흘러가던 문제** ([#284](https://github.com/x-mesh/term-mesh/pull/284)) — 연결이 끊겼다가 복구될 때, 이어받을 지점이 daemon이 보관하는 출력 버퍼 범위를 벗어나면 남아 있는 예전 바이트를 그대로 다시 밀어 넣었다. 이미 내용이 그려진 터미널에 옛 출력이 눈에 보이게 재생되고 화면이 위로 튀는 증상이 여기서 나왔다. 이제 끊긴 지점부터 정확히 이어붙일 수 있을 때만 버퍼를 사용하고, 그럴 수 없으면 현재 화면을 그대로 다시 그린다. 화면을 다시 그릴 때는 출력이 멈춘 순간을 기준으로 잡아 붙는 순간의 출력과 겹치지 않게 한다. agent pane은 성격이 달라 지금처럼 소비자를 다시 시작한 뒤 전체를 재생한다.

- **살아 있는 daemon의 socket이 다른 인스턴스에 빼앗기던 문제** — 앱이 daemon을 시작하거나 종료할 때 socket 파일을 조건 없이 지웠다. 응답이 조금 느린 daemon도 죽은 것으로 취급돼 경로가 교체되면, 이후 명령과 화면이 서로 다른 daemon을 보게 되는 split-brain 상태가 됐다. 이제 앱은 socket을 지우지 않고, daemon이 자기가 만든 socket만 정리한다. 이미 있는 socket이 살아 있는지 판단할 때도 짧은 제한 시간을 두고 여러 번 확인해서, accept 대기열이 잠깐 찬 정상 daemon을 죽었다고 오판하지 않는다.

- **Linux peer 호스트가 실제로 정상인지 확인할 수 있다** — Edit Peer Host의 Test는 지금까지 peer 접속만 성공하면 전부 초록불로 표시해서, daemon 제어 경로가 사라진 호스트도 정상처럼 보였다. 이제 서비스 상태, daemon 제어 socket의 실제 응답, 최근 5분간의 relay 이상·복구·프로토콜 불일치 횟수를 함께 측정해 healthy / degraded / unhealthy로 나눠 보여 준다. `peer status` 명령도 daemon 버전과 필요한 기능 지원 여부를 함께 보고하므로, 버전이 오래된 호스트를 붙이기 전에 알 수 있다.

- **native pane으로 띄운 agent가 계정 환경을 못 읽던 문제** — 로컬 native pane은 터미널 셸을 거치지 않아서 profile과 `agent-env`가 적용되지 않았고, 그래서 같은 agent가 pane에서만 인증이나 경로 문제로 실패할 수 있었다. 이제 리더와 원격 native agent가 쓰는 것과 동일한 로그인 절차를 거친다. 앱이 지정한 값은 그 뒤에 다시 덮어써서 우선순위를 유지하며, API key 같은 값은 프로세스 인자에 노출되지 않게 환경으로만 전달한다.

- **IME 입력창으로 보낸 메시지의 답장이 돌아오지 않던 문제** — `@agent`로 메시지나 ping을 보내면 리더가 답장 없는 방식으로 전달해서, native pane의 답이 리더 채널에 올라오지 않았다. 결과적으로 답장을 계속 기다리거나 응답 없음으로 처리됐다. 이제 답장을 짝지어 받는 방식으로 보내고 300초 기한 안에 온 답을 모아 요약한다. 이름이 겹치는 agent는 고유 ID로 정확히 지정하며, 여러 대상에게 보낼 때는 각각 동시에 보내고 응답과 시간 초과를 구분해 보고한다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.190.0] - 2026-08-17

### Changed

- **Project 리더가 이미 있는 worker를 먼저 활용한다** — 지금까지 리더는 worker가 준비돼 있어도 비사소 작업을 직접 처리하는 경우가 있어 병렬 팀의 이점이 줄어들었다. 이제 요청을 독립적으로 검증할 수 있는 단위로 먼저 나누고, 파일 소유권이 겹치지 않는 작업은 적합한 worker에게 맡긴다. 작거나 순차적인 작업은 계속 직접 처리해 불필요한 분배 비용을 만들지 않는다.

### Fixed

- **Mac peer에서 Project를 만들 때 term-mesh의 메모리가 끝없이 늘어날 수 있던 문제** — GUI가 제공하는 workspace socket과 daemon의 session-owner socket이 같은 호스트로 합쳐지면서 연결과 roster 조회가 반복되고, 느려진 peer의 큰 workspace snapshot이 송수신 대기열에 제한 없이 쌓일 수 있었다. 이제 두 endpoint를 구분하고 roster 조회를 한 번씩만 수행하며, 송수신 대기열·시간·snapshot 수에 상한을 둔다. 응답하지 않는 peer가 있어도 메모리가 계속 증가하지 않고 Project 목록이 올바른 endpoint를 따른다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.189.0] - 2026-08-16

### Fixed

- **Mac peer의 원격 Project가 앱 종료 뒤에도 agent와 manifest를 잃지 않는다** ([#279](https://github.com/x-mesh/term-mesh/pull/279)) — 지금까지 Mac peer에 만든 Project는 화면을 제공하는 GUI socket만 보고 agent session을 소유할 수 없다고 판단해, agent를 SSH 자식으로 실행하고 Project manifest 저장도 거부했다. 이제 GUI가 알려 준 session owner daemon에서 leader·agent pane과 manifest를 함께 관리한다. Project를 만든 Mac의 앱을 종료해도 작업이 계속 살아 있고, 다시 연결하거나 다른 client에서 열면 정확한 surface에 붙는다. 재연결 직후 owner tunnel이 아직 준비 중인 경우에도 자동으로 연결을 완성하며, Project 삭제 뒤에는 원격 manifest도 목록에서 사라진다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.188.0] - 2026-08-15

### Added

- **Project에 필요할 때 한 번씩 Pair Review를 돌릴 수 있다** ([#275](https://github.com/x-mesh/term-mesh/pull/275)) — 사이드바에서 Project를 우클릭하면 "Pair Review…"가 생겼다. 지금까지 리뷰를 받으려면 Watch를 계속 켜두거나 리더에게 직접 부탁하는 수밖에 없었다. 이제 시트에서 범위(현재 작업 / 현재 변경분 / 브랜치 diff), 관점(General·Security·Tests·직접 입력), 리뷰어 모델을 고르고 한 번만 실행하면 된다. 실행하는 순간 대상이 그대로 고정되므로 리뷰가 도는 동안 코드가 바뀌어도 결과가 흔들리지 않고, 리뷰어는 읽기 전용이라 파일을 고치거나 커밋하지 않는다. 켜져 있는 Watch 설정도 건드리지 않는다. 판정과 소요 시간은 시트에 바로 표시되고 리더에게도 전달되며, 시작 응답이 늦어 다시 눌러도 같은 리뷰에 재연결되어 두 번 돌지 않는다.

### Changed

- **리뷰만 요청했을 때 결과가 더 빨리 나온다** — 지금까지 리더는 리뷰 요청도 구현 요청과 똑같이 처리해서, 리더가 전체 리뷰를 끝낸 뒤에야 검증 담당을 붙였다. 이제 이미 존재하는 diff에 대한 리뷰 전용 요청이면 리더는 대상만 고정한 뒤 곧바로 읽기 전용 검증자를 최대 2명 붙이고, 그동안 자신은 전체 흐름 점검과 독립 검증을 병행한다. 범위가 좁은 리뷰는 지금처럼 리더가 직접 처리한다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.187.0] - 2026-08-15

### Added

- **split divider 색을 직접 고를 수 있다** — Settings의 Terminal 항목에 "Split Divider Color"가 생겼다. 지금까지 pane을 나누는 경계선 색은 ghostty 설정값에 고정돼 있었고 앱에서는 바꿀 수 없었다. 이제 색을 지정하면 그 값이 터미널 설정에 반영되고, "Reset"을 누르면 다시 ghostty config 값을 따른다.

### Changed

- **Project 멀티 에이전트가 무조건 병렬로 흩뿌리지 않는다** ([#272](https://github.com/x-mesh/term-mesh/pull/272)) — 지금까지 Project 리더는 작업을 기본적으로 여러 worker에게 나눠 던졌다. 작은 작업이나 순서를 지켜야 하는 작업까지 쪼개다 보니, 조율에 드는 시간이 실제 작업보다 커지는 경우가 있었다. 이제 리더는 요청을 direct(직접 처리) / probe(읽기 전용 확인 1건) / parallel(2~3건 분배)로 분류하고, 서로 건드리는 파일이 겹치지 않으면서 각각 독립적으로 검증할 수 있는 작업이 둘 이상일 때만 worker를 띄운다. 분배한 뒤에도 리더는 worker가 소유한 파일을 건드리지 않고 통합·수용 검증만 맡는다.

### Fixed

- **리더에게 보낸 긴 요청이 잘리거나 사라질 수 있던 문제** — 사용자 요청은 그동안 터미널 입력으로 전달돼서, 리더가 아직 준비되지 않았거나 입력이 중간에 끊기면 복구할 방법이 없었다. 이제 요청 본문은 board에 먼저 영속 저장되고 터미널에는 짧은 wake-up만 보낸다. 리더는 준비된 뒤 저장된 본문을 정확히 한 번 가져가며, 내용이 온전한지 확인한 뒤에만 처리한다. 요청 본문을 읽을 권한도 해당 Project 리더에게만 주어진다.

- **같은 역할의 에이전트가 둘 이상일 때 엉뚱한 쪽으로 명령이 가던 문제** — 이름만으로 대상을 고르면 중복된 역할 중 어느 쪽인지 확정할 수 없었다. 이제 `--agent-instance-id`로 정확한 인스턴스를 지정할 수 있고, 모호한 이름 지정은 조용히 아무 쪽이나 고르는 대신 거부된다. 이름이 유일한 경우는 지금처럼 그대로 동작한다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.186.3] - 2026-08-14

### Fixed

- **v0.186.2에서도 종료되지 않는 pane 때문에 앱 전체가 멈추던 문제** — v0.186.2의 소스에는 bounded subprocess teardown 수정이 있었지만, 실제 macOS 앱은 이전 ghostty commit으로 만든 stale `GhosttyKit`을 링크해 수정 전 무한 대기 구현을 그대로 배포했다. 이번 빌드는 hardened 구현을 실제로 포함하며, 앞으로는 parent submodule pin·checkout·framework stamp·cache symlink·archive·C ABI가 모두 일치하지 않으면 Xcode build와 release publish가 중단된다. 개발용 `reload.sh`는 같은 불일치를 발견하면 `setup.sh`로 자동 복구한다.

- **릴리스 확인 중 설치된 term-mesh가 종료될 수 있던 문제** — Homebrew cask smoke test가 기본적으로 실제 설치를 수행하면서 maintainer의 실행 중 앱과 세션을 종료할 수 있었다. 이제 기본 검증은 DMG version·sha256·`brew fetch`만 확인하며 `/Applications`와 실행 중 앱을 건드리지 않는다. 실제 설치 검증은 명시적으로 요청한 테스트 머신에서만 수행한다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.186.2] - 2026-08-14

### Fixed

- **종료되지 않는 pane 때문에 term-mesh 전체가 응답하지 않던 문제** ([#267](https://github.com/x-mesh/term-mesh/pull/267)) — pane 안의 프로세스가 `SIGHUP`을 무시하면 terminal surface 정리가 끝없이 기다리면서 모든 창과 control socket까지 멈출 수 있었다. 이제 정상 종료 시간을 먼저 보장한 뒤에도 남은 프로세스만 제한된 시간 안에 정리하므로, 문제 있는 pane을 닫아도 앱이 계속 응답한다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.186.1] - 2026-08-13

### Fixed

- **로컬 workspace의 pane을 끌어도 파란 drop 영역만 보이고 이동하지 않던 문제** ([#265](https://github.com/x-mesh/term-mesh/pull/265)) — v0.186.0에서 relay pane 복사를 추가하면서, 로컬 pane drag가 drop 직전에 내부 상태를 정리하면 외부 drop으로 잘못 분류되어 거부될 수 있었다. 이제 같은 workspace 안의 pane 이동과 workspace 사이 이동 모두 기존 terminal·browser·agent session을 유지한 채 완료된다. relay pane은 계속 복사되고 로컬 pane은 이동되며, 커서도 각각 copy와 move로 구분된다.

- **실패하거나 거부된 drop 뒤 파란 표시가 남던 문제** — drop 결과와 관계없이 mouse-up에서 pane overlay와 tab 삽입 표시를 정리한다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.186.0] - 2026-08-13

**원격 Project가 창이 아니라 호스트에 남는다.** Project를 만든 Mac의 앱을 종료해도 원격 `term-meshd`가 리더·에이전트와 그 배선을 보존한다. 같은 Mac이나 다른 Mac에서 호스트에 다시 연결하면 Projects 목록에서 찾아 정확한 pane들에 다시 붙을 수 있다.

### Added

- **원격 Project를 다른 Mac에서도 이어서 연다** — 지금까지 원격 리더와 에이전트 프로세스는 호스트에서 계속 살아도, 어느 surface가 그 Project의 리더·멤버인지 아는 배선은 만든 Mac의 메모리에만 있었다. 앱을 종료하면 Projects 목록이 비었고, 다른 Mac은 host 아래의 개별 pane만 볼 수 있었다. 이제 호스트가 Project manifest를 영속 저장하고 live surface와 함께 제공한다. 호스트의 `term-meshd`가 떠 있는 한 앱을 종료하거나 다른 Mac으로 옮겨도 Projects에서 다시 열 수 있다.

  viewer에서 Project를 닫는 것은 그 Mac의 화면만 detach한다. 원격 프로세스와 manifest를 실제로 지우는 동작은 Project owner에게만 허용한다. Peer ID를 명시적으로 재생성해도 이전 ID를 제한된 ownership alias로 보존하므로 offline host에 남은 Project가 고아가 되지 않는다.

- **릴레이 pane을 로컬 workspace로 끌어와 함께 본다** ([#262](https://github.com/x-mesh/term-mesh/pull/262)) — 사이드바의 원격 pane을 원하는 로컬 pane이나 tab bar에 drop하면 그 위치에 viewer가 복사된다. 원래 릴레이 pane과 원격 세션은 그대로 유지되므로 여러 workspace에서 같은 작업을 이어서 볼 수 있다.

### Fixed

- **원격 리더가 시작 직후 멈추거나 빠른 팀원 추가를 놓치던 문제** — 리더 launch를 PTY 입력과 분리해 staging하고, remote placement가 진행되지 않으면 다시 시작한다. 리더가 준비되자마자 실행한 `tm-agent add`와 Return 입력도 실제 leader surface에 도착했는지 확인한다.

- **원격 Return 입력이 다른 pane에 전달될 수 있던 문제** — remote Return delivery를 해당 Project의 인가된 leader surface로만 제한한다.

- **Project 복구가 늦으면 다른 viewer의 목록이 갱신되지 않던 문제** — daemon 재시작 뒤 surface가 manifest보다 늦게 살아나도 watcher를 다시 연결하고 roster 변경을 알려준다. 일시적으로 leader/member surface가 보이지 않는 동안 publication도 중단하지 않고 재시도한다.

- **Native agent가 10분 뒤 강제로 종료되던 문제** ([#257](https://github.com/x-mesh/term-mesh/pull/257)) — 정상적으로 오래 작업하는 turn에는 더 이상 기본 absolute timeout을 적용하지 않는다. 응답이 30분 동안 완전히 멈추면 pane에 경고하되 작업 자체는 종료하지 않으며, 명시적인 `--turn-timeout` 설정은 그대로 지원한다.

- **긴 agent 응답이 protocol event 수만큼 30분 timer를 남기던 문제** ([#261](https://github.com/x-mesh/term-mesh/pull/261)) — streaming 중에는 마지막 활동 시각만 갱신하고 silence watchdog 하나만 유지한다. 긴 응답에서도 timer와 메모리가 event 수에 비례해 쌓이지 않는다.

- **사용자 지정 SSH 인증을 쓰는 원격 pane에 붙여넣지 못하던 문제** ([#259](https://github.com/x-mesh/term-mesh/pull/259)) — pane 연결에 사용한 SSH port와 identity file을 remote paste에도 그대로 재사용한다.

- **긴 사이드바 항목이 터미널 위로 넘어오던 문제** ([#258](https://github.com/x-mesh/term-mesh/pull/258)) — 긴 Project·peer·경로·상태 문자열을 사이드바 경계에서 clip해 terminal pane을 가리지 않는다.

- **릴레이 터미널의 링크가 로컬 embedded browser를 바꾸던 문제** ([#256](https://github.com/x-mesh/term-mesh/pull/256)) — 원격 terminal에서 클릭한 링크를 macOS 기본 browser로 안전하게 연다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.185.2] - 2026-08-12

### Fixed

- **원격 프로젝트 리더가 `tm-agent add`로 팀원을 추가하지 못하던 문제** — v0.185.1에서는 리더와 앱이 `team.add_agent`를 허용해도 원격 `term-meshd`의 앞단이 이를 일반 peer 명령으로 잘못 검사해 `method_not_allowed: team.add_agent`로 막았다. 이제 프로젝트·팀에 묶인 leader grant가 있는 경로에서만 agent 추가를 통과시키며, 일반 peer에는 프로세스 생성 권한을 열지 않는다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.185.1] - 2026-08-12

### Fixed

- **Production 앱에서 원격 프로젝트 리더가 열리지 않던 문제** — 긴 시작 명령이 Linux 터미널 입력 한도를 넘으면 명령 끝이 잘려 셸이 `# >`에서 계속 기다렸지만, 앱은 리더가 준비됐다고 표시했다. 이제 긴 시작 내용은 SSH로 안전하게 먼저 옮기고 pane에는 짧은 실행 명령만 보내므로, 원격 리더가 실제 Claude Code 화면까지 열린다.

- **이미 응답한 원격 Native agent에 30초 뒤 잘못된 경고가 뜨던 문제** — 환경 정보도 정상 출력으로 인정해서 `no output from /usr/bin/ssh` 경고가 뒤늦게 나타나지 않는다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.185.0] - 2026-08-12

**원격 프로젝트 안에서 리더와 에이전트가 같은 환경으로 제대로 움직인다.** 프로젝트 pane에서 연 원격 리더가 새 팀원을 붙이지 못하던 권한 경로를 연결했고, 리더만 API key를 못 읽는 상황은 어떤 셸과 설정이 실제로 적용됐는지 화면에서 확인할 수 있게 했다. Native pane을 새로 시작할 때는 이전 대화가 섞이지 않으며, 교체에 실패해도 기존 작업을 잃지 않는다.

### Fixed

- **원격 프로젝트의 리더가 에이전트를 추가하지 못하던 문제** ([#245](https://github.com/x-mesh/term-mesh/pull/245)) — 프로젝트 안의 리더 pane에서 `tm-agent add`를 실행하면 `unknown method: team.add_agent`로 끝났다. 원격 리더의 명령이 앱으로 돌아오는 인가된 통로를 타지 않고 피어 데몬에 직접 닿았기 때문이다. 이제 프로젝트 권한을 가진 리더만 같은 프로젝트·호스트·경로 안에 팀원을 추가할 수 있다. 다른 프로세스를 임의로 띄우는 일반 peer 권한은 열지 않는다.

- **원격 리더와 Native agent가 서로 다른 환경 변수를 읽던 문제** ([#245](https://github.com/x-mesh/term-mesh/pull/245)) — 같은 프로젝트인데 Native agent는 API key를 읽고 리더만 못 읽거나, 반대로 한쪽만 다른 Claude 설정을 쓰는 상태를 사용자가 확인할 방법이 없었다. 이제 둘 다 계정의 login shell → `~/.profile` fallback → `~/.config/term-mesh/agent-env` → peer host 설정 순서로 환경을 만든다. pane과 Live Activity에는 실제 값 대신 셸·설정 파일 상태와 필요한 key의 존재 여부만 보여주고, 리더와 agent가 다르면 경고한다.

- **Native pane을 reload해도 이전 대화가 남거나 실패 중 pane이 죽던 문제** ([#246](https://github.com/x-mesh/term-mesh/pull/246)) — hard reload가 기존 remote surface를 다시 붙잡아 새 세션처럼 보여도 context가 이어질 수 있었다. 이제 새 surface와 session을 먼저 준비한 뒤 교체한다. 새 pane 준비, layout 정리, team roster, grant handoff 중 하나라도 실패하면 새 자원만 되돌리고 기존 pane은 그대로 살려 둔다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.184.0] - 2026-08-12

**실패가 조용히 지나가지 않는다.** 원격 에이전트 턴이 깨져도 빨간 글씨만 남던 자리에 이제 이유가 적히고, 원격 프로젝트 삭제가 마지막 pane에서 막히던 문제도 걷어냈다. CLI 도구가 보내는 데스크톱 알림(OSC 99)은 아예 인식되지 않고 있었는데, 다시 뜬다.

### Fixed

- **CLI 도구가 보내는 데스크톱 알림이 오지 않던 문제** — Claude Code처럼 "다 끝났다"를 터미널로 알리는 도구들은 Kitty의 OSC 99 방식을 쓴다. 그런데 터미널이 그 코드를 **아예 알아보지 못하고 있었다** — `99`를 읽어야 할 자리가 없어서, 보낸 알림은 그대로 버려졌다. 백그라운드 탭에서 작업이 끝나도 알림이 안 오던 이유가 이것이다. 이제 제목과 본문이 나뉘어 오는 긴 알림까지 이어 붙여서 표시한다.

- **원격 native 에이전트가 셸 설정을 못 읽던 문제** — 다른 기기의 에이전트는 그 계정의 로그인 셸로 시작한다. 그런데 데몬이 systemd에서 물려받은 `SHELL=/bin/sh`가 계정의 실제 셸(`chsh`로 zsh를 쓰는 계정이라도)을 덮어써서, `~/.zshenv` 같은 파일을 건너뛰었다. **SSH로 접속하면 보이던 API 키가 에이전트에게만 안 보이는** 상태였고, 그래서 준비 점검은 통과하는데 에이전트만 시작하지 못했다. 이제 `/etc/passwd`의 계정 셸을 먼저 따른다.

  그리고 그 값을 **눈으로 확인할 수 있게 했다.** 프로젝트 만들기 화면과 Settings → Peer Hosts의 호스트 점검이 이제 그 기기가 쓸 셸과, 셸과 무관하게 읽히는 `~/.config/term-mesh/agent-env` 파일의 경로·존재 여부를 함께 보여준다. 값 자체는 읽지 않는다 — 있는지 없는지와 어디에 두면 되는지만 말한다.

- **원격 에이전트 턴이 실패했는데 이유가 안 보이던 문제** — 턴이 깨지면 빨간 `failed` 표시만 남고, 실제 원인(제공자 오류 메시지 같은 것)은 화면 어디에도 나타나지 않았다. 그 내용이 답변 스트림이 아니라 종료 이벤트에만 실려 오는데, 그 자리를 아무도 그리지 않았기 때문이다. 이제 **이미 화면에 나온 내용과 겹치지 않는 부분만 골라** 실패 사유로 붙는다. 자격 증명처럼 보이는 값은 가려진다.

- **에이전트·프로젝트 실패가 Activity에 남지 않던 문제** — pane을 닫으면 실패의 흔적도 함께 사라졌다. 이제 실패한 턴과 **만들지 못한 프로젝트**가 Live Activity 목록에 기록되고, 줄마다 정보·경고·오류가 구분돼서 오류는 로그 수준과 상관없이 항상 보인다.

- **원격 프로젝트를 지울 때 삭제가 중간에 실패하던 문제** — 프로젝트 전용 workspace에 pane이 하나만 남으면, 앱은 그 마지막 pane을 먼저 지우려 했다. 그런데 "마지막 pane은 지우지 않는다"는 규칙에 막혀서, **성공했어야 할 삭제 전체가 실패로 끝났다.** 이제 workspace를 통째로 지우는 쪽에 맡긴다 — 그 안의 pane은 함께 사라지고, 그 바깥에 있는 에이전트 surface만 따로 정리한다.

  판단 근거도 호스트에게 직접 묻는다. 데몬을 올린 뒤에는 예전 방식으로 만든 pane과 새 전용 workspace가 **한 기기에 섞여 있을 수 있어서**, "이 호스트에 전용 workspace가 있다"만으로는 개별 pane의 소속을 알 수 없다. 지금은 그 workspace의 실제 구성을 받아 확인하고, 확인에 실패하면 지우지 않고 그대로 남긴다 — 다시 시도할 수 있도록.

- **CLI로 만든 workspace의 첫 명령이 실행되지 않던 문제** — 화면을 뺏지 않고 workspace를 만들면서 명령을 같이 넘기면(`--no-focus`), 그 workspace는 화면에 올라오지 않아 터미널이 실체화되지 않았고 **명령은 그냥 사라졌다.** 이제 그 명령이 돌 터미널이 준비될 때까지 붙잡아 둔다.

- **아직 시작 중인 pane에 CLI로 키를 보내면 버려지던 문제** — `Ctrl-C`나 Enter를 보냈는데 그 pane의 터미널이 아직 안 올라왔으면 `Surface not ready`로 끝났다. 스크립트 입장에선 성공도 실패도 아닌 상태였다. 이제 **입력을 큐에 담아 두고** 터미널이 뜨는 대로 흘려보낸다. 응답에 `queued` 여부가 함께 온다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.183.0] - 2026-08-12

**다른 기기에 맡긴 일이 내 앱보다 오래 산다.** 원격 에이전트를 그쪽 호스트가 직접 소유하게 되면서, 이 앱을 껐다 켜도 저쪽 작업은 그대로 이어진다. 그리고 원격 리더가 지시문 없이 뜨거나 아무 말 없이 멈추던 문제들을 걷어냈다 — 실패해도 이제는 이유가 남는다.

### Added

- **원격 에이전트를 그 기기가 소유한다** — 지금까지 다른 기기의 native 에이전트는 이 앱이 붙어 있는 동안만 존재했다. 이제 그 호스트가 에이전트의 수명을 갖고 있어서, **이쪽 앱을 종료했다 다시 열어도 저쪽 작업은 끊기지 않는다.** 에이전트에 넘기는 환경 변수(API 키 같은 것)도 **ssh 명령줄에 실리지 않고** 파일로 전달된 뒤 실행 직전에 지워진다 — 명령줄은 그 기기의 다른 프로세스에서도 보이기 때문이다. 이 방식을 지원하지 않는 구버전 호스트에는 그 사실을 알려주고, 팀 메시지를 주고받을 수 없는 호스트라면 팀을 만들기 전에 막는다. 호스트 목록에는 그 기기가 실제로 돌리는 버전과 지원 기능이 함께 보인다.

- **브랜치 칸에서 Tab이 이름을 완성한다** — 프로젝트를 만들 때 브랜치 이름을 끝까지 타이핑해야 했다. 이제 **Tab**을 누르면 셸처럼 완성된다. 후보가 여럿이면 **모두가 일치하는 데까지만** 채운다 — `fea` → `feature/`. 하나로 좁혀지면 끝까지 채운다. 대소문자는 무시하지만 채워지는 이름은 저장소의 표기를 따르므로, 완성된 이름은 그대로 git이 받는 이름이다. 완성할 게 없으면 Tab은 원래대로 다음 칸으로 넘어간다.

- **없는 브랜치를 적었는지 그 자리에서 알려준다** — 지금까지는 있는 브랜치와 없는 브랜치가 똑같이 보였고, 오타는 **몇 초 뒤 `git clone` 안에서** 창이 닫힌 다음에야 드러났다. 이제 저장소에 있는 이름이면 **초록 체크**로, 없는 이름이면 **주황 경고와 기본 브랜치 안내**로 바로 구분된다. 비워 두면 기본 브랜치를 쓰므로 아무 표시도 하지 않는다.

- **쓰이지 않는 원격 데몬을 찾아서 정리한다** — Mac 피어에서 앱이 종료돼도 `term-meshd`는 일부러 남는다(다른 기기가 다시 붙을 수 있게). 그런데 실행 경로에 따라 소켓 위치가 갈리면 다음 앱이 그걸 물려받지 못하고, **아무도 안 쓰는 데몬이 며칠씩 쌓인다.** 눈에 보이지도 않는다. 이제 Edit Peer Host의 **Check Host**가 그런 프로세스를 찾아 pid와 가동 시간까지 알려주고, **Clean Up Daemons…** 로 정리할 수 있다. 판단 기준은 "**그 호스트의 앱이 쓰고 있지 않은** 데몬"이다 — 오래 살았다는 것만으로는 지우지 않고, 앱이 아예 안 떠 있으면 다음 실행이 이어받을 세션일 수 있으므로 아무 판단도 하지 않는다. 리눅스 호스트는 systemd가 데몬을 관리하므로 대상이 아니다.

  같은 점검이 **원격 리더를 띄우기 직전에도** 돈다(추가 접속 없이 기존 준비 점검에 얹었다). 리더 시작이 실패하면 그 사실이 **실패 메시지에 함께 붙는다** — 지금까지는 `rpcTimedOut(listWorkspaces)` 같은 증상만 보였고, 그것만으로 원인을 짚을 수 있는 사람은 없었다.

### Fixed

- **다른 기기에 리더를 만들 때 간헐적으로 멈추던 문제** — 리더는 저쪽 기기에 pane을 하나 더 열어 달라고 요청하고 그게 나타나길 기다린다. 그런데 새로 만든 pane이 **화면에 올라와 있지 않은 workspace**에 생기면 터미널이 실체화되지 않고, 그러면 목록에도 안 잡혀서 요청한 쪽은 10초를 기다리다 포기했다. 기존에 그 workspace를 붙잡아 두는 장치가 있었지만 **첫 pane 하나가 준비되면 바로 손을 놓아서**, 그 뒤에 만들어지는 pane은 보호를 받지 못했다. 타이밍에 따라 되기도 하고 안 되기도 해서 원인을 짚기 어려웠다. 이제 **요청한 그 pane이 준비될 때까지** 붙잡아 둔다. 그리고 실패했을 때 양쪽 모두 이유를 기록한다 — 지금까지는 요청이 조용히 사라져 아무 흔적도 남지 않았다.

- **원격 리더가 지시문 없이 뜨거나 아예 시작하지 못하던 문제** — 리더에게 줄 지시문을 **pane에 타이핑해서** 넘기고 있었다. 7KB짜리 지시문은 base64로 10KB, 명령 14개가 되는데 **터미널 입력 버퍼는 1KB다.** 대부분이 조용히 사라졌고, 앱은 전송이 다 성공했다고 믿었다. 그래서 리더가 빈 지시문으로 시작하거나 화면이 멈춘 채 끝났다. 이제 **SSH로 한 번에 쓰고**, 그 파일이 pane에서 보이는지 pane에게 직접 확인한 뒤, 보이지 않는 호스트에서만(systemd `PrivateTmp` 같은 경우) 타이핑 방식으로 넘어간다. 그 경우에도 명령 사이 간격을 넉넉히 둔다.

- **프로젝트 생성 창에서 "기기가 준비되지 않았다"고만 하고 끝나던 문제** — 원격 기기가 연결되지 않으면 만들기 버튼이 꺼진 채 경고만 떴다. **그 창 안에는 연결할 방법이 없어서**, 사이드바로 나갔다 오면 입력하던 내용이 사라졌다. 이제 그 문장 옆에 **연결/다시 시도 버튼**이 함께 뜬다. 문구도 상황을 구분해서 말한다 — 아직 연결 안 됨, 연결 실패(이유 포함), 연결은 됐지만 도구 위치를 확인하는 중.

- **노트북을 덮어두면 원격 리더가 팀을 잃던 문제** ([#143](https://github.com/x-mesh/term-mesh/issues/143)) — 원격 리더의 권한은 30분마다 갱신되는데, 그 타이머는 **맥이 자는 동안 흐르지 않는다.** 뚜껑을 남은 유효시간보다 오래 닫아두면 깨어났을 때 이미 만료라, 그 pane에서 `tm-agent`가 전부 실패했다. 노트북에선 드문 일도 아니다. 이제 **깨어나는 즉시 갱신**한다. 깨어난 직후엔 네트워크가 아직 안 붙어 있을 수 있어서, 이때 실패해도 팀을 정리하지 않고 다음 정규 갱신에 맡긴다 — 멀쩡한 팀을 네트워크가 늦었다는 이유로 잃지 않도록.

- **⌘W가 마지막 pane에서 창을 통째로 닫던 문제** — ⌘W는 pane을 닫는 키인데, **workspace 하나에 pane 하나**인 상태(새 창을 열면 바로 그 상태다)에서는 그 한 번이 창 전체를 가져갔다. 실행 중인 프로그램이 없으면 묻지도 않고 사라졌다. 이제 마지막 pane을 닫으면 **그 자리에 새 터미널이 열리고 창은 남는다.** 창을 닫는 건 여전히 ⌃⌘W다. workspace가 여럿일 때 마지막 pane을 닫으면 그 workspace가 닫히는 동작은 그대로다.

- **원격 pane을 닫을 때 "Close tab?"이 뜨고 pane이 거기 멈춰 있던 문제** — 원격 pane의 전경 프로그램은 term-mesh가 띄운 relay 도우미다. 터미널 입장에선 **항상 뭔가 실행 중**이라 닫을 때마다 확인 창을 띄웠다. 그런데 그 경고는 사실이 아니다 — 원격 pane을 닫는 건 **이쪽 화면을 닫는 것**이고, 저쪽 셸과 거기서 돌던 것들은 그대로 살아 있으며 데몬이 세션을 들고 있어 다시 붙을 수 있다. 이제 원격 pane은 묻지 않고 닫힌다. 저쪽 프로그램까지 끝내는 건 지금도 "Close All Panes and Disconnect"가 따로 한다.

- **⌘W를 빠르게 여러 번 누르면 터미널이 하나 더 생기던 문제** — 확인 창이 떠 있는 동안 다음 ⌘W가 이미 닫힌 pane을 대상으로 다시 실행돼서, 마지막 pane 자리에 대체 터미널이 중복으로 열릴 수 있었다.

- **정보 화면의 버전·커밋 링크가 엉뚱한 저장소를 가리키던 문제** — 커밋 링크가 `manaflow-ai/term-mesh`로 가 있었다. 그건 Ghostty 포크의 upstream이라 이 앱의 커밋이 아예 없을 수도 있는 곳이다. 이제 **버전을 누르면 그 버전의 릴리즈 노트**로, 커밋을 누르면 `x-mesh/term-mesh`의 해당 커밋으로 간다.

- **원격 폴더 브라우저에서 심볼릭 링크 폴더가 안 보이던 문제** — 호스트가 체크아웃을 링크로 물고 있으면(`/srv/app` → `/mnt/data/app`) 그 폴더가 목록에서 통째로 빠졌다. 같은 경로로 `cd`는 되는데 브라우저에는 빈 폴더로 보이는 상태였다. 이제 링크가 가리키는 곳이 폴더면 폴더로 보여준다. 파일을 가리키는 링크와 끊어진 링크는 그대로 빠진다 — 들어갈 수 없는 경로니까.

- **전용 계정으로 설치하면 데몬이 자기 홈을 못 보던 문제** — `TERMMESH_SERVICE_USER`로 **이미 있는 계정**을 지정했는데 그 계정의 홈이 `/home` 아래면, systemd 하드닝(`ProtectHome`)이 데몬에게서 그 홈을 가렸다. `~/.cache`도 `~/.term-mesh`도 없는 것처럼 보여서, SSH로 붙여넣은 파일을 pane이 못 찾는 상태가 됐다. 이제 하드닝 여부를 **계정이 아니라 홈 위치**로 정한다. 설치 스크립트가 직접 만드는 계정은 `/var/lib/term-mesh`에 살기 때문에 하드닝을 그대로 유지한다.

- **Disconnect Host 후 다시 연결해도 원격 에이전트 pane이 살아나지 않던 문제** — 연결을 끊으면 pane은 화면에 남지만 그 뒤에는 아무것도 없었고, 호스트를 다시 연결해도 그대로 죽어 있었다. 이제 호스트가 돌아오면 그 pane이 **같은 세션에 자동으로 다시 붙는다** — 저쪽 데몬이 그동안의 대화를 되감아 주므로 끊긴 지점부터 이어진다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.182.0] - 2026-08-11

**원격 호스트에서 일이 실제로 되게 하는 릴리즈.** 피어에 프로젝트를 만들 때 경로를 외워서 칠 필요가 없어졌고, 붙여넣은 파일과 리더의 시스템 프롬프트가 pane 쪽에 정말로 도착한다. "Disconnect"가 무엇을 끝내고 무엇을 남기는지도 이제 버튼 이름이 말해 준다.

### Added

- **프로젝트를 만들 때 원격 폴더를 눈으로 보고 고른다** ([#238](https://github.com/x-mesh/term-mesh/pull/238)) — 피어 호스트에 프로젝트를 만들려면 그쪽 경로를 외워서 타이핑해야 했고, 틀렸다는 사실은 만들고 나서야 알았다. 이제 경로 칸 옆의 **Browse…** 가 그 호스트의 폴더 목록을 열고, 타이핑하는 동안에도 후보 폴더가 아래에 뜬다. 상위 폴더로 올라가기, 다시 읽기, "여기에 만들기"가 그 자리에서 된다.

- **에이전트 턴이 언제 끝났는지 보인다** ([#238](https://github.com/x-mesh/term-mesh/pull/238)) — 끝난 턴은 지금까지 "얼마나 걸렸는지"만 말했다. 여러 pane이 아무도 안 보는 사이에 끝나 있으면 **어느 게 먼저 끝났는지, 지금 보는 것이 한 시간 전에 끝난 것인지** 알 방법이 없었다. 이제 끝난 시각이 맨 앞에 온다 — `17:41:06 (2m 14s)`. 24시간제로 고정해서 좁은 pane에서도 폭이 늘지 않고, 옆 pane과 나란히 하나의 시간표로 읽힌다. CLI가 소요 시간을 안 알려주는 경우에도 이제 앱이 직접 재서 채운다.

- **피어 호스트에 지정한 PATH가 무시되지 않고 더해진다** ([#238](https://github.com/x-mesh/term-mesh/pull/238)) — Edit Peer Host에 PATH를 저장해도 통째로 버려졌다. 그런데 준비 검사는 로그인 셸의 PATH까지 훑고 실행은 고정된 여덟 곳만 뒤지기 때문에, `~/.npm-global/bin`이나 `~/bin`, pyenv shim에 있는 CLI는 **검사에서는 있다고 나오고 실행은 못 찾는다** — pane은 열리는데 에이전트가 영영 시작하지 않는 그 화면이다. 이제 저장한 경로가 기본 경로 **뒤에** 붙는다. 뒤인 것이 핵심이다 — 앞에 오면 호스트의 같은 이름 파일이 `/usr/bin`이나 term-mesh가 깔아 둔 CLI를 가릴 수 있다. 특정 실행 파일을 지정하고 싶으면 그 CLI의 절대 경로를 설정하면 된다.

- **아무 말 없이 멈춘 pane이 이유를 말한다** ([#238](https://github.com/x-mesh/term-mesh/pull/238)) — 실패는 늘 보고된다: 종료 코드, 시그널, 끊긴 연결. 보고할 사람이 없는 경우는 하나뿐이다 — **실패하지도, 시작하지도 않은 실행.** 이제 30초 동안 아무것도 도착하지 않으면 pane이 짐작되는 원인을 적는다. 원격 에이전트라면 그 호스트의 실행 PATH에 CLI가 없을 수 있다는 것과 어디서 고치는지까지 함께 알려준다.

### Fixed

- **"Disconnect" 하나가 서로 다른 두 가지 일을 부르던 문제** ([#238](https://github.com/x-mesh/term-mesh/pull/238)) — 사이드바에서 호스트 보기를 그만두는 것과 그 호스트와의 연결을 끊는 것이 같은 단어를 쓰고 있었고, 저쪽 기기의 프로세스가 같이 죽는지 여부는 어디에도 적혀 있지 않았다. 이제 둘은 다른 이름의 다른 동작이다. **Stop Browsing** 은 사이드바에서만 손을 떼고 pane은 전부 그대로 둔다. **Disconnect Host** 는 이쪽 화면(pane·미러·릴레이)을 닫고 연결을 접는다. **어느 쪽도 원격 기기의 프로세스를 끝내지 않는다.** pane은 자리를 지키며 재연결을 제안하고, 다시 연결하면 낡은 통로를 되살리는 대신 새 연결을 연다.

- **원격 리더가 시스템 프롬프트 없이 뜨던 문제** ([#238](https://github.com/x-mesh/term-mesh/pull/238)) — 프롬프트 파일은 SSH 점검 과정이 쓰고 pane이 읽었는데, 이 둘이 늘 같은 파일 시스템인 것은 아니다. `PrivateTmp`를 쓰는 시스템 서비스나 컨테이너에서는 **SSH 쪽에는 있고 pane 쪽에는 없는** 파일이 되고, 리더는 프롬프트 없이 시작했다. 이제 CLI를 실행할 그 셸이 프롬프트를 직접 만들고, 길이가 맞지 않으면 아예 실행하지 않는다.

- **원격 pane에 붙여넣은 파일을 에이전트가 못 찾던 문제** ([#238](https://github.com/x-mesh/term-mesh/pull/238)) — 붙여넣은 파일은 `/tmp/term-mesh-paste`로 갔는데, 이 경로가 하나의 폴더인 것은 양쪽이 `/tmp`를 공유할 때뿐이다. `PrivateTmp=true`에서는 두 개다 — SSH가 만든 파일을 pane은 자기 `/tmp`에서 찾았고, 에이전트는 없는 경로를 받았다. 이제 접속 계정의 캐시 폴더를 쓴다. 설치 스크립트도 접속 계정을 그대로 따라가도록 맞췄다 — `sudo` 설치는 `SUDO_USER`, root 직접 접속은 root이며, `TERMMESH_SERVICE_USER`로 지정하면 그 값이 우선한다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.181.0] - 2026-08-11

**원격 pane이 설치해 둔 명령어를 찾는다.** 같은 호스트에서 에이전트는 `claude`를 잘 실행하는데 바로 옆 터미널 pane에서는 "command not found"가 뜨던 문제 — 둘이 서로 다른 규칙으로 PATH를 만들고 있었다. 그리고 리눅스 피어에 root로 붙었을 때 데몬이 연결을 거부하면서 아무 이유도 말하지 않던 문제를 고쳤다.

### Fixed

- **원격 pane에서 `claude`, `codex`, `git-kit`을 못 찾던 문제** ([#237](https://github.com/x-mesh/term-mesh/pull/237)) — 에이전트 pane은 term-mesh가 정해 준 PATH로 뜨지만, **터미널 pane은 로그인 셸이 만든 PATH를 그대로 받는다.** 그런데 `~/.local/bin`을 PATH에 넣는 코드는 대개 `.bashrc`에 있고, 로그인 셸은 그 파일을 읽지 않는다. 그래서 `~/.local/bin`에 명령어를 다 깔아 둔 호스트에서도 **에이전트는 전부 찾고 터미널 pane만 하나도 못 찾는** 상태가 됐다.

  이제 `~/.local/bin`이 있으면 pane의 PATH 앞에 붙는다. 덮어쓰는 게 아니라 앞에 붙이는 것이라, 프로필이 추가하던 경로는 그대로 남는다. 호스트에 PATH를 직접 지정해 뒀다면 그 값을 건드리지 않는다.

- **피어 호스트 진단이 pane의 셸과 PATH를 알려준다** ([#237](https://github.com/x-mesh/term-mesh/pull/237)) — 명령어가 분명히 설치돼 있는데 pane에서만 안 되는 상황에서, 지금까지는 왜인지 알 방법이 없었다. 이제 Edit Peer Host의 진단이 **그 호스트의 pane이 쓸 셸과 그 셸이 만드는 PATH를 읽어 오고**, 명령어가 그 PATH에 없는 곳에 있으면 어디에 있는지와 함께 알려준다.

- **리눅스 피어에 root로 붙으면 연결이 조용히 끊기던 문제** ([#237](https://github.com/x-mesh/term-mesh/pull/237)) — 설치 방식에 따라 데몬이 전용 계정으로 도는데, root로 접속하면 **데몬이 그 연결을 거부했다.** 화면에는 아무 이유도 뜨지 않고 연결만 끊겼다 — 이유를 아는 건 그 호스트의 데몬 로그뿐이었다.

  연결이 되던 경우에도 문제가 있었다: 프로젝트는 접속 계정으로 준비되는데 pane은 데몬 계정으로 실행돼서, root로 만든 작업 폴더를 pane에서 쓰지 못했다. 이제 **설치를 실행한 계정이 곧 데몬 계정**이 된다. 전용 계정으로 격리하고 싶으면 설치할 때 `TERMMESH_SERVICE_USER`로 지정하면 된다.

  진단에도 이 어긋남이 뜬다 — 접속 계정과 데몬 계정이 다르면 pane이 파일을 못 쓰기 전에 미리 알려준다.

- **고장 난 데몬을 재설치할 수 없던 문제** ([#237](https://github.com/x-mesh/term-mesh/pull/237)) — "Reinstall term-meshd…"는 Test Relay가 먼저 성공해야 눌리는 버튼이었다. 그런데 이 버튼이 필요한 상황은 대개 **데몬이 자기 상태 검사조차 통과하지 못하는 때**다. 이제 저장해 둔 호스트라면 Test Relay 없이도 재설치할 수 있다.

- **타이틀바의 호스트 수치가 넘칠 때** ([#223](https://github.com/x-mesh/term-mesh/pull/223)) — 공간이 부족하면 글자가 잘리는 대신 항목을 그룹 단위로 접는다.

### Changed

- **사이드바에서 보고 있는 원격 workspace가 덜 튄다** ([#235](https://github.com/x-mesh/term-mesh/pull/235)) — 지금 보고 있는 workspace 카드만 호스트 색을 원색 그대로 칠하고 있었다. 그래서 **그 카드를 품고 있는 호스트 이름 줄보다 카드가 세 배 밝았고**, 피어가 하나만 연결돼도 사이드바가 어수선해 보였다.

  이제 상태별 밝기 차이를 좁혀서 어느 것도 혼자 빛나지 않는다. "보고 있음"은 면 전체를 칠하는 대신 카드 테두리로 표시한다 — 선은 밝기와 무관하게 눈에 띄고, 카드가 클수록 강조가 커지지도 않는다. 배경이 어두워진 만큼 그 위의 작은 글씨도 읽기 쉬워졌다. 호스트 이름 줄은 조금 높아졌다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.180.0] - 2026-08-11

**에이전트 팀이 드디어 서로 말을 한다.** native 방식으로 띄운 에이전트끼리는 메시지도, 작업 지시도 닿지 않았다 — 붙어 있는 것처럼 보였을 뿐이다. 그리고 원격 에이전트가 피어 호스트에서 직접 살 수 있게 됐다. 답이 쏟아지는 동안 화면이 따라 내려가지 않던 문제도 고쳤다.

### Added

- **원격 에이전트가 피어 호스트에서 직접 산다** ([#227](https://github.com/x-mesh/term-mesh/pull/227), [#228](https://github.com/x-mesh/term-mesh/pull/228), [#229](https://github.com/x-mesh/term-mesh/pull/229)) — 지금까지 다른 기기의 에이전트는 그쪽 셸을 빌려 쓰는 터미널이었다. 이제 그 호스트의 데몬이 에이전트를 직접 소유하고, 내 화면에는 다른 native 에이전트와 똑같은 pane으로 그려진다 — 답변이 흐르고, 도구 호출이 접히고, 파일 수정이 diff로 보인다. `tm-agent add <역할> --host <호스트>` 한 줄이면 된다.

  피어에서 도는 워커는 `tm-agent reply`로 결과를 돌려보낸다. 그 외의 팀 명령(`msg send`, `inbox`, `task`)은 그쪽 호스트에서 실패하는 게 정상이다 — 그 기기의 데몬은 이쪽 팀을 모른다. 그래서 워커에게 전할 내용은 전부 reply 본문에 담아야 한다.

- **리눅스 호스트에 `tm-agent-bridge`를 함께 설치한다** ([#225](https://github.com/x-mesh/term-mesh/pull/225)) — codex나 kiro를 피어에서 돌리려면 그 다리 프로그램이 저쪽에 있어야 하는데, 없어도 아무 말이 없었다. 이제 설치 스크립트가 같이 얹고, 빠져 있으면 피어 호스트 편집창에서 그렇게 말해 준다.

### Fixed

- **native 에이전트끼리 메시지가 닿지 않던 문제** ([#226](https://github.com/x-mesh/term-mesh/pull/226), [#230](https://github.com/x-mesh/term-mesh/pull/230)) — 워커 pane을 띄울 때 **어느 팀 소속인지를 알려주지 않았다.** 그래서 pane 안의 `tm-agent`는 자기 팀을 찾지 못하고 마지막 수단인 `live-team`이라는 이름으로 넘어갔는데, 그건 존재하지 않는 팀이다. 결과적으로 에이전트끼리 보내는 모든 메시지가 `Agent 'x' not found in team 'live-team'`으로 실패했고, 같은 누락으로 실행 경로까지 빠져 `tm-agent` 명령 자체를 찾지 못하는 경우도 있었다.

  리더 pane은 다른 경로로 만들어져 늘 멀쩡했기 때문에, 겉보기에는 팀이 정상으로 보였다 — 리더가 지시를 내리는 것까지는 됐다.

- **여러 에이전트가 동시에 답할 때 화면이 바닥을 따라가지 않던 문제** ([#231](https://github.com/x-mesh/term-mesh/pull/231)) — 답이 흐르는 pane은 늘 맨 아래에 붙어 있어야 하는데, 여러 pane이 한꺼번에 답하기 시작하면 **아무도 스크롤을 건드리지 않았는데 따라가기가 풀렸다.** 다섯 개가 동시에 답하는 동안 측정해 보니 화면 갱신의 절반 이상이 스크롤 없이 지나갔고, "Latest" 버튼이 떴다 사라지기를 150번 넘게 반복했다.

  화면이 얼마나 자랐는지 재는 시점과 그것을 판단하는 시점이 어긋난 것이 원인이었다. 고치고 나니 따라가기가 한 번도 풀리지 않고, 덤으로 화면 갱신 비용도 절반 아래로 떨어졌다 — 그 "Latest" 버튼이 붙었다 떨어질 때마다 화면을 다시 계산하고 있었기 때문이다.

- **에이전트 대화를 읽을 때 비밀번호·토큰이 그대로 보이던 문제** ([#231](https://github.com/x-mesh/term-mesh/pull/231)) — 도구 호출 줄에서는 자격증명을 가리고 있었지만, **에이전트가 그 값을 자기 답변에 옮겨 적으면 그대로 새어 나왔다.** 개인 키는 더 나빴다 — 첫 줄만 가려지고 정작 중요한 본문이 남았다. 이제 답변·지시문·알림 줄까지 모두 같은 기준으로 가려지고, 개인 키는 본문까지 통째로 사라진다.

### Changed

- **사이드바 여유 공간 표시를 툴팁으로 옮겼다** ([#224](https://github.com/x-mesh/term-mesh/pull/224)) — 호스트 이름 옆에 늘 붙어 있던 숫자가 목록을 어지럽혔다. 이제 마우스를 올렸을 때만 보이고, 정말 부족할 때는 경고 배지가 대신 눈에 띈다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.179.0] - 2026-08-10

**맥을 호스트로 내줄 때 제 몫을 한다.** 지금까지 맥 호스트는 자기 부하를 한 번도 보고하지 않았고, 원격 pane에는 정체불명의 글자를 흘려보냈다. 그리고 개발용 빌드를 한 번 켜는 것만으로 설치해 둔 앱의 터미널 설정과 원격 연결이 조용히 망가지던 문제 — 원인은 두 빌드가 같은 파일과 같은 소켓을 공유하고 있었기 때문이다.

### Added

- **맥 호스트도 자기 부하를 보고한다** ([#218](https://github.com/x-mesh/term-mesh/pull/218)) — 리눅스 피어에 붙으면 제목줄에 부하와 메모리가 뜨는데, **맥에 붙으면 그 자리가 비어 있었다.** 더 조용한 손해는 사이드바의 디스크 부족 경고였다 — 맥 호스트에서는 디스크가 아무리 차도 그 배지가 한 번도 켜질 수 없었다. 이제 맥 호스트도 부하·CPU 수·메모리·남은 디스크·네트워크를 보낸다.

  수치는 이미 옆에서 재고 있던 것을 가져다 쓴다 — 앱과 함께 도는 데몬이 리소스 모니터를 위해 전부 샘플링하고 있으므로 두 번째 측정기를 띄우지 않는다. 덕분에 이 측정이 앱의 화면 갱신을 방해하지도 않는다.

- **어떤 버튼도 뜨지 않던 호스트에 재설치가 생겼다** ([#215](https://github.com/x-mesh/term-mesh/pull/215)) — 피어 호스트 편집창의 설치·업데이트 버튼은 모두 "저쪽이 몇 버전인가"에 달려 있었다. 그래서 버전을 알아내는 데 실패하면 **호스트가 몇 릴리즈나 뒤처져 있어도 손 쓸 방법이 화면에서 통째로 사라졌다.** 이제 접속이 확인된 호스트에는 버전과 무관하게 "Reinstall term-meshd…"가 뜬다.

  연결은 되는데 인사가 거부되는 호스트도 처음으로 이 경로에 들어온다 — 그건 대개 데몬이 너무 낡아 지금 방식을 못 알아듣는 경우이고, 재설치가 바로 그 해답이다.

### Fixed

- **원격 pane 프롬프트에 `ghostty 1.3.2-…` 같은 글자가 끼어들던 문제** ([#220](https://github.com/x-mesh/term-mesh/pull/220)) — 프로그램이 터미널에 "너는 무슨 터미널이냐"고 물으면, 중계되는 pane에서는 그 질문이 **양쪽 터미널에 모두 닿아 둘 다 답했다.** 호스트 쪽 답은 곧바로 도착하지만 내 쪽 답은 네트워크를 건너오느라 늦고, 그때쯤 물어본 프로그램은 이미 끝나 있다. 그래서 그 답이 셸 프롬프트에 사용자가 친 글자처럼 남았다. 이제 맥 호스트가 그 질문을 내 쪽으로 넘기지 않는다 — 호스트 쪽 진짜 터미널이 이미 제대로 답하고 있으므로 잘못된 것은 두 번째 답뿐이었다.

  다시 붙을 때 되감아 보내주는 출력에도 같은 처리를 했다. 붙는 순간 저장돼 있던 질문이 나중에 그대로 재생되면, 원인에서 더 멀어진 자리에서 같은 글자가 나타났다.

- **개발용 빌드를 켜면 설치해 둔 앱의 터미널 설정이 뒤바뀌던 문제** ([#216](https://github.com/x-mesh/term-mesh/pull/216)) — macOS는 빌드마다 설정을 따로 보관하는데, 그 설정으로 만들어 내는 **터미널 설정 파일은 한 곳을 공유하고 있었다.** 그래서 자기 설정이 텅 빈 개발용 빌드가 그 빈 값으로 파일을 다시 써 버리고, 설치해 둔 앱은 아무도 고른 적 없는 터미널 설정을 물려받았다. 켜기만 해도 그렇게 됐다.

  분할 화면의 흐린 정도가 갑자기 완전히 투명해졌다면 이게 원인이다 — 값을 읽을 때 "저장된 적 없음"과 "0으로 저장함"을 구별하지 못해, 한 번도 건드리지 않은 설정이 0으로 기록됐다. 이제 빌드마다 자기 파일을 갖고, 처음 실행할 때 기존 값을 복사해 오므로 지금 쓰던 설정은 그대로 유지된다.

- **한 대에 두 빌드가 있으면 원격 연결이 엉뚱한 쪽에 붙던 문제** ([#219](https://github.com/x-mesh/term-mesh/pull/219)) — 피어 서버가 쓰는 통신 창구도 모든 빌드가 같은 이름을 썼다. 나중에 켠 쪽이 그 이름을 조용히 빼앗고, 먼저 켠 쪽은 아무도 닿을 수 없는 창구를 붙잡은 채 살아 있었다 — 실패한 것도 아니고 실패했다고 말하지도 않았다. 그 결과 **이미 붙어 있던 화면은 한쪽 앱과, 새로 붙는 것은 다른 앱과 이야기했고**, pane 7개짜리 작업 공간이 2개로 보였다.

  이제 설치한 앱만 기존 이름을 지키고(다른 기기에 저장해 둔 접속 정보가 그 이름을 가리키고 있으므로) 나머지 빌드는 각자 자기 이름을 갖는다. 이름이 이미 쓰이고 있으면 빼앗지 않고 물러나며, 자동 시작이라 조용히 넘어가던 경우에도 **왜 서버가 안 켜졌는지 이제 말해 준다.**

- **Disconnect가 원격 pane을 전부 닫아 버리던 문제** ([#219](https://github.com/x-mesh/term-mesh/pull/219)) — 원래 두 개였던 메뉴가 하나로 합쳐지면서, 안전한 쪽(내 쪽 연결만 끊고 호스트의 작업은 그대로 두는 것)이 사라지고 강제 종료가 "Disconnect"라는 이름으로 올라왔다. 확인 창도 함께 없어졌다. 그래서 평소처럼 연결을 끊었다가 **피어에서 돌던 pane 5개가 닫혔다.** 이제 **Disconnect**(내 쪽만 끊음 — 다시 붙으면 작업이 그대로 있다)와 **Force Disconnect (Close All Panes)**(확인 창을 거쳐 전부 닫음)가 다시 따로 있고, 확인 창은 원격 작업이 어떻게 되는지 분명히 적어 준다.

- **호스트가 7개라고 말하는 pane이 2개로 보이던 문제** ([#219](https://github.com/x-mesh/term-mesh/pull/219)) — 내 쪽에서 pane 하나가 사라져도 호스트는 그 화면을 계속 보고하는데, 그 어긋난 기록을 아무도 치우지 않았다. 그 기록 하나 때문에 두 가지가 동시에 망가졌다: 없어진 자리에 다시 붙지 않았고, 그 자리를 기준으로 나뉘어 있던 분할 화면이 통째로 접혔다. 화면을 다섯 번 연속 다시 맞춰도 회복되지 않았다 — 회복할 수단 자체가 없었다. 이제 화면을 맞추기 전에 그 기록을 먼저 정리한다.

- **버전 조회가 막혀도 업데이트 경로가 살아 있다** ([#215](https://github.com/x-mesh/term-mesh/pull/215)) — GitHub에 로그인 없이 물어보는 횟수에는 시간당 상한이 있고, 그걸 넘기면 남은 시간 동안 거절당한다. 그러면 피어 호스트가 "server version unknown"으로 뜨면서 설치와 업데이트가 함께 사라졌다. 실제로 0.170.2를 돌리는 호스트가 v0.178.0이 나온 뒤에도 그 상태로 방치돼 있었다. 이제 상한을 쓰지 않는 다른 길로 최신 버전을 알아낸다.

- **알 수 없는 호스트에 설치 버튼이 뜨지 않던 문제** ([#215](https://github.com/x-mesh/term-mesh/pull/215)) — 데몬이 없는 호스트에 설치 버튼을 띄우려면 그 호스트가 리눅스임을 두 번째 접속으로 확인해야 했다. 그 확인이 시간을 넘기거나 로그인 메시지에 묻히면 **평범한 리눅스 호스트에 설치 버튼이 아예 없었다.** 이제 맥이라고 확인된 호스트만 제외하고, 나머지는 버튼을 띄워 설치 스크립트가 직접 답하게 한다 — 안 되면 안 된다고 말하고 다시 시도할 수 있지만, 버튼이 없는 건 되돌릴 방법이 없다.

- **부하를 잴 수 없는 호스트에 2초마다 계속 물어보던 문제** ([#218](https://github.com/x-mesh/term-mesh/pull/218)) — 데몬이 안 돌고 있는 호스트는 영원히 답하지 못하는데, 앱은 그래도 2초마다 계속 물었다 — 아무도 받지 못할 수치를 위해서다. 이제 답이 없으면 간격을 최대 30초까지 늘리고, 한 번이라도 답하면 곧바로 원래 간격으로 돌아온다. 아무도 보고 있지 않아서 안 보내는 경우와 잴 수 없어서 못 보내는 경우를 구별하므로, 놀고 있던 호스트가 다음 접속자에게 느려진 채로 나타나지 않는다.

- **부하를 재는 일이 pane 여는 일을 밀어내던 문제** ([#218](https://github.com/x-mesh/term-mesh/pull/218)) — 부하 수치를 읽는 요청이 pane을 띄우고 붙이고 멈추는 작업과 같은 줄에 서 있었다. 2초마다 오는 그 요청이 최대 5초를 기다릴 수 있었으니, 하필 그때 pane을 열면 그만큼 늦어졌다. 이제 별도 줄에서 처리하고 기다림도 2초로 줄였다 — 수치는 최신일 때만 값어치가 있어서, 5초 기다려 얻은 값은 어차피 버려질 것이었다. 같은 자리에 있던, 요청 번호를 두 곳에서 동시에 매기면 어긋날 수 있는 문제도 함께 고쳤다.

- **연결된 호스트가 늘어날수록 사이드바가 괜히 바빠지던 문제** ([#218](https://github.com/x-mesh/term-mesh/pull/218)) — 호스트는 부하가 그대로여도 2초마다 수치를 보내는데, 앱은 그때마다 화면에 바뀔 것이 있는지 다시 계산했다. 이제 **화면에 실제로 그려지는 숫자가 움직였을 때만** 다시 그린다. 탭 단축키 힌트의 폭도 매번 새로 재던 것을 한 번만 재도록 바꿨다 — 글자와 글꼴이 변하지 않으므로 답이 달라질 수 없다. 붙은 호스트와 탭이 많을수록 차이가 커진다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.178.0] - 2026-08-09

**term-mesh가 한국어로 말한다.** 메뉴바, 설정, 피어 메뉴, 그리고 무언가 잘못됐을 때 뜨는 알림창까지. macOS 언어를 그대로 따라가고, 원하면 앱 안에서 따로 고를 수 있다. 그리고 원격 pane이 훨씬 잘 버틴다 — 끊겨도 스스로 다시 붙고, 되붙는 동안 화면이 두 번 찍히지 않는다.

### Added

- **한국어** ([#200](https://github.com/x-mesh/term-mesh/pull/200)) — macOS를 한국어로 쓰고 있으면 term-mesh도 한국어로 뜬다. 설정 → 앱 → 언어에서 **시스템 설정 / English / 한국어** 중에 직접 고를 수도 있다. 언어 이름은 늘 그 언어로 적혀 있다 — 읽을 수 없는 언어를 잘못 골랐을 때 돌아올 길을 남겨두기 위해서다.

  번역이 닿는 곳은 화면 전체다. 메뉴바와 그 아래 하위 메뉴, 설정의 모든 행과 설명문, 피어 메뉴, 터미널 찾기 바, 그리고 연결이 실패했을 때 뜨는 알림창까지. **번역되지 않는 것도 의도한 것이다** — 모델 이름(Sonnet, Opus), CLI 이름(Claude, Codex), 기기·프로젝트 이름, 경로, 포트는 데이터이지 문구가 아니므로 그대로 둔다.

  설정 검색도 한국어로 된다. `테마`를 치면 테마 항목이 나온다 — 검색어를 카탈로그에서 거꾸로 되짚어 영어 키워드로 옮기기 때문에, 새로 번역이 추가되면 그 항목은 자동으로 검색된다.

### Fixed

- **원격 pane에 Ghostty 버전 문자열이 입력으로 섞이던 문제** ([#201](https://github.com/x-mesh/term-mesh/pull/201)) — 원격 pane에서 Claude를 시작하면 터미널 종류를 묻는 질의를 보낸다. 그 질문이 로컬 Ghostty까지 도달해 버려서, Ghostty가 자기 버전으로 답하고 그 답이 **원격 셸에 사용자가 친 글자처럼 들어갔다**. 이제 원격 데몬이 그 질의를 중간에서 받아 스스로 답한다.

- **원격 Codex에서 Shift+Enter가 줄바꿈으로 먹힌다** ([#202](https://github.com/x-mesh/term-mesh/pull/202)) — Ghostty는 kitty 키보드 프로토콜이 꺼져 있을 때 Shift+Enter를 다른 형태로 보내는데, 원격 편집기가 그것을 줄바꿈으로 알아듣지 못했다. 이제 두 형태 모두 같은 줄바꿈으로 전달된다.

- **다시 붙을 때 화면이 두 번 찍히던 문제** ([#202](https://github.com/x-mesh/term-mesh/pull/202)) — 연결이 끊겼다 되붙는 동안, 옛 연결이 마지막으로 뱉은 출력과 새 연결이 되감아 보내주는 출력이 **둘 다** 그려졌다. 이제 되붙는 그 순간을 경계로 삼아 한 번만 그린다. 되붙기가 실패하면 붙잡아 둔 출력을 순서대로 되돌려 놓으므로 화면이 비지 않는다.

- **원격 pane이 끊겨도 죽지 않는다** ([#203](https://github.com/x-mesh/term-mesh/pull/203)) — 전송이 끊기면 pane이 그대로 끝났다. 이제 같은 자리에서 같은 원격 surface로 다시 붙는다. 재시도 간격은 점점 늘어나 최대 30초이고, 그동안 pane에 다시 연결 중이라는 배너가 뜬다 — 기다리기 싫으면 거기서 pane을 닫으면 된다.

  받는 쪽이 잠깐 밀렸을 때 **멀쩡한 호스트를 죽은 것으로 오해하던 문제**도 같이 고쳤다. 심장박동 신호를 계속 읽도록 바뀌었고, 대신 쌓이는 출력에 상한을 뒀다. 상한을 넘으면 오래된 화면 출력만 버리고 — 그건 기존의 간격 복구가 알아서 메운다 — 오류나 종료 같은 신호는 버리지 않는다.

## [0.177.0] - 2026-08-08

**다른 머신에 프로젝트를 만드는 일이 실제로 된다.** 지금까지는 workspace만 생기고 리더가 조용히 안 나타났다. 그리고 그 머신에서 term-mesh를 종료해도 프로젝트가 끝나지 않는다 — 다시 켜면 하던 일이 그대로 있다.

### Added

- **피어에서 term-mesh를 꺼도 프로젝트가 계속 산다** ([#197](https://github.com/x-mesh/term-mesh/pull/197)) — 다른 머신에 올린 프로젝트는 그 머신의 term-mesh를 종료하는 순간 같이 끝났다. 리더도 에이전트도 그 앱의 프로세스 안에만 있었기 때문이다. 이제 피어를 제공하는 머신에서는 백그라운드 데몬이 세션을 들고 있고, 앱은 그 데몬에 붙었다 떨어질 뿐이다. 앱을 껐다 켜면 같은 데몬을 다시 잡아 하던 작업이 그대로 이어진다.

  **원격 에이전트를 계속 붙잡아 두려고 릴레이를 만든 것과 같은 이유다** — 리더만 살아 있으면 어느 머신에서 접속하든 프로젝트를 이어갈 수 있어야 하고, 그 머신 자신에서도 이어갈 수 있어야 한다.

- **일을 들고 있는 머신에서 그 일이 보인다** ([#197](https://github.com/x-mesh/term-mesh/pull/197)) — 세션을 실제로 돌리고 있는 머신이 그것을 볼 수 없는 유일한 곳이었다. 다른 맥에서는 보이는데 정작 그 맥에서는 workspace만 있고 팀이 없었다. 이제 데몬이 들고 있는 세션마다 pane이 열린다. 시작할 때 한 번만 확인하는 게 아니라 계속 확인하므로, 앱을 켜 둔 상태에서 다른 머신이 만든 세션도 몇 초 안에 나타난다. 필요 없는 pane을 닫으면 닫힌 채로 있는다.

### Fixed

- **피어에 프로젝트를 만들면 리더가 실제로 뜬다** ([#196](https://github.com/x-mesh/term-mesh/pull/196)) — 다른 머신을 골라 프로젝트를 만들면 workspace는 생기는데 리더 pane이 조용히 나타나지 않았다. 원인은 하나가 아니라 일곱 개가 겹쳐 있었고, 그중 가장 깊은 것 때문에 **원격 리더는 지금까지 한 번도 자기 팀에 명령을 내려본 적이 없었다** — 팀 권한을 발급한 머신이 아니라 중계하는 쪽에서 검사하고 있었기 때문에, 원격 리더가 `tm-agent`로 무엇을 하든 거절당했다. 이제 발급한 곳에서 검사한다.

  나머지도 각각 리더를 조용히 죽이던 것들이다. 리더 pane이 자기 팀 이름을 브리핑에서 못 받았고(Claude가 아닌 리더의 경우), 리더가 붙을 소켓 경로가 주입되지 않았으며, `tm-agent`가 PATH에 없는 호스트에서는 이름만으로 실행되지 않았다. 원격 멤버는 프로젝트 workspace가 아니라 엉뚱한 곳에 붙었고, 방금 만들어진 workspace는 pane이 실재하기 전에 보고돼 아무것도 없는 것처럼 보였다.

- **프로젝트 생성이 실패하면 실패했다고 말한다** ([#196](https://github.com/x-mesh/term-mesh/pull/196)) — 지금까지는 생성 창이 그냥 닫히고, 반쯤 만들어진 프로젝트만 남았다. 어디까지 됐는지, 왜 멈췄는지 알 방법이 없었다. 이제 창이 열린 채로 무엇이 붙지 못했는지 보여주고, 기다리다 시간이 넘으면 **재시도 / 그만 / 문제 해결** 중에서 고르게 한다.

- **Retry가 실제로 다시 시도한다** ([#196](https://github.com/x-mesh/term-mesh/pull/196)) — "재시도"를 눌러도 아무것도 다시 붙지 않았다. 같은 이름의 팀이 이미 있으면 그것을 성공으로 보고 창을 닫았기 때문이다 — 실패해서 반쯤 남은 바로 그 팀인데도. 이제 리더가 살아 있는지, 참여하기로 한 멤버가 다 왔는지 확인하고, 빠진 것만 다시 붙인다. 리더만 확인하던 것도 같이 고쳤다: 리더는 멀쩡한데 에이전트 두 명이 안 온 경우도 성공으로 보고하고 있었다.

- **취소한 프로젝트가 뒤늦게 pane을 만들던 문제** ([#196](https://github.com/x-mesh/term-mesh/pull/196)) — 생성이 시간을 넘겨 "정리하고 닫기"를 눌러도, 그 사이 진행 중이던 원격 접속은 계속 살아 있었다. 정리가 끝난 뒤에 도착하면 이미 지운 프로젝트에 pane과 원격 프로세스를 새로 만들었고, 그것들은 아무도 정리하지 않았다.

- **격리 없이 도는 작업을 조용히 넘어가지 않는다** ([#196](https://github.com/x-mesh/term-mesh/pull/196)) — 에이전트에게 작업을 나눠줄 때 각자 별도 작업 폴더를 쓰게 되어 있는데, 그 기능을 담당하는 도구(`git-kit`)가 없는 호스트에서는 그냥 공유 폴더에서 실행됐다. 화면에 한 줄 뜨고 끝이라 작업 목록만 봐서는 알 수 없었고, 동시에 도는 에이전트끼리 같은 파일을 덮어쓸 수 있었다. 이제 그 작업에 "격리 없이 실행됨"이 기록으로 남는다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.176.1] - 2026-08-07

**터미널만 밝게 나오던 문제를 고쳤다.** 사이드바는 어두운데 터미널 배경만 흰색으로 남던 경우다.

### Fixed

- **Light/Dark 설정이 터미널에도 적용된다** — Settings에서 터미널 테마를 지정해 두었다면, 앱의 Light/Dark 설정을 무시하고 **macOS 시스템 외형**을 따라가고 있었다. 맥이 라이트 모드이고 term-mesh를 다크로 써 왔다면 — 이 설정이 존재하는 이유가 바로 그 경우인데 — 사이드바와 Review Board만 어두워지고 터미널은 밝게 남았다.

  지정한 테마는 밝은 것과 어두운 것 두 벌을 넘기게 되어 있었고, 그중 무엇을 쓸지는 터미널이 시스템 외형을 보고 정했다. 앱의 설정을 강제하던 파일은 "지정 테마가 색을 책임진다"는 이유로 스스로 지워지고 있었는데, 색은 책임져도 **둘 중 무엇을 쓸지는 책임지지 않았다.**

  이제 Light나 Dark를 고르면 그 한 벌만 넘긴다. System을 고른 경우에만 두 벌을 넘겨 시스템 외형을 따라간다.

  **업그레이드할 때마다 다시 나타나던 이유**도 같이 고쳤다 — 시작할 때 이 설정을 다시 쓰지 않아서, 예전 버전이 남긴 값이 그대로 살아 있었다.

## [0.176.0] - 2026-08-07

**에이전트를 여러 명 띄워 두면 앱 전체가 무거워지던 문제를 고쳤다.** 답변이 흐르는 동안 term-mesh가 화면을 다시 그릴지 판단하느라 쓰던 시간이 줄었다. 창을 옮기거나 pane 하나를 확대해 다른 에이전트가 가려지면, 가려진 쪽은 이제 아무 비용도 내지 않는다.

### Changed

- **에이전트가 여러 명 동시에 답하는 동안 앱이 눈에 띄게 가벼워진다** — 에이전트 열 명이 답변을 쏟아내는 상태에서 term-mesh가 화면 갱신을 준비하는 데 쓰던 작업량이 이전 버전의 40% 아래로 내려갔고, 메인 스레드가 노는 비율은 46%에서 74%로 올라갔다. 답변이 도착할 때마다 앱이 화면 전체를 훑으며 "이건 다시 그려야 하나"를 되묻던 것이 원인이었고, 이제는 실제로 바뀐 곳만 되묻는다.

- **보이지 않는 에이전트 pane은 아무 일도 하지 않는다** — 다른 워크스페이스로 넘어가거나 pane 하나를 확대해 가려 두면, 가려진 에이전트의 대화 내용은 갱신을 멈춘다. 그 상태에서 앱이 쓰는 작업량이 3분의 1 아래로 떨어진다. 에이전트 자체는 계속 일하고 답변도 하나도 잃지 않는다 — 돌아오면 그동안 쌓인 내용이 한 번에 채워지고, 사이드바의 "작업 중" 표시도 가려진 동안 그대로 살아 있다.

  가려진 pane 열 개가 각자 "나 바뀌었어"라고 알리면 앱은 프레임마다 열 곳을 전부 확인했고, 결론은 매번 "그릴 것 없음"이었다. 그 확인 자체가 비용이었다.

- **Review Board가 목록을 다시 그리는 방식** — 태스크가 하나 바뀔 때마다 목록 전체를 다시 계산하고 정렬하던 것을, 바뀐 줄만 다시 그리도록 바꿨다. 태스크가 많을수록 차이가 커진다.

- **뒤에 있는 터미널의 제목 변경** — 보고 있지 않은 터미널의 제목이 바뀔 때마다 사이드바 전체가 깨어나던 것을, 앞으로 나올 때까지 미룬다. 프롬프트가 뜰 때마다 제목이 바뀌는 셸에서 특히 크다.

### Fixed

- **원격 pane의 크기가 어긋나던 문제** — 어느 쪽이 크기를 정할지를 요청을 보낼 때가 아니라 실제로 반영하는 시점에 결정하도록 바꿨다. 양쪽에서 거의 동시에 크기를 바꿀 때 화면이 어긋난 채로 남던 경우가 사라진다.

- **원격 리더가 시간이 지나면 명령을 잃던 문제** — 피어에서 도는 리더에게 준 권한이 유지된다.

- **원격 pane에 포커스가 있을 때의 입력 순서** — 크기 조정과 입력이 뒤섞여 글자가 엉뚱한 곳에 들어가던 경우를 고쳤다.

- **네이티브 에이전트 pane의 컨텍스트 초기화 재시작** — 다시 동작한다.

### Internal

사용자에게 보이지 않지만 기록해 둔다. 위 성능 변화는 전부 측정으로 방향을 정했다. 후보 두 가지 — 대화 내용을 화면에 올려 두는 양(30배 축소)과 화면 갱신 주기(3배 완화) — 는 각자의 기준선 대비 변화가 없어 기각했고, 세 번째인 "보이지 않는 pane"만 효과가 있었다. 그 측정 도구(`scripts/perf-sample.sh`)는 이제 믿을 수 없는 측정을 스스로 거부한다: 에이전트가 놀고 있었거나, 측정 중 마우스가 창을 지나갔거나, 작업량이 측정 도중 식었거나, 창·워크스페이스 수가 변했으면 숫자를 내놓지 않고 그 이유를 말한다.

## [0.175.1] - 2026-08-06

**쓰는 입장에서 달라지는 것은 없다.** 오래 켜 두면 앱이 몇 초씩 멎는 문제를 추적하려고 심어 둔 진단이 정작 아무것도 기록하지 못하고 있었고, 그것을 고쳤다.

### Fixed

- **긴 세션에서 앱이 잠깐 멎는 문제의 진단이 실제로 기록되기 시작한다** — 이 증상을 쫓으려고 넉 달 전부터 앱에 진단을 붙여 보내고 있었는데, 그 진단이 **창을 앱이 맨 앞에 있을 때만 들여다보게** 되어 있었다. 정작 이 멈춤은 앱이 뒤로 물러나 있을 때 잡히므로, 넉 달 동안 보고된 1654건 전부가 빈 값만 담고 왔다. 무언가 잘못됐다고 알려주는 것도 없어서, 자료가 쌓이고 있는 줄로만 알았다.

  이제 열려 있는 창을 모두 살피고, 앱이 앞에 있었는지 여부도 함께 남긴다. 어느 화면 부분이 얼마나 무거웠는지도 이름과 함께 기록한다. 다음 발생부터는 원인을 좁힐 수 있는 실제 숫자가 들어온다.

## [0.175.0] - 2026-08-06

0.174.0에서 설정이 통째로 무시되던 문제의 마지막 뒷정리다. 0.174.1이 원인을 고쳤고, 이번에는 **같은 일이 다시 벌어져도 앱이 스스로 되돌린다.**

### Changed

- **설정을 못 읽는 상태가 되면 앱이 알아서 복구한다** — 0.174.1에서 고친 것은 앱이 켜지는 순서 한 줄이었다. 그런 것은 다음에 또 어긋나기 쉽고, 어긋나도 겉으로는 아무 티가 안 난다는 것이 이 문제의 고약한 점이었다. 0.174.2에서 개발용 빌드가 그걸 기록하게 했지만, 정작 설치해서 쓰는 사람에게는 아무 도움이 안 됐다 — 그 기록은 아무도 보지 않으니까.

  이번에는 터미널 엔진 쪽에 "지금 네가 보고 있는 곳이 옮겨졌다"고 알려줄 수 있는 통로를 냈고, 앱이 그 상황을 감지하면 직접 알려준다. 순서가 깨진 채로 일부러 만들어 본 빌드에서, 설정 파일 열기와 Reload Configuration이 둘 다 정상으로 돌아왔다.

  이 통로는 우리가 쓰는 터미널 엔진 쪽 변경이라 엔진 버전이 함께 올라간다. 쓰는 입장에서 눈에 띄는 차이는 없다.

## [0.174.2] - 2026-08-05

**쓰는 입장에서 달라지는 것은 없다.** 0.174.1에서 이미 다 고쳤고, 이번에는 그 버그가 다시 들어오지 못하게 막는 장치를 넣었다. 0.174.1을 쓰고 있다면 서두를 이유는 없다.

### Changed

- **같은 버그가 다시 생기면 개발 중에 바로 드러난다** — 0.174.1이 고친 것은 설정 두 줄의 순서였고, 그런 것은 다음에 또 어긋나기 쉽다. 게다가 어긋나도 아무 티가 나지 않는 것이 이 버그의 성질이었다. 이제 그 순서가 깨지면 개발용 빌드가 어느 값 때문인지 이름까지 찍어 기록한다.
- 0.174.1 항목에 **터미널을 열 때 앱이 죽을 수 있었다**는 내용을 뒤늦게 덧붙였다. 확인이 늦어 처음 릴리즈 노트에는 빠져 있었다. 여전히 0.174.0을 쓰고 있다면 그래서 올리는 편이 좋다.

## [0.174.1] - 2026-08-05

0.174.0에서 터미널 설정이 말을 듣지 않게 된 것을 고친다. 같은 원인으로 터미널이 새로 열릴 때 앱이 죽는 경우도 확인됐다. 0.174.0을 쓰고 있다면 올려라.

### Fixed

- **터미널 설정이 다시 동작한다** — 0.174.0에서 앱 메뉴의 **Ghostty Settings…**를 눌러도 아무 일도 일어나지 않았고, 더 나쁘게는 **Reload Configuration**(⇧⌘,)을 누르면 설정이 반영되기는커녕 **이미 적용돼 있던 것까지 사라졌다.** 글자 크기를 12로 맞춰 뒀다면 reload 한 번에 기본값으로 되돌아가는 식이다. 앱을 켤 때 읽는 것은 멀쩡했으므로, 켜면 맞다가 설정을 고치려는 순간 무너지는 형태였다.

  Dock·Finder·`brew`로 실행했을 때만 그랬다. 터미널에서 실행한 경우에는 멀쩡했는데, 그건 터미널이 넘겨주는 환경변수가 마침 문제를 가려줬기 때문이다. 0.174.0에서 터미널 엔진을 올리면서 엔진이 설정 파일 위치를 찾는 방식이 바뀌었고, term-mesh가 환경변수를 엔진 초기화 **뒤에** 설정하고 있던 것이 그때부터 문제가 됐다. 이제 초기화 전에 끝낸다.

- **터미널을 열 때 앱이 죽는 경우가 있었다** — 위와 같은 원인이다. 엔진이 엉뚱한 곳을 환경변수라고 믿은 채 새 터미널을 만들면, 그 자리에 무엇이 남아 있었는지에 따라 그대로 튕겼다. 확인된 크래시는 새 터미널을 만드는 도중 발생했다. 매번 죽는 것이 아니라 그때그때 메모리 상태를 타기 때문에, 0.174.0에서 멀쩡했더라도 안전했던 것은 아니다.

## [0.174.0] - 2026-08-05

터미널이 빈 화면으로 굳는 문제를 앱이 스스로 알아채고 고친다. 그리고 에이전트 pane 하나가 쓰던 메모리가 22.8MB에서 2.5MB로 줄었다.

### Added

- **빈 화면이 된 터미널이 스스로 되살아난다** — 화면 갱신이 어긋나면 pane이 통째로 비어 보이는 일이 있었다. 안에서 돌던 프로그램은 멀쩡했고 글자도 그대로 있었지만 그리는 쪽만 멈춘 상태라, 지금까지는 사람이 명령 팔레트를 열어 다시 그리라고 시켜야 했다. 이제 term-mesh가 그 상태를 직접 알아보고 알아서 다시 그린다. 안에서 실행 중이던 것과 스크롤 기록은 그대로 남는다.

  잘못 짚어서 멀쩡한 화면을 건드리지 않도록 조건을 좁게 잡았다. 화면이 단색이라는 이유만으로는 절대 판단하지 않는다 — `clear`를 친 터미널은 원래 단색이기 때문이다. 그리는 판 자체가 없거나 크기가 어긋난 경우만 신호로 본다. 검사는 pane이 막 보이거나 포커스를 받은 직후 1.5초 시점에만 하고, 0.6초 간격으로 두 번 같은 결론이 나야 실행하며, 한 번 고친 화면은 30초 동안 다시 건드리지 않는다. 실제로 workspace를 네 번 오가며 확인했을 때 검사 3회에 잘못된 복구는 0회였다. 끄고 싶으면 `defaults write com.termmesh.app disableAutoBlankRecovery -bool YES`.

- **터미널을 직접 다시 그리게 할 수 있다** — 명령 팔레트의 **Rebuild Terminal Renderer**. 자동 복구가 놓친 경우를 위한 수동 스위치다. 기존의 새로고침보다 한 단계 센 복구로, 그리는 판을 통째로 새로 만든다. 이때도 실행 중인 프로그램과 스크롤 기록은 유지된다.

### Changed

- **에이전트 pane이 쓰는 메모리가 줄었다** — codex·kiro·gemini·cursor·agy 에이전트는 각자 자기 CLI의 프로토콜을 대신 말해주는 프로세스를 하나씩 달고 돈다. 그 프로세스가 Python이라 파이썬 인터프리터 전체를 pane마다 하나씩 들고 있었다. 같은 일을 하는 컴파일된 프로그램으로 바꿨다. 재보니 pane당 22.8MB에서 2.5MB로 줄었고, 에이전트를 많이 띄울수록 차이가 커진다. 기동 시간은 거의 같다. 하는 일과 보이는 것은 이전과 동일하며, 문제가 생기면 `TERMMESH_BRIDGE_IMPL=python`으로 이전 방식으로 되돌릴 수 있다.
- **터미널 엔진을 4개월치 최신 버전으로 올렸다** — term-mesh가 쓰는 터미널 엔진(ghostty)을 업스트림 최신 상태로 맞췄다. 1354개 커밋이 한 번에 들어왔고, 그 안에 화면 그리기 재시도 체계가 포함돼 있다. 위의 빈 화면 자동 복구가 기대는 것이 바로 이 부분이다. 소스에서 직접 빌드하는 사람은 zig 0.16이 필요하다 — `make doctor`가 이제 그렇게 안내한다(이전에는 0.15를 찾고 있어서, 0.16만 깔린 올바른 환경에 경고를 띄웠다).

### Fixed

- **원격 workspace를 다른 창으로 끌어다 옮길 수 있다** — 0.173.0에서 "원격 호스트의 workspace도 같이 옮겨진다"고 적었지만 실제로는 옮길 수 없었다. 드래그를 받는 코드가 "Local Workspaces" 목록의 행에만 붙어 있었고, 원격 workspace는 기본 설정에서 그 목록에 나오지 않는다. 즉 화면에 보이는 행에는 드래그가 아예 없었다. 이제 원격 행을 직접 끌 수 있고, Projects 화면과 Peer Hosts 아래 양쪽에서 된다. 이미 열려 있는 것만 옮겨진다 — 아직 열지 않은 workspace는 옮길 대상이 없으므로 잡히지 않는다. 옮겨도 연결은 끊기지 않는다.
- **사이드바 어디에 놓아도 받는다** — 이전에는 목록 아래 빈 공간에만 놓을 수 있었다. 그 공간은 workspace가 많은 창에서 사라지는데, 하필 옮겨 넣고 싶은 창이 대개 그런 창이다. 이제 사이드바 위 아무 데나 놓으면 되고, 받을 수 있는 창에는 테두리가 뜬다.
- **원격 workspace가 한 번 사라지면 다시 열 수 없던 문제** — 원격 workspace를 열어둔 창이 없어지면 term-mesh는 그것이 여전히 열려 있다고 여겼다. 그래서 사이드바에서 다시 눌러도 "이미 열려 있으니 그리로 보내주겠다"고 판단하고는, 정작 보낼 창이 없어 아무 일도 하지 않았다. 몇 번을 눌러도 화면은 그대로였고, 그 workspace는 앱을 다시 켜기 전까지 영영 열리지 않았다. 이제 창이 없어진 원격 workspace는 닫힌 것으로 처리해 다시 누르면 새로 열린다.
- **드래그를 취소한 뒤 엉뚱한 workspace가 옮겨지던 문제** — 끌다가 ESC를 누르거나 다른 앱으로 넘어가면 창 안의 표시는 정리됐지만 "무엇을 끌고 있었는지"는 앱에 남아 있었다. 그 뒤 다른 창에 무언가를 놓으면 그 남은 기록이 쓰여, 손대지 않은 workspace가 그 창으로 옮겨갔다.
- **에이전트가 실패했을 때 왜 실패했는지 말해준다** — codex 에이전트가 답하지 못하면 `the turn ended without an answer`만 남았다. 텍스트에 대해서는 맞는 말이지만 원인에 대해서는 아무것도 아니다. codex는 실패 이유를 두 번 말해주고 있었는데(에러 알림 하나, 완료된 턴 안에 하나) term-mesh가 둘 다 읽지 않고 버렸다. 실제로 이것 때문에 피어 호스트의 워커 다섯이 한꺼번에 조용해진 적이 있다 — 원인은 그 호스트의 로그인 셸이 API 키를 읽지 못한 것이었고, codex는 75밀리초 만에 그 문장 그대로 알려주고 있었다. 이제 그 문장이 그대로 pane과 리포트에 뜬다. 재시도 중에 나온 메시지(`Reconnecting... 1/5`)보다 턴이 실제로 끝난 이유를 우선한다.
- **workspace를 다른 창으로 옮기면 폴더 위치를 잊던 문제** — 창을 옮긴 workspace는 그 뒤로 폴더를 바꿔도(cd) 그 사실을 기록하지 않았다. 평소에는 주기적 저장이 덮어주므로 티가 나지 않지만, 저장이 돌기 전에 앱이 죽으면 다음에 켰을 때 옮기기 전의 폴더로 되돌아갔다. 드래그가 생기면서 이 상황이 실제로 마주칠 수 있게 됐다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.173.0] - 2026-08-05

창을 여러 개 띄워 쓰는 사람을 위한 릴리즈다. workspace가 창 사이를 건너다니고, 어느 창에 뭐가 열려 있는지 사이드바가 알려준다.

### Added

- **workspace를 다른 창으로 끌어다 옮길 수 있다** — 사이드바에서 workspace를 집어 다른 창의 사이드바에 놓으면 그 창으로 옮겨 간다. 지금까지는 같은 창 안에서 순서를 바꾸는 것만 됐다. 창 경계를 넘는 순간 드롭이 조용히 거절됐는데, 창마다 "무엇을 끌고 있는지"를 따로 기억하고 있어서 받는 쪽 창은 아무것도 끌려오지 않았다고 판단했기 때문이다. 원격 호스트의 workspace도 같이 옮겨지며, 복제가 아니라 이동이다 — 하나의 workspace는 여전히 창 하나에만 열린다.
- **원격 workspace가 다른 창에 열려 있으면 사이드바가 그렇게 말해준다** — `다른 창 · <그 창이 보고 있는 것>`으로 표시되고 아이콘도 달라진다. 이전에는 그냥 "열림"으로만 보여서, 눌러도 이 창에서는 아무 일이 없고 보고 있지도 않던 다른 창으로 포커스만 튀었다. 왜 그런지 알 방법이 없었다.

### Changed

- **원격 호스트 메뉴에서 Disconnect와 Clean Up Panes를 갈라놨다** — 이름은 둘 다 위험해 보였지만 실제로 하는 일이 다르다. Disconnect는 이 Mac 쪽 연결만 끊으므로 다시 붙으면 하던 일이 그대로 있다. Clean Up Panes는 링크 건너편 호스트에서 프로세스를 실제로 종료한다. 이제 Disconnect는 확인 없이 즉시 실행되고(되돌릴 수 있으니까), 되돌릴 수 없는 Clean Up Panes에만 확인 창이 뜬다. 정리 창에도 "이 shell들은 그 호스트에서 돌고 있고, 닫으면 안에서 실행 중인 것이 사라진다"는 경고를 목록 위에 올렸다. 전부 선택 한 번이면 종료 직전까지 가기 때문이다.
- **에이전트 리더가 CI·배포 같은 외부 이벤트를 무한정 기다리지 않는다** — 팀 대기 명령은 팀 내부 이벤트만 볼 수 있는데, 리더가 그것으로 외부 작업이 끝나기를 기다리다 턴이 조용히 끝나버리는 일이 있었다. 이제 지켜볼 대상이 실제로 존재하는지 먼저 확인하고, 없으면 그것을 결론으로 보고한다. 기다릴 때는 횟수 상한을 두고 상한에 닿으면 현재 상태와 다음 할 일을 보고한다 — 시간 초과는 성공이 아니다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.172.0] - 2026-08-04

성능 정리 릴리즈다. 눈에 띄는 새 기능 대신, 그동안 계속 새고 있던 비용을 막았다.

### Changed

- **백그라운드 CPU 사용이 절반 이하로 줄었다** — 데몬은 2초마다 리소스를 확인하는데, 그때마다 **이 머신의 모든 프로세스를 처음부터 끝까지 훑고 있었다.** term-mesh가 실제로 지켜보는 건 자기가 띄운 프로세스뿐인데도 그랬다. 그래서 에이전트를 하나도 안 띄운 상태, 즉 아무 일도 하지 않을 때조차 2초마다 CPU가 튀었다. 이제 등록된 프로세스만 확인한다. 유휴 상태에서 데몬이 쓰는 CPU를 재보니 1코어 기준 4.8%에서 1.9%로 떨어졌다. 이 데몬은 피어 호스트에서도 돌기 때문에, 연결해 둔 다른 머신에도 같은 부담이 걸리고 있었다.
- **workspace를 오갈 때 화면 다시 그리는 일이 줄었다** — 전환할 때마다 레이아웃을 다시 계산하고, 이미 자리를 잡은 화면의 좌표를 또 쓰고, 바뀐 게 없는데도 사이드바 줄들을 전부 다시 그리고 있었다. 이번에 그런 중복 작업을 걷어냈다. 그리고 방금 떠났던 workspace 하나를 메모리에 더 붙들어 두므로, 두 곳을 왔다 갔다 할 때 돌아오는 쪽이 빠르다.
- **제목 표시줄의 git 정보를 훨씬 덜 캐낸다** — 브랜치와 변경 여부를 알아내려고 매번 별도 프로세스를 세 개씩 띄웠고, workspace를 빠르게 넘기면 같은 폴더에 대해 그 질문이 동시에 여러 번 나갔다. 이제 결과를 짧게 기억해 두고 진행 중인 조회에 합류시키며, 호출 자체도 한 번으로 줄었다.

### Fixed

- **workspace를 전환할 때 화면이 잠깐 작게 깜빡이던 문제** — 이미 제자리에 붙어 있는 터미널을 다시 보여줄 때도 초기 좌표를 새로 써 넣고 있었다. 그래서 올바른 크기로 잡히기 직전에 800×600짜리 화면이 한 프레임 스쳐 지나갔다.
- **보이지 않는 터미널이 GPU 자원을 계속 쥐고 있던 문제** — 숨겨진 화면은 5초 뒤 GPU 자원을 놓게 되어 있는데, 그 5초 시계가 화면 상태가 갱신될 때마다 처음으로 되감겼다. 갱신이 계속 들어오면 시계는 영원히 끝나지 않았고, 자원은 끝내 반납되지 않았다. 이제 한 번 시작한 시계는 되감기지 않고, 다시 보이게 되면 반납을 취소한다.
- **사이드바의 팀 상태가 갱신되지 않던 문제** — 에이전트 표시 점과 주의 배지가 팀 상태를 따라가지 못했다.
- **제목 표시줄의 git 정보가 오래된 값으로 되돌아가던 문제** — 느린 조회가 뒤늦게 끝나면, 이미 도착해 있던 더 새로운 결과를 덮어썼다.
- **종료된 프로세스가 추적 목록에 남던 문제** — 추적을 해제해도 "멈춘 프로세스" 기록이 그대로 남아, 같은 번호를 새 프로세스가 물려받으면 잘못된 상태로 보였다.
- **터미널이 뜨지 않을 때 같은 시도를 반복하던 문제** — 화면 생성이 실패하면 잠시 기다렸다 다시 시도하는데, 기다리는 동안에도 새 시도가 계속 들어갔다.

### Added

- **모니터를 여러 대 쓸 때 창이 실제로 놓인 화면에 맞춰 그린다** — 이전에는 어느 화면에 있든 대표 디스플레이 기준으로 갱신 주기를 잡았다. 주사율이 다른 모니터를 섞어 쓰면 이 차이가 드러난다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.171.0] - 2026-08-03

### Fixed

- **`ssh 호스트 '명령'`이 명령을 두 번 실행하던 문제** — 원격에 `xterm-ghostty` terminfo를 심어주는 기능이, 심으러 가는 접속에 사용자가 준 인수를 통째로 넘기고 있었다. 그래서 명령이 설치 접속에서 한 번, 진짜 접속에서 또 한 번 나갔다. 로그에 누적하거나 배포를 돌리는 명령이라면 조용히 두 번 실행된 셈이다. 이제 설치 접속에는 접속에 필요한 인수만 넘어간다.
- **접속할 때마다 terminfo 설치를 다시 시도하던 문제** — 한 번 심은 호스트를 기억해 두는 장치가 term-mesh 안에서는 동작한 적이 없다. 기억을 못 하니 접속마다 설치 절차를 처음부터 다시 탔고, 그때마다 위의 이중 실행이 따라왔다. 이제 호스트를 계정·주소·포트 단위로 기억해서 두 번째 접속부터는 곧장 붙는다.

  두 문제가 겹쳐 있던 탓에, 원격에서 backspace가 글자를 지우지 못하고 공백처럼 굴던 증상도 호스트에 따라 남아 있었다.

- **다른 Mac을 전체화면으로 봐도 화면이 원래 크기에서 멈추던 문제** — 하나의 셸을 두 창이 보고 있으면 크기는 하나여야 해서, 그동안은 **작은 쪽에 맞췄다.** 여기에는 빠져나갈 길이 없었다. 더 넓게 보려고 창을 키우는 행위 자체가 다시 작은 쪽에 걸려서, 전체화면으로 만들어도 상대 창의 폭에 영원히 묶였다. codex나 vim처럼 화면을 꽉 채우는 프로그램에서 특히 눈에 띄었다. 이제 **마지막으로 입력한 쪽이 화면을 가진다** — 보고 있는 사람은 타이핑하는 사람이니까. 아무도 입력하지 않았으면 예전처럼 작은 쪽에 맞추고, 상대 창이 화면에 없으면 예전처럼 이쪽이 원하는 크기를 그대로 쓴다. 상대가 Linux 머신일 때는 원래 겪지 않던 문제다(그쪽은 전용 셸을 새로 띄우므로 경쟁할 상대가 없다).
- **원격 폴더 하나가 `~`로 기록돼 있으면 프로젝트가 통째로 지워지지 않던 문제** — 지울 경로를 한꺼번에 검사하다 보니, 홈 기준으로 적힌 경로 하나가 걸리면 **나머지 열한 개까지 함께 취소**됐다. 프로젝트는 상대 머신에 그대로 남았다. 이제 `~`는 그 머신이 직접 풀도록 넘기고(내 계정 기준으로 잘못 푸는 일이 없다), 경로마다 따로 판단한다.
- **삭제가 실패해도 이유를 알 수 없던 문제** — 어떤 폴더가 왜 남았는지 적힌 보고가 이미 만들어져 있었는데, 화면에는 `(term_mesh.TeamOrchestrator.RemoteAgentError error 12.)`만 떴다. 이제 그 보고가 그대로 보이고, 알림을 닫은 뒤에도 Remote Work 로그에 남는다.
- **피어 데몬이 켜지자마자 죽고 다시 켜지기를 반복하던 문제** — 예전 로그인 세션이 남긴 링크가 `/tmp`에 있으면, 데몬은 그 자리가 비어 있다고 판단해 치우지 않고 그대로 접속을 시도하다 "이미 사용 중"으로 실패했다. systemd가 다시 띄우면 같은 링크에 또 걸렸다. 이제 링크 자체를 보고 치운다.

### Changed

- **Homebrew 업그레이드가 앱 선택 창을 띄우고 멈추던 문제** — 업그레이드 도중 실행 중인 term-mesh를 종료시키는 단계가 있는데, brew는 그 시점에 이미 앱을 지운 뒤였다. macOS가 이름으로 앱을 찾지 못해 "응용 프로그램을 선택하세요" 창을 띄웠고, 업그레이드는 사람이 그 창을 닫을 때까지 멈춰 있었다. 이제 앱이 아직 제자리에 있을 때 종료시킨다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.170.2] - 2026-08-02

### Fixed

- **Linux 피어의 `tm-agent`가 영영 낡은 채로 남던 문제** — 릴리스 자산과 설치 스크립트가 데몬만 담고 있어서, 리눅스 머신의 에이전트 CLI는 **갱신할 방법 자체가 없었다.** 데몬은 릴리스를 따라가는 동안 CLI만 몇 버전 뒤에 멈춰 있었고, 그 상태의 리더는 팀에 지시를 한 건도 전달하지 못하면서 원인은 어디에도 드러나지 않았다. 이제 같은 자산이 두 바이너리를 함께 담고, `install-linux.sh`가 둘 다 설치한다. 예전 버전 자산(데몬만 든 것)도 그대로 설치된다.
- **오래된 `tm-agent`가 새 것을 가린 채 조용히 이기던 문제** — 설치 시 PATH에 있는 다른 사본을 버전과 함께 알려준다. term-mesh는 `$HOME/.local/bin`을 `/usr/local/bin`보다 먼저 찾기 때문에, 예전 설치가 남긴 사본이 계속 이기고 있었다.

### Changed

- **명령이 실패했을 때 버전이 어긋났는지 알려준다** — 낡은 `tm-agent`는 자기 세대의 방식으로 실패해서, 지금은 존재하지도 않는 이름의 오류를 뱉는다. 이제 실패한 명령 아래에 양쪽 버전과 **실제로 어떤 바이너리가 실행되고 있는지 확인하는 법**을 함께 보여준다. 버전이 같으면 아무 말도 하지 않는다.
- **Check Host가 그 호스트에서 실제로 실행될 바이너리를 보고한다** — 그동안은 로그인 셸에게 물어봤는데, 앱은 다른 PATH로 실행한다. 그래서 호스트가 최신이라고 답하면서 정작 에이전트는 몇 년 된 사본을 돌리는 상태가 가능했다. 이제 앱이 쓰는 그 PATH를 뒤져서, 실행될 바이너리와 그것이 가리고 있는 다른 사본들을 함께 알려준다. 어긋난 게 없으면 아무것도 표시하지 않는다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.170.1] - 2026-08-01

### Fixed

- **다이얼로그가 한 번 안 열리기 시작하면 앱을 끌 때까지 계속 안 열리던 문제** — New Project, New Agent Team, Configure Watch 세 창이 같은 자리를 두고 경쟁하고 있었다. 다른 창이 떠 있거나 방금 닫히는 중일 때 들어온 요청은 조용히 버려지는데, "열어달라"는 표시만 남아서 이후 요청이 전부 무시됐다. 앱을 다시 켜야만 풀렸다. 이제 열려 있는 창이 하나의 값으로 관리돼서 그런 상태 자체가 생기지 않는다. 이미 떠 있는 창을 다시 요청해도 다시 그리지 않으므로, 실수로 단축키를 두 번 눌러도 입력하던 내용이 날아가지 않는다.
- **New Project의 "Leader runs on"에 연결된 머신만 나오던 문제** — 꺼져 있는 머신에 프로젝트를 만들려면 시트를 닫고 사이드바에서 연결한 뒤 처음부터 다시 해야 했다. 저장된 머신이 다시 전부 나오고, 고르면 그 자리에서 연결이 시작된다(예전 동작). 연결되는 동안에는 Create 버튼이 왜 잠겨 있는지 "Connecting to …"로 알려준다 — 그동안은 "실행할 수 없다"고만 표시돼 막다른 길처럼 읽혔다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.170.0] - 2026-08-01

### Fixed

- **원격 pane이 대량 출력 도중 죽고 다시 열리던 문제** — 호스트가 소켓 버퍼가 가득 찼을 때 프레임을 절반만 쓴 채 다른 작업에 양보해서, 그 사이에 다른 프레임의 바이트가 끼어들었다. 뷰어는 엉뚱한 위치를 길이 헤더로 읽고 1.6GB짜리 프레임이 왔다고 판단해 세션을 끊었다 — 그 숫자는 사실 릴레이 중이던 `node_modules` 경로의 문자였다. 소켓 버퍼가 차야 일어나므로 출력이 쏟아질 때만 나타났다. 이제 프레임 하나를 끝까지 쓸 때까지 다른 작업이 끼어들지 못한다. 5MB에서 죽던 pane이 112MB를 흘려보내도 끊기지 않는다.
- **root로 설치한 Linux 피어를 자동 탐색이 찾지 못하던 문제** — 설치 스크립트를 root로 돌리면 데몬이 `/run/term-mesh/`에 소켓을 여는데, 탐색은 사용자별 경로만 보고 있었다. 데몬이 멀쩡히 서비스 중인데도 "소켓 없음"으로 실패했고, 진단은 `systemctl --user`만 물어본 뒤 그 호스트를 죽은 것으로 보고하면서 systemd가 남긴 무해한 "Consumed … CPU time" 줄을 원인으로 인용했다. 이제 두 설치 방식을 모두 보고, 실제로 살아 있는 쪽의 로그를 인용한다.
- **root로 설치한 Linux 피어가 접속을 거부하던 문제** — 이 방식에서 데몬은 전용 계정으로 도는데 접속을 자기 계정에서만 받았다. SSH로 붙는 쪽은 root라 매번 거부됐고, 앱에는 그냥 연결이 끊긴 것처럼 보였다. 설치 스크립트가 만들어 준 구성에 정작 연결할 수 없던 셈이다.

### Changed

- **연결이 끊긴 이유가 기록에 남는다** — 릴레이 세션이 끝날 때 "받기 실패"라고만 적던 것을, 실제 오류와 세션 식별자, 그때까지의 복구 시도 횟수까지 남긴다. 정상적인 세션 교체와 진짜 고장이 같은 한 줄로 뭉개지던 것을 구분한다. SSH 터널도 "ssh 종료됨" 대신 ssh 자신이 남긴 마지막 말(예: 서버 무응답 타임아웃)을 함께 기록한다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.169.0] - 2026-08-01

### Added

- **`tm-agent gc` — 디스크를 무엇이 먹고 있는지 보고, 안전한 것만 회수한다** — 서로를 모르는 세 종류의 worktree(데몬 / git-kit / 원격 프로젝트 체크아웃)와 팀 결과물·태스크보드·로그·빌드 캐시를 한자리에서 집계한다. `gc status`는 카테고리별 크기와 회수 가능량, `gc plan`은 후보마다 회수 가능한 이유와 막는 이유를 함께 보여준다. `gc sweep`은 기본이 dry-run이고 `--apply`를 줘야 실제로 지운다. 커밋 안 된 변경, 부모 저장소에 없는 커밋, 실행 중인 세션·태스크가 쓰는 worktree는 `--apply`를 줘도 건드리지 않는다. 원격 호스트에서도 그대로 동작한다.
- **피어의 남은 디스크 용량이 사이드바에 보인다** — 5GB 또는 10% 아래로 떨어진 호스트에만 경고 뱃지가 붙는다. 용량을 보고하지 않는 구버전 피어는 아무것도 표시하지 않는다.
- **relay 뷰어가 전경색을 표시한다** — 원격 pane의 색이 흑백으로 떨어지던 것.

### Changed

- **데몬이 6시간마다 안전성이 입증된 파생 데이터만 정리한다** — 만료된 에이전트 리포트(24시간), 작업 디렉토리가 없어진 git worktree 등록 정보, 커진 로그가 대상이다. 살아 있는 팀의 정본을 알 수 없는 데몬 시작 시점에는 태스크보드를 자동 삭제하지 않으며, worktree와 체크아웃도 사람이 시키지 않으면 절대 지우지 않는다.
- **태그 빌드가 자기 수명을 관리한다** — `reload.sh`가 실행한 앱의 PID를 세션 매니페스트에 적어 두고, 다음 reload 때 끝난 세션의 DerivedData·소켓·로그를 7일을 기다리지 않고 바로 회수한다. `--cleanup`으로 지금 쓰는 태그를 즉시 정리할 수 있고, 빌드 전 여유 공간이 10GiB 미만이면 시작하지 않는다(`TERMMESH_BUILD_MIN_FREE_GIB`). SwiftPM 의존성 체크아웃은 태그끼리 공유하고, Cargo 출력은 **태그마다 따로** 둔다 — 하나로 합치면 태그마다 같은 경로에 `term-meshd`가 쌓여, 빌드가 실패한 태그가 다른 브랜치 바이너리를 싣게 된다.
- **Review Board가 내용이 바뀔 때만 상태를 발행한다** — 2초 폴링이 변화 없이도 SwiftUI 재평가를 유발해 레이아웃을 전면 재계산하던 것.
- **새 프로젝트 만들기가 저장소를 더 넓게 찾는다** — 항목마다 어디서 발견했는지 출처를 함께 표시한다. 여러 호스트에 걸친 준비는 하나의 트랜잭션으로 묶여, 중간에 실패하면 이미 만든 원격 체크아웃을 되돌리고 재시도가 같은 worktree를 재사용한다. origin이 없는 폴더를 원격에 배치하려는 조합은 시작 전에 거부한다.
- **`reload.sh`가 7일 지난 태그 빌드를 실제로 지운다** — 그동안은 삭제 명령을 출력만 했다. 실행 중인 태그와 소켓을 쓰고 있는 태그는 건너뛴다. `TERMMESH_RELOAD_TAG_GC_DAYS`로 기간을 바꾸고 `TERMMESH_RELOAD_TAG_GC=0`으로 끌 수 있다.
- **`setup.sh`가 GhosttyKit 캐시를 최근 3개 SHA만 유지한다** — SHA마다 약 540MB가 무한히 쌓이던 것을 정리한다. 현재 쓰는 SHA와 심볼릭링크가 가리키는 SHA는 항상 남긴다. `TERMMESH_GHOSTTYKIT_CACHE_KEEP`으로 개수를 바꾼다.

### Fixed

**앱이 멎던 것**

- **읽는 쪽이 멈추면 앱 전체가 영구 정지하던 문제** — 에이전트 파이프에 한 줄을 원자적으로 쓰는 가드가 첫 바이트가 나간 뒤로는 시계를 다시 보지 않았다. `deliver`의 호출자가 메인 액터라, 읽는 프로세스가 죽으면 그 루프가 메인 액터를 잡은 채 끝나지 않았다. 이제 정체 예산 5초 + 종결 50ms로 유계이며, 진행이 있으면 예산이 리셋된다 — 시계가 재는 것은 소요 시간이 아니라 침묵이다.
- **터미널 포털이 스스로를 다시 그리는 루프** — 매 레이아웃 패스가 포털 동기화를 예약하고, 그 동기화가 다시 레이아웃을 유발했다. 실측 CPU가 15~84%에서 0.0~0.1%로 떨어졌다. 창/상위뷰 이동은 강제로 동기화하고 0.25pt 이하 미세 변동은 무시한다.
- **에이전트 pane의 턴이 끝나지 않던 문제** — 파이프의 쓰기 끝을 물려받은 손자 프로세스가 EOF를 붙잡고 있었다. 이제 유한한 유예를 두고, 그 사실을 pane에 표시한다.

**데이터가 잘못 들어가거나 사라지던 것**

- **리뷰 없이 머지되던 미커밋 변경** — `worktree finish`가 워크트리의 커밋 안 된 변경까지 함께 밀어 넣었다. 승인 기록은 커밋된 이력만 덮으므로, 절반만 커밋하고 완료를 보고한 에이전트의 나머지가 무검토로 들어갔다. 이제 dirty 워크트리는 거부하고, 승인이 지목한 커밋보다 HEAD가 앞서 있어도 거부한다.
- **같은 브랜치로 동시에 머지되던 문제** — 직렬화 락의 유일한 프로덕션 호출부가 저장소 경로를 넘기지 않아, 락 키가 태스크마다 다른 워크트리 경로로 떨어졌다.
- **위조한 grant로 명령이 라우팅되던 문제** — 등록되지 않은 grant를 자기 자신과 대조하고 있었다. 남은 검사 하나도 벽시계 값과 가동 시간을 비교해 절대 실패할 수 없었다. 피어 호스트의 아무 로컬 프로세스나 grant id를 지어내 인증된 세션으로 명령을 보낼 수 있었다. 이제 실패로 닫는다.
- **원격 CLI 실행에 셸 주입이 가능하던 문제** — `--model` 값이 인용 없이 셸 명령에 삽입됐다.
- **원격 CLI 경로를 인증 없이 신뢰하던 문제** — 피어가 보고한 CLI 경로를 인증된 핸드셰이크 capability로 받고, 실행 준비 메타데이터를 정확한 SSH 대상·포트·키·소켓에 묶는다. 저장된 endpoint가 바뀌면 그 메타데이터를 무효화한다.
- **커밋된 파이프 라인이 유실되던 문제** — 부분 쓰기 후 5초 정체 시 남은 payload를 버려, 커밋된 JSON이 폐기되고 그 조각이 다음 지시까지 손상시켰다. 종결되지 않은 프레임을 남긴 채널은 이후 쓰기를 거부한다.
- **한글 요청이 4095바이트 경계에서 사라지던 문제** — 소켓을 4095바이트씩 읽으면서 각 조각을 독립적으로 UTF-8 디코드해, scalar가 경계에 걸리면 조각 전체가 버려졌다. 응답이 없다가 `os error 35`로 끝났다.
- **프레임 한도가 정상 요청을 막던 문제** — 누적 버퍼에 한도를 걸어, 개행 없는 폭주와 (한 번에 도착한 여러 완결 프레임 / 한도에 정확히 걸치는 프레임)을 같은 것으로 취급했다. 한도는 완결 프레임 각각과 미종결 잔여분에 적용된다.

**에이전트 팀**

- **지시가 전달되지 않았는데 "이미 전달됨"으로 응답하던 문제** — 태스크는 paste 전에 만들어지므로 존재만으로는 전달을 증명하지 못한다. `textDeliveredAt`을 기록해 "붙여넣기 실패"와 "응답 유실"을 구분한다. 미전달 replay는 다시 붙여넣는다.
- **delegate 재시도가 태스크를 중복 생성하던 문제** — 타임아웃을 미지원으로 오인해 legacy 경로로 떨어지면서 같은 제목의 태스크가 쌓였다. `request_id`로 중복을 제거한다.
- **프롬프트 echo를 완료 보고로 오인하던 문제** — 캡슐이 출력한 placeholder를 실제 답변으로 확정했고, 알 수 없는 상태를 기본값 `completed`로 처리하기까지 했다.
- **"Task creation failed"가 원인을 숨기던 문제** — 실제로는 `review_ready`가 종결 상태가 아니라 에이전트가 풀에서 빠진 것이었다. 이제 무엇이 막고 있는지 태스크 id와 함께 알려준다.
- **인가가 거꾸로 걸려 있던 문제** — 넓은 `task.update`는 허용하고 좁은 `task.done`은 막아, scoped remote leader가 리뷰를 정상 종결할 경로가 없었다.
- **에이전트 이름이 중복되면 결과 보고 전체를 건너뛰던 문제** — `tm-agent reply`가 인스턴스 해석에 먼저 실패하며 종료해, 결과 파일·리포트·태스크 전이가 모두 누락됐다. 이제 모호하면 태스크 전이만 보류하고 보고는 남긴다.
- **remote leader가 중복 생성되던 문제** — surface 조회 오류가 "없음"으로 접혀, 일시적 오류에 두 번째 leader와 고아 surface가 생겼다.
- **remote leader의 인가가 긴 세션에서 만료되던 문제** — 서버 측 리스를 명령마다 갱신하고, 벽시계가 아니라 가동 시간으로 재서 슬립이 리스를 소모하지 않는다. 다만 **아무 명령도 보내지 않고 오래 유휴 상태인 leader는 여전히 만료되고 되살릴 방법이 없다** ([#143](https://github.com/x-mesh/term-mesh/issues/143)).
- **에이전트 브리지가 자식 종료를 놓치던 문제** — 입력을 기다리는 중에도 자식의 종료를 감지하고, 죽은 자식에 대한 쓰기를 구조화된 `process_exited` 결과로 바꾼다.
- **diff 예산을 넘긴 뒤 남은 편집을 세지 않던 문제** — 변경 건수가 실제보다 적게 표시됐다.

**빌드·배포**

- **오래된 Linux 배포판에서 데몬이 실행되지 않던 문제** — `renameat2` 하나가 바이너리 전체의 glibc 바닥을 2.28로 끌어올려 CentOS 7(glibc 2.17) 피어에서 로드에 실패했다. raw syscall로 바꾸고 릴리즈를 2.17 타깃으로 빌드하며, 초과 심볼이 있으면 CI에서 릴리즈를 실패시킨다. `install-linux.sh`도 설치 직후 스모크 체크를 하고, per-user systemd에 도달할 수 없으면 system 서비스로 폴백한다 — 그동안은 반쯤 설치된 상태로 남았다.
- **태그 빌드가 다른 브랜치의 데몬을 싣던 문제** — 데몬 빌드 실패가 조용히 무시되고, 복사가 이 스크립트가 더 이상 쓰지 않는 디렉터리로 폴백했다. 이제 빌드할 수 없는 머신은 경고, 빌드가 실패한 것은 치명적으로 구분하고, 이번 빌드가 만든 바이너리만 번들에 넣는다.
- **실행 중인 태그 빌드가 지워지던 문제** — 종료된 세션 판정이 매니페스트 PID 하나에만 의존했고, 실패한 재빌드가 아직 살아 있는 이전 빌드의 DerivedData를 회수했다. 둘 다 실행 여부를 먼저 확인한다.

**worktree 정리**

- **팀을 없애도 worktree가 그대로 남던 문제** — 정리 함수가 이름과 달리 로그만 찍고 있었다. 이제 깨끗한 worktree는 회수하고, 커밋 안 된 변경이 있으면 남겨 둔다. 다른 팀이 쓰는 worktree도 남긴다.
- **에이전트를 detach해도 로컬 worktree가 회수되지 않던 문제** — 원격 에이전트에만 있던 회수 경로를 로컬에도 붙였다.
- **Settings의 "Auto-Cleanup on Quit"이 아무 동작도 하지 않던 문제** — 이 값을 읽는 코드가 없었다. 이제 켜 두면 종료할 때 깨끗하고 아무도 안 쓰는 worktree를 정리한다. 스위치의 기본 표시도 실제 저장값(꺼짐)과 맞췄다.
- **앱을 다시 켜면 원격 체크아웃을 회수할 수 없던 문제** — 팀이 만든 원격 디렉토리 목록이 메모리에만 있어 재시작하면 사라졌고, Delete Project가 무엇을 지워야 할지 몰랐다. 이제 디스크에 남는다.
- **Worktree Manager의 삭제가 git 등록 정보를 남기던 문제** — 디렉토리만 지워서 `git worktree prune`을 따로 돌리라고 안내하고 있었다. 이제 데몬을 거쳐 등록 정보까지 함께 정리하고, 커밋 안 된 변경이 있으면 한 번 더 물어본다.
- **유닛 테스트가 실제 홈 디렉토리에 worktree를 만들던 문제** — `base_dir` 없이 `create()`를 부르는 테스트 때문에 `~/.term-mesh/worktrees/repo`에 229개가 쌓여 있었다.
- **`/tmp` 심볼릭링크 때문에 태그 빌드 스캔이 항상 0건을 반환하던 문제** — macOS에서 `find`가 시작 지점 심볼릭링크를 따라가지 않아, 태그 정리 안내가 늘 "stale tags: none"이었다. 그 사이 약 100GB가 쌓였다.

## [0.168.0] - 2026-07-30

프로젝트를 한 대에 묶어 두던 전제를 걷어낸 릴리즈다. 팀의 각 멤버가 어느 머신에서 도는지 고르고, 그 결과를 한 화면에서 검토하고 머지까지 할 수 있다. 에이전트 pane은 이제 기본으로 앱이 직접 그린다.

### Added

- **사이드바가 Host와 Project를 축으로 갖는다** — workspace를 나열하던 목록 대신 어느 머신에 무엇이 있는지가 먼저 보인다. 연결이 끊긴 호스트에 남겨 둔 프로젝트도 기억해 두었다가 보여주고, 아무 팀도 쓰지 않는 원격 workspace는 접힌 줄로 내려간다. 팀 리더가 있는 workspace에는 표식이 붙는다.
- **팀 멤버를 머신별로 배치한다** — 팀을 구성하면서 각 멤버가 어디서 돌지 고른다. New Project 화면에서는 에이전트 행에 바로 **Runs on**이 있어 접힌 채로 고를 수 있고, 폴더를 못 찾은 행만 펼쳐져 물어본다. 사이드바에서도, `tm-agent add <role> --host <peer>`로도 같은 일을 한다. 한 머신에 같은 역할을 여럿 둘 수 있고, 각 멤버는 자기 체크아웃을 받는다.
- **프로젝트마다 만들기 화면이 생겼다** — 타이틀바와 사이드바에서 열 수 있고(`⌃⌥⌘N`), repository·브랜치·리더가 돌 머신·팀 구성을 한자리에서 정한다. 한 번 알려준 원격 경로는 다음부터 다시 묻지 않는다.
- **Review Board — 에이전트가 끝낸 일을 패널에서 검토하고 머지한다** — 어떤 태스크가 리뷰를 기다리는지, 무엇을 바꿨는지, 검증이 실제로 통과했는지를 보고 승인하거나 되돌린다. 승인한 항목은 머지 큐로 넘어가 그대로 처리된다. 다른 머신에서 한 일도 그 머신에서 diff를 읽어 온다.
- **Auto Pilot — 증거가 갖춰진 작업만 자동으로 승인한다** — 켜 두면 검증이 통과한 태스크를 스스로 승인하고 머지한다. 세션당 횟수 상한, 대상 브랜치 상한, 의존성이 먼저 끝나야 한다는 조건이 붙고, 자동으로 들어간 머지는 되돌릴 지점이 기록된다. 브랜치가 그 뒤로 움직였으면 되돌리기를 거절한다. 기본값은 꺼짐이다.
- **에이전트 pane을 앱이 직접 그린다 (기본값)** — 지시문·답변·도구 호출이 구분되어 보이고, 파일 수정은 diff로 펼쳐지며, 답이 쓰이는 동안 streaming 상태가 표시된다. 지시는 붙여넣기가 아니라 pipe로 전달되고 턴 종료는 CLI의 `result` 이벤트로 판별한다. 터미널 pane이 필요하면 Settings → Agent Teams → Agent Panes에서 **Terminal**로 되돌릴 수 있다.
- **pane마다 역할 색·CLI 뱃지로 구분한다** — 여러 pane을 나란히 둘 때 헤더 색과 이름으로 어느 pane인지 내용을 읽지 않고 구분한다. 색은 pane 자리가 아니라 팀 역할에 붙는다.
- **cursor·agy CLI를 에이전트로 선택할 수 있다** — 둘 다 대화형 화면이 없어 터미널 pane으로는 못 띄우고, 턴 단위로 실행된다. Settings → CLI Paths에서 경로를 미리 잡아 둘 수 있다.

### Changed

- **Distributed Workspaces는 Settings의 실험 토글로 켠다** — 여러 머신에 걸친 프로젝트 구성은 Settings → Distributed Workspaces에서 켜야 나타난다.
- **원격 pane에 여럿이 붙어 있어도 화면 크기가 하나로 정해진다** — 지금 입력 중인 쪽을 우선해 크기를 맞춘다.
- **Shell Integration 상태에서 앱이 그리는 에이전트 pane은 agentMode로 표시된다** — 터미널 shell integration을 기대하지 않으므로 별도로 분류된다.

### Fixed

- **다른 머신의 에이전트가 남의 작업 폴더에서 돌던 문제** — 팀에 뒤늦게 합류한 멤버가 앞선 멤버와 같은 체크아웃에 들어가 서로의 변경을 덮을 수 있었다. 이제 각자 자기 체크아웃을 받고, 만들지 못하면 조용히 공유하는 대신 실패한다.
- **원격 호스트에 이 맥의 경로를 그대로 넘기던 문제** — 머신마다 프로젝트를 두는 위치가 다른데 로컬 경로로 되돌아가는 경로가 있었다. 이제 해당 머신의 경로를 확인하지 못하면 만들기 전에 멈춘다.
- **승인한 머지가 엉뚱한 브랜치로 들어가던 문제** — 사람이 승인한 항목까지 자동 머지의 기본 브랜치로 향했다. 이제 그 작업이 갈라져 나온 브랜치로 돌아간다.
- **검증 명령이 표시용으로 잘린 채 실행되던 문제** — 화면에 보여주려고 줄여 둔 문자열이 그대로 실행돼, 인자가 사라진 명령이 통과로 처리될 수 있었다.
- **에이전트를 정상 종료해도 다시 시작할 수 없던 문제** — 프로세스와 파이프가 회수되지 않아 멀쩡히 끝난 턴이 실패로 뒤집혔다.
- **응답이 멈춘 에이전트를 기다리다 갇히던 문제** — 턴 제한 시간이 실제로는 발동하지 않았고, 시간이 지나 끝난 경우가 성공으로 보고됐다.
- **같은 이름의 에이전트끼리 결과 파일을 덮어쓰던 문제** — 인스턴스마다 자기 파일에 쓴다.
- **에이전트가 반쯤 입력해 둔 줄에 지시가 끼어들던 문제** — 붙여넣기 전에 입력란을 비운다.
- **원격 pane 하나에 여러 창이 붙으면 크기가 흔들리던 문제**
- **홈 디렉터리나 시스템 경로가 프로젝트로 잡히던 문제**
- **에이전트 CLI를 설치 위치에서 못 찾던 문제** — 설치 도구가 실제로 두는 자리를 찾아본다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.167.0] - 2026-07-23

### Added
- **원격 pane에서 지나간 출력을 마우스 휠로 되돌려 본다** — 지금까지 원격 화면은 지금 보이는 한 화면이 전부였다. 긴 빌드 로그나 테스트 결과는 위로 흘러가면 다시 볼 방법이 없어, 원격 pane에서 확인할 수 있는 것과 없는 것이 갈렸다. 이제 휠을 올리면 필요한 만큼만 호스트에서 받아와 이어서 보여준다.
- **원격 workspace 줄을 펼쳐 pane을 하나씩 들여다본다** — 사이드바에서 원격 workspace를 펼치면 그 안의 pane마다 제목, 작업 폴더 이름, 탭 수, 화면 크기, 지금 뭔가 돌고 있는지가 함께 나온다. 어느 pane에서 무엇이 도는지 하나씩 열어보지 않아도 된다. 경로는 마지막 폴더 이름만 보여주므로 원격 호스트의 전체 경로가 드러나지 않는다.
- **새 사이드바를 실험 기능으로 켤 수 있다** — Settings → App의 "New Sidebar (Experimental)"를 켜면 내 workspace 목록과 Peer Hosts가 따로 나뉜다. 원격 workspace는 로컬 목록에 섞이는 대신 그 호스트 아래에 미러로 붙는다. 기본값은 꺼짐이라 켜지 않으면 지금까지의 사이드바 그대로다.

### Fixed
- **원격 pane에 다시 붙으면 화면이 비어 보이던 문제** — `vim`이나 `htop` 같은 전체화면 프로그램을 띄워 둔 채 오래 두었다가 다시 붙으면, 그 프로그램이 뭔가를 새로 그리기 전까지 화면이 빈 채로 남았다(0.166.0에서 남겨 둔 문제). 이제 호스트가 현재 화면을 그대로 담아 보내므로 붙는 즉시 제대로 보인다.
- **스크롤백을 한 화면 넘게 올릴 수 없던 문제** — 휠을 계속 올려도 한 화면 위에서 더 가지 못하고 멈췄다.
- **원격 workspace 미러가 새 화면 전송 방식에서 어긋나던 문제** — 미러 창이 pane 배치를 갱신받지 못하는 경우가 있었다.

### Changed
- **출력이 쏟아지는 중에도 Ctrl+C가 바로 먹는다** — 원격 pane에서 로그가 대량으로 흐를 때 Ctrl+C를 눌러도 한참 뒤에야 멈췄다. ([#116](https://github.com/x-mesh/term-mesh/pull/116))

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.166.0] - 2026-07-22

### Added
- **원격 workspace를 명령 팔레트에서 바로 연다** — ⌘⇧O로 팔레트를 열면 저장한 호스트와 그 workspace가 함께 나온다. 사이드바를 뒤질 필요 없이 이름만 치면 된다. 단축키는 Settings에서 다른 키로 바꿀 수 있다.
- **원격 호스트를 명령줄에서 조작한다** — 지금까지 원격 연결은 사이드바를 직접 클릭해야만 가능했다. 이제 `term-mesh peer-hosts`로 상태를 보고, `peer-connect` / `peer-disconnect` / `peer-force-disconnect` / `peer-retry` / `peer-cancel`로 연결을 다루며, `peer-open-pane`과 `peer-open-mirror`로 원격 화면을 연다. 스크립트로 반복 작업을 맡길 수 있다.
- **워크스페이스 미러를 창마다 따로 연다** — 같은 원격 workspace를 여러 창에서 동시에 볼 수 있다. 창 크기가 서로 달라도 원격 터미널이 가장 좁은 쪽에 맞춰지므로 화면이 깨지지 않는다.

### Fixed
- **원격 호스트 줄에 아무 버튼도 뜨지 않던 문제** — pane을 열어 둔 채 연결을 끊으면 그 줄이 "연결됨"으로 남으면서 Connect도 Disconnect도 Cancel도 사라졌다. 앱을 껐다 켜는 것 말고는 손쓸 방법이 없었다. 이제 Force Disconnect가 항상 나오고, 그 호스트에서 연 pane과 미러를 한 번에 정리한다.
- **연결을 끊어도 pane 하나가 남던 문제** — 미러를 켜 둔 상태에서 연결을 정리하면 마지막 pane 하나가 반드시 살아남았다. 미러를 먼저 닫도록 순서를 바꿔 전부 사라진다.
- **연결이 멈추면 되돌릴 방법이 없던 문제** — 원격 접속이 도중에 멈추면 그 줄이 "연결 중"에서 영영 나오지 못했다. 이제 45초가 지나면 실패로 바뀌고 Retry가 나타나며, 줄을 클릭하거나 인라인 버튼으로도 다시 시도할 수 있다.
- **peer 단축키를 ⌘Q로 바꾸면 앱을 끌 수 없던 문제** — 재지정한 키가 종료·붙여넣기 Shelf·설정 다시 읽기보다 먼저 동작을 가로챘다. 이제 그런 키를 골라도 원래 기능이 우선한다.
- **원격 화면에 다시 붙을 때 앱이 죽던 문제** — 오래 켜 둔 원격 pane에 재접속하는 순간 종료될 수 있었다.
- **사이드바가 IP 대신 저장한 이름을 보여준다** — 프로필에 이름을 붙여 두었는데도 목록에는 원시 주소가 그대로 나오던 것을 고쳤다.
- **원격 pane을 열 때 묻던 불필요한 선택 창을 없앴다.**
- **`$SHELL`이 비어 있는 원격 호스트에서 접속이 실패하던 문제** — 계정에 설정된 로그인 셸로 대신 붙는다.

### Changed
- **원격 pane을 다시 열 때 예전 출력이 다시 흐르지 않는다** — 전에 큰 빌드 로그나 `find`를 돌린 pane을 열면 그 출력이 처음부터 다시 쏟아졌다. 이제 최근 화면만 받아온다.

  다만 `vim`이나 `htop` 같은 전체화면 프로그램을 띄워 둔 채 오래 두었다면, 다시 붙었을 때 화면이 잠시 비어 보일 수 있다. 그 프로그램이 새로 뭔가를 그리면 정상으로 돌아온다. 근본적인 해결은 다음 버전에서 다룬다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.165.0] - 2026-07-22

### Added
- **복사한 텍스트를 Shelf에 저장할지 고를 수 있다** — 터미널에서 ⌘C로 복사한 글자는 Shelf에 7일간 보관되는데, 그 내용이 암호화 없이 디스크에 남는다. 터미널 복사에는 토큰이나 비밀번호가 섞이기 쉬워, Settings에서 이 저장을 끌 수 있게 했다. 꺼도 이미지 복사는 그대로 들어오고 고정해 둔 항목도 남는다. 기본값은 켜짐이라 지금까지의 동작은 그대로다.

### Fixed
- **Shelf에서 검색하면 키보드로 고를 수 없던 문제** — 검색창에 커서가 들어가는 순간 방향키와 Enter가 검색창에 먹혀, 아래에 "↑↓로 선택, Enter로 붙여넣기"라고 안내해 놓고 실제로는 되지 않았다. 이제 검색어를 입력한 채로도 방향키로 고르고 Enter로 붙여넣을 수 있다.
- **Shelf를 다시 열면 이전 검색어가 남아 있던 문제** — 지난번 검색어가 그대로 살아 있어, 그 검색어에 걸리는 항목이 없으면 Shelf에 아무것도 없는 것처럼 보였다. 이제 열 때마다 검색이 비워지고 가장 최근 항목부터 보인다.
- **원격 호스트 연결을 취소하면 다른 pane의 연결까지 끊기던 문제** — 같은 호스트에 여러 pane이 동시에 붙는 중이었다면, 사이드바에서 하나를 취소했을 때 나머지의 연결 시도까지 함께 죽었다.
- **원격으로 이미지를 보내는 도중 pane을 닫으면 앱이 죽던 문제** — 큰 이미지가 전송되는 사이에 해당 pane을 닫으면 이미 정리된 터미널에 결과를 되돌려주려다 앱이 종료될 수 있었다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.164.0] - 2026-07-22

### Added
- **복사해 둔 것을 모아 보는 Paste Shelf가 생겼다** — 터미널에서 ⌘C로 복사하면 그 내용이 Shelf에 쌓이고, ⌘⇧V로 언제든 꺼내 쓸 수 있다. 방향키나 j·k로 고르고 Enter로 붙여넣으며, 검색으로 지난 항목을 찾을 수 있다. 다른 앱에서 복사한 이미지는 Shelf를 열 때 함께 들어오고 미리보기로 확인된다. 오래 두고 쓸 항목은 핀으로 고정하고, 고정하지 않은 것은 7일 뒤 자동으로 사라진다.
- **원격 pane을 CLI로 조작할 수 있다** — `tm-agent peer send-key`로 원격 surface에 키를 보내고 `snapshot`으로 현재 화면을 받아온다. 원격으로 이미지를 붙여넣는 동안에는 전송 중이라는 표시가 화면에 떠서, 큰 파일이 넘어가는 중인지 멈춘 것인지 구분된다.

### Fixed
- **원격 터미널을 `--plain`으로 볼 때 한글이 통째로 사라지던 문제** — `peer attach --plain`이 색상 코드를 걷어내면서 한글·이모지·박스 문자까지 함께 지웠다. 화면에 공백만 남아 무슨 내용인지 알 수 없었다. 이제 글자는 그대로 두고 escape 시퀀스만 걷어낸다.
- **Shelf 이미지를 여러 장 보내면 첫 장만 도착하던 문제** — 원격 pane에 이미지 두 장 이상을 한 번에 붙여넣으면 첫 장만 실제로 넘어가고 나머지는 내 컴퓨터의 경로가 그대로 전송됐다. 원격에는 없는 경로라 에이전트가 열지 못했다. 이제 모두 전송된다.
- **검색하다가 항목을 지우면 Enter가 먹통이 되던 문제** — Shelf에서 검색한 상태로 고른 항목을 삭제하면 선택이 보이지 않는 자리로 밀려나, Enter를 눌러도 아무 일도 일어나지 않았다.
- **Shelf가 꽉 차 있으면 앱을 켤 때마다 항목이 하나씩 사라지던 문제** — 저장 한도(20개)에 딱 맞게 차 있는 경우, 새로 넣는 것도 없는데 실행할 때마다 가장 오래된 항목과 그 이미지 파일이 조용히 지워졌다.
- **원격 연결을 취소하면 SSH 터널이 남아 쌓이던 문제** — 연결이 열리는 도중에 취소하면 이미 뜬 터널이 주인 없이 남아 계속 돌았다. 반복하면 원격 호스트에 끊기지 않는 연결이 쌓였다.
- **밝은 화면으로 바꿀 때 타이틀바만 검게 남던 문제** — 라이트·다크 전환 순간에 창 위쪽만 이전 색으로 남던 것을 고쳤다. 이제 앱 테두리는 터미널 배경이 아니라 선택한 화면 모드를 따른다.
- **설정에서 피어 ID를 볼 때 키체인 창이 다시 뜨던 문제** — 태그 빌드에서 설정 화면을 열면 이미 지나간 키체인 허용 요청이 또 나타나던 것을 고쳤다.
- **원격에 붙여넣은 파일이 계속 쌓이던 문제** — 원격 호스트로 넘어간 임시 파일이 지워지지 않고 남던 것을, 하루가 지나면 정리하도록 했다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.163.0] - 2026-07-21

### Fixed
- **로컬 pane에 붙여넣은 파일을 열 수 없던 문제** — 원격 pane을 하나라도 열어두면, 로컬 pane에 이미지나 파일을 붙여넣어도 원격에만 있는 경로가 대신 들어갔다. 로컬에서 도는 CLI 에이전트에게는 없는 파일이라 붙여넣기가 통째로 무용지물이었다. 이제 어느 pane에 붙여넣는지를 보고 판단하므로, 원격 연결을 열어둔 채로도 로컬 붙여넣기가 그대로 동작한다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.162.0] - 2026-07-21

### Added
- **터미널에 "맨 아래로" 버튼이 생겼다** — 스크롤을 위로 올려 지난 출력을 보고 있으면 pane 오른쪽 아래에 작은 버튼이 나타난다. 누르면 최신 출력으로 바로 돌아간다. 네 줄 이상 올라갔을 때만 나타나므로 평소에는 화면을 가리지 않고, 한글 입력줄을 열면 그 위로 비켜선다.
- **원격 pane이 끊겨도 보던 내용을 잃지 않는다** — 연결이 잠깐 끊겼다 돌아오면 그동안의 출력을 이어서 받아온다. 호스트가 최근 출력을 보관해 두었다가 재연결 시점부터 빠진 만큼만 다시 보내므로, 화면을 처음부터 다시 그리거나 중간이 빈 채로 남지 않는다.

### Fixed
- **새 터미널이 열리지 않던 문제** — 원격 pane을 쓰다 보면 시스템의 터미널 자원이 조금씩 새어 나가, 결국 term-mesh뿐 아니라 다른 터미널 앱에서도 새 창이 열리지 않는 상태가 됐다. pane을 띄울 때 이전 pane의 자원이 딸려가던 것과, 데몬이 종료될 때 pane들이 회수되지 않고 남던 것을 함께 고쳤다.
- **원격 pane의 입력이 굼뜨던 문제** — 타이핑이 한 박자씩 밀려 도착하던 것을 고쳤다. relay 연결이 작은 조각을 모았다가 보내는 대신 즉시 내보낸다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.161.0] - 2026-07-20

### Added
- **CLI 에이전트가 훅 하나로 알림을 띄울 수 있다** — Claude·Codex 등 어떤 CLI 에이전트든 훅에서 알림을 올릴 수 있게 됐다. 알림에는 어느 pane에서 왔는지가 담기고, pane 이름도 그 안에서 도는 에이전트 이름을 따라간다. workspace 카드 역시 알림을 띄운 pane의 이름으로 표시되어, 알림만 보고도 어디서 온 것인지 바로 알 수 있다.
- **원격 호스트 알림 설정이 한 번에 끝난다** — 호스트마다 스크립트를 올리고 훅을 엮던 과정을 명령 하나로 대신한다. 호스트 편집기의 Test는 이제 "이 호스트의 에이전트가 실제로 나에게 알림을 보낼 수 있는가"까지 함께 답한다.
- **원격 호스트가 얼마나 바쁜지 타이틀바에서 보인다** — 호스트가 자기 부하를 보고하고, 1·5·15분 로드 애버리지 세 개와 디스크 사용량이 함께 표시된다.
- **Remote Work가 무슨 일을 하고 있는지 말한다** — 터널 연결·해제와 그 사유, 원격 pane 부착·종료, 워크스페이스 미러의 상실과 재연결, 붙여넣은 파일의 전송 크기와 소요 시간, 체크포인트가 실제로 실행한 명령까지 Live Activity에 남는다. 이전에는 실패해도 화면에 아무 흔적이 없어 무엇이 잘못됐는지 알 수 없었다.
- **원격 경로가 다른 저장소 안에 있으면 알려준다** — 프로젝트로 묶으려는 원격 폴더가 이미 다른 Git 저장소에 속해 있을 때 그 사실을 밝힌다.

### Fixed
- **끊긴 SSH 터널이 계속 쌓이던 문제** — 남은 터널을 정리하는 절차가 프로세스 목록을 읽다 멈춰 한 번도 끝까지 돌지 못했다. 그 바람에 종료된 앱이 남긴 SSH 연결이 원격 호스트에 계속 붙어 있었다. 이제 실행할 때마다 정리되고, 무엇을 정리했는지 Live Activity에 남는다.
- **워크스페이스 미러가 "reconnecting…"에서 영영 멈추던 문제** — 호스트가 죽은 게 아니라 응답만 멈춘 경우(노트북 절전, 네트워크 블랙홀) 재연결이 첫 시도에서 물려 재시도도 포기도 하지 않았다. 이제 제한 시간을 두고 다시 시도하며, 시도 상황이 로그에 남는다.
- **커맨드 팔레트가 터미널에 가려지던 문제** — 터미널 위에서 팔레트를 열면 pane 사이 틈에 걸친 부분만 보이고 나머지가 덮이던 것을 고쳤다.
- **브랜치 이름으로 워크스페이스를 찾을 때 순위가 낮던 문제** — 폴더 이름으로 찾을 때와 달리 브랜치 이름 전체로 검색하면 한참 아래에 나오던 것을 같은 기준으로 맞췄다.
- **원격 호스트 수치가 뒤섞여 보이던 문제** — 여러 호스트의 부하 값이 서로 구분되지 않던 것을 고쳤다.
- **호스트가 먼저 보낸 알림이 응답을 깨뜨리던 문제** — 요청에 대한 답을 기다리는 중 호스트가 자발적으로 보낸 메시지가 끼어들면 그 응답이 어긋나던 것을 고쳤다.
- **알림의 출처가 잘못 표시되던 문제** — pane이 자신이 어느 터미널에 붙어 있는지 모르거나, 실행 창의 정체성이 pane에 그대로 넘어가 알림이 엉뚱한 곳에서 온 것처럼 보이던 것을 바로잡았다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.160.0] - 2026-07-19

### Added
- **Remote Work 패널을 명시적 바인딩 기반으로 개편** — 어떤 로컬 폴더와 어떤 원격 폴더를 짝지을지 직접 골라 등록하고, 등록한 프로젝트 쌍을 대상으로 Prepare/Checkpoint가 동작한다. 패널 상단에 로그 레벨(Info/Debug)과 dry-run 체크박스가 생겨, 실제로 실행하지 않고도 어떤 동작이 일어날지 먼저 확인할 수 있다. 활동 로그는 선택·복사가 가능해졌다.
- **붙여넣기가 원격 pane에 실제 파일을 전달** — 클립보드의 이미지나 파일을 원격 pane에 붙여넣으면 이전에는 로컬 경로 문자열만 전달되어 원격에서 파일을 찾을 수 없었다. 이제 파일 자체가 함께 전송되어 원격에서 바로 열어볼 수 있다.

### Fixed
- **출력이 몰릴 때 원격 pane이 끊기거나 화면이 잘리던 문제** — 무거운 출력이 이어지는 동안 relay pane 연결이 죽거나 내용이 잘려 보이던 현상을 고쳤다.
- **SGR 마우스 버튼·Shift+Tab·kitty 키가 원격에 전달 안 되던 문제** — 특정 마우스 버튼 조합과 일부 특수 키 입력이 원격 호스트로 전달되지 않던 것을 고쳤다.
- **비정상 입력으로 인한 크래시 방지** — 조작된 CSI/kitty 키 시퀀스가 데몬을 크래시시킬 수 있던 취약점을 막았다.
- **pane을 닫을 때 데몬 전체가 멈추던 경우 방지** — 좀처럼 종료되지 않는 프로세스를 강제 종료하는 도중 데몬이 함께 멈춰버릴 수 있던 경합 조건을 없앴다.
- **데몬이 SIGTERM으로 정상 종료되지 않던 문제** — 백그라운드 파일 감시 스레드 때문에 종료 신호를 받고도 프로세스가 남아있던 것을 고쳤다.
- **Shift+PageUp/Down/Home/End 스크롤백 단축키 복구** — 회귀로 동작하지 않던 스크롤백 이동 단축키를 되살렸다.
- **Mac을 호스트로 쓸 때 원격 workspace 삭제·이름변경이 안 되던 문제** — 뷰어 쪽에서는 정상 동작하던 workspace 삭제·이름변경이, Mac이 호스트인 경우에는 조용히 무시되던 것을 고쳤다.
- **호스트 연결이 완전히 끊겼을 때도 미러가 좀비로 남지 않도록** — 탭 제목만 바뀌고 닫히지는 않아 입력도 안 먹던 미러 workspace를 마저 정리했다.
- **SSH 호스트 프로필 중복 저장 방지** — 같은 접속 대상을 가리키는 프로필이 여러 개로 중복 저장되던 것을 정리했다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.159.0] - 2026-07-17

### Added
- **원격 workspace를 우클릭 한 번으로 현재 workspace의 pane으로** — 사이드바 Peer Hosts의 원격 workspace 항목에 "Open as Pane in Current Workspace" 메뉴가 생겼다. pane이 하나뿐인 workspace는 선택 창 없이 즉시 열리고, 여러 개면 그 workspace의 pane만 추려서 보여준다.
- **원격 surface 선택 창에 workspace 이름 표시** — "Open Surface as Pane…"에서 shell을 고를 때 각 항목에 소속 workspace 이름이 함께 표시되어 원하는 pane을 찾기 쉬워졌다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.158.0] - 2026-07-17

### Fixed
- **원격에서 삭제된 workspace의 미러가 좀비로 남던 문제 수정** — 호스트에서 workspace를 삭제하면 뷰어에 열려 있던 라이브 미러 workspace가 입력도 안 되고 닫히지도 않는 멈춘 상태로 남던 것을 고쳤다. 이제 삭제 통지를 받으면 미러 workspace가 자동으로 닫히고 알림으로 안내한다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.157.0] - 2026-07-17

### Added
- **호스트 편집기에서 원격 term-meshd 버전 확인 + 원클릭 업데이트** — Peer Host 편집기의 Test 버튼이 원격 term-meshd 버전을 확인해 최신·업데이트 가능·레거시 상태를 표시하고, 구버전이면 Update 버튼으로 기존 설치 경로를 재사용해 바로 업데이트한다. 업데이트가 진행되는 동안 같은 호스트로의 중복 설치는 차단되고, 실패한 설치는 곧바로 재시도할 수 있다. 이 릴리즈부터 term-meshd 버전이 앱 버전과 동기화되어(`daemon.status`에 노출) 버전 비교가 의미를 갖는다 — 그 이전에 설치된 데몬은 "legacy"로 표시된다.
- **피어 replay 버퍼 크기 설정 가능** — 뷰어가 pane에 붙을 때 재생되는 최근 출력 버퍼가 64 KiB에서 기본 1 MiB로 커졌고, `TERMMESH_PEER_REPLAY_BYTES` 환경 변수 또는 `tm-agent daemon replay-capacity --set 2mb`로 실행 중에도 조정할 수 있다(4 KiB–64 MiB).

### Fixed
- **사이드바에서 편집한 호스트 소켓 경로가 무시되던 문제 수정** — 저장된 호스트의 소켓 경로를 수정해도 연결이 수정 전에 캐시된 경로로 조용히 터널링하던 것을 고쳤다. 비워두면(자동 탐지) 기존처럼 탐지된 경로를 재사용한다.
- **term-meshd가 중지 요청(SIGTERM) 후 종료되지 않던 문제 수정** — 파일 감시 스레드가 프로세스 종료를 막아 서비스 중지·재시작이 영원히 걸리던 것을 고쳤다. 앱 쪽에도 SIGKILL 폴백이 추가되어 구버전 데몬도 확실히 정리된다.
- **라이브 미러 pane에서 대량 출력 시 잘린 화면이 복구되지 않던 문제 수정** — 출력 드롭 감지와 자동 화면 복구가 일반 relay pane에만 적용되고 workspace 라이브 미러 pane에는 빠져 있던 것을 고쳤다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.156.0] - 2026-07-16

### Fixed
- **피어 릴레이 pane이 출력이 몰릴 때 끊기거나 화면이 깨지던 문제 수정** — 하트비트가 backpressure(응답 지연)를 연결 끊김으로 오판해 pane을 닫아버리던 문제와, 호스트가 밀린 출력을 조용히 버려 화면이 잘려 보이던 문제를 고쳤다. 끊김이 감지되면 자동으로 화면을 다시 그린다.
- **피어 릴레이에서 SGR 마우스 클릭/드래그, Shift+Tab, kitty 키가 무시되던 문제 수정** — 뷰어가 보낸 마우스 이벤트와 일부 키 입력이 인식되지 못하고 버려지던 것을 고쳐, 원격 vim·htop 등에서 마우스 선택·드래그와 역방향 탭 이동이 정상 동작한다.
- **조작된 원격 터미널 시퀀스로 인한 크래시 방지** — 매우 긴 숫자 필드를 가진 CSI/kitty 시퀀스를 원격 호스트가 보내면 정수 오버플로로 앱이 크래시하던 문제를 막았다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.155.0] - 2026-07-15

### Added
- **원격 호스트에서 여러 워크스페이스 관리** — Linux 피어 호스트 하나에 이름 붙은 워크스페이스를 여러 개 만들고 전환할 수 있다. 사이드바 호스트 옆 + 버튼으로 새 워크스페이스를 만들고, 우클릭으로 이름 변경·삭제가 가능하다(마지막 하나는 삭제할 수 없다). 호스트 이름 옆에 워크스페이스 개수가 표시된다(예: `jw-server (3)`).
- **Peer Host를 리치 프로파일로 저장** — 이름, SSH 대상, 포트, 식별 키, 색상, 아이콘을 사이드바에서 직접 추가·편집·삭제한다. 연결 테스트와 원격 설치를 도와주는 진단(doctor) 기능이 추가됐다.
- **호스트 workspace 라이브 미러** — 사이드바 원격 workspace 우클릭 → "Open as Live Workspace in Main Window"로 호스트의 split 레이아웃을 메인 윈도우 workspace에 실시간 동기화한다. 호스트에서 pane을 나누거나 닫으면 로컬이 즉시 따라오고, 로컬에서 Cmd+D/Cmd+W/divider를 조작하면 호스트로 전달돼 호스트가 레이아웃의 주인으로 유지된다(양방향 수렴). 재접속 시 자동 재동기화.
- **원격 peer surface를 메인 윈도우 pane으로** — 별도 relay 창 없이, 연결 다이얼로그의 "Open as a pane in the current workspace" 체크박스(또는 사이드바 Peer Hosts 우클릭)로 원격 surface가 현재 workspace의 일반 Bonsplit pane으로 열린다. 한 workspace에 로컬 pane과 여러 서버의 원격 pane을 자유롭게 혼합할 수 있고, split/zoom/탭 이동이 로컬 pane과 동일하게 동작한다. 같은 호스트의 pane들은 SSH 터널 하나를 공유하며 마지막 pane을 닫으면 터널도 정리된다.
- **입력 대상 호스트 시각 신호** — 포커스된 pane이 원격이면 타이틀바에 호스트별 색 그라데이션이 켜지고(로컬 포커스로 돌아오면 원상복구), 모든 원격 pane은 상단 컬러 스트립과 탭 제목의 `이름 ⌁ 호스트` 칩으로 상시 식별된다. 원격 끊김 시 pane 자리에 배너가 뜨고 Reconnect 한 번으로 재접속된다.
- **피어 연결 시 원격 소켓 경로 자동 탐지** — 소켓 필드를 비워두면 ssh로 원격 호스트의 기본 위치(`peer.env`의 `TERMMESH_PEER_SOCKET` → `$XDG_RUNTIME_DIR/tm-peer.sock` → `/run/user/<uid>/tm-peer.sock` → `/tmp/term-mesh-peer-<uid>/peer.sock`)를 순서대로 확인해 첫 번째 살아있는 소켓을 자동으로 사용한다. Linux 설치기 기본 구성이면 SSH target만 입력하면 된다.
- **사이드바 레이아웃 상태 유지** — 사이드바 너비와 섹션·호스트 접힘 상태가 앱을 재시작해도 유지된다.

### Changed
- **Peer 관련 진입점이 사이드바 중심으로 재편** — "Remote Hosts"가 "Peer Hosts"로 이름이 바뀌고, 흩어져 있던 연결 다이얼로그 대신 사이드바에서 호스트를 관리·연결한다. 피어 워크스페이스는 사이드바와 pane 상단 스트립이 같은 호스트 색상 그라데이션으로 표시돼 어느 워크스페이스가 원격인지 한눈에 구분된다.
- **"Open as Snapshot Workspace" 제거** — 한 번만 복제되던 스냅샷 모드가 라이브 미러와 혼동을 줘서 제거됐다. 실시간으로 동기화되는 Live Mirror만 남는다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

### Added
- **호스트 workspace 라이브 미러** — 사이드바 원격 workspace 우클릭 → "Open as Live Workspace in Main Window"로 호스트의 split 레이아웃을 메인 윈도우 workspace에 실시간 동기화한다. 호스트에서 pane을 나누거나 닫으면 로컬이 즉시 따라오고, 로컬에서 Cmd+D/Cmd+W/divider를 조작하면 호스트로 전달돼 호스트가 레이아웃의 주인으로 유지된다(양방향 수렴). 재접속 시 자동 재동기화. 한 번만 복제하는 기존 방식은 "Open as Snapshot Workspace"로 남아 있다.
- **원격 peer surface를 메인 윈도우 pane으로** — 별도 relay 창 없이, 연결 다이얼로그의 "Open as a pane in the current workspace" 체크박스(또는 사이드바 Remote Hosts 우클릭)로 원격 surface가 현재 workspace의 일반 Bonsplit pane으로 열린다. 한 workspace에 로컬 pane과 여러 서버의 원격 pane을 자유롭게 혼합할 수 있고, split/zoom/탭 이동이 로컬 pane과 동일하게 동작한다. 같은 호스트의 pane들은 SSH 터널 하나를 공유하며 마지막 pane을 닫으면 터널도 정리된다.
- **입력 대상 호스트 시각 신호** — 포커스된 pane이 원격이면 타이틀바에 호스트별 색 그라데이션이 켜지고(로컬 포커스로 돌아오면 원상복구), 모든 원격 pane은 상단 컬러 스트립과 탭 제목의 `이름 ⌁ 호스트` 칩으로 상시 식별된다. 원격 끊김 시 pane 자리에 배너가 뜨고 Reconnect 한 번으로 재접속된다.
- **피어 연결 시 원격 소켓 경로 자동 탐지** — SSH 연결 다이얼로그에서 소켓 필드를 비워두면 ssh로 원격 호스트의 기본 위치(`peer.env`의 `TERMMESH_PEER_SOCKET` → `$XDG_RUNTIME_DIR/tm-peer.sock` → `/run/user/<uid>/tm-peer.sock` → `/tmp/term-mesh-peer-<uid>/peer.sock`)를 순서대로 확인해 첫 번째 살아있는 소켓을 자동으로 사용한다. Linux 설치기 기본 구성이면 SSH target만 입력하면 된다.
- **메뉴바 "Connect to Recent Peer" 서브메뉴** — 최근 접속한 피어 호스트(8개)를 메뉴바에서 원클릭으로 재접속. 다이얼로그를 거치지 않는다.

## [0.154.0] - 2026-07-14

### Added
- **Linux 서버를 GUI 없이 tmux 대체 호스트로 쓸 수 있게 됨** — `term-meshd` 데몬만 설치하면 셸이 SSH 접속과 무관하게 계속 살아있고, split/close/tab/divider 같은 pane 조작이 macOS 앱에서 그대로 동작한다. 설치는 한 줄 스크립트로 systemd 사용자 서비스로 등록되며 로그아웃·재부팅에도 유지된다.
- **원격 피어 호스트의 대시보드를 SSH 터널로 그대로 볼 수 있음** — 피어 연결 시 같은 SSH 프로세스가 원격 호스트의 대시보드(포트 9876)도 함께 로컬 `http://127.0.0.1:19876`으로 전달한다. 추가 네트워크 노출 없이 여러 호스트를 동시에 연결해도 각각 다른 로컬 포트로 열린다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.153.0] - 2026-07-13

### Fixed
- **피어 뷰어에서 원격 전체화면 앱(Claude Code, vim, htop)이 마우스 휠로 스크롤되지 않던 문제 수정** — 뷰어가 보낸 휠 이벤트(SGR 마우스 리포트)를 호스트 입력 경로가 조용히 버리고 있었다. 이제 호스트 pane의 실제 마우스 모드에 맞춰 다시 전달하며, 스크롤 속도도 로컬과 1:1로 맞는다.
- **headless pane(fleet/에이전트 워커)에 피어로 붙었을 때 마우스 휠이 동작하지 않던 문제 수정** — 접속 전에 켜진 마우스 리포팅 모드를 데몬이 추적했다가 접속 시점에 재생한다. 일반 셸 pane에는 아무것도 재생하지 않아 기존 동작이 그대로 유지된다.

> 두 수정 모두 **접속 대상 호스트**가 이 버전 이상일 때 적용된다. 와이어 포맷은 바뀌지 않아 구버전 피어와도 그대로 연결된다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.152.0] - 2026-07-10

### Changed
- **원격 피어 워크스페이스를 열 때 pane마다 따로 연결하지 않고 하나의 연결을 공유하며 pane들을 동시에 붙인다** — 워크스페이스가 더 빨리 열리고, 연결 수와 하트비트가 pane 수에 비례해 늘어나지 않는다.
- **원격 피어의 터미널 출력을 짧은 창(6ms)으로 묶어 전송한다** — 출력이 쏟아질 때 전송 횟수가 줄어든다. 첫 출력은 즉시 보내므로 타이핑 반응성은 그대로다.
- **릴레이 헬퍼가 유휴 상태에서 초당 10번 깨어나던 동작을 없앴다** — 이제 실제로 보낼 데이터가 있을 때만 깨어난다.
- **가려진 피어 릴레이 창의 GPU 메모리를 회수한다** — 창이 다른 창에 덮이면 렌더러 자원을 반납했다가 다시 보일 때 복구한다.

### Fixed
- **피어 연결이 끊겼을 때 "재연결 중" 안내가 30초 뒤에야 뜨던 문제 수정** — 첫 하트비트 누락(약 10초)에 바로 표시하고, 조용히 회복되면 안내를 정리한다.
- **다른 뷰어가 이미 보고 있는 pane에 붙을 때 색상과 스타일이 사라지던 문제 수정** — 화면을 일반 텍스트로 다시 그리지 않고 원본 출력을 그대로 재생한다. 다만 아무도 보고 있지 않은 pane에 처음 붙는 경우는 여전히 텍스트 스냅샷이며, 후속 릴리즈에서 개선할 예정이다.

> 출력 코얼레싱과 색상 보존은 **접속 대상 호스트**가 이 버전 이상일 때 적용된다. 와이어 포맷은 바뀌지 않아 구버전 피어와도 그대로 연결된다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.151.0] - 2026-06-30

### Added
- **피어 릴레이 연결이 끊겨도 창이 바로 닫히지 않고 Close 버튼이 있는 안내 오버레이를 표시** — 원격 호스트 연결이 끊기면 창이 자동으로 사라지는 대신 끊김 상태를 보여주고 직접 닫을 수 있게 했다.
- **같은 피어 호스트로의 중복 연결 방지** — 이미 연결된 호스트로 다시 연결을 시도하면 차단한다.

### Changed
- **피어 전송에 연결/읽기 타임아웃 추가** — 응답이 없거나 도달할 수 없는 호스트에서 무기한 멈추지 않고 빠르게 실패한다.
- **피어 메뉴에서 긴 호스트명과 작업 경로를 잘라 표시** — 메뉴가 과도하게 늘어나지 않도록 했다.

### Fixed
- **clean 종료(goodbye) 후 피어 릴레이가 약 30초간 멈춰 있던 문제 수정** — 양방향 펌프가 즉시 정리된다.
- **응답 없는 피어와 연결을 끊을 때 메인 스레드가 멈출 수 있던 문제 수정**.
- **릴레이 종료 콜백이 세션당 2~3회 중복 실행되던 문제 수정** — 이제 정확히 한 번만 호출된다.
- **시그널로 중단된(EINTR) 릴레이 입출력에서 가짜 끊김이 발생하던 문제 수정** — 죽은 writer로 프레임이 조용히 유실되던 문제도 함께 고쳤다.
- **데몬이 빠른 연속 리사이즈를 합쳐 처리(논블로킹 SIGWINCH)** — 리사이즈가 몰릴 때의 불안정을 줄였다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.150.0] - 2026-06-15

### Fixed
- **장시간 사용 시 메모리(GPU)가 수십 GB까지 쌓이던 문제** — 다른 워크스페이스로 가려져 보이지 않는 터미널이 Metal 렌더러의 GPU 리소스(스왑 체인·IOSurface, 표면당 약 40MB)를 계속 붙들고 있어, 워크스페이스·탭을 많이 열고 오래 쓰면 메모리가 수십 GB까지 누적되던 문제를 수정했다. 이제 일정 시간 보이지 않은 터미널은 GPU 리소스를 자동으로 반납하고(터미널 내용·세션은 그대로 유지), 다시 보일 때 복원한다.

### Changed
- **pane 전체화면(zoom) 처리 일원화** — 탭바 zoom을 delegate 경로로 통일하고 내부 panel ID 매핑을 바로잡아, zoom 토글 시 대상 pane이 잘못 처리되던 경계 케이스를 줄였다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.149.0] - 2026-06-11

### Fixed
- **pane 전체화면(zoom) 시 터미널이 좌상단에 이전 크기로 고착되던 문제** — zoom 토글이 내부 ID 불일치로 zoom 대상 pane의 터미널까지 숨겼다가 되살리는 과정에서 race에 지면, 화면이 좌상단에 구 크기로 박히고 입력도 이전 폭으로 줄바꿈되던 문제를 수정했다. zoom 직후 geometry 재동기화 안전망도 추가했다.
- **탭 우클릭 메뉴의 "Zoom Pane"이 동작하지 않던 문제** — 메뉴 선택이 무시되던 것을 수정했고, 탭의 zoom 해제 버튼도 동일 경로로 통일해 해제 후 다른 pane이 검게 남을 수 있던 가능성을 차단했다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.148.0] - 2026-06-10

### Changed
- **내장 터미널 엔진(ghostty)을 최신 upstream 리비전으로 업데이트** — fork를 상위 ghostty(fork/main)의 최신 상태로 올려, 그동안 누적된 상위 터미널 엔진의 개선과 버그 수정을 반영했다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.147.0] - 2026-06-09

### Added
- **에이전트 watch의 유령(phantom) watcher 자동 진단·복구 — `tm-agent watch doctor`** — watch에 watcher가 등록은 됐지만 실제 pane이 만들어지지 않은 "유령" 상태를 감지해 자동으로 다시 만든다. 이전에는 이 상태에서 watch를 켜면 매 점검이 `workspace_missing`으로 실패하기만 했다. 살아있는 watcher는 건드리지 않고, 팀 종류에 맞게 안전하게 복구한다.

### Fixed
- **peer 창에서 긴 텍스트를 붙여넣으면 깨지거나 이후 입력이 멈추던 문제** — 붙여넣기 시작 프레임에서 멀티바이트(한글·이모지) 글자의 끝 바이트가 내부 전송 경계에 걸치면 중복 전송돼 글자가 깨지고, 붙여넣기 종료 시퀀스가 불완전하게 끝나면 타이머 재전송이 무한 반복돼 이후 키 입력이 삼켜지던(먹통) 문제를 함께 수정했다.
- **New Agent Team에서 직접 만든 custom 팀 프리셋의 편집이 저장되지 않던 문제** — custom 프리셋에 에이전트를 추가하거나 모델을 바꿔도 저장되지 않고, 앱을 다시 켜면 프리셋 자체가 사라지던 문제. 이제 custom 프리셋 편집이 즉시 저장되고, 이름만 붙여둔 빈 프리셋도 다음 실행까지 보존된다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.146.0] - 2026-06-04

### Fixed
- **peer 창에서 긴 텍스트를 붙여넣을 때 간헐적으로 입력이 먹통이 되던 문제** — 붙여넣기 끝을 알리는 제어 시퀀스가 내부 전송 경계에 정확히 걸치면 붙여넣기가 닫히지 않아 이후 키 입력이 삼켜지던 문제. 쪼개진 제어 시퀀스를 다음 프레임에서 이어붙여 항상 정상적으로 닫히게 했다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.145.0] - 2026-06-03

### Fixed
- **peer 창에서 한글 등 멀티바이트 텍스트를 붙여넣으면 깨지던 문제** — 다른 호스트의 pane에 한글·이모지 등을 복붙할 때 "결과"가 "ê²°ê³¼"처럼 깨지던 문제. 붙여넣기가 내부 전송 프레임 경계에서 쪼개질 때 불완전한 UTF-8 바이트를 다음 프레임으로 이어붙이도록 해 글자가 온전히 전달된다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.144.0] - 2026-06-03

### Fixed
- **원격 peer 화면(pane)이 비어 보이던 문제** — 다른 호스트의 작업 공간을 peer로 접속해 볼 때, 처음 연결한 직후나 창 크기를 바꿀 때 pane이 검게 비어 보이던 문제(v0.139.0 회귀). 리사이즈 시 화면을 지운 뒤 호스트의 현재 화면을 다시 보내도록 해, 일반 쉘이든 vim·htop 같은 전체화면 앱이든 내용이 바로 복원된다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.143.0] - 2026-06-02

### Fixed
- **에이전트 watch가 점검 결과 제출에 실패하지 않음** — GUI watch의 watcher(claude/codex)가 drift 점검 결과(verdict)를 제출할 때 heredoc 본문이 누락되거나 "no active task"로 거부돼 여러 번 재시도하던 문제. `tm-agent reply`가 이제 stdin(heredoc/pipe) 본문도 읽고, 일회성 watcher는 닫을 task가 없어도 정상 종료하며, 일시적인 메시지 전송 실패에도 작업 완료를 건너뛰지 않는다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.142.0] - 2026-06-02

### Fixed
- **여러 term-mesh가 동시에 떠 있을 때 `tm-agent` 명령이 엉뚱한 인스턴스에 붙던 문제** — production 앱과 `--tag`/STAGING 빌드를 함께 실행하면, 일반 pane에서 실행한 `tm-agent attach`/`read`/`collect`가 자기 앱의 daemon이 아니라 다른 인스턴스의 daemon에 연결돼 `not_in_workspace`로 실패하던 문제. 각 pane이 자신이 속한 앱의 control socket을 우선 사용하도록 해 각 명령이 올바른 daemon으로 라우팅된다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.141.0] - 2026-06-02

### Added
- **`/watch test` — watch 파이프라인 즉시 검증** — `/watch on` 후 첫 자율 점검(최대 interval, 기본 300s)을 기다리지 않고 한 번의 drift 점검을 즉시 강제 실행해 watcher가 실제로 동작하는지(spawn → verdict → 기록) 확인한다.
- **GUI watcher pane 실행 모델** — GUI 팀에서 자율 watch가 숨은 headless one-shot 대신 떠 있는 watcher pane(claude/codex)을 recycle하고 review를 보내 verdict를 받는다. watcher의 추론 과정이 pane에 그대로 보여 신뢰·교정이 쉬워졌다. 순수 headless 팀은 종전 one-shot을 유지한다.

### Fixed
- **codex 등 사용자 설치 CLI가 watcher로 정상 실행** — GUI 앱이 띄운 daemon이 launchd 최소 PATH를 상속해 `~/.local/bin/codex` 같은 사용자 설치 CLI를 못 찾아 watcher spawn이 매번 실패하던 문제. daemon이 표준 사용자 bin 경로(`~/.local/bin`, `~/.cargo/bin`, Homebrew 등)를 복구하도록 수정.
- **`watch status`가 실패한 점검을 드러냄** — watcher가 매 tick 실패하는데도 status가 정상으로 보이던 문제. 성공 시각(`last_ok`)과 시도 시각을 분리하고 `health`/`error`를 노출해, 계속 실패하는 watch가 즉시 드러난다.
- **codex watcher verdict 회수** — codex headless watcher가 spawn은 되지만 출력을 못 읽어 매번 timeout하던 문제. codex 프로토콜 어댑터를 추가해 verdict를 정상 회수한다.
- **워크스페이스-로컬 팀(`ws-…`)의 에이전트 명령** — `attach`로 만든 `ws-…` 팀에서 `read`/`collect`/`inbox`/`send`가 기본 팀(`live-team`)으로 잘못 해석되던 문제. team 해석에 `--team` 옵션과 workspace fallback을 추가해 해결.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.140.0] - 2026-06-02

유지보수 릴리즈 — 사용자 영향 변경 없음. leader-as-watch-target watch fallback의 daemon e2e 회귀 테스트를 추가했다(내부 변경).

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.139.0] - 2026-06-02

### Added
- **`/watch`가 worker 없는 팀에서 leader를 감시** — `attach`로 만든 1인 팀처럼 감시할 worker가 없을 때, `/watch`가 leader pane 자체를 감시 대상으로 삼는다. `--target leader`로 명시하거나, `--target all`인데 worker가 0이면 자동으로 leader로 전환된다(worker가 한 명이라도 있으면 종전대로 worker만 감시). leader 대상일 때는 진행 중인 미완 출력을 drift로 오판하지 않고, drift 보고에 `[self-watch]` 표식을 단다.

### Fixed
- **원격 viewer에서 TUI 리사이즈 시 화면 깨짐 수정** — 원격 peer로 접속해 보는 화면에서 창 크기를 바꿀 때 vim·htop 같은 절대 커서 TUI의 출력이 깨지거나 중복되던 문제. 리사이즈 시 stale한 그리드를 지우고 다시 그리도록 해 해결했다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.138.0] - 2026-06-01

### Added
- **`/watch` 마법사에서 watcher CLI 선택** — `/watch`를 처음 설정할 때 watcher를 실행할 CLI(claude/codex/gemini/kiro, 기본 claude)를 고를 수 있다. 선택한 CLI가 watcher pane과 자율 헤드리스 점검 양쪽에 모두 적용된다.
- **Codex pane에서 네이티브 슬래시 커맨드** — 앱이 `/team`, `/tm`, `/tm-op`, `/watch` 등 팀 커맨드의 Codex 프롬프트를 `~/.codex/prompts/`에 자동 설치한다. 이제 Codex 리더·에이전트 pane에서도 네이티브 `/<command>` 형태로 팀 커맨드를 쓸 수 있다.

### Fixed
- **`/watch` 첫 설정이 더 견고해짐** — `/watch`를 처음 켤 때 워크스페이스에 단일 단계로 watcher를 붙이도록 바꿔, 간헐적으로 발생하던 watch 설정 실패를 없앴다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.137.0] - 2026-06-01

### Added
- **에이전트 팀: 사이드바 행에서 에이전트 리사이클** — 사이드바의 에이전트 행 우클릭 메뉴에 "Recycle Agent" / "Recycle Agent (Force)"가 추가됐다. 기존엔 에이전트 터미널 화면 우클릭에만 있어 찾기 어려웠다.

### Fixed
- **Homebrew 자동 업데이트가 한 번에 최신 버전으로** — 여러 버전이 밀려 있을 때(예: 0.135 → 0.137) 중간 버전(0.136)을 거쳐 여러 번 업데이트해야 하던 문제. 이제 업데이트 전에 tap을 갱신해 단일 업데이트로 곧장 최신 버전까지 올라간다. 메뉴바 펄(pill)에 표시되는 "최신 버전"도 stale한 중간 버전 대신 실제 최신 버전을 반영한다.
- **`tm-agent watch status`가 활성 watch를 표시** — watch를 켜도 `tm-agent watch status`가 항상 "No watches configured"로 표시되던 문제. CLI가 JSON-RPC 응답 envelope를 잘못 파싱한 것으로, daemon과 실제 watch 동작은 정상이었다. 이제 활성 watch 상태를 올바로 보여준다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.136.0] - 2026-06-01

### Added
- **원격 peer 접속 시 호스트의 모든 창에 접속** — connect-to-peer로 원격 호스트에 연결하면 이제 활성 창 하나가 아니라 **호스트의 모든 term-mesh 창의 모든 workspace**가 보인다. workspace 선택 창과 사이드바는 창이 여러 개일 때 **창별 섹션**으로 그룹핑되고(같은 제목의 탭도 어느 창인지 구분됨), 창이 하나면 기존 평면 목록을 그대로 유지한다. (이 기능은 vim ESC 수정과 마찬가지로 **원격 호스트** 측 빌드가 업데이트되어야 적용된다.)
- **에이전트 팀: 작업 풀 자동 소진 (auto-claim-next)** — 작업을 마친 유휴 에이전트가 리더의 추가 지시 없이 미할당 작업 풀에서 다음 작업을 스스로 가져온다. `tm-agent task create`(미할당)로 작업을 쌓고 `tm-agent claim`을 한 번만 보내면, 에이전트들이 풀을 알아서 비운다. 지정한 에이전트에게 직접 위임한 작업(`delegate`/`fan-out`)에는 영향을 주지 않는다.
- **에이전트 팀: 작업 의존성 지정 (`tm-agent task create --depends-on a,b`)** — 작업 간 선후 관계를 지정하면, 선행 작업이 모두 완료될 때까지 해당 작업은 claim되지 않는다(우선순위가 더 높아도 게이트가 우선).
- **에이전트 팀: 결정적 pane 지정 전송 (`tm-agent send/delegate --panel`)** — 같은 이름의 에이전트 pane이 여러 개일 때 특정 pane을 명시해 전송할 수 있고, fan-out도 각 대상을 서로 다른 pane에 결정적으로 분배한다.

### Fixed
- **에이전트 팀: 수동 `tm-agent claim` 복구** — `tm-agent claim`(및 work-pool 패턴 `broadcast 'tm-agent claim'`)이 내부 라우팅 누락으로 `unknown_method`를 반환하며 동작하지 않던 문제. 이제 정상적으로 작업 풀에서 작업을 가져온다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.135.0] - 2026-05-31

### Fixed
- **원격 peer 연결에서 vim 등 TUI 입력이 먹통 되던 문제 수정** — connect-to-peer로 접속한 원격 호스트에서 vim을 편집할 때, 화살표 이동은 되지만 ESC를 누른 뒤 `:wq!` 같은 문자열을 입력하면 키가 누락되거나 입력이 중간에 멈추던 버그. 호스트 측 키 재인코딩 파서(`sendPeerInputBytes` / `trailingIncompleteEscape`)가 "ESC + 일반 문자"(예: ESC 다음 `:`)를 프레임 경계에서 잘린 미완성 escape 시퀀스로 오판해, 입력을 32바이트가 쌓일 때까지 버퍼에 가둬두고 한꺼번에 쏟아내던 것이 원인이었다. 이제 ESC 다음에 escape 시퀀스를 시작할 수 없는 바이트가 오면 즉시 전달하고, 뒤따르는 입력이 없는 단독 ESC는 짧은 타임아웃 후 flush한다. (이 수정은 vim이 실행되는 **원격 호스트** 측 빌드가 업데이트되어야 적용된다.)

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.134.0] - 2026-05-30

### Added
- **Watch oversight GUI** — autonomous drift watch is now fully controllable from the app, not just the CLI. A new **Configure Watch** sheet (Enabled toggle, target All/Specific, stance Critic/Advisor/Pair, spec presets or path/inline, interval presets, CLI/model pickers, cost preview, live status panel) is reachable from the sidebar team row context menu, an agent row "Watch This Agent", and the command palette (Configure Watch / Stop Watch / Run Watch Check Now). The sidebar team row also shows a live watch chip (target · worker count · stance · next-tick countdown).
- **Watch all-workers fan-out** — `--target all` now actually watches every worker on a team (one bounded check per worker each tick) instead of being a no-op. Same-name workers are de-duplicated with a warning surfaced in the watch status and sidebar chip.
- **Run Watch Check Now** — trigger an immediate watch sweep without waiting for the next interval, from the sidebar menu or command palette.
- **Watch spec presets** — pick a ready-made oversight spec (`executor`, `reviewer`, `security`, `general`) via `preset:<name>` instead of writing one each time; custom path/inline specs still supported.
- **Recycle All Agents** — recycle every worker on a team in one action from the sidebar team row context menu or command palette, with a confirmation step; agents with active work are skipped.
- **Team creation pair options** — the "Pair with" companion watcher can now use the same CLI as the leader (e.g. a Claude leader paired with a Claude watcher), with selectable stance and an Auto-watch toggle that starts watching as soon as the team is created.
- **Browser Cmd-[ / Cmd-] navigation** — back/forward in browser panes via keyboard.

### Changed
- **Agent teams now use Opus 4.8 (1M context)** — the `opus` model option resolves to Opus 4.8, replacing the previous Opus 4.7 / `opus-1m` (4.7 1M) entries, which are normalized automatically so existing team and profile settings keep working.

### Fixed
- **Remote hosts no longer pile up duplicates in the sidebar** — connecting to the same SSH peer host from a new window kept adding a fresh entry every time, because each SSH tunnel used a unique socket path. Hosts are now de-duplicated by a stable SSH identity, and reconnecting refreshes the workspace list against the new tunnel so opening a workspace after reconnect no longer fails.
- **Auto-recycle task counter** — GUI-team agents now reset their completed-task count consistently on recycle (matching headless agents), so count-based auto-recycle cadence stays accurate.
- **Browser webview focus** — focus handling hardened to avoid losing keyboard focus during navigation.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.133.0] - 2026-05-28

### Added
- **Headless agent auto-recycle (Phase 1–3)** — long-running headless team agents (claude, codex, kiro, gemini) can now be restarted on a configurable cadence so their context windows stay fresh without manual intervention. Configure via `tm-agent recycle <agent>` for an immediate guarded restart, `--auto-recycle N` / `--auto-recycle-per-agent name:N,name:N` on `tm-agent create` / `add` for cadences, Settings → Auto-recycle for the team-wide default, and the right-click context menu or Team menu-bar entry for ad-hoc recycles. SQLite persistence keeps each agent's `completed_task_count` and cadence across daemon restarts. ([#57](https://github.com/x-mesh/term-mesh/pull/57))
- **tm-agent wait push + auto-watch** — `tm-agent wait` now subscribes to a real-time event stream from the daemon (`events.subscribe`) with a 200ms inner loop and deadline-decay quiet-stream cadence, so leaders wake on task completion in milliseconds instead of waiting for the next poll tick. Polling fallback retained for older daemons. The `auto-watch` hook fires after any agent add (helper gates internally), and `result_path` propagates end-to-end so leaders can open `FULL_REPORT` without socket truncation. ([#59](https://github.com/x-mesh/term-mesh/pull/59))
- **AutoReplyDetector v2** — header detection now uses a sliding window (capacity 60) with a partial-commit fallback gated on STATUS-field presence and a 5s hard cap, so paste-race scenarios that previously dropped the reply now commit reliably. New `AutoReplyDetectorTests` covers the FIX C regression scenarios. ([#59](https://github.com/x-mesh/term-mesh/pull/59))

### Fixed
- **Tagged debug bundles can no longer steal the production term-mesh socket** — `./scripts/reload.sh --tag <tag>` builds now derive the socket path from their bundle identifier (`/tmp/term-mesh-<bundleid>.sock`) instead of falling back to the shared `/tmp/term-mesh.sock`. Tagged bundles also ignore `TERMMESH_SOCKET_PATH` env overrides so a stray env var in one window can't redirect a tagged build at the prod socket and kill the running production app. ([#55](https://github.com/x-mesh/term-mesh/pull/55))
- **term-meshd connection lifecycle stability** — three daemon-side fixes squashed: (1) completed tokio connection tasks are now drained from the join set on every accept iteration so long-running term-meshd RSS no longer climbs unbounded, (2) `events.subscribe` subscribers that close their end of the stream are noticed immediately via EOF instead of waiting for the next event, (3) headless agent child processes that exited naturally (CLI quit, `tm-agent destroy`) are now reaped at every RPC entrypoint so no more `<defunct>` zombies. ([#56](https://github.com/x-mesh/term-mesh/pull/56))
- **AutoReplyEmit false-drop on vim/htop output** — anchor field scans to the latest STATUS block so repeating headers in editors and TUIs no longer match the wrong frame and drop a completed reply. ([#59](https://github.com/x-mesh/term-mesh/pull/59))
- **tm-agent paste-delivery / delegate-fallback wedge** — failed paste delivery and the legacy 2-RPC delegate fallback path now auto-block the task instead of leaving it `IN_PROGRESS` indefinitely. ([#59](https://github.com/x-mesh/term-mesh/pull/59))
- **BrewSelfUpdater stale running-binary detection** — periodic update poll now re-checks the running binary version so a tap-side update no longer requires a full app restart to notice. ([#59](https://github.com/x-mesh/term-mesh/pull/59))
- **Slash command descriptions in Claude Code now show the human-readable heading** (e.g. `/watch — Stateless Drift Oversight`) instead of the internal `<!-- term-mesh-managed: ... -->` marker comment. The managed marker is now inserted on line 2 of bundled command files so the picker reads line 1 as the description.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.132.0] - 2026-05-27

### Fixed
- `tm-agent` now reports `{"code":"no_app","message":"no active term-mesh app..."}` instead of a raw JSON parse error when the control socket returns nothing (app not running, socket reset, or early disconnect).
- Critical memory leak when destroying the last team workspace in a window — `TabManager.closeWorkspace` previously skipped all panel cleanup if the workspace was the only tab. TerminalPanel + TerminalSurface + Ghostty render state remained alive forever; reported up to 40–80GB after long sessions with repeated team create/destroy. Cleanup now runs unconditionally and the last tab is replaced by a fresh blank workspace.
- `AutoReplyPoller.forget(panelId:)` is now called on all panel close paths (`closeWorkspace` and `didCloseTab` non-detach) to release per-panel state (lastScrollbackText buffers, detector instances).
- AutoReplyPoller hang on main thread — increased poll interval from 0.4s to 1.0s to stay under the 5000ms ANR threshold when running multiple agent teams (Sentry TERM-MESH-2R, -2Q, -2P, -2N, -2M, -2K, -2J, -2H, -2G, -2F, -1D).
- AutoReplyPoller main-thread block (Phase 2) — moved `ghostty_surface_read_text` off the main thread. `tick()` now acquires `SurfaceReadLease` tokens on MainActor then fans out all terminal scrollback reads to a background `userInitiated` queue; only detector state updates and event emission run back on main. Eliminates the O(N×M) synchronous read loop that caused the Sentry hangs when multiple agent teams were active simultaneously.
- **tapHubs 메모리 누수** — peer-federation 세션이 SSH 단절·relay crash 등 비정상 종료로 끝날 때 `PtyTapHub.surfaceRef` 강참조가 남아 TerminalSurface(10–30MB)가 해제되지 않던 문제. 패널이 닫힐 때 `PeerHostCoordinator.invalidateTapHub` 를 호출해 hub를 즉시 shutdown하고 강참조를 nil로 해제. `TabManager.closeWorkspace`, `Workspace+BonsplitDelegate.didCloseTab`, `didClosePane` 세 경로 모두 처리(`didClosePane` 경로는 이번 패치로 추가).
- **AutoReplyPoller `lastScrollbackText` 무제한 증가** — 장시간 에이전트 팀 운용 시 scrollback 전체가 per-panel 버퍼에 계속 쌓이며 세션 1시간 이후 수백 MB까지 성장하던 문제. scrollback 저장 시 최근 2MB 꼬리만 보존하도록 캡 적용(`lastScrollbackCapBytes = 2 MB`). delta 감지는 `previous` 전체를 역방향 탐색(A 경로)해 vim/htop의 반복 STATUS 헤더 때문에 256자 anchor가 delta 안에서 재매칭되던 오탐(false drop)을 제거. 롤백 완전 회전 시에는 256자 anchor 폴백(B 경로) 사용.
- **단일 패널 Bonsplit 닫기(didClosePane) 경로의 cleanup 누락** — Bonsplit에서 패널을 닫을 때 `splitTabBar(_:didClosePane:)` 경로가 `AutoReplyPoller`, `PeerHostCoordinator.invalidateTapHub`, `TerminalController.v2CleanupSurface` 호출을 누락해 per-panel 상태와 PtyTapHub 강참조가 그대로 남아있던 문제. `didCloseTab` 비-분리 경로 및 `TabManager.closeWorkspace`의 동일 cleanup 스택을 `didClosePane`에도 적용.
- **peer-relay 미인식 CSI/OSC/SS3 시퀀스 전달 버그 재발** — 이전에 DROP으로 수정했던 경로(mouse reports, OSC color queries 등 unrecognized CSI)가 pair WIP 커밋에서 `sendPeerKeyEvent(text: ESC…)` 경로로 복귀해 원격 TUI 화면 깨짐이 재발. DROP 동작 복원. bracketed-paste 본문은 `peerPendingPasteBody` 경로로 처리되므로 영향 없음.

## [0.130.0] - 2026-05-25

### Added
- **`/watch`, `/tm-bench` slash command가 Claude·Codex 리더 모두에서 동작** — 이전에는 Claude 리더에만 등록되던 `/watch`(drift 감시 토글·점검)와 `/tm-bench`(에이전트 팀 통신 벤치마크)가 Codex IME 별칭 맵에도 등록되어 동일하게 호출 가능. 커맨드 번들 로직을 `scripts/copy-claude-commands.sh` 한 곳으로 통합해 빌드 시 중복 등록과 누락 모두 해소.

### Fixed
- **connect-to-peer 원격 pane에서 paste가 깨지던 문제 일괄 해소** — bracketed-paste 마커가 ESC와 본문이 분리되어 전송되며 (1) 첫 paste 시 `[200~text[201~`가 literal로 노출되고, (2) vim insert mode + 멀티라인 paste 시 본문이 invisible 바이트로 들어가 빈 줄만 추가되며, (3) 본문 첫 몇 글자(`⏺` 등 multibyte)가 소실되던 문제. peer-relay가 ESC+CSI 시퀀스를 단일 text payload로 묶어 전달하고, `\e[200~…\e[201~` 마커를 stripped 본문으로 ghostty 표준 paste API에 전달하도록 변경. claude·codex CLI·vim 모두 정상 paste. **연결 대상(원격) 피어도 이 버전 이상이어야 호스트 측 수정이 적용**된다.
- **제어 소켓 `/tmp/term-mesh.sock`이 외부 unlink로 사라져도 자동 복구** — 외부 정리 도구나 부분적 cleanup race로 socket 파일이 unlink되면 listener FD는 살아 있는데 client `connect()`는 path lookup으로 ENOENT를 받아 `term-mesh` CLI·Claude Code stop hook·외부 자동화가 모두 `Socket not found at /tmp/term-mesh.sock`으로 실패하던 orphan listener 문제. 앱이 2초 주기로 socket path 존재 여부를 점검해 사라지면 자동으로 listener를 재bind한다. 앱 재시작 없이도 짧은 지연 후 stop hook이 다시 동작.
- **Peer-federation 장시간 운영 시 fd 누수와 동시 연결 한계 회피** — peer-federation 연결을 반복 사용할 때 누적되던 file descriptor 누수를 막고, 프로세스 NOFILE 한계를 끌어올려 다수의 동시 원격 워크스페이스 연결에서 fd 고갈로 인한 산발적 실패를 예방.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.129.0] - 2026-05-22

### Added
- **Watcher — 에이전트 drift 감시(페어 프로그래밍)** — 매번 새 컨텍스트로 동작하는 watcher가 spec과 대상 에이전트의 최근 작업을 대조해 **execution drift**(작업을 잘못 수행 — 오류 무시·스코프 이탈·잘못된 파일 수정)와 **direction drift**(애초에 잘못된 작업 수행)를 잡아 리더에게 보고한다. 장시간 에이전트 세션이 조용히 이탈하는 문제를 사람이 일일이 지켜보지 않아도 잡아낸다.
  - 신규 `watcher` 에이전트 role + `/watch review|on|off|status` 명령. `/watch review`는 즉시 단발 점검, `/watch on`은 데몬이 주기적으로 자율 점검(켜고/끄는 토글로 비용 통제).
  - `tm-agent create --spec <텍스트|@경로>`로 watcher에 점검 기준(spec)을 주입(watcher에만 적용). `tm-agent watch on/off/status`로 자율 감시를 토글·상태 확인.
  - drift 발견 이력은 `.xm/watch/board.jsonl`에 누적되고 `/watch status`로 이번 세션 drift 횟수를 확인. 감시 결과는 리더에게만 보고하며 코드를 자동 수정하지 않는다(항상 사람 승인).

### Changed
- **Peer-relay 워크스페이스 분할의 최소 패널 크기 보장** — peer-relay 워크스페이스 창에서 디바이더를 드래그해 패널을 지나치게 작게 줄이거나 접어버릴 수 없도록 최소 패널 크기(100pt, 컨테이너 절반 상한)를 적용. 패널이 사실상 사라져 내용을 못 보던 문제 해소.

### Fixed
- **connect-to-peer(원격 워크스페이스) 창에서 shift+enter가 줄바꿈 대신 입력을 바로 제출하던 문제** — 원격에 연결한 창에서 Claude·Codex 등 멀티라인 입력창에 shift+enter로 줄바꿈을 넣으려 해도 입력이 즉시 제출되던 문제를 수정. peer-relay가 shift+enter를 LF로 전달하면 호스트가 이를 일반 Return으로 재생하던 것이 원인이었고, 이제 Shift+Return으로 재생해 호스트가 줄바꿈으로 처리한다. 호스트 측 동작이므로 **연결 대상(원격) 피어도 이 버전 이상이어야 적용**된다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.128.0] - 2026-05-20

### Changed
- 내부 유지보수 릴리즈 — 저장소 슬러그 정정 등 내부 정비. 사용자 화면에 보이는 변경 없음.

## [0.127.0] - 2026-05-20

### Fixed
- **pane을 닫을 때 발생하던 use-after-free 크래시** — pane이 닫힐 때 `pty_data_callback`을 동기적으로 정리하지 않아, 이미 해제된 pane을 가리키는 콜백이 호출되며 일어나던 use-after-free 크래시를 수정. 분할 패널을 자주 닫는 환경에서 간헐적으로 앱이 죽던 문제 해소.
- **장시간 실행 시 메모리가 계속 늘어나던 누수** — 데몬의 per-session 캐시와 usage-dedup 캐시가 상한 없이 무한히 커지던 문제를 수정. 오래 켜둘수록 메모리 사용량이 계속 증가하던 누수 해소.
- **터미널 텍스트 처리 메모리 누수** — ghostty `free_text` ABI 불일치로 텍스트 버퍼가 해제되지 않던 메모리 누수를 수정.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.126.0] - 2026-05-18

### Changed
- **`/tm` 기본 동작이 v1 동일 instruction fan-out으로 복귀** — Step 1.5 자동 분해(T1-T8 template matching)는 이제 `--decompose` opt-in 플래그가 있을 때만 실행. 이전엔 자동 분해가 기본이었는데 단순 fan-out에서도 leader가 매번 template 매칭·dispatch plan 생성을 거쳐 응답이 느리던 문제 해소. `--no-decompose`는 새 기본값과 동일한 no-op 별칭으로 유지.
- **`/tm` slash command 컨텍스트 크기 ~37% 감소** — T1-T8 템플릿 라이브러리, fallback policy, worked examples를 `tm-decompose-templates.md`로 분리. 기본 `/tm` 호출에서는 로드하지 않고 `--decompose` 명시 시에만 leader가 참조. 매 호출마다 leader가 따라가야 할 본문이 733줄에서 461줄로 줄어 응답 지연 감소.

### Fixed
- **`tm-agent collect --headers`가 한 줄짜리 5필드 STATUS 헤더를 잘못 파싱해 FILES/VERIFY/NEXT/FULL_REPORT 정보 손실되던 문제** — codex agent 등이 `STATUS: DONE FILES: none VERIFY: ... NEXT: ... FULL_REPORT: ...`를 한 줄로 출력하면 line-based parser가 첫 KEY만 잡고 나머지 4필드를 `n/a`로 떨어뜨리던 silent data loss. `split_inline_headers` normalize 단계 추가로 ` KEY:` 경계마다 줄바꿈을 삽입해 multi-line/single-line 모두 일관되게 파싱. body 본문의 `Run:` 같은 자유 콜론은 영향 없음.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.125.0] - 2026-05-18

### Fixed
- **첫 agent spawn 시 init prompt가 중간에 잘려서 들어가던 paste truncation 문제** — Claude TUI의 stdin reader loop이 banner 출력 시작 후 1.5초 이상 늦게 활성화되어 그 사이 paste한 byte가 silent drop되던 race. ghostty `pty_data_callback`을 TUI readiness proxy로 활용해 첫 paste 전에 `age ≥ 1500ms AND bytes ≥ 500` 조건을 자동으로 기다린다. 빠른 TUI는 ~1s, 느리면 자동으로 더 대기. 매번 같은 byte 위치에서 잘리던 deterministic 패턴 해소.
- **paste→Enter race** — 긴 paste(2KB+ agent init prompt)에서 paste 중간에 Enter가 들어가 부분만 submit되던 race. `asyncTeamSend`가 ack을 paste dispatch 직후가 아니라 `finalizePaste` callback 시점에 보내도록 변경. `ghostty_surface_text`도 256-char chunk + 2ms yield로 호출해 IO thread가 매 chunk 후 drain 보장.
- **`tm-agent wait --mode report`이 부분 fan-out에서 영원히 timeout되던 문제** — fallback path `team.result.status`가 팀 전체 agent를 count해서 6명 팀에 3명만 delegate하면 영원히 `all_done=false`. `agentFilter`/`activeOnly` 옵션 추가로 wait이 active task 있는 agent만 카운트.

### Added
- **Agent auto-reply detector** — agent CLI(Claude/Codex)가 응답에 STATUS 5-line header 텍스트만 출력하고 `tm-agent reply` shell command를 안 부르면 task가 영원히 `assigned`로 stuck되던 문제 해소. headless agent는 daemon PTY reader에서, GUI agent는 ghostty scrollback polling으로 5라인 헤더(`STATUS: ... FILES: ... VERIFY: ... NEXT: ... FULL_REPORT: ...`)를 자동 감지해 `team.report` + `team.task.update`를 leader 대신 호출. 500ms idle debounce + 5s hard cap + per-task content_hash dedup. `TERMMESH_AUTO_REPLY=off`로 끌 수 있음.

### Changed
- **Agent init prompt 강조 메시지 강화** — `[REQUIRED FINAL STEP — you MUST run this shell command]` 블록을 prompt 최상단으로 이동 + literal command block + "printing the header in your response is NOT enough" 경고. agent가 reply shell command 호출 누락하는 빈도를 prompt-side에서도 줄임 (detector는 safety net).

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.124.0] - 2026-05-18

### Fixed
- **Smart Preset Balanced가 사용자 추가 에이전트를 덮어쓰던 문제** — Balanced 프리셋 적용 시 원래 프리셋 구성으로 행이 재생성되어 사용자가 직접 추가한 에이전트가 사라지던 문제. 이제 현재 에이전트 목록은 보존하고 각 role에 권장 모델만 적용한다.
- **Pane-mode 팀 Resume 가용성 확장** — leader 또는 에이전트 중 하나라도 Claude session id가 캡처된 archive는 Resume 후보로 노출. 이전에는 leader session id가 없으면 Resume 버튼이 비활성화되어 복구 가능한 archive조차 휴지통밖에 누를 수 없었다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.123.0] - 2026-05-18

### Added
- **Agent 사이드바 새 visual cue — `★` (active) / `◯` (assigned) / `⏳` (assigned + stale) / `✓` (completed) / `✗` (blocked/failed) / `🔍` (review_ready)** — `tm-agent task list` / `tm-agent inbox` 출력이 raw JSON dump에서 한 줄 표 포맷으로 전환. 파이프/자동화는 `--json` 옵트인으로 기존 동작 유지.
- **`tm-agent task current` 신규 서브커맨드** — 호출자의 현재 active task를 한 줄로 즉시 확인.
- **Agent 좀비 task 자동 정리** — agent가 `tm-agent reply`를 빼먹고 idle로 돌아가도 daemon이 3~6분 안에 해당 task를 자동으로 `blocked`로 전이해 다음 라운드 inbox 오염을 차단. 부팅 시에도 1회 sweep으로 직전 run의 좀비 정리.

### Fixed
- **Agent reply 누락으로 인한 좀비 task 누적** — Sonnet 4.6 agent가 작업을 마치고도 reply를 안 보내고 idle로 복귀하면 task가 `assigned`로 영구 잔존하던 문제. daemon이 `Assigned→Blocked` 자동 전이 + `task_assign` 중복 in_progress 가드 + `compute_agent_anomalies`에 `assigned_stale` branch 추가로 lifecycle을 강제. 사이드바 active_task_id도 task가 terminal 상태가 되면 즉시 클리어.
- **`tm-agent reply`가 stale task에 잘못 매칭되던 문제** — 동일 assignee에 다수 `in_progress` 후보가 있을 때 가장 오래된 stale task를 닫던 버그. 이제 `is_stale=false` 우선 + `created_at desc` 정렬로 정확한 active task를 선택. 후보가 다수면 stderr 경고 + `--task-id` opt-in.
- **`tm-agent reply` 실패 silent fail** — active task 없을 때 stderr warning만 띄우고 exit 0이던 동작을 `code: "no_active_task"` JSON error + exit 2로 강화.

### Internal
- 8개 role runbook (`.agent-runbooks/{explorer,executor,reviewer,backend,frontend,architect,api,syseng}.md`)에 reply-first invariant reminder 추가
- `.agent-runbooks/_common.md` 신설 — 모든 role에 적용되는 task lifecycle 규약(P0)
- `scripts/cleanup-stale-tasks.sh` — 부팅 sweep 누락 시 backstop으로 사용 가능한 운영 스크립트 (기본 `--dry-run`)

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.122.0] - 2026-05-18

### Fixed
- **사이드바 update pill이 항상 *가장 최신* 버전 표시** — 이전엔 사용자 로컬 brew tap 클론이 stale이면 한 단계 옛 버전만 보여서 latest까지 도달하려면 update를 여러 번 해야 했다. 이제 boot 시점과 매 시간 tap refresh 직후에 outdated check를 자동 chain해 pill이 항상 truly-latest 버전을 가리킨다.
- **Resumable Teams 좀비 archive 제거** — destroyed로 표시되지만 휴지통만 누를 수 있고 Resume 버튼은 비활성화된 좀비 entry가 쌓이던 문제. `archive_pane` RPC가 매번 새 UUID를 발급해 중복 archive가 양산되던 것을 idempotent(replace-in-place)로 정정. pane 팀 종료 시 실제 Claude session id를 FSEventStream으로 캡처해 archive에 함께 저장하므로 다음 launch에서 Resume 버튼이 정상적으로 활성화된다. 부팅 시 session id가 빠진 기존 좀비 archive는 자동 GC.
- **Gemini runbook 경로 복원** — 0.121.0 이후 daemon이 Gemini runbook을 잘못된 경로에서 찾던 문제. 기존 `$HOME/.agents/skills` 경로로 복원.
- **머지 중복 broadcaster 제거** — origin/main merge 후 broadcaster가 중복 등록되어 동일 이벤트를 두 번 처리하던 문제 수정.

## [0.121.0] - 2026-05-18

### Added
- **Gemini CLI 에이전트 지원** — New Agent Team에서 Gemini CLI 기반 에이전트를 추가할 수 있음. 팀 생성 시 Gemini 에이전트가 올바른 경로(`~/.agents/skills/`)로 runbook을 읽어 실행.
- **에이전트 사이드바 실시간 토큰 사용량** — Claude(JSONL FSEvents) / Codex(rollout JSONL) 에이전트의 input·output 토큰을 사이드바에서 현재 세션 기준으로 실시간 표시. leader 토큰 사용량도 팀 확장 행에 표시.
- **pane별 세션 바인딩** — 프로세스 시작 시간(`proc_start_unix`) 기준으로 pane과 agent 세션을 1:1 매핑해 동시 spawn 시에도 토큰 귀속이 정확.
- **Team Creation Smart Preset 추가/삭제 UI** — 팀 생성 그리드에서 프리셋을 직접 추가·삭제 가능.
- **진행 중 태스크 스피너** — 사이드바의 `in_progress` 태스크에 스피너 인디케이터 표시.

### Fixed
- **Opus 1M 리더/에이전트가 뜨지 않는 버그** — `claude-opus-4-7[1m]`의 `[1m]`이 zsh에서 glob 패턴으로 해석되어 커맨드 실행이 실패하던 문제 수정. `--model` 인자를 single-quote로 보호.
- **Return키가 IME 조합 해제 시 삼켜지는 버그** — IME 조합을 커밋 없이 취소(Return)할 때 `composing=true` 플래그가 잘못 설정되어 `\r`이 Ghostty에 전달되지 않던 문제 수정.
- **`delegate`/`send` 후 Return키 재시도 누락** — Path C(텍스트 전달 실패)에서 Return키 재시도가 항상 수행되도록 수정.
- **시스템 sleep/wake 후 에이전트 pane 검은 화면** — wake 이벤트를 병합·지연 처리하고 모든 에이전트 surface를 강제 재드로우.
- **팀 생성 실패 시 리더 모델 선택이 초기화되는 버그** — `createTeam`이 성공한 경우에만 AppStorage에 저장하도록 수정.
- **Team Preset 그리드 중복/빈 항목** — Smart Preset 그리드에서 중복 항목과 방치된 빈 행 제거.
- **사이드바 토큰 카운터가 누적값 표시** — 현재 세션의 토큰만 표시하도록 수정.
- **Codex 토큰 input/output 분리 오류** — rollout JSONL 파싱을 수정해 input·output 토큰을 올바르게 분리.
- **에이전트 결과 파일 동시 쓰기 시 손상** — 원자적 쓰기(임시 파일 → rename)와 고정 경로(`<task_id>.md`)로 전환.
- **동시 pane spawn 시 세션 바인딩 오류** — 같은 초에 생성된 pane들을 PID tiebreaker로 구분.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.120.0] - 2026-05-17

### Added
- **Claude leader/agent에 opus 1M context 모델 선택지** — New Agent Team 다이얼로그의 leader / bulk / per-agent 모델 picker에 `opus (1M context)`가 추가됨. 선택 시 내부적으로 `--model claude-opus-4-7[1m]`가 전달되어 1M 토큰 컨텍스트 변형으로 실행. 마지막 선택값은 AppStorage에 영구 저장되어 다음 다이얼로그부터 기본 선택.
- **`/tm` 슬래시 커맨드 자동 설치** — 앱이 첫 실행되면 `~/.claude/commands/tm.md`를 번들에서 자동으로 install. 이전 버전은 `team`·`team-up`·`tm-op`·`tm-bench`만 install 됐다.

### Changed
- **기존 사용자의 슬래시 커맨드 일회성 마이그레이션** — `team.md` / `tm.md` / `team-up.md` / `tm-op.md` / `tm-bench.md` 5개는 term-mesh가 소유권을 갖는 managed 이름으로 지정. 이미 같은 이름의 마커 없는 파일(직접 복사·심볼릭 링크·구버전 잔여물 등)이 있어도 자동으로 `<name>.bak-yyyyMMdd-HHmmss`로 백업한 뒤 번들 버전을 install. 첫 launch 시 일회성으로만 수행되며, 그 외 사용자 커스텀 파일은 그대로 건드리지 않는다.
- **모델 picker 빈 선택 방지** — leader / bulk / per-agent 모델 picker가 AppStorage에 저장된 모델이 현재 CLI의 목록에 없을 때(예: codex로 바꾼 뒤 claude로 돌아옴) selectbox가 잠깐 비어 보이던 문제를 self-healing 바인딩으로 차단. 잘못된 값은 fallback으로 즉시 정상화된다.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.119.0] - 2026-05-17

### Added
- **CLI Profiles** — 여러 개의 named CLI 프로파일(path + extraArgs + env + modelOverride)을 저장하고 메뉴바 / Settings에서 즉시 전환. 같은 CLI(claude / codex / kiro / gemini)라도 모델·인수·환경변수가 다른 여러 구성을 만들어 두고 한 번의 클릭으로 갈아탈 수 있다.
- **Settings → CLI Paths: Recent/Detected dropdown** — 경로 입력 필드에 자동 감지된 경로와 최근 사용 경로를 드롭다운으로 표시.
- **CLI Profile 자동 마이그레이션** — 기존 `cliPath.<cli>` 값이 시작 시 자동으로 "Default" 프로파일로 변환. 구버전 빌드 호환을 위해 dual-write 유지.
- **메뉴바 › CLI Profile 서브메뉴** — CLI별 프로파일 목록을 라디오 항목으로 표시하며 즉시 전환 가능. "Apply to Active Pane (Restart)"로 현재 pane을 새 프로파일로 hard restart.
- **Pane mode 팀 archive & resume** — 사용자가 split으로 직접 띄운 agent 팀(pane mode)의 leader / agent 구성, 작업 디렉토리, claude session id를 워크스페이스 종료(Cmd+Q) / destroy 시 자동으로 archive. 다음 실행 때 New Agent Team 다이얼로그의 Resume picker에서 leader session id와 마지막 메시지를 보고 한 번에 복원되며, agent들은 이전 대화 컨텍스트를 그대로 이어간다 (leader는 항상 새 세션으로 시작해 stale id 회피).
- **Resume picker — archive 삭제** — 더 이상 필요 없는 pane 팀 archive를 picker에서 바로 삭제.
- **`/team` 슬래시 커맨드 — lifecycle 전용으로 분리** — 팀 *구성 편집* 책임만 가지며 `add` / `remove` / `swap` / `ensure` / `status` / `destroy` / `edit` 서브커맨드를 제공. 인자 없이 호출하면 인터랙티브 편집기. GUI 팀에서도 동작 (`tm-agent add`/`remove` RPC 신설). `/tm`(dispatch)과 양방향으로 안내된다.
- **`/tm --ensure <roles>` 옵션** — fan-out 직전에 누락된 role을 자동으로 보강한 뒤 instruction을 전파. 팀 구성 변경은 명시적 opt-in일 때만 일어난다.
- **`/tm` 인터랙티브 메뉴** — 인자 없이 호출 시 instruction 입력 + 옵션 선택 UI를 표시.
- **`/tm` 이질적 fan-out 합성** — reviewer / planner / executor 등 서로 다른 역할의 결과를 3-tier read rules로 자동 종합하고 `[결론] / [충돌] / [다음]` 3줄로 수렴. instruction을 자동 분해해 역할별로 분배하며, `--no-decompose`로 분해를 비활성화할 수 있다.

### Changed
- **`/team` ↔ `/tm` 책임 분리** — 이전엔 `/team`이 lifecycle + dispatch를 둘 다 처리해 의도가 섞였다. 이제 `/team` = 구성 편집, `/tm` = 실행으로 단일 책임을 가진다. 기존 호출 패턴은 호환되며 인터랙티브 메뉴와 안내 메시지가 신구 사용자를 모두 이끈다.
- **Pane mode 팀 leader 재개 정책** — resume 시 leader는 항상 새 세션으로 시작 (이전엔 stale session id로 인해 첫 메시지가 무시되는 경우가 있었다). agent들은 자신의 worktree에 기록된 실제 claude session id로 정확히 재개.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.118.0] - 2026-05-15

### Changed
- **컨트롤 소켓 상태 버튼 위치 조정** — 0.117.0에서 추가된 소켓 상태/복구 버튼을 타이틀바 정보 행(세션 시간·버전 옆)으로 옮김. 이전 위치에서 윈도우 제목 및 버전 텍스트와 겹치던 문제를 해소.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.117.0] - 2026-05-15

### Added
- **컨트롤 소켓 상태 표시 + 자가 복구** — 타이틀바에 컨트롤 소켓 health를 보여주는 버튼이 추가됨(녹색=정상 / 주황=half-dead / 회색=중단). 앱은 떠 있는데 소켓이 "Connection refused"로 응답하지 않던 half-dead 상태를 감지하면, 버튼 클릭만으로 앱 재시작 없이 리스너를 그 자리에서 복구한다. accept 루프가 비정상 종료(연속 50회 실패)하면 누수된 fd를 닫고 리스너를 자동으로 재시작.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.116.0] - 2026-05-15

### Fixed
- **IME 입력 박스 높이 확대** — 입력 박스가 너무 낮아 `@`(에이전트 멘션) / `/`(슬래시 커맨드) 자동완성 팝업이 잘리던 문제. 기본 높이를 2배로 늘려 팝업이 온전히 보이며, 이전에 직접 키워 둔 사용자 설정은 그대로 유지.
- **에이전트에 보낸 Return이 씹히던 문제** — 리더가 `tm-agent send`/`delegate`로 에이전트 pane에 빠르게 연속 전송할 때 paste와 Return이 겹쳐 매 두 번째 입력이 통째로 누락되던 버그. pane별로 전송을 직렬화하고 Return 재시도 간격을 조정해 해소.
- **에이전트/패널을 닫아도 자식 CLI 프로세스가 고아로 남던 문제** — claude / codex / gemini 등 에이전트 CLI 프로세스가 패널 종료 후에도 백그라운드에 살아 있던 문제를 수정.
- **에이전트 종료 시 관련 없는 프로세스가 함께 종료되던 문제** — 에이전트를 종료할 때 프로세스 그룹 처리가 부정확해 같은 부모를 공유하는 다른 프로세스까지 영향을 받을 수 있던 문제를 수정.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.115.0] - 2026-05-14

### Added
- **`/tm` 슬래시 커맨드 — 팀 일괄 dispatch** — 한 줄 instruction을 활성 팀의 모든 idle agent에게 동시에 위임하고 결과를 `[결론] / [충돌] / [다음]` 3줄로 수렴. `/tm-op`(10+ 전략)의 경량 진입점으로, 라운드·전략 선택 없이 "지금 전원 동원" 한 가지만 한다. `/team`과 양방향으로 연결되어 New 사용자가 `/tm`만 알아도 `/team`의 low-level 명령을 자연스럽게 발견.
- **Gemini CLI agent 지원** — 팀 구성 시 claude / codex / kiro에 더해 gemini agent를 띄울 수 있음.
- **New Agent Team 다이얼로그 — Smart Preset 추가/삭제** — preset 목록 끝의 점선 "+" 카드로 새 preset을 그 자리에서 즉석 생성(이름 입력 후 자동 저장), 카드에 hover하면 "×"로 삭제. built-in preset은 🔒로 보호되어 삭제 대신 Reset만 가능. preset이 하나도 없을 땐 "+" 카드가 전체 폭으로 확장.
- **Pane mode agent 사이드바 토큰 표시** — 이전엔 headless agent만 토큰 카운터가 보였으나, 이제 사용자가 직접 split에 띄운 Claude / Codex agent도 input·output 토큰이 사이드바에 표시됨. 같은 작업 디렉토리를 공유하는 여러 agent도 프로세스 시작 시각으로 각자의 세션을 구분해 정확히 귀속. Codex는 rollout 로그를 직접 파싱해 input / output / cached를 정확히 분리.
- **작업 중 agent 스피너** — task가 `in_progress`인 agent row에 정적 dot 대신 애니메이션 스피너가 표시되어 지금 일하는 agent를 한눈에 구분.

### Fixed
- **Enter 씹힘 — 두 개의 별개 경로 모두 수정** — (1) IME 조립 중 Enter를 누르면 Ghostty의 composing 가드가 `\r`을 삼키던 문제, (2) 리더가 `tm-agent send`/`delegate`로 pane에 메시지를 주입할 때 paste watchdog 타임아웃 후 Return 재시도가 통째로 skip되던 문제. 두 경로 다 막혀 텍스트는 들어가는데 실행이 안 되던 증상을 해소.
- **슬립에서 깨어난 후 검은 pane** — wake 이벤트를 합쳐 agent surface를 다시 그리도록 수정.
- **New Agent Team — leader 모델 선택이 저장되지 않던 문제** — leader 모델 / 모드가 팀 생성 성공 직후에만 저장되도록 변경. 이전 세션의 다른 CLI 모델이 남아 모델 셀렉트 박스가 빈 상태로 보이던 문제도 함께 해소. 미완성·중복 Smart Preset은 실행 시 자동 정리.
- **사이드바 토큰 카운터가 누적 합계를 표시하던 문제** — 같은 작업 디렉토리의 과거 세션 전체가 합산돼 수치가 부풀던 문제를 현재 세션만 표시하도록 수정. Codex 토큰은 전체 합(total)을 output 칸에 잘못 넣던 것을 input / output / cached로 정확히 분리.

### Changed
- **사이드바 토큰 라벨 간결화** — `13 in · 1.1k out` → `13↑ 1.1k↓`로 축약, 상세는 hover tooltip으로 이동.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.114.0] - 2026-05-13

### Added
- **Smart Preset v3 — built-in 위에 사용자 편집 inline 적용** — Smart preset 카드를 그 자리에서 직접 편집할 수 있게 됨. 변경한 카드에는 `(Modified)` 배지가 뜨고, 클릭하면 built-in 기본값으로 즉시 복원. 새 Preview Panel로 카드를 클릭하면 agent / model / instructions를 미리 볼 수 있고, 마지막에 사용한 preset의 override가 다음 New Agent Team 다이얼로그에서 자동 복원됨.
- **Headless agent 모드 + 세션 재개 (Phase 2)** — daemon이 GUI pane 없이 agent CLI를 subprocess로 관리. 워크스페이스 닫고 다시 열어도 진행 중이던 세션이 그대로 재개되며, 사이드바에 agent별 input/output 토큰 카운터가 1초 간격으로 갱신.
- **사이드바 agent 가시화 (Phase 2.5)** — agent별 상태 dot (running / idle / parked / error), 인라인 펼침으로 토큰 사용량과 status label, per-agent 우클릭 메뉴, footer에 재개 가능한 세션 카운터.
- **`tm-agent restart <agent>` 명령** — agent CLI가 응답 없을 때 재시작. Soft mode (⌥-click)는 Ctrl-C + launch command 재타이핑, Hard mode (기본 click)는 패널을 닫고 같은 자리에 새 split으로 재spawn하여 stuck 상태 회복.
- **Agent pane 헤더에 ↻ 재시작 버튼** — agent 터미널 pane 우상단에 항상 표시. agent pane에만 노출되어 browser / debug pane은 영향 없음.
- **`tm-agent doctor` 명령 (초기 골격)** — 환경 변수, daemon socket, 살아있는 process를 한 번에 진단 (WIP).
- **xm/op override 파일 안내 토스트** — `~/.xm/op/agent-role-presets-override.json`이 외부 도구(xm:op) 전용임을 첫 실행 시 1회 안내.

### Changed
- **Smart Preset — v2 Force-Copy 흐름 폐기, v3 inline 편집 채택** — v2의 "Customize → 새 custom 복제" 흐름이 발견성 결여로 사용자 의도와 불일치. v3에서는 built-in 카드를 그 자리에서 편집하고 디스크에 override만 저장, 다음 사용 시 `(Modified)` 표시.
- **Agent pane ↻ 버튼 default 동작** — 단순 click이 hard restart (close + respawn)로 변경됨. soft mode (text retype만)는 ⌥-click. 사용자가 ↻를 누르는 거의 모든 상황 = stuck 회복이므로 default를 더 강력한 동작으로.

### Fixed
- **`tm-agent send` Return이 silent drop되던 race condition (Enter swallow)** — agent 패널에 텍스트는 들어가는데 Enter가 적용 안 되던 문제. surface attach 재구성 중 `ghostty_surface_key`가 false 반환하면 Rust CLI retry가 활성화되도록 RPC 응답에 `delivery_failed` 전파. KeyDeliveryToken + attachGeneration으로 stale callback 무효화, 10ms~3s exponential backoff retry. broadcast 후 응답 누락이 거의 사라짐.
- **Hard restart 시 pane 위치 보존** — agent pane을 닫고 새로 spawn할 때 원래 자리가 아닌 다른 곳에 떨어지던 결함. `paneLayoutSnapshot`의 walk를 pre-order에서 post-order로 변경하여 root가 아닌 immediate parent split을 정확히 매치하도록 fix. nested split layout에서도 정확한 슬롯에 재spawn.
- **Headless agent 사이드바 토큰 표시 안 되던 결함** — Swift이 headless member에 placeholder UUID를 panelId로 sync해서 daemon이 pane mode agent로 잘못 분류하던 결함. `AgentMember.panelId`를 `Optional<UUID>`로 변경 + JSON 직렬화 시 nil이면 omit하여 daemon이 진짜 headless로 인식하도록 fix. stream-json 토큰 캐치 + 1초 coalesced broadcast 정상 동작.
- **Smart Preset various** — schema:1 → schema:2 자동 migration, custom store eager seed (첫 실행 시 빈 파일 생성), 마지막 선택한 preset의 override 자동 복원, `(Modified)` 배지 클릭 영역 확장, leader_mode resolution 순위 (pinned preset → AppStorage fallback).
- **Restart 시 풀 spawn invocation 복원** — agent를 처음 spawn할 때 사용한 model flag, system prompt, MCP config, worktree cd 등을 보존했다가 restart 시 그대로 재실행. 기존엔 `claude` / `codex` 같은 binary 이름만 retype해서 system prompt가 누락되던 문제 회복.

### Removed
- **v2 Force-Copy "Customize" 버튼** — Smart Preset v3 inline edit 채택으로 UI에서 제거 (코드는 보존, 추후 "Save as new" 액션으로 부활 가능).

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.113.0] - 2026-05-13

### Fixed
- **Team leader pane no longer launches as a blank shell when the CLI binary lives outside `~/.local/bin`** — `claude`, `codex`, and `gemini` are now also auto-detected at `/opt/homebrew/bin`, `/usr/local/bin`, `~/.npm-global/bin`, `~/.volta/bin`, and `/opt/homebrew/opt/node/bin`. Previously a Homebrew/npm/Volta install would silently fall back to a bare shell with the title still showing "👑 Leader (Claude)".
- **Missing CLI binary is now surfaced as a visible error in the leader pane** instead of silently dropping into a blank shell. The pane prints a red `term-mesh: '<cli>' binary not found …` message pointing to Settings → Agent Teams → CLI Paths.
- **Korean IME no longer doubles the leading jamo of the next syllable** in raw-mode TUI panes such as `codex` and `kiro-cli`. When the IME committed the previous syllable and started a new marked syllable in the same `keyDown` (e.g. typing "정진우"), the physical key was replayed on top of the new preedit, producing "정ㅈ진ㅇ우 나ㅡ는 뭔ㄱ가". Term-mesh now skips the physical-key replay whenever a CJK IME starts a fresh composition right after committing prior text.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.112.0] - 2026-05-12

### Fixed
- **CJK IME no longer doubles punctuation when used as a commit trigger** — Korean, Chinese, and Japanese input methods often commit composed text when the user presses a punctuation key (`.`, `/`, `?`, `!`, `-`, `=`, `[`, `]`, `'`, `;`, `,`, and their Shift variants). The physical key was then replayed on top of the composed text, inserting the punctuation character twice (e.g. "완료.." instead of "완료."). Term-mesh now detects when the text-input layer already included the trigger character as part of the IME commit and skips the redundant replay.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.111.0] - 2026-05-12

### Fixed
- **Korean IME no longer doubles the separator space** — some Korean input methods (e.g. Korean 2-bulsik) deliver the trigger Space that commits a syllable as part of the accumulated `insertText` buffer (either as a trailing space on the last chunk or as a separate `" "` chunk). The physical Space key was then replayed on top of it, inserting two spaces instead of one. Term-mesh now detects when the text-input layer has already included the Space and skips the replay.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.110.0] - 2026-05-12

### Fixed
- **Spacebar no longer inserts two spaces** — the v0.109.0 key-handling change caused space (and other plain text keys) to be processed twice: once by the explicit `keyDown` call added in that release, and again by AppKit's normal responder-chain dispatch. The dispatch logic is simplified back to returning `performKeyEquivalent`'s result directly so AppKit handles the single `keyDown` dispatch as before.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.109.0] - 2026-05-11

### Fixed
- **Plain ASCII characters no longer double when typing in TUI applications such as claude code** — the `termMesh_performKeyEquivalent` window swizzle forwarded non-Command key events to the Ghostty surface but returned the surface's raw result. When that came back `false` (which it does for ordinary letters that aren't a keyboard binding), AppKit re-dispatched the same `NSEvent` through `keyDown`, firing `ghostty_surface_key` twice and producing duplicated characters. The swizzle now snapshots the first responder, calls `keyDown` itself exactly once on a `false` return, and tells AppKit the event was consumed — except when `performKeyEquivalent` moved focus (e.g. into the IME bar), in which case the original `false` return is preserved so the new responder still receives the key. The Cmd-modifier, font-zoom, and IME `markedText` paths are unchanged.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.108.0] - 2026-05-11

### Fixed
- **Terminal typing no longer duplicates plain characters after the v0.107.0 IME fix** — the IME text accumulator is used by normal AppKit text input too, not only by active CJK composition. v0.107.0 correctly split committed IME text into a keycode-free UTF-8 event, but then replayed the physical key for every accumulated-text path. Plain ASCII input could therefore arrive as both `insertText("a")` and a replayed physical `a`, showing up as doubled characters in Claude Code, shells, and other terminal apps. Term-mesh now replays the physical key only when it is still needed: actual IME composition commits and control/special keys whose accumulated text was not sent as printable text. Plain left-arrow remains suppressed for macOS IME finalization.
- **Opening a sheet no longer sends portal geometry sync into a CPU/log loop** — terminal and browser portal windows defer geometry synchronization while an `NSSheet` is attached, but the retry was being scheduled back onto the main queue immediately. If the sheet stayed open, DEBUG builds could emit `portal.sync.deferSheet reason=attachedSheetActive` hundreds of times per second, trigger the debug log circuit breaker, and drive the app above 100% CPU. The retry is now delayed while the sheet remains attached, preserving the hang avoidance without spinning.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.107.0] - 2026-05-11

### Fixed
- **Korean/Japanese/Chinese IME input is now reliable in kitty-protocol terminals** — typing CJK characters in zsh inside term-mesh used to occasionally lose the composed text or emit the bare physical key (e.g., `d` instead of `ㄴ`) because the kitty keyboard protocol encoded the physical key code instead of the composed UTF-8 text. Two layers were fixed:
  - The bundled Ghostty now sends the committed composed text directly as UTF-8 when the key has no physical mapping (cherry-pick of upstream `fdfc9fea2`).
  - The terminal view now emits the IME-committed text as a separate keycode-free event before replaying the physical key, so a Korean syllable followed by a physical arrow no longer mixes its character with the arrow's keycode. Plain left-arrow that macOS sends to finalize composition is dropped; other navigation keys still replay so cursor movement after committing works.
- **Return/Tab no longer swallowed when the notifications popover is empty** — an internal popover would consume every plain keyDown event with no modifier while it was shown, including Return and Tab. The empty-popover guard now explicitly lets keyCode 36 (Return) and 48 (Tab) through, so pressing Enter to send a line or Tab to autocomplete works even if the popover is open and empty.
- **`team.delegate` no longer races Return ahead of the pasted instruction** — three independent races in the IME paste pipeline are addressed; together they eliminate the "Enter intermittently dropped" symptom observed when chaining `tm-agent delegate` commands. `processPaste()` no longer leaves the paste queue blocked when the surface is momentarily nil during peer workspace transitions, the Rust CLI now waits for an actual paste-completion ack from Swift before sending Return (instead of a hard-coded 150 ms sleep, now 20 ms safety margin), and the ack timeout is aligned with the paste watchdog so a stale paste can't be left behind a suppressed Return.

### Added
- **`tm-agent` agent routing now distributes work across same-named workers** — previously, teams with two agents of the same name (e.g. two `executor`) routed every `tm-agent delegate executor` call to the first matching pane, leaving the second one permanently idle. `selectAgent()` now round-robins across duplicate-named workers, `tm-agent broadcast` reaches every pane (not just the first match per name), and `tm-agent claim` automatically pushes the claimed task to the worker so autonomous claim-and-work patterns can run without leader intervention. A new `scripts/test-parallel.sh` exercises all four behaviours as a regression check.
- **Atomic appends to research/swarm board.jsonl** — multi-agent research, solve, consensus, and swarm modes used a plain `echo >> board_path` to record observations, so concurrent writers could interleave JSON lines and break downstream parsing. Writes now go through a `python3 fcntl.flock` exclusive-lock append, so the board file stays line-valid under parallel agents.
- **Debug log signals for diagnosing Enter/IME issues** — DEBUG builds now emit `key.PRESS_ignored`/`RELEASE_ignored` when Ghostty reports a synthetic keypress wasn't handled, and `ime.return_with_markedText`, `ime.resignFirstResponder`, `ime.becomeFirstResponder`, and `ime.ghosttyKey path=accumulated.text` to trace IME state and composed-text delivery. Useful for narrowing down "Enter intermittently doesn't fire" reports — see `CLAUDE.md` "Debug event log" for the grep patterns.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.106.0] - 2026-05-11

### Added
- **Peer Workspace inner sidebar** — opening a Peer Workspace window now shows a host-workspaces sidebar inside the window itself, so you can switch between a peer host's workspaces without going back to the main window. The main window also gains a "Remote Hosts" section in its sidebar listing all peers you have configured.
- **Keychain-backed Peer ID with Settings UI** — your peer identity is now stored in the macOS Keychain and surfaced in a dedicated Settings panel; previously the ID lived only in plaintext on disk and there was no in-app way to inspect or rotate it.
- **`tm-agent watch` CLI for live agent events** — a new CLI subcommand streams JSONL events (task status changes, agent replies, stale heartbeats) from the daemon as they happen, replacing the previous "poll `tm-agent status` every few seconds" workflow that leader sessions had to use. Backed by a new `events.subscribe` RPC and a 30s stale-heartbeat scanner that broadcasts a `heartbeat_stale` event when an agent stops checking in.
- **`xm-build` reply bridge for tm-agent tasks** — when an agent's reply includes a `XMB_TASK:` line in its Standard Header, the daemon now writes the status straight into the matching `xm-build` `tasks.json`, so dogfooding tm-agent with xm-build no longer requires the leader to hand-edit task files.

### Fixed
- **Enter key intermittently swallowed during workspace transitions and after `tm-agent delegate`** — three independent races in the paste/Return pipeline are addressed:
  - `processPaste()` no longer leaves `pasteInFlight = true` when the surface is momentarily nil (e.g., during peer workspace split or close), which used to block every subsequent paste/Enter for up to 8 seconds until the watchdog fired. The flag is now cleared on the surface-nil path so the next trigger drains the queue immediately.
  - `team.delegate` now waits for an actual paste-completion ack before responding to the Rust CLI, instead of letting the CLI rely on a hard-coded 150 ms sleep. The CLI also drops its post-ack delay from 150 ms to 20 ms now that ordering is guaranteed at the Swift layer.
  - The new ack timeout is aligned with the paste watchdog (12 s ≥ 8 s watchdog + retry budget + margin) so a timeout firing first can no longer leave a stale paste queued behind a Return that the CLI already suppressed — the bug-the-fix-introduced regression that the original ack patch shipped with.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.105.0] - 2026-05-10

### Added
- **Cost-aware bulk action buttons in team creation** — three new buttons (💎 최대 성능 / ⚖️ 균형 / 💰 최소 비용) above the Agents list set every agent's tier in one click. "최대 성능" pushes everyone to `opus`, "최소 비용" drops everyone to `haiku`, and "균형" re-applies the currently selected Smart Preset's per-role tier distribution (or falls back to `sonnet` when no Smart Preset is active). Useful for dialing the session's compute budget without editing each agent row by hand.
- **Compact agent runbook digest** — `tm-agent runbook digest` returns a token-efficient role brief instead of the full runbook source, and the default agent init prompt now uses the digest. Set `TERMMESH_RUNBOOK_MODE=full` to opt back into the full source for debugging role behaviour.

### Changed
- **Codex agents now default to GPT-5.5 with tier-based reasoning effort** — the previous `gpt-5.4` and `gpt-5.1-codex-mini` identifiers are no longer accepted by current ChatGPT accounts. All three short tiers (`opus` / `sonnet` / `haiku`) now map to `gpt-5.5` and dispatch the reasoning level separately as `high` / `medium` / `low` via `-c model_reasoning_effort=…`, so tier ordering is meaningful even though the underlying model is the same.
- **Gemini agents use Gemini 3 series previews** — `gemini-3.1-pro-preview` (opus), `gemini-3-flash-preview` (sonnet), `gemini-3.1-flash-lite-preview` (haiku) replace the previously hard-coded `gemini-3.1-pro` / `gemini-3-flash` identifiers that 404'd against current accounts. The Gemini 2.5 family stays selectable as a fallback in the model picker.
- **Kiro agents use the dotted model identifier format** — `claude-opus-4.7` / `claude-sonnet-4.6` / `claude-haiku-4.5` replace the previous `claude-opus-4-6-20250618` style strings that `kiro-cli` no longer accepts.
- **Smart Presets prefer Claude over Kiro for `architect` and `infra` roles** — when both CLIs are available, Claude is the safer default; Kiro stays available as a manual choice in the picker. Affected presets: `architect`, `quality`, `aws`, `idea`, `security-audit`, `api-factory`.
- **Smart Presets' `reviewer` role is now codex/opus (high reasoning)** — code review is where the extra reasoning budget pays off the most. Affected presets: `standard`, `architect`, `fullstack`, `refactor`, `quality`, `security-audit`, `migration`.
- **Codex and Gemini model pickers show CLI-native labels** — picking the `opus` tier under codex now displays as `gpt-5.5 (high)`, under gemini as `gemini-3.1-pro-preview`. Internal storage still uses the tier name so Smart Presets and saved roles round-trip without breakage.
- **Compact task capsule protocol for `tm-agent delegate`** — delegated tasks now ship a `TM-PROTOCOL-v1` capsule instead of re-stating the full lifecycle instructions per task, freeing context budget for the actual work.

### Fixed
- **Codex reasoning effort flag is no longer injected for non-tier model identifiers** — selecting `gpt-5.3-codex` (or any other passthrough name) used to add an unwanted `-c model_reasoning_effort=medium` argument on the headless daemon spawn path. The flag is now only added for tier names that actually map to a reasoning level, matching the Swift app's existing behaviour.
- **Reviewer agent's codex model picker no longer renders empty** — Smart Presets now write `primaryModel="opus"` for the codex reviewer, the picker recognises that selection, and the row shows `gpt-5.5 (high)` instead of an empty box.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.104.1] - 2026-05-10

### Fixed
- **Stale running binary now surfaces a "Restart and Update" pill within seconds of launch** — when `brew upgrade --cask term-mesh` runs externally (manual brew CLI, multi-machine sync, the cask smoke-test that publishes a release) the disk bundle is replaced but macOS keeps the old binary mapped into any still-running term-mesh process. The 30-minute `brew outdated` poll then reports "up-to-date" (disk version equals tap latest) and the running app silently keeps executing stale code with no pill. On startup the app now compares `Bundle.main`'s cached `CFBundleShortVersionString` (frozen when the process launched) against the on-disk `Info.plist` (re-read fresh) and immediately publishes `.readyToInstall(running → disk)` when they differ — so a relaunch into the new binary is one click away regardless of how the bundle was replaced.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.104.0] - 2026-05-10

### Added
- **Agent Runbooks — per-role behavior reference for term-mesh teams** — `.agent-runbooks/<role>.md` files are now the source of truth for what each role does (architect, executor, reviewer, security, …). The `tm-agent runbook` CLI manages them: `init` writes the 23 default templates into the current project, `install --tool claude|codex|opencode|all` projects them as tool-specific skill files (e.g. `.claude/skills/term-mesh-<role>/SKILL.md`), and `status` reports whether each projection is in sync. A new "Agent Runbooks" panel in Settings exposes the same flow with one-click Init / Install / Force Repair, and team agents created via the GUI or CLI automatically receive the relevant runbook content as part of their init prompt — an `executor` agent now knows it's an executor without you reminding it every session.
- **Workflow presets in team creation** — Settings → Team Presets now offers "workflow" presets alongside the existing "smart" presets. Workflow presets bundle a role list, task templates, and review checkpoints that the dashboard auto-creates when you start a team — useful for canned multi-agent flows (build/review/ship loops). The dropdown is wider so the new presets fit without truncation.

### Fixed
- **Dark mode no longer flips back to light after a slow brew upgrade** — v0.103.3 added a `GhosttyApp` color-scheme sync at startup, but its retry budget (5 × 100 ms) ran out on sluggish brew-upgrade relaunches, leaving the terminal rendering with the light theme even though the saved appearance was Dark. The retry now schedules one final long-delay attempt (3 s) before giving up, so the slow-startup case the original fix targeted actually closes.
- **Sidebar tint follows the saved appearance from the first frame** — when SwiftUI's environment color scheme had not yet propagated (the same brew-upgrade window where the terminal was light), the sidebar would render with the configured white tint while everything else was already dark. The sidebar now reads the user's explicit appearance preference directly and only falls through to SwiftUI's environment when the user has chosen "System".
- **`tm-agent team create` agents finally receive their runbook content** — the socket parameter that carried the "include runbook in init prompt" intent was wired to its own inverse on the Swift side, so CLI-created teams were silently spawning with bare instructions and no role context. The wiring now matches the parameter name, so `tm-agent team create` actually injects the runbook into the agent's first prompt.
- **Editing a managed `.agent-runbooks/<role>.md` file no longer gets clobbered on `tm-agent runbook install`** — the installer was treating the marker line at the top of each file as "still default, regenerate", so any edits below it were silently overwritten by the built-in defaults the next time you ran install. The installer now reads the on-disk content (the same way `tm-agent runbook status` does), so edits propagate into the projected skill files instead of looping "outdated → install → still outdated" without `--force`.

### Security
- **`tm-agent` binary lookup no longer searches the project's working directory in Release builds** — the runbook installer used to prefer `<projectRoot>/daemon/target/release/tm-agent` over the signed app bundle. A repository with a planted binary at that path would have been executed under the term-mesh app's privileges the moment the user clicked Init / Install / Force Repair in runbook Settings. Release builds now resolve only from the bundled `Contents/Resources/bin/tm-agent` and Homebrew/system paths; the project-relative candidates are kept only in DEBUG builds for development convenience. The `/usr/bin/env tm-agent` PATH-search fallback was also removed — when no known binary is found, the UI surfaces an explicit error instead of silently following `$PATH`.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.103.3] - 2026-05-10

### Added
- **Cmd+Shift+Return zooms a single pane to fill the relay window** — peer-relay workspace windows now honour the same "Zoom Pane" shortcut as local windows. The focused pane expands to occupy the full relay window, hiding all the other panes; pressing Cmd+Shift+Return again restores the original split tree. The zoom is purely local — the host workspace and any other relay clients are untouched. Useful when a remote split has too many panes to read comfortably and you want to focus on one without resizing the window or asking the host to rearrange.

### Fixed
- **Shift+Return inserts a real newline in remote multi-line input fields (codex, Claude Code, jupyter, …)** — when the local Ghostty has the Kitty keyboard protocol enabled it encodes Shift+Return as `CSI 13 ; 2 u`. The remote shell / TUI rarely shares that mode and was printing `[13;2u` verbatim into whatever multi-line input field was open. The peer-relay filter now translates Shift+Return to a literal LF (`\n`) before forwarding, which every text-input field treats as "insert newline".

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.103.2] - 2026-05-10

### Fixed
- **Codex (and other Kitty-keyboard TUIs) no longer receive ghost double-fire keystrokes through the peer relay** — when the local relay terminal had Kitty's keyboard protocol enabled in "report all events" mode, every key press was followed by a release event encoded as `CSI <key>;<mods>:3 <final>` (e.g. `\x1B[97;1:3u` for `a` release, `\x1B[1;1:3B` for ↓ release). The relay's filter only understood event-type-1 (press) and was forwarding the release events as a second keystroke, so menu selections in `codex` jumped two rows per keypress, Esc closed dialogs twice, and Ctrl-C arrived as `^C` plus a literal `[27;1:3u`. The relay now parses the `:event_type` field on both `CSI ... u` and Kitty special-key sequences (arrows, Page/Home/End, function keys) and drops release events while still translating presses and auto-repeats correctly.
- **Kitty keyboard protocol state reports stop polluting the host shell** — when a remote TUI queried the local relay terminal's keyboard mode with `CSI ? u`, Ghostty answered with `\x1B[?7u` (or similar) and the relay forwarded the answer back to the remote shell as typed input, so users saw stray `[?7u` literals appear in their `codex` prompt or the host's zsh after closing a TUI. The filter now classifies the `CSI ? <flags> u` response as terminal-generated and drops it, including when the response is split across two reads (`\x1B` then `[?7u`).
- **Connections panel now lists every active peer connection, not just workspace windows** — opening a peer console (debug socket) or a single-pane peer attach left the Connections panel empty even though the connection was live, so there was no UI affordance to disconnect it without closing the window manually. The panel now shows Console, Pane, and Workspace connections in one open-order list and the "Disconnect" button works for all three.

### Changed
- **Peer windows have a coloured titlebar accent** — peer relay panes, workspace windows, and the debug console now render a pink-to-blue gradient strip across the titlebar so they're visually distinct from local Ghostty windows at a glance. The accent reinstalls itself on `show()` so it survives window-merge / fullscreen transitions.
- **Connections panel grew a "Type" column and a wider Host column** — host display now prefixes SSH targets with `SSH ·` and falls back to the peer's advertised display name before the raw socket path, so it's easier to tell apart multiple peers at a glance. Window default width is 660 pt to fit the new layout.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.103.1] - 2026-05-09

### Fixed
- **Tab, Enter, Escape, and Backspace work in peer relay panes when Ghostty's keyboard protocol is active** — Ghostty encodes some unmodified control keys as `CSI <codepoint> u` (e.g. `\x1B[9u` for Tab, `\x1B[27u` for Escape) instead of the bare control byte. The relay was passing these through verbatim, so the remote shell saw `\x1b[9u` as literal text instead of a tab character; navigation in `vim`, `less`, and any TUI that reads raw stdin was broken. The relay now translates `CSI 9u` / `CSI 13u` / `CSI 27u` / `CSI 127u` to `\t` / `\r` / `\x1b` / `\x7f` before forwarding.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.103.0] - 2026-05-09

### Fixed
- **TUIs in peer relay panes no longer leak terminal-control responses to the remote shell** — `gk`, `vim`, `less`, etc. probe the terminal at startup with OSC/CSI queries (background colour, cursor position, device attributes). The local Ghostty answered those queries per spec, but the relay was forwarding the answers as user keystrokes — they arrived at the remote shell *after* the originating program had already exited and zsh treated them as commands (`zsh: command not found: 11`, `no such file or directory: rgb:0d0d/1111/17177`). The relay now runs a stateful filter on its stdin that drops OSC 4/10–19 (colour reports), OSC 52/5522 (clipboard reads), CSI cursor-position / status / device-attribute / focus replies, and translates Kitty CSI-u Ctrl-letter sequences (including Korean IME jamo) to the proper control byte before forwarding to the host.
- **OSC 52 clipboard contents no longer leak to peer hosts** — a malicious or compromised peer host could emit `OSC 52 ; c ; ?` to query the local terminal's clipboard; Ghostty would answer with the BASE64 contents, which the previous filter happily forwarded as typed input. The relay now drops every OSC 52 reply unconditionally.
- **Terminal replies split across read boundaries no longer slip through the relay filter** — when stdin returned `\x1B` and `[2;1R` in two separate reads (normal under PTY chunking), the filter used to flush the lone ESC and forward the rest as ordinary input. The state machine now holds pending escapes across reads, with a 100 ms `poll(2)` timeout so a user-typed Escape with no follow-up still reaches the host promptly.
- **Focus-tracking events stop polluting the host shell** — when a remote full-screen app turned on focus tracking, the local terminal's `\x1B[I` / `\x1B[O` events were forwarded as `[I` / `[O` literals into the remote prompt. The relay now classifies these as terminal-generated and drops them.
- **Korean Ctrl-key presses reach the remote shell as the right control byte** — when the Korean 2-set IME was active, Ctrl-C / Ctrl-A / etc. arrived at the relay as Kitty CSI-u sequences with Hangul jamo codepoints (`\x1B[12618;5u` for ㅊ on the C key) and were passed through unchanged; the remote shell saw the raw escape instead of `^C`. The relay now translates these to the QWERTY-equivalent control byte before forwarding.
- **Peer relay panes keep host-window keyboard focus** — peer focus pushes from the host used to steal the user's keyboard focus into the relay window even when they were typing in another app. The provider now updates the visual focus indicator without calling `makeFirstResponder`.
- **Pane focus follows the click in workspace relay windows** — clicking a pane in a multi-pane relay used to keep focus on whichever pane was last attached. The workspace controller now hit-tests the click against the actual pane geometry and restores focus after layout swaps.

### Changed
- **Peer host menu prefills the connect dialog with the current socket path** — if you've changed the daemon socket path away from the default, the connect / configure dialogs now start from the value already in use instead of always showing the default. Custom socket paths persist across app launches.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.102.9] - 2026-05-09

### Fixed
- **Peer relay panes no longer hang silently when the remote machine sleeps, the daemon pauses, or the network drops** — v0.102.8's reconnect overlay only fired when the SSH tunnel itself died. That left a much bigger gap: a remote laptop sleeping with its lid closed (the most common case), a paused/deadlocked daemon, or a Wi-Fi/VPN switch where the kernel hadn't yet seen a TCP RST all left the kernel believing the connection was alive — `read()` would block forever and macOS's default 2-hour TCP keepalive was the only thing that would eventually notice. Term-mesh now sends an application-level Ping every 10 s on every active peer session, expects a Pong back within 30 s, and on miss closes the transport so the existing reconnect overlay fires within seconds instead of leaving the user staring at an unresponsive terminal.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.102.8] - 2026-05-09

### Fixed
- **Peer relay over SSH no longer pollutes the remote shell with `command not found: 11` and similar nonsense after running TUIs like `gk`, `vim`, or `less`** — TUIs probe the terminal at startup with control sequences such as `CSI 6n` (cursor position) and `OSC 11 ?` (background colour). Until now the bytes flowed straight through to the local Ghostty, which answered per spec; the answer then made the round trip back over SSH and arrived at the remote PTY *after* the querying program had already exited, so it landed in zsh's prompt and zsh tried to execute it ("`zsh: command not found: 11`", "`no such file or directory: rgb:0d0d/1111/17177`"). The daemon now intercepts the queries (DA1/DA2/DA3, DSR-status, DSR-CPR, OSC 10/11) at the PTY boundary, writes a synthesised reply straight back to the PTY master so the originating program reads it on stdin without a relay round trip, and strips the query from the broadcast so the local terminal never sees it ([#20](https://github.com/x-mesh/term-mesh/pull/20)).
- **Peer relay panes no longer go silent after the remote daemon restarts, the remote machine sleeps/wakes, or the SSH session closes** — when the peer session ended while the SSH tunnel itself was still up (the common "Mac slept and woke", "remote daemon restarted", "vpn flapped" cases), the workspace window quietly displayed nothing with no indication that the connection was gone. A status overlay now appears for `down` / `reconnecting` / `failed` transitions with a Reconnect action; in the session-ended-while-tunnel-alive case the workspace also tears the SSH tunnel down and re-establishes it via the normal reconnect loop, so a sleeping laptop reattaching is handled automatically.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.102.7] - 2026-05-09

### Fixed
- **Peer host menu no longer stacks duplicate "Start Peer Server…" sheets when clicked twice** — clicking Start (or hitting the hotkey) while the start sheet was already up could either present a second sheet underneath the first or silently drop the action. The menu actions now track whether a sheet is up and bail out cleanly instead of stacking, and any "info" alert (already running / starting / stopping / no server) is also de-duplicated.
- **Stopping the peer server while it was still finishing startup no longer leaves the coordinator in a wedged state** — race between menu Stop and the in-flight `bringUp` could leave `server` as `nil` while the bonjour publisher and layout bridge stayed installed. The coordinator is now driven by an explicit `.stopped/.starting/.running/.stopping` lifecycle so every transition cleans up the same way and a stop in the middle of starting just no-ops with a sheet asking the user to wait.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.102.6] - 2026-05-09

### Fixed
- **Ctrl-C now interrupts foreground commands inside a peer relay pane** — pressing Ctrl-C in a remote peer pane (the kind opened from another machine over SSH) was sometimes leaving the foreground process running. The Ghostty key encoder, in some host states, was turning the ETX byte (`0x03`) into keyboard-protocol text that the remote PTY's line discipline never recognised as SIGINT, so `sleep`, `tail -f`, REPLs, etc. kept running until you closed the pane. The relay path now forwards `0x03` raw to the PTY, bypassing the encoder, so Ctrl-C reaches the foreground process the way the local terminal does ([#17](https://github.com/x-mesh/term-mesh/pull/17)).
- **Peer relay over SSH no longer reports "connection lost" while the connection is actually fine** — when an OpenSSH `ControlMaster` was already running for the same host, the forwarded Unix-socket request would be answered by the master and the spawned `ssh` process would exit immediately. The local socket appeared, so the upper layer thought the tunnel was up, but a few seconds later it would tear down and retry, surfacing as a flapping "reconnecting…" banner. Managed peer tunnels now pass `-S none -o ControlMaster=no -o ControlPersist=no` to opt out of multiplexing, and the tunnel is only marked healthy after the spawned `ssh` process is confirmed alive *after* the local socket appears, so a stale-socket scenario surfaces as a clean spawn failure instead of a phantom reconnect ([#17](https://github.com/x-mesh/term-mesh/pull/17)).
- **Attaching to an existing peer pane no longer shows a blank terminal until you press a key** — when a second client attached to a surface that had already produced output (a shell prompt, a long-running `tail`, a previous command's result), the new client would see nothing until fresh bytes arrived, because the daemon only broadcast newly-written PTY bytes. The daemon now keeps a 64 KB ring buffer of recent PTY output per surface and replays the snapshot on attach (deduped against live broadcast via byte-sequence numbers), so the new pane shows the current screen state immediately ([#17](https://github.com/x-mesh/term-mesh/pull/17)).

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.102.5] - 2026-05-09

### Fixed
- **Peer relay no longer fails with "relay binary not found" on any machine other than the developer's** — `term-mesh-peer-relay` (the Ghostty PTY shim spawned for every remote peer pane) was never actually copied into the shipped `.app` bundle: every `make deploy` / `make dmg` target only copied `term-meshd`, `term-mesh-run`, and `tm-agent`. Worse, `PeerRelaySession.findRelayBinary()` carried a hardcoded `/Users/jinwoo/...` dev fallback, so the developer's machine masked the bug while every brew user hit it the moment they tried to open a peer pane (locally or over SSH). Fix: bundle the relay binary alongside the other Rust binaries under `Contents/Resources/bin/`, switch the Swift lookup to that location (with a DerivedData-derived dev fallback that works for any contributor), drop the hardcoded user path, and add `verify-daemon-binaries` + `scripts/check-bundle-binaries.sh` guards to the build so the next workspace member that gets added can't be silently dropped from the bundle the same way.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.102.4] - 2026-05-08

### Changed
- Release pipeline verification build — exercises the full in-app update path end-to-end (brew outdated detection, helper-driven `brew upgrade --cask`, relaunch) on top of the v0.102.3 ghostty rollback. No code changes other than the version bump.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.102.3] - 2026-05-08

### Fixed
- **App no longer crashes on launch with `KERN_INVALID_ADDRESS` in `ghostty_config_get`** — v0.102.2 bumped the ghostty submodule to a SHA cherry-picked onto a much newer fork/main (1298 commits ahead of the prior base). The resulting GhosttyKit ABI was incompatible with our Swift bindings and any first window that became first responder crashed in `ghostty_config_get` during `ensureSurfaceReadyForInput`, blocking app launch entirely. Roll the submodule back to the SHA shipped with v0.102.1 (`c6e5476a`) where the PTY tap callback works without ABI drift; the PeerSSHTunnel ghost-socket fix and BrewSelfUpdater outdated-exit fix from v0.102.1 / v0.102.2 are preserved on top of this base.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.102.2] - 2026-05-08

### Fixed
- **In-app "Check for Updates" no longer fails with "Update Failed" when an update is actually available** — `brew outdated --cask --json=v2 <token>` exits with code 1 (with valid JSON on stdout) when the cask is outdated and 0 when up-to-date. The previous Process wrapper treated any non-zero exit as failure, so users on 0.102.0 saw "Update Failed" with the JSON payload bleeding through as the error message — exactly the condition the check was trying to detect, mistaken for a runtime error. The wrapper now accepts `{0, 1}` for the outdated check and relies on the JSON shape for the actual decision.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.102.1] - 2026-05-08

### Fixed
- **Peer relay/socket connect no longer silently fails after a previous app crash** — If the app exited abnormally while a peer SSH tunnel was up, the local listen socket file at `/tmp/tm-peer-ssh-*.sock` could end up unlinked while the ssh subprocess (now reparented to launchd) kept the unix socket bound in the kernel. New connect attempts saw `ENOENT` even though `lsof` still listed the socket — relay and direct socket connects both failed with no error surfaced. Term-mesh now (a) waits for ssh to actually exit before unlinking the socket file in `stop()`, with a 2 s SIGTERM grace and 1 s SIGKILL escalation, (b) sweeps `/tmp/tm-peer-ssh-*.sock` and orphan ssh subprocesses on launch using owner-PID gating so sibling app instances (DEV / STAGING / Release running side-by-side) never reap each other's live tunnels, and (c) embeds the owning app's PID in the listen socket filename to make that gate possible.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.102.0] - 2026-05-08

### Removed
- **Sparkle is gone** — the appcast feed has been 404 for some time and was producing `SUDownloadError (2001)` dialogs every time the user clicked `Check for Updates…`. The Sparkle SDK is no longer linked, the Sparkle public key and feed URL are out of `Info.plist`, and the three SPUUpdater shim files (`UpdateController.swift`, `UpdateDelegate.swift`, `UpdateDriver.swift`, ~720 lines combined) are gone. brew has been the actual update channel since 0.100.0; this just makes that explicit. No user action needed.

### Changed
- **`Check for Updates…` now gives you an actual answer** — the manual click was running silently in the background; you'd only see a pill if there was already an update sitting around. The titlebar pill now shows `Checking…` the moment you click, holds for at least 0.8 seconds so you can register that something happened, then transitions to either `Up to date` (which fades after 5 seconds) or `Update Available: X.Y.Z`. The 30-minute background poll is unchanged.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.101.2] - 2026-05-08

### Fixed
- **`Check for Updates…` no longer surfaces a Sparkle download error** — the manual menu click was firing both Sparkle and the brew self-updater. Sparkle's appcast feed has been unreachable for a while (the configured host returns 404), so each click produced a `SUDownloadError (2001)` dialog even though brew was happily picking up the new version in the background. The manual click now only runs the brew check; Sparkle's install path (`applyUpdateIfAvailable`) is left in place for the rare case its feed comes back online.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.101.1] - 2026-05-08

### Fixed
- **`Check for Updates…` menu now actually finds new versions** — the manual click was calling the brew updater's `checkNow()` path, which runs `brew outdated` against the locally cached tap state and skips `brew update`. If the tap was stale (the common case right after a release that the user wants to install), no new version was visible and the click silently did nothing. Manual click now goes through `refreshNow()` so the tap is refreshed before the version comparison. The 30-minute background poll is unchanged — it still uses `checkNow()` to avoid `brew update` thrashing.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.101.0] - 2026-05-08

### Fixed
- **Peer relay SSH first-connect no longer hangs** — Connecting a relay to a Mac whose host key isn't in `~/.ssh/known_hosts` previously stopped at the SSH "Are you sure you want to continue connecting (yes/no/[fingerprint])?" prompt with no way to answer from inside term-mesh. The tunnel now passes `-o StrictHostKeyChecking=accept-new` so brand-new hosts are auto-registered (TOFU) while changed keys are still rejected, and `-o BatchMode=no` keeps password fallback available when public-key auth isn't.
- **Peer relay window split (Cmd+D) actually splits now** — Three silent-fail paths were eating the keypress: `dispatchSplit` returned with no log when the subscription session was still nil, `GHOSTTY_ACTION_NEW_SPLIT` routed relay surfaces through `tabManager.newSplit(tabId: UUID())` (random UUID, no matching tab), and the relay window's keyMonitor only installed after the subscription handshake. Cmd+D during the handshake now stays inside the relay controller, the GhosttyApp action short-circuits for relay windows so the split goes through `dispatchSplit`, and a DEBUG `relay.split.skip` dlog surfaces a refusal when a split is genuinely unavailable.
- **Multi-pane broadcasts no longer strand peers at `[Pasted text #1]`** — When `tm-agent broadcast` (or any 3+ simultaneous deliveries) arrived faster than the previous Return retry could finish, four out of five surfaces could end up with the pasted text but no Enter — a `sendIMEText` reentrancy where the second paste hit `false` and the daemon's Return RPC was skipped. Replaced with a per-surface FIFO paste queue (depth 16, oldest-drop with a Sentry breadcrumb) that drains on the main actor, a `pasteGeneration` cancellation token that prevents async retry double-completion, and a finalize watchdog so a wedged surface never holds the queue forever. Return retry shortened from `[0.2, 0.5, 1.0, 5.0, 25.0]s` to `[0.2, 0.5, 1.0, 2.0, 3.0]s` so one bad delivery no longer parks the queue for 25 seconds.

### Security
- **Daemon control socket is now owner-only** — `daemon/term-meshd` previously bound the local control socket without a tight umask, so the file could end up at 0o660 (group-readable/writable). The bind now runs under `umask 0o077`, the socket is force-set to 0o600 after creation, and the accept loop adds a `LOCAL_PEERCRED` (macOS) / `SO_PEERCRED` (Linux) UID match — connections from a different UID are dropped with a warn log instead of being served. Mirrors the hardening already applied to the peer relay socket in 0.99.0.
- **Peer relay handshake gets bounded reads** — `acceptRelay()` now sets `SO_RCVTIMEO = 5s` after the non-blocking accept polls finish, so a peer that opens the socket and never sends bytes can't park a relay handshake task indefinitely. The auth-frame size is capped at 256 bytes (down from the 1 MiB read-frame ceiling) before `verifyRelaySecret`, blocking pre-auth allocation amplification.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.100.0] - 2026-05-08

### Added
- **Homebrew cask self-updater** — installs done via `brew install --cask x-mesh/tap/term-mesh` now check for new cask versions every 30 minutes, pre-fetch the next release in the background via `brew fetch`, and surface an "Update Available" pill in the right side of the titlebar. A matching "Restart and Update term-mesh" entry appears in the menu bar once the download is ready. Confirming the update opens an alert that renders the GitHub release notes inline (headings, bullets, links); accepting it quits the app, runs `brew upgrade --cask --force term-mesh` via a detached helper script, and relaunches automatically with focus restored. The standard `Check for Updates…` menu item now triggers a brew check alongside Sparkle in the same click.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.99.1] - 2026-05-07

### Fixed
- **App Hang false positives gone** — the 3-second titlebar refresh timer no longer trips Sentry's hang detector during foreground/background transitions. The timer now skips entirely when the app isn't active, coalesces with other titlebar-relevant events, and snapshots the workspace's published state in a single pass instead of repeatedly entering each `@Published` keypath under the runtime exclusivity check.
- **Modal alerts no longer block the main run loop** — peer-federation, browser, workspace, and tab dialogs that still used `NSAlert.runModal()` now present as window-attached sheets via `presentAsSheet`. The main thread keeps ticking while a dialog is up, so legitimate user interaction doesn't show up in Sentry as a fake App Hang.
- **Hang detector tolerates legitimate AppKit waits** — Sentry's `appHangTimeoutInterval` raised to 10s in DEBUG / 5s in Release so brief filesystem / Bonjour / SwiftUI rebuild stalls don't get reported as hangs.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.99.0] - 2026-05-07

### Added
- **Peer Federation** — attach another Mac's term-mesh from the status-bar menu (SSH or local Unix socket), mirror its workspace's split layout in a Ghostty relay window, and drive everything from your client: Cmd+D / Cmd+Shift+D split, Cmd+W close, Cmd+T new tab, divider drag, click-to-focus, in-relay tab strip for switching between tabs of the same pane. Supports multiple concurrent clients per host pane (count badge on the teal ring shows how many are attached). New "Show Peer Connections…" panel lists active relay windows with per-row Disconnect.
- **SSH transport with auto-reconnect** — `ssh -L`-tunneled relay survives sleep/wake, server reboots, and transient network blips with exponential backoff (1s → 30s, 12-attempt cap before a Retry-banner stop). The relay window's title and an in-window banner show live state: 🔌 Disconnected / Reconnecting (try N…) / Reconnected.
- **Bonjour LAN discovery** — hosts with the peer server enabled advertise themselves; the connect dialog has a live "Discovered on LAN" picker plus a recent-hosts dropdown so reconnecting is one keystroke.
- **Settings → Peer Federation** — toggle the local peer server, enable auto-start at app launch, override the socket path / display name, and opt in to "Force TUI redraw on attach" (sends Ctrl-L when a peer attaches so vim / htop / less repaint with full color).
- **Status-bar peer indicator** — small blue dot on the menu-bar icon when the local peer server is running.

### Security
- Local peer socket gated by `LOCAL_PEERCRED` (Darwin) / `SO_PEERCRED` (Linux) UID match on accept; bind runs under `umask 0o077` so the socket is created at 0600 with no TOCTOU window. Parent directory is forced to 0700 and ownership-checked, with sticky-bit world-writable parents (`/tmp`) explicitly accepted as a special case. SSH target / remote-socket validation rejects option-injection inputs (leading `-`, embedded `:`) before they reach `Process`. Relay handshake secret compared in constant time, auth nonces from a CSPRNG (`SecRandomCopyBytes` / `getrandom`) instead of UUIDv4 concatenation.

### Fixed
- **Connect dialogs no longer trip the App-Hang detector** — the SSH connect, workspace picker, surface picker, and error dialogs now present as window-attached sheets via `beginSheetModal(for:)` instead of `NSAlert.runModal()`. The main run loop is no longer parked in `mach_msg2_trap` while a dialog is up, eliminating the false-positive "App Hanging" Sentry events that the modal pattern produced.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.98.2] - 2026-04-22

No user-visible changes. Release-flow validation build — exercises the end-to-end `/release` pipeline introduced in v0.98.1 (DMG build → GitHub Release asset upload → Homebrew cask auto-update in `x-mesh/homebrew-tap`) and verifies `brew upgrade --cask term-mesh` picks up the new version without manual intervention.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.98.1] - 2026-04-22

### Added
- **Homebrew cask install path** — term-mesh is now available via the `x-mesh/tap` Homebrew tap. Install with `brew install --cask x-mesh/tap/term-mesh`; upgrade with `brew upgrade --cask term-mesh`. The cask strips the Gatekeeper quarantine attribute automatically on install and upgrade, so the unsigned DMG launches without a manual `xattr` step.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.98.0] - 2026-04-20

No user-visible changes. Internal release-tooling update only: `/release` now tags the squash-merge SHA on `main` and checks out that tag before building the dSYM, so Sentry debug symbols always match the released binary (previously a divergent local `main` could let an older build upload its dSYMs under the new tag's name).

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.97.0] - 2026-04-20

### Fixed
- **Restored sessions no longer collapse every pane to the same working directory** — when multiple split panes were open in different directories, quitting and relaunching term-mesh used to reopen every pane in a single shared cwd (the last-focused pane's directory). Per-pane working directories are now snapshotted at save time and each restored pane's shell launches in its original directory. Paths that no longer exist fall back to the workspace directory (or `$HOME`) so the shell still opens cleanly.
- **Secondary windows' titlebar no longer freezes in dark mode under light system appearance** — windows opened via Cmd+N or the app menu did not inject the current ghostty background theme into their SwiftUI environment, so their chrome used `GhosttyTheme.default` (hardcoded black) and ignored later light/dark transitions. Secondary windows now own a live `@State ghosttyTheme` and subscribe to `ghosttyDefaultBackgroundDidChange`, matching the primary window's behavior.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.96.0] - 2026-04-19

### Fixed
- **New windows no longer duplicate the primary window's restored session** — `TabManager.init` used to re-run session restore for every new window whose `initialWorkingDirectory` was `nil`, so opening a second term-mesh window brought up the same workspaces as the first one (the saved session, restored twice). Session restore is now an explicit opt-in: only the primary window created at launch by `TermMeshApp` passes `restoreSavedSession: true`. Secondary windows opened via the app menu, Cmd+N, or the dock start with a single fresh workspace, so they no longer shadow the primary window's tabs.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.95.0] - 2026-04-17

### Fixed
- **Ctrl+C no longer leaks `9;5u` text after a TUI app crashes or is killed** — TUI apps (Claude Code CLI, nvim, helix, etc.) enable the kitty keyboard protocol's "disambiguate escape codes" mode via `CSI > 1 u` on startup and are expected to disable it via `CSI < u` on exit. If the app crashed, was force-quit, or exited abnormally (for example after an API error during `/compact`), the flags remained on the terminal's protocol stack, causing the next Ctrl+C at the shell prompt to be encoded as `\e[99;5u` — which the shell would then echo to the screen as `9;5u9;5u9;5u…` instead of delivering SIGINT. term-mesh's zsh and bash shell integration now automatically pops any leftover kitty keyboard flags on every prompt render, so Ctrl+C recovers cleanly on the very next prompt without any user configuration or terminal restart. Running TUIs are unaffected because they re-push their flags on each prompt cycle.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.94.0] - 2026-04-17

### Fixed
- **Observer/NSAlert leak when two deferred alerts race for the same key-window transition** — the v0.93.3 fix for the notification-permission App Hanging warning (Sentry TERM-MESH-18) installed a one-shot `NSWindow.didBecomeKeyNotification` observer to wait for a key window before presenting the sheet. If two alerts queued before any window was focused (e.g. permission prompt + quit warning while the app was activated from the menu bar) and a window then became key, the first observer would attach its sheet and the second observer fell through its guard without deregistering — leaking the observer, the `NSAlert`, and its completion closure for the remainder of the session. A Settings/About window with an attached sheet could also silently swallow an alert intended for a terminal window. The observer now re-registers cleanly when the key window already has a sheet attached, so the alert still surfaces on the next key-window transition without leaking.

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.93.3] - 2026-04-17

### Fixed
- **App hang when opening a terminal whose last working directory is on a stalled filesystem** — if the previous working directory (OSC 7 / session snapshot) pointed at an unmounted network share, a spun-down external drive, or a broken SSHFS, Ghostty's internal `openat(workingDir)` during surface creation blocked the main thread for 2 s+ and tripped macOS's App Hanging watchdog (Sentry TERM-MESH-17). The working directory is now probed on a background queue with a 300 ms timeout before handing it to Ghostty; an unreachable path falls back to `$HOME` so a new terminal always opens immediately.
- **App hang when the notification-permission prompt appeared without a focused window** — `TerminalNotificationStore.promptToEnableNotifications` falls through `NSAlert.presentAsSheet` to a fallback path when no key/main window is available. That fallback used `runModal()`, which spins a nested modal event loop on the main thread and trips the App Hanging watchdog if the app is activated from the menu bar / background with no visible window (Sentry TERM-MESH-18). The fallback now defers presentation via a one-shot `NSWindow.didBecomeKeyNotification` observer — the sheet shows as soon as any window becomes key, without ever blocking main.
- **Possible app hang during SwiftUI layout involving drag-and-drop** — `FileDropOverlayView.hitTest` used to read `NSPasteboard(name: .drag).types` on every AppKit hit test, including idle-layout probes that run outside any active drag. If a prior external (Finder) drag left an `NSFilePromiseReceiver` on the drag pasteboard, macOS could wake the receiver during that probe and stall the main thread (Sentry TERM-MESH-19). The pasteboard read is now gated on an active drag-motion event; idle layout no longer touches the drag pasteboard at all. No behavior change for real drags.
- **New windows no longer stack on top of the previously-focused window** — `LastWindowPosition.restore()` used to apply the saved window position to every new window, so each new window jumped to the position of the most recently focused window and the cascade logic only offset it slightly. It now restores only the first window per app launch; subsequent new windows cascade from fresh positions. (ghostty submodule)

### Thanks to 1 contributor!

- [@JINWOO-J](https://github.com/JINWOO-J)

## [0.93.2] - 2026-04-16

### Fixed
- **`claude` wrapper `stop` / `notification` hooks no longer surface "Tab not found" errors to Claude Code's Stop hook log** — `term-mesh claude stop` / `claude notification` are best-effort telemetry auto-injected by the wrapper; stale session mappings (tab closed/renamed between launches, or `claude -p` subprocesses with stale workspace IDs) previously bubbled up as hook failures and spammed Claude Code's hook log. Workspace resolve failures and `notify_target` errors in the `stop`, `idle`, and `notification` subcommands are now caught and the hook returns `OK` instead of throwing. (`CLI/term-mesh.swift`)
- **`make dmg` no longer fails on stale `/Volumes/term-mesh` mounts or leftover `rw.*.dmg` intermediates** — repeated DMG builds in the same session could hit "resource busy" when a previous `/Volumes/term-mesh` mount hadn't been detached, and `create-dmg` occasionally leaves the read-write intermediate behind when Finder's detach is slow. `make dmg` now force-detaches any lingering `/Volumes/term-mesh` before and after `create-dmg` and removes `rw.*.term-mesh.dmg` intermediates so only the final UDZO image remains. (`Makefile`)

## [0.93.1] - 2026-04-15

### Fixed
- **App hang during periodic session save** — `TabManager.saveSessionState()` is called every 30 s and on tab/split churn; previously it ran JSON encoding and an `atomicWrite` on the main thread. The `rename()` behind `atomicWrite` triggers FSEvents/Darwin notify, and under file-watcher pressure this could block main for 2 s+ (Sentry TERM-MESH-2). Session snapshot is still captured on main (required by `@MainActor` isolation), but encoding and the disk write now run on a dedicated serial background queue.
- **Garbled terminal output when SSHing to servers without `xterm-ghostty` terminfo** — Ghostty defaults `TERM=xterm-ghostty`, which most remote hosts don't have. Shell redraw sequences were mis-interpreted, making every keystroke look like it echoed the previous autosuggestion. term-mesh now writes a baseline Ghostty config that enables `shell-integration-features = ssh-env,ssh-terminfo` out of the box; this installs the terminfo on the remote the first time you connect (falls back to `xterm-256color` if `tic` is unavailable). The baseline is loaded before the user config, so `~/.config/ghostty/config` can still override it.

### Changed
- **CLI symlinks moved from `~/bin` to `~/.local/bin`** — `make deploy` / `make deploy-prod` used to fail on machines without `~/bin` (the directory isn't created by default on macOS, and isn't on PATH in most default shell setups). Symlinks now go to `~/.local/bin`, which matches the XDG convention and is already on PATH for common setups. The Makefile creates the directory if it's missing.
- **Sentry dSYM upload is automatic on Release builds** — `make prod` / `make deploy-prod` / `make dmg` now run `sentry-cli debug-files upload --include-sources` at the end of the build. No-ops gracefully if `sentry-cli` is missing, unauthenticated, or no dSYMs are present, so unsigned-in contributors aren't blocked. Crash/hang reports from here on will be symbolicated with Swift file:line + source snippets.

## [0.93.0] - 2026-04-09

### Added
- **`tm-agent attach` / `tm-agent detach` — workspace-local agent management** — Add or remove agent panes inside the caller's current workspace without spawning a new one. First `attach` auto-creates a workspace-local team (`ws-<first8hex>` derived from the workspace UUID) and adopts the caller's pane as the team leader; subsequent attaches append agents to the same team. `detach <agent_name>` closes that agent's pane and removes it from the team; the last detach destroys the team while preserving the leader pane. Rejected if the workspace already hosts a `tm-agent create`-based team, so workspace-local and create-spawned teams never mix. `tm-agent create` behavior is unchanged.
- **`buildAgentPaneEnv` helper (single source of truth for agent pane env)** — Extracted from `createTeam` into `TeamOrchestrator.buildAgentPaneEnv(teamName:agentName:agentCli:windowId:workspaceId:)` so the workspace-local attach path and the existing create path construct the exact same agent environment. Guards against the 2026-03-19 regression where `TERMMESH_WINDOW_ID` / `TERMMESH_WORKSPACE_ID` went missing on spawned panes.
- **`addAgentPaneToWorkspace` helper (shared pane construction)** — Also extracted from `createTeam`, encapsulates the full CLI-specific invocation build (claude/codex/gemini/kiro), shell wrapping with worktree `cd`, env injection, split pane spawn, pane title, and `AgentMember` construction. Used by both `createTeam`'s agent loop and the new `attachToWorkspace`.
- **New JSON-RPC methods `team.attach` / `team.detach`** — Route through `dispatchTeamCommandAsync` and reuse `asyncTeamCreate`'s TabManager resolution precedence (`window_id` → `surface_id` → `workspace_id` → keyWindow) to prevent the 2026-03-17 multi-window routing regression. Both handlers run off-main with minimal `await MainActor.run` blocks and contain no `DispatchQueue.main.sync`.
- **Rust CLI `Commands::Attach` / `Commands::Detach`** — Auto-derive the team name from `TERMMESH_WORKSPACE_ID` via `resolve_workspace_team_name` when `TERMMESH_TEAM` is unset, validate agent names against `^[a-zA-Z0-9_-]{1,32}$` via `validate_agent_name`, and require `TERMMESH_PANEL_ID` / `TERMMESH_WORKSPACE_ID` context via `require_termmesh_context`. Errors surface with structured codes: `existing_gui_team`, `agent_name_conflict`, `team_not_found`, `agent_not_found`, `not_in_workspace`.
- **`tm-agent` Claude Code skill bundle** — `skills/tm-agent/SKILL.md` (328 lines) ships alongside `term-mesh`, `term-mesh-browser`, `term-mesh-debug-windows`, and `release`. Covers the full `tm-agent` CLI surface (create/attach/detach, messaging, task board, autonomous research/solve/consensus/swarm) with four end-to-end workflow examples, an invariants-and-gotchas section (socket focus policy, main-thread policy, adopted leader, send stagger, reply truncation), and a raw-RPC escape hatch.
- **CLAUDE.md `attach` / `detach` quick reference** — "Team agent system" section gains `tm-agent attach <type>` / `tm-agent detach <name>` examples noting the current-workspace-only semantics.

## [0.92.0] - 2026-04-09

### Added
- **`term-mesh-cli` Claude Code skill** — bundled skill teaches Claude (when running inside term-mesh) how to open browser splits, evaluate JavaScript in browser panels, navigate/click pages, and manage workspaces/panes via the `term-mesh` CLI. Build phase copies the skill into `Resources/claude-skills/` with a managed-file marker; `ClaudeCommandInstaller` installs it to `~/.claude/skills/` on launch and respects user-customized files.
- **README CLI usage section** — full command reference for window, workspace, surface, pane, browser, and team subcommands with worked examples.

### Changed
- **Slash command documentation refinements** — `.claude/commands/tm-op.md` extracted shared Result Collection block, added precedence rule for `--preset`/`--timeout`/`--rounds`, documented `tm-agent` binary fallback, added Autonomous Mode error-recovery subsection, defined stigmergy concept, and replaced literal `my-team` placeholders with `<team>`. `team-up.md` deduplicated command tables (links to `team.md` as canonical reference) and hoisted CRITICAL warning to top. `tm-bench.md` added explicit "Argument Parsing Precedence" section with worked examples for `agent N` + flag combinations.
- **Settings dashboard no longer auto-restarts daemon** — toggle/bind/port/password changes no longer auto-restart the daemon (reverts the auto-restart behavior introduced in 0.91.0; was causing UX friction).

### Fixed
- **Shell-integration path security** — escape shell-integration paths and sanitize temp file names across `DashboardController`, `SettingsView`, `TabManager`, and `TeamOrchestrator` to prevent shell injection through path interpolation.
- **TabManager refactor** — removed unnecessary `[weak self]` capture in `setTitle` closure (closure does not outlive `self`), added version-guard comment explaining the format compatibility strategy.

## [0.91.1] - 2026-04-08

### Fixed
- **Sleep/wake white-screen regression** — Removed the stale `suppressLayoutDuringDisplayReconfiguration` workaround (TERM-MESH-2). It was added to dodge a 2 s main-thread block from `NSHostingView.layout → CVDisplayLinkCreateWithCGDisplays`, but upstream Ghostty's 2025-06-16 renderer rework (`371d62a82`) moved macOS rendering to `IOSurfaceLayer`, so that blocker no longer exists. The leftover `contentView.isHidden = true/false` dance instead detached descendant `IOSurfaceLayer` contents on wake, leaving windows white until the user clicked. Removing the mechanism restores correct behavior with no measurable hang on current Ghostty.

## [0.91.0] - 2026-04-08

### Added
- **Dashboard preset switcher** — Overview / Team Ops / DevOps / Cost views with section visibility
- **Process Monitor tree view** — parent-child hierarchy with collapsible UI and Expand All/Collapse All
- **System Extended card** — Load Average bars, Swap usage, collapsible Network I/O (total + per-interface detail)
- **Per-Core CPU Heatmap** — color-coded grid showing per-core utilization
- **Anomaly detection** — high CPU sustained, repeated failure, no-heartbeat detection in daemon
- **Dashboard keyboard shortcut** — Cmd+Shift+D toggles the dashboard window
- **CLI: `new-split --type browser --url`** — one-step browser split creation
- **CLI: `close-surface --close-pane`** — collapse pane after closing all surfaces
- **CLI: `browser eval` scalar output** — string/number/bool printed directly without `--json`
- **Side-by-side card layout** — Watched Projects + Agent Status, Agent Sessions + Needs Attention, Daemon Tasks + Team Tasks

### Changed
- Settings dashboard toggle/bind/port/password now auto-restart the daemon (with debounce for port/password)
- WKWebView polling skip narrowed to dedicated dashboard window (split browser panels now poll correctly)
- Tagged builds (`./scripts/reload.sh --tag`) disable HTTP server to avoid port conflict with main app
- ProcessSnapshot now includes `ppid` for tree rendering

### Fixed
- **Initial cursor-in-middle-of-prompt bug** — terminal surfaces now force-refresh at 0.3s/0.8s/1.5s after launch to correct column count after SwiftUI layout settles (re-applies the c580530 fix that was reverted in c32830e)
- **Browser dashboard "disconnected"** — restored missing JS helpers (togglePid, toggleAllProcesses, updateProcessTree) that were accidentally deleted during section reorder
- **Mobile layout horizontal scroll** — reset `grid-column` on `#agents-card`/`#tasks-card`/`#team-tasks-card`/`#team-attention-card` in mobile media query, force inner grids to single/dual column
- **Card layout collapse to single column on Overview** — added agent/team cards to overview preset so paired cards stay side-by-side
- **Chart.js double-init error** — `cpuChart`/`timelineChart` initialized only in `window.onload` with destroy guards
- **Display type override** — `switchPreset` now uses `style.display = ''` instead of `'block'` so CSS grid/flex layouts are preserved
- **Sidebar Environment card visibility** — replaced hardcoded white background with theme-aware CSS variables

## [0.89.1] - 2026-04-07

### Changed
- Default Gemini model updated from `gemini-3.1-pro-preview` to `gemini-3.1-pro` (GA release)

## [0.88.1] - 2026-04-07

### Added
- `/tm-op research` strategy — invoke autonomous multi-agent research from the tm-op command palette

## [0.88.0] - 2026-04-07

### Added
- `tm-agent research <topic>` — autonomous multi-agent research with board.jsonl stigmergy coordination
  - Idle agent detection with graceful degradation (uses available agents, warns on shortfall)
  - Configurable depth (shallow/deep/exhaustive), round budget, timeout, web search toggle
  - Staggered dispatch with 3s intervals to reduce board write contention
  - Structured synthesis output with per-agent finding statistics

## [0.87.1] - 2026-04-07

### Fixed
- Dashboard metric cards (Teams, Agents, Open Tasks, Attention) now visible in dark theme — replaced hardcoded white background with theme-aware colors

## [0.87.0] - 2026-04-07

### Added
- Split pane layouts are now saved and restored across app restarts — no more manual re-splitting after relaunch
- Periodic session auto-save every 30 seconds for crash and force-quit resilience

### Fixed
- Memory growth in long-running agent teams — message history now capped at 500 per team with FIFO pruning

## [0.86.5] - 2026-04-07

### Fixed
- Terminal screen turning white after waking from sleep or monitor connect/disconnect — clicking was required to restore display

## [0.75.0] - 2026-03-21

### Added
- Default light theme for terminal — fresh installs now have proper light colors out of the box
- Auto-detect macOS system appearance and apply matching terminal theme in "System" mode
- Light/Dark theme pickers now show only matching themes (light themes for Light, dark themes for Dark)
- IME slash command picker discovers project-local commands from `.claude/commands/` (e.g. `/squash`)
- IME font zoom with Cmd+Plus/Minus shortcuts
- Plain arrow key pass-through when IME input is empty
- Stop/interrupt command for team agents

### Fixed
- Terminal always showing dark theme regardless of appearance setting
- IME Cmd+Z crash caused by stale undo stack after view teardown
- Option+Arrow keys in IME now send plain arrows instead of Alt-modified sequences
- Agent panels no longer counted in shell health assessment

## [0.74.0] - 2026-03-20

### Added
- Terminal settings GUI — configure font family, font size, light/dark theme, cursor style, cursor color, unfocused split opacity, and scrollback limit from Settings without editing config files
- 459 bundled ghostty themes available in theme picker
- System monospace fonts listed first in font picker with all fonts available

### Fixed
- Metal terminal surfaces no longer bleed through browser panels during pane zoom
- Infinite layout loops in portal sync and focus chains resolved
- IME command highlighting no longer triggers at line start — only after pipe/separator
- Worktree creation from an existing worktree now correctly resolves the main repo
- Agent Enter key delivery made reliable with atomic IME-style press/release pairs
- Worktree deletion now checks for uncommitted changes by default — dirty worktrees are protected unless explicitly force-removed
- Stale worktree cleanup during branch re-creation refuses to prune dirty worktrees

### Changed
- `worktree.remove` RPC now defaults to safe mode (rejects dirty worktrees); pass `force=true` to override

## [0.69.0] - 2026-03-17

### Fixed
- IME composition no longer strips trailing newline on Enter submit
- Team creation now routes to the correct window instead of always targeting the last active window
- Team name uniqueness is now enforced across all windows, not just the current one
- Agents in shared/isolated worktree mode now correctly start in the worktree directory

## [0.64.2] - 2026-03-16

### Fixed
- **tm-agent socket detection**: `detect_socket()` now checks `/tmp/term-mesh-last-socket-path` before glob fallback, avoiding ambiguity with multiple tagged debug sockets
- **tm-agent wait infinite loop**: `--interval 0` no longer causes an infinite loop (clamped to minimum 1 second)
- **tm-agent prompt consistency**: `agent_init_prompt` now instructs agents to use `tm-agent reply` (unified with `REPORT_SUFFIX` and `BROADCAST_SUFFIX`)
- **tm-agent RPC error surfacing**: `run_wait` and `run_create` now print warnings to stderr on RPC failures instead of silently ignoring them
- **tm-agent.sh reply**: Shell fallback `reply` command now correctly sends both `message.post` (type=report, to=leader) and `team.report`, matching Rust binary behavior

### Added
- `tests/test_tm_agent.py` — 34-test automated suite covering task lifecycle, messaging, reply integration, wait modes, and edge cases (`python3 tests/test_tm_agent.py --rounds 3`)
- `docs/tm-agent-architecture-review.md` — Architecture review with 6 identified issues and prioritized recommendations

### Changed
- `.claude/commands/team.md` — Added missing `task block`, `inbox`, `create` flags documentation; fixed `task review` signature

## [0.60.0] - 2026-02-21

### Added
- Tab context menu with rename, close, unread, and workspace actions ([#225](https://github.com/manaflow-ai/term-mesh/pull/225))
- Cmd+Shift+T reopens closed browser panels ([#253](https://github.com/manaflow-ai/term-mesh/pull/253))
- Vertical sidebar branch layout setting showing git branch and directory per pane
- JavaScript alert/confirm/prompt dialogs in browser panel ([#237](https://github.com/manaflow-ai/term-mesh/pull/237))
- File drag-and-drop and file input in browser panel ([#214](https://github.com/manaflow-ai/term-mesh/pull/214))
- tmux-compatible command set with matrix tests ([#221](https://github.com/manaflow-ai/term-mesh/pull/221))
- Pane resize divider control via CLI ([#223](https://github.com/manaflow-ai/term-mesh/pull/223))
- Production read-screen capture APIs ([#219](https://github.com/manaflow-ai/term-mesh/pull/219))
- Notification rings on terminal panes ([#132](https://github.com/manaflow-ai/term-mesh/pull/132))
- Claude Code integration enabled by default ([#247](https://github.com/manaflow-ai/term-mesh/pull/247))
- HTTP host allowlist for embedded browser with save and proceed flow ([#206](https://github.com/manaflow-ai/term-mesh/pull/206), [#203](https://github.com/manaflow-ai/term-mesh/pull/203))
- Setting to disable workspace auto-reorder on notification ([#215](https://github.com/manaflow-ai/term-mesh/issues/205))
- Browser panel mouse back/forward buttons and middle-click close ([#139](https://github.com/manaflow-ai/term-mesh/pull/139))
- Browser DevTools shortcut wiring and persistence ([#117](https://github.com/manaflow-ai/term-mesh/pull/117))
- CJK IME input support for Korean, Chinese, and Japanese ([#125](https://github.com/manaflow-ai/term-mesh/pull/125))
- `--help` flag on CLI subcommands ([#128](https://github.com/manaflow-ai/term-mesh/pull/128))
- `--command` flag for `new-workspace` CLI command ([#121](https://github.com/manaflow-ai/term-mesh/pull/121))
- `rename-tab` socket command ([#260](https://github.com/manaflow-ai/term-mesh/pull/260))
- Remap-aware bonsplit tooltips and browser split shortcuts ([#200](https://github.com/manaflow-ai/term-mesh/pull/200))

### Fixed
- IME preedit anchor sizing ([#266](https://github.com/manaflow-ai/term-mesh/pull/266))
- Cmd+Shift+T focus against deferred stale callbacks ([#267](https://github.com/manaflow-ai/term-mesh/pull/267))
- Unknown Bonsplit tab context actions causing crash ([#264](https://github.com/manaflow-ai/term-mesh/pull/264))
- Socket CLI commands stealing macOS app focus ([#260](https://github.com/manaflow-ai/term-mesh/pull/260))
- CLI unix socket lag from main-thread blocking ([#259](https://github.com/manaflow-ai/term-mesh/pull/259))
- Main-thread notification cascade causing hangs ([#232](https://github.com/manaflow-ai/term-mesh/pull/232))
- Favicon out-of-sync during back/forward navigation ([#233](https://github.com/manaflow-ai/term-mesh/pull/233))
- Stale sidebar git branch after closing a split
- Browser download UX and crash path ([#235](https://github.com/manaflow-ai/term-mesh/pull/235))
- Browser reopen focus across workspace switches ([#257](https://github.com/manaflow-ai/term-mesh/pull/257))
- Mark Tab as Unread no-op on focused tab ([#249](https://github.com/manaflow-ai/term-mesh/pull/249))
- Split dividers disappearing in tiny panes ([#250](https://github.com/manaflow-ai/term-mesh/pull/250))
- Flaky browser download activity accounting ([#246](https://github.com/manaflow-ai/term-mesh/pull/246))
- Drag overlay routing and terminal overlay regressions ([#218](https://github.com/manaflow-ai/term-mesh/pull/218))
- Initial bonsplit split animation flicker
- Window top inset on new window creation ([#224](https://github.com/manaflow-ai/term-mesh/pull/224))
- Cmd+Enter being routed as browser reload ([#213](https://github.com/manaflow-ai/term-mesh/pull/213))
- Child-exit close for last-terminal workspaces ([#254](https://github.com/manaflow-ai/term-mesh/pull/254))
- Sidebar resizer hitbox and cursor across portals ([#255](https://github.com/manaflow-ai/term-mesh/pull/255))
- Workspace-scoped tab action resolution
- IDN host allowlist normalization
- `setup.sh` cache rebuild and stale lock timeout ([#217](https://github.com/manaflow-ai/term-mesh/pull/217))
- Inconsistent Tab/Workspace terminology in settings and menus ([#187](https://github.com/manaflow-ai/term-mesh/pull/187))

### Changed
- CLI workspace commands now run off the main thread for better responsiveness ([#270](https://github.com/manaflow-ai/term-mesh/pull/270))
- Remove border below titlebar ([#242](https://github.com/manaflow-ai/term-mesh/pull/242))
- Slimmer browser omnibar with button hover/press states ([#271](https://github.com/manaflow-ai/term-mesh/pull/271))
- Browser under-page background refreshes on theme updates ([#272](https://github.com/manaflow-ai/term-mesh/pull/272))
- Command shortcut hints scoped to active window ([#226](https://github.com/manaflow-ai/term-mesh/pull/226))
- Nightly and release assets are now immutable (no accidental overwrite) ([#268](https://github.com/manaflow-ai/term-mesh/pull/268), [#269](https://github.com/manaflow-ai/term-mesh/pull/269))

## [0.59.0] - 2026-02-19

### Fixed
- Fix panel resize hitbox being too narrow and stale portal frame after panel resize

## [0.58.0] - 2026-02-19

### Fixed
- Fix split blackout race condition and focus handoff when creating or closing splits

## [0.57.0] - 2026-02-19

### Added
- Terminal panes now show an animated drop overlay when dragging tabs

### Fixed
- Fix blue hover not showing when dragging tabs onto terminal panes
- Fix stale drag overlay blocking clicks after tab drag ends

## [0.56.0] - 2026-02-19

_No user-facing changes._

## [0.55.0] - 2026-02-19

### Changed
- Move port scanning from shell to app-side with batching for faster startup

### Fixed
- Fix visual stretch when closing split panes
- Fix omnibar Cmd+L focus races

## [0.54.0] - 2026-02-18

### Fixed
- Fix browser omnibar Cmd+L causing 100% CPU from infinite focus loop

## [0.53.0] - 2026-02-18

### Changed
- CLI commands are now workspace-relative: commands use `TERMMESH_WORKSPACE_ID` environment variable so background agents target their own workspace instead of the user's focused workspace
- Remove all index-based CLI APIs in favor of short ID refs (`surface:1`, `pane:2`, `workspace:3`)
- CLI `send` and `send-key` support `--workspace` and `--surface` flags for explicit targeting
- CLI escape sequences (`\n`, `\r`, `\t`) in `send` payloads are now handled correctly
- `--id-format` flag is respected in text output for all list commands

### Fixed
- Fix background agents sending input to the wrong workspace
- Fix `close-surface` rejecting cross-workspace surface refs
- Fix malformed surface/pane/workspace/window handles passing through without error
- Fix `--window` flag being overridden by `TERMMESH_WORKSPACE_ID` environment variable

## [0.52.0] - 2026-02-18

### Changed
- Faster workspace switching with reduced rendering churn

### Fixed
- Fix Finder file drop not reaching portal-hosted terminals
- Fix unfocused pane dimming not showing for portal-hosted terminals
- Fix terminal hit-testing and visual glitches during workspace teardown

## [0.51.0] - 2026-02-18

### Fixed
- Fix menubar and right-click lag on M1 Macs in release builds
- Fix browser panel opening new tabs on link click

## [0.50.0] - 2026-02-18

### Fixed
- Fix crashes and fatal error when dropping files from Finder
- Fix zsh git branch display not refreshing after changing directories
- Fix menubar and right-click lag on M1 Macs

## [0.49.0] - 2026-02-18

### Fixed
- Fix crash (stack overflow) when clicking after a Finder file drag
- Fix titlebar folder icon briefly enlarging on workspace switch

## [0.48.0] - 2026-02-18

### Fixed
- Fix right-click context menu lag in notarized builds by adding missing hardened runtime entitlements
- Fix claude shim conflicting with `--resume`, `--continue`, and `--session-id` flags

## [0.47.0] - 2026-02-18

### Fixed
- Fix sidebar tab drag-and-drop reordering not working

## [0.46.0] - 2026-02-18

### Fixed
- Fix broken mouse click forwarding in terminal views

## [0.45.0] - 2026-02-18

### Changed
- Rebuild with Xcode 26.2 and macOS 26.2 SDK

## [0.44.0] - 2026-02-18

### Fixed
- Crash caused by infinite recursion when clicking in terminal (FileDropOverlayView mouse event forwarding)

## [0.38.1] - 2026-02-18

### Fixed
- Right-click and menubar lag in production builds (rebuilt with macOS 26.2 SDK)

## [0.38.0] - 2026-02-18

### Added
- Double-clicking the sidebar title-bar area now zooms/maximizes the window

### Fixed
- Browser omnibar `Cmd+L` now reliably refreshes/selects-all and supports immediate typing without stale inline text
- Omnibar inline completion no longer replaces typed prefixes with mismatched suggestion text

## [0.37.0] - 2026-02-17

### Added
- "+" button on the tab bar for quickly creating new terminal or browser tabs

## [0.36.0] - 2026-02-17

### Fixed
- App hang when omnibar safety timeout failed to fire (blocked main thread)
- Tab drag/drop not working when multiple workspaces exist
- Clicking in browser WebView not focusing the browser tab

## [0.35.0] - 2026-02-17

### Fixed
- App hang when clicking browser omnibar (NSTextView tracking loop spinning forever)
- White flash when creating new browser panels
- Tab drag/drop broken when dragging over WebView panes
- Stale drag timeout cancelling new drags of the same tab
- 88% idle CPU from infinite makeFirstResponder loop
- Terminal keys (arrows, Ctrl+N/P) swallowed after opening browser
- Cmd+N swallowed by browser omnibar navigation
- Split focus stolen by re-entrant becomeFirstResponder during reparenting

## [0.34.0] - 2026-02-16

### Fixed
- Browser not loading localhost URLs correctly

## [0.33.0] - 2026-02-16

### Fixed
- Menubar and general UI lag in production builds
- Sidebar tabs getting extra left padding when update pill is visible
- Memory leak when middle-clicking to close tabs

## [0.32.0] - 2026-02-16

### Added
- Sidebar metadata: git branch, listening ports, log entries, progress bars, and status pills

### Fixed
- localhost and 127.0.0.1 URLs not resolving correctly in the browser panel

### Changed
- `browser open` now targets the caller's workspace by default via TERMMESH_WORKSPACE_ID

## [0.31.0] - 2026-02-15

### Added
- Arrow key navigation in browser omnibar suggestions
- Browser zoom shortcuts (Cmd+/-, Cmd+0 to reset)
- "Install Update and Relaunch" menu item when an update is available

### Changed
- Open browser shortcut remapped from Cmd+Shift+B to Cmd+Shift+L
- Flash focused panel shortcut remapped from Cmd+Shift+L to Cmd+Shift+H
- Update pill now shows only in the sidebar footer

### Fixed
- Omnibar inline completion showing partial domain (e.g. "news." instead of "news.ycombinator.com")

## [0.30.0] - 2026-02-15

### Fixed
- Update pill not appearing when sidebar is visible in Release builds

## [0.29.0] - 2026-02-15

### Added
- Cmd+click on links in the browser opens them in a new tab
- Right-click context menu shows "Open Link in New Tab" instead of "Open in New Window"
- Third-party licenses bundled in app with Licenses button in About window
- Update availability pill now visible in Release builds

### Changed
- Cmd+[/] now triggers browser back/forward when a browser panel is focused (no-op on terminal)
- Reload configuration shortcut changed to Cmd+Shift+,
- Improved browser omnibar suggestions and focus behavior

## [0.28.2] - 2026-02-14

### Fixed
- Sparkle updates from `0.27.0` could fail to detect newer releases because release build numbers were behind the latest published appcast build number
- Release GitHub Action failed on repeat runs when `SUPublicEDKey` / `SUFeedURL` already existed in `Info.plist`

## [0.28.1] - 2026-02-14

### Fixed
- Release build failure caused by debug-only helper symbols referenced in non-debug code paths

## [0.28.0] - 2026-02-14

### Added
- Optional nightly update channel in Settings (`Receive Nightly Builds`)
- Automated nightly build and publish workflow for `main` when new commits are available

### Changed
- Settings and About windows now use the updated transparent titlebar styling and aligned controls
- Repository license changed to GNU AGPLv3

### Fixed
- Terminal panes freezing after repeated split churn
- Finder service directory resolution now normalizes paths consistently

## [0.27.0] - 2026-02-11

### Fixed
- Muted traffic lights and toolbar items on macOS 14 (Sonoma) caused by `clipsToBounds` default change
- Toolbar buttons (sidebar, notifications, new tab) disappearing after toggling sidebar with Cmd+B
- Update check pill not appearing in titlebar on macOS 14 (Sonoma)

## [0.26.0] - 2026-02-11

### Fixed
- Muted traffic lights and toolbar items in focused window caused by background blur in themeFrame
- Sidebar showing two different textures near the titlebar on older macOS versions

## [0.25.0] - 2026-02-11

### Fixed
- Blank terminal on macOS 26 (Tahoe) — two additional code paths were still clearing the window background, bypassing the initial fix
- Blank terminal on macOS 15 caused by background blur view covering terminal content

## [0.24.0] - 2026-02-09

### Changed
- Update bundle identifier to `com.termmesh.app` for consistency

## [0.23.0] - 2026-02-09

### Changed
- Rename app to term-mesh — new app name, socket paths, Homebrew tap, and CLI binary name (bundle ID remains `com.termmesh.app` for Sparkle update continuity)
- Sidebar now shows tab status as text instead of colored dots, with instant git HEAD change detection

### Fixed
- CLI `set-status` command not properly quoting values or routing `--tab` flag

## [0.22.0] - 2026-02-09

### Fixed
- Xcode and system environment variables (e.g. DYLD, LANGUAGE) leaking into terminal sessions

## [0.21.0] - 2026-02-09

### Fixed
- Zsh autosuggestions not working with shared history across terminal panes

## [0.17.3] - 2025-02-05

### Fixed
- Auto-update not working (Sparkle EdDSA signing was silently failing due to SUPublicEDKey missing from Info.plist)

## [0.17.1] - 2025-02-05

### Fixed
- Auto-update not working (Sparkle public key was missing from release builds)

## [0.17.0] - 2025-02-05

### Fixed
- Traffic lights (close/minimize/zoom) not showing on macOS 13-15
- Titlebar content overlapping traffic lights and toolbar buttons when sidebar is hidden

## [0.16.0] - 2025-02-04

### Added
- Sidebar blur effect with withinWindow blending for a polished look
- `--panel` flag for `new-split` command to control split pane placement

## [0.15.0] - 2025-01-30

### Fixed
- Typing lag caused by redundant render loop

## [0.14.0] - 2025-01-30

### Added
- Setup script for initializing submodules and building dependencies
- Contributing guide for new contributors

### Fixed
- Terminal focus when scrolling with mouse/trackpad

### Changed
- Reload scripts are more robust with better error handling

## [0.13.0] - 2025-01-29

### Added
- Customizable keyboard shortcuts via Settings

### Fixed
- Find panel focus and search alignment with Ghostty behavior

### Changed
- Sentry environment now distinguishes between production and dev builds

## [0.12.0] - 2025-01-29

### Fixed
- Handle display scale changes when moving between monitors

### Changed
- Fix SwiftPM cache handling for release builds

## [0.11.0] - 2025-01-29

### Added
- Notifications documentation for AI agent integrations

### Changed
- App and tooling updates

## [0.10.0] - 2025-01-29

### Added
- Sentry SDK for crash reporting
- Documentation site with Fumadocs
- Homebrew installation support (`brew install --cask term-mesh`)
- Auto-update Homebrew cask on release

### Fixed
- High CPU usage from notification system
- Release workflow SwiftPM cache issues

### Changed
- New tabs now insert after current tab and inherit working directory

## [0.9.0] - 2025-01-29

### Changed
- Normalized window controls appearance
- Added confirmation panel when closing windows with active processes

## [0.8.0] - 2025-01-29

### Fixed
- Socket key input handling
- OSC 777 notification sequence support

### Changed
- Customized About window
- Restricted titlebar accessories for cleaner appearance

## [0.7.0] - 2025-01-29

### Fixed
- Environment variable and terminfo packaging issues
- XDG defaults handling

## [0.6.0] - 2025-01-28

### Fixed
- Terminfo packaging for proper terminal compatibility

## [0.5.0] - 2025-01-28

### Added
- Sparkle updater cache handling
- Ghostty fork documentation

## [0.4.0] - 2025-01-28

### Added
- term-mesh CLI with socket control modes
- NSPopover-based notifications

### Fixed
- Notarization and codesigning for embedded CLI
- Release workflow reliability

### Changed
- Refined titlebar controls and variants
- Clear notifications on window close

## [0.3.0] - 2025-01-28

### Added
- Debug scrollback tab with smooth scroll wheel
- Mock update feed UI tests
- Dev build branding and reload scripts

### Fixed
- Notification focus handling and indicators
- Tab focus for key input
- Update UI error details and pill visibility

### Changed
- Renamed app to term-mesh
- Improved CI UI test stability

## [0.1.0] - 2025-01-28

### Added
- Sparkle auto-update flow
- Titlebar update UI indicator

## [0.0.x] - 2025-01-28

Initial releases with core terminal functionality:
- GPU-accelerated terminal rendering via Ghostty
- Tab management with native macOS UI
- Split pane support
- Keyboard shortcuts
- Socket API for automation
