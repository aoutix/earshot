import EarshotCore
import Foundation

/// One conversation on disk. The transcript is written line by line, so nothing is lost if the app quits.
final class Session {
    static let home: URL = {
        if let p = ProcessInfo.processInfo.environment["EARSHOT_HOME"] { return URL(fileURLWithPath: p, isDirectory: true) }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "Earshot")
    }()
    static var folder: URL { home.appending(path: "Sessions") }

    let directory: URL
    let started = Date()

    init() throws {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        directory = Self.folder.appending(path: f.string(from: started))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    func add(_ line: Line) {
        append("**\(line.speaker.label)** \(line.time.formatted(date: .omitted, time: .standard)): \(line.text)\n\n", to: "transcript.md")
    }

    func add(answer: String, title: String) {
        append("## \(title)\n\n\(answer)\n\n", to: "answers.md")
    }

    /// Removes the folder if nothing was written to it.
    func discardIfEmpty() { rmdir(directory.path) }

    func save(notes: String) {
        makeFolder()
        try? Data(notes.utf8).write(to: directory.appending(path: "notes.md"), options: .atomic)
    }

    func recording(_ speaker: Speaker) -> URL { directory.appending(path: "\(speaker.label.lowercased()).m4a") }

    private func makeFolder() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    private func append(_ s: String, to name: String) {
        makeFolder()
        let url = directory.appending(path: name)
        if let h = try? FileHandle(forWritingTo: url) {
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: Data(s.utf8))
        } else {
            try? Data(s.utf8).write(to: url)
        }
    }
}
