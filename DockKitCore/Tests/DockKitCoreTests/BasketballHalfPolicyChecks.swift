import Foundation
import DockKitCore

private let degree = Double.pi / 180

/// Camera on a sideline: hoops 50° left and right, 60° horizontal field of view.
private struct Court {
    var policy = BasketballHalfPolicy()
    var camera = 0.0
    var time = 0.0
    let left = 50 * degree, right = -50 * degree, fov = 60 * degree

    /// Runs the policy at 30 Hz and moves the camera with its output.
    mutating func run(seconds: Double, players: [Double]? = nil, ball: (_ time: Double, _ camera: Double) -> Double?) -> BasketballHalfPolicy.Output {
        var output: BasketballHalfPolicy.Output!
        for _ in 0..<Int(seconds * 30) {
            time += 1.0 / 30
            let b = ball(time, camera)
            output = policy.update(camera: camera, fieldOfView: fov, leftHoop: left, rightHoop: right,
                                   ball: b.map { ($0, time) }, players: players, now: time)
            camera += output.rate / 30
        }
        return output
    }
}

func checkBasketballFixedHalf() async throws {
    var court = Court()
    // Presets: the half (50°) does not fit 60° minus margins, so the hoop is kept inside the image.
    let leftPreset = court.policy.preset(.left, leftHoop: court.left, rightHoop: court.right, fieldOfView: court.fov)
    try expectTrue(leftPreset > 24 * degree && leftPreset < 50 * degree)
    // Ball moving around the left half (set offense): the camera settles on the preset and stays.
    var out = court.run(seconds: 4) { t, _ in 35 * degree + 8 * degree * sin(t * 3) }
    try expectEqual(out.half, .left)
    try expectTrue(abs(court.camera - leftPreset) < 2 * degree)
    let settled = court.camera
    out = court.run(seconds: 3) { t, _ in 30 * degree + 10 * degree * sin(t * 4) }
    try expectTrue(abs(court.camera - settled) < 0.5 * degree)
    try expectTrue(abs(out.rate) < 1e-9)
}

func checkBasketballFollowAndCross() async throws {
    var court = Court()
    _ = court.run(seconds: 4) { _, _ in 35 * degree }
    let preset = court.camera
    // Ball dribbled slowly toward midcourt: the camera starts panning before the ball leaves the image.
    var ballAt = 35 * degree
    _ = court.run(seconds: 5) { _, _ in ballAt -= 0.25 * degree; return ballAt }
    try expectTrue(court.camera < preset - 3 * degree)
    try expectTrue(ballAt - court.camera > -court.fov / 2)  // ball still in the image
    // It crosses the centre line: the half changes and the camera settles on the right preset.
    let out = court.run(seconds: 5) { _, _ in -30 * degree }
    try expectEqual(out.half, .right)
    let rightPreset = court.policy.preset(.right, leftHoop: court.left, rightHoop: court.right, fieldOfView: court.fov)
    try expectTrue(abs(court.camera - rightPreset) < 2 * degree)
}

func checkBasketballFastPass() async throws {
    var court = Court()
    _ = court.run(seconds: 4) { _, _ in 35 * degree }
    // Long pass: the ball flies toward the right half and leaves the image within a few frames.
    var ballAt = 30 * degree
    var out = court.run(seconds: 0.3) { _, camera in ballAt -= 2.5 * degree; return ballAt > camera - 30 * degree ? ballAt : nil }
    out = court.run(seconds: 0.2) { _, _ in nil }
    try expectEqual(out.half, .right)
    try expectTrue(out.switching || court.camera < 0)
    out = court.run(seconds: 3) { _, _ in nil }
    let rightPreset = court.policy.preset(.right, leftHoop: court.left, rightHoop: court.right, fieldOfView: court.fov)
    try expectTrue(abs(court.camera - rightPreset) < 2 * degree)
    try expectTrue(abs(out.rate) <= court.policy.switchSpeed + 1e-9)
}

