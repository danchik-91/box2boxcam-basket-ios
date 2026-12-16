import Foundation

/// Which detection is the game ball, from world directions (gimbal attitude, so panning does not
/// move anything). Rules taken from the football tracker (Danil, 14 Dec 2026), after the 12 Dec
/// court test where spare balls by the bench won over the game ball on confidence alone:
/// - a ball being tracked keeps priority: the detection nearest to where it should be now wins,
///   inside a gate that widens with time, whatever the other detections' confidence;
/// - a new ball becomes the ball only after `confirmations` consistent detections;
/// - a new ball is taken only near a (moving) player on the court, when the players are known.
public struct BasketballBallSelector: Sendable {
    public struct Candidate: Sendable {
        public var direction: PitchVector3
        public var confidence: Double
        /// Apparent size of the box (any unit, the same for all frames), nil when unknown.
        public var size: Double?
        public init(direction: PitchVector3, confidence: Double, size: Double? = nil) {
            self.direction = direction; self.confidence = confidence; self.size = size
        }
    }

    /// Gate around the predicted direction (rad): base plus a widening rate per second, capped.
    public var gate = 4 * Double.pi / 180
    public var gateRate = 70 * Double.pi / 180
    public var maximumGate = 18 * Double.pi / 180
    /// A track not seen for this long is dropped; a new ball must then be confirmed again.
    public var trackTimeout = 0.5
    public var confirmations = 3
    /// Consecutive confirmation detections may be at most this far apart in time.
    public var confirmationGap = 0.25
    /// A new ball must be within this azimuth of a player's feet, whenever players are known.
    public var playerRadius = 12 * Double.pi / 180
    /// The tracked ball cannot change apparent size by more than this factor from one detection to
    /// the next (16 Dec 2026, 2:30: the dribbled ball, 34-42 px, passed in front of spare balls lying
    /// by the far wall, 13-17 px, in the same direction; the track jumped onto them and held them
    /// while the real ball left the image toward midcourt, so the switch came 3 s late).
    public var maximumSizeChange = 2.0

    private struct Angles { var azimuth: Double; var elevation: Double; var time: Double }
    private var track: Angles?
    private var trackSize: Double?
    private var velocity = (azimuth: 0.0, elevation: 0.0)
    private var pending: [Angles] = []
    private var pendingSize: Double?
    public private(set) var isTracking = false

    public init() {}
    public mutating func reset() { track = nil; trackSize = nil; velocity = (0, 0); pending = []; pendingSize = nil; isTracking = false }

    private static func wrap(_ a: Double) -> Double {
        var v = a.truncatingRemainder(dividingBy: 2 * .pi)
        if v > .pi { v -= 2 * .pi } else if v <= -.pi { v += 2 * .pi }
        return v
    }
    private static func angles(_ d: PitchVector3, _ t: Double) -> Angles? {
        guard let n = d.normalized else { return nil }
        return Angles(azimuth: atan2(n.y, n.x), elevation: asin(max(-1, min(1, n.z))), time: t)
    }
    private static func distance(_ a: Angles, azimuth: Double, elevation: Double) -> Double {
        hypot(wrap(a.azimuth - azimuth) * cos(elevation), a.elevation - elevation)
    }

    /// - Parameters:
    ///   - players: world azimuths of the players on the court (feet), nil when unknown.
    /// - Returns: index of the game ball among `candidates`, nil when none this frame.
    public mutating func update(_ candidates: [Candidate], players: [Double]?, time: Double) -> Int? {
        guard time.isFinite else { return nil }
        let points = candidates.map { Self.angles($0.direction, time) }
        if let t = track, time - t.time > trackTimeout || time < t.time { track = nil; trackSize = nil; isTracking = false }
        func sizeFits(_ i: Int, _ reference: Double?) -> Bool {
            guard let reference, reference > 0, let size = candidates[i].size, size.isFinite, size > 0 else { return true }
            return max(size, reference) / min(size, reference) <= maximumSizeChange
        }
        func remember(_ i: Int, into current: Double?) -> Double? {
            guard let size = candidates[i].size, size.isFinite, size > 0 else { return current }
            return current.map { 0.5 * $0 + 0.5 * size } ?? size
        }
        if let t = track {
            let dt = time - t.time
            let az = t.azimuth + velocity.azimuth * dt, el = t.elevation + velocity.elevation * dt
            let limit = min(maximumGate, gate + gateRate * dt)
            let best = points.indices.compactMap { i -> (Int, Double)? in
                guard let p = points[i], sizeFits(i, trackSize) else { return nil }
                let d = Self.distance(p, azimuth: az, elevation: el)
                return d <= limit ? (i, d) : nil
            }.min { $0.1 < $1.1 }
            guard let (index, _) = best, let p = points[index] else { return nil }
            if dt > 1e-3, dt < 0.4 {
                let vaz = Self.wrap(p.azimuth - t.azimuth) / dt, vel = (p.elevation - t.elevation) / dt
                velocity = (0.6 * velocity.azimuth + 0.4 * vaz, 0.6 * velocity.elevation + 0.4 * vel)
            }
            track = p; trackSize = remember(index, into: trackSize)
            return index
        }
        // Acquisition: near the players, then confirmed by consecutive consistent detections.
        let known = players?.filter(\.isFinite) ?? []
        let eligible = points.indices.filter { i in
            guard let p = points[i] else { return false }
            // Players unknown (no analysis): any ball. Known: only near one of them, also when few
            // are left (12 Dec, 23:00: an empty half, balls by the bench, no player near them).
            guard players != nil else { return true }
            return known.contains { abs(Self.wrap($0 - p.azimuth)) <= playerRadius }
        }
        if let last = pending.last, time - last.time > confirmationGap { pending = []; pendingSize = nil }
        var chosen: Int?
        if let last = pending.last {
            let limit = min(maximumGate, gate + gateRate * (time - last.time))
            chosen = eligible.filter { sizeFits($0, pendingSize) && Self.distance(points[$0]!, azimuth: last.azimuth, elevation: last.elevation) <= limit }
                .min { Self.distance(points[$0]!, azimuth: last.azimuth, elevation: last.elevation)
                    < Self.distance(points[$1]!, azimuth: last.azimuth, elevation: last.elevation) }
            if chosen == nil { pending = []; pendingSize = nil }
        }
        if chosen == nil {
            chosen = eligible.max { candidates[$0].confidence < candidates[$1].confidence }
        }
        guard let index = chosen, let p = points[index] else { return nil }
        if let last = pending.last, time <= last.time { return nil }
        pending.append(p); pendingSize = remember(index, into: pendingSize)
        guard pending.count >= confirmations else { return nil }
        let first = pending.first!
        let span = p.time - first.time
        velocity = span > 1e-3 ? (Self.wrap(p.azimuth - first.azimuth) / span, (p.elevation - first.elevation) / span) : (0, 0)
        track = p; trackSize = pendingSize; pending = []; pendingSize = nil; isTracking = true
        return index
    }
}
