import Foundation

public enum Speaker: String, Codable, Sendable {
    case me, them, room

    public var label: String {
        switch self {
        case .me: "Me"
        case .them: "Them"
        case .room: "Room"
        }
    }
}

public struct Line: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let speaker: Speaker
    public var text: String
    /// When the line was finished, and when its first words were heard.
    public let time: Date
    public let began: Date

    public init(id: UUID = UUID(), speaker: Speaker, text: String, time: Date = Date(), began: Date? = nil) {
        self.id = id
        self.speaker = speaker
        self.text = text
        self.time = time
        self.began = began ?? time
    }
}

public enum TextTools {
    /// The recognizer sometimes opens a segment with punctuation left over from the previous one
    /// (". can you walk me through"). Remove it and restore the capital.
    public static func cleanSegment(_ raw: String) -> String {
        let junk = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".,;:!?…-–—"))
        var s = Substring(raw)
        while let c = s.unicodeScalars.first, junk.contains(c) { s = s.dropFirst() }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = t.first else { return "" }
        return first.uppercased() + t.dropFirst()
    }

    public static func words(_ s: String) -> [String] {
        s.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "'")).inverted)
            .filter { !$0.isEmpty }
    }

    static let small: Set<String> = [
        "a", "an", "the", "is", "are", "was", "were", "do", "does", "did", "to", "of", "in", "on", "at", "for", "with", "and", "or",
        "so", "okay", "ok", "well", "um", "uh", "that", "this", "it", "you", "your", "i", "me", "please", "just", "again", "sorry",
    ]

    /// The same question said again. Any difference in a meaningful word ("Java" and "Python") makes it a new one.
    public static func repeats(_ a: String, _ b: String) -> Bool {
        let x = words(a).filter { !small.contains($0) }, y = words(b).filter { !small.contains($0) }
        return x == y && (!x.isEmpty || words(a) == words(b))
    }

    /// How many words of `a` appear in `b` in the same order.
    static func common(_ a: [String], _ b: [String]) -> Int {
        var row = [Int](repeating: 0, count: b.count + 1)
        for x in a {
            var diagonal = 0
            for (j, y) in b.enumerated() {
                let up = row[j + 1]
                row[j + 1] = x == y ? diagonal + 1 : max(up, row[j])
                diagonal = up
            }
        }
        return row[b.count]
    }
}

/// Without headphones the microphone also hears the other side through the speakers, so the same sentence arrives
/// twice. An echo repeats what "them" just said, in the same order and at the same moment. A real reply can reuse
/// many of the same words ("yes, I could do a two year contract"), but it comes later.
public enum EchoFilter {
    static let delay: TimeInterval = 3

    public static func isEcho(_ mine: Line, lines: [Line], theirPartial: String = "") -> Bool {
        let w = TextTools.words(mine.text)
        guard !w.isEmpty else { return false }
        let theirs = lines.suffix(12).filter { $0.speaker == .them && mine.time.timeIntervalSince($0.time) < 20 }
        let since = theirs.last.map { mine.time.timeIntervalSince($0.time) } ?? .infinity
        if w.count < 4 {
            return since < 1.5 && TextTools.words(theirs.last!.text) == w
        }
        guard since < delay || !theirPartial.isEmpty else { return false }
        // Started well after they had finished: that is an answer.
        if theirPartial.isEmpty, let last = theirs.last, mine.began.timeIntervalSince(last.time) > 0.8 { return false }
        let heard = TextTools.words(theirs.map(\.text).joined(separator: " ") + " " + theirPartial).suffix(w.count * 3 / 2 + 8)
        return Double(TextTools.common(w, Array(heard))) / Double(w.count) >= 0.8
    }
}