func checkBasketballInvalidCourt() async throws {
    var policy = BasketballHalfPolicy()
    let out = policy.update(camera: 0, fieldOfView: 1, leftHoop: -0.2, rightHoop: 0.2, ball: nil, now: 1)
    try expectEqual(out.rate, 0)
}

func checkBasketballCornersAndContinuous() async throws {
    var policy = BasketballHalfPolicy()
    policy.leftCorner = 70 * degree
    policy.rightCorner = -70 * degree
    // The near corner sits at the edge of the 60° image (2 % margin): aim 70 − (30 − 1.2) = 41.2°.
    let left = policy.preset(.left, leftHoop: 50 * degree, rightHoop: -50 * degree, fieldOfView: 60 * degree)
    try expectTrue(abs(left - 41.2 * degree) < 0.01 * degree)
    try expectTrue(policy.preset(.right, leftHoop: 50 * degree, rightHoop: -50 * degree, fieldOfView: 60 * degree) < 0)
    // Continuous mode aims at the ball itself.
    var court = Court()
    court.policy.halfLock = false
    let out = court.run(seconds: 4) { _, _ in 10 * degree }
    try expectTrue(abs(court.camera - 10 * degree) < 2 * degree)
    try expectEqual(out.half, .left)
}

/// 9 Dec 2026 court test: the ball was rarely seen; the players' move to the other half switches.
func checkBasketballPlayersFallback() async throws {
    var court = Court()
    _ = court.run(seconds: 2) { _, _ in 20 * degree }                 // ball found on the left half
    try expectEqual(court.policy.half, .left)
    let left = [30, 25, 20, 15, 10, -5].map { $0 * degree }
    let right = [-30, -25, -20, -15, -10, 5].map { $0 * degree }
    // Players still on the left: nothing changes.
    _ = court.run(seconds: 3, players: left) { _, _ in nil }
    try expectEqual(court.policy.half, .left)
    // Most players on the right, briefly: no switch yet (under the 1 s delay after 0.5 s of ball loss).
    _ = court.run(seconds: 0.6, players: right) { _, _ in nil }
    try expectEqual(court.policy.half, .left)
    let out = court.run(seconds: 3, players: right) { _, _ in nil }
    try expectEqual(court.policy.half, .right)
    try expectTrue(out.reason.contains("Players") || court.camera < 0)
    // Too few players across (two still on the right): no switch back.
    _ = court.run(seconds: 3, players: [20 * degree, 25 * degree, 30 * degree, -20 * degree, -25 * degree]) { _, _ in nil }
    try expectEqual(court.policy.half, .right)
    // A visible ball on the right keeps the right half even if players drift left.
    _ = court.run(seconds: 3, players: left) { _, _ in -25 * degree }
    try expectEqual(court.policy.half, .right)
}

/// 9 Dec 2026 court test: detections alternating between two objects on both halves flipped
/// the half every frame. Jumps are not speeds, and a new half is held for a while.
func checkBasketballFlickerHold() async throws {
    var court = Court()
    _ = court.run(seconds: 2) { _, _ in -30 * degree }               // play on the right half
    try expectEqual(court.policy.half, .right)
    var switches = 0, last = court.policy.half
    for frame in 0..<90 {
        let position = frame % 2 == 0 ? -30 * degree : 20 * degree      // a lamp on the left half every other frame
        _ = court.run(seconds: 1.0 / 30) { _, _ in position }
        if court.policy.half != last { switches += 1; last = court.policy.half }
    }
    try expectTrue(switches <= 2)
}

