import Foundation

public enum ClaudeEvent: Equatable, Sendable {
    case started
    case text(String)
    case stopped(reason: String, detail: String?)
    case failed(String)
    /// Claude Code's closing summary for the request.
    case finished
}

public enum ClaudeEventParser {
    /// One `data:` payload from the Messages API stream.
    public static func api(_ json: Data) -> ClaudeEvent? {
        guard let d = object(json) else { return nil }
        return event(d)
    }

    /// One line of `claude -p --output-format stream-json`.
    public static func claudeCode(_ json: Data) -> ClaudeEvent? {
        guard let d = object(json) else { return nil }
        switch d["type"] as? String {
        case "stream_event":
            return (d["event"] as? [String: Any]).flatMap(event)
        case "result":
            guard d["is_error"] as? Bool == true else { return .finished }
            let message = d["result"] as? String ?? (d["errors"] as? [String])?.joined(separator: "\n")
            return .failed(message ?? "Claude Code could not answer.")
        default:
            return nil
        }
    }

    public static func errorMessage(_ json: Data) -> String? {
        (object(json)?["error"] as? [String: Any])?["message"] as? String
    }

    private static func object(_ json: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: json)) as? [String: Any]
    }

    private static func event(_ d: [String: Any]) -> ClaudeEvent? {
        switch d["type"] as? String {
        case "message_start":
            return .started
        case "content_block_delta":
            guard let delta = d["delta"] as? [String: Any], delta["type"] as? String == "text_delta",
                  let t = delta["text"] as? String else { return nil }
            return .text(t)
        case "message_delta":
            guard let delta = d["delta"] as? [String: Any], let reason = delta["stop_reason"] as? String else { return nil }
            return .stopped(reason: reason, detail: (delta["stop_details"] as? [String: Any])?["explanation"] as? String)
        case "error":
            return .failed((d["error"] as? [String: Any])?["message"] as? String ?? "The Claude API returned an error.")
        default:
            return nil
        }
    }
}

/// Splits a byte stream into lines, whatever sizes the chunks arrive in.
public struct LineSplitter {
    private var buffer = Data()
    public init() {}

    public mutating func add(_ data: Data) -> [Data] {
        buffer.append(data)
        var out: [Data] = []
        while let i = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<i]
            if !line.isEmpty { out.append(Data(line)) }
            buffer.removeSubrange(buffer.startIndex...i)
        }
        return out
    }

    public mutating func flush() -> Data? {
        defer { buffer = Data() }
        return buffer.isEmpty ? nil : buffer
    }
}
