<div align="center">

# 松烟（Songyan）

**基于 RIME 的 iPhone / iPad 可定制输入法。**

[![CI](https://github.com/Suzukaa-a/songyan-ios/actions/workflows/ci.yml/badge.svg)](https://github.com/Suzukaa-a/songyan-ios/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/Suzukaa-a/songyan-ios?include_prereleases)](https://github.com/Suzukaa-a/songyan-ios/releases)
[![License](https://img.shields.io/badge/license-GPL--3.0-blue)](LICENSE)

[English](README.md) · 简体中文

<br>

<img src=".github/screenshots/keyboard-26.png" width="240" alt="松烟 26 键键盘">
&nbsp;&nbsp;
<img src=".github/screenshots/songyan-pinyin.png" width="240" alt="松烟拼音设置">
&nbsp;&nbsp;
<img src=".github/screenshots/keyboard-height.png" width="240" alt="实时拖动调节键盘高度">

</div>

## 概览

| 模块 | 说明 |
| --- | --- |
| **引擎与方案** | 基于 [RIME](https://rime.im)。内置**松烟拼音**（全拼、小鹤、自然码、微软双拼），也支持导入任意第三方 RIME 方案（雾凇拼音、万象拼音、注音、仓颉、速成、粤拼、日语、Lua 脚本与 `custom.yaml`）。 |
| **端侧模型** | 本地 CPU 推理 `.sygr` 语法模型与 `.sylm` 语言模型，用于整句重排、错拼纠错与上屏联想；同时兼容 `.gram` 模型。 |
| **多键折叠** | 任意 26 键 RIME 方案可直接折叠成 **9 键、14 键或 18 键**，共享同一份词库与用户词典。 |
| **布局与外观** | 每个键、内置页面、9/14/18 键编码分组、拆分切点、工具栏均可编辑，键盘高度支持实时拖动调节。布局与外观 JSON 与 [松烟 Android 版](https://github.com/Suzukaa-a/songyan-android) 通用。 |
| **输入与工具** | 26 键滑行输入（松烟拼音）、本地英文词记忆、空格拖动移光标、退格左滑删除、常用语、符号库与 JavaScript 脚本。 |

## 松烟拼音与端侧模型

安装包内置**松烟拼音**，首次打开自动准备。

- **模型档位：** 在「松烟拼音设置」中按需下载，提供「关闭 / 轻量 / 均衡」三档，以及独立的「上屏联想预测」开关；也支持直接导入自定义 `.sygr`、`.gram`、`.sylm` 文件。
- **方案设置：** 支持简繁输出（简体、繁体、台湾、香港）、粤语词库开关、中英混输、表情与颜文字、标点样式和日期时间快捷输入。配置写入 `songyan_app_settings.yaml`，不修改手写的 `*.custom.yaml`。
- **用户词典：** 支持导出、备份与合并 RIME 用户词典。

## 布局、折叠与外观

<p align="center">
  <img src=".github/screenshots/keyboard-9.png" width="250" alt="九键键盘">
  &nbsp;
  <img src=".github/screenshots/keyboard-14.png" width="250" alt="14 键键盘">
  &nbsp;
  <img src=".github/screenshots/layout-editor.png" width="250" alt="布局编辑器">
</p>

- **直接编辑内置项：** 键盘布局和页面库中的内置预设都可以直接点开修改，并支持一键恢复预设；导出后的 JSON 可与 Android 版互用。
- **自定义编码分组：** 9 键、14 键、18 键可在编辑器中自定义每个键对应的字母编码。
- **实时调节键盘高度：** 在「输入选项」中上下拖动预览顶部或滑块（`80%–125%`）连续调整竖屏键盘高度。
- **iPad 与大屏拆分：** 宽度超过阈值自动拆成左右两半，每行拆分位置、中间间距、对齐方式与两侧留白可单独设置；iPhone 支持单手模式。

<p align="center">
  <img src=".github/screenshots/split-26.png" width="780" alt="iPad 拆分 26 键">
</p>

- **键盘外观：** 内置多套主题，也可用[网页外观编辑器](https://suzukaa-a.github.io/songyan-themes/)制作并导入 JSON；候选栏样式与拼音显示位置可调。

<p align="center">
  <img src=".github/screenshots/appearances.png" width="780" alt="键盘外观">
</p>

## 输入体验与脚本

- **滑行输入：** 使用松烟拼音时，可在「输入选项」中开启 26 键连滑输入（支持全拼、双拼与英文）。
- **英文词记忆：** 本地记录英文模式输入的词，以及中文模式下主动点选或按 Enter 上屏的英文词（密码框不记录）。
- **JavaScript 脚本：** 粘贴或导入 JS 代码扩展键盘能力（如接入自己的大模型润色、翻译），结果先预览再替换或插入，支持撤销。

## 安装

需要 **iOS 17.0+** 或 **iPadOS 17.0+**。

1. 从 [GitHub Releases](https://github.com/Suzukaa-a/songyan-ios/releases) 下载 IPA，用 AltStore、SideStore 或自己的开发者证书签名安装。（Sideloadly 使用免费 Apple ID 不会授予 App Group，键盘将读不到 App 里的配置。）
2. 在系统「设置 → 通用 → 键盘 → 键盘」中启用松烟。基础打字不需要开启「允许完全访问」；开启后可使用按键声音、常用语和需要联网的脚本。

## 隐私

RIME 引擎、`.sygr` / `.sylm` 模型和用户词典均在本地运行。只有你主动下载方案、词库、模型，或运行自行添加的 JavaScript 脚本时才会联网（脚本仅能访问声明的域名或你填写的地址，且需要开启「允许完全访问」）。

## 已知问题

- **键盘上方多出 17 pt 空白（iOS 26 / 27）：** 键盘弹出时切换 App，或从带顶栏的系统键盘切到松烟后，iOS 可能在第三方键盘上方多出一条空白。切到表情键盘再切回即可恢复。已反馈给 Apple（[论坛](https://developer.apple.com/forums/thread/843093)，FB24460699、FB25094825）。

## 从源码构建

用 Xcode 打开 `Songyan.xcodeproj`，或运行 `make sim-stage` 直接在模拟器构建安装（无需付费开发者账号）。

- [CONTRIBUTING.md](CONTRIBUTING.md) — 工具链、检查命令与规范
- [ARCHITECTURE.md](ARCHITECTURE.md) — 模块结构与数据流
- [DEBUG.md](DEBUG.md) — 模拟器自动化与日志
- [SECURITY.md](SECURITY.md) — 安全问题报告方式

## 许可

Copyright © 2026 Suzukaa-a。[GPL-3.0-only](LICENSE)。第三方许可：[ThirdPartyNotices.txt](Resources/Legal/ThirdPartyNotices.txt) 与 [ThirdPartyNotices-iOS.txt](Resources/Legal/ThirdPartyNotices-iOS.txt)。
