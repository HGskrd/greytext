import Foundation

/// A piece of text the user typed, ready to be stored and indexed.
public struct Commit: Equatable {
    public let text: String
    /// True when this starts a new typing session (new field, cursor jump).
    public let newSession: Bool

    public init(text: String, newSession: Bool) { self.text = text; self.newSession = newSession }
}

/// Turns successive snapshots of "the text before the cursor" into typed text.
///
/// It records what the text became, not which keys were pressed: backspaced
/// typos disappear before anything is committed, pastes and cursor moves are
/// not mistaken for typing, and nothing is read from the keyboard itself.
public final class SegmentTracker {
    /// Largest insertion accepted as typing in one step (covers autocorrect, emoji, IME).
    public var maxStep = 12
    public var capturePastes = false

    private var key: String?
    private var lastLoc = 0
    private var lastCtx: [UInt16] = []
    private var lastTotal: Int?
    private var pending: [UInt16] = []
    private var needSep = true

    public init() {}

    public var hasPending: Bool { !pending.isEmpty }
    public var pendingCount: Int { pending.count }
    public var trackedKey: String? { key }

    /// Establish a baseline before a key is delivered to a newly focused field.
    /// Existing text is context only; it must never be emitted as typed text.
    public func prepare(key: String, loc: Int, ctx: [UInt16], total: Int?) -> [Commit] {
        guard key != self.key else { return [] }
        let out = endSession()
        start(key: key, loc: loc, ctx: ctx, total: total)
        return out
    }

    /// - Parameters:
    ///   - key: identity of the focused text element
    ///   - loc: cursor position in UTF-16 units
    ///   - ctx: the text in `[loc - ctx.count, loc)`
    ///   - total: length of the whole field, if known
    ///   - expectedInsert: the app itself just inserted an accepted suggestion
    public func update(key: String, loc: Int, ctx: [UInt16], total: Int?, expectedInsert: Bool = false, allowInsertion: Bool = true, confirmedTyping: Bool = false) -> [Commit] {
        guard key == self.key else {
            return prepare(key: key, loc: loc, ctx: ctx, total: total)
        }
        let s = loc - ctx.count, ls = lastLoc - lastCtx.count
        let aStart = max(s, ls), limit = min(loc, lastLoc)
        var cp = aStart
        while cp < limit && ctx[cp - s] == lastCtx[cp - ls] { cp += 1 }
        let del = lastLoc - cp, add = loc - cp

        // Continuity needs shared text in front of the edit (or the field start).
        var isEdit = (cp > aStart || aStart == 0) && del >= 0 && add >= 0
        if add > 0 && !allowInsertion { isEdit = false } // No typing event: context only.
        if isEdit && add > maxStep && !(expectedInsert || capturePastes) { isEdit = false }      // paste
        // Native inline predictions can change the exposed total independently
        // of the caret. Confirmed typing still follows the caret prefix.
        if isEdit, !confirmedTyping, let t = total, let lt = lastTotal, t - lt != add - del { isEdit = false }      // cursor move

        var out: [Commit] = []
        if !isEdit {
            out = flush()
            start(key: key, loc: loc, ctx: ctx, total: total)
            return out
        }
        if del > 0 {
            if del >= pending.count { pending.removeAll() } else { pending.removeLast(del) }
        }
        // The field was emptied (a sent message): what follows is unrelated.
        if loc == 0, del > 0, pending.isEmpty { needSep = true }
        if add > 0 { pending.append(contentsOf: ctx[(cp - s)...]) }
        lastLoc = loc; lastCtx = ctx; lastTotal = total

        if pending.last == 0x0A {
            out += flush()
        } else if pending.count > 200 {
            // Commit the older part, cutting at a space so no word or surrogate pair is split.
            if let cut = pending[..<(pending.count - 40)].lastIndex(of: 0x20) {
                let headPart = Array(pending[...cut])
                pending.removeFirst(cut + 1)
                out += emit(headPart)
            }
        }
        return out
    }

    /// Commit whatever is pending but keep the session (called after a pause in typing).
    public func flush() -> [Commit] {
        let p = pending
        pending.removeAll()
        return emit(p)
    }

    /// Commit and forget the current field (focus moved, app switched).
    public func endSession() -> [Commit] {
        let out = flush()
        key = nil; lastCtx = []; lastLoc = 0; lastTotal = nil; needSep = true
        return out
    }

    /// Drop pending text without committing it.
    public func discard() {
        pending.removeAll()
        key = nil; lastCtx = []; lastLoc = 0; lastTotal = nil; needSep = true
    }

    private func start(key: String, loc: Int, ctx: [UInt16], total: Int?) {
        self.key = key; lastLoc = loc; lastCtx = ctx; lastTotal = total
        pending.removeAll(); needSep = true
    }

    private func emit(_ units: [UInt16]) -> [Commit] {
        guard !units.isEmpty else { return [] }
        let c = Commit(text: String(decoding: units, as: UTF16.self), newSession: needSep)
        needSep = false
        return [c]
    }
}

/// Last line of defence for secrets typed into ordinary fields: anything that
/// looks like a password, key or card number is replaced by a separator
/// before it reaches the store or the index. Deliberately over-cautious.
public enum Scrubber {
    public static func scrub(_ input: String) -> String {
        // Card-like digit runs, even when grouped with spaces or dashes.
        var text = input.replacingOccurrences(of: "\u{1F}", with: "")
        if let re = try? NSRegularExpression(pattern: "\\d(?:[ -]?\\d){12,18}") {
            text = re.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "\u{1F}")
        }
        var out = "", token = ""
        func flushToken() {
            if !token.isEmpty { out += looksSecret(token) ? "\u{1E}" : token; token = "" }
        }
        for ch in text {
            if ch == "\u{1E}" { continue }
            if ch == "\u{1F}" { flushToken(); out.append("\u{1E}"); continue }
            if ch.isWhitespace { flushToken(); out.append(ch) } else { token.append(ch) }
        }
        flushToken()
        return out
    }

    static func looksSecret(_ raw: String) -> Bool {
        let t = raw.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?'\"()[]"))
        let n = t.count
        if n < 10 { return false }
        var lower = 0, upper = 0, digit = 0, symbol = 0
        for c in t {
            if c.isNumber { digit += 1 } else if c.isUppercase { upper += 1 } else if c.isLetter { lower += 1 } else { symbol += 1 }
        }
        if digit >= 12 && digit * 10 >= n * 8 { return true }                 // card and account numbers
        let classes = [lower, upper, digit, symbol].filter { $0 > 0 }.count
        if digit > 0 && classes >= 3 { return true }                           // passwords, tokens, most URLs with ids
        if n >= 24 && digit > 0 && symbol == 0 { return true }                 // hashes, API keys
        return false
    }
}
