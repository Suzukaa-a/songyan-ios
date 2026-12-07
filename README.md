<div align="center">

# Songyan (松烟)

**A customizable RIME keyboard for iPhone and iPad.**

[![CI](https://github.com/Suzukaa-a/songyan-ios/actions/workflows/ci.yml/badge.svg)](https://github.com/Suzukaa-a/songyan-ios/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/Suzukaa-a/songyan-ios?include_prereleases)](https://github.com/Suzukaa-a/songyan-ios/releases)
[![License](https://img.shields.io/badge/license-GPL--3.0-blue)](LICENSE)

English · [简体中文](README.zh-CN.md)

<br>

<img src=".github/screenshots/keyboard-26.png" width="240" alt="Songyan 26-key keyboard">
&nbsp;&nbsp;
<img src=".github/screenshots/songyan-pinyin.png" width="240" alt="Songyan Pinyin settings">
&nbsp;&nbsp;
<img src=".github/screenshots/keyboard-height.png" width="240" alt="Draggable keyboard height">

</div>

## Overview

| Area | What's included |
| --- | --- |
| **Engine & Schemes** | Built on [RIME](https://rime.im). Bundles **Songyan Pinyin** (Full Pinyin, Xiaohe, Ziranma, Microsoft Double Pinyin) and runs any third-party RIME scheme (rime-ice, wanxiang, Zhuyin, Cangjie, Quick, Jyutping, Japanese, Lua scripts, `custom.yaml`). |
| **On-Device Models** | Local CPU inference for `.sygr` grammar models and `.sylm` language models (whole-sentence reranking, typo recovery, next-word prediction). Also supports `.gram` models. |
| **Key Folding** | Automatically folds any 26-key RIME scheme onto **9, 14, or 18 keys** with shared dictionaries and user learning. |
| **Layout & Theme Editor** | Edit every key, built-in page, 9/14/18-key code grouping, split cut points, toolbar, and real-time draggable keyboard height. JSON layout and theme files are shared with [Songyan for Android](https://github.com/Suzukaa-a/songyan-android). |
| **Typing Tools** | 26-key glide typing (Songyan Pinyin), local English word memory, spacebar cursor drag, backspace swipe delete, phrases, symbol library, and JavaScript scripts. |

## Songyan Pinyin & On-Device Models

Songyan bundles **Songyan Pinyin** and prepares it on first launch.

- **Model tiers:** Downloadable on demand in **Songyan Pinyin Settings** (**Off / Light / Balance**) with a separate **Next-word prediction** toggle. Custom `.sygr`, `.gram`, and `.sylm` files can also be imported directly.
- **Scheme options:** Simplified / Traditional (standard, Taiwan, Hong Kong), Cantonese lexicon toggle, mixed Chinese-English input, emoji & kaomoji, punctuation styles, and date/time shortcuts. Settings are written to `songyan_app_settings.yaml`, leaving hand-edited `*.custom.yaml` untouched.
- **User dictionary:** Export, back up, and merge learned RIME user dictionaries across updates.

## Layouts, Folding & Customization

<p align="center">
  <img src=".github/screenshots/keyboard-9.png" width="250" alt="9-key layout">
  &nbsp;
  <img src=".github/screenshots/keyboard-14.png" width="250" alt="14-key layout">
  &nbsp;
  <img src=".github/screenshots/layout-editor.png" width="250" alt="Layout editor">
</p>

- **Direct editing:** Edit built-in layouts and pages directly (with one-tap reset to defaults), or export JSON files to share across iOS and Android.
- **Custom multi-key codes:** Define which letters share each key on 9, 14, and 18-key layouts directly in the editor.
- **Keyboard height:** Drag the preview handle or slider (`80%–125%`) in **Input Options** to adjust portrait height continuously.
- **iPad & split keyboard:** Splits into two halves past your width threshold with configurable per-row cut points, center gap, alignment, and side margins. iPhone includes one-handed mode.

<p align="center">
  <img src=".github/screenshots/split-26.png" width="780" alt="Split 26-key layout on iPad">
</p>

- **Appearances:** Built-in themes plus custom JSON themes from the [web theme editor](https://suzukaa-a.github.io/songyan-themes/), with configurable candidate bar style and preedit position.

<p align="center">
  <img src=".github/screenshots/appearances.png" width="780" alt="Keyboard appearances">
</p>

## Typing & Scripts

- **Glide typing:** Optional 26-key swipe input for Songyan Pinyin (Full Pinyin, Double Pinyin, and English).
- **English memory:** Learns completed English words and English words committed in Chinese mode locally (disabled in password fields).
- **JavaScript scripts:** Add custom JS snippets (for example, calling your own LLM API to polish or translate text) with result preview and undo.

## Install

Requires **iOS 17.0+** or **iPadOS 17.0+**.

1. Download the IPA from [GitHub Releases](https://github.com/Suzukaa-a/songyan-ios/releases) and install it via AltStore, SideStore, or your own developer certificate. (Sideloadly with a free Apple ID does not grant an App Group, so the keyboard cannot read app settings.)
2. Enable Songyan under **Settings → General → Keyboard → Keyboards**. Typing works without **Allow Full Access**; turn it on for key sounds, phrases, and scripts that access the network.

## Privacy

The RIME engine, `.sygr` / `.sylm` models, and learned dictionaries run locally on device. Network requests occur only when you download a scheme, dictionary, or model, or when you run a JavaScript script you added (restricted to declared hosts or addresses you enter, requiring Allow Full Access).

## Known Issues

- **Extra 17 pt gap above the keyboard (iOS 26 / 27):** Switching apps while the keyboard is visible, or switching from a system keyboard with a top bar, can cause iOS to add a blank strip above third-party keyboards. Switching to the Emoji keyboard and back clears it. Reported to Apple ([forum](https://developer.apple.com/forums/thread/843093), FB24460699, FB25094825).

## Build from Source

Open `Songyan.xcodeproj`, or run `make sim-stage` to build and install on the iOS Simulator without a paid developer account.

- [CONTRIBUTING.md](CONTRIBUTING.md) — toolchain, CI gates, and rules
- [ARCHITECTURE.md](ARCHITECTURE.md) — module map and data flow
- [DEBUG.md](DEBUG.md) — simulator automation and logs
- [SECURITY.md](SECURITY.md) — reporting security issues

## License

Copyright © 2026 Suzukaa-a. [GPL-3.0-only](LICENSE). Third-party notices: [ThirdPartyNotices.txt](Resources/Legal/ThirdPartyNotices.txt) and [ThirdPartyNotices-iOS.txt](Resources/Legal/ThirdPartyNotices-iOS.txt).
