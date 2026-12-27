import Foundation

public enum Block: Equatable, Sendable {
    case heading(String)
    case paragraph(String)
    case bullet(String, marker: String, level: Int)
    case code(String)
}

/// The small part of Markdown that Claude's answers use, tolerant of text that is still streaming.
public enum Markdown {
    public static func blocks(_ text: String) -> [Block] {
        var out: [Block] = [], code: [String]?, para: [String] = []
        func flush() {
            if !para.isEmpty { out.append(.paragraph(para.joined(separator: " "))) }
            para = []
        }
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") {
                if let c = code { out.append(.code(c.joined(separator: "\n"))); code = nil } else { flush(); code = [] }
                continue
            }
            if code != nil { code!.append(raw); continue }
            if line.isEmpty { flush(); continue }
            if line.hasPrefix("#") {
                flush()
                out.append(.heading(line.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)))
                continue
            }
            if let (marker, rest) = bullet(line) {
                flush()
                out.append(.bullet(rest, marker: marker, level: raw.prefix(while: { $0 == " " }).count / 2))
                continue
            }
            para.append(line)
        }
        if let c = code { out.append(.code(c.joined(separator: "\n"))) }
        flush()
        return out
    }

    private static func bullet(_ s: String) -> (String, String)? {
        for (p, m) in [("- [ ] ", "☐"), ("- [x] ", "☑"), ("- ", "•"), ("* ", "•"), ("• ", "•")] where s.hasPrefix(p) {
            return (m, String(s.dropFirst(p.count)))
        }
        let digits = s.prefix(while: \.isNumber)
        let after = s.dropFirst(digits.count)
        if !digits.isEmpty, digits.count <= 2, after.hasPrefix(". ") { return (digits + ".", String(after.dropFirst(2))) }
        return nil
    }
}
