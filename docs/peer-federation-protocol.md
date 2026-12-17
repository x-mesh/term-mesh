# Peer Federation Protocol Spec

Last updated: August 10, 2026
Status: Draft (Phase 1) — companion to `peer-federation.md`

This document specifies the wire protocol for term-mesh peer attach. Phase 0 (`peer-federation.md`) defines what is being built and why; this document defines the on-wire bytes.

## Scope

1. Message framing and encoding choice.
2. Full message set for MVP (Phase 2) with fields and types.
3. Connection handshake state machine.
4. Version negotiation rules.
5. GridSnapshot structure.
6. Error code taxonomy.
7. Flow control and backpressure strategy.

Out of scope for this document: transport layer details (SSH tunnel vs TLS) and pairing UX. Those are tracked in the Phase 0 charter and Phase 3 spec.

## Framing

1. **Choice: length-prefixed Protobuf.** Each frame is a little-endian `uint32` byte length followed by a Protobuf-encoded `Envelope` message. No varint framing; fixed 4-byte prefix for trivial parser state.
2. Maximum frame size: 16 MiB. Frames larger than this MUST be rejected with `ERR_FRAME_TOO_LARGE` and the transport closed.
3. Schema files live in `proto/peer/v1/*.proto` and are compiled to Swift via `swift-protobuf` and to Rust via `prost` so the daemon can speak the same protocol.
4. Rationale:
   - Typed schema survives cross-language evolution (Swift client, Rust daemon).
   - Compact on the wire — matters because `PtyData` dominates traffic.
   - `protoc --decode_raw` gives readable debug dumps without a schema handshake.
   - MessagePack was considered but lacks compile-time safety; JSON was considered but its cost for high-frequency `PtyData` is unjustified.

## Envelope

All messages are wrapped in a single top-level `Envelope`:

```proto
message Envelope {
  uint64 seq = 1;              // monotonic per sender, starts at 1
  uint64 correlation_id = 2;   // 0 unless this is a reply; otherwise echoes the request's seq
  oneof payload {
    Hello hello = 10;
    AuthChallenge auth_challenge = 11;
    Auth auth = 12;
    AuthResult auth_result = 13;
    ListSurfaces list_surfaces = 20;
    SurfaceList surface_list = 21;
    AttachSurface attach_surface = 22;
    AttachResult attach_result = 23;
    DetachSurface detach_surface = 24;
    PtyData pty_data = 30;
    Input input = 31;
    Resize resize = 32;
    GridSnapshot grid_snapshot = 33;
    DataAck data_ack = 34;
    WorkspaceUpdate workspace_update = 40;
    Ping ping = 50;
    Pong pong = 51;
    Goodbye goodbye = 60;
    Error error = 99;
  }
}
```

Field number gaps (10s, 20s, 30s) leave room for category growth without reshuffling.

## Handshake State Machine

States on each side: `Init → HelloSent → HelloReceived → AuthPending → Ready → Closing → Closed`.

Sequence on successful attach:

1. **TCP/SSH-tunnel connect.** Transport is established by the time the protocol speaks.
2. Client → Host: `Hello { protocol_version, client_id, client_name, capabilities }`
3. Host → Client: `Hello { protocol_version, host_id, host_name, capabilities }`
4. Host → Client: `AuthChallenge { nonce, supported_methods }`
5. Client → Host: `Auth { method, token_id, signature }`
6. Host → Client: `AuthResult { accepted, reason, session_id }`
7. Either side may now send `ListSurfaces`, `AttachSurface`, etc.

Aborts:

1. If `protocol_version` is incompatible (see §Versioning), the side detecting it sends `Error { code: ERR_VERSION_INCOMPATIBLE, message }` and sends `Goodbye`.
2. Failed auth sends `AuthResult { accepted: false, reason }` followed by `Goodbye`.
3. Any unexpected message before `Ready` sends `Error { code: ERR_UNEXPECTED_MESSAGE }` and closes.

A connection may send one `Ping` every 15 s by default; if no `Pong` arrives within 30 s, the side times out and closes.

