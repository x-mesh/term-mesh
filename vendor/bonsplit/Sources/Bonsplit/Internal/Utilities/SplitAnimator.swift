import Foundation
import AppKit
import QuartzCore

/// Animates split view divider positions with display-synced updates and pixel-perfect positioning
@MainActor
final class SplitAnimator {

    // MARK: - Types

    private struct DividerAnimation {
        weak var splitView: NSSplitView?
        let startPosition: CGFloat
        let endPosition: CGFloat
        let startTime: CFTimeInterval
        let duration: CFTimeInterval
        let onComplete: (() -> Void)?
    }

    private struct ProgressAnimation {
        /// Set on the first display frame, not when the animation is requested:
        /// the layout that starts a zoom can hold the main thread for most of
        /// the duration, and a clock started earlier would skip those frames.
        var startTime: CFTimeInterval?
        let duration: CFTimeInterval
        let step: (CGFloat) -> Void
        let onComplete: () -> Void
    }

    private enum Motion {
        case divider(DividerAnimation)
        case progress(ProgressAnimation)
    }

    private struct Entry {
        var motion: Motion
        let frames: FrameSource
        var frameCount = 0
#if DEBUG
        var stats: FrameStats
#endif
    }

    /// The display link of the view an animation moves. It follows the refresh
    /// rate of the screen that view is on and calls back on the main run loop,
    /// with the time the frame it asks for will be shown.
    @MainActor
    private final class FrameSource: NSObject {
        private var link: CADisplayLink?
        private let onFrame: (CFTimeInterval) -> Void

        init(view: NSView, onFrame: @escaping (CFTimeInterval) -> Void) {
            self.onFrame = onFrame
            super.init()
            let link = view.displayLink(target: self, selector: #selector(frame(_:)))
            link.add(to: .main, forMode: .common)
            self.link = link
        }

        /// The link retains its target, so every source must be stopped.
        func stop() {
            link?.invalidate()
            link = nil
        }

        @objc private func frame(_ link: CADisplayLink) {
            onFrame(link.targetTimestamp)
        }
    }

    // MARK: - Properties

    private var entries: [UUID: Entry] = [:]

    /// Shared animator instance
    static let shared = SplitAnimator()

    /// Default animation duration in seconds
    nonisolated static let defaultAnimationDuration: CFTimeInterval = 0.16

    /// A view's display link stops calling back while the view cannot be seen
    /// (a hidden workspace, an occluded or minimized window). An animation
    /// that got no frame across two checks in a row is moved to its end, so
    /// its completion still runs.
    private static let stallCheckInterval: TimeInterval = 0.25

    // MARK: - Initialization

    private init() {}

    // MARK: - Animation Control

    @discardableResult
    func animate(
        splitView: NSSplitView,
        from startPosition: CGFloat,
        to endPosition: CGFloat,
        duration: CFTimeInterval = SplitAnimator.defaultAnimationDuration,
        onComplete: (() -> Void)? = nil
    ) -> UUID {
        splitView.layoutSubtreeIfNeeded()
        splitView.setPosition(round(startPosition), ofDividerAt: 0)
        splitView.layoutSubtreeIfNeeded()

        return start(
            .divider(DividerAnimation(
                splitView: splitView,
                startPosition: startPosition,
                endPosition: endPosition,
                startTime: CACurrentMediaTime(),
                duration: duration,
                onComplete: onComplete
            )),
            in: splitView,
            label: "divider"
        )
    }

    /// Calls `step` once per display frame of `view` with the eased progress
    /// (0...1), then `onComplete` after the final step. The first step runs at
    /// once; `duration` is counted from the first display frame after this call.
    @discardableResult
    func animateProgress(
        in view: NSView,
        duration: CFTimeInterval,
        step: @escaping (CGFloat) -> Void,
        onComplete: @escaping () -> Void
    ) -> UUID {
        step(0)
        return start(
            .progress(ProgressAnimation(startTime: nil, duration: duration, step: step, onComplete: onComplete)),
            in: view,
            label: "progress"
        )
    }

    func cancel(_ id: UUID) {
        entries.removeValue(forKey: id)?.frames.stop()
    }

    private func start(_ motion: Motion, in view: NSView, label: String) -> UUID {
        let id = UUID()
        let frames = FrameSource(view: view) { [weak self] time in
            self?.advance(id, to: time)
        }
#if DEBUG
        entries[id] = Entry(
            motion: motion,
            frames: frames,
            stats: FrameStats(label: label)
        )
#else
        entries[id] = Entry(motion: motion, frames: frames)
#endif
        scheduleStallCheck(for: id, framesAtLastCheck: nil, idleChecks: 0)
        return id
    }

    private func scheduleStallCheck(for id: UUID, framesAtLastCheck: Int?, idleChecks: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.stallCheckInterval) { [weak self] in
            guard let self, let frames = self.entries[id]?.frameCount else { return }
            // One check without a frame is not enough: a main thread held for
            // the whole interval runs this check before the frames it delayed.
            let idle = frames == framesAtLastCheck ? idleChecks + 1 : 0
            if idle >= 2 {
                self.finish(id, stalled: true)
            } else {
                self.scheduleStallCheck(for: id, framesAtLastCheck: frames, idleChecks: idle)
            }
        }
    }

