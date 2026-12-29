//  Swift-side peer-federation server — mirrors the Rust
//  daemon/term-meshd/src/peer module. term-mesh.app uses this to
//  expose its own PTYs as attachable surfaces for remote clients.
//
//  Phase C-3c.3.1: listener + handshake + ListSurfaces only. Attach
//  and PtyData streaming land in C-3c.3.2; wiring real panes into the
//  surface provider comes in C-3c.3.3+.
//
//  Transport uses POSIX `socket(AF_UNIX) + bind + listen + accept`
//  because Apple's `NWListener` public API does not expose Unix-domain
//  server sockets. Per-connection byte I/O runs through DispatchIO so
//  there's no blocking thread per client.

#if canImport(Darwin)
import Darwin
import Security
#endif
import Foundation
import Dispatch
import SwiftProtobuf

// Per-PeerServer cap on concurrent accepted client sessions. 16 is
// trivially exhausted in normal multi-workspace / multi-surface attach
// patterns; 64 leaves headroom while still bounding fd consumption.
// Combined with the per-process FD limit raised at app launch
// (see AppDelegate.raiseFileDescriptorLimit), this keeps peer
// attach churn well under the kernel's accept budget.
private let maxPeerServerSessions = 64

enum PeerServerDiagnostics {
    private static let queue = DispatchQueue(label: "term-mesh.peer.server.diagnostics")
    private static let maxBytes = 256 * 1024

    /// Which file a process's peer diagnostics belong in.
    ///
    /// One hardcoded path put three writers in the same file: the installed
    /// app, every tagged dev build, and the unit suite — whose mock hosts and
    /// synthetic surface ids then sat in the middle of the log someone was
    /// reading to diagnose a live machine. `TERMMESH_TAG` separates a tagged
    /// build, but no test sets one, so a test run is recognized instead.
    ///
    /// It takes four signals because the two runners this package is driven by
    /// share none: `xcodebuild` hosts the bundle in an app and exports
    /// `XCTestConfigurationFilePath`, while `swift test` execs Xcode's own
    /// `xctest` binary, which exports neither of the `XCTest*` paths and is
    /// identifiable only by its process name and `SWIFT_TESTING_ENABLED`.
    static func logPath(environment: [String: String], processName: String) -> String {
        if environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil
            || environment["SWIFT_TESTING_ENABLED"] != nil
            || processName == "xctest" {
            return "/tmp/term-mesh-peer-server-tests.log"
        }
        let tag = environment["TERMMESH_TAG"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return tag.isEmpty
            ? "/tmp/term-mesh-peer-server.log"
            : "/tmp/term-mesh-peer-server-\(tag).log"
    }

    /// Resolved once. `record` runs per log line, and reading
    /// `ProcessInfo.environment` is not a lookup — it rebuilds the whole
    /// environment into a Dictionary each time. Nothing here can change while
    /// the process runs, so a computed property would pay that on every line
    /// for an answer that never moves.
    private static let path = logPath(
        environment: ProcessInfo.processInfo.environment,
        processName: ProcessInfo.processInfo.processName
    )

    static func record(_ message: String) {
        NSLog("term-mesh.peer %@", message)
        let line = "\(String(format: "%.3f", Date().timeIntervalSince1970)) \(message)\n"
        queue.async {
            let logPath = path
            let data = Data(line.utf8)
            let url = URL(fileURLWithPath: logPath)
            if let attributes = try? FileManager.default.attributesOfItem(atPath: logPath),
               let size = (attributes[.size] as? NSNumber)?.intValue,
               size >= maxBytes {
                try? data.write(to: url, options: .atomic)
                return
            }
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(data)
                try? handle.close()
            } else {
                FileManager.default.createFile(atPath: logPath, contents: data)
            }
        }
    }

    static func shortSurfaceID(_ id: Data) -> String {
        id.prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    /// Names the party on the other end of a session.
    ///
    /// `name` is whatever the client put in its Hello — untrusted text headed
    /// for a line-oriented log, so anything that could forge a record (a
    /// newline, a control character, the quote that delimits it) is replaced
    /// rather than escaped, and the whole field is bounded. The peer id rides
    /// along because it is what stays the same when a machine is renamed, and
    /// because an empty name still has to be attributable.
    static func clientLabel(name: String, peerID: Data) -> String {
        let safe = String(name.prefix(64).map { character in
            character.isNewline || character == "\"" || character == "\\"
                || character.unicodeScalars.contains { $0.value < 0x20 }
                ? "?" : character
        })
        let id = peerID.prefix(4).map { String(format: "%02x", $0) }.joined()
        return "peer=\"\(safe)\" peer_id=\(id.isEmpty ? "-" : id)"
    }
}

// MARK: - PeerSurfaceProvider

/// One host→client PTY chunk plus its offset in the producer's cumulative
/// byte stream. `seq` is the tap-relative offset of `bytes`' first byte.
///
/// Producers MUST advance their running offset for every byte that enters
/// the tap — including chunks a bounded stream buffer later drops — so
/// `pumpByteStream` can forward producer-side drops as `PtyData.byte_seq`
/// holes. Without this the wire seq stays contiguous across a drop and the
/// viewer's gap detection (P9, `PeerRelaySession.swift`) mathematically
/// never fires: silent truncation with no heal. A producer with no drop
/// path (e.g. `EchoSurfaceProvider`) just counts delivered bytes.
public struct PtyTapCallback: Sendable, Equatable {
    public let boundary: UInt64
    public let atNs: UInt64

    public init(boundary: UInt64, atNs: UInt64) {
        self.boundary = boundary
        self.atNs = atNs
    }
}

public struct PtyTapChunk: Sendable {
    public let bytes: Data
    public let seq: UInt64
    /// Host raw-output callbacks that contributed to this filtered chunk.
    public let callbackEvents: [PtyTapCallback]

    public init(bytes: Data, seq: UInt64, callbackEvents: [PtyTapCallback] = []) {
        self.bytes = bytes
        self.seq = seq
        self.callbackEvents = callbackEvents
    }
}

/// Returned by `PeerSurfaceProvider.attach`. Carries the per-attach state
/// the server needs to pump bytes to the client and route client inputs
/// back to the surface's underlying byte producer (e.g. a PTY).
public struct PeerSurfaceAttachment: Sendable {
    /// Host → client byte stream. Each element is a chunk that becomes
    /// one `PtyData` frame (before P7 coalescing). The session continues
    /// until this stream finishes, then ends the attach from the server
    /// side. Chunk `seq` discontinuities are forwarded as wire `byte_seq`
    /// holes — see `PtyTapChunk`.
    public let byteStream: AsyncStream<PtyTapChunk>
    /// Client → host: raw keystroke bytes from an Input frame.
    public let input: @Sendable (Data) async -> Void
    /// Client → host: resize from a Resize frame.
    public let resize: @Sendable (PeerResizeRequest) async -> Void
    /// Optional initial `WorkspaceUpdate.meta` to push to the client
    /// right after the AttachResult. Mirrors Phase 2.4b on the Rust side.
    public let workspaceMeta: PeerWorkspaceMeta?
    /// Absolute host seq that this attach's wire `byte_seq == 0` maps to —
    /// what `PeerServerSession.handleAttach` reports back as
    /// `AttachResult.initialSeq` (R1, peer-relay-bulk-loss). Defaults to 0,
    /// which is exactly right for a provider with no persistent replay
    /// state of its own (`EchoSurfaceProvider`, `StaticSurfaceProvider`):
    /// their wire and absolute spaces coincide. `GhosttyPaneSurfaceProvider`
    /// reports its tap hub's real absolute seq here so a client can later
    /// translate a wire `byte_seq` it observed into the value it must send
    /// back as `AttachSurface.resumeFromSeq` — see
    /// `PeerServerSession.handleAttach`'s doc comment for the full mapping.
    public let initialByteSeq: UInt64
    /// A one-shot keyframe supplier used only after this attachment's
    /// outbound queue evicts data. The returned host boundary is the exact
    /// filtered sequence immediately after the rendered ANSI screen.
    public let resync: (@Sendable () async -> PeerSurfaceResync?)?
    /// Renders the scrollback window a viewer asks for with a
    /// `ScrollbackRequest`, given the requested offset in rows. `nil` when
    /// the provider keeps no scrollback to browse.
    public let scrollback: (@Sendable (UInt32) async -> PeerSurfaceScrollback?)?
    /// Payload-free input-path telemetry hooks. They are attachment-local so
    /// one viewer can never complete another viewer's timing sample.
    public let observeInputPathRawCallback: @Sendable (UInt64, UInt64) -> Void
    public let observeInputPathDelivery: @Sendable (UInt64, UInt64) -> Void
    public let invalidateInputPath: @Sendable () -> Void
    /// `nil` while the provider is not measuring, which is also what a
    /// provider without the extension returns — the relay sample then
    /// carries no `input_path` and the viewer omits it entirely.
    public let inputPathTelemetry: @Sendable () -> Termmesh_Peer_V1_InputPathTelemetry?
    /// Read once `byteStream` finishes. A status means the surface's process
    /// is gone, and a client that advertised `surface.exit.v1` is told so in
    /// a `SurfaceExited` after the final `PtyData`. `nil` means the stream
    /// ended for another reason (an overflowed producer), which stays an EOF
    /// the viewer reconnects from.
    public let exitStatus: @Sendable () -> PeerSurfaceExit?
    /// Called by the session when the client detaches, the connection
    /// closes, or the session is shut down. Providers should stop
    /// yielding to `byteStream` and release per-attach resources.
    public let detach: @Sendable () async -> Void

    public init(
        byteStream: AsyncStream<PtyTapChunk>,
        input: @escaping @Sendable (Data) async -> Void,
        resize: @escaping @Sendable (PeerResizeRequest) async -> Void = { _ in },
        workspaceMeta: PeerWorkspaceMeta? = nil,
        initialByteSeq: UInt64 = 0,
        resync: (@Sendable () async -> PeerSurfaceResync?)? = nil,
        scrollback: (@Sendable (UInt32) async -> PeerSurfaceScrollback?)? = nil,
        observeInputPathRawCallback: @escaping @Sendable (UInt64, UInt64) -> Void = { _, _ in },
        observeInputPathDelivery: @escaping @Sendable (UInt64, UInt64) -> Void = { _, _ in },
        invalidateInputPath: @escaping @Sendable () -> Void = {},
        inputPathTelemetry: @escaping @Sendable () -> Termmesh_Peer_V1_InputPathTelemetry? = { nil },
        exitStatus: @escaping @Sendable () -> PeerSurfaceExit? = { nil },
        detach: @escaping @Sendable () async -> Void = {}
    ) {
        self.byteStream = byteStream
        self.input = input
        self.resize = resize
        self.workspaceMeta = workspaceMeta
        self.initialByteSeq = initialByteSeq
        self.resync = resync
        self.scrollback = scrollback
        self.observeInputPathRawCallback = observeInputPathRawCallback
        self.observeInputPathDelivery = observeInputPathDelivery
        self.invalidateInputPath = invalidateInputPath
        self.inputPathTelemetry = inputPathTelemetry
        self.exitStatus = exitStatus
        self.detach = detach
    }
}

/// How a surface's process ended, as `SurfaceExited` reports it. `reason` is
/// one of the proto's stable values: "exited", "signaled", or "unknown".
public struct PeerSurfaceExit: Sendable, Equatable {
    public let exitCode: Int32
    public let signal: Int32
    public let reason: String

    public init(exitCode: Int32, signal: Int32, reason: String) {
        self.exitCode = exitCode
        self.signal = signal
        self.reason = reason
    }
}

/// A rendered replacement screen anchored in the provider's host-absolute
/// filtered byte sequence. It is internal attachment plumbing: it reuses the
/// established `GridSnapshot` wire message and adds no protocol fields.
public struct PeerSurfaceResync: Sendable, Equatable {
    public let ansi: Data
    public let hostByteSeq: UInt64

    public init(ansi: Data, hostByteSeq: UInt64) {
        self.ansi = ansi
        self.hostByteSeq = hostByteSeq
    }
}

/// One rendered scrollback window, what a `ScrollbackChunk` carries: a
/// full-screen replacement (clear+home first) whose bottom sits
/// `effectiveOffset` rows above the live screen's bottom.
public struct PeerSurfaceScrollback: Sendable, Equatable {
    public let ansi: Data
    public let effectiveOffset: UInt32
    public let atTop: Bool
    public let totalRows: UInt32

    public init(ansi: Data, effectiveOffset: UInt32, atTop: Bool, totalRows: UInt32) {
        self.ansi = ansi
        self.effectiveOffset = effectiveOffset
        self.atTop = atTop
        self.totalRows = totalRows
    }
}

public struct PeerWorkspaceMeta: Sendable, Equatable {
    public let cwd: String
    public let branch: String
    public let ports: [UInt32]
    public let latestNotification: String

    public init(
        cwd: String = "",
        branch: String = "",
        ports: [UInt32] = [],
        latestNotification: String = ""
    ) {
        self.cwd = cwd
        self.branch = branch
        self.ports = ports
        self.latestNotification = latestNotification
    }
}

/// Supplies the server with the set of surfaces to advertise AND the
/// per-attach plumbing. term-mesh.app's real pane registry will
/// implement this in Phase C-3c.3.3; tests use `StaticSurfaceProvider`
/// for list-only scenarios and `EchoSurfaceProvider` for round-trip.
public protocol PeerSurfaceProvider: AnyObject, Sendable {
    func supportsLivePresentation() async -> Bool
    func supportsAtomicResync() async -> Bool
    func listSurfaces() async -> [Termmesh_Peer_V1_SurfaceInfo]
    /// A bounded, payload-free snapshot. Implementations must not sample
    /// unless a capable client is interested; PeerServer enforces that gate.
    func relayTelemetrySnapshot() async -> Termmesh_Peer_V1_RelayTelemetry?
    /// Return an attachment for `surfaceID`, or `nil` if unknown. The
    /// server sends an `AttachResult(accepted: false)` back to the
    /// client on `nil`.
    ///
    /// `resumeFromSeq`, when nonzero, asks the provider to replay only the
    /// tail of its buffered output starting at that absolute host seq
    /// instead of a full fresh snapshot (R1, peer-relay-bulk-loss) — see
    /// `PeerServerSession.handleAttach`'s doc comment for the wire↔host
    /// seq mapping this value lives in, and `PeerSurfaceAttachment
    /// .initialByteSeq` for the matching reply half. `handleAttach` has
    /// already gated this on the `replay.ring.v1` capability and on
    /// `AttachSurface.resumeFromSeq != 0` before calling — a provider with
    /// no partial-replay support of its own is free to ignore it and
    /// always return a full/fallback snapshot.
    func attach(
        surfaceID: Data,
        clientCols: UInt32,
        clientRows: UInt32,
        resumeFromSeq: UInt64
    ) async -> PeerSurfaceAttachment?
    /// Same as `attach`, for a provider whose output depends on what the client
    /// advertised. The default ignores it.
    func attach(
        surfaceID: Data,
        clientCols: UInt32,
        clientRows: UInt32,
        resumeFromSeq: UInt64,
        clientCapabilities: PeerCapabilities
    ) async -> PeerSurfaceAttachment?
    /// Layout-preserving discovery: enumerate the host's workspaces
    /// (tabs) plus their split tree. Default implementation returns an
    /// empty list, so providers that don't expose split layouts (Static,
    /// Echo) can ignore the call. Clients combine this with
    /// `listSurfaces` to attach every leaf in a workspace and place
    /// them in the same arrangement locally.
    func listWorkspaces() async -> [Termmesh_Peer_V1_Workspace]

    /// Remove one exact surface and distinguish terminated, already absent,
    /// and provider refusal without collapsing them into one boolean.
    func terminateSurface(
        surfaceID: Data
    ) async -> Termmesh_Peer_V1_TerminateSurfaceResult

    /// Fire-and-forget workspace mutation requests (split, close).
    /// Default no-op; providers that own a real workspace tree
    /// (`GhosttyPaneSurfaceProvider`) override to drive bonsplit. The
    /// resulting layout change is observable via the same
    /// `WorkspaceLayoutChanged` push path.
    func handleWorkspaceControl(_ control: Termmesh_Peer_V1_WorkspaceControl) async

    /// Create a workspace and return its host-assigned id. Returning `nil`
    /// rejects the request. Unlike rename/delete this is a paired RPC: the
    /// caller needs the id before it can address the new workspace.
    func createWorkspace(title: String) async -> Data?

    /// Rename an existing workspace in place; the id never changes.
    /// Returns `false` (no-op) for an empty or unknown `workspaceID` —
    /// mirrors the Rust host's `PeerHost::rename_workspace` contract
    /// of never guessing "the current" or "the default" workspace.
    /// Gated behind capability "workspace.lifecycle.v1". Default no-op
    /// for providers with no real workspace tree.
    func renameWorkspace(id workspaceID: Data, title: String) async -> Bool

    /// Delete an existing workspace: tears down every pane inside it
    /// and removes it from the roster. Returns `false` (no-op) for an
    /// empty or unknown `workspaceID` — same "never delete all/current"
    /// contract as `renameWorkspace`. Callers are responsible for
    /// broadcasting the resulting `WorkspaceRemoved` push (see
    /// `PeerServer.broadcastWorkspaceRemoved`); this method only
    /// mutates local state. Gated behind capability
    /// "workspace.lifecycle.v1". Default no-op for providers with no
    /// real workspace tree.
    func deleteWorkspace(id workspaceID: Data) async -> Bool

    /// The agent teams running on this host. A team is invisible in the
    /// layout tree — which pane leads which work is not a fact about how
    /// panes are arranged — so a client asking "where does this project's
    /// leader sit" has no other way to find out. Read-only: no command
    /// crosses this call. Gated behind capability "team.roster.v1"; the
    /// default empty list is what a provider with no teams reports. Team
    /// capabilities describe server support and remain advertised even when
    /// this snapshot is empty.
    func listTeams() async -> [Termmesh_Peer_V1_Team]

    /// Run one allow-listed `team.*` method and return its JSON result.
    /// The server checks `PeerTeamCall.isAllowed` BEFORE calling this, so a
    /// provider never sees a method outside the list — but a provider that
    /// reaches further than its own teams would defeat that check, so keep
    /// implementations routed through the same handler the local socket uses.
    /// Returning nil means the host has no team subsystem at all.
    func callTeamMethod(_ method: String, paramsJSON: String) async -> Result<String, PeerTeamCallFailure>?
    func meshHostPublicKey() async -> Data?
    /// This machine's key for clients that only want to know which machine
    /// they reached (`host.machine-key.v1`). It runs on every handshake, so it
    /// must answer without waiting on slow I/O: return nil rather than block
    /// while the key is not known yet.
    func hostMachineKey() async -> Data?
    func verifyMeshHostProof(
        _ proof: PeerMeshHostProof, recipient: Data, nonce: Data
    ) async -> PeerMeshHostPrincipal?
    func callTeamMethod(
        _ method: String, paramsJSON: String, hostPrincipal: PeerMeshHostPrincipal?
    ) async -> Result<String, PeerTeamCallFailure>?

    func readSurfaceTranscript(
        surfaceID: Data,
        limit: Int
    ) async -> Result<String, PeerTeamCallFailure>?

    /// Whether this host answers `surface.claude_background` and
    /// `surface.background_log`. True adds `surface.background.v1` to the
    /// host Hello only: it is not in `PeerCapability.supported`, which the
    /// client Hello also sends.
    func supportsSurfaceBackground() async -> Bool

    /// Whether this host delivers a mesh `team.send` (`delivery_mode: "mesh"`)
    /// itself. True adds `team.mesh_send.v1` to the host Hello, but only while
    /// `team.call.v1` is advertised, because the send travels in that call.
    func supportsMeshSend() async -> Bool

    /// Whether this host takes `team.mesh.reply`. True adds
    /// `team.mesh_reply.v1` to the host Hello, but only while `team.call.v1` is
    /// advertised, because the reply travels in that call.
    func supportsMeshReply() async -> Bool

    /// Deliver one reply to a mesh request this host sent. `hostPrincipal` is
    /// the verified key of the connection, never a value from the params.
    /// Answers the receipt JSON: `{"state": "submitted", "delivered": false,
    /// "request_id"}`, or `{"state": "failed", ..., "reason"}`.
    func receiveMeshReply(paramsJSON: String, hostPrincipal: PeerMeshHostPrincipal) async -> String

    /// The transcript lines of the Claude session in `surfaceID` that report
    /// background jobs, continuing `sessionID`'s transcript at `offset`.
    /// Answers the daemon's JSON shape: `{"session_id", "started_at",
    /// "offset", "lines", "more"}`, or `{"session_id": null}`. The server has
    /// already checked that the asking connection attached the surface.
    func readClaudeBackground(
        surfaceID: Data,
        sessionID: String?,
        offset: UInt64?
    ) async -> Result<String, PeerTeamCallFailure>?

    /// Whether this host answers `surface.agent_background`. True adds
    /// `surface.agent_background.v1` to the host Hello.
    func supportsAgentBackground() async -> Bool

    /// The background jobs of the codex, cursor or agy session in
    /// `surfaceID`, as `{"tasks": [...]}`. The server has already checked
    /// that the asking connection attached the surface.
    func readAgentBackground(surfaceID: Data) async -> Result<String, PeerTeamCallFailure>?

    /// The tail of one backgrounded shell's output as `{"text",
    /// "truncated"}`. `outputPath` comes from the peer, so the provider must
    /// keep the read inside claude's task directory.
    func readBackgroundLog(
        surfaceID: Data,
        outputPath: String
    ) async -> Result<String, PeerTeamCallFailure>?

    /// Resolve a project identifier to an already-created authoritative
    /// team UUID. This lookup must not create panes, activate the app or
    /// accept any executable configuration from the peer.
    func resolveTeamLeaderProject(_ projectID: String) async -> String?

    /// Dispatch a command after `PeerTeamLeaderControlPlane` validated its
    /// grant and team UUID. Implementations MUST overwrite any peer-supplied
    /// team name with the team resolved from `teamUUID`.
    func callScopedTeamLeaderMethod(
        _ method: String,
        paramsJSON: String,
        teamUUID: String
    ) async -> Result<String, PeerTeamCallFailure>?

