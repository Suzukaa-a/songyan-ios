// Original Songyan implementation; GPL-3.0-only (see repository LICENSE).
// Exhaustive host test suite and latency benchmark for unified songyan_ime
// across 26-key Full Pinyin, 6 Double Pinyin layouts, 9-key T9, Jyutping,
// native One-Breath CSW, QWERTY typo repair, and fail-closed schema routing.
#include <algorithm>
#include <cassert>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <iostream>
#include <memory>
#include <string>
#include <string_view>
#include <vector>

#include "songyan_ime_bridge.h"
#include "songyan_ime_engine.h"
#include "songyan_ime_lattice.h"
#include "songyan_ime_lexicon.h"
#include "songyan_ime_syllables.h"

namespace {

using namespace songyan::ime;

int FindCand(const ImeSnapshot& snap, std::string_view text) {
  for (size_t i = 0; i < snap.candidates.size(); ++i) {
    if (snap.candidates[i].text == text) return static_cast<int>(i);
  }
  return -1;
}

bool HasRailSpelling(const ImeSnapshot& snap, std::string_view spelling) {
  for (const auto& opt : snap.rail_options) {
    if (opt.spelling == spelling) return true;
  }
  return false;
}

std::shared_ptr<InMemoryImeLexicon> BuildRichLexicon() {
  auto lex = std::make_shared<InMemoryImeLexicon>();
  const InputMode cmn = InputMode::kPinyin26;
  const InputMode yue = InputMode::kJyutping;

  // --- Regression #0 (436943642: hen zheng chang / hen zheng a) ---
  lex->AddWord(cmn, {"gen"}, "跟", -0.85f);
  lex->AddWord(cmn, {"hen"}, "很", -0.95f);
  lex->AddWord(cmn, {"fen"}, "分", -1.20f);
  lex->AddWord(cmn, {"zheng"}, "正", -1.10f);
  lex->AddWord(cmn, {"zheng"}, "整", -1.35f);
  lex->AddWord(cmn, {"a"}, "啊", -1.15f);
  lex->AddWord(cmn, {"a"}, "阿", -1.80f);
  lex->AddWord(cmn, {"chang"}, "常", -1.50f);
  lex->AddWord(cmn, {"bu"}, "不", -0.60f);
  lex->AddWord(cmn, {"chu"}, "出", -1.40f);
  lex->AddWord(cmn, {"hen", "zheng"}, "很正", -2.20f);
  lex->AddWord(cmn, {"zheng", "chang"}, "正常", -0.90f);
  lex->AddWord(cmn, {"hen", "zheng", "chang"}, "很正常", -0.80f);
  lex->AddWord(cmn, {"gen", "zheng"}, "更正", -1.10f);

  // --- T9 high-collision words & sentences ---
  lex->AddWord(cmn, {"ji", "ang", "tu"}, "鸡昂兔", -5.2f);
  lex->AddWord(cmn, {"jiang", "tu"}, "疆土", -2.2f);
  lex->AddWord(cmn, {"jiang", "tu"}, "江图", -2.8f);
  lex->AddWord(cmn, {"si", "hang"}, "四行", -2.5f);
  lex->AddWord(cmn, {"si", "hang"}, "思行", -2.9f);
  lex->AddWord(cmn, {"shi", "hang"}, "施行", -2.1f);
  lex->AddWord(cmn, {"shi", "gang"}, "石岗", -2.6f);
  lex->AddWord(cmn, {"zhong", "guo"}, "中国", -1.1f);
  lex->AddWord(cmn, {"zhong", "guo", "ren"}, "中国人", -1.2f);
  lex->AddWord(cmn, {"zhong", "guo", "shi"}, "中国是", -1.5f);
  lex->AddWord(cmn, {"si"}, "思", -1.5f);
  lex->AddWord(cmn, {"si"}, "四", -1.2f);
  lex->AddWord(cmn, {"hang"}, "行", -1.4f);
  lex->AddWord(cmn, {"ji"}, "机", -1.3f);
  lex->AddWord(cmn, {"ji"}, "及", -1.6f);
  lex->AddWord(cmn, {"li"}, "力", -1.2f);
  lex->AddWord(cmn, {"li"}, "里", -1.1f);
  lex->AddWord(cmn, {"shi"}, "是", -0.5f);
  lex->AddWord(cmn, {"shi"}, "时", -1.1f);
  lex->AddWord(cmn, {"zhong"}, "中", -0.9f);
  lex->AddWord(cmn, {"guo"}, "国", -1.0f);

  // --- General Mandarin vocabulary (26-key, Double Pinyin, Fuzzy, Typo, CSW) ---
  lex->AddWord(cmn, {"ni"}, "你", -0.7f);
  lex->AddWord(cmn, {"hao"}, "好", -0.8f);
  lex->AddWord(cmn, {"ni", "hao"}, "你好", -0.7f);
  lex->AddWord(cmn, {"jin", "tian"}, "今天", -0.8f);
  lex->AddWord(cmn, {"tian", "qi"}, "天气", -1.1f);
  lex->AddWord(cmn, {"bu", "cuo"}, "不错", -1.1f);
  lex->AddWord(cmn, {"wo"}, "我", -0.6f);
  lex->AddWord(cmn, {"yong"}, "用", -1.0f);
  lex->AddWord(cmn, {"wo", "yong"}, "我用", -1.2f);
  lex->AddWord(cmn, {"kan"}, "看", -1.0f);
  lex->AddWord(cmn, {"zhe", "ge"}, "这个", -0.8f);
  lex->AddWord(cmn, {"zen", "me"}, "怎么", -0.9f);
  lex->AddWord(cmn, {"xiu"}, "修", -1.3f);
  lex->AddWord(cmn, {"kai", "ge"}, "开个", -1.2f);
  lex->AddWord(cmn, {"kai"}, "开", -1.1f);
  lex->AddWord(cmn, {"ge"}, "个", -0.8f);
  lex->AddWord(cmn, {"ban", "gong", "shi"}, "办公室", -1.0f);
  lex->AddWord(cmn, {"ban"}, "办", -1.4f);
  lex->AddWord(cmn, {"gong"}, "公", -1.2f);
  lex->AddWord(cmn, {"song", "yan"}, "送烟", -2.0f);
  lex->AddWord(cmn, {"song", "yan"}, "松烟", -3.4f);
  lex->AddWord(cmn, {"huo", "guo"}, "火锅", -1.8f);
  lex->AddWord(cmn, {"huo", "guo"}, "货过", -1.7f);  // Intentionally higher static weight for LM test.
  lex->AddWord(cmn, {"ming", "tian"}, "明天", -0.9f);
  lex->AddWord(cmn, {"ping", "guo"}, "苹果", -1.2f);
  lex->AddWord(cmn, {"bei", "jing"}, "北京", -1.0f);
  lex->AddWord(cmn, {"shang", "hai"}, "上海", -1.0f);
  lex->AddWord(cmn, {"shen", "zhen"}, "深圳", -1.2f);
  lex->AddWord(cmn, {"ren", "gong", "zhi", "neng"}, "人工智能", -1.1f);
  lex->AddWord(cmn, {"shu", "ru", "fa"}, "输入法", -1.0f);
  lex->AddWord(cmn, {"wei", "xin"}, "微信", -1.0f);
  lex->AddWord(cmn, {"xi", "huan"}, "喜欢", -1.1f);

  // Fuzzy test targets (including plain -an/-ang vs -ian/-iang isolation).
  lex->AddWord(cmn, {"zhi", "dao"}, "知道", -1.1f);
  lex->AddWord(cmn, {"zhan", "zheng"}, "战争", -1.4f);
  lex->AddWord(cmn, {"zhang", "zheng"}, "张正", -2.5f);
  lex->AddWord(cmn, {"nan", "fang"}, "南方", -1.3f);
  lex->AddWord(cmn, {"lan", "fang"}, "蓝方", -2.6f);
  lex->AddWord(cmn, {"lian", "xi"}, "联系", -1.2f);
  lex->AddWord(cmn, {"liang", "xi"}, "亮喜", -2.8f);
  lex->AddWord(cmn, {"nan", "jing"}, "南京", -1.1f);
  lex->AddWord(cmn, {"fang", "an"}, "方案", -1.2f);

  // Double Pinyin test targets across all 6 layouts (including mspy `ing` = `;`).
  lex->AddWord(cmn, {"shuang", "pin"}, "双拼", -1.0f);
  lex->AddWord(cmn, {"ying", "wen"}, "英文", -1.2f);
  lex->AddWord(cmn, {"jing", "cheng"}, "京城", -1.5f);
  lex->AddWord(cmn, {"lv", "se"}, "绿色", -1.3f);
  lex->AddWord(cmn, {"nve", "dai"}, "虐待", -1.8f);

  // 260 homophones under `ji` (54) for unbounded lazy pagination past #32 and #192.
  for (int i = 0; i < 260; ++i) {
    lex->AddWord(cmn, {"ji"}, "字" + std::to_string(i), -3.0f - 0.01f * static_cast<float>(i));
  }

  // --- Cantonese Jyutping vocabulary ---
  lex->AddWord(yue, {"hoeng", "gong"}, "香港", -0.8f);
  lex->AddWord(yue, {"m", "goi"}, "唔該", -0.9f);
  lex->AddWord(yue, {"ngo", "dei"}, "我哋", -0.8f);
  lex->AddWord(yue, {"ngo"}, "我", -0.7f);
  lex->AddWord(yue, {"jung"}, "用", -1.0f);
  lex->AddWord(yue, {"tai"}, "睇", -1.0f);
  lex->AddWord(yue, {"nei"}, "你", -0.7f);
  lex->AddWord(yue, {"sik"}, "食", -1.0f);
  lex->AddWord(yue, {"zo"}, "咗", -0.9f);
  lex->AddWord(yue, {"faan"}, "飯", -1.1f);
  lex->AddWord(yue, {"mei"}, "未", -1.1f);
  lex->AddWord(yue, {"nei", "sik", "zo", "faan", "mei"}, "你食咗飯未", -0.7f);
  lex->AddWord(yue, {"gwok", "gaa"}, "國家", -1.1f);
  lex->AddWord(yue, {"jyut", "jyu"}, "粵語", -0.9f);
  lex->AddWord(yue, {"jyu"}, "語", -1.2f);
  lex->AddWord(yue, {"gwok"}, "國", -1.1f);
  lex->AddWord(yue, {"keoi"}, "佢", -0.8f);
  lex->AddWord(yue, {"hai"}, "係", -0.8f);
  lex->AddWord(yue, {"jam", "caa"}, "飲茶", -1.0f);

  // --- English & CSW vocabulary ---
  lex->AddEnglishWord("GitHub", -1.4f);
  lex->AddEnglishWord("Docker", -1.5f);
  lex->AddEnglishWord("meeting", -1.6f);
  lex->AddEnglishWord("bug", -1.7f);
  lex->AddEnglishWord("latte", -2.0f);
  lex->AddEnglishWord("API", -1.6f);
  lex->AddEnglishWord("ban", -4.8f);  // Low-freq English colliding with Chinese `ban` (anti-hijack test).

  // Bigrams.
  lex->AddBigram("今天", "天气", 1.2f);
  lex->AddBigram("天气", "不错", 1.2f);
  lex->AddBigram("我用", "GitHub", 0.9f);
  lex->AddBigram("开个", "meeting", 1.1f);

  return lex;
}

class MockLMScorer final : public IImeScorer {
 public:
  mutable uint8_t last_allowed_packs = 0;
  mutable std::string last_context;
  bool spelling_rescore = false;
  bool SupportsSpellingRescore() const override { return spelling_rescore; }

  void ScoreCandidates(std::string_view context_left,
                       uint8_t allowed_packs,
                       const std::vector<std::string_view>& candidates,
                       std::vector<float>& out_scores,
                       const ImeGeneration&) const override {
    last_allowed_packs = allowed_packs;
    last_context = std::string(context_left);
    out_scores.assign(candidates.size(), 0.0f);
    for (size_t i = 0; i < candidates.size(); ++i) {
      if (candidates[i] == "象棋") out_scores[i] = -4.f;
      if ((allowed_packs & kPackCmn) != 0 &&
          context_left.find("今晚吃") != std::string_view::npos &&
          candidates[i] == "火锅") {
        out_scores[i] = 6.0f;
      }
      if ((allowed_packs & kPackYue) != 0 && candidates[i] == "你食咗飯未") {
        out_scores[i] = 5.0f;
      }
      // Enforce zero cross-language bleed: if yue pack is NOT allowed, never boost yue.
      if ((allowed_packs & kPackYue) == 0 && candidates[i] == "唔該") {
        out_scores[i] = -3.0f;
      }
    }
  }

