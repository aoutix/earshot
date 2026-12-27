import AppKit
import EarshotCore
import SwiftUI

struct OverlayView: View {
    @Bindable var model: AppModel
    @Bindable var layout: PanelLayout
    let hotKeys: HotKeys
    @State private var question = ""
    @FocusState private var asking: Bool

    var body: some View {
        VStack(spacing: 0) {
            header.layoutPriority(1)
            if !layout.compact {
                Theme.line.frame(height: 1)
                ForEach(model.notices.prefix(2), id: \.self) { n in Notice(text: n) { model.dismiss(n) } }
                if layout.showTranscript { transcript } else if model.visibleCards.isEmpty { empty } else { answers }
                if model.isListening { caption }
                Theme.line.frame(height: 1)
                actions
            }
        }
        .frame(minWidth: 400, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .font(Theme.body)
        .onChange(of: layout.focusRequests) { asking = true }
        .dropDestination(for: URL.self) { urls, _ in model.context.add(urls); layout.openContext(); return true }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 4) {
            Button(action: model.toggle) { Label(startLabel, systemImage: model.isListening ? "stop.fill" : "mic.fill") }
                .buttonStyle(FillButton(kind: model.isListening ? .stop : model.phase == .idle ? .primary : .plain))
                .disabled(model.phase == .stopping)
                .help(hotKeys.help("Start or stop listening", .toggleListening))
                .padding(.trailing, 8)
            if let start = model.startedAt, model.isListening {
                if model.settings.alwaysListen { Text("Always on").foregroundStyle(Theme.quiet) } else {
                    Text(timerInterval: start...start.addingTimeInterval(86_400), countsDown: false)
                        .monospacedDigit().foregroundStyle(Theme.quiet).accessibilityLabel("Time listening")
                }
            }
            if model.isThinking { ProgressView().controlSize(.mini).padding(.leading, 6).accessibilityLabel("Checking a question") }
            Spacer()
            icon("paperclip", hotKeys.help("Open context", .context), layout.openContext)
            icon(layout.showTranscript ? "text.bubble" : "text.alignleft",
                 hotKeys.help(layout.showTranscript ? "Show answers" : "Show transcript", .transcript)) {
                layout.showTranscript.toggle()
                layout.compact = false
            }
            icon(layout.compact ? "chevron.down" : "chevron.up", hotKeys.help(layout.compact ? "Expand" : "Collapse", .collapse)) {
                layout.compact.toggle()
            }
            Menu {
                Button("Open context") { layout.openContext() }
                Button("Open settings") { layout.openSettings() }
                Button("Open saved conversations") { layout.openSessions() }
                Divider()
                Button("Clear answers") { model.clearAnswers() }
                Button(hotKeys.map[.toggleOverlay].map { "Hide (\($0.label) brings it back)" } ?? "Hide") { layout.hide() }
                Button("Quit Earshot") { NSApp.terminate(nil) }
            } label: { Image(systemName: "ellipsis") }
                .menuStyle(.button).buttonStyle(IconButton()).menuIndicator(.hidden).fixedSize().accessibilityLabel("More")
        }
        .padding(.leading, Theme.edge).padding(.trailing, Theme.edge - 8)
        .frame(height: PanelLayout.headerHeight)
    }

    private var startLabel: String {
        switch model.phase {
        case .idle: "Start listening"
        case .starting: model.downloading ? "Downloading speech model. Cancel" : "Cancel"
        case .listening: "Stop"
        case .stopping: "Stopping"
        }
    }