    func observePorts(
        _ request: Termmesh_Peer_V1_PortsObserveRequest,
        attachedSurfaceIDs: Set<Data>
    ) async -> Termmesh_Peer_V1_PortsObserveResponse
    func observePorts(
        _ request: Termmesh_Peer_V1_PortsObserveRequest,
        attachedSurfaceIDs: Set<Data>,
        controlScope: PeerPortControlAuthorizationContext?
    ) async -> Termmesh_Peer_V1_PortsObserveResponse
    func supportsPortObservation() async -> Bool
    /// Providers must resolve the exact endpoint against a live surface in
    /// `attachedSurfaceIDs` before acting; those attachments are the caller's
    /// authorization for this scoped request.
    func forwardPort(
        endpointID: Data,
        ownerGeneration: Data,
        revision: UInt64,
        attachedSurfaceIDs: Set<Data>,
        authenticatedPeerID: Data,
        surfaceID: Data,
        attachmentGeneration: Data,
        readinessLeaseID: Data?
    ) async -> Termmesh_Peer_V1_PortsForwardResponse
    func cancelPortForward(leaseID: Data) async
    func supportsPortForwarding() async -> Bool
    func servePort(
        _ request: Termmesh_Peer_V1_PortsServeRequest,
        context: PeerPortShareAuthorizationContext
    ) async -> Termmesh_Peer_V1_PortsServeResponse
    func supportsPortSharing() async -> Bool
    /// Whether this host can open a relay pane on a third machine for a
    /// viewer (`pane.origin.add.v1`).
    func supportsAddOriginPane() async -> Bool
    /// Open a relay pane on the machine `request.origin` names, in one of this
    /// host's workspaces, and say what happened. May take seconds (an SSH
    /// connect); the server runs it off the connection's read loop.
    func addOriginPane(
        _ request: Termmesh_Peer_V1_AddOriginPaneRequest
    ) async -> Termmesh_Peer_V1_AddOriginPaneResponse
}

public struct PeerPortShareAuthorizationContext: Sendable, Equatable {
    public let authenticatedPeerID: Data
    public let attachedSurfaceIDs: Set<Data>
    public let controlScope: PeerPortControlAuthorizationContext?

    public init(
        authenticatedPeerID: Data,
        attachedSurfaceIDs: Set<Data>,
        controlScope: PeerPortControlAuthorizationContext? = nil
    ) {
        self.authenticatedPeerID = authenticatedPeerID
        self.attachedSurfaceIDs = attachedSurfaceIDs
        self.controlScope = controlScope
    }
}

public struct PeerPortControlAuthorizationContext: Sendable, Equatable {
    public let authenticatedPeerID: Data
    public let surfaceID: Data
    public let attachmentGeneration: Data

    public init(authenticatedPeerID: Data, surfaceID: Data, attachmentGeneration: Data) {
        self.authenticatedPeerID = authenticatedPeerID
        self.surfaceID = surfaceID
        self.attachmentGeneration = attachmentGeneration
    }
}

/// Why a team call failed on the host side.
public struct PeerTeamCallFailure: Error, Sendable, Equatable {
    public let code: String
    public let message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }
}

public extension PeerSurfaceProvider {
    func attach(
        surfaceID: Data,
        clientCols: UInt32,
        clientRows: UInt32,
        resumeFromSeq: UInt64,
        clientCapabilities: PeerCapabilities
    ) async -> PeerSurfaceAttachment? {
        await attach(
            surfaceID: surfaceID, clientCols: clientCols,
            clientRows: clientRows, resumeFromSeq: resumeFromSeq
        )
    }
    func supportsAtomicResync() async -> Bool { false }
    func supportsLivePresentation() async -> Bool { false }
    func relayTelemetrySnapshot() async -> Termmesh_Peer_V1_RelayTelemetry? { nil }
    func listWorkspaces() async -> [Termmesh_Peer_V1_Workspace] { [] }
    func terminateSurface(
        surfaceID: Data
    ) async -> Termmesh_Peer_V1_TerminateSurfaceResult {
        await listSurfaces().contains { $0.surfaceID == surfaceID } ? .failed : .notFound
    }
    func createWorkspace(title: String) async -> Data? { nil }
    func renameWorkspace(id workspaceID: Data, title: String) async -> Bool { false }
    func deleteWorkspace(id workspaceID: Data) async -> Bool { false }
    func handleWorkspaceControl(_ control: Termmesh_Peer_V1_WorkspaceControl) async {}
    func listTeams() async -> [Termmesh_Peer_V1_Team] { [] }
    func meshHostPublicKey() async -> Data? { nil }
    func hostMachineKey() async -> Data? { nil }
    func verifyMeshHostProof(
        _ proof: PeerMeshHostProof, recipient: Data, nonce: Data
    ) async -> PeerMeshHostPrincipal? { nil }
    func callTeamMethod(
        _ method: String, paramsJSON: String, hostPrincipal: PeerMeshHostPrincipal?
    ) async -> Result<String, PeerTeamCallFailure>? {
        await callTeamMethod(method, paramsJSON: paramsJSON)
    }
    func callTeamMethod(
        _ method: String,
        paramsJSON: String
    ) async -> Result<String, PeerTeamCallFailure>? { nil }
    func readSurfaceTranscript(
        surfaceID: Data,
        limit: Int
    ) async -> Result<String, PeerTeamCallFailure>? { nil }
    func supportsSurfaceBackground() async -> Bool { false }
    func supportsMeshSend() async -> Bool { false }
    func supportsMeshReply() async -> Bool { false }
    func receiveMeshReply(paramsJSON: String, hostPrincipal: PeerMeshHostPrincipal) async -> String {
        PeerTeamCall.meshReplyReceipt(paramsJSON: paramsJSON, reason: "reply_unsupported")
    }
    func readClaudeBackground(
        surfaceID: Data,
        sessionID: String?,
        offset: UInt64?
    ) async -> Result<String, PeerTeamCallFailure>? { nil }
    func supportsAgentBackground() async -> Bool { false }
    func readAgentBackground(surfaceID: Data) async -> Result<String, PeerTeamCallFailure>? { nil }
    func readBackgroundLog(
        surfaceID: Data,
        outputPath: String
    ) async -> Result<String, PeerTeamCallFailure>? { nil }
    func resolveTeamLeaderProject(_ projectID: String) async -> String? { nil }
    func callScopedTeamLeaderMethod(
        _ method: String,
        paramsJSON: String,
        teamUUID: String
    ) async -> Result<String, PeerTeamCallFailure>? { nil }
    func observePorts(
        _ request: Termmesh_Peer_V1_PortsObserveRequest,
        attachedSurfaceIDs: Set<Data>
    ) async -> Termmesh_Peer_V1_PortsObserveResponse {
        var response = Termmesh_Peer_V1_PortsObserveResponse()
        response.requestID = request.requestID
        response.availability = .unavailable
        response.errorCode = "unsupported"
        response.errorMessage = "port observation is unavailable"
        return response
    }
    func observePorts(
        _ request: Termmesh_Peer_V1_PortsObserveRequest,
        attachedSurfaceIDs: Set<Data>,
        controlScope: PeerPortControlAuthorizationContext?
    ) async -> Termmesh_Peer_V1_PortsObserveResponse {
        await observePorts(request, attachedSurfaceIDs: attachedSurfaceIDs)
    }
    func supportsPortObservation() async -> Bool { false }
    func forwardPort(
        endpointID: Data,
        ownerGeneration: Data,
        revision: UInt64,
        attachedSurfaceIDs: Set<Data>,
        authenticatedPeerID: Data = Data(),
        surfaceID: Data = Data(),
        attachmentGeneration: Data = Data(),
        readinessLeaseID: Data? = nil
    ) async -> Termmesh_Peer_V1_PortsForwardResponse {
        var response = Termmesh_Peer_V1_PortsForwardResponse()
        response.ok = false
        response.errorCode = "unsupported"
        response.errorMessage = "port forwarding is unavailable"
        return response
    }
    func cancelPortForward(leaseID: Data) async {}
    func supportsPortForwarding() async -> Bool { false }
    func servePort(
        _ request: Termmesh_Peer_V1_PortsServeRequest,
        context: PeerPortShareAuthorizationContext
    ) async -> Termmesh_Peer_V1_PortsServeResponse {
        var response = Termmesh_Peer_V1_PortsServeResponse()
        response.requestID = request.requestID
        response.ok = false
        response.errorCode = "unsupported"
        response.errorMessage = "Tailnet port sharing is unavailable"
        return response
    }
    func supportsPortSharing() async -> Bool { false }
    func supportsAddOriginPane() async -> Bool { false }
    func addOriginPane(
        _ request: Termmesh_Peer_V1_AddOriginPaneRequest
    ) async -> Termmesh_Peer_V1_AddOriginPaneResponse {
        var response = Termmesh_Peer_V1_AddOriginPaneResponse()
        response.requestID = request.requestID
        response.result = .disabled
        return response
    }
}

/// Provider for the list-only case: static surfaces, no attach support.
/// Attaching raises an `attachRejected` to the caller.
public actor StaticSurfaceProvider: PeerSurfaceProvider {
    private var surfaces: [Termmesh_Peer_V1_SurfaceInfo]

    public init(surfaces: [Termmesh_Peer_V1_SurfaceInfo]) {
        self.surfaces = surfaces
    }

    public func listSurfaces() async -> [Termmesh_Peer_V1_SurfaceInfo] {
        surfaces
    }

    public func setSurfaces(_ newValue: [Termmesh_Peer_V1_SurfaceInfo]) async {
        surfaces = newValue
    }

    public func attach(
        surfaceID: Data,
        clientCols: UInt32,
        clientRows: UInt32,
        resumeFromSeq: UInt64
    ) async -> PeerSurfaceAttachment? {
        nil
    }
}

/// Echoes client Input back as PtyData on the same surface. Used by
/// in-process tests to exercise the full attach → input → data path
/// without a real PTY on the provider side.
public actor EchoSurfaceProvider: PeerSurfaceProvider {
    private let surfaces: [Termmesh_Peer_V1_SurfaceInfo]
    private var continuations: [Data: AsyncStream<PtyTapChunk>.Continuation] = [:]
    /// Per-surface running byte offset for `PtyTapChunk.seq`. The echo
    /// path has no drop point, so counting delivered bytes is exact.
    private var echoSeqs: [Data: UInt64] = [:]

    public init(surfaces: [Termmesh_Peer_V1_SurfaceInfo]) {
        self.surfaces = surfaces
    }

    public func listSurfaces() async -> [Termmesh_Peer_V1_SurfaceInfo] {
        surfaces
    }

    public func attach(
        surfaceID: Data,
        clientCols: UInt32,
        clientRows: UInt32,
        resumeFromSeq: UInt64
    ) async -> PeerSurfaceAttachment? {
        // No partial-replay support: the echo path has nothing buffered to
        // cut a resume tail from, so a resume request just gets the usual
        // fresh (empty) attachment like any other.
        guard surfaces.contains(where: { $0.surfaceID == surfaceID }) else { return nil }
        let (stream, continuation) = AsyncStream.makeStream(of: PtyTapChunk.self)
        continuations[surfaceID] = continuation

        let input: @Sendable (Data) async -> Void = { [weak self] bytes in
            await self?.yield(surfaceID: surfaceID, bytes: bytes)
        }
        let detach: @Sendable () async -> Void = { [weak self] in
            await self?.finish(surfaceID: surfaceID)
        }
        return PeerSurfaceAttachment(
            byteStream: stream,
            input: input,
            resize: { _ in },
            workspaceMeta: nil,
            detach: detach
        )
    }

    private func yield(surfaceID: Data, bytes: Data) {
        let seq = echoSeqs[surfaceID] ?? 0
        echoSeqs[surfaceID] = seq &+ UInt64(bytes.count)
        continuations[surfaceID]?.yield(PtyTapChunk(bytes: bytes, seq: seq))
    }

    private func finish(surfaceID: Data) {
        continuations[surfaceID]?.finish()
        continuations.removeValue(forKey: surfaceID)
        echoSeqs.removeValue(forKey: surfaceID)
    }
}

// MARK: - PeerServer

public enum PeerServerError: Error, Equatable {
    /// Another process is already serving this path and answered a connect.
    /// Distinct from `bindFailed`: nothing went wrong at the syscall level —
    /// the path is simply taken, and taking it anyway would strand whoever
    /// holds it.
    case socketInUse(path: String)
    case bindFailed(errno: Int32, message: String)
    case listenFailed(errno: Int32)
    case acceptFailed(errno: Int32)
    case writeBackpressureExceeded
    case writeTimedOut
    case alreadyRunning
    case notRunning
    case noMatchingLeaderSession
    /// The request could not be a leader command whatever machine minted its
    /// grant — oversized, an unknown method, a malformed id. Distinct from
    /// `noMatchingLeaderSession` because a relay hop rejecting a malformed
    /// frame and a relay hop having no session to route through are different
    /// problems, and reporting both as the latter sent an afternoon looking
    /// for a session that was fine.
    case malformedLeaderCommand
    case leaderCallTimedOut
    case leaderSessionClosed
}

public enum PeerReconnectCircuitState: String, Sendable, Equatable {
    case closed
    case cooldown
    case open
}

public struct PeerReconnectCircuit: Sendable, Equatable {
    public static let maxAttempts = 8

    public private(set) var attempts = 0
    public private(set) var cooldowns = 0
    public private(set) var recoveries = 0
    public private(set) var state: PeerReconnectCircuitState = .closed

    public init() {}

    public mutating func nextAttempt() -> (attempt: Int, delaySeconds: Double)? {
        guard state != .open, attempts < Self.maxAttempts else {
            state = .open
            return nil
        }
        attempts += 1
        let delay = attempts == 1 ? 0 : min(30, pow(2, Double(min(attempts - 1, 5))))
        if delay > 0 {
            cooldowns += 1
            state = .cooldown
        }
        return (attempts, delay)
    }

    public mutating func recordFailure() {
        if attempts >= Self.maxAttempts {
            state = .open
        } else if attempts > 0 {
            state = .cooldown
        }
    }

    public mutating func recordRecovery() {
        guard attempts > 0 else { return }
        attempts = 0
        state = .closed
        recoveries += 1
    }
}

public struct PeerServerOutboundEpisodeCounters: Sendable, Equatable {
    public private(set) var overflowEpisodes = 0
    public private(set) var firstOverflow = 0
    public private(set) var secondOverflow = 0
    public private(set) var noResync = 0
    public private(set) var attachmentAborts = 0

    public init() {}

    public mutating func recordOverflow(canResync: Bool, snapshotInstalled: Bool) {
        overflowEpisodes += 1
        if snapshotInstalled {
            secondOverflow += 1
        } else {
            firstOverflow += 1
        }
        if !canResync { noResync += 1 }
    }

    public mutating func recordAttachmentAbort() {
        attachmentAborts += 1
    }
}

public struct PeerServerConfig: Sendable {
    public var hostDisplayName: String
    public var hostAppVersion: String
    public var protocolVersion: String
    public var hostCLIBinDirs: [String]
    /// Where a session owner that outlives this process serves the same
    /// protocol on this machine, or empty when there is none.
    ///
    /// Resolved per Hello rather than fixed at start-up, because at start-up
    /// the answer is not known yet: this server comes up alongside its
    /// machine's session daemon and normally beats it to the socket. A value
    /// decided there is a guess that never gets corrected — and the first
    /// version guessed "yes" every time, so a client planned to come back to a
    /// socket nothing was listening on. Asked at Hello, the question is
    /// answered at the moment it is being asked.
    ///
    /// Empty is the honest default: a host whose sessions end when it does
    /// should say so rather than let a client plan to come back.
    public var resolveSessionHostSocket: @Sendable () -> String

    /// Reads this machine's current load, or nil when it cannot be measured.
    ///
    /// Injected rather than implemented here for two reasons. This module
    /// knows the wire, not the platform — and on a Mac the numbers already
    /// exist: the app's own `term-meshd` samples them for the resource
    /// monitor, so the provider is a lookup rather than a second sampler
    /// competing with the first.
    ///
    /// **A nil provider is a contract, not an omitted sample.** A host with no provider does
    /// not advertise `host.stats.v1` (see `advertisedCapabilities`) and never
    /// starts the push loop, mirroring the daemon, where the test and embedder
    /// constructors leave the host without a monitor and simply never push.
    ///
    /// A CONFIGURED provider returning nil is a different thing, and the
    /// capability stays advertised through it: the host does implement the
    /// frame, and its sampler being late — or its daemon being down for a
    /// while — is not a change in what the host supports. Renegotiating that
    /// per connection would make an attach's advertised feature set depend on
    /// which second it happened in. What a sustained nil must not do is cost
    /// anything, which is what `hostStatsMaxInterval` is for.
    public var hostStatsProvider: (@Sendable () async -> Termmesh_Peer_V1_HostStats?)?

    /// How often the push loop samples. Matches the daemon's monitor tick, so
    /// a viewer sees the same cadence whichever kind of host it is attached to
    /// — `PeerHostStats.staleAfter` on the client is written against it.
    public var hostStatsInterval: Duration = .seconds(2)

    /// The ceiling the push loop backs off to while the provider keeps
    /// answering nil.
    ///
    /// A provider that cannot sample is not always a passing condition — an app
    /// whose daemon is not running answers nil indefinitely — and at the normal
    /// cadence that is a sampling attempt every two seconds, forever, for a
    /// frame nobody will receive. Backing off costs only the delay before the
    /// FIRST sample once the daemon is back; there is nothing to be stale
    /// against in the meantime, because nothing was ever sent. One success
    /// returns the loop to `hostStatsInterval`.
    public var hostStatsMaxInterval: Duration = .seconds(30)

    /// Optional host-side relay counters. Its presence enables host support;
    /// the server calls it only after finding an interested client.
    public var relayTelemetryProvider: (@Sendable () async -> Termmesh_Peer_V1_RelayTelemetry?)?
    public var relayTelemetryInterval: Duration = .seconds(2)

    /// Called with the number of accepted connections each time it changes.
    /// It returns to zero after the server stops and its last session ends. A
    /// connection counts from accept, before its handshake, so a one-shot
    /// probe counts too, for as long as it stays open.
    /// Runs on the server actor, so an embedder that touches UI state hops to
    /// its own actor.
    public var onActiveSessionCountChange: (@Sendable (Int) -> Void)?

    /// Called whenever `PeerServer.inboundSessions()` would answer
    /// differently: a viewer finished its handshake, attached or detached a
    /// surface, resized one, or left. Runs off the main actor.
    public var onInboundSessionsChange: (@Sendable () -> Void)?

    public init(
        hostDisplayName: String = "term-mesh",
        hostAppVersion: String = "0.0.0",
        protocolVersion: String = "1.0.0",
        hostCLIBinDirs: [String] = [],
        resolveSessionHostSocket: @escaping @Sendable () -> String = { "" },
        hostStatsProvider: (@Sendable () async -> Termmesh_Peer_V1_HostStats?)? = nil,
        relayTelemetryProvider: (@Sendable () async -> Termmesh_Peer_V1_RelayTelemetry?)? = nil
    ) {
        self.hostDisplayName = hostDisplayName
        self.hostAppVersion = hostAppVersion
        self.protocolVersion = protocolVersion
        self.hostCLIBinDirs = PeerHostCLIBinDirs.validated(hostCLIBinDirs)
        self.resolveSessionHostSocket = resolveSessionHostSocket
        self.hostStatsProvider = hostStatsProvider
        self.relayTelemetryProvider = relayTelemetryProvider
    }
}

/// A viewer's Resize, with who sent it.
public struct PeerResizeRequest: Sendable, Equatable {
    public let cols: UInt32
    public let rows: UInt32
    /// The viewer's pane had focus: the person is now using that machine,
    /// which the host weighs when the PTY's one size is contested.
    public let claimsAuthority: Bool
    /// What the viewer called itself in its Hello, so the host can say whose
    /// size a shrunken pane is following.
    public let viewerName: String
    /// The viewer installation's peer ID from its Hello. Names are not unique
    /// (every app viewer sends the same default), so this is what tells one
    /// viewer from another. Empty when the viewer sent none.
    public let viewerPeerID: Data
    /// The viewer's user chose the smallest-grid rule: while this viewer is
    /// attached, the PTY takes the smaller of the two sizes whoever typed.
    public let prefersSmallestGrid: Bool

    public init(
        cols: UInt32, rows: UInt32, claimsAuthority: Bool, viewerName: String,
        viewerPeerID: Data = Data(), prefersSmallestGrid: Bool = false
    ) {
        self.cols = cols
        self.rows = rows
        self.claimsAuthority = claimsAuthority
        self.viewerName = viewerName
        self.viewerPeerID = viewerPeerID
        self.prefersSmallestGrid = prefersSmallestGrid
    }
}

/// Goodbye reasons a viewer acts on, not just logs.
public enum PeerGoodbyeReason {
    /// The person at the host ended this viewer's connection. A viewer must
    /// not reconnect on its own after this; its user reconnects explicitly.
    public static let disconnectedByHost = "disconnected by host"
}

/// One surface an inbound viewer has attached, with the size it last asked for.
public struct PeerServerInboundAttachment: Sendable, Equatable {
    public let surfaceID: Data
    /// Zero until the viewer sends its first Resize.
    public let cols: UInt32
    public let rows: UInt32
    /// Whether that Resize claimed size authority (the viewer's pane had focus).
    public let claimedAuthority: Bool
}

/// A machine connected to this host, as named in its Hello.
public struct PeerServerInboundSession: Sendable, Equatable {
    public let id: UUID
    public let clientName: String
    public let clientPeerID: Data
    public let connectedAt: Date
    public let attachments: [PeerServerInboundAttachment]
}

struct PeerPortControlAttachmentScope: Sendable, Equatable {
    let id: Data
    let peerID: Data
    let originalSessionID: UUID
    let surfaceID: Data
    let attachmentGeneration: Data
}

actor PeerPortControlRegistry {
    private struct TokenRecord {
        let scopeID: Data
        let expiresAt: Date
    }

    static let tokenLifetime: TimeInterval = 30
    static let maxActiveScopes = 256
    private var scopes: [Data: PeerPortControlAttachmentScope] = [:]
    private var tokens: [Data: TokenRecord] = [:]
    private var redeemedSessions: [UUID: Data] = [:]
    private var invalidationHandlers: [UUID: @Sendable () async -> Void] = [:]

    func issue(peerID: Data, sessionID: UUID, surfaceID: Data, generation: Data) -> Data? {
        pruneExpiredTokens()
        guard peerID.count == 16, surfaceID.count == 16, generation.count == 16,
              scopes.count < Self.maxActiveScopes, tokens.count < Self.maxActiveScopes else { return nil }
        let scopeID = randomPeerBytes(count: 16)
        let nonce = randomPeerBytes(count: 32)
        scopes[scopeID] = PeerPortControlAttachmentScope(
            id: scopeID, peerID: peerID, originalSessionID: sessionID,
            surfaceID: surfaceID, attachmentGeneration: generation
        )
        tokens[nonce] = TokenRecord(scopeID: scopeID, expiresAt: Date().addingTimeInterval(Self.tokenLifetime))
        return nonce
    }

    func redeem(nonce: Data, peerID: Data, sessionID: UUID) -> PeerPortControlAttachmentScope? {
        pruneExpiredTokens()
        guard nonce.count == 32, peerID.count == 16, redeemedSessions[sessionID] == nil,
              let record = tokens[nonce], record.expiresAt > Date(),
              let scope = scopes[record.scopeID], scope.peerID == peerID,
              scope.originalSessionID != sessionID,
              !redeemedSessions.values.contains(record.scopeID) else { return nil }
        tokens.removeValue(forKey: nonce)
        redeemedSessions[sessionID] = scope.id
        return scope
    }

    func authorize(sessionID: UUID, peerID: Data) -> PeerPortControlAttachmentScope? {
        guard let scopeID = redeemedSessions[sessionID], let scope = scopes[scopeID],
              scope.peerID == peerID else { return nil }
        return scope
    }

    func registerInvalidationHandler(
        sessionID: UUID,
        scopeID: Data,
        handler: @escaping @Sendable () async -> Void
    ) -> Bool {
        guard redeemedSessions[sessionID] == scopeID, scopes[scopeID] != nil else { return false }
        invalidationHandlers[sessionID] = handler
        return true
    }

    func invalidateAttachment(sessionID: UUID, surfaceID: Data, generation: Data) async {
        let ids = scopes.values.filter {
            $0.originalSessionID == sessionID && $0.surfaceID == surfaceID
                && $0.attachmentGeneration == generation
        }.map(\.id)
        for id in ids { await invalidate(scopeID: id) }
    }

    func invalidateOriginalSession(_ sessionID: UUID) async {
        let ids = scopes.values.filter { $0.originalSessionID == sessionID }.map(\.id)
        for id in ids { await invalidate(scopeID: id) }
    }

    func disconnectLane(_ sessionID: UUID) {
        redeemedSessions.removeValue(forKey: sessionID)
        invalidationHandlers.removeValue(forKey: sessionID)
    }

    private func invalidate(scopeID: Data) async {
        scopes.removeValue(forKey: scopeID)
        tokens = tokens.filter { $0.value.scopeID != scopeID }
        let lanes = redeemedSessions.filter { $0.value == scopeID }.map(\.key)
        for lane in lanes {
            redeemedSessions.removeValue(forKey: lane)
            let handler = invalidationHandlers.removeValue(forKey: lane)
            await handler?()
        }
    }

    private func pruneExpiredTokens() {
        let expiredScopeIDs = Set(tokens.values.filter { $0.expiresAt <= Date() }.map(\.scopeID))
        tokens = tokens.filter { $0.value.expiresAt > Date() && scopes[$0.value.scopeID] != nil }
        for scopeID in expiredScopeIDs where !redeemedSessions.values.contains(scopeID) {
            scopes.removeValue(forKey: scopeID)
        }
    }
}

