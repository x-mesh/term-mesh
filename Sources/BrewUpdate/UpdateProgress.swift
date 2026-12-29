import Foundation

/// What the update progress window shows. The app writes it as JSON before it
/// quits, because the window's own process has no string catalog.
struct UpdateProgressConfig: Codable, Equatable {
    var appPath: String
    var logPath: String
    var title: String
    var installing: String
    var reopening: String
    /// Empty when no shell outlives the app.
    var shellsKept: String
    var failedTitle: String
    /// Shown when the installed app is still complete.
    var failedAppKept: String
    /// Shown when the failed update left no app to open.
    var failedAppMissing: String
    var showLog: String
    var openInstalled: String
    var retry: String
    var close: String
}

/// The files the app, brew-upgrade-helper.sh and the window share. The helper
/// spells the same names.
enum UpdateProgressFiles {
    static let executable = "update-progress"
    static let config = "config.json"
    /// The helper's current phase.
    static let phase = "phase"
    /// The button the user pressed after a failure.
    static let answer = "answer"

    static var defaultDirectory: URL {
        URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Caches/term-mesh/update-progress")
    }
}

enum UpdateProgressPhase: String {
    case installing, reopening, failed
}

enum UpdateProgressDecision: Equatable {
    case show(UpdateProgressPhase)
    case close

    /// How long the window waits for the reopened app to show a window. An
    /// app that crashes at launch or opens hidden never shows one.
    static let reopenLimit: TimeInterval = 20

    static func decide(
        phase: UpdateProgressPhase,
        phaseAge: TimeInterval,
        helperRuns: Bool,
        appRuns: Bool,
        appWasReopened: Bool,
        appShowsWindow: Bool
    ) -> UpdateProgressDecision {
        switch phase {
        case .installing:
            // A helper that died here never relaunches the app. The app it was
            // updating can still be quitting, which is not the user's opening it.
            return helperRuns ? .show(.installing) : failure(appRuns: appWasReopened)
        case .reopening:
            return appShowsWindow || phaseAge >= reopenLimit ? .close : .show(.reopening)
        case .failed:
            return failure(appRuns: appRuns)
        }
    }

    /// The user can open the app beside a failure. The window then leaves:
    /// it would follow the files of the next update, and its helper would
    /// keep that update out.
    private static func failure(appRuns: Bool) -> UpdateProgressDecision {
        appRuns ? .close : .show(.failed)
    }
}
