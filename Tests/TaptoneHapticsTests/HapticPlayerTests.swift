import Foundation
import os
import TaptoneCore
import TaptoneHaptics
import Testing

@Suite struct HapticPlayerTests {
    private static let ms: UInt64 = 1_000_000

    @Test func playsEachCueWhenItsAudioIsHeardAndGoesQuietAfter() async throws {
        let clock = VirtualClock(startNs: 1_000 * Self.ms, running: false)
        let motor = FakeMotor(clock: clock)
        let latency = 150 * Self.ms
        let player = HapticPlayer(output: motor, latencyNs: latency, intensity: .medium,
                                  clock: clock.now, sleep: clock.sleep, onFailure: {})
        // Audio captured from 900 ms to 1,100 ms; heard from 1,050 ms to 1,250 ms.
        for step: UInt64 in 0...40 {
            player.append(HapticCue(timeNs: (900 + step * 5) * Self.ms, body: 0.6, pitchHz: 55,
                                    onset: step == 20 ? 1 : nil))
        }
        clock.run()
        // The last cue is heard at 1,250 ms and spent 50 ms later; then the player rests without polling,
        // so the virtual clock, which only moves when the player sleeps, stops there.
        try await motor.waitUntilClock(passes: 1_300 * Self.ms)
        #expect(player.stop())

        let played = motor.played
        let first = try #require(played.first)
        #expect((1_048 * Self.ms...1_056 * Self.ms).contains(first.time))
        let kick = try #require(played.first { $0.segment.isKick })
        #expect((1_148 * Self.ms...1_156 * Self.ms).contains(kick.time))
        let last = try #require(played.last)
        #expect(last.time < 1_250 * Self.ms + HapticTimeline.maximumCueAgeNs + 150 * Self.ms)
        // Back to back, never overlapping.
        for (previous, next) in zip(played, played.dropFirst()) {
            #expect(next.time >= previous.time + previous.segment.durationNs)
        }
        let reading = player.takeReading()
        #expect(reading.kicks == 1)
        // A motor that takes everything keeps the pace of the segments themselves.
        #expect(reading.paceNs == 0)
        #expect(reading.refusals == 0)
        #expect(motor.closed)
    }

    /// A press has the motor to itself: from the end of the segment then playing, nothing is sent while
    /// room is made, a kick in flight is let go rather than finished afterwards, and the bass comes back
    /// softly. Room is made from inside the motor, 20 ms into a kick, so the moment is exact.
    @Test func makesRoomAndComesBackSoftly() async throws {
        let clock = VirtualClock(startNs: 1_000 * Self.ms, running: false)
        let motor = FakeMotor(clock: clock)
        let player = HapticPlayer(output: motor, latencyNs: 0, intensity: .medium,
                                  clock: clock.now, sleep: clock.sleep, onFailure: {})
        for step: UInt64 in 0...100 {
            player.append(HapticCue(timeNs: (1_000 + step * 5) * Self.ms, body: 0.8, pitchHz: 55,
                                    onset: step == 40 ? 1 : nil))
        }
        // The kick starts at 1,200 ms and would run for 150 ms.
        motor.onPlay = { time in
            guard time >= 1_220 * Self.ms else { return false }
            player.makeRoom(forNs: 60 * Self.ms)
            return true
        }
        clock.run()
        try await motor.waitUntilClock(passes: 1_500 * Self.ms)
        #expect(player.stop())

        let played = motor.played
        let pressed = try #require(motor.firedAt)
        let before = played.filter { $0.time <= pressed }
        let fullBass = try #require(before.filter { !$0.segment.isKick }.map(\.segment.level).max())
        #expect(before.contains { $0.segment.isKick })
        // The segment sent as room was asked for can't be recalled; nothing follows it for 60 ms.
        #expect(!played.contains { $0.time > pressed && $0.time < pressed + 60 * Self.ms })
        let after = played.filter { $0.time >= pressed + 60 * Self.ms }
        let first = try #require(after.first)
        #expect(first.time < pressed + 75 * Self.ms)
        #expect(!after.contains { $0.segment.isKick }, "The kick in flight isn't finished after the silence")
        #expect(first.segment.level < fullBass * 0.6)
        #expect(after.map(\.segment.level).max() ?? 0 >= fullBass * 0.95, "The bass comes all the way back")
        #expect(player.takeReading().kicks == 1)
    }