public actor PeerServer {
    public let socketPath: String
    public let config: PeerServerConfig
    private let provider: any PeerSurfaceProvider
    private let teamLeaderControlPlane: PeerTeamLeaderControlPlane
    private let portControlRegistry = PeerPortControlRegistry()
    private var listenerFd: Int32 = -1
    private var acceptTask: Task<Void, Never>?
    /// The machine-load push loop, present only when `config` carries a
    /// provider. See `startHostStatsLoopIfConfigured()`.
    private var hostStatsTask: Task<Void, Never>?
    private var relayTelemetryTask: Task<Void, Never>?
    // Internal (not private) so `@testable import PeerProto` tests can
    // inspect a live session's `hasClientCapability(_:)` after a real
    // handshake — see PeerServerTests.swift. No visibility change outside
    // the package: external consumers still only see the `public` members.
    var activeSessions: [PeerServerSession] = []

    public init(
        socketPath: String,
        provider: any PeerSurfaceProvider,
        config: PeerServerConfig = PeerServerConfig(),
        teamLeaderControlPlane: PeerTeamLeaderControlPlane = .shared
    ) {
        self.socketPath = socketPath
        self.provider = provider
        self.config = config
        self.teamLeaderControlPlane = teamLeaderControlPlane
    }

    public func start() throws {
        guard listenerFd < 0 else { throw PeerServerError.alreadyRunning }
        try Self.prepareSocketParentDirectory(for: socketPath)
        // A socket file here may be a leftover — or another live server. Ask
        // before removing it.
        //
        // This used to unlink unconditionally, on the assumption that anything
        // present was stale. When it was not, the running server kept a
        // listener bound to an unlinked inode: still accepting on the fd it
        // already had, unreachable to anything that dialled the path. Nothing
        // failed and nothing said so. A `--tag` build did exactly this to the
        // installed app, and a viewer then held an established mirror to one
        // process while every new attach landed in the other.
        //
        // Refusing is the honest outcome. Whoever is already serving keeps
        // serving, and the second start reports why it did not.
        if Self.isSocketAlive(atPath: socketPath) {
            throw PeerServerError.socketInUse(path: socketPath)
        }
        // Now it really is stale (or absent) — an old entry would make bind fail.
        unlink(socketPath)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        if fd < 0 {
            throw PeerServerError.bindFailed(errno: errno, message: "socket() failed")
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
        let pathBytes = Array(socketPath.utf8)
        guard pathBytes.count < maxPathLen else {
            close(fd)
            throw PeerServerError.bindFailed(
                errno: ENAMETOOLONG,
                message: "socket path exceeds \(maxPathLen - 1) bytes"
            )
        }
        // Copy path into sun_path (leaves trailing zeros).
        withUnsafeMutablePointer(to: &addr.sun_path) { tuplePtr in
            tuplePtr.withMemoryRebound(to: CChar.self, capacity: maxPathLen) { cPtr in
                for (i, byte) in pathBytes.enumerated() {
                    cPtr[i] = CChar(bitPattern: byte)
                }
            }
        }

        // Tight umask so the socket file is created at 0600 from the
        // start, eliminating the bind→chmod TOCTOU window where a
        // racing local connect() could reach the listener before the
        // explicit chmod below lands. Restored immediately on the
        // success and error paths so other threads doing concurrent
        // bind() / open() aren't affected longer than this syscall.
        let prevUmask = umask(0o077)
        let bindResult = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        umask(prevUmask)
        if bindResult != 0 {
            let err = errno
            close(fd)
            throw PeerServerError.bindFailed(errno: err, message: "bind() failed")
        }
        // Belt-and-braces: even with the tight umask, normalize the
        // socket file's mode to 0600 in case a future code path or
        // umask quirk lets it land permissive.
        chmod(socketPath, 0o600)

        if listen(fd, 8) != 0 {
            let err = errno
            close(fd)
            throw PeerServerError.listenFailed(errno: err)
        }

        // Non-blocking listener so accept() doesn't stall the accept loop
        // when DispatchSource fires spuriously. Accept errors with EAGAIN
        // are then a normal "no pending connection" signal we skip over.
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        listenerFd = fd
        let myConfig = config
        let myProvider = provider
        let myTeamLeaderControlPlane = teamLeaderControlPlane
        let myPortControlRegistry = portControlRegistry
        let myFd = fd
        acceptTask = Task { [weak self] in
            await Self.runAcceptLoop(
                fd: myFd,
                config: myConfig,
                provider: myProvider,
                teamLeaderControlPlane: myTeamLeaderControlPlane,
                portControlRegistry: myPortControlRegistry,
                server: self
            )
        }
        startHostStatsLoopIfConfigured()
        startRelayTelemetryLoopIfConfigured()
    }

    /// Starts the machine-load push loop, or does nothing when this host has
    /// no way to measure itself. A host without a provider stays silent AND
    /// stops claiming `host.stats.v1` — the two go together.
    private func startHostStatsLoopIfConfigured() {
        guard config.hostStatsProvider != nil else { return }
        let interval = config.hostStatsInterval
        let maxInterval = config.hostStatsMaxInterval
        hostStatsTask = Task { [weak self] in
            // Grows only while the provider cannot answer. See
            // `hostStatsMaxInterval`: an app whose daemon is not running
            // answers nil for as long as that is true, and retrying every two
            // seconds forever is the cost this avoids.
            var delay = interval
            while !Task.isCancelled {
                // Sleep first: a client that has just connected is still
                // finishing its handshake, and a sample sent into that is
                // dropped by `pushHostStats`'s `state == .ready` guard anyway.
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let self else { return }
                let outcome = await self.pushHostStatsSample()
                switch outcome {
                case .pushed, .noInterestedClients:
                    // Nobody watching is not a failure to measure, so it must
                    // not slow the cadence for the client that attaches next.
                    delay = interval
                case .unavailable:
                    delay = min(maxInterval, delay * 2)
                }
            }
        }
    }

    private func startRelayTelemetryLoopIfConfigured() {
        guard config.relayTelemetryProvider != nil else { return }
        let interval = config.relayTelemetryInterval
        relayTelemetryTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                await self.pushRelayTelemetrySample()
            }
        }
    }

    /// Whether something is listening on `path` right now.
    ///
    /// A connect, not a stat: the file existing says nothing — a crashed
    /// server leaves its entry behind, and clearing that entry is exactly what
    /// the unlink in `start()` is for. Only a completed connect separates
    /// "stale file" from "live server".
    ///
    /// `false` on any error, including a path too long to express. The caller
    /// then goes on to bind and gets a real diagnosis from the kernel instead
    /// of a refusal invented here.
    static func isSocketAlive(atPath path: String) -> Bool {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
        let pathBytes = Array(path.utf8)
        guard pathBytes.count < maxPathLen else { return false }
        withUnsafeMutablePointer(to: &addr.sun_path) { tuplePtr in
            tuplePtr.withMemoryRebound(to: CChar.self, capacity: maxPathLen) { cPtr in
                for (i, byte) in pathBytes.enumerated() {
                    cPtr[i] = CChar(bitPattern: byte)
                }
            }
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return withUnsafePointer(to: &addr) { ptr -> Bool in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
    }

    public func stop() async {
        hostStatsTask?.cancel()
        hostStatsTask = nil
        relayTelemetryTask?.cancel()
        relayTelemetryTask = nil
        acceptTask?.cancel()
        acceptTask = nil
        if listenerFd >= 0 {
            close(listenerFd)
            listenerFd = -1
        }
        unlink(socketPath)
        // Close any still-running sessions.
        for session in activeSessions {
            await session.close()
        }
        let hadSessions = !activeSessions.isEmpty
        activeSessions.removeAll()
        if hadSessions {
            config.onActiveSessionCountChange?(0)
        }
    }

    fileprivate func sessionFinished(_ session: PeerServerSession) {
        let before = activeSessions.count
        activeSessions.removeAll { $0 === session }
        if activeSessions.count != before {
            config.onActiveSessionCountChange?(activeSessions.count)
            config.onInboundSessionsChange?()
        }
    }

    /// Ends every connection one viewer machine holds on the host's say-so.
    /// A viewer opens one connection per pane plus one per mirrored
    /// workspace, so ending only one of them leaves the rest attached. The
    /// Goodbye is what keeps each from treating this as a dropped socket and
    /// reconnecting by itself. Returns how many connections were ended.
    @discardableResult
    public func disconnectInbound(peerID: Data) async -> Int {
        guard !peerID.isEmpty else { return 0 }
        var targets: [PeerServerSession] = []
        for session in activeSessions where await session.inboundSnapshot()?.clientPeerID == peerID {
            targets.append(session)
        }
        for session in targets {
            await session.endByHost()
        }
        return targets.count
    }

    /// Connected viewers that completed the handshake. A connection still
    /// authenticating has no name yet and is left out.
    public func inboundSessions() async -> [PeerServerInboundSession] {
        var result: [PeerServerInboundSession] = []
        for session in activeSessions {
            if let snapshot = await session.inboundSnapshot() {
                result.append(snapshot)
            }
        }
        return result
    }

    /// Atomic capacity-check + insert. The previous "canAcceptSession()
    /// then register()" pair allowed a TOCTOU window where two concurrent
    /// accepts could both see capacity and both register, pushing
    /// `activeSessions` past `maxPeerServerSessions`. Doing both inside
    /// the same actor-isolated call eliminates that race.
    fileprivate func tryRegister(_ session: PeerServerSession) -> Bool {
        guard activeSessions.count < maxPeerServerSessions else {
            PeerServerDiagnostics.record(
                "session-rejected reason=capacity active=\(activeSessions.count) max=\(maxPeerServerSessions)"
            )
            return false
        }
        activeSessions.append(session)
        config.onActiveSessionCountChange?(activeSessions.count)
        return true
    }

    /// Push a `WorkspaceLayoutChanged` update to every connected
    /// session. Callers (term-mesh.app's PeerDebugServerCoordinator)
    /// invoke this when bonsplit reports a layout change so attached
    /// clients can patch their local NSSplitView trees.
    public func broadcastWorkspaceLayoutChanged(
        workspaceID: Data,
        layout: Termmesh_Peer_V1_WorkspaceLayout
    ) async {
        for session in activeSessions {
            try? await session.pushWorkspaceLayoutChanged(workspaceID: workspaceID, layout: layout)
        }
    }

    /// Push a `WorkspaceRemoved` update to every connected session.
    /// Callers (term-mesh.app's `PeerHostCoordinator`) invoke this
    /// once a workspace is actually gone — via a peer
    /// `DeleteWorkspaceRequest` or a host-local UI close (Cmd+W,
    /// sidebar close) — so already-attached clients drop it from their
    /// roster without polling `ListWorkspaces`.
    public func broadcastWorkspaceRemoved(workspaceID: Data) async {
        for session in activeSessions {
            try? await session.pushWorkspaceRemoved(workspaceID: workspaceID)
        }
    }

    /// What one tick of the push loop achieved, so the loop can tell "nobody
    /// is watching" apart from "this host cannot measure itself right now".
    /// Only the latter backs the cadence off.
    enum HostStatsTickOutcome {
        case pushed
        case noInterestedClients
        case unavailable
    }

    /// Sample this machine once and hand the result to every connected
    /// session.
    ///
    /// One sample per tick regardless of how many interested peers are attached: the
    /// reading describes the machine, not the connection, and sampling per
    /// session would make the cost of being watched grow with the number of
    /// watchers.
    @discardableResult
    private func pushHostStatsSample() async -> HostStatsTickOutcome {
        guard let provider = config.hostStatsProvider else { return .unavailable }
        var interestedSessions: [PeerServerSession] = []
        for session in activeSessions {
            if await session.hasClientCapability(PeerCapability.hostStatsV1) {
                interestedSessions.append(session)
            }
        }
        guard !interestedSessions.isEmpty else { return .noInterestedClients }
        guard let stats = await provider() else { return .unavailable }
        for session in interestedSessions {
            try? await session.pushHostStats(stats)
        }
        return .pushed
    }

    private func pushRelayTelemetrySample() async {
        guard let provider = config.relayTelemetryProvider else { return }
        var interested: [PeerServerSession] = []
        for session in activeSessions where await session.hasClientCapability(PeerCapability.relayTelemetryV1) {
            interested.append(session)
        }
        guard !interested.isEmpty, let hostSample = await provider() else { return }
        for session in interested {
            var sample = await session.overlayInputPathTelemetry(hostSample)
            let transport = await session.relayTransportSnapshot()
            sample.transportEagainCount = transport.eagainCount
            sample.transportWaitNsTotal = transport.waitNsTotal
            sample.transportWaitNsMax = transport.waitNsMax
            sample.transportTimeoutCount = transport.timeoutCount
            try? await session.pushRelayTelemetry(sample)
        }
    }

    /// Publish one complete roster to sidebar-only subscribers. This is kept
    /// separate from layout pushes: mirror sessions can continue receiving
    /// their focused layout stream without paying for a full roster on every
    /// divider drag, while a sidebar sees additions/removals immediately.
    public func broadcastWorkspaceListChanged(
        _ workspaces: [Termmesh_Peer_V1_Workspace]
    ) async {
        for session in activeSessions {
            try? await session.pushWorkspaceListChanged(workspaces)
        }
    }

    /// Route a command from a leader process running on this host back to the
    /// viewer that owns the team. The viewer's stable peer id is part of the
    /// grant environment, so an unrelated connected peer can never receive
    /// the request.
    public func callTeamLeader(
        _ request: Termmesh_Peer_V1_TeamLeaderCommandRequest,
        targetPeerID: Data,
        timeoutSeconds: TimeInterval = 10
    ) async throws -> Termmesh_Peer_V1_TeamLeaderCommandResponse {
        for session in activeSessions
        where await session.canRouteTeamLeaderCommand(to: targetPeerID) {
            return try await session.callTeamLeader(
                request,
                timeoutSeconds: timeoutSeconds
            )
        }
        throw PeerServerError.noMatchingLeaderSession
    }

    private static func runAcceptLoop(
        fd: Int32,
        config: PeerServerConfig,
        provider: any PeerSurfaceProvider,
        teamLeaderControlPlane: PeerTeamLeaderControlPlane,
        portControlRegistry: PeerPortControlRegistry,
        server: PeerServer?
    ) async {
        let queue = DispatchQueue(label: "term-mesh.peer.server.accept", qos: .userInitiated)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)

        // Funnel readiness events into an AsyncStream so the loop is driven
        // by structured concurrency rather than by a blocking accept().
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        source.setEventHandler { continuation.yield() }
        source.setCancelHandler { continuation.finish() }
        source.resume()
        defer { source.cancel() }

        for await _ in stream {
            if Task.isCancelled { break }
            var addr = sockaddr_un()
            var len = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFd = withUnsafeMutablePointer(to: &addr) { ptr -> Int32 in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saddr in
                    accept(fd, saddr, &len)
                }
            }
            if clientFd < 0 {
                let acceptErrno = errno
                if acceptErrno == EAGAIN || acceptErrno == EWOULDBLOCK { continue }
                let fdPressure = acceptErrno == EMFILE || acceptErrno == ENFILE
                PeerServerDiagnostics.record(
                    "accept-error errno=\(acceptErrno) class=\(fdPressure ? "fd-pressure" : "listener")"
                )
                if fdPressure {
                    try? await Task.sleep(for: .milliseconds(100))
                    continue
                }
                break
            }
            // Gate on uid + server existence before allocating a Connection;
            // these raw-fd paths still need an explicit `close(clientFd)`
            // because no holder has taken ownership of the fd yet.
            guard Self.clientHasSameUser(fd: clientFd) else {
                close(clientFd)
                continue
            }
            guard let server else {
                close(clientFd)
                continue
            }
            // Hand fd ownership to the RAII holder inside the actor *first*,
            // so any subsequent failure path (capacity reject, dropped Task)
            // still reclaims the fd via the holder's deinit. Without this,
            // a bare clientFd held only by a closure that never runs leaks
            // the descriptor for the lifetime of the process.
            let connection = AcceptedUnixConnection(fd: clientFd)
            let session = PeerServerSession(
                connection: connection,
                config: config,
                provider: provider,
                teamLeaderControlPlane: teamLeaderControlPlane,
                portControlRegistry: portControlRegistry,
                onEnded: { await server.sessionFinished($0) }
            )
            guard await server.tryRegister(session) else {
                // Cap reached. Explicit close keeps the fd recovery
                // observable in lsof immediately rather than waiting on
                // ARC + deinit.
                await connection.close()
                continue
            }
            Task {
                await session.run()
                await server.sessionFinished(session)
            }
        }
    }

    private static func prepareSocketParentDirectory(for socketPath: String) throws {
        let parent = URL(fileURLWithPath: socketPath).deletingLastPathComponent()
        guard !parent.path.isEmpty, parent.path != "/" else { return }
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: parent.path, isDirectory: &isDirectory)
        if !exists {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        } else if !isDirectory.boolValue {
            throw PeerServerError.bindFailed(errno: ENOTDIR, message: "socket parent is not a directory")
        }
        // Resolve the directory we'll actually be binding under, then
        // decide what level of hardening to apply. Use `stat()` (which
        // follows symlinks) instead of `lstat` because system paths
        // like macOS's `/tmp` are themselves symlinks (`/tmp` →
        // `/private/tmp`) — `lstat` would incorrectly flag those as
        // "not a directory."
        var st = stat()
        guard stat(parent.path, &st) == 0 else {
            throw PeerServerError.bindFailed(
                errno: errno,
                message: "stat failed on socket parent \(parent.path)"
            )
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            throw PeerServerError.bindFailed(
                errno: ENOTDIR,
                message: "socket parent \(parent.path) is not a directory"
            )
        }
        let myUid = getuid()
        let isOurOwn = st.st_uid == myUid
        // Sticky-bit world-writable directories (e.g. /tmp itself,
        // mode 01777) get their security from the kernel's sticky-bit
        // semantics — only the file's owner or root can unlink/rename
        // entries — so we don't need to own the directory ourselves
        // when binding inside one. The socket file's own 0600 mode is
        // what gates other users.
        let isStickyTmp = (st.st_mode & UInt16(S_ISVTX)) != 0
        if isOurOwn {
            // Tighten mode unconditionally — a directory we just
            // created with umask 0077 lands at 0700 already, but a
            // pre-existing one we own may be looser. Idempotent.
            if (st.st_mode & 0o777) != 0o700 {
                chmod(parent.path, 0o700)
            }
        } else if isStickyTmp {
            // System tmp dir (sticky-bit). Trust the kernel; bind on.
        } else {
            // Pre-existing directory at our expected path that's
            // neither ours nor a sticky-bit world dir — most likely
            // an attacker-controlled drop-in.
            throw PeerServerError.bindFailed(
                errno: EPERM,
                message: "socket parent \(parent.path) not owned by uid \(myUid) (got \(st.st_uid)); refusing to use it"
            )
        }
    }

    private static func clientHasSameUser(fd: Int32) -> Bool {
        #if canImport(Darwin)
        var cred = xucred()
        var credLen = socklen_t(MemoryLayout<xucred>.size)
        let result = getsockopt(fd, SOL_LOCAL, LOCAL_PEERCRED, &cred, &credLen)
        return result == 0 && cred.cr_uid == getuid()
        #else
        return true
        #endif
    }
}

// MARK: - AcceptedUnixConnection

/// RAII fd owner. Guarantees the accepted unix socket fd is closed
/// exactly once, even on code paths that drop the owning actor without
/// an explicit `close()` call (Task spawn failure, capacity reject,
/// stop() racing accept, etc.). Without this, a leaked `AcceptedUnixConnection`
/// would hold the fd for the lifetime of the process — observed as 87+ unix
/// FDs accumulating on `peer.sock` until the per-process maxfiles cap of 256
/// was hit and `accept()` started silently dropping new clients.
///
/// Lock-guarded close is idempotent and safe to invoke both from the
/// actor's `close()` and from the nonisolated `deinit`.
final class UnixFdHolder: @unchecked Sendable {
    let fd: Int32
    private let lock = NSLock()
    private var didClose = false

    init(fd: Int32) {
        self.fd = fd
    }

    var isClosed: Bool {
        lock.lock(); defer { lock.unlock() }
        return didClose
    }

    func close() {
        lock.lock()
        let already = didClose
        didClose = true
        lock.unlock()
        if !already {
            Darwin.close(fd)
        }
    }

    deinit { close() }
}

