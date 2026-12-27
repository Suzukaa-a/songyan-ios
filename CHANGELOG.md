# 更新日志 · Changelog

## 未发布

### 新增

- 用松烟粤拼校对听写时，点按汉字可以按粤语读音选词。
- 「输入选项」新增「上屏后提示撤销」（默认关闭）：开启后中文词句上屏时候选栏会短暂显示「撤销」按钮，轻点即可撤回刚才上屏的内容并恢复原拼音重新选词（密码框不显示）。
- 「输入选项」新增「上滑删除键清空输入」（默认关闭）：打字时在删除键上向上滑即可清空尚未上屏的内容。
- 「键盘外观」新增「粘贴外观 JSON」导入和「复制 JSON」导出，可以直接粘贴分享的外观文本。
- 9 键、14 键与 18 键支持中英混输。
- 「词库」页新增「松烟拼音热词库」，支持手动更新、停用以及默认关闭的后台自动同步。
- 使用松烟拼音时，「输入选项」新增专属「滑行输入」（默认关闭）：在 26 键（含九键切出的英文页）上连滑字母即可输入全拼、双拼（小鹤 / 自然码 / 微软）或英文，支持智能连续组词、自动补空格、备选替换与轻点退格整词撤销；与「横滑移动光标」互斥，空格拖动移动光标保持可用。
- 「松烟拼音设置」中新增「粤语词库」开关（默认关闭），开启后用拼音或双拼可直接输入常见粤语字词。
- 发布包现已内置「松烟拼音」（全拼与小鹤、自然码、微软双拼），首次打开自动准备并默认启用；引导页同步更新，且正在使用松烟拼音时，首页「键盘」分区新增「松烟拼音设置」直达入口，并隐藏调试用的内置方案。
- 「松烟拼音设置」支持调整「关闭 / 轻量 / 均衡」智能模型档位与独立的「上屏联想预测」开关（优先使用本地已有模型，缺失时先提示大小再下载，同时隐藏通用的语法与语言模型入口避免混淆），以及简繁输出、中英混输、表情与颜文字、标点及日期时间快捷输入，且与手写自定义配置互不覆盖。
- 「语法模型」新增支持 `.sygr` 格式导入与切换，与 `.gram` 自动互斥。
- 设置中新增「语言模型（.sylm）」：支持导入、切换与删除端侧语言模型，并可单独关闭「上屏联想预测」仅保留打字时的候选重排。
- 「键盘布局」里可以自己决定 14 键、18 键和 9 键哪几个编码合用一个键：在按键「轻点后」的「编码」里填写，标题只管显示；导入的布局也一样。编码只能是英文字母、数字或半角符号；不合规的编码和重复的编码会标出来，改好之前不能保存；比原来少了的编码会提示，「我的键盘」也会写明输入方案缺哪个键。

### 改进

