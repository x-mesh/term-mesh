import AppKit
import SwiftUI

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
                Button(model.config.close) { model.close() }
            }
            if model.helperRuns {
                Button(model.config.retry) { model.retry() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(.top, 4)
    }
}

/// The window that stands in for term-mesh while brew replaces the app. It
/// runs from a copy outside the bundle, since brew removes the bundle, and
/// brew-upgrade-helper.sh is its parent.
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
        let model = UpdateProgressModel(config: config, directory: directory, system: .live)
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
