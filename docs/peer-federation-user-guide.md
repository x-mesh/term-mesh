# Peer Federation — User Guide

Last updated: 2026-12-10

Peer federation lets one term-mesh.app instance ("client") attach to
another instance ("host") and keep working in the host's panes as if
they were local. The original goal was *"Mac mini의 term-mesh pane을
맥북의 term-mesh로 이어간다"* — desktop-to-laptop pane handoff —
which the current implementation supports end-to-end, plus quite a
bit more.

This document is the practical primer. For protocol-level details
see `peer-federation-protocol.md`; for phase-by-phase status see
`peer-federation-impl-status.md`; for the original design charter
see `peer-federation.md`.

---

## What you can do today

1. **Mirror a host pane in a Ghostty window.** Pick any pane the
   host exposes, get a real Ghostty terminal back on the client that
   renders the host's PTY stream and forwards your keystrokes.
2. **Mirror a whole workspace with the host's split layout.** A
   single window on the client reproduces the host's bonsplit tree
   (NSSplitView), one Ghostty surface per leaf, with live PTY
   streams in every pane.
3. **Drive the host from inside the client.**
   - **Cmd+D / Cmd+Shift+D** — split the focused pane horizontally /
     vertically. The host runs the split via bonsplit; the new pane
     appears in both windows.
   - **Cmd+W** — close the focused pane on the host.
   - **Cmd+T** — create a new terminal tab inside the focused pane's
     bonsplit pane. The new tab becomes selected so the relay swaps
     to a fresh shell.
   - **Drag the divider** between two panes — the host's matching
     divider follows.
   - **Click a pane** — the host's bonsplit moves keyboard focus to
     the same pane, but does not yank the client's window forward.
4. **Track activity at a glance.**
   - Host panes that are currently being relayed have a teal ring
     drawn around them (reference-counted across multiple clients).
   - The host's status-bar icon grows a small blue dot whenever the
     local peer server is listening; tooltip says "Peer server: on".
5. **Reach the host across the network.**
   - SSH transport tunnels the host's Unix socket through `ssh -L`,
     so any machine you can SSH into can act as a host.
   - Bonjour LAN discovery advertises hosts on the same network so
     the client's connect dialog autofills the SSH target without
     typing aliases.
   - Recent hosts (most-recent-first) are remembered in the connect
     dialog so reconnecting is one keystroke.
6. **Resume a daemon-hosted Project from another Mac.** A remote
   `term-meshd` persists the Project's exact leader/member surface
   manifest. Quit the creating app, connect to the same host from this
   or another Mac, then select the Project in the sidebar to attach those
   live surfaces. Closing a viewer only detaches it; only the owner may
   delete the Project and its remote resources.

7. **Send a mesh message to a team agent.** Use the team address book to
   find a recipient. Send from the CLI or from mobile Chat.

---

## Setting up a host

The peer server is opt-in. Three ways to enable it:

1. **Settings → Peer Federation → Enable peer server.** Toggling on
   immediately starts the server. Toggle "Auto-start at app launch"
   if you want it up automatically every time the app starts.
2. **Status-bar menu → Start Peer Server…** for a one-shot session.
3. **Environment variable** (useful for integration tests):
   `TERMMESH_PEER_SERVER_PATH=/tmp/termmesh-app-peer.sock` (the
   legacy `TERMMESH_DEBUG_PEER_SERVER_PATH` still works).

When the server is up:
- It binds the local Unix socket from Settings (default
  `/tmp/termmesh-app-peer.sock`).
- It publishes a Bonjour service named after Settings → "Display
  name" (defaults to the Mac's hostname). The TXT record carries
  the socket path.
- The status-bar icon grows the blue activity dot.
- Any other term-mesh.app on the LAN can find this host in its
  connect dialog without manual configuration.

---

## Connecting from a client

Status-bar menu → **"Connect to Peer Workspace via Ghostty Relay (SSH)…"**.
The dialog offers three ways to fill the SSH target / remote socket
fields:

1. **Recent** picker — last successful connections, most recent
   first. The dialog also pre-fills the fields with the most recent
   one, so re-connect is a single keystroke.
2. **Discovered on LAN** picker — Bonjour-advertised hosts found on
   the network. Selecting one fills the SSH target with the
   advertised hostname and the remote socket from the TXT record.
3. **Manual** — type any SSH target (`user@host`, ssh-config alias,
   `localhost` for self-loop testing) and remote socket path.