- 用九键打长句时，智能模型会根据整句区分按键相同的词。
- 用九键打长句时，中间漏按一个键，也更容易选到想打的整句。
- 用 26 键全拼或双拼打长句时，智能模型更少把句中的词拆错。
- 用九键接着前文打长句时，候选词更新更快。
- 连打长句时，智能模型更少把打对的拼音当成错键。
- 连着输入一句话时，智能模型更容易分清「缺人」和「确认」这样的同音词。
- 用九键输入长句时，更容易选到「拿去干洗」这样的句尾短语。
- 开启智能模型后，打全「智能戒指」「耳夹式耳机」等词的读音，整词更容易排在首位。
- 14 键或 18 键打「不知道」等词时，最后一个字只打声母也能优先选到整词。
- 用 26 键打简拼，句首更容易选到「电视剧」等常用词。
- 九键输入时，多次选过的词会优先显示。锁定读音后，候选会跟着读音变化。
- 九键输入完整拼音时，「巧合」等词更容易排在前面。
- 用 14 键或 18 键打长句时，候选词更新更快。
- 用 26 键打简拼时，含 zh、ch、sh 的长词也能整词选中。
- 开启智能模型后，打简拼更容易选到「验证码」等常用词，搭配语法模型还能用简拼输入长句。
- 九键输入英文名称后接着打拼音，更容易选到完整的中英文句子。
- 使用语法模型时，刚打开键盘输入第一句话更流畅。
- 九键输入中英文时，更容易找到与其他英文单词同码的缩写和名称。
- 全拼输入长词时，最后一个音节更容易识别完整。
- 用松烟拼音时，常选的同音词会排得更靠前。
- 合并键输入中英文时出词更快，选中错键纠正的整词后不再留下多余字母。
- 更新松烟拼音词库后，14 键、18 键和九键双拼都能连着输入中文和英文。
- 开启智能模型和错键纠正后，拼混平翘舌或前后鼻音时，候选栏会推荐读音相近的词。
- 用九键、全拼或双拼输入时，导入词库里的生僻词更容易排到前面。
- 开启智能模型后，双拼漏按一个键或九键按到相邻键时，更容易找到想打的词。
- 分段选词后，后面的字也会根据刚选的词排序，漏按键时能继续纠错。
- 用简拼选过的词，改用全拼也能优先找到。
- 用 14 键或 18 键打拼音时，按错相邻键、漏按或颠倒顺序也能找到更多候选词。
- 用 14 键或 18 键打双拼时，两个字母按反了，候选栏会保留原词，也会列出纠正后的词。
- 九键输入多音节词时，更容易找到「扫一扫」这类词。
- 用全拼输入长句时，首选词更准确，九键候选刷新更快。
- 开启智能模型后，退格再输入相同的拼音，候选词出现得更快。
- 松烟拼音连续输入时，候选出现得更快。搭配新版词库和智能模型，全拼、双拼和九键更容易找回按错的词。
- 开启智能模型后，键盘显示候选词和联想时占用的内存更少。
- 松烟拼音搭配新版词库和智能模型后，输错、漏输或多输一个键时，更容易找到想打的词。
- 上屏后继续打字时，键盘会停下还没算完的联想，先响应按键。
- 松烟拼音启用更快的两段式输入与候选中英混输，优化 9 键左侧读音排序、词句补全与锁定退格体验，并支持不中断输入实时切换简繁与表情候选。
- 「松烟拼音设置」新增「模型管理」分区，显示已下载模型占用空间，支持一键「清除已下载模型」（保留手动导入的模型）与直达「手动管理模型」；切换或关闭智能模型档位时会自动清理不再使用的下载模型。
- 「键盘外观」新增应用内「编辑当前外观」与「编辑外观」页面，可直接调整浅色/深色配色、纯色/渐变/图片背景、按键圆角/描边/阴影、内缩间距与字号字重并实时预览；同时移除「在网页上编辑外观」入口，保留外观文件与剪贴板 JSON 导入导出。
- 滑行输入末尾冲出字母区（如划到换行、空格或屏幕边缘抬手）时不再丢失整笔输入或被末尾轨迹拖偏，同时减少短划起步时误闪长词。
- 松烟拼音纠错新增全拼末位 `-ian`/`-ain` 换位（如 `jintain` →「今天」）与自然码、微软双拼支持，并按手指按下与轻滑落点记录按键偏移；英文模式拼错单词时，候选栏会补充相近拼写建议供轻点替换。
- 使用松烟拼音时，即使未开启语言模型，在 26 键打字误触相邻按键（如把「比如」`bi ru` 按成 `bi eu`）也能结合按键落点自动纠错，不影响正常拼写与中英混输。
- 9 键左侧常用标点改为四行无分割整卡样式（`，。？！`），分类符号页将「返回」移至空格右侧以便顺手返回。
- 单手模式支持在侧边空白区拖动实时调节宽度，按键与候选栏字号也会随键盘宽度同步缩放。
- 「输入选项」与键盘内拖动调节的键盘高度下限放宽至 60%。
- 「左滑删除键选择文字」支持随滑动速度与距离渐进加速，向右回拉仍按单字微调。
- 任意包含完整 26 个字母的自定义布局现均可正常显示双拼提示。
- 错键纠正现与语言模型整句重排衔接，改善 `t` 与 `y` 等邻键误触后的候选表现；退格后也会继续启用语言模型重排。
- 优化键盘冷启动弹出速度与锁屏/后台内存占用：提升首帧资源读取优先级、移除主线程脚本扫描与重复读盘，并延迟按需加载滑行词典、在锁屏或后台时主动回收临时缓存。
- 松烟拼音打字更快，长句时尤其明显；邻近按键打错时的纠正更准确，选中纠正后的词不再把打错的拼音记进用户词库。
- 滑行输入不再限制 26 键，14 键、18 键与自定义字母布局均可使用（9 键中文不支持，切出的 26 键英文页仍支持），支持边滑边出候选并放宽轨迹容差，改为单次提交减少快速连滑时的候选卡顿。
- 在键盘的「键盘设置」里点按「调整键盘高度」，现在可直接在键盘本体顶部上下拖动实时缩放高度。
- 滑行输入不再自动上屏，改为连续拼写并支持按退格键逐笔撤销。
- 「输入选项」的键盘高度改为 80%–125% 连续调节，支持实时拖动预览。
- 「页面库」可以直接编辑内置页面，并支持一键恢复默认。
- 英文模式输入单词后按回车或标点结束，以及中文模式下按回车上屏的英文词，现在也会本地记忆。
- 移除了「松烟拼音设置」中的模糊音开关。
- 英文模式下输入的完整单词以及中文模式下点选的英文词现在会本地记忆并在补全和滑行输入中优先出现，同时保持不记录密码框。
- 大幅提升端侧语言模型在 CPU 上的多线程与向量推理速度，且不增加额外内存占用。
- 优化「输入选项」与安装体验：iPhone 上将宽屏与拆分设置收拢至「大屏与拆分」子页、关闭单手模式时隐藏宽度滑块、在「双拼提示」行显示当前状态；网址输入框空格旁提供常用「.」和「/」；安装松烟拼音时默认仅勾选全拼 26 键并折叠双拼选项。
- 优化快速连打与长按退格时的端侧语言模型响应速度，调优松烟拼音中英混输默认权重，日常英文词与缩写在中文输入时更容易排在前面。
- 改进语言模型（`.sylm`）的整句纠错与推理效率：新增复用缓存的局部微创补全与零误伤破音节/多键/换位/漏键修复，轻量与均衡档均可受益；同时优化上屏上下文缓存复用与前缀候选重排范围，进一步降低打字与上屏延迟。
- 彻底移除「错键纠正」开关并自动清理旧配置，避免邻键纠错抢占准确输入的首选候选并降低打字延迟；同时移除「输入选项」中通用模糊音与旧版 `predict.db` 联想入口，正在使用松烟拼音时也不再重复显示简繁等方案开关。
- 长按语言切换键弹出键盘菜单后，松手不再立刻关闭：添加了 5 个以上键盘时可自由上下滑动浏览并点按切换，点按空白处关闭，同时保留按住直接滑动选择的快捷手势。
- 优化键盘切换输入方案与多次重新载入时的内存回收，减少长时间使用后的内存上涨。
- 全面优化默认键盘视觉观感：采用 iOS 连续圆角键帽与细腻底部阴影、精调浅深色键帽与强调色对比并移除深色模式功能键灰色边框、放宽键帽角标与「中/英」留白，并统一优化工具栏图标质感。
- 重构「我的键盘」与「添加键盘」交互：主列表仅展示已添加键盘，轻点即可立即切换、左滑直接移除、右侧按钮直达「页面搭配」；点击「添加键盘」弹出按输入方式分组的多选面板，支持一次勾选多个布局并原子添加，不再出现草稿与保存混淆。
- 改进语法模型（`.sygr`）的整句打分与语言模型（`.sylm`）的推理速度与候选重排，「均衡」档位改用同步置信度门控生成，候选显示后不再突然跳变。
- 键盘长按语言切换键的弹出菜单现在只显示键盘列表与「更多工具」，全角、简繁等选项统一收拢在工具面板中。
- 「松烟拼音设置」顶栏新增「保存」按钮，并优化「上屏联想预测」开关为即时生效，不再触发耗时的整包重新部署。

