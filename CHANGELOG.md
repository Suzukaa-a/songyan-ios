# 更新日志 · Changelog

## 未发布

### 新增

- 内置「松烟拼音」（全拼与小鹤、自然码、微软双拼），首次打开自动启用，并新增专属「松烟拼音设置」页面调整智能模型档位、上屏联想预测、粤语词库、简繁输出、中英混输、表情与标点等选项。
- 使用松烟拼音时，「输入选项」新增「滑行输入」（默认关闭），可在 26 键上连滑字母输入全拼、双拼（小鹤 / 自然码 / 微软）或英文。
- 「词库」页新增「松烟拼音热词库」，支持手动更新、停用以及可选的后台自动同步。
- 设置中新增「语言模型（.sylm）」入口并支持 `.sygr` 语法模型，可单独开关「上屏联想预测」。
- 「键盘布局」支持在 14 键、18 键和 9 键上自定义每个按键的编码组合。

### 改进

- 「输入选项」的键盘高度改为 80%–125% 连续调节，支持实时拖动预览。
- 「页面库」可以直接编辑内置页面，并支持一键恢复默认。
- 英文模式下输入的单词（包括按回车或标点结束）以及中文模式下选中的英文词会本地记忆，在补全和滑行输入中优先出现。
- 重构「我的键盘」与「添加键盘」，主列表直接展示已添加键盘，支持一次多选添加多个布局。
- 提升端侧语言模型的整句纠错准确率与推理速度，并优化长时间使用后的内存回收。
- 移除了「错键纠正」和松烟拼音里的模糊音开关；整理了「输入选项」与「大屏与拆分」设置，网址输入框空格旁提供「.」和「/」。
- 优化默认键盘外观与交互：精调浅深色键帽与阴影质感；长按语言切换键弹出菜单松手不再立刻关闭，方便滚动切换多个键盘。

### 修复

- 修复删除已上屏文字或移动光标后，重新输入相同读音时候选异常的问题。
- 修复在闲鱼等应用中选词上屏后，光标跳到输入框开头或残留拼音的问题。
- 修复中文输入完整英文单词时被误纠错为汉字，以及上屏联想在生僻字后偶现乱码方块的问题。
- 修复更新松烟拼音后已保存设置与模型被重置的问题。
- 修复 9 键读音栏双层阴影与按键字母对齐问题，并减少首次按键时的触感迟滞。
- 修复部分输入方案语言切换键显示异常，以及万象拼音缺少标准 26 键的问题。

### New

- Bundled Songyan Pinyin (Full Pinyin plus Xiaohe, Ziranma, and Microsoft Shuangpin) with automatic first-launch setup, and added a dedicated "Songyan Pinyin settings" page for smart model tiers, next-word prediction, Cantonese lexicon, Simplified/Traditional output, mixed English, emoji, and punctuation.
- Added "Glide typing" in Input options (off by default, available with Songyan Pinyin) to swipe across 26-key layouts for full pinyin, double pinyin (Xiaohe / Ziranma / Microsoft), or English.
- Added "Songyan Pinyin hotwords" in Dictionaries with manual updates, a disable toggle, and optional background auto-sync.
- Added "Language model (.sylm)" in Settings and `.sygr` grammar model support, with an independent toggle for next-word prediction.
- Added custom key code grouping for 14-, 18-, and 9-key layouts in Keyboard layouts.

### Improved

- Replaced the 3 fixed keyboard height presets in Input options with a continuous 80%–125% control and a live draggable preview.
- Built-in pages in Page Library can now be edited directly with one-tap Restore Defaults.
- Completed English words (including words ended by Enter or punctuation) and English words chosen in Chinese mode are now remembered locally for completions and glide typing.
- Streamlined My Keyboards and Add Keyboard into a flat list of added keyboards with multi-select layout adding.
- Improved on-device language model accuracy, typing speed, and memory reclamation during extended use.
- Removed the Typo correction toggle and Songyan Pinyin fuzzy pinyin options; reorganized Input options and Large screens & split, and placed "." and "/" beside Space in URL fields.
- Refined default keyboard visuals and interaction: polished light/dark keycaps and shadows, and kept the long-press keyboard menu open on release for scrolling through multiple keyboards.

### Fixed

- Fixed unexpected candidates when retyping the same spelling right after deleting committed text or moving the cursor.
- Fixed committing Chinese in apps such as Xianyu moving the cursor to the start of the field or leaving spelling behind.
- Fixed full English words being miscorrected into Chinese during mixed input, and garbled prediction glyphs after uncommon characters.
- Fixed saved Songyan Pinyin settings and downloaded models being reset after updating Songyan Pinyin.
- Fixed double-layered shadows in the 9-key reading rail, restored uniform key labels, and reduced cold-start haptic lag.
- Fixed language switch key labels for some schemes and restored the standard 26-key layout for schemes such as 万象拼音.

## 0.2.0 (2026-11-20)

### 新增

- 「输入选项」新增「左滑删除键选择文字」（默认关闭）：按住删除键向左滑，候选栏显示要删的文字，松手删除。
- 「我的键盘」：任何键盘布局都可以加为键盘，长按语言切换键在键盘菜单里切换；装好输入方案后可以直接选要用的键盘。
- 键盘菜单里可以切换输入方案自带的开关。
- 「字体」：导入字体，分别设置候选栏和按键的字体。
- 候选栏可以关闭「显示注释」。
- 输入方案页单独列出依赖包，并写明哪个输入方案在用它。
- 可以像桌面版 Rime 一样导入方案包。
- 「脚本」页可以一键加入内置示例。

### 改进

- 「添加键盘」只列出当前输入方案用得上的布局；缺少必需的键时写明缺哪个键。
- 每个输入方案的 Rime 配置分开保存。
- 字体里没有的生僻字，候选里显示它的编码（U+…）。
- 脚本出错时显示说明文字，不再显示原始报错。
- 语言切换键按输入方案的语言显示：韩文显示「한/A」，认不出语言的显示「文/A」，不再一律显示「中/英」。
- 设置里的说明改称「语言切换键」，不再用「中英键」称呼这个键。

### New

- "Swipe left on Delete to select" in Input Options (off by default): hold Delete and slide left, the candidate bar shows the text that will go, and lifting deletes it.
- My Keyboards: add any keyboard layout as a keyboard and switch from the keyboard menu (press and hold the language switch key); after installing an input scheme you can pick the keyboards to use right away.
- The keyboard menu can switch the options an input scheme provides.
- Fonts: import fonts and choose one for the candidate bar and one for the keys.
- "Show notes" can be turned off for the candidate bar.
- Input Schemes lists dependency packages separately and says which input scheme uses each one.
- Import a scheme package as you would on desktop Rime.
- Scripts can add the bundled example in one tap.

### Improved

- "Add keyboard" lists only layouts the current input scheme can use, and names any key it needs that a layout lacks.
- Each input scheme keeps its own Rime configuration.
- A rare character the font cannot draw shows its code (U+…) in the candidates.
- Script errors are explained in words instead of raw error text.
- The language switch key follows the input scheme's language: 한/A for Korean and 文/A when the language is unknown, instead of always 中/英.
- Settings call it the language switch key instead of the 中英 key.
