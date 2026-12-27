import Foundation
import Testing
@testable import EarshotCore

private let t0 = Date(timeIntervalSince1970: 1_000_000)
private func line(_ s: Speaker, _ t: String, _ at: Double = 0) -> Line { Line(speaker: s, text: t, time: t0 + at) }

@Suite struct Detection {
    @Test(arguments: [
        "So, can you walk me through how you would design a rate limiter?",
        "What is the difference between a process and a thread?",
        "What is the difference between a process and a thread",
        "Okay so tell me about your last project.",
        "Explain how garbage collection works.",
        "I'm curious how you handled the migration.",
        "How many users does it support",
        "Have you worked with Kubernetes before",
        "Thanks for joining. Why did you leave your last job? Take your time.",
        "Why not?",
        "Introduce yourself.",
        "What’s your biggest weakness as an engineer",
        "What about pricing?", "Run me through your resume.", "So with that in mind, tell me about a time you missed a deadline.",
        "Priya, tell me about yourself.", "Go ahead and introduce yourself.", "Perhaps you could start with a quick introduction.",
        "Write a function that reverses a linked list.", "I'd love your take on the pricing model.",
        "I'd like to understand how you handle conflict.", "I wanted to ask about your notice period.",
        "Take me through the security side of things.", "I'd be interested in your view on whether we should wait.",
        "We're not really sure how the rollout would work.", "Thoughts?", "Priya, describe your last project.",
        "And the last one, what is your notice period",
    ]) func fires(_ s: String) { #expect(QuestionDetector.question(in: s) != nil) }

    @Test(arguments: [
        "Thanks for joining today.", "Okay, that makes sense.", "Can you hear me?", "How are you doing today?",
        "When I was at the bank we rebuilt everything.", "What I like about it is the speed.", "Right?",
        "So does that make sense?", "We should ship it on Friday.", "", "Okay.", "I have worked there for two years.",
        "Which is great.",
    ]) func staysQuiet(_ s: String) { #expect(QuestionDetector.question(in: s) == nil) }

    @Test func decimalsDoNotSplitSentences() {
        #expect(QuestionDetector.sentences("Is version 2.5 out? Yes.") == ["Is version 2.5 out?", "Yes."])
    }
}

@Suite struct Turns {
    private func isNone(_ d: TurnTracker.Decision) -> Bool { if case .none = d { true } else { false } }
    private func them(_ t: String, _ from: Double, _ to: Double) -> Line { Line(speaker: .them, text: t, time: t0 + to, began: t0 + from) }

    @Test func asksOnceForARepeatedQuestion() {
        var t = TurnTracker()
        #expect(!isNone(t.add(line(.them, "What is a mutex?"), answerable: true)))
        #expect(isNone(t.add(line(.them, "Sorry, what is a mutex?", 20), answerable: true)))
        #expect(!isNone(t.add(line(.them, "What is a mutex?", 90), answerable: true)))
    }

    @Test(arguments: [("How would you rate your experience with Java?", "How would you rate your experience with Python?"),
                      ("Have you used Redis in production before?", "Have you used Kafka in production before?"),
                      ("What went well on that project?", "What went badly on that project?")])
    func answersParallelQuestions(_ a: String, _ b: String) {
        var t = TurnTracker()
        _ = t.add(line(.them, a), answerable: true)
        #expect(t.add(line(.them, b, 2), answerable: true) == .ask(question: b, turn: a + " " + b))
    }

    @Test func joinsAQuestionSplitByAPause() {
        var t = TurnTracker()
        #expect(isNone(t.add(line(.them, "Can you"), answerable: true)))
        #expect(t.add(line(.them, "Tell me about your last project.", 2), answerable: true)
            == .ask(question: "Tell me about your last project.", turn: "Can you Tell me about your last project."))
        var u = TurnTracker()
        #expect(isNone(u.add(line(.them, "What would"), answerable: true)))
        #expect(u.add(line(.them, "You change about it.", 2), answerable: true)
            == .ask(question: "What would you change about it.", turn: "What would You change about it."))
    }