/// 12 Dec 2026 court test, 6:45: the play went to the other half unseen; the active half emptied.
func checkBasketballEmptyHalf() async throws {
    var court = Court()
    let leftPlayers = [40, 35, 30, 25, 20].map { $0 * degree }
    _ = court.run(seconds: 2, players: leftPlayers) { _, _ in 30 * degree }
    try expectEqual(court.policy.half, .left)
    // Ball and players gone from view (only someone near the centre line on the right edge).
    _ = court.run(seconds: 1.5, players: [-2 * degree]) { _, _ in nil }
    try expectEqual(court.policy.half, .left)
    let out = court.run(seconds: 2.5, players: [-2 * degree]) { _, _ in nil }
    try expectEqual(court.policy.half, .right)
    try expectTrue(out.reason.contains("empty") || court.camera < 10 * degree)
    // The right half is empty too (a break): one going back, then waiting at the centre line, no
    // ping-pong.
    _ = court.run(seconds: 1, players: []) { _, _ in nil }
    try expectEqual(court.policy.half, .right)
    var switches = 0, last = court.policy.half
    for _ in 0..<60 {
        _ = court.run(seconds: 0.25, players: []) { _, _ in nil }
        if court.policy.half != last { switches += 1; last = court.policy.half }
    }
    try expectTrue(switches <= 1)
    try expectTrue(court.policy.waitingAtCentre)
    try expectTrue(abs(court.camera) < 3 * degree)
    // Players gather on the right side of the centre: the camera takes the right half.
    _ = court.run(seconds: 3, players: [-10, -15, -20].map { $0 * degree }) { _, _ in nil }
    try expectEqual(court.policy.half, .right)
    try expectTrue(!court.policy.waitingAtCentre)
    try expectTrue(court.camera < -20 * degree)
}

/// 14 Dec 2026 match 3, 5:01: a false "ball left the image" switch onto the empty right half; the
/// play stayed on the left and the camera held the empty half for 24 s.
func checkBasketballWrongHalfGoesBack() async throws {
    var court = Court()
    let leftPlayers = [40, 35, 30, 25, 20].map { $0 * degree }
    _ = court.run(seconds: 3, players: leftPlayers) { _, _ in 30 * degree }
    try expectEqual(court.policy.half, .left)
    // Ball darts to the midcourt edge of the image and is lost: switch to the right.
    var ballAt = 30 * degree
    _ = court.run(seconds: 0.5, players: leftPlayers) { _, cam in ballAt -= 2 * degree; return ballAt > cam - 27 * degree ? ballAt : nil }
    _ = court.run(seconds: 1.5, players: []) { _, _ in nil }
    try expectEqual(court.policy.half, .right)
    // Nobody on the right: back to the left within about 4 s, and stays there with the play.
    _ = court.run(seconds: 4, players: []) { _, _ in nil }
    try expectEqual(court.policy.half, .left)
    let out = court.run(seconds: 3, players: leftPlayers) { _, _ in nil }
    try expectEqual(court.policy.half, .left)
    try expectTrue(court.camera > 20 * degree)
    try expectTrue(!court.policy.waitingAtCentre)
    _ = out
    // A real switch with play arriving later than the time-out is not undone while the ball is there.
    var c2 = Court()
    _ = c2.run(seconds: 3, players: leftPlayers) { _, _ in 30 * degree }
    var b2 = 30 * degree
    _ = c2.run(seconds: 8, players: []) { _, _ in b2 = max(-35 * degree, b2 - 0.5 * degree); return b2 }
    try expectEqual(c2.policy.half, .right)
}

/// 12 Dec 2026 court test, 6:44: the ball left the image at midcourt, then a spare ball on the
/// active half was seen; the switch must still happen.
func checkBasketballReappearBehind() async throws {
    var court = Court()
    _ = court.run(seconds: 3) { _, _ in 30 * degree }
    try expectEqual(court.policy.half, .left)
    // Slow dribble to the centre line; the camera follows with the ball near the image edge.
    var ballAt = 30 * degree
    _ = court.run(seconds: 4) { _, _ in ballAt = max(2 * degree, ballAt - 0.25 * degree); return ballAt }
    try expectEqual(court.policy.half, .left)
    // Ball unseen for 0.4 s (it went out of the image), then a false ball well inside the left half.
    _ = court.run(seconds: 0.4) { _, _ in nil }
    let out = court.run(seconds: 0.2) { _, _ in 28 * degree }         // false ball back on the left
    try expectEqual(court.policy.half, .right)
    try expectTrue(out.reason.contains("left the image") || court.policy.half == .right)
}