    /// Smoothstep. The host re-lays out the pane's content on every step, and
    /// content follows a step one frame late: a curve that front-loads the
    /// motion (the divider's exponential ease-out covers half the distance in
    /// the first tenth of the time) leaves the content visibly behind the pane.
    /// This one never moves more than 1.5x the average distance per frame.
    private static func eased(_ progress: Double) -> Double {
        let t = min(max(progress, 0.0), 1.0)
        return t * t * (3.0 - 2.0 * t)
    }

    /// Rex Natural-style landing for pane geometry: travel reaches the target
    /// quickly, passes it by a deliberately small amount, then settles. This
    /// is used only for divider-driven pane open/close transitions. Zoom keeps
    /// `eased(_:)` because reflowing a full terminal beyond its final bounds is
    /// visually noisy.
    private static func naturalDividerEased(_ progress: Double) -> Double {
        let t = min(max(progress, 0.0), 1.0) - 1.0
        // A smaller value extends the deceleration while reducing the final
        // pass beyond the target. It gives terminal reflow more evenly spaced
        // frame deltas than the tighter 280 ms landing.
        let overshoot = 0.46
        return 1.0 + t * t * ((overshoot + 1.0) * t + overshoot)
    }

    // MARK: - Frame Update

    /// Moves one animation to where it belongs at `time`, the moment the frame
    /// being prepared reaches the screen.
    private func advance(_ id: UUID, to time: CFTimeInterval) {
        guard var entry = entries[id] else { return }
        entry.frameCount += 1
#if DEBUG
        let began = CACurrentMediaTime()
        defer { entries[id]?.stats.record(callback: began, clock: time, cost: CACurrentMediaTime() - began) }
#endif

        switch entry.motion {
        case .divider(let animation):
            entries[id] = entry
            guard let splitView = animation.splitView else {
                // Still report the end: a caller may be holding state until
                // the slide stops, and a torn-down split view stops it too.
                finish(id, stalled: false)
                return
            }
            let progress = min(max((time - animation.startTime) / animation.duration, 0.0), 1.0)
            guard progress < 1.0 else {
                finish(id, stalled: false)
                return
            }
            let eased = Self.naturalDividerEased(progress)
            let position = animation.startPosition + (animation.endPosition - animation.startPosition) * eased
            // Round to whole pixels to prevent artifacts
            splitView.setPosition(round(position), ofDividerAt: 0)

        case .progress(var animation):
            guard let startTime = animation.startTime else {
                animation.startTime = time
                entry.motion = .progress(animation)
                entries[id] = entry
                return
            }
            entries[id] = entry
            let progress = min(max((time - startTime) / animation.duration, 0.0), 1.0)
            guard progress < 1.0 else {
                finish(id, stalled: false)
                return
            }
            animation.step(CGFloat(Self.eased(progress)))
        }
    }

    /// Applies the last frame and reports the end. The entry is removed first
    /// so a completion can start the next animation.
    private func finish(_ id: UUID, stalled: Bool) {
        guard let entry = entries.removeValue(forKey: id) else { return }
        entry.frames.stop()
#if DEBUG
        dlog(entry.stats.summary(stalled: stalled))
#endif
        switch entry.motion {
        case .divider(let animation):
            animation.splitView?.setPosition(round(animation.endPosition), ofDividerAt: 0)
            animation.onComplete?()
        case .progress(let animation):
            animation.step(1)
            animation.onComplete()
        }
    }
}

#if DEBUG
/// What one animation's frames looked like, logged as a single line when it
/// ends: logging each frame would cost more than the frame.
private struct FrameStats {
    let label: String
    private var callbacks: [CFTimeInterval] = []
    private var clocks: [CFTimeInterval] = []
    private var costs: [CFTimeInterval] = []

    init(label: String) {
        self.label = label
    }

    mutating func record(callback: CFTimeInterval, clock: CFTimeInterval, cost: CFTimeInterval) {
        callbacks.append(callback)
        clocks.append(clock)
        costs.append(cost)
    }

    /// `cb` is the time between callbacks. `clock` is the time between the
    /// values fed to the easing curve, which is what spaces the motion.
    func summary(stalled: Bool) -> String {
        func deltas(_ values: [CFTimeInterval]) -> [Double] {
            zip(values.dropFirst(), values).map { ($0 - $1) * 1000 }
        }
        func describe(_ values: [Double]) -> String {
            guard !values.isEmpty else { return "n/a" }
            let mean = values.reduce(0, +) / Double(values.count)
            let variance = values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)
            return String(format: "%.2f/%.2f/%.2f", mean, variance.squareRoot(), values.max() ?? 0)
        }
        let callbackDeltas = deltas(callbacks)
        let median = callbackDeltas.sorted().dropFirst(callbackDeltas.count / 2).first ?? 0
        let late = callbackDeltas.filter { median > 0 && $0 > median * 1.5 }.count
        return "split.anim.summary kind=\(label) frames=\(callbacks.count) " +
            "stalled=\(stalled ? 1 : 0) late=\(late) " +
            "cbMs(mean/sd/max)=\(describe(callbackDeltas)) " +
            "clockMs(mean/sd/max)=\(describe(deltas(clocks))) " +
            "costMs(mean/sd/max)=\(describe(costs.map { $0 * 1000 }))"
    }
}
#endif