    @Test(arguments: [
        ("So can you tell me?", "About the most recent project you worked on.", "So can you tell me about the most recent project you worked on."),
        ("So can you tell me?", "About the most recent project you worked on?", "So can you tell me about the most recent project you worked on?"),
        ("How would you scale it if the number of users?", "Suddenly went up by ten times.", "How would you scale it if the number of users suddenly went up by ten times."),
        ("Tell me about the most complex system.", "That you have designed from scratch?", "Tell me about the most complex system that you have designed from scratch?"),
        ("So can you tell me?", "The biggest outage you have handled.", "So can you tell me the biggest outage you have handled."),
        ("How quickly can you start?", "My main concern is the migration effort.", "How quickly can you start? My main concern is the migration effort."),
        ("How would you design a cache?", "Specifically for a mobile app.", "How would you design a cache specifically for a mobile app."),
    ]) func rejoinsAQuestionTheRecognizerCut(_ a: String, _ b: String, _ whole: String) {
        var t = TurnTracker()
        _ = t.add(line(.them, a), answerable: true)
        #expect(t.add(line(.them, b, 3), answerable: true) == .revise(question: whole, turn: a + " " + b))
    }

    @Test func measuresSilenceNotSpeakingTime() {
        var t = TurnTracker()
        _ = t.add(them("How would you scale it?", 0, 3), answerable: true)
        // Six seconds of speech after a two second pause is still the same turn.
        guard case .revise = t.add(them("If the traffic went up by ten times in a single day.", 5, 11), answerable: true) else { Issue.record("lost the ending"); return }
        #expect(isNone(t.add(them("We had a good summer over here this year.", 17, 20), answerable: true)))
    }

    @Test func aNewQuestionDoesNotReplaceTheLastOne() {
        var t = TurnTracker()
        _ = t.add(line(.them, "Priya, when will the backfill job be finished?"), answerable: true)
        guard case .ask(let q, _) = t.add(line(.them, "Oh, and Tom, can you drop the release link in the chat?", 3), answerable: true)
        else { Issue.record("expected a new question"); return }
        #expect(q == "Oh, and Tom, can you drop the release link in the chat?")
        #expect(t.add(line(.them, "Where do you work now?", 5), answerable: true) != .none(turn: ""))
    }

    @Test func aSkippedQuestionTakesOnlyItsOwnEnding() {
        let q = "Sarah, how is the design for the settings page coming along?"
        var t = TurnTracker()
        _ = t.add(line(.them, q), answerable: true)
        t.skip(q)
        #expect(isNone(t.add(line(.them, "I'll share the file this afternoon.", 2), answerable: true)))
        var u = TurnTracker()
        _ = u.add(line(.them, "So can you tell me?"), answerable: true)
        u.skip("So can you tell me?")
        guard case .revise = u.add(line(.them, "The biggest outage you have handled.", 2), answerable: true) else { Issue.record("lost the ending"); return }
        var v = TurnTracker()
        _ = v.add(line(.them, "How would you scale it if the number of users"), answerable: true)
        v.skip("How would you scale it if the number of users")
        guard case .revise = v.add(line(.them, "Suddenly went up by ten times.", 2), answerable: true) else { Issue.record("lost the ending"); return }
    }

    @Test func aShortSoundFromMeDoesNotEndTheirTurn() {
        var t = TurnTracker()
        _ = t.add(line(.them, "So can you tell me"), answerable: true)
        _ = t.add(line(.me, "Mm-hmm, sure.", 1), answerable: false)
        guard case .revise(let q, _) = t.add(line(.them, "About the biggest outage that you have handled.", 3), answerable: true)
        else { Issue.record("lost the question"); return }
        #expect(q == "So can you tell me about the biggest outage that you have handled.")
    }

    @Test func aRealReplyEndsTheTurn() {
        var t = TurnTracker()
        _ = t.add(line(.them, "How would you design a cache?"), answerable: true)
        _ = t.add(line(.me, "Sure, I would start with the access pattern.", 1), answerable: false)
        #expect(t.add(line(.them, "And how would you test it?", 2), answerable: true)
            == .ask(question: "And how would you test it?", turn: "And how would you test it?"))
    }

    @Test func reportsStatementsForLater() {
        var t = TurnTracker()
        #expect(t.add(line(.them, "That's still too expensive for us."), answerable: true) == .none(turn: "That's still too expensive for us."))
        #expect(t.add(line(.me, "What does the team look like?"), answerable: false) == .none(turn: ""))
    }
}

@Suite struct Echo {
    private let question = "And could you do a two year contract, starting on Monday, from the Pune office?"
    private func me(_ t: String, _ from: Double, _ to: Double) -> Line { Line(speaker: .me, text: t, time: t0 + to, began: t0 + from) }

