import AppKit
import SwiftUI
import TaptoneCore

/// The main window: what the trackpad is doing now, then the settings, grouped like System Settings.
struct MainView: View {
    struct Actions {
        let toggleHaptics: () -> Void
        let openPrivacySettings: () -> Void
        let explainAudioAccess: () -> Void
        let toggleKickTest: () -> Void
        let openTrackpadSettings: () -> Void
        let checkForUpdates: () -> Void
    }

    static let width: CGFloat = 480
    /// Tall enough to show every setting; the window can be shorter, and then the form scrolls.
    static let idealHeight: CGFloat = 760

    let activity: ActivityModel
    @Bindable var settings: Settings
    let actions: Actions
    @State private var opensAtLogin = LoginItem.isEnabled

    var body: some View {
        Form {
            Section {
                LiveCard(activity: activity, actions: actions)
                    .listRowInsets(EdgeInsets())
            }
            Section("Haptics") {
                Picker("Intensity", selection: $settings.intensity) {
                    ForEach(HapticIntensity.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                }
                .pickerStyle(.segmented)
                .disabled(!activity.usesMotor)
                Picker("Kicks", selection: $settings.sensitivity) {
                    ForEach(BeatDetector.Sensitivity.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                Toggle(isOn: $settings.followsVolume) {
                    Text("Follow volume")
                    Text("Haptics get weaker as you turn the sound down. Off, they keep the same strength at any volume. Muting always stops them.")
                }
                .disabled(!activity.usesMotor)
                KickTestView(activity: activity, toggle: actions.toggleKickTest,
                             openTrackpadSettings: actions.openTrackpadSettings)
            }
            Section("Listening") {
                Toggle(isOn: $settings.pausesDuringCalls) {
                    Text("Pause during calls")
                    Text("Haptics pause while an app uses the microphone, so voices don’t buzz the trackpad.")
                }
                IgnoredAppsView(apps: $settings.ignoredApps)
            }
            Section("Timing") {
                LabeledContent("Output") {
                    Text(activity.device.map { "\($0.name), \($0.connection.title)" } ?? "None")
                }
                LabeledContent {
                    Stepper(value: offset, in: offsetRange, step: Settings.syncOffsetStepMs) {
                        Text(delay).monospacedDigit()
                    }
                } label: {
                    Text("Haptic delay")
                    Text(delayNote)
                }
                .disabled(!activity.usesMotor)
            }
            Section {
                Toggle("Open at login", isOn: $opensAtLogin)
                    .onChange(of: opensAtLogin) { _, wanted in
                        // Also skips the write-back below, which would otherwise undo a pending approval.
                        guard wanted != LoginItem.isEnabled else { return }
                        if LoginItem.set(wanted) != wanted { opensAtLogin = !wanted }
                    }
                Toggle(isOn: $settings.pauseShortcut) {
                    Text("Pause shortcut")
                    if activity.shortcutTaken {
                        Text("Another app already uses \(HotKey.title), so it can’t pause Taptone.")
                            .foregroundStyle(.orange)
                    } else {
                        Text("\(HotKey.title) pauses or resumes Taptone from any app.")
                    }
                }
                Toggle(isOn: $settings.checksForUpdates) {
                    Text("Check for updates")
                    Text("Once a day, Taptone asks GitHub for its latest version.")
                }
                LabeledContent("Version \(UpdateChecker.currentVersion)") {
                    if let update = activity.availableUpdate {
                        Button("Get \(update.version)…", action: actions.checkForUpdates)
                    } else {
                        if activity.isCheckingForUpdates { ProgressView().controlSize(.small) }
                        Button("Check Now", action: actions.checkForUpdates)
                            .disabled(activity.isCheckingForUpdates)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .tint(Brand.tint)
        .frame(width: Self.width)
        .frame(minHeight: 420, idealHeight: Self.idealHeight, maxHeight: .infinity)
        .onAppear { opensAtLogin = LoginItem.isEnabled }
        // Allowing a login item happens in System Settings: read it again on the way back.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            opensAtLogin = LoginItem.isEnabled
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

/// Apps whose audio Taptone leaves out, such as a call or a game.
private struct IgnoredAppsView: View {
    @Binding var apps: [String]

    var body: some View {
        LabeledContent {
            Button("Add App…", action: add)
        } label: {
            Text("Ignored apps")
            Text("Their sound never reaches the trackpad. Safari and other WebKit browsers can’t be told apart, so they can’t be ignored.")
        }
        ForEach(apps, id: \.self) { id in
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
