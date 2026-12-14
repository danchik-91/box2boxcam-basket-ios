import Foundation

/// Snaps a tapped court corner to the nearest real corner painted on the floor (14 Dec 2026, Danil:
/// gyms carry several markings in different colours, but the basketball lines nearly coincide with
/// his taps). Works on a small RGB patch around the tap: floor pixels are the patch's median colour,
/// line pixels differ from it whatever their colour; straight lines are found with a Hough
/// transform, and the corner is where two lines of the same colour cross at a clear angle. When no
/// such crossing is close to the tap, nothing is returned and the tap is kept.
public struct CourtCornerSnapper: Sendable {
    public struct Result: Sendable, Equatable {
        /// Corner position in patch pixels.
        public var x: Double
        public var y: Double
        /// Votes of the weaker of the two lines, in pixels of line length.
        public var support: Double
        public var angleDegrees: Double
    }

    struct Line { var theta: Double; var rho: Double; var votes: Double; var colour: (Double, Double, Double) }

    /// Paint score above which a pixel is paint, not floor: at least this, or
    /// `spreadFactor` times the patch's median distance (textured parquet).
    public var minimumContrast = 38.0
    public var spreadFactor = 3.0
    /// A line must cover this share of the patch radius.
    public var minimumLineShare = 0.4
    public var minimumAngleDegrees = 25.0
    /// Two lines of the same marking: colour distance below this.
    public var sameColour = 70.0
    /// Farthest a corner may be from the tap, as a share of the patch radius.
    public var maximumShift = 0.85
    public var maximumLines = 8
    /// Weight of a hue difference (chromaticity distance, 0...1) against a brightness gain (0...255).
    public var chromaScale = 400.0

    public init() {}

