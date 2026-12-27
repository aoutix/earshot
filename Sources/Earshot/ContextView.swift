import EarshotCore
import SwiftUI
import UniformTypeIdentifiers

struct ContextView: View {
    @Bindable var context: ContextModel
    @State private var draft = ""
    @State private var importing = false
    @State private var dropping = false
    @State private var confirmingClear = false
    @FocusState private var typing: Bool

    var body: some View {
        HStack(spacing: 0) {
            files.frame(width: 230).background(.black.opacity(0.18))
            Theme.line.frame(width: 1)
            chat
        }
        .frame(minWidth: 680, minHeight: 460)
        .font(Theme.body).tint(Theme.accent)
        .overlay { if dropping { RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.accent, lineWidth: 2).padding(4) } }
        .dropDestination(for: URL.self) { urls, _ in context.add(urls); return true } isTargeted: { dropping = $0 }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item, .folder], allowsMultipleSelection: true) {
            if case .success(let urls) = $0 { context.add(urls) }
        }
        .onAppear { typing = true }
    }

    // MARK: Files

    private var files: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Files").font(Theme.title)
                Spacer()
                Button { importing = true } label: { Image(systemName: "plus") }.buttonStyle(IconButton())
                    .help("Add files").accessibilityLabel("Add files")
            }
            .padding(.leading, Theme.edge).padding(.trailing, Theme.edge - 8).frame(height: PanelLayout.headerHeight)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if context.library.items.isEmpty && context.reading.isEmpty {
                        Text("Drop files anywhere in this window. PDF, Word, PowerPoint, Excel, text, code and images all work.")
                            .foregroundStyle(Theme.quiet).padding(.horizontal, Theme.edge).fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(context.library.items) { FileRow(item: $0, context: context) }
                    ForEach(Array(context.reading.enumerated()), id: \.offset) { _, name in
                        HStack(spacing: 8) { ProgressView().controlSize(.mini); Text(name).lineLimit(1).truncationMode(.middle) }
                            .foregroundStyle(Theme.quiet).padding(.horizontal, Theme.edge).padding(.vertical, 5)
                    }
                    if !context.reading.isEmpty {
                        Button("Stop reading files") { context.stopReading() }.buttonStyle(LinkButton()).padding(.horizontal, Theme.edge).padding(.vertical, 5)
                    }
                }
            }
            Theme.line.frame(height: 1)
            Text(sizeNote).font(Theme.small).foregroundStyle(Theme.quiet).padding(Theme.edge).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var sizeNote: String {
        let words = context.library.words
        if words == 0 { return "Claude reads each file once and remembers it." }
        let n = "About \(words.formatted(.number.precision(.significantDigits(1...2)))) words. "
        return n + (words > 30_000 ? "This much makes answers start up to a second later. Turn off what this call doesn't need." : "Claude reads it once and remembers it.")
    }

    // MARK: Chat

    private var chat: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if context.library.chat.isEmpty && context.reply == nil { intro }
                        ForEach(context.library.chat) { MessageRow(message: $0, context: context) }
                        if let r = context.reply {
                            if r.isEmpty {
                                HStack(spacing: 8) {
                                    ProgressView().controlSize(.small)
                                    if !context.reading.isEmpty { Text("Waiting for your files").foregroundStyle(Theme.quiet) }
                                }
                            } else { MarkdownView(text: r) }
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(Theme.edge)
                }
                .defaultScrollAnchor(context.library.chat.isEmpty ? .top : .bottom)
                .onChange(of: context.library.chat.count) { proxy.scrollTo("end", anchor: .bottom) }
                .onChange(of: context.reply) { proxy.scrollTo("end", anchor: .bottom) }
            }
            if let p = context.problem { Notice(text: p) { context.problem = nil } }
            Theme.line.frame(height: 1)
            composer
        }
    }

    private var intro: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Prepare for your call").font(Theme.title)
            Text("Tell Claude who you are meeting, what matters, and how you like your answers. Add files on the left. This is one continuing chat: Claude keeps all of it in mind during your calls, and remembers the notes of past ones.")
                .foregroundStyle(Theme.quiet).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 8) {
                ForEach(["What questions am I likely to be asked?", "What important information is missing from my files?",
                         "Draft a one-minute introduction for me."], id: \.self) { s in
                    Button(s) { context.send(s) }.buttonStyle(LinkButton())
                }
            }
        }
        .padding(.bottom, 6)
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 6) {
            Button { importing = true } label: { Image(systemName: "paperclip") }.buttonStyle(IconButton()).help("Add files").accessibilityLabel("Add files")
            TextField("Tell Claude something, or ask for help preparing", text: $draft, axis: .vertical)
                .textFieldStyle(.plain).lineLimit(1...8).focused($typing).onSubmit(send)
                .padding(.vertical, 6)
            if context.reply != nil {
                Button { context.stopReply() } label: { Image(systemName: "stop.fill") }.buttonStyle(FillButton()).accessibilityLabel("Stop")
            } else { SendButton(enabled: canSend, action: send) }
            Menu {
                Button("Start a new chat…") { confirmingClear = true }.disabled(context.library.chat.isEmpty)
            } label: { Image(systemName: "ellipsis") }
                .menuStyle(.button).buttonStyle(IconButton()).menuIndicator(.hidden).fixedSize().accessibilityLabel("More")
        }
        .padding(.horizontal, Theme.edge - 8).padding(.vertical, 9)
        .confirmationDialog("Start a new chat?", isPresented: $confirmingClear) {
            Button("Start new chat", role: .destructive) { context.clearChat() }
        } message: { Text("Claude forgets this chat and the calls in it. Your files and saved conversations stay.") }
    }

    private var canSend: Bool { !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func send() {
        guard canSend, context.reply == nil else { return }
        context.send(draft)
        draft = ""
    }
}

