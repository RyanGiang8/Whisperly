<p align="center">
  <img src="docs/icon.png" width="128" alt="Whisperly icon">
</p>

<h1 align="center">Whisperly</h1>

<p align="center">
  Hold <kbd>Fn</kbd> and speak. Watch your words appear in glass as you say them, then land wherever your cursor is.<br>
  An open-source, fully on-device take on Wispr Flow for macOS.
</p>

<p align="center">
  <img src="docs/pill.png" width="320" alt="The Whisperly recording pill">
</p>

---

Whisperly is a small menu bar app that turns your voice into text in any app: email, Slack, notes, code editors, the browser. It runs OpenAI's Whisper speech model locally on your Mac, so nothing you say leaves your computer and there's no subscription or account.

> Whisperly is an independent project. It isn't affiliated with or endorsed by Wispr or OpenAI.

## Features

- **Push-to-talk on the Fn (🌐) key.** Hold to talk, release to finish. Works in any app.
- **Fully on-device.** Transcription runs locally with Whisper via WhisperKit. No cloud, no API keys, works offline after the first model download.
- **Live preview.** Your words appear above the pill as you say them, in a capsule of clear glass that bends what's behind it and darkens itself over white pages.
- **Types as you speak.** Words go in at your cursor while you talk. Let go and the rest lands right away, then gets tidied. Where typing along isn't possible, the finished text is pasted when you let go. Prefer it all at once everywhere? Turn off Type While Speaking.
- **Tidies up as it goes.** Drops "um", "uh" and stutters, then adds paragraphs, bullets and numbered steps when you let go.
- **Lays out emails.** A greeting, body and sign-off each get their own space, and back-to-back dictations are spaced properly. Long run-on sentences are split, and points you list out loud become bullets.
- **Spoken commands.** Say "new line", "new paragraph", "bullet point" or "scratch that".
- **A small floating pill.** A compact black capsule opens from the center, shows live voice bars, and closes the moment you let go.
- **Careful with your cursor.** Switch apps or click mid-sentence and it stops typing, then leaves the full text on your clipboard and tells you so. If a paste doesn't reach a text box, the text is kept there too.
- **Lives in the menu bar.** No Dock icon or windows. The menu shows status, your last 10 transcripts (click to copy), and settings.
- **Learns your names.** Fix a name after dictating and it remembers the spelling. You can also add people, places and brands under Names & Words. The list stays on your Mac.
- **Choose your model.** Switch between Whisper `tiny.en`, `base.en` and `small.en` (default) depending on speed versus accuracy.
- **Starts at login.** Turned on by default and can be toggled from the menu.
- **Clean output.** Strips Whisper's special tokens and silence markers like `[BLANK_AUDIO]`.
- **Respects Reduce Motion.** Animations are skipped when the system setting is on.

## How it works

```
Fn down ─▶ AVAudioEngine captures mic ─▶ resampled to 16 kHz mono
                     │
                     ├─▶ live level meter ─▶ floating pill
                     ├─▶ macOS speech engine ─▶ words in the glass preview
                     └─▶ WhisperKit, at every pause ─▶ finished sentences locked in
Fn up ───▶ last words ─▶ paragraphs, lists, email layout ─▶ text at the cursor
```

