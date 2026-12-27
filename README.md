# Earshot

A floating assistant for calls and meetings on the Mac. It listens, turns the conversation into text on this Mac, and
has Claude answer questions while they are still in the air.

Earshot sits in a small always-on-top panel over whatever you are doing. When the other side of a call asks you
something, the answer is already on screen by the time you draw breath. Nothing about the conversation leaves the
machine until it is text, and the audio itself is never uploaded at all.

| | |
|---|---|
| Answers | When the other side asks something, the answer appears by itself |
| Suggest reply | What to say next, in words you can say out loud |
| Follow-ups | Three questions worth asking |
| Recap | The conversation so far, in five bullets |
| Read screen | Reads the display your pointer is on and helps with what is there |
| Ask Claude anything | Type a question; the display button sends your screen with it |
| Notes | Written when a conversation ends: decisions, action items, questions, a follow-up message |

---

## Contents

- [Requirements](#requirements)
- [Build and run](#build-and-run)
- [Permissions](#permissions)
- [Listening](#listening)
- [Context: one continuing chat](#context-one-continuing-chat)
- [Shortcuts](#shortcuts)
- [Settings](#settings)
- [Connecting to Claude](#connecting-to-claude)
- [What goes where](#what-goes-where)
- [How it works](#how-it-works)
- [Source layout](#source-layout)
- [Developer tools](#developer-tools)
- [Tests](#tests)
- [Troubleshooting](#troubleshooting)
- [Legal and ethical use](#legal-and-ethical-use)

---

## Requirements

- **macOS 26** or later, on **Apple silicon**. The build targets `arm64-apple-macos26.0`; there is no Intel slice.
- **Command Line Tools** — `xcode-select --install`. Full Xcode is not needed: `build.sh` drives `swiftc` directly.
- **Claude access** — either the Claude Code CLI signed in on this Mac, or an Anthropic API key. See
  [Connecting to Claude](#connecting-to-claude).

No package manager, no `Package.swift`, no third-party dependencies. Everything is Apple frameworks and about five
thousand lines of Swift.

## Build and run

```bash
./build.sh            # makes dist/Earshot.app
./build.sh install    # also copies it to /Applications
./build.sh test       # unit tests
```

`build.sh` builds the `EarshotCore` static library first, then links the app against it, writes the bundle to
`dist/Earshot.app`, copies in `Support/Info.plist` and `Support/AppIcon.icns`, and ad-hoc signs the result.

Two knobs:

| Variable | |
|---|---|
| `EARSHOT_OPT` | Compiler optimisation flag, `-O` by default. Use `-Onone` for a faster build while iterating |
| `EARSHOT_SIGN_ID` | Code-signing identity, `-` (ad hoc) by default. Set it to a Developer ID to sign properly |

Some Command Line Tools installs ship two copies of the `SwiftBridging` module map, which breaks every Swift build with
`redefinition of module 'SwiftBridging'`. `build.sh` detects this and hides the stale copy from its own build with a
VFS overlay. Nothing under `/Library` is modified.

## Permissions

macOS asks for each of these the first time it is needed, and Earshot cannot ask on its behalf:

- **Microphone** — the first time you press Start.
- **System audio recording** — also on the first Start. This is how the other side of a call is heard.
- **Screen recording** — the first time you use Read screen.
- **Accessibility** — for the global shortcuts to reach other apps.

Because the app is ad-hoc signed for this Mac only, its signature changes on every rebuild, so macOS treats each build
as a new app and asks again. Set `EARSHOT_SIGN_ID` to a stable identity to stop that.

## Listening

- **On a call** hears the call through the Mac and you through the microphone, and answers what the others ask. **In
  person** uses only the microphone and answers any question.
- **Start and Stop.** Press Start once per call. Everything asked until you press Stop is answered by itself.
- **Always listen** (on the start screen and in Settings) starts with the app and stays on. After three quiet minutes it
  writes the notes and moves on to the next conversation. It also picks up again after the Mac has slept. Stop pauses it
  until you press Start or open the app again. While it is on, questions in videos you watch are answered too, and each
  one counts towards your Claude usage.
- **Wear headphones.** Without them the microphone also hears the other side. Earshot removes most of those repeats, but
  not all of them.

### Two sides, two recognizers

`AudioCapture` runs a Core Audio process tap for system audio and an `AVAudioEngine` microphone tap in parallel, and
`SpeechPipe` gives each side its own on-device `SFSpeechRecognizer`. Keeping them separate is what lets Earshot know who
said what, which in turn is what lets it answer only the questions that were put *to you*. In **In person** mode the
system-audio side is simply not started.

When you are not wearing headphones the microphone picks up the other side as well, a few hundred milliseconds behind
the tap. The echo filter in `Transcript` compares the two streams and drops the duplicated text; the unit suite has a
dedicated `Echo` section for it.

## Context: one continuing chat

Open the context window with the paperclip or ⌃⌥K. Drop in files (PDF, scans, Word, PowerPoint, Excel, text, code, images,
folders) and tell Claude who you are meeting and how you like your answers.

- Files, that chat, your calls and Claude's answers are one conversation. Claude reads each thing once and remembers it;
  every question only adds what is new.
- The notes of finished calls stay in the chat, so a later call can build on them. Right-click one to remove it.
- **Start a new chat** in the "…" menu makes Claude forget the chat and the calls. Your files and the saved conversations
  stay.
- Turning off or removing a file makes Claude forget it. It then starts afresh with everything else.
- Claude leaves [brackets] where something about you is not in there.

After ten unused minutes, or when the app is opened again, the conversation is started afresh from the files, the chat and
the notes. That is one more reading, not one per question. If a question comes in while Claude is still busy with
another, a second Claude answers it with the full picture, and the conversation is told what it said.

### What a dropped file becomes

`FileText` pulls plain text out of whatever you give it, entirely on this Mac. Nothing a file links to is fetched.

| You drop | What happens |
|---|---|
| `pdf` | Text per page; a page with almost no text is treated as a scan and run through Vision OCR |
| `docx`, `doc`, `rtf`, `rtfd`, `odt`, `webarchive` | `textutil -noload` (so remote references are never fetched) |
| `pptx`, `xlsx` | The archive is opened directly and the slide or sheet parts are read |
| `html`, `htm` | `textutil`, with the encoding pinned to UTF-8 when the file declares none |
| Images | Vision OCR |
| Plain text and source code | Read as UTF-8; a file with NUL bytes in its first 8 KB is refused as binary |
| A folder | Walked, up to 5000 files |

Files over 20 MB, archives that expand out of proportion, and anything that busts the library's total text budget are
refused with a message rather than silently truncated.

## Shortcuts

They work in every app. Change them in Settings › Shortcuts.

| Keys | |
|---|---|
| ⌃⌥H | Show or hide the overlay |
| ⌃⌥R | Start or stop listening |
| ⌃⌥A | Suggest reply |
| ⌃⌥S | Read screen |
| ⌃⌥F | Follow-ups |
| ⌃⌥C | Recap |
| ⌃⌥↩ | Type a question |
| ⌃⌥M | Collapse or expand the overlay |
| ⌃⌥T | Switch between answers and transcript |
| ⌃⌥K | Open context |

"Clear answers" has no shortcut until you give it one.

## Settings

| | |
|---|---|
| **Mode** | On a call (system audio + microphone) or In person (microphone only) |
| **Connection** | Claude Code login or API key |
| **Model** | Opus 5.6 (default), Sonnet 5.6, or Haiku 5.5 |
| **Language** | Which locale the on-device recognizer transcribes in; your current locale by default |
| **Answer by itself** | Whether detected questions are answered without being asked. On by default |
| **Send the screen with automatic answers** | Attaches a screenshot to answers Earshot raises on its own |
| **Send the screen when I ask** | Attaches a screenshot to questions you type |
| **Keep the audio as well as the transcript** | Writes the captured audio next to the transcript. Off by default |
| **Always listen** | Listening starts with the app and carries from one conversation to the next |

## Connecting to Claude

By default Earshot uses the Claude Code login on this Mac, so it counts towards that plan's limits. You can use an API key
instead (Settings › General); it is kept in the keychain. Claude Opus 5.6 is the default model. On the API it requires
30-day data retention; choose another model if your organization does not allow that.

Both paths go through the same `ClaudeClient` protocol and consume the same streaming event shape, so the rest of the app
cannot tell them apart:

- **`ClaudeCodeClient`** spawns `claude -p --output-format stream-json`, with the system prompt handed over as a file and
  the thinking effort set per request. A long-lived chat process is kept open for the running conversation; one-off
  requests get their own process.
- **`ClaudeAPIClient`** posts to the Messages API with `stream: true`, prompt caching on the settled transcript chunks,
  and a model fallback for every model but Haiku, which has none.

If `claude` is not on this Mac at all, Settings opens on the API-key option instead.

### Prompt caching

`Prompts` cuts the transcript into fixed 20-line chunks. A finished chunk never changes again, so it can carry a
`cache_control` marker and be reused across every later question in the call. Only the tail of the conversation is new
text on each request, which is what keeps the automatic answers quick and cheap on a long call.

## What goes where

- Audio is transcribed on this Mac by Apple's speech recognition and is not uploaded. It is discarded unless you turn on
  "Keep the audio as well as the transcript".
- The transcript, your context and any screenshot you ask for are sent to Claude.
- Transcripts, answers and notes are saved in `~/Library/Application Support/Earshot/Sessions`, the context in
  `~/Library/Application Support/Earshot/Context`.
- The API key, when you use one, is in the login keychain, not in the preferences.
- The panel is an ordinary window: it can show up when you share your whole screen. Share a single window to keep it out.
- Recording people without telling them is illegal in many places. Tell them.

Set `EARSHOT_HOME` to move all of that somewhere else, which is what the self-test does.

## How it works

`AudioCapture` (Core Audio process tap and microphone) → `SpeechPipe` (one on-device recognizer per side) → `AppModel`
→ `QuestionDetector` (a quick local check) → `Assistant` (the conversation; `Knowledge` tracks what Claude has been told)
→ `ClaudeClient` → `OverlayView`.

The local check is generous, and Claude replies SKIP when something was not a real question for the user.

That two-stage filter is deliberate. `QuestionDetector` is cheap, runs on every turn, and is tuned to over-fire: it would
rather wake Claude for a rhetorical aside than miss a real question. Claude then declines the ones that were not meant
for you by answering with the single word `SKIP`, which `Prompts.isSkip` catches before anything reaches the screen.
Requests the *user* clicked can never be skipped — `Request.canSkip` is true only for automatic answers.

`Knowledge` is the other half of keeping requests small. It records which files, chat messages and prior answers Claude has
already been shown in this conversation, so each new question carries only what is new. When the conversation is restarted
— after ten idle minutes, or when the app is reopened — the whole picture is re-read exactly once.

## Source layout

```
Sources/
  EarshotCore/        Pure logic, no AppKit, fully unit-tested
    Transcript.swift        Turns, speakers, chunking, echo removal
    QuestionDetector.swift  The cheap local "was that a question" check
    Prompts.swift           Request kinds, system prompt, prompt assembly, caching, SKIP
    ClaudeEvents.swift      Parses both the Messages API stream and Claude Code's stream-json
    Context.swift           The context library: files, chat, limits
    Knowledge.swift         What Claude has already been told
    Markdown.swift          The small subset of Markdown the overlay renders
    Shortcut.swift          Key combinations and their display form
  Earshot/            The app: AppKit, SwiftUI, Core Audio, Speech, Vision
    main.swift              Entry point and argument dispatch
    App.swift               NSApplication delegate, the floating panels
    AppModel.swift          The orchestrator: state, cards, the conversation lifecycle
    Assistant.swift         Drives a request through Claude and streams it to a card
    AudioCapture.swift      Microphone, system-audio process tap, file playback
    SpeechPipe.swift        One on-device recognizer per side
    ClaudeClient.swift      Claude Code and Messages API clients, keychain
    Session.swift           Writing transcripts, answers and notes to disk
    Settings.swift          Preferences
    SettingsView.swift      The Settings window
    ContextModel.swift      Context state
    ContextView.swift       The context window
    FileText.swift          Getting text out of dropped files
    ScreenReader.swift      Capturing the display under the pointer
    HotKeys.swift           Global shortcuts
    Views.swift             The overlay, cards, Markdown rendering
    Theme.swift             Colours, buttons, notices
    Developer.swift         --simulate, --context, --ask-image, --snapshot
    SelfTest.swift          --self-test, the end-to-end check
Support/              Info.plist, AppIcon.icns
Tests/EarshotCoreTests/
build.sh
```

The split is the point: everything that can be tested without a microphone, a window server or a network lives in
`EarshotCore`, and `Tests/` covers it. The `Earshot` target is the part that must touch the machine.

## Developer tools

To try the whole chain without a call, play recordings through it:

```bash
say -o them.aiff "What is the difference between a process and a thread?"
dist/Earshot.app/Contents/MacOS/Earshot --simulate them.aiff [me.aiff]
```

To check the real app, with its windows, typing and shortcuts, on recordings that last half a minute or more. Leave the Mac
alone while it runs, and unlocked, because it types:

```bash
EARSHOT_HOME=/tmp/earshot dist/Earshot.app/Contents/MacOS/Earshot --self-test them.aiff me.aiff
EARSHOT_QUIET=5 EARSHOT_HOME=/tmp/earshot dist/Earshot.app/Contents/MacOS/Earshot --self-test them.aiff me.aiff
```

The other flags:

| Flag | |
|---|---|
| `--simulate them.aiff [me.aiff]` | Runs audio files through the real pipeline, headless, printing what happens |
| `--context <paths…>` | Builds the context library from those paths and prints what Claude would be told |
| `--ask-image <image> <question>` | Sends one image and one question, to check the vision path |
| `--snapshot` | Captures the display under the pointer and writes it out |
| `--self-test them.aiff me.aiff` | Drives the real app end to end: windows, shortcuts, typing, notes |
| `--sample` | Opens the app with sample cards, for looking at the UI without talking |

| Variable | |
|---|---|
| `EARSHOT_HOME` | Where sessions and context are written. Point it at a scratch directory when testing |
| `EARSHOT_QUIET` | Seconds of silence that end a conversation. Three minutes normally; set it low to test the notes |
| `EARSHOT_KEEP_AUDIO` | Keep captured audio regardless of the setting |
| `EARSHOT_TRACE` | Verbose logging of the pipeline and of what is sent to Claude |

## Tests

```bash
./build.sh test
```

39 tests in 9 suites, using swift-testing. They cover turn-taking and chunking, echo removal between the two audio
sides, question detection across 28 cases, prompt assembly and the SKIP contract, both Claude stream formats, Markdown
parsing, shortcut encoding, and the context library's limits. The suite needs no microphone, no network and no Claude
access, and finishes in well under a second.

## Troubleshooting

**`redefinition of module 'SwiftBridging'`** — a duplicated module map in the Command Line Tools. `build.sh` already works
around this; if you are building by hand, that is what the VFS overlay in the script is for.

**macOS asks for the microphone again after every build** — expected with ad-hoc signing, because the signature changes
each time. Set `EARSHOT_SIGN_ID` to a stable identity.

**Nothing is transcribed from the other side** — check that Mode is "On a call" and that system audio recording is granted
in System Settings › Privacy & Security › Screen & System Audio Recording.

**The same sentence appears twice** — you are not wearing headphones, so the microphone is hearing the other side too.
The echo filter catches most of it, not all.

**Shortcuts do nothing in other apps** — grant Accessibility in System Settings › Privacy & Security.

**"Claude Code could not answer"** — run `claude -p hello` in a terminal to confirm the CLI is installed and signed in, or
switch to an API key in Settings › General.

## Legal and ethical use

Recording a conversation without telling the other people in it is illegal in many places, and wrong in most of the rest.
Tell them. Earshot is built for the person in the call, not for use on people who do not know it is running.
