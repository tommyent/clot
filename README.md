<p align="center">
  <img src="icon.png" width="128" height="128" alt="Clot app icon">
</p>

<h1 align="center">Clot</h1>

<p align="center">
  Push-to-talk dictation for macOS. Hold a key, talk, let go, and the words are there.
</p>

macOS 26 or later, Apple silicon.

## Download

1. [Download Clot](https://github.com/tommyent/clot/releases/latest) and open the DMG.
2. Drag Clot to Applications and open it.
3. Allow **Microphone** and **Accessibility**, then hold Right Command to talk. You can change the key in Clot's menu.

## How it works

Clot lives in the menu bar. Hold the talk key, speak, and release to paste at the cursor in whichever app is in front.

- **Fast at release:** Clot transcribes during pauses and long stretches of speech while the key is still down, so finished sentences are ready before you let go.
- **Fits what is already there:** Reads the text just before the cursor to add a leading space when needed and keep mid-sentence openings lowercase (leaving `I`, acronyms, and your vocabulary untouched).
- **Leaves your clipboard alone:** Saves and restores your previous clipboard after pasting, and marks dictated text as transient and local-only so clipboard managers and Universal Clipboard skip it.
- **Shortcuts still work:** Pressing another key while holding the talk key cancels dictation instead of swallowing the shortcut.

On first launch, grant **Microphone** and **Accessibility** access (Clot's menu includes shortcuts to both panes in System Settings).

## Models

Pick a model from the menu bar item:

- **Apple, on this Mac** — Apple's on-device dictation model (`Speech.framework`). Clot asks macOS to download it if it isn't there yet; if that fails, pick it again to retry, or use Parakeet.
- **Parakeet** — Local `parakeet-tdt_ctc-110m` (`Q8_0`, 135 MB download, SHA-256 verified), running on Metal through `transcribe.cpp`.
- **Cohere Nano** — Local `cohere-transcribe-2.0-nano` (`Q8_0`, 528 MB download, SHA-256 verified), running on Metal through `transcribe.cpp`.
- **Remote** — Any OpenAI-compatible `/v1/audio/transcriptions` endpoint (defaults to OpenAI `gpt-transcribe`). Uses HTTPS only (HTTP allowed for `localhost`), refuses redirects, and stores the API key in Keychain per server origin via **Remote API Key…**. When **Remote** is selected, your `vocabulary.txt` terms are sent in the request's `prompt` field alongside the audio.

Apple Speech listens alongside local models so it can step in if a local model stalls under heavy load, and if a model fails, another available model takes over from the recorded audio.

## Cleanup

- **Off, word for word** — Applies your replacements and strips line breaks and control characters so pasted text won't accidentally run commands in a terminal.
- **Light: no ums, no stutters** *(default)* — Drops filler words (`um`, `uh`, etc.) and common stutters, and normalizes split compounds, mixed casing, and phonetic sound-alikes against `vocabulary.txt` for every model (including Cohere Nano). With Cohere Nano, also enables the model's built-in clean transcript style.
- **Full: also rewrites, just after the words land** — Runs Light cleanup and pastes immediately, then rewrites in place using Apple's on-device language model (`FoundationModels`, requires Apple Intelligence, aware of `vocabulary.txt`) to clean up self-corrections, fillers, and run-on sentences while keeping your wording. Finished sentences are rewritten while you are still talking.
- **`Control-Option-R`** — Rewrites the last dictation in place on demand; press it again to put the original back (works while nothing has been typed, clicked, or switched since the paste).

## Menu options

- **Hold to talk:** Right Command *(default)*, Right Option, Right Control, or Fn.
- **Hold to talk with Full cleanup:** A second key that always uses **Full** cleanup, while the first one keeps the level picked under **Cleanup**. Off by default.
- **While you talk:** Optional floating glass drop that fills with your voice (respects Reduce Motion), plus start/end sounds (**Off**, **Deep Drop**, or **Pin Drip**).
- **Your dictations:** Optional **Keep on this Mac for 30 days** (off by default). Saves `.wav` and `.json` pairs locally, skips password and secure-input fields, excludes the folder from Time Machine, and deletes files older than 30 days.

## Configuration files

Stored in `~/Library/Application Support/Clot/` and reloaded on every key press:

- `vocabulary.txt` (**Vocabulary…**) — Names and terms to listen for, one per line (`#` starts a comment). Used three ways:
  - **Runtime biasing** inside **Apple** and **Parakeet** (and sent in the `prompt` field alongside audio when using **Remote**).
  - **Post-transcription matching** in **Light** and **Full** cleanup across every model, fixing split compounds, mixed casing, and phonetic sound-alikes. Because **Cohere Nano** does not support runtime vocabulary prompting in the speech model itself, this pass is how `vocabulary.txt` applies to Cohere Nano.
  - **Vocabulary-aware rewrites** in **Full** cleanup and `Control-Option-R`, so Apple Intelligence preserves your terms and spelling.
- `replacements.txt` (**Replacements…**) — Whole-word, case-insensitive `from => to` replacements, longest match first (for example `dot com => .com`). Runs last in every cleanup mode (**Off**, **Light**, and **Full**), always taking precedence — useful for exact overrides when a model (including Cohere Nano) hears an unrelated word that phonetic matching won't catch.
- `settings.json` (**Remote Settings…**) — Model, cleanup, talk key, Full cleanup key, drop, sound, retention, and remote endpoint/model.

## Performance

Measured with `clot bench` at `0 ms` trailing silence (worst case: releasing the key right on the last word) across 1–8 second clips on Apple silicon:

| Mode | Release to paste (median / max) | Rewrite done (median) | Steady memory (`clot` + Apple Speech) |
|---|---|---|---|
| **Parakeet + Light** | 64 ms / 76 ms | — | ~168 MB |
| **Cohere Nano + Light** | 110 ms / 131 ms | — | ~218 MB |
| **Apple + Light** | 93 ms / 153 ms | — | ~51 MB\* |
| **Parakeet + Full** | 63 ms / 80 ms | 69 ms | ~192 MB |
| **Cohere Nano + Full** | 112 ms / 126 ms | 316 ms | ~205 MB |

- Real dictations with a natural pause before key-up often paste in under 50 ms because transcription finishes before release.
- **Full** cleanup pastes immediately with no added release-to-paste delay and swaps the rewrite in behind it; macOS also keeps a shared Apple Intelligence inference service warm (~200 MB system-wide while active, reclaimed when idle).
- Memory stays flat across repeated dictations (~36–42 MB for Apple's speech service). \*In the menu bar app, Parakeet (~125 MB) is also kept loaded as a local fallback when Apple is selected.

## Building from source

Clot is written in [Blood](https://github.com/anomalyco/blood) (`0.0.22`) with small Objective-C (`mac.m`, `show.m`), Swift (`speech.swift`), and C (`local.c`) bridges.

Requirements: [Blood](https://github.com/anomalyco/blood) `0.0.22` and Xcode Command Line Tools.

```zsh
./build.sh
```

`build.sh` downloads and verifies `transcribe.cpp` (`v0.6.0`), compiles `speech.swift`, builds `build/Clot.app`, and signs it with your Developer ID Application certificate (or pass `CLOT_SIGN=-` for ad-hoc signing).

Run the checks and unit tests:

```zsh
./build.sh test
```

## Benchmarking

Play 16 kHz mono float32 clips at speaking speed through the same pipeline the app uses:

```zsh
CLOT_PARAKEET=/path/to/model.gguf \
  build/Clot.app/Contents/MacOS/clot bench parakeet 0 clip1.f32 clip2.f32
```

- First argument: `apple`, `parakeet`, `cohere`, or `remote`.
- Second argument: trailing silence in milliseconds between the last word and release.
- Optional environment variables: `CLOT_FULL=on|after` (time Full cleanup), `CLOT_TERMS` (comma-separated vocabulary), `CLOT_URL`, and `CLOT_MODEL`.

## License

[MIT](LICENSE)
