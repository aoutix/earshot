import EarshotCore
import Foundation
import Security

enum Effort: String { case low, medium }

protocol ClaudeClient: AnyObject {
    /// Opens a conversation that remembers what was said in it.
    func open(system: String, model: String) throws -> ClaudeChat
    /// Asks one question outside any conversation.
    func once(_ prompt: Prompt, system: String, model: String, effort: Effort) -> AsyncThrowingStream<ClaudeEvent, Error>
    /// Ends everything, including answers in progress. For quitting.
    func shutDown()
}

/// A running conversation. It takes one message at a time.
protocol ClaudeChat: AnyObject, Sendable {
    var isAlive: Bool { get }
    /// `over` is called once the conversation can take the next message, which after `interrupt` is a moment later.
    func send(_ prompt: Prompt, over: @escaping @Sendable () -> Void) -> AsyncThrowingStream<ClaudeEvent, Error>
    func interrupt()
    func close()
}

/// The conversation itself ended, as opposed to one answer failing. Asking again in a new one is safe.
struct ChatEnded: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

// MARK: - Claude Code

/// Answers through the Claude Code already signed in on this Mac, so no API key is needed. Each conversation is one
/// process with no tools and no saved session.
final class ClaudeCodeClient: ClaudeClient, @unchecked Sendable {
    static var path: String? {
        let home = NSHomeDirectory()
        return ["\(home)/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude", "\(home)/.claude/local/claude"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private struct Weak { weak var chat: ClaudeCodeChat? }
    private let lock = NSLock()
    private var chats: [Weak] = []
    private let directory: URL

    init(directory: URL) {
        self.directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Left behind only if the app was force-quit.
        for f in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        where f.lastPathComponent.hasPrefix("instructions-") { try? FileManager.default.removeItem(at: f) }
    }

    func open(system: String, model: String) throws -> ClaudeChat { try start(system, model, .low) }

    private func start(_ system: String, _ model: String, _ effort: Effort) throws -> ClaudeCodeChat {
        guard let path = Self.path else {
            throw AppError("Claude Code was not found. Install it, or switch to an API key in Settings.")
        }
        let chat = try ClaudeCodeChat(path: path, directory: directory, system: system, model: model, effort: effort)
        lock.withLock {
            chats.removeAll { $0.chat?.isAlive != true }
            chats.append(Weak(chat: chat))
        }
        return chat
    }

    func once(_ prompt: Prompt, system: String, model: String, effort: Effort) -> AsyncThrowingStream<ClaudeEvent, Error> {
        do {
            let chat = try start(system, model, effort), events = chat.send(prompt) { chat.close() }
            return AsyncThrowingStream { continuation in
                let task = Task {
                    do {
                        for try await e in events { continuation.yield(e) }
                        continuation.finish()
                    } catch { continuation.finish(throwing: error) }
                }
                continuation.onTermination = { reason in
                    if case .cancelled = reason { task.cancel(); chat.close() }
                }
            }
        } catch {
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }
    }

    func shutDown() {
        for c in lock.withLock({ chats.compactMap(\.chat) }) { c.close() }
    }
}

private final class ClaudeCodeChat: ClaudeChat, @unchecked Sendable {
    private struct Turn {
        let continuation: AsyncThrowingStream<ClaudeEvent, Error>.Continuation
        let over: @Sendable () -> Void
        let watchdog: DispatchWorkItem
    }

    private let process = Process(), input = Pipe(), output = Pipe(), errors = Pipe()
    private let systemFile: URL
    private let lock = NSLock()
    private let writing = DispatchQueue(label: "earshot.claude.write", qos: .userInitiated)
    private var stderrText = Data()
    private var turn: Turn?
    private var ended = false

    init(path: String, directory: URL, system: String, model: String, effort: Effort) throws {
        // A file, because the context can be longer than an argument may be, and arguments are visible to other programs.
        let systemFile = directory.appending(path: "instructions-\(UUID().uuidString).txt")
        self.systemFile = systemFile
        guard FileManager.default.createFile(atPath: systemFile.path, contents: Data(system.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw AppError("Earshot could not write to \(directory.path).")
        }
        process.executableURL = URL(fileURLWithPath: path)
        process.currentDirectoryURL = directory
        process.arguments = [
            "-p", "--model", model, "--effort", effort.rawValue, "--system-prompt-file", systemFile.path,
            "--tools", "", "--strict-mcp-config", "--setting-sources", "", "--disable-slash-commands",
            "--no-session-persistence", "--input-format", "stream-json", "--output-format", "stream-json",
            "--include-partial-messages", "--verbose",
        ]
        let env = ProcessInfo.processInfo.environment
        process.environment = [
            "HOME": NSHomeDirectory(), "USER": NSUserName(), "LOGNAME": NSUserName(),
            "PATH": "\(NSHomeDirectory())/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
            "TMPDIR": env["TMPDIR"] ?? NSTemporaryDirectory(), "LANG": env["LANG"] ?? "en_US.UTF-8",
        ]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        process.terminationHandler = { _ in try? FileManager.default.removeItem(at: systemFile) }
        errors.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; try? h.close(); return }
            self?.lock.withLock { self?.stderrText.append(d) }
        }
        let splitter = Box(LineSplitter())
        output.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty {
                h.readabilityHandler = nil
                try? h.close()
                splitter.value.flush().map { self?.handle($0) }
                self?.finish()
                return
            }
            splitter.value.add(d).forEach { self?.handle($0) }
        }
        do { try process.run() } catch { try? FileManager.default.removeItem(at: systemFile); throw error }
    }