  void PredictNext(std::string_view context_left,
                   uint8_t allowed_packs,
                   size_t max_results,
                   std::vector<std::pair<std::string, float>>& out,
                   const ImeGeneration&) const override {
    out.clear();
    if ((allowed_packs & kPackCmn) != 0 &&
        context_left.find("今天") != std::string_view::npos) {
      out.push_back({"天气", 2.0f});
      out.push_back({"晚上", 1.5f});
    }
    if (out.size() > max_results) out.resize(max_results);
  }
};

// -----------------------------------------------------------------------------
// Test 0: Mandatory Live User T9 Bug (#86): 436943642 -> 很正常 / 很正啊
// -----------------------------------------------------------------------------
void Test0_LiveUserT9Bug_436943642() {
  auto lex = BuildRichLexicon();
  ImeEngine eng(lex);
  assert(eng.ConfigureForSchema("songyan_pinyin", /*is_t9_layout=*/true));

  assert(eng.InputString("436943642"));
  auto s0 = eng.GetSnapshot(0, 32);
  assert(HasRailSpelling(s0, "hen"));
  assert(HasRailSpelling(s0, "gen"));
  assert(FindCand(s0, "很正常") >= 0);

  // 1. Lock `hen` on the left rail -> full lattice MUST re-decode under `hen`,
  //    updating preedit to `hen zheng ...` (NEVER stuck at `gen zheng a`) and
  //    surfacing BOTH 3-char `很正常` AND `很正啊` (NEVER truncated to `很正`).
  assert(eng.LockSyllable("hen", 0, 3));
  auto s1 = eng.GetSnapshot(0, 32);
  assert(s1.preedit.rfind("hen ", 0) == 0);
  assert(s1.preedit.find("gen") == std::string::npos);
  assert(FindCand(s1, "很正常") >= 0);
  assert(FindCand(s1, "很正啊") >= 0);
  assert(s1.candidates[0].text == "很正常");

  // 2. Partial-confirm `很` -> remaining `943642` MUST surface BOTH `正常` AND `整啊`/`正啊`.
  const int idx_hen = FindCand(s1, "很");
  assert(idx_hen >= 0);
  std::string committed;
  assert(eng.SelectCandidate(static_cast<size_t>(idx_hen), &committed));
  assert(committed.empty());
  auto s2 = eng.GetSnapshot(0, 32);
  assert(s2.committed_prefix == "很");
  assert(s2.raw_input == "943642");
  assert(FindCand(s2, "正常") >= 0);
  assert(FindCand(s2, "整啊") >= 0 || FindCand(s2, "正啊") >= 0);

  // 3. Partial-confirm `正` -> remaining `2` MUST surface BOTH `a` (`啊/阿`) AND
  //    `b/c` initial-matched characters (`常/不/出`) + rail options!
  const int idx_zheng = FindCand(s2, "正");
  assert(idx_zheng >= 0);
  assert(eng.SelectCandidate(static_cast<size_t>(idx_zheng), &committed));
  assert(committed.empty());
  auto s3 = eng.GetSnapshot(0, 64);
  assert(s3.committed_prefix == "很正");
  assert(s3.raw_input == "2");
  assert(FindCand(s3, "啊") >= 0);
  assert(FindCand(s3, "阿") >= 0);
  assert(FindCand(s3, "不") >= 0);
  assert(FindCand(s3, "常") >= 0);
  assert(FindCand(s3, "出") >= 0);
  assert(HasRailSpelling(s3, "a"));
  assert(HasRailSpelling(s3, "chang") || HasRailSpelling(s3, "bu"));
  std::printf("[PASS] Test0_LiveUserT9Bug_436943642\n");
}

// -----------------------------------------------------------------------------
// Test 1: T9 No Missing Words & High-Collision Recall
// -----------------------------------------------------------------------------
void Test1_T9HighCollisionRecall() {
  auto lex = BuildRichLexicon();
  ImeEngine eng(lex);
  assert(eng.ConfigureForSchema("songyan_pinyin", true));

  eng.InputString("5426488");  // jiang tu / ji ang tu
  auto s1 = eng.GetSnapshot(0, 32);
  assert(FindCand(s1, "疆土") >= 0);
  assert(FindCand(s1, "江图") >= 0);

  eng.Clear();
  eng.InputString("744264");  // si hang (6 digits)
  auto s2 = eng.GetSnapshot(0, 32);
  assert(FindCand(s2, "四行") >= 0);
  assert(FindCand(s2, "思行") >= 0);

  eng.Clear();
  eng.InputString("7444264");  // shi hang / shi gang (7 digits)
  auto s3 = eng.GetSnapshot(0, 32);
  assert(FindCand(s3, "施行") >= 0);
  assert(FindCand(s3, "石岗") >= 0);

  eng.Clear();
  eng.InputString("94664486");  // zhong guo
  auto s4 = eng.GetSnapshot(0, 32);
  assert(FindCand(s4, "中国") == 0);

  // The ambiguity is inside the word, before the final syllable.
  lex->AddWord(InputMode::kPinyin26, {"yu", "qiao", "shu", "she"}, "榆桥书社", -5.f);
  lex->AddWord(InputMode::kPinyin26, {"mu", "xi", "chuang", "ying"}, "木樨窗影", -5.f);
  eng.Clear();
  eng.InputString("987426748743");
  assert(FindCand(eng.GetSnapshotFast(0, 5), "榆桥书社") >= 0);
  eng.Clear();
  eng.InputString("68942482649464");
  assert(FindCand(eng.GetSnapshotFast(0, 5), "木樨窗影") >= 0);
  std::printf("[PASS] Test1_T9HighCollisionRecall\n");
}

// -----------------------------------------------------------------------------
// Test 2: T9 Multi-Prefix Chained Lock (1..N locks, ZERO 90xxx rewrites)
// -----------------------------------------------------------------------------
void Test2_T9MultiPrefixChainedLock() {
  auto lex = BuildRichLexicon();
  ImeEngine eng(lex);
  assert(eng.ConfigureForSchema("songyan_pinyin", true));

  eng.InputString("744264");
  assert(eng.LockSyllable("si", 0, 2));
  auto s1 = eng.GetSnapshot(0, 32);
  assert(s1.raw_input == "744264");  // Zero 90xxx mutation!
  assert(s1.rail_locked.size() == 1 && s1.rail_locked[0].spelling == "si");
  assert(FindCand(s1, "四行") >= 0);
  assert(HasRailSpelling(s1, "hang"));

  // Second chained lock on remaining frontier [2, 6) -> `hang`.
  assert(eng.LockSyllable("hang", 2, 6));
  auto s2 = eng.GetSnapshot(0, 32);
  assert(s2.rail_locked.size() == 2);
  assert(s2.rail_locked[1].spelling == "hang");
  assert(FindCand(s2, "四行") >= 0);
  std::printf("[PASS] Test2_T9MultiPrefixChainedLock\n");
}

void TestT9PartialChoiceKeepsLaterReadings() {
  auto lex = BuildRichLexicon();
  lex->AddWord(InputMode::kPinyin26, {"gang"}, "刚", -0.5f);
  ImeEngine eng(lex);
  assert(eng.ConfigureForSchema("songyan_pinyin", true));
  assert(eng.InputString("74'42642"));
  assert(eng.LockSyllable("si", 0, 2));
  assert(eng.LockSyllable("hang", 3, 7));
  assert(eng.LockSyllable("a", 7, 8));
  auto choose = [&](std::string_view text) {
    const int index = FindCand(eng.GetSnapshot(), text);
    assert(index >= 0 && eng.SelectCandidate(index));
  };
  choose("四");
  // The separator is consumed with the first character. Undoing the last
  // reading must leave hang locked and the trailing key available to relock.
  assert(eng.Backspace());
  auto tail = eng.GetSnapshot();
  assert(tail.raw_input == "42642" && tail.committed_prefix == "四");
  assert(HasRailSpelling(tail, "a") && FindCand(tail, "刚") < 0);
  assert(eng.LockSyllable("a", 4, 5));
  choose("行");
  auto last = eng.GetSnapshot();
  assert(last.committed_prefix == "四行" && last.raw_input == "2");
  assert(last.rail_locked.size() == 1 && last.rail_locked.front().spelling == "a");
  choose("啊");
  assert(eng.GetSnapshot().commit_text == "四行啊");
}

// -----------------------------------------------------------------------------
// Test 3: T9 Backspace & Partial-Confirm & Mid-String Cursor Torture
// -----------------------------------------------------------------------------
void Test3_T9BackspaceAndCursorTorture() {
  auto lex = BuildRichLexicon();
  ImeEngine eng(lex);
  assert(eng.ConfigureForSchema("songyan_pinyin", true));

  eng.InputString("744264");
  assert(eng.LockSyllable("si", 0, 2));
  // 1st backspace deletes trailing '4' while KEEPING `si` [0..2] locked (never unlocks
  // an earlier prefix lock while trailing mistyped digits remain after it!).
  assert(eng.Backspace());
  auto s1 = eng.GetSnapshot(0, 16);
  assert(s1.rail_locked.size() == 1 && s1.rail_locked[0].spelling == "si");
  assert(s1.raw_input == "74426");

  // Backspacing down to cursor_pos == lock.end (2) then pops the lock without deleting '4'.
  assert(eng.Backspace());  // 7442
  assert(eng.Backspace());  // 744
  assert(eng.Backspace());  // 74 (cursor_pos == 2 == lock.end)
  assert(eng.GetSnapshot(0, 16).rail_locked.size() == 1);
  assert(eng.Backspace());  // pops lock `si`
  auto s_unlock = eng.GetSnapshot(0, 16);
  assert(s_unlock.rail_locked.empty());
  assert(s_unlock.raw_input == "74");

  // Re-type remaining digits, lock `si`, partial-confirm `思`, then backspace all remaining
  // digits -> MUST unconfirm `思` back into editable `74` (ZERO zombie 0-candidate state!).
  eng.InputString("4264");
  assert(eng.LockSyllable("si", 0, 2));
  auto s2 = eng.GetSnapshot(0, 32);
  const int idx_si = FindCand(s2, "思");
  assert(idx_si >= 0);
  assert(eng.SelectCandidate(static_cast<size_t>(idx_si)));
  assert(eng.GetSnapshot(0, 16).committed_prefix == "思");
  assert(eng.GetSnapshot(0, 16).raw_input == "4264");

  // Delete all 4 trailing digits -> on the 4th backspace, `思` immediately unconfirms!
  assert(eng.Backspace());  // 426
  assert(eng.Backspace());  // 42
  assert(eng.Backspace());  // 4
  assert(eng.Backspace());  // raw_input emptied -> unconfirms `思` back to `74`
  auto s_unconf = eng.GetSnapshot(0, 16);
  assert(s_unconf.committed_prefix.empty());
  assert(s_unconf.raw_input == "74");
  assert(!s_unconf.candidates.empty());

  // Also test MoveCursor(0) + Backspace after partial-confirm -> unconfirms `思`!
  eng.InputString("4264");
  assert(eng.LockSyllable("si", 0, 2));
  auto s2b = eng.GetSnapshot(0, 32);
  const int idx_si2 = FindCand(s2b, "思");
  assert(idx_si2 >= 0);
  assert(eng.SelectCandidate(static_cast<size_t>(idx_si2)));
  assert(eng.MoveCursor(0));
  assert(eng.Backspace());
  auto s3 = eng.GetSnapshot(0, 16);
  assert(s3.committed_prefix.empty());
  assert(s3.raw_input == "744264");
  std::printf("[PASS] Test3_T9BackspaceAndCursorTorture\n");
}

void TestUndoRestoresSpellingBoundary() {
  auto lex = BuildRichLexicon();
  lex->AddWord(InputMode::kPinyin26, {"xi"}, "西", -1.f);
  lex->AddWord(InputMode::kPinyin26, {"an"}, "安", -1.f);
  lex->AddWord(InputMode::kPinyin26, {"xian"}, "先", -0.5f);
  ImeEngine eng(lex);
  assert(eng.ConfigureForSchema("songyan_pinyin", false));
  assert(eng.InputString("xi'an"));
  const int west = FindCand(eng.GetSnapshot(), "西");
  assert(west >= 0 && eng.SelectCandidate(west));
  assert(eng.GetSnapshot().raw_input == "an");
  assert(eng.MoveCursor(0) && eng.Backspace());
  const auto restored = eng.GetSnapshot();
  assert(restored.raw_input == "xi'an" && restored.cursor_pos == 3);
  assert(FindCand(restored, "先") < 0);
}

// -----------------------------------------------------------------------------
// Test 4: All 11 Fuzzy Pinyin Presets (incl. -an/-ang isolation & simultaneous)
// -----------------------------------------------------------------------------
void Test4_T9All11FuzzyPresets() {
  auto lex = BuildRichLexicon();
  ImeEngine eng(lex);
  assert(eng.ConfigureForSchema("songyan_pinyin", true));

  // Without fuzzy: typing `zidao` (94326) does NOT surface `知道` (zhi dao).
  eng.InputString("94326");
  assert(FindCand(eng.GetSnapshot(0, 32), "知道") < 0);

  // Enable kFuzzyZhZ: `94326` (zi dao) now surfaces `知道`!
  ImeConfig cfg = eng.Config();
  cfg.fuzzy_flags = kFuzzyZhZ;
  eng.SetConfig(cfg);
  assert(FindCand(eng.GetSnapshot(0, 32), "知道") >= 0);

  assert(eng.GetSnapshot(0, 32).preedit == "zi dao");

  // Reng uses a fourth key. Locking ren must not leave an extra g
  // at the start of the following syllable.
  lex->AddWord(InputMode::kPinyin26, {"ren", "min"}, "人民", -1.f);
  cfg.fuzzy_flags = kFuzzyEnEng;
  eng.SetConfig(cfg);
  eng.Clear();
  eng.InputString(LettersToT9Digits("rengmin"));
  auto fuzzy = eng.GetSnapshot(0, 32);
  assert(FindCand(fuzzy, "人民") >= 0);
  assert(fuzzy.preedit == "reng min");
  assert(!fuzzy.rail_options.empty());
  const auto& ren = fuzzy.rail_options.front();
  assert(ren.spelling == "ren" && ren.span_end == 4);
  assert(eng.LockSyllable(ren.spelling, ren.span_start, ren.span_end));
  assert(FindCand(eng.GetSnapshot(0, 32), "人民") >= 0);

  // Plain -an/-ang MUST NOT leak into -ian/-iang!
  cfg.fuzzy_flags = kFuzzyAnAng;
  eng.SetConfig(cfg);
  eng.Clear();
  eng.InputString("542694");  // lian xi (5426 + 94)
  assert(FindCand(eng.GetSnapshot(0, 32), "联系") >= 0);
  assert(FindCand(eng.GetSnapshot(0, 32), "亮喜") < 0);  // liang xi NOT matched by plain an/ang!

  // Now enable kFuzzyIanIang -> `亮喜` matches!
  cfg.fuzzy_flags = kFuzzyIanIang;
  eng.SetConfig(cfg);
  assert(FindCand(eng.GetSnapshot(0, 32), "亮喜") >= 0);

  // Simultaneous initial (n/l) + final (in/ing) fuzzy: `626546` (nan/lan + jin/jing) -> `南京`!
  cfg.fuzzy_flags = kFuzzyNL | kFuzzyInIng;
  eng.SetConfig(cfg);
  eng.Clear();
  eng.InputString("526546");  // lan jin -> nan jing (`南京`)
  assert(FindCand(eng.GetSnapshot(0, 32), "南京") >= 0);
  // Fuzzy initials also cover spellings outside the standard inventory.
  // Do not require a typo setting or silently change the digits on screen.
  lex->AddWord(InputMode::kPinyin26, {"zhuang", "xiu"}, "装修", -3.0f);
  lex->AddWord(InputMode::kPinyin26, {"hua", "yuan"}, "花园", -3.0f);
  cfg.enable_typo = false;
  for (auto mode : {InputMode::kT9NineKey, InputMode::kPinyin26, InputMode::kDoublePinyin}) {
    cfg.mode = mode;
    auto check = [&](const char* keys, const char* chord, const char* word, uint32_t flag) {
      eng.Clear();
      cfg.fuzzy_flags = kFuzzyNone;
      eng.SetConfig(cfg);
      const auto input = mode == InputMode::kDoublePinyin ? std::string(chord)
                         : mode == InputMode::kT9NineKey ? LettersToT9Digits(keys)
                                                        : std::string(keys);
      eng.InputString(input);
      assert(FindCand(eng.GetSnapshotFast(), word) < 0);
      cfg.fuzzy_flags = flag;
      eng.SetConfig(cfg);
      const auto result = eng.GetSnapshotFast();
      assert(FindCand(result, word) == 0);
      if (mode == InputMode::kT9NineKey) assert(LettersToT9Digits(result.preedit) == input);
    };
    check("zuangxiu", "zlxq", "装修", kFuzzyZhZ);
    check("fuayuan", "fxyr", "花园", kFuzzyFH);
  }
  std::printf("[PASS] Test4_T9All11FuzzyPresets\n");
}

// A valid li hao keeps its own choices even when ni hao is far more
// frequent. Pinning li must remove the alternative immediately.
void TestPhoneticAlternatives() {
  auto scorer = std::make_shared<MockLMScorer>();
  scorer->spelling_rescore = true;
  struct Case { const char* schema; std::string_view keys; bool digits; };
  for (auto input : {Case{"songyan_pinyin", "lihao", false},
                     Case{"songyan_pinyin", "54426", true},
                     Case{"songyan_flypy", "lihc", false},
                     Case{"songyan_double_pinyin", "lihk", false},
                     Case{"songyan_mspy", "lihk", false}}) {
    auto lex = std::make_shared<InMemoryImeLexicon>();
    ImeEngine eng(lex);
    assert(eng.ConfigureForSchema(input.schema, input.digits));
    const auto mode = eng.Config().mode;
    lex->AddWord(mode, {"li"}, "李", -4.f);
    lex->AddWord(mode, {"li"}, "离", -5.f);
    lex->AddWord(mode, {"hao"}, "好", -4.f);
    lex->AddWord(mode, {"li", "hao"}, "李浩", -10.f);
    lex->AddWord(mode, {"ni", "hao"}, "你好", -4.f);
    assert(eng.InputString(input.keys));
    const auto original = eng.GetSnapshot();
    assert(FindCand(original, "李浩") >= 0 && FindCand(original, "你好") < 0);
    eng.SetScorer(scorer);
    const auto ranked = eng.GetSnapshot();
    assert(ranked.preedit == original.preedit);
    for (size_t i = 0; i < std::min<size_t>(4, original.candidates.size()); ++i)
      assert(ranked.candidates[i].text == original.candidates[i].text);
    assert(FindCand(ranked, "你好") > 0);
    if (input.digits) {
      assert(eng.LockSyllable("li", 0, 2));
      assert(FindCand(eng.GetSnapshot(), "你好") < 0);
      assert(eng.UnlockLast());
    }
    auto cfg = eng.Config();
    cfg.enable_typo = false;
    eng.SetConfig(cfg);
    assert(FindCand(eng.GetSnapshot(), "你好") < 0);
    cfg.enable_typo = true;
    eng.SetConfig(cfg);
    eng.SetPrivacyGuard(true);
    assert(FindCand(eng.GetSnapshot(), "你好") < 0);
    eng.SetPrivacyGuard(false);
    assert(eng.Backspace() && eng.InputKey(input.keys.back()));
    const int pick = FindCand(eng.GetSnapshot(), "你好");
    std::string commit;
    assert(pick > 0 && eng.SelectCandidate(pick, &commit) && commit == "你好");
    assert(!eng.IsComposing());
    lex->AddWord(mode, {"li", "hao"}, "利好", -2.f);
    assert(eng.InputString(input.keys));
    assert(FindCand(eng.GetSnapshot(), "你好") < 0);
  }
  std::printf("[PASS] TestPhoneticAlternatives\n");
}

// -----------------------------------------------------------------------------
// Test 5: Unbounded Lazy Homophone Pagination past #32 and #192 (#240+ reachable)
// -----------------------------------------------------------------------------
void Test5_UnboundedHomophonePagination() {
  auto lex = BuildRichLexicon();
  ImeEngine eng(lex);
  assert(eng.ConfigureForSchema("songyan_pinyin", true));

  eng.InputString("54");
  assert(eng.LockSyllable("ji", 0, 2));

  auto p1 = eng.GetSnapshot(0, 32);
  assert(p1.candidates.size() == 32);
  assert(p1.has_more);

  auto p2 = eng.GetSnapshot(192, 64);
  assert(p2.candidates.size() == 64);
  assert(p2.has_more);
  assert(FindCand(p2, "字240") >= 0);

  // Page beyond the primary word choices without dropping the last
  // existing choice or learning the first word on the page by mistake.
  for (bool phone : {false, true}) {
    auto dictionary = std::make_shared<InMemoryImeLexicon>();
    float score = -1.f;
    for (auto text : {"显示", "现实", "先是", "限时", "现时", "县市", "现世",
                      "闲适", "闲时", "闲事", "仙师", "线是", "显式"}) {
      dictionary->AddWord(InputMode::kPinyin26, {"xian", "shi"}, text, score);
      score -= .25f;
    }
    dictionary->AddWord(InputMode::kPinyin26, {"xiao", "shi"}, "小时", -.5f);
    ImeEngine phrases(dictionary, std::make_shared<MockLMScorer>());
    assert(phrases.ConfigureForSchema("songyan_pinyin", phone));
    const char* keys = phone ? "9426744" : "xianshi";
    assert(phrases.InputString(keys));
    auto first = phrases.GetSnapshotFast(0, 6);
    assert(FindCand(first, phone ? "小时" : "显示") == 0 && first.has_more);
    assert(phrases.RescoreIfCurrent(first.generation));
    auto more = phrases.GetSnapshotFast(6, 24);
    int index = FindCand(more, "显式");
    assert(index >= 0 && FindCand(more, "线是") >= 0);
    std::string committed;
    assert(phrases.SelectCandidate(6 + index, &committed));
    assert(committed == "显式" && phrases.GetSnapshot().raw_input.empty());
    assert(phrases.InputString(keys));
    if (phone) {
      assert(phrases.LockSyllable("xiao", 0, 4));
      assert(FindCand(phrases.GetSnapshot(), "显式") < 0);
      assert(phrases.UnlockLast());
    }
    const int learned = FindCand(phrases.GetSnapshot(), "显式");
    assert(learned >= 0 && learned < 6 + index && phrases.DeleteCandidate(learned));
    assert(FindCand(phrases.GetSnapshot(), "显式") == 6 + index);
  }
  std::printf("[PASS] Test5_UnboundedHomophonePagination\n");
}

// -----------------------------------------------------------------------------
// Test 6: Direct Neural Rescorer Integration + Allowed Packs + PredictNext
// -----------------------------------------------------------------------------
void Test6_NeuralRescorerAndNextWordPredict() {
  auto lex = BuildRichLexicon();
  auto scorer = std::make_shared<MockLMScorer>();
  ImeEngine eng(lex, scorer);
  assert(eng.ConfigureForSchema("songyan_pinyin", true));
  eng.SetContextLeft("今晚吃");

  eng.InputString("486486");  // huo guo
  auto snap = eng.GetSnapshot(0, 16);
  assert(snap.candidates[0].text == "火锅");  // Scorer lifted 火锅 over 货过!
  assert(scorer->last_allowed_packs == (kPackCmn | kPackEn));

  // Next-word prediction after commit.
  eng.SetContextLeft("今天");
  auto preds = eng.PredictNextWords(4);
  assert(!preds.empty() && preds[0] == "天气");

  // A clue near the start of a long sentence can still decide the next word.
  eng.Clear();
  std::string sentence = "今天";
  for (int i = 0; i < 32; ++i) {
    eng.InputString("94664486");
    std::string committed;
    assert(eng.SelectCandidate(0, &committed));
    assert(committed == "中国");
    sentence += committed;
    if (i == 21) {
      auto following = eng.PredictNextWords(4);
      assert(!following.empty() && following.front() == "天气");
    }
  }
  // The editor can report more surrounding text than the keyboard retained.
  const auto prefill = eng.SetContextLeft(sentence);
  assert(eng.PredictNextWords(4).empty());
  eng.InputString("486486");
  (void)eng.GetSnapshot(0, 8);
  assert(!scorer->last_context.empty());
  assert(prefill == scorer->last_context);
  assert(sentence.ends_with(scorer->last_context));
  assert(scorer->last_context.size() <= 128);
  assert((static_cast<unsigned char>(scorer->last_context[0]) & 0xC0u) != 0x80u);
  // Validate every UTF-8 codepoint boundary in truncated context_left.
  for (size_t i = 0; i < scorer->last_context.size();) {
    const unsigned char b = static_cast<unsigned char>(scorer->last_context[i]);
    const size_t step = (b < 0x80u) ? 1 : ((b & 0xE0u) == 0xC0u ? 2 : ((b & 0xF0u) == 0xE0u ? 3 : 4));
    assert(i + step <= scorer->last_context.size());
    for (size_t k = 1; k < step; ++k) {
      assert((static_cast<unsigned char>(scorer->last_context[i + k]) & 0xC0u) == 0x80u);
    }
    i += step;
  }
  // Punctuation reaches the editor without the decoder. It must extend the kept window, not
  // replace it: the model reuses its state only while the beginning stays the same.
  sentence += "，";
  assert(eng.SetContextLeft(sentence) == prefill + "，");
  assert(eng.SetContextLeft(sentence) == prefill + "，");
  // Text that no longer contains the window starts a new one, already short enough to grow.
  const auto elsewhere = eng.SetContextLeft("再见" + sentence.substr(0, 192));
  assert(elsewhere.size() <= 128 && sentence.substr(0, 192).ends_with(elsewhere));
  eng.Clear();
  // An apostrophe alone spells nothing.
  eng.InputString("6'");
  assert(eng.MoveCursor(1) && eng.Backspace());
  for (const auto& c : eng.GetSnapshot(0, 16).candidates) assert(!c.text.empty());
  eng.Clear();
  eng.SetContextLeft("今天");
  assert(!eng.PredictNextWords(4).empty());
  eng.SetPrivacyGuard(true);
  const auto private_window = eng.SetContextLeft("今天");
  assert(private_window.empty());
  eng.SetPrivacyGuard(false);
  assert(eng.PredictNextWords(4).empty());

  // The editor only knows 今晚. Selecting 吃 in the same composition
  // should give the remaining 486486 the same context as a separate commit.
  lex->AddWord(InputMode::kPinyin26, {"chi"}, "吃", -1.5f);
  eng.SetContextLeft("今晚");
  eng.InputString("244486486");
  const int eat = FindCand(eng.GetSnapshot(0, 32), "吃");
  assert(eat >= 0 && eng.SelectCandidate(eat));
  const auto suffix = eng.GetSnapshot(0, 16);
  assert(suffix.committed_prefix == "吃" && suffix.raw_input == "486486");
  assert(FindCand(suffix, "火锅") == 0);
  eng.SetPrivacyGuard(true);
  assert(FindCand(eng.GetSnapshot(0, 16), "货过") == 0);
  eng.SetPrivacyGuard(false);
  eng.SetContextLeft("今晚");
  assert(eng.MoveCursor(0) && eng.Backspace());
  const auto undone = eng.GetSnapshot(0, 32);
  assert(undone.committed_prefix.empty() && undone.raw_input == "244486486");
  const int again = FindCand(undone, "吃");
  assert(again >= 0 && eng.SelectCandidate(again));
  assert(FindCand(eng.GetSnapshot(0, 16), "火锅") == 0);
  std::string committed;
  assert(eng.SelectCandidate(0, &committed) && committed == "吃火锅");
  std::printf("[PASS] Test6_NeuralRescorerAndNextWordPredict\n");
}

// -----------------------------------------------------------------------------
// Test 7: T9 Folded English & Mid-Sentence CSW
// -----------------------------------------------------------------------------
void TestT9EnglishCollisionKeepsLeadingReading() {
  auto lex = BuildRichLexicon();
  lex->AddWord(InputMode::kT9NineKey, {"ji", "ting"}, "机厅", -7.3f);
  lex->AddWord(InputMode::kT9NineKey, {"li", "ting"}, "力挺", -6.1f);
  lex->AddEnglishWord("living", -1.4f);
  ImeEngine engine(lex);
  assert(engine.ConfigureForSchema("songyan_pinyin", true));
  for (char ch : std::string("548464")) {
    assert(engine.InputKey(ch));
    const auto snap = engine.GetSnapshotFast(0, 24);
    assert(LettersToT9Digits(snap.preedit) == snap.raw_input);
  }
  const auto snap = engine.GetSnapshot(0, 24);
  assert(FindCand(snap, "living") > 0);
  assert(HasRailSpelling(snap, "ji") && HasRailSpelling(snap, "li"));
  assert(engine.LockSyllable("ji", 0, 2));
  assert(HasRailSpelling(engine.GetSnapshot(0, 24), "ting"));
  assert(engine.LockSyllable("ting", 2, 6));
  const auto locked = engine.GetSnapshot(0, 24);
  const auto index = FindCand(locked, "机厅");
  assert(index >= 0);
  std::string committed;
  assert(engine.SelectCandidate(index, &committed));
  assert(committed == "机厅");
  assert(engine.GetSnapshotFast(0, 24).rail_options.empty());

  assert(engine.InputString("9999"));
  const auto initials = engine.GetSnapshot(0, 24);
  assert(!initials.rail_options.empty());
  assert(LettersToT9Digits(initials.preedit) == "9999");

  // A stray key before a valid reading leaves a single-letter vowel
  // as the only path. The user can still select it and keep typing.
  for (auto keys : {"6642848748662", "36494484924984582433744"}) {
    engine.Clear();
    assert(engine.InputString(keys));
    auto path = engine.GetSnapshotFast(0, 24);
    assert(HasRailSpelling(path, keys[0] == '6' ? "o" : "e"));
    const auto& option = path.rail_options.front();
    assert(engine.LockSyllable(option.spelling, option.span_start, option.span_end));
    assert(HasRailSpelling(engine.GetSnapshot(0, 24), "ni"));
  }
}

void Test7_T9FoldedEnglishAndCSW() {
  auto lex = BuildRichLexicon();
  ImeEngine eng(lex);
  assert(eng.ConfigureForSchema("songyan_pinyin", true));

  eng.InputString("6338464");  // meeting
  auto s1 = eng.GetSnapshot(0, 16);
  assert(FindCand(s1, "meeting") == 0);
  assert(s1.candidates[0].is_english);

  eng.Clear();
  eng.InputString("524436338464");  // kai ge meeting
  auto s2 = eng.GetSnapshot(0, 16);
  const int idx = FindCand(s2, "开个meeting");
  assert(idx >= 0);
  assert(s2.candidates[static_cast<size_t>(idx)].is_csw);
  std::printf("[PASS] Test7_T9FoldedEnglishAndCSW\n");
}

// -----------------------------------------------------------------------------
// Test 8: OpenCC Traditional Conversion Preserving Canonical Syllable Provenance
// -----------------------------------------------------------------------------
void Test8_OpenCCProvenancePreservation() {
  auto lex = BuildRichLexicon();
  lex->SetScriptConverter([](std::string_view s) {
    if (s == "中国") return std::string("中國");
    if (s == "松烟") return std::string("松煙");
    return std::string(s);
  });
  ImeEngine eng(lex);
  assert(eng.ConfigureForSchema("songyan_pinyin", true));

  eng.InputString("94664486");
  auto snap = eng.GetSnapshot(0, 16);
  assert(snap.candidates[0].text == "中國");
  assert(snap.candidates[0].syllable_ids.size() == 2);
  assert(SyllableSpelling(InputMode::kT9NineKey, snap.candidates[0].syllable_ids[0]) == "zhong");
  assert(SyllableSpelling(InputMode::kT9NineKey, snap.candidates[0].syllable_ids[1]) == "guo");

  // Commit Traditional `中國` -> learning records canonical `中国` under `zhong guo`!
  std::string committed;
  assert(eng.SelectCandidate(0, &committed));
  assert(committed == "中國");
  assert(lex->UserCommitCount(InputMode::kT9NineKey, {"zhong", "guo"}, "中国") == 1);

  // Partial-confirm under OpenCC: confirm `中國` (`[0, 8)`) then `人` (`[8, 11)`) ->
  // final display is `中國人`, while UserDB records canonical `中国人` (NEVER Traditional `中國人`)!
  lex->AddWord(InputMode::kPinyin26, {"ren"}, "人", -0.8f);
  eng.Clear();
  eng.InputString("94664486736");  // zhong guo ren
  auto sp_snap = eng.GetSnapshot(0, 32);
  const int idx_zg = FindCand(sp_snap, "中國");
  assert(idx_zg >= 0);
  committed.clear();
  assert(eng.SelectCandidate(static_cast<size_t>(idx_zg), &committed));
  assert(committed.empty());  // Partial confirm only!
  auto sp_rem = eng.GetSnapshot(0, 16);
  const int idx_ren = FindCand(sp_rem, "人");
  assert(idx_ren >= 0);
  assert(eng.SelectCandidate(static_cast<size_t>(idx_ren), &committed));
  assert(committed == "中國人");
  assert(lex->UserCommitCount(InputMode::kT9NineKey, {"zhong", "guo", "ren"}, "中国人") == 1);
  assert(lex->UserCommitCount(InputMode::kT9NineKey, {"zhong", "guo", "ren"}, "中國人") == 0);
  std::printf("[PASS] Test8_OpenCCProvenancePreservation\n");
}

// -----------------------------------------------------------------------------
// Test 9: Personal Learning & Strict no_personalized_learning Privacy Guard
// -----------------------------------------------------------------------------
void Test9_PersonalLearningAndPrivacyGuard() {
  auto lex = BuildRichLexicon();
  ImeEngine eng(lex);
  assert(eng.ConfigureForSchema("songyan_pinyin", true));

  // Privacy guard ON: selecting `松烟` MUST NOT write to user_db or predict next.
  ImeConfig cfg = eng.Config();
  cfg.privacy_guard = true;
  eng.SetConfig(cfg);
  eng.InputString("7664926");  // song yan
  auto s0 = eng.GetSnapshot(0, 16);
  const int idx_sy = FindCand(s0, "松烟");
  assert(idx_sy > 0);
  assert(eng.SelectCandidate(static_cast<size_t>(idx_sy)));
  assert(lex->UserCommitCount(InputMode::kT9NineKey, {"song", "yan"}, "松烟") == 0);
  assert(eng.PredictNextWords(4).empty());

  // Privacy guard OFF: selecting `松烟` promotes it to #1 on next compose!
  cfg.privacy_guard = false;
  eng.SetConfig(cfg);
  eng.InputString("7664926");
  auto s1 = eng.GetSnapshot(0, 16);
  const int idx_sy2 = FindCand(s1, "松烟");
  assert(idx_sy2 >= 0);
  assert(eng.SelectCandidate(static_cast<size_t>(idx_sy2)));
  assert(lex->UserCommitCount(InputMode::kT9NineKey, {"song", "yan"}, "松烟") == 1);

  eng.InputString("7664926");
  auto s2 = eng.GetSnapshot(0, 16);
  assert(s2.candidates[0].text == "松烟");
  assert(s2.candidates[0].is_user_word);
  std::printf("[PASS] Test9_PersonalLearningAndPrivacyGuard\n");
}

// -----------------------------------------------------------------------------
// Test 10: C ABI (`syime_*`) Single-Turn Atomic Snapshot & Zero-Leak Stress
// -----------------------------------------------------------------------------
void Test10_CAbiSnapshotAndStress() {
  SyImeEngine* h = syime_create_in_memory();
  assert(h != nullptr);
  assert(syime_configure_schema(h, "songyan_pinyin", 1) == 1);
  assert(syime_add_memory_word(h, SYIME_MODE_T9_NINE_KEY, "zhong guo", "中国", -1.0f) == 1);
  assert(syime_add_memory_word(h, SYIME_MODE_T9_NINE_KEY, "hen zheng chang", "很正常", -0.9f) == 1);
  assert(syime_add_memory_english(h, "GitHub", -1.4f) == 1);

  const char* digits = "94664486";
  for (size_t i = 0; digits[i]; ++i) {
    assert(syime_input_key(h, digits[i], 0.0f, 0.0f) == 1);
  }
  SyImeSnapshot snap{};
  assert(syime_get_snapshot(h, 0, 16, &snap) == 1);
  assert(snap.candidate_count >= 1);
  assert(std::strcmp(snap.candidates[0].text, "中国") == 0);
  assert(std::strcmp(snap.candidates[0].canonical_syllables, "zhong guo") == 0);
  assert(snap.allowed_packs == (SYIME_PACK_CMN | SYIME_PACK_EN));
  syime_snapshot_free(&snap);

  // Stress 200 snapshot cycles for ASan leak verification.
  for (int iter = 0; iter < 200; ++iter) {
    syime_clear(h);
    const char* seq = "436943642";
    for (size_t i = 0; seq[i]; ++i) syime_input_key(h, seq[i], 0.0f, 0.0f);
    syime_lock_syllable(h, "hen", 0, 3);
    SyImeSnapshot s{};
    assert(syime_get_snapshot(h, 0, 16, &s) == 1);
    assert(s.rail_locked_count == 1);
    assert(std::strcmp(s.candidates[0].text, "很正常") == 0);
    syime_snapshot_free(&s);
  }
  // Out-of-range C ABI enum bounds safety (must reject/fallback without OOB).
  assert(syime_add_memory_word(h, 99, "zhong guo", "中国", -1.0f) == 0);
  assert(syime_add_memory_word(h, -1, "zhong guo", "中国", -1.0f) == 0);
  SyImeConfig bad_cfg{};
  bad_cfg.schema_id = "songyan_flypy";
  bad_cfg.mode = SYIME_MODE_DOUBLE_PINYIN;
  bad_cfg.dp_layout = 99;  // Out-of-range layout must safely clamp to Xiaohe.
  bad_cfg.allowed_packs = SYIME_PACK_CMN | SYIME_PACK_EN;
  syime_set_config(h, &bad_cfg);
  syime_clear(h);
  assert(syime_input_key(h, 'v', 0.0f, 0.0f) == 1);
  assert(syime_input_key(h, 's', 0.0f, 0.0f) == 1);
  SyImeSnapshot safe_snap{};
  assert(syime_get_snapshot(h, 0, 8, &safe_snap) == 1);
  syime_snapshot_free(&safe_snap);

  syime_destroy(h);
  std::printf("[PASS] Test10_CAbiSnapshotAndStress\n");
}

// -----------------------------------------------------------------------------
// Test 11: 26-Key Full Pinyin (Abbrev, Fuzzy, Separator, Spatial Typo & Touch)
// -----------------------------------------------------------------------------
void Test11_Pinyin26FullAndSpatialTypo() {
  auto lex = BuildRichLexicon();
  ImeEngine eng(lex);
  assert(eng.ConfigureForSchema("songyan_pinyin", false));

  // Clean full sentence.
  eng.InputString("jintiantianqibucuo");
  assert(eng.GetSnapshot(0, 8).candidates[0].text == "今天天气不错");

  // Initial abbreviations (`nh` -> `你好`, `zgs` -> `中国是`).
  eng.Clear();
  eng.InputString("nh");
  assert(FindCand(eng.GetSnapshot(0, 16), "你好") >= 0);
  eng.Clear();
  eng.InputString("zgs");
  assert(FindCand(eng.GetSnapshot(0, 16), "中国是") >= 0);

  // Explicit `'` syllable separator (`fang'an` -> `方案`).
  eng.Clear();
  eng.InputString("fang'an");
  assert(FindCand(eng.GetSnapshot(0, 16), "方案") == 0);

  // Spatial QWERTY neighbor typo (`nihsp` -> `nihao` where s->a, p->o; test 1-edit `nihap` -> `nihao`).
  eng.Clear();
  eng.InputString("nihap");  // 'p' is QWERTY neighbor of 'o'
  auto st1 = eng.GetSnapshot(0, 16);
  assert(FindCand(st1, "你好") >= 0);
  assert(st1.candidates[static_cast<size_t>(FindCand(st1, "你好"))].is_typo_repaired);

  // Touch-offset `(dx, dy)` preference: typing 'p' shifted left (-0.45) favors 'o' strongly!
  eng.Clear();
  eng.InputKey('n');
  eng.InputKey('i');
  eng.InputKey('h');
  eng.InputKey('a');
  eng.InputKey('p', -0.45f, 0.0f);
  assert(eng.GetSnapshot(0, 8).candidates[0].text == "你好");

  // Transposition typo: `nihoa` -> `nihao`, and trailing `-ain` -> `-ian` (`jintain` -> `jintian`)!
  eng.Clear();
  eng.InputString("nihoa");
  assert(FindCand(eng.GetSnapshot(0, 16), "你好") >= 0);
  eng.Clear();
  eng.InputString("jintain");
  assert(FindCand(eng.GetSnapshot(0, 16), "今天") >= 0);

  // Double-tap typo: `niihao` -> `nihao`.
  eng.Clear();
  eng.InputString("niihao");
  assert(FindCand(eng.GetSnapshot(0, 16), "你好") >= 0);

  // 26-key fuzzy (`zidao` -> `知道` with kFuzzyZhZ).
  ImeConfig cfg = eng.Config();
  cfg.fuzzy_flags = kFuzzyZhZ;
  eng.SetConfig(cfg);
  eng.Clear();
  eng.InputString("zidao");
  assert(FindCand(eng.GetSnapshot(0, 16), "知道") >= 0);
  std::printf("[PASS] Test11_Pinyin26FullAndSpatialTypo\n");
}

// -----------------------------------------------------------------------------
// Test 12: Double Pinyin — ALL 6 Layouts + Fuzzy + Odd-Key Stability + Typo
// -----------------------------------------------------------------------------
void Test12_DoublePinyinAll6Layouts() {
  auto lex = BuildRichLexicon();
  ImeEngine eng(lex);

  struct Case {
    const char* schema;
    const char* keys;
    const char* expect;
  };
  const Case cases[] = {
      {"songyan_flypy", "ulpb", "双拼"},          // Xiaohe: shuang=ul, pin=pb
      {"songyan_flypy", "vsgo", "中国"},          // Xiaohe: zhong=vs, guo=go
      {"songyan_double_pinyin", "udpn", "双拼"},  // Ziranma: shuang=ud, pin=pn
      {"songyan_double_pinyin", "vsgo", "中国"},  // Ziranma: zhong=vs, guo=go
      {"songyan_mspy", "udpn", "双拼"},           // Microsoft: shuang=ud, pin=pn
      {"songyan_mspy", "y;wf", "英文"},           // Microsoft: ying=y;, wen=wf (`;` key!)
      {"songyan_abc", "vtpc", "双拼"},            // ABC: shuang=vt, pin=pc
      {"songyan_sogou", "y;wf", "英文"},          // Sogou: ying=y;, wen=wf
      {"songyan_ziguang", "igpy", "双拼"},        // Ziguang: shuang=ig, pin=py
  };
  for (const auto& c : cases) {
    eng.Clear();
    assert(eng.ConfigureForSchema(c.schema, false));
    assert(eng.InputString(c.keys));
    auto snap = eng.GetSnapshot(0, 16);
    assert(FindCand(snap, c.expect) == 0);
  }

  // Fuzzy in Xiaohe Double Pinyin: `zsgo` (`zong guo`) -> `中国` under kFuzzyZhZ!
  eng.Clear();
  assert(eng.ConfigureForSchema("songyan_flypy", false));
  ImeConfig cfg = eng.Config();
  cfg.fuzzy_flags = kFuzzyZhZ;
  eng.SetConfig(cfg);
  eng.InputString("zsgo");
  assert(FindCand(eng.GetSnapshot(0, 16), "中国") >= 0);

  // Odd-key mid-syllable stability: `vsg` while typing `vsgo` still yields candidates.
  eng.Clear();
  eng.InputString("vsg");
  assert(!eng.GetSnapshot(0, 16).candidates.empty());
  std::printf("[PASS] Test12_DoublePinyinAll6Layouts\n");
}

// -----------------------------------------------------------------------------
// Test 13: Cantonese Jyutping + Forgiving Derivations + Schema Pack Isolation
// -----------------------------------------------------------------------------
void Test13_CantoneseJyutpingAndPackIsolation() {
  auto lex = BuildRichLexicon();
  auto scorer = std::make_shared<MockLMScorer>();
  ImeEngine eng(lex, scorer);
  assert(eng.ConfigureForSchema("songyan_jyutping", false));
  assert(eng.Config().allowed_packs == (kPackYue | kPackCmn | kPackEn));

  // Standard toneless LSHK Jyutping.
  eng.InputString("hoenggong");
  assert(eng.GetSnapshot(0, 16).candidates[0].text == "香港");

  eng.Clear();
  eng.InputString("mgoi");
  assert(eng.GetSnapshot(0, 16).candidates[0].text == "唔該");

  eng.Clear();
  eng.InputString("neisikzofaanmei");
  auto s_yue = eng.GetSnapshot(0, 16);
  assert(s_yue.candidates[0].text == "你食咗飯未");
  assert(s_yue.allowed_packs == (kPackYue | kPackCmn | kPackEn));

  // Initial abbreviations (`hg` -> 香港, `mg` -> 唔該, `ngd` -> 我哋).
  eng.Clear();
  eng.InputString("hg");
  assert(FindCand(eng.GetSnapshot(0, 16), "香港") >= 0);
  eng.Clear();
  eng.InputString("mg");
  assert(FindCand(eng.GetSnapshot(0, 16), "唔該") >= 0);
  eng.Clear();
  eng.InputString("ngd");
  assert(FindCand(eng.GetSnapshot(0, 16), "我哋") >= 0);

  // HK everyday forgiving derivations (`o`->`ngo`, `lei`->`nei`, `gok`->`gwok`, `yu`->`jyu`).
  eng.Clear();
  eng.InputString("odei");
  assert(FindCand(eng.GetSnapshot(0, 16), "我哋") >= 0);
  eng.Clear();
  eng.InputString("lei");
  assert(FindCand(eng.GetSnapshot(0, 16), "你") >= 0);
  eng.Clear();
  eng.InputString("gokgaa");
  assert(FindCand(eng.GetSnapshot(0, 16), "國家") >= 0);
  eng.Clear();
  eng.InputString("jyutyu");
  assert(FindCand(eng.GetSnapshot(0, 16), "粵語") >= 0);

  // Verify zero cross-language bleed: switching back to songyan_pinyin drops kPackYue!
  assert(eng.ConfigureForSchema("songyan_pinyin", false));
  assert((eng.Config().allowed_packs & kPackYue) == 0);
  assert(eng.Config().allowed_packs == (kPackCmn | kPackEn));
  std::printf("[PASS] Test13_CantoneseJyutpingAndPackIsolation\n");
}

// -----------------------------------------------------------------------------
// Test 14: Native One-Breath CSW across ALL 4 Modes + Anti-Hijack Guard
// -----------------------------------------------------------------------------
void Test14_NativeOneBreathCSWAllModes() {
  auto lex = BuildRichLexicon();
  ImeEngine eng(lex);

  // 1. 26-key Full Pinyin One-Breath CSW (zero Lua overhead!).
  assert(eng.ConfigureForSchema("songyan_pinyin", false));
  eng.InputString("woyonggithubkandocker");
  auto s1 = eng.GetSnapshot(0, 16);
  assert(FindCand(s1, "我用GitHub看Docker") == 0);
  assert(s1.candidates[0].is_csw);

  eng.Clear();
  eng.InputString("zhegebugzenmexiu");
  assert(FindCand(eng.GetSnapshot(0, 16), "这个bug怎么修") == 0);

  eng.Clear();
  eng.InputString("wo'yong'github");
  assert(FindCand(eng.GetSnapshot(0, 16), "我用GitHub") == 0);

  // Pure-Chinese anti-hijack guard: `bangongshi` MUST stay `办公室`, NOT `ban公是`!
  eng.Clear();
  eng.InputString("bangongshi");
  auto s_cn = eng.GetSnapshot(0, 16);
  assert(s_cn.candidates[0].text == "办公室");
  assert(!s_cn.candidates[0].is_csw);

  // 2. Double Pinyin (Xiaohe) One-Breath CSW (`woysgithubkjdocker` -> `我用GitHub看Docker`).
  eng.Clear();
  assert(eng.ConfigureForSchema("songyan_flypy", false));
  eng.InputString("woysgithubkjdocker");
  auto s2 = eng.GetSnapshot(0, 16);
  assert(FindCand(s2, "我用GitHub看Docker") == 0);
  assert(s2.candidates[0].is_csw);

  // 3. Cantonese Jyutping One-Breath CSW (`ngojunggithubtaidocker` -> `我用GitHub睇Docker`).
  eng.Clear();
  assert(eng.ConfigureForSchema("songyan_jyutping", false));
  eng.InputString("ngojunggithubtaidocker");
  auto s3 = eng.GetSnapshot(0, 16);
  assert(FindCand(s3, "我用GitHub睇Docker") == 0);
  assert(s3.candidates[0].is_csw);

  // 4. 9-Key T9 CSW (`524436338464` -> `开个meeting`).
  eng.Clear();
  assert(eng.ConfigureForSchema("songyan_pinyin", true));
  eng.InputString("524436338464");
  assert(FindCand(eng.GetSnapshot(0, 16), "开个meeting") >= 0);
  std::printf("[PASS] Test14_NativeOneBreathCSWAllModes\n");
}

// -----------------------------------------------------------------------------
// Test 15: Fail-Closed Third-Party Schema Bypass
// -----------------------------------------------------------------------------
void Test15_FailClosedThirdPartySchemaBypass() {
  SyImeSchemaRoute r{};
  assert(syime_route_schema("songyan_pinyin", 0, &r) == 1 && r.mode == SYIME_MODE_PINYIN_26);
  assert(syime_route_schema("songyan_pinyin", 1, &r) == 1 && r.mode == SYIME_MODE_T9_NINE_KEY);
  assert(syime_route_schema("songyan_flypy", 0, &r) == 1 && r.dp_layout == SYIME_DP_XIAOHE);
  assert(syime_route_schema("songyan_double_pinyin", 0, &r) == 1 && r.dp_layout == SYIME_DP_ZIRANMA);
  assert(syime_route_schema("songyan_mspy", 0, &r) == 1 && r.dp_layout == SYIME_DP_MICROSOFT);
  assert(syime_route_schema("songyan_abc", 0, &r) == 1 && r.dp_layout == SYIME_DP_ABC);
  assert(syime_route_schema("songyan_sogou", 0, &r) == 1 && r.dp_layout == SYIME_DP_SOGOU);
  assert(syime_route_schema("songyan_ziguang", 0, &r) == 1 && r.dp_layout == SYIME_DP_ZIGUANG);
  // A double-pinyin pair maps to two taps even if its spelled-out reading is longer.
  for (const auto* source : {"songyan_flypy", "songyan_double_pinyin", "songyan_mspy",
                             "songyan_abc", "songyan_sogou", "songyan_ziguang"}) {
    assert(syime_route_schema(source, 1, &r) == 0 && r.handled == 0);
  }
  assert(syime_route_schema("songyan_jyutping", 0, &r) == 1 && r.mode == SYIME_MODE_JYUTPING &&
         r.allowed_packs == (SYIME_PACK_YUE | SYIME_PACK_CMN | SYIME_PACK_EN));

  // Third-party / custom schemas MUST fail closed (handled == 0 -> librime).
  const char* third_party[] = {"wubi86", "cangjie5", "luna_pinyin", "rime_ice",
                               "double_pinyin_abc", "bopomofo", "custom_lua"};
  for (const char* s : third_party) {
    assert(syime_route_schema(s, 0, &r) == 0 && r.handled == 0);
  }
  std::printf("[PASS] Test15_FailClosedThirdPartySchemaBypass\n");
}

// -----------------------------------------------------------------------------
// Test 16: Multi-Mode Keystroke Decode Latency Benchmark (p50/p95/p99 < 3.0 ms)
// -----------------------------------------------------------------------------
void Test16_MultiModeLatencyBenchmark() {
  auto lex = BuildRichLexicon();
  const InputMode cmn = InputMode::kPinyin26;
  lex->AddWord(cmn, {"ye"}, "也", -0.9f);
  lex->AddWord(cmn, {"men"}, "们", -0.8f);
  lex->AddWord(cmn, {"wo", "men"}, "我们", -0.7f);
  lex->AddWord(cmn, {"zhe"}, "这", -0.9f);
  lex->AddWord(cmn, {"zhang", "hao"}, "账号", -1.1f);
  lex->AddWord(cmn, {"zhang"}, "账", -1.5f);
  lex->AddWord(cmn, {"sha"}, "啥", -1.5f);
  lex->AddWord(cmn, {"zhen"}, "真", -1.0f);
  lex->AddWord(cmn, {"de"}, "的", -0.4f);
  lex->AddWord(cmn, {"zhen", "de"}, "真的", -0.9f);
  lex->AddWord(cmn, {"ma"}, "吗", -0.7f);
  lex->AddWord(cmn, {"you"}, "有", -0.8f);
  lex->AddEnglishWord("YouTube", -1.5f);
  lex->AddEnglishWord("Google", -1.5f);
  lex->AddEnglishWord("iPhone", -1.5f);
  lex->AddEnglishWord("Claude", -1.6f);
  lex->AddEnglishWord("cloud", -1.8f);
  lex->AddEnglishWord("test", -1.8f);
  ImeEngine eng(lex);

  struct BenchSuite {
    const char* label;
    const char* schema;
    bool is_t9;
    std::vector<std::string> inputs;
  };
  const BenchSuite suites[] = {
      {"Pinyin26", "songyan_pinyin", false,
       {"jintiantianqibucuo", "rengongzhinengshurufa", "beijingshanghaishenzhen",
        "woxihuansongyanshurufa", "jintain", "nihap"}},
      {"DoublePinyin(Xiaohe)", "songyan_flypy", false,
       {"jmtmtmqibuco", "rfgsvinfulpb", "bwjkughdufvf", "woxihjvsgo"}},
      {"DoublePinyin(ZRM)", "songyan_double_pinyin", false,
       {"jmtmtmqibuco", "vsgo", "udpn", "jmtm"}},
      {"T9NineKey(1..18d)", "songyan_pinyin", true,
       {"436943642", "5426486", "7444264", "94664486736",
        "546842684267428286", "736466494463647487832"}},
      {"Jyutping", "songyan_jyutping", false,
       {"hoenggong", "neisikzofaanmei", "ngodeijamcaa", "keoihaihoenggong"}},
      {"OneBreathCSW(All)", "songyan_pinyin", false,
       {"woyonggithubkandocker", "zhegebugzenmexiu", "wo'yong'github"}},
      {"BrokenCSWTypo", "songyan_pinyin", false,
       {"niyoutbuezhanghaoshisha", "zhegeiphnoeshizhendema", "womengoolgecloudtest"}},
  };

  for (const auto& suite : suites) {
    assert(eng.ConfigureForSchema(suite.schema, suite.is_t9));
    std::vector<double> samples_ms;
    samples_ms.reserve(suite.inputs.size() * 40);

    // Warmup.
    for (const auto& seq : suite.inputs) {
      eng.Clear();
      eng.InputString(seq);
      (void)eng.GetSnapshot(0, 32);
    }

    // Measure incremental keystroke decode latency across full sequences.
    for (int rep = 0; rep < 30; ++rep) {
      for (const auto& seq : suite.inputs) {
        eng.Clear();
        for (char c : seq) {
          const auto t0 = std::chrono::steady_clock::now();
          eng.InputKey(c);
          auto snap = eng.GetSnapshot(0, 32);
          (void)snap.candidates.size();
          const auto t1 = std::chrono::steady_clock::now();
          const double ms =
              std::chrono::duration<double, std::milli>(t1 - t0).count();
          samples_ms.push_back(ms);
        }
      }
    }
    std::sort(samples_ms.begin(), samples_ms.end());
    const double p50 = samples_ms[samples_ms.size() * 50 / 100];
    const double p95 = samples_ms[samples_ms.size() * 95 / 100];
    const double p99 = samples_ms[samples_ms.size() * 99 / 100];
    std::printf("[BENCH] %-22s n=%zu  p50=%.4f ms  p95=%.4f ms  p99=%.4f ms\n",
                suite.label, samples_ms.size(), p50, p95, p99);
    assert(p95 < 3.0);
  }
  std::printf("[PASS] Test16_MultiModeLatencyBenchmark\n");
}

// -----------------------------------------------------------------------------
// Test 17: T9 Explicit Separator Preedit Visibility & Double Pinyin En Prefix Guard
// -----------------------------------------------------------------------------
void Test17_T9SeparatorPreeditAndDoublePinyinEnPrefix() {
  auto lex = BuildRichLexicon();
  const InputMode cmn = InputMode::kPinyin26;
  lex->AddWord(cmn, {"zao"}, "早", -1.1f);
  lex->AddWord(cmn, {"yao"}, "要", -1.0f);
  lex->AddWord(cmn, {"sha"}, "啥", -1.8f);
  lex->AddWord(cmn, {"shang"}, "上", -0.8f);
  lex->AddWord(cmn, {"zao", "shang"}, "早上", -0.9f);
  lex->AddWord(cmn, {"zao", "shang", "hao"}, "早上好", -0.7f);
  lex->AddWord(cmn, {"yao", "sha"}, "要啥", -2.2f);
  lex->AddWord(cmn, {"sang"}, "桑", -1.6f);
  lex->AddWord(cmn, {"chi"}, "吃", -1.5f);
  lex->AddEnglishWord("Nishinomiya", -1.0f);

  ImeEngine eng(lex);
  assert(eng.ConfigureForSchema("songyan_pinyin", /*is_t9_layout=*/true));

  // Unsplit 92674264426 -> 早上好 #1, preedit `zao shang hao`.
  eng.InputString("92674264426");
  auto s_clean = eng.GetSnapshot(0, 12);
  assert(FindCand(s_clean, "早上好") == 0);
  assert(s_clean.preedit == "zao shang hao");

  // Explicit `'` inside T9 MUST stay visible in preedit (`yao sha'ni hao`), never silently hidden!
  eng.Clear();
  eng.InputString("926742'64426");
  auto s_split = eng.GetSnapshot(0, 12);
  assert(s_split.preedit == "yao sha'ni hao");
  assert(s_split.preedit.find('\'') != std::string::npos);

  // Trailing explicit `'` MUST stay visible at the end of T9 preedit.
  eng.Clear();
  eng.InputString("926'");
  auto s_trail = eng.GetSnapshot(0, 12);
  assert(!s_trail.preedit.empty() && s_trail.preedit.back() == '\'');

  // Double Pinyin `nishi` (multi-syllable exact+prefix CJK) MUST NOT let predictive
  // English prefix completion `Nishinomiya` appear ahead of Chinese on `pos == 0`.
  eng.Clear();
  assert(eng.ConfigureForSchema("songyan_flypy", /*is_t9_layout=*/false));
  eng.InputString("nishi");
  auto s_dp = eng.GetSnapshot(0, 12);
  assert(FindCand(s_dp, "Nishinomiya") < 0);
  assert(!s_dp.candidates.empty());

  std::printf("[PASS] Test17_T9SeparatorPreeditAndDoublePinyinEnPrefix\n");
}

// -----------------------------------------------------------------------------
// Test 18: UserDB Commits Must Never Hijack Unrelated T9 Phrases (Sign/Scale Parity)
// -----------------------------------------------------------------------------
void Test18_UserCommitNeverHijacksUnrelatedT9Phrases() {
  auto lex = std::make_shared<InMemoryImeLexicon>();
  const InputMode cmn = InputMode::kPinyin26;
  // Use real RimeTableLexicon-scale negative log-probabilities (-5 .. -13).
  lex->AddWord(cmn, {"wo"}, "我", -4.8f);
  lex->AddWord(cmn, {"ni"}, "你", -5.2f);
  lex->AddWord(cmn, {"yao"}, "要", -6.1f);
  lex->AddWord(cmn, {"zao"}, "早", -7.3f);
  lex->AddWord(cmn, {"shang"}, "上", -4.2f);
  lex->AddWord(cmn, {"hao"}, "好", -4.6f);
  lex->AddWord(cmn, {"zao", "shang", "hao"}, "早上好", -8.48f);
  lex->AddWord(cmn, {"wan", "shang", "hao"}, "晚上好", -8.85f);
  lex->AddWord(cmn, {"yao", "sha"}, "要啥", -12.13f);
  lex->AddWord(cmn, {"ni", "hao"}, "你好", -6.74f);
  lex->AddWord(cmn, {"song", "yan"}, "送烟", -5.0f);
  lex->AddWord(cmn, {"song", "yan"}, "松烟", -10.0f);

  ImeEngine eng(lex);
  assert(eng.ConfigureForSchema("songyan_pinyin", /*is_t9_layout=*/true));

  // Commit `你好` 1x, then 19x more (= 20x total), plus single chars 20x each.
  for (int rep = 0; rep < 20; ++rep) {
    eng.Clear();
    eng.InputString("64426");
    auto s = eng.GetSnapshot(0, 8);
    const int idx = FindCand(s, "你好");
    assert(idx >= 0);
    assert(eng.SelectCandidate(static_cast<size_t>(idx)));
    if (rep == 0) {
      eng.Clear();
      eng.InputString("92674264426");
      auto after1 = eng.GetSnapshot(0, 12);
      assert(after1.candidates[0].text == "早上好");
      assert(after1.preedit == "zao shang hao");
      assert(FindCand(after1, "要啥你好") != 0);
    }
  }
  const auto syl_wo = LookupSyllableId(cmn, "wo");
  const auto syl_ni = LookupSyllableId(cmn, "ni");
  const auto syl_yao = LookupSyllableId(cmn, "yao");
  for (int rep = 0; rep < 20; ++rep) {
    lex->RecordCommit(cmn, "我", {syl_wo}, false);
    lex->RecordCommit(cmn, "你", {syl_ni}, false);
    lex->RecordCommit(cmn, "要", {syl_yao}, false);
  }

  // Even after 20x user commits of `你好` and single chars, `92674264426` MUST rank `早上好` #1!
  eng.Clear();
  eng.InputString("92674264426");
  auto s_t9 = eng.GetSnapshot(0, 12);
  assert(s_t9.candidates[0].text == "早上好");
  assert(s_t9.preedit == "zao shang hao");

  // Meanwhile `64426` (`ni hao`) STILL ranks `你好` #1 with `is_user_word == true`.
  eng.Clear();
  eng.InputString("64426");
  auto s_nh = eng.GetSnapshot(0, 8);
  assert(s_nh.candidates[0].text == "你好");
  assert(s_nh.candidates[0].is_user_word);

  // Rare homophone promotion: committing `松烟` (-10.0) promotes it to #1 over `送烟` (-5.0)
  // while keeping its score strictly negative.
  eng.Clear();
  assert(eng.ConfigureForSchema("songyan_pinyin", /*is_t9_layout=*/false));
  eng.InputString("songyan");
  auto s_sy0 = eng.GetSnapshot(0, 8);
  assert(s_sy0.candidates[0].text == "送烟");
  const int idx_sy = FindCand(s_sy0, "松烟");
  assert(idx_sy > 0);
  assert(eng.SelectCandidate(static_cast<size_t>(idx_sy)));

  eng.InputString("songyan");
  auto s_sy1 = eng.GetSnapshot(0, 8);
  assert(s_sy1.candidates[0].text == "松烟");
  assert(s_sy1.candidates[0].is_user_word);
  assert(s_sy1.candidates[0].score < 0.0f);

  std::printf("[PASS] Test18_UserCommitNeverHijacksUnrelatedT9Phrases\n");
}

// -----------------------------------------------------------------------------
// Test 19: T9 Long Sentence & Trailing-Digit Zero Keystroke Collapse
// -----------------------------------------------------------------------------
void Test19_T9LongSentenceZeroKeystrokeCollapse() {
  auto lex = BuildRichLexicon();
  lex->AddWord(InputMode::kT9NineKey, {"zao", "shang", "hao"}, "早上好", -0.7f);
  lex->AddWord(InputMode::kT9NineKey, {"wan", "shang", "hao"}, "晚上好", -1.4f);
  lex->AddWord(InputMode::kT9NineKey, {"xian", "zai"}, "现在", -0.9f);
  lex->AddWord(InputMode::kT9NineKey, {"qu"}, "去", -0.9f);
  lex->AddWord(InputMode::kT9NineKey, {"chi"}, "吃", -0.9f);
  lex->AddWord(InputMode::kT9NineKey, {"wan", "fan"}, "晚饭", -1.0f);
  lex->AddWord(InputMode::kT9NineKey, {"zao", "fan"}, "早饭", -1.1f);
  lex->AddWord(InputMode::kT9NineKey, {"mo"}, "没", -0.8f);
  lex->AddWord(InputMode::kT9NineKey, {"rong"}, "荣", -1.2f);
  lex->AddWord(InputMode::kT9NineKey, {"ni"}, "你", -0.7f);

  ImeEngine eng(lex);
  assert(eng.ConfigureForSchema("songyan_pinyin", /*is_t9_layout=*/true));

  // 1. Keystroke-by-keystroke typing of a 31-digit T9 sentence (> 10 digits) including
  // leading keys 4/5/7/8/9 on new syllables after pos 10: zero collapses allowed.
  const std::string sent = "9267426442696942692478244926326";
  for (size_t i = 0; i < sent.size(); ++i) {
    assert(eng.InputKey(sent[i]));
    auto snap = eng.GetSnapshot(0, 8);
    assert(!snap.candidates.empty());
    assert(snap.candidates[0].span_start == 0);
    assert(snap.candidates[0].span_end == i + 1);
    assert(snap.preedit != sent.substr(0, i + 1));
  }
  auto s_final = eng.GetSnapshot(0, 8);
  assert(s_final.candidates[0].text.find("早上好我现在去吃") == 0);

  // 2. Screenshot-style >10-digit T9 input with unparseable trailing digits (`...799`):
  // must retain a full-span candidate and readable preedit without flashing raw digits.
  eng.Clear();
  const std::string broken_t9 = "6676649676664967664666799";
  for (size_t i = 0; i < broken_t9.size(); ++i) {
    assert(eng.InputKey(broken_t9[i]));
    auto snap = eng.GetSnapshot(0, 8);
    assert(!snap.candidates.empty());
    assert(snap.candidates[0].span_start == 0);
    assert(snap.candidates[0].span_end == i + 1);
    assert(snap.preedit != broken_t9.substr(0, i + 1));
  }

  // A readable prefix must not consume the next key when corrections are off.
  eng.Clear();
  assert(eng.ConfigureForSchema("songyan_pinyin", /*is_t9_layout=*/false));
  ImeConfig cfg = eng.Config();
  cfg.enable_typo = false;
  eng.SetConfig(cfg);
  assert(eng.InputString("nihaov"));
  auto s_26 = eng.GetSnapshot(0, 8);
  assert(!s_26.candidates.empty());
  assert(s_26.candidates[0].text == "你好");
  assert(s_26.preedit == "ni hao v");
  std::string committed;
  assert(eng.SelectCandidate(0, &committed) && committed.empty());
  auto remaining = eng.GetSnapshot();
  assert(remaining.committed_prefix == "你好" && remaining.raw_input == "v");

  eng.Clear();
  assert(eng.InputString("v"));
  auto s_v = eng.GetSnapshot(0, 8);
  for (const auto& c : s_v.candidates) assert(!c.text.empty());
  assert(eng.InputKey('v'));
  auto s_vv = eng.GetSnapshot(0, 8);
  for (const auto& c : s_vv.candidates) assert(!c.text.empty());

  for (bool paired : {false, true}) {
    eng.Clear();
    assert(eng.ConfigureForSchema(paired ? "songyan_flypy" : "songyan_pinyin", false));
    cfg = eng.Config();
    cfg.enable_typo = false;
    eng.SetConfig(cfg);
    assert(eng.InputString(paired ? "niqhc" : "niqhao"));
    const auto choices = eng.GetSnapshot();
    assert(FindCand(choices, "你好") < 0);
    // The initial q may also have a valid reading of its own.
    const int ni = FindCand(choices, "你");
    assert(ni >= 0 && eng.SelectCandidate(ni, &committed) && committed.empty());
    remaining = eng.GetSnapshot();
    assert(remaining.committed_prefix == "你");
    assert(remaining.raw_input == (paired ? "qhc" : "qhao"));
    assert(eng.MoveCursor(1) && eng.Backspace());
    assert(eng.SelectCandidate(0, &committed) && committed == "你好");
  }

  eng.Clear();
  assert(eng.ConfigureForSchema("songyan_pinyin", true));
  cfg = eng.Config();
  cfg.enable_typo = false;
  eng.SetConfig(cfg);
  assert(eng.InputString("764426"));
  assert(FindCand(eng.GetSnapshot(), "你好") < 0);
  assert(eng.MoveCursor(1) && eng.Backspace());
  assert(eng.SelectCandidate(0, &committed) && committed == "你好");

  std::printf("[PASS] Test19_T9LongSentenceZeroKeystrokeCollapse\n");
}

void Test20_ExactPinyinWordEnding() {
  auto lex = std::make_shared<InMemoryImeLexicon>();
  const auto mode = InputMode::kPinyin26;
  lex->AddWord(mode, {"bao", "jia", "hu", "hang"}, "保驾护航", -1.f);
  lex->AddWord(mode, {"yu", "zhou", "shi", "tang"}, "渔舟食堂", -1.f);

  ImeEngine eng(lex);
  assert(eng.ConfigureForSchema("songyan_pinyin", false));
  // The tail can also start shorter readings (ta, tan). A complete
  // dictionary entry must work before any neural model is attached.
  auto commit = [&](const char* keys, const char* word) {
    eng.Clear();
    assert(eng.InputString(keys));
    assert(FindCand(eng.GetSnapshotFast(0, 5), word) == 0);
    std::string text;
    assert(eng.SelectCandidate(0, &text) && text == word);
  };
  commit("baojiahuhang", "保驾护航");
  commit("yu'zhou'shi'tang", "渔舟食堂");
  std::printf("[PASS] Test20_ExactPinyinWordEnding\n");
}

void Test21_RepeatedHomophoneChoice() {
  for (bool double_pinyin : {false, true}) {
    auto lex = std::make_shared<InMemoryImeLexicon>();
    const auto mode = InputMode::kPinyin26;
    lex->AddWord(mode, {"xiang", "qi"}, "想起", -3.f);
    lex->AddWord(mode, {"xiang", "qi"}, "象棋", -7.f);
    ImeEngine eng(lex, std::make_shared<MockLMScorer>());
    assert(eng.ConfigureForSchema(double_pinyin ? "songyan_flypy" : "songyan_pinyin", false));
    auto type = [&](const char* left = "") {
      eng.Clear();
      eng.SetContextLeft(left);
      assert(eng.InputString(double_pinyin ? "xlqi" : "xiangqi"));
      return eng.GetSnapshot();
    };
    for (int count = 0; count < 3; ++count) {
      auto s = type();
      assert(FindCand(s, "想起") == 0);
      int index = FindCand(s, "象棋");
      std::string text;
      assert(index > 0 && eng.SelectCandidate(size_t(index), &text) && text == "象棋");
    }
    assert(FindCand(type(), "象棋") == 0);
    assert(FindCand(type("突然"), "想起") == 0);
    eng.SetPrivacyGuard(true);
    assert(FindCand(type(), "想起") == 0);
    eng.SetPrivacyGuard(false);
    assert(FindCand(type(), "象棋") == 0);
    assert(eng.DeleteCandidate(0));
    assert(FindCand(type(), "想起") == 0);
  }
  std::printf("[PASS] Test21_RepeatedHomophoneChoice\n");
}

void Test22_RepairedRowKeepsTheTypedSyllables() {
  auto lex = std::make_shared<InMemoryImeLexicon>();
  const auto mode = InputMode::kPinyin26;
  lex->AddWord(mode, {"ni", "hao"}, "你好", -1.f);
  lex->AddWord(mode, {"ming", "tian"}, "明天", -1.f);
  lex->AddWord(mode, {"ni"}, "你", -1.f);
  lex->AddWord(mode, {"hao"}, "好", -1.f);
  ImeEngine eng(lex);
  assert(eng.ConfigureForSchema("songyan_pinyin", false));
  assert(eng.InputString("nihoamingtian"));
  auto s = eng.GetSnapshot(0, 8);
  assert(FindCand(s, "你好明天") == 0 && s.candidates[0].is_typo_repaired);
  assert(s.preedit == "ni hoa ming tian");
  std::printf("[PASS] Test22_RepairedRowKeepsTheTypedSyllables\n");
}

void Test23_OpeningInitialStaysInTheReading() {
  auto lex = std::make_shared<InMemoryImeLexicon>();
  const auto mode = InputMode::kPinyin26;
  lex->AddWord(mode, {"hao"}, "好", -4.f);
  lex->AddWord(mode, {"zhong"}, "中", -4.f);
  lex->AddWord(mode, {"guo"}, "国", -4.f);
  lex->AddWord(mode, {"zhong", "guo"}, "中国", -2.f);
  lex->AddWord(mode, {"yong"}, "用", -1.f);
  lex->AddWord(mode, {"de"}, "的", -1.f);
  lex->AddWord(mode, {"ya"}, "呀", -1.f);
  ImeEngine eng(lex);
  assert(eng.ConfigureForSchema("songyan_pinyin", false));
  assert(eng.InputString("hyongdeya"));
  auto s = eng.GetSnapshot(0, 8);
  assert(FindCand(s, "好用的呀") == 0 && FindCand(s, "用的呀") == 1);
  assert(s.preedit == "h yong de ya");
  // A repeated key and two swapped keys are still slips.
  eng.Clear();
  assert(eng.InputString("yyongdeya"));
  s = eng.GetSnapshot(0, 8);
  assert(FindCand(s, "用的呀") == 0);
  eng.Clear();
  assert(eng.InputString("hzongguo"));
  s = eng.GetSnapshot(0, 8);
  assert(FindCand(s, "中国") == 0);
  std::printf("[PASS] Test23_OpeningInitialStaysInTheReading\n");
}

// -----------------------------------------------------------------------------
// Test 24: ExactCjkReachMask Equivalence Against Reference DP
// -----------------------------------------------------------------------------
void Test24_ExactCjkReachMaskEquivalence() {
  const std::vector<std::string> cases = {
      "wo'yong'github",
      "xi'an'ni'hao",
      "'ni'hao'",
      "bangongshi",
      "jintiantianqibucuo",
      "niyoutbuezhanghaoshisha",
      "zhegeiphnoeshizhendema",
      "woyonggithubkandocker",
      "niyeyongcluadema",
      "womengoolgecloudtest",
  };
  for (const auto& input : cases) {
    FrontendOptions fopts;
    fopts.mode = InputMode::kPinyin26;
    fopts.enable_typo = true;
    fopts.enable_abbrev = true;
    const SyllableLattice lat = BuildSyllableLattice(input, fopts, {}, {});
    const size_t n = input.size();
    auto ref_is_covered = [&](size_t start, size_t end) -> bool {
      if (start >= end || end > n) return false;
      const size_t span = end - start;
      std::vector<bool> reach(span + 1, false);
      reach[0] = true;
      for (size_t off = 0; off < span; ++off) {
        if (!reach[off]) continue;
        const size_t p = start + off;
        if (input[p] == '\'') {
          reach[off + 1] = true;
          continue;
        }
        for (const auto& e : lat.edges[p]) {
          if (!e.is_exact) continue;
          if (e.end <= end) reach[e.end - start] = true;
        }
      }
      return reach[span];
    };
    for (size_t pos = 0; pos < n; ++pos) {
      const size_t max_en = std::min<size_t>(18, n - pos);
      const uint32_t mask = ExactCjkReachMask(lat, input, pos, max_en);
      assert((mask & 1u) != 0);
      for (size_t len = 1; len <= max_en; ++len) {
        const bool got = (mask & (1u << len)) != 0;
        const bool expected = ref_is_covered(pos, pos + len);
        assert(got == expected);
      }
    }
  }
  std::printf("[PASS] Test24_ExactCjkReachMaskEquivalence\n");
}

// -----------------------------------------------------------------------------
// Test 25: CSW Typo Recovery Parity & Bounded LookupEnglish Probe Budget
// -----------------------------------------------------------------------------
class CountingEnglishLexicon final : public IImeLexicon {
 public:
  explicit CountingEnglishLexicon(std::shared_ptr<InMemoryImeLexicon> inner)
      : inner_(std::move(inner)) {}

