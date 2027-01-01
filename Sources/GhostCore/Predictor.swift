import Foundation

public struct Suggestion: Equatable {
    public let text: String
    /// Cumulative probability of the part that clears the threshold.
    public let confidence: Double
    /// Cumulative probability at each character of `text`.
    public let probs: [Double]
    /// Characters that clear the threshold. Anything after is a visible guess.
    public let head: Int

    public init(text: String, confidence: Double, probs: [Double], head: Int) {
        self.text = text; self.confidence = confidence; self.probs = probs; self.head = head
    }

    /// The first `count` characters, or nil if nothing useful is left.
    public func prefix(_ count: Int) -> Suggestion? {
        if count >= text.count { return self }
        var cut = String(text.prefix(max(0, count)))
        while cut.last?.isWhitespace == true { cut.removeLast() }
        guard cut.trimmingCharacters(in: .whitespaces).count >= 2 else { return nil }
        return Suggestion(text: cut, confidence: confidence, probs: Array(probs.prefix(cut.count)), head: min(head, cut.count))
    }
}

extension Suggestion {
    /// The next word, however unsure, then further words only while each stays above `floor`.
    public func guessing(noFurtherThan floor: Double) -> Suggestion {
        var keep = 0
        while keep < text.count {
            let end = keep + WordStep.next(String(text.dropFirst(keep))).count
            if keep > 0, probs[end - 1] < floor { break }
            keep = end
        }
        return Suggestion(text: String(text.prefix(keep)), confidence: confidence, probs: Array(probs.prefix(keep)), head: min(head, keep))
    }

    /// What is left once the first `n` characters are in the field; nil if only space is.
    public func dropping(_ n: Int) -> Suggestion? {
        let left = String(text.dropFirst(n))
        guard !left.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return Suggestion(text: left, confidence: confidence, probs: Array(probs.dropFirst(n)), head: max(0, head - n))
    }
}

/// Tab takes one word at a time; these are the pure parts of that.
public enum WordStep {
    /// Leading whitespace plus the next run of non-whitespace.
    public static func next(_ text: String) -> String {
        guard let word = text.firstIndex(where: { !$0.isWhitespace }) else { return text }
        return String(text[..<(text[word...].firstIndex(where: \.isWhitespace) ?? text.endIndex)])
    }

    /// After inserting text we know what the field will say before it says so.
    /// True if the field shows the expected text, or an earlier point on the way to it.
    public static func reached(before: String, loc: Int, expectedBefore: String, expectedLoc: Int, inFlight: Bool) -> Bool {
        let lag = expectedLoc - loc
        if lag == 0 { return before == expectedBefore }
        guard inFlight, lag > 0, lag <= 64 else { return false }
        let expected = Array(expectedBefore.utf16.dropLast(lag)), actual = Array(before.utf16)
        let n = min(expected.count, actual.count)
        return expected.suffix(n) == actual.suffix(n)
    }
}

/// Keeps the model's state in step with the text before the cursor and turns
/// a confident next-byte prediction into a word or phrase by repeated lookup.
public final class Predictor {
    public typealias HintFn = ([UInt8]) -> HintSlots

    public let model: TinyGRU
    private var consumed: [UInt8] = []
    private var h: [Float]
    private var logits: [Float] = []
    private var ring: [(h: [Float], logits: [Float])] = []   // recent states, for backspace
    private let ringSize = 33
    // A user often types part of a suggestion. The rollout has already run
    // these exact model steps. Reuse only while both the bytes and hints agree.
    private struct Step {
        let byte: UInt8, p: Double, hints: HintSlots
        let h: [Float], logits: [Float]
    }
    private var forecast: ArraySlice<Step> = []

    public init(model: TinyGRU) {
        self.model = model
        h = model.zeroState()
    }

    public func reset() {
        consumed = []; ring = []; forecast = []; logits = []; h = model.zeroState()
    }

    private func push() {
        ring.append((h, logits))
        if ring.count > ringSize { ring.removeFirst() }
    }

