<div align="center">

# 松烟（Songyan）

**基于 RIME 的 iPhone / iPad 可定制输入法。**

[![CI](https://github.com/Suzukaa-a/songyan-ios/actions/workflows/ci.yml/badge.svg)](https://github.com/Suzukaa-a/songyan-ios/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/Suzukaa-a/songyan-ios?include_prereleases)](https://github.com/Suzukaa-a/songyan-ios/releases)
[![TestFlight](https://img.shields.io/badge/TestFlight-Beta-0D96F6)](https://testflight.apple.com/join/rppRDeHs)
[![Telegram](https://img.shields.io/badge/Telegram-Group-26A5E4)](https://t.me/+scK7ZgnDB7hjYTk1)
[![License](https://img.shields.io/badge/license-GPL--3.0-blue)](LICENSE)

[English](README.md) · 简体中文

<br>

<img src=".github/screenshots/hero.png" width="820" alt="松烟 iOS 版 — 松烟拼音设置、26 键打字与布局编辑器">

</div>

## 概览

| 模块 | 说明 |
| --- | --- |
| **引擎与方案** | 基于 [RIME](https://rime.im)。内置**松烟拼音**（全拼、小鹤、自然码、微软双拼），也支持导入任意第三方 RIME 方案（雾凇拼音、万象拼音、注音、仓颉、速成、粤拼、日语、Lua 脚本与 `custom.yaml`）。 |
| **端侧模型与纠错** | 本地 CPU 推理 `.sygr` 语法模型与 `.sylm` 语言模型，用于整句重排、错键纠正与上屏联想，同时兼容 `.gram` 模型；使用松烟拼音 26 键时，即使关闭语言模型也能结合落点自动纠正邻键误触。 |
| **多键折叠** | 任意 26 键 RIME 方案可直接折叠成 **9 键、14 键或 18 键**，共享同一份词库与用户词典，并支持中英混输。 |
| **布局、尺寸与外观** | 每个键、内置页面、9/14/18 键编码分组、拆分切点、工具栏与自定义字体均可编辑；键盘高度（`50%–150%`）与单手宽度均支持实时拖动调节。布局与外观 JSON 与 [松烟 Android 版](https://github.com/Suzukaa-a/songyan-android) 通用。 |
| **输入与脚本** | 多布局滑行输入（松烟拼音）、本地英文词记忆、空格拖动移光标、渐进加速左滑删除选字、上屏后提示撤销、常用语、符号库与 JavaScript 脚本。 |

## 松烟拼音、词库与端侧模型

<p align="center">
  <img src=".github/screenshots/lm-demo.webp" width="820" alt="松烟拼音与端侧语言模型演示 — 热词长句、生僻字整句重排与上屏预测">
</p>

安装包内置**松烟拼音**，首次打开自动准备并默认启用。

- **模型档位：** 在「松烟拼音设置」中按需下载，提供「关闭 / 轻量 / 均衡」三档，以及独立的「上屏联想预测」开关；也支持直接导入自定义 `.sygr`、`.gram`、`.sylm` 文件。
- **热词库与自定义词库：** 在「词库」中管理「松烟拼音热词库」（支持手动更新、停用及默认关闭的后台自动同步）与自定义词库；支持导出、备份与合并 RIME 用户词典。
- **方案设置：** 支持简繁输出（简体、繁体、台湾、香港）、粤语词库开关、中英混输、表情与颜文字、标点样式和日期时间快捷输入。配置写入 `songyan_app_settings.yaml`，不修改手写的 `*.custom.yaml`。

## 布局、折叠与外观

<p align="center">
  <img src=".github/screenshots/layouts.png" width="820" alt="9 键、14 键与 18 键多键折叠">
</p>

- **直接编辑与自定义编码：** 键盘布局和页面库中的内置预设都可以直接点开修改并一键恢复默认，导出后的 JSON 可与 Android 版互用。9 键、14 键、18 键可在编辑器中自定义每个键对应的字母编码。
- **实时调节高度与单手宽度：** 竖屏键盘高度支持 **`50%–150%`** 连续调节，既可在「输入选项」拖动预览，也能在键盘设置里直接上下拖动键盘顶部实时缩放。iPhone 单手模式可直接拖动侧边空白区实时调整宽度，字号随宽度同步缩放。
- **iPad 与大屏拆分：** 宽度超过阈值自动拆成左右两半，每行拆分位置、中间间距、对齐方式与两侧留白可单独设置。

<p align="center">
  <img src=".github/screenshots/split-26.png" width="820" alt="iPad 拆分 26 键">
</p>

- **键盘外观与字体：** 内置多套主题，支持 JSON 文件导入/导出以及通过剪贴板「粘贴外观 JSON」/「复制 JSON」分享；候选栏样式与拼音显示位置可调。支持分别导入并设置候选栏与按键字体。

<p align="center">
  <img src=".github/screenshots/appearances.png" width="820" alt="松烟 iOS 版键盘外观">
</p>

## 输入、手势与脚本

- **滑行输入：** 使用松烟拼音时，可在「输入选项」中开启连滑输入，支持 **26 键、18 键、14 键与自定义字母布局**（含 9 键切出的英文页；支持全拼、小鹤 / 自然码 / 微软双拼与英文），边滑边出候选，连续拼写并支持按退格键逐笔撤销。
- **智能纠错与英文词记忆：** 使用松烟拼音 26 键时，即使未开启语言模型也能结合按键落点纠正邻键误触（支持 `-ian`/`-ain` 换位与自然码、微软双拼）；英文模式拼错单词时候选栏会提供相近拼写建议。本地记忆英文模式下输入的完整词及中文模式下确认的英文词（密码框不记录）。
- **手势与撤销：** 支持空格拖动移光标、渐进加速的「左滑删除键选择文字」、可选「上滑删除键清空输入」，以及可选「上屏后提示撤销」（轻点即可撤回刚上屏的中文词句并恢复原拼音）。
- **离线语音输入**　在「语音输入」里打开「离线识别」，下载模型（约 694 MB）或导入 ZIP 文件，再用「试说一句」试试。在其他 App 里使用时，请为松烟键盘打开「允许完全访问」。按住工具栏的麦克风，等气泡变色后说话。下滑取消，上滑保持听写。松开后可以直接上屏或先校对。

<p align="center">
  <img src=".github/screenshots/voice-demo.webp" width="820" alt="离线语音输入演示 — 松开直接上屏，或先校对改词再上屏">
</p>

- **JavaScript 脚本：** 粘贴或导入 JS 代码扩展键盘能力（如接入自己的大模型润色、翻译），结果先预览再替换或插入，支持撤销。

## 安装

需要 **iOS 17.0+** 或 **iPadOS 17.0+**。

1. 选择以下任意一种方式安装：
   - **TestFlight 公测：** 通过 [TestFlight](https://testflight.apple.com/join/rppRDeHs) 加入安装（限 200 人；遇到问题请提交到 [GitHub Issues](https://github.com/Suzukaa-a/songyan-ios/issues)）。
   - **IPA 自签：** 从 [GitHub Releases](https://github.com/Suzukaa-a/songyan-ios/releases) 下载 IPA，用 AltStore、SideStore 或自己的开发者证书签名安装。（Sideloadly 使用免费 Apple ID 不会授予 App Group，键盘将读不到 App 里的配置。）
2. 在系统「设置 → 通用 → 键盘 → 键盘」中启用松烟。基础打字不需要开启「允许完全访问」；开启后可使用按键声音、常用语和需要联网的脚本。

## 隐私

松烟的离线听写在设备上识别，录音只存放在内存里。

RIME 引擎、`.sygr` / `.sylm` 模型和用户词典均在本地运行。只有你主动下载方案、词库、模型，或运行自行添加的 JavaScript 脚本时才会联网（脚本仅能访问声明的域名或你填写的地址，且需要开启「允许完全访问」）。密码框会关闭学习与上屏撤销提示。

## 已知问题

- **键盘上方多出 17 pt 空白（iOS 26 / 27）：** 键盘弹出时切换 App，或从带顶栏的系统键盘切到松烟后，iOS 可能在第三方键盘上方多出一条空白。切到表情键盘再切回即可恢复。已反馈给 Apple（[论坛](https://developer.apple.com/forums/thread/843093)，FB24460699、FB25094825）。

## 松烟生态

| 仓库 | 说明 |
| --- | --- |
| **songyan-ios**（本仓库） | 松烟输入法 iPhone / iPad 版 |
| [songyan-android](https://github.com/Suzukaa-a/songyan-android) | 松烟输入法 Android 版 |
| [songyan-pinyin](https://github.com/Suzukaa-a/songyan-pinyin) | 松烟拼音与双拼 RIME 输入方案、词库、粤语词表与热词库 |
| [songyan-lm](https://github.com/Suzukaa-a/songyan-lm) | 打字、语法和语音识别模型，端侧推理引擎与 `librime` 插件 |
| [songyan-asr](https://github.com/Suzukaa-a/songyan-asr) | 松烟键盘的离线语音后处理（标点、数字格式、去掉重复的词） |

## 交流与反馈

- [Telegram 群组](https://t.me/+scK7ZgnDB7hjYTk1)
- [GitHub Issues](https://github.com/Suzukaa-a/songyan-ios/issues)

## 从源码构建

用 Xcode 打开 `Songyan.xcodeproj`，或运行 `make sim-stage` 直接在模拟器构建安装（无需付费开发者账号）。

- [CONTRIBUTING.md](CONTRIBUTING.md) — 工具链、检查命令与规范
- [ARCHITECTURE.md](ARCHITECTURE.md) — 模块结构与数据流
- [DEBUG.md](DEBUG.md) — 模拟器自动化与日志
- [SECURITY.md](SECURITY.md) — 安全问题报告方式

## 许可与应用商店上架声明

Copyright © 2026 Suzukaa-a。本项目采用 [GPL-3.0-only](LICENSE) 开源许可。第三方许可：[ThirdPartyNotices.txt](Resources/Legal/ThirdPartyNotices.txt) 与 [ThirdPartyNotices-iOS.txt](Resources/Legal/ThirdPartyNotices-iOS.txt)。

- **应用商店上架排他与商标保留（自首次提交起全部版本适用）：** 松烟（Songyan）在 **Apple App Store** 及其他应用商店的官方上架与分发权仅保留给版权持有人（**Suzukaa-a**），除非事先获得书面授权或额外许可例外。由于 Apple App Store 分发条款与 GPLv3 不兼容，在未获 Suzukaa-a 书面许可例外的情况下，任何第三方均不得将本项目自首次提交至今任意版本或其衍生版本上架至 Apple App Store；同时依据 GPLv3 第 7(e) 条，GPL-3.0 不授予任何商标、名称、图标或品牌使用权，未经书面许可，任何第三方均不得使用「**松烟 / Songyan**」名称、应用图标或官方 Bundle ID（`app.songyan.ime`）在任何应用商店分发构建。
- **授权例外：** 如需申请应用商店上架授权或商业许可例外，请联系版权持有人 Suzukaa-a。
