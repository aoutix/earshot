import AVFoundation
import CoreAudio

/// A place sound comes from. `start` delivers buffers the receiver may keep.
protocol AudioSource: AnyObject {
    /// `trouble` gets a message when sound stops arriving and nil once it is back. It is called on the main queue.
    func start(_ handler: @escaping (AVAudioPCMBuffer) -> Void, trouble: @escaping (String?) -> Void) throws
    func stop()
}

final class Microphone: AudioSource {
    private var engine = AVAudioEngine()
    private var observer: NSObjectProtocol?
    private var handler: ((AVAudioPCMBuffer) -> Void)?
    private var trouble: (String?) -> Void = { _ in }
    private var retry: DispatchWorkItem?

    static func allowed() async -> Bool { await AVCaptureDevice.requestAccess(for: .audio) }

    func start(_ handler: @escaping (AVAudioPCMBuffer) -> Void, trouble: @escaping (String?) -> Void) throws {
        self.handler = handler
        self.trouble = trouble
        do { try run() } catch { stop(); throw error }
        // Plugging in headphones stops the engine; carry on with the new device.
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] n in
            guard let self, n.object as? AVAudioEngine === self.engine else { return }
            self.reopen(attempt: 0)
        }
    }

    private func run() throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw AppError("No microphone was found.") }
        let handler = handler
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in handler?(buffer) }
        engine.prepare()
        try engine.start()
    }

    private func reopen(attempt: Int) {
        retry?.cancel()
        // Outside the notification that asked for it: the engine must not be freed in its own callback.
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.handler != nil else { return }
            self.engine.inputNode.removeTap(onBus: 0)
            self.engine.stop()
            self.engine = AVAudioEngine()
            do { try self.run(); self.trouble(nil) } catch {
                // A new device can take a moment to appear, so only mention it if it lasts. Never give up.
                if attempt == 4 { self.trouble("The microphone stopped. Earshot is trying to get it back.") }
                self.reopen(attempt: attempt + 1)
            }
        }
        retry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (attempt < 5 ? 0.4 : 3), execute: work)
    }

    func stop() {
        retry?.cancel()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        handler = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }
}

/// Everything this Mac is playing, through a Core Audio process tap. Needs only the "System Audio Recording"
/// permission, not screen recording. Without that permission macOS delivers silence rather than an error.
final class SystemAudio: AudioSource {
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var proc: AudioDeviceIOProcID?
    private var handler: ((AVAudioPCMBuffer) -> Void)?
    private var trouble: (String?) -> Void = { _ in }
    private var openedFormat = AudioStreamBasicDescription()
    private var openedOutput = AudioObjectID(kAudioObjectUnknown)
    private var watch: Timer?
    private var failures = 0
    private let queue = DispatchQueue(label: "earshot.system-audio", qos: .userInitiated)