## Versioning

1. `protocol_version` is a semver string, e.g. `"1.0.0"`.
2. Major numbers MUST match exactly for the connection to proceed.
3. Minor differences are allowed: the side with the lower minor advertises its supported capabilities; the higher side MUST NOT use capabilities the lower side did not advertise.
4. Patch differences are ignored.
5. Capability flags are string tags in `Hello.capabilities` (e.g. `"grid.snapshot.v1"`, `"surface.ensure.v1"`, `"surface.agent.v1"`). The authoritative list is `daemon/peer-proto/src/lib.rs` (`capability` module), mirrored by `swift/PeerProto/Sources/PeerProto/PeerCapabilities.swift`.
6. `surface.agent.v1` gates agent surfaces (`SurfaceInfo.surface_type = "agent"`, see §ListSurfaces / SurfaceList). Advertised by a client that can render an agent's NDJSON stream, and by a host that can create and own agent surfaces. Host-side enforcement is mandatory: for a client that did not advertise the capability, the host downgrades agent surfaces to `attachable = false` in `SurfaceList` and rejects `AttachSurface` on them. Client-side: check the host's capabilities before requesting `EnsureSurfaceRequest.kind = "agent"`.
7. Version mismatch surfaces in the client sidebar as a human-readable error: "Host runs 2.x; this client speaks 1.x. Upgrade one side."
8. `project.presentation.v1` gates publication of a durable project-to-surface manifest. A daemon host advertises it when it can validate and persist exact leader/member surface IDs. The first authenticated `peer_id` to publish a project becomes its owner; other installations may discover and attach the project but may not overwrite its topology. `Hello.project_owner_aliases` carries at most eight locally retained IDs after an explicit identity rotation. A host may consult them only for existing project-presentation ownership; leader-command routing and every other `peer_id` authority continue to use the current ID.
9. `project.presentation.repair.v1` gates removal of a manifest that the requesting peer does not own. The owner-authorized delete in `project.presentation.v1` answers `not_owner`. A record from an installation that no longer exists therefore holds its name permanently. A host advertises this capability when it can re-check a record itself. The client sends `RepairStaleProjectPresentationRequest` with an exact `project_id`. A name is never accepted. If `apply` is false, the host answers with the current `StaleProjectObservation` and keeps that observation. If `apply` is true, the host removes the record. The host must refuse the removal in three cases: a surface that the manifest names is alive, the host's own observation is younger than `min_recheck_secs`, or the manifest is not the instance that was observed. The host must identify the instance by its own per-project mutation counter. It must not use `revision`. A revision restarts at 1 for a project id with no record, so a deleted and republished manifest repeats the revision of the record it replaced. The host must verify the instance under the lock that removes the record. The host copies the manifest file before it writes, and reports the copy in `backup_path`. The host must not change workspaces, other manifests, or files. An observation belongs to the connection that made it. The host must not persist it.
10. `relay.telemetry.v1` is client-opt-in. A capable GUI host sends at most one numeric-only `RelayTelemetry` sample per configured cadence to an interested ready session. The sample contains only monotonic/cumulative counters and 16-byte surface IDs: it must not include PTY payload, path, title, or user metadata. A viewer correlates only an exact attached surface ID. `host_aggregate_dropped_*` aggregates every host attachment for that surface and is not causal evidence for one viewer; use that viewer's `receiver_gap_*` counters for viewer-specific loss. A daemon must not advertise this capability until it can send samples. Live comparison requires both viewer and GUI host to run a release containing this capability; do not update or restart an incident host merely to enable development observation.
11. `workspace.durable.v1` is bilateral. A daemon applies it only to workspace operations received from a client that advertised it, and a client uses empty-session UX only when the host advertised it. Panes created by negotiated split/new-tab operations survive the last viewer detach while the daemon remains alive, and closing the final pane leaves the workspace present with an empty layout. Without bilateral support, panes keep the legacy abandoned grace period and the final pane close is refused.
12. `ports.observe.v1`, `ports.forward.v1`, and `ports.serve.v1` gate the port inventory and actions. A GUI host binds each opaque endpoint to an authenticated connection, exact attachment owner, workspace/surface generation, and current inventory revision. Docker endpoints use a separate host scope and are never attributed to a pane. Viewers send endpoint IDs only; destination addresses, ports, shell fragments, and executable names are not accepted as routing inputs. The capabilities remain unadvertised until the receiving host implements the corresponding authorization and cleanup paths.
13. `workspace.session-owner-panes.v1` is client-opt-in. A GUI host can run a pane's shell in its own term-meshd. The host lists that pane in the workspace roster only to a client that advertised the capability. The host sets `session_owner_surface_id` on the `WorkspacePane` and the `PaneTab` to the daemon's surface ID. The `surface_id` field keeps the host app's ID, so workspace controls address the pane the usual way. The client attaches the pane on the `session_host_socket` from the host's `Hello`, with the daemon's surface ID, and it reaches that socket the same way it reaches the host. For a client without the capability, the host removes these panes from the roster. If all panes of a workspace are removed, the host does not list the workspace. A host sets the field only while its daemon advertises `session_host_socket`. The daemon itself never sets the field, because it owns its panes directly. If the client cannot reach the session owner, the client removes these panes from the roster the same way. A restarted host app lists its panes under new `surface_id` values. The client matches a pane by `session_owner_surface_id` and keeps its panel.
14. `host.machine-key.v1` is client-opt-in. A host sends its machine key in `AuthChallenge.mesh_host_public_key` to a client that advertised it, even when the client cannot sign a mesh proof (the host then does not offer the mesh auth method). The machine key is the host's mesh host ed25519 public key, 32 bytes, kept in the keychain of the host's Mac, so every daemon and app on one Mac sends the same key. The key is self-asserted: the host does not prove it owns the key here. A client may use it to tell which machine it reached, never as authorization. A value that is not 32 bytes means an unknown machine.
15. `pane.origin.v1` is client-opt-in, and only a client that mirrors a workspace advertises it. A host can show a relay pane: a terminal that runs on a third machine. To a client that advertised the capability, the host lists that pane with `origin` (a `PaneOrigin`) on the `WorkspacePane` and the `PaneTab`. `origin` names the owner: its machine key, its surface ID, the owner's socket path on the owner's filesystem, and a display name. The layout `surface_id` stays the host's own ID, so workspace controls (close, split, focus, tab changes) address the host as usual. The client attaches the pane on the owner directly, with a route of its own: it matches the machine key to a host it has a saved route to, and uses `owner_socket` only when that owner itself advertised the same socket to the client. The host never relays the pane's bytes, and it refuses an attach to the layout `surface_id` of such a pane. When the host cannot name the owner (the owner sent no machine key, or the host reached it through a socket path of its own), or the host's user turned off sharing, the host still lists the pane with `origin.unavailable` set, so the client shows the pane as blocked instead of losing it. For a client without the capability, the host removes these panes from the roster, the same way as `workspace.session-owner-panes.v1`. A host does not tag a relay pane that is itself a mirrored pane or that ends at its own Mac.
16. `pane.origin.add.v1` is host-only: a GUI host advertises it, and a client never does. It lets a client that mirrors a host workspace ask the host to add a relay pane there. The client sends `AddOriginPaneRequest` with the host's workspace ID, the pane to split beside (`beside_surface_id`, empty for the focused pane), `orientation` (`"horizontal"` or `"vertical"`), `insert_first` (the new pane goes left of or above that pane), the `PaneOrigin` of the terminal, and a random `request_id`. The host answers with `AddOriginPaneResponse`, matched to the request by envelope `seq`. The host attaches the terminal over a route of its own, under the same rules as `pane.origin.v1`: it matches `origin.machine_key` to a saved host whose key it has verified, and it uses `origin.owner_socket` only when that owner advertised the same socket to the host. It never attaches an origin with its own machine key (`RESULT_OWNER_IS_HOST`), and it never relays the pane's bytes to the client. The client then reaches the new pane through `pane.origin.v1`, like any other relay pane on the host. The host adds the pane without changing its own focus, selection or key window, and it shows no dialog: the client shows the result. The host keeps the answers to the last 64 requests it finished, by `request_id`, and the requests it is still working on. A request with one of those IDs gets that answer, and the host adds no second pane. The host handles an older ID as a new request. A client that got no answer uses the same `request_id` again when its user asks again for the same pane. A host works on at most 4 requests from one connection at a time, and it answers each further request with `RESULT_UNREACHABLE` at once. A host whose user turned off "Let other Macs add remote panes here" keeps advertising the capability and answers `RESULT_DISABLED`. A client sends the request only to a host that advertised the capability, and only for a terminal that does not run on the client's own Mac.