Connect runs `ssh -N -T -L <local>:<remote> <target>` in the
background and waits for the local forwarded socket to appear.
Then the workspace picker pops (skipped when the host has only one
workspace), and the relay window opens with the host's split
layout.

Connection state mirroring:
- The relay window's title prefixes with "Peer Workspace · ".
- Each pane the client attaches lights up the teal ring on the
  host side; closing the relay window or detaching takes the ring
  off after the last attach drops.

---

## Remote panes in a local workspace

A remote pane (relay pane) shows a host shell or a host agent in one of
your own workspaces, next to local panes. The **Remote Work** list in the
sidebar shows each remote pane of the workspace.
To hide or show this list, select **View > Toggle Remote Work List**.

The app writes the host output of a relay pane directly into the pane. No
relay helper process and no second PTY are in the path. A new daemon-owned
pane also works this way when the daemon is running and not in an update.
Restored daemon-owned panes, adopted panes and the separate relay windows
still use the relay helper. A host agent pane shows agent events, not a
terminal, and uses neither. To use the relay helper for all relay panes,
start the app with `TERMMESH_PEER_RELAY_MANUAL_IO=0`.

If the daemon does not start the shell of a new pane within 3 seconds, the
app runs the shell itself. The pane keeps its id when the daemon was not
running or was in an update. If the daemon was running but refused the
shell, did not answer, or could not be reached, a new pane replaces the
waiting pane in the same tab, and the pane id changes. The app sends the
keys that you typed in the waiting pane to the new pane, in the order that
you typed them. A key that you type at the moment of the change can be lost,
or it can arrive after a key that you type in the new pane.

For daemon-owned panes with Ghostty VT, only `OSC 12;?` and single-index
`OSC 4;n;?` report the remote host's colors. Multi-index `OSC 4` and
`OSC 10/11` keep their existing behavior.

### Open a relay pane from an SSH session

When you use `ssh` in a local pane to log in to a host that is in your host
list, a banner shows on top of that pane:

> `<host> is a registered host. A relay pane opens a new shell there, and it
> keeps running after you disconnect.`

- **Open Relay Pane** starts a new shell on the host and opens it as a relay
  pane next to the SSH pane. It does not attach to a shell that already runs
  on the host. The SSH pane stays open.
- **Dismiss** removes the banner.

The banner also shows when you use an `ssh` config alias, if the alias
resolves to a host in your host list.

### Move or open a pane from Cmd+P

In the Cmd+P switcher, press ⌥↵ on a pane row to put that pane in the
current workspace. The footer tells you what ⌥↵ does for the selected row:

| Selected row | Footer | Result |
|---|---|---|
| A local pane in a different workspace | `⌥↵ Move here` | The pane moves to the current workspace. |
| A relay pane, or a pane of a connected host that you do not mirror | `⌥↵ Open here too` | A second view of the same remote shell opens. The first view stays. |
| Any other row | No ⌥↵ hint | ⌥↵ does nothing. |

The footer shows no ⌥↵ hint when the current workspace is a mirror
workspace.

### Two views of one shell

When two views show the same remote shell (for example, after
`⌥↵ Open here too` or **Link to Workspace**), you can type in each view.
The host sends the keys of both views to the same shell, as tmux does for
two clients of one session. No view is read-only, and no view must take
control first.

### Link a remote agent pane

To show a remote pane in a different workspace, open the row menu in
**Remote Work** and select **Link to Workspace**. This also works for a
remote agent pane. The linked view is a second view of the same agent. When
you close the linked view, the agent continues to run.

**Remote Work** shows agent rows with a sparkle icon. Agent rows do not show
**Keep Alive** or **Terminate Remote Pane**, because the host controls the
agent process.

A remote agent pane tab shows its host after the name, as a terminal relay
pane tab does: `<name> ⌁ <host>`.

### When the remote shell ends

When the shell of a relay pane ends on the host, the pane stays open with
its last output. A banner on the pane tells you how the shell ended:

| Banner | Meaning |
|---|---|
| `Remote shell exited (exit code N)` | The shell exited with code N. |
| `Remote shell ended by signal N` | A signal N stopped the shell. |
| `Remote shell exited` | The shell exited. The host does not know the exit code. |

A Mac app host always shows `Remote shell exited` with no code. On macOS,
Ghostty starts each shell through `/usr/bin/login`, and `login` exits with 0
for each shell, so the real code is not available. A `term-meshd` host
reports the real code.

