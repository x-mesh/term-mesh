import AppKit
import SwiftUI

/// What the update progress window needs from the system, so a test can stand
/// in for it.
@MainActor
struct UpdateProgressSystem {
    let helperRuns: () -> Bool
    let runningAppPIDs: (_ appPath: String) -> Set<pid_t>
    let showsWindow: (Set<pid_t>) -> Bool
    let openApp: (_ appPath: String, _ done: @escaping @MainActor () -> Void) -> Void
    let quit: () -> Void

    static var live: Self {
        let helper = getppid()
        return Self(
            helperRuns: { getppid() == helper },
            // Any version of the app counts, so this works for a channel switch
            // to a build that does not know this window.
            runningAppPIDs: { appPath in
                let path = URL(fileURLWithPath: appPath).resolvingSymlinksInPath().path
                return Set(NSWorkspace.shared.runningApplications
                    .filter { $0.bundleURL?.resolvingSymlinksInPath().path == path }
                    .map(\.processIdentifier))
            },
            showsWindow: { pids in
                guard !pids.isEmpty,
                      let windows = CGWindowListCopyWindowInfo(
                          [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
                      ) as? [[String: Any]] else { return false }
                return windows.contains {
                    guard let pid = $0[kCGWindowOwnerPID as String] as? pid_t else { return false }
                    return pids.contains(pid) && $0[kCGWindowLayer as String] as? Int == 0
                }
            },
            openApp: { appPath, done in
                NSWorkspace.shared.openApplication(
                    at: URL(fileURLWithPath: appPath), configuration: .init()
                ) { _, _ in
                    Task { @MainActor in done() }
                }
            },
            quit: { NSApp.terminate(nil) }
        )
    }
}

/// The state and the buttons of the update progress window.
@MainActor
final class UpdateProgressModel: ObservableObject {
    @Published private(set) var phase = UpdateProgressPhase.installing
    let config: UpdateProgressConfig
    let icon: NSImage
    private let directory: URL
    private let system: UpdateProgressSystem
    private var lastReported = UpdateProgressPhase.installing
    private var phaseStarted = Date()
    /// A retry the helper has not picked up yet: the phase file still says failed.
    private var retrying = false
    var onFailure: () -> Void = {}

    init(config: UpdateProgressConfig, directory: URL, system: UpdateProgressSystem) {
        self.config = config
        self.directory = directory
        self.system = system
        icon = Self.loadedIcon(of: config.appPath)
    }

    /// Drawn now: an icon that loads later would find no bundle.
    private static func loadedIcon(of path: String) -> NSImage {
        let source = NSWorkspace.shared.icon(forFile: path)
        let size = NSSize(width: 128, height: 128)
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 128, pixelsHigh: 128, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ), let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return source }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        source.draw(in: NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        let image = NSImage(size: size)
        image.addRepresentation(bitmap)
        return image
    }

    var helperRuns: Bool { system.helperRuns() }

    var appIsComplete: Bool {
        FileManager.default.fileExists(atPath: config.appPath + "/Contents/Info.plist")
    }

    /// The app this update closes, when it still runs as the window comes up.
    private lazy var quittingAppPIDs = system.runningAppPIDs(config.appPath)

    func poll() {
        let text = try? String(contentsOf: directory.appendingPathComponent(UpdateProgressFiles.phase), encoding: .utf8)
        var reported = text.flatMap { UpdateProgressPhase(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            ?? .installing
        if reported != .failed { retrying = false }
        if retrying { reported = .installing }
        if reported != lastReported {
            lastReported = reported
            phaseStarted = Date()
        }
        let appPIDs = system.runningAppPIDs(config.appPath)
        switch UpdateProgressDecision.decide(
            phase: reported,
            phaseAge: Date().timeIntervalSince(phaseStarted),
            helperRuns: helperRuns,
            appRuns: !appPIDs.isEmpty,
            appWasReopened: !appPIDs.isSubset(of: quittingAppPIDs),
            appShowsWindow: reported == .reopening && system.showsWindow(appPIDs)
        ) {
        case .close:
            close()
        case .show(let next):
            guard next != phase else { return }
            phase = next
            if next == .failed { onFailure() }
        }
    }

    func retry() {
        answer("retry")
        retrying = true
        poll()
    }

    func openInstalled() {
        if helperRuns {
            answer("open")
            return
        }
        system.openApp(config.appPath) { [system] in system.quit() }
    }

    func close() {
        system.quit()
    }

    func showLog() {
        NSWorkspace.shared.open(URL(fileURLWithPath: config.logPath))
    }

    private func answer(_ text: String) {
        try? text.write(
            to: directory.appendingPathComponent(UpdateProgressFiles.answer), atomically: true, encoding: .utf8
        )
    }
}
