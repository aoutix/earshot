import AppKit
import Carbon.HIToolbox
import EarshotCore

/// `EARSHOT_HOME=folder Earshot --self-test them.aiff me.aiff` runs the real app, windows and shortcuts included, and works
/// it the way a person would. Only the audio is replaced. It ends by quitting in the middle of a call.
@MainActor enum SelfTest {
    private static var failures = 0
    private static let begin = Date()
    private static var opened = 0
    private static var separate = 0

    static func start(_ paths: [String]) {
        setvbuf(stdout, nil, _IONBF, 0)
        guard paths.count == 2, ProcessInfo.processInfo.environment["EARSHOT_HOME"] != nil else {
            print("usage: EARSHOT_HOME=folder Earshot --self-test them.aiff me.aiff"); exit(2)
        }
        let suite = "local.earshot.selftest"
        UserDefaults().removePersistentDomain(forName: suite)
        let store = UserDefaults(suiteName: suite)!
        let settings = Settings(store: store)
        settings.connection = .claudeCode
        settings.keepAudio = true
        settings.language = "en-IN"
        let app = NSApplication.shared
        let model = AppModel(settings: settings, context: ContextModel())
        let delegate = AppDelegate(model: model, hotKeys: HotKeys(store: store), remembersFrames: false)
        let always = ProcessInfo.processInfo.environment["EARSHOT_QUIET"] != nil
        if always { settings.alwaysListen = true }
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        model.log = {
            if $0 == "conversation opened" { opened += 1 }
            if $0.hasPrefix("asked separately") { separate += 1; print("       " + $0) }
        }
        func sources() -> [(Speaker, AudioSource)] { zip([Speaker.them, .me], paths).map { ($0, FileSource(URL(fileURLWithPath: $1))) } }
        if always { model.testSources = sources() }
        Task {
            try? await Task.sleep(for: .milliseconds(500))
            if always { await runAlways(delegate, model) } else { await run(delegate, model, sources) }
        }
        withExtendedLifetime(delegate) { app.run() }
    }

    private static func run(_ app: AppDelegate, _ model: AppModel, _ sources: () -> [(Speaker, AudioSource)]) async {
        let panel = app.panel!, layout = app.layout, keys = app.hotKeys
        check("overlay opens", panel.isVisible)
        check("macOS accepted every shortcut \(keys.refused.isEmpty ? "" : "\(keys.refused)")", keys.refused.isEmpty)

        press(.toggleOverlay)
        check("shortcut hides the overlay", !panel.isVisible)
        press(.toggleOverlay)
        check("shortcut shows the overlay", panel.isVisible)

        // Collapse and expand at the bottom of the screen.
        let area = panel.screen?.visibleFrame ?? .zero, home = panel.frame
        press(.collapse)
        check("collapses to the header", panel.frame.height == PanelLayout.headerHeight)
        panel.setFrameOrigin(NSPoint(x: home.minX, y: area.minY + 10))
        press(.collapse)
        check("expands inside the screen \(panel.frame)", area.contains(panel.frame) && panel.frame.height == home.height)
        panel.setFrame(home, display: true)
        press(.transcript)
        check("shows the transcript", layout.showTranscript)

        // Shortcuts are mostly pressed while another app is in front.
        var reached = 0
        if locked { print("       the screen is locked, so nothing can take the keyboard: those checks are skipped") }
        for i in 0..<6 where !locked {
            NSApp.deactivate()
            await pause(150)
            i % 2 == 0 ? app.showSettings() : app.showContext()
            let w = i % 2 == 0 ? app.settingsWindow : app.contextWindow
            for _ in 0..<20 where w?.isKeyWindow != true { await pause(50) }
            if w?.isKeyWindow == true { reached += 1 } else { print("       active \(NSApp.isActive), keyboard in \(NSApp.keyWindow?.title ?? "no window")") }
            w?.close()
        }
        if !locked { check("windows take the keyboard from another app, \(reached) of 6", reached == 6) }

        // The context chat, by typing.
        press(.context)
        if !locked { await until("context window takes the keyboard", 3) { app.contextWindow?.isKeyWindow == true } }
        await pause(400)
        if let w = app.contextWindow {
            focusText(in: w)
            type("End every answer with the word banana.", in: w)
            key(36, "\r", in: w)
        }
        await until("context chat accepts a typed message", 3) { model.context.library.chat.contains { $0.role == .user } }
        await until("Claude replies in the context chat", 30) { model.context.library.chat.contains { $0.role == .claude } }
        app.contextWindow?.close()

        // Asking, by typing in the overlay.
        press(.ask)
        if !locked { await until("overlay takes the keyboard", 3) { panel.isKeyWindow } }
        await pause(300)
        check("shortcut returns to the answers", !layout.showTranscript)
        type("something else", in: panel)
        if locked {
            await pause(300)
            // macOS only offers these keys to the window with the keyboard, so hand it over directly.
            let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: panel.windowNumber,
                                     context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0)
            check("the overlay handles editing keys", e.map(panel.performKeyEquivalent) == true)
        } else { key(0, "a", .command, in: panel) }
        type("What is two plus two? Use a digit.", in: panel)
        key(36, "\r", in: panel)
        await until("typed question becomes a card", 3) { model.visibleCards.last?.request == .ask("What is two plus two? Use a digit.") }
        await until("and is answered from the context", 30) {
            model.visibleCards.last.map { $0.state == .done && $0.text.contains("4") && $0.text.lowercased().contains("banana") } ?? false
        }
        press(.ask)
        await pause(200)
        type("Which sum did I just ask you? Reply with the digits.", in: panel)
        key(36, "\r", in: panel)
        await until("remembers the question before", 30) {
            model.visibleCards.last.map { $0.state == .done && $0.text.contains("2") && $0.request.title.hasPrefix("Which sum") } ?? false
        }
        check("all in one conversation", opened == 1 && separate == 0)
        press(.clear)
        check("answers can be cleared", model.cards.isEmpty)

