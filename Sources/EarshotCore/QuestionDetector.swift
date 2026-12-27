import Foundation

/// Cheap local check that decides when to call Claude. It leans towards firing: Claude gets the
/// final say and can reply SKIP.
public enum QuestionDetector {
    static let fillers: Set<String> = [
        "so", "okay", "ok", "and", "um", "uh", "well", "alright", "right", "now", "great", "cool", "yeah", "yes",
        "but", "then", "also", "perfect", "nice", "good", "awesome", "sure", "hmm", "like", "actually", "just",
        "maybe", "please", "again", "first", "next", "finally", "lastly", "thanks", "no",
    ]
    static let auxiliaries: Set<String> = [
        "is", "are", "was", "were", "do", "does", "did", "would", "will", "can", "could", "should", "has", "have",
        "had", "might", "may", "am", "isn't", "aren't", "don't", "doesn't", "didn't", "won't", "can't", "couldn't",
        "shouldn't", "wouldn't", "haven't", "hasn't", "wasn't", "weren't",
    ]
    static let whWords: Set<String> = ["what", "why", "how", "when", "where", "who", "which", "whose"]
    static let whContractions: Set<String> = [
        "what's", "why's", "how's", "when's", "where's", "who's", "what're", "how'd", "why'd", "what'd",
    ]
    static let whFollowers: [String: Set<String>] = [
        "what": ["kind", "type", "sort", "about", "if", "happens", "makes", "made", "motivates", "drives", "led"],
        "how": ["many", "much", "long", "often", "far", "big", "well", "about", "come", "familiar", "comfortable", "soon"],
        "why": ["not"],
        "who": ["owns", "else", "handles", "leads"],
        "which": ["one", "of"],
    ]
    static let subjects: Set<String> = [
        "you", "we", "i", "he", "she", "they", "it", "there", "this", "that", "these", "those", "the", "your", "our",
        "any", "anyone", "anybody", "someone", "my",
    ]
    /// Asks for something wherever it stands in a sentence: "With that in mind, tell me about a time…"
    static let anywhere = [
        "tell me", "tell us", "walk me", "walk us", "run me", "run us", "take me through", "take us through", "talk me through",
        "talk us through", "talk to me about", "talk to us about", "help me understand", "help us understand", "introduce yourself",
        "tell everyone", "your take on", "your view on", "your views on", "your thoughts on", "your opinion on", "your thoughts",
        "i'd like to know", "i'd like to hear", "i'd like to understand", "i'd love to hear", "i'd love to know", "i'd love to understand",
        "i would like to know", "i would like to hear", "i would like to understand", "i would love to hear", "i want to know",
        "i want to understand", "i want to hear", "wanted to ask", "want to ask", "like to ask", "i'm curious", "i am curious",
        "was wondering", "i'm wondering", "wondering if", "wondering whether", "wondering how", "interested in your", "interested to hear",
        "interested to know", "interested in hearing", "interested in how", "not sure how", "not sure why", "not sure what", "not sure whether",
        "really sure how", "really sure why", "really sure what", "really sure if", "not clear how", "not clear why", "don't understand how", "don't understand why", "don't see how", "can you", "could you", "would you",
        "do you have", "have you ever", "what do you", "how do you", "how would you", "how did you", "what would you", "why did you", "what are your",
        "start with a quick", "start by telling", "give me an example", "give us an example", "give me a", "give us a", "let me know",
    ]
    /// Asks for something only at the start of a sentence or after a comma.
    static let leading = [
        "explain", "describe", "share", "compare", "suppose", "imagine", "let's say", "say you", "write", "design", "implement",
        "solve", "estimate", "define", "list", "name", "outline", "summarize", "summarise", "convince me", "sell me", "show me",
        "show us", "talk about", "give me", "give us", "pick", "choose", "prove", "consider",
    ]
    static let smallTalk: Set<String> = [
        "can you hear me", "can you hear me now", "can you hear me okay", "can everyone hear me", "can you see my screen",
        "can you see me", "can everyone see my screen", "are you there", "how are you", "how are you doing",
        "how are you today", "how are you doing today", "how's it going", "how is it going", "does that make sense",
        "make sense", "is that okay", "is that clear", "you know", "you know what i mean", "are you ready",
        "shall we start", "shall we begin", "shall we get started", "am i audible", "is my screen visible",
        "are we good", "isn't it", "see what i mean",
    ]

    /// The last question or request in `text`, or nil when there is none.
    public static func question(in text: String) -> String? {
        sentences(text).last(where: isQuestion)
    }

    public static func sentences(_ text: String) -> [String] {
        var out: [String] = [], current = ""
        let chars = Array(text)
        for (i, c) in chars.enumerated() {
            current.append(c)
            let boundary = "?!.".contains(c) && (i + 1 == chars.count || chars[i + 1].isWhitespace)
            if boundary {
                out.append(current.trimmingCharacters(in: .whitespacesAndNewlines))
                current = ""
            }
        }
        let rest = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !rest.isEmpty { out.append(rest) }
        return out
    }

    static func isQuestion(_ sentence: String) -> Bool {
        var w = TextTools.words(sentence)
        while let f = w.first, fillers.contains(f), w.count > 1 { w.removeFirst() }
        let core = w.joined(separator: " ")
        if smallTalk.contains(core) { return false }
        if sentence.hasSuffix("?") { return w.count >= 3 || whWords.contains(w.first ?? "") || ["thoughts", "any thoughts", "your thoughts"].contains(core) }
        let padded = " " + core + " "
        if w.count >= 3 || core == "introduce yourself", anywhere.contains(where: { padded.contains(" " + $0 + " ") }) { return true }
        // Each part between commas can open with a question or a request: "Priya, describe your last project."
        return sentence.components(separatedBy: ",").contains { opens($0) } || opens(sentence)
    }

