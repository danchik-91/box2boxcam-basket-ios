import Foundation

/// People who have not moved for a while: substitutes on the bench, coaches, the scorer's table.
///
/// 12 Dec 2026 court test, 23:00: play went to the other half and the camera's half stayed empty
/// for 10 s, yet 10–13 "players" were counted on it: the people sitting on the bench along the far
/// wall, inside the court filter's margin. Positions are floor points in the hall (gimbal attitude),
/// so panning does not move them. A person is still when, over the last `window` seconds (4), their
/// feet stayed within `movement` of where they were; people seen for less than `window` count as moving.
public struct StillPeopleFilter: Sendable {
    public var window: TimeInterval = 4
    /// Metres; converted with the court scale given to `update`.
    public var movement = 0.8
    /// Matching radius between snapshots, metres.
    public var matchRadius = 1.0
    public var forgetAfter: TimeInterval = 2
    public var maximumTracks = 40

    private struct Track: Sendable {
        var samples: [(point: HybridVector, time: TimeInterval)]
        var last: HybridVector { samples[samples.count - 1].point }
        var lastTime: TimeInterval { samples[samples.count - 1].time }
    }
    private var tracks: [Track] = []
    /// For each person of the last `update`: seen moving (by `movement`), however new. People too
    /// new to tell count as moving in `update` but not here (16 Dec 2026, 3:26: two people standing
    /// by the wall, new after a turn, were taken as play on that half).
    public private(set) var confirmedMoving: [Bool] = []

    public init() {}
    public mutating func reset() { tracks = []; confirmedMoving = [] }

    /// - Parameters:
    ///   - feet: floor points (ground units), nil when unknown (counted as moving).
    ///   - unitsPerMetre: court scale.
    /// - Returns: for each person, whether they moved recently (or are too new to tell).
    public mutating func update(_ feet: [HybridVector?], time: TimeInterval, unitsPerMetre: Double) -> [Bool] {
        guard time.isFinite, unitsPerMetre.isFinite, unitsPerMetre > 0 else { return feet.map { _ in true } }
        if let latest = tracks.map(\.lastTime).max(), time < latest { reset() }
        tracks.removeAll { time - $0.lastTime > forgetAfter }
        let radius = matchRadius * unitsPerMetre, threshold = movement * unitsPerMetre
        var used = Set<Int>()
        var result: [Bool] = []
        var confirmed: [Bool] = []
        defer { confirmedMoving = confirmed }
        for foot in feet {
            guard let foot, foot.finite else { result.append(true); confirmed.append(false); continue }
            let match = tracks.indices.filter { !used.contains($0) && (tracks[$0].last - foot).length <= radius }
                .min { (tracks[$0].last - foot).length < (tracks[$1].last - foot).length }
            let index: Int
            if let match {
                index = match
                if time > tracks[index].lastTime { tracks[index].samples.append((foot, time)) }
            } else {
                tracks.append(Track(samples: [(foot, time)]))
                index = tracks.count - 1
            }
            used.insert(index)
            tracks[index].samples.removeAll { time - $0.time > window + 0.5 }
            let samples = tracks[index].samples
            confirmed.append((samples.map { ($0.point - foot).length }.max() ?? 0) > threshold)
            guard let first = samples.first, time - first.time >= window * 0.9 else { result.append(true); continue }
            let recent = samples.filter { time - $0.time <= window }
            let spread = recent.map { ($0.point - foot).length }.max() ?? 0
            result.append(spread > threshold)
        }
        while tracks.count > maximumTracks, let oldest = tracks.indices.min(by: { tracks[$0].lastTime < tracks[$1].lastTime }) {
            tracks.remove(at: oldest)
        }
        return result
    }
}
