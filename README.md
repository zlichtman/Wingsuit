<div align="center">

<h1>
  <img src="Demos/icon.png" alt="" width="96" align="middle">&nbsp;
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Demos/wordmark-dark.png">
    <img src="Demos/wordmark-light.png" alt="Wingsuit" width="330" align="middle">
  </picture>
</h1>

**Ask by voice or text. Watch Wingsuit work in your Mac apps.**

[![macOS 26+](https://img.shields.io/badge/macOS-26%2B-black?logo=apple)](#build)
[![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-arm64-555)](#build)
[![Preview](https://img.shields.io/badge/status-preview-1118D9)](#status)
[![MITNC-1.0](https://img.shields.io/badge/license-MITNC--1.0-555)](LICENSE)

</div>

Wingsuit works the apps already on your Mac, in front of you or behind what you’re doing.
Give it a task, watch it work and change direction at any time.
**Press Esc twice within one second to stop.**

<p align="center">
  <img src="Demos/winged-mic.png" alt="Mic composer" width="32%">
  <img src="Demos/winged-bar.png" alt="Bar composer" width="32%">
  <img src="Demos/notch.png" alt="Notch composer" width="32%">
</p>

## Get started

1. Download [Wingsuit](https://github.com/zlichtman/Wingsuit/releases/latest), open the disk image and drag the app to Applications.
2. In **Settings → Models**, choose **Anthropic**, paste your API key and pick a Claude model.
3. Allow **Screen Recording** and **Accessibility** when asked. Wingsuit is then ready to work in your apps.

Try “Find Dreams by Fleetwood Mac in Spotify. Show me the match without playing it.”

## What you can turn on

These are in **Settings → Permissions**.

| Turn on | What Wingsuit can do |
|---|---|
| Screen Recording | See your screen and answer questions about it |
| Accessibility | Press, type and scroll in your apps |
| Microphone | Take requests by voice |
| Camera | Take one photo when you ask, to read or describe what you show it. Needs a model with vision. |
| Screenshots | Save screenshots and short clips to a folder you choose |
| Work in Protected Apps | Work in System Settings, installers and code editors |

Set **Camera** to **Off**, **Ask Each Time**, **Chosen Models** or **Any Model**. Your choice stays when you switch models. Screenshots ask each time until you choose **Allow**. Clips always ask.

To hold it back, change **Action Mode** to **Preview Only**, which shows actions without doing them, or **Chat Only**.

## How it works

<p align="center"><img src="Demos/how-it-works.svg" alt="Your words become a request. The model looks at the screen, chooses one step, Wingsuit checks it, acts, then looks again." width="100%"></p>

Where an app allows it, Wingsuit presses buttons, fills fields and picks menu commands directly. That leaves your cursor alone, lets it work in an open app behind yours, and lets one reply carry several steps. It stops when something unexpected opens. Everywhere else it uses the cursor and keyboard, one step at a time. When something is too small to read, it takes a closer look before acting. Turn this off with **Settings → General → Work Without the Cursor**.

## Models

Choose a cloud provider or run a model on your own Mac.

| Provider | Status |
|---|---|
| Anthropic | Confirmed |
| LM Studio, Ollama (local) | Untested |
| OpenAI, Gemini, Muse | Untested |

An optional **Fast** model can handle simple navigation. Keys are stored in your Mac’s Keychain, and providers bill you directly.

## Safety

Wingsuit controls your real Mac, and models make mistakes. Watch it work, and keep sensitive apps closed.

- **Stop:** press **Esc twice within a second**. Stopping can’t undo what already happened.
- **Asks first:** it asks before actions it recognizes as sending, submitting or deleting.
- **Leaves to you:** passwords and recognized final purchases.
- **Limits:** an unfamiliar button or shortcut can do something Wingsuit didn’t recognize.

[SECURITY.md](SECURITY.md) covers the safeguards, their limits and how to report a problem.

## Privacy

Your chosen model provider receives your words, screenshots, on-screen text and any camera photo needed for the task. Speech is turned into text on your Mac. Chat history stays on your Mac as plain text. See [what each service receives](SECURITY.md#data-sharing).

## Status

This is an early preview. Long, multi-step tasks can stall or stop partway. Updates are manual: download the newest version from Releases. See [what’s next](ROADMAP.md).

## Build

You need an Apple silicon Mac with macOS 26 or later and Xcode 27.3 or later.

```sh
Scripts/build-app.sh
open "$HOME/Library/Developer/Wingsuit/Wingsuit Dev.app"
```

Run the tests with `Scripts/test.sh`. Read [CONTRIBUTING.md](CONTRIBUTING.md) before sending a change.

## Credits

- [Sparkle](https://github.com/sparkle-project/Sparkle) for updates and [Lobe Icons](https://github.com/lobehub/lobe-icons) for provider marks.
- [TranscribeKit](https://github.com/zlichtman/TranscribeKit) (MIT) and Cohere Transcribe weights converted for Core ML (Apache 2.0).
- [Kokoro Core ML](https://github.com/Jud/kokoro-coreml) and [FluidAudio](https://github.com/FluidInference/FluidAudio) for local speech.
- Kyutai Pocket TTS, converted for Core ML by Fluid Inference ([CC BY 4.0 and voice credits](Scripts/PocketTTS-LICENSE.txt)).
- Supertone Supertonic 3, converted for Core ML by Fluid Inference ([OpenRAIL-M notice](Scripts/Supertonic3-NOTICE.txt)).
- The wings and wordmark were made with an AI image generator.

## License

[MIT + NO CLAUDE (MITNC-1.0)](LICENSE). Dependencies and optional voice packs have their own terms.