The banner has only **Close Pane**. It has no **Reconnect** button, because
the shell does not come back. The dot of the pane in **Remote Work** becomes
gray.

This is different from the disconnect banner (`Remote pane disconnected —
…`). The disconnect banner shows when the connection to the host stops, and
the shell can continue to run.

A mirror workspace does not show this banner. It follows the layout of the
host. A daemon pane closes when its shell ends.

### Let the host end idle shells

A host keeps a declared shell, and a shell that this app opened, until the
shell exits. This is also true when no viewer is attached.

There is one exception. If the client that opens the shell, or another
client that is connected to the host at that time, does not support
`workspace.durable.v1`, the shell is temporary. The host ends a temporary
shell 60 seconds after its last viewer detaches. It keeps the shell if a
viewer attaches again in those 60 seconds, if a project refers to the shell,
or if the shell is the last pane of its workspace.

If you want the host to end idle shells, set this key in
`~/.term-mesh/gc.json` on the host:

```json
{ "reclaim_idle_shells": true }
```

The daemon then ends a shell when nobody is attached and nothing used the
shell for 7 days. It checks at its start and every 6 hours, and it reads the
key at each check. It does not end an agent surface, a declared shell, or a
shell that runs a foreground program. For all the rules, see
[Disk reclamation](disk-reclamation.md).

### When a pane cannot attach again after a restart

When the app starts again, it tries to attach each saved relay pane to its
host shell. If the attach fails, the pane shows the cause in its first line:

| First line | Cause |
|---|---|
| `The host refused the SSH login.` | The SSH login failed (for example, `Permission denied`). |
| `The host's SSH identity changed. Another machine may answer at this address.` | SSH host key verification failed. |
| `Could not reach the host.` | DNS, network, or connection failure, or an error the app cannot identify. |
| `The host's background service is not the run this pane was saved from: it restarted, or another machine answers at this address. This shell is gone.` | The host instance ID is different from the saved one. |
| `This shell is no longer running on the host.` | The host does not have the saved shell. |

The next line shows the original error. If an SSH host is not in your host
list now, the pane also shows `This host is no longer in the host list.`

A host older than 0.311.0 does not send a host instance ID. The app then
attaches by the surface ID only, and it writes a line about this in the
remote work log, because the shell can be a different shell with the same
ID.

---

## Send mesh messages

Use mesh to send text to a team agent, a Project agent, or an approved
published session.

### Find a recipient

Select your team with `--team`. To list recipients from the app, use
`recipients --app`. To list recipients from the local daemon, use
`recipients`. To find recipients in a published Project, use
`recipients --project PROJECT_ID`.

```bash
tm-agent --team review recipients --app
tm-agent --team review recipients
tm-agent recipients --project PROJECT_ID
```

Use `agent_name` or `agent_id` to identify a recipient. For a remote
recipient, use the `host_key` or the exact display name in `host`. Use
`local` for a recipient with a null `host_key`. Check `can_receive`
and `unavailable_reason`. For `query_owning_host`, the owner checks the recipient when you send.

### Scope of mesh sends

Use mesh only for a team that a remote host owns. The recipient host
accepts a mesh message only for a team in its own team list. A managed
agent on a remote host cannot send a mesh message: it has no local
control connection.

Do not use mesh between a leader and the agents it runs on another Mac.
Use the team path for leader-to-agent work: `tm-agent send` and
`tm-agent delegate`. The agent returns its result with `tm-agent reply`.
The reply goes back through the route that the leader app gave the
agent. The app accepts that report only for the agent's own team and
its own name.

### Send from the CLI

Connect to the remote host before you send. Use a qualified address in
the form `HOST/AGENT`. Both term-mesh builds must support mesh sends.

```bash
tm-agent --team review send 'studio/reviewer' 'Review this patch.'
tm-agent --team review send --mesh-name reviewer 'Review this patch.'
tm-agent --team review send --request-id 44dcecc3-db10-43b1-aef4-3145d61c293d 'studio/reviewer' 'Review this patch.'
```

Use `--mesh-name` to search for a name across hosts. If the name has
more than one match, the CLI lists the candidates and reports an error.
Select a host by its key to resolve an ambiguous display name. Use
`--mesh AGENT_ID` for an exact ID. Use `--request-id` with a UUID to
match your mesh request to its receipt.

A GUI peer can receive mesh messages for its own team agents. If the app
routes team work to a session owner, the CLI sends to that owner.
Use the team address book for the host that holds the agent.

