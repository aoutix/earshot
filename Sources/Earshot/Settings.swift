import EarshotCore
import Foundation
import Observation

enum Mode: String, CaseIterable, Identifiable {
    case call, room
    var id: String { rawValue }
    var label: String { self == .call ? "On a call" : "In person" }
}

enum Connection: String, CaseIterable, Identifiable {
    case claudeCode, apiKey
    var id: String { rawValue }
    var label: String { self == .claudeCode ? "Claude Code login" : "API key" }
}

@MainActor @Observable final class Settings {
    static let models = [
        (id: "claude-opus-5-6", name: "Opus 5.6"), (id: "claude-sonnet-5-6", name: "Sonnet 5.6"), (id: "claude-haiku-5-5", name: "Haiku 5.5"),
    ]
    @ObservationIgnored private let store: UserDefaults

    var mode: Mode { didSet { store.set(mode.rawValue, forKey: "mode") } }
    var connection: Connection { didSet { store.set(connection.rawValue, forKey: "connection") } }
    var model: String { didSet { store.set(model, forKey: "model") } }
    var language: String { didSet { store.set(language, forKey: "language") } }
    var autoAnswer: Bool { didSet { store.set(autoAnswer, forKey: "autoAnswer") } }
    var screenWithAuto: Bool { didSet { store.set(screenWithAuto, forKey: "screenWithAuto") } }
    var screenWithAsk: Bool { didSet { store.set(screenWithAsk, forKey: "screenWithAsk") } }
    var keepAudio: Bool { didSet { store.set(keepAudio, forKey: "keepAudio") } }

    /// Listening starts with the app and carries on from one conversation to the next.
    var alwaysListen: Bool { didSet { store.set(alwaysListen, forKey: "alwaysListen") } }

    init(store: UserDefaults = .standard) {
        self.store = store
        store.register(defaults: ["autoAnswer": true])
        mode = Mode(rawValue: store.string(forKey: "mode") ?? "") ?? .call
        connection = Connection(rawValue: store.string(forKey: "connection") ?? "") ?? (ClaudeCodeClient.path == nil ? .apiKey : .claudeCode)
        let saved = store.string(forKey: "model") ?? ""
        model = Self.models.contains { $0.id == saved } ? saved : Self.models[0].id
        language = store.string(forKey: "language") ?? Locale.current.identifier
        autoAnswer = store.bool(forKey: "autoAnswer")
        screenWithAuto = store.bool(forKey: "screenWithAuto")
        screenWithAsk = store.bool(forKey: "screenWithAsk")
        keepAudio = store.bool(forKey: "keepAudio")
        alwaysListen = store.bool(forKey: "alwaysListen")
    }
}
