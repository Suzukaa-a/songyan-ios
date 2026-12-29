<div align="center">

# Songyan (松烟)

**A customizable RIME keyboard for iPhone and iPad.**

[![CI](https://github.com/Suzukaa-a/songyan-ios/actions/workflows/ci.yml/badge.svg)](https://github.com/Suzukaa-a/songyan-ios/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/Suzukaa-a/songyan-ios?include_prereleases)](https://github.com/Suzukaa-a/songyan-ios/releases)
[![TestFlight](https://img.shields.io/badge/TestFlight-Beta-0D96F6)](https://testflight.apple.com/join/rppRDeHs)
[![Telegram](https://img.shields.io/badge/Telegram-Group-26A5E4)](https://t.me/+scK7ZgnDB7hjYTk1)
[![License](https://img.shields.io/badge/license-GPL--3.0-blue)](LICENSE)

English · [简体中文](README.zh-CN.md)

<br>

<img src=".github/screenshots/hero.png" width="820" alt="Songyan for iOS — Songyan Pinyin settings, 26-key typing, and layout editor">

</div>

## Overview

| Area | What's included |
| --- | --- |
| **Engine & Schemes** | Built on [RIME](https://rime.im). Bundles **Songyan Pinyin** (Full Pinyin, Xiaohe, Ziranma, Microsoft Double Pinyin) and runs any third-party RIME scheme (rime-ice, wanxiang, Zhuyin, Cangjie, Quick, Jyutping, Japanese, Lua scripts, `custom.yaml`). |
| **On-Device Models & Typo Repair** | Local CPU inference for `.sygr` grammar models and `.sylm` language models (whole-sentence reranking, broken-keystroke typo repair, next-word prediction), plus `.gram` support. 26-key Songyan Pinyin also repairs neighboring-key slips via touch position even without a language model. |
| **Multi-Key Folding** | Automatically folds any 26-key RIME scheme onto **9, 14, or 18 keys** with shared dictionaries, user learning, and mixed Chinese-English input. |
| **Layouts, Sizing & Themes** | Edit every key, built-in page, 9/14/18-key code grouping, split cut points, toolbar, custom fonts, live draggable keyboard height (`50%–150%`), and live draggable one-handed width. Layout and appearance JSON files are shared with [Songyan for Android](https://github.com/Suzukaa-a/songyan-android). |
| **Typing & Scripts** | Multi-layout glide typing (Songyan Pinyin), local English word memory, spacebar cursor drag, progressive delete gestures, post-commit undo, phrases, symbol library, and JavaScript scripts. |

## Songyan Pinyin, Dictionaries & On-Device Models

<p align="center">
  <img src=".github/screenshots/lm-demo.webp" width="820" alt="Songyan Pinyin and on-device LM demo — hotwords, literary whole-sentence reranking, and next-word prediction">
</p>

Songyan bundles **Songyan Pinyin** and prepares it automatically on first launch.

- **Model tiers:** Downloadable on demand in **Songyan Pinyin Settings** (**Off / Light / Balanced**) with a separate **Next-word prediction** toggle. Custom `.sygr`, `.gram`, and `.sylm` files can also be imported directly.
- **Dictionaries & hotwords:** Manage **Songyan Pinyin hotwords** (manual refresh, disable toggle, and opt-in background sync) alongside custom dictionaries under **Dictionaries**. Export, back up, and merge learned RIME user dictionaries across updates.
- **Scheme options:** Simplified / Traditional (standard, Taiwan, Hong Kong), Cantonese lexicon toggle, mixed Chinese-English input, emoji & kaomoji, punctuation styles, and date/time shortcuts. Settings are written to `songyan_app_settings.yaml`, leaving hand-edited `*.custom.yaml` untouched.

## Layouts, Folding & Customization

<p align="center">
  <img src=".github/screenshots/layouts.png" width="820" alt="9-key, 14-key, and 18-key folded layouts">
</p>

- **Direct editing & custom key codes:** Edit built-in layouts and pages directly (with one-tap reset to defaults), or export JSON files to share across iOS and Android. Define which letters share each key on 9-, 14-, and 18-key layouts directly in the editor.
- **Live keyboard height & one-handed width:** Adjust portrait keyboard height continuously from **`50%–150%`** in **Input Options** or drag directly on the live keyboard via Keyboard Settings. In one-handed mode on iPhone, drag the side gutter handle to resize width live with proportional font scaling.
- **iPad & split keyboard:** Splits into two halves past your width threshold with configurable per-row cut points, center gap, alignment, and side margins.

<p align="center">
  <img src=".github/screenshots/split-26.png" width="820" alt="Split 26-key layout on iPad">
</p>

- **Appearances & fonts:** Built-in themes, JSON file import/export, and clipboard sharing (**Paste appearance JSON** / **Copy JSON**), with configurable candidate bar style and preedit position. Import custom fonts separately for keys and the candidate bar.

<p align="center">
  <img src=".github/screenshots/appearances.png" width="820" alt="Songyan for iOS appearances">
</p>

## Typing, Gestures & Scripts

- **Glide typing:** Optional swipe input for Songyan Pinyin across **26-, 18-, 14-key, and custom letter layouts** (including the 26-key English page of 9-key; Full Pinyin, Xiaohe / Ziranma / Microsoft Double Pinyin, and English), with live candidates while sliding, continuous composing, and stroke-by-stroke Backspace undo.
- **Typo repair & English memory:** 26-key neighboring-key touch-position correction works even with the language model off (including trailing `-ian`/`-ain` transpositions and Ziranma/Microsoft Double Pinyin), and English mode surfaces spelling suggestions for mistyped words. Completed English words are remembered locally (disabled in password fields).
- **Gestures & undo:** Spacebar cursor drag, progressive-speed **Swipe left on Delete to select**, optional **Swipe up on Delete to clear input**, and optional **Post-commit undo** to revert a committed Chinese phrase back to its spelling.
- **Offline dictation**. In **Voice Input**, turn on **Offline recognition**, download the model (about 694 MB) or import its ZIP file, and try it in the app. To use the microphone in other apps, turn on **Allow Full Access** for Songyan. Hold the toolbar microphone and speak when the bubble changes color. Slide down to cancel or up to lock recording. Choose whether to insert text on release or review it first.

<p align="center">
  <img src=".github/screenshots/voice-demo.webp" width="820" alt="Offline dictation — insert on release, or review and fix a word first">
</p>

- **JavaScript scripts:** Add custom JS snippets (for example, calling your own LLM API to polish or translate text) with result preview and undo.

## Install

Requires **iOS 17.0+** or **iPadOS 17.0+**.

1. Choose either installation method:
   - **TestFlight:** Join the [TestFlight public beta](https://testflight.apple.com/join/rppRDeHs) (limited to 200 testers; please report issues on [GitHub Issues](https://github.com/Suzukaa-a/songyan-ios/issues)).
   - **Sideload IPA:** Download the IPA from [GitHub Releases](https://github.com/Suzukaa-a/songyan-ios/releases) and install it via AltStore, SideStore, or your own developer certificate. (Sideloadly with a free Apple ID does not grant an App Group, so the keyboard cannot read app settings.)
2. Enable Songyan under **Settings → General → Keyboard → Keyboards**. Typing works without **Allow Full Access**; turn it on for key sounds, phrases, and scripts that access the network.

## Privacy

Songyan processes offline dictation on your device and keeps audio in memory only.

The RIME engine, `.sygr` / `.sylm` models, and learned dictionaries run locally on device. Network requests occur only when you download a scheme, dictionary, or model, or when you run a JavaScript script you added (restricted to declared hosts or addresses you enter, requiring Allow Full Access). Password fields disable learning and post-commit undo.

## Known Issues

- **Extra 17 pt gap above the keyboard (iOS 26 / 27):** Switching apps while the keyboard is visible, or switching from a system keyboard with a top bar, can cause iOS to add a blank strip above third-party keyboards. Switching to the Emoji keyboard and back clears it. Reported to Apple ([forum](https://developer.apple.com/forums/thread/843093), FB24460699, FB25094825).

## Songyan Ecosystem

| Repository | Description |
| --- | --- |
| **songyan-ios** (this repo) | Customizable RIME keyboard for iPhone and iPad |
| [songyan-android](https://github.com/Suzukaa-a/songyan-android) | Customizable RIME keyboard for Android |
| [songyan-pinyin](https://github.com/Suzukaa-a/songyan-pinyin) | Modern Simplified Chinese Pinyin & Double Pinyin RIME scheme, lexicon, Cantonese table & hotwords |
| [songyan-lm](https://github.com/Suzukaa-a/songyan-lm) | Typing, grammar and speech recognition models, on-device inference and the `librime` plugin |
| [songyan-asr](https://github.com/Suzukaa-a/songyan-asr) | On-device cleanup, punctuation and number formatting for Songyan dictation |

## Community

- [Telegram Group](https://t.me/+scK7ZgnDB7hjYTk1)
- [GitHub Issues](https://github.com/Suzukaa-a/songyan-ios/issues)

## Build from Source

Open `Songyan.xcodeproj`, or run `make sim-stage` to build and install on the iOS Simulator without a paid developer account.

- [CONTRIBUTING.md](CONTRIBUTING.md) — toolchain, CI gates, and rules
- [ARCHITECTURE.md](ARCHITECTURE.md) — module map and data flow
- [DEBUG.md](DEBUG.md) — simulator automation and logs
- [SECURITY.md](SECURITY.md) — reporting security issues

## License & App Store Distribution

Copyright © 2026 Suzukaa-a. Licensed under [GPL-3.0-only](LICENSE). Third-party notices: [ThirdPartyNotices.txt](Resources/Legal/ThirdPartyNotices.txt) and [ThirdPartyNotices-iOS.txt](Resources/Legal/ThirdPartyNotices-iOS.txt).

- **Exclusive App Store distribution & trademarks (all versions from initial commit onward):** Official distribution of Songyan (松烟) on the **Apple App Store** and other app marketplaces is reserved exclusively for the copyright holder (**Suzukaa-a**), unless prior written authorization or a license exception has been granted. Because Apple App Store distribution terms are incompatible with GPLv3, third-party distribution of Songyan or derivative works on the Apple App Store is not permitted under GPL-3.0-only without a separate written exception from Suzukaa-a. Furthermore, under GPLv3 §7(e), GPL-3.0 grants no trademark or brand rights: without prior written permission from Suzukaa-a, no third party may publish or distribute any build from any commit (from the initial commit onward) on any app store using the name **Songyan / 松烟**, its logo or app icons, or official bundle identifiers (`app.songyan.ime`).
- **Authorization & exceptions:** If you would like written authorization for App Store distribution or a separate commercial license exception, please contact Suzukaa-a.
