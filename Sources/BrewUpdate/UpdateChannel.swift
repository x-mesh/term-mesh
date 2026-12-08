import Foundation

/// A term-mesh release version: `X.Y.Z` on the stable channel or
/// `X.Y.Z-preview.N` on the preview channel, with an optional leading `v`.
///
/// A preview sorts below the release it leads up to:
/// `0.315.0-preview.3 < 0.315.0 < 0.316.0-preview.1`. Splitting on "." alone
/// reads `0.315.0-preview.1` as 0.315.1, which ranks it above stable 0.315.0.
struct ReleaseVersion: Comparable, CustomStringConvertible {
    let major: Int
    let minor: Int
    let patch: Int
    let preview: Int?

    init?(_ raw: String) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("v") { text.removeFirst() }
        var core = Substring(text)
        var previewNumber: Int?
        if let marker = text.range(of: "-preview.") {
            core = text[text.startIndex..<marker.lowerBound]
            guard let number = Int(text[marker.upperBound...]), number >= 0 else { return nil }
            previewNumber = number
        }
        let parts = core.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        let numbers = parts.compactMap { Int($0) }
        guard numbers.count == 3, numbers.allSatisfy({ $0 >= 0 }) else { return nil }
        major = numbers[0]
        minor = numbers[1]
        patch = numbers[2]
        preview = previewNumber
    }

    var isPreview: Bool { preview != nil }

    var description: String {
        let base = "\(major).\(minor).\(patch)"
        return preview.map { "\(base)-preview.\($0)" } ?? base
    }

    static func < (lhs: ReleaseVersion, rhs: ReleaseVersion) -> Bool {
        if (lhs.major, lhs.minor, lhs.patch) != (rhs.major, rhs.minor, rhs.patch) {
            return (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
        }
        switch (lhs.preview, rhs.preview) {
        case let (left?, right?): return left < right
        case (.some, .none): return true
        default: return false
        }
    }
}

/// The Homebrew cask a term-mesh install updates from. The two casks install
/// the same bundle and declare `conflicts_with` on each other, so the
/// Caskroom holds at most one of them.
enum UpdateChannel: String, CaseIterable {
    case stable
    case preview

    var caskToken: String {
        switch self {
        case .stable: return "term-mesh"
        case .preview: return "term-mesh@preview"
        }
    }

    static let tap = "x-mesh/tap"

    /// The tap-qualified name, for brew commands that must not resolve a bare
    /// token against another tap.
    var fullCaskName: String { "\(Self.tap)/\(caskToken)" }

    /// The `version "…"` stanza of a rendered cask file.
    static func caskVersion(inCaskFile body: String) -> String? {
        for line in body.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("version \"") else { continue }
            let rest = trimmed.dropFirst("version \"".count)
            guard let end = rest.firstIndex(of: "\"") else { return nil }
            let version = String(rest[..<end])
            return version.isEmpty ? nil : version
        }
        return nil
    }

    var displayName: String {
        switch self {
        case .stable: return "Stable"
        case .preview: return "Preview"
        }
    }

    /// The channel the Caskroom says is installed, or nil when neither cask is.
    /// Both present means someone bypassed `conflicts_with`; stable wins
    /// because it is the cask every install had before the preview channel.
    static func installed(isCaskInstalled: (String) -> Bool) -> UpdateChannel? {
        if isCaskInstalled(UpdateChannel.stable.caskToken) { return .stable }
        if isCaskInstalled(UpdateChannel.preview.caskToken) { return .preview }
        return nil
    }
}

/// What the updater does when the user's chosen channel is not the installed one.
///
/// Moving to preview happens at once: a stable release also moves the preview
/// cask, so preview is never behind stable. Moving back to stable waits until a
/// stable release reaches the installed preview version, so the app never
/// installs an older build over data a newer one already wrote.
enum ChannelSwitchPlan: Equatable {
    case none
    case switchNow(to: UpdateChannel)
    /// Preview updates pause until stable reaches `installed`.
    case waitForStable(installed: String)
    case switchToStable(version: String)

    static func make(
        installed: UpdateChannel,
        target: UpdateChannel,
        installedVersion: String,
        stableVersion: String?
    ) -> ChannelSwitchPlan {
        guard installed != target else { return .none }
        guard target == .stable else { return .switchNow(to: target) }
        guard let stableVersion,
              let stable = ReleaseVersion(stableVersion),
              let current = ReleaseVersion(installedVersion),
              stable >= current
        else { return .waitForStable(installed: installedVersion) }
        return .switchToStable(version: stableVersion)
    }
}