  void LookupWords(InputMode mode, const uint16_t* ids, size_t len, size_t max_results,
                   std::vector<LexiconEntry>& out) const override {
    inner_->LookupWords(mode, ids, len, max_results, out);
  }
  void LookupSingleChars(InputMode mode, uint16_t sid, size_t offset, size_t limit,
                         std::vector<LexiconEntry>& out, bool& has_more) const override {
    inner_->LookupSingleChars(mode, sid, offset, limit, out, has_more);
  }
  void LookupUserWords(InputMode mode, const uint16_t* ids, size_t len, size_t max_results,
                       std::vector<LexiconEntry>& out) const override {
    inner_->LookupUserWords(mode, ids, len, max_results, out);
  }
  void LookupEnglish(std::string_view key, bool folded_t9, bool exact_only, size_t max_results,
                     std::vector<EnglishEntry>& out) const override {
    ++english_calls;
    if (on_lookup_english) on_lookup_english(key, exact_only, english_calls);
    inner_->LookupEnglish(key, folded_t9, exact_only, max_results, out);
  }
  float LookupBigram(std::string_view prev_word, std::string_view cur_word) const override {
    return inner_->LookupBigram(prev_word, cur_word);
  }
  void RecordCommit(InputMode mode, std::string_view text,
                    const std::vector<uint16_t>& canonical_syllables, bool privacy_guard) override {
    inner_->RecordCommit(mode, text, canonical_syllables, privacy_guard);
  }
  std::string ConvertScript(std::string_view text) const override {
    return inner_->ConvertScript(text);
  }