## Live GUI Project presentation

### Relay port messages

`PortsObserveRequest` asks for a complete, bounded snapshot of one exact
workspace/surface and optionally the host Docker scope. The response carries
the host instance, owner generation, monotonic revision and per-endpoint
freshness. A missing, stale, ambiguous, or incomplete inventory is not an
empty successful snapshot. Forward and Serve requests carry only the opaque
endpoint ID, owner generation and observed revision; the host revalidates all
three before acting. Forward returns an expiring lease. Serve requires a
separate confirmation and idempotency key. A client must discard prior
endpoints immediately when the host instance or owner generation changes.

`ports.control.v1` lets the viewer redeem an attach-issued, one-use nonce on a
second authenticated connection. The nonce is scoped to the same peer and
exact attachment generation. The resulting connection carries only Ports
operations. Detaching the original pane invalidates that connection and its
forward leases. A viewer checks local SSH ownership before opening a probe
connection, sends no application data on the probe, and waits for readiness
from the host's exact forward lease before offering the local endpoint.

Port data is untrusted display metadata. The receiver must bound counts and
encoded size, escape labels, and use fixed argument arrays for any local helper.
No port request may change the selected pane, create an attachment, or feed
data into the PTY. Unsupported daemon-owned Project panes must not inherit the
GUI host's port capabilities.

