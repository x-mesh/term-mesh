import AppKit
import Bonsplit
import QuartzCore

/// How the cursor travels when focus moves to another pane.
enum PaneCursorJumpStyle: String, CaseIterable {
    case off
    case trail
    case lightning
    case light
    case rainbow

    var title: String {
        switch self {
        case .off: "Off"
        case .trail: "Trail"
        case .lightning: "Lightning"
        case .light: "Light Beam"
        case .rainbow: "Rainbow"
        }
    }
}

enum PaneCursorJumpSettings {
    static let styleKey = "paneCursorJumpStyle"
    static let defaultStyle = PaneCursorJumpStyle.trail

    static func style(defaults: UserDefaults = .standard) -> PaneCursorJumpStyle {
        defaults.string(forKey: styleKey).flatMap(PaneCursorJumpStyle.init(rawValue:)) ?? defaultStyle
    }
}

/// What plays at the new cursor once the trail has retracted, chosen to match
/// the cursor effect picked in Settings. The cursor shaders draw inside one
/// pane only, so the jump between panes is drawn here instead.
enum PaneCursorJumpArrival: Equatable {
    case none
    case ring
    case rectangle

    init(effect: CursorEffect?) {
        switch effect {
        case nil, .trail, .warp, .sweep, .tail: self = .none
        case .pulse, .ripple, .sonicBoom: self = .ring
        case .rippleRectangle, .rectangleBoom: self = .rectangle
        }
    }

    static func current(defaults: UserDefaults = .standard) -> PaneCursorJumpArrival {
        PaneCursorJumpArrival(effect: CursorEffect(
            rawValue: defaults.string(forKey: TerminalSettingsOverride.cursorEffectKey) ?? ""
        ))
    }
}

/// The trail drawn when focus moves to another pane, after Rex's default
/// cursor trail: the hull of the old cursor's center and the new cursor cell,
/// filled with the cursor color and edged with a darker shade. All of it shows
/// at once, then a reveal region around the new cursor shrinks to nothing, so
/// the trail retracts into the cursor.
enum PaneCursorJumpGeometry {
    static let duration: CFTimeInterval = 0.3
    static let keyframeCount = 16
    static let edgeShade: CGFloat = 0.6
    static let arrivalDuration: CFTimeInterval = 0.25
    static let arrivalReach: CGFloat = 2.5

    /// The outline of the burst at the new cursor, `progress` from 0 to 1.
    static func arrivalPath(_ kind: PaneCursorJumpArrival, at cursor: CGRect, progress: CGFloat) -> CGPath? {
        let grow = cursor.height * arrivalReach * min(max(progress, 0), 1)
        switch kind {
        case .none:
            return nil
        case .ring:
            let radius = max(cursor.width, cursor.height) / 2 + grow
            return CGPath(
                ellipseIn: CGRect(x: cursor.midX - radius, y: cursor.midY - radius, width: radius * 2, height: radius * 2),
                transform: nil
            )
        case .rectangle:
            return CGPath(rect: cursor.insetBy(dx: -grow, dy: -grow), transform: nil)
        }
    }

    /// How wide the new cursor cell is across the direction of travel: its
    /// height for a sideways jump, its width for one straight up or down.
    static func landingWidth(from: CGRect, to: CGRect) -> CGFloat {
        let dx = to.midX - from.midX
        let dy = to.midY - from.midY
        let length = hypot(dx, dy)
        guard length > 0 else { return max(to.width, to.height) }
        return abs(dy / length) * to.width + abs(dx / length) * to.height
    }

    /// The old cursor's center. The trail grows from this point to the cursor.
    static func startRect(from: CGRect, to: CGRect) -> CGRect {
        CGRect(x: from.midX, y: from.midY, width: 0, height: 0)
    }

    /// The trail outline: the convex hull of the old cursor's center and the
    /// new cursor cell, counter-clockwise.
    static func trailHull(from: CGRect, to: CGRect) -> [CGPoint] {
        convexHull([CGPoint(x: from.midX, y: from.midY)] + corners(to))
    }

