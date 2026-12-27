import Foundation

/// A document or pasted text the user has given Claude.
public struct ContextItem: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var name: String
    public var text: String { didSet { words = Self.count(text) } }
    public private(set) var words: Int
    public var enabled: Bool
    public let added: Date
    /// Where the file is, to recognize it when it is added again.
    public var source: String?

    public init(id: UUID = UUID(), name: String, text: String, enabled: Bool = true, added: Date = Date(), source: String? = nil) {
        self.id = id
        self.name = name
        self.text = text
        self.words = Self.count(text)
        self.enabled = enabled
        self.added = added
        self.source = source
    }

    private static func count(_ s: String) -> Int { s.split(whereSeparator: \.isWhitespace).count }
}

public struct ChatMessage: Identifiable, Codable, Equatable, Sendable {
    public enum Role: String, Codable, Sendable { case user, claude, event, call }
    public let id: UUID
    public let role: Role
    public var text: String

    public init(id: UUID = UUID(), role: Role, text: String) {
        self.id = id
        self.role = role
        self.text = text
    }
}

/// The lasting part of the conversation with Claude: files, the context chat, and the notes of finished calls. A new
/// conversation opens with all of it; a running one is only told about additions.
public struct ContextLibrary: Codable, Equatable, Sendable {
    public var items: [ContextItem] = []
    public var chat: [ChatMessage] = []
    public init() {}

    /// Leaves room for the longest calls within Claude's context window.
    public static let limit = 2_000_000

    public var size: Int {
        items.lazy.filter(\.enabled).map(\.text.count).reduce(0, +) + chat.lazy.filter { $0.role != .event }.map(\.text.count).reduce(0, +)
    }

    public var words: Int {
        var n = 0
        for i in items where i.enabled { n += i.words }
        for m in chat where m.role != .event { n += m.text.split(whereSeparator: \.isWhitespace).count }
        return n
    }

    public var isEmpty: Bool { size == 0 }

    /// Returns the name it is listed under, which differs from `name` when another document already has that one.
    @discardableResult public mutating func add(name: String, text: String, source: String? = nil) throws -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw ContextError.empty(name) }
        // Adding the same file again replaces the old version. Another file with the same name does not.
        let old = items.firstIndex { ($0.source != nil && $0.source == source) || ($0.source == source && $0.text == text && $0.name.hasPrefix(name)) }
        let freed = old.map { items[$0].enabled ? items[$0].text.count : 0 } ?? 0
        guard size - freed + text.count <= Self.limit else { throw ContextError.tooLarge(name) }
        if let i = old {
            if items[i].text != text { items[i].text = text }
            items[i].enabled = true
            return items[i].name
        }
        var candidates = [name]
        if let folder = source.map({ URL(fileURLWithPath: $0).deletingLastPathComponent().lastPathComponent }), !folder.isEmpty { candidates.append("\(name) (\(folder))") }
        var n = 2
        while let c = candidates.first, items.contains(where: { $0.name == c }) {
            candidates.removeFirst()
            if candidates.isEmpty { candidates.append("\(name) \(n)"); n += 1 }
        }
        items.append(ContextItem(name: candidates[0], text: text, source: source))
        return candidates[0]
    }

    public func rendered() -> String {
        var parts = items.filter(\.enabled).map { "<document name=\"\($0.name.replacingOccurrences(of: "\"", with: "'"))\">\n\($0.text)\n</document>" }
        let talk = chat.compactMap { m -> String? in
            switch m.role {
            case .user: "User: \(m.text)"
            case .claude: "You: \(m.text)"
            case .call: "<earlier_call>\n\(m.text)\n</earlier_call>"
            case .event: nil
            }
        }
        if !talk.isEmpty { parts.append("<preparation_chat>\n\(talk.joined(separator: "\n\n"))\n</preparation_chat>") }
        return parts.joined(separator: "\n\n")
    }
}

public enum ContextError: LocalizedError, Equatable {
    case empty(String), tooLarge(String), unsupported(String), unreadable(String)
    public var errorDescription: String? {
        switch self {
        case .empty(let n): "No text was found in \(n)."
        case .tooLarge(let n): "\(n) does not fit. Turn off or remove something else first."
        case .unreadable(let n): "\(n) could not be opened. It may be missing, damaged or protected by a password."
        case .unsupported(let n): "\(n) is not a kind of file Earshot can read. Try PDF, Word, PowerPoint, text or an image."
        }
    }
}
