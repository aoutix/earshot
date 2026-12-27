import AppKit
import EarshotCore
import SwiftUI

@MainActor @Observable final class PanelLayout {
    static let headerHeight: CGFloat = 46
    static let minHeight: CGFloat = 320
    var compact = false { didSet { if compact != oldValue { onCompact?(compact) } } }
    var showTranscript = false
    var focusRequests = 0
    @ObservationIgnored var onCompact: ((Bool) -> Void)?
    @ObservationIgnored var openSettings: () -> Void = {}
    @ObservationIgnored var openShortcuts: () -> Void = {}
    @ObservationIgnored var openContext: () -> Void = {}
    @ObservationIgnored var openSessions: () -> Void = {}
    @ObservationIgnored var hide: () -> Void = {}
}

/// A window that can take the keyboard while another app is in front. The menu bar then belongs to that other app, so the
/// editing keys are passed to the text field from here.
class KeyboardPanel: NSPanel {
    override var canBecomeKey: Bool { true }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let action: Selector? = switch (event.charactersIgnoringModifiers?.lowercased(), flags) {
        case ("a", .command): #selector(NSText.selectAll)
        case ("c", .command): #selector(NSText.copy(_:))
        case ("v", .command): #selector(NSText.paste)
        case ("x", .command): #selector(NSText.cut)
        case ("z", .command): Selector(("undo:"))
        case ("z", [.command, .shift]): Selector(("redo:"))
        case ("w", .command) where styleMask.contains(.closable): #selector(NSWindow.performClose)
        default: nil
        }
        if let action, firstResponder?.tryToPerform(action, with: self) == true { return true }
        return super.performKeyEquivalent(with: event)
    }
}

/// Floats above other windows and takes typing without pulling focus away from the call.
final class OverlayPanel: KeyboardPanel {

