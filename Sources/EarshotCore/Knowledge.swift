import Foundation

/// What Claude has already been told in the running conversation, so that each message only carries what is new.
public struct Knowledge: Sendable {
    private var items: [UUID: String] = [:]
    private var chat: Set<UUID> = []
    private var call = 0
    private var lines = 0

    /// A conversation that opens with everything in `library`.
    public init(_ library: ContextLibrary) {
        for i in library.items where i.enabled { items[i.id] = i.text }
        chat = Self.said(library)
    }

    /// False when something Claude has read was removed, turned off or replaced. Only a fresh conversation forgets it.
    public func fits(_ library: ContextLibrary) -> Bool {
        let now = Dictionary(library.items.filter(\.enabled).map { ($0.id, $0.text) }, uniquingKeysWith: { a, _ in a })
        return items.allSatisfy { now[$0.key] == $0.value } && chat.isSubset(of: Self.said(library))
    }

    /// Records a chat message that is already part of the conversation.
    public mutating func learned(_ id: UUID) { chat.insert(id) }

    /// The size of what `news` would return.
    public func newsSize(_ library: ContextLibrary) -> Int { unknown(library).size }

    /// Files and chat messages added since the last message, or an empty string.
    public mutating func news(_ library: ContextLibrary) -> String {
        let new = unknown(library)
        for i in new.items { items[i.id] = i.text }
        chat.formUnion(Self.said(library))
        return new.rendered()
    }

    private static func said(_ l: ContextLibrary) -> Set<UUID> { Set(l.chat.filter { $0.role != .event }.map(\.id)) }

    private func unknown(_ library: ContextLibrary) -> ContextLibrary {
        var new = ContextLibrary()
        new.items = library.items.filter { $0.enabled && items[$0.id] == nil }
        new.chat = library.chat.filter { !chat.contains($0.id) }
        return new
    }

    /// The lines said since the last message. `call` tells one call from the next.
    public mutating func transcript(_ all: [Line], call: Int) -> String {
        let first = call != self.call || lines == 0
        if call != self.call { self.call = call; lines = 0 }
        guard all.count > lines else { return "" }
        let new = all[lines...]
        lines = all.count
        return (first ? "A call is running. Its transcript so far:\n" : "New in the transcript:\n") + Prompts.text(new)
    }
}
