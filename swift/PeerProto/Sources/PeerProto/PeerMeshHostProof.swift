import Foundation

public struct PeerMeshHostPrincipal: Equatable, Sendable {
    public let fingerprint: String

    public init?(fingerprint: String) {
        guard fingerprint.utf8.count == 64,
              fingerprint.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { return nil }
        self.fingerprint = fingerprint
    }
}

public struct PeerMeshHostProof: Sendable {
    static let capability = "mesh.host-proof.v1"
    static let method = "mesh-host-ed25519-v1"

    public let sender: Data
    public let signature: Data

    public init?(sender: Data, signature: Data) {
        guard sender.count == 32, signature.count == 64 else { return nil }
        self.sender = sender
        self.signature = signature
    }
}