        if !locked { await shortcuts(app, keys) }

        // Cancel while starting.
        model.testSources = sources()
        press(.toggleListening)
        check("shortcut starts listening", model.phase == .starting)
        press(.toggleListening)
        await until("starting can be cancelled", 10) { model.phase == .idle }
        check("a cancelled start is not an error \(model.notices)", model.notices.isEmpty)
        let left = (try? FileManager.default.contentsOfDirectory(at: Session.folder, includingPropertiesForKeys: nil)) ?? []
        print("       folders after cancelling: \(left.count)")
        await pause(1100)

        // A call, then a second one started while the notes for the first are being written.
        model.testSources = sources()
        press(.toggleListening)
        await until("listens", 10) { model.isListening }
        let first = model.sessionFolder
        await until("a spoken question is answered by itself", 40) {
            model.visibleCards.contains { if case .answer = $0.request { $0.state == .done } else { false } }
        }
        await until("the call has enough for notes", 40) { model.lines.reduce(0) { $0 + TextTools.words($1.text).count } >= 30 }
        press(.toggleListening)
        await until("stops", 8) { model.phase == .idle }
        check("notes begin", model.cards.contains { $0.request == .notes })
        await pause(1100)
        model.testSources = sources()
        press(.toggleListening)
        await until("a second call starts straight away", 10) { model.isListening }
        let second = model.sessionFolder
        check("in its own folder with no old cards", second != first && model.visibleCards.isEmpty)
        await until("notes for the first call are still saved", 60) { exists(first, "notes.md") }
        check("still the same conversation \(opened)", opened == 1)
        check("notes are part of the chat", model.context.library.chat.contains { $0.role == .call })
        await until("the second call has enough for notes", 40) { model.lines.reduce(0) { $0 + TextTools.words($1.text).count } >= 30 }

