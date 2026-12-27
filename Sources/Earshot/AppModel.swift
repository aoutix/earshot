import AppKit
import EarshotCore
import Observation

struct Card: Identifiable, Equatable {
    enum State: Equatable { case waiting, streaming, done, failed(String) }
    let id = UUID()
    var request: Request
    var text = ""
    var state = State.waiting
    /// Automatic cards stay hidden until Claude has shown that it is not going to skip them.
    var visible: Bool
    /// The saved conversation it belongs to.
    var folder: URL?
}

@MainActor @Observable final class AppModel {
    enum Phase: Equatable { case idle, starting, listening, stopping }

    var settings: Settings
    let context: ContextModel
    private(set) var phase = Phase.idle
    private(set) var startedAt: Date?
    private(set) var lines: [Line] = []
    private(set) var partial: [Speaker: String] = [:]
    private(set) var cards: [Card] = []
    private(set) var sessionFolder: URL?
    private(set) var downloading = false
    private(set) var problem: String?
    private(set) var hint: String?
    private var trouble: [Speaker: String] = [:]

    @ObservationIgnored var log: ((String) -> Void)? { didSet { assistant.log = log } }
    /// Replaces the real microphone and system audio when simulating.
    @ObservationIgnored var testSources: [(Speaker, AudioSource)]?

    @ObservationIgnored private var session: Session?
    @ObservationIgnored private var active: [(speaker: Speaker, source: AudioSource, pipe: SpeechPipe)] = []
    @ObservationIgnored private var turns = TurnTracker()
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var cardRequests: [UUID: Request] = [:]
    @ObservationIgnored private var lastAuto: UUID?
    @ObservationIgnored private var pendingUpdate: UUID?
    @ObservationIgnored private var began: [Speaker: Date] = [:]
    @ObservationIgnored private var floorTask: Task<Void, Never>?
    @ObservationIgnored private var clientCache: (key: String, client: ClaudeClient)?
    @ObservationIgnored private var startTask: Task<Void, Never>?
    @ObservationIgnored private var hintTask: Task<Void, Never>?
    /// The user has pressed Start and not Stop, so "Always listen" may start again by itself.
    @ObservationIgnored private var wanted = false
    @ObservationIgnored private var lastHeard = Date()
    @ObservationIgnored private var quietTask: Task<Void, Never>?
    @ObservationIgnored private var again: Task<Void, Never>?
    /// With "Always listen", this much silence ends one conversation and begins the next.
    private static let quiet = ProcessInfo.processInfo.environment["EARSHOT_QUIET"].flatMap(Double.init) ?? 180
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private lazy var assistant = Assistant { [weak self] in
        guard let self else { throw CancellationError() }
        return try self.client()
    }
    @ObservationIgnored private var releaseTask: Task<Void, Never>?

    init(settings: Settings, context: ContextModel) {
        self.settings = settings
        self.context = context
        context.ask = { [weak self] message, id in
            guard let self else { throw CancellationError() }
            self.releaseWhenIdle()
            return try await self.assistant.ask(.prepare(message), id: id, model: self.settings.model, self.situation(message: id))
        }
        context.learned = { [weak self] in self?.assistant.learned($0) }
        context.cleared = { [weak self] in self?.assistant.forget() }
        context.cancel = { [weak self] in self?.assistant.cancel($0) }
        context.changed = { [weak self] in self?.settingsChanged() }
    }

    var notices: [String] { [problem, hint].compactMap { $0 } + trouble.values.sorted() }

    func dismiss(_ notice: String) {
        if problem == notice { problem = nil }
        if hint == notice { hint = nil; hintTask?.cancel() }
        for (k, v) in trouble where v == notice { trouble[k] = nil }
    }

    var visibleCards: [Card] { cards.filter(\.visible) }
    var isListening: Bool { phase == .listening }
    var isThinking: Bool { cards.contains { !$0.visible && $0.state == .waiting } }
    /// The words being spoken right now, or the last line.
    var caption: String {
        for s in [Speaker.them, .room, .me] { if let p = partial[s], !p.isEmpty { return p } }
        return lines.last?.text ?? ""
    }