### 修复

- 在隐私输入框里使用松烟拼音时，候选栏不再显示个人词库里的词。
- 用 18 键打「你好」时，漏按 a 也能一次选中整词，末尾不再多留一个键。
- 选过「今天」后，再用简拼打「今天天气真不错」也能选到整句。
- 九键选好多个读音后，分段选字会保留后面的读音。
- 忘记一个词后，再选一次不会恢复以前的选词偏好。
- 修复九键中英混输时，部分读音看得见却选不到的问题。
- 修复分段选词后，整句话有时会记在第一个字的读音下的问题。
- 修复九键选用双拼时按全拼匹配、找不到目标词的问题。
- 修复部分模糊音拼不出整词、九键选定读音后找不到下一音节的问题。
- 修复松烟拼音调整候选顺序时，点选或按空格偶尔会选错词的问题。
- 修复松烟拼音输入大写英文后首选跳成中文的问题。
- 修复松烟拼音九键输入时，英文候选有时会挡住拼音选项或让输入栏显示数字的问题。
- 修复松烟拼音部分前后鼻音设置不生效的问题。
- 修复中英混输时，智能模型有时会把已经输入的英文缩写改成汉字的问题。
- 修复万象拼音不能使用 9 键的问题；带声调词库在 9 键左栏与 14 键、18 键的读音栏里，同一拼音只列一次，点按后包含所有声调的字词。
- 修复安装或更新带语法模型的输入方案后，提示「语法模型没能加载」、要重新打开 App 才能用的问题。
- 修复快速连续打字时候选栏频繁闪动的问题，并提升中英混输（含常见英文缩写与轻微拼错）及 26 键、9 键错键纠错的准确度。
- 修复在「语言模型」中手动选用已导入的模型后，键盘未及时切到新模型并启用完整重排的问题。
- 修复 9 键键盘「符」键上角标 `0` 只能长按输入、上下滑动手势不响应的问题。
- 修复「粘贴外观 JSON」粘贴后「导入」按钮保持不可用及导入内置外观 JSON 报错的问题，并支持自动识别带代码块包裹的 JSON；同时修复「快捷内容」搜索结果被键盘遮挡、键盘低高度下角标与双拼提示拥挤以及小鹤双拼 `l` 键 `iang/uang` 被省略截断的问题。
- 修复 9 键选定拼音或连打时偶发吞候选、少字的问题。
- 修复滑行输入在快速连续输入时偶尔丢掉后一段滑行、英文滑行后接着点字母会和上一个词连在一起，以及滑行认错的英文词被记住的问题；全拼滑行现在也能用 lue、nue 拼法，首次滑行不再卡顿。
- 修复键盘关闭后英文记忆丢失最近学到的词，以及记住的词较多后不再保存的问题。
- 修复更新 App 或重新安装松烟拼音后热词库被换回内置版本、已关闭的热词库被重新打开，以及热词库更新失败后显示已更新的问题。
- 修复首次引导时短暂出现「未能自动完成准备」以及点按重试没有反应的问题。
- 修复首次引导第一步跳转系统「设置」返回后引导被打断并直接进入主界面的问题，并确保首次打开即可直接使用内置松烟拼音。
- 修复删除已上屏文字或移动光标后，重新输入相同读音时候选异常的问题。
- 修复中文输入完整英文单词时可能被误纠错为汉字，以及多音节错键无法修复的问题。
- 修复打字过程中输入框回调可能将未上屏拼音同步进语言模型或在隐藏上下文的应用中清空已记录上下文的问题，并在长文本连续输入时保持语言模型上下文缓存复用。
- 修复上屏联想预测在粤语等生僻字后可能出现乱码方块的问题，以及内置松烟拼音随 App 升级时未原地更新并保留设置的问题。
- 修复更新「松烟拼音」后，已保存的「松烟拼音设置」（智能模型档位、模糊音、简繁与标点等）和已下载的语法模型会被重置的问题。
- 修复 9 键输入时左侧读音栏出现双层深色阴影方框的问题，统一为圆角单卡配细腻分割线，并恢复 9 键按键字母 `ABC`–`WXYZ` 均匀一致的显示效果；同时优化按键触感预热与冷启动回退，减少首次与切回输入时的震动迟滞。
- 上屏后的联想预测候选第一位不再显示下划线（预测候选不能按空格确认，仅支持点按上屏）。
- 「松烟拼音设置」的智能模型档位选择器改用原生分段控件，修复拖动时反复振动与卡顿的问题。
- 调优松烟拼音中英混输默认权重（搭配内置松烟拼音 v1.0.1），输入英文单词不再被纠错中文挤到后面，纯英文模式联想更全更准。
- 「添加输入方案」的推荐列表中，已安装的方案（如松烟拼音）现在会正确显示「已安装」，不再继续显示「下载」。
- 词表位于子目录（如松烟拼音的 `dicts/`）的输入方案现在会正确识别为中文输入法，语言切换键显示「中/英」。