    /// An ordinary click: a press, and its release a tenth of a second later. Each gets its full room.
    @Test func aPressAndItsReleaseEachGetRoom() async throws {
        let clock = VirtualClock(startNs: 1_000 * Self.ms, running: false)
        let motor = FakeMotor(clock: clock)
        let player = HapticPlayer(output: motor, latencyNs: 0, intensity: .medium,
                                  clock: clock.now, sleep: clock.sleep, onFailure: {})
        for step: UInt64 in 0...120 { player.append(HapticCue(timeNs: (1_000 + step * 5) * Self.ms, body: 0.8, pitchHz: 55)) }
        let pending = OSAllocatedUnfairLock<[UInt64]>(initialState: [1_200 * Self.ms, 1_300 * Self.ms])
        let made = OSAllocatedUnfairLock<[UInt64]>(initialState: [])
        clock.onAdvance = { time in
            guard pending.withLock({ times in times.first.map { time >= $0 } == true ? { times.removeFirst(); return true }() : false }) else { return }
            made.withLock { $0.append(time) }
            player.makeRoom(forNs: 60 * Self.ms)
        }
        clock.run()
        try await motor.waitUntilClock(passes: 1_600 * Self.ms)
        #expect(player.stop())
        let presses = made.withLock { $0 }
        #expect(presses.count == 2)
        let times = motor.played.map(\.time)
        for press in presses {
            // One segment may already be on its way as room is asked for; after it, silence to the end.
            #expect(!times.contains { $0 > press + 12 * Self.ms && $0 < press + 58 * Self.ms }, "room from \(press / Self.ms) ms")
        }
        if presses.count == 2 {
            #expect(times.contains { $0 > presses[0] + 60 * Self.ms && $0 < presses[1] }, "The bass plays between press and release")
        }
    }

    /// However fast presses come, silence is bounded, and the bass plays between stretches of it.
    @Test func rapidPressesCannotMuteTheBass() async throws {
        let clock = VirtualClock(startNs: 1_000 * Self.ms, running: false)
        let motor = FakeMotor(clock: clock)
        let player = HapticPlayer(output: motor, latencyNs: 0, intensity: .medium,
                                  clock: clock.now, sleep: clock.sleep, onFailure: {})
        for step: UInt64 in 0...200 { player.append(HapticCue(timeNs: (1_000 + step * 5) * Self.ms, body: 0.8, pitchHz: 55)) }
        // A press every 20 ms of virtual time, made as the clock moves, so none is missed.
        let lastPress = OSAllocatedUnfairLock<UInt64>(initialState: 0)
        let presses = OSAllocatedUnfairLock(initialState: 0)
        clock.onAdvance = { time in
            guard lastPress.withLock({ last in time >= last + 20 * Self.ms ? { last = time; return true }() : false }) else { return }
            presses.withLock { $0 += 1 }
            player.makeRoom(forNs: 60 * Self.ms)
        }
        clock.run()
        try await motor.waitUntilClock(passes: 2_000 * Self.ms)
        #expect(player.stop())
        #expect(presses.withLock { $0 } >= 40)
        let times = motor.played.map(\.time).filter { $0 > 1_100 * Self.ms && $0 < 1_950 * Self.ms }
        #expect(times.count > 20, "\(times.count) segments in 850 ms of constant pressing")
        let longestGap = zip(times, times.dropFirst()).map { $1 - $0 }.max() ?? 0
        #expect(longestGap <= HapticPlayer.maximumQuietNs + 40 * Self.ms, "\(longestGap / Self.ms) ms without a segment")
    }