    // MARK: Listening

    func toggle() {
        switch phase {
        case .idle:
            wanted = true
            again?.cancel()
            // Set here and not only in the task, so that a second press right after the first one cancels.
            phase = .starting
            startTask = Task { await start(entered: true) }
        case .starting:
            wanted = false
            startTask?.cancel()
        case .listening:
            wanted = false
            Task { await stop() }
        case .stopping: break
        }
    }

    /// Ends this conversation and begins the next one. Used by "Always listen" after a quiet spell, and after the Mac slept.
    func beginNext() async {
        guard phase == .listening else { return }
        await stop()
        guard phase == .idle, wanted else { return }
        phase = .starting
        startTask = Task { await start(entered: true, continuing: true) }
        await startTask?.value
        // The microphone or the speech service may be back in a moment.
        if phase == .idle { startAgain(after: 15) }
    }

    private func startAgain(after seconds: Double) {
        again?.cancel()
        again = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, !Task.isCancelled, self.wanted, self.settings.alwaysListen else { return }
            if self.phase == .listening { await self.beginNext(); return }
            guard self.phase == .idle else { return }
            self.phase = .starting
            await self.start(entered: true, continuing: true)
            if self.phase == .idle { self.startAgain(after: 15) }
        }
    }

    func macWoke() { if settings.alwaysListen { Task { await beginNext() } } }

    private func watchForQuiet() {
        quietTask?.cancel()
        lastHeard = Date()
        quietTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(min(5, Self.quiet / 2)))
                guard let self, !Task.isCancelled else { return }
                guard self.settings.alwaysListen, self.isListening, !self.lines.isEmpty, self.tasks.isEmpty,
                      Date().timeIntervalSince(self.lastHeard) > Self.quiet else { continue }
                self.log?("quiet, beginning the next conversation")
                // Not in this task, which stopping cancels.
                Task { await self.beginNext() }
                return
            }
        }
    }

    /// `continuing` keeps the answers on screen.
    func start(entered: Bool = false, continuing: Bool = false) async {
        guard entered || phase == .idle else { return }
        phase = .starting
        problem = nil
        hint = nil
        trouble = [:]
        session = nil
        sessionFolder = nil
        releaseTask?.cancel()
        // Notes for the previous call may still be on their way. They save themselves, so let them finish.
        if continuing { for c in cards.dropLast(20) where c.state != .waiting && c.state != .streaming { remove(c.id) } } else {
            for c in cards where c.request != .notes { remove(c.id) }
            cards = []
        }
        lines = []
        partial = [:]
        turns = TurnTracker()
        lastAuto = nil
        pendingUpdate = nil
        began = [:]
        generation += 1
        // After a quiet spell, Claude is only woken once someone speaks.
        if !continuing { warmUp() }
        do {
            defer { downloading = false }
            if testSources == nil, !(await Microphone.allowed()) {
                throw AppError("Earshot needs the microphone. Allow it in System Settings › Privacy & Security › Microphone.")
            }
            guard let locale = await SpeechSetup.locale(for: settings.language) else {
                throw AppError("Speech recognition is not available on this Mac.")
            }
            try await SpeechSetup.install(locale) { downloading = true }
            try Task.checkCancellation()
            let session = try Session()
            self.session = session
            sessionFolder = session.directory

            let sources: [(Speaker, AudioSource)] = testSources
                ?? (settings.mode == .call ? [(.them, SystemAudio()), (.me, Microphone())] : [(.room, Microphone())])
            for (speaker, source) in sources {
                let pipe = SpeechPipe(locale: locale, recording: settings.keepAudio ? session.recording(speaker) : nil, handlers: .init(
                    partial: { [weak self] in self?.speaking($0, by: speaker) },
                    final: { [weak self] in self?.heard($0, from: speaker) },
                    failed: { [weak self] in
                        self?.problem = "Transcription stopped: \($0)"
                        self?.startAgain(after: 10)
                    }))
                try await pipe.start()
                active.append((speaker, source, pipe))
                try Task.checkCancellation()
                try source.start({ [weak pipe] in pipe?.feed($0) }, trouble: { [weak self] text in
                    MainActor.assumeIsolated { self?.trouble[speaker] = text }
                })
            }
            startedAt = session.started
            phase = .listening
            watchForSilence()
            watchForQuiet()
        } catch {
            await tearDown()
            if !(error is CancellationError), !Task.isCancelled { problem = error.localizedDescription }
            session?.discardIfEmpty()
            session = nil
            sessionFolder = nil
            phase = .idle
            releaseWhenIdle()
        }
    }

    func stop() async {
        guard phase == .listening else { return }
        phase = .stopping
        await tearDown()
        phase = .idle
        startedAt = nil
        hint = nil
        releaseWhenIdle()
        if lines.isEmpty { session?.discardIfEmpty() }
        if lines.map({ TextTools.words($0.text).count }).reduce(0, +) >= 25 { ask(.notes) }
    }

    var hasUnfinishedWork: Bool { phase != .idle || !noteTasks.isEmpty }
    private var noteTasks: [Task<Void, Never>] { cardRequests.filter { $0.value == .notes }.compactMap { tasks[$0.key] } }

    /// Stops listening and waits for the notes, for at most `seconds`.
    func finish(within seconds: Double) async {
        startTask?.cancel()
        let done = Flag()
        Task {
            while phase == .starting || phase == .stopping { try? await Task.sleep(for: .milliseconds(50)) }
            await stop()
            for t in noteTasks { await t.value }
            done.set()
        }
        let deadline = Date().addingTimeInterval(seconds)
        while !done.isSet, Date() < deadline { try? await Task.sleep(for: .milliseconds(50)) }
    }

    func shutDown() {
        for a in active { a.source.stop() }
        assistant.close()
        clientCache?.client.shutDown()
    }

    private func tearDown() async {
        hintTask?.cancel()
        floorTask?.cancel()
        quietTask?.cancel()
        let ending = active
        active = []
        for a in ending { a.source.stop() }
        // Flush the pipes together, so a slow one does not hold up the other.
        await withTaskGroup(of: Void.self) { g in for a in ending { g.addTask { await a.pipe.stop() } } }
        partial = [:]
        trouble = [:]
    }

    /// macOS gives silence, not an error, when system audio is not permitted. Say so when it looks like that.
    private func watchForSilence() {
        hintTask?.cancel()
        guard testSources == nil, let them = active.first(where: { $0.speaker == .them })?.pipe else { return }
        hintTask = Task { [weak self] in
            var silentWhilePlaying = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self, !Task.isCancelled else { return }
                if them.hasHeardSound { self.hint = nil; return }
                silentWhilePlaying = SystemAudio.somethingIsPlaying ? silentWhilePlaying + 1 : 0
                if silentWhilePlaying >= 5 {
                    self.hint = "Something is playing but Earshot hears nothing. If it isn't muted, allow Earshot under System Settings › Privacy & Security › Screen & System Audio Recording."
                }
            }
        }
    }

    private func speaking(_ text: String, by speaker: Speaker) {
        if !text.isEmpty, (partial[speaker] ?? "").isEmpty { began[speaker] = Date() }
        partial[speaker] = text
        guard !text.isEmpty else { return }
        lastHeard = Date()
        floorTask?.cancel()
    }

    private func heard(_ text: String, from speaker: Speaker) {
        partial[speaker] = ""
        let line = Line(speaker: speaker, text: text, began: began[speaker])
        began[speaker] = nil
        if speaker == .me, EchoFilter.isEcho(line, lines: lines, theirPartial: partial[.them] ?? "") {
            log?("echo dropped: \(text)")
            return
        }
        lines.append(line)
        lastHeard = Date()
        if settings.alwaysListen { warmUp() }
        session?.add(line)
        log?("\(speaker.label): \(text)")
        floorTask?.cancel()

        switch turns.add(line, answerable: speaker != .me && settings.autoAnswer) {
        case .none(let turn):
            // They said something and are now waiting: it may need a reply even though it is not a question. In person
            // there is no telling who is speaking, so only do this on a call.
            guard speaker == .them, TextTools.words(turn).count >= 5 else { return }
            floorTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1.5))
                guard let self, !Task.isCancelled, self.isListening else { return }
                self.log?("waiting for a reply: \(text)")
                self.turns.sent(text)
                self.pendingUpdate = nil
                self.lastAuto = self.ask(.answer(question: text, turn: turn))
            }
        case .ask(let q, let turn):
            log?("question: \(q)")
            // An update of the previous answer may still arrive. It replaces that answer, not this one.
            pendingUpdate = nil
            lastAuto = ask(.answer(question: q, turn: turn))
        case .revise(let q, let turn):
            log?("revised: \(q)")
            let old = cards.first { $0.id == lastAuto }
            if let old, !old.visible { remove(old.id) }
            let updating = old?.visible == true
            if let p = pendingUpdate { remove(p); pendingUpdate = nil }
            let new = ask(.answer(question: q, turn: turn, updating: updating), replacing: updating ? old?.id : nil)
            // If Claude decides the addition changes nothing, the answer on screen stays the latest one.
            if !updating { lastAuto = new } else { pendingUpdate = new }
        }
    }

    // MARK: Asking Claude

    private func client() throws -> ClaudeClient {
        let apiKey = settings.connection == .apiKey ? (KeyStore.load() ?? "") : ""
        let key = settings.connection.rawValue + apiKey
        if let c = clientCache, c.key == key { return c.client }
        // Separate answers already on their way finish with the old connection.
        assistant.close()
        clientCache = nil
        let client: ClaudeClient
        switch settings.connection {
        case .claudeCode: client = ClaudeCodeClient(directory: Session.home.appending(path: "Workspace"))
        case .apiKey:
            guard !apiKey.isEmpty else { throw AppError("Add your Claude API key in Settings, or switch to your Claude Code login.") }
            client = ClaudeAPIClient(key: apiKey)
        }
        clientCache = (key, client)
        return client
    }

    private func situation(image: Data? = nil, message: UUID? = nil) -> Assistant.Situation {
        .init(lines: lines, call: generation, partial: partial.values.filter { !$0.isEmpty }.joined(separator: " "),
              library: context.library, image: image, message: message)
    }

    /// `replacing` stays on screen until the new answer has something to show.
    @discardableResult func ask(_ request: Request, replacing old: UUID? = nil) -> UUID {
        let card = Card(request: request, visible: !request.canSkip, folder: sessionFolder)
        cards.append(card)
        let id = card.id, model = settings.model
        var situation = situation()
        let wantsScreen = switch request {
        case .screen: true
        case .ask, .reply: settings.screenWithAsk
        case .answer: settings.screenWithAuto
        default: false
        }
        let owner = session, generation = generation
        cardRequests[id] = request
        tasks[id] = Task { [weak self] in
            // Kept here as well as in the card, so notes survive the card being cleared for the next call.
            var text = ""
            defer { self?.tasks[id] = nil; self?.cardRequests[id] = nil; self?.releaseWhenIdle() }
            do {
                if wantsScreen {
                    do { situation.image = try await ScreenReader.capture() } catch {
                        // An automatic answer is still useful without the picture; a request about the screen is not.
                        if request == .screen { throw error }
                        self?.problem = error.localizedDescription
                    }
                }
                guard let reply = try await self?.assistant.ask(request, id: id, model: model, situation) else { return }
                var ended = false
                for try await e in reply.events {
                    try Task.checkCancellation()
                    guard let self else { return }
                    switch e {
                    case .started:
                        text = ""
                        self.update(id) { $0.text = "" }
                    case .text(let t):
                        if text.isEmpty { self.log?("first words for: \(request.title)") }
                        text += t
                        self.update(id) { c in
                            c.text = text
                            c.state = .streaming
                            if !Prompts.mightBeSkip(c.text) { c.visible = true }
                        }
                        if let old, !Prompts.mightBeSkip(text), self.cards.contains(where: { $0.id == old }) {
                            self.remove(old)
                            if self.lastAuto == old { self.lastAuto = id }
                            if self.pendingUpdate == id { self.pendingUpdate = nil }
                        }
                    case .stopped(let reason, let detail):
                        ended = true
                        if reason == "refusal" { throw AppError(detail ?? "Claude declined to answer this one.") }
                        if reason == "max_tokens" { text += "\n\n(Cut off: the answer was too long.)"; self.update(id) { $0.text = text } }
                    case .failed(let m): throw AppError(m)
                    case .finished: ended = true
                    }
                }
                try Task.checkCancellation()
                guard ended else { throw AppError("The connection dropped before the answer was complete.") }
                guard let self else { return }
                if request.canSkip, Prompts.isSkip(text) {
                    self.log?("skipped: \(request.title)")
                    if case .answer(let q, _, updating: false) = request { self.turns.skip(q) }
                    self.remove(id)
                    return
                }
                guard !text.isEmpty else { throw AppError("Claude sent an empty answer. Try again.") }
                self.update(id) { $0.state = .done; $0.visible = true }
                self.log?("answer [\(request.title)]\n\(text)")
                // Asked while the session was still starting: it belongs to the one that has started since.
                let session = owner ?? (generation == self.generation ? self.session : nil)
                if request == .notes {
                    session?.save(notes: text)
                    self.context.remember(notes: text, of: session?.started ?? Date())
                } else {
                    session?.add(answer: text, title: request.title)
                    self.assistant.record(request.title, text, inConversation: reply.inConversation)
                }
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.log?("error: \(error.localizedDescription)")
                // An update that failed must not cost the user the answer they already have.
                if let old, self.cards.contains(where: { $0.id == old }) { self.remove(id); return }
                self.update(id) { $0.state = .failed(error.localizedDescription); $0.visible = true }
            }
        }
        return id
    }

    func retry(_ card: Card) {
        remove(card.id)
        ask(card.request)
    }

    func remove(_ id: UUID) {
        assistant.cancel(id)
        tasks[id]?.cancel()
        tasks[id] = nil
        cards.removeAll { $0.id == id }
    }

    private func update(_ id: UUID, _ change: (inout Card) -> Void) {
        guard let i = cards.firstIndex(where: { $0.id == id }) else { return }
        change(&cards[i])
    }

    func clearAnswers() {
        for c in cards where c.state != .waiting && c.state != .streaming { remove(c.id) }
    }

    /// Opens the conversation, so the first question does not have to wait for it.
    private func warmUp() { assistant.warmUp(model: settings.model, situation()) }

    /// After the context or the settings change. Outside a call it can wait for the next question.
    func settingsChanged() {
        if isListening { warmUp() }
    }

    /// A waiting Claude process uses a few hundred megabytes, so let it go when it has not been used for a while. The next
    /// question opens a new conversation with the files, the chat, the transcript and the answers so far.
    private func releaseWhenIdle() {
        releaseTask?.cancel()
        releaseTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(600))
            guard let self, !Task.isCancelled, self.phase == .idle || self.settings.alwaysListen, self.tasks.isEmpty, self.assistant.isIdle else { return }
            self.assistant.close()
        }
    }

    func waitForAnswers() async {
        while let t = tasks.values.first { await t.value; await Task.yield() }
    }

    func showSampleProblem() { problem = ScreenReader.denied.message }

    func fillWithSample() {
        phase = .listening
        startedAt = Date().addingTimeInterval(-754)
        lines = [
            Line(speaker: .them, text: "Thanks for joining. Let's talk about the API."),
            Line(speaker: .me, text: "Sounds good."),
            Line(speaker: .them, text: "How would you stop one customer from overloading it?"),
        ]
        partial = [.them: "And what happens when the limit is reached"]
        cards = [
            Card(request: .answer(question: "How would you stop one customer from overloading it?", turn: ""), text: """
            I'd give each customer a **token bucket**: they can burst for a moment, but their average rate stays capped.

            - Keep the counters in Redis, so every server sees the same limit
            - Return `429` with a `Retry-After` header when a bucket is empty
            - Set limits per plan, with a lower one for expensive endpoints
            """, state: .done, visible: true),
            Card(request: .followUps, text: """
            - What traffic do your biggest customers send at peak?
            - Do you already have limits at the gateway?
            """, state: .streaming, visible: true),
        ]
    }
}
