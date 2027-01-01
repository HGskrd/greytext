import Foundation
import Darwin

// Replay contiguous typing, with earlier documents as the only personal history.
// Timings exclude loading data, learning and the host application's AX latency.
struct Document: Decodable {
    let text: String
    let bundle: String
    let group: Int
}

let documents = try JSONDecoder().decode([Document].self, from: FileHandle.standardInput.readDataToEndOfFile())
let tau = ProcessInfo.processInfo.environment["TAU"].flatMap(Double.init) ?? 0.50
let model = try TinyGRU(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))

func measure(_ name: String, predictor: Predictor?, useCorpus: Bool) {
    var personal = PersonalModel()
    var corpus = Corpus(maxAppIndexes: 12)
    var group: Int?
    var shown = 0, matched = 0, exact = 0
    var times: [UInt64] = []
    let rules = PhraseRules()
    let started = clock()
    for (n, doc) in documents.enumerated() {
        if group != doc.group {
            personal = PersonalModel()
            corpus = Corpus(maxAppIndexes: 12)
            group = doc.group
        }
        // Fixed stride across documents, variable offset within each message.
        if n.isMultiple(of: 3) {
            predictor?.reset()
            let chars = Array(doc.text)
            let start = n % max(1, chars.count - 56)
            var context = [HintSpec.sep] + Array(String(chars.prefix(start)).utf8)
            for i in start..<min(chars.count, start + 56) {
                context += String(chars[i]).utf8
                if context.count > 255 { context.removeFirst(context.count - 255) }
                guard i + 1 < chars.count, !chars[i].isNewline, !chars[i + 1].isNewline else { continue }
                let before = String(decoding: context, as: UTF8.self)
                let now = DispatchTime.now().uptimeNanoseconds
                let candidate = useCorpus
                    ? corpus.suggest(ctx: context, for: doc.bundle, tau: tau, predictor: predictor)
                    : personal.suggest(ctx: context, for: doc.bundle, tau: tau, predictor: predictor)
                let suggestion = candidate.flatMap { $0.prefix(rules.allowed(before: before, text: $0.text)) }
                times.append(DispatchTime.now().uptimeNanoseconds - now)
                guard let suggestion else { continue }
                shown += 1
                if suggestion.text.first == chars[i + 1] { matched += 1 }
                let word = WordStep.next(suggestion.text)
                let end = i + 1 + word.count
                if end <= chars.count, end == chars.count || chars[end].isWhitespace,
                   chars[(i + 1)..<end].elementsEqual(word) { exact += 1 }
            }
        }
        if useCorpus {
            corpus.append(text: doc.text, newSession: true, bundle: doc.bundle, ts: Double(n))
        } else {
            personal.learn(counts: WordCounts(scrubbed: doc.text), bundle: doc.bundle)
        }
    }
    let cpu = Double(clock() - started) / Double(CLOCKS_PER_SEC)
    precondition(!times.isEmpty, "No positions in validation split")
    times.sort()
    func percent(_ value: Int, of total: Int) -> String {
        total == 0 ? "—" : String(format: "%.2f%%", 100 * Double(value) / Double(total))
    }
    func us(_ value: Double) -> String { String(format: "%.2f µs", value / 1000) }
    print("\(name) · \(times.count) positions · \(shown) suggestions · threshold \(tau)")
    print("Coverage \(percent(shown, of: times.count)), next-character error \(percent(shown - matched, of: shown)), exact Tab word \(percent(exact, of: shown))")
    print("Mean \(us(Double(times.reduce(0,+)) / Double(times.count))), p95 \(us(Double(times[(times.count - 1) * 95 / 100]))), replay CPU including learning \(String(format: "%.2f", cpu)) s")
}

measure("3-word counts alone", predictor: nil, useCorpus: false)
measure("∞-gram recall alone", predictor: nil, useCorpus: true)
measure("∞-gram + GRU", predictor: Predictor(model: model), useCorpus: true)
