import AppKit
import SwiftUI

/// The window that stands in for term-mesh while brew replaces the app. It
/// runs from a copy outside the bundle, since brew removes the bundle, and
/// brew-upgrade-helper.sh is its parent.
@MainActor
final class UpdateProgressModel: ObservableObject {
    @Published private(set) var phase = UpdateProgressPhase.installing
    let config: UpdateProgressConfig
    let icon: NSImage
    private let directory: URL
    private let helper = getppid()
    private var lastReported = UpdateProgressPhase.installing
    private var phaseStarted = Date()
    /// A retry the helper has not picked up yet: the phase file still says failed.
    private var retrying = false
    var onFailure: () -> Void = {}

    init(config: UpdateProgressConfig, directory: URL) {
        self.config = config
        self.directory = directory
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

    var helperRuns: Bool { getppid() == helper }

    var appIsComplete: Bool {
        FileManager.default.fileExists(atPath: config.appPath + "/Contents/Info.plist")
    }

    /// The app this update closes, when it still runs as the window comes up.
    private lazy var quittingAppPIDs = runningAppPIDs()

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
        let appPIDs = runningAppPIDs()
        switch UpdateProgressDecision.decide(
            phase: reported,
            phaseAge: Date().timeIntervalSince(phaseStarted),
            helperRuns: helperRuns,
            appRuns: !appPIDs.isEmpty,
            appWasReopened: !appPIDs.isSubset(of: quittingAppPIDs),
            appShowsWindow: reported == .reopening && showsWindow(appPIDs)
        ) {
        case .close:
            NSApp.terminate(nil)
        case .show(let next):
            guard next != phase else { return }
            phase = next
            if next == .failed { onFailure() }
        }
    }

    /// Any version of the app counts, so this works for a channel switch to
    /// a build that does not know this window.
    private func runningAppPIDs() -> Set<pid_t> {
        let path = URL(fileURLWithPath: config.appPath).resolvingSymlinksInPath().path
        return Set(NSWorkspace.shared.runningApplications
            .filter { $0.bundleURL?.resolvingSymlinksInPath().path == path }
            .map(\.processIdentifier))
    }

    private func showsWindow(_ pids: Set<pid_t>) -> Bool {
        guard !pids.isEmpty,
              let windows = CGWindowListCopyWindowInfo(
                  [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
              ) as? [[String: Any]] else { return false }
        return windows.contains {
            guard let pid = $0[kCGWindowOwnerPID as String] as? pid_t else { return false }
            return pids.contains(pid) && $0[kCGWindowLayer as String] as? Int == 0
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
        NSWorkspace.shared.openApplication(
            at: URL(fileURLWithPath: config.appPath), configuration: .init()
        ) { _, _ in
            Task { @MainActor in NSApp.terminate(nil) }
        }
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

struct UpdateProgressView: View {
    @ObservedObject var model: UpdateProgressModel

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            Image(nsImage: model.icon).resizable().frame(width: 56, height: 56).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 8) {
                if model.phase == .failed { failure } else { progress }
            }
            .frame(width: 300, alignment: .leading)
        }
        .padding(20)
        .fixedSize()
    }

    @ViewBuilder private var progress: some View {
        Text(model.config.title).font(.headline)
        ProgressView().progressViewStyle(.linear)
        Text(model.phase == .reopening ? model.config.reopening : model.config.installing)
            .font(.subheadline).foregroundStyle(.secondary)
        if !model.config.shellsKept.isEmpty {
            Text(model.config.shellsKept).font(.subheadline).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var failure: some View {
        let complete = model.appIsComplete
        Text(model.config.failedTitle).font(.headline)
        Text(complete ? model.config.failedAppKept : model.config.failedAppMissing)
            .font(.subheadline).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
        HStack {
            Button(model.config.showLog) { model.showLog() }
            Spacer()
            if complete {
                Button(model.config.openInstalled) { model.openInstalled() }
            } else {
                Button(model.config.close) { NSApp.terminate(nil) }
            }
            if model.helperRuns {
                Button(model.config.retry) { model.retry() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(.top, 4)
    }
}

@main
enum UpdateProgressApp {
    @MainActor
    static func main() {
        let directory = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "")
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(UpdateProgressFiles.config)),
              let config = try? JSONDecoder().decode(UpdateProgressConfig.self, from: data) else {
            FileHandle.standardError.write(Data("usage: update-progress <directory with config.json>\n".utf8))
            exit(64)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let model = UpdateProgressModel(config: config, directory: directory)
        let hosting = NSHostingController(rootView: UpdateProgressView(model: model))
        hosting.sizingOptions = .preferredContentSize
        // The title bar is transparent and empty, so it takes no room.
        hosting.safeAreaRegions = []
        let window = NSWindow(contentViewController: hosting)
        window.styleMask = [.titled, .fullSizeContentView]
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.title = config.title
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(button)?.isHidden = true
        }
        window.isMovableByWindowBackground = true
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        // The hosting controller sizes the window only later, off its center.
        window.setContentSize(hosting.view.fittingSize)
        window.center()
        window.orderFrontRegardless()
        model.onFailure = {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
        let timer = Timer(timeInterval: 0.2, repeats: true) { _ in
            MainActor.assumeIsolated { model.poll() }
        }
        RunLoop.main.add(timer, forMode: .common)
        app.run()
    }
}
