import AppKit
import EarshotCore
import SwiftUI

// Writing to a Claude process that has just exited must be an error, not the end of the app.
signal(SIGPIPE, SIG_IGN)

@MainActor func launch() {
    let arguments = Array(CommandLine.arguments.dropFirst())
    let app = NSApplication.shared

    switch arguments.first {
    case "--simulate": Developer.simulate(Array(arguments.dropFirst()))
    case "--context": Developer.context(Array(arguments.dropFirst()))
    case "--ask-image": Developer.askImage(Array(arguments.dropFirst()))
    case "--snapshot": Developer.snapshot(Array(arguments.dropFirst()))
    case "--self-test": SelfTest.start(Array(arguments.dropFirst()))
    default:
        let delegate = AppDelegate(model: AppModel(settings: Settings(), context: ContextModel(oldNotes: .standard)), hotKeys: HotKeys())
        if arguments.first == "--sample" { delegate.model.fillWithSample() }
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }
}

MainActor.assumeIsolated { launch() }