    /// "So can you tell me?" asks nothing yet.
    static func isStub(_ s: String) -> Bool {
        let core = TextTools.words(s).joined(separator: " ")
        return ["tell me", "tell us", "walk me through", "walk us through", "talk about", "can you", "could you", "would you", "explain", "describe",
                "share", "hear", "know", "understand", "ask"].contains { core == $0 || core.hasSuffix(" " + $0) }
    }

    private static func opens(_ part: String) -> Bool {
        var w = TextTools.words(part)
        while let f = w.first, fillers.contains(f), w.count > 1 { w.removeFirst() }
        let core = w.joined(separator: " ")
        if w.count >= 3, leading.contains(where: { core.hasPrefix($0 + " ") }) { return true }
        guard w.count >= 4 else { return false }
        if whContractions.contains(w[0]) { return true }
        if whWords.contains(w[0]) { return auxiliaries.contains(w[1]) || (whFollowers[w[0]]?.contains(w[1]) ?? false) }
        return auxiliaries.contains(w[0]) && subjects.contains(w[1])
    }
}

/// Groups consecutive lines from one speaker into a turn, so a question that is spoken with pauses in it is still read
/// as one question.
public struct TurnTracker: Sendable {
    public enum Decision: Equatable, Sendable {
        /// Nothing to answer. `turn` is what the speaker has said so far, in case they now wait for a response.
        case none(turn: String)
        /// A new question.
        case ask(question: String, turn: String)
        /// The speaker added to the question that was just sent.
        case revise(question: String, turn: String)
    }

    /// The longest silence, in seconds, inside one turn.
    static let gap: TimeInterval = 4
    /// Openings that carry on the sentence before them, even when the recognizer has put a full stop between.
    static let connectors: Set<String> = [
        "specifically", "especially", "particularly", "like", "for", "with", "in", "about", "because", "if", "when", "where",
        "using", "without", "given", "assuming", "on", "at", "of", "to", "from", "that", "which", "who", "than", "during",
        "suddenly", "between", "by", "as", "while", "after", "before", "through", "into", "including", "since", "until",
    ]

    private var speaker: Speaker?
    private var parts: [String] = []
    private var lastTime = Date.distantPast
    private var asked: String?
    /// Claude saw no need to answer `asked`, so only a true continuation of it is added to it.
    private var skipped = false
    private var recent: [(text: String, time: Date)] = []

    public init() {}

    public mutating func add(_ line: Line, answerable: Bool) -> Decision {
        let words = TextTools.words(line.text)
        // "Mm-hmm" or "sure" from the user does not end the other side's turn.
        if line.speaker == .me, speaker != .me, words.count <= 3 { return .none(turn: "") }
        if line.speaker != speaker || line.began.timeIntervalSince(lastTime) > Self.gap {
            speaker = line.speaker
            parts = []
            asked = nil
            skipped = false
        }
        let previous = parts.last
        parts.append(line.text)
        lastTime = line.time
        guard answerable else { return .none(turn: "") }

        let turn = parts.joined(separator: " ")
        let own = QuestionDetector.question(in: line.text)
        let continues = Self.connectors.contains(words.first ?? "") && !(line.text.hasSuffix("?") && Self.standsAlone(words))

        if let before = asked, continues || own == nil && (!skipped || QuestionDetector.isStub(before)) {
            guard words.count >= 3 else { return .none(turn: "") }
            // A new sentence is added as one; only a continuation loses the full stop before it.
            let q = continues || QuestionDetector.isStub(before) ? Self.join(before, line.text) : before + " " + line.text
            asked = q
            skipped = false
            recent.append((q, line.time))
            return .revise(question: q, turn: turn)
        }
        // "Can you tell" + "me about your last project" is only a question once joined.
        let joined = asked == nil ? previous.flatMap { QuestionDetector.question(in: Self.join($0, line.text)) } : nil
        guard let q = own ?? joined else { return .none(turn: turn) }
        recent.removeAll { line.time.timeIntervalSince($0.time) > 60 }
        if recent.contains(where: { TextTools.repeats($0.text, q) }) { return .none(turn: "") }
        asked = q
        skipped = false
        recent.append((q, line.time))
        return .ask(question: q, turn: turn)
    }

    /// Records that a turn without a recognizable question was sent anyway.
    public mutating func sent(_ text: String) { asked = text; skipped = false }

    /// Records that Claude did not answer `question`, which is usually because it was meant for someone else.
    public mutating func skip(_ question: String) { if asked == question { skipped = true } }

    /// "Where do you work?" opens with a connector but is a question of its own.
    private static func standsAlone(_ w: [String]) -> Bool {
        w.count >= 3 && QuestionDetector.whWords.contains(w[0]) && QuestionDetector.auxiliaries.contains(w[1])
    }

    private static func join(_ a: String, _ b: String) -> String {
        let keep = b.hasPrefix("I ") || b.hasPrefix("I'")
        return a.trimmingCharacters(in: CharacterSet(charactersIn: ".?!,… ")) + " " + (keep ? b : b.prefix(1).lowercased() + b.dropFirst())
    }
}