- 万象拼音等输入方案在「我的键盘」里重新有标准 26 键，不再只剩带数字和符号键的 26 键。
- 在闲鱼等应用里选候选或按空格上屏中文后，光标不再跳到输入框最前面，也不会残留拼音。

### New

- Tap a Chinese word while reviewing dictation in Songyan Jyutping to see alternatives with the same Cantonese reading.
- Added "Post-commit undo" in Input Options (off by default): when enabled, committing a multi-character Chinese composition briefly shows an "Undo" button in the candidate bar to revert the text and restore the original spelling (hidden in password fields).
- Added "Swipe up on Delete to clear input" in Input options (off by default): swipe up on Delete while composing to discard uncommitted input.
- Added "Paste appearance JSON" import and "Copy JSON" export in Keyboard appearance so shared appearance JSON can be imported directly from the clipboard.
- Added mixed English input support on 9-key, 14-key, and 18-key layouts.
- Added "Songyan Pinyin hotwords" in Dictionaries with manual updates, a disable toggle, and opt-in background auto-sync (off by default).
- Added Songyan Pinyin–exclusive "Glide typing" in Input options (off by default, shown while Songyan Pinyin is active): trace across letters on 26-key layouts (including the 26-key English page from 9-key) to type full pinyin, double pinyin (Xiaohe / Ziranma / Microsoft), or English with smart continuous composing, automatic spacing, alternate-word replacement, and single-tap Backspace word undo; mutually exclusive with "Slide to move cursor", while spacebar cursor drag stays available.
- Added a Cantonese lexicon toggle in Songyan Pinyin settings (off by default) so you can type everyday Cantonese words and phrases with full pinyin or double pinyin.
- Release builds now bundle Songyan Pinyin (Full Pinyin plus Xiaohe, Ziranma, and Microsoft Shuangpin) so it installs and activates automatically on first launch; onboarding is updated accordingly, a direct "Songyan Pinyin settings" row appears on the home screen under Keyboard while Songyan Pinyin is active, and the internal starter scheme is hidden.
- Added a dedicated Songyan Pinyin settings page (shown only for Songyan Pinyin) featuring an Off / Light / Balanced model slider and an independent Next-word prediction toggle (reusing existing local models, asking before downloading missing files, and hiding generic Grammar/Language model entries while Songyan Pinyin is active) alongside Simplified/Traditional output, mixed English, emoji & kaomoji, punctuation, and date/time shortcuts without touching hand-edited custom files.
- Grammar model now supports importing and switching `.sygr` files alongside `.gram` with automatic mutual exclusion.
- Added Language model (`.sylm`) in Settings to import, switch, and remove on-device language models, with an independent toggle to disable post-commit prediction while keeping live typing reranking.
- In Keyboard layouts you can choose which codes share a key on 14-, 18- and 9-key layouts: fill in Codes under a key's tap action, while its title only sets what it shows; imported layouts work the same way. Codes must be letters, digits or half-width marks; invalid or repeated codes are named and block saving until fixed, codes dropped from the original are pointed out, and My Keyboards says which keys an input scheme is missing.

