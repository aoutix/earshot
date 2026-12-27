import EarshotCore
import ServiceManagement
import Speech
import SwiftUI

@MainActor @Observable final class SettingsTab {
    var name: String
    init(_ name: String = "general") { self.name = name }
}

struct SettingsView: View {
    let settings: Settings
    let hotKeys: HotKeys
    @Bindable var tab: SettingsTab

    var body: some View {
        VStack(spacing: 0) {
            Picker("Section", selection: $tab.name) {
                Text("General").tag("general")
                Text("Shortcuts").tag("shortcuts")
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize().padding(.top, 14)
            if tab.name == "general" { GeneralSettings(settings: settings) } else { ShortcutSettings(hotKeys: hotKeys) }
        }
        .frame(minWidth: 540, minHeight: 560).tint(Theme.accent)
    }
}

private struct GeneralSettings: View {
    @Bindable var settings: Settings
    @State private var apiKey = ""
    @State private var savedKey = ""
    @State private var keyStatus = ""
    @State private var languages: [Locale] = []
    @State private var opensAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginProblem: String?

    var body: some View {
        Form {
            Section("Claude") {
                Picker("Connect with", selection: $settings.connection) { ForEach(Connection.allCases) { Text($0.label).tag($0) } }
                if settings.connection == .apiKey {
                    HStack {
                        SecureField("API key", text: $apiKey, prompt: Text("sk-ant-…"))
                            .onSubmit(saveKey)
                        Button("Save", action: saveKey)
                    }
                    .task { savedKey = KeyStore.load() ?? ""; apiKey = savedKey }
                    .onDisappear(perform: saveKey)
                    if !keyStatus.isEmpty { Text(keyStatus).foregroundStyle(.secondary) }
                } else {
                    Text(ClaudeCodeClient.path == nil ? "Claude Code was not found on this Mac." : "Uses the Claude account you are signed in to in Claude Code.")
                        .foregroundStyle(ClaudeCodeClient.path == nil ? Theme.warning : Theme.quiet)
                }
                Picker("Model", selection: $settings.model) { ForEach(Settings.models, id: \.id) { Text($0.name).tag($0.id) } }
            }
            Section("Listening") {
                Picker("Language", selection: $settings.language) {
                    if !languages.contains(where: { $0.identifier == settings.language }) {
                        Text(name(Locale(identifier: settings.language))).tag(settings.language)
                    }
                    ForEach(languages, id: \.identifier) { Text(name($0)).tag($0.identifier) }
                }
                Toggle(isOn: $settings.alwaysListen) {
                    Text("Always listen")
                    Text("Starts when Earshot opens. After a few quiet minutes it writes the notes and waits for the next conversation.")
                }
                Toggle("Open Earshot when I log in", isOn: Binding(get: { opensAtLogin }, set: setOpensAtLogin))
                if let loginProblem { Text(loginProblem).foregroundStyle(Theme.warning) }
                Toggle("Answer questions as soon as they are asked", isOn: $settings.autoAnswer)
                Toggle("Look at my screen when answering them", isOn: $settings.screenWithAuto).disabled(!settings.autoAnswer)
                Toggle("Keep the audio as well as the transcript", isOn: $settings.keepAudio)
            }
        }
        .formStyle(.grouped)
        .task { languages = await SpeechTranscriber.supportedLocales.sorted { name($0) < name($1) } }
    }

    private func setOpensAtLogin(_ on: Bool) {
        loginProblem = nil
        do { try on ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister() } catch {
            loginProblem = "macOS did not allow it. You can add Earshot in System Settings › General › Login Items."
        }
        opensAtLogin = SMAppService.mainApp.status == .enabled
    }

    private func saveKey() {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard key != savedKey else { return }
        guard KeyStore.save(key) else { keyStatus = "The keychain refused to save it."; return }
        savedKey = key
        keyStatus = key.isEmpty ? "Removed." : "Saved in your keychain."
    }

    private func name(_ l: Locale) -> String { Locale.current.localizedString(forIdentifier: l.identifier) ?? l.identifier }
}

private struct ShortcutSettings: View {
    let hotKeys: HotKeys
    @State private var recording: OverlayAction?
    @State private var message: (action: OverlayAction, text: String)?
    @State private var monitor: Any?

    var body: some View {
        Form {
            Section {
                ForEach(OverlayAction.allCases) { action in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(action.title)
                            Spacer()
                            Button { recording == action ? stop() : record(action) } label: {
                                Text(recording == action ? "Press keys…" : hotKeys.map[action]?.label ?? "Add shortcut")
                                    .frame(minWidth: 96)
                                    .foregroundStyle(recording != action && hotKeys.map[action] == nil ? .secondary : .primary)
                            }
                            .accessibilityLabel("Shortcut for \(action.title): \(hotKeys.map[action]?.label ?? "none")")
                            Button { stop(); hotKeys.set(nil, for: action); message = nil } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain).foregroundStyle(.tertiary).opacity(hotKeys.map[action] == nil ? 0 : 1)
                                .disabled(hotKeys.map[action] == nil).accessibilityLabel("Remove the shortcut for \(action.title)")
                        }
                        if let text = message?.action == action ? message?.text : hotKeys.refused[action] {
                            Text(text).font(.system(size: 11)).foregroundStyle(Theme.warning).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            } footer: { Text("Shortcuts work in every app. Click one, then press the new keys. Esc cancels.") }
            Section { Button("Restore defaults") { stop(); hotKeys.reset(); message = nil }.disabled(hotKeys.map.isDefault) }
        }
        .formStyle(.grouped)
        .onDisappear(perform: stop)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in stop() }
    }

    private func record(_ action: OverlayAction) {
        stop()
        message = nil
        recording = action
        hotKeys.pause()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            MainActor.assumeIsolated { take(Shortcut(event), for: action) }
            return nil
        }
    }

    private func take(_ s: Shortcut, for action: OverlayAction) {
        if s.key == "Esc", s.modifiers.isEmpty { stop(); return }
        if let p = s.problem { message = (action, p); return }
        stop()
        if let loser = hotKeys.set(s, for: action) { message = (loser, "\(s.label) now belongs to “\(action.title)”.") } else { message = nil }
    }

    private func stop() {
        guard recording != nil else { return }
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recording = nil
        hotKeys.resume()
    }
}
