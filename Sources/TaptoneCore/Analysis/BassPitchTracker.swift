import Foundation

/// Causal bass pitch from the period between upward zero crossings of a low-passed signal.
/// Reports a pitch only once three consecutive periods agree, so kicks and noise read as "no pitch".
/// A note that sounds more of its second or third harmonic than of itself, as a bass guitar's low strings
/// do, crosses zero two or three times a cycle, unevenly; then the periods repeat in twos or threes, and
/// each group adds up to the note's own.
struct BassPitchTracker: Sendable {
    private let sampleRate: Double
    private var high: Biquad
    private var low: ButterworthLowPass
    private let powerStep: Double
    private let shortestPeriod: Double
    private let longestPeriod: Double
    private var power = 0.0
    private var previous = 0.0
    private var armed = false
    private var sinceCrossing = 0.0
    private var hasCrossing = false
    private var periods: [Double] = []
    /// Samples pushed so far.
    private(set) var frame = 0
    /// The last few periods (in samples), each with the frame its closing crossing landed on, newest last.
    /// Unlike `periods`, kept across a break, so an attack can be judged from the crossings after it began.
    private(set) var recent: [(frame: Int, period: Double)] = []

    init(sampleRate: Double) {
        self.sampleRate = sampleRate
        high = Biquad(rate: sampleRate, frequency: 35, q: 1 / sqrt(2), highPass: true)
        low = ButterworthLowPass(rate: sampleRate, frequency: 180)
        powerStep = 1 - exp(-1 / (sampleRate * 0.020))
        shortestPeriod = sampleRate / 320
        // Down to B0, the low string of a five-string bass.
        longestPeriod = sampleRate / 28
        periods.reserveCapacity(Self.periodCount)
        recent.reserveCapacity(Self.recentCount)
    }

    var hertz: Double? {
        guard periods.count >= 3 else { return nil }
        let sorted = periods.suffix(3).sorted()
        if (sorted[2] - sorted[0]) / sorted[1] <= Self.tolerance { return sampleRate / sorted[1] }
        // Crossings that repeat in groups of two or three: two whole groups, averaged.
        for group in 2...3 where periods.count >= 2 * group {
            let last = periods.suffix(2 * group)
            let earlier = last.prefix(group)
            let later = last.suffix(group)
            guard zip(earlier, later).allSatisfy({ abs($0 - $1) / max($0, $1) <= Self.tolerance }) else { continue }
            let period = last.reduce(0, +) / 2
            if period <= longestPeriod { return sampleRate / period }
        }
        return nil
    }

    /// How far periods may differ and still count as the same.
    private static let tolerance = 0.08
    /// Enough crossings for two groups of three.
    private static let periodCount = 6
    static let recentCount = 6

    mutating func push(_ sample: Double) {
        let value = low.push(high.push(sample))
        frame += 1
        power += powerStep * (value * value - power)
        sinceCrossing += 1
        defer { previous = value }
        let rms = sqrt(power)
        guard rms >= 0.002 else {
            clear()
            return
        }
        if sinceCrossing > longestPeriod * 1.2 { periods.removeAll(keepingCapacity: true) }
        if value < -0.3 * rms { armed = true }
        guard armed, previous < 0, value >= 0 else { return }
        armed = false
        // Interpolate the crossing inside this sample interval.
        let crossing = sinceCrossing - 1 + previous / (previous - value)
        sinceCrossing -= crossing
        if hasCrossing, (shortestPeriod...longestPeriod).contains(crossing) {
            if periods.count == Self.periodCount { periods.removeFirst() }
            periods.append(crossing)
            if recent.count == Self.recentCount { recent.removeFirst() }
            recent.append((frame, crossing))
        } else if hasCrossing {
            periods.removeAll(keepingCapacity: true)
        }
        hasCrossing = true
    }

    private mutating func clear() {
        armed = false
        hasCrossing = false
        periods.removeAll(keepingCapacity: true)
    }
}