### Improved

- On the 9-key layout, the smart model uses the whole sentence to tell apart words typed with the same keys.
- On the 9-key layout, it's easier to find the full sentence you meant to type after missing a key.
- The smart model makes fewer word-splitting mistakes in long sentences typed with 26-key Pinyin or Double Pinyin.
- On the 9-key layout, suggestions update faster when you continue a long sentence.
- The smart model is less likely to autocorrect valid Pinyin when you type a long sentence.
- The smart model uses the rest of the sentence to better distinguish homophones such as 缺人 and 确认.
- On the 9-key layout, long sentences are more likely to end with the intended phrase, such as 拿去干洗.
- With the smart model on, fully spelled terms such as 智能戒指 and 耳夹式耳机 are more likely to appear first.
- On the 14- and 18-key layouts, typing just the last initial of a phrase like 不知道 can bring the whole phrase to the top.
- Pinyin initials on the 26-key layout favor standalone words like 电视剧 at the start of a sentence.
- On the 9-key layout, words you pick often move to the front. Selecting a reading still takes priority.
- Fully spelled words such as 巧合 rank higher on the 9-key layout.
- Candidates update faster when typing long sentences on the 14- and 18-key layouts.
- On the 26-key layout, long Pinyin abbreviations with zh, ch or sh can now bring up the whole word.
- With the smart model on, initials bring up common terms such as 验证码 more reliably. A grammar model also helps with longer phrases.
- On the 9-key layout, typing Pinyin after an English name is more likely to bring up the complete phrase.
- Typing the first sentence is smoother when a grammar model is enabled.
- On the 9-key layout, names and abbreviations that share a key sequence with another English word are easier to find.
- Full Pinyin now recognizes the last syllable of long words more reliably.
- Songyan Pinyin gives higher priority to homophones you choose repeatedly.
- Mixed Chinese and English suggestions appear faster on compact layouts. Selecting a corrected word now clears the whole spelling.
- Update the Songyan Pinyin dictionary to type Chinese and English together on 14-key and 18-key layouts and on the 9-key Double Pinyin layout.
- With the smart model and typo correction on, the keyboard suggests similar readings when you mix up sounds like z and zh or in and ing.
- Uncommon words from imported dictionaries rank higher on the 9-key keyboard and in full and double pinyin.
- With the smart model on, words are easier to find after a missed key in double pinyin or a tap on an adjacent key on the 9-key keyboard.
- When you select part of a phrase, the keyboard uses it to rank the next words and still corrects missed keys.
- Words you select with pinyin initials also rank higher when you type the full spelling.
- Pinyin on the 14-key and 18-key layouts finds more matches after a neighboring key tap, a missed key, or a pair of swapped keys.
- On the 14-key and 18-key layouts, Double Pinyin suggests corrections for reversed letters while keeping the original matches.
- The 9-key layout finds more words with several syllables, including 扫一扫.
- Full Pinyin picks better matches for long sentences, and suggestions refresh faster on the 9-key keyboard.
- With the smart model on, suggestions appear faster when you backspace and retype the same Pinyin.
- Songyan Pinyin shows candidates faster as you type. With the updated dictionary and a language model, it also recovers more typos in full Pinyin, double Pinyin and nine-key input.
- The keyboard uses less memory for candidates and predictions when a smart model is on.
- With the updated dictionary and a smart model, Songyan Pinyin finds more words after a missed, extra, or mistyped key.
- Typing again after a commit interrupts pending predictions so the keyboard can handle the next key sooner.
- Enabled faster two-stage typing and inline mixed-English input for Songyan Pinyin, with cleaner 9-key reading order, phrase completion, lock-aware Backspace, and live Simplified/Traditional and emoji switching without clearing active input.
- Added a "Model management" section in Songyan Pinyin settings showing downloaded model storage with one-tap "Clear downloaded models" (preserving manually imported models) and a direct "Manage models manually" entry; switching or turning off model tiers now automatically reclaims unused downloaded models.
- Added an in-app "Edit appearance" screen in Keyboard appearance with live native keyboard preview for light/dark colors, solid/gradient/photo backgrounds, key corner radius/border/shadow, insets, and text size/weight, replacing the "Edit appearance on the web" link while keeping JSON file and clipboard import/export.
- Glide typing no longer drops or skews the stroke when your finger overshoots past the letter keys onto Return, Space, or the screen edge, and short initial drags are less likely to flash unrelated long words.
- Expanded Songyan Pinyin typo correction with trailing `-ian`/`-ain` transposition repair (such as `jintain` → "今天"), Ziranma and Microsoft Shuangpin support, and touch-down / slide-recovery key-offset tracking; in English mode, mistyped words now surface close spelling suggestions to tap and replace.
- With Songyan Pinyin, neighboring-key typos on 26-key layouts (such as typing `bi eu` for `bi ru`) are now corrected using touch position even when the language model is off, without affecting normal spelling or mixed English input.
- Styled the 9-key left quick-punctuation column as a unified 4-row card (`，。？！`) and moved Return to the right of Space on the categorized symbol page for one-thumb reach.
- One-handed mode now supports dragging the side gutter handle to resize keyboard width live, and scales key and candidate font sizes down proportionally with the narrower width.
- Lowered the minimum keyboard height to 60% in both Input options and live on-keyboard height resizing.
- Added progressive speed- and distance-based acceleration to "Swipe left on Delete to select", while keeping single-character precision when sliding back right.
- Shuangpin hints now display on any custom layout covering all 26 letters.
- Unified broken-keystroke typo repair with language-model sentence scoring (including `t`/`y` slips) and kept language-model reranking active after Backspace.
- Faster keyboard cold-start popup and lower suspended memory on lock/background: elevated first-frame resource reads, moved script loading off the main thread, eliminated duplicate startup reads, deferred glide lexicons until actual glide strokes, and trimmed transient caches on background/lock.
- Typing with Songyan Pinyin is faster, especially in long sentences; corrections for neighboring-key typos are more accurate, and picking a corrected word no longer saves the mistyped spelling to your user dictionary.
- Glide typing is no longer limited to 26-key layouts (now works on 14-, 18-key, custom letter layouts, and the 26-key English page of 9-key; 9-key Chinese stays tap-only), shows live candidates while sliding with more forgiving path tolerance, and feeds strokes atomically to avoid candidate stutter with the on-device language model.
- Tapping "Adjust keyboard height" in Keyboard Settings now lets you drag directly on the real keyboard to resize it live in place.
- Glide typing no longer auto-commits; consecutive strokes stay in composition and Backspace undoes one stroke at a time.
- Replaced the 3 fixed keyboard height presets in Input options with a continuous 80%–125% control and a live draggable preview.
- Built-in pages in Page Library can now be edited directly with one-tap Restore Defaults.
- Completed English words ended by Enter or punctuation, as well as English words committed with Enter in Chinese mode, are now remembered locally.
- Removed the fuzzy pinyin options from Songyan Pinyin settings.
- Completed words typed in English mode and English candidates explicitly selected in Chinese mode are now remembered locally and prioritized in completions and glide typing, while password fields never learn.
- Significantly accelerated on-device language model CPU inference through multi-threading and vector optimizations without increasing memory usage.
- Refined Input options and scheme setup: grouped wide-screen and split settings under a dedicated "Large screens & split" sub-page on iPhone, hid one-hand width while off, surfaced current status on "Shuangpin hints", placed "." and "/" beside Space in URL fields, and pre-selected only primary 26-key pinyin when installing Songyan Pinyin.
- Improved on-device language model responsiveness during fast typing and held Backspace, and tuned Songyan Pinyin's mixed-English default weight so everyday English words and abbreviations rank higher during Chinese input.
- Upgraded on-device language model (`.sylm`) accuracy and typing speed across both Light and Balanced tiers with KV-cached surgical span patching, zero-hijack broken-keystroke typo repair (broken syllables, double-taps, transpositions, and omissions), faster commit-time KV-cache reuse, and leaner per-keystroke candidate reranking.
- Retired the Typo correction toggle and automatically turned off any previously enabled typo correction so adjacent-key substitution no longer hijacks accurate candidates or slows down typing; also removed generic Fuzzy pinyin and legacy `predict.db` prediction entries from Input options and hid duplicate schema switches while Songyan Pinyin is active.
- Long-pressing the language switch key now keeps the keyboard menu open on stationary release so you can smoothly scroll and tap any keyboard when 5 or more keyboards are added (or tap outside to dismiss), while preserving one-stroke hold-and-slide selection.
- Improved native memory reclamation across keyboard reloads and appearances to curb memory footprint growth during extended use.
- Refined default iOS keyboard aesthetics with continuous squircle keycaps, subtle tactile shadows, balanced light/dark palettes (removing harsh dark-mode control-key outlines), cleaner corner-hint and language-key spacing, and polished toolbar icons.
- Streamlined My Keyboards and Add Keyboard UX: My Keyboards now shows a clean flat list of added keyboards (tap to switch immediately, swipe to remove, trailing button for Page composition) paired with a dedicated multi-select Add Keyboard sheet grouped by input method, eliminating draft/save confusion.
- Improved sentence scoring for grammar models (`.sygr`) and on-device inference speed and reranking for language models (`.sylm`); Balanced mode uses synchronous confidence-gated generation so top candidates never jump after appearing.
- Long-pressing the language switch key on the keyboard now shows only keyboards and "More tools"; schema toggles such as full-width and script conversion stay in the tools panel.
- Added a top-bar Save button to Songyan Pinyin settings and made the Next-word prediction toggle take effect immediately without a full schema redeploy.

