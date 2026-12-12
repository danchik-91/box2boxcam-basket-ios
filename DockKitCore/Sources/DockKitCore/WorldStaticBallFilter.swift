import Foundation

/// Long memory of still ball candidates, by direction in the world rather than position in the image.
///
/// 12 Dec 2026 court test: a spare ball lying by the bench was detected at 0.7 confidence. The image
/// filter (`StaticCandidateFilter`) dropped it, but forgot it one second after it left the image; each
/// time the camera came back it counted as the ball for half a second, long enough for a false "fast
/// pass" (16 of 38) and the back-and-forth half switches. Directions come from the gimbal attitude, so
/// a spot stays put while the camera pans, and a spot is remembered as long as it is out of view.
/// A remembered spot is forgotten once it has been in view with nothing detected there for
/// `releaseAfter` (the spare ball was picked up, or a player who held the ball still moved on).
public struct WorldStaticBallFilter: Sendable {
    /// Angular radius of a spot (rad).
    public var radius = 1.5 * Double.pi / 180
    /// Continuous presence after which a spot is still.
    public var dwell: TimeInterval = 2.0
    /// Detection gaps up to this long keep the presence continuous.
    public var maximumGap: TimeInterval = 0.5
    /// A still spot in view with no detection on it for this long is forgotten.
    public var releaseAfter: TimeInterval = 5.0
    /// A spot that never became still is forgotten after this long unseen.
    public var forgetCandidateAfter: TimeInterval = 1.0
    public var maximumSpots = 48

    private struct Spot: Sendable {
        var direction: PitchVector3
        var firstSeen: TimeInterval
        var lastSeen: TimeInterval
        var still: Bool
        var absentSince: TimeInterval?
    }
    private var spots: [Spot] = []
    private var lastTime: TimeInterval?

    public init() {}
    public mutating func reset() { spots = []; lastTime = nil }
    public var stillSpotCount: Int { spots.filter(\.still).count }

    /// - Parameters:
    ///   - directions: world direction of each candidate (any length), nil when unknown (kept).
    ///   - isVisible: whether a world direction is inside the current image.
    /// - Returns: for each candidate, whether it is kept.
    public mutating func filter(_ directions: [PitchVector3?], now: TimeInterval,
                                isVisible: (PitchVector3) -> Bool) -> [Bool] {
        guard now.isFinite else { return directions.map { _ in true } }
        if let lastTime, now < lastTime { reset() }
        lastTime = now
        var matched = Set<Int>()
        var keep: [Bool] = []
        for direction in directions {
            guard let d = direction?.normalized else { keep.append(true); continue }
            var best: (index: Int, angle: Double)?
            for i in spots.indices {
                let angle = acos(max(-1, min(1, spots[i].direction.dot(d))))
                if angle <= radius, angle < (best?.angle ?? .infinity) { best = (i, angle) }
            }
            guard let index = best?.index else {
                spots.append(Spot(direction: d, firstSeen: now, lastSeen: now, still: false, absentSince: nil))
                matched.insert(spots.count - 1)
                keep.append(true)
                continue
            }
            if !spots[index].still, now - spots[index].lastSeen > maximumGap { spots[index].firstSeen = now }
            spots[index].lastSeen = now
            spots[index].absentSince = nil
            if !spots[index].still, now - spots[index].firstSeen >= dwell { spots[index].still = true }
            matched.insert(index)
            keep.append(!spots[index].still)
        }
        // Still spots in view without a detection count toward their release.
        for i in spots.indices where !matched.contains(i) {
            if spots[i].still, isVisible(spots[i].direction) {
                if spots[i].absentSince == nil { spots[i].absentSince = now }
            } else { spots[i].absentSince = nil }
        }
        spots.removeAll { spot in
            if spot.still { return spot.absentSince.map { now - $0 >= releaseAfter } ?? false }
            return now - spot.lastSeen > forgetCandidateAfter
        }
        while spots.count > maximumSpots,
              let oldest = spots.indices.min(by: { spots[$0].lastSeen < spots[$1].lastSeen }) {
            spots.remove(at: oldest)
        }
        return keep
    }
}