    /// A band along `points` whose width grows evenly from `startWidth` to
    /// `endWidth`: one side forward, the other back.
    static func taperedRibbon(_ points: [CGPoint], startWidth: CGFloat, endWidth: CGFloat) -> [CGPoint] {
        guard points.count >= 2 else { return points }
        var left: [CGPoint] = []
        var right: [CGPoint] = []
        for (index, point) in points.enumerated() {
            let before = points[max(index - 1, 0)]
            let after = points[min(index + 1, points.count - 1)]
            let length = max(hypot(after.x - before.x, after.y - before.y), 0.0001)
            let normal = CGPoint(x: -(after.y - before.y) / length, y: (after.x - before.x) / length)
            let t = CGFloat(index) / CGFloat(points.count - 1)
            let half = (startWidth + (endWidth - startWidth) * t) / 2
            left.append(CGPoint(x: point.x + normal.x * half, y: point.y + normal.y * half))
            right.append(CGPoint(x: point.x - normal.x * half, y: point.y - normal.y * half))
        }
        return left + right.reversed()
    }

    /// `points` wound counter-clockwise, so a shape added beside it with the
    /// same winding fills their overlap instead of cutting it out.
    static func counterClockwise(_ points: [CGPoint]) -> [CGPoint] {
        let area = zip(points, points.dropFirst() + points.prefix(1)).reduce(CGFloat(0)) {
            $0 + ($1.0.x * $1.1.y - $1.1.x * $1.0.y)
        }
        return area < 0 ? points.reversed() : points
    }

    /// A rect's corners, counter-clockwise.
    static func corners(_ rect: CGRect) -> [CGPoint] {
        [
            CGPoint(x: rect.minX, y: rect.minY),
            CGPoint(x: rect.maxX, y: rect.minY),
            CGPoint(x: rect.maxX, y: rect.maxY),
            CGPoint(x: rect.minX, y: rect.maxY),
        ]
    }

    /// A ribbon that ends in the whole cursor cell.
    static func landingRibbon(_ points: [CGPoint], from: CGRect, to: CGRect) -> CGPath {
        let path = CGMutablePath()
        path.addLines(between: counterClockwise(
            taperedRibbon(points, startWidth: 0, endWidth: landingWidth(from: from, to: to))
        ))
        path.closeSubpath()
        path.addLines(between: corners(to))
        path.closeSubpath()
        return path
    }

    /// The light beam's mask: first a region around the old cursor grows
    /// until it covers the beam, then one around the new cursor shrinks.
    static func beamRevealPath(from: CGRect, to: CGRect, progress: CGFloat, headShare: CGFloat) -> CGPath {
        let t = min(max(progress, 0), 1)
        guard t < headShare else {
            return revealPath(from: from, to: to, progress: (t - headShare) / (1 - headShare))
        }
        let start = startRect(from: from, to: to)
        let length = hypot(to.midX - from.midX, to.midY - from.midY) + max(to.width, to.height)
        let reach = max(length * (1 - pow(1 - t / headShare, 2)), 0.01)
        return CGPath(
            roundedRect: start.insetBy(dx: -reach, dy: -reach),
            cornerWidth: reach,
            cornerHeight: reach,
            transform: nil
        )
    }

    static func trailPath(from: CGRect, to: CGRect) -> CGPath {
        let path = CGMutablePath()
        path.addLines(between: trailHull(from: from, to: to))
        path.closeSubpath()
        return path
    }

    /// How far from the new cursor the trail is still visible: the whole
    /// distance between the two cursor centers at the start, nothing at the end.
    static func revealDistance(from: CGRect, to: CGRect, progress: CGFloat) -> CGFloat {
        let t = min(max(progress, 0), 1)
        return hypot(to.midX - from.midX, to.midY - from.midY) * pow(1 - t, 3)
    }