    func start(_ handler: @escaping (AVAudioPCMBuffer) -> Void, trouble: @escaping (String?) -> Void) throws {
        self.handler = handler
        self.trouble = trouble
        do { try open() } catch { close(); self.handler = nil; throw error }
        // Follow the user between speakers and headphones. A Bluetooth headset can also change its sample rate when
        // the microphone opens, without the output device changing, so compare both rather than wait to be told.
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.check() }
        RunLoop.main.add(t, forMode: .common)
        watch = t
    }

    private func check() {
        guard handler != nil else { return }
        if device != kAudioObjectUnknown, Self.output() == openedOutput, let now = Self.format(of: tap),
           now.mSampleRate == openedFormat.mSampleRate, now.mChannelsPerFrame == openedFormat.mChannelsPerFrame { return }
        close()
        do {
            try open()
            if failures >= 3 { trouble(nil) }
            failures = 0
        } catch {
            close()
            failures += 1
            if failures == 3 { trouble("Your Mac's audio stopped coming through. Earshot is trying to get it back.") }
        }
    }

    private static func output() -> AudioObjectID {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var id = AudioObjectID(kAudioObjectUnknown), size = UInt32(MemoryLayout<AudioObjectID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id)
        return id
    }

    private static func format(of tap: AudioObjectID) -> AudioStreamBasicDescription? {
        var stream = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout.size(ofValue: stream))
        var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        return AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &stream) == noErr ? stream : nil
    }

    private func open() throws {
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.uuid = UUID()
        description.name = "Earshot"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        openedOutput = Self.output()
        try check(AudioHardwareCreateProcessTap(description, &tap), "listen to this Mac's audio")
        guard var stream = Self.format(of: tap), let format = AVAudioFormat(streamDescription: &stream) else {
            throw AppError("This Mac's audio is in a format Earshot can't read.")
        }
        openedFormat = stream

        // Not kAudioAggregateDeviceTapAutoStartKey: with it, starting waits until something plays.
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Earshot",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceSubDeviceListKey: [] as [Any],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: description.uuid.uuidString, kAudioSubTapDriftCompensationKey: true,
            ]],
        ]
        try check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &device), "open this Mac's audio")

        let handler = handler
        try check(AudioDeviceCreateIOProcIDWithBlock(&proc, device, queue) { _, input, _, _, _ in
            // The memory belongs to Core Audio and is reused after this returns, so copy it.
            guard let view = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input),
                  let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: max(view.frameLength, 1)) else { return }
            copy.frameLength = view.frameLength
            let from = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: view.audioBufferList))
            let to = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
            for (f, t) in zip(from, to) {
                if let s = f.mData, let d = t.mData { memcpy(d, s, Int(min(f.mDataByteSize, t.mDataByteSize))) }
            }
            handler?(copy)
        }, "read this Mac's audio")
        try check(AudioDeviceStart(device, proc), "start this Mac's audio")
    }

    private func close() {
        if device != kAudioObjectUnknown {
            if let proc {
                AudioDeviceStop(device, proc)
                AudioDeviceDestroyIOProcID(device, proc)
            }
            AudioHardwareDestroyAggregateDevice(device)
        }
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
        proc = nil
        device = AudioObjectID(kAudioObjectUnknown)
        tap = AudioObjectID(kAudioObjectUnknown)
    }

    func stop() {
        watch?.invalidate()
        watch = nil
        handler = nil
        close()
    }

    /// Whether some other app is playing audio right now. Used to tell "nothing is playing" from "not permitted".
    static var somethingIsPlaying: Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return false }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return false }
        return ids.contains { id in
            var running: UInt32 = 0, pid: pid_t = 0
            var n = UInt32(MemoryLayout<UInt32>.size)
            var a = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyIsRunningOutput,
                                               mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            guard AudioObjectGetPropertyData(id, &a, 0, nil, &n, &running) == noErr, running != 0 else { return false }
            a.mSelector = kAudioProcessPropertyPID
            n = UInt32(MemoryLayout<pid_t>.size)
            AudioObjectGetPropertyData(id, &a, 0, nil, &n, &pid)
            return pid != getpid()
        }
    }

    private func check(_ status: OSStatus, _ action: String) throws {
        guard status == noErr else { throw AppError("Could not \(action) (error \(status)).") }
    }
}

/// Plays an audio file in real time. Used by `--simulate`.
final class FileSource: AudioSource {
    private let url: URL
    private var running = false
    private(set) var finished = false
    init(_ url: URL) { self.url = url }

    func start(_ handler: @escaping (AVAudioPCMBuffer) -> Void, trouble: @escaping (String?) -> Void) throws {
        let file = try AVAudioFile(forReading: url)
        running = true
        Thread.detachNewThread { [weak self] in
            let frames = AVAudioFrameCount(file.processingFormat.sampleRate / 10)
            var next = Date()
            while self?.running == true, let b = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames),
                  (try? file.read(into: b, frameCount: frames)) != nil, b.frameLength > 0 {
                handler(b)
                next += 0.1
                Thread.sleep(until: next)
            }
            self?.finished = true
        }
    }

    func stop() { running = false }
}