/// A spare ball by the bench stays ignored while the camera looks away and comes back.
func checkWorldStaticBallFilter() async throws {
    var filter = WorldStaticBallFilter()
    let spare = PitchVector3(cos(0.3), sin(0.3), -0.2)
    var t = 0.0
    var keep: [Bool] = []
    for _ in 0..<90 { t += 1.0 / 30; keep = filter.filter([spare], now: t) { _ in true } }   // 3 s still
    try expectEqual(keep, [false])
    // Out of view for 20 s, then back: still ignored at once.
    for _ in 0..<600 { t += 1.0 / 30; _ = filter.filter([], now: t) { _ in false } }
    keep = filter.filter([spare], now: t + 0.03) { _ in true }
    try expectEqual(keep, [false])
    t += 0.03
    // A moving ball is kept.
    var moving: [Bool] = []
    for i in 0..<60 { t += 1.0 / 30; moving = filter.filter([PitchVector3(cos(-0.5 + Double(i) * 0.01), sin(-0.5 + Double(i) * 0.01), -0.1)], now: t) { _ in true } }
    try expectEqual(moving, [true])
    // In view with nothing there for 5 s: forgotten (the ball was picked up).
    for _ in 0..<160 { t += 1.0 / 30; _ = filter.filter([], now: t) { _ in true } }
    try expectEqual(filter.stillSpotCount, 0)
}

/// 12 Dec 2026 court test: set offense around the arc (30–45 % of a half from the centre line,
/// near the image edge) must not move the camera.
func checkBasketballSetOffenseStill() async throws {
    var court = Court()
    court.policy.leftCorner = 70 * degree; court.policy.rightCorner = -70 * degree  // fixed view at 41°
    _ = court.run(seconds: 4) { _, _ in 35 * degree }
    let settled = court.camera
    var moved = 0.0, last = court.camera
    for _ in 0..<300 {
        // Ball moved around the arc, 16–24° (32–48 % of the half from the centre line).
        _ = court.run(seconds: 1.0 / 30) { t, _ in (20 + 4 * sin(t * 2)) * degree }
        moved += abs(court.camera - last); last = court.camera
    }
    try expectTrue(moved < 1 * degree)
    try expectTrue(abs(court.camera - settled) < 1 * degree)
}

/// 12 Dec 2026 court test, 27:40: just after a switch to the right half, a false ball on the left
/// edge of the image (three detections) must not bring the camera back.
func checkBasketballNoQuickReturn() async throws {
    var court = Court()
    _ = court.run(seconds: 3) { _, _ in 30 * degree }
    _ = court.run(seconds: 1.5) { _, _ in -30 * degree }              // play moved right
    try expectEqual(court.policy.half, .right)
    _ = court.run(seconds: 0.1) { _, _ in 17 * degree }                // three frames of a false ball
    _ = court.run(seconds: 0.5) { _, _ in -25 * degree }
    try expectEqual(court.policy.half, .right)
}

private func dir(_ azimuthDegrees: Double, _ elevationDegrees: Double = -5) -> PitchVector3 {
    let a = azimuthDegrees * degree, e = elevationDegrees * degree
    return PitchVector3(cos(e) * cos(a), cos(e) * sin(a), sin(e))
}