    /// - Parameters:
    ///   - rgb: patch pixels, row by row from the top, 3 bytes each.
    ///   - tapX, tapY: the tap in patch pixels (usually the patch centre).
    public func snap(rgb: [UInt8], width: Int, height: Int, tapX: Double, tapY: Double) -> Result? {
        guard width >= 16, height >= 16, rgb.count >= width * height * 3 else { return nil }
        let n = width * height
        // Floor colour: per-channel median.
        func median(_ c: Int) -> Double {
            var histogram = [Int](repeating: 0, count: 256)
            for i in 0..<n { histogram[Int(rgb[3 * i + c])] += 1 }
            var seen = 0
            for v in 0..<256 { seen += histogram[v]; if seen * 2 >= n { return Double(v) } }
            return 0
        }
        let floor = (median(0), median(1), median(2))
        var distance = [Double](repeating: 0, count: n)
        // Paint differs from the floor in hue (blue, red, yellow lines) or is brighter (white lines);
        // parquet seams and shadows are the same hue, only darker, and must not count.
        let floorSum = max(1, floor.0 + floor.1 + floor.2)
        let floorChroma = (floor.0 / floorSum, floor.1 / floorSum, floor.2 / floorSum)
        for i in 0..<n {
            let r = Double(rgb[3 * i]), g = Double(rgb[3 * i + 1]), b = Double(rgb[3 * i + 2])
            let sum = max(1, r + g + b)
            let cr = r / sum - floorChroma.0, cg = g / sum - floorChroma.1, cb = b / sum - floorChroma.2
            let hue = (cr * cr + cg * cg + cb * cb).squareRoot() * chromaScale
            let brighter = max(0, (sum - floorSum) / 3)
            distance[i] = sum < 60 ? 0 : hue + brighter
        }
        let typical = distance.sorted()[n / 2]
        let threshold = max(minimumContrast, spreadFactor * typical)
        var points: [(x: Double, y: Double, i: Int)] = []
        for y in 0..<height { for x in 0..<width where distance[y * width + x] > threshold { points.append((Double(x), Double(y), y * width + x)) } }
        let radius = Double(min(width, height)) / 2
        guard Double(points.count) >= minimumLineShare * radius * 2 else { return nil }
        // Paint covering most of the patch is not a line (a mat, a shadow, a player).
        guard points.count < n / 3 else { return nil }

        // Hough transform (theta 0..<180 in 2° steps, rho in 1 px bins), one line at a time: the
        // strongest line is fitted to its painted band, the band is removed, and the rest is voted again
        // (a thick line would otherwise give several lines at different angles).
        let thetas = stride(from: 0.0, to: 180.0, by: 2.0).map { $0 * Double.pi / 180 }
        let trig = thetas.map { (cos($0), sin($0)) }
        let maxRho = Int((Double(width * width + height * height)).squareRoot()) + 1
        let rhoCount = 2 * maxRho + 1
        let minimumVotes = minimumLineShare * radius
        var remaining = points
        var lines: [Line] = []
        var accumulator = [Double](repeating: 0, count: thetas.count * rhoCount)
        for _ in 0..<maximumLines {
            for k in accumulator.indices { accumulator[k] = 0 }
            for p in remaining {
                for (t, cs) in trig.enumerated() {
                    accumulator[t * rhoCount + Int((p.x * cs.0 + p.y * cs.1).rounded()) + maxRho] += 1
                }
            }
            guard let best = accumulator.indices.max(by: { accumulator[$0] < accumulator[$1] }),
                  accumulator[best] >= minimumVotes else { break }
            let t = best / rhoCount, r = best % rhoCount
            var theta = thetas[t], rho = Double(r - maxRho)
            // Fit to the painted band (lines are several pixels thick).
            for _ in 0..<2 {
                let c = cos(theta), sn = sin(theta)
                let band = remaining.filter { abs($0.x * c + $0.y * sn - rho) <= 6 }
                guard band.count >= 10 else { break }
                let mx = band.reduce(0) { $0 + $1.x } / Double(band.count), my = band.reduce(0) { $0 + $1.y } / Double(band.count)
                var sxx = 0.0, syy = 0.0, sxy = 0.0
                for q in band { sxx += (q.x - mx) * (q.x - mx); syy += (q.y - my) * (q.y - my); sxy += (q.x - mx) * (q.y - my) }
                var refined = 0.5 * atan2(2 * sxy, sxx - syy) + Double.pi / 2
                if refined >= Double.pi { refined -= Double.pi }
                if refined < 0 { refined += Double.pi }
                var delta = abs(refined - theta); if delta > Double.pi / 2 { delta = Double.pi - delta }
                guard delta < 6 * Double.pi / 180 else { break }
                theta = refined; rho = mx * cos(theta) + my * sin(theta)
            }
            let c = cos(theta), sn = sin(theta)
            // Half thickness: where most of the band's pixels lie.
            var offsets = remaining.compactMap { p -> Double? in let d = abs(p.x * c + p.y * sn - rho); return d <= 15 ? d : nil }
            offsets.sort()
            let half = offsets.isEmpty ? 2 : max(2, offsets[min(offsets.count - 1, Int(0.8 * Double(offsets.count)))])
            var sum = (0.0, 0.0, 0.0), count = 0.0
            for p in remaining where abs(p.x * c + p.y * sn - rho) <= half {
                sum.0 += Double(rgb[3 * p.i]); sum.1 += Double(rgb[3 * p.i + 1]); sum.2 += Double(rgb[3 * p.i + 2]); count += 1
            }
            // Its length (pixels along it), not its area, is the support.
            let support = count / max(1, 2 * half)
            if count > 0, support >= 0.5 * minimumVotes {
                lines.append(Line(theta: theta, rho: rho, votes: support, colour: (sum.0 / count, sum.1 / count, sum.2 / count)))
            }
            let before = remaining.count
            remaining.removeAll { abs($0.x * c + $0.y * sn - rho) <= half + 1.5 }
            if remaining.count == before { break }
        }
        // Crossings of two lines of the same colour at a clear angle, nearest to the tap.
        var bestResult: Result?
        var bestDistance = Double.infinity
        let maxShift = maximumShift * radius
        for a in 0..<lines.count {
            for b in (a + 1)..<lines.count {
                let l1 = lines[a], l2 = lines[b]
                var angle = abs(l1.theta - l2.theta) * 180 / Double.pi
                if angle > 90 { angle = 180 - angle }
                guard angle >= minimumAngleDegrees else { continue }
                let dc = ((l1.colour.0 - l2.colour.0) * (l1.colour.0 - l2.colour.0) + (l1.colour.1 - l2.colour.1) * (l1.colour.1 - l2.colour.1)
                          + (l1.colour.2 - l2.colour.2) * (l1.colour.2 - l2.colour.2)).squareRoot()
                guard dc <= sameColour else { continue }
                let c1 = cos(l1.theta), s1 = sin(l1.theta), c2 = cos(l2.theta), s2 = sin(l2.theta)
                let det = c1 * s2 - s1 * c2
                guard abs(det) > 1e-6 else { continue }
                let x = (l1.rho * s2 - l2.rho * s1) / det
                let y = (c1 * l2.rho - c2 * l1.rho) / det
                guard x >= 0, y >= 0, x < Double(width), y < Double(height) else { continue }
                // Two distinct paint lines, not two fits of one thick line: each has paint away from the other.
                guard ownPaint(of: l1, awayFrom: l2, points: points) >= 0.6 * minimumVotes,
                      ownPaint(of: l2, awayFrom: l1, points: points) >= 0.6 * minimumVotes else { continue }
                // Both lines must actually reach the crossing (an L, T or X, not two segments apart).
                guard paintNear(x: x, y: y, line: l1, points: points, trig: (c1, s1)),
                      paintNear(x: x, y: y, line: l2, points: points, trig: (c2, s2)) else { continue }
                let d = ((x - tapX) * (x - tapX) + (y - tapY) * (y - tapY)).squareRoot()
                guard d <= maxShift, d < bestDistance else { continue }
                bestDistance = d
                bestResult = Result(x: x, y: y, support: min(l1.votes, l2.votes), angleDegrees: angle)
            }
        }
        return bestResult
    }

    /// Paint pixels on `line` that are more than 8 px from `other`.
    private func ownPaint(of line: Line, awayFrom other: Line, points: [(x: Double, y: Double, i: Int)]) -> Double {
        let c = cos(line.theta), s = sin(line.theta), oc = cos(other.theta), os = sin(other.theta)
        var count = 0.0
        for p in points where abs(p.x * c + p.y * s - line.rho) <= 1.5 && abs(p.x * oc + p.y * os - other.rho) > 8 { count += 1 }
        return count
    }

    /// Paint on the line within 6 px of the crossing.
    private func paintNear(x: Double, y: Double, line: Line, points: [(x: Double, y: Double, i: Int)], trig: (Double, Double)) -> Bool {
        var count = 0
        for p in points where abs(p.x * trig.0 + p.y * trig.1 - line.rho) <= 1.5 {
            if (p.x - x) * (p.x - x) + (p.y - y) * (p.y - y) <= 36 { count += 1; if count >= 3 { return true } }
        }
        return false
    }
}