    init(content: NSView) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 440, height: 520),
                   styleMask: [.titled, .fullSizeContentView, .resizable, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        hidesOnDeactivate = false
        isMovableByWindowBackground = true
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        for b in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] { standardWindowButton(b)?.isHidden = true }
        appearance = NSAppearance(named: .darkAqua)
        isOpaque = false
        backgroundColor = .clear
        title = "Earshot"
        minSize = NSSize(width: 400, height: PanelLayout.minHeight)
        let glass = NSVisualEffectView()
        glass.material = .hudWindow
        glass.state = .active
        glass.blendingMode = .behindWindow
        content.translatesAutoresizingMaskIntoConstraints = false
        glass.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: glass.topAnchor), content.bottomAnchor.constraint(equalTo: glass.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: glass.leadingAnchor), content.trailingAnchor.constraint(equalTo: glass.trailingAnchor),
        ])
        contentView = glass
    }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    let model: AppModel
    let layout = PanelLayout()
    let hotKeys: HotKeys
    /// Off in the self-test, so it does not move the user's own window.
    private let remembersFrames: Bool
    private(set) var panel: OverlayPanel!
    private(set) var settingsWindow: NSWindow?
    private let settingsTab = SettingsTab()
    private(set) var contextWindow: NSWindow?
    private var expandedHeight: CGFloat = 520
    private var statusItem: NSStatusItem?

    init(model: AppModel, hotKeys: HotKeys, remembersFrames: Bool = true) {
        self.model = model
        self.hotKeys = hotKeys
        self.remembersFrames = remembersFrames
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.mainMenu = Self.menu(self)
        let host = NSHostingView(rootView: OverlayView(model: model, layout: layout, hotKeys: hotKeys))
        host.sizingOptions = []
        host.safeAreaRegions = []
        panel = OverlayPanel(content: host)
        if !remembersFrames || !panel.setFrameUsingName("Overlay") {
            let s = NSScreen.main?.visibleFrame ?? .zero
            panel.setFrameOrigin(NSPoint(x: s.maxX - panel.frame.width - 24, y: s.maxY - panel.frame.height - 24))
        }
        if panel.frame.height < PanelLayout.minHeight { panel.setContentSize(NSSize(width: panel.frame.width, height: 520)) }
        if remembersFrames { panel.setFrameAutosaveName("Overlay") }

        layout.onCompact = { [weak self] in self?.resize(compact: $0) }
        layout.openSettings = { [weak self] in self?.showSettings() }
        layout.hide = { [weak self] in self?.panel.orderOut(nil) }
        layout.openSessions = {
            try? FileManager.default.createDirectory(at: Session.folder, withIntermediateDirectories: true)
            NSWorkspace.shared.open(Session.folder)
        }
        layout.openShortcuts = { [weak self] in self?.openSettings(tab: "shortcuts") }
        layout.openContext = { [weak self] in self?.showContext() }
        hotKeys.perform = { [weak self] in self?.perform($0) }
        hotKeys.install()

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "ear", accessibilityDescription: "Earshot")
        item.button?.target = self
        item.button?.action = #selector(toggleVisible)
        statusItem = item
        panel.orderFrontRegardless()

        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.model.macWoke() }
        }
        if model.settings.alwaysListen { model.toggle() }
    }

    func applicationShouldHandleReopen(_ a: NSApplication, hasVisibleWindows: Bool) -> Bool { show(); return true }

    /// Finishes the transcript, the recording and the notes before quitting, out of sight and with a time limit.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard model.hasUnfinishedWork else { return .terminateNow }
        for w in NSApp.windows { w.orderOut(nil) }
        Task {
            await model.finish(within: 25)
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ n: Notification) { model.shutDown() }

    @objc func toggleVisible() { panel.isVisible ? panel.orderOut(nil) : show() }

    private func perform(_ action: OverlayAction) {
        switch action {
        case .toggleOverlay: toggleVisible()
        case .toggleListening: show(); model.toggle()
        case .reply: showAnswers(); model.ask(.reply)
        case .screen: showAnswers(); model.ask(.screen)
        case .followUps: showAnswers(); model.ask(.followUps)
        case .recap: showAnswers(); model.ask(.recap)
        case .ask:
            showAnswers()
            panel.makeKey()
            layout.focusRequests += 1
        case .collapse: show(); layout.compact.toggle()
        case .transcript:
            show()
            layout.compact = false
            layout.showTranscript.toggle()
        case .context: showContext()
        case .clear: model.clearAnswers()
        }
    }

    private func show() { panel.orderFrontRegardless() }

    private func showAnswers() {
        layout.showTranscript = false
        layout.compact = false
        show()
    }

    private func resize(compact: Bool) {
        var f = panel.frame
        let top = f.maxY
        if compact { expandedHeight = f.height }
        panel.minSize.height = compact ? PanelLayout.headerHeight : PanelLayout.minHeight
        panel.maxSize.height = compact ? PanelLayout.headerHeight : .greatestFiniteMagnitude
        let area = (panel.screen ?? NSScreen.main)?.visibleFrame ?? f
        f.size.height = compact ? PanelLayout.headerHeight : min(max(expandedHeight, PanelLayout.minHeight), area.height)
        // Open upwards when there is no room below.
        f.origin.y = compact ? top - f.height : max(area.minY, top - f.height)
        panel.setFrame(f, display: true, animate: true)
    }

    @objc func showSettings() { openSettings(tab: "general") }

    private func openSettings(tab: String) {
        settingsTab.name = tab
        if settingsWindow == nil {
            settingsWindow = window("Earshot Settings", NSSize(width: 560, height: 640), SettingsView(settings: model.settings, hotKeys: hotKeys, tab: settingsTab))
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: settingsWindow, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.model.settingsChanged() }
            }
        }
        NSApp.activate()
        settingsWindow?.orderFrontRegardless()
        settingsWindow?.makeKey()
    }

    @objc func showContext() {
        if contextWindow == nil {
            contextWindow = window("Context", NSSize(width: 820, height: 600), ContextView(context: model.context))
            if remembersFrames { contextWindow?.setFrameAutosaveName("Context") }
        }
        NSApp.activate()
        contextWindow?.orderFrontRegardless()
        contextWindow?.makeKey()
    }

    private func window<V: View>(_ title: String, _ size: NSSize, _ view: V) -> NSWindow {
        // macOS may refuse to bring the app forward for a shortcut pressed in another app. This kind of window can take
        // the keyboard regardless.
        let w = KeyboardPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .resizable, .miniaturizable, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        w.hidesOnDeactivate = false
        w.isFloatingPanel = false
        w.becomesKeyOnlyIfNeeded = false
        w.title = title
        w.isReleasedWhenClosed = false
        w.appearance = NSAppearance(named: .darkAqua)
        w.contentView = NSHostingView(rootView: view)
        w.setContentSize(size)
        w.center()
        return w
    }

    private static func menu(_ target: AppDelegate) -> NSMenu {
        let bar = NSMenu()
        func add(_ title: String, _ items: [NSMenuItem]) {
            let m = NSMenu(title: title), i = NSMenuItem()
            items.forEach(m.addItem)
            i.submenu = m
            bar.addItem(i)
        }
        let settings = NSMenuItem(title: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
        settings.target = target
        let context = NSMenuItem(title: "Context…", action: #selector(showContext), keyEquivalent: "k")
        context.target = target
        add("Earshot", [settings, context, .separator(), NSMenuItem(title: "Quit Earshot", action: #selector(NSApplication.terminate), keyEquivalent: "q")])
        // Text fields only get copy and paste when the menu has them.
        add("Edit", [
            NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"),
            NSMenuItem(title: "Cut", action: #selector(NSText.cut), keyEquivalent: "x"),
            NSMenuItem(title: "Copy", action: #selector(NSText.copy), keyEquivalent: "c"),
            NSMenuItem(title: "Paste", action: #selector(NSText.paste), keyEquivalent: "v"),
            NSMenuItem(title: "Select All", action: #selector(NSText.selectAll), keyEquivalent: "a"),
        ])
        add("Window", [NSMenuItem(title: "Close", action: #selector(NSWindow.performClose), keyEquivalent: "w")])
        return bar
    }
}
