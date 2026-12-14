import Foundation

/// First try at made baskets (Danil, 14 Dec 2026), for the log only: the ball seen above the rim,
/// then, within `fallTime`, seen in or under the hoop, inside its width. Image coordinates of one
/// analysis (normalized, top-left origin), so it needs the hoop in view and a camera that is not
/// turning fast, which is the case on the fixed view of a half. The hoop box comes from the
/// basketball model's hoop class; the rim is taken near its top.
public struct MadeBasketDetector: Sendable {
    public struct Event: Codable, Sendable, Equatable {
        public var time: Double
        public var hoopX: Double
        public var hoopY: Double
        public var ballConfidence: Double
    }

    public var minimumHoopConfidence = 0.4
    public var fallTime = 1.0
    /// No second basket on the same hoop within this time (rebound, net swing).
    public var cooldown = 3.0
    /// Rim height inside the hoop box, as a fraction of its height from the top.
    public var rimFraction = 0.2

    private var hoop: BallCandidate?
    private var hoopTime = -Double.infinity
    private var above: (time: Double, x: Double)?
    private var lastBasket = -Double.infinity

    public init() {}
    public mutating func reset() { self = Self() }

    public mutating func update(hoops: [BallCandidate], balls: [BallCandidate], time: Double) -> Event? {
        guard time.isFinite else { return nil }
        if let best = hoops.filter({ $0.confidence >= minimumHoopConfidence && $0.width > 0 && $0.height > 0 })
            .max(by: { $0.confidence < $1.confidence }) {
            // A moved hoop (camera turned) restarts the sequence.
            if let old = hoop, abs(old.x - best.x) > old.width || abs(old.y - best.y) > old.height { above = nil }
            hoop = best; hoopTime = time
        }
        guard let hoop, time - hoopTime <= 0.5 else { above = nil; return nil }
        let rimY = hoop.y - hoop.height / 2 + rimFraction * hoop.height
        let w = hoop.width
        if let a = above, time - a.time > fallTime { above = nil }
        for ball in balls where ball.x.isFinite && ball.y.isFinite {
            let dx = abs(ball.x - hoop.x)
            if ball.y < rimY, ball.y > rimY - 3 * w, dx < 0.9 * w {
                above = (time, ball.x)
            } else if let a = above, time > a.time, ball.y > rimY + 0.1 * hoop.height,
                      ball.y < hoop.y + hoop.height / 2 + 0.5 * hoop.height, dx < 0.6 * w,
                      time - lastBasket >= cooldown {
                lastBasket = time
                above = nil
                return Event(time: time, hoopX: hoop.x, hoopY: hoop.y, ballConfidence: ball.confidence)
            }
        }
        return nil
    }
}