1. **Hotkey:** a global `NSEvent` monitor watches the Fn key's modifier flag.
2. **Recording:** `AVAudioEngine` taps the microphone, and `AVAudioConverter` resamples to the 16 kHz mono Float32 audio Whisper expects.
3. **Transcription:** [WhisperKit](https://github.com/argmaxinc/WhisperKit) runs a Core ML build of Whisper on the CPU and GPU. Models download once from Hugging Face (`argmaxinc/whisperkit-coreml`) into `~/Documents/huggingface/`.
4. **Live words:** the preview uses the speech engine built into macOS, set to on-device only, because it keeps up word by word. The text you get always comes from Whisper, which is more accurate. Without that permission, Whisper feeds the preview too, a little slower.
5. **Tidying:** plain rules, no AI, so it's instant and never adds words you didn't say.
6. **Placing the text:** words are sent as keystrokes once two Whisper passes agree on them, and corrected in place after you let go. Where that isn't possible, or with Type While Speaking off, the text is pasted in one go. Your clipboard is put back once the app has taken the text.
7. **Glass:** the preview bends the live background around its rim using the window server's backdrop layer, looked up by name. If a macOS version doesn't have it, a standard blur is used.

A note on performance: Whisperly runs the model on the GPU and CPU rather than the Neural Engine. On recent macOS versions the Neural Engine recompiles the model on every launch and first use, which can take a minute or more. This way it loads in seconds and transcribes a sentence in a second or two.

## Built with

| | |
|---|---|
| Language | Swift 5.9, Swift Package Manager |
| UI | AppKit: `NSStatusItem` menu bar app, borderless `NSPanel` overlay, custom-drawn waveform |
| Audio | AVFoundation: `AVAudioEngine`, `AVAudioConverter` |
| Speech-to-text | [WhisperKit](https://github.com/argmaxinc/WhisperKit) by Argmax, on Core ML |
| Model | [OpenAI Whisper](https://github.com/openai/whisper), English-only `tiny`, `base` and `small` variants |
| System | `CGEvent` for typing and paste, Accessibility API, `SMAppService` for login item |

The app is about 3,000 lines of Swift across fifteen files, with no Xcode project. It's a plain Swift package plus a build script that assembles the `.app` bundle.

```
Sources/Whisperly/
├── App.swift            entry point, menu bar-only app
├── AppDelegate.swift    menu, dictation flow, model loading, login item
├── HotkeyManager.swift  Fn key monitor
├── AudioRecorder.swift  mic capture + 16 kHz resampling
├── Transcriber.swift    WhisperKit wrapper
├── LiveDictation.swift  decides which words are safe to type
├── LiveTyper.swift      types and corrects text at the cursor
├── Vocabulary.swift     names and words it has learned
├── WordsView.swift      the Names & Words window
├── TextTidier.swift     filler words, paragraphs, lists, email layout
├── SpeechPreview.swift  live words from the macOS speech engine
├── OverlayPanel.swift   floating pill + animated voice bars
├── GlassPreview.swift   the words above the pill, and their motion
├── LiquidGlass.swift    draws the glass
└── Paster.swift         clipboard + ⌘V
```

## Requirements

- macOS 14 Sonoma or later
- An Apple Silicon Mac (M1 or newer) is recommended
- Xcode 15+ or the Xcode Command Line Tools (for `swift`)
- About 500 MB free for the default `small.en` model

## Download

Get the latest [Whisperly.zip](https://github.com/RyanGiang8/Whisperly/releases/latest/download/Whisperly.zip), unzip it and drag Whisperly into Applications. It needs an Apple silicon Mac. The app isn't notarized by Apple, so macOS blocks the first launch: go to **System Settings → Privacy & Security** and choose **Open Anyway**. Then follow the first launch steps below.

## Build and install

```bash
git clone https://github.com/RyanGiang8/Whisperly.git
cd Whisperly
./build_app.sh
open /Applications/Whisperly.app
```

`build_app.sh` builds a release binary, assembles `Whisperly.app`, signs it and installs it into `/Applications`.

On first launch:

1. Allow **Microphone** and **Speech Recognition** when asked. Speech Recognition is only for the live preview and stays on your Mac.
2. Turn on Whisperly in **System Settings → Privacy & Security → Accessibility**. This is needed to detect the Fn key and paste text.
3. Wait for the menu bar status to read **Ready**. The first run downloads the model, which takes a minute.
4. In **System Settings → Keyboard**, set "Press 🌐 key to" to **Do Nothing** so macOS doesn't open the emoji picker or its own dictation.

### Keeping permissions across rebuilds

By default the app is signed ad-hoc, which means macOS asks for permissions again after every rebuild. To avoid that, create a self-signed code-signing certificate in Keychain Access (Certificate Assistant → Create a Certificate → type "Code Signing"), then tell the build script its name:

```bash
echo "Your Certificate Name" > .signing-identity
```

## Usage

| Action | How |
|---|---|
| Dictate | Hold <kbd>Fn</kbd>, speak, release |
| Break up text | Say "new line", "new paragraph" or "bullet point" |
| Undo the last sentence | Say "scratch that" |
| Paste it all at the end instead | Menu bar icon → untick Type While Speaking |
| Keep every word as spoken | Menu bar icon → untick Tidy Up Text |
| Copy a recent transcript | Menu bar icon → click an item under "Recent" |
| Teach it a name | Menu bar icon → Names & Words, or just fix it after dictating |
| Change model | Menu bar icon → Model |
| Toggle start at login | Menu bar icon → Start at Login |
| Restart | Menu bar icon → Restart Whisperly (<kbd>⌘R</kbd>) |

## License

[MIT](LICENSE) © 2026 Ryan Giang

Whisper is released by OpenAI under the MIT license. WhisperKit is released by Argmax under the MIT license.