  mutable size_t english_calls = 0;
  std::function<void(std::string_view, bool, size_t)> on_lookup_english;

 private:
  std::shared_ptr<InMemoryImeLexicon> inner_;
};

std::shared_ptr<InMemoryImeLexicon> BuildCSWTypoLexicon() {
  auto lex = BuildRichLexicon();
  const InputMode cmn = InputMode::kPinyin26;
  lex->AddWord(cmn, {"ye"}, "也", -0.9f);
  lex->AddWord(cmn, {"men"}, "们", -0.8f);
  lex->AddWord(cmn, {"wo", "men"}, "我们", -0.7f);
  lex->AddWord(cmn, {"zhe"}, "这", -0.9f);
  lex->AddWord(cmn, {"zhang", "hao"}, "账号", -1.1f);
  lex->AddWord(cmn, {"zhang"}, "账", -1.5f);
  lex->AddWord(cmn, {"sha"}, "啥", -1.5f);
  lex->AddWord(cmn, {"zhen"}, "真", -1.0f);
  lex->AddWord(cmn, {"de"}, "的", -0.4f);
  lex->AddWord(cmn, {"zhen", "de"}, "真的", -0.9f);
  lex->AddWord(cmn, {"ma"}, "吗", -0.7f);
  lex->AddWord(cmn, {"you"}, "有", -0.8f);
  lex->AddEnglishWord("YouTube", -1.5f);
  lex->AddEnglishWord("Google", -1.5f);
  lex->AddEnglishWord("iPhone", -1.5f);
  lex->AddEnglishWord("Claude", -1.6f);
  lex->AddEnglishWord("Twitter", -1.6f);
  lex->AddEnglishWord("cloud", -1.8f);
  lex->AddEnglishWord("test", -1.8f);
  return lex;
}

void Test25_CSWTypoParityAndProbeBudget() {
  auto counting_lex = std::make_shared<CountingEnglishLexicon>(BuildCSWTypoLexicon());
  ImeEngine eng(counting_lex);
  assert(eng.ConfigureForSchema("songyan_pinyin", false));

  struct TypoParityCase {
    const char* input;
    const char* expected_top1;
  };
  const TypoParityCase parity_cases[] = {
      {"niyoutbuezhanghaoshisha", "你YouTube账号是啥"},
      {"niyoutubzhanghaoshisha", "你YouTube账号是啥"},
      {"nigoolgezhanghaoshisha", "你Google账号是啥"},
      {"zhegeiphnoeshizhendema", "这个iPhone是真的吗"},
      {"niyeyongcluadema", "你也用Claude吗"},
  };
  for (const auto& tc : parity_cases) {
    eng.Clear();
    counting_lex->english_calls = 0;
    assert(eng.InputString(tc.input));
    const auto snap = eng.GetSnapshotFast(0, 16);
    assert(!snap.candidates.empty());
    assert(snap.candidates[0].text == tc.expected_top1);
    assert(counting_lex->english_calls < 250);
  }

  // Verify bounded LookupEnglish call counts per keystroke across broken 20-23 char inputs.
  const char* budget_inputs[] = {
      "niyoutbuezhanghaoshisha",
      "zhegeiphnoeshizhendema",
      "womengoolgecloudtest",
  };
  for (const char* seq : budget_inputs) {
    eng.Clear();
    for (const char* p = seq; *p != '\0'; ++p) {
      counting_lex->english_calls = 0;
      assert(eng.InputKey(*p));
      const auto snap = eng.GetSnapshotFast(0, 16);
      (void)snap;
      assert(counting_lex->english_calls < 250);
    }
  }
  std::printf("[PASS] Test25_CSWTypoParityAndProbeBudget\n");
}

// -----------------------------------------------------------------------------
// Test 26: Generation Abort During Typo Decode Leaves dirty_ True
// -----------------------------------------------------------------------------
void Test26_GenerationAbortDuringTypoDecode() {
  auto counting_lex = std::make_shared<CountingEnglishLexicon>(BuildCSWTypoLexicon());
  ImeEngine eng(counting_lex);
  assert(eng.ConfigureForSchema("songyan_pinyin", false));

  // Measure baseline call count for a complete decode first.
  assert(eng.InputString("niyoutbuezhanghaoshisha"));
  counting_lex->english_calls = 0;
  const auto full_snap = eng.GetSnapshotFast(0, 16);
  const size_t full_calls = counting_lex->english_calls;
  assert(!full_snap.candidates.empty() && full_snap.candidates[0].text == "你YouTube账号是啥");

  // Now simulate a concurrent keystroke bumping generation during the first typo probe.
  eng.Clear();
  assert(eng.InputString("niyoutbuezhanghaoshisha"));
  counting_lex->english_calls = 0;
  bool bumped = false;
  counting_lex->on_lookup_english = [&](std::string_view key, bool, size_t calls) {
    if (!bumped && key.size() >= 5 && calls >= 25) {
      bumped = true;
      eng.BumpGenerationHint();
    }
  };
  const auto aborted_snap = eng.GetSnapshotFast(0, 16);
  const size_t aborted_calls = counting_lex->english_calls;
  assert(bumped);
  assert(aborted_calls < full_calls);
  assert(aborted_snap.candidates.empty());

  // Without any new input mutation, dirty_ MUST remain true so the next GetSnapshotFast
  // decodes cleanly and returns the full repaired top-1 candidate.
  counting_lex->on_lookup_english = nullptr;
  counting_lex->english_calls = 0;
  const auto recovered_snap = eng.GetSnapshotFast(0, 16);
  assert(counting_lex->english_calls > 0);
  assert(!recovered_snap.candidates.empty());
  assert(recovered_snap.candidates[0].text == "你YouTube账号是啥");
  std::printf("[PASS] Test26_GenerationAbortDuringTypoDecode\n");
}

}  // namespace

