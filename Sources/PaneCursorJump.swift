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
    case comet
    case elastic
    case sparks
    case cardEdge
    case cardRelay

    var title: String {
        switch self {
        case .off: "Off"
        case .trail: "Trail"
        case .lightning: "Lightning"
        case .light: "Light Beam"
        case .rainbow: "Rainbow"
        case .comet: "Comet"
        case .elastic: "Elastic"
        case .sparks: "Sparks"
        case .cardEdge: "Card Edge"
        case .cardRelay: "Card Relay"
        }
    }
}

enum PaneCursorJumpSettings {
    static let styleKey = "paneCursorJumpStyle"
    static let defaultStyle = PaneCursorJumpStyle.off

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
        convexHullPoints([CGPoint(x: from.midX, y: from.midY)] + corners(to))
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

    static func convexHullPoints(_ points: [CGPoint]) -> [CGPoint] {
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


/// Shapes and timing of the comet, elastic, sparks and card edge styles.
extension PaneCursorJumpGeometry {
    enum Comet {
        static let duration: CFTimeInterval = 0.34
        static let tailDrain: CFTimeInterval = 0.12
        static let bend: CGFloat = 0.18
        static let maxBend: CGFloat = 90
        static let headRadiusShare: CGFloat = 0.32
        static let arcSamples = 48
        /// Longest and faintest first, so the short bright ones draw on top:
        /// stacked, they make one tail that thins and fades away from the head.
        static let tail: [(length: CGFloat, widthShare: CGFloat, opacity: Float)] = [
            (length: 0.38, widthShare: 0.5, opacity: 0.22),
            (length: 0.26, widthShare: 0.9, opacity: 0.32),
            (length: 0.15, widthShare: 1.3, opacity: 0.5),
            (length: 0.06, widthShare: 1.8, opacity: 0.85),
        ]
    }

    enum Elastic {
        static let travel: CFTimeInterval = 0.3
        static let settle: CFTimeInterval = 0.14
        static let leadShare: CGFloat = 0.7
        static let tailDelay: CGFloat = 0.12
        static let squash: CGFloat = 0.35
        static let roundingShare: CGFloat = 0.6
    }

    enum Sparks {
        static let count = 18
        static let stagger: CFTimeInterval = 0.011
        static let minDuration: CFTimeInterval = 0.23
        static let durationSpread: CFTimeInterval = 0.08
        /// The last spark's start plus the longest a spark can run: every
        /// spark has gathered on the new cursor by then.
        static let landing: CFTimeInterval = stagger * CFTimeInterval(count - 1) + minDuration + durationSpread
        static let streak: CGFloat = 0.09
        static let wobble: CGFloat = 2
    }

    enum CardEdge {
        static let duration: CFTimeInterval = 0.46
        static let growShare: CGFloat = 0.75
        static let fadeStart: CGFloat = 0.55
        static let headLength: CGFloat = 0.06
        static let flashDelay: CFTimeInterval = 0.12
        static let pointSpacing: CGFloat = 3
    }

    static let flashDuration: CFTimeInterval = 0.18

    static func clamp01(_ t: CGFloat) -> CGFloat { min(max(t, 0), 1) }
    static func easeOutCubic(_ t: CGFloat) -> CGFloat { 1 - pow(1 - t, 3) }
    static func easeInOutCubic(_ t: CGFloat) -> CGFloat { t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2 }

    /// When the effect reaches the new cursor; the arrival burst and the cell
    /// flash start then.
    static func landingTime(_ style: PaneCursorJumpStyle) -> CFTimeInterval {
        switch style {
        case .off, .trail, .lightning, .light, .rainbow: duration * 0.5
        case .comet: Comet.duration
        case .elastic: Elastic.travel
        case .sparks: Sparks.landing
        case .cardEdge: CardEdge.flashDelay
        case .cardRelay: CardRelay.duration * CardRelay.landingShare
        }
    }

    /// The elastic cursor lands as a cell already; the others end in light
    /// that needs a cell to land on.
    static func flashesLandingCell(_ style: PaneCursorJumpStyle) -> Bool {
        switch style {
        case .comet, .sparks, .cardEdge, .cardRelay: true
        case .off, .trail, .lightning, .light, .rainbow, .elastic: false
        }
    }

    /// The card styles need the cards they light; without them the jump
    /// falls back to a style that needs less.
    static func playableStyle(_ style: PaneCursorJumpStyle, hasSourceCard: Bool, hasCard: Bool) -> PaneCursorJumpStyle {
        switch style {
        case .cardEdge where !hasCard: .trail
        case .cardRelay where !hasCard: .trail
        case .cardRelay where !hasSourceCard: .cardEdge
        default: style
        }
    }

    enum CardRelay {
        static let duration: CFTimeInterval = 0.56
        static let tailDrain: CFTimeInterval = 0.16
        static let landingShare: CFTimeInterval = 0.6
        static let tail: [(length: CGFloat, width: CGFloat, opacity: Float)] = [
            (length: 0.3, width: 3, opacity: 0.25),
            (length: 0.16, width: 2, opacity: 0.55),
            (length: 0.05, width: 2, opacity: 1),
        ]
    }

    /// The part of a route a tail of `length` covers at `time` when its head
    /// takes `duration` to arrive and the tail `drain` more to follow it in.
    static func travelStroke(
        time: CFTimeInterval, duration: CFTimeInterval, drain: CFTimeInterval, length: CGFloat
    ) -> (start: CGFloat, end: CGFloat) {
        let head = easeInOutCubic(clamp01(CGFloat(time / duration)))
        let drained = clamp01(CGFloat((time - duration) / drain))
        return (start: min(max(0, head - length) + drained * length, head), end: head)
    }

    /// Two routes for light that runs round the old card from its far side,
    /// meets where the cards face each other, crosses the gap, and runs on
    /// round the new card until it meets again on that card's far side. Each
    /// keeps its screen direction as it crosses, so the two lights swap sides.
    static func cardRelayRoutes(from source: CGRect, to destination: CGRect, cornerRadius: CGFloat) -> ([CGPoint], [CGPoint]) {
        let a = cardOutline(source, cornerRadius: cornerRadius)
        let b = cardOutline(destination, cornerRadius: cornerRadius)
        guard a.count > 1, b.count > 1 else { return ([], []) }
        func gap(_ p: CGPoint, _ rect: CGRect) -> CGFloat {
            hypot(max(rect.minX - p.x, 0, p.x - rect.maxX), max(rect.minY - p.y, 0, p.y - rect.maxY))
        }
        // Along a shared edge every point is equally close; take the one
        // facing the new card's middle.
        let middle = CGPoint(x: destination.midX, y: destination.midY)
        func score(_ p: CGPoint) -> CGFloat { gap(p, destination) * 1000 + hypot(p.x - middle.x, p.y - middle.y) }
        let exit = a.indices.min { score(a[$0]) < score(a[$1]) } ?? 0
        let entry = b.indices.min {
            hypot(b[$0].x - a[exit].x, b[$0].y - a[exit].y) < hypot(b[$1].x - a[exit].x, b[$1].y - a[exit].y)
        } ?? 0
        let n = a.count, m = b.count
        let far = (exit + n / 2) % n
        let toExitForward = (0...((exit - far + n) % n)).map { a[(far + $0) % n] }
        let toExitBackward = (0...((far - exit + n) % n)).map { a[(far - $0 + n) % n] }
        // The outlines wind the same way, so facing edges run opposite ways:
        // carrying on in the same screen direction reverses round the new card.
        let onBackward = (0...(m / 2)).map { b[(entry - $0 + m) % m] }
        let onForward = (0...(m - m / 2)).map { b[(entry + $0) % m] }
        return (toExitForward + onBackward, toExitBackward + onForward)
    }

    /// The comet bends to the left of its direction of travel, so a jump to
    /// the right arcs upward.
    static func cometControlPoint(from start: CGPoint, to end: CGPoint) -> CGPoint {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = hypot(dx, dy)
        guard length > 0 else { return start }
        let bend = min(length * Comet.bend, Comet.maxBend)
        return CGPoint(x: (start.x + end.x) / 2 - dy / length * bend, y: (start.y + end.y) / 2 + dx / length * bend)
    }

    /// The comet's arc as evenly spaced points of its curve.
    static func cometArc(from start: CGPoint, to end: CGPoint) -> [CGPoint] {
        let control = cometControlPoint(from: start, to: end)
        return (0...Comet.arcSamples).map {
            let s = CGFloat($0) / CGFloat(Comet.arcSamples)
            let a = (1 - s) * (1 - s), b = 2 * (1 - s) * s, c = s * s
            return CGPoint(x: a * start.x + b * control.x + c * end.x, y: a * start.y + b * control.y + c * end.y)
        }
    }

    /// The point a `fraction` of the way along `points`, by length, the way a
    /// shape layer's strokeEnd measures it.
    static func point(along points: [CGPoint], fraction: CGFloat) -> CGPoint {
        guard let first = points.first, points.count > 1 else { return points.first ?? .zero }
        let segments = zip(points, points.dropFirst()).map { hypot($1.x - $0.x, $1.y - $0.y) }
        var remaining = segments.reduce(0, +) * clamp01(fraction)
        for (index, length) in segments.enumerated() {
            if remaining <= length, length > 0 {
                let a = points[index], b = points[index + 1], t = remaining / length
                return CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
            }
            remaining -= length
        }
        return points.last ?? first
    }

    /// The part of the arc a tail of `length` covers at `time`: the head
    /// travels, then the tail drains into the new cursor.
    static func cometStroke(time: CFTimeInterval, length: CGFloat) -> (start: CGFloat, end: CGFloat) {
        travelStroke(time: time, duration: Comet.duration, drain: Comet.tailDrain, length: length)
    }

    /// The front of the elastic cursor leads, the back follows, both from
    /// the old cell to the new one.
    static func elasticEnds(from: CGRect, to: CGRect, progress: CGFloat) -> (head: CGRect, tail: CGRect) {
        let t = clamp01(progress)
        let lead = easeOutCubic(clamp01(t / Elastic.leadShare))
        let follow = easeInOutCubic(clamp01((t - Elastic.tailDelay) / (1 - Elastic.tailDelay)))
        return (head: interpolate(from, to, lead), tail: interpolate(from, to, follow))
    }

    static func elasticPath(from: CGRect, to: CGRect, progress: CGFloat) -> CGPath {
        let ends = elasticEnds(from: from, to: to, progress: progress)
        let path = CGMutablePath()
        path.addLines(between: convexHullPoints(corners(ends.head) + corners(ends.tail)))
        path.closeSubpath()
        return path
    }

    /// The landed cell bulges sideways once and settles, keeping its area.
    static func elasticSettleRect(_ cell: CGRect, progress: CGFloat) -> CGRect {
        let u = clamp01(progress)
        let scale = 1 + Elastic.squash * sin(.pi * u) * (1 - u)
        let width = cell.width * scale
        let height = cell.height / sqrt(scale)
        return CGRect(x: cell.midX - width / 2, y: cell.midY - height / 2, width: width, height: height)
    }

    struct Spark: Equatable {
        let delay: CFTimeInterval
        let duration: CFTimeInterval
        let amplitude: CGFloat
        let phase: CGFloat
        let width: CGFloat
        let isCore: Bool
    }

    static func sparks(seed: UInt64) -> [Spark] {
        var generator = PaneCursorJumpRandom(seed: seed)
        func unit() -> CGFloat { CGFloat.random(in: 0..<1, using: &generator) }
        return (0..<Sparks.count).map { index in
            Spark(
                delay: Sparks.stagger * CFTimeInterval(index),
                duration: Sparks.minDuration + CFTimeInterval(unit()) * Sparks.durationSpread,
                amplitude: (unit() * 2 - 1) * (28 + unit() * 26),
                phase: unit() * 2 * .pi,
                width: 1.2 + unit() * 1.6,
                isCore: unit() < 0.35
            )
        }
    }

    /// A spark swings out to one side and back, wobbling a little, and ends
    /// exactly on the new cursor.
    static func sparkPosition(_ spark: Spark, from start: CGPoint, to end: CGPoint, progress: CGFloat) -> CGPoint {
        let s = clamp01(progress)
        let e = easeInOutCubic(s)
        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = max(hypot(dx, dy), 0.0001)
        let swing = sin(.pi * e)
        let offset = spark.amplitude * swing * (1 - e * 0.2)
        let wobble = Sparks.wobble * swing
        return CGPoint(
            x: start.x + dx * e - dy / length * offset + cos(spark.phase + s * 9) * wobble,
            y: start.y + dy * e + dx / length * offset + sin(spark.phase + s * 9) * wobble
        )
    }

    /// The card's rounded outline, on its border line, as evenly spaced points.
    static func cardOutline(_ card: CGRect, cornerRadius: CGFloat) -> [CGPoint] {
        let rect = card.insetBy(dx: 0.5, dy: 0.5)
        let r = max(0, min(cornerRadius, rect.width / 2, rect.height / 2))
        var points: [CGPoint] = []
        func line(_ a: CGPoint, _ b: CGPoint) {
            let steps = max(1, Int((hypot(b.x - a.x, b.y - a.y) / CardEdge.pointSpacing).rounded(.up)))
            for i in 0..<steps {
                let t = CGFloat(i) / CGFloat(steps)
                points.append(CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
            }
        }
        func corner(_ center: CGPoint, from angle: CGFloat) {
            let steps = max(2, Int((r * .pi / 2 / CardEdge.pointSpacing).rounded(.up)))
            for i in 0..<steps {
                let a = angle + CGFloat(i) / CGFloat(steps) * .pi / 2
                points.append(CGPoint(x: center.x + cos(a) * r, y: center.y + sin(a) * r))
            }
        }
        line(CGPoint(x: rect.minX + r, y: rect.minY), CGPoint(x: rect.maxX - r, y: rect.minY))
        corner(CGPoint(x: rect.maxX - r, y: rect.minY + r), from: -.pi / 2)
        line(CGPoint(x: rect.maxX, y: rect.minY + r), CGPoint(x: rect.maxX, y: rect.maxY - r))
        corner(CGPoint(x: rect.maxX - r, y: rect.maxY - r), from: 0)
        line(CGPoint(x: rect.maxX - r, y: rect.maxY), CGPoint(x: rect.minX + r, y: rect.maxY))
        corner(CGPoint(x: rect.minX + r, y: rect.maxY - r), from: .pi / 2)
        line(CGPoint(x: rect.minX, y: rect.maxY - r), CGPoint(x: rect.minX, y: rect.minY + r))
        corner(CGPoint(x: rect.minX + r, y: rect.minY + r), from: .pi)
        return points
    }

    /// The outline split at its point nearest `source` into two halves, one
    /// running each way round, that meet on the far side.
    static func cardEdgeHalves(card: CGRect, cornerRadius: CGFloat, toward source: CGPoint) -> ([CGPoint], [CGPoint]) {
        let outline = cardOutline(card, cornerRadius: cornerRadius)
        guard outline.count > 1 else { return (outline, outline) }
        let count = outline.count
        func distance(_ index: Int) -> CGFloat { hypot(outline[index].x - source.x, outline[index].y - source.y) }
        let start = outline.indices.min { distance($0) < distance($1) } ?? 0
        let half = count / 2
        let forward = (0...half).map { outline[(start + $0) % count] }
        let backward = (0...(count - half)).map { outline[(start - $0 + count) % count] }
        return (forward, backward)
    }

    private static func interpolate(_ a: CGRect, _ b: CGRect, _ t: CGFloat) -> CGRect {
        CGRect(
            x: a.minX + (b.minX - a.minX) * t,
            y: a.minY + (b.minY - a.minY) * t,
            width: a.width + (b.width - a.width) * t,
            height: a.height + (b.height - a.height) * t
        )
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
        sourceCard: CGRect?,
        card: CGRect?,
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
        let cardInOverlay = card.map { overlay.convert($0, from: nil) }
        let sourceCardInOverlay = sourceCard.map { overlay.convert($0, from: nil) }
        let shown = PaneCursorJumpGeometry.playableStyle(
            style, hasSourceCard: sourceCardInOverlay != nil, hasCard: cardInOverlay != nil
        )
        let landing = PaneCursorJumpGeometry.landingTime(shown)

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak overlay] in overlay?.removeFromSuperview() }
        let travel: CALayer
        switch shown {
        case .off, .trail:
            travel = retractingTrail(fill: solidFill(color, in: bounds), from: start, to: end, color: color, in: bounds)
        case .rainbow:
            travel = retractingTrail(fill: rainbowFill(from: start, to: end, in: bounds), from: start, to: end, color: nil, in: bounds)
        case .lightning:
            travel = lightning(from: start, to: end, color: color, in: bounds)
        case .light:
            travel = lightBeam(from: start, to: end, color: color, in: bounds)
        case .comet:
            travel = comet(from: start, to: end, color: color, in: bounds)
        case .elastic:
            travel = elastic(from: start, to: end, color: color, in: bounds)
        case .sparks:
            travel = sparks(from: start, to: end, color: color, in: bounds)
        case .cardEdge:
            travel = cardEdge(card: cardInOverlay ?? .zero, from: start, color: color, in: bounds)
        case .cardRelay:
            travel = cardRelay(from: sourceCardInOverlay ?? .zero, to: cardInOverlay ?? .zero, color: color, in: bounds)
        }
        overlay.layer?.addSublayer(travel)
        if PaneCursorJumpGeometry.flashesLandingCell(shown) {
            overlay.layer?.addSublayer(landingFlash(at: cursor, delay: landing, color: color, in: bounds))
        }
        if let burst = arrivalLayer(arrival, at: cursor, delay: landing, color: color, in: bounds) {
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


    private static func coreColor(_ color: NSColor) -> NSColor {
        color.blended(withFraction: 0.6, of: .white) ?? color
    }

    private static func polyline(_ points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        path.addLines(between: points)
        return path
    }

    /// Keeps a layer visible for exactly one animation and hides it after.
    private static func shownWhile(_ group: CAAnimationGroup) {
        let show = CABasicAnimation(keyPath: "opacity")
        show.fromValue = 1
        show.toValue = 1
        group.animations = (group.animations ?? []) + [show]
    }

    /// A round head that flies along a gentle arc, trailing a tail that thins
    /// and fades, and drains into the new cursor once the head lands.
    private static func comet(from start: CGRect, to end: CGRect, color: NSColor, in bounds: CGRect) -> CALayer {
        typealias Comet = PaneCursorJumpGeometry.Comet
        let arc = PaneCursorJumpGeometry.cometArc(from: center(start), to: center(end))
        let path = polyline(arc)
        let radius = end.height * Comet.headRadiusShare
        let total = Comet.duration + Comet.tailDrain
        let steps = PaneCursorJumpGeometry.keyframeCount * 2
        let times = (0...steps).map { total * CFTimeInterval($0) / CFTimeInterval(steps) }

        let container = CALayer()
        container.frame = bounds
        for (index, segment) in Comet.tail.enumerated() {
            let layer = CAShapeLayer()
            layer.frame = bounds
            layer.path = path
            layer.fillColor = nil
            layer.strokeColor = (index == Comet.tail.count - 1 ? coreColor(color) : color).cgColor
            layer.lineWidth = radius * segment.widthShare
            layer.lineCap = .round
            layer.lineJoin = .round
            layer.opacity = 0
            layer.strokeStart = 0
            layer.strokeEnd = 0
            let strokes = times.map { PaneCursorJumpGeometry.cometStroke(time: $0, length: segment.length) }
            let head = CAKeyframeAnimation(keyPath: "strokeEnd")
            head.values = strokes.map { NSNumber(value: Double($0.end)) }
            let tail = CAKeyframeAnimation(keyPath: "strokeStart")
            tail.values = strokes.map { NSNumber(value: Double($0.start)) }
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = segment.opacity
            fade.toValue = segment.opacity
            let group = CAAnimationGroup()
            group.animations = [head, tail, fade]
            group.duration = total
            layer.add(group, forKey: "comet")
            container.addSublayer(layer)
        }

        let head = glowingFill(color: color, in: CGRect(x: -radius, y: -radius, width: radius * 2, height: radius * 2))
        head.path = CGPath(ellipseIn: head.bounds, transform: nil)
        head.position = center(end)
        head.opacity = 0
        let headSteps = PaneCursorJumpGeometry.keyframeCount * 2
        let fly = CAKeyframeAnimation(keyPath: "position")
        fly.values = (0...headSteps).map {
            let t = CGFloat($0) / CGFloat(headSteps)
            return NSValue(point: PaneCursorJumpGeometry.point(along: arc, fraction: PaneCursorJumpGeometry.easeInOutCubic(t)))
        }
        let group = CAAnimationGroup()
        group.animations = [fly]
        shownWhile(group)
        group.duration = Comet.duration
        head.add(group, forKey: "comet")
        container.addSublayer(head)
        return container
    }

    /// The cursor itself stretches to the new cell, front first, and the
    /// landed cell bulges once.
    private static func elastic(from start: CGRect, to end: CGRect, color: NSColor, in bounds: CGRect) -> CALayer {
        typealias Elastic = PaneCursorJumpGeometry.Elastic
        let layer = CAShapeLayer()
        layer.frame = bounds
        layer.fillColor = color.cgColor
        layer.strokeColor = color.cgColor
        layer.lineJoin = .round
        layer.opacity = 0
        let rounding = min(end.width, end.height) * Elastic.roundingShare
        let total = Elastic.travel + Elastic.settle
        let travelSteps = PaneCursorJumpGeometry.keyframeCount * 3
        let settleSteps = PaneCursorJumpGeometry.keyframeCount
        var paths: [CGPath] = []
        var widths: [CGFloat] = []
        var keyTimes: [NSNumber] = []
        for step in 0...travelSteps {
            let t = CGFloat(step) / CGFloat(travelSteps)
            paths.append(PaneCursorJumpGeometry.elasticPath(from: start, to: end, progress: t))
            widths.append(rounding)
            keyTimes.append(NSNumber(value: Double(t) * Elastic.travel / total))
        }
        for step in 1...settleSteps {
            let u = CGFloat(step) / CGFloat(settleSteps)
            paths.append(CGPath(rect: PaneCursorJumpGeometry.elasticSettleRect(end, progress: u), transform: nil))
            widths.append(0)
            keyTimes.append(NSNumber(value: (Elastic.travel + Double(u) * Elastic.settle) / total))
        }
        // The hull changes its corner count as the ends move, which a path
        // animation cannot interpolate; steps finer than a frame look smooth.
        let shape = CAKeyframeAnimation(keyPath: "path")
        shape.values = paths
        shape.keyTimes = keyTimes
        shape.calculationMode = .discrete
        let width = CAKeyframeAnimation(keyPath: "lineWidth")
        width.values = widths
        width.keyTimes = keyTimes
        width.calculationMode = .discrete
        let group = CAAnimationGroup()
        group.animations = [shape, width]
        shownWhile(group)
        group.duration = total
        layer.add(group, forKey: "elastic")
        return layer
    }

    /// Small streaks that each swing out on their own curve and gather at the
    /// new cursor.
    private static func sparks(from start: CGRect, to end: CGRect, color: NSColor, in bounds: CGRect) -> CALayer {
        let container = CALayer()
        container.frame = bounds
        let a = center(start)
        let b = center(end)
        let now = CACurrentMediaTime()
        let steps = PaneCursorJumpGeometry.keyframeCount
        for spark in PaneCursorJumpGeometry.sparks(seed: UInt64.random(in: 0...UInt64.max)) {
            let layer = CAShapeLayer()
            layer.frame = bounds
            layer.fillColor = nil
            layer.strokeColor = (spark.isCore ? coreColor(color) : color).cgColor
            layer.lineWidth = spark.width
            layer.lineCap = .round
            layer.shadowColor = color.cgColor
            layer.shadowOpacity = 1
            layer.shadowRadius = 3
            layer.shadowOffset = .zero
            // Hidden until its own start; it has no fill-backwards.
            layer.opacity = 0
            let progress = (0...steps).map { CGFloat($0) / CGFloat(steps) }
            let streak = CAKeyframeAnimation(keyPath: "path")
            streak.values = progress.map { u in
                let path = CGMutablePath()
                path.move(to: PaneCursorJumpGeometry.sparkPosition(spark, from: a, to: b, progress: max(0, u - PaneCursorJumpGeometry.Sparks.streak)))
                path.addLine(to: PaneCursorJumpGeometry.sparkPosition(spark, from: a, to: b, progress: u))
                return path
            }
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = progress.map { u in 0.9 * sin(.pi * min(1, u * 1.15)) }
            let group = CAAnimationGroup()
            group.animations = [streak, fade]
            group.duration = spark.duration
            group.beginTime = now + spark.delay
            layer.add(group, forKey: "spark")
            container.addSublayer(layer)
        }
        return container
    }

    /// The new pane's card lights up from the side facing the old cursor,
    /// the light running both ways round until it meets on the far side.
    private static func cardEdge(card: CGRect, from start: CGRect, color: NSColor, in bounds: CGRect) -> CALayer {
        typealias CardEdge = PaneCursorJumpGeometry.CardEdge
        let halves = PaneCursorJumpGeometry.cardEdgeHalves(
            card: card, cornerRadius: BonsplitCardMetrics.cornerRadius, toward: center(start)
        )
        // The overlay is not clipped; a wider glow would reach the next card.
        let glow = max(1, PaneGapSettings.current / 2)
        let steps = PaneCursorJumpGeometry.keyframeCount * 2
        let progress = (0...steps).map { CGFloat($0) / CGFloat(steps) }
        let reach = progress.map { PaneCursorJumpGeometry.easeOutCubic(PaneCursorJumpGeometry.clamp01($0 / CardEdge.growShare)) }

        let container = CALayer()
        container.frame = bounds
        for points in [halves.0, halves.1] {
            for isHead in [false, true] {
                let layer = CAShapeLayer()
                layer.frame = bounds
                layer.path = polyline(points)
                layer.fillColor = nil
                layer.strokeColor = (isHead ? coreColor(color) : color).cgColor
                layer.lineWidth = isHead ? 2 : 1.5
                layer.lineCap = .round
                layer.lineJoin = .round
                layer.shadowColor = color.cgColor
                layer.shadowOpacity = 1
                layer.shadowRadius = glow
                layer.shadowOffset = .zero
                layer.opacity = 0
                layer.strokeEnd = 0
                let grow = CAKeyframeAnimation(keyPath: "strokeEnd")
                grow.values = reach
                let fade = CAKeyframeAnimation(keyPath: "opacity")
                fade.values = [1, 1, 0]
                fade.keyTimes = [0, NSNumber(value: Double(CardEdge.fadeStart)), 1]
                var animations: [CAAnimation] = [grow, fade]
                if isHead {
                    let follow = CAKeyframeAnimation(keyPath: "strokeStart")
                    follow.values = reach.map { max(0, $0 - CardEdge.headLength) }
                    animations.append(follow)
                }
                let group = CAAnimationGroup()
                group.animations = animations
                group.duration = CardEdge.duration
                layer.add(group, forKey: "cardEdge")
                container.addSublayer(layer)
            }
        }
        return container
    }

    /// Light that runs round the old card, crosses to the new one where they
    /// face each other, and runs on round it.
    private static func cardRelay(from source: CGRect, to destination: CGRect, color: NSColor, in bounds: CGRect) -> CALayer {
        typealias CardRelay = PaneCursorJumpGeometry.CardRelay
        let routes = PaneCursorJumpGeometry.cardRelayRoutes(
            from: source, to: destination, cornerRadius: BonsplitCardMetrics.cornerRadius
        )
        // The overlay is not clipped; a wider glow would reach the next card.
        let glow = max(1, PaneGapSettings.current / 2)
        let total = CardRelay.duration + CardRelay.tailDrain
        let steps = PaneCursorJumpGeometry.keyframeCount * 3
        let times = (0...steps).map { total * CFTimeInterval($0) / CFTimeInterval(steps) }

        let container = CALayer()
        container.frame = bounds
        for route in [routes.0, routes.1] {
            let path = polyline(route)
            for (index, segment) in CardRelay.tail.enumerated() {
                let layer = CAShapeLayer()
                layer.frame = bounds
                layer.path = path
                layer.fillColor = nil
                layer.strokeColor = (index == CardRelay.tail.count - 1 ? coreColor(color) : color).cgColor
                layer.lineWidth = segment.width
                layer.lineCap = .round
                layer.lineJoin = .round
                layer.shadowColor = color.cgColor
                layer.shadowOpacity = 1
                layer.shadowRadius = glow
                layer.shadowOffset = .zero
                layer.opacity = 0
                layer.strokeEnd = 0
                let strokes: [(start: CGFloat, end: CGFloat)] = times.map {
                    PaneCursorJumpGeometry.travelStroke(
                        time: $0, duration: CardRelay.duration, drain: CardRelay.tailDrain, length: segment.length
                    )
                }
                let head = CAKeyframeAnimation(keyPath: "strokeEnd")
                head.values = strokes.map { NSNumber(value: Double($0.end)) }
                let tail = CAKeyframeAnimation(keyPath: "strokeStart")
                tail.values = strokes.map { NSNumber(value: Double($0.start)) }
                let shown = CABasicAnimation(keyPath: "opacity")
                shown.fromValue = segment.opacity
                shown.toValue = segment.opacity
                let group = CAAnimationGroup()
                group.animations = [head, tail, shown]
                group.duration = total
                layer.add(group, forKey: "cardRelay")
                container.addSublayer(layer)
            }
        }
        return container
    }

    /// The new cursor cell glows once as the light reaches it.
    private static func landingFlash(at cursor: CGRect, delay: CFTimeInterval, color: NSColor, in bounds: CGRect) -> CALayer {
        let layer = glowingFill(color: color, in: bounds)
        layer.path = CGPath(rect: cursor, transform: nil)
        layer.opacity = 0
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.9
        fade.toValue = 0
        fade.duration = PaneCursorJumpGeometry.flashDuration
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        fade.beginTime = CACurrentMediaTime() + delay
        layer.add(fade, forKey: "flash")
        return layer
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
        _ kind: PaneCursorJumpArrival, at cursor: CGRect, delay: CFTimeInterval, color: NSColor, in bounds: CGRect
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
        group.beginTime = CACurrentMediaTime() + delay
        layer.add(group, forKey: "arrival")
        return layer
    }
}

#if DEBUG
/// Shortcuts simulated over the socket reach the shortcut handler without a
/// keyboard event, so the user-input check would skip the jump. A simulated
/// shortcut marks the moment here so automated runs can still see it play.
enum PaneCursorJumpDebug {
    static let simulatedInputWindow: CFTimeInterval = 0.25
    nonisolated(unsafe) static var lastSimulatedInput: CFTimeInterval = -.infinity

    static var isSimulatedInputRecent: Bool {
        CACurrentMediaTime() - lastSimulatedInput < simulatedInputWindow
    }
}
#endif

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
