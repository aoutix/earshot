import AVFoundation
import EarshotCore
import Speech

enum SpeechSetup {
    static func locale(for identifier: String) async -> Locale? {
        if let l = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: identifier)) { return l }
        return await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US"))
    }

    static func transcriber(_ locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults, .fastResults],
                          attributeOptions: [])
    }

    /// Downloads Apple's speech model for the language if this Mac does not have it yet.
    static func install(_ locale: Locale, downloading: () -> Void) async throws {
        if await AssetInventory.status(forModules: [transcriber(locale)]) != .installed { downloading() }
        if let r = try await AssetInventory.assetInstallationRequest(supporting: [transcriber(locale)]) {
            try await r.downloadAndInstall()
        }
    }
}

/// Turns one audio source into text, on this Mac. `feed` may be called from any thread.
final class SpeechPipe: @unchecked Sendable {
    struct Handlers {
        var partial: @MainActor (String) -> Void
        var final: @MainActor (String) -> Void
        var failed: @MainActor (String) -> Void
    }

    private static let trace = ProcessInfo.processInfo.environment["EARSHOT_TRACE"] != nil

    /// One run of Apple's recognizer. Replaced if the recognizer stops with an error.
    private struct Recognizer {
        let analyzer: SpeechAnalyzer
        let input: AsyncStream<AnalyzerInput>.Continuation
        let results: Task<Void, Never>
    }

    private let locale: Locale
    private let handlers: Handlers
    private let recording: URL?
    private let queue = DispatchQueue(label: "earshot.speech")

    // Everything below is only touched on `queue`.
    private var recognizer: Recognizer?
    private var format: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var file: AVAudioFile?
    private var timer: DispatchSourceTimer?
    private var lastBuffer = DispatchTime.now()
    private var pending = ""
    private var failures = 0
    private var stopped = false
    private var heard = false

    /// True once any sound at all has come through this source.
    var hasHeardSound: Bool { queue.sync { heard } }

    init(locale: Locale, recording: URL?, handlers: Handlers) {
        self.locale = locale
        self.recording = recording
        self.handlers = handlers
    }