    /// Every point within `revealDistance` of the new cursor cell.
    static func revealPath(from: CGRect, to: CGRect, progress: CGFloat) -> CGPath {
        let reach = revealDistance(from: from, to: to, progress: progress)
        guard reach > 0 else { return CGPath(rect: .zero, transform: nil) }
        return CGPath(
            roundedRect: to.insetBy(dx: -reach, dy: -reach),
            cornerWidth: reach,
            cornerHeight: reach,
            transform: nil
        )
    }

    /// A jagged line from `start` to `end` by midpoint displacement: each
    /// pass splits every segment and pushes the new point sideways by up to
    /// half the previous reach. The ends never move.
    static func lightningBolt(
        from start: CGPoint, to end: CGPoint, seed: UInt64, passes: Int = 5
    ) -> [CGPoint] {
        var generator = PaneCursorJumpRandom(seed: seed)
        var points = [start, end]
        var reach = hypot(end.x - start.x, end.y - start.y) * lightningJaggedness
        for _ in 0..<passes {
            var next: [CGPoint] = [points[0]]
            for (a, b) in zip(points, points.dropFirst()) {
                let length = max(hypot(b.x - a.x, b.y - a.y), 1)
                let normal = CGPoint(x: -(b.y - a.y) / length, y: (b.x - a.x) / length)
                let shift = CGFloat.random(in: -reach...reach, using: &generator)
                next.append(CGPoint(x: (a.x + b.x) / 2 + normal.x * shift, y: (a.y + b.y) / 2 + normal.y * shift))
                next.append(b)
            }
            points = next
            reach /= 2
        }
        return points
    }

    static let lightningJaggedness: CGFloat = 0.12

    /// Gradient end points, in the unit space of `bounds`, that run the
    /// rainbow from `start` to `end`.
    static func gradientAxis(from start: CGPoint, to end: CGPoint, in bounds: CGRect) -> (CGPoint, CGPoint) {
        func unit(_ p: CGPoint) -> CGPoint {
            CGPoint(
                x: bounds.width > 0 ? (p.x - bounds.minX) / bounds.width : 0.5,
                y: bounds.height > 0 ? (p.y - bounds.minY) / bounds.height : 0.5
            )
        }
        return (unit(start), unit(end))
    }

    private static func convexHull(_ points: [CGPoint]) -> [CGPoint] {
        let sorted = points.sorted { $0.x == $1.x ? $0.y < $1.y : $0.x < $1.x }
        func cross(_ o: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
            (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x)
        }
        var lower: [CGPoint] = []
        for p in sorted {
            while lower.count >= 2, cross(lower[lower.count - 2], lower[lower.count - 1], p) <= 0 { lower.removeLast() }
            lower.append(p)
        }
        var upper: [CGPoint] = []
        for p in sorted.reversed() {
            while upper.count >= 2, cross(upper[upper.count - 2], upper[upper.count - 1], p) <= 0 { upper.removeLast() }
            upper.append(p)
        }
        return Array(lower.dropLast() + upper.dropLast())
    }
}

