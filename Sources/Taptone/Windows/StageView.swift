import SwiftUI
import TaptoneCore
import TaptoneHaptics

/// The left of the main window: the trackpad as it plays, drawn in a trackpad's proportions, with the status
/// above it and the bass note, the kicks and the last 12 seconds below.
struct StageView: View {
    let activity: ActivityModel
    let actions: MainView.Actions
    /// With more than one trackpad to play on, the drawing says which one it is.
    var namesTrackpad = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The last few kicks, so quick ones each get their ring.
    @State private var kicks: [UInt64] = []
    /// Clicks on the drawing, which ripple where they land.
    @State private var touches: [Touch] = []

    private struct Touch: Equatable {
        let at: CGPoint
        let time: Date
    }

    private static let corner: CGFloat = 22

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            header
            Group {
                if case .failed(let problem, let needsAccess) = activity.phase {
                    failure(problem, needsAccess: needsAccess)
                } else if activity.phase == .noTrackpad {
                    failure("Taptone plays on a Force Touch trackpad: the one built into a MacBook, or a Magic Trackpad 2 or later.",
                            needsAccess: false)
                } else {
                    pad
                }
            }
            .transition(.opacity.combined(with: .scale(scale: 0.98)))
            // Silence since listening began may be macOS withholding the audio: offer the way to allow it.
            if activity.needsAudioAccess, activity.phase.isLive { accessButtons }
            HistoryStrip(history: activity.history, now: HostClock.nowNs(), showsMotor: playsMotor)
                .frame(height: 26)
            footer
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.35), value: activity.phase)
        .onChange(of: lastKickNs) { _, kick in
            guard animates, let kick, kick != kicks.last else { return }
            kicks = Array((kicks + [kick]).suffix(4))
        }
        // Once it stops, nothing redraws the pad: don't leave a ring frozen on it.
        .onChange(of: animates) { _, playing in
            if !playing { kicks = [] }
        }
    }

    /// Only while something plays: waiting for audio draws a still line with a slow shimmer.
    private var animates: Bool {
        switch activity.phase {
        case .listening(true): !activity.outputMuted
        case .preview: true
        default: false
        }
    }

    private var waits: Bool { activity.phase == .listening(hasSound: false) || activity.phase == .starting }

    // MARK: Status

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            StatusLight(color: statusColor, pulses: animates && !reduceMotion, busy: activity.phase == .starting)
            VStack(alignment: .leading, spacing: 2) {
                Text(activity.title)
                    .font(.system(size: 20, weight: .semibold, design: .rounded))
                    .contentTransition(.opacity)
                Text(subtitle).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            Button(action: actions.toggleHaptics) {
                Image(systemName: button.symbol)
                    .font(.system(size: 15, weight: .bold))
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(RoundButtonStyle(prominent: !activity.phase.isLive && activity.phase != .preview))
            .help(button.label)
            .accessibilityLabel(button.label)
        }
    }

    private var button: (symbol: String, label: String) {
        switch activity.phase {
        case .preview: ("stop.fill", "Stop demo")
        case let phase where phase.isLive: ("pause.fill", "Pause haptics")
        default: ("play.fill", activity.isPaused ? "Resume haptics" : "Start listening")
        }
    }

    private var statusColor: Color {
        switch activity.phase {
        case .listening(true): Brand.tint
        case .listening(false), .preview: .secondary
        case .failed, .noTrackpad: .orange
        default: Color(nsColor: .tertiaryLabelColor)
        }
    }

    private var subtitle: String {
        let output = activity.device?.name ?? "No output"
        switch activity.phase {
        case .off where activity.isPaused: return activity.pauseEnd.map { "Haptics resume at \($0)" } ?? "Haptics are paused"
        case .off where activity.inCall: return "Listening resumes when the microphone is free"
        case .off: return "Press play to listen"
        case .starting: return "Connecting to \(output)"
        case .listening where activity.outputMuted: return "Turn the sound up, or turn off Follow volume"
        case .listening(true): return activity.usesMotor ? "Following the bass on \(output)" : "One tap per kick on \(output)"
        case .listening(false) where activity.hearsOnlySilence: return "If audio is playing, allow system audio access"
        case .listening(false): return "Play something on \(output)"
        case .preview: return "Generated kicks, nothing sent to the trackpad"
        case .failed(_, let needsAccess): return needsAccess ? "Allow system audio access to start" : "Press play to try again"
        case .noTrackpad: return "Connect a Magic Trackpad and listening starts"
        }
    }

    // MARK: The trackpad

    private var pad: some View {
        TimelineView(.animation(minimumInterval: animates ? 1.0 / 30 : 1.0 / 15, paused: isStill)) { timeline in
            let now = HostClock.nowNs()
            ZStack {
                surface
                Canvas { context, size in
                    draw(&context, size: size, now: now, date: timeline.date)
                }
            }
            // The whole pad gives a little under each kick, as a trackpad does under a press.
            .scaleEffect(1 - 0.014 * press(now: now))
        }
        .aspectRatio(1.62, contentMode: .fit)
        .overlay(alignment: .bottomLeading) {
            if namesTrackpad, let trackpad = activity.playingTrackpad {
                // Short enough to stay under the wave's quiet end.
                Text(trackpad.name).font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).frame(maxWidth: 170, alignment: .leading)
                    .padding(.horizontal, 14).padding(.bottom, 10)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: Self.corner, style: .continuous))
        .onTapGesture(coordinateSpace: .local) { point in touch(at: point) }
        .accessibilityElement()
        .accessibilityLabel(padDescription)
    }

    /// Nothing to redraw: no sound, no kick fading, no shimmer, no ripple.
    private var isStill: Bool {
        if reduceMotion { return true }
        return !animates && !waits && touches.isEmpty
    }

    private var surface: some View {
        let shape = RoundedRectangle(cornerRadius: Self.corner, style: .continuous)
        return shape
            .fill(LinearGradient(colors: [Color(nsColor: .controlBackgroundColor),
                                          Color(nsColor: .controlBackgroundColor).opacity(0.7)],
                                 startPoint: .top, endPoint: .bottom))
            .overlay(shape.strokeBorder(Color.primary.opacity(0.09), lineWidth: 1))
            .shadow(color: .black.opacity(0.10), radius: 16, y: 8)
    }

    private func draw(_ context: inout GraphicsContext, size: CGSize, now: UInt64, date: Date) {
        let rect = CGRect(origin: .zero, size: size)
        let center = CGPoint(x: rect.midX, y: rect.midY)
        context.clip(to: Path(roundedRect: rect, cornerRadius: Self.corner, style: .continuous))

        if !reduceMotion {
            // A kick lights the pad from the middle and sends a ring out; so does a click, from where it lands.
            let glow = press(now: now)
            if glow > 0.01 {
                let radius = size.height * 0.8
                let disc = Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
                context.fill(disc, with: .radialGradient(Gradient(colors: [Brand.tint.opacity(0.24 * glow), Brand.tint.opacity(0)]),
                                                         center: center, startRadius: 0, endRadius: radius))
            }
            for kick in kicks where animates && now >= kick {
                ring(&context, at: center, age: Double(now - kick) / 1e9, reach: size.width * 0.55, color: Brand.tint)
            }
            for touch in touches {
                ring(&context, at: touch.at, age: date.timeIntervalSince(touch.time), reach: size.width * 0.3, color: .secondary)
            }
        }

        let lane = rect.insetBy(dx: size.width * 0.1, dy: 0)
        let style = StrokeStyle(lineWidth: 2.8, lineCap: .round, lineJoin: .round)
        let level = displayLevel(now: now)
        guard level > 0.01 else {
            let line = SoundWave(amplitude: 0, cycles: 0).path(in: lane, steps: 1)
            let rest = Color(nsColor: .tertiaryLabelColor)
            guard waits, !reduceMotion else { return context.stroke(line, with: .color(rest), style: style) }
            // Waiting: a glint runs along the line every few seconds.
            let place = date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3.2) / 3.2
            let stops = [Gradient.Stop(color: rest, location: max(0, place - 0.14)),
                         Gradient.Stop(color: Brand.tint.opacity(0.9), location: place),
                         Gradient.Stop(color: rest, location: min(1, place + 0.14))]
            context.stroke(line, with: .linearGradient(Gradient(stops: stops), startPoint: CGPoint(x: lane.minX, y: 0),
                                                       endPoint: CGPoint(x: lane.maxX, y: 0)), style: style)
            return
        }
        // Reduce Motion keeps the wave still and drops the rings and the kick wobble.
        let kickAge = reduceMotion ? .infinity : lastKickNs.map { Double(now &- $0) / 1e9 } ?? .infinity
        let wobble = kickAge < 1 ? exp(-kickAge / 0.06) : 0
        let phase = reduceMotion ? 0 : date.timeIntervalSinceReferenceDate * 7
        let wave = SoundWave(amplitude: size.height * (0.05 + 0.3 * level), cycles: carrierHz / 40 + wobble * 2, phase: phase)
        context.stroke(SoundWave(amplitude: wave.amplitude * 0.5, cycles: wave.cycles, phase: phase - 0.9).path(in: lane),
                       with: .color(Brand.tint.opacity(0.28)), lineWidth: 1.3)
        let path = wave.path(in: lane)
        context.drawLayer { layer in
            layer.addFilter(.blur(radius: 7))
            layer.stroke(path, with: .color(Brand.tint.opacity(0.5)), lineWidth: 5)
        }
        context.stroke(path, with: .color(Brand.tint), style: style)
    }

    private func ring(_ context: inout GraphicsContext, at point: CGPoint, age: Double, reach: Double, color: Color) {
        guard age >= 0, age < 0.6 else { return }
        let radius = 14 + reach * (1 - exp(-age / 0.22))
        let circle = Path(ellipseIn: CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2))
        context.stroke(circle, with: .color(color.opacity(0.75 * (1 - age / 0.6))), lineWidth: 1.6)
    }

    /// 0...1: how hard the newest kick is pressing on the pad right now.
    private func press(now: UInt64) -> Double {
        guard !reduceMotion, animates, let kick = lastKickNs, now >= kick else { return 0 }
        return exp(-Double(now - kick) / 1e9 / 0.09)
    }

    private func touch(at point: CGPoint) {
        let touch = Touch(at: point, time: .now)
        touches.append(touch)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { touches.removeAll { $0 == touch } }
    }

    /// 0...1: the motor's level when it's playing. Without the motor, each kick swells and fades.
    private func displayLevel(now: UInt64) -> Double {
        guard animates else { return 0 }
        if playsMotor { return activity.live?.shownLevel ?? 0 }
        return activity.kickLevel(now: now)
    }

    private var playsMotor: Bool { activity.usesMotor && activity.phase != .preview }

    private var carrierHz: Double { activity.live?.carrierHz ?? HapticSynth.restingHz }

    private var lastKickNs: UInt64? {
        playsMotor ? activity.live?.lastKickNs : activity.history.lastKickNs
    }

    private var padDescription: String {
        let name = namesTrackpad ? activity.playingTrackpad?.name ?? "Trackpad" : "Trackpad"
        guard let live = activity.live, activity.phase == .listening(hasSound: true), activity.usesMotor else {
            return "\(name): \(activity.title)"
        }
        return "\(name) playing \(Int(live.carrierHz.rounded())) hertz at \(Int(live.shownLevel * 100)) percent"
    }

    // MARK: Note and kicks

    private var footer: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text(activity.note?.name ?? "—")
                    .font(.system(size: 30, weight: .semibold, design: .rounded))
                    .contentTransition(.numericText())
                    .animation(.snappy, value: activity.note?.name)
                Text(noteDetail).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Divider().frame(height: 44).padding(.horizontal, 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(activity.history.kickCount.formatted())
                    .font(.system(size: 30, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .animation(.snappy, value: activity.history.kickCount)
                Text(activity.phase == .preview ? "kicks detected" : "kicks played")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }

    private var noteDetail: String {
        guard activity.usesMotor, activity.phase.isLive else { return "Bass note" }
        guard let note = activity.note else { return "No steady bass note" }
        return String(format: "%.1f Hz, felt at %d Hz", note.hertz, Int(carrierHz.rounded()))
    }

    // MARK: Failure

    private func failure(_ problem: String, needsAccess: Bool) -> some View {
        ZStack {
            surface
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 28)).foregroundStyle(.orange)
                Text(problem).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                if needsAccess { accessButtons }
            }
            .padding(24)
        }
        .aspectRatio(1.62, contentMode: .fit)
    }

    private var accessButtons: some View {
        HStack {
            Button("Open Privacy & Security", action: actions.openPrivacySettings)
            Button("Why Taptone Needs This", action: actions.explainAudioAccess).buttonStyle(.link)
        }
    }
}

