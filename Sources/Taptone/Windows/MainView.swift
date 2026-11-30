import AppKit
import SwiftUI
import TaptoneCore

/// The main window, side by side: the trackpad as it plays on the left, the settings, grouped like System
/// Settings, on the right.
struct MainView: View {
    struct Actions {
        let toggleHaptics: () -> Void
        let openPrivacySettings: () -> Void
        let explainAudioAccess: () -> Void
        let toggleKickTest: () -> Void
        let openTrackpadSettings: () -> Void
        let checkForUpdates: () -> Void
    }

    static let stageWidth: CGFloat = 470
    static let settingsWidth: CGFloat = 400
    static let width = stageWidth + settingsWidth
    /// Tall enough for the stage; the settings scroll beside it, and the window can be taller.
    static let idealHeight: CGFloat = 580

    let activity: ActivityModel
    @Bindable var settings: Settings
    let actions: Actions
    @State private var opensAtLogin = LoginItem.isEnabled

    var body: some View {
        HStack(spacing: 0) {
            StageView(activity: activity, actions: actions, namesTrackpad: offersTrackpadChoice)
                .padding(.horizontal, 26)
                .padding(.top, 44) // Under the title bar, which the content runs beneath.
                .padding(.bottom, 26)
                .frame(width: Self.stageWidth)
                .frame(maxHeight: .infinity, alignment: .top)
            Divider()
            settingsForm
                .frame(width: Self.settingsWidth)
        }
        .tint(Brand.tint)
        .frame(width: Self.width)
        .frame(minHeight: 520, idealHeight: Self.idealHeight, maxHeight: .infinity)
        .onAppear { opensAtLogin = LoginItem.isEnabled }
        // Allowing a login item happens in System Settings: read it again on the way back.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            opensAtLogin = LoginItem.isEnabled
        }
    }

    /// The settings, as cards down the right: each group under its own heading.
    private var settingsForm: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                SettingsCard("Haptics", symbol: "waveform") {
                    SettingRow("Intensity") {
                        Picker("Intensity", selection: $settings.intensity) {
                            ForEach(HapticIntensity.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                        }
                        .segmented()
                        .disabled(!activity.usesMotor)
                    }
                    RowDivider()
                    SettingRow("Kicks") {
                        Picker("Kicks", selection: $settings.sensitivity) {
                            ForEach(BeatDetector.Sensitivity.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                        .segmented()
                    }
                    if offersTrackpadChoice {
                        RowDivider()
                        SettingRow("Trackpad", detail: trackpadNote) {
                            Picker("Trackpad", selection: $settings.trackpadChoice) {
                                // The caption says when the chosen one is away, so its row needn't.
                                ForEach(TrackpadChoice.options(saved: settings.trackpadChoice, among: activity.trackpads)) {
                                    Text($0.title).tag($0.choice)
                                }
                            }
                            .labelsHidden()
                            .fixedSize()
                        }
                    }
                    RowDivider()
                    SettingRow("Follow volume", detail: "Weaker as the volume goes down. Off, full strength at any volume. Muting always stops it.") {
                        Toggle("Follow volume", isOn: $settings.followsVolume).switched()
                            .disabled(!activity.usesMotor)
                    }
                    RowDivider()
                    KickTestView(activity: activity, trackpad: offersTrackpadChoice ? activity.nextTrackpad?.spokenName : nil,
                                 toggle: actions.toggleKickTest, openTrackpadSettings: actions.openTrackpadSettings)
                        .padding(.horizontal, 14).padding(.vertical, 11)
                }
                SettingsCard("Listening", symbol: "ear") {
                    SettingRow("Pause during calls", detail: "Pauses while an app uses the microphone, so voices don’t buzz the trackpad.") {
                        Toggle("Pause during calls", isOn: $settings.pausesDuringCalls).switched()
                    }
                    RowDivider()
                    IgnoredAppsView(apps: $settings.ignoredApps)
                }
                SettingsCard("Timing", symbol: "metronome") {
                    SettingRow("Output") {
                        Text(activity.device.map { "\($0.name), \($0.connection.title)" } ?? "None")
                            .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    RowDivider()
                    SettingRow("Haptic delay", detail: delayNote) {
                        HStack(spacing: 6) {
                            Text(delay).monospacedDigit().foregroundStyle(.secondary)
                            Stepper("Haptic delay", value: offset, in: offsetRange, step: Settings.syncOffsetStepMs).labelsHidden()
                        }
                    }
                    .disabled(!activity.usesMotor)
                }
                SettingsCard("General", symbol: "gearshape") {
                    SettingRow("Open at login") {
                        Toggle("Open at login", isOn: $opensAtLogin).switched()
                            .onChange(of: opensAtLogin) { _, wanted in
                                // Also skips the write-back below, which would otherwise undo a pending approval.
                                guard wanted != LoginItem.isEnabled else { return }
                                if LoginItem.set(wanted) != wanted { opensAtLogin = !wanted }
                            }
                    }
                    RowDivider()
                    SettingRow("Pause shortcut",
                               detail: activity.shortcutTaken ? "Another app already uses \(HotKey.title), so it can’t pause Taptone."
                                   : "\(HotKey.title) pauses or resumes Taptone from any app.",
                               warns: activity.shortcutTaken) {
                        Toggle("Pause shortcut", isOn: $settings.pauseShortcut).switched()
                    }
                    RowDivider()
                    SettingRow("Check for updates", detail: "Once a day, Taptone asks GitHub for its latest version.") {
                        Toggle("Check for updates", isOn: $settings.checksForUpdates).switched()
                    }
                    RowDivider()
                    SettingRow("Version \(UpdateChecker.currentVersion)") {
                        if let update = activity.availableUpdate {
                            Button("Get \(update.version)…", action: actions.checkForUpdates).buttonStyle(.borderedProminent)
                        } else {
                            if activity.isCheckingForUpdates { ProgressView().controlSize(.small) }
                            Button("Check Now", action: actions.checkForUpdates)
                                .disabled(activity.isCheckingForUpdates)
                        }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 40) // Under the title bar, which the content runs beneath.
            .padding(.bottom, 24)
        }
        .scrollIndicators(.never)
    }

    private var offersTrackpadChoice: Bool { activity.offersTrackpadChoice(settings.trackpadChoice) }

    /// What Automatic does, or why the chosen trackpad isn't the one playing.
    private var trackpadNote: String? {
        let choice = settings.trackpadChoice
        let hasBuiltIn = activity.trackpads.contains(where: \.isBuiltIn)
        if choice == .automatic {
            return hasBuiltIn ? "The built-in one, or an external one while the lid is closed." : "The first of the trackpads connected."
        }
        if let chosen = choice.chosen(among: activity.trackpads, lidClosed: activity.lidClosed) {
            // Listed, yet another one is playing: its motor didn't open.
            guard let playing = activity.playingTrackpad, playing != chosen else { return nil }
            return "\(chosen.name) isn’t responding, so \(playing.spokenName) plays."
        }
        guard let instead = activity.nextTrackpad?.spokenName else { return "No trackpad with a motor is connected." }
        switch choice {
        case .external(_, let name): return "\(name) isn’t connected, so \(instead) plays."
        case .builtIn where hasBuiltIn: return "The lid is closed, so \(instead) plays."
        default: return "This Mac has no built-in trackpad, so \(instead) plays."
        }
    }

    /// The adjustment for the output in use: each output keeps its own.
    private var offset: Binding<Int> {
        Binding { settings.syncOffsetMs(for: activity.device) } set: { settings.setSyncOffsetMs($0, for: activity.device) }
    }

    private var reportedMs: Int { activity.device.map { Int($0.latencyNs / 1_000_000) } ?? 0 }

    /// Stops where the delay reaches zero: haptics can't play before the sound is there to hear.
    private var offsetRange: ClosedRange<Int> {
        let step = Settings.syncOffsetStepMs
        let floor = max(Settings.syncOffsetRangeMs.lowerBound, -((reportedMs + step - 1) / step) * step)
        return min(floor, offset.wrappedValue)...Settings.syncOffsetRangeMs.upperBound
    }

    private var delay: String { "\(max(0, reportedMs + offset.wrappedValue)) ms" }

    private var delayNote: String {
        let offset = offset.wrappedValue
        let output = activity.device?.name ?? "the output"
        var note = switch offset {
        case 0: "Matches the output’s reported latency, so you feel it as you hear it."
        case 1...: "\(offset) ms later than \(output) reports."
        default: "\(-offset) ms earlier than \(output) reports."
        }
        if activity.device?.connection == .airPlay { note += " AirPlay delay varies, so adjust it until kicks line up." }
        return note
    }
}

/// A group of settings on a card, under a small heading with its symbol.
private struct SettingsCard<Content: View>: View {
    private let title: String
    private let symbol: String
    private let content: Content

    init(_ title: String, symbol: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.symbol = symbol
        self.content = content()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 11, weight: .semibold)).foregroundStyle(Brand.tint)
                    .frame(width: 16)
                Text(title.uppercased()).font(.system(size: 11, weight: .semibold)).kerning(0.6).foregroundStyle(.secondary)
            }
            .padding(.leading, 6)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) { content }
                .background(shape.fill(Color(nsColor: .controlBackgroundColor)))
                .overlay(shape.strokeBorder(Color.primary.opacity(0.07), lineWidth: 1))
                .shadow(color: .black.opacity(0.04), radius: 6, y: 2)
        }
    }
}