`project.presentation.live.v1` exposes GUI-owned Projects through `ListTeams`.
`Team.live_workspace_id` identifies the owning GUI workspace; leader/member IDs
address the GUI endpoint, never its `session_host_socket`. Viewers fetch both
GUI and daemon rosters, preserve their endpoint provenance and freshness, and
do not adopt or republish GUI-owned teams as daemon manifests. Legacy clients
receive only the original name/UUID/path/agent-name metadata.

`agent.presentation.v1` negotiates native GUI agent views. `SurfaceInfo` keeps
`surface_type = "agent"`, but the attached `PtyData` carries model projection
packets rather than CLI NDJSON. Each newline-delimited packet contains `begin`,
`end` and a base64 `payload` (at most 32 KiB before encoding). Joined payloads
decode as an `AgentLiveFrame`: full/delta flag, generation, base/revision,
ordered entry IDs, changed entries and current session display state. Apply
only complete frames, retain at most the owner's 2,000 entries, and require a
fresh snapshot after a revision gap or malformed frame. Pending producer
models coalesce before encoding; an in-flight frame is never partially dropped.
Assembly is limited to 64 MiB and parsing/encoding runs off-main.

The GUI advertises neither durable agent creation nor durable manifest
publication. A client without `agent.presentation.v1` sees GUI agents as
unattachable and is refused at attach. Read-only attachments cannot send input.
Co-write input is limited to the existing user-message, interrupt and
model/effort operations; it is handled by the owner's AgentSession. Detach only
releases the view, while host process termination is reflected in session state.
Peer-backed panes are not re-exported: a host never serves another machine's
bytes. A mirroring client can still reach them through `pane.origin.v1`, which
names the owner so the client attaches there itself. Both apps need live-presentation support;
these sessions remain dependent on the owning GUI app staying open.

## Message Reference

### Hello

