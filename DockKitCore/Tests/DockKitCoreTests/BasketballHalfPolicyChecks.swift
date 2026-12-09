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
    // Too few players: no switch back.
    _ = court.run(seconds: 3, players: [20 * degree, 25 * degree, 30 * degree]) { _, _ in nil }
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