### Fixed

- Songyan Pinyin no longer shows learned words in private text fields.
- On the 18-key layout, choosing 你好 after missing the a in nihao no longer leaves an extra key.
- Picking a word such as 今天 no longer hides longer phrases that start with it when you type their initials.
- On the 9-key keyboard, choosing part of a phrase keeps the readings you picked for the rest.
- Picking a forgotten word once no longer restores its old ranking.
- Fixed an issue where some displayed readings could not be selected when mixing Chinese and English on the 9-key keyboard.
- Fixed an issue where selecting a phrase in parts could teach the keyboard to suggest the whole phrase for its first syllable.
- Fixed the 9-key keyboard interpreting Double Pinyin as Full Pinyin and missing the intended words.
- Fixed missing words with fuzzy Pinyin and missing syllables after choosing a reading on the 9-key keyboard.
- Fixed Songyan Pinyin sometimes inserting the wrong word when tapping a candidate or pressing Space as the list changed.
- Fixed capitalized English words switching to Chinese in Songyan Pinyin.
- Fixed English candidates sometimes hiding pinyin choices or leaving digits in the composing text on the Songyan Pinyin 9-key layout.
- Fixed some nasal-final fuzzy pinyin settings being ignored in Songyan Pinyin.
- Fixed the smart model sometimes replacing English abbreviations with Chinese characters in mixed-language input.
- Fixed Rime Wanxiang not working on the 9-key keyboard. With dictionaries that include tones, the 9-key left column and the 14-key and 18-key reading row now list each pinyin once, covering the words of every tone.
- Fixed input schemes with a grammar model reporting that the model couldn't be loaded after an install or update until the app was reopened.
- Fixed the candidate bar flickering during fast continuous typing, and improved mixed-English input (including common abbreviations and minor typos) alongside 26-key and 9-key typo correction accuracy.
- Fixed manually selecting an imported model in Language model not immediately activating the model and full candidate reranking in the keyboard.
- Fixed the 9-key symbol key's corner `0` only responding to long-press and ignoring vertical flick gestures.
- Fixed the Import button staying disabled after pasting in "Paste appearance JSON" and importing built-in appearance JSON failing (with automatic unwrapping of fenced JSON snippets); also fixed Quick content search results being squeezed by the mini keypad, cramped keycap labels and hints at 60% height, and `iang/uang` truncating on the Xiaohe `l` key.
- Fixed 9-key layouts occasionally swallowing candidates or dropping characters after selecting a syllable or during continuous typing.
- Fixed glide typing occasionally dropping the next glide during fast input, a letter tapped after an English glide joining the previous word, and misrecognized glided English words being remembered; Full Pinyin glides now accept lue and nue, and the first glide no longer stalls.
- Fixed English memory losing recently learned words after the keyboard closes and no longer saving once it holds many words.
- Fixed hotwords reverting to the built-in version or turning back on after an app update or reinstalling Songyan Pinyin, and showing as updated after a failed update.
- Fixed onboarding briefly showing that setup could not finish, and the retry button doing nothing.
- Fixed first-run onboarding being interrupted and jumping straight to the home screen after returning from iOS Settings on iOS 18, and ensured bundled Songyan Pinyin is ready to use on first launch.
- Fixed unexpected candidates when retyping the same spelling right after deleting committed text or moving the cursor.
- Fixed exact English words occasionally being miscorrected into Chinese during mixed input, and fixed multi-syllable typo repair misses.
- Fixed host text callbacks overwriting language model context with uncommitted inline spelling or wiping tracked context in apps that hide text before the cursor, and preserved context cache reuse during continuous long-text typing.
- Fixed post-commit next-word predictions occasionally showing garbled replacement glyphs after uncommon or Cantonese characters, and fixed bundled Songyan Pinyin failing to update in place while preserving settings on app upgrade.
- Fixed saved Songyan Pinyin settings (model tier, fuzzy pinyin, script mode, punctuation, etc.) and downloaded grammar models being reset when updating Songyan Pinyin.
- Fixed muddy double-layered shadow boxes in the 9-key left reading rail by rendering it as a unified card with crisp hairline dividers, restored uniform `ABC`–`WXYZ` key labels on 9-key, and pre-warmed key haptics with instant fallback to reduce cold-start haptic lag.
- Removed the primary-candidate underline from the first post-commit prediction candidate, since predictions are tap-only and cannot be confirmed with Space.
- Replaced the model tier slider in Songyan Pinyin settings with a native segmented picker to fix repeated haptics and stutter when switching tiers.
- Tuned Songyan Pinyin's mixed-English default weight alongside bundled Songyan Pinyin v1.0.1 so English words surface accurately in mixed input and ABC English mode.
- Recommended schemes in Add input scheme now display "Installed" instead of "Download" when already installed.
- Input schemes whose dictionaries live in subdirectories (such as Songyan Pinyin's `dicts/`) are now properly detected as Chinese input methods.

- My Keyboards again offers the standard 26-key layout for input schemes such as 万象拼音, not only a 26-key layout with extra digit and symbol keys.
- In apps such as Xianyu, committing Chinese with a candidate or Space no longer moves the cursor to the start of the field or leaves the spelling behind.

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