/// A click-through view that plays the jump once and removes itself. It sits
/// on the window's theme frame, where the terminal portals live.
final class PaneCursorJumpOverlay: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// `from` and `to` are cursor rects in window coordinates.
    static func play(
        _ style: PaneCursorJumpStyle,
        in window: NSWindow,
        from: CGRect,
        to: CGRect,
        color: NSColor,
        arrival: PaneCursorJumpArrival
    ) {
        guard style != .off, let container = window.contentView?.superview else { return }
        container.subviews.filter { $0 is PaneCursorJumpOverlay }.forEach { $0.removeFromSuperview() }

        let overlay = PaneCursorJumpOverlay(frame: container.bounds)
        overlay.autoresizingMask = [.width, .height]
        overlay.wantsLayer = true
        // The portals paint by layer zPosition (terminal 100, browser 200,
        // file drop 300, palette 400), not by subview order.
        overlay.layer?.zPosition = 250
        container.addSubview(overlay, positioned: .above, relativeTo: nil)

        let start = overlay.convert(from, from: nil)
        let cursor = overlay.convert(to, from: nil)
        let end = cursor
        let bounds = overlay.bounds

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak overlay] in overlay?.removeFromSuperview() }
        let travel: CALayer
        switch style {
        case .off, .trail:
            travel = retractingTrail(fill: solidFill(color, in: bounds), from: start, to: end, color: color, in: bounds)
        case .rainbow:
            travel = retractingTrail(fill: rainbowFill(from: start, to: end, in: bounds), from: start, to: end, color: nil, in: bounds)
        case .lightning:
            travel = lightning(from: start, to: end, color: color, in: bounds)
        case .light:
            travel = lightBeam(from: start, to: end, color: color, in: bounds)
        }
        overlay.layer?.addSublayer(travel)
        if let burst = arrivalLayer(arrival, at: cursor, color: color, in: bounds) {
            overlay.layer?.addSublayer(burst)
        }
        CATransaction.commit()
    }

    private static func center(_ rect: CGRect) -> CGPoint { CGPoint(x: rect.midX, y: rect.midY) }

    private static func revealAnimation(from start: CGRect, to end: CGRect) -> CAKeyframeAnimation {
        let steps = PaneCursorJumpGeometry.keyframeCount
        let retract = CAKeyframeAnimation(keyPath: "path")
        retract.values = (0...steps).map {
            PaneCursorJumpGeometry.revealPath(from: start, to: end, progress: CGFloat($0) / CGFloat(steps))
        }
        retract.duration = PaneCursorJumpGeometry.duration
        return retract
    }

    private static func solidFill(_ color: NSColor, in bounds: CGRect) -> CALayer {
        let layer = CALayer()
        layer.frame = bounds
        layer.backgroundColor = color.cgColor
        return layer
    }

    private static func rainbowFill(from start: CGRect, to end: CGRect, in bounds: CGRect) -> CALayer {
        let layer = CAGradientLayer()
        layer.frame = bounds
        layer.colors = [
            NSColor.systemRed, .systemOrange, .systemYellow, .systemGreen, .systemTeal, .systemBlue, .systemPurple,
        ].map(\.cgColor)
        let axis = PaneCursorJumpGeometry.gradientAxis(from: center(start), to: center(end), in: bounds)
        layer.startPoint = axis.0
        layer.endPoint = axis.1
        return layer
    }

    /// Rex's trail: the whole hull shows at once, then a region around the
    /// new cursor shrinks and the trail retracts into it. `fill` paints the
    /// hull; `color` edges it, when given.
    private static func retractingTrail(
        fill: CALayer, from start: CGRect, to end: CGRect, color: NSColor?, in bounds: CGRect
    ) -> CALayer {
        let hull = PaneCursorJumpGeometry.trailPath(from: start, to: end)
        let shape = CAShapeLayer()
        shape.frame = bounds
        shape.path = hull
        fill.mask = shape

        let container = CALayer()
        container.frame = bounds
        container.addSublayer(fill)
        if let color {
            let edge = CAShapeLayer()
            edge.frame = bounds
            edge.path = hull
            edge.fillColor = nil
            edge.strokeColor = color.shadow(withLevel: 1 - PaneCursorJumpGeometry.edgeShade)?.cgColor
            edge.lineWidth = 1
            edge.lineJoin = .round
            container.addSublayer(edge)
        }

        let mask = CAShapeLayer()
        mask.frame = bounds
        mask.path = PaneCursorJumpGeometry.revealPath(from: start, to: end, progress: 1)
        container.mask = mask
        mask.add(revealAnimation(from: start, to: end), forKey: "retract")
        return container
    }

    /// A few bolts that replace one another, then fade.
    private static func lightning(from start: CGRect, to end: CGRect, color: NSColor, in bounds: CGRect) -> CALayer {
        let seed = UInt64.random(in: 0...UInt64.max)
        let bolts: [CGPath] = (0..<4).map { index in
            PaneCursorJumpGeometry.landingRibbon(
                PaneCursorJumpGeometry.lightningBolt(from: center(start), to: center(end), seed: seed &+ UInt64(index)),
                from: start,
                to: end
            )
        }
        let layer = glowingFill(color: color, in: bounds)
        layer.path = bolts[0]
        layer.opacity = 0

        let flicker = CAKeyframeAnimation(keyPath: "path")
        flicker.values = bolts
        flicker.calculationMode = .discrete
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [1, 0.35, 1, 0.6, 0]
        fade.keyTimes = [0, 0.2, 0.35, 0.6, 1]
        let group = CAAnimationGroup()
        group.animations = [flicker, fade]
        group.duration = PaneCursorJumpGeometry.duration
        layer.add(group, forKey: "lightning")
        return layer
    }

    /// A band of light that shoots to the new cursor, then follows it in.
    private static func lightBeam(from start: CGRect, to end: CGRect, color: NSColor, in bounds: CGRect) -> CALayer {
        let path = PaneCursorJumpGeometry.landingRibbon([center(start), center(end)], from: start, to: end)
        let beam = glowingFill(color: color, in: bounds)
        beam.path = path

        // The glow is drawn outside the band, so the mask needs the halo's room.
        let container = CALayer()
        container.frame = bounds
        container.addSublayer(beam)
        let mask = CAShapeLayer()
        mask.frame = bounds
        mask.path = CGPath(rect: .zero, transform: nil)
        container.mask = mask

        let headShare: CGFloat = 0.45
        let steps = PaneCursorJumpGeometry.keyframeCount * 2
        let sweep = CAKeyframeAnimation(keyPath: "path")
        sweep.values = (0...steps).map {
            PaneCursorJumpGeometry.beamRevealPath(
                from: start, to: end, progress: CGFloat($0) / CGFloat(steps), headShare: headShare
            )
        }
        sweep.duration = PaneCursorJumpGeometry.duration
        mask.add(sweep, forKey: "beam")
        return container
    }

    /// A near-white core with a halo in the cursor color.
    private static func glowingFill(color: NSColor, in bounds: CGRect) -> CAShapeLayer {
        let layer = CAShapeLayer()
        layer.frame = bounds
        layer.fillColor = (color.blended(withFraction: 0.6, of: .white) ?? color).cgColor
        layer.strokeColor = nil
        layer.shadowColor = color.cgColor
        layer.shadowOpacity = 1
        layer.shadowRadius = 6
        layer.shadowOffset = .zero
        return layer
    }

    /// The burst starts as the trail finishes and fades while it grows.
    private static func arrivalLayer(
        _ kind: PaneCursorJumpArrival, at cursor: CGRect, color: NSColor, in bounds: CGRect
    ) -> CAShapeLayer? {
        guard let start = PaneCursorJumpGeometry.arrivalPath(kind, at: cursor, progress: 0) else { return nil }
        let layer = CAShapeLayer()
        layer.frame = bounds
        layer.path = start
        layer.fillColor = nil
        layer.strokeColor = color.cgColor
        layer.lineWidth = 2
        // Hidden until the animation starts; it has no fill-backwards.
        layer.opacity = 0

        let steps = PaneCursorJumpGeometry.keyframeCount
        let grow = CAKeyframeAnimation(keyPath: "path")
        grow.values = (0...steps).compactMap {
            PaneCursorJumpGeometry.arrivalPath(kind, at: cursor, progress: CGFloat($0) / CGFloat(steps))
        }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.9
        fade.toValue = 0
        let group = CAAnimationGroup()
        group.animations = [grow, fade]
        group.duration = PaneCursorJumpGeometry.arrivalDuration
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.beginTime = CACurrentMediaTime() + PaneCursorJumpGeometry.duration * 0.5
        layer.add(group, forKey: "arrival")
        return layer
    }
}

/// A seeded generator, so a bolt's shape can be tested.
struct PaneCursorJumpRandom: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
