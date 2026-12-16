import Foundation

/// Basketball camera on a sideline, near halfway. The camera holds a fixed framing of the half where
/// the play is (set offense: the whole half is in view, so nothing moves). It pans only when the ball
/// comes close to the edge of the image on the midcourt side, follows it across the centre line, and
/// settles on the other half's fixed framing. A fast pass or a ball that leaves the image quickly
/// toward the other half switches straight to that half's framing.
///
/// All angles are horizontal azimuths relative to the middle of the court (see
/// `PitchCalibration.relativeAzimuth`): positive toward the left hoop, negative toward the right one.
/// The output is an azimuth rate in rad/s, positive counter-clockwise (toward the left hoop).
public struct BasketballHalfPolicy {
    public enum Half: String, Codable, Sendable {
        case left, right
        public var sign: Double { self == .left ? 1 : -1 }
        public var other: Half { self == .left ? .right : .left }
    }

    public struct Output: Codable, Sendable, Equatable {
        public var rate: Double
        public var target: Double
        public var half: Half
        public var switching: Bool
        public var reason: String
    }

    /// Pan speed while following the ball toward midcourt, and when jumping to the other half.
    public var followSpeed = 0.8
    public var switchSpeed = 1.3
    /// rad/s per rad of error, and the largest change of rate per second.
    public var gain = 3.0
    public var acceleration = 4.0
    /// No motion below this error (rad).
    public var deadZone = 1.5 * Double.pi / 180
    /// 12 Dec 2026 court test: in set offense the ball at the top of the key or on the wing (30–40 %
    /// of a half from the centre line) was already near the image edge, so the camera panned out and
    /// back 42 times a minute. It now follows only a ball within `followZone` of a half from the centre
    /// line (beyond the arc, bringing the ball up), and goes back to the fixed view once the ball is
    /// deeper than `releaseZone` again.
    public var followZone = 0.22
    public var releaseZone = 0.35
    /// 12 Dec 2026 court test, 27:40: after a correct switch to the other half, the spare ball by the
    /// bench on the half just left read as the ball crossing back, and the camera returned to the
    /// empty half. For `returnGuard` seconds after a switch, going back needs `returnConfirmations`
    /// detections past the centre line, and a fast pass does not count.
    public var returnGuard = 3.0
    public var returnConfirmations = 5
    /// The ball is kept at least this fraction of the horizontal field of view from the centre of the
    /// image on the midcourt side (0.5 would be the edge of the image).
    /// 12 Dec 2026 court test: at 0.32 a dribble across the centre line left the image before it
    /// could be confirmed (6:45); the ball now stays further inside.
    public var edgeFraction = 0.27
    /// Part of the field of view kept beyond the hoop when the half does not fit the image.
    public var hoopMargin = 0.08
    /// The ball must be this fraction of a half past the centre line before the half changes.
    public var crossFraction = 0.06
    /// Ball speed (in halves per second) toward the other half that counts as a fast pass.
    public var fastPassHalvesPerSecond = 1.1
    /// A fast pass needs the ball seen in flight this many times in a row, each step at most
    /// `flightStepGap` s apart and toward the other half (16 Dec 2026, 3:25: one jump from a ball by
    /// the left wall to another ball 0.43 s later looked like a pass and turned the camera away).
    public var fastPassSightings = 3
    public var flightStepGap = 0.25
    /// A half counts as having had play on it once this many moving players (`movers`) stayed on it
    /// for `activeHalfConfirm` s (16 Dec 2026, 3:26: two people standing by the wall on the right,
    /// new to the still-people filter, blocked the going back for 10 s).
    public var activeHalfConfirm = 1.0
    /// A ball older than this is not used; a lost ball keeps the framing that long before the preset.
    public var maximumBallAge = 0.3
    public var lostBallHold = 1.5
    /// True: fixed view of the active half. False: follow the ball continuously (half still tracked).
    public var halfLock = true
    /// Relative azimuths of the court corner nearest to the camera at each end, when marked. The
    /// fixed view then puts that corner at the edge of the image, so no space beyond it is filmed.
    public var leftCorner: Double?
    public var rightCorner: Double?
    /// Part of the field of view kept beyond the corner.
    public var cornerMargin = 0.02
    /// Players as a fallback when the ball is not seen (9 Dec 2026 court test: the ball was seen too
    /// rarely to ever switch halves). At least `playersMinimum` players on the court, and this share of
    /// them past the centre line (by `playersCrossFraction` of a half) for `playersDelay` seconds.
    public var playersShare = 0.7
    public var playersMinimum = 4
    public var playersCrossFraction = 0.1
    public var playersDelay = 1.0
    /// The players rule only applies when no ball was seen for this long.
    public var playersAfterBallLoss = 0.5
    /// 9 Dec 2026 court test: two detections far apart (a spare ball, a lamp, the game ball) read as a
    /// pass faster than any real one, and the half flipped back and forth within 0.1 s. Jumps faster
    /// than this (rad/s) are not speeds, and a new half is held at least `minimumHalfHold` seconds.
    public var maximumBallSpeed = 2.5
    public var minimumHalfHold = 1.2
    /// Consecutive detections past the centre line needed before the half changes.
    public var crossConfirmations = 2
    /// Empty half (12 Dec 2026, 6:45: everyone on the other half, no ball in view, the camera held
    /// the empty half for 25 s). Players were seen on the active half since the last switch, now
    /// fewer than `emptyHalfPlayers` there for `emptyHalfDelay`, and no ball for `emptyHalfAfterBallLoss`.
    public var emptyHalfPlayers = 2
    public var emptyHalfDelay = 1.5
    public var emptyHalfAfterBallLoss = 1.0
    /// Wrong half (14 Dec 2026, match 3 5:01: the camera switched onto an empty half and held it for
    /// 24 s while the play stayed on the other one). No players and no ball on a new half for
    /// `wrongHalfTimeout` seconds after arriving: go back once. If the half it went back to is empty
    /// too (a break), wait at the centre line until players or the ball show which half to take.
    public var wrongHalfTimeout = 4.0
    /// Players leaving at midcourt (14 Dec 2026: switches on an empty half came 2.7 s after the last
    /// players left the image, the image showing nobody for 2-4 s). When most of the last players
    /// seen were on the midcourt side of the image (`exodusEdge` of the field of view from its
    /// centre) up to `exodusMemory` s ago, the empty half switches after `exodusDelay` s and
    /// `exodusAfterBallLoss` s without a ball.
    public var exodusEdge = 0.15
    public var exodusMemory = 1.5
    public var exodusDelay = 0.4
    public var exodusAfterBallLoss = 0.5
    /// A ball that reappears this far (rad) back inside the active half, after a gap, right after it
    /// was leaving the image toward the other half, is another object: the ball left the image.
    public var reappearJump = 10 * Double.pi / 180