/// Async wrapper around an accepted client fd. Uses DispatchSourceRead
/// for readability notifications + plain POSIX read/write for the actual
/// I/O so the "return as soon as some bytes are available" semantics
/// match what `PeerSession.readFrame` expects. DispatchIO's batched
/// streaming model blocks until its target length is filled, which
/// deadlocks our protocol loop.
///
/// The fd is owned by a `UnixFdHolder` so dropping this actor without
/// an explicit close still reclaims the descriptor.
actor AcceptedUnixConnection {
    struct RelayTransportSnapshot: Sendable, Equatable {
        var eagainCount: UInt64 = 0
        var waitNsTotal: UInt64 = 0
        var waitNsMax: UInt64 = 0
        var timeoutCount: UInt64 = 0
    }
    private let holder: UnixFdHolder
    private let queue: DispatchQueue
    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private let maxPendingWrites: Int
    private let writeTimeoutSeconds: TimeInterval
    private var relayTransport = RelayTransportSnapshot()

    var hasPendingRead: Bool { readSource != nil }

    init(
        fd: Int32,
        maxPendingWrites: Int = 8,
        writeTimeoutSeconds: TimeInterval = 5
    ) {
        self.holder = UnixFdHolder(fd: fd)
        self.queue = DispatchQueue(label: "term-mesh.peer.server.conn.\(fd)", qos: .userInitiated)
        self.maxPendingWrites = max(1, maxPendingWrites)
        self.writeTimeoutSeconds = max(0.05, writeTimeoutSeconds)
        // Make fd non-blocking so read/write return EAGAIN instead of
        // sleeping; the readiness sources wake us when the kernel has work.
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }

    /// Return the next chunk of bytes the peer has sent, or empty Data on
    /// EOF. Matches PeerSession.readFrame's "keep reading until a frame
    /// decodes" loop.
    func read() async throws -> Data {
        try Task.checkCancellation()
        if holder.isClosed { return Data() }
        while !holder.isClosed {
            try Task.checkCancellation()
            // Try a non-blocking read first. If bytes are already sitting
            // in the kernel, skip the DispatchSource round-trip.
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            let n = buffer.withUnsafeMutableBufferPointer { bp -> Int in
                Darwin.read(holder.fd, bp.baseAddress, bp.count)
            }
            if n > 0 {
                return Data(buffer.prefix(n))
            }
            if n == 0 {
                close()
                return Data() // EOF
            }
            if errno == EAGAIN || errno == EWOULDBLOCK {
                try await waitForReadable()
                continue
            }
            if errno == EINTR {
                continue
            }
            throw PeerServerError.acceptFailed(errno: errno)
        }
        return Data()
    }

    private func waitForReadable() async throws {
        try Task.checkCancellation()
        guard !holder.isClosed else { return }
        let fd = self.holder.fd
        let queue = self.queue
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        let resumed = AtomicFlag()
        readSource = source
        defer {
            source.cancel()
            if readSource === source { readSource = nil }
        }
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                source.setEventHandler {
                    if resumed.setOnce() {
                        source.cancel()
                        cont.resume()
                    }
                }
                source.setCancelHandler {
                    if resumed.setOnce() {
                        cont.resume()
                    }
                }
                source.resume()
            }
        }, onCancel: {
            source.cancel()
        })
        try Task.checkCancellation()
    }

    private func waitForWritable(until deadline: TimeInterval) async throws {
        guard !holder.isClosed else { return }
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0 else { throw PeerServerError.writeTimedOut }
        let source = DispatchSource.makeWriteSource(fileDescriptor: holder.fd, queue: queue)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let resumed = AtomicFlag()
        writeSource = source
        defer {
            source.cancel()
            timer.cancel()
            if writeSource === source { writeSource = nil }
        }
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                source.setEventHandler {
                    if resumed.setOnce() {
                        timer.cancel()
                        cont.resume()
                    }
                }
                source.setCancelHandler {
                    if resumed.setOnce() {
                        timer.cancel()
                        cont.resume()
                    }
                }
                let nanoseconds = UInt64(min(remaining * 1_000_000_000, Double(Int.max)))
                timer.schedule(deadline: .now() + .nanoseconds(Int(nanoseconds)))
                timer.setEventHandler {
                    if resumed.setOnce() {
                        source.cancel()
                        cont.resume(throwing: PeerServerError.writeTimedOut)
                    }
                }
                source.resume()
                timer.resume()
            }
        }, onCancel: {
            source.cancel()
            timer.cancel()
        })
    }

    /// Serializes whole frames across concurrent writers.
    ///
    /// This is not an optimization — it is what keeps the wire parseable.
    /// The loop below suspends when the socket buffer is full (EAGAIN),
    /// and `actor` isolation does NOT survive a suspension: another task
    /// could enter `write` and interleave its bytes into the middle of a
    /// half-written frame. The client then reads a length prefix at the
    /// wrong offset — observed as
    /// `frameTooLarge(size: 1685024303)`, which is the ASCII "/nod" of a
    /// `node_modules` path from the very PTY output being relayed.
    ///
    /// EAGAIN needs a full socket buffer, so this only bites under a heavy
    /// output flood — where several writers (PTY data, Pong, HostStats)
    /// are also most likely to overlap. Wait on kernel write readiness
    /// instead of polling so a busy host does not add scheduler delay to
    /// every blocked frame.
    private var writeInFlight = false
    private var writeWaiters: [CheckedContinuation<Void, Never>] = []

    private func acquireWriteSlot() async throws {
        guard writeInFlight else {
            writeInFlight = true
            return
        }
        guard writeWaiters.count < maxPendingWrites else {
            // Each caller already owns its encoded protobuf frame. Bounding
            // the waiter count therefore bounds retained frame bytes too.
            throw PeerServerError.writeBackpressureExceeded
        }
        await withCheckedContinuation { continuation in
            writeWaiters.append(continuation)
        }
        // Ownership was handed over by `releaseWriteSlot`; `writeInFlight`
        // deliberately stays true across the handoff so no third writer can
        // slip in between the resume and this frame's first byte.
    }

    private func releaseWriteSlot() {
        if holder.isClosed {
            // Timeout closes the fd directly from the active writer. Drain
            // every queued frame here as well as in `close()` so cancellation
            // and timeout do not depend on an actor-scheduling handoff chain.
            let waiters = writeWaiters
            writeWaiters.removeAll()
            writeInFlight = false
            for waiter in waiters { waiter.resume() }
            return
        }
        if writeWaiters.isEmpty {
            writeInFlight = false
        } else {
            writeWaiters.removeFirst().resume()
        }
    }

    func write(_ data: Data) async throws {
        if holder.isClosed { return }
        try Task.checkCancellation()
        try await acquireWriteSlot()
        defer { releaseWriteSlot() }
        if holder.isClosed { return }
        let bytes = Array(data)
        var offset = 0
        var remaining = bytes.count
        let deadline = ProcessInfo.processInfo.systemUptime + writeTimeoutSeconds
        while remaining > 0 {
            try Task.checkCancellation()
            if holder.isClosed { return }
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                relayTransport.timeoutCount &+= 1
                PeerServerDiagnostics.record(
                    "write-timeout fd=\(holder.fd) bytes=\(bytes.count) eagain=\(relayTransport.eagainCount)"
                )
                close()
                throw PeerServerError.writeTimedOut
            }
            let n = bytes.withUnsafeBytes { bp -> Int in
                let base = bp.baseAddress!.advanced(by: offset)
                return Darwin.write(holder.fd, base, remaining)
            }
            if n > 0 {
                offset += n
                remaining -= n
                continue
            }
            if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                // Suspension point. Safe only because `acquireWriteSlot`
                // above guarantees this task owns the socket until the
                // frame is fully written — see the note on that method.
                relayTransport.eagainCount &+= 1
                let waitStart = DispatchTime.now().uptimeNanoseconds
                do {
                    try await waitForWritable(until: deadline)
                } catch PeerServerError.writeTimedOut {
                    relayTransport.timeoutCount &+= 1
                    PeerServerDiagnostics.record(
                        "write-timeout fd=\(holder.fd) bytes=\(bytes.count) eagain=\(relayTransport.eagainCount)"
                    )
                    close()
                    throw PeerServerError.writeTimedOut
                }
                let elapsed = DispatchTime.now().uptimeNanoseconds &- waitStart
                relayTransport.waitNsTotal &+= elapsed
                relayTransport.waitNsMax = max(relayTransport.waitNsMax, elapsed)
                continue
            }
            if n < 0 && errno == EINTR { continue }
            let writeErrno = errno
            PeerServerDiagnostics.record(
                "write-error fd=\(holder.fd) bytes=\(bytes.count) errno=\(writeErrno)"
            )
            throw PeerServerError.acceptFailed(errno: writeErrno)
        }
    }

    func relayTransportSnapshot() -> RelayTransportSnapshot { relayTransport }

    func close() {
        readSource?.cancel()
        holder.close()
        writeSource?.cancel()
        // A closed fd makes every queued frame obsolete. Wake all bounded
        // waiters now instead of handing the slot through one by one; each
        // observes holder.isClosed before touching the wire.
        let waiters = writeWaiters
        writeWaiters.removeAll()
        writeInFlight = false
        for waiter in waiters { waiter.resume() }
    }
}

/// Tiny atomic flag for single-shot continuation guards. Not a full
/// lock — just avoids double-resume when two source handlers race.
private final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func setOnce() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

// MARK: - PtyDataCoalescer

/// Batches `pumpByteStream`'s per-chunk PTY output into fewer, larger
/// `PtyData` sends (Phase P7). Before this, Ghostty's PTY tap firing
/// "thousands of times per second" (`PtyTapHub.broadcast` —
/// `Sources/GhosttyPaneSurfaceProvider.swift`) meant one Envelope encode +
/// framed `write()` syscall per chunk, with no batching at all.
///
/// Leading-edge coalescing — same idea as `RelayResizeCoalescer`
/// (`Sources/PeerRelaySession.swift:311-356`) but with a zero-latency
/// first send instead of always waiting out the delay: the first chunk
/// after an idle period is sent unbuffered immediately (an isolated
/// keystroke echo incurs no added latency), which also arms a short
/// collection window. Chunks that arrive while the window is armed are
/// merged into one payload and flushed when the window elapses or the
/// byte cap is hit, whichever comes first. A non-empty window flush
/// re-arms immediately (hitting the window/cap with bytes still pending
/// is itself evidence the source is still producing), so a sustained
/// burst settles into roughly one send per window instead of reverting
/// to a fresh unbuffered send for every single chunk.
///
/// Transport-layer batching only — this changes send *cadence*, never
/// content or ordering. Every byte submitted leaves via `send` in the
/// same order it arrived, just grouped into fewer envelopes. The client
/// re-parses the reassembled byte stream regardless of how the sender
/// chunked it (`sendPeerInputBytes`'s ESC/bracketed-paste state machine
/// lives on the separate client→host *input* path), so merging frames
/// here cannot desync it — see the P7 proposal's forbidden-contract audit
/// (`docs/peer-perf-proposal.md` §P7, F1-F4: disjoint code paths).
public actor PtyDataCoalescer {
    /// Default coalescing window. P7 spec range is 4-8ms; 6ms is the
    /// midpoint — short enough that even a chunk that waits out the full
    /// window adds imperceptible latency to typing echo.
    public static let defaultWindowMs: UInt64 = 6
    /// Default forced-flush byte cap. Matches `PtyTapHub.replayCapacityBytes`
    /// / Rust's `REPLAY_CAPACITY_BYTES` (64KB) so one coalesced frame never
    /// exceeds one replay buffer's worth of bytes (P7 proposal audit note
    /// on sizing this against the replay ring's double-clone cost).
    public static let defaultMaxBytes = 64 * 1024

    private let windowNs: UInt64
    private let maxBytes: Int
    private let send: @Sendable (Data, UInt64, [PtyTapCallback]) async -> Bool
    private let onFailure: @Sendable () async -> Void

    private var armed = false
    private var pending = Data()
    private var pendingStartSeq: UInt64 = 0
    private var pendingCallbackEvents: [PtyTapCallback] = []
    private var flushTask: Task<Void, Never>?
    private var stopped = false
    // Sends run one at a time, in the order they were started. A send
    // suspends inside the actor, so without this a window flush still
    // writing could be overtaken by `flushRemaining()` (the writer then sent
    // a GridSnapshot ahead of older PtyData) or by a cap flush.
    private var sending = false
    private var sendWaiters: [CheckedContinuation<Void, Never>] = []

    /// - Parameters:
    ///   - windowMs: coalescing window once armed by a leading-edge send.
    ///   - maxBytes: forced-flush cap, checked after every submitted chunk.
    ///   - send: performs the actual framed send for one merged payload
    ///     starting at byte offset `startSeq`. Returns `false` on failure
    ///     (e.g. connection gone); the coalescer then stops permanently,
    ///     mirroring `pumpByteStream`'s original catch-and-return.
    public init(
        windowMs: UInt64 = PtyDataCoalescer.defaultWindowMs,
        maxBytes: Int = PtyDataCoalescer.defaultMaxBytes,
        send: @escaping @Sendable (Data, UInt64, [PtyTapCallback]) async -> Bool,
        onFailure: @escaping @Sendable () async -> Void = {}
    ) {
        self.windowNs = windowMs * 1_000_000
        self.maxBytes = maxBytes
        self.send = send
        self.onFailure = onFailure
    }

    public init(
        windowMs: UInt64 = PtyDataCoalescer.defaultWindowMs,
        maxBytes: Int = PtyDataCoalescer.defaultMaxBytes,
        send: @escaping @Sendable (Data, UInt64) async -> Bool,
        onFailure: @escaping @Sendable () async -> Void = {}
    ) {
        self.init(windowMs: windowMs, maxBytes: maxBytes,
                  send: { bytes, seq, _ in await send(bytes, seq) }, onFailure: onFailure)
    }

    /// Submit one chunk as it arrives from the byte producer. `startSeq`
    /// is the running byte-offset counter's value BEFORE this chunk (the
    /// caller advances its own counter by `bytes.count` after calling
    /// this) — `PtyData.byteSeq` marks "offset of this payload's first
    /// byte" both before and after coalescing, so a merged frame's seq is
    /// simply its first constituent chunk's seq; no receiver-visible
    /// change to the field's meaning (confirmed against
    /// `proto/peer/v1/peer.proto:311` and `PeerSessionDemux.route` — seq
    /// is carried through as opaque metadata, never used for a per-chunk
    /// contiguity assert on either side, so merging chunks under this
    /// semantic is safe).
    /// Returns `false` once the coalescer has permanently stopped (a
    /// prior send failed) — the caller should stop pumping.
    @discardableResult
    public func submit(
        _ bytes: Data,
        startSeq: UInt64,
        callbackEvents: [PtyTapCallback] = []
    ) async -> Bool {
        guard !stopped else { return false }
        guard !bytes.isEmpty else { return true }

        guard armed else {
            // Idle → active: send unbuffered (leading edge) so an
            // isolated write incurs zero coalescing delay, then arm the
            // window to catch whatever follows within it.
            guard await sendInOrder(bytes, startSeq, callbackEvents) else {
                await fail()
                return false
            }
            arm()
            return true
        }

        if pending.isEmpty { pendingStartSeq = startSeq }
        pendingCallbackEvents.append(contentsOf: callbackEvents)
        pending.append(bytes)
        guard pending.count >= maxBytes else { return true }

        // Byte cap hit mid-window: flush now instead of waiting out the
        // rest of the window, then keep coalescing — hitting the cap is
        // itself evidence the burst is still ongoing. Checked AFTER the
        // append (not pre-split), so a flushed frame can exceed `maxBytes`
        // by up to one chunk's worth in the worst case — deliberately not
        // pre-emptively splitting a single incoming chunk to shave that
        // off, since real PTY reads are far smaller than the 64KB default
        // cap in practice. The cap's job is bounding unbounded growth
        // during a sustained burst, not guaranteeing an exact ceiling.
        flushTask?.cancel()
        flushTask = nil
        guard await flushLocked() else { return false }
        arm()
        return true
    }

    /// Drains any buffered-but-unflushed bytes immediately, bypassing the
    /// window. Callers MUST await this before discarding the coalescer
    /// (stream finished, cancelled, or a send failed) so in-flight
    /// coalesced bytes are never silently lost on pane/session teardown —
    /// see `pumpByteStream`'s call site for why this alone covers every
    /// teardown path.
    /// Also waits for a send that started earlier and is still writing, so
    /// whatever the caller sends next lands after every byte submitted so far.
    @discardableResult
    public func flushRemaining() async -> Bool {
        guard !stopped else { return false }
        flushTask?.cancel()
        flushTask = nil
        armed = false
        guard await flushLocked() else { return false }
        await acquireSend()
        releaseSend()
        return !stopped
    }

    private func arm() {
        armed = true
        flushTask?.cancel()
        let ns = windowNs
        flushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: ns)
            guard !Task.isCancelled else { return }
            await self?.windowElapsed()
        }
    }

    private func windowElapsed() async {
        flushTask = nil
        guard !pending.isEmpty else {
            // Nothing arrived during the window: the burst already ended
            // (or was a single already-sent isolated chunk). Go fully
            // idle so the next chunk gets its own fresh leading-edge send
            // rather than silently waiting out another window.
            armed = false
            return
        }
        guard await flushLocked() else { return }
        // Still receiving data as of this flush — keep the window
        // rolling rather than reverting to per-chunk leading-edge sends,
        // so a sustained burst settles into ~1 send per window.
        arm()
    }

    @discardableResult
    private func flushLocked() async -> Bool {
        guard !pending.isEmpty else { return true }
        let payload = pending
        let seq = pendingStartSeq
        let callbackEvents = pendingCallbackEvents
        pending = Data()
        pendingCallbackEvents.removeAll(keepingCapacity: true)
        guard await sendInOrder(payload, seq, callbackEvents) else {
            await fail()
            return false
        }
        return true
    }

    private func sendInOrder(_ payload: Data, _ seq: UInt64, _ callbackEvents: [PtyTapCallback]) async -> Bool {
        await acquireSend()
        defer { releaseSend() }
        guard !stopped else { return false }
        return await send(payload, seq, callbackEvents)
    }

    private func acquireSend() async {
        guard sending else {
            sending = true
            return
        }
        await withCheckedContinuation { sendWaiters.append($0) }
    }

    /// Hands the turn to the oldest waiter, or frees it.
    private func releaseSend() {
        if sendWaiters.isEmpty {
            sending = false
        } else {
            sendWaiters.removeFirst().resume()
        }
    }

    private func fail() async {
        guard !stopped else { return }
        stopped = true
        await onFailure()
    }
}

struct PeerServerOutboundQueueEntry: Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        case pty(bytes: Data, startSeq: UInt64)
        case snapshot(PeerSurfaceResync)
    }

    let kind: Kind
    let callbackEvents: [PtyTapCallback]

    init(kind: Kind, callbackEvents: [PtyTapCallback] = []) {
        self.kind = kind
        self.callbackEvents = callbackEvents
    }

    var bytes: Data {
        guard case .pty(let bytes, _) = kind else {
            preconditionFailure("snapshot entries do not have PTY bytes")
        }
        return bytes
    }

    var startSeq: UInt64 {
        guard case .pty(_, let startSeq) = kind else {
            preconditionFailure("snapshot entries do not have a PTY sequence")
        }
        return startSeq
    }

    var byteCount: Int {
        if case .pty(let bytes, _) = kind { return bytes.count }
        return 0
    }
}

struct PeerServerOutboundQueueDrop: Sendable, Equatable {
    var chunks: Int = 0
    var bytes: Int = 0
}

struct PeerServerOutboundQueueSnapshot: Sendable, Equatable {
    let pendingItems: Int
    let pendingBytes: Int
    let highWaterItems: Int
    let highWaterBytes: Int
    let dropped: PeerServerOutboundQueueDrop
}

enum PeerServerOutboundQueueAdmission: Sendable, Equatable {
    case accepted(PeerServerOutboundQueueDrop)
    case finished
    case aborted
}

/// Shared by the host's overflow policy and the viewer's gap-heal timing,
/// which must outwait it.
public enum PeerOverflowResync {
    /// Floor between two overflow snapshots of one attachment. A flood that
    /// outruns the link overflows again right after every snapshot; closing
    /// the transport there made the viewer reconnect every few hundred
    /// milliseconds, each time behind a fresh handshake and attach.
    public static let minSnapshotInterval: TimeInterval = 0.5
}

enum PeerServerOutboundOverflowPolicy {
    static let minSnapshotInterval = PeerOverflowResync.minSnapshotInterval

    static func requiresTransportReconnect(
        for admission: PeerServerOutboundQueueAdmission,
        attachmentCount: Int,
        canResync: Bool
    ) -> Bool {
        guard case .accepted(let drop) = admission else { return false }
        guard attachmentCount == 1, drop.bytes > 0 else { return false }
        return !canResync
    }

    static func snapshotWait(sinceLastSnapshot last: TimeInterval?, now: TimeInterval) -> TimeInterval {
        guard let last else { return 0 }
        return max(0, minSnapshotInterval - (now - last))
    }
}

private final class PeerServerOutboundQueueDiagnostics: @unchecked Sendable {
    private let lock = NSLock()
    private var lastDropEmission = Date.distantPast
    private var lastOverflowEmission = Date.distantPast
    private var lastWatermarkPercent = 0
    private let surface: String
    private var counters = PeerServerOutboundEpisodeCounters()

    init(surfaceID: Data) {
        self.surface = PeerServerDiagnostics.shortSurfaceID(surfaceID)
    }

    func record(_ drop: PeerServerOutboundQueueDrop) {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        guard now.timeIntervalSince(lastDropEmission) >= 1 else { return }
        lastDropEmission = now
        PeerServerDiagnostics.record(
            "queue-drop surface=\(surface) chunks=\(drop.chunks) bytes=\(drop.bytes)"
        )
    }

    func recordQueueWatermark(_ snapshot: PeerServerOutboundQueueSnapshot, percent: Int) {
        lock.lock()
        guard percent > lastWatermarkPercent else {
            lock.unlock()
            return
        }
        lastWatermarkPercent = percent
        lock.unlock()
        PeerServerDiagnostics.record(
            "queue-watermark surface=\(surface) percent=\(percent) "
                + "pending_items=\(snapshot.pendingItems) pending_bytes=\(snapshot.pendingBytes) "
                + "peak_items=\(snapshot.highWaterItems) peak_bytes=\(snapshot.highWaterBytes)"
        )
    }

    func recordQueueObservation(
        _ snapshot: PeerServerOutboundQueueSnapshot,
        snapshotCount: Int
    ) {
        PeerServerDiagnostics.record(
            "queue-observation surface=\(surface) peak_items=\(snapshot.highWaterItems) "
                + "peak_bytes=\(snapshot.highWaterBytes) dropped_chunks=\(snapshot.dropped.chunks) "
                + "dropped_bytes=\(snapshot.dropped.bytes) snapshots=\(snapshotCount)"
        )
    }

    func recordOverflow(canResync: Bool, snapshotInstalled: Bool) {
        lock.lock()
        counters.recordOverflow(
            canResync: canResync, snapshotInstalled: snapshotInstalled
        )
        let snapshot = counters
        let now = Date()
        let shouldEmit = now.timeIntervalSince(lastOverflowEmission) >= 1
        if shouldEmit { lastOverflowEmission = now }
        lock.unlock()
        guard shouldEmit else { return }
        PeerServerDiagnostics.record(
            "overflow-episode surface=\(surface) episode=\(snapshot.overflowEpisodes) "
                + "first=\(snapshot.firstOverflow) second=\(snapshot.secondOverflow) "
                + "no_resync=\(snapshot.noResync) resync=\(canResync) "
                + "snapshot_installed=\(snapshotInstalled)"
        )
    }