    /// Bring the state up to date with `ctx` (the bytes before the cursor).
    /// Typing and backspacing are incremental; anything else replays the context.
    public func advance(ctx: [UInt8], hints: HintFn) {
        guard !ctx.isEmpty else { reset(); return }
        if ctx == consumed && !logits.isEmpty { return }

        // Typed 1..16 bytes (possibly with the context window sliding).
        if !consumed.isEmpty && !logits.isEmpty {
            for m in 1...min(16, ctx.count) {
                let base = ctx.count - m
                if base < 1 || base > consumed.count { continue }
                if base != consumed.count && base < 32 { continue }
                if ctx[0..<base] == consumed[(consumed.count - base)...] {
                    for i in base..<ctx.count {
                        let slots = hints(Array(ctx[0...i]))
                        if let known = forecast.first, known.byte == ctx[i], known.hints == slots {
                            h = known.h; logits = known.logits
                            forecast = forecast.dropFirst()
                        } else {
                            forecast = []
                            logits = model.step(h: &h, byte: ctx[i], hints: slots)
                        }
                        push()
                    }
                    consumed = ctx
                    return
                }
            }
            // Deleted 1..16 bytes: restore an earlier state.
            if ring.count > 1 {
                for del in 1...min(16, ring.count - 1) where del < consumed.count {
                    let kept = consumed.count - del
                    let k = min(ctx.count, kept)
                    if ctx.count != kept && k < 32 { continue }
                    if ctx[(ctx.count - k)...] == consumed[(kept - k)..<kept] {
                        forecast = []
                        ring.removeLast(del)
                        (h, logits) = ring[ring.count - 1]
                        consumed = ctx
                        return
                    }
                }
            }
        }

        // Cursor moved or the field changed: replay. History is replayed without
        // hints (the index may already contain this very text, which would leak);
        // the model is trained with hint dropout to expect that.
        h = model.zeroState(); ring = []; forecast = []
        for i in 0..<ctx.count {
            logits = model.step(h: &h, byte: ctx[i], hints: i == ctx.count - 1 ? hints(ctx) : nil)
            push()
        }
        consumed = ctx
    }

    /// Greedy continuation from a given state. Mirrors runtime.py `rollout`.
    /// Returns the bytes and the word boundaries reached (length, cumulative probability).
    public func rollout(h h0: [Float], logits l0: [Float], ctx: [UInt8], floor: Double,
                        maxBytes: Int = 48, hints: HintFn) -> (out: [UInt8], goods: [(Int, Double)]) {
        let r = trace(h: h0, logits: l0, ctx: ctx, floor: floor, maxBytes: maxBytes, hints: hints)
        return (r.out, r.goods)
    }

    private func trace(h h0: [Float], logits l0: [Float], ctx: [UInt8], floor: Double,
                       maxBytes: Int = 48, reuse: Bool = false, hints: HintFn) -> (out: [UInt8], goods: [(Int, Double)], cums: [Double]) {
        var h = h0, logits = l0
        var out: [UInt8] = []
        var goods: [(Int, Double)] = []
        var cums: [Double] = []
        var cum = 1.0
        var full = ctx
        var known = reuse ? forecast : []
        var next: [Step] = []
        while out.count < maxBytes {
            let (b, p) = known.first.map { ($0.byte, $0.p) } ?? model.top(logits)
            cum *= p
            if cum < floor { break }
            let boundary = b == 32 || b == 10 || b == 9 || b == HintSpec.sep
            if boundary && !out.isEmpty && goods.last?.0 != out.count { goods.append((out.count, cum)) }
            if b == 10 || b == HintSpec.sep { break }
            out.append(b)
            cums.append(cum)
            full.append(b)
            let slots = hints(full)
            if let step = known.first, step.hints == slots {
                h = step.h; logits = step.logits
                next.append(step)
                known = known.dropFirst()
            } else {
                known = []
                logits = model.step(h: &h, byte: b, hints: slots)
                if reuse { next.append(Step(byte: b, p: p, hints: slots, h: h, logits: logits)) }
            }
        }
        if reuse { forecast = next[...] }
        return (out, goods, cums)
    }

    /// The suggestion to show after `ctx`, or nil if nothing clears `tau`.
    /// With `tail` below `tau`, the text continues past the confident part for
    /// as long as it stays above `tail`; the caller is expected to fade it.
    public func suggest(ctx: [UInt8], tau: Double, tail: Double? = nil, hints: HintFn) -> Suggestion? {
        advance(ctx: ctx, hints: hints)
        guard !logits.isEmpty else { return nil }
        let (out, goods, cums) = trace(h: h, logits: logits, ctx: ctx, floor: min(tau, tail ?? tau), reuse: true, hints: hints)
        guard let (headLen, conf) = goods.last(where: { $0.1 >= tau }), let (len, _) = goods.last else { return nil }
        guard let text = String(bytes: out[0..<len], encoding: .utf8) else { return nil }
        if text.trimmingCharacters(in: .whitespaces).isEmpty { return nil }
        if text.unicodeScalars.contains(where: { $0.value < 32 && $0 != "\t" }) { return nil }
        var probs: [Double] = [], at = 0, head = 0
        for ch in text {
            at += String(ch).utf8.count
            probs.append(cums[at - 1])
            if at <= headLen { head += 1 }
        }
        return Suggestion(text: text, confidence: conf, probs: probs, head: head)
    }
}
