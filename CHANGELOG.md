# 更新日志 · Changelog

## 未发布

### 新增

- 内置「松烟拼音」，支持全拼、双拼（小鹤、自然码、微软）和粤拼。
- 「松烟拼音设置」：调整智能模型、上屏联想预测、简繁、表情和标点，也可以打开「粤语词库」。
- 「语音输入」支持离线听写。打开「离线识别」下载模型（约 694 MB，可在后台下载），再按住工具栏的麦克风说话；松开结束，上滑保持听写，下滑取消。
- 听写后可以直接上屏，也可以「先校对」：容易听错的词会高亮，轻点就能改选。
- 「中英文之间加空格」（默认关闭）：听写时在英文两侧各加一个空格。
- 「句末标点」：听写结果的句末标点可以选「关」「仅长句」或「开」，默认「仅长句」。
- 「键盘布局」里，按键和长按选项可以设为「语音输入」。
- 9 键、14 键和 18 键支持中英混输。
- 「滑行输入」（默认关闭）：使用松烟拼音时，在字母键上连滑拼写全拼、双拼或英文。
- 「上屏后提示撤销」（默认关闭）：撤回刚上屏的词，重新选字。
- 「上滑删除键清空输入」（默认关闭）：清空还没上屏的内容。
- 「松烟拼音热词库」：在「词库」页更新或停用。
- 可以导入、选择和删除 `.sygr` 语法模型和 `.sylm` 语言模型。
- 「键盘外观」可以直接在 App 内编辑，也可以复制和粘贴外观 JSON。
- 「键盘布局」可以设置 14 键、18 键和 9 键哪些编码合用一个键。
- 「页面库」可以编辑内置页面，也可以恢复默认。
- 英文模式会记住你打过的单词，拼错时给出建议。
- App 和键盘界面支持英文。

### 改进

- 导入语言模型时不再阻塞界面，导入和删除只在设置保存成功后再移除旧文件。
- 未开启「允许完全访问」时，键盘设置里的按键声音与触感选项会置灰不可用。
- 上屏后撤销提示和关闭按钮更容易点按，旁白也能朗读微软双拼的「ing」读音。
- 脚本设置、脚本编辑器和常用语有未保存的修改时，退出前会先确认。
- 切换输入方案失败时，键盘会说明原因。
- 可以用旁白调整键盘高度和单手模式宽度，也可以移动光标和选择长按选项。
- 语言模型或语法模型无法加载时，设置页会说明原因并提供重试、重新下载或重新导入。
- 删除语言模型前会先确认；常用语和已导入的字体不会一滑到底就删除。
- 默认键盘换了新外观。
- 键盘弹出更快，占用的内存更少。
- 连续打字时，按下字母键就会显示，不用等松手。
- 键盘高度可以在 50%–150% 之间连续调节，也可以直接在键盘上拖动。
- 「键盘布局」的「长按列表」可以选择和轻点相同的动作，也可以设为「移动光标」；空格键加了其他选项后，仍能长按移动光标。
- 单手模式可以拖动侧边空白调整宽度。
- 长按语言切换键后，键盘菜单不会一松手就关闭。
- 「我的键盘」里轻点切换、左滑移除，「添加键盘」可以一次添加多个。
- 自定义布局只要有完整的 26 个字母，就能显示双拼提示。
- 9 键左侧的常用标点增加到四个。
- 从 GitHub 下载输入方案更快。
- 更新 App 后打开一次「松烟」，正在使用的输入方案会自动更新；在这之前，键盘会提示你打开。
- 英文模式查找拼写建议时，不再拖慢后面的按键。
- 输入网址时，空格旁边有「.」和「/」。
- 设置搜索可以找到「语音输入」「输入方案」和「脚本」。
- 「快捷内容」里的常用语可以用拼音或首字母搜索。
- 移除「在网页上编辑外观」。
- 不再支持输入方案自带的联想词库（predict.db）；这类方案仍可导入和打字，只是上屏后不再联想。

### 修复

- 切回键盘后马上打字，开头的字母或数字可能直接上屏。
- 拼音还没上屏时输入标点或数字，标点或数字可能跑到字的前面。
- 部分应用里点按候选词或按空格无法上屏。
- 在闲鱼等应用里上屏后，光标会跳到最前面。
- 用松烟拼音打字时，输入框里的光标停在拼音最前面。
- 用松烟拼音打长句时，拼音之间的空格时有时无。
- 用松烟拼音时，第一个字只打声母（如「hyongdeya」），首选会漏掉这个字。
- 切换输入框后，候选词可能受上一个输入框影响。
- 展开候选后，同音字的顺序可能改变。
- 用 14 键或 18 键选好读音后，退格不能逐个撤销读音。
- 九键选了没有候选字的读音后，按标点会丢掉拼音。
- 撤销选词后，拼音里的分隔符会消失。
- 万象拼音在「我的键盘」里没有标准 26 键。
- 更新带语法模型的输入方案后，可能提示「语法模型没能加载」。
- 快速打字时候选栏频繁闪动。
- 繁体中文和日文界面里有些文字仍是简体中文。
- 「快捷内容」的搜索结果会被键盘挡住。
- 已安装的输入方案仍显示「下载」。
- 没有允许完全访问时，脚本面板的「复制」会误报已复制。
- 没有允许完全访问时，在键盘上调整的高度不会保存。
- 背景图片很大时，键盘占用的内存过多。
- 自定义外观的底色较深或较浅时，候选词和工具栏图标可能看不清。