/// The status light: steady, with a ring that swells and fades while bass is playing.
private struct StatusLight: View {
    let color: Color
    let pulses: Bool
    let busy: Bool
    @State private var swelled = false

    var body: some View {
        ZStack {
            if busy {
                ProgressView().controlSize(.small)
            } else {
                if pulses {
                    Circle().stroke(color.opacity(swelled ? 0 : 0.55), lineWidth: 2)
                        .scaleEffect(swelled ? 2.4 : 1)
                        .animation(.easeOut(duration: 1.5).repeatForever(autoreverses: false), value: swelled)
                        .onAppear { swelled = true }
                        .onDisappear { swelled = false }
                }
                Circle().fill(color)
            }
        }
        .frame(width: 11, height: 11)
        .frame(width: 26, height: 26)
        .animation(.smooth(duration: 0.3), value: color)
        .accessibilityHidden(true)
    }
}

/// The round play, pause and stop button: filled while there's something to start, and it gives when pressed.
private struct RoundButtonStyle: ButtonStyle {
    let prominent: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(prominent ? Color.white : Color.primary)
            .frame(width: 42, height: 42)
            .background(Circle().fill(prominent ? AnyShapeStyle(Brand.tint) : AnyShapeStyle(Color.primary.opacity(0.08))))
            .overlay(Circle().strokeBorder(Color.primary.opacity(prominent ? 0 : 0.08), lineWidth: 1))
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .animation(.spring(duration: 0.25, bounce: 0.4), value: configuration.isPressed)
            .animation(.smooth(duration: 0.3), value: prominent)
            .contentShape(Circle())
    }
}

