import Foundation

public enum NoteFormatting {
    public static func splitTrailingURL(_ notes: String, known: String? = nil) -> (body: String, url: String?) {
        var lines = notes.components(separatedBy: "\n")
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        guard let last = lines.last else { return (notes, nil) }
        let candidate = last.trimmingCharacters(in: .whitespaces)
        guard isLinkURL(candidate) || (known != nil && candidate == known) else { return (notes, nil) }
        lines.removeLast()
        while let l = lines.last, l.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        return (lines.joined(separator: "\n"), candidate)
    }

    public static func appendingURL(_ url: String, to notes: String) -> String {
        if containsLink(url, in: notes) { return notes }
        let body = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        return body.isEmpty ? url : body + "\n\n" + url
    }

    public static func containsLink(_ url: String, in notes: String) -> Bool {
        guard !url.isEmpty else { return false }
        var search = notes.startIndex..<notes.endIndex
        while let hit = notes.range(of: url, range: search) {
            if !continuesURL(notes[hit.upperBound...]) { return true }
            search = hit.upperBound..<notes.endIndex
        }
        return false
    }

    private static func continuesURL(_ rest: Substring) -> Bool {
        guard let next = rest.first else { return false }
        let after = rest.dropFirst().first
        if next == "/" || next == "." || next == "," { return after.map { $0.isLetter || $0.isNumber || "/?#&=%-_~+:@".contains($0) } ?? false }
        return next.isLetter || next.isNumber || "?#&=%-_~+:@".contains(next)
    }

    public static func isLinkURL(_ s: String) -> Bool {
        guard !s.isEmpty, !s.contains(where: \.isWhitespace),
              let comps = URLComponents(string: s), let scheme = comps.scheme, !scheme.isEmpty,
              scheme.allSatisfy({ $0.isLetter || $0.isNumber || "+-.".contains($0) }) else { return false }
        if scheme == "http" || scheme == "https" { return !(comps.host ?? "").isEmpty }
        return s.hasPrefix(scheme + "://")
    }

    public static func plainText(fromMarkdown markdown: String) -> String {
        markdown.components(separatedBy: "\n").map(plainLine).joined(separator: "\n")
    }

    private static func plainLine(_ line: String) -> String {
        var s = line
        if let r = s.range(of: #"^\s{0,3}#{1,6}\s+"#, options: .regularExpression) { s.removeSubrange(r) }
        s = replace(#"\[([^\]\n]+)\]\(([^)\s]+)\)"#, in: s) { g in
            let text = g[1], url = g[2]
            return text == url ? url : "\(text) (\(url))"
        }
        s = replace(#"`([^`\n]+)`"#, in: s) { $0[1] }
        s = replace(#"\*\*(\S(?:[^*\n]*\S)?)\*\*"#, in: s) { $0[1] }
        s = replace(#"(?<![\w])__(\S(?:[^_\n]*\S)?)__(?![\w])"#, in: s) { $0[1] }
        s = replace(#"~~(\S(?:[^~\n]*\S)?)~~"#, in: s) { $0[1] }
        s = replace(#"(?<![\w*])\*(\S(?:[^*\n]*\S)?)\*(?![\w*])"#, in: s) { $0[1] }
        return s
    }

    private static func replace(_ pattern: String, in s: String, with transform: ([String]) -> String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return s }
        let ns = s as NSString
        var out = ""
        var cursor = 0
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
            let groups = (0..<m.numberOfRanges).map { i -> String in
                let r = m.range(at: i)
                return r.location == NSNotFound ? "" : ns.substring(with: r)
            }
            out += transform(groups)
            cursor = m.range.location + m.range.length
        }
        out += ns.substring(from: cursor)
        return out
    }
}