    /// With nothing to play, the thread waits instead of waking 100 times a second, and a kick still
    /// plays at once.
    @Test func restsWithoutPollingAndWakesForAKick() async throws {
        let clock = VirtualClock(startNs: 1_000 * Self.ms, running: true)
        let motor = FakeMotor(clock: clock)
        let player = HapticPlayer(output: motor, latencyNs: 0, intensity: .medium,
                                  clock: clock.now, sleep: clock.sleep, onFailure: {})
        try await Task.sleep(for: .milliseconds(100))
        // Polling would have slept, and so moved the clock, about ten times by now.
        #expect(clock.now() < 1_020 * Self.ms)
        #expect(motor.played.isEmpty)
        player.kick()
        for _ in 0..<500 where !motor.played.contains(where: { $0.segment.isKick }) {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(motor.played.contains { $0.segment.isKick })
        #expect(player.stop())
        #expect(motor.closed)
    }

    /// A Magic Trackpad takes a segment about every 22 ms and refuses what comes sooner. The player finds
    /// that pace within a moment, then nothing more is refused, and longer segments keep the bass whole.
    @Test func learnsThePaceOfASlowMotor() async throws {
        let clock = VirtualClock(startNs: 1_000 * Self.ms, running: false)
        let motor = FakeMotor(clock: clock)
        motor.takesOneEvery(22 * Self.ms)
        let failed = OSAllocatedUnfairLock(initialState: false)
        let player = HapticPlayer(output: motor, latencyNs: 0, intensity: .medium,
                                  clock: clock.now, sleep: clock.sleep, onFailure: { failed.withLock { $0 = true } })
        for step: UInt64 in 0...500 { player.append(HapticCue(timeNs: (1_000 + step * 5) * Self.ms, body: 0.8, pitchHz: 55)) }
        clock.run()
        try await motor.waitUntilClock(passes: 3_400 * Self.ms)
        let reading = player.takeReading()
        #expect(player.stop())
        #expect(!failed.withLock { $0 })

        let settled = motor.played.filter { $0.time >= 2_000 * Self.ms && $0.time < 3_400 * Self.ms }
        let taken = motor.accepted.filter { $0 >= 2_000 * Self.ms && $0 < 3_400 * Self.ms }
        #expect(settled.count == taken.count, "\(settled.count - taken.count) refused after settling")
        #expect((18 * Self.ms...34 * Self.ms).contains(reading.paceNs), "pace \(reading.paceNs / Self.ms) ms")
        #expect(reading.refusals < 60, "\(reading.refusals) refused while finding the pace")
        // The segments reach from one to the next: the bass isn't a third of what it was.
        let covered = settled.map(\.segment.durationNs).reduce(0, +)
        #expect(covered >= 1_400 * Self.ms * 85 / 100, "\(covered / Self.ms) ms of bass in 1,400 ms")
        #expect(settled.allSatisfy { $0.segment.durationNs <= 40 * Self.ms })
    }

    /// Now and then a motor refuses one segment for no reason that lasts. That isn't its pace: a long
    /// session mustn't slow down a little with each one.
    @Test func aStrayRefusalDoesNotSlowThePace() async throws {
        let clock = VirtualClock(startNs: 1_000 * Self.ms, running: false)
        let motor = FakeMotor(clock: clock)
        // One refusal every three seconds: on the hardware, strays came minutes apart.
        let strays = OSAllocatedUnfairLock<UInt64>(initialState: 1_500 * Self.ms)
        motor.refusing = { time in
            strays.withLock { next in
                guard time >= next else { return false }
                next += 3_000 * Self.ms
                return true
            }
        }
        let player = HapticPlayer(output: motor, latencyNs: 0, intensity: .medium, paceNs: 24 * Self.ms,
                                  clock: clock.now, sleep: clock.sleep, onFailure: {})
        // Bass for the first moments, then more as the clock moves: nine seconds wouldn't fit the timeline.
        for step: UInt64 in 0...20 { player.append(HapticCue(timeNs: (1_000 + step * 5) * Self.ms, body: 0.8, pitchHz: 55)) }
        clock.onAdvance = { time in
            player.append(HapticCue(timeNs: time + 100 * Self.ms, body: 0.8, pitchHz: 55))
            player.append(HapticCue(timeNs: time + 125 * Self.ms, body: 0.8, pitchHz: 55))
        }
        clock.run()
        try await motor.waitUntilClock(passes: 22_400 * Self.ms)
        let reading = player.takeReading()
        #expect(player.stop())
        #expect(reading.refusals >= 6, "\(reading.refusals) strays")
        #expect(reading.paceNs == 24 * Self.ms, "pace \(Double(reading.paceNs) / 1e6) ms")
    }

    /// A click the player wasn't told about, or told about late, is a run of refusals with nothing taken
    /// between them. That says nothing about the motor's pace, on a trackpad that takes every segment.
    @Test func aRunOfRefusalsAloneDoesNotSlowThePace() async throws {
        let clock = VirtualClock(startNs: 1_000 * Self.ms, running: false)
        let motor = FakeMotor(clock: clock)
        motor.refusing = { time in time >= 1_300 * Self.ms && time < 1_420 * Self.ms }
        let failed = OSAllocatedUnfairLock(initialState: false)
        let player = HapticPlayer(output: motor, latencyNs: 0, intensity: .medium,
                                  clock: clock.now, sleep: clock.sleep, onFailure: { failed.withLock { $0 = true } })
        for step: UInt64 in 0...200 { player.append(HapticCue(timeNs: (1_000 + step * 5) * Self.ms, body: 0.8, pitchHz: 55)) }
        clock.run()
        try await motor.waitUntilClock(passes: 1_900 * Self.ms)
        let reading = player.takeReading()
        #expect(player.stop())
        #expect(reading.refusals > 3, "\(reading.refusals) refused")
        #expect(reading.paceNs == 0)
        #expect(!reading.failed && !failed.withLock { $0 })
        #expect(motor.accepted.contains { $0 > 1_450 * Self.ms })
    }

    /// The built-in trackpad takes segments as fast as they come. A click the player isn't told about, such
    /// as one in Taptone's own menu, shows as refusals at the press and again at the release, with segments
    /// taken between: the very pattern of a slow motor. On a motor that doesn't learn, the pace stays put.
    @Test(arguments: [false, true])
    func clicksNeverSlowAMotorThatDoesNotLearn(learns: Bool) async throws {
        let clock = VirtualClock(startNs: 1_000 * Self.ms, running: false)
        let motor = FakeMotor(clock: clock)
        // A click every 700 ms: 14 ms refused at the press, 14 ms at the release 120 ms later.
        motor.refusing = { time in
            guard time >= 1_200 * Self.ms else { return false }
            let since = (time - 1_200 * Self.ms) % (700 * Self.ms)
            return since < 14 * Self.ms || (since >= 120 * Self.ms && since < 134 * Self.ms)
        }
        let player = HapticPlayer(output: motor, latencyNs: 0, intensity: .medium, learnsPace: learns,
                                  clock: clock.now, sleep: clock.sleep, onFailure: {})
        for step: UInt64 in 0...20 { player.append(HapticCue(timeNs: (1_000 + step * 5) * Self.ms, body: 0.8, pitchHz: 55)) }
        clock.onAdvance = { time in
            player.append(HapticCue(timeNs: time + 100 * Self.ms, body: 0.8, pitchHz: 55))
            player.append(HapticCue(timeNs: time + 125 * Self.ms, body: 0.8, pitchHz: 55))
        }
        clock.run()
        try await motor.waitUntilClock(passes: 8_000 * Self.ms)
        let reading = player.takeReading()
        #expect(player.stop())
        #expect(reading.refusals > 10)
        #expect(!reading.failed)
        // Learning, it would have slowed, which is why the built-in trackpad's player doesn't.
        #expect(learns ? reading.paceNs > 0 : reading.paceNs == 0, "pace \(Double(reading.paceNs) / 1e6) ms")
    }

    /// A trackpad that has played before starts at the pace it was found to need: nothing is refused.
    @Test func startsAtAPaceItWasGiven() async throws {
        let clock = VirtualClock(startNs: 1_000 * Self.ms, running: false)
        let motor = FakeMotor(clock: clock)
        motor.takesOneEvery(22 * Self.ms)
        let player = HapticPlayer(output: motor, latencyNs: 0, intensity: .medium, paceNs: 24 * Self.ms,
                                  clock: clock.now, sleep: clock.sleep, onFailure: {})
        for step: UInt64 in 0...200 { player.append(HapticCue(timeNs: (1_000 + step * 5) * Self.ms, body: 0.8, pitchHz: 55)) }
        clock.run()
        try await motor.waitUntilClock(passes: 1_900 * Self.ms)
        let reading = player.takeReading()
        #expect(player.stop())
        #expect(reading.refusals == 0)
        #expect(reading.paceNs == 24 * Self.ms)
        #expect(motor.played.count > 25)
    }

    /// A motor that refuses everything for a second has stopped: the player fails closed.
    @Test func failsClosedWhenTheMotorKeepsRefusing() async throws {
        let clock = VirtualClock(startNs: 1_000 * Self.ms)
        let motor = FakeMotor(clock: clock, accepts: false)
        let failed = OSAllocatedUnfairLock(initialState: false)
        let player = HapticPlayer(output: motor, latencyNs: 0, intensity: .light,
                                  clock: clock.now, sleep: clock.sleep, onFailure: { failed.withLock { $0 = true } })
        for step: UInt64 in 0...400 { player.append(HapticCue(timeNs: (1_000 + step * 5) * Self.ms, body: 0.8, pitchHz: 55)) }
        for _ in 0..<400 where !motor.closed { try await Task.sleep(for: .milliseconds(5)) }
        #expect(motor.closed)
        #expect(failed.withLock { $0 })
        let attempts = motor.played.map(\.time)
        #expect((20...200).contains(attempts.count), "It keeps trying for the second, without hammering: \(attempts.count) attempts")
        #expect((attempts.last ?? 0) - (attempts.first ?? 0) >= 1_000 * Self.ms)
        let reading = player.takeReading()
        #expect(reading.refusals == attempts.count)
        #expect(reading.failed)
        // Nothing was ever taken, so nothing was learned about the pace.
        #expect(reading.paceNs == 0)
        #expect(player.stop())
    }

    /// The trackpad's click takes the motor, and the driver refuses Taptone meanwhile: for the length of
    /// a click, or for as long as the button is held. Neither is a failure; the bass carries on after.
    @Test(arguments: [false, true])
    func aClickRefusingSegmentsIsNotAFailure(heldLong: Bool) async throws {
        let clock = VirtualClock(startNs: 1_000 * Self.ms, running: false)
        let motor = FakeMotor(clock: clock)
        let failed = OSAllocatedUnfairLock(initialState: false)
        let player = HapticPlayer(output: motor, latencyNs: 0, intensity: .medium,
                                  clock: clock.now, sleep: clock.sleep, onFailure: { failed.withLock { $0 = true } })
        let end: UInt64 = heldLong ? 5_000 : 2_000
        for step: UInt64 in 0...(end - 1_000) / 5 { player.append(HapticCue(timeNs: (1_000 + step * 5) * Self.ms, body: 0.8, pitchHz: 55)) }
        // Pressed at 1,200 ms; let go 150 ms later, or held for three seconds, as in a drag.
        let release: UInt64 = (heldLong ? 4_200 : 1_350) * Self.ms
        motor.refusing = { time in time >= 1_200 * Self.ms && time < release + 40 * Self.ms }
        let events = OSAllocatedUnfairLock<[(time: UInt64, down: Bool)]>(initialState: [(1_200 * Self.ms, true), (release, false)])
        clock.onAdvance = { time in
            guard let down = events.withLock({ list -> Bool? in
                guard let next = list.first, time >= next.time else { return nil }
                list.removeFirst()
                return next.down
            }) else { return }
            player.notePress(down: down)
        }
        clock.run()
        try await motor.waitUntilClock(passes: (end - 100) * Self.ms)
        #expect(!failed.withLock { $0 })
        #expect(!motor.closed)
        #expect(player.takeReading().refusals > 0)
        #expect(motor.accepted.contains { $0 > release + 100 * Self.ms }, "The bass plays on after the click")
        #expect(player.stop())
    }

    @Test func stopClosesTheMotorOnceAndPlaysNothingAfter() {
        let clock = VirtualClock(startNs: 0)
        let motor = FakeMotor(clock: clock)
        let player = HapticPlayer(output: motor, latencyNs: 0, intensity: .medium,
                                  clock: clock.now, sleep: clock.sleep, onFailure: {})
        #expect(player.stop())
        #expect(player.stop())
        let played = motor.played.count
        player.kick()
        player.append(HapticCue(timeNs: 0, body: 1))
        usleep(20_000)
        #expect(motor.closed)
        #expect(motor.played.count == played)
    }
}

/// Virtual host time that advances only when the player sleeps, and only once running.
private final class VirtualClock: Sendable {
    private let state: OSAllocatedUnfairLock<(time: UInt64, running: Bool)>

