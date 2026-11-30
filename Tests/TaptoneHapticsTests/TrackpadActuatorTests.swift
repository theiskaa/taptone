import Foundation
import TaptoneCore
import TaptoneHaptics
import Testing

/// Listing reads the system's device registry and opens nothing, so it runs everywhere.
@Suite struct TrackpadListingTests {
    @Test func listsTrackpadsBuiltInFirstEachOnce() {
        let trackpads = TrackpadActuator.trackpads()
        #expect(Set(trackpads.map(\.id)).count == trackpads.count)
        #expect(trackpads.filter(\.isBuiltIn).count <= 1)
        if let builtIn = trackpads.firstIndex(where: \.isBuiltIn) { #expect(builtIn == 0) }
        #expect(trackpads.filter(\.isBuiltIn).allSatisfy { $0.serial == nil && $0.name == Trackpad.builtInName })
        #expect(trackpads.allSatisfy { !$0.name.isEmpty })
        #expect(TrackpadActuator.trackpads() == trackpads)
    }
}

/// Drives the real motors: one Light kick on each trackpad. Opt in with TAPTONE_MOTOR_CHECK=1 on a Mac with
/// a Force Touch trackpad.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["TAPTONE_MOTOR_CHECK"] == "1"))
struct TrackpadActuatorTests {
    @Test func playsOneKickOnEachRealMotor() async throws {
        #expect(TrackpadActuator.isSupported)
        let trackpads = TrackpadActuator.trackpads()
        #expect(!trackpads.isEmpty)
        for trackpad in trackpads {
            let actuator = try #require(TrackpadActuator.open(trackpad), "\(trackpad.name) didn't open")
            let player = HapticPlayer(output: actuator, latencyNs: 0, intensity: .light, onFailure: {})
            player.kick()
            try await Task.sleep(for: .milliseconds(300))
            let reading = player.takeReading()
            #expect(player.stop())
            #expect(reading.kicks == 1, "\(trackpad.name)")
            #expect(reading.peakLevel > 0.3, "\(trackpad.name)")
        }
    }
}

/// Finds how fast each trackpad's motor takes segments: a light buzz of a few seconds on each, sending
/// segments of several lengths at several paces and counting the ones the driver turns away.
/// Opt in with TAPTONE_MOTOR_SWEEP=1, with Taptone itself quit so nothing else holds the motors.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["TAPTONE_MOTOR_SWEEP"] == "1"))
struct MotorPaceSweep {
    @Test func countsRefusalsByLengthAndPace() throws {
        let trials: [(lengthMs: Double, everyMs: Double)] = [
            (6, 6), (6, 7), (6, 8), (6, 10), (6, 12), (6, 16), (6, 20),
            (8, 8), (10, 10), (12, 12), (16, 16), (20, 20), (24, 24), (12, 14), (16, 18),
        ]
        for trackpad in TrackpadActuator.trackpads() {
            let motor = try #require(TrackpadActuator.open(trackpad), "\(trackpad.name) didn't open")
            print("SWEEP \(trackpad.name)")
            for trial in trials {
                var taken = 0
                var statuses: [Int32: Int] = [:]
                var pattern = ""
                var next = HostClock.nowNs()
                for _ in 0..<40 {
                    let segment = HapticSegment(frequencyHz: 170, durationNs: UInt64(trial.lengthMs * 1_000_000), level: 0.15, isKick: false)
                    if motor.play(segment) { taken += 1; pattern += "+" } else { statuses[motor.lastStatus, default: 0] += 1; pattern += "." }
                    next += UInt64(trial.everyMs * 1_000_000)
                    HostClock.sleep(untilNs: next)
                }
                let codes = statuses.map { "0x\(String(UInt32(bitPattern: $0.key), radix: 16))×\($0.value)" }.joined(separator: " ")
                print("SWEEP   \(trial.lengthMs) ms every \(trial.everyMs) ms: \(taken)/40 taken  \(pattern)  \(codes)")
                HostClock.sleep(untilNs: HostClock.nowNs() + 150_000_000)
            }
            #expect(motor.close())
        }
    }
}

/// Plays two and a half seconds of steady, light bass through the real player on each trackpad and reports
/// the pace it settles on and what the driver still refuses once it has. Opt in with TAPTONE_MOTOR_SWEEP=1,
/// with Taptone itself quit.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["TAPTONE_MOTOR_SWEEP"] == "1"))
struct MotorPaceCheck {
    @Test func settlesOnEachTrackpadsPace() async throws {
        for trackpad in TrackpadActuator.trackpads() {
            let motor = try #require(TrackpadActuator.open(trackpad), "\(trackpad.name) didn't open")
            let player = HapticPlayer(output: motor, latencyNs: 0, intensity: .light, onFailure: {})
            let start = HostClock.nowNs() + 50_000_000
            for step: UInt64 in 0..<500 {
                player.append(HapticCue(timeNs: start + step * 5_000_000, body: 0.6, pitchHz: 55, onset: step % 100 == 50 ? 0.6 : nil))
            }
            try await Task.sleep(for: .milliseconds(1_050))
            let early = player.reading()
            try await Task.sleep(for: .milliseconds(1_450))
            let late = player.reading()
            #expect(player.stop())
            print("PACE \(trackpad.name): settled on \(Double(late.paceNs) / 1e6) ms; refused \(early.refusals) in the first second, \(late.refusals - early.refusals) in the next 1.45 s; \(late.kicks) of 5 kicks")
            #expect(late.refusals - early.refusals <= 3, "\(trackpad.name) still refuses after settling")
            try await Task.sleep(for: .milliseconds(200))
        }
    }
}