### New

- Songyan Pinyin is built in, with full pinyin, double pinyin (Xiaohe, Ziranma and Microsoft) and Jyutping.
- Songyan Pinyin settings: adjust the smart model, next-word prediction, script, emoji and punctuation, or turn on the Cantonese lexicon.
- Offline dictation in Voice Input. Turn on Offline recognition to download the model (about 694 MB, also in the background), then hold the toolbar microphone to speak. Release to finish, slide up to keep recording, or slide down to cancel.
- Insert dictation immediately or review it first. Uncertain words are highlighted; tap one to pick another.
- Space around English (off by default): put a space on each side of English words in Chinese dictation.
- Closing punctuation: keep it off, for long sentences only (the default), or on in dictation.
- In Keyboard layouts, a key or a long-press choice can be Voice input.
- Type Chinese and English together on 9-key, 14-key and 18-key layouts.
- Glide typing (off by default): with Songyan Pinyin, slide across the letters to type full pinyin, double pinyin or English.
- Post-commit undo (off by default): take back the word you just inserted and choose again.
- Swipe up on Delete to clear input (off by default): discard what you have not inserted yet.
- Songyan Pinyin hotwords: update them or turn them off in Dictionaries.
- Import, choose and delete `.sygr` grammar models and `.sylm` language models.
- Edit the keyboard appearance in the app, or copy and paste it as JSON.
- Keyboard layouts let you choose which codes share a key on 14-, 18- and 9-key layouts.
- Edit the built-in pages in Page library, or restore the originals.
- English mode remembers the words you type and suggests corrections.
- The app and keyboard are available in English.

### Improved

- Importing a language model no longer blocks the interface, and importing or deleting removes old model files only after settings are saved.
- Key sound and haptic controls in Keyboard Settings are disabled when Full Access is off.
- The post-commit undo and dismiss buttons are easier to tap, and VoiceOver announces the Microsoft double pinyin "ing" reading.
- Script settings, the script editor and phrases ask before discarding unsaved changes.
- When switching input schemes fails, the keyboard says why.
- With VoiceOver, adjust the keyboard height and one-handed width, move the cursor and choose long-press options.
- When a language or grammar model fails to load, Settings explains why and offers Retry, Download again, or Import again.
- Deleting a language model asks first, and a full swipe no longer deletes a phrase or imported font.
- The default keyboard has a new look.
- The keyboard opens faster and uses less memory.
- While you type a word, letters appear as soon as you press the key, not when you lift your finger.
- Set the keyboard height anywhere from 50% to 150%, or drag it on the keyboard itself.
- In Keyboard layouts, the Long-press menu offers the same actions as a tap, plus Move cursor. The space bar still moves the cursor when held after you add other options.
- Drag the empty side area to resize the one-handed keyboard.
- The keyboard menu stays open after you hold and release the language switch key.
- In My Keyboards, tap to switch and swipe left to remove. Add keyboard can add several at once.
- Any custom layout with all 26 letters can show double pinyin hints.
- The 9-key side column now shows four common punctuation marks.
- Input schemes download faster from GitHub.
- After updating the app, open Songyan once and the input scheme in use updates by itself; until then the keyboard asks you to open it.
- Looking up spelling suggestions in English mode no longer delays the next key.
- Web address fields have "." and "/" beside the space bar.
- Settings search finds Voice input, Input Schemes and Scripts.
- Search phrases in Quick Content by pinyin or initials.
- Removed the web appearance editor.
- Prediction databases that come with a scheme (predict.db) are no longer supported. Such schemes still import and type, without predictions after a commit.

### Fixed

- Typing right after returning to the keyboard could insert the first letters or digits directly.
- Punctuation or a digit typed over pinyin could land before the word.
- Tapping a suggestion or pressing space did not insert text in some apps.
- The cursor jumped to the start after inserting text in apps such as Xianyu.
- The cursor stayed in front of the pinyin while typing with Songyan Pinyin.
- The spaces between syllables came and went while typing long sentences with Songyan Pinyin.
- With Songyan Pinyin, the first suggestion could drop the first word when only its initial was typed, as in "hyongdeya".
- Suggestions could be affected by the text field you just left.
- Characters that sound alike could change order after you expanded the suggestions.
- Delete did not undo chosen readings one at a time on 14- and 18-key layouts.
- Punctuation could discard the pinyin after you chose a 9-key reading with no matching characters.
- Undoing a selection removed the separators from the pinyin.
- Wanxiang Pinyin was missing its standard 26-key layout in My Keyboards.
- Updating an input scheme with a grammar model could show an error saying the model failed to load.
- The candidate bar flickered during fast typing.
- Some text stayed in Simplified Chinese in the Traditional Chinese and Japanese interfaces.
- The keyboard covered search results in Quick Content.
- Installed input schemes still showed Download.
- Without Full Access, Copy in the script panel reported success without copying.
- Without Full Access, a height set on the keyboard was not saved.
- A very large background image made the keyboard use too much memory.
- With a dark or light custom appearance, candidates and toolbar icons could be hard to read.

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