/// The last 12 seconds: what was sent to the motor (or heard, without one), with a tick for each kick.
private struct HistoryStrip: View {
    let history: ActivityHistory
    let now: UInt64
    let showsMotor: Bool

    var body: some View {
        Canvas { context, size in
            let span = Double(ActivityHistory.durationNs)
            func x(_ time: UInt64) -> Double { size.width - Double(now &- time) / span * size.width }
            // Samples are in time order; skip the ones that have scrolled off.
            let samples = history.samples.drop { now &- $0.timeNs >= ActivityHistory.durationNs }

            var area = Path()
            area.move(to: CGPoint(x: samples.first.map { x($0.timeNs) } ?? 0, y: size.height))
            for sample in samples {
                let value = showsMotor ? Double(sample.motorLevel / HapticPlayer.Reading.fullScaleLevel) : Double(sample.levelDBFS + 60) / 60
                area.addLine(to: CGPoint(x: x(sample.timeNs), y: size.height * (1 - min(1, max(0, value)) * 0.8)))
            }
            area.addLine(to: CGPoint(x: samples.last.map { x($0.timeNs) } ?? 0, y: size.height))
            area.closeSubpath()
            context.fill(area, with: .linearGradient(Gradient(colors: [Brand.tint.opacity(0.32), Brand.tint.opacity(0.08)]),
                                                     startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))

            var ticks = Path()
            for sample in samples where sample.kicks > 0 {
                ticks.addRoundedRect(in: CGRect(x: x(sample.timeNs) - 1, y: 0, width: 2, height: 6), cornerSize: CGSize(width: 1, height: 1))
            }
            context.fill(ticks, with: .color(Brand.tint))

            var baseline = Path()
            baseline.move(to: CGPoint(x: 0, y: size.height - 0.5))
            baseline.addLine(to: CGPoint(x: size.width, y: size.height - 0.5))
            context.stroke(baseline, with: .color(.primary.opacity(0.1)), lineWidth: 1)
        }
        .accessibilityHidden(true)
    }
}