/// A tracked ball keeps priority over a more confident spare ball; a new ball needs 3 detections.
func checkBasketballBallSelector() async throws {
    var selector = BasketballBallSelector()
    var t = 0.0
    typealias C = BasketballBallSelector.Candidate
    // Two detections: not yet a ball.
    for i in 0..<2 { t += 1.0 / 30; try expectEqual(selector.update([C(direction: dir(10 + Double(i) * 0.3), confidence: 0.5)], players: nil, time: t), nil) }
    t += 1.0 / 30
    try expectEqual(selector.update([C(direction: dir(10.6), confidence: 0.5)], players: nil, time: t), 0)
    // A spare ball at 30° with 0.9 confidence appears: the tracked ball (index 1) still wins.
    for i in 0..<30 {
        t += 1.0 / 30
        let chosen = selector.update([C(direction: dir(30), confidence: 0.9), C(direction: dir(10.9 + Double(i) * 0.3), confidence: 0.4)], players: nil, time: t)
        try expectEqual(chosen, 1)
    }
    // Lost for 1 s: a new ball far from the players is not taken.
    t += 1.0
    let players = [-20.0, -15, -10, -5].map { $0 * degree }
    for _ in 0..<5 { t += 1.0 / 30; try expectEqual(selector.update([C(direction: dir(30), confidence: 0.9)], players: players, time: t), nil) }
    // One near the players is, after 3 detections.
    var last: Int?
    for i in 0..<3 { t += 1.0 / 30; last = selector.update([C(direction: dir(30), confidence: 0.9), C(direction: dir(-12 + Double(i) * 0.2), confidence: 0.3)], players: players, time: t) }
    try expectEqual(last, 1)
}

/// 12 Dec 2026, 23:00: substitutes sitting on the bench are not players; runners are.
func checkStillPeopleFilter() async throws {
    var filter = StillPeopleFilter()
    let k = 0.7
    var t = 0.0, flags: [Bool] = []
    for i in 0..<60 {   // 6 s at 10 Hz
        t += 0.1
        let bench = HybridVector(5, 12), runner = HybridVector(-3 + Double(i) * 0.3 * k, 6)
        flags = filter.update([bench, runner, nil], time: t, unitsPerMetre: k)
    }
    try expectEqual(flags, [false, true, true])
}

/// Ball above the rim, then through it: one basket; a ball passing beside the hoop: none.
func checkMadeBasket() async throws {
    var detector = MadeBasketDetector()
    let hoop = BallCandidate(x: 0.8, y: 0.3, width: 0.04, height: 0.06, confidence: 0.9)
    func ball(_ x: Double, _ y: Double) -> BallCandidate { BallCandidate(x: x, y: y, width: 0.012, height: 0.02, confidence: 0.6) }
    var t = 0.0, events = 0
    for y in stride(from: 0.15, through: 0.36, by: 0.02) {
        t += 1.0 / 15
        if detector.update(hoops: [hoop], balls: [ball(0.805, y)], time: t) != nil { events += 1 }
    }
    try expectEqual(events, 1)
    // A miss falling beside the hoop, 5 s later.
    t += 5; events = 0
    for y in stride(from: 0.15, through: 0.36, by: 0.02) {
        t += 1.0 / 15
        if detector.update(hoops: [hoop], balls: [ball(0.86, y)], time: t) != nil { events += 1 }
    }
    try expectEqual(events, 0)
}

/// 14 Dec 2026 match 2 (1:08, 2:02, 7:33): the players walked out of the image at midcourt and the
/// switch came 2-4 s later. Leaving at the midcourt edge switches sooner than an empty half alone.
func checkBasketballPlayersLeaveAtMidcourt() async throws {
    func timeToSwitch(exitAt edge: Double) -> Double {
        var court = Court()
        _ = court.run(seconds: 3, players: [40, 35, 30, 25, 20].map { $0 * degree }) { _, _ in 30 * degree }
        let cam = court.camera
        // Ball gone; the players drift to one edge of the image for 1 s, then leave it.
        _ = court.run(seconds: 1, players: [0, 2, 4, 6].map { cam + edge + $0 * degree }) { _, _ in nil }
        let start = court.time
        while court.policy.half == .left, court.time - start < 6 {
            _ = court.run(seconds: 1.0 / 30, players: []) { _, _ in nil }
        }
        return court.time - start
    }
    let middle = timeToSwitch(exitAt: -20 * degree)
    let baseline = timeToSwitch(exitAt: 18 * degree)
    try expectTrue(middle < 1.0)
    try expectTrue(baseline > 1.3 && baseline < 4.0)
}