    @Test func dropsSpeakerBleed() {
        let theirs = [line(.them, "What is the difference between a process and a thread?")]
        #expect(EchoFilter.isEcho(me("What is the difference between process and a thread", -3, 1), lines: theirs))
        #expect(EchoFilter.isEcho(me("what is the difference between a", -2, 0), lines: [], theirPartial: "What is the difference between a process"))
        #expect(EchoFilter.isEcho(me("Great.", 0, 0.8), lines: [line(.them, "Great.")]))
        // The microphone heard as one line what the call delivered as two.
        #expect(EchoFilter.isEcho(me("Thanks for joining. So tell me about your last project", -6, 1),
                                  lines: [line(.them, "Thanks for joining.", -4), line(.them, "So tell me about your last project.")]))
    }

    @Test(arguments: [
        ("And could you do a two year contract, starting on Monday, from the Pune office?", "Yes, I could do a two year contract, starting on Monday, from the Pune office.", 1.5, 6.7),
        ("Are you okay with a 30 day notice period?", "I'm okay with a 30 day notice period.", 1.0, 2.9),
        ("Do you prefer to work from home?", "I prefer to work from home.", 1.0, 2.8),
        ("Was it a people problem?", "It was a people problem.", 1.0, 2.5),
        ("What is a thread?", "A thread.", 0.9, 1.4),
    ]) func keepsRealReplies(_ q: String, _ reply: String, _ from: Double, _ to: Double) {
        #expect(!EchoFilter.isEcho(me(reply, from, to), lines: [line(.them, q)]))
    }

    @Test func keepsWhatISayWhileTheyTalk() {
        #expect(!EchoFilter.isEcho(me("Sorry, could I stop you there for a second", 0, 2), lines: [], theirPartial: "And then we moved the whole team over to the new platform"))
    }
}

@Suite struct PromptBuilding {
    @Test func cleansSegments() {
        #expect(TextTools.cleanSegment(". can you walk me") == "Can you walk me")
        #expect(TextTools.cleanSegment("... Okay, sure.") == "Okay, sure.")
        #expect(TextTools.cleanSegment(" . ") == "")
    }

    @Test func finishedChunksNeverChange() {
        let lines = (0..<45).map { line(.them, "line \($0)", Double($0)) }
        let a = Prompts.build(.recap, lines: Array(lines[..<41])), b = Prompts.build(.recap, lines: lines)
        #expect(a.transcript.count == 3 && a.cacheThrough == 1 && b.cacheThrough == 1)
        #expect(Array(a.transcript[..<2]) == Array(b.transcript[..<2]))
        #expect(b.transcript.joined(separator: "\n").contains("line 44"))
        #expect(Prompts.build(.recap, lines: Array(lines[..<5])).cacheThrough == nil)
    }

    @Test func buildsValidContent() throws {
        let p = Prompts.build(.screen, lines: [line(.me, "hi")], imageJPEG: Data([1, 2]))
        let blocks = p.contentBlocks(caching: true)
        #expect(blocks.map { $0["type"] as? String } == ["text", "image", "text"])
        #expect(JSONSerialization.isValidJSONObject(blocks))
        #expect(blocks.allSatisfy { ($0["text"] as? String) != "" })
    }

    @Test func skip() {
        #expect(["", "S", "SKI", "SKIP"].allSatisfy(Prompts.mightBeSkip))
        #expect(!Prompts.mightBeSkip("Skipping") && !Prompts.mightBeSkip("SKIPLIST") && !Prompts.mightBeSkip("A"))
        #expect(Prompts.isSkip("SKIP.\n") && !Prompts.isSkip("SKIP lists are ordered"))
    }

    @Test func contextOnlyWhenGiven() {
        #expect(!Prompts.system(context: "").contains("material below"))
        #expect(Prompts.system(context: "I use Go").contains("I use Go"))
        #expect(!Prompts.build(.prepare("hi"), lines: []).instruction.contains("Nothing has been transcribed"))
    }
}

@Suite struct Library {
    @Test func rendersOnlyWhatIsOn() throws {
        var l = ContextLibrary()
        try l.add(name: "cv.pdf", text: " Built BEP Tool ")
        try l.add(name: "old.txt", text: "secret")
        l.items[1].enabled = false
        l.chat = [.init(role: .event, text: "Added cv.pdf"), .init(role: .user, text: "Keep it short"), .init(role: .claude, text: "Will do")]
        let r = l.rendered()
        #expect(r.contains("<document name=\"cv.pdf\">\nBuilt BEP Tool\n</document>"))
        #expect(r.contains("User: Keep it short\n\nYou: Will do"))
        #expect(!r.contains("secret") && !r.contains("Added cv.pdf"))
        #expect(l.size == 14 + 13 + 7)
    }

