import AppKit
import GhostCore

// Maintenance: add records (a JSON array of TypedRecord) from standard input to
// the encrypted store and exit. Asks for a fingerprint when the store
// already exists. Quit the app first: two writers would not see each other.
if CommandLine.arguments.contains("--learn-from-stdin") {
    do {
        let store = try SecureStore.unlock()
        var memory = try store.loadMemory()
        // Fold any legacy raw logs in first so nothing is lost.
        let legacy = (try? store.inspect()) ?? store.loadAll()
        for r in legacy {
            if let counts = r.counts { memory.ingest(counts: counts, bundle: r.bundle, ts: r.ts) }
            else { memory.ingest(scrubbed: r.text, bundle: r.bundle, ts: r.ts, taught: r.source == TypedRecord.Source.teach) }
        }
        let incoming = try JSONDecoder().decode([TypedRecord].self, from: FileHandle.standardInput.readDataToEndOfFile())
        var used = 0
        for r in incoming {
            let text = Scrubber.scrub(r.text)
            guard !text.isEmpty else { continue }
            memory.ingest(scrubbed: text, bundle: r.bundle, ts: r.ts, taught: r.source == TypedRecord.Source.teach)
            used += 1
        }
        try store.save(memory)
        if !legacy.isEmpty { try? store.removeLegacyLogs() }
        print("Processed \(used) records → \(memory.entries.count) recurring n-grams")
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
        exit(1)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // menu bar only, no Dock icon
app.run()