    public private(set) var half: Half?
    public private(set) var switching = false
    private var lastBall: (azimuth: Double, time: Double)?
    private var ballVelocity = 0.0
    private var flightSteps = 0
    private var activeSince: Double?
    private var heldTarget: (value: Double, time: Double)?
    private var previousRate = 0.0
    private var previousTime: Double?
    private var playersOtherSince: Double?
    private var lastSwitchTime: Double?
    private var pastCount = 0
    private var emptySince: Double?
    private var sawPlayersOnHalf = false
    private var leavingTowardOther = false
    private var followingTowardMiddle = false
    private var halfSince: Double?
    private var crowdTowardMiddle: Double?
    private var wentBack = false
    public private(set) var waitingAtCentre = false

    public init() {}

    public mutating func reset() {
        half = nil; switching = false; lastBall = nil; ballVelocity = 0; flightSteps = 0; activeSince = nil
        heldTarget = nil; previousRate = 0; previousTime = nil; playersOtherSince = nil; lastSwitchTime = nil; pastCount = 0
        emptySince = nil; sawPlayersOnHalf = false; leavingTowardOther = false; followingTowardMiddle = false
        halfSince = nil; wentBack = false; waitingAtCentre = false; crowdTowardMiddle = nil
    }

    /// Fixed framing of a half: halfway between the centre line and the hoop when the half fits in
    /// the image, otherwise the hoop kept inside the image with a margin.
    public func preset(_ half: Half, leftHoop: Double, rightHoop: Double, fieldOfView: Double) -> Double {
        let span = abs(half == .left ? leftHoop : rightHoop)
        if let corner = half == .left ? leftCorner : rightCorner, corner.isFinite, half.sign * corner > 0 {
            // Corner at the edge of the image, but never aim past the corner or short of the centre line.
            let aim = abs(corner) - max(0, fieldOfView / 2 - cornerMargin * fieldOfView)
            return half.sign * min(abs(corner), max(0, aim))
        }
        let reach = max(0, fieldOfView / 2 - hoopMargin * fieldOfView)
        return half.sign * min(span, max(span / 2, span - reach))
    }

