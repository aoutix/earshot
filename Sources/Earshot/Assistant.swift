import EarshotCore
import Foundation

/// The one continuing conversation with Claude. It opens with the user's context and then only hears what is new, so
/// nothing is read twice and earlier answers are remembered.
///
/// It can answer one thing at a time. A question that arrives while it is busy is answered by a second, separate Claude
/// that is given the whole picture, and the conversation is told about that answer afterwards.
@MainActor final class Assistant {
    struct Reply {
        let events: AsyncThrowingStream<ClaudeEvent, Error>
        /// False when the answer came from outside the conversation.
        let inConversation: Bool
    }

    struct Situation {
        var lines: [Line] = []
        var call = 0
        var partial = ""
        var library = ContextLibrary()
        var image: Data?
        /// The chat message being answered, which is therefore not news.
        var message: UUID?
    }

    private struct Turn {
        let id: UUID
        /// The conversation is free again in a moment, so waiting beats asking elsewhere.
        var brief: Bool
    }

    private let client: () throws -> ClaudeClient
    private var chat: ClaudeChat?
    private var model = ""
    private var knowledge = Knowledge(ContextLibrary())
    private var current: Turn?
    private var primed = false
    private var images = 0
    /// Answers so far, for when the conversation has to be started again, and those it has not heard about yet.
    private var answers: [(title: String, answer: String)] = []
    private var untold: [(title: String, answer: String)] = []
    var log: ((String) -> Void)?

    init(client: @escaping () throws -> ClaudeClient) { self.client = client }

    func ask(_ request: Request, id: UUID, model: String, _ s: Situation) async throws -> Reply {
        if request != .notes {
            while current?.brief == true { try await Task.sleep(for: .milliseconds(15)) }
        }
        try Task.checkCancellation()
        if request == .notes || current != nil {
            log?("asked separately: \(request.title)")
            let prompt = Prompts.build(request, lines: s.lines, partial: s.partial, imageJPEG: s.image)
            return Reply(events: try client().once(prompt, system: Prompts.system(context: s.library.rendered()), model: model,
                                                   effort: request == .notes ? .medium : .low), inConversation: false)
        }
        let first = try send(request, id: id, model: model, s)
        // A conversation can end while it waits, for instance during sleep. That is no reason to bother the user.
        return Reply(events: AsyncThrowingStream { continuation in
            let task = Task {
                var events = first, answered = false, again = true
                while true {
                    do {
                        for try await e in events {
                            if case .text = e { answered = true }
                            continuation.yield(e)
                        }
                        continuation.finish()
                    } catch let error as ChatEnded where !answered && again && !Task.isCancelled {
                        again = false
                        self.log?("conversation ended, starting again: \(error.message)")
                        self.close()
                        do { events = try self.send(request, id: id, model: model, s); continue } catch { continuation.finish(throwing: error) }
                    } catch {
                        // What it still knows is uncertain after an error, so the next question starts a new one.
                        if !Task.isCancelled { self.close() }
                        continuation.finish(throwing: error)
                    }
                    return
                }
            }
            continuation.onTermination = { reason in
                guard case .cancelled = reason else { return }
                task.cancel()
                Task { @MainActor in self.cancel(id) }
            }
        }, inConversation: true)
    }

    /// Stops an answer in the conversation. Call it before asking the question that replaces it.
    func cancel(_ id: UUID) {
        guard let c = current, c.id == id, !c.brief else { return }
        current?.brief = true
        chat?.interrupt()
        Task { [weak chat] in
            try? await Task.sleep(for: .seconds(2))
            // It did not react. Closing it frees the next question to start a new conversation.
            if self.current?.id == id, let chat, chat === self.chat { self.close() }
        }
    }

    /// Keeps an answer the user has seen, so a new conversation knows of it too.
    func record(_ title: String, _ answer: String, inConversation: Bool) {
        answers = Array((answers + [(title, answer)]).suffix(60))
        if !inConversation { untold.append((title, answer)) }
    }

    /// Marks a chat message as part of the conversation.
    func learned(_ message: UUID) { knowledge.learned(message) }

    /// Opens the conversation ahead of the first question, and has Claude read long material before it is needed.
    func warmUp(model: String, _ s: Situation) {
        guard current == nil, (try? openIfNeeded(model, s)) != nil else { return }
        // Before the first message the whole library is still unread.
        guard primed ? knowledge.newsSize(s.library) > 30_000 : s.library.size > 30_000, let chat else { return }
        let id = UUID()
        let prompt = Prompt(transcript: news(s), instruction: "Read this for later. Reply with only OK.")
        primed = true
        current = Turn(id: id, brief: true)
        let events = chat.send(prompt) { Task { @MainActor in self.free(id) } }
        Task { do { for try await _ in events {} } catch { self.close() } }
    }

    /// Ends the process. The next question opens a new conversation with everything that is worth keeping.
    func close() {
        chat?.close()
        chat = nil
        current = nil
    }

    func forget() {
        close()
        answers = []
        untold = []
    }

    var isIdle: Bool { current == nil }

    // MARK: Inside the conversation

    private func openIfNeeded(_ model: String, _ s: Situation) throws {
        if let chat, chat.isAlive, model == self.model, images < 40, knowledge.fits(s.library) { return }
        close()
        var opening = s.library
        opening.chat.removeAll { $0.id == s.message }
        chat = try client().open(system: Prompts.system(context: opening.rendered()), model: model)
        self.model = model
        knowledge = Knowledge(opening)
        untold = answers
        primed = false
        images = 0
        log?("conversation opened")
    }

    private func news(_ s: Situation) -> [String] {
        if let m = s.message { knowledge.learned(m) }
        let n = knowledge.news(s.library)
        return n.isEmpty ? [] : ["The user has added this material:\n\n" + n]
    }

    private func send(_ request: Request, id: UUID, model: String, _ s: Situation) throws -> AsyncThrowingStream<ClaudeEvent, Error> {
        try openIfNeeded(model, s)
        guard let chat else { throw ChatEnded(message: "Claude Code stopped before answering.") }
        if let m = s.message { knowledge.learned(m) }
        let news = knowledge.news(s.library), transcript = knowledge.transcript(s.lines, call: s.call)
        let prompt = Prompts.next(request, news: news, shown: untold, transcript: transcript, partial: s.partial,
                                  nothingSaid: s.lines.isEmpty && s.partial.isEmpty, imageJPEG: s.image)
        untold = []
        if s.image != nil { images += 1 }
        primed = true
        current = Turn(id: id, brief: false)
        return chat.send(prompt) { Task { @MainActor in self.free(id) } }
    }

    private func free(_ id: UUID) { if current?.id == id { current = nil } }
}