    var isAlive: Bool { lock.withLock { !ended } && process.isRunning }

    func send(_ prompt: Prompt, over: @escaping @Sendable () -> Void) -> AsyncThrowingStream<ClaudeEvent, Error> {
        AsyncThrowingStream { continuation in
            let watchdog = DispatchWorkItem { [weak self] in
                self?.finish(AppError("Claude took too long to answer."))
                self?.close()
            }
            let accepted = lock.withLock {
                guard !ended, turn == nil else { return false }
                turn = Turn(continuation: continuation, over: over, watchdog: watchdog)
                return true
            }
            guard accepted else {
                continuation.finish(throwing: ChatEnded(message: "Claude Code stopped before answering."))
                over()
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 120, execute: watchdog)
            write(["type": "user", "message": ["role": "user", "content": prompt.contentBlocks(caching: false)] as [String: Any]])
        }
    }

    func interrupt() {
        guard lock.withLock({ turn != nil }) else { return }
        write(["type": "control_request", "request_id": UUID().uuidString, "request": ["subtype": "interrupt"]])
    }

    func close() {
        if process.isRunning { process.terminate() }
        try? FileManager.default.removeItem(at: systemFile)
        finish()
    }

    /// Away from the reader, because a screenshot is larger than a pipe holds.
    private func write(_ object: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: object) else { return }
        data.append(0x0A)
        writing.async { [input, data] in try? input.fileHandleForWriting.write(contentsOf: data) }
    }

    private func handle(_ line: Data) {
        guard let e = ClaudeEventParser.claudeCode(line) else { return }
        switch e {
        case .finished: endTurn { $0.yield(.finished); $0.finish() }
        case .failed(let m): endTurn { $0.finish(throwing: AppError(m)) }
        default: _ = lock.withLock { turn }?.continuation.yield(e)
        }
    }

    private func endTurn(_ close: (AsyncThrowingStream<ClaudeEvent, Error>.Continuation) -> Void) {
        guard let t = lock.withLock({ defer { turn = nil }; return turn }) else { return }
        t.watchdog.cancel()
        close(t.continuation)
        t.over()
    }

    /// The process is gone or going.
    private func finish(_ error: Error? = nil) {
        let text = lock.withLock { ended = true; return String(decoding: stderrText.suffix(600), as: UTF8.self) }
            .trimmingCharacters(in: .whitespacesAndNewlines)
        endTurn { $0.finish(throwing: error ?? ChatEnded(message: text.isEmpty ? "Claude Code stopped before answering." : text)) }
    }
}

private final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ v: T) { value = v }
}

// MARK: - Claude API

/// Calls the Messages API directly. There is no official Swift SDK, so this is plain HTTP.
final class ClaudeAPIClient: ClaudeClient {
    private let key: String
    init(key: String) { self.key = key }

    func shutDown() {}
    func open(system: String, model: String) -> ClaudeChat { ClaudeAPIChat(client: self, system: system, model: model) }

    func once(_ prompt: Prompt, system: String, model: String, effort: Effort) -> AsyncThrowingStream<ClaudeEvent, Error> {
        stream([["role": "user", "content": prompt.contentBlocks(caching: true)]], system: system, model: model, effort: effort)
    }