    /// - Parameters:
    ///   - camera: relative azimuth of the optical axis now.
    ///   - fieldOfView: horizontal field of view of the image (rad).
    ///   - leftHoop, rightHoop: relative azimuths of the hoops (left positive, right negative).
    ///   - ball: relative azimuth of the ball and the time it was seen, when the ball is known.
    ///   - players: relative azimuths of the players on the court in the latest analysis, if any.
    ///   - movers: those of them seen moving (not only too new to tell); nil: all players count.
    public mutating func update(camera: Double, fieldOfView: Double, leftHoop: Double, rightHoop: Double,
                                ball: (azimuth: Double, time: Double)?, players: [Double]? = nil,
                                movers: [Double]? = nil, now: Double) -> Output {
        guard camera.isFinite, fieldOfView.isFinite, fieldOfView > 0, leftHoop.isFinite, rightHoop.isFinite,
              leftHoop > 0, rightHoop < 0, now.isFinite else {
            previousRate = 0; previousTime = now
            return Output(rate: 0, target: camera.isFinite ? camera : 0, half: half ?? .left, switching: false,
                          reason: "Court unknown")
        }
        func span(_ h: Half) -> Double { abs(h == .left ? leftHoop : rightHoop) }
        var reason = ""
        var current = half ?? (camera >= 0 ? .left : .right)

        // Fresh ball: speed along the court and the half it is in.
        var freshBall: Double?
        var reappearedBehind = false
        if let ball, ball.azimuth.isFinite, ball.time.isFinite, now >= ball.time, now - ball.time <= maximumBallAge {
            if let last = lastBall, ball.time > last.time {
                let s = current.sign
                if leavingTowardOther, ball.time - last.time >= 0.25, ball.time - last.time <= 1.0,
                   s * (ball.azimuth - last.azimuth) > reappearJump { reappearedBehind = true }
                let dt = ball.time - last.time
                let measured = (ball.azimuth - last.azimuth) / dt
                if dt < 0.5, abs(measured) <= maximumBallSpeed {
                    ballVelocity = 0.6 * ballVelocity + 0.4 * measured
                } else { ballVelocity = 0 }
                flightSteps = dt <= flightStepGap && abs(measured) <= maximumBallSpeed && -s * measured > 0
                    ? flightSteps + 1 : 0
            }
            if lastBall == nil || ball.time > lastBall!.time { lastBall = (ball.azimuth, ball.time) }
            freshBall = ball.azimuth
        }

        let mayChangeHalf = lastSwitchTime.map { now - $0 >= minimumHalfHold } ?? true
        let justArrived = lastSwitchTime.map { now - $0 < returnGuard } ?? false
        if let b = freshBall {
            let s = current.sign
            let past = -s * b  // how far the ball is on the other side of the centre line
            let fastTowardOther = -s * ballVelocity > fastPassHalvesPerSecond * span(current.other)
                && flightSteps >= fastPassSightings - 1
            pastCount = past > crossFraction * span(current.other) ? pastCount + 1 : 0
            if half == nil {
                current = b >= 0 ? .left : .right
                reason = "Ball found"
            } else if !mayChangeHalf {
                // Just switched: hold the new half.
            } else if reappearedBehind {
                current = current.other; switching = true; reason = "Ball left the image toward the other half"
                ballVelocity = 0
            } else if pastCount >= (justArrived ? returnConfirmations : crossConfirmations) {
                current = current.other; switching = true; reason = "Ball crossed midcourt"
            } else if fastTowardOther, !justArrived, s * b < 0.6 * span(current) {
                current = current.other; switching = true; reason = "Fast pass to the other half"
            }
        } else if let last = lastBall, half != nil, mayChangeHalf, now - last.time <= 1.0 {
            // Ball lost while moving fast toward the other half: it left the image on that side.
            let s = current.sign
            let leftTowardMiddle = s * (last.azimuth - camera) < -edgeFraction * fieldOfView * 0.8
            if leftTowardMiddle, -s * ballVelocity > 0.5 * fastPassHalvesPerSecond * span(current.other) {
                current = current.other; switching = true; reason = "Ball left the image toward the other half"
                ballVelocity = 0
            }
        }
        // Was the ball last seen leaving the image toward the other half?
        if let b = freshBall {
            let s = current.sign
            // At the midcourt edge of the image, and moving toward the other half or at the centre line
            // already (6:44: a slow dribble, the ball last seen at 1° from the line).
            leavingTowardOther = s * (b - camera) < -edgeFraction * fieldOfView * 0.8
                && (-s * ballVelocity > 0.1 || s * b < 0.1 * span(current))
        }
        // Players fallback: most of them on the other half for a while, and no ball seen lately.
        if let players, half != nil, reason.isEmpty, current == half, mayChangeHalf,
           lastBall.map({ now - $0.time >= playersAfterBallLoss }) ?? true {
            let valid = players.filter(\.isFinite)
            let s = current.sign
            let across = valid.filter { -s * $0 > playersCrossFraction * span(current.other) }.count
            if valid.count >= playersMinimum, Double(across) >= playersShare * Double(valid.count) {
                if let since = playersOtherSince {
                    if now - since >= playersDelay {
                        current = current.other; switching = true; reason = "Players moved to the other half"
                        playersOtherSince = nil
                    }
                } else { playersOtherSince = now }
            } else { playersOtherSince = nil }
        } else if freshBall != nil || current != half { playersOtherSince = nil }
        // Empty half: the play left the half (players seen here since the last switch, now gone) and
        // no ball in view. Not after a switch onto an empty half (time-out), so it cannot ping-pong.
        if let players, half != nil, reason.isEmpty, current == half {
            let s = current.sign
            let mine = players.filter { $0.isFinite && s * $0 > 0 }
            let here = mine.count
            let active = (movers ?? players).filter(\.isFinite)
            let movingHere = active.filter { s * $0 > 0 }.count
            let movingThere = active.filter { -s * $0 > 0 }.count
            let exodus = crowdTowardMiddle.map { now - $0 <= exodusMemory } ?? false
            let noBall = lastBall.map({ now - $0.time >= (exodus ? exodusAfterBallLoss : emptyHalfAfterBallLoss) }) ?? true
            // Play on this half: enough moving players, for a moment (not people standing by the wall).
            if movingHere >= emptyHalfPlayers { activeSince = activeSince ?? now } else { activeSince = nil }
            if let since = activeSince, now - since >= activeHalfConfirm {
                sawPlayersOnHalf = true; wentBack = false; waitingAtCentre = false
            }
            if here >= emptyHalfPlayers, sawPlayersOnHalf {
                // Where are they in the image: mostly at the midcourt edge?
                let atEdge = mine.filter { s * ($0 - camera) < -exodusEdge * fieldOfView }.count
                crowdTowardMiddle = 2 * atEdge > mine.count ? now : nil
                emptySince = nil
            } else if waitingAtCentre {
                // Waiting at the centre line: players gathering on the other side decide.
                if movingThere >= emptyHalfPlayers {
                    current = current.other; switching = true; reason = "Players on this half"
                }
            } else if sawPlayersOnHalf, mayChangeHalf, noBall {
                if let since = emptySince {
                    if now - since >= (exodus ? exodusDelay : emptyHalfDelay) {
                        current = current.other; switching = true
                        reason = exodus ? "Players left at midcourt: play is on the other half"
                                        : "Active half empty: play is on the other half"
                    }
                } else { emptySince = now }
            } else {
                emptySince = nil
                if !sawPlayersOnHalf, mayChangeHalf, noBall, let since = halfSince, now - since >= wrongHalfTimeout {
                    if wentBack {
                        waitingAtCentre = true; reason = "Both halves empty: waiting at the centre line"
                    } else {
                        current = current.other; switching = true; reason = "Nobody on this half: going back"
                        wentBack = true
                    }
                }
            }
        }
        if waitingAtCentre, let b = freshBall, half != nil, reason.isEmpty || reason.hasPrefix("Both") {
            // The ball shows up while waiting: take its half.
            waitingAtCentre = false
            let side: Half = b >= 0 ? .left : .right
            if side != current { current = side; switching = true; reason = "Ball found" }
        }
        if half == nil || halfSince == nil { halfSince = now }
        if let previous = half, previous != current {
            // A switch decided by play (not the going-back rule) allows one more going back.
            if !reason.hasPrefix("Nobody") { wentBack = false }
            waitingAtCentre = false; halfSince = now; crowdTowardMiddle = nil
            heldTarget = nil; lastSwitchTime = now; pastCount = 0
            emptySince = nil; sawPlayersOnHalf = false; leavingTowardOther = false; playersOtherSince = nil
            followingTowardMiddle = false; flightSteps = 0; activeSince = nil
        }
        half = current

        let s = current.sign
        let preset = self.preset(current, leftHoop: leftHoop, rightHoop: rightHoop, fieldOfView: fieldOfView)
        var target = preset
        if !halfLock {
            if let b = freshBall {
                target = b; heldTarget = (b, now)
                if reason.isEmpty { reason = "Following the ball" }
            } else if let held = heldTarget, now - held.time <= lostBallHold {
                target = held.value
                if reason.isEmpty { reason = "Ball lost: holding the view" }
            } else if reason.isEmpty { reason = lastBall == nil ? "Waiting for the ball" : "Ball lost: fixed view" }
        } else if let b = freshBall {
            // Keep the ball inside the image on the midcourt side; never further than the preset.
            let candidate = b + s * edgeFraction * fieldOfView
            let depth = s * b / max(1e-6, span(current))  // 0 at the centre line, 1 at the hoop
            if followingTowardMiddle { followingTowardMiddle = depth < releaseZone }
            else { followingTowardMiddle = depth < followZone }
            if followingTowardMiddle, s * candidate < s * preset {
                target = candidate
                if reason.isEmpty { reason = "Following the ball toward midcourt" }
            } else if reason.isEmpty { reason = "Half court: fixed view" }
            heldTarget = (target, now)
        } else if let held = heldTarget, now - held.time <= lostBallHold, !switching {
            target = s * held.value < s * preset ? held.value : preset
            if reason.isEmpty { reason = "Ball lost: holding the view" }
        } else if reason.isEmpty {
            reason = lastBall == nil ? "Waiting for the ball" : "Ball lost: fixed view"
        }
        if waitingAtCentre { target = 0; heldTarget = nil }
        let margin = 4 * Double.pi / 180
        let upper = max(leftHoop, leftCorner ?? leftHoop) + margin
        let lower = min(rightHoop, rightCorner ?? rightHoop) - margin
        target = min(upper, max(lower, target))

        let error = target - camera
        if switching, abs(error) < 3 * Double.pi / 180 { switching = false }
        let cap = switching ? switchSpeed : followSpeed
        let desired = abs(error) <= deadZone ? 0 : max(-cap, min(cap, gain * error))
        let dt = min(0.1, max(0, now - (previousTime ?? (now - 0.033))))
        let step = acceleration * dt
        // Braking is never limited, so the camera stops on its target.
        let rate: Double
        if abs(desired) < abs(previousRate) && desired * previousRate >= 0 { rate = desired }
        else { rate = max(previousRate - step, min(previousRate + step, desired)) }
        previousRate = rate; previousTime = now
        return Output(rate: rate, target: target, half: current, switching: switching, reason: reason)
    }
}