```proto
message Hello {
  string protocol_version = 1;       // semver
  bytes  peer_id          = 2;       // client: stable 128-bit UUID of this install; Swift GUI host: random per connection
  string display_name     = 3;       // "MacBook Pro" or user-set alias
  repeated string capabilities = 4;  // feature flags
  string app_version      = 5;       // term-mesh marketing version, for diagnostics
  repeated string cli_bin_dirs = 6;  // host CLI directories (host.cli-bin-dirs.v1)
  string session_host_socket = 7;    // owner of sessions that outlive this host
  repeated bytes project_owner_aliases = 8;  // retired install IDs, at most 8
  bytes  host_instance_id = 9;       // random, one value per life of the PTY owner
}
```

`peer_id` is a client's install identity: hosts key project ownership and reconnects by it. A Swift GUI host fills its own `Hello.peer_id` with random bytes for each connection, so a client must not use a host's `peer_id` to recognize the host's machine. Use the machine key (`host.machine-key.v1`) for that.

`host_instance_id` identifies one life of the process that owns the host PTYs. The daemon sends 16 random bytes and makes a new value each time it starts. The Swift GUI host sends one value for each app process. The value carries no identity or authority.

A client keeps the value from the Hello of its first attach. It compares that value with the value from each reconnect:

- If the two values are equal, the client resumes the stream from its last position.
- If the two values are different, the host restarted and every shell of the old process ended. The client attaches from the start (`resume_from_seq = 0`). If the host has no surface with that ID, the client ends the pane and shows that the host restarted.
- If one value is empty, the host or the pane predates the field. The client keeps the old behavior.

A surface ID can exist again after a restart, because declared and ensured surfaces get IDs from their names. A match of the surface ID does not show that the shell is the same.

### AuthChallenge / Auth / AuthResult

```proto
message AuthChallenge {
  bytes  nonce              = 1;       // 32 random bytes
  repeated string supported_methods = 2;  // ["token-ed25519", ...]
}

message Auth {
  string method   = 1;      // must be one of supported_methods
  bytes  token_id = 2;      // identifier for the key used (0 if pre-shared token)
  bytes  signature = 3;     // method-specific (ed25519(nonce) for token-ed25519)
}

message AuthResult {
  bool    accepted   = 1;
  string  reason     = 2;   // human-readable on failure
  bytes   session_id = 3;   // echoed in all subsequent messages for correlation (informational)
}
```

For MVP over SSH tunnel, `method = "ssh-passthrough"` is accepted with an empty signature — the SSH transport has already authenticated the user. Native TLS path in Phase 3 uses `token-ed25519`.

### ListSurfaces / SurfaceList

```proto
message ListSurfaces {}

message SurfaceList {
  repeated SurfaceInfo surfaces = 1;
}

message SurfaceInfo {
  bytes surface_id   = 1;
  string workspace_name = 2;
  string title        = 3;
  uint32 cols         = 4;
  uint32 rows         = 5;
  string surface_type = 6;   // "terminal" | "browser" | "agent"
  bool   attachable   = 7;   // host policy may forbid attach per-surface
  string cwd          = 8;   // resolved when the host answers; follows `cd`
  string branch       = 9;   // git branch of `cwd`, or empty
  string agent_cli    = 10;  // "agent" only: bridged CLI ("codex", "kiro", ...); else empty
}
```

#### Agent surfaces (`surface_type = "agent"`)

An agent surface is a daemon-owned **non-PTY** child (`tm-agent-bridge`):
its stdout is a normalized NDJSON event stream, not terminal bytes. Agent
surfaces reuse the existing byte-stream machinery rather than a new message
set:

1. The NDJSON stream rides ordinary `PtyData` frames. Hosts push
   line-aligned chunks so a reconnect cut never splits a JSON line;
   `byte_seq`, the replay ring, and `resume_from_seq` semantics are
   identical to terminal surfaces.
2. Turn input from the client returns as `Input.keys` bytes written to the
   bridge's stdin.