    init(startNs: UInt64, running: Bool = true) { state = OSAllocatedUnfairLock(initialState: (startNs, running)) }

    func run() { state.withLock { $0.running = true } }

    /// Called on the player's thread each time the clock moves, with the new time.
    var onAdvance: (@Sendable (UInt64) -> Void)? {
        get { advance.withLock { $0 } }
        set { advance.withLock { $0 = newValue } }
    }
    private let advance = OSAllocatedUnfairLock<(@Sendable (UInt64) -> Void)?>(initialState: nil)

    var now: HapticPlayer.Clock { { [state] in state.withLock { $0.time } } }

    var sleep: HapticPlayer.Sleep {
        { [state, advance] deadline in
            while !state.withLock({ $0.running }) { usleep(100) }
            let time = state.withLock { state in
                state.time = max(state.time, deadline)
                return state.time
            }
            advance.withLock { $0 }?(time)
            usleep(20) // Keep the virtual loop from monopolizing a core.
        }
    }
}

private final class FakeMotor: HapticOutput, @unchecked Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (played: [(time: UInt64, segment: HapticSegment)](), closed: false))
    private let clock: VirtualClock
    private let accepts: Bool
    /// Called with the time of each segment until it returns true: a way to act at an exact moment.
    private let hook = OSAllocatedUnfairLock<(action: (@Sendable (UInt64) -> Bool)?, firedAt: UInt64?)>(initialState: (nil, nil))

    var onPlay: (@Sendable (UInt64) -> Bool)? {
        get { hook.withLock { $0.action } }
        set { hook.withLock { $0.action = newValue } }
    }
    var firedAt: UInt64? { hook.withLock { $0.firedAt } }

    /// Says, by time, whether the driver turns a segment away, as it does while the trackpad clicks.
    var refusing: (@Sendable (UInt64) -> Bool)? {
        get { refusal.withLock { $0.rule } }
        set { refusal.withLock { $0.rule = newValue } }
    }
    /// Takes a segment only when `interval` has passed since the last one it took, as a Magic Trackpad does.
    func takesOneEvery(_ interval: UInt64) {
        let last = OSAllocatedUnfairLock<UInt64?>(initialState: nil)
        refusing = { time in
            last.withLock { last in
                if let taken = last, time < taken + interval { return true }
                last = time
                return false
            }
        }
    }

    /// When each accepted segment was played.
    var accepted: [UInt64] { refusal.withLock { $0.accepted } }
    private let refusal = OSAllocatedUnfairLock<(rule: (@Sendable (UInt64) -> Bool)?, accepted: [UInt64])>(initialState: (nil, []))

    init(clock: VirtualClock, accepts: Bool = true) {
        self.clock = clock
        self.accepts = accepts
    }

    var played: [(time: UInt64, segment: HapticSegment)] { state.withLock { $0.played } }
    var closed: Bool { state.withLock { $0.closed } }

    func play(_ segment: HapticSegment) -> Bool {
        let now = clock.now()
        state.withLock { $0.played.append((now, segment)) }
        if let action = onPlay, action(now) { hook.withLock { $0 = (nil, now) } }
        let taken = accepts && !(refusing?(now) ?? false)
        if taken { refusal.withLock { $0.accepted.append(now) } }
        return taken
    }

    func close() -> Bool {
        state.withLock { $0.closed = true }
        return true
    }

    func waitUntilClock(passes deadline: UInt64) async throws {
        for _ in 0..<2_000 where clock.now() < deadline { try await Task.sleep(for: .milliseconds(1)) }
        #expect(clock.now() >= deadline)
    }
}
