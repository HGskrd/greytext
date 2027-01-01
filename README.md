<p align="center">
  <img src="docs/screenshots/banner.png" alt="Greytext" width="100%">
</p>

<p align="center">
  <strong>Local inline autocomplete for macOS.</strong> Greytext draws grey ghost completions directly at your caret in supported apps, learning from your own typing and dictation entirely on-device.
</p>

<p align="center">
  <img src="docs/screenshots/inline-whisper.png" alt="Inline completion and Option-hold provenance card" width="560"><br>
  <sub><strong>Inline ghost completion &amp; provenance card:</strong> grey text snaps to your caret baseline, and holding <code>⌥</code> shows where and how often the phrase was learned—plus shortcuts to mute or inspect it.</sub>
</p>

<table>
  <tr>
    <td align="center" width="50%">
      <img src="docs/screenshots/ngrams.png" alt="N-gram table (Light)" width="420"><br>
      <sub><strong>N-gram table (Light):</strong> browse learned <code>context → continuation</code> entries by exact word length, count, and continuation purity <code>P(next | context)</code>.</sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/screenshots/ngrams-dark.png" alt="N-gram table (Dark)" width="420"><br>
      <sub><strong>N-gram table (Dark):</strong> search, mute, or forget individual recurring n-grams with native macOS Dark Mode support.</sub>
    </td>
  </tr>
</table>

<table>
  <tr>
    <td align="center" width="33%">
      <img src="docs/screenshots/home.png" alt="Menu-bar popover" width="280"><br>
      <sub><strong>Menu-bar popover:</strong> toggle capture on or off, track keystrokes saved this week, and jump to any control.</sub>
    </td>
    <td align="center" width="33%">
      <img src="docs/screenshots/apps.png" alt="Per-app controls" width="280"><br>
      <sub><strong>Per-app controls:</strong> exclude sensitive apps and inspect how eagerly Greytext suggests in each app from your <code>Tab</code>/<code>Esc</code> feedback.</sub>
    </td>
    <td align="center" width="33%">
      <img src="docs/screenshots/forget.png" alt="Timeline forget" width="280"><br>
      <sub><strong>Timeline forget:</strong> drag across any span of time to erase learned n-grams, or hit <code>⌃⌥⌘⌫</code> for the last 5 minutes.</sub>
    </td>
  </tr>
</table>

## How it works

Greytext pairs **arbitrary-length (`∞`-gram) personal recall** with an optional **975k-parameter byte-level GRU** running locally on Apple Accelerate, inspired by [N-gram hinted language modeling](https://brunborg.com/n-gram-hinted-lm) and [infini-gram](https://arxiv.org/abs/2401.17377).

- **Fast personal recall:** Greytext keeps only **recurring arbitrary-length n-grams (`count ≥ 2`)** plus a one-way 64-bit hash sketch of first sightings on disk — one-off messages are never saved as raw text. At unlock, those recurring n-grams populate an in-memory LZ77 hash-chain for longest-suffix recall up to 96 bytes (~2 µs), with no neural model required.
- **Hinted tiny GRU:** For novel contexts, the local byte GRU runs with exact 3-, 5-, 8-, 12-, and 20-byte match hints (length, count, and purity) from both the current app and all apps, then hands off to `∞`-gram tail completion when a known phrase picks up.
- **Native overlay & adaptive behavior:** An event tap triggers Accessibility reads and Core Text draws ghost glyphs snapped to the host font's baseline, fading opacity as confidence drops. How eagerly Greytext suggests adapts automatically per app from `Tab` accepts and `Esc` dismissals.
- **Inspectable & private:** Everything stays on your Mac with zero network calls. The recurring n-gram store is sealed with AES-256-GCM under a Secure Enclave key opened via Touch ID. Pastes, backspaced edits, password fields, secure input, and excluded apps are never captured. Browse, mute, or forget learned `context → continuation` entries in the **N-grams** table, drag across time in **Forget**, or press `⌃⌥⌘⌫` to erase the last 5 minutes.

## Install & run

Download `Greytext-0.1.0-arm64.dmg` from [**Releases**](https://github.com/HGskrd/greytext/releases) (Apple Silicon, Enron-trained 975k GRU bundled). Not Apple-notarized — if macOS blocks first launch, run `xattr -dr com.apple.quarantine /Applications/Greytext.app`.

Or build from source:

```bash
./scripts/build_and_run.sh --verify           # build, sign locally, launch
CONFIGURATION=release scripts/build_app.sh    # optimized release bundle
scripts/test.sh                               # full Swift test suite
```

Enable **Greytext** in **System Settings → Privacy & Security → Accessibility**, then unlock storage with Touch ID.

<details>
<summary>Train a local GRU model &amp; run benchmarks (Apple Silicon)</summary>

```bash
cd training
python3 -m venv .venv && source .venv/bin/activate
pip install -r requirements.lock.txt
python data.py --source hf --dataset corbt/enron-emails --out data/enron
python train.py --data data/enron --out out --steps 40000
python evaluate.py --data data/enron --model out/model.gtw
```

Install the exported `.gtw` file via **Settings → Install Model…** (or place it at `~/Library/Application Support/Greytext/model.gtw`). Run `scripts/benchmark.sh` to reproduce held-out Enron validation replay (`τ = 0.50`, 23,470 positions):

| Predictor | Coverage | Next-char error | Exact Tab word | Projected Tab acceptance | Mean latency |
|---|---:|---:|---:|---:|---:|
| ∞-gram recall alone | 15.1% | 3.8% | 87.0% | 13.2% | 2.0 µs |
| ∞-gram + 975k GRU | 36.4% | 5.9% | 82.9% | 30.1% | 68.5 µs |

</details>

<details>
<summary>Known limits</summary>

- Requires apps to expose text via macOS Accessibility (canvas-based editors such as Google Docs aren't supported; Chrome requires its accessibility tree enabled).
- Left-to-right text only; a few apps ignore synthetic Unicode key insertion.
- The secret scrubber is heuristic — exclude apps where you enter sensitive credentials.

</details>
