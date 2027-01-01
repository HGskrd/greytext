import Foundation

/// An unordered histogram of words conditioned on up to two predecessors.
/// There are no offsets or keystrokes, but overlapping n-grams can reveal
/// original wording. Encrypt these records just like the older exact history.
public struct WordCounts: Codable, Equatable {
    public let byteCount: Int
    public private(set) var transitions: [String: [String: Int]] = [:]
    public var wordCount: Int { transitions.values.reduce(0) { $0 + $1.values.reduce(0, +) } }

    public init(scrubbed text: String) {
        byteCount = text.utf8.count
        for line in text.split(whereSeparator: { $0.isNewline || $0 == "\u{1E}" }) {
            var previous = "", last = ""
            let tokens = line.split(whereSeparator: \.isWhitespace)
            for (i, token) in tokens.enumerated() {
                guard token.utf8.count <= 48, !token.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                    previous = ""; last = ""
                    continue
                }
                let word = String(token)
                let complete = i + 1 == tokens.count && line.last?.isWhitespace == false
                transitions[previous, default: [:]][word + (complete ? "\u{1E}" : " "), default: 0] += 1
                previous = last.isEmpty ? word : last + " " + word
                last = word
            }
        }
    }

    /// Keep a reproducible update order when two continuations tie in frequency.
    public func forEach(_ body: (_ previous: String, _ word: String, _ count: Int) -> Void) {
        for previous in transitions.keys.sorted() {
            guard let next = transitions[previous] else { continue }
            for word in next.keys.sorted() { body(previous, word, next[word]!) }
        }
    }

    public func contains(_ phrase: String) -> Bool {
        guard !phrase.isEmpty else { return false }
        let query = phrase.lowercased()
        return transitions.contains { previous, counts in
            counts.keys.contains { (previous + " " + $0).lowercased().contains(query) }
        }
    }
}