    static func body(_ messages: [[String: Any]], system: String, model: String, effort: Effort) -> [String: Any] {
        var body: [String: Any] = [
            "model": model, "max_tokens": 16000, "stream": true,
            "output_config": ["effort": effort.rawValue],
            "system": [["type": "text", "text": system, "cache_control": ["type": "ephemeral"]] as [String: Any]],
            "messages": messages,
        ]
        // If a safety check declines a question, the API retries it on another model. Haiku has no such fallback.
        if !model.contains("haiku") { body["fallbacks"] = "default" }
        return body
    }

    fileprivate func stream(_ messages: [[String: Any]], system: String, model: String, effort: Effort) -> AsyncThrowingStream<ClaudeEvent, Error> {
        let data = try? JSONSerialization.data(withJSONObject: Self.body(messages, system: system, model: model, effort: effort))
        return AsyncThrowingStream { continuation in
            let task = Task { [key] in
                do {
                    var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!, timeoutInterval: 60)
                    request.httpMethod = "POST"
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    request.setValue(key, forHTTPHeaderField: "x-api-key")
                    request.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
                    if !model.contains("haiku") {
                        request.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta")
                    }
                    request.httpBody = data

                    for attempt in 0... {
                        let (bytes, response) = try await URLSession.shared.bytes(for: request)
                        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                        if status == 200 {
                            for try await line in bytes.lines where line.hasPrefix("data:") {
                                guard let e = ClaudeEventParser.api(Data(line.dropFirst(5).utf8)) else { continue }
                                if case .failed(let m) = e { throw AppError(m) }
                                continuation.yield(e)
                            }
                            break
                        }
                        if attempt < 2, status == 429 || status >= 500 {
                            try await Task.sleep(for: .seconds(1 << attempt))
                            continue
                        }
                        var data = Data()
                        for try await b in bytes { data.append(b) }
                        throw AppError(status == 401 ? "The API key was not accepted. Check it in Settings."
                            : ClaudeEventParser.errorMessage(data) ?? "The Claude API returned error \(status).")
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// The API keeps nothing between requests, so the messages are kept here and sent along. The part that was sent before is
/// marked for caching, which makes Claude pick up where it was instead of reading it again.
private final class ClaudeAPIChat: ClaudeChat, @unchecked Sendable {
    private let client: ClaudeAPIClient, system: String, model: String
    private let lock = NSLock()
    private var messages: [[String: Any]] = []
    private var task: Task<Void, Never>?
    private var closed = false

    init(client: ClaudeAPIClient, system: String, model: String) {
        self.client = client
        self.system = system
        self.model = model
    }

    var isAlive: Bool { lock.withLock { !closed } }

    func send(_ prompt: Prompt, over: @escaping @Sendable () -> Void) -> AsyncThrowingStream<ClaudeEvent, Error> {
        let content = prompt.contentBlocks(caching: false)
        let outgoing = lock.withLock {
            var marked = content
            marked[marked.count - 1]["cache_control"] = ["type": "ephemeral"]
            defer { messages.append(["role": "user", "content": content]) }
            return messages + [["role": "user", "content": marked]]
        }
        let events = client.stream(outgoing, system: system, model: model, effort: .low)
        return AsyncThrowingStream { continuation in
            let task = Task {
                var text = "", failure: Error?
                do {
                    for try await e in events {
                        if case .text(let t) = e { text += t }
                        if case .started = e { text = "" }
                        continuation.yield(e)
                    }
                } catch { failure = error }
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    lock.withLock { messages.append(["role": "assistant", "content": text]) }
                }
                over()
                continuation.finish(throwing: failure)
            }
            lock.withLock { self.task = task }
        }
    }

    func interrupt() { lock.withLock { task }?.cancel() }
    func close() { lock.withLock { closed = true }; interrupt() }
}

/// The API key is kept in the login keychain, never in preferences or on disk.
enum KeyStore {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "Earshot", kSecAttrAccount as String: "anthropic-api-key",
    ]

    static func load() -> String? {
        var q = query
        q[kSecReturnData as String] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(decoding: d, as: UTF8.self)
    }

    @discardableResult static func save(_ key: String) -> Bool {
        SecItemDelete(query as CFDictionary)
        guard !key.isEmpty else { return true }
        var q = query
        q[kSecValueData as String] = Data(key.utf8)
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }
}