/// 14 Dec 2026 (Danil): a tapped court corner snaps to the painted corner nearby, whatever its colour.
func checkCourtCornerSnapper() async throws {
    let size = 96
    func patch(_ paint: (Int, Int) -> (UInt8, UInt8, UInt8)?) -> [UInt8] {
        var rgb = [UInt8](repeating: 0, count: size * size * 3)
        for y in 0..<size {
            for x in 0..<size {
                // Parquet: orange boards with darker seams every 9 px and some grain.
                let seam = (x + 2 * y) % 9 == 0
                let grain = UInt8((x * 7 + y * 13) % 11)
                var c: (UInt8, UInt8, UInt8) = seam ? (140, 100, 50) : (200 - grain, 150 - grain, 80)
                if let p = paint(x, y) { c = p }
                rgb[3 * (y * size + x)] = c.0; rgb[3 * (y * size + x) + 1] = c.1; rgb[3 * (y * size + x) + 2] = c.2
            }
        }
        return rgb
    }
    // Corner of a red court at (52, 40): baseline going right at a slant, sideline going down-left.
    let corner = (52.0, 40.0)
    func onLine(_ x: Int, _ y: Int, dx: Double, dy: Double, half: Double) -> Bool {
        let px = Double(x) - corner.0, py = Double(y) - corner.1
        let along = px * dx + py * dy
        let across = abs(-px * dy + py * dx)
        return along >= -half && across <= half
    }
    let red: (UInt8, UInt8, UInt8) = (200, 50, 55)
    let l1 = (cos(0.25), sin(0.25)), l2 = (cos(2.2), sin(2.2))
    let cornerPatch = patch { x, y in
        onLine(x, y, dx: l1.0, dy: l1.1, half: 3) || onLine(x, y, dx: l2.0, dy: l2.1, half: 3) ? red : nil
    }
    let snapper = CourtCornerSnapper()
    let found = snapper.snap(rgb: cornerPatch, width: size, height: size, tapX: 40, tapY: 58)
    try expectTrue(found != nil)
    guard let r = found else { return }
    try expectTrue(abs(r.x - corner.0) < 3 && abs(r.y - corner.1) < 3)
    // Blue corner works the same.
    let bluePatch = patch { x, y in
        onLine(x, y, dx: l1.0, dy: l1.1, half: 4) || onLine(x, y, dx: l2.0, dy: l2.1, half: 4) ? (40, 110, 220) : nil
    }
    try expectTrue(snapper.snap(rgb: bluePatch, width: size, height: size, tapX: 60, tapY: 30) != nil)
    // One line only, or bare parquet: the tap is kept.
    let single = patch { x, y in onLine(x, y, dx: l1.0, dy: l1.1, half: 3) || onLine(x, y, dx: -l1.0, dy: -l1.1, half: 3) ? red : nil }
    try expectTrue(snapper.snap(rgb: single, width: size, height: size, tapX: 48, tapY: 48) == nil)
    try expectTrue(snapper.snap(rgb: patch { _, _ in nil }, width: size, height: size, tapX: 48, tapY: 48) == nil)
}

/// 16 Dec 2026 training, 3:25: the ball by the left wall, then another ball 0.25-0.45 s later much
/// nearer the centre: one jump is no pass. A real pass is seen in flight over several frames.
func checkBasketballFastPassNeedsFlight() async throws {
    var court = Court()
    _ = court.run(seconds: 2) { _, _ in 40 * degree }
    _ = court.run(seconds: 0.2) { _, _ in nil }   // 0.23 s between the two sightings: 2.5 rad/s
    _ = court.run(seconds: 1) { _, _ in 7 * degree }
    try expectEqual(court.policy.half, .left)
    // The same jump seen in flight (3 sightings 1/30 s apart, then lost) is a pass.
    var c2 = Court()
    _ = c2.run(seconds: 2) { _, _ in 28 * degree }
    var ballAt = 28 * degree
    _ = c2.run(seconds: 0.1) { _, _ in ballAt -= 3 * degree; return ballAt }
    _ = c2.run(seconds: 0.5) { _, _ in nil }
    try expectEqual(c2.policy.half, .right)
}

