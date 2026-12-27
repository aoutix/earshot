import EarshotCore
import Foundation
import Observation

/// The lasting side of the conversation with Claude: files, pasted text, the chat, and notes of finished calls. Saved after
/// every change.
@MainActor @Observable final class ContextModel {
    private(set) var library = ContextLibrary()
    private(set) var reading: [String] = []
    private(set) var reply: String?
    var problem: String?

    /// Set by AppModel, which owns the conversation. Messages are named by their id.
    @ObservationIgnored var ask: ((String, _ message: UUID) async throws -> Assistant.Reply)?
    @ObservationIgnored var learned: (UUID) -> Void = { _ in }
    @ObservationIgnored var cancel: (UUID) -> Void = { _ in }
    @ObservationIgnored var cleared: () -> Void = {}
    @ObservationIgnored var changed: () -> Void = {}
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var asked: UUID?
    @ObservationIgnored private let file: URL
    @ObservationIgnored private var canSave = true
    @ObservationIgnored private var readingTask: Task<Void, Never>?

    init(file: URL = Session.home.appending(path: "Context/context.json"), oldNotes: UserDefaults? = nil) {
        self.file = file
        if FileManager.default.fileExists(atPath: file.path) {
            do { library = try JSONDecoder().decode(ContextLibrary.self, from: Data(contentsOf: file)) } catch {
                // Never overwrite something that could not be read.
                do {
                    try FileManager.default.moveItem(at: file, to: file.appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970))"))
                    problem = "The saved context could not be read. It was kept as a copy in \(file.deletingLastPathComponent().path)."
                } catch {
                    canSave = false
                    problem = "The saved context could not be read, so changes are not being saved. Check \(file.path)."
                }
            }
        } else if let old = oldNotes?.string(forKey: "about"), !old.isEmpty {
            _ = try? library.add(name: "My notes", text: old)
            save()
        }
    }

    /// Claude keeps the notes of a finished call, so a later one can build on it.
    func remember(notes: String, of date: Date) {
        guard library.size + notes.count <= ContextLibrary.limit else { return }
        // The newest calls matter most, and this list would otherwise grow for ever.
        let calls = library.chat.filter { $0.role == .call }
        if calls.count >= 30 { library.chat.removeAll { $0.id == calls[0].id } }
        library.chat.append(ChatMessage(role: .call, text: "Call on \(date.formatted(date: .abbreviated, time: .shortened))\n\n\(notes)"))
        save()
    }

    var summary: String {
        let n = library.items.filter(\.enabled).count, m = library.chat.contains { $0.role == .user }
        if library.isEmpty { return "Add context: résumé, agenda, product facts" }
        return (n == 0 ? "" : n == 1 ? "1 document" : "\(n) documents") + (n > 0 && m ? " and " : "") + (m ? "your chat" : "") + " in context"
    }

    func add(_ urls: [URL]) {
        problem = nil
        let local = urls.filter(\.isFileURL), (files, left) = FileText.expand(local)
        if local.count < urls.count { problem = "Earshot does not open links. Save the page as a PDF and add that." }
        guard !files.isEmpty else { return }
        reading += files.map(\.lastPathComponent)
        let earlier = readingTask
        readingTask = Task {
            await earlier?.value
            var failures: [String] = []
            for f in files {
                guard !Task.isCancelled else { break }
                let work = Task.detached { Result { try FileText.read(f) } }
                let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
                guard !Task.isCancelled else { break }
                do { try insert(name: f.lastPathComponent, text: result.get(), source: f.standardizedFileURL.path) } catch {
                    failures.append((error as? ContextError ?? .unreadable(f.lastPathComponent)).localizedDescription)
                }
                if let i = reading.firstIndex(of: f.lastPathComponent) { reading.remove(at: i) }
            }
            if left > 0 { failures.append("Only the first \(FileText.folderLimit) files of a folder are read. \(left) were left out.") }
            if !failures.isEmpty { problem = failures.prefix(3).joined(separator: "\n") + (failures.count > 3 ? "\n…and \(failures.count - 3) more." : "") }
        }
    }

    func stopReading() {
        readingTask?.cancel()
        readingTask = nil
        reading = []
    }

    private func insert(name: String, text: String, source: String? = nil) throws {
        var copy = library
        let name = try copy.add(name: name, text: text, source: source)
        let words = copy.items.first { $0.name == name }?.words ?? 0
        copy.chat.append(ChatMessage(role: .event, text: "Added \(name) (\(words.formatted()) \(words == 1 ? "word" : "words"))"))
        library = copy
        save()
    }

    func send(_ message: String) {
        let message = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty, reply == nil else { return }
        problem = nil
        // A long paste is a document, not something to reply to.
        if message.count > 2500 {
            let title = message.prefix(while: { !$0.isNewline }).prefix(40)
            do { try insert(name: "Pasted: \(title)", text: message) } catch { problem = error.localizedDescription }
            return
        }
        guard library.size + message.count <= ContextLibrary.limit else { problem = ContextError.tooLarge("This message").localizedDescription; return }
        let question = ChatMessage(role: .user, text: message), id = question.id
        library.chat.append(question)
        save()
        reply = ""
        asked = id
        task = Task {
            var text = "", inConversation = false
            do {
                // Files dropped just before belong to the question.
                while !reading.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
                guard let answer = try await ask?(message, id) else { return }
                inConversation = answer.inConversation
                for try await e in answer.events {
                    try Task.checkCancellation()
                    switch e {
                    case .started: text = ""
                    case .text(let t): text += t
                    case .stopped(let reason, let detail) where reason == "refusal": throw AppError(detail ?? "Claude declined to answer this one.")
                    case .failed(let m): throw AppError(m)
                    default: break
                    }
                    reply = text
                }
                if text.isEmpty, !Task.isCancelled { throw AppError("the answer was empty.") }
            } catch {
                if !Task.isCancelled { problem = "Your message is saved, but Claude could not reply: \(error.localizedDescription)" }
            }
            // Nothing to add it to if the chat was cleared meanwhile.
            if !text.isEmpty, library.chat.contains(where: { $0.id == id }) {
                let m = ChatMessage(role: .claude, text: text)
                library.chat.append(m)
                if inConversation { learned(m.id) }
            }
            // A new chat may have been started and used in the meantime.
            guard asked == id else { return }
            asked = nil
            reply = nil
            save()
        }
    }

    func stopReply() {
        if let asked { cancel(asked) }
        task?.cancel()
    }

    func waitForReply() async { await task?.value }

    func setEnabled(_ on: Bool, _ item: ContextItem) {
        guard let i = library.items.firstIndex(where: { $0.id == item.id }) else { return }
        library.items[i].enabled = on
        if library.size > ContextLibrary.limit {
            library.items[i].enabled = false
            problem = ContextError.tooLarge(item.name).localizedDescription
        }
        save()
    }

    func remove(_ item: ContextItem) {
        library.items.removeAll { $0.id == item.id }
        save()
    }

    func remove(_ message: ChatMessage) {
        library.chat.removeAll { $0.id == message.id }
        save()
    }

    func clearChat() {
        stopReply()
        asked = nil
        reply = nil
        library.chat = []
        cleared()
        save()
    }

    func fillWithSample() {
        library.items = [ContextItem(name: "Resume.pdf", text: String(repeating: "word ", count: 540)),
                         ContextItem(name: "Job description.docx", text: String(repeating: "word ", count: 310)),
                         ContextItem(name: "Old pitch deck.pptx", text: String(repeating: "word ", count: 900), enabled: false)]
        library.chat = [ChatMessage(role: .event, text: "Added Resume.pdf (540 words)"),
                        ChatMessage(role: .user, text: "I'm meeting the head of platform. Keep answers short and mention the billing migration when it fits."),
                        ChatMessage(role: .claude, text: "Got it. I'll keep answers to a sentence or two and use the billing migration as your main example.\n\nWhich part did you own yourself: the design, the rollout, or both?")]
    }

    private func save() {
        defer { changed() }
        guard canSave else { return }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(library).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch { problem = "Your context could not be saved: \(error.localizedDescription)" }
    }
}