3. A `GridSnapshot` is **never** sent for an agent surface — there is no
   grid. A resume that falls outside the replay ring loses history, the
   same contract a terminal surface has.
4. `Resize` is accepted and ignored (there is no PTY to resize).
5. `agent_cli` names the CLI the bridge is driving ("codex", "kiro", ...);
   it is empty for terminal/browser surfaces.

Gating — capability `surface.agent.v1` (see §Versioning):

1. To a client that did not advertise `surface.agent.v1`, the host MUST
   downgrade agent surfaces to `attachable = false` in `SurfaceList` and
   MUST reject `AttachSurface` on them, so an older client never feeds an
   NDJSON stream to a terminal renderer.
2. A client MUST NOT request an agent surface from a host that did not
   advertise `surface.agent.v1`.

Creation goes through the ensure path (`surface.ensure.v1`):
`EnsureSurfaceRequest.kind` selects the kind — empty means `"terminal"`
(the only kind that existed before the field, keeping older senders and
daemons compatible by default), `"agent"` spawns the bridge as a non-PTY
child. The kind is part of the surface spec, so a terminal↔agent change on
the same key is a `SPEC_CONFLICT`, never a silent conversion.
`EnsureSurfaceRequest` field 8 is set aside (comment-reserved in the
schema) for a future per-surface environment map.

### AttachSurface / AttachResult / DetachSurface

```proto
enum AttachMode {
  ATTACH_MODE_UNSPECIFIED = 0;
  READ_ONLY = 1;
  CO_WRITE  = 2;
  TAKE_OVER = 3;
}

message AttachSurface {
  bytes surface_id = 1;
  AttachMode mode  = 2;
  uint32 client_cols = 3;
  uint32 client_rows = 4;
}

message AttachResult {
  bool   accepted       = 1;
  string reason         = 2;
  bytes  surface_id     = 3;
  uint64 initial_seq    = 4;   // the PtyData seq that follows
  AttachMode granted_mode = 5; // may differ from requested if host downgraded
}

message DetachSurface {
  bytes surface_id = 1;
}
```

### PtyData / Input / Resize

```proto
message PtyData {
  bytes  surface_id = 1;
  uint64 byte_seq   = 2;   // cumulative byte offset since attach
  bytes  payload    = 3;
  uint32 pty_cols   = 4;   // PTY grid when the host sent these bytes; 0 = not reported
  uint32 pty_rows   = 5;
}

message Input {
  bytes  surface_id = 1;
  oneof  kind {
    bytes keys = 10;          // raw key bytes in terminal encoding
    MouseEvent mouse = 11;
    Paste paste = 12;
  }
}

message MouseEvent {
  uint32 col = 1;
  uint32 row = 2;
  uint32 button = 3;  // 0=move, 1=left, 2=middle, 3=right, 4=wheel-up, 5=wheel-down
  uint32 modifiers = 4; // bitfield: 1=shift, 2=ctrl, 4=alt, 8=cmd
  bool   pressed = 5;
}

message Paste {
  bytes text = 1;
}

message Resize {
  bytes  surface_id = 1;
  uint32 cols = 2;
  uint32 rows = 3;
  uint32 pixel_width  = 4;
  uint32 pixel_height = 5;
}
```

Several viewers can attach to one PTY, but the PTY has one size. The host
sets it from the viewer that typed last. Other viewers can have a different
grid. A full-screen program draws for the PTY grid, so a viewer must render
at `pty_cols` x `pty_rows`, not at its own grid. A viewer still sends its own
grid in `Resize`, because the host uses that size when the viewer types.
If `pty_cols` or `pty_rows` is 0, the host did not report a grid. Then the
viewer keeps its own grid.

### GridSnapshot

The snapshot is deliberately minimal for Phase 1: the **current visible screen** and cursor. Scrollback is NOT included — clients within the ring-buffer reconnect window get bytes replayed, clients outside accept scrollback loss.

