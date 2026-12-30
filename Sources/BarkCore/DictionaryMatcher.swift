import Foundation

/// One `heard => written` replacement entry from `~/.config/buddadawg/dictionary`.
public struct DictionaryRule: Equatable, Sendable {
    public let heard: String
    public let written: String

    public init(heard: String, written: String) {
        self.heard = heard
        self.written = written
    }
}

/// Pure, precompiled dictionary replacement matcher.
///
/// Uses Unicode letter/number/underscore lookaround boundaries instead of `\b` so
/// entries starting or ending in punctuation (e.g. `u. i. => UI`, `c++ => C++`)
/// still match cleanly. Rules are sorted longest-`heard`-first so specific phrases
/// (`u. i. s => UIs`) take precedence over shorter prefixes (`u. i. => UI`).
public enum DictionaryMatcher {
    public struct Compiled: Sendable {
        fileprivate let entries: [(regex: NSRegularExpression, template: String)]

        public static let empty = Compiled(entries: [])
    }

    public static func parse(_ contents: String) -> [DictionaryRule] {
        var seen: Set<String> = []
        var rules: [DictionaryRule] = []
        for rawLine in contents.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"),
                  let arrow = line.range(of: "=>") else { continue }
            let heard = line[..<arrow.lowerBound].trimmingCharacters(in: .whitespaces)
            let written = line[arrow.upperBound...].trimmingCharacters(in: .whitespaces)
            guard !heard.isEmpty else { continue }
            let key = heard.lowercased()
            guard seen.insert(key).inserted else { continue }
            rules.append(DictionaryRule(heard: heard, written: written))
        }
        // Longer phrases match first so e.g. "u. i. s" beats "u. i." and "t three code" beats "t three".
        return rules.enumerated().sorted { a, b in
            if a.element.heard.count != b.element.heard.count {
                return a.element.heard.count > b.element.heard.count
            }
            return a.offset < b.offset
        }.map(\.element)
    }

    public static func compile(_ rules: [DictionaryRule]) -> Compiled {
        let entries: [(NSRegularExpression, String)] = rules.compactMap { rule in
            let escaped = NSRegularExpression.escapedPattern(for: rule.heard)
            let pattern = "(?<![\\p{L}\\p{N}_])" + escaped + "(?![\\p{L}\\p{N}_])"
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                return nil
            }
            let template = NSRegularExpression.escapedTemplate(for: rule.written)
            return (regex, template)
        }
        return Compiled(entries: entries)
    }

    public static func apply(_ text: String, compiled: Compiled) -> String {
        guard !text.isEmpty, !compiled.entries.isEmpty else { return text }
        var out = text
        for (regex, template) in compiled.entries {
            let range = NSRange(out.startIndex..., in: out)
            out = regex.stringByReplacingMatches(in: out, range: range, withTemplate: template)
        }
        return out
    }

    public static func apply(_ text: String, rules: [DictionaryRule]) -> String {
        apply(text, compiled: compile(rules))
    }
}
