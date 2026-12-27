import Foundation

public enum OverlayAction: String, CaseIterable, Codable, Identifiable, Sendable {
    case toggleOverlay, toggleListening, reply, screen, followUps, recap, ask, collapse, transcript, context, clear
    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .toggleOverlay: "Show or hide the overlay"
        case .toggleListening: "Start or stop listening"
        case .reply: "Suggest reply"
        case .screen: "Read screen"
        case .followUps: "Follow-ups"
        case .recap: "Recap"
        case .ask: "Type a question"
        case .collapse: "Collapse or expand the overlay"
        case .transcript: "Switch between answers and transcript"
        case .context: "Open context"
        case .clear: "Clear answers"
        }
    }

    public var defaultShortcut: Shortcut? {
        func k(_ code: UInt32, _ label: String) -> Shortcut { Shortcut(keyCode: code, modifiers: [.control, .option], key: label) }
        return switch self {
        case .toggleOverlay: k(4, "H")
        case .toggleListening: k(15, "R")
        case .reply: k(0, "A")
        case .screen: k(1, "S")
        case .followUps: k(3, "F")
        case .recap: k(8, "C")
        case .ask: k(36, "↩")
        case .collapse: k(46, "M")
        case .transcript: k(17, "T")
        case .context: k(40, "K")
        case .clear: nil
        }
    }
}

public struct Shortcut: Codable, Hashable, Sendable {
    public struct Modifiers: OptionSet, Codable, Hashable, Sendable {
        public let rawValue: UInt32
        public init(rawValue: UInt32) { self.rawValue = rawValue }
        // The values Carbon's RegisterEventHotKey expects.
        public static let command = Modifiers(rawValue: 1 << 8)
        public static let shift = Modifiers(rawValue: 1 << 9)
        public static let option = Modifiers(rawValue: 1 << 11)
        public static let control = Modifiers(rawValue: 1 << 12)
    }

    public let keyCode: UInt32
    public let modifiers: Modifiers
    public let key: String

    public init(keyCode: UInt32, modifiers: Modifiers, key: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.key = key
    }

    // The label is only for display: the same keys are the same shortcut.
    public static func == (a: Self, b: Self) -> Bool { a.keyCode == b.keyCode && a.modifiers == b.modifiers }
    public func hash(into h: inout Hasher) { h.combine(keyCode); h.combine(modifiers) }

    public var label: String {
        (modifiers.contains(.control) ? "⌃" : "") + (modifiers.contains(.option) ? "⌥" : "")
            + (modifiers.contains(.shift) ? "⇧" : "") + (modifiers.contains(.command) ? "⌘" : "") + key
    }

    public static let named: [UInt32: String] = [
        49: "Space", 36: "↩", 76: "Enter", 48: "Tab", 51: "Delete", 117: "Forward Delete", 53: "Esc", 123: "←", 124: "→", 125: "↓", 126: "↑",
        115: "Home", 119: "End", 116: "Page Up", 121: "Page Down", 122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6",
        98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12", 105: "F13", 107: "F14", 113: "F15", 106: "F16", 64: "F17", 79: "F18", 80: "F19",
    ]

    /// Why these keys cannot be used everywhere, or nil if they can. A system-wide shortcut swallows its keys in every app.
    public var problem: String? {
        if let n = Self.named[keyCode], n.first == "F", n.dropFirst().allSatisfy(\.isNumber) { return nil }
        if modifiers.isDisjoint(with: [.command, .control, .option]) { return "Add ⌃, ⌥ or ⌘, so it doesn't get in the way of typing." }
        let everyday: Set<String> = ["A", "C", "V", "X", "Z", "Q", "W", "S", "T", "N", "P", "F", "Tab", "Space", ",", "H", "M"]
        if modifiers == .command, everyday.contains(key) { return "\(label) is used by almost every app. Add another key, such as ⌥." }
        return nil
    }
}

/// The user's shortcuts. Actions left alone follow the defaults; `nil` means the user removed the shortcut.
public struct ShortcutMap: Codable, Equatable, Sendable {
    private var custom: [String: Shortcut?] = [:]
    public init() {}

    public subscript(action: OverlayAction) -> Shortcut? {
        if let c = custom[action.rawValue] { return c }
        return action.defaultShortcut
    }

    /// Gives `action` the shortcut and takes it away from whichever action had it. Returns that action.
    @discardableResult public mutating func set(_ s: Shortcut?, for action: OverlayAction) -> OverlayAction? {
        var loser: OverlayAction?
        if let s, let other = OverlayAction.allCases.first(where: { $0 != action && self[$0] == s }) {
            custom.updateValue(nil, forKey: other.rawValue)
            loser = other
        }
        custom.updateValue(s, forKey: action.rawValue)
        return loser
    }

    public mutating func reset() { custom = [:] }
    public var isDefault: Bool { OverlayAction.allCases.allSatisfy { self[$0] == $0.defaultShortcut } }
}
