import Foundation

/// Puts the update progress window outside the bundle, where it survives brew
/// removing the app. brew-upgrade-helper.sh starts it.
@MainActor
enum UpdateProgressWindow {
    static func prepare(
        version: String,
        caskToken: String,
        bundle: Bundle = .main,
        directory: URL = UpdateProgressFiles.defaultDirectory,
        shellCount: Int
    ) throws -> String {
        guard let source = bundle.resourceURL?.appendingPathComponent("bin/\(UpdateProgressFiles.executable)") else {
            throw CocoaError(.fileNoSuchFile)
        }
        let files = FileManager.default
        try? files.removeItem(at: directory)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        try files.copyItem(at: source, to: directory.appendingPathComponent(UpdateProgressFiles.executable))
        try JSONEncoder()
            .encode(config(version: version, caskToken: caskToken, appPath: bundle.bundlePath, shellCount: shellCount))
            .write(to: directory.appendingPathComponent(UpdateProgressFiles.config))
        return directory.path
    }

    static func config(
        version: String, caskToken: String, appPath: String, shellCount: Int
    ) -> UpdateProgressConfig {
        let localized = { (key: String) in LanguageSettings.localized(key) }
        return UpdateProgressConfig(
            appPath: appPath,
            logPath: NSHomeDirectory() + "/Library/Logs/term-mesh-brew-upgrade.log",
            title: localized("Updating term-mesh"),
            installing: String(format: localized("Installing %@…"), version),
            reopening: localized("Reopening…"),
            shellsKept: shellCount > 0 ? String(format: localized("%lld shell(s) keep running."), shellCount) : "",
            failedTitle: localized("Could not install the update"),
            failedAppKept: localized("Homebrew could not replace the app. The previous version is still installed."),
            failedAppMissing: String(
                format: localized("Homebrew could not replace the app, and no complete copy is installed. Reinstall it with: %@"),
                "brew install --cask --force x-mesh/tap/\(caskToken)"
            ),
            showLog: localized("Show Log"),
            openInstalled: localized("Open Previous Version"),
            retry: localized("Try Again"),
            close: localized("Close")
        )
    }
}