    @Test func replacesAFileAddedAgain() throws {
        var l = ContextLibrary()
        try l.add(name: "a", text: "one", source: "/x/a")
        l.items[0].enabled = false
        try l.add(name: "a", text: "two", source: "/x/a")
        #expect(l.items.count == 1 && l.items[0].text == "two" && l.items[0].enabled)
    }

    @Test func keepsDifferentFilesWithTheSameName() throws {
        var l = ContextLibrary()
        for (t, s) in [("one", "/api/README.md"), ("two", "/web/README.md"), ("three", "/old/web/README.md")] { try l.add(name: "README.md", text: t, source: s) }
        try l.add(name: "Pasted: Hi", text: "a")
        try l.add(name: "Pasted: Hi", text: "b")
        try l.add(name: "Pasted: Hi", text: "b")
        #expect(l.items.map(\.name) == ["README.md", "README.md (web)", "README.md 2", "Pasted: Hi", "Pasted: Hi 2"])
        #expect(l.items.map(\.text) == ["one", "two", "three", "a", "b"])
    }

    @Test func refusesEmptyAndOversized() {
        var l = ContextLibrary()
        #expect(throws: ContextError.empty("a")) { try l.add(name: "a", text: " \n") }
        #expect(throws: ContextError.tooLarge("b")) { try l.add(name: "b", text: String(repeating: "x", count: ContextLibrary.limit + 1)) }
        #expect(l.isEmpty && l.rendered().isEmpty)
    }

    @Test func survivesSaving() throws {
        var l = ContextLibrary()
        try l.add(name: "a", text: "one")
        l.chat.append(.init(role: .user, text: "hé"))
        #expect(try JSONDecoder().decode(ContextLibrary.self, from: JSONEncoder().encode(l)) == l)
    }
}

@Suite struct Conversation {
    private func library() throws -> ContextLibrary {
        var l = ContextLibrary()
        try l.add(name: "cv", text: "Knows Go")
        l.chat = [.init(role: .user, text: "Keep it short")]
        return l
    }

    @Test func tellsEachThingOnce() throws {
        var l = try library(), k = Knowledge(l)
        #expect(k.news(l).isEmpty)
        try l.add(name: "agenda", text: "Pricing")
        l.chat += [.init(role: .event, text: "Added agenda"), .init(role: .call, text: "We agreed on Friday")]
        #expect(k.newsSize(l) == 7 + 19)
        let n = k.news(l)
        #expect(n.contains("Pricing") && n.contains("<earlier_call>\nWe agreed on Friday") && !n.contains("Knows Go") && !n.contains("Keep it short"))
        #expect(k.news(l).isEmpty && k.fits(l))
    }

    @Test func startsOverToForget() throws {
        let l = try library(), k = Knowledge(l)
        var off = l, gone = l, changed = l, silent = l
        off.items[0].enabled = false
        gone.items = []
        changed.items[0].text = "Knows Rust"
        silent.chat = []
        for x in [off, gone, changed, silent] { #expect(!k.fits(x)) }
    }

    @Test func sendsOnlyNewLines() {
        var k = Knowledge(ContextLibrary())
        var lines = [line(.them, "One"), line(.me, "Two")]
        #expect(k.transcript(lines, call: 1).hasSuffix("so far:\nThem: One\nMe: Two"))
        #expect(k.transcript(lines, call: 1).isEmpty)
        lines.append(line(.them, "Three"))
        #expect(k.transcript(lines, call: 1) == "New in the transcript:\nThem: Three")
        #expect(k.transcript([line(.them, "Hello")], call: 2).hasSuffix("so far:\nThem: Hello"))
    }

    @Test func buildsTheNextMessage() {
        let p = Prompts.next(.recap, news: "N", shown: [("Q \"x\"", "A")], transcript: "T", nothingSaid: false)
        #expect(p.transcript.count == 3 && p.transcript[1].contains("<answer to=\"Q 'x'\">\nA\n</answer>") && p.transcript[2] == "T")
        #expect(Prompts.next(.recap, news: "", shown: [], transcript: "", nothingSaid: false).contentBlocks(caching: false).count == 1)
    }
}

@Suite struct Shortcuts {
    let f5 = Shortcut(keyCode: 96, modifiers: [], key: "F5")

