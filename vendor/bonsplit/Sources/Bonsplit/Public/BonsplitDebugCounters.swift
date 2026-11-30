import AppKit
import Foundation

#if DEBUG
/// Debug-only counters for Bonsplit internal behavior.
///
/// These are intended for automated tests (via cmuxterm's debug socket) to
/// detect transient structural updates that can cause visible flashes.
public enum BonsplitDebugCounters {
    public private(set) static var arrangedSubviewUnderflowCount: Int = 0

    public static func reset() {
        arrangedSubviewUnderflowCount = 0
    }

    internal static func recordArrangedSubviewUnderflow() {
        arrangedSubviewUnderflowCount += 1
    }
}

/// Lets a debug command move a divider through the path a pointer drag
/// takes. A split view updates the model only while the left mouse button is
/// down on its divider, and a command has no pointer to hold down.
public enum BonsplitDebugDividerDrag {
    /// While set, a divider move this split view reports is treated as a step
    /// of a pointer drag. A split nested inside it still resizes passively,
    /// as it does under a real drag. Main thread only.
    nonisolated(unsafe) public static weak var simulatedSplitView: NSSplitView?
}
#endif