### Let the recipient answer once

A mesh send from a team leader or a team agent can let the recipient
answer one time. Both hosts must support mesh answers
(`team.mesh_reply.v1`). The answer goes only to the leader or agent that
sent the message. A leader gets the answer on its request board.

The recipient can answer for 15 minutes. To change this time, use
`--reply-ttl SECONDS` with a value from 1 to 3600. To send without an
answer, use `--no-reply`. The receipt shows `reply_offered: true` when
the recipient can answer.

```bash
tm-agent --team review send --reply-ttl 3600 'studio/reviewer' 'Review this patch.'
tm-agent --team review send --no-reply 'studio/reviewer' 'For your information.'
```

The recipient host sends the answer on its own route to your host. For
this reason, the recipient host must have your host registered. It must
also have connected to your host at least one time, because it finds the
route by the host key that it saw on that connection. If the recipient
host never connected to your host, the first message has no answer
command. A Linux daemon host has no registered hosts, so its agents
cannot answer.

### Send from mobile Chat

Set up access as described in the
[mobile remote-control guide](mobile-remote-control.md). Expose a
managed agent pane with `tm-agent remote on --agent reviewer`.
Select that agent in mobile Chat. Check the recipient host before you
send. If a send fails, the page keeps your draft. The draft stays after
you reload the page. The browser deletes it when you close the tab.

### Read the result

| State | Meaning |
|---|---|
| `submitted` | The recipient host wrote the message to the managed input of the agent. |
| `failed` | The route refused the request or could not confirm its outcome. Read the failure reason. |

`submitted` is the full guarantee. It does not tell you that the agent
started a turn for the message. To get an answer, ask for a reply in
the message and wait for that reply.

For a published session, request `team.recipients` with `scope` set to
`published` on the peer connection. Use the public recipient ID and host
key in `team.mesh.send`. Set `scope` to `published`. Omit `team_name`.

The recipient host puts a header before each published message. The
header tells the receiving session that a session on another host sent
the message and that its user did not type it. It shows the sender
host's verified key fingerprint and the request ID. The sending host
cannot set a name or an agent ID in the header. The message body follows
between two lines that contain a boundary the recipient host chooses for
each message. Text in the body that copies the header is part of the
body. The header does not change what the receiving session is permitted
to do.

If the session has an active turn, the host refuses the message with
`recipient_busy`. A successful write to managed input returns `submitted`.

Match the receipt to the send with its request ID. Mesh makes one
send attempt. Check the recipient
before you send again after a timeout. The first message can still
arrive. An automatic retry can send a second copy.

---

## Architecture (one paragraph)