    func start() async throws {
        try await recognize()
        queue.sync {
            if let recording, let format {
                file = try? AVAudioFile(forWriting: recording, settings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: format.sampleRate, AVNumberOfChannelsKey: 1,
                ], commonFormat: format.commonFormat, interleaved: format.isInterleaved)
            }
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 0.25, repeating: 0.25)
            t.setEventHandler { [weak self] in self?.fillGap() }
            t.resume()
            timer = t
        }
    }

    private func recognize() async throws {
        let transcriber = SpeechSetup.transcriber(locale)
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw AppError("Speech recognition is not available for \(locale.identifier) on this Mac.")
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let (stream, input) = AsyncStream<AnalyzerInput>.makeStream()
        try await analyzer.prepareToAnalyze(in: format)
        try await analyzer.start(inputSequence: stream)
        let results = Task { [weak self] in
            do {
                for try await r in transcriber.results { await self?.received(String(r.text.characters), isFinal: r.isFinal) }
            } catch { await self?.recover(from: error) }
        }
        let late = queue.sync {
            guard !stopped else { return true }
            self.format = format
            recognizer = Recognizer(analyzer: analyzer, input: input, results: results)
            return false
        }
        if late { input.finish(); await analyzer.cancelAndFinishNow() }
    }

    private func received(_ raw: String, isFinal: Bool) async {
        let words = TextTools.cleanSegment(raw)
        let text = queue.sync {
            if Self.trace { print(isFinal ? "      FINAL" : "      ...", raw, "| pending:", pending) }
            // The recognizer can commit bare punctuation in place of words it has already shown. Keep the words.
            let text = isFinal && words.isEmpty ? pending : words
            pending = isFinal ? "" : words
            if isFinal { failures = 0 }
            return text
        }
        if isFinal, !text.isEmpty { await handlers.final(text) } else { await handlers.partial(isFinal ? "" : text) }
    }

    /// Starts a new recognizer after an error, so that one bad moment does not end the transcript.
    private func recover(from error: Error) async {
        let (lost, attempt): (String, Int?) = queue.sync {
            guard !stopped else { return ("", nil) }
            recognizer?.input.finish()
            recognizer = nil
            failures += 1
            defer { pending = "" }
            return (pending, failures)
        }
        guard let attempt else { return }
        if !lost.isEmpty { await handlers.final(lost) }
        if attempt <= 3 {
            try? await Task.sleep(for: .milliseconds(300 * attempt))
            do { try await recognize(); return } catch {}
        }
        await handlers.failed(error.localizedDescription)
    }

    func feed(_ buffer: AVAudioPCMBuffer) {
        queue.async { [self] in
            guard !stopped, let format, let buffer = Self.mono(buffer), buffer.frameLength > 0 else { return }
            if converter == nil || converter!.inputFormat != buffer.format {
                converter = AVAudioConverter(from: buffer.format, to: format)
                converter?.downmix = true
            }
            guard let converter else { return }
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * format.sampleRate / buffer.format.sampleRate) + 64
            guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
            var used = false
            converter.convert(to: out, error: nil) { _, status in
                if used { status.pointee = .noDataNow; return nil }
                used = true
                status.pointee = .haveData
                return buffer
            }
            guard out.frameLength > 0 else { return }
            lastBuffer = .now()
            if !heard { heard = Self.hasSound(out) }
            try? file?.write(from: out)
            recognizer?.input.yield(AnalyzerInput(buffer: out))
        }
    }

    /// The recognizer finishes a sentence once it hears a pause. When a source stops sending audio altogether, as
    /// system audio does when nothing plays, supply the silence. Asking the recognizer to commit early instead
    /// garbles whatever is said next.
    private func fillGap() {
        guard !stopped, let format else { return }
        let gap = Double(DispatchTime.now().uptimeNanoseconds - lastBuffer.uptimeNanoseconds) / 1e9
        guard gap > 0.4, gap < 5 || !pending.isEmpty,
              let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(format.sampleRate / 4)) else { return }
        silence.frameLength = silence.frameCapacity
        for b in UnsafeMutableAudioBufferListPointer(silence.mutableAudioBufferList) { memset(b.mData, 0, Int(b.mDataByteSize)) }
        try? file?.write(from: silence)
        recognizer?.input.yield(AnalyzerInput(buffer: silence))
    }

    /// Finishes the last sentence. Gives up after three seconds, so stopping can never hang the app.
    func stop() async {
        let last: Recognizer? = queue.sync {
            guard !stopped else { return nil }
            stopped = true
            timer?.cancel()
            recognizer?.input.finish()
            file = nil // closes the recording
            return recognizer
        }
        guard let last else { return }
        let done = Flag()
        Task {
            try? await last.analyzer.finalizeAndFinishThroughEndOfInput()
            await last.results.value
            done.set()
        }
        for _ in 0..<60 where !done.isSet { try? await Task.sleep(for: .milliseconds(50)) }
        if !done.isSet {
            last.results.cancel()
            Task { await last.analyzer.cancelAndFinishNow() }
        }
    }

    /// The converter turns more than two channels into silence, so mix those here.
    static func mono(_ b: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let channels = Int(b.format.channelCount), frames = Int(b.frameLength)
        guard channels > 2 else { return b }
        guard let float = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: b.format.sampleRate, channels: 1, interleaved: false),
              let out = AVAudioPCMBuffer(pcmFormat: float, frameCapacity: b.frameCapacity), let to = out.floatChannelData?[0] else { return nil }
        out.frameLength = b.frameLength
        let step = b.stride, gain = 1 / Float(channels).squareRoot()
        for i in 0..<frames {
            var sum: Float = 0
            if let p = b.floatChannelData {
                for c in 0..<channels { sum += p[c][i * step] }
            } else if let p = b.int16ChannelData {
                for c in 0..<channels { sum += Float(p[c][i * step]) / 32768 }
            } else { return nil }
            to[i] = max(-1, min(1, sum * gain))
        }
        return out
    }

    private static func hasSound(_ b: AVAudioPCMBuffer) -> Bool {
        let n = Int(b.frameLength)
        if let p = b.int16ChannelData?[0] { return (0..<n).contains { p[$0] != 0 } }
        if let p = b.floatChannelData?[0] { return (0..<n).contains { p[$0] != 0 } }
        return false
    }
}

final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    /// Returns false if it was already set.
    @discardableResult func set() -> Bool { lock.withLock { defer { value = true }; return !value } }
}

struct AppError: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}