    private func icon(_ name: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: name) }.buttonStyle(IconButton()).help(label).accessibilityLabel(label)
    }

    // MARK: Content

    private var empty: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if model.isListening {
                    Text("Listening for questions").font(Theme.title)
                    Text(model.settings.autoAnswer ? "Answers appear here when someone asks you something."
                        : "Automatic answers are off. Use the buttons below when you want help.").foregroundStyle(Theme.quiet)
                } else {
                    Picker("Mode", selection: $model.settings.mode) { ForEach(Mode.allCases) { Text($0.label).tag($0) } }
                        .pickerStyle(.segmented).labelsHidden().fixedSize()
                    Text(model.settings.mode == .call
                        ? "Hears the call through this Mac and you through the microphone, and answers what the others ask. Headphones work best."
                        : "Hears everyone through the microphone and answers any question.")
                        .fixedSize(horizontal: false, vertical: true)
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle("Always listen", isOn: $model.settings.alwaysListen).toggleStyle(.switch).controlSize(.small)
                        Text("Starts by itself when Earshot opens and stays on until you press Stop.").font(Theme.small).foregroundStyle(Theme.quiet)
                    }
                    .onChange(of: model.settings.alwaysListen) { _, on in if on, model.phase == .idle { model.toggle() } }
                    Button { layout.openContext() } label: { Label(model.context.summary, systemImage: "paperclip") }.buttonStyle(LinkButton())
                    Theme.line.frame(height: 1)
                    VStack(spacing: 9) {
                        ForEach([OverlayAction.toggleOverlay, .toggleListening, .reply, .screen, .ask]) { a in
                            if let s = hotKeys.map[a] {
                                HStack {
                                    Text(a.title).foregroundStyle(Theme.quiet)
                                    Spacer()
                                    Text(s.label).font(.system(size: 12, weight: .medium)).monospacedDigit()
                                }
                            }
                        }
                    }
                    Button("Change shortcuts") { layout.openShortcuts() }.buttonStyle(LinkButton())
                    Text("Tell people when you are recording them.").foregroundStyle(Theme.quiet)
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading).padding(Theme.edge)
        }
        .frame(maxHeight: .infinity)
    }

    private var answers: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    ForEach(model.visibleCards) { card in CardView(card: card, model: model).id(card.id) }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(Theme.edge)
            }
            // Bring a new answer to the top once, then leave the scroll position to the reader.
            .onChange(of: model.visibleCards.last?.id) { _, id in
                if let id { withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .top) } }
            }
        }
        .frame(maxHeight: .infinity)
    }

    private var transcript: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                if model.lines.isEmpty { Text("The transcript appears here once someone speaks.").foregroundStyle(Theme.quiet) }
                ForEach(model.lines) { line in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(line.speaker.label).font(.system(size: 11, weight: .medium))
                            .foregroundStyle(line.speaker == .me ? Theme.quiet : Theme.accent).frame(width: 36, alignment: .leading)
                        Text(line.text).textSelection(.enabled)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(Theme.edge)
        }
        .defaultScrollAnchor(.bottom, for: .sizeChanges).defaultScrollAnchor(.bottom, for: .initialOffset)
        .frame(maxHeight: .infinity)
    }

    private var caption: some View {
        Text(model.caption.isEmpty ? " " : model.caption)
            .font(Theme.small).foregroundStyle(Theme.quiet).lineLimit(1).truncationMode(.head)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, Theme.edge).padding(.vertical, 6)
            .accessibilityLabel("Being said: \(model.caption)")
    }

    // MARK: Actions

    private var actions: some View {
        VStack(spacing: 10) {
            HStack(spacing: 6) {
                action("Suggest reply", .reply, .reply)
                action("Follow-ups", .followUps, .followUps)
                action("Recap", .recap, .recap)
                action("Read screen", .screen, .screen)
                Spacer(minLength: 0)
            }
            HStack(spacing: 6) {
                TextField("Ask Claude anything", text: $question, prompt: Text("Ask Claude anything").foregroundStyle(Theme.quiet))
                    .textFieldStyle(.plain).focused($asking).onSubmit(send)
                Toggle(isOn: $model.settings.screenWithAsk) { Image(systemName: "display") }
                    .toggleStyle(ScreenToggle())
                    .help(model.settings.screenWithAsk ? "Your screen is sent with each question" : "Send my screen with each question")
                    .accessibilityLabel("Send my screen with each question")
                SendButton(enabled: !question.trimmingCharacters(in: .whitespaces).isEmpty, action: send)
            }
            .padding(.leading, 11).padding(5)
            .background(Theme.fill, in: .rect(cornerRadius: Theme.box))
            .overlay { RoundedRectangle(cornerRadius: Theme.box).strokeBorder(asking ? Theme.accent.opacity(0.8) : .clear) }
            .animation(.easeOut(duration: 0.14), value: asking)
        }
        .padding(.horizontal, Theme.edge).padding(.vertical, 12)
    }

    private func action(_ title: String, _ request: Request, _ key: OverlayAction) -> some View {
        Button(title) {
            layout.showTranscript = false
            model.ask(request)
        }
        .buttonStyle(FillButton()).fixedSize().help(hotKeys.help(key.title, key))
    }

    private func send() {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        question = ""
        layout.showTranscript = false
        model.ask(.ask(q))
    }
}

private struct ScreenToggle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            configuration.label.foregroundStyle(configuration.isOn ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.foreground))
        }
        .buttonStyle(IconButton()).accessibilityAddTraits(configuration.isOn ? .isSelected : [])
    }
}

struct CardView: View {
    let card: Card
    let model: AppModel
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(card.request.title).font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.quiet)
                    .lineLimit(2).textSelection(.enabled)
                Spacer(minLength: 6)
                if card.state == .done {
                    button(copied ? "checkmark" : "doc.on.doc", copied ? "Copied" : "Copy answer") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(card.text, forType: .string)
                        copied = true
                        Task { try? await Task.sleep(for: .seconds(1.6)); copied = false }
                    }
                    if card.request == .notes, let folder = card.folder {
                        button("folder", "Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
                    }
                }
                button("xmark", "Remove answer") { model.remove(card.id) }
            }
            MarkdownView(text: card.text)
            switch card.state {
            case .waiting: ProgressView().controlSize(.small).accessibilityLabel("Waiting for Claude")
            case .failed(let message):
                Text(message).foregroundStyle(Theme.warning).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Button("Try again") { model.retry(card) }.buttonStyle(FillButton())
            default: EmptyView()
            }
        }
    }

    private func button(_ name: String, _ label: String, _ run: @escaping () -> Void) -> some View {
        Button(action: run) { Image(systemName: name) }.buttonStyle(IconButton(size: 22)).help(label).accessibilityLabel(label)
    }
}

struct MarkdownView: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(Array(Markdown.blocks(text).enumerated()), id: \.offset) { i, block in
                switch block {
                case .heading(let s): inline(s).font(Theme.title).padding(.top, i == 0 ? 0 : 6)
                // The opening sentence is the one to say out loud, so it is the largest thing in the panel.
                case .paragraph(let s): inline(s).font(i == 0 ? Theme.lead : Theme.body)
                case .bullet(let s, let marker, let level):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(marker).foregroundStyle(Theme.quiet)
                        inline(s)
                    }
                    .padding(.leading, CGFloat(level) * 14)
                case .code(let s):
                    ScrollView(.horizontal, showsIndicators: false) {
                        Text(s).font(.system(size: 12, design: .monospaced)).textSelection(.enabled).padding(10)
                    }
                    .background(.black.opacity(0.35), in: .rect(cornerRadius: Theme.control))
                }
            }
        }
        .font(Theme.body)
    }

    private func inline(_ s: String) -> some View {
        let a = try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        return Text(a ?? AttributedString(s)).textSelection(.enabled).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
    }
}