int main() {
  Test0_LiveUserT9Bug_436943642();
  Test1_T9HighCollisionRecall();
  Test2_T9MultiPrefixChainedLock();
  TestT9PartialChoiceKeepsLaterReadings();
  Test3_T9BackspaceAndCursorTorture();
  TestUndoRestoresSpellingBoundary();
  Test4_T9All11FuzzyPresets();
  TestPhoneticAlternatives();
  Test5_UnboundedHomophonePagination();
  Test6_NeuralRescorerAndNextWordPredict();
  Test7_T9FoldedEnglishAndCSW();
  TestT9EnglishCollisionKeepsLeadingReading();
  Test8_OpenCCProvenancePreservation();
  Test9_PersonalLearningAndPrivacyGuard();
  Test10_CAbiSnapshotAndStress();
  Test11_Pinyin26FullAndSpatialTypo();
  Test12_DoublePinyinAll6Layouts();
  Test13_CantoneseJyutpingAndPackIsolation();
  Test14_NativeOneBreathCSWAllModes();
  Test15_FailClosedThirdPartySchemaBypass();
  Test16_MultiModeLatencyBenchmark();
  Test17_T9SeparatorPreeditAndDoublePinyinEnPrefix();
  Test18_UserCommitNeverHijacksUnrelatedT9Phrases();
  Test19_T9LongSentenceZeroKeystrokeCollapse();
  Test20_ExactPinyinWordEnding();
  Test21_RepeatedHomophoneChoice();
  Test22_RepairedRowKeepsTheTypedSyllables();
  Test23_OpeningInitialStaysInTheReading();
  Test24_ExactCjkReachMaskEquivalence();
  Test25_CSWTypoParityAndProbeBudget();
  Test26_GenerationAbortDuringTypoDecode();
  std::printf("ALL SONGYAN_IME TESTS PASSED.\n");
  return 0;
}