    func recordAttachmentAbort() {
        lock.lock()
        counters.recordAttachmentAbort()
        let count = counters.attachmentAborts
        lock.unlock()
        PeerServerDiagnostics.record(
            "attachment-abort surface=\(surface) count=\(count)"
        )
    }
}

/// The socket writer is allowed to suspend, but the PTY tap producer is not.
/// This queue is the explicit, observable loss boundary between those two
/// lifecycles. Entries retain their original sequence offsets so an eviction
/// remains a receiver-detectable hole rather than silent terminal corruption.
actor PeerServerOutboundQueue {
    static let maxPendingBytes = 1 * 1024 * 1024
    static let maxPendingItems = 256
    static let maxEntryBytes = PtyDataCoalescer.defaultMaxBytes

    private enum State {
        case open
        case finished
        case aborted
    }

    private var state: State = .open
    private var pending: [PeerServerOutboundQueueEntry] = []
    private var pendingBytes = 0
    private var highWaterItems = 0
    private var highWaterBytes = 0
    private var reportedWatermarkPercent = 0
    private var dropped = PeerServerOutboundQueueDrop()
    private var waiter: CheckedContinuation<PeerServerOutboundQueueEntry?, Never>?
    private let onWatermark: @Sendable (PeerServerOutboundQueueSnapshot, Int) -> Void
    private let onDrop: @Sendable (PeerServerOutboundQueueDrop) -> Void

    init(
        onWatermark: @escaping @Sendable (PeerServerOutboundQueueSnapshot, Int) -> Void = { _, _ in },
        onDrop: @escaping @Sendable (PeerServerOutboundQueueDrop) -> Void = { _ in }
    ) {
        self.onWatermark = onWatermark
        self.onDrop = onDrop
    }

    func enqueue(
        _ bytes: Data,
        startSeq: UInt64,
        callbackEvents: [PtyTapCallback] = []
    ) async -> PeerServerOutboundQueueAdmission {
        switch state {
        case .finished: return .finished
        case .aborted: return .aborted
        case .open: break
        }
        guard !bytes.isEmpty else { return .accepted(PeerServerOutboundQueueDrop()) }

        var callDrops = PeerServerOutboundQueueDrop()
        var offset = 0
        while offset < bytes.count {
            let length = min(Self.maxEntryBytes, bytes.count - offset)
            let isFinalEntry = offset + length == bytes.count
            let entry = PeerServerOutboundQueueEntry(
                kind: .pty(
                    bytes: bytes.subdata(in: offset..<(offset + length)),
                    startSeq: startSeq &+ UInt64(offset)
                ), callbackEvents: isFinalEntry ? callbackEvents : [])
            offset += length
            admit(entry, callDrops: &callDrops)
        }
        if callDrops.bytes > 0 {
            onDrop(callDrops)
        }
        return .accepted(callDrops)
    }

    func next() async -> PeerServerOutboundQueueEntry? {
        if let entry = takeFirst() { return entry }
        switch state {
        case .open:
            return await withCheckedContinuation { continuation in
                waiter = continuation
            }
        case .finished, .aborted:
            return nil
        }
    }

    func finish() {
        guard case .open = state else { return }
        state = .finished
        resumeWaiterIfNeeded()
    }

    /// Replaces every unsent payload with a keyframe. A writer may already
    /// be inside one socket write; the subsequent snapshot deliberately
    /// resets that viewer's state before any newly admitted tail.
    func installSnapshot(_ snapshot: PeerSurfaceResync) -> Bool {
        guard case .open = state else { return false }
        pending.removeAll(keepingCapacity: true)
        pendingBytes = 0
        let entry = PeerServerOutboundQueueEntry(kind: .snapshot(snapshot))
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: entry)
        } else {
            pending.append(entry)
        }
        updateHighWater()
        return true
    }

    func abort() {
        guard case .aborted = state else {
            state = .aborted
            pending.removeAll(keepingCapacity: false)
            pendingBytes = 0
            resumeWaiterIfNeeded()
            return
        }
    }

    func snapshot() -> PeerServerOutboundQueueSnapshot {
        PeerServerOutboundQueueSnapshot(
            pendingItems: pending.count,
            pendingBytes: pendingBytes,
            highWaterItems: highWaterItems,
            highWaterBytes: highWaterBytes,
            dropped: dropped
        )
    }

    private func updateHighWater() {
        highWaterItems = max(highWaterItems, pending.count)
        highWaterBytes = max(highWaterBytes, pendingBytes)
        let itemPercent = highWaterItems * 100 / Self.maxPendingItems
        let bytePercent = highWaterBytes * 100 / Self.maxPendingBytes
        let percent = max(itemPercent, bytePercent)
        let watermarkPercent = min(100, percent / 25 * 25)
        guard watermarkPercent >= 25, watermarkPercent > reportedWatermarkPercent else { return }
        reportedWatermarkPercent = watermarkPercent
        onWatermark(snapshot(), watermarkPercent)
    }

    private func admit(_ entry: PeerServerOutboundQueueEntry, callDrops: inout PeerServerOutboundQueueDrop) {
        while pending.count >= Self.maxPendingItems || pendingBytes + entry.byteCount > Self.maxPendingBytes {
            guard let evicted = takeFirst() else { break }
            let drop = PeerServerOutboundQueueDrop(chunks: 1, bytes: evicted.byteCount)
            dropped.chunks += drop.chunks
            dropped.bytes += drop.bytes
            callDrops.chunks += drop.chunks
            callDrops.bytes += drop.bytes
        }

        if let waiter {
            self.waiter = nil
            waiter.resume(returning: entry)
        } else {
            pending.append(entry)
            pendingBytes += entry.byteCount
            updateHighWater()
        }
    }

    private func takeFirst() -> PeerServerOutboundQueueEntry? {
        guard !pending.isEmpty else { return nil }
        let entry = pending.removeFirst()
        pendingBytes -= entry.byteCount
        return entry
    }

    private func resumeWaiterIfNeeded() {
        guard let waiter else { return }
        self.waiter = nil
        if let entry = takeFirst() {
            waiter.resume(returning: entry)
        } else {
            waiter.resume(returning: nil)
        }
    }
}

// MARK: - PeerServerSession

