import AppKit
import Carbon.HIToolbox
import EarshotCore

/// System-wide shortcuts. They work in every app and need no accessibility permission.
@MainActor @Observable final class HotKeys {
    private(set) var map: ShortcutMap
    /// Shortcuts macOS refused, with the reason.
    private(set) var refused: [OverlayAction: String] = [:]
    @ObservationIgnored var perform: (OverlayAction) -> Void = { _ in }
    @ObservationIgnored private var registered: [EventHotKeyRef] = []
    @ObservationIgnored private let store: UserDefaults
    private static weak var current: HotKeys?

    init(store: UserDefaults = .standard) {
        self.store = store
        map = store.data(forKey: "shortcuts").flatMap { try? JSONDecoder().decode(ShortcutMap.self, from: $0) } ?? ShortcutMap()
    }

    func install() {
        Self.current = self
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &id)
            MainActor.assumeIsolated {
                let all = OverlayAction.allCases
                if all.indices.contains(Int(id.id)) { HotKeys.current?.perform(all[Int(id.id)]) }
            }
            return noErr
        }, 1, &spec, nil, nil)
        resume()
    }

    /// While a shortcut is being recorded its keys must reach the recorder.
    func pause() {
        for r in registered { UnregisterEventHotKey(r) }
        registered = []
    }

    var isPaused: Bool { registered.isEmpty }

    func resume() {
        pause()
        refused = [:]
        let taken = Self.systemShortcuts()
        for (i, action) in OverlayAction.allCases.enumerated() {
            guard let s = map[action] else { continue }
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(s.keyCode, s.modifiers.rawValue, EventHotKeyID(signature: 0x4541_5253, id: UInt32(i)),
                                             GetApplicationEventTarget(), 0, &ref)
            if let ref, status == noErr { registered.append(ref) } else { refused[action] = "Another app is using these keys." }
            if NSWorkspace.shared.isVoiceOverEnabled, s.modifiers == [.control, .option] {
                refused[action] = "VoiceOver uses Control and Option for its own commands. Add Command or Shift."
            }
            if taken.contains(s) { refused[action] = "macOS uses these keys. Change one of them (System Settings › Keyboard › Keyboard Shortcuts)." }
        }
    }

    /// Returns the action that lost these keys, if any.
    @discardableResult func set(_ s: Shortcut?, for action: OverlayAction) -> OverlayAction? {
        let loser = map.set(s, for: action)
        saveAndApply()
        return loser
    }

    func reset() {
        map.reset()
        saveAndApply()
    }

    private func saveAndApply() {
        store.set(try? JSONEncoder().encode(map), forKey: "shortcuts")
        resume()
    }

    func help(_ title: String, _ action: OverlayAction) -> String { map[action].map { "\(title) (\($0.label))" } ?? title }

    private static func systemShortcuts() -> Set<Shortcut> {
        var out: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&out) == noErr, let list = out?.takeRetainedValue() as? [[String: Any]] else { return [] }
        return Set(list.compactMap { d in
            guard d[kHISymbolicHotKeyEnabled] as? Bool == true, let code = d[kHISymbolicHotKeyCode] as? Int,
                  let mods = d[kHISymbolicHotKeyModifiers] as? Int, code != 0xFFFF else { return nil }
            return Shortcut(keyCode: UInt32(code), modifiers: .init(rawValue: UInt32(mods) & 0x1B00), key: "")
        })
    }
}

extension Shortcut {
    init(_ event: NSEvent) {
        var m: Modifiers = []
        if event.modifierFlags.contains(.command) { m.insert(.command) }
        if event.modifierFlags.contains(.option) { m.insert(.option) }
        if event.modifierFlags.contains(.control) { m.insert(.control) }
        if event.modifierFlags.contains(.shift) { m.insert(.shift) }
        let code = UInt32(event.keyCode)
        let typed = event.characters(byApplyingModifiers: [])?.uppercased() ?? ""
        self.init(keyCode: code, modifiers: m, key: Self.named[code] ?? (typed.isEmpty ? "Key \(code)" : typed))
    }
}