    @Test func defaultsAreDistinctAndUsable() {
        let all = OverlayAction.allCases.compactMap(\.defaultShortcut)
        #expect(Set(all).count == all.count)
        #expect(all.allSatisfy { $0.problem == nil })
    }

    @Test func movingAShortcutTakesItFromItsOldAction() {
        var m = ShortcutMap()
        let r = OverlayAction.toggleListening.defaultShortcut!
        #expect(m.set(r, for: .recap) == .toggleListening)
        #expect(m[.recap] == r && m[.toggleListening] == nil)
        #expect(m.set(r, for: .recap) == nil)
        m.reset()
        #expect(m.isDefault && m[.toggleListening] == r)
    }

    @Test func rememberRemovedAndChanged() throws {
        var m = ShortcutMap()
        m.set(nil, for: .screen)
        m.set(f5, for: .clear)
        let back = try JSONDecoder().decode(ShortcutMap.self, from: JSONEncoder().encode(m))
        #expect(back == m && back[.screen] == nil && back[.clear] == f5 && back[.reply] == OverlayAction.reply.defaultShortcut)
    }

    @Test func labelsAndRules() {
        #expect(Shortcut(keyCode: 4, modifiers: [.command, .shift, .control, .option], key: "H").label == "⌃⌥⇧⌘H")
        #expect(f5.problem == nil)
        #expect(Shortcut(keyCode: 0, modifiers: [], key: "A").problem != nil)
        #expect(Shortcut(keyCode: 0, modifiers: [.shift], key: "A").problem != nil)
        #expect(Shortcut(keyCode: 8, modifiers: [.command], key: "C").problem != nil)
        #expect(Shortcut(keyCode: 42, modifiers: [.command], key: "\\").problem == nil)
    }
}

@Suite struct Events {
    private func d(_ s: String) -> Data { Data(s.utf8) }

    @Test func api() {
        #expect(ClaudeEventParser.api(d(#"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hi"}}"#)) == .text("Hi"))
        #expect(ClaudeEventParser.api(d(#"{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"x"}}"#)) == nil)
        #expect(ClaudeEventParser.api(d(#"{"type":"message_delta","delta":{"stop_reason":"refusal","stop_details":{"type":"refusal","explanation":"no"}}}"#)) == .stopped(reason: "refusal", detail: "no"))
        #expect(ClaudeEventParser.api(d(#"{"type":"message_delta","delta":{"stop_reason":"end_turn","stop_details":null}}"#)) == .stopped(reason: "end_turn", detail: nil))
        #expect(ClaudeEventParser.api(d(#"{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#)) == .failed("Overloaded"))
        #expect(ClaudeEventParser.api(d("nonsense")) == nil)
    }

    @Test func claudeCode() {
        #expect(ClaudeEventParser.claudeCode(d(#"{"type":"stream_event","event":{"type":"message_start"}}"#)) == .started)
        #expect(ClaudeEventParser.claudeCode(d(#"{"type":"result","is_error":true,"result":"Not logged in"}"#)) == .failed("Not logged in"))
        #expect(ClaudeEventParser.claudeCode(d(#"{"type":"result","is_error":false,"result":"ok"}"#)) == .finished)
        #expect(ClaudeEventParser.claudeCode(d(#"{"type":"assistant","message":{}}"#)) == nil)
    }

    @Test func splitsLinesAcrossChunks() {
        var s = LineSplitter()
        #expect(s.add(d("ab")).isEmpty)
        #expect(s.add(d("c\nde\n\nf")) == [d("abc"), d("de")])
        #expect(s.flush() == d("f"))
        #expect(s.flush() == nil)
    }
}

@Suite struct MarkdownParsing {
    @Test func parses() {
        #expect(Markdown.blocks("# T\nHello\nthere\n\n- a\n  - b\n1. c\n- [ ] d\n```swift\nlet x = 1\n```") == [
            .heading("T"), .paragraph("Hello there"), .bullet("a", marker: "•", level: 0), .bullet("b", marker: "•", level: 1),
            .bullet("c", marker: "1.", level: 0), .bullet("d", marker: "☐", level: 0), .code("let x = 1"),
        ])
    }

    @Test func toleratesUnfinishedCode() {
        #expect(Markdown.blocks("```\nlet x") == [.code("let x")])
    }
}