private struct FileRow: View {
    let item: ContextItem
    let context: ContextModel
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            Toggle(isOn: Binding(get: { item.enabled }, set: { context.setEnabled($0, item) })) { EmptyView() }
                .toggleStyle(.checkbox).labelsHidden().accessibilityLabel("Use \(item.name)")
            VStack(alignment: .leading, spacing: 1) {
                Text(item.name).lineLimit(1).truncationMode(.middle)
                Text("\(item.words.formatted()) \(item.words == 1 ? "word" : "words")").font(.system(size: 11)).foregroundStyle(Theme.quiet)
            }
            .opacity(item.enabled ? 1 : 0.5)
            Spacer(minLength: 0)
            Button { context.remove(item) } label: { Image(systemName: "trash") }
                .buttonStyle(IconButton(size: 22)).opacity(hovering ? 1 : 0.65).accessibilityLabel("Remove \(item.name)")
        }
        .padding(.horizontal, Theme.edge).padding(.vertical, 5)
        .contentShape(.rect).onHover { hovering = $0 }
        .help(String(item.text.prefix(400)))
    }
}

private struct MessageRow: View {
    let message: ChatMessage
    let context: ContextModel

    var body: some View {
        Group {
            switch message.role {
            case .event: Text(message.text).font(.system(size: 11)).foregroundStyle(Theme.quiet)
            case .user:
                Text(message.text).textSelection(.enabled).padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Theme.accent.opacity(0.2), in: .rect(cornerRadius: Theme.box))
                    .frame(maxWidth: .infinity, alignment: .trailing).padding(.leading, 50)
            case .claude: MarkdownView(text: message.text)
            case .call:
                DisclosureGroup {
                    MarkdownView(text: message.text.split(separator: "\n\n", maxSplits: 1).last.map(String.init) ?? "").padding(.top, 6)
                } label: { Text("Notes from your " + (message.text.split(separator: "\n").first.map { $0.prefix(1).lowercased() + $0.dropFirst() } ?? "call")) }
                    .padding(.horizontal, 12).padding(.vertical, 8).background(Theme.fill, in: .rect(cornerRadius: Theme.box))
            }
        }
        .contextMenu {
            Button("Copy") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(message.text, forType: .string) }
            Button("Remove from context") { context.remove(message) }
        }
    }
}