/// 16 Dec 2026 training, 3:26: after a false switch to the empty right half, two people standing by
/// the wall there (new, so not yet "still") must not keep the camera there.
func checkBasketballStandersDoNotHoldHalf() async throws {
    func run(movers: [Double]) -> (Court, Double?) {
        var court = Court()
        let leftPlayers = [40, 35, 30, 25, 20].map { $0 * degree }
        for _ in 0..<90 {
            court.time += 1.0 / 30
            let out = court.policy.update(camera: court.camera, fieldOfView: court.fov, leftHoop: court.left, rightHoop: court.right,
                                          ball: (30 * degree, court.time), players: leftPlayers, movers: leftPlayers, now: court.time)
            court.camera += out.rate / 30
        }
        // False switch: the ball darts to the midcourt edge and is lost.
        var ballAt = 30 * degree
        for _ in 0..<15 {
            court.time += 1.0 / 30; ballAt -= 2 * degree
            let b: (Double, Double)? = ballAt > court.camera - 27 * degree ? (ballAt, court.time) : nil
            let out = court.policy.update(camera: court.camera, fieldOfView: court.fov, leftHoop: court.left, rightHoop: court.right,
                                          ball: b, players: leftPlayers, movers: leftPlayers, now: court.time)
            court.camera += out.rate / 30
        }
        let standers = [-42, -46].map { $0 * degree }
        var back: Double?
        let start = court.time
        for _ in 0..<(12 * 30) {
            court.time += 1.0 / 30
            let visible = standers.filter { abs($0 - court.camera) < court.fov / 2 }
            let out = court.policy.update(camera: court.camera, fieldOfView: court.fov, leftHoop: court.left, rightHoop: court.right,
                                          ball: nil, players: visible, movers: movers.filter { abs($0 - court.camera) < court.fov / 2 },
                                          now: court.time)
            court.camera += out.rate / 30
            if back == nil, court.policy.half == .left, court.time - start > 0.5 { back = court.time - start }
        }
        return (court, back)
    }
    let (_, standing) = run(movers: [])
    try expectTrue(standing != nil && standing! < 6.5)
    // Two people running there: that is play, the camera stays.
    let (moving, back) = run(movers: [-42, -46].map { $0 * degree })
    try expectEqual(back, nil)
    try expectEqual(moving.policy.half, .right)
}

/// 16 Dec 2026 training, 2:31: the dribbled ball (34-42 px) passed in front of spare balls by the far
/// wall (13-17 px) in the same direction; the track must not jump onto them.
func checkBasketballSelectorKeepsSize() async throws {
    var selector = BasketballBallSelector()
    typealias C = BasketballBallSelector.Candidate
    var t = 0.0, chosen: Int?
    for i in 0..<10 {
        t += 1.0 / 30
        chosen = selector.update([C(direction: dir(10 - Double(i) * 0.3), confidence: 0.8, size: 0.02)], players: nil, time: t)
    }
    try expectEqual(chosen, 0)
    // The real ball is missed for a few frames; a small far ball sits right where it was.
    for _ in 0..<4 {
        t += 1.0 / 30
        try expectEqual(selector.update([C(direction: dir(7.2, -4.5), confidence: 0.7, size: 0.007)], players: nil, time: t), nil)
    }
    // The real ball shows up again further on: it is the ball, not the small one.
    t += 1.0 / 30
    chosen = selector.update([C(direction: dir(7.2, -4.5), confidence: 0.7, size: 0.007),
                              C(direction: dir(5.5), confidence: 0.5, size: 0.024)], players: nil, time: t)
    try expectEqual(chosen, 1)
}

/// New people: a runner is confirmed moving within a second, a person standing is not.
func checkStillPeopleConfirmedMoving() async throws {
    var filter = StillPeopleFilter()
    let k = 0.7
    var t = 0.0
    for i in 0..<8 {   // 0.8 s at 10 Hz
        t += 0.1
        _ = filter.update([HybridVector(5, 12), HybridVector(-3 + Double(i) * 0.4 * k, 6)], time: t, unitsPerMetre: k)
    }
    try expectEqual(filter.confirmedMoving, [false, true])
}