/// One setting on a card: its name, a line about it, and its control at the right.
private struct SettingRow<Control: View>: View {
    private let title: String
    private let detail: String?
    private let warns: Bool
    private let control: Control

    init(_ title: String, detail: String? = nil, warns: Bool = false, @ViewBuilder control: () -> Control) {
        self.title = title
        self.detail = detail
        self.warns = warns
        self.control = control()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                if let detail {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        if warns { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                        Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.caption)
                }
            }
            Spacer(minLength: 8)
            control
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minHeight: 40)
    }
}

/// The line between two settings on a card, starting where their names do.
private struct RowDivider: View {
    var body: some View { Divider().padding(.leading, 14) }
}

private extension View {
    /// A segmented picker at the right of a row, showing only its segments.
    func segmented() -> some View { pickerStyle(.segmented).labelsHidden().fixedSize() }
    /// A switch at the right of a row, named for VoiceOver by the toggle's own title.
    func switched() -> some View { toggleStyle(.switch).labelsHidden().controlSize(.small) }
}

/// Apps whose audio Taptone leaves out, such as a call or a game.
private struct IgnoredAppsView: View {
    @Binding var apps: [String]

    var body: some View {
        SettingRow("Ignored apps", detail: "Their sound never reaches the trackpad. Safari and other WebKit browsers can’t be told apart, so they can’t be ignored.") {
            Button("Add App…", action: add)
        }
        ForEach(apps, id: \.self) { id in
            RowDivider()
            HStack(spacing: 8) {
                Image(nsImage: Self.icon(id)).resizable().frame(width: 20, height: 20)
                Text(Self.name(id))
                Spacer()
                Button {
                    apps.removeAll { $0 == id }
                } label: {
                    Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Stop ignoring \(Self.name(id))")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
    }

    private func add() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowsMultipleSelection = true
        panel.prompt = "Ignore"
        NSApp.activate()
        guard panel.runModal() == .OK else { return }
        var unsupported: [String] = []
        for url in panel.urls {
            guard let id = Bundle(url: url)?.bundleIdentifier, !apps.contains(id) else { continue }
            // Safari plays through a WebKit process it shares with other apps, so ignoring it does nothing.
            guard !id.hasPrefix("com.apple.Safari") else {
                unsupported.append(FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: ""))
                continue
            }
            apps.append(id)
        }
        if !unsupported.isEmpty {
            NSAlert.inform("\(unsupported.formatted()) can’t be ignored",
                           "WebKit browsers play through a process they share, so Taptone can’t tell their sound apart.")
        }
    }

    private static func url(_ id: String) -> URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) }

    private static func name(_ id: String) -> String {
        url(id).map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") } ?? id
    }

    private static func icon(_ id: String) -> NSImage {
        url(id).map { NSWorkspace.shared.icon(forFile: $0.path) } ?? NSImage(named: NSImage.applicationIconName)!
    }
}