The host runs either a Swift `PeerServer` actor or the Rust `term-meshd`
peer server on a Unix socket and
exposes its panes via `GhosttyPaneSurfaceProvider`, which wraps
`tabManager.tabs[*].bonsplitController.treeSnapshot()` and the
underlying `TerminalSurface` PTY callbacks. A length-prefixed
protobuf protocol (`peer/v1/peer.proto`) carries handshake,
surface listing, attach, and PtyData / Input / Resize frames. The
client's `PeerSession` opens the socket via either a direct
`UnixSocketTransport` or an `ssh -L`-tunneled local socket, lists
workspaces, and asks the host to attach the leaves it cares
about. Each leaf gets its own `PeerRelaySession` driving a
`term-mesh-peer-relay` binary that Ghostty hosts as the surface's
"shell"; the binary forwards stdin keystrokes and stdout PtyData
through a small framed protocol on a per-window Unix socket.
Layout updates push back via `WorkspaceLayoutChanged` so the
client's NSSplitView tree patches itself in place when the host's
bonsplit changes (Phase W'). Control commands — split, close,
focus, divider drag, new tab — flow back to the host on the same
session as `WorkspaceControl` envelopes (Phase D-6 / D-7).
Daemon-hosted Projects also persist a project-to-surface manifest, so
their discovery and exact leader/member attachment do not depend on the
creating app remaining open.

Useful entry points if you want to read the code:
- `proto/peer/v1/peer.proto` — wire schema (Swift + Rust bindings
  regenerated by `./scripts/gen-swift-proto.sh` and `cargo build`).
- `swift/PeerProto/Sources/PeerProto/` — `PeerSession` (client),
  `PeerServer` (host), `UnixSocketTransport`, framing helpers.
- `Sources/PeerRelaySession.swift` — bridges PeerSession to the
  relay binary's framed Unix socket.
- `Sources/PeerRelayWorkspaceWindowController.swift` — NSWindow +
  NSSplitView tree, key/click monitors, control dispatch.
- `Sources/GhosttyPaneSurfaceProvider.swift` — host-side bridge from
  bonsplit / TerminalPanel into the protocol.
- `Sources/PeerServerHost.swift` — server lifecycle, Bonjour
  publisher, layout-change bridge.
- `Sources/PeerSSHTunnel.swift` — `ssh -L` subprocess manager.
- `Sources/PeerBonjour.swift` — NetService publisher / browser.
- `daemon/term-mesh-peer-relay/src/main.rs` — Rust shim Ghostty
  spawns as the surface "shell".

---

## Build / distribution

The CI workflow `.github/workflows/ghostty-prebuild.yml` builds
GhosttyKit.xcframework on every push that touches the ghostty
submodule and uploads it as a `ghostty-prebuilt-<sha>` release
artifact. `scripts/setup.sh` falls back to fetching that artifact
on cache miss before attempting a local zig build, so contributors
on machines where zig 0.15.2 is incompatible with the host SDK
(notably macOS 26) can still set up a working tree.

Override knobs:
- `TERMMESH_GHOSTTY_PREBUILT_REPO` — point setup.sh at a different
  fork's release feed.
- `TERMMESH_GHOSTTY_NO_PREBUILT=1` — force a local zig build, even
  when the prebuild is available (useful while iterating on
  ghostty itself).

---

## Known limitations

- **Snapshot styling** — the initial-attach snapshot only carries
  plain text, no colors or cursor position; full-screen TUIs (vim,
  less, htop) show the right text but lose styling until they
  redraw. Settings → Peer Federation → "Force TUI redraw on
  attach" injects Ctrl-L on every attach to fix this at the cost
  of a visible redraw on the host's local viewer too. Off by
  default.
- **Scrollback on attach** — a new attach, for example after an app
  restart, clears the local scrollback of the pane. If the host is a
  `term-meshd` daemon, scroll up past the top of the local scrollback
  to see older rows from the daemon, one page for each wheel step.
  The daemon keeps 10,000 rows for each surface. To change this
  limit, set `TERMMESH_PEER_SCROLLBACK_ROWS` (0 to 10,000) in the
  daemon environment before the surface starts. An app host sends
  older rows only after it resends the screen because its output queue
  filled. These rows come from the scrollback of the host pane.
- **Authentication** — anything that can reach the host's Unix
  socket (or SSH into the host) can attach. Production deployment
  needs a pairing / token step.
- **Sidebar entry** — recent hosts live inside the connect dialog
  only; there's no native "Connections" panel listing live relay
  windows / quick-disconnect actions yet.
- **Native TCP transport** — SSH is the only off-host wire today.
  LAN clients could in principle skip SSH once auth lands.

---

## Phase journey

End-to-end the feature landed in roughly these phases (see
`peer-federation-impl-status.md` for the granular checklist):

| Phase | Outcome |
|-------|---------|
| A | Wire protocol + transport library (`PeerProto` Swift package). |
| B | term-meshd Rust peer server, term-mesh-peer-relay shim. |
| C-1 / C-2 | Swift `PeerSession`, debug console window. |
| C-3 | Swift peer server inside term-mesh.app (`PeerServer`, `GhosttyPaneSurfaceProvider`). |
| C-4 | Single-pane Ghostty relay window (real surface renders host PTY stream). |
| C-4 polish | Surface picker, peer-attached teal ring, viewport snapshot, key-event routing fixes (Enter, Ctrl-C, Tab, arrows, ICRNL relay-stdin). |
| W | Layout-preserving workspace relay — recursive WorkspaceLayout proto + NSSplitView reconstruction. |
| W' | Live workspace layout sync — host bonsplit changes push to clients. |
| D-1 / D-2A | Drop `#if DEBUG` guards, rename `PeerDebug*` → `Peer*`. |
| D-2B / D-2C / D-2D | Settings pane, recent-hosts picker, status-bar activity dot. |
| D-3a | Bonjour LAN discovery (publisher + browser). |
| D-4 | SSH transport via `ssh -L` tunnel. |
| D-5 | CI prebuilt GhosttyKit.xcframework + setup.sh fallback. |
| D-6 | Workspace control plane: split / close from relay. |
| D-7a / b / c | Divider drag sync, focus sync, Cmd+T new tab. |