/// Per-connection state machine. Mirrors the Rust `connection::run`
/// in daemon/term-meshd/src/peer/connection.rs.
actor PeerServerSession {
    private enum State { case initial, authSent, ready }
    private struct PortReadinessGrant {
        let peerID: Data
        let surfaceID: Data
        let attachmentGeneration: Data
        let expiresAt: Date
        var pollCount: Int
    }
    private enum LifecycleRequestAdmission {
        case accepted, invalid, duplicate, exhausted
    }
    #if DEBUG
    // Starts at the first attach, and the backpressure test sends its burst a
    // few seconds later. With a 1 s window the queue peaked at 252-253 of 256
    // items in two of three runs, so no overflow happened to recover from.
    // The window still ends, so the burst then drains and the test sees its
    // completion marker.
    private static let testWriteDelayDeadline = ProcessInfo.processInfo.systemUptime + 10
    #endif

    private let connection: AcceptedUnixConnection
    private let config: PeerServerConfig
    private let provider: any PeerSurfaceProvider
    private let teamLeaderControlPlane: PeerTeamLeaderControlPlane
    private let portControlRegistry: PeerPortControlRegistry
    private let onEnded: (@Sendable (PeerServerSession) async -> Void)?
    private var state: State = .initial
    private var meshHostChallenge: (recipient: Data, nonce: Data)?
    private var meshHostPrincipal: PeerMeshHostPrincipal?
    private var seq: UInt64 = 0
    private var pendingInbound = Data()
    private var attachments: [Data: PeerSurfaceAttachment] = [:]
    private var attachmentGenerations: [Data: Data] = [:]
    private var portReadinessGrants: [Data: PortReadinessGrant] = [:]
    private static let maxPortReadinessGrants = 16
    private static let maxPortReadinessPolls = 64
    private static let portReadinessLifetime: TimeInterval = 30
    private var writableAttachments: Set<Data> = []
    private var relayTasks: [Data: Task<Void, Never>] = [:]
    private var portObserveTasks: [Data: Task<Void, Never>] = [:]
    private var portObserveSurfaces: [Data: Data] = [:]
    /// A roster subscription is intentionally independent of surface
    /// attachments. The sidebar needs to observe a host before opening a
    /// workspace, and an attached mirror must not be required merely to keep
    /// its host row fresh.
    private var workspaceListSubscribed = false
    /// One-shot IDs shared by lifecycle mutations on this authenticated
    /// connection. Keep the same 65,536 budget as the Rust host.
    private var lifecycleRequestIDs = Set<Data>()
    private static let lifecycleRequestIDBudget = 65_536
    /// Parsed once out of the client's Hello and kept for the life of the
    /// session — plumbing only for now (see P3, docs/peer-perf-proposal.md):
    /// nothing branches on it yet, but future wire changes (P8 and later)
    /// need somewhere to ask "does this client support X" before using it.
    private var clientCapabilities = PeerCapabilities()
    /// Stable identity from this connection's authenticated Hello. Scoped
    /// leader grants are bound to it so reconnects from the same install work
    /// while another peer cannot replay a captured grant.
    private var clientPeerID = Data()
    private var portControlOnly = false
    /// This session's Hello advertised `pane.origin.add.v1`.
    private var acceptsAddOriginPane = false
    /// Add requests this connection is still working on. Each may hold an
    /// SSH connect for seconds, so a peer cannot start more than
    /// `addOriginPaneLimit` at once.
    private var addOriginPaneRunning = 0
    static let addOriginPaneLimit = 4
    private var portControlScope: PeerPortControlAttachmentScope?
    private var scopedPortForwardLeases: Set<Data> = []
    /// What the client called itself in its Hello, kept so `session-end` can
    /// name who the session belonged to. A host that logs only the outcome
    /// cannot answer "who kept connecting" after the fact, which is the one
    /// question a burst of dropped sessions raises.
    private var clientDisplayName = ""
    let id = UUID()
    private let connectedAt = Date()
    private var lastResizes: [Data: PeerServerInboundAttachment] = [:]
    private var pendingLeaderCalls: [
        UInt64: CheckedContinuation<Termmesh_Peer_V1_TeamLeaderCommandResponse, Error>
    ] = [:]

    /// Whether the connected client advertised `capability` in its Hello.
    func hasClientCapability(_ capability: String) -> Bool {
        clientCapabilities.has(capability)
    }

    private func admitLifecycleRequestID(_ requestID: Data) -> LifecycleRequestAdmission {
        guard requestID.count == 16 else { return .invalid }
        guard !lifecycleRequestIDs.contains(requestID) else { return .duplicate }
        guard lifecycleRequestIDs.count < Self.lifecycleRequestIDBudget else { return .exhausted }
        lifecycleRequestIDs.insert(requestID)
        return .accepted
    }

    init(
        connection: AcceptedUnixConnection,
        config: PeerServerConfig,
        provider: any PeerSurfaceProvider,
        teamLeaderControlPlane: PeerTeamLeaderControlPlane = .shared,
        portControlRegistry: PeerPortControlRegistry,
        onEnded: (@Sendable (PeerServerSession) async -> Void)? = nil
    ) {
        self.onEnded = onEnded
        self.connection = connection
        self.config = config
        self.provider = provider
        self.teamLeaderControlPlane = teamLeaderControlPlane
        self.portControlRegistry = portControlRegistry
    }

    func run() async {
        var endReason = "loop-ended"
        do {
            while !Task.isCancelled {
                let env = try await readFrame()
                try await dispatch(env)
                if case .goodbye = env.payload {
                    endReason = "goodbye"
                    break
                }
            }
            if Task.isCancelled { endReason = "cancelled" }
        } catch is CancellationError {
            endReason = "cancelled"
        } catch {
            endReason = "error=\(String(describing: error))"
        }
        if !attachments.isEmpty || !endReason.hasPrefix("goodbye") {
            PeerServerDiagnostics.record(
                "session-end reason=\(endReason) attachments=\(attachments.count) "
                    + PeerServerDiagnostics.clientLabel(
                        name: clientDisplayName, peerID: clientPeerID
                    )
            )
        }
        failPendingLeaderCalls(with: PeerServerError.leaderSessionClosed)
        // Free the slot before teardown: a detach that never returns must not hold it.
        await onEnded?(self)
        await teardownAttachments()
        await connection.close()
    }

    func inboundSnapshot() -> PeerServerInboundSession? {
        guard state == .ready else { return nil }
        let attached = attachments.keys.sorted { $0.lexicographicallyPrecedes($1) }.map { surfaceID in
            lastResizes[surfaceID] ?? PeerServerInboundAttachment(
                surfaceID: surfaceID, cols: 0, rows: 0, claimedAuthority: false
            )
        }
        return PeerServerInboundSession(
            id: id,
            clientName: clientDisplayName,
            clientPeerID: clientPeerID,
            connectedAt: connectedAt,
            attachments: attached
        )
    }

    func endByHost() async {
        try? await sendEnvelope { env in
            var goodbye = Termmesh_Peer_V1_Goodbye()
            goodbye.reason = PeerGoodbyeReason.disconnectedByHost
            env.goodbye = goodbye
        }
        await close()
    }

    func close() async {
        failPendingLeaderCalls(with: PeerServerError.leaderSessionClosed)
        if portControlScope != nil {
            await invalidatePortControlScope()
            await portControlRegistry.disconnectLane(id)
            self.portControlScope = nil
        }
        await teardownAttachments()
        await connection.close()
    }

    func canRouteTeamLeaderCommand(to peerID: Data) -> Bool {
        state == .ready
            && peerID.count == PeerIdentity.byteCount
            && clientPeerID == peerID
            && clientCapabilities.has(PeerCapability.teamLeaderV1)
            // Only an attached relay has a long-lived receive pump. One-shot
            // list/bootstrap sessions also advertise the capability but stop
            // reading after their direct response; routing to one would wait
            // until timeout while the visible pane remained idle.
            && !attachments.isEmpty
    }

    /// Reverse RPC over the session's existing single-reader pump. The run
    /// loop remains the only frame reader; this method registers a
    /// correlation waiter, writes the request, and is resumed by dispatch
    /// when the viewer sends TeamLeaderCommandResponse.
    func callTeamLeader(
        _ request: Termmesh_Peer_V1_TeamLeaderCommandRequest,
        timeoutSeconds: TimeInterval
    ) async throws -> Termmesh_Peer_V1_TeamLeaderCommandResponse {
        guard state == .ready,
              clientCapabilities.has(PeerCapability.teamLeaderV1) else {
            throw PeerServerError.noMatchingLeaderSession
        }
        let encodedBytes = (try? request.serializedData().count)
            ?? (PeerTeamLeader.maxCommandPayloadBytes + 1)
        // This hop is a relay, not the authority.
        //
        // It used to require the grant to be registered *here*, which is
        // unsatisfiable for the case the feature exists for: a leader placed
        // on a peer presents a grant the project's host minted and stored on
        // itself, so this machine has no entry for it and never will. Every
        // genuine command was rejected as `noMatchingLeaderSession` while the
        // grant was valid the whole time — the registry was simply on the
        // other machine.
        //
        // What stops a local process here from inventing a grant is not this
        // check. It is that routing only reaches the peer the request names,
        // over an already-authenticated attached session
        // (`canRouteTeamLeaderCommand`), and that the receiving host validates
        // the grant against the registry that minted it and fails closed on an
        // unknown one — `PeerTeamLeaderControlPlane.execute` passes
        // `registeredGrant: grants[id]`, nil for anything it did not issue,
        // and audits the rejection. A forged grant therefore buys a rejected
        // round trip to one authenticated peer, not execution.
        guard case .success = PeerTeamLeader.validateCommandShape(
            request,
            encodedBytes: encodedBytes
        ) else {
            throw PeerServerError.malformedLeaderCommand
        }

        let requestSeq = nextSeq()
        var envelope = Termmesh_Peer_V1_Envelope()
        envelope.seq = requestSeq
        envelope.teamLeaderCommandRequest = request
        let frame = try encodeFrame(envelope)
        let boundedTimeout = timeoutSeconds.isFinite
            ? min(max(timeoutSeconds, 0.05), 60)
            : 10

        return try await withCheckedThrowingContinuation { continuation in
            pendingLeaderCalls[requestSeq] = continuation
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.writeLeaderCallFrame(frame)
                } catch {
                    await self.failPendingLeaderCall(requestSeq, with: error)
                }
            }
            Task { [weak self] in
                try? await Task.sleep(
                    nanoseconds: UInt64(boundedTimeout * 1_000_000_000)
                )
                await self?.failPendingLeaderCall(
                    requestSeq,
                    with: PeerServerError.leaderCallTimedOut
                )
            }
        }
    }

    private func writeLeaderCallFrame(_ frame: Data) async throws {
        try await connection.write(frame)
    }

    private func failPendingLeaderCall(_ correlationID: UInt64, with error: Error) {
        pendingLeaderCalls.removeValue(forKey: correlationID)?
            .resume(throwing: error)
    }

    private func failPendingLeaderCalls(with error: Error) {
        let pending = pendingLeaderCalls.values
        pendingLeaderCalls.removeAll()
        for continuation in pending {
            continuation.resume(throwing: error)
        }
    }

    /// Server-initiated push of a workspace layout change. Sent only
    /// after the session reaches the `.ready` state — callers should
    /// avoid pushing during handshake.
    func pushWorkspaceLayoutChanged(
        workspaceID: Data,
        layout: Termmesh_Peer_V1_WorkspaceLayout
    ) async throws {
        guard state == .ready else { return }
        guard let layout = rosterLayout(layout) else { return }
        try await sendEnvelope { env in
            var changed = Termmesh_Peer_V1_WorkspaceLayoutChanged()
            changed.workspaceID = workspaceID
            changed.layout = layout
            var wu = Termmesh_Peer_V1_WorkspaceUpdate()
            wu.workspaceLayout = changed
            env.workspaceUpdate = wu
        }
    }

    /// Server-initiated push notifying the client that `workspaceID`
    /// itself (not a pane inside it) was deleted — via a peer
    /// `DeleteWorkspaceRequest` or a host-local UI close. Sent only
    /// after the session reaches `.ready`, matching
    /// `pushWorkspaceLayoutChanged`.
    func pushWorkspaceRemoved(workspaceID: Data) async throws {
        guard state == .ready else { return }
        try await sendEnvelope { env in
            var removed = Termmesh_Peer_V1_WorkspaceRemoved()
            removed.workspaceID = workspaceID
            var wu = Termmesh_Peer_V1_WorkspaceUpdate()
            wu.workspaceRemoved = removed
            env.workspaceUpdate = wu
        }
    }

    /// Push one machine-load sample. Unsolicited, like the workspace pushes
    /// above — the client's `PeerSession` already treats `hostStats` as a
    /// frame that arrives on its own schedule rather than as a reply.
    func pushHostStats(_ stats: Termmesh_Peer_V1_HostStats) async throws {
        guard state == .ready else { return }
        try await sendEnvelope { env in
            env.hostStats = stats
        }
    }

    func pushRelayTelemetry(_ telemetry: Termmesh_Peer_V1_RelayTelemetry) async throws {
        guard state == .ready else { return }
        try await sendEnvelope { env in
            env.relayTelemetry = telemetry
        }
    }

    func overlayInputPathTelemetry(
        _ hostSample: Termmesh_Peer_V1_RelayTelemetry
    ) async -> Termmesh_Peer_V1_RelayTelemetry {
        var sample = hostSample
        for index in sample.surfaces.indices {
            guard let attachment = attachments[sample.surfaces[index].surfaceID],
                  let inputPath = attachment.inputPathTelemetry()
            else { continue }
            sample.surfaces[index].inputPath = inputPath
        }
        return sample
    }

    func relayTransportSnapshot() async -> AcceptedUnixConnection.RelayTransportSnapshot {
        await connection.relayTransportSnapshot()
    }

    /// Push a full workspace roster to an explicitly subscribed client. Full
    /// snapshots make reconnect and deletion convergence idempotent: clients
    /// replace their cached roster rather than merging deltas from a possibly
    /// interrupted stream.
    func pushWorkspaceListChanged(
        _ workspaces: [Termmesh_Peer_V1_Workspace]
    ) async throws {
        guard state == .ready, workspaceListSubscribed else { return }
        let workspaces = rosterWorkspaces(workspaces)
        try await sendEnvelope { env in
            var changed = Termmesh_Peer_V1_WorkspaceListChanged()
            changed.workspaces = workspaces
            env.workspaceListChanged = changed
        }
    }

    /// The roster as this client may see it: without daemon-owned leaves
    /// unless it can attach them (`PeerSessionOwnerPanes`), and without relay
    /// leaves unless it can resolve them on their owner (`PeerPaneOrigins`).
    private func rosterWorkspaces(
        _ workspaces: [Termmesh_Peer_V1_Workspace]
    ) -> [Termmesh_Peer_V1_Workspace] {
        var visible = workspaces
        if !hasClientCapability(PeerCapability.workspaceSessionOwnerPanesV1) {
            visible = PeerSessionOwnerPanes.stripped(visible)
        }
        if !hasClientCapability(PeerCapability.paneOriginV1) {
            visible = PeerPaneOrigins.stripped(visible)
        }
        return visible
    }

    private func rosterLayout(
        _ layout: Termmesh_Peer_V1_WorkspaceLayout
    ) -> Termmesh_Peer_V1_WorkspaceLayout? {
        var visible: Termmesh_Peer_V1_WorkspaceLayout? = layout
        if !hasClientCapability(PeerCapability.workspaceSessionOwnerPanesV1) {
            visible = visible.flatMap(PeerSessionOwnerPanes.stripped)
        }
        if !hasClientCapability(PeerCapability.paneOriginV1) {
            visible = visible.flatMap(PeerPaneOrigins.stripped)
        }
        return visible
    }

    private func teardownAttachments() async {
        if portControlScope != nil { await invalidatePortControlScope() }
        await portControlRegistry.invalidateOriginalSession(id)
        await portControlRegistry.disconnectLane(id)
        for surfaceID in attachments.keys {
            await cancelPortReadinessLeases(surfaceID: surfaceID)
        }
        attachmentGenerations.removeAll()
        for (_, task) in portObserveTasks { task.cancel() }
        portObserveTasks.removeAll()
        portObserveSurfaces.removeAll()
        for (_, task) in relayTasks {
            task.cancel()
        }
        let snapshot = attachments
        attachments.removeAll()
        lastResizes.removeAll()
        writableAttachments.removeAll()
        relayTasks.removeAll()
        for (_, attachment) in snapshot {
            await attachment.detach()
        }
    }

    private func invalidatePortControlScope() async {
        for (_, task) in portObserveTasks { task.cancel() }
        portObserveTasks.removeAll()
        portObserveSurfaces.removeAll()
        for leaseID in scopedPortForwardLeases {
            await provider.cancelPortForward(leaseID: leaseID)
        }
        scopedPortForwardLeases.removeAll()
        portControlScope = nil
        await connection.close()
    }

    private func dispatch(_ env: Termmesh_Peer_V1_Envelope) async throws {
        if state == .ready, portControlOnly {
            switch env.payload {
            case .portsObserveRequest, .portsForwardRequest, .portsServeRequest, .ping, .goodbye:
                break
            default:
                try await sendError(code: 107, message: "ports control sessions accept only scoped port requests")
                await close()
                return
            }
        }
        switch (state, env.payload) {
        case (.initial, .hello(let clientHello)):
            // Major version must match. Otherwise tell the client and bail.
            if majorPart(of: clientHello.protocolVersion) != majorPart(of: config.protocolVersion) {
                try await sendError(
                    code: 104,
                    message: "version mismatch: host \(config.protocolVersion), client \(clientHello.protocolVersion)"
                )
                return
            }
            guard clientHello.peerID.count == PeerIdentity.byteCount else {
                try await sendError(code: 102, message: "peer_id must be 16 bytes")
                return
            }
            clientCapabilities = PeerCapabilities(clientHello.capabilities)
            clientPeerID = clientHello.peerID
            clientDisplayName = clientHello.displayName
            // Capabilities describe implemented protocol support, not whether
            // the current team roster happens to contain any rows.
            //
            // Gating them on a non-empty roster deadlocked the one flow they
            // exist for: standing up a leader is what one does on a host that
            // has no teams yet, so the client refused to bootstrap because the
            // host advertised nothing, and the host had nothing to advertise
            // because no leader had been bootstrapped. Observed as a project
            // that never finished creating on a peer whose team list was empty.
            // `host.stats.v1` is available only when this embedder configured
            // a provider. A nil result from that provider merely skips one
            // tick; the capability still describes implemented support.
            var advertisedCapabilities = PeerCapability.supported.filter { $0 != PeerCapability.urlOpenV1 }
            if !(await provider.supportsLivePresentation()) {
                advertisedCapabilities.removeAll {
                    $0 == PeerCapability.agentPresentationV1
                        || $0 == PeerCapability.agentPresentationAppendV1
                        || $0 == PeerCapability.projectPresentationLiveV1
                }
            }
            if !(await provider.supportsAtomicResync()) {
                advertisedCapabilities.removeAll {
                    $0 == PeerCapability.gridSnapshotV1 || $0 == PeerCapability.overflowResyncV1
                }
            }
            if await provider.supportsSurfaceBackground() {
                advertisedCapabilities.append(PeerCapability.surfaceBackgroundV1)
            }
            if advertisedCapabilities.contains(PeerCapability.teamCallV1),
               await provider.supportsMeshSend() {
                advertisedCapabilities.append(PeerCapability.teamMeshSendV1)
            }
            if advertisedCapabilities.contains(PeerCapability.teamCallV1),
               await provider.supportsMeshReply() {
                advertisedCapabilities.append(PeerCapability.teamMeshReplyV1)
            }
            if await provider.supportsAgentBackground() {
                advertisedCapabilities.append(PeerCapability.surfaceAgentBackgroundV1)
            }
            if await provider.supportsAddOriginPane() {
                advertisedCapabilities.append(PeerCapability.paneOriginAddV1)
                acceptsAddOriginPane = true
            }
            if !(await provider.supportsPortObservation()) {
                advertisedCapabilities.removeAll { $0 == PeerCapability.portsObserveV1 }
            }
            if !(await provider.supportsPortForwarding()) {
                advertisedCapabilities.removeAll { $0 == PeerCapability.portsForwardV1 }
            }
            if !(await provider.supportsPortSharing()) {
                advertisedCapabilities.removeAll { $0 == PeerCapability.portsServeV1 }
            }
            if config.hostStatsProvider == nil {
                advertisedCapabilities.removeAll { $0 == PeerCapability.hostStatsV1 }
            }
            if config.relayTelemetryProvider == nil {
                advertisedCapabilities.removeAll { $0 == PeerCapability.relayTelemetryV1 }
            }
            // Host/client asymmetry: `surface.agent.v1` in
            // `PeerCapability.supported` says this BUILD can *render* agent
            // surfaces — the client-direction Hello advertises it so daemons
            // list them as attachable. It must not ride this host-direction
            // Hello: a Swift GUI host publishes TerminalPanels only
            // (`GhosttyPaneSurfaceProvider.collectSurfaces`) and implements
            // no agent-kind EnsureSurface, so advertising agent hosting would invite
            // `kind = "agent"` ensure/attach traffic that can only fail —
            // the familiar "the Rust host has the contract, the Swift host
            // doesn't" drift (#218/#219/#220). Same filter pattern as
            // `PeerWorkspaceMirror.mirrorHandshakeOptions`. Remove this
            // filter once the Mac host can actually host agent surfaces.
            advertisedCapabilities.removeAll {
                $0 == PeerCapability.surfaceAgentV1
            }
            // Project manifests promise that the named surfaces outlive this
            // viewer. A GUI host owns no such lifecycle; only term-meshd may
            // advertise the durable publication endpoint.
            advertisedCapabilities.removeAll {
                $0 == PeerCapability.projectPresentationV1
                    || $0 == PeerCapability.projectPresentationRepairV1
                    || $0 == PeerCapability.teamRouteFileV1
            }
            try await sendEnvelope { env in
                var h = Termmesh_Peer_V1_Hello()
                h.protocolVersion = self.config.protocolVersion
                h.displayName = self.config.hostDisplayName
                h.appVersion = self.config.hostAppVersion
                h.peerID = randomPeerBytes(count: 16)
                h.capabilities = advertisedCapabilities
                h.cliBinDirs = self.config.hostCLIBinDirs
                // A GUI host's surfaces live in its own process, so a session
                // it owns cannot survive it. Naming a session owner that can is
                // how a client reaches one without being told it may reattach
                // later and then finding nothing there.
                h.sessionHostSocket = self.config.resolveSessionHostSocket()
                h.hostInstanceID = peerHostInstanceID
                env.hello = h
            }
            var challenge = Termmesh_Peer_V1_AuthChallenge()
            challenge.nonce = randomPeerBytes(count: 32)
            challenge.supportedMethods = ["ssh-passthrough"]
            if hasClientCapability(PeerMeshHostProof.capability),
               let recipient = await provider.meshHostPublicKey(), recipient.count == 32 {
                var generator = SystemRandomNumberGenerator()
                challenge.nonce = Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
                challenge.meshHostPublicKey = recipient
                challenge.supportedMethods.insert(PeerMeshHostProof.method, at: 0)
                meshHostChallenge = (recipient, challenge.nonce)
            } else if hasClientCapability(PeerCapability.hostMachineKeyV1),
                      let key = await provider.hostMachineKey() {
                challenge.meshHostPublicKey = PeerMachineKey.validated(key)
            }
            let payload = challenge
            try await sendEnvelope { $0.authChallenge = payload }
            state = .authSent

        case (.initial, _):
            try await sendError(code: 103, message: "expected Hello first")

        case (.authSent, .auth(let auth)):
            let challenge = meshHostChallenge
            meshHostChallenge = nil
            if auth.method == PeerMeshHostProof.method,
               let challenge,
               let proof = PeerMeshHostProof(sender: auth.tokenID, signature: auth.signature) {
                meshHostPrincipal = await provider.verifyMeshHostProof(
                    proof, recipient: challenge.recipient, nonce: challenge.nonce
                )
            }
            if auth.method != "ssh-passthrough", meshHostPrincipal == nil {
                try await sendEnvelopeWithCorrelation(env.seq) { inner in
                    var r = Termmesh_Peer_V1_AuthResult()
                    r.accepted = false
                    r.reason = "unsupported auth method or invalid mesh host proof"
                    inner.authResult = r
                }
                await close()
                return
            }
            try await sendEnvelopeWithCorrelation(env.seq) { inner in
                var r = Termmesh_Peer_V1_AuthResult()
                r.accepted = true
                r.sessionID = randomPeerBytes(count: 16)
                inner.authResult = r
            }
            state = .ready
            config.onInboundSessionsChange?()

        case (.authSent, _):
            try await sendError(code: 103, message: "expected Auth")

        case (.ready, .listSurfaces):
            let surfaces = await provider.listSurfaces().map { surface in
                var result = surface
                if result.surfaceType == "agent", !hasClientCapability(PeerCapability.agentPresentationV1) {
                    result.attachable = false
                }
                return result
            }
            try await sendEnvelopeWithCorrelation(env.seq) { inner in
                var list = Termmesh_Peer_V1_SurfaceList()
                list.surfaces = surfaces
                inner.surfaceList = list
            }

        case (.ready, .listWorkspaces):
            let workspaces = rosterWorkspaces(await provider.listWorkspaces())
            try await sendEnvelopeWithCorrelation(env.seq) { inner in
                var list = Termmesh_Peer_V1_WorkspaceList()
                list.workspaces = workspaces
                inner.workspaceList = list
            }

        case (.ready, .subscribeWorkspaceList):
            // A legacy client cannot classify WorkspaceListChanged, so only
            // activate the stream when it explicitly advertised support.
            guard clientCapabilities.has(PeerCapability.workspaceListSubscribeV1) else {
                try await sendError(code: 106, message: "workspace roster subscription not negotiated")
                return
            }
            workspaceListSubscribed = true
            try await pushWorkspaceListChanged(await provider.listWorkspaces())

        case (.ready, .listTeams):
            let teams = await provider.listTeams().map { team in
                guard !hasClientCapability(PeerCapability.projectPresentationLiveV1),
                      !team.liveWorkspaceID.isEmpty else { return team }
                // Legacy GUI roster metadata never promised an attachable Project.
                var legacy = Termmesh_Peer_V1_Team()
                legacy.name = team.name
                legacy.teamUuid = team.teamUuid
                legacy.workingDirectory = team.workingDirectory
                legacy.projectRoot = team.projectRoot
                legacy.agentNames = team.agentNames
                legacy.createdAtUnixSecs = team.createdAtUnixSecs
                return legacy
            }
            try await sendEnvelopeWithCorrelation(env.seq) { inner in
                var list = Termmesh_Peer_V1_TeamList()
                list.teams = teams
                inner.teamList = list
            }

        case (.ready, .upsertProjectPresentationRequest(let request)):
            // GUI-hosted surfaces end with this app process and therefore do
            // not satisfy the durability contract. Advertise a typed refusal
            // instead of accepting a manifest another Mac could never reopen.
            try await sendEnvelopeWithCorrelation(env.seq) { inner in
                var response = Termmesh_Peer_V1_UpsertProjectPresentationResponse()
                response.requestID = request.requestID
                response.ok = false
                response.errorCode = "not_durable_host"
                response.errorMessage = "this host does not own durable surfaces"
                inner.upsertProjectPresentationResponse = response
            }

        case (.ready, .teamCallRequest(let request)):
            if request.method == "surface.transcript" {
                let response = await surfaceTranscriptResponse(request)
                try await sendEnvelopeWithCorrelation(env.seq) { inner in
                    inner.teamCallResponse = response
                }
                return
            }
            if request.method == "surface.claude_background" || request.method == "surface.background_log"
                || request.method == "surface.agent_background" {
                let response = await surfaceBackgroundResponse(request)
                try await sendEnvelopeWithCorrelation(env.seq) { inner in
                    inner.teamCallResponse = response
                }
                return
            }
            if request.method == PeerTeamCall.meshReplyMethod {
                let receipt: String
                if let principal = meshHostPrincipal {
                    receipt = await provider.supportsMeshReply()
                        ? await provider.receiveMeshReply(
                            paramsJSON: request.paramsJson, hostPrincipal: principal
                        )
                        : PeerTeamCall.meshReplyReceipt(
                            paramsJSON: request.paramsJson, reason: "reply_unsupported"
                        )
                } else {
                    // Without a verified host key there is no grant this
                    // connection could match; say so in the same words as a
                    // wrong key, so a probe learns nothing.
                    receipt = PeerTeamCall.meshReplyReceipt(
                        paramsJSON: request.paramsJson, reason: "reply_grant_not_found"
                    )
                }
                try await sendEnvelopeWithCorrelation(env.seq) { inner in
                    inner.teamCallResponse = PeerTeamCall.meshReplyResponse(receipt: receipt)
                }
                return
            }
            // The allow-list is checked HERE, before the provider is reached:
            // a refusal must not depend on every provider remembering to
            // implement it.
            guard PeerTeamCall.isAllowed(request.method) else {
                try await sendEnvelopeWithCorrelation(env.seq) { inner in
                    var response = Termmesh_Peer_V1_TeamCallResponse()
                    response.ok = false
                    response.errorCode = PeerTeamCall.ErrorCode.methodNotAllowed
                    response.errorMessage = "\(request.method) is not callable by a peer"
                    inner.teamCallResponse = response
                }
                return
            }
            let outcome = await provider.callTeamMethod(
                request.method,
                paramsJSON: request.paramsJson,
                hostPrincipal: meshHostPrincipal
            )
            try await sendEnvelopeWithCorrelation(env.seq) { inner in
                var response = Termmesh_Peer_V1_TeamCallResponse()
                switch outcome {
                case .some(.success(let json)):
                    response.ok = true
                    response.resultJson = json
                case .some(.failure(let failure)):
                    response.ok = false
                    response.errorCode = failure.code
                    response.errorMessage = failure.message
                case .none:
                    response.ok = false
                    response.errorCode = PeerTeamCall.ErrorCode.hostError
                    response.errorMessage = "host has no team subsystem"
                }
                inner.teamCallResponse = response
            }

        case (.ready, .teamLeaderBootstrapRequest(let request)):
            guard clientCapabilities.has(PeerCapability.teamLeaderV1) else {
                try await sendError(code: 106, message: "team leader capability not negotiated")
                return
            }
            let encodedBytes = (try? request.serializedData().count)
                ?? (PeerTeamLeader.maxBootstrapPayloadBytes + 1)
            let response = await teamLeaderControlPlane.bootstrap(
                request,
                encodedBytes: encodedBytes,
                audiencePeerID: clientPeerID
            ) { [provider] projectID in
                await provider.resolveTeamLeaderProject(projectID)
            }
            try await sendEnvelopeWithCorrelation(env.seq) { inner in
                inner.teamLeaderBootstrapResponse = response
            }

        case (.ready, .teamLeaderCommandRequest(let request)):
            guard clientCapabilities.has(PeerCapability.teamLeaderV1) else {
                try await sendError(code: 106, message: "team leader capability not negotiated")
                return
            }
            let encodedBytes = (try? request.serializedData().count)
                ?? (PeerTeamLeader.maxCommandPayloadBytes + 1)
            let response = await teamLeaderControlPlane.execute(
                request,
                encodedBytes: encodedBytes,
                audiencePeerID: clientPeerID
            ) { [provider] method, paramsJSON, teamUUID in
                await provider.callScopedTeamLeaderMethod(
                    method,
                    paramsJSON: paramsJSON,
                    teamUUID: teamUUID
                ) ?? .failure(PeerTeamCallFailure(
                    code: PeerTeamCall.ErrorCode.hostError,
                    message: "host has no team subsystem"
                ))
            }
            try await sendEnvelopeWithCorrelation(env.seq) { inner in
                inner.teamLeaderCommandResponse = response
            }

        case (.ready, .teamLeaderCommandResponse(let response)):
            guard env.correlationID != 0,
                  let continuation = pendingLeaderCalls.removeValue(
                    forKey: env.correlationID
                  ) else {
                try await sendError(
                    code: 103,
                    message: "unexpected team leader command response"
                )
                return
            }
            continuation.resume(returning: response)

        case (.ready, .workspaceControl(let ctl)):
            // Fire-and-forget; the resulting layout update flows back
            // via the existing WorkspaceLayoutChanged push.
            await provider.handleWorkspaceControl(ctl)

        case (.ready, .createWorkspaceRequest(let req)):
            let workspaceID = await provider.createWorkspace(title: req.title)
            try await sendEnvelopeWithCorrelation(env.seq) { inner in
                var response = Termmesh_Peer_V1_CreateWorkspaceResponse()
                response.accepted = workspaceID != nil
                response.reason = workspaceID == nil
                    ? "host could not create a workspace"
                    : ""
                response.workspaceID = workspaceID ?? Data()
                inner.createWorkspaceResponse = response
            }
            if workspaceID != nil {
                try await pushWorkspaceListChanged(await provider.listWorkspaces())
            }

        case (.ready, .addOriginPaneRequest(let request)):
            // A host that did not advertise the capability treats this like
            // any payload it does not know: no reply.
            guard acceptsAddOriginPane else { break }
            // The host may need seconds to reach the owner over SSH; this
            // connection keeps reading input and resizes meanwhile.
            let correlation = env.seq
            guard addOriginPaneRunning < Self.addOriginPaneLimit else {
                var busy = Termmesh_Peer_V1_AddOriginPaneResponse()
                busy.result = .unreachable
                busy.cause = "This Mac is already adding \(Self.addOriginPaneLimit) panes for this viewer."
                try? await sendAddOriginPaneResponse(busy, correlation: correlation)
                break
            }
            addOriginPaneRunning += 1
            Task { [weak self, provider] in
                let response = await provider.addOriginPane(request)
                await self?.finishAddOriginPane(response, correlation: correlation)
            }

        case (.ready, .renameWorkspaceRequest(let req)):
            // Fire-and-forget like WorkspaceControl: no reply, paired
            // or otherwise. An empty/unknown workspace_id is a silent
            // no-op — matches the Rust host's connection.rs handler.
            _ = await provider.renameWorkspace(id: req.workspaceID, title: req.title)

        case (.ready, .deleteWorkspaceRequest(let req)):
            // Fire-and-forget: the only observable result of a
            // successful delete is the WorkspaceRemoved push the
            // provider's caller (term-mesh.app's PeerHostCoordinator)
            // broadcasts once the underlying TabManager mutation
            // completes — see GhosttyPaneSurfaceProvider.deleteWorkspace.
            _ = await provider.deleteWorkspace(id: req.workspaceID)

        case (.ready, .ensureSurfaceRequest(let req)):
            // Second layer under the Hello filter above (see
            // `advertisedCapabilities`): this direct GUI host cannot own a
            // durable ensured surface, so every ensure kind is refused
            // loudly, echoing the request_id the client's demux keys on.
            // Never silently create a terminal instead — kind is part of
            // the surface spec (`EnsureSurfaceRequest.kind`), and the request
            // id is still consumed before this host returns the refusal.
            let admission = admitLifecycleRequestID(req.requestID)
            try await sendEnvelopeWithCorrelation(env.seq) { inner in
                var response = Termmesh_Peer_V1_EnsureSurfaceResponse()
                response.requestID = req.requestID
                response.result = .failed
                var failure = Termmesh_Peer_V1_EnsureSurfaceError()
                switch admission {
                case .accepted:
                    failure.code = .invalidRequest
                    failure.safeContext = "ensured surfaces are not hosted by this app"
                case .invalid:
                    failure.code = .invalidRequest
                    failure.safeContext = "request_id must be exactly 16 bytes"
                case .duplicate:
                    failure.code = .duplicateRequestID
                    failure.safeContext = "request_id already consumed"
                case .exhausted:
                    failure.code = .requestTooLarge
                    failure.safeContext = "connection request_id budget exhausted"
                }
                failure.stage = "validate"
                response.error = failure
                inner.ensureSurfaceResponse = response
            }

        case (.ready, .terminateSurfaceRequest(let req)):
            let failure: (Termmesh_Peer_V1_TerminateSurfaceErrorCode, String, String)?
            switch admitLifecycleRequestID(req.requestID) {
            case .invalid:
                failure = (.invalidRequest, "validate", "request_id must be exactly 16 bytes")
            case .duplicate:
                failure = (.duplicateRequestID, "validate", "request_id already consumed")
            case .exhausted:
                failure = (.internal, "internal", "connection request_id budget exhausted")
            case .accepted:
                failure = req.surfaceID.count == 16
                    ? nil
                    : (.invalidRequest, "validate", "surface_id must be exactly 16 bytes")
            }
            let result = failure == nil
                ? await provider.terminateSurface(surfaceID: req.surfaceID)
                : .failed
            let responseFailure = failure ?? (result == .failed
                ? (.internal, "terminate", "provider could not terminate exact surface")
                : nil)
            try await sendEnvelopeWithCorrelation(env.seq) { inner in
                var response = Termmesh_Peer_V1_TerminateSurfaceResponse()
                response.requestID = req.requestID
                response.surfaceID = req.surfaceID
                response.result = result
                if let failure = responseFailure {
                    var error = Termmesh_Peer_V1_TerminateSurfaceError()
                    error.code = failure.0
                    error.stage = failure.1
                    error.safeContext = failure.2
                    response.error = error
                }
                inner.terminateSurfaceResponse = response
            }

        case (.ready, .attachSurface(let req)):
            try await handleAttach(req, correlationID: env.seq)

        case (.ready, .portsControlPairRequest(let request)):
            var response = Termmesh_Peer_V1_PortsControlPairResponse()
            if clientCapabilities.has(PeerCapability.portsControlV1),
               let scope = await portControlRegistry.redeem(
                   nonce: request.nonce, peerID: clientPeerID, sessionID: id
               ) {
                portControlOnly = true
                portControlScope = scope
                let registered = await portControlRegistry.registerInvalidationHandler(
                    sessionID: id, scopeID: scope.id
                ) { [weak self] in
                    await self?.invalidatePortControlScope()
                }
                if registered {
                    response.accepted = true
                    response.surfaceID = scope.surfaceID
                    response.attachmentGeneration = scope.attachmentGeneration
                } else {
                    portControlOnly = false
                    portControlScope = nil
                    await portControlRegistry.disconnectLane(id)
                    response.reason = "attachment is no longer active"
                }
            } else {
                response.reason = "invalid, expired, reused, or unauthorized ports control nonce"
            }
            try await sendEnvelopeWithCorrelation(env.seq) { inner in
                inner.portsControlPairResponse = response
            }

        case (.ready, .detachSurface(let det)):
            await cancelPortObservers(surfaceID: det.surfaceID)
            if let generation = attachmentGenerations[det.surfaceID] {
                await portControlRegistry.invalidateAttachment(
                    sessionID: id, surfaceID: det.surfaceID, generation: generation
                )
            }
            await detachSurface(id: det.surfaceID)

        case (.ready, .portsObserveRequest(let request)):
            guard clientCapabilities.has(PeerCapability.portsObserveV1) else {
                try await sendError(code: 106, message: "ports.observe.v1 not negotiated")
                return
            }
            let controlScope = portControlOnly
                ? await portControlRegistry.authorize(sessionID: id, peerID: clientPeerID)
                : nil
            guard request.requestID.count == 16,
                  request.workspaceID.count == 16,
                  request.surfaceID.count == 16,
                  (portControlOnly
                    ? controlScope?.surfaceID == request.surfaceID
                    : attachments[request.surfaceID] != nil) else {
                var response = Termmesh_Peer_V1_PortsObserveResponse()
                response.requestID = request.requestID
                response.availability = .unavailable
                response.errorCode = "not_attached"
                response.errorMessage = "surface must be attached on this session"
                try await sendPortsResponse(response)
                return
            }
            guard portObserveTasks.count < 32 || portObserveTasks[request.requestID] != nil else {
                var response = Termmesh_Peer_V1_PortsObserveResponse()
                response.requestID = request.requestID
                response.availability = .unavailable
                response.errorCode = "limit_exceeded"
                response.errorMessage = "too many port observation scopes"
                try await sendPortsResponse(response)
                return
            }
            portObserveTasks.removeValue(forKey: request.requestID)?.cancel()
            portObserveSurfaces[request.requestID] = request.surfaceID
            let initial = await provider.observePorts(
                request,
                attachedSurfaceIDs: controlScope.map { Set([$0.surfaceID]) } ?? Set(attachments.keys),
                controlScope: controlScope.map {
                    PeerPortControlAuthorizationContext(
                        authenticatedPeerID: $0.peerID,
                        surfaceID: $0.surfaceID,
                        attachmentGeneration: $0.attachmentGeneration
                    )
                }
            )
            try await sendPortsResponse(initial)
            portObserveTasks[request.requestID] = Task { [weak self] in
                var revision = initial.revision
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled, let self else { return }
                    let refreshed = await self.refreshPorts(request, afterRevision: revision)
                    guard !Task.isCancelled else { return }
                    if refreshed.revision > revision {
                        do { try await self.sendPortsResponse(refreshed) }
                        catch { return }
                        revision = refreshed.revision
                    }
                }
            }

        case (.ready, .portsForwardRequest(let request)):
            guard clientCapabilities.has(PeerCapability.portsForwardV1) else {
                try await sendError(code: 106, message: "ports.forward.v1 not negotiated")
                return
            }
            await pruneExpiredPortReadinessGrants()
            var response: Termmesh_Peer_V1_PortsForwardResponse
            let controlScope = portControlOnly
                ? await portControlRegistry.authorize(sessionID: id, peerID: clientPeerID)
                : nil
            let readinessID = request.hasReadinessLeaseID ? request.readinessLeaseID : Data()
            let requestedSurfaceID = request.hasSurfaceID ? request.surfaceID : Data()
            if portControlOnly && (controlScope == nil || !request.hasSurfaceID
                || requestedSurfaceID != controlScope?.surfaceID) {
                var invalid = Termmesh_Peer_V1_PortsForwardResponse()
                invalid.requestID = request.requestID
                invalid.errorCode = "invalid_scope"
                invalid.errorMessage = "request is outside the redeemed attachment scope"
                response = invalid
            } else if request.requestID.count != 16 {
                var invalid = Termmesh_Peer_V1_PortsForwardResponse()
                invalid.requestID = request.requestID
                invalid.ok = false
                invalid.errorCode = "invalid_request"
                invalid.errorMessage = "request id must be 16 bytes"
                response = invalid
            } else if request.hasReadinessLeaseID {
                if readinessID.count == 16, requestedSurfaceID.count == 16,
                   let grant = portReadinessGrants[readinessID],
                   grant.peerID == clientPeerID,
                   grant.surfaceID == requestedSurfaceID,
                   grant.expiresAt > Date(),
                   (portControlOnly
                    ? controlScope?.surfaceID == requestedSurfaceID
                        && controlScope?.attachmentGeneration == grant.attachmentGeneration
                    : attachments[requestedSurfaceID] != nil
                        && attachmentGenerations[requestedSurfaceID] == grant.attachmentGeneration),
                   grant.pollCount < Self.maxPortReadinessPolls {
                    var updatedGrant = grant
                    updatedGrant.pollCount += 1
                    portReadinessGrants[readinessID] = updatedGrant
                    response = await provider.forwardPort(
                        endpointID: Data(),
                        ownerGeneration: Data(),
                        revision: 0,
                        attachedSurfaceIDs: controlScope.map { Set([$0.surfaceID]) } ?? Set(attachments.keys),
                        authenticatedPeerID: clientPeerID,
                        surfaceID: requestedSurfaceID,
                        attachmentGeneration: grant.attachmentGeneration,
                        readinessLeaseID: readinessID
                    )
                } else {
                    if let grant = portReadinessGrants[readinessID], grant.expiresAt <= Date() {
                        portReadinessGrants.removeValue(forKey: readinessID)
                        await provider.cancelPortForward(leaseID: readinessID)
                    }
                    var invalid = Termmesh_Peer_V1_PortsForwardResponse()
                    invalid.errorCode = "invalid_lease"
                    invalid.errorMessage = "the readiness lease is expired or outside this peer attachment"
                    response = invalid
                }
            } else if attachments.isEmpty && !portControlOnly {
                var detached = Termmesh_Peer_V1_PortsForwardResponse()
                detached.requestID = request.requestID
                detached.ok = false
                detached.errorCode = "not_attached"
                detached.errorMessage = "a live surface attachment is required"
                response = detached
            } else if request.hasSurfaceID && (requestedSurfaceID.count != 16
                || (portControlOnly
                    ? controlScope?.surfaceID != requestedSurfaceID
                    : attachments[requestedSurfaceID] == nil
                        || attachmentGenerations[requestedSurfaceID] == nil)) {
                var invalid = Termmesh_Peer_V1_PortsForwardResponse()
                invalid.requestID = request.requestID
                invalid.ok = false
                invalid.errorCode = "not_attached"
                invalid.errorMessage = "the exact requested surface attachment is not live"
                response = invalid
            } else if request.hasSurfaceID && portReadinessGrants.count >= Self.maxPortReadinessGrants {
                var invalid = Termmesh_Peer_V1_PortsForwardResponse()
                invalid.requestID = request.requestID
                invalid.ok = false
                invalid.errorCode = "limit_exceeded"
                invalid.errorMessage = "too many active port readiness leases"
                response = invalid
            } else if request.endpointID.isEmpty || request.ownerGeneration.isEmpty {
                var invalid = Termmesh_Peer_V1_PortsForwardResponse()
                invalid.requestID = request.requestID
                invalid.ok = false
                invalid.errorCode = "invalid_request"
                invalid.errorMessage = "endpoint id and owner generation are required"
                response = invalid
            } else {
                response = await provider.forwardPort(
                    endpointID: request.endpointID,
                    ownerGeneration: request.ownerGeneration,
                    revision: request.revision,
                    attachedSurfaceIDs: controlScope.map { Set([$0.surfaceID]) } ?? Set(attachments.keys),
                    authenticatedPeerID: clientPeerID,
                    surfaceID: requestedSurfaceID,
                    attachmentGeneration: controlScope?.attachmentGeneration
                        ?? attachmentGenerations[requestedSurfaceID] ?? Data(),
                    readinessLeaseID: nil
                )
                if response.ok, request.hasSurfaceID,
                   response.readinessLeaseID.count == 16,
                   let generation = controlScope?.attachmentGeneration
                    ?? attachmentGenerations[requestedSurfaceID] {
                    portReadinessGrants[response.readinessLeaseID] = PortReadinessGrant(
                        peerID: clientPeerID,
                        surfaceID: requestedSurfaceID,
                        attachmentGeneration: generation,
                        expiresAt: Date().addingTimeInterval(Self.portReadinessLifetime),
                        pollCount: 0
                    )
                }
                if response.ok, portControlOnly {
                    if !response.leaseID.isEmpty { scopedPortForwardLeases.insert(response.leaseID) }
                    if !response.readinessLeaseID.isEmpty { scopedPortForwardLeases.insert(response.readinessLeaseID) }
                }
            }
            var correlated = response
            correlated.requestID = request.requestID
            try await sendEnvelopeWithCorrelation(env.seq) { inner in
                inner.portsForwardResponse = correlated
            }

        case (.ready, .portsServeRequest(let request)):
            let response: Termmesh_Peer_V1_PortsServeResponse
            let authorizedScope = portControlOnly
                ? await portControlRegistry.authorize(sessionID: id, peerID: clientPeerID)
                : nil
            if !clientCapabilities.has(PeerCapability.portsServeV1) {
                var rejected = Termmesh_Peer_V1_PortsServeResponse()
                rejected.requestID = request.requestID
                rejected.errorCode = "not_negotiated"
                rejected.errorMessage = "ports.serve.v1 was not negotiated"
                response = rejected
            } else if request.requestID.count != 16
                || request.endpointID.count != 16
                || request.ownerGeneration.isEmpty
                || request.idempotencyKey.count != 16
                || (!request.revokeShareID.isEmpty && request.revokeShareID.count != 16)
                || !request.confirm {
                var invalid = Termmesh_Peer_V1_PortsServeResponse()
                invalid.requestID = request.requestID
                invalid.errorCode = "invalid_request"
                invalid.errorMessage = "request identity and explicit confirmation are required"
                response = invalid
            } else if portControlOnly && authorizedScope == nil {
                var unauthorized = Termmesh_Peer_V1_PortsServeResponse()
                unauthorized.requestID = request.requestID
                unauthorized.errorCode = "invalid_scope"
                unauthorized.errorMessage = "the redeemed attachment is no longer active"
                response = unauthorized
            } else if attachments.isEmpty && !portControlOnly {
                var detached = Termmesh_Peer_V1_PortsServeResponse()
                detached.requestID = request.requestID
                detached.errorCode = "not_attached"
                detached.errorMessage = "a live surface attachment is required"
                response = detached
            } else {
                response = await provider.servePort(
                    request,
                    context: PeerPortShareAuthorizationContext(
                        authenticatedPeerID: clientPeerID,
                        attachedSurfaceIDs: authorizedScope.map { Set([$0.surfaceID]) } ?? Set(attachments.keys),
                        controlScope: authorizedScope.map {
                            PeerPortControlAuthorizationContext(
                                authenticatedPeerID: $0.peerID,
                                surfaceID: $0.surfaceID,
                                attachmentGeneration: $0.attachmentGeneration
                            )
                        }
                    )
                )
            }
            var correlated = response
            correlated.requestID = request.requestID
            try await sendEnvelopeWithCorrelation(env.seq) { inner in
                inner.portsServeResponse = correlated
            }

        case (.ready, .input(let input)):
            guard writableAttachments.contains(input.surfaceID),
                  let attachment = attachments[input.surfaceID] else { return }
            switch input.kind {
            case .keys(let keys):
                await attachment.input(keys)
            case .paste(let paste):
                await attachment.input(paste.text)
            case .mouse, .none:
                // Mouse encoding is deferred; drop silently for now.
                break
            }

        case (.ready, .resize(let r)):
            guard let attachment = attachments[r.surfaceID] else { return }
            if r.cols > 0 && r.rows > 0 {
                let previous = lastResizes[r.surfaceID]
                let current = PeerServerInboundAttachment(
                    surfaceID: r.surfaceID, cols: r.cols, rows: r.rows,
                    claimedAuthority: r.claimAuthority
                )
                lastResizes[r.surfaceID] = current
                if previous != current { config.onInboundSessionsChange?() }
                await attachment.resize(PeerResizeRequest(
                    cols: r.cols, rows: r.rows, claimsAuthority: r.claimAuthority,
                    viewerName: clientDisplayName, viewerPeerID: clientPeerID,
                    prefersSmallestGrid: r.preferSmallestGrid
                ))
            }

        case (.ready, .ping(let p)):
            try await sendEnvelopeWithCorrelation(env.seq) { inner in
                var pong = Termmesh_Peer_V1_Pong()
                pong.nonce = p.nonce
                inner.pong = pong
            }

        case (.ready, .goodbye):
            return

        case (.ready, .scrollbackRequest(let request)):
            // The grid model only, as on the daemon (`connection.rs`): only a
            // client that renders the typed snapshot has the empty local
            // scrollback these windows fill.
            guard clientCapabilities.has(PeerCapability.gridSnapshotV1),
                  let attachment = attachments[request.surfaceID] else { return }            // Always answer: the viewer holds every later wheel step until
            // this chunk arrives, so an unanswered request stalls browsing.
            let window = await attachment.scrollback?(request.offsetRows)
                ?? PeerSurfaceScrollback(ansi: Data(), effectiveOffset: 0, atTop: true, totalRows: 0)
            try await sendEnvelopeWithCorrelation(env.seq) { inner in
                var chunk = Termmesh_Peer_V1_ScrollbackChunk()
                chunk.surfaceID = request.surfaceID
                chunk.offsetRows = window.effectiveOffset
                chunk.ansi = window.ansi
                chunk.atTop = window.atTop
                chunk.totalScrollbackRows = window.totalRows
                inner.scrollbackChunk = chunk
            }

        case (.ready, _):
            // Remaining payloads (DataAck, Error inbound, etc.) are either
            // advisory from the client side or shouldn't arrive here.
            // Silent drop matches the Rust server's behavior.
            break
        }
    }

    private func refreshPorts(
        _ request: Termmesh_Peer_V1_PortsObserveRequest,
        afterRevision: UInt64
    ) async -> Termmesh_Peer_V1_PortsObserveResponse {
        let scope = portControlOnly
            ? await portControlRegistry.authorize(sessionID: id, peerID: clientPeerID)
            : nil
        guard state == .ready,
              (portControlOnly ? scope?.surfaceID == request.surfaceID : attachments[request.surfaceID] != nil),
              portObserveSurfaces[request.requestID] == request.surfaceID else {
            portObserveTasks.removeValue(forKey: request.requestID)?.cancel()
            portObserveSurfaces.removeValue(forKey: request.requestID)
            var ended = Termmesh_Peer_V1_PortsObserveResponse()
            ended.requestID = request.requestID
            ended.availability = .unavailable
            ended.errorCode = "detached"
            return ended
        }
        var next = request
        next.afterRevision = afterRevision
        return await provider.observePorts(
            next,
            attachedSurfaceIDs: scope.map { Set([$0.surfaceID]) } ?? Set(attachments.keys),
            controlScope: scope.map {
                PeerPortControlAuthorizationContext(
                    authenticatedPeerID: $0.peerID,
                    surfaceID: $0.surfaceID,
                    attachmentGeneration: $0.attachmentGeneration
                )
            }
        )
    }

    private func sendPortsResponse(_ response: Termmesh_Peer_V1_PortsObserveResponse) async throws {
        guard state == .ready else { return }
        var identifiedResponse = response
        identifiedResponse.hostInstanceID = peerHostInstanceID
        let hostID = peerHostInstanceID.map { String(format: "%02x", $0) }.joined()
        for index in identifiedResponse.endpoints.indices {
            identifiedResponse.endpoints[index].hostInstanceID = hostID
        }
        let reply = identifiedResponse
        try await sendEnvelope { env in env.portsObserveResponse = reply }
    }

    private func cancelPortObservers(surfaceID: Data) async {
        let requestIDs = portObserveSurfaces.compactMap { $0.value == surfaceID ? $0.key : nil }
        for requestID in requestIDs {
            portObserveTasks.removeValue(forKey: requestID)?.cancel()
            portObserveSurfaces.removeValue(forKey: requestID)
            var response = Termmesh_Peer_V1_PortsObserveResponse()
            response.requestID = requestID
            response.availability = .unavailable
            response.errorCode = "detached"
            response.errorMessage = "surface detached"
            try? await sendPortsResponse(response)
        }
    }

    private func surfaceTranscriptResponse(
        _ request: Termmesh_Peer_V1_TeamCallRequest
    ) async -> Termmesh_Peer_V1_TeamCallResponse {
        func failure(_ code: String, _ message: String) -> Termmesh_Peer_V1_TeamCallResponse {
            var response = Termmesh_Peer_V1_TeamCallResponse()
            response.ok = false
            response.errorCode = code
            response.errorMessage = message
            return response
        }
        guard let data = request.paramsJson.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let hex = object["surface_id"] as? String,
              let surfaceID = Self.dataFromHex(hex) else {
            return failure(PeerTeamCall.ErrorCode.invalidParams, "surface_id must be hex")
        }
        guard attachments[surfaceID] != nil else {
            return failure("not_attached", "this connection is not attached to that surface")
        }
        let limit = min(max(object["limit"] as? Int ?? 200, 1), 2_000)
        guard let outcome = await provider.readSurfaceTranscript(surfaceID: surfaceID, limit: limit) else {
            return failure("unsupported", "this host cannot read transcripts")
        }
        var response = Termmesh_Peer_V1_TeamCallResponse()
        switch outcome {
        case .success(let json):
            response.ok = true
            response.resultJson = json
        case .failure(let error):
            response.ok = false
            response.errorCode = error.code
            response.errorMessage = error.message
        }
        return response
    }

    /// Attachment is the authorization, as for `surface.transcript`: a peer
    /// reads only what belongs to a surface it is already streaming.
    private func surfaceBackgroundResponse(
        _ request: Termmesh_Peer_V1_TeamCallRequest
    ) async -> Termmesh_Peer_V1_TeamCallResponse {
        func failure(_ code: String, _ message: String) -> Termmesh_Peer_V1_TeamCallResponse {
            var response = Termmesh_Peer_V1_TeamCallResponse()
            response.ok = false
            response.errorCode = code
            response.errorMessage = message
            return response
        }
        guard let data = request.paramsJson.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let hex = object["surface_id"] as? String,
              let surfaceID = Self.dataFromHex(hex) else {
            return failure(PeerTeamCall.ErrorCode.invalidParams, "surface_id must be hex")
        }
        guard attachments[surfaceID] != nil else {
            return failure("not_attached", "this connection is not attached to that surface")
        }
        let outcome: Result<String, PeerTeamCallFailure>?
        if request.method == "surface.background_log" {
            guard let path = object["output_path"] as? String, !path.isEmpty else {
                return failure(PeerTeamCall.ErrorCode.invalidParams, "output_path is required")
            }
            outcome = await provider.readBackgroundLog(surfaceID: surfaceID, outputPath: path)
        } else if request.method == "surface.agent_background" {
            outcome = await provider.readAgentBackground(surfaceID: surfaceID)
        } else {
            let sessionID = (object["session_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let offset = (object["offset"] as? NSNumber).flatMap { $0.int64Value >= 0 ? $0.uint64Value : nil }
            outcome = await provider.readClaudeBackground(
                surfaceID: surfaceID, sessionID: sessionID, offset: offset
            )
        }
        guard let outcome else {
            return failure("unsupported", "this host cannot read background jobs")
        }
        var response = Termmesh_Peer_V1_TeamCallResponse()
        switch outcome {
        case .success(let json):
            response.ok = true
            response.resultJson = json
        case .failure(let error):
            response.ok = false
            response.errorCode = error.code
            response.errorMessage = error.message
        }
        return response
    }

    private static func dataFromHex(_ value: String) -> Data? {
        guard !value.isEmpty, value.count.isMultiple(of: 2) else { return nil }
        var bytes = Data()
        bytes.reserveCapacity(value.count / 2)
        var index = value.startIndex
        while index < value.endIndex {
            let end = value.index(index, offsetBy: 2)
            guard let byte = UInt8(value[index..<end], radix: 16) else { return nil }
            bytes.append(byte)
            index = end
        }
        return bytes
    }

    // MARK: - attach plumbing

    /// ## The wire↔host seq mapping (R1, peer-relay-bulk-loss)
    ///
    /// Mirrors the Rust host's `connection.rs::spawn_attach_relay` doc
    /// comment exactly — same design, same field pairing, ported to this
    /// direct (non-daemon) host path:
    ///
    /// - **Wire `byte_seq`** (`PtyData.byteSeq`, `pumpByteStream`'s
    ///   `wireSeq`): reset to 0 at the start of every attach, then advanced
    ///   by real bytes plus any tap-side drop width — self-consistent
    ///   within one attach, meaningless across a dead one.
    /// - **Host absolute seq** (`PtyTapChunk.seq` / `PtyTapHub.tapSeq`): one
    ///   monotonic counter per surface, shared by every attach — what
    ///   `PtyTapHub`'s replay ring cuts on.
    ///
    /// `AttachSurface.resumeFromSeq` and `AttachResult.initialSeq` both live
    /// in the **host absolute** space: `initialSeq` tells the client the
    /// absolute seq its wire `byteSeq == 0` maps to for THIS attach, so any
    /// wire `byteSeq = w` it later processes translates to `initialSeq + w`
    /// — computed entirely client-side. A reattach after a gap sends that
    /// value back as `resumeFromSeq`, and `provider.attach` below can use
    /// it directly against its own absolute seq space with no further
    /// conversion.
    ///
    /// Gated on `replay.ring.v1`: a peer that never advertised it may
    /// predate this mapping, so its `resumeFromSeq` is not trusted —
    /// forced to 0, i.e. a fresh full-snapshot attach exactly like before
    /// this field had meaning. Old-peer fallback nuance beyond this gate is
    /// t6's scope.
    private func handleAttach(
        _ req: Termmesh_Peer_V1_AttachSurface,
        correlationID: UInt64
    ) async throws {
        let surface = await provider.listSurfaces().first(where: { $0.surfaceID == req.surfaceID })
        if surface?.surfaceType == "agent", !hasClientCapability(PeerCapability.agentPresentationV1) {
            try await sendEnvelopeWithCorrelation(correlationID) { inner in
                var result = Termmesh_Peer_V1_AttachResult()
                result.surfaceID = req.surfaceID
                result.reason = "agent presentation capability required"
                inner.attachResult = result
            }
            return
        }
        if attachments[req.surfaceID] != nil {
            try await sendEnvelopeWithCorrelation(correlationID) { inner in
                var r = Termmesh_Peer_V1_AttachResult()
                r.accepted = false
                r.reason = "already attached"
                r.surfaceID = req.surfaceID
                inner.attachResult = r
            }
            return
        }

        let resumeFromSeq = (req.resumeFromSeq != 0 && hasClientCapability(PeerCapability.replayRingV1))
            ? req.resumeFromSeq
            : 0

        guard
            let attachment = await provider.attach(
                surfaceID: req.surfaceID,
                clientCols: req.clientCols,
                clientRows: req.clientRows,
                resumeFromSeq: resumeFromSeq,
                clientCapabilities: clientCapabilities
            )
        else {
            try await sendEnvelopeWithCorrelation(correlationID) { inner in
                var r = Termmesh_Peer_V1_AttachResult()
                r.accepted = false
                r.reason = "surface not found"
                r.surfaceID = req.surfaceID
                inner.attachResult = r
            }
            return
        }

        let grantedMode: Termmesh_Peer_V1_AttachMode = {
            switch req.mode {
            case .coWrite, .takeOver: return .coWrite
            default: return .readOnly
            }
        }()

        // `provider.attach` has already taken the surface's attach reference
        // (teal ring, viewer size arbitration), and only an attachment this
        // dictionary holds is reached by `teardownAttachments`. So it has to
        // be registered before the first write that can throw: a send failure
        // on a dying socket ends the session, and an attachment registered
        // after that point was never detached. The host pane then kept a ring
        // nobody was behind and went on sizing its grid for a viewer that died
        // mid-handshake.
        attachments[req.surfaceID] = attachment
        let attachmentGeneration = randomPeerBytes(count: 16)
        attachmentGenerations[req.surfaceID] = attachmentGeneration
        let portsControlNonce: Data? = clientCapabilities.has(PeerCapability.portsControlV1)
            ? await portControlRegistry.issue(
                peerID: clientPeerID, sessionID: id, surfaceID: req.surfaceID,
                generation: attachmentGeneration
            )
            : nil
        if grantedMode == .coWrite { writableAttachments.insert(req.surfaceID) }
        config.onInboundSessionsChange?()

        try await sendEnvelopeWithCorrelation(correlationID) { inner in
            var r = Termmesh_Peer_V1_AttachResult()
            r.accepted = true
            r.surfaceID = req.surfaceID
            r.initialSeq = attachment.initialByteSeq
            r.grantedMode = grantedMode
            r.portsControlNonce = portsControlNonce ?? Data()
            inner.attachResult = r
        }

        if let meta = attachment.workspaceMeta {
            try await sendEnvelope { inner in
                var m = Termmesh_Peer_V1_WorkspaceMeta()
                m.cwd = meta.cwd
                m.branch = meta.branch
                m.ports = meta.ports
                m.latestNotification = meta.latestNotification
                var wu = Termmesh_Peer_V1_WorkspaceUpdate()
                wu.meta = m
                inner.workspaceUpdate = wu
            }
        }

        let surfaceID = req.surfaceID
        let relayTask: Task<Void, Never> = Task { [weak self] in
            guard let self else { return }
            if surface?.surfaceType == "agent" {
                await self.pumpModelStream(surfaceID: surfaceID, attachment: attachment)
            } else {
                await self.pumpByteStream(surfaceID: surfaceID, attachment: attachment)
            }
        }
        relayTasks[surfaceID] = relayTask
    }

    // Model streams coalesce pending states upstream; unlike PTY taps, they
    // can wait for the socket without blocking the agent or losing a frame.
    private func pumpModelStream(surfaceID: Data, attachment: PeerSurfaceAttachment) async {
        var wireSeq: UInt64 = 0
        var lastTapEnd: UInt64?
        var producerFinished = false
        var sendSucceeded = true
        do {
            for await chunk in attachment.byteStream {
                try Task.checkCancellation()
                guard !chunk.bytes.isEmpty else { continue }
                if let lastTapEnd, chunk.seq > lastTapEnd {
                    wireSeq &+= chunk.seq - lastTapEnd
                }
                let startSeq = wireSeq
                wireSeq &+= UInt64(chunk.bytes.count)
                lastTapEnd = chunk.seq &+ UInt64(chunk.bytes.count)
                try await sendEnvelope { env in
                    var data = Termmesh_Peer_V1_PtyData()
                    data.surfaceID = surfaceID
                    data.byteSeq = startSeq
                    data.payload = chunk.bytes
                    env.ptyData = data
                }
            }
            producerFinished = true
        } catch {
            sendSucceeded = false
            PeerServerDiagnostics.record(
                "model-write-error surface=\(PeerServerDiagnostics.shortSurfaceID(surfaceID)) error=\(String(describing: error))"
            )
        }
        await finishByteStream(
            surfaceID: surfaceID, producerFinished: producerFinished, sendSucceeded: sendSucceeded
        )
    }

    /// The producer only computes sequence offsets and admits chunks to its
    /// attachment-local bounded queue. A paired writer owns coalescing and
    /// socket writes, so a full Unix socket cannot stop source consumption.
    private func pumpByteStream(
        surfaceID: Data,
        attachment: PeerSurfaceAttachment
    ) async {
        // Wire seq accounting: rebases the producer's tap-relative chunk
        // seqs to a per-attach 0-based wire seq, PRESERVING inter-chunk
        // holes. A chunk the producer's bounded buffer dropped never
        // arrives here — its width shows up as `chunk.seq > lastTapEnd`
        // and is added to `wireSeq`, so the viewer sees a `byte_seq` jump
        // and its P9 gap heal fires. The old `byteSeq &+= bytes.count`
        // counter only counted DELIVERED chunks: drops left the wire seq
        // contiguous and truncation was undetectable downstream.
        var wireSeq: UInt64 = 0
        var lastTapEnd: UInt64?
        var resyncBoundary: UInt64?
        let canResync = hasClientCapability(PeerCapability.gridSnapshotV1)
            && attachment.resync != nil
        let diagnostics = PeerServerOutboundQueueDiagnostics(surfaceID: surfaceID)
        var snapshotCount = 0
        var lastSnapshotUptime: TimeInterval?
        func waitOutSnapshotFloor() async {
            let wait = PeerServerOutboundOverflowPolicy.snapshotWait(
                sinceLastSnapshot: lastSnapshotUptime,
                now: ProcessInfo.processInfo.systemUptime
            )
            guard wait > 0 else { return }
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
        }
        let queue = PeerServerOutboundQueue(
            onWatermark: { snapshot, percent in
                diagnostics.recordQueueWatermark(snapshot, percent: percent)
            },
            onDrop: { drop in
                diagnostics.record(drop)
                if drop.bytes > 0 {
                    attachment.invalidateInputPath()
                }
            }
        )
        #if DEBUG
        let writeDelayMs: UInt64 = {
            guard let raw = ProcessInfo.processInfo.environment["TERMMESH_E2E_PEER_SERVER_WRITE_DELAY_MS"],
                  let value = UInt64(raw),
                  (1...1000).contains(value) else { return 0 }
            return value
        }()
        if writeDelayMs > 0 && ProcessInfo.processInfo.systemUptime < Self.testWriteDelayDeadline {
            PeerServerDiagnostics.record(
                "test-write-delay active ms=\(writeDelayMs) surface=\(PeerServerDiagnostics.shortSurfaceID(surfaceID))"
            )
        }
        #endif
        let coalescer = PtyDataCoalescer { [weak self] payload, seq, callbackEvents in
            guard let self else { return false }
            do {
                #if DEBUG
                if writeDelayMs > 0 && ProcessInfo.processInfo.systemUptime < Self.testWriteDelayDeadline {
                    try await Task.sleep(nanoseconds: writeDelayMs * 1_000_000)
                }
                #endif
                try await self.sendEnvelope { env in
                    var p = Termmesh_Peer_V1_PtyData()
                    p.surfaceID = surfaceID
                    p.byteSeq = seq
                    p.payload = payload
                    env.ptyData = p
                }
                let deliveredAtNs = DispatchTime.now().uptimeNanoseconds
                for callback in callbackEvents {
                    attachment.observeInputPathDelivery(callback.boundary, deliveredAtNs)
                }
                return true
            } catch {
                PeerServerDiagnostics.record(
                    "pty-write-error surface=\(PeerServerDiagnostics.shortSurfaceID(surfaceID)) error=\(String(describing: error))"
                )
                return false
            }
        } onFailure: {
            await queue.abort()
            attachment.invalidateInputPath()
        }

        await withTaskCancellationHandler(operation: {
            async let writer: Bool = {
                while let entry = await queue.next() {
                    switch entry.kind {
                    case .pty(let bytes, let startSeq):
                        // A zero stamp means the host is not measuring, so
                        // the whole input-path branch drops out here rather
                        // than being paid for and discarded downstream.
                        for callback in entry.callbackEvents {
                            attachment.observeInputPathRawCallback(callback.boundary, callback.atNs)
                        }
                        guard await coalescer.submit(
                            bytes,
                            startSeq: startSeq,
                            callbackEvents: entry.callbackEvents
                        ) else {
                            await queue.abort()
                            return false
                        }
                    case .snapshot(let snapshot):
                        guard await coalescer.flushRemaining() else {
                            await queue.abort()
                            return false
                        }
                        do {
                            try await self.sendEnvelope { env in
                                var grid = Termmesh_Peer_V1_GridSnapshot()
                                grid.surfaceID = surfaceID
                                grid.byteSeq = snapshot.hostByteSeq
                                grid.ansi = snapshot.ansi
                                env.gridSnapshot = grid
                            }
                        } catch {
                            PeerServerDiagnostics.record(
                                "snapshot-write-error surface=\(PeerServerDiagnostics.shortSurfaceID(surfaceID)) error=\(String(describing: error))"
                            )
                            await queue.abort()
                            return false
                        }
                    }
                }
                return await coalescer.flushRemaining()
            }()

            let producerFinished = await withTaskCancellationHandler(operation: {
                for await chunk in attachment.byteStream {
                    if Task.isCancelled { return false }
                    if chunk.bytes.isEmpty { continue }
                    if let boundary = resyncBoundary {
                        let chunkEnd = chunk.seq &+ UInt64(chunk.bytes.count)
                        if chunkEnd <= boundary { continue }
                        // Atomic Ghostty snapshots land only on callback
                        // boundaries. A crossing chunk would therefore mean
                        // a producer violated the bridge contract; never
                        // guess a filtered slice.
                        guard chunk.seq >= boundary else {
                            await queue.abort()
                            return false
                        }
                        if let prevEnd = lastTapEnd, chunk.seq > prevEnd {
                            attachment.invalidateInputPath()
                            guard let capture = attachment.resync,
                                  let snapshot = await capture(),
                                  await queue.installSnapshot(snapshot) else {
                                PeerServerDiagnostics.record(
                                    "resync-failed surface=\(PeerServerDiagnostics.shortSurfaceID(surfaceID)) cancelled=\(Task.isCancelled)"
                                )
                                await queue.abort()
                                return false
                            }
                            snapshotCount += 1
                            lastSnapshotUptime = ProcessInfo.processInfo.systemUptime
                            PeerServerDiagnostics.record("snapshot-heal surface=\(PeerServerDiagnostics.shortSurfaceID(surfaceID)) count=\(snapshotCount) host_seq=\(snapshot.hostByteSeq) reason=gap")
                            resyncBoundary = snapshot.hostByteSeq
                            wireSeq = 0
                            lastTapEnd = snapshot.hostByteSeq
                            continue
                        }
                        let startSeq = chunk.seq &- boundary
                        let admission = await queue.enqueue(
                            chunk.bytes,
                            startSeq: startSeq,
                            callbackEvents: chunk.callbackEvents
                        )
                        switch admission {
                        case .accepted(let drops) where drops.bytes == 0:
                            lastTapEnd = chunkEnd
                            continue
                        case .accepted:
                            await waitOutSnapshotFloor()
                            if Task.isCancelled { return false }
                            diagnostics.recordOverflow(
                                canResync: canResync,
                                snapshotInstalled: snapshotCount > 0
                            )
                            attachment.invalidateInputPath()
                            guard canResync,
                                  let capture = attachment.resync,
                                  let snapshot = await capture(),
                                  await queue.installSnapshot(snapshot) else {
                                PeerServerDiagnostics.record(
                                    "resync-failed surface=\(PeerServerDiagnostics.shortSurfaceID(surfaceID)) cancelled=\(Task.isCancelled)"
                                )
                                await queue.abort()
                                diagnostics.recordAttachmentAbort()
                                return false
                            }
                            snapshotCount += 1
                            lastSnapshotUptime = ProcessInfo.processInfo.systemUptime
                            PeerServerDiagnostics.record("snapshot-heal surface=\(PeerServerDiagnostics.shortSurfaceID(surfaceID)) count=\(snapshotCount) host_seq=\(snapshot.hostByteSeq) reason=overflow")
                            resyncBoundary = snapshot.hostByteSeq
                            wireSeq = 0
                            lastTapEnd = snapshot.hostByteSeq
                            continue
                        case .finished, .aborted:
                            await queue.abort()
                            diagnostics.recordAttachmentAbort()
                            return false
                        }
                    }
                    if let prevEnd = lastTapEnd, chunk.seq > prevEnd {
                        guard canResync else {
                            wireSeq &+= (chunk.seq - prevEnd)
                            lastTapEnd = chunk.seq &+ UInt64(chunk.bytes.count)
                            let startSeq = wireSeq
                            wireSeq &+= UInt64(chunk.bytes.count)
                            switch await queue.enqueue(
                                chunk.bytes,
                                startSeq: startSeq,
                                callbackEvents: chunk.callbackEvents
                            ) {
                            case .accepted:
                                continue
                            case .finished, .aborted:
                                return false
                            }
                        }
                        attachment.invalidateInputPath()
                        guard let capture = attachment.resync else {
                            await queue.abort()
                            return false
                        }
                        guard let snapshot = await capture(),
                              await queue.installSnapshot(snapshot) else {
                            PeerServerDiagnostics.record(
                                "resync-failed surface=\(PeerServerDiagnostics.shortSurfaceID(surfaceID)) cancelled=\(Task.isCancelled)"
                            )
                            await queue.abort()
                            return false
                        }
                        snapshotCount += 1
                        lastSnapshotUptime = ProcessInfo.processInfo.systemUptime
                        PeerServerDiagnostics.record("snapshot-heal surface=\(PeerServerDiagnostics.shortSurfaceID(surfaceID)) count=\(snapshotCount) host_seq=\(snapshot.hostByteSeq) reason=gap")
                        resyncBoundary = snapshot.hostByteSeq
                        wireSeq = 0
                        lastTapEnd = snapshot.hostByteSeq
                        continue
                    }
                    lastTapEnd = chunk.seq &+ UInt64(chunk.bytes.count)
                    let startSeq = wireSeq
                    wireSeq &+= UInt64(chunk.bytes.count)
                    let admission = await queue.enqueue(
                        chunk.bytes,
                        startSeq: startSeq,
                        callbackEvents: chunk.callbackEvents
                    )
                    if PeerServerOutboundOverflowPolicy.requiresTransportReconnect(
                        for: admission,
                        attachmentCount: attachments.count,
                        canResync: canResync
                    ) {
                        if case .accepted(let drop) = admission {
                            let snapshot = await queue.snapshot()
                            let reason = "outbound-overflow"
                            PeerServerDiagnostics.record(
                                "transport-close reason=\(reason) surface=\(PeerServerDiagnostics.shortSurfaceID(surfaceID)) attachments=\(attachments.count) dropped_chunks=\(drop.chunks) dropped_bytes=\(drop.bytes) pending_items=\(snapshot.pendingItems) pending_bytes=\(snapshot.pendingBytes) resync=\(canResync)"
                            )
                        }
                        await queue.abort()
                        await connection.close()
                        return false
                    }
                    switch admission {
                    case .accepted(let drops) where drops.bytes == 0:
                        continue
                    case .accepted:
                        guard canResync else {
                            continue
                        }
                        guard let capture = attachment.resync else {
                            if case .accepted(let drop) = admission {
                                PeerServerDiagnostics.record(
                                    "queue-drop-no-resync surface=\(PeerServerDiagnostics.shortSurfaceID(surfaceID)) attachments=\(attachments.count) dropped_chunks=\(drop.chunks) dropped_bytes=\(drop.bytes)"
                                )
                            }
                            await queue.abort()
                            return false
                        }
                        await waitOutSnapshotFloor()
                        if Task.isCancelled { return false }
                        guard let snapshot = await capture(),
                              await queue.installSnapshot(snapshot) else {
                            PeerServerDiagnostics.record(
                                "resync-failed surface=\(PeerServerDiagnostics.shortSurfaceID(surfaceID)) cancelled=\(Task.isCancelled)"
                            )
                            await queue.abort()
                            return false
                        }
                        snapshotCount += 1
                        lastSnapshotUptime = ProcessInfo.processInfo.systemUptime
                        PeerServerDiagnostics.record("snapshot-heal surface=\(PeerServerDiagnostics.shortSurfaceID(surfaceID)) count=\(snapshotCount) host_seq=\(snapshot.hostByteSeq) reason=overflow")
                        resyncBoundary = snapshot.hostByteSeq
                        wireSeq = 0
                        lastTapEnd = snapshot.hostByteSeq
                        continue
                    case .finished, .aborted:
                        return false
                    }
                }
                return true
            }, onCancel: {
                Task { await queue.abort() }
            })

            if producerFinished && !Task.isCancelled {
                await queue.finish()
            } else {
                await queue.abort()
            }

            let sendSucceeded = await writer
            diagnostics.recordQueueObservation(
                await queue.snapshot(),
                snapshotCount: snapshotCount
            )
            if !sendSucceeded {
                PeerServerDiagnostics.record(
                    "pty-writer-ended surface=\(PeerServerDiagnostics.shortSurfaceID(surfaceID)) cancelled=\(Task.isCancelled)"
                )
            }
            // The writer has sent every final PtyData by now, so the exit lands
            // after the last output, the order term-meshd keeps.
            if producerFinished && sendSucceeded && !Task.isCancelled,
               hasClientCapability(PeerCapability.surfaceExitV1),
               let exit = attachment.exitStatus() {
                await sendSurfaceExited(surfaceID: surfaceID, exit: exit)
            }
            await finishByteStream(
                surfaceID: surfaceID, producerFinished: producerFinished, sendSucceeded: sendSucceeded
            )
        }, onCancel: {
            Task { await queue.abort() }
        })
    }

    private func sendSurfaceExited(surfaceID: Data, exit: PeerSurfaceExit) async {
        do {
            try await sendEnvelope { env in
                var exited = Termmesh_Peer_V1_SurfaceExited()
                exited.surfaceID = surfaceID
                exited.exitCode = exit.exitCode
                exited.signal = exit.signal
                exited.reason = exit.reason
                env.surfaceExited = exited
            }
            PeerServerDiagnostics.record(
                "surface-exited surface=\(PeerServerDiagnostics.shortSurfaceID(surfaceID)) code=\(exit.exitCode) signal=\(exit.signal) reason=\(exit.reason)"
            )
        } catch {
            PeerServerDiagnostics.record(
                "surface-exited-write-error surface=\(PeerServerDiagnostics.shortSurfaceID(surfaceID)) error=\(String(describing: error))"
            )
        }
    }

    private func finishByteStream(surfaceID: Data, producerFinished: Bool, sendSucceeded: Bool) async {
        // Only a cancellation (client detach, goodbye, session end) is
        // an expected stop. A failed send, an aborted producer (resync
        // capture failure, crossing chunk) and a finished producer (a
        // raw-drain overflow finishes every stream of the pane) all leave
        // the attachment unable to carry output.
        if !Task.isCancelled {
            await cancelPortObservers(surfaceID: surfaceID)
            await detachSurface(id: surfaceID)
            // A connection left open with nothing attached looks healthy
            // to the viewer: heartbeats still answer, so it never learns
            // the output stopped and never reattaches. Closing it turns
            // the silent freeze into an EOF the viewer recovers from. A
            // connection that also carries the workspace-list
            // subscription or a leader call is left alone: closing it
            // would take those down with the pane.
            if attachments.isEmpty && !workspaceListSubscribed && pendingLeaderCalls.isEmpty {
                PeerServerDiagnostics.record(
                    "transport-close reason=attachment-ended surface=\(PeerServerDiagnostics.shortSurfaceID(surfaceID)) producer_finished=\(producerFinished) send_ok=\(sendSucceeded)"
                )
                await connection.close()
            }
        }
    }

    private func detachSurface(id: Data) async {
        if let generation = attachmentGenerations[id] {
            await portControlRegistry.invalidateAttachment(
                sessionID: self.id, surfaceID: id, generation: generation
            )
        }
        await cancelPortReadinessLeases(surfaceID: id)
        writableAttachments.remove(id)
        relayTasks.removeValue(forKey: id)?.cancel()
        lastResizes.removeValue(forKey: id)
        attachmentGenerations.removeValue(forKey: id)
        if let attachment = attachments.removeValue(forKey: id) {
            attachment.invalidateInputPath()
            config.onInboundSessionsChange?()
            await attachment.detach()
        }
    }

    private func cancelPortReadinessLeases(surfaceID: Data) async {
        let ids = portReadinessGrants.compactMap { key, grant in
            grant.surfaceID == surfaceID ? key : nil
        }
        for id in ids {
            portReadinessGrants.removeValue(forKey: id)
            await provider.cancelPortForward(leaseID: id)
        }
    }

    private func pruneExpiredPortReadinessGrants() async {
        let expired = portReadinessGrants.compactMap { id, grant in
            grant.expiresAt <= Date() ? id : nil
        }
        for id in expired {
            portReadinessGrants.removeValue(forKey: id)
            await provider.cancelPortForward(leaseID: id)
        }
    }

    // MARK: - framing helpers

    private func nextSeq() -> UInt64 {
        seq += 1
        return seq
    }

    private func sendEnvelope(configure: (inout Termmesh_Peer_V1_Envelope) -> Void) async throws {
        try await sendEnvelopeWithCorrelation(0, configure: configure)
    }

    private func finishAddOriginPane(
        _ response: Termmesh_Peer_V1_AddOriginPaneResponse,
        correlation: UInt64
    ) async {
        addOriginPaneRunning -= 1
        try? await sendAddOriginPaneResponse(response, correlation: correlation)
    }

    private func sendAddOriginPaneResponse(
        _ response: Termmesh_Peer_V1_AddOriginPaneResponse,
        correlation: UInt64
    ) async throws {
        guard state == .ready else { return }
        try await sendEnvelopeWithCorrelation(correlation) { inner in
            inner.addOriginPaneResponse = response
        }
    }

    private func sendEnvelopeWithCorrelation(
        _ correlation: UInt64,
        configure: (inout Termmesh_Peer_V1_Envelope) -> Void
    ) async throws {
        var env = Termmesh_Peer_V1_Envelope()
        env.seq = nextSeq()
        env.correlationID = correlation
        configure(&env)
        let data = try encodeFrame(env)
        try await connection.write(data)
    }

    private func sendError(code: UInt32, message: String) async throws {
        try await sendEnvelope { env in
            var err = Termmesh_Peer_V1_Error()
            err.code = code
            err.message = message
            env.error = err
        }
    }

    private func readFrame() async throws -> Termmesh_Peer_V1_Envelope {
        while true {
            if let env = try decodeFrame(from: &pendingInbound) {
                return env
            }
            let chunk = try await connection.read()
            if chunk.isEmpty {
                throw PeerSessionError.unexpectedEof
            }
            pendingInbound.append(chunk)
        }
    }
}

private func majorPart(of semver: String) -> Substring {
    semver.split(separator: ".").first ?? Substring(semver)
}

/// `Hello.host_instance_id` for every server in this process. A GUI host's
/// surfaces live in the app process itself, so they all end together.
let peerHostInstanceID = randomPeerBytes(count: 16)

private func randomPeerBytes(count: Int) -> Data {
    #if canImport(Darwin)
    // SecRandomCopyBytes is the documented CSPRNG entry point on
    // Darwin. Avoids the structural fixed bits of UUIDv4 (version /
    // variant nibbles) that the previous implementation embedded in
    // every 16-byte chunk of the nonce.
    var bytes = [UInt8](repeating: 0, count: count)
    let rc = bytes.withUnsafeMutableBufferPointer { buf -> Int32 in
        guard let base = buf.baseAddress else { return errSecParam }
        return SecRandomCopyBytes(kSecRandomDefault, count, base)
    }
    if rc == errSecSuccess {
        return Data(bytes)
    }
    #endif
    // Fallback: the original UUID-concat path. Worse than the
    // CSPRNG but better than panicking if SecRandom ever returns an
    // error (which shouldn't happen in practice).
    var data = Data()
    data.reserveCapacity(count)
    while data.count < count {
        var uuid = UUID().uuid
        withUnsafeBytes(of: &uuid) { data.append(contentsOf: $0) }
    }
    return data.prefix(count)
}
