import AppKit
import EarshotCore
import SwiftUI

/// Command-line entry points for checking the whole pipeline without a microphone or a call.
@MainActor enum Developer {
    /// `--simulate them.aiff [me.aiff]` plays recordings in real time through the same path a live call takes.
    static func simulate(_ paths: [String]) {
        setvbuf(stdout, nil, _IONBF, 0)
        let settings = Settings(store: UserDefaults(suiteName: "local.earshot.simulate")!)
        settings.connection = .claudeCode
        settings.keepAudio = ProcessInfo.processInfo.environment["EARSHOT_KEEP_AUDIO"] != nil
        settings.language = "en-IN"
        let context = ContextModel()
        let model = AppModel(settings: settings, context: context)
        let begin = Date()
        model.log = { print(String(format: "%6.2f  %@", Date().timeIntervalSince(begin), $0)) }
        let sources = zip([Speaker.them, .me], paths).map { ($0, FileSource(URL(fileURLWithPath: $1))) }
        model.testSources = sources
        run {
            await model.start()
            if let p = model.problem { print("PROBLEM", p); exit(1) }
            model.log?("listening")
            while !sources.allSatisfy({ $0.1.finished }) { try? await Task.sleep(for: .milliseconds(100)) }
            try? await Task.sleep(for: .seconds(2))
            await model.waitForAnswers()
            model.log?("ON SCREEN: \(model.visibleCards.map(\.request.title))")
            for r in [Request.reply, .followUps, .recap] { model.ask(r) }
            await model.waitForAnswers()
            await model.stop()
            model.log?("stopped")
            await model.waitForAnswers()
            print("saved to", model.sessionFolder?.path ?? "-")
            model.shutDown()
            if let p = model.problem { print("PROBLEM", p); exit(1) }
        }
    }

    /// `--context file... [-- message...]` adds files to the context, sends each message to the chat, and prints the result.
    static func context(_ arguments: [String]) {
        setvbuf(stdout, nil, _IONBF, 0)
        let split = arguments.firstIndex(of: "--") ?? arguments.count
        let settings = Settings(store: UserDefaults(suiteName: "local.earshot.simulate")!)
        settings.connection = .claudeCode
        let context = ContextModel(), model = AppModel(settings: settings, context: context)
        run {
            context.add(arguments[..<split].map { URL(fileURLWithPath: $0) })
            while !context.reading.isEmpty { try? await Task.sleep(for: .milliseconds(20)) }
            if let p = context.problem { print("PROBLEM", p) }
            for m in arguments.dropFirst(split + 1) {
                context.send(m)
                await context.waitForReply()
                if let p = context.problem { print("PROBLEM", p) }
            }
            for i in context.library.items { print("ITEM \(i.name): \(i.text.prefix(300).replacingOccurrences(of: "\n", with: " / "))") }
            for m in context.library.chat { print("\(m.role.rawValue.uppercased()): \(m.text)") }
            model.shutDown()
        }
    }

    /// `--ask-image picture.png` sends a picture the way "My screen" does.
    static func askImage(_ paths: [String]) {
        guard let path = paths.first, let image = NSImage(contentsOfFile: path)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            print("usage: --ask-image picture.png"); exit(2)
        }
        run {
            let client = ClaudeCodeClient(directory: Session.home.appending(path: "Workspace"))
            do {
                let prompt = Prompts.build(.screen, lines: [], imageJPEG: try ScreenReader.jpeg(image))
                for try await e in client.once(prompt, system: Prompts.system(context: ""), model: Settings.models[0].id, effort: .low) {
                    if case .text(let t) = e { print(t, terminator: "") }
                }
                print()
            } catch { print("ERROR", error.localizedDescription); exit(1) }
            client.shutDown()
        }
    }

    /// `--snapshot folder` renders the interface in its main states to PNG files.
    static func snapshot(_ paths: [String]) {
        guard let folder = paths.first else { print("usage: --snapshot folder"); exit(2) }
        func save<V: View>(_ name: String, _ size: CGSize, _ view: V) async {
            let host = NSHostingView(rootView: view.background(Color(white: 0.13)))
            host.sizingOptions = []
            let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -4000, y: 0), size: size), styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = host
            window.orderBack(nil)
            try? await Task.sleep(for: .milliseconds(400))
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appending(path: name + ".png"))
            window.orderOut(nil)
        }
        run {
            let size = CGSize(width: 440, height: 520)
            let settings = Settings(store: UserDefaults(suiteName: "local.earshot.simulate")!)
            let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            let context = ContextModel(file: temporary.appending(path: "a.json")), keys = HotKeys(store: UserDefaults(suiteName: "local.earshot.simulate")!)
            let idle = AppModel(settings: settings, context: context), live = AppModel(settings: settings, context: context)
            await save("idle", size, OverlayView(model: idle, layout: PanelLayout(), hotKeys: keys))
            live.fillWithSample()
            await save("answers", size, OverlayView(model: live, layout: PanelLayout(), hotKeys: keys))
            await save("narrow", CGSize(width: 400, height: 520), OverlayView(model: live, layout: PanelLayout(), hotKeys: keys))
            let transcript = PanelLayout(), compact = PanelLayout()
            transcript.showTranscript = true
            compact.compact = true
            await save("transcript", size, OverlayView(model: live, layout: transcript, hotKeys: keys))
            await save("compact", CGSize(width: 440, height: PanelLayout.headerHeight), OverlayView(model: live, layout: compact, hotKeys: keys))
            idle.showSampleProblem()
            await save("problem", size, OverlayView(model: idle, layout: PanelLayout(), hotKeys: keys))
            await save("settings", CGSize(width: 560, height: 640), SettingsView(settings: settings, hotKeys: keys, tab: SettingsTab()))
            await save("shortcuts", CGSize(width: 560, height: 700), SettingsView(settings: settings, hotKeys: keys, tab: SettingsTab("shortcuts")))
            let wide = CGSize(width: 820, height: 560)
            await save("context-empty", wide, ContextView(context: context))
            context.fillWithSample()
            await save("context", wide, ContextView(context: context))
            try? FileManager.default.removeItem(at: temporary)
        }
    }

    private static func run(_ work: @escaping @MainActor () async -> Void) {
        Task { @MainActor in await work(); exit(0) }
        NSApplication.shared.setActivationPolicy(.accessory)
        NSApplication.shared.run()
    }
}