```proto
message GridSnapshot {
  bytes  surface_id  = 1;
  uint64 byte_seq    = 2;         // the PtyData seq this snapshot is consistent with
  uint32 cols        = 3;
  uint32 rows        = 4;
  bool   alt_screen  = 5;
  CursorState cursor = 6;
  repeated GridRow rows_data = 7;
}

message CursorState {
  uint32 col = 1;
  uint32 row = 2;
  bool   visible = 3;
  uint32 style = 4;   // libghostty cursor style enum
}

message GridRow {
  repeated Cell cells = 1;
}

message Cell {
  string text       = 1;    // usually 1 grapheme; wide chars occupy one Cell + a continuation
  uint32 fg_rgba    = 2;
  uint32 bg_rgba    = 3;
  uint32 attrs      = 4;    // bitfield: bold, italic, underline, strike, inverse, dim
  bool   is_continuation = 5;
}
```

Cell-level encoding intentionally mirrors libghostty's public grid API at a high level. Implementation will pin to whichever libghostty version the pinned submodule exposes; if libghostty's cell model changes, bump the protocol minor version and add capability `"grid-snapshot-v2"`.

### WorkspaceUpdate

Host pushes structural changes so the client's sidebar mirror stays correct.

```proto
message WorkspaceUpdate {
  oneof kind {
    SurfaceAdded    added   = 1;
    SurfaceRemoved  removed = 2;
    SurfaceRetitled retitled = 3;
    WorkspaceMeta   meta    = 4;
    SplitChanged   split    = 5;
  }
}

message SurfaceAdded    { SurfaceInfo surface = 1; bytes pane_id = 2; }
message SurfaceRemoved  { bytes surface_id = 1; }
message SurfaceRetitled { bytes surface_id = 1; string title = 2; }
message WorkspaceMeta   { string branch = 1; string cwd = 2; repeated uint32 ports = 3; string latest_notification = 4; }
message SplitChanged    { bytes pane_id = 1; bytes snapshot = 2; }  // opaque tree snapshot; decoder in sidebar
```

### Ping / Pong / Goodbye

```proto
message Ping    { uint64 nonce = 1; }
message Pong    { uint64 nonce = 1; }
message Goodbye { string reason = 1; }
```

### Error

```proto
message Error {
  uint32 code = 1;
  string message = 2;
  bytes  correlation_id_bytes = 3;   // raw 16 bytes if needed
}
```

## Error Codes

| Code | Symbol                        | Meaning                                                  |
|------|-------------------------------|----------------------------------------------------------|
| 100  | `ERR_UNKNOWN`                 | Fallback                                                 |
| 101  | `ERR_FRAME_TOO_LARGE`         | Frame exceeded 16 MiB                                    |
| 102  | `ERR_MALFORMED_MESSAGE`       | Protobuf decode failure                                  |
| 103  | `ERR_UNEXPECTED_MESSAGE`      | Message arrived in wrong state                           |
| 104  | `ERR_VERSION_INCOMPATIBLE`    | Major version mismatch                                   |
| 200  | `ERR_AUTH_REQUIRED`           | Host refuses unauthenticated frames                      |
| 201  | `ERR_AUTH_METHOD_UNSUPPORTED` | Client requested an unsupported method                   |
| 202  | `ERR_AUTH_INVALID`            | Signature / token failed validation                      |
| 203  | `ERR_AUTH_REVOKED`            | Token was revoked                                        |
| 300  | `ERR_SURFACE_NOT_FOUND`       | `surface_id` does not exist on host                      |
| 301  | `ERR_SURFACE_NOT_ATTACHABLE`  | Host policy forbids attaching this surface               |
| 302  | `ERR_SURFACE_ALREADY_DETACHED`| Detach on a surface not currently attached               |
| 400  | `ERR_WRITE_NOT_ALLOWED`       | `Input` sent on a read-only attach                       |
| 401  | `ERR_ATTACH_LIMIT`            | Host reached maximum concurrent attachments              |
| 500  | `ERR_HOST_SHUTTING_DOWN`      | Host terminated; reconnect will fail until host is back  |
| 501  | `ERR_INTERNAL`                | Host-side bug; log and close                             |