        print("SECOND \(second?.path ?? "-")")
        print(failures == 0 ? "PASSED, now quitting in the middle of the second call" : "FAILED \(failures)")
        // The way a person quits. Called from here directly, `terminate` would block the very task it waits for.
        app.showSettings()
        await pause(300)
        key(12, "q", .command, in: app.settingsWindow!)
    }

    /// With `EARSHOT_QUIET=seconds`: "Always listen", where nobody presses Start.
    private static func runAlways(_ app: AppDelegate, _ model: AppModel) async {
        await until("starts by itself", 10) { model.isListening }
        let first = model.sessionFolder
        await until("answers by itself", 40) { model.visibleCards.contains { $0.state == .done } }
        let answers = Set(model.visibleCards.map(\.id))
        await until("moves on to the next conversation after a quiet spell", 60) { model.isListening && model.sessionFolder != first }
        check("the answers stay on screen", answers.isSubset(of: model.cards.map(\.id)))
        await until("notes for the first conversation are saved", 30) { exists(first, "notes.md") }
        await until("hears the next conversation", 30) { !model.lines.isEmpty }
        model.macWoke()
        await until("carries on after sleep", 15) { model.isListening && model.lines.isEmpty }
        press(.toggleListening)
        await until("Stop stops it", 10) { model.phase == .idle }
        await pause(6000)
        check("and it stays stopped", model.phase == .idle)
        print(failures == 0 ? "PASSED" : "FAILED \(failures)")
        app.showSettings()
        await pause(300)
        key(12, "q", .command, in: app.settingsWindow!)
    }

    private static func shortcuts(_ app: AppDelegate, _ keys: HotKeys) async {
        app.layout.openShortcuts()
        await until("settings take the keyboard", 3) { app.settingsWindow?.isKeyWindow == true }
        await pause(500)
        guard let w = app.settingsWindow else { return }
        /// The button on the "Clear answers" row, the last one.
        func record() async -> Bool {
            let p = NSPoint(x: 447, y: (w.contentView?.bounds.height ?? 0) - 530)
            for t in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                if let e = NSEvent.mouseEvent(with: t, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) { NSApp.postEvent(e, atStart: false) }
            }
            await pause(250)
            return keys.isPaused
        }
        check("the recorder can be clicked", await record())
        key(7, "x", [.control, .option], in: w)
        await pause(200)
        check("records a new shortcut", keys.map[.clear]?.label == "⌃⌥X" && keys.refused[.clear] == nil)
        _ = await record()
        key(53, "\u{1b}", in: w)
        await pause(200)
        check("Esc keeps the old one", keys.map[.clear]?.label == "⌃⌥X")
        _ = await record()
        key(7, "x", in: w)
        await pause(200)
        check("a plain letter is refused", keys.map[.clear]?.label == "⌃⌥X")
        key(4, "h", [.control, .option], in: w)
        await pause(200)
        check("taking another action's keys moves them", keys.map[.clear]?.label == "⌃⌥H" && keys.map[.toggleOverlay] == nil)
        keys.reset()
        check("defaults come back", keys.map.isDefault && keys.refused.isEmpty)
        w.close()
    }

    // MARK: Tools

    private static let locked = (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] != nil

    private static func check(_ name: String, _ ok: Bool) {
        if !ok { failures += 1 }
        print(String(format: "%6.1f  %@  %@", Date().timeIntervalSince(begin), ok ? "ok  " : "FAIL", name))
    }

    private static func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }

    private static func until(_ name: String, _ seconds: Double, _ test: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !test(), Date() < end { await pause(50) }
        check(name, test())
    }

    private static func exists(_ folder: URL?, _ name: String) -> Bool {
        folder.map { FileManager.default.fileExists(atPath: $0.appending(path: name).path) } ?? false
    }

    /// Delivers the event macOS sends when a registered shortcut is pressed.
    private static func press(_ action: OverlayAction) {
        var event: EventRef?
        CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed), GetCurrentEventTime(), 0, &event)
        var id = EventHotKeyID(signature: 0x4541_5253, id: UInt32(OverlayAction.allCases.firstIndex(of: action)!))
        SetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), MemoryLayout<EventHotKeyID>.size, &id)
        SendEventToEventTarget(event, GetApplicationEventTarget())
    }

    private static func key(_ code: UInt16, _ s: String, _ flags: NSEvent.ModifierFlags = [], in w: NSWindow) {
        for t in [NSEvent.EventType.keyDown, .keyUp] {
            if let e = NSEvent.keyEvent(with: t, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: w.windowNumber, context: nil, characters: s, charactersIgnoringModifiers: s,
                                        isARepeat: false, keyCode: code) { NSApp.postEvent(e, atStart: false) }
        }
    }

    private static func type(_ s: String, in w: NSWindow) { for c in s { key(0, String(c), in: w) } }

    private static func focusText(in w: NSWindow) {
        func field(_ v: NSView) -> NSView? {
            if v is NSTextField || v is NSTextView, v.acceptsFirstResponder { return v }
            for s in v.subviews { if let f = field(s) { return f } }
            return nil
        }
        if let v = w.contentView.flatMap(field) { w.makeFirstResponder(v) }
    }
}