Clients MUST treat unknown error codes as fatal-for-this-surface, not fatal-for-the-connection, unless the code is ≥ 500.

## Flow Control

1. Phase 1 relies on TCP/SSH transport backpressure for correctness. Senders MUST NOT buffer unbounded PtyData if the transport stalls.
2. `DataAck` is advisory: clients MAY send it every N PtyData frames for RTT measurement and to let hosts trim the reconnect ring buffer early.
3. A host that negotiated `grid.snapshot.v1` MAY replace one attachment's
   obsolete unsent `PtyData` with one `GridSnapshot` after its bounded
   outbound queue overflows. The snapshot's host-absolute `byte_seq` is the
   exact boundary for the first following `PtyData { byte_seq: 0 }`; the
   client resets only that attachment's wire-gap baseline. Hosts must not send
   this mid-stream replacement to an unnegotiated client, which retains the
   established visible sequence-hole behavior.
4. Higher-order credit-based flow control is Phase N+ work; not needed for LAN.

## Reconnection Protocol

1. Client reconnects with the same `peer_id` and a new `Hello`.
2. On a new `AttachSurface`, the client includes the previously seen `byte_seq` in a field `resume_from_seq` (added in `AttachSurface`, omitted above for brevity; will be `uint64 resume_from_seq = 5` in the actual `.proto`).
3. If `resume_from_seq` is within the host ring buffer, host replays `PtyData` starting from that seq. If outside, host responds with `GridSnapshot` and begins streaming fresh `PtyData` from its current seq.
4. The client's `byte_seq` is cumulative per attach instance; a fresh attach restarts counting from 0 and relies on `initial_seq` from `AttachResult`.

## Tailnet Port Sharing

`PortsServeRequest` / `PortsServeResponse` are gated by the host-advertised
`ports.serve.v1` capability. The GUI host offers it when sharing is opted in
and macsys LocalAPI credentials are available. Each share request validates
the node identity, foreground session lease, and current ETag before
mutation. The authenticated request must have a live exact pane attachment.
The host resolves the destination and mapping from the endpoint ID.

Serve configuration changes use ETag compare-and-swap and preserve unrelated
Serve entries. A managed mapping is removed only when its share identity,
fingerprint, node identity, and foreground session still match. The host writes
a durable 0600 pending journal record before a backend mutation. Missing or
incompatible LocalAPI support means unavailable; invoking a CLI or restoring a
whole prior Serve snapshot is not a fallback.

## Schema Evolution Rules

1. Never reuse a field number. Removing a field: mark it `reserved N`.
2. New fields are optional. Missing fields on the wire must decode to sensible defaults.
3. Add a new capability flag when introducing a message a peer may lack support for; gate the message behind that flag.
4. Version bumps:
   - Add field / message: minor bump, new capability flag.
   - Remove or incompatibly change a field: major bump.

## Deliverables for Phase 1 → Phase 2

1. `proto/peer/v1/peer.proto` — full schema matching this document.
2. Build rules generating Swift and Rust bindings.
3. A ~200-line README in `proto/peer/v1/` summarizing this spec for future contributors.
4. Tracking: a short section in Phase 2 PoC issue listing any messages deferred past MVP.

## Open Questions

1. Should `GridSnapshot` carry the full screen as cells, or a compact ANSI re-render that the client libghostty can `feed()`? Re-render is smaller and reuses existing parsing; cells are more robust against version drift. Decide when prototyping.
2. Should `Input` keystrokes carry modifier bitfields separately, or trust the client to already encode them into raw bytes? Current spec trusts client encoding; revisit if we see IME issues.
3. Does `WorkspaceUpdate.SplitChanged` ship an opaque payload (host-side tree serialized, client blindly renders) or a structured diff? Opaque is simpler but couples versions tightly. Default to structured for long-term stability; leave as `bytes` placeholder until the split-tree schema is frozen.
4. How much of `tm-agent` routing piggybacks on this protocol vs. staying on its own socket? Probably stays separate in MVP.
