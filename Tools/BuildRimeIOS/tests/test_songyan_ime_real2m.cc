// Original Songyan implementation; GPL-3.0-only (see repository LICENSE).
// Integration test with compiled songyan-pinyin tables and optional on-device weights.
// Set SONGYAN_SYLM to exercise the same v9 scoring path as the keyboard.
// Set SONGYAN_SYGR to check cold and repeated merged-key sentence selection.
// Link librime-lua with the deployed adapters to exercise mixed-language commits.
#include <algorithm>
#include <cassert>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <string>
#include <string_view>
#include <vector>

#include <rime_api.h>
#include <rime/context.h>
#include <rime/service.h>

#include "rime_bridge.h"
#include "songyan_ime_bridge.h"
#include "songyan_ime_syllables.h"
#include "songyan_lm.h"
#ifdef SONGYAN_IME_WITH_SYLM
#include "songyan_lm_rime.h"
#endif

namespace fs = std::filesystem;

namespace {

std::string EnvOrDefault(const char* name, const char* fallback) {
  const char* v = std::getenv(name);
  return (v != nullptr && v[0] != '\0') ? std::string(v) : std::string(fallback);
}

int FindCand(const SyImeSnapshot& s, std::string_view text) {
  for (size_t i = 0; i < s.candidate_count; ++i) {
    if (s.candidates[i].text && text == s.candidates[i].text) {
      return static_cast<int>(i);
    }
  }
  return -1;
}

int FindCandContains(const SyImeSnapshot& s, std::string_view sub) {
  for (size_t i = 0; i < s.candidate_count; ++i) {
    if (s.candidates[i].text && std::string_view(s.candidates[i].text).find(sub) != std::string_view::npos) {
      return static_cast<int>(i);
    }
  }
  return -1;
}

int FindRail(const SyImeSnapshot& s, std::string_view sp) {
  for (size_t i = 0; i < s.rail_options_count; ++i) {
    if (s.rail_options[i].spelling && sp == s.rail_options[i].spelling) {
      return static_cast<int>(i);
    }
  }
  return -1;
}

void PrintSummary(int id, const char* label, const SyImeSnapshot& s) {
  std::printf("[%02d] %-24s pre='%s' rail=[", id, label, s.preedit ? s.preedit : "");
  for (size_t i = 0; i < s.rail_options_count && i < 5; ++i) {
    if (i > 0) std::printf(",");
    std::printf("%s", s.rail_options[i].spelling);
  }
  std::printf("] top5=[");
  for (size_t i = 0; i < s.candidate_count && i < 5; ++i) {
    if (i > 0) std::printf(" | ");
    std::printf("%s", s.candidates[i].text);
  }
  std::printf("]\n");
}

SyImeSnapshot TypeAndFastSnap(SyImeEngine* eng, std::string_view keys, size_t limit = 24) {
  syime_clear(eng);
  for (char c : keys) {
    syime_input_key(eng, c, 0.0f, 0.0f);
  }
  SyImeSnapshot snap{};
  assert(syime_get_snapshot_fast(eng, 0, limit, &snap) == 1);
  return snap;
}

// Exercise Rime's own user dictionary without binding the native decoder.
void CheckPrivateRimeInput(RimeApi* api, RimeSessionId sid) {
  api->set_option(sid, "ascii_mode", False);
  auto type = [&] {
    api->clear_composition(sid);
    for (const char key : std::string_view("nihaoma")) assert(api->process_key(sid, key, 0));
  };
  auto find = [&](std::string_view word) {
    RimeCandidateListIterator iter{};
    int index = -1;
    if (api->candidate_list_begin(sid, &iter)) {
      for (int i = 0; i < 96 && api->candidate_list_next(&iter); ++i) {
        if (iter.candidate.text && word == iter.candidate.text) {
          index = i;
          break;
        }
      }
      api->candidate_list_end(&iter);
    }
    return index;
  };
  auto commit = [&] {
    for (const char* part : {"你", "耗", "马"}) {
      const int index = find(part);
      assert(index >= 0 && api->select_candidate(sid, size_t(index)));
    }
    RIME_STRUCT(RimeCommit, result);
    assert(api->get_commit(sid, &result) && std::string_view(result.text) == "你耗马");
    api->free_commit(&result);
  };
  type();
  assert(find("你耗马") < 0);
  rb_ime_set_privacy(sid, 1);
  assert(!*api->get_input(sid));
  type();
  rb_ime_set_privacy(sid, 1);
  commit();
  rb_ime_set_privacy(sid, 0);
  type();
  assert(find("你耗马") < 0);
  rb_ime_set_privacy(sid, 0);
  commit();
  // Backspace in another field must not undo the first field's learning.
  rb_ime_set_privacy(sid, 1);
  rb_ime_set_privacy(sid, 0);
  assert(!api->process_key(sid, 0xff08, 0));
  type();
  assert(find("你耗马") >= 0);
  rb_ime_set_privacy(sid, 1);
  type();
  assert(find("你耗马") < 0);
  rb_ime_set_privacy(sid, 0);
  assert(!*api->get_input(sid));
  type();
  assert(find("你耗马") >= 0);
  api->clear_composition(sid);
}

// Picking 打 must preserve the touch on the left edge of i towards u,
// even when an explicit separator follows the selected word.
void CheckTouchAfterSelection(SyImeEngine* eng, RimeSessionId sid) {
  assert(syime_bind_rime_session(eng, sid, 0));
  syime_clear(eng);
  for (char key : std::string_view("da'dianh")) assert(syime_input_key(eng, key, 0, 0));
  assert(syime_input_key(eng, 'i', -.49f, 0));
  assert(syime_input_key(eng, 'a', 0, 0));
  SyImeSnapshot snap{};
  auto choose = [&](const char* word) {
    assert(syime_get_snapshot_fast(eng, 0, 24, &snap));
    const int index = FindCand(snap, word);
    assert(index >= 0 && syime_select_candidate(eng, size_t(index)));
    syime_snapshot_free(&snap);
  };
  choose("打");
  assert(syime_get_snapshot_fast(eng, 0, 24, &snap));
  assert(FindCand(snap, "电话") >= 0);
  syime_snapshot_free(&snap);
  assert(syime_move_cursor(eng, 0));
  assert(syime_backspace(eng));
  choose("打");
  choose("电话");
  assert(syime_get_snapshot_fast(eng, 0, 1, &snap));
  assert(snap.commit_text && std::string_view(snap.commit_text) == "打电话");
  syime_snapshot_free(&snap);
  syime_set_context_left(eng, "");
}

// A class name learned in pieces can be longer than any single lookup.
void CheckLongPersonalPhrase(SyImeEngine* eng, RimeSessionId sid, bool numeric) {
  assert(syime_bind_rime_session(eng, sid, numeric));
  constexpr std::string_view goal = "北城二小三年五班";
  std::string separated = "bei'cheng'er'xiao'san'nian'wu'ban";
  if (numeric) {
    for (auto& key : separated)
      if (key != '\'') key = songyan::ime::LetterToT9Digit(key);
  }
  auto keys = separated;
  keys.erase(std::remove(keys.begin(), keys.end(), '\''), keys.end());
  auto rank = [&] {
    auto snap = TypeAndFastSnap(eng, keys);
    const int index = FindCand(snap, goal);
    syime_snapshot_free(&snap);
    return index;
  };
  const int before = rank();
  assert(before != 0);
  auto typed = TypeAndFastSnap(eng, separated);
  for (const auto* part : {"北", "城", "二", "小", "三", "年", "五", "班"}) {
    const int index = FindCand(typed, part);
    assert(index >= 0 && syime_select_candidate(eng, size_t(index)));
    syime_snapshot_free(&typed);
    assert(syime_get_snapshot_fast(eng, 0, 24, &typed));
  }
  assert(typed.commit_text && std::string_view(typed.commit_text) == goal);
  syime_snapshot_free(&typed);
  syime_set_context_left(eng, "");
  assert(rank() == 0);
  syime_clear(eng);
  assert(syime_bind_rime_session(eng, sid, numeric));
  assert(rank() == 0);
  syime_set_privacy(eng, 1);
  assert(rank() == before);
  syime_set_privacy(eng, 0);
  assert(rank() == 0 && syime_delete_candidate(eng, 0));
  assert(rank() == before);
  syime_clear(eng);
}

// An adjacent number can form a different valid syllable. Keep the exact
// readings first and allow a deliberate correction from the expanded menu.
// Ranking may put a completed or repaired row first while a syllable is still
// being typed. The spaces shown for the keys typed so far must not vanish.
void CheckSpacesWhileTyping(SyImeEngine* eng) {
  for (std::string_view words : {"zhe ge ye tai bo li zhen hao kan", "luo xia yu gu wu qi fei",
                                 "hou liang zi mi ma he duo mo tai zhi neng ti"}) {
    std::string keys;
    for (char c : words) {
      if (c == ' ') continue;
      keys += c;
      auto fast = TypeAndFastSnap(eng, keys);
      SyImeSnapshot ranked{};
      assert(syime_rescore_if_current(eng, fast.generation, 0, 24, &ranked) == 1);
      assert(keys.size() < 7 || std::strchr(ranked.preedit, ' '));
      syime_snapshot_free(&ranked);
      syime_snapshot_free(&fast);
    }
    auto done = TypeAndFastSnap(eng, keys);
    assert(done.preedit == words);
    syime_snapshot_free(&done);
  }
}

// A lone initial before full spellings stands for a word of its own. The reading
// without it can score higher but must not take the first place.
void CheckOpeningInitial(SyImeEngine* eng) {
  struct Input { const char* keys; const char* text; const char* preedit; };
  for (auto input : {Input{"hyongdeya", "好用的呀", "h yong de ya"},
                     Input{"hchideya", "好吃的呀", "h chi de ya"},
                     Input{"tbuzhidao", "他不知道", "t bu zhi dao"},
                     Input{"mguanxi", "没关系", "m guan xi"},
                     Input{"dbuqi", "对不起", "d bu qi"},
                     Input{"smeshihou", "什么时候", "s me shi hou"},
                     Input{"nnihao", "你好", "nni hao"},
                     Input{"hzongguo", "中国", "hzong guo"}}) {
    auto fast = TypeAndFastSnap(eng, input.keys);
    SyImeSnapshot ranked{};
    assert(syime_rescore_if_current(eng, fast.generation, 0, 24, &ranked) == 1);
    assert(FindCand(ranked, input.text) == 0);
    assert(std::string_view(ranked.preedit) == input.preedit);
    syime_snapshot_free(&ranked);
    syime_snapshot_free(&fast);
  }
}

void CheckKeypadRepairsWithoutModel(SyImeEngine* eng, RimeSessionId sid) {
  assert(syime_bind_rime_session(eng, sid, 1));
  auto choices = TypeAndFastSnap(eng, "68394");
  const int earlier = FindCand(choices, "学习");
  assert(earlier >= 0 && earlier < FindCand(choices, "女子"));
  syime_snapshot_free(&choices);

  choices = TypeAndFastSnap(eng, "74369435");
  const int index = FindCand(choices, "深圳");
  assert(index >= 5 && choices.candidates[index].is_typo_repaired);
  syime_snapshot_free(&choices);
  assert(syime_backspace(eng));
  assert(syime_input_key(eng, '5', 0, 0));
  assert(syime_lock_syllable(eng, "shen", 0, 4));
  assert(syime_get_snapshot_fast(eng, 0, 24, &choices));
  assert(FindCand(choices, "深圳") < 0);
  syime_snapshot_free(&choices);
  assert(syime_unlock_last(eng));
  assert(syime_get_snapshot_fast(eng, 24, 24, &choices));
  assert(choices.candidate_count);
  syime_snapshot_free(&choices);
  assert(syime_get_snapshot_fast(eng, 0, 24, &choices));
  assert(FindCand(choices, "深圳") == index);
  syime_snapshot_free(&choices);
  assert(syime_select_candidate(eng, index));
  assert(syime_get_snapshot_fast(eng, 0, 24, &choices));
  assert(choices.commit_text && std::string_view(choices.commit_text) == "深圳");
  syime_snapshot_free(&choices);

  // Confirming the first word must keep the same correction for the rest.
  choices = TypeAndFastSnap(eng, "92474369435");
  const int start = FindCand(choices, "在");
  assert(start >= 0 && syime_select_candidate(eng, size_t(start)));
  syime_snapshot_free(&choices);
  assert(syime_get_snapshot_fast(eng, 0, 24, &choices));
  const int city = FindCand(choices, "深圳");
  assert(city >= 5 && choices.candidates[city].is_typo_repaired);
  syime_snapshot_free(&choices);
  assert(syime_select_candidate(eng, size_t(city)));
  assert(syime_get_snapshot_fast(eng, 0, 1, &choices));
  assert(choices.commit_text && std::string_view(choices.commit_text) == "在深圳");
  syime_snapshot_free(&choices);
  syime_clear(eng);
}

// Expanding the same candidate menu must not change the words at later positions.
void CheckKeypadPaging(SyImeEngine* eng, RimeSessionId sid) {
  assert(syime_bind_rime_session(eng, sid, 1));
  auto read = [&](size_t limit) {
    auto page = TypeAndFastSnap(eng, "74369435", limit);
    std::vector<std::pair<std::string, uint16_t>> words;
    for (;;) {
      for (size_t i = 0; i < page.candidate_count; ++i)
        words.emplace_back(page.candidates[i].text, page.candidates[i].span_end);
      const bool more = page.has_more && page.candidate_count && words.size() < 96;
      syime_snapshot_free(&page);
      if (!more) break;
      assert(syime_get_snapshot_fast(eng, words.size(), limit, &page));
    }
    return words;
  };
  const auto full = read(96);
  assert(full.size() > 48 && read(24) == full);
  syime_clear(eng);
}

void CheckKeypadAcronym(SyImeEngine* eng, RimeSessionId sid) {
  assert(syime_bind_rime_session(eng, sid, 1));
  // AI shares 24 with 爱. Keep the Chinese candidate and allow selecting
  // just the abbreviation before the rest of the phrase.
  auto type = [&](std::string_view keys) {
    syime_clear(eng);
    for (const char key : keys) assert(syime_input_key(eng, key, 0, 0));
    // Acronyms are added after ranking when the model is active.
    SyImeSnapshot result{};
    assert(syime_get_snapshot(eng, 0, 24, &result));
    return result;
  };
  auto page = type("24669464");
  auto pick = [&](std::string_view text) {
    const int index = FindCand(page, text);
    assert(index >= 0 && syime_select_candidate(eng, size_t(index)));
    syime_snapshot_free(&page);
    assert(syime_get_snapshot(eng, 0, 24, &page));
  };
  assert(FindCand(page, "AI") > 0);
  pick("AI");
  assert(page.committed_prefix && std::string_view(page.committed_prefix) == "AI");
  assert(page.raw_input && std::string_view(page.raw_input) == "669464");
  syime_snapshot_free(&page);
  assert(syime_move_cursor(eng, 0) && syime_backspace(eng));
  assert(syime_move_cursor(eng, 8));
  assert(syime_get_snapshot(eng, 0, 24, &page));
  assert(page.raw_input && std::string_view(page.raw_input) == "24669464");
  pick("AI");
  pick("模型");
  assert(page.commit_text && std::string_view(page.commit_text) == "AI模型");
  syime_snapshot_free(&page);
  // Three different abbreviations map to the same keys.
  page = type("47");
  for (auto word : {"IP", "HR", "IQ"}) assert(FindCand(page, word) > 0);
  pick("IQ");
  assert(page.commit_text && std::string_view(page.commit_text) == "IQ");
  syime_snapshot_free(&page);
  syime_clear(eng);
}

void CheckPrivatePhrase(SyImeEngine* eng, RimeSessionId sid, bool numeric) {
  assert(syime_bind_rime_session(eng, static_cast<uintptr_t>(sid), numeric));
  auto has_custom_phrase = [&] {
    auto snap = TypeAndFastSnap(eng, numeric ? "948267482498" : "zhuanshuciyu");
    const bool visible = FindCand(snap, "自设短语样例") >= 0;
    syime_snapshot_free(&snap);
    return visible;
  };
  assert(has_custom_phrase());
  syime_set_privacy(eng, 1);
  assert(!has_custom_phrase());
  syime_set_privacy(eng, 0);
  assert(has_custom_phrase());
  const auto keys = numeric ? "6442662" : "nihaoma";
  auto find = [&](const char* text) {
    SyImeSnapshot s{};
    assert(syime_get_snapshot(eng, 0, 24, &s));
    const int index = FindCand(s, text);
    syime_snapshot_free(&s);
    return index;
  };
  auto query = [&] {
    syime_set_context_left(eng, "");
    auto typed = TypeAndFastSnap(eng, keys);
    syime_snapshot_free(&typed);
    return find("你号马");
  };
  auto assemble = [&] {
    assert(syime_lock_syllable(eng, "ni", 0, 2));
    assert(syime_lock_syllable(eng, "hao", 2, 5));
    assert(syime_lock_syllable(eng, "ma", 5, 7));
    for (const auto* part : {"你", "号", "马"}) {
      const int index = find(part);
      assert(index >= 0 && syime_select_candidate(eng, size_t(index)));
    }
  };
  // A field can become private before the keyboard binds its native decoder.
  rb_ime_set_privacy(sid, 1);
  assert(syime_bind_rime_session(eng, sid, numeric));
  assert(query() < 0);
  assemble();
  rb_ime_set_privacy(sid, 0);
  assert(syime_refresh_rime_options(eng, sid));
  assert(query() < 0);
  assemble();
  assert(query() >= 0);
  syime_set_privacy(eng, 1);
  assert(find("你号马") < 0);
  RimeApi* api = rime_get_api();
  const auto emoji = api->get_option(sid, "emoji");
  api->set_option(sid, "emoji", !emoji);
  assert(syime_refresh_rime_options(eng, sid));
  assert(query() < 0);
  api->set_option(sid, "emoji", emoji);
  assert(syime_refresh_rime_options(eng, sid));
  syime_set_privacy(eng, 0);
  const int restored = find("你号马");
  assert(restored >= 0 && syime_delete_candidate(eng, size_t(restored)));
  syime_clear(eng);
}

void CheckTermSelection(SyImeEngine* eng, std::string_view keys, std::string_view term,
                        size_t limit, const char* left = "", std::string_view retype = {}) {
  syime_set_context_left(eng, left);
  auto fast = TypeAndFastSnap(eng, keys, limit);
  SyImeSnapshot ranked{};
  assert(syime_rescore_if_current(eng, fast.generation, 0, limit, &ranked));
  const int index = FindCand(ranked, term);
  assert(index >= 0);
  syime_snapshot_free(&fast);
  syime_snapshot_free(&ranked);

  if (!retype.empty()) {
    const auto cut = keys.size() - retype.size();
    for (size_t i = cut; i < keys.size(); ++i) assert(syime_backspace(eng));
    SyImeSnapshot shorter{};
    assert(syime_get_snapshot(eng, 0, limit, &shorter));
    assert(std::string_view(shorter.raw_input) == keys.substr(0, cut));
    syime_snapshot_free(&shorter);
    for (size_t i = 0; i < retype.size(); ++i) {
      assert(syime_input_key(eng, retype[i], 0, 0));
      assert(syime_get_snapshot(eng, 0, limit, &ranked));
      if (i + 1 == retype.size()) assert(FindCand(ranked, term) == index);
      syime_snapshot_free(&ranked);
    }
  }
  assert(syime_select_candidate(eng, size_t(index)));

  SyImeSnapshot result{};
  assert(syime_get_snapshot_fast(eng, 0, 5, &result));
  assert(std::string_view(result.commit_text) == term);
  assert(std::string_view(result.raw_input).empty());
  syime_snapshot_free(&result);
  syime_set_context_left(eng, "");
}

// When the full reading matches a common word, an accidental combination
// of homophones shouldn't replace it at the front of the list.
void CheckExactTerm(SyImeEngine* eng, std::string_view keys, std::string_view term,
                    const char* left = "", std::string_view retype = {}) {
  const auto grammar = EnvOrDefault("SONGYAN_SYGR", "");
  if (grammar.empty()) return;
  assert(sylm_rime_load_grammar(grammar.c_str()) == 0);
  CheckTermSelection(eng, keys, term, 1, left, retype);
  sylm_rime_unload_grammar();
}

// Eight initials can take more than eight keystrokes.
void CheckLongInitialWord(SyImeEngine* eng) {
  syime_set_context_left(eng, "");
  auto typed = TypeAndFastSnap(eng, "zhdzhydsh", 5);
  const int index = FindCand(typed, "值得注意的是");
  assert(index >= 0);
  assert(std::string_view(typed.preedit) == "zh d zh y d sh");
  assert(syime_select_candidate(eng, size_t(index)));
  syime_snapshot_free(&typed);

  SyImeSnapshot result{};
  assert(syime_get_snapshot_fast(eng, 0, 5, &result));
  assert(std::string_view(result.commit_text) == "值得注意的是");
  assert(std::string_view(result.raw_input).empty());
  syime_snapshot_free(&result);
  syime_set_context_left(eng, "");
}

// Recover a sentence that has no whole-phrase entry for these initials.
void CheckInitialSentence(SyImeEngine* eng) {
  const auto grammar = EnvOrDefault("SONGYAN_SYGR", "");
  if (grammar.empty()) return;
  assert(sylm_rime_load_grammar(grammar.c_str()) == 0);
  syime_set_context_left(eng, "");
  // Learning the opening word must not disable sentence completion.
  auto word = TypeAndFastSnap(eng, "jintian", 5);
  const int today = FindCand(word, "今天");
  assert(today >= 0 && syime_select_candidate(eng, size_t(today)));
  syime_snapshot_free(&word);
  syime_set_context_left(eng, "");
  auto fast = TypeAndFastSnap(eng, "jttqzhbc", 5);
  SyImeSnapshot ranked{};
  assert(syime_rescore_if_current(eng, fast.generation, 0, 5, &ranked));
  const int index = FindCand(ranked, "今天天气真不错");
  assert(index >= 0);
  assert(std::string_view(ranked.raw_input) == "jttqzhbc");
  assert(syime_select_candidate(eng, size_t(index)));
  syime_snapshot_free(&fast);
  syime_snapshot_free(&ranked);

  SyImeSnapshot result{};
  assert(syime_get_snapshot_fast(eng, 0, 5, &result));
  assert(std::string_view(result.commit_text) == "今天天气真不错");
  assert(std::string_view(result.raw_input).empty());
  syime_snapshot_free(&result);

  // The unfinished part can consist entirely of initials.
  syime_set_context_left(eng, "");
  fast = TypeAndFastSnap(eng, "woxgndgdh");
  const int prefix = FindCand(fast, "我");
  assert(prefix >= 0 && syime_select_candidate(eng, size_t(prefix)));
  syime_snapshot_free(&fast);
  assert(syime_get_snapshot(eng, 0, 5, &ranked));
  const int suffix = FindCand(ranked, "想给你打个电话");
  assert(suffix >= 0 && syime_select_candidate(eng, size_t(suffix)));
  syime_snapshot_free(&ranked);
  assert(syime_get_snapshot_fast(eng, 0, 1, &result));
  assert(result.commit_text && std::string_view(result.commit_text) == "我想给你打个电话");
  syime_snapshot_free(&result);
  syime_set_context_left(eng, "");
  sylm_rime_unload_grammar();
}

// A user who types several fuzzy initials or finals should still be able
// to lock the first reading, then select the whole sentence in one step.
void CheckFuzzySentence(SyImeEngine* eng, RimeSessionId sid) {
  const auto grammar = EnvOrDefault("SONGYAN_SYGR", "");
  if (grammar.empty()) return;
  assert(sylm_rime_load_grammar(grammar.c_str()) == 0);
  SyImeConfig cfg{};
  cfg.schema_id = "songyan_pinyin";
  cfg.mode = SYIME_MODE_T9_NINE_KEY;
  cfg.allowed_packs = SYIME_PACK_CMN | SYIME_PACK_EN;
  cfg.enable_abbrev = cfg.enable_csw = 1;
  cfg.lm_weight = 0.55f;
  cfg.fuzzy_flags = songyan::ime::kFuzzyAll & ~songyan::ime::kFuzzyRL;
  syime_set_config(eng, &cfg);

  syime_set_context_left(eng, "");
  // Adding fuzzy suggestions must leave the literal first choice intact
  // when the user has disabled accidental-key correction.
  constexpr std::string_view goal = "认真检查今天的作业";
  const auto exact = songyan::ime::LettersToT9Digits("renzhenjianchajintiandezuoye");
  auto typed = TypeAndFastSnap(eng, exact);
  SyImeSnapshot literal{};
  assert(syime_rescore_if_current(eng, typed.generation, 0, 5, &literal));
  assert(FindCand(literal, goal) == 0);
  syime_snapshot_free(&typed);
  syime_snapshot_free(&literal);

  // An explicit prefix provides the same context as a word already in
  // the editor. Keep fuzzy readings available for the remaining keys.
  cfg.enable_typo = 1;
  syime_set_config(eng, &cfg);
  const auto dinner = songyan::ime::LettersToT9Digits("woxiangcicongqinghuoguo");
  auto sentence = TypeAndFastSnap(eng, dinner);
  syime_snapshot_free(&sentence);
  assert(syime_get_snapshot(eng, 0, 24, &sentence));
  const int prefix = FindCand(sentence, "我");
  assert(prefix >= 0 && syime_select_candidate(eng, size_t(prefix)));
  syime_snapshot_free(&sentence);
  assert(syime_get_snapshot(eng, 0, 24, &sentence));
  assert(FindCand(sentence, "想吃重庆火锅") == 0);
  syime_snapshot_free(&sentence);
  assert(syime_select_candidate(eng, 0));
  assert(syime_get_snapshot_fast(eng, 0, 1, &sentence));
  assert(sentence.commit_text && std::string_view(sentence.commit_text) == "我想吃重庆火锅");
  syime_snapshot_free(&sentence);
  syime_set_context_left(eng, "");

  cfg.fuzzy_flags = songyan::ime::kFuzzyEnEng | songyan::ime::kFuzzyZhZ | songyan::ime::kFuzzyChC;
  syime_set_config(eng, &cfg);
  const auto keys = songyan::ime::LettersToT9Digits("rengzengjiancajintiandezuoye");
  auto fast = TypeAndFastSnap(eng, keys);
  SyImeSnapshot ranked{};
  assert(syime_rescore_if_current(eng, fast.generation, 0, 5, &ranked));
  syime_snapshot_free(&fast);
  assert(FindCand(ranked, goal) >= 0);
  assert(songyan::ime::LettersToT9Digits(ranked.preedit) == keys);
  const int i = FindRail(ranked, "ren");
  assert(i >= 0);
  const auto& option = ranked.rail_options[i];
  assert(option.span_end == 4);
  assert(syime_lock_syllable(eng, option.spelling, option.span_start, option.span_end));
  syime_snapshot_free(&ranked);
  SyImeSnapshot locked{};
  assert(syime_get_snapshot(eng, 0, 5, &locked));
  const int index = FindCand(locked, goal);
  assert(index >= 0 && syime_select_candidate(eng, size_t(index)));
  syime_snapshot_free(&locked);
  SyImeSnapshot result{};
  assert(syime_get_snapshot_fast(eng, 0, 5, &result));
  assert(std::string_view(result.commit_text) == goal && !*result.raw_input);
  syime_snapshot_free(&result);

  // A word learned in the middle must not hide the other fuzzy readings.
  syime_set_context_left(eng, "");
  auto today = TypeAndFastSnap(eng, songyan::ime::LettersToT9Digits("jintian"));
  const int day = FindCand(today, "今天");
  assert(day >= 0 && syime_select_candidate(eng, size_t(day)));
  syime_snapshot_free(&today);
  syime_set_context_left(eng, "");
  fast = TypeAndFastSnap(eng, keys);
  assert(syime_rescore_if_current(eng, fast.generation, 0, 24, &ranked));
  syime_snapshot_free(&fast);
  const int restored = FindCand(ranked, goal);
  assert(restored >= 0 && syime_select_candidate(eng, size_t(restored)));
  syime_snapshot_free(&ranked);
  assert(syime_get_snapshot_fast(eng, 0, 1, &result));
  assert(std::string_view(result.commit_text) == goal);
  syime_snapshot_free(&result);

  // Extra fuzzy readings should not push a complete phrase off the
  // first page. Check the same selection after retyping the ending.
  assert(syime_bind_rime_session(eng, static_cast<uintptr_t>(sid), 0));
  cfg.mode = SYIME_MODE_PINYIN_26;
  cfg.fuzzy_flags = songyan::ime::kFuzzyAll & ~songyan::ime::kFuzzyRL;
  syime_set_config(eng, &cfg);
  CheckTermSelection(eng, "zegewenjianxiazaiyihouyaojiancayixiahaxizi",
                     "这个文件下载以后要检查一下哈希值", 1, "", "haxizi");
  CheckTermSelection(eng, "fualeyigezoumobasufangcedidasaoleyibian",
                     "花了一个周末把书房彻底打扫了一遍", 1, "", "yibian");
  sylm_rime_unload_grammar();
  assert(syime_bind_rime_session(eng, static_cast<uintptr_t>(sid), 1));
}

// A learned word should remain selectable in pieces after both readings
// are confirmed, even if the first character was originally on a later page.
void CheckLearnedWordInPieces(SyImeEngine* eng) {
  CheckTermSelection(eng, "shijie", "世界", 24);
  auto menu = TypeAndFastSnap(eng, "shijie");
  for (auto reading : {"shi", "jie"}) {
    const int i = FindRail(menu, reading);
    assert(i >= 0);
    const auto& option = menu.rail_options[i];
    assert(syime_lock_syllable(eng, option.spelling, option.span_start, option.span_end));
    syime_snapshot_free(&menu);
    assert(syime_get_snapshot(eng, 0, 24, &menu));
  }
  auto pick = [&](std::string_view part) {
    const int i = FindCand(menu, part);
    assert(i >= 0 && syime_select_candidate(eng, size_t(i)));
    syime_snapshot_free(&menu);
    assert(syime_get_snapshot(eng, 0, 24, &menu));
  };
  pick("世");
  assert(std::string_view(menu.raw_input) == "jie");
  pick("界");
  assert(std::string_view(menu.commit_text) == "世界" && std::string_view(menu.raw_input).empty());
  syime_snapshot_free(&menu);
  syime_set_context_left(eng, "");
}

void CheckPartialReadingLock(SyImeEngine* eng) {
  auto s = TypeAndFastSnap(eng, "6464264");
  for (const auto* reading : {"min", "hang"}) {
    const int index = FindRail(s, reading);
    assert(index >= 0);
    const auto& option = s.rail_options[index];
    assert(syime_lock_syllable(eng, option.spelling, option.span_start, option.span_end));
    syime_snapshot_free(&s);
    assert(syime_get_snapshot(eng, 0, 24, &s));
  }
  auto choose = [&](std::string_view word) {
    const int index = FindCand(s, word);
    assert(index >= 0 && syime_select_candidate(eng, index));
    syime_snapshot_free(&s);
    assert(syime_get_snapshot(eng, 0, 24, &s));
  };
  choose("民");
  assert(std::string_view(s.raw_input) == "4264" && std::string_view(s.preedit) == "民 hang");
  assert(FindCand(s, "刚") < 0);
  choose("航");
  assert(std::string_view(s.commit_text) == "民航");
  syime_snapshot_free(&s);
  syime_set_context_left(eng, "");
}

void CheckInt4GroupSize() {
  // One 64-wide layer, no vocabulary beyond the byte tokens. Leave enough
  // room for every scale layout so truncation cannot explain a rejection.
  const auto loads = [](uint32_t version, uint32_t flags, uint32_t group) {
    std::vector<uint32_t> file(65536 / sizeof(uint32_t), 0);
    const uint32_t header[] = {
        0, version, 260, 64, 1, 1, 1, 64, 16, flags, 0, 0,
        128, 0, 520, 0, 704, 0, 0, group};
    std::memcpy(file.data(), header, sizeof(header));
    std::memcpy(file.data(), "SYLM", 4);
    const float norms[] = {10000.0f, 1e-5f};
    std::memcpy(file.data() + 10, norms, sizeof(norms));
    auto* f = std::tmpfile();
    assert(f);
    assert(std::fwrite(file.data(), sizeof(uint32_t), file.size(), f) == file.size());
    assert(std::fflush(f) == 0);
    auto* model = sylm_model_load_fd(fileno(f));
    std::fclose(f);
    if (!model) return false;
    sylm_model_free(model);
    return true;
  };
  constexpr uint32_t int4 = 1u << 3;
  assert(loads(2, int4, 0));
  assert(loads(2, int4, 32));
  assert(!loads(2, int4, 16));
  assert(!loads(2, int4, 64));
  assert(loads(2, 0, 16));
  assert(loads(1, 0, 0));
}

// Repeatedly correcting a sentence without committing must score the same
// choices as entering the final spelling in a fresh keyboard.
void CheckRevisedSentence(sylm_model_t* model) {
  auto* editing = sylm_session_create(model);
  auto* fresh = sylm_session_create(model);
  const char* context = "今天下班以后";
  for (auto* s : {editing, fresh})
    assert(sylm_session_set_context(s, context, std::strlen(context)) > 0);

  const char* changes[] = {"我想先去", "我们一起去", "要不要去", "去附近的", "请你带我去",
                           "我打算去", "我得赶去", "还是一起去", "我先去", "大家都去"};
  const char* places[] = {"楼下的机厅玩", "商场里买东西", "公园跑步", "公司拿资料",
                          "车站接朋友", "地铁站坐车", "银行取钱", "学校接孩子"};
  float score[8]{};
  const char* original[] = {"今晚去机厅", "今晚去大厅", "今天去机厅"};
  float first[3]{};
  assert(sylm_score_candidates(editing, original, 3, first, 0) == 0);
  for (auto* prefix : changes) {
    std::string input[8];
    const char* words[8];
    for (int i = 0; i < 8; ++i) {
      input[i] = std::string(prefix) + places[i];
      words[i] = input[i].c_str();
    }
    assert(sylm_score_candidates(editing, words, 8, score, 0) == 0);
  }
  // Returning to the original spelling must reproduce the first scores,
  // even if intervening edits reclaimed its candidate prefixes.
  assert(sylm_score_candidates(editing, original, 3, score, 0) == 0);
  for (int i = 0; i < 3; ++i) assert(score[i] == first[i]);
  sylm_session_set_cancel_callback(editing, [](const void*) { return 1; }, nullptr);
  assert(sylm_score_candidates(editing, original, 3, score, 0) != 0);
  sylm_session_set_cancel_callback(editing, nullptr, nullptr);
  const char* reversed[] = {original[2], original[1], original[0]};
  assert(sylm_score_candidates(editing, reversed, 3, score, 1) == 0);
  for (int i = 0; i < 3; ++i) assert(std::abs(score[i] * 5 - first[2 - i]) < 0.001f);

  const char* final[] = {"大家都去公园跑步", "大家都去地铁站坐车", "要不要去附近的机厅玩"};
  float truth[3]{};
  assert(sylm_score_candidates(editing, final, 3, score, 0) == 0);
  assert(sylm_score_candidates(fresh, final, 3, truth, 0) == 0);
  for (int i = 0; i < 3; ++i) assert(std::abs(score[i] - truth[i]) < 0.001f);
  const char* next = "附近新开了一家";
  for (auto* s : {editing, fresh})
    assert(sylm_session_set_context(s, next, std::strlen(next)) > 0);
  assert(sylm_score_candidates(fresh, original, 3, truth, 0) == 0);
  assert(sylm_score_candidates(editing, original, 3, score, 0) == 0);
  for (int i = 0; i < 3; ++i) assert(std::abs(score[i] - truth[i]) < 0.001f);
  sylm_session_free(editing);
  sylm_session_free(fresh);
}

// Long readings with different initial words must keep the same scores
// whether they fit together in one prefix cache or arrive in separate pages.
void CheckDivergentSentences(sylm_model_t* model) {
  auto* all = sylm_session_create(model);
  auto* pages = sylm_session_create(model);
  const std::string context = "明天";
  for (auto* session : {all, pages})
    assert(sylm_session_set_context(session, context.data(), context.size()) > 0);
  std::vector<std::string> sentences;
  for (auto* who : {"我", "你", "他", "她", "咱们", "大家", "同学", "朋友",
                    "老师", "邻居", "哥哥", "妹妹", "爸爸", "妈妈"}) {
    sentences.push_back(std::string(who) +
        "打算下班以后先去一趟超市买点水果再到地铁站接从外地过来参加婚礼的亲戚");
  }
  std::vector<const char*> words;
  for (auto& s : sentences) words.push_back(s.c_str());
  words.push_back(words.front());
  std::vector<float> scores(words.size()), reference(words.size());
  for (int normalized : {0, 1}) {
    assert(sylm_score_candidates(all, words.data(), words.size(), scores.data(), normalized) == 0);
    for (size_t i = 0; i < words.size(); i += 3)
      assert(sylm_score_candidates(pages, words.data() + i, 3, reference.data() + i, normalized) == 0);
    for (size_t i = 0; i < words.size(); ++i)
      assert(std::abs(scores[i] - reference[i]) < 0.001f);
  }
  sylm_session_free(pages);
  sylm_session_free(all);
}

void CheckCommittedAsciiWord(sylm_model_t* model) {
  auto* session = sylm_session_create(model);
  assert(session);
  for (const char* text : {"我刚提交了 PR", "我说的是 CPU", "打开 GitHub"}) {
    assert(sylm_session_set_context(session, text, std::strlen(text)) > 0);
    sylm_prediction_t before[8]{}, after[8]{}, completions[8]{};
    const int n = sylm_predict_next(session, 4, 2, 8, before);
    assert(n > 0);
    for (int i = 0; i < n; ++i) {
      const unsigned char c = before[i].text[0];
      assert(c && !(c >= 'a' && c <= 'z') && !(c >= 'A' && c <= 'Z') &&
             !(c >= '0' && c <= '9') && c != '_');
    }
    // Looking up a partial word must not turn the committed word into a prefix.
    assert(sylm_complete_prefix(session, "ref", 3, 2, 8, completions) > 0);
    assert(sylm_predict_next(session, 4, 2, 8, after) == n);
    for (int i = 0; i < n; ++i) assert(std::strcmp(before[i].text, after[i].text) == 0);
  }
  sylm_session_free(session);
}

void CheckInterruptedPrediction(sylm_model_t* model) {
  auto* reference = sylm_session_create(model);
  auto* resumed = sylm_session_create(model);
  assert(reference && resumed);
  const char* old_text = "今天早上我打算去";
  const char* new_text = "今天早上我想在家休息一下";
  for (auto* s : {reference, resumed})
    assert(sylm_session_set_context(s, old_text, std::strlen(old_text)) > 0);
  const auto cancel = [](const void*) -> int { return 1; };
  sylm_session_set_cancel_callback(resumed, cancel, nullptr);
  assert(sylm_session_set_context(resumed, new_text, std::strlen(new_text)) < 0);
  sylm_session_set_cancel_callback(resumed, nullptr, nullptr);
  for (auto* s : {reference, resumed})
    assert(sylm_session_set_context(s, new_text, std::strlen(new_text)) > 0);
  sylm_prediction_t a[8]{}, b[8]{};
  sylm_session_set_cancel_callback(resumed, cancel, nullptr);
  assert(sylm_predict_next(resumed, 4, 2, 8, b) == 0);
  const char* words[] = {"明天见", "明天再说", "好好休息"};
  float scores[3]{};
  assert(sylm_score_candidates(resumed, words, 3, scores, 0) != 0);
  sylm_session_set_cancel_callback(resumed, nullptr, nullptr);
  const int count = sylm_predict_next(reference, 4, 2, 8, a);
  assert(count > 0 && sylm_predict_next(resumed, 4, 2, 8, b) == count);
  for (int i = 0; i < count; ++i) assert(std::strcmp(a[i].text, b[i].text) == 0);
  float expected[3]{};
  assert(sylm_score_candidates(reference, words, 3, expected, 0) == 0);
  assert(sylm_score_candidates(resumed, words, 3, scores, 0) == 0);
  for (int i = 0; i < 3; ++i) assert(std::abs(expected[i] - scores[i]) < 0.001f);
  // Backspacing through a long draft must show the same suggestions as
  // reopening the editor at the identical cursor position.
  const std::string prefix = "今天下班以后我们准备先去超市买点水果，路过地铁站时想起来还有一份文件落在公司，";
  const std::string draft = prefix + "打算回去取一下再去附近那家新开的商场逛逛，顺便看看楼上的游戏机厅"
                                     "还有没有上次一起玩过的那台机器";
  for (const auto* tail : {"打", "打算", "打算回去取一下再"}) {
    const std::string before_cursor = prefix + tail;
    sylm_session_trim_memory(reference);
    assert(sylm_session_set_context(reference, before_cursor.data(), before_cursor.size()) > 0);
    assert(sylm_session_set_context(resumed, draft.data(), draft.size()) > 0);
    assert(sylm_session_set_context(resumed, before_cursor.data(), before_cursor.size()) > 0);
    const int next = sylm_predict_next(reference, 4, 2, 8, a);
    assert(next > 0 && sylm_predict_next(resumed, 4, 2, 8, b) == next);
    for (int i = 0; i < next; ++i) assert(std::strcmp(a[i].text, b[i].text) == 0);
  }
  sylm_session_free(resumed);
  sylm_session_free(reference);
}

// A source-only dictionary does not include the keyboard's deployed adapters.
// Use their actual identifiers and spelling rules whenever they are available.
void CheckMergedKeySelection(RimeApi* api, const fs::path& build) {
  for (const auto& entry : fs::directory_iterator(build)) {
    const auto schema = entry.path().stem();
    if (entry.path().extension() != ".yaml" || schema.extension() != ".schema") continue;
    const auto id = schema.stem().string();
    if (id.rfind("keyboard_", 0) != 0) continue;
    const auto suffix = id.substr(id.size() - 3);
    const bool is14 = suffix == "_14";
    if (!is14 && suffix != "_18") continue;
    RimeConfig cfg{};
    assert(api->schema_open(id.c_str(), &cfg));
    const char* source = api->config_get_cstring(&cfg, "keyboard_adapter/source_schema");
    const bool pinyin = source && std::strcmp(source, "songyan_pinyin") == 0;
    const bool flypy = source && std::strcmp(source, "songyan_flypy") == 0;
    const bool microsoft = source && std::strcmp(source, "songyan_mspy") == 0;
    const bool pairs = flypy || microsoft || (source && std::strcmp(source, "songyan_double_pinyin") == 0);
    api->config_close(&cfg);
    if (!pinyin && !pairs) continue;
    const auto sid = api->create_session();
    assert(sid && api->select_schema(sid, id.c_str()));
    api->set_option(sid, "ascii_mode", False);
    auto pick = [&](std::string_view input, std::string_view expected, int max_rank,
                    std::string_view exact = {}, bool retype = false) {
      for (const char key : input) assert(api->process_key(sid, key, 0));
      if (retype) {
        assert(api->process_key(sid, 0xff08, 0));  // Backspace
        assert(api->process_key(sid, 'b', 0));
      }
      RimeContext ctx{};
      RIME_STRUCT_INIT(RimeContext, ctx);
      assert(api->get_context(sid, &ctx));
      const int count = std::min(max_rank, ctx.menu.num_candidates);
      int slot = 0;
      bool saw_exact = exact.empty();
      while (slot < count && expected != ctx.menu.candidates[slot].text) {
        if (exact == ctx.menu.candidates[slot].text) saw_exact = true;
        ++slot;
      }
      api->free_context(&ctx);
      assert(saw_exact && slot < count);
      assert(api->select_candidate(sid, slot));
    };
    auto committed = [&](std::string_view expected) {
      RimeCommit commit{};
      RIME_STRUCT_INIT(RimeCommit, commit);
      assert(api->get_commit(sid, &commit));
      assert(commit.text && expected == commit.text);
      api->free_commit(&commit);
    };
    auto select = [&](std::string_view input, std::string_view expected, int max_rank = 1,
                      std::string_view exact = {}, bool retype = false) {
      pick(input, expected, max_rank, exact, retype);
      committed(expected);
    };
    if (microsoft) {
      // A final initial still belongs to the next syllable, but swapping
      // the two keys after ing should recover the complete word.
      select(is14 ? "m;tmj" : "m;rmj", "明天见");
      select(is14 ? "m;mt" : "m;mr", "明天");
    }
    if (pairs) {
      // The transposition of the initial pair is also valid input.
      const auto keys = is14 ? "audmqu" : "sismqi";
      select(keys, "充电器", 5, "四点起");
    } else {
      select(is14 ? "cgumem" : "xhumwm", "出门");
      select(is14 ? "gcumeb" : "hxumwb", "出门");
      select(is14 ? "tbgzgu" : "rbfzhi", "通知");
      select(is14 ? "cgumem" : "xhumwm", "出门", 1, {}, true);
    }
    if (api->find_module("lua")) {
      // The English segment breaks pure pinyin. A correction assembled from
      // weak fragments must not replace the exact mixed-language composition.
      const std::string open = pinyin ? (is14 ? "dajau" : "sajai")
                                    : flypy ? (is14 ? "dajd" : "sajs")
                                            : (is14 ? "dajl" : "sajl");
      select(open + (is14 ? "umeaaage" : "imwssafw"), "打开iMessage");
      if (pinyin) {
        // A real single-word correction still wins. On an ambiguous spelling,
        // both the intended mixed phrase and the Chinese repair remain usable.
        select(is14 ? "jogble" : "zuijibws", is14 ? "空了" : "最近的");
        select(is14 ? "eabgajua" : "wifisw", is14 ? "让大家" : "我国的", 5,
               is14 ? "让Skia" : "WiFi的");
#ifdef SONGYAN_IME_WITH_SYLM
        const auto grammar = EnvOrDefault("SONGYAN_SYGR", "");
        if (!grammar.empty()) {
          // The middle of this input fans out into thousands of grammar
          // queries. A warm mapping must display the same choices at every key.
          const char* keys = is14 ? "qodeauetag" : "wiswairraf";
          auto replay = [&] {
            std::vector<std::vector<std::string>> menus;
            for (char key : std::string_view(keys)) {
              assert(api->process_key(sid, key, 0));
              RimeContext ctx{};
              RIME_STRUCT_INIT(RimeContext, ctx);
              assert(api->get_context(sid, &ctx));
              auto& menu = menus.emplace_back();
              for (int j = 0; j < ctx.menu.num_candidates; ++j)
                menu.emplace_back(ctx.menu.candidates[j].text);
              api->free_context(&ctx);
            }
            api->clear_composition(sid);
            return menus;
          };
          assert(sylm_rime_load_grammar(grammar.c_str()) == 0);
          const auto cold = replay();
          assert(replay() == cold);
          assert(sylm_rime_load_grammar(grammar.c_str()) == 0);
          assert(replay() == cold);
          select(keys, "我的AirTag");
          sylm_rime_unload_grammar();
        }
        if (!is14) {
          // A partial phrase can look identical to the full typo repair.
          // Selecting the complete candidate must consume the last key too.
          const auto sylm = EnvOrDefault("SONGYAN_SYLM", "");
          if (!sylm.empty()) assert(sylm_rime_load_model(sylm.c_str()) == 0);
          select("shisify", "史蒂夫", 5);
          if (!sylm.empty() && !grammar.empty()) {
            assert(sylm_rime_load_grammar(grammar.c_str()) == 0);
            // A missing vowel in ni hao leaves the same text as an abbreviation.
            // An explicit boundary or complete final starts a separate syllable.
            sylm_rime_set_context("", 0);
            select("bihi", "你好", 5);
            for (const auto* input : {"bihaii", "bih'i"}) {
              sylm_rime_set_context("", 0);
              pick(input, "你好", 9);
              assert(api->select_candidate(sid, 0));
              committed("你好哦");
            }
            // A deliberate final initial can complete a strong term. Keep
            // the shorter repair selectable and remove accidental double taps.
            sylm_rime_set_context("", 0);
            select("buzhis", "不知", 2, "不知道");
            sylm_rime_set_context("", 0);
            select("yiuqis", "尤其是");
            sylm_rime_set_context("", 0);
            select("wababb", "晚安");
            sylm_rime_unload_grammar();
          }
          if (!sylm.empty()) sylm_rime_unload_model();
        }
#endif
      }
    }
    api->destroy_session(sid);
    std::printf("Merged %s: selection and commit PASS\n", id.c_str());
  }
}

}  // namespace

int main() {
  const std::string res_dir = EnvOrDefault("SONGYAN_REAL_DICT_DIR", "");
  if (res_dir.empty()) {
    std::fprintf(stderr, "Usage: SONGYAN_REAL_DICT_DIR=<compiled_songyan_pinyin_resources> %s\n",
                 "test_songyan_ime_real2m");
    return 1;
  }
  CheckInt4GroupSize();
  const std::string prebuilt_dir = res_dir + "/build";
  const std::string sylm = EnvOrDefault("SONGYAN_SYLM", "");

  if (!fs::exists(prebuilt_dir + "/songyan_pinyin.table.bin")) {
    std::fprintf(stderr, "Missing real compiled songyan_pinyin.table.bin in %s\n",
                 prebuilt_dir.c_str());
    return 1;
  }

  auto folder = (fs::temp_directory_path() / "songyan_ime.XXXXXX").string();
  const char* tmp = mkdtemp(folder.data());
  assert(tmp != nullptr);
  const fs::path usr_dir(tmp);
  {
    std::ofstream phrases(usr_dir / "custom_phrase.txt");
    phrases << "自设短语样例\tzhuanshuciyu\t10\n自设短语样例\t948267482498\t10\n";
    assert(phrases.good());
  }

  RimeApi* api = rime_get_api();
  RimeTraits traits{};
  RIME_STRUCT_INIT(RimeTraits, traits);
  traits.shared_data_dir = res_dir.c_str();
  const std::string usr_str = usr_dir.string();
  traits.user_data_dir = usr_str.c_str();
  traits.prebuilt_data_dir = prebuilt_dir.c_str();
  traits.app_name = "songyan_ime_real2m";
  const char* modules[] = {"default", "songyan_lm", nullptr, nullptr, nullptr};
  if (api->find_module("songyan_lm")) {
    size_t next = 2;
    if (api->find_module("t9_original")) modules[next++] = "t9_original";
    if (api->find_module("lua")) modules[next] = "lua";
    traits.modules = modules;
  }
  api->setup(&traits);
  api->initialize(&traits);

  RimeSessionId sid = api->create_session();
  assert(sid != 0);
  assert(api->select_schema(sid, "songyan_pinyin"));

  SyImeEngine* eng = syime_create_in_memory();
  assert(eng != nullptr);
  CheckTouchAfterSelection(eng, sid);
  CheckLongPersonalPhrase(eng, sid, false);
  CheckLongPersonalPhrase(eng, sid, true);
  if (fs::exists(res_dir + "/dicts/songyan_spelling.syki"))
    CheckKeypadRepairsWithoutModel(eng, sid);

  sylm_model_t* model = nullptr;
  sylm_session_t* session = nullptr;
  if (!sylm.empty()) {
    model = sylm_model_load_mmap(sylm.c_str());
    assert(model);
    CheckInterruptedPrediction(model);
    CheckCommittedAsciiWord(model);
    CheckRevisedSentence(model);
    CheckDivergentSentences(model);
    session = sylm_session_create(model);
    assert(session && syime_attach_sylm_session(eng, session) == 1);

    assert(syime_bind_rime_session(eng, static_cast<uintptr_t>(sid), /*is_t9=*/0) == 1);
    if (fs::exists(res_dir + "/dicts/songyan_spelling.syki")) CheckSpacesWhileTyping(eng);
    CheckOpeningInitial(eng);
    if (fs::exists(prebuilt_dir + "/songyan_pinyin.reverse.bin")) {
      auto suggestions = [&](const char* text, int start, int end) {
        char* raw = syime_copy_voice_choices_json(eng, sid, text, start, end, 8);
        std::string result = raw ? raw : "";
        std::free(raw);
        return result;
      };
      auto composing = TypeAndFastSnap(eng, "shenzhen");
      auto place = suggestions("🙂深真", 3, 4);
      assert(place.find(R"("replacement":"圳")") != std::string::npos);
      assert(place.find(R"("label":"深圳")") != std::string::npos);
      assert(suggestions("🙂深真", 1, 4).empty());
      assert(suggestions("ABC", 1, 2).empty());
      assert(suggestions("在", 0, 1).find("再") != std::string::npos);
      auto corrected = suggestions("医生挽救了他的声命", 7, 9);
      assert(corrected.find("生") != std::string::npos);
      assert(corrected.find("她") == std::string::npos && corrected.find("它") == std::string::npos);
      // An overlapping dictionary word can suggest replacing only the first
      // character of a correct phrase, leaving a meaningless second half.
      assert(sylm_rime_load_model(sylm.c_str()) == 0);
      sylm_rime_set_enabled(1);
      auto internship = suggestions("你有找过什么样的实习吗", 8, 10);
      assert(internship.find(R"("replacement":"食")") == std::string::npos);
      assert(internship.find(R"("replacement":"事")") == std::string::npos);
      assert(suggestions("你有找过什么样的食习吗", 8, 10).find(R"("replacement":"实")") !=
             std::string::npos);
      sylm_rime_unload_model();
      SyImeSnapshot after{};
      assert(syime_get_snapshot_fast(eng, 0, 24, &after));
      assert(after.generation == composing.generation);
      assert(std::string_view(after.preedit) == composing.preedit);
      assert(FindCand(after, "深圳") == FindCand(composing, "深圳"));
      syime_snapshot_free(&after);
      syime_snapshot_free(&composing);
      syime_set_privacy(eng, 1);
      assert(suggestions("深真", 1, 2).empty());
      syime_set_privacy(eng, 0);
      syime_clear(eng);
    }
    // Common terms should stay on the first page even when the initials
    // also spell a more likely sentence fragment.
    CheckTermSelection(eng, "yzm", "验证码", 5);
    CheckTermSelection(eng, "hxl", "候选栏", 5);

    // Reopening the dictionary after forgetting a word must not restore
    // its old preference on the very next selection.
    auto locate = [&] {
      syime_set_context_left(eng, "");
      auto fast = TypeAndFastSnap(eng, "yifu");
      SyImeSnapshot ranked{};
      assert(syime_rescore_if_current(eng, fast.generation, 0, 24, &ranked));
      const int index = FindCand(ranked, "依附");
      syime_snapshot_free(&ranked);
      syime_snapshot_free(&fast);
      assert(index >= 0);
      return size_t(index);
    };
    assert(syime_select_candidate(eng, locate()));
    const size_t after_one = locate();
    for (int i = 1; i < 8; ++i) assert(syime_select_candidate(eng, locate()));
    assert(syime_delete_candidate(eng, locate()));
    assert(syime_bind_rime_session(eng, static_cast<uintptr_t>(sid), 0));
    assert(syime_select_candidate(eng, locate()));
    assert(locate() == after_one);
    assert(syime_delete_candidate(eng, locate()));

    // A weaker pronunciation may add a choice, while a rare exact word
    // such as 配子 must still precede the alternative 配置.
    struct Reading { const char* keys; const char* exact; const char* alternative; };
    for (auto input : {Reading{"xinnei", "心内", "心累"}, Reading{"peizi", "配子", "配置"}}) {
      auto fast = TypeAndFastSnap(eng, input.keys);
      SyImeSnapshot ranked{};
      assert(syime_rescore_if_current(eng, fast.generation, 0, 24, &ranked));
      const int original = FindCand(ranked, input.exact);
      assert(original >= 0 && original < 5);
      assert(FindCand(ranked, input.alternative) > original);
      syime_snapshot_free(&ranked);
      syime_snapshot_free(&fast);
    }

    // A word chosen from the current phrase should provide the same
    // context as one already entered in the editor.
    syime_set_context_left(eng, "");
    auto phrase = TypeAndFastSnap(eng, "woxinnei");
    syime_snapshot_free(&phrase);
    assert(syime_get_snapshot(eng, 0, 24, &phrase));
    const int prefix = FindCand(phrase, "我");
    assert(prefix >= 0 && syime_select_candidate(eng, size_t(prefix)));
    syime_snapshot_free(&phrase);
    assert(syime_get_snapshot(eng, 0, 24, &phrase));
    const int exact = FindCand(phrase, "心内");
    const int alternative = FindCand(phrase, "心累");
    assert(exact >= 0 && alternative > exact);
    syime_snapshot_free(&phrase);
    assert(syime_select_candidate(eng, size_t(alternative)));
    assert(syime_get_snapshot_fast(eng, 0, 1, &phrase));
    assert(phrase.commit_text && std::string_view(phrase.commit_text) == "我心累");
    syime_snapshot_free(&phrase);
    syime_set_context_left(eng, "");
    syime_clear(eng);
  }

  // =========================================================================
  // GROUP A: 9-Key T9 Everyday & Anti-Hijack (Scenarios 01-16)
  // =========================================================================
  assert(syime_bind_rime_session(eng, static_cast<uintptr_t>(sid), /*is_t9=*/1) == 1);
  CheckPartialReadingLock(eng);
  // The digit sequence has many segmentations. The dictionary's exact
  // final syllables must be available without waiting for the model.
  {
    auto spelling = TypeAndFastSnap(eng, "98494267436424364748", 5);
    assert(FindCand(spelling, "最小生成树") == 0);
    assert(std::string_view(spelling.preedit) == "zui xiao sheng cheng shu");
    syime_snapshot_free(&spelling);
    if (session)
      CheckTermSelection(eng, "98494267436424364748", "最小生成树", 5, "", "748");
  }
  if (session) {
    CheckFuzzySentence(eng, sid);
    CheckExactTerm(eng, "9446364543944", "智能戒指");
    // A rare closing phrase must survive until the language model sees
    // its preceding words, even when the first page contains one result.
    CheckExactTerm(eng, "94294687262222948623422946624339438627842694",
                   "下周三爸爸准备把新买的衣服拿去干洗");
    // The same keys spell 那几件 and 那里叫. Let 快递 disambiguate them.
    CheckExactTerm(eng, "329269438664342648296548226365686254542658243432474264524",
                   "打完这通电话我就把门口那几件快递带上来");
    // Omitting the 7 in gong-si also permits a literal reading. Let the
    // model compare the repaired phrase against that competing sentence.
    CheckExactTerm(eng, "643264664494468942622438664324345348",
                   "你到公司以后先把合同发给客户");
    // Without the preceding date, shangwuhuiyi defaults to 商务会议.
    CheckExactTerm(eng, "742649848494", "上午会议", "本周五");
  }
  {
    // The English suffix completes the keys after ta, even though only
    // the longer tai has a continuation in the pinyin lattice.
    auto s = TypeAndFastSnap(eng, "82474663");
    assert(FindRail(s, "ta") >= 0 && FindRail(s, "tai") >= 0);
    syime_snapshot_free(&s);
    assert(syime_get_snapshot(eng, 0, 24, &s) == 1);
    const int index = FindRail(s, "ta");
    assert(index >= 0 && FindRail(s, "tai") >= 0);
    const auto& ta = s.rail_options[index];
    assert(syime_lock_syllable(eng, ta.spelling, ta.span_start, ta.span_end) == 1);
    syime_snapshot_free(&s);
    assert(syime_get_snapshot(eng, 0, 24, &s) == 1);
    assert(FindCand(s, "他iPhone") >= 0);
    syime_snapshot_free(&s);
    assert(syime_unlock_last(eng) == 1);
    assert(syime_get_snapshot(eng, 0, 24, &s) == 1);
    assert(FindRail(s, "ta") >= 0 && FindRail(s, "tai") >= 0);
    syime_snapshot_free(&s);
  }
  {
    if (session) {
      // A cancelled dictation releases the shared KV workspace without
      // changing the editor text. The very next key must still see the prefix.
      syime_set_context_left(eng, "楼下有家游戏");
      auto choices = [&] {
        auto fast = TypeAndFastSnap(eng, "548464");
        SyImeSnapshot ranked{};
        assert(syime_rescore_if_current(eng, fast.generation, 0, 24, &ranked) == 1);
        assert(FindRail(ranked, "ji") >= 0);
        assert(FindCand(ranked, "机厅") >= 0);
        std::vector<std::string> words;
        for (size_t i = 0; i < ranked.candidate_count; ++i) {
          words.emplace_back(ranked.candidates[i].text);
        }
        syime_snapshot_free(&fast);
        syime_snapshot_free(&ranked);
        return words;
      };
      const auto before = choices();
      assert(!before.empty() && before.front() != "living");
      sylm_session_trim_memory(session);
      assert(choices() == before);
      syime_set_context_left(eng, "");

      if (fs::exists(res_dir + "/dicts/songyan_spelling.syki")) {
        // Both an adjacent-key error and a real brand can look like an
        // English word inside a Chinese sentence on the initial pass.
        // A whole dictionary term absent from the spelling shortlist
        // should stay on the first page after neural ranking.
        auto term = TypeAndFastSnap(eng, "983426742649264", 5);
        assert(FindCand(term, "余电上网") >= 0);
        syime_snapshot_free(&term);
        assert(syime_get_snapshot(eng, 0, 5, &term));
        assert(FindCand(term, "余电上网") >= 0);
        syime_snapshot_free(&term);

        // Confirming the opening character leaves the brand inside the
        // unfinished phrase, where it still needs room for its ending.
        {
          const auto keys = songyan::ime::LettersToT9Digits("zhetaijiqidecpuyizhizaimanzai");
          auto typed = TypeAndFastSnap(eng, keys);
          const int prefix = FindCand(typed, "这");
          assert(prefix >= 0 && syime_select_candidate(eng, size_t(prefix)));
          syime_snapshot_free(&typed);
          SyImeSnapshot mixed{};
          assert(syime_get_snapshot(eng, 0, 5, &mixed));
          const int suffix = FindCand(mixed, "台机器的CPU一直在满载");
          assert(suffix >= 0 && syime_select_candidate(eng, size_t(suffix)));
          syime_snapshot_free(&mixed);
          assert(syime_get_snapshot_fast(eng, 0, 1, &mixed));
          assert(std::string_view(mixed.commit_text) == "这台机器的CPU一直在满载");
          syime_snapshot_free(&mixed);
          syime_set_context_left(eng, "");
        }

        // The first page must keep a name selectable after a lowercase
        // collision, a stronger Chinese repair or a long Chinese suffix.
        struct MixedChoice { const char* spelling; const char* text; };
        for (const auto& input : {MixedChoice{"shanchucors", "删除CORS"},
                                  MixedChoice{"zhegegitbutaihaole", "这个Git不太好了"},
                                  MixedChoice{"zhetaijiqidecpuyizhizaimanzai", "这台机器的CPU一直在满载"}}) {
          const auto keys = songyan::ime::LettersToT9Digits(input.spelling);
          auto fast = TypeAndFastSnap(eng, keys);
          SyImeSnapshot mixed{};
          assert(syime_rescore_if_current(eng, fast.generation, 0, 5, &mixed));
          const int index = FindCand(mixed, input.text);
          assert(index >= 0 && syime_select_candidate(eng, size_t(index)));
          syime_snapshot_free(&mixed);
          syime_snapshot_free(&fast);
          assert(syime_get_snapshot_fast(eng, 0, 5, &mixed));
          assert(std::string_view(mixed.commit_text) == input.text);
          assert(std::string_view(mixed.raw_input).empty());
          syime_snapshot_free(&mixed);
          syime_set_context_left(eng, "");
        }

        // GPT and GPU fold to the same keys. Continuing into 帮忙 must
        // not push the already visible GPT reading out of the first 24.
        syime_clear(eng);
        for (const auto* part : {"tamenshuokeyiyonggpt", "bangm"}) {
          for (char key : songyan::ime::LettersToT9Digits(part))
            assert(syime_input_key(eng, key, 0.0f, 0.0f));
          SyImeSnapshot ranked{};
          assert(syime_get_snapshot(eng, 0, 24, &ranked));
          assert(FindCandContains(ranked, "他们说可以用GPT") >= 0);
          syime_snapshot_free(&ranked);
        }

        // Choosing a prefix must still allow a neighbor-key repair in the suffix.
        auto partial = TypeAndFastSnap(eng, "943434482882442653");
        const int prefix = FindCand(partial, "这个");
        assert(prefix >= 0 && syime_select_candidate(eng, size_t(prefix)));
        auto refresh_suffix = [&] {
          syime_snapshot_free(&partial);
          assert(syime_get_snapshot(eng, 0, 24, &partial));
        };
        refresh_suffix();
        assert(std::string_view(partial.committed_prefix) == "这个");
        assert(FindCand(partial, "就不太好了") == 0);
        assert(FindCand(partial, "Git不太好了") >= 0);

        // Editing the suffix should suspend automatic repair, even before
        // the next key is typed. Moving back to the end restores it.
        assert(syime_move_cursor(eng, 1));
        refresh_suffix();
        assert(FindCand(partial, "就不太好了") < 0);
        const size_t end = std::string_view(partial.raw_input).size();
        assert(syime_move_cursor(eng, end));
        refresh_suffix();
        assert(FindCand(partial, "就不太好了") == 0);

        assert(syime_move_cursor(eng, 1) && syime_backspace(eng));
        assert(syime_input_key(eng, '5', 0, 0));
        assert(syime_move_cursor(eng, end));
        refresh_suffix();
        const int liu = FindRail(partial, "liu");
        assert(liu >= 0);
        const auto& choice = partial.rail_options[liu];
        assert(syime_lock_syllable(eng, choice.spelling, choice.span_start, choice.span_end));
        refresh_suffix();
        assert(std::string_view(partial.committed_prefix) == "这个");
        assert(FindCand(partial, "就不太好了") < 0);
        assert(syime_unlock_last(eng));
        refresh_suffix();
        assert(FindCand(partial, "就不太好了") == 0);
        syime_snapshot_free(&partial);
        syime_clear(eng);

        auto first_choice = [&](const char* keys, const char* expected) {
          auto fast = TypeAndFastSnap(eng, keys);
          SyImeSnapshot ranked{};
          assert(syime_rescore_if_current(eng, fast.generation, 0, 24, &ranked) == 1);
          assert(FindCand(ranked, expected) == 0);
          syime_snapshot_free(&ranked);
          syime_snapshot_free(&fast);
        };
        first_choice("943434482882442653", "这个就不太好了");
        first_choice("649688823", "你YouTube");
        first_choice("64466453", "你Google");
        first_choice("824825426", "他化疗");
        // Crossing 96 digits used to drop the reading for 地铁站接 entirely.
        const auto long_keys = songyan::ime::LettersToT9Digits(
            "womenmingtianzaoshangxianbashoutoudeshiqingchulihao"
            "ranhoudaoditiezhanjiecongwaidiguolaicanjiahunlideqinqi");
        first_choice(long_keys.c_str(),
                     "我们明天早上先把手头的事情处理好然后到地铁站接从外地过来参加婚礼的亲戚");

        // A lower score must not send a visible whole phrase behind pages of
        // unscored completions, or push the first single characters off screen.
        const std::string keys = "926948342696234";
        auto fast = TypeAndFastSnap(eng, keys);
        assert(FindCand(fast, "赞助点我呗") >= 0);
        SyImeSnapshot ranked{};
        assert(syime_rescore_if_current(eng, fast.generation, 0, 24, &ranked) == 1);
        for (size_t i = 0; i < fast.candidate_count; ++i) {
          if (fast.candidates[i].span_end == keys.size()) continue;
          assert(i < ranked.candidate_count);
          assert(std::string_view(ranked.candidates[i].text) == fast.candidates[i].text);
        }
        int index = FindCand(ranked, "赞助点我呗");
        assert(index >= 0);
        const auto offset = size_t(index) / 6 * 6;
        SyImeSnapshot page{};
        assert(syime_get_snapshot_fast(eng, offset, 6, &page) == 1);
        assert(FindCand(page, "赞助点我呗") == index % 6);
        assert(syime_select_candidate(eng, size_t(index)) == 1);
        SyImeSnapshot result{};
        assert(syime_get_snapshot_fast(eng, 0, 6, &result) == 1);
        assert(std::string_view(result.commit_text) == "赞助点我呗");
        syime_snapshot_free(&result);
        syime_snapshot_free(&page);
        syime_snapshot_free(&ranked);
        syime_snapshot_free(&fast);
        syime_set_context_left(eng, "");
      }
    }
    // The last 726 has more exact readings than the intermediate branch budget.
    // The same complete word must survive automatic decoding and a locked prefix.
    auto s = TypeAndFastSnap(eng, "72694726");
    assert(FindCand(s, "扫一扫") >= 0);
    assert(FindCand(s, "跑一跑") >= 0);
    assert(FindRail(s, "sao") >= 0);
    syime_snapshot_free(&s);
    assert(syime_get_snapshot(eng, 0, 24, &s) == 1);
    assert(FindCand(s, "扫一扫") >= 0);
    syime_snapshot_free(&s);
    assert(syime_lock_syllable(eng, "sao", 0, 3) == 1);
    assert(syime_get_snapshot(eng, 0, 24, &s) == 1);
    assert(FindCand(s, "扫一扫") == 0);
    syime_snapshot_free(&s);

    s = TypeAndFastSnap(eng, "548464");
    assert(FindRail(s, "ji") >= 0);
    syime_snapshot_free(&s);
    assert(syime_lock_syllable(eng, "ji", 0, 2) == 1);
    assert(syime_get_snapshot(eng, 0, 24, &s) == 1);
    assert(FindRail(s, "ting") >= 0);
    syime_snapshot_free(&s);
    assert(syime_lock_syllable(eng, "ting", 2, 6) == 1);
    assert(syime_get_snapshot(eng, 0, 24, &s) == 1);
    assert(FindCand(s, "机厅") >= 0);
    syime_snapshot_free(&s);
    syime_clear(eng);
  }

  {
    // Both sides of the split can contain a nonstandard initial. A lock on
    // the first reading must leave the second selectable.
    auto s = TypeAndFastSnap(eng, "3426382");
    assert(FindCand(s, "电话") == 0);
    assert(FindRail(s, "dian") >= 0);
    syime_snapshot_free(&s);
    assert(syime_lock_syllable(eng, "dian", 0, 4));
    assert(syime_get_snapshot_fast(eng, 0, 24, &s));
    assert(FindRail(s, "hua") >= 0);
    syime_snapshot_free(&s);
    assert(syime_lock_syllable(eng, "hua", 4, 7));
    assert(syime_get_snapshot_fast(eng, 0, 24, &s));
    assert(FindCand(s, "电话") >= 0);
    assert(std::string_view(s.preedit) == "dian fua");
    syime_snapshot_free(&s);

    s = TypeAndFastSnap(eng, "38265464");
    assert(FindCand(s, "环境") == 0);
    assert(FindRail(s, "huan") >= 0);
    syime_snapshot_free(&s);
    s = TypeAndFastSnap(eng, "982693");
    assert(FindCand(s, "选择") == 0);
    syime_snapshot_free(&s);
  }

  auto t_cold0 = std::chrono::steady_clock::now();
  {
    auto s = TypeAndFastSnap(eng, "2");
    PrintSummary(1, "T9:2", s);
    assert(FindCand(s, "啊") == 0);
    assert(s.rail_options_count > 0 && s.rail_options_count <= 6);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "4");
    PrintSummary(2, "T9:4", s);
    assert(s.candidate_count >= 4);
    assert(s.rail_options_count > 0 && s.rail_options_count <= 6);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "43");
    PrintSummary(3, "T9:43(he/ge)", s);
    assert(FindCand(s, "和") == 0);
    assert(std::string_view(s.preedit) == "he");
    assert(FindCand(s, "he") < 0 || FindCand(s, "he") >= 5);
    assert(FindCand(s, "if") < 0 || FindCand(s, "if") >= 5);
    syime_snapshot_free(&s);
  }
  auto t_cold1 = std::chrono::steady_clock::now();
  const double cold_ms =
      std::chrono::duration<double, std::milli>(t_cold1 - t_cold0).count();
  std::printf("  [T9 cold-start incl. EnsureEnT9Index] %.2f ms\n", cold_ms);

  {
    auto s = TypeAndFastSnap(eng, "96");
    PrintSummary(4, "T9:96(wo)", s);
    assert(FindCand(s, "我") == 0);
    assert(FindCand(s, "我们") < 0);
    assert(FindCand(s, "我你") < 0);
    assert(FindCand(s, "我吗") < 0);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "9674");
    PrintSummary(5, "T9:9674(woshi)", s);
    assert(FindCand(s, "我是") == 0);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "64426");
    PrintSummary(6, "T9:64426(nihao)", s);
    assert(FindCand(s, "你好") == 0);
    assert(FindCand(s, "ogham") < 0);
    assert(FindCand(s, "你IBM") < 0);
    assert(FindRail(s, "ni") == 0);
    assert(FindRail(s, "o") < 0);
    assert(FindRail(s, "ng") < 0);
    const int idx_ni = FindCand(s, "你");
    assert(idx_ni >= 0 && idx_ni < 20);  // Page-1 single char after full-span homophones!
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "96636");
    PrintSummary(7, "T9:96636(women)", s);
    assert(FindCand(s, "我们") == 0);
    assert(FindCand(s, "women") < 0 || FindCand(s, "women") >= 3);
    assert(FindCand(s, "我men") < 0 || FindCand(s, "我men") >= 3);
    assert(FindCand(s, "wood你") < 0);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "5468426");
    PrintSummary(8, "T9:5468426(jintian)", s);
    assert(FindCand(s, "今天") == 0);
    assert(FindCand(s, "Jimthan") < 0);
    assert(FindCand(s, "了Gotham") < 0);
    assert(FindCand(s, "今天好") < 0);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "94664486");
    PrintSummary(9, "T9:94664486(zhongguo)", s);
    assert(FindCand(s, "中国") == 0);
    assert(FindRail(s, "zhong") == 0);  // MUST be #0, NOT buried behind `yi`!
    assert(FindCand(s, "中gun") < 0);
    assert(FindCand(s, "who你或") < 0);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "244326");
    PrintSummary(10, "T9:244326(chifan)", s);
    assert(FindCand(s, "吃饭") == 0);
    assert(FindRail(s, "chi") == 0);  // MUST be #0, NOT behind `a/bi/ci`!
    assert(FindCand(s, "big但") < 0);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "436943642");
    PrintSummary(11, "T9:436943642(henzhengc)", s);
    assert(FindCand(s, "很正常") == 0);
    assert(FindRail(s, "hen") == 0);
    // `gen zhe ni a` (436 943 64 2) is an exact 4-syllable parse, whereas `很这你后啊`
    // (`hen zhe n h a`) was a broken mid-word 1-digit abbrev split and MUST be gone!
    assert(FindCand(s, "很这你后啊") < 0);
    assert(FindCand(s, "很这个你后啊") < 0);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "6492442662");
    PrintSummary(12, "T9:6492442662(nizaiganma)", s);
    assert(FindCand(s, "你在干嘛") == 0);
    assert(FindCand(s, "你在gamma") < 0 || FindCand(s, "你在gamma") > 0);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "9654684269426478244326");
    PrintSummary(13, "T9:22d(wojtianxqchifan)", s);
    assert(FindCand(s, "我今天想去吃饭") == 0);
    assert(FindCandContains(s, "GPU") < 0 || FindCandContains(s, "GPU") >= 3);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "436'943642");
    PrintSummary(14, "T9:436'943642(sep)", s);
    assert(FindCand(s, "很正常") == 0);
    assert(FindRail(s, "hen") == 0);
    assert(FindRail(s, "ge") < 0);
    assert(FindRail(s, "he") < 0);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "94'26");
    PrintSummary(15, "T9:94'26(xi'an)", s);
    assert(FindCand(s, "西安") == 0);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "57");
    PrintSummary(16, "T9:57(fallback-abbrev)", s);
    assert(s.candidate_count >= 4);
    syime_snapshot_free(&s);
  }

  // =========================================================================
  // GROUP B: 9-Key Locks, Backspace, Partial Confirm, Pagination (17-24)
  // =========================================================================
  {
    syime_clear(eng);
    for (char c : std::string_view("436943642")) syime_input_key(eng, c, 0, 0);
    assert(syime_lock_syllable(eng, "hen", 0, 3) == 1);
    SyImeSnapshot s{};
    assert(syime_get_snapshot_fast(eng, 0, 24, &s) == 1);
    PrintSummary(17, "T9:436943642[hen]", s);
    assert(FindCand(s, "很正常") == 0);
    assert(FindRail(s, "zheng") == 0);  // MUST be #0, NOT buried at #6!
    assert(FindCand(s, "gem正常") < 0);  // ZERO lock violations!
    assert(FindCand(s, "gem政策") < 0);
    syime_snapshot_free(&s);

    // Scenario 18: Chained 2nd lock `zheng (3..8)`
    assert(syime_lock_syllable(eng, "zheng", 3, 8) == 1);
    SyImeSnapshot s18{};
    assert(syime_get_snapshot_fast(eng, 0, 24, &s18) == 1);
    PrintSummary(18, "T9:436943642[hen+zheng]", s18);
    assert(s18.rail_locked_count == 2);
    assert(FindCand(s18, "很正常") == 0);
    assert(s18.rail_options_count > 0 && s18.rail_options_count <= 6);
    syime_snapshot_free(&s18);

    // Scenario 19: Lock `hen` + mistype '7' + Backspace -> deletes '7', KEEPS `hen`!
    syime_clear(eng);
    for (char c : std::string_view("436943642")) syime_input_key(eng, c, 0, 0);
    assert(syime_lock_syllable(eng, "hen", 0, 3) == 1);
    assert(syime_input_key(eng, '7', 0, 0) == 1);
    assert(syime_backspace(eng) == 1);
    SyImeSnapshot s19{};
    assert(syime_get_snapshot_fast(eng, 0, 12, &s19) == 1);
    PrintSummary(19, "T9:lock+mistype7+BS", s19);
    assert(std::string_view(s19.raw_input) == "436943642");
    assert(s19.rail_locked_count == 1 && std::string_view(s19.rail_locked[0].spelling) == "hen");
    syime_snapshot_free(&s19);

    // Scenario 20: Backspace down to lock boundary (3) -> next BS unlocks `hen`!
    for (int k = 0; k < 6; ++k) assert(syime_backspace(eng) == 1);  // down to "436"
    {
      SyImeSnapshot st{};
      assert(syime_get_snapshot_fast(eng, 0, 6, &st) == 1);
      assert(std::string_view(st.raw_input) == "436");
      assert(st.rail_locked_count == 1);
      syime_snapshot_free(&st);
    }
    assert(syime_backspace(eng) == 1);  // pops `hen` lock
    SyImeSnapshot s20{};
    assert(syime_get_snapshot_fast(eng, 0, 6, &s20) == 1);
    PrintSummary(20, "T9:BS-at-lock-boundary", s20);
    assert(std::string_view(s20.raw_input) == "436");
    assert(s20.rail_locked_count == 0);
    syime_snapshot_free(&s20);
  }

  // Scenario 21 & 22: Partial confirm on Page 1 -> complete commit AND Backspace-to-empty unconfirm!
  {
    auto s = TypeAndFastSnap(eng, "64426", 24);
    const int idx_ni = FindCand(s, "你");
    assert(idx_ni >= 0 && idx_ni < 20);
    syime_snapshot_free(&s);

    assert(syime_select_candidate(eng, static_cast<size_t>(idx_ni)) == 1);
    SyImeSnapshot sp{};
    assert(syime_get_snapshot_fast(eng, 0, 10, &sp) == 1);
    PrintSummary(21, "T9:partial-confirm(ni)", sp);
    assert(std::string_view(sp.committed_prefix) == "你");
    assert(std::string_view(sp.raw_input) == "426");
    assert(FindCand(sp, "好") == 0);
    syime_snapshot_free(&sp);

    // Complete commit with candidate #0 (`好`) -> commits `你好`!
    assert(syime_select_candidate(eng, 0) == 1);
    SyImeSnapshot sc{};
    assert(syime_get_snapshot_fast(eng, 0, 6, &sc) == 1);
    assert(std::string_view(sc.commit_text) == "你好");
    assert(std::string_view(sc.raw_input).empty());
    syime_snapshot_free(&sc);

    // Scenario 22: Partial confirm `你` + Backspace x3 -> immediately unconfirms `你` back to `64`!
    auto s2 = TypeAndFastSnap(eng, "64426", 24);
    const int idx_ni2 = FindCand(s2, "你");
    assert(idx_ni2 >= 0 && idx_ni2 < 20);
    syime_snapshot_free(&s2);
    assert(syime_select_candidate(eng, static_cast<size_t>(idx_ni2)) == 1);
    assert(syime_backspace(eng) == 1);  // "42"
    assert(syime_backspace(eng) == 1);  // "4"
    assert(syime_backspace(eng) == 1);  // emptied -> auto-unconfirms `你` back to "64"!
    SyImeSnapshot s22{};
    assert(syime_get_snapshot_fast(eng, 0, 10, &s22) == 1);
    PrintSummary(22, "T9:partial+BS-no-zombie", s22);
    assert(std::string_view(s22.committed_prefix).empty());
    assert(std::string_view(s22.raw_input) == "64");
    assert(s22.candidate_count > 0);
    syime_snapshot_free(&s22);

    // Scenario 23: Backspace to empty -> extra Backspace returns 0 cleanly
    assert(syime_backspace(eng) == 1);  // "6"
    assert(syime_backspace(eng) == 1);  // ""
    assert(syime_backspace(eng) == 0);  // empty -> no-op
    std::printf("[23] T9:BS-to-empty-clean   PASS\n");
  }

  // Scenario 24: Unbounded pagination on 64426
  {
    auto p0 = TypeAndFastSnap(eng, "64426", 24);
    SyImeSnapshot p1{}, p2{};
    assert(syime_get_snapshot_fast(eng, 24, 24, &p1) == 1);
    assert(syime_get_snapshot_fast(eng, 48, 24, &p2) == 1);
    assert(p0.candidate_count == 24 && p1.candidate_count == 24 && p2.candidate_count > 0);
    assert(FindCand(p0, "兒") < 0);  // No unsorted archaic variant on page 0
    std::printf("[24] T9:pagination          p0=%zu p1=%zu p2=%zu PASS\n",
                p0.candidate_count, p1.candidate_count, p2.candidate_count);
    syime_snapshot_free(&p0);
    syime_snapshot_free(&p1);
    syime_snapshot_free(&p2);
  }

  // =========================================================================
  // GROUP C: 26-Key Full Pinyin (Scenarios 25-36)
  // =========================================================================
  assert(syime_bind_rime_session(eng, static_cast<uintptr_t>(sid), /*is_t9=*/0) == 1);
  CheckLongInitialWord(eng);
  if (session) {
    CheckInitialSentence(eng);
    // A common phrase on adjacent keys must not replace the typed word.
    CheckExactTerm(eng, "goupiaojizhinalixuyaogaijin", "购票机制哪里需要改进");
    // The grammar supplies the better contextual homophone for the same keys.
    CheckExactTerm(eng, "shenbianqueshiquerenlecaibaoming", "身边确实缺人了才报名");
    // Scoring only the most frequent pieces used to drop the complete
    // reading of 堵人嘴 before the model could compare it with 读认知.
    CheckExactTerm(eng, "zaitamenkanlaizhejuhuajiushiyonglaidurenzuide",
                   "在他们看来这句话就是用来堵人嘴的");
    // The initial shortlist contains 显示器 but misses 显示其. A final
    // particle, by contrast, has no right context to justify replacing it.
    // Re-entering 正常 after a pause must also recover the earlier 其.
    CheckExactTerm(eng, "jiandingbaogaoxianshiqiyouyanyijinghuifuzhengchang",
                   "鉴定报告显示其右眼已经恢复正常", "", "zhengchang");
    CheckExactTerm(eng, "huibuhuifenxizhansunya", "会不会分析战损呀");
    // Homophones on a later page may still need a neural comparison.
    // Deleting and retyping the ending must restore the same first choice.
    CheckExactTerm(eng, "zhoumoyuxideshihounikeyijiezhukebenheshimianshangchangjiandejiaofulaifuxi",
                   "周末预习的时候你可以借助课本和市面上常见的教辅来复习", "", "fuxi");
    // Check the longer reading before selecting the bare term teaches it.
    CheckExactTerm(eng, "xinmaideerjiashierjidaole", "新买的耳夹式耳机到了");
    CheckExactTerm(eng, "erjiashierji", "耳夹式耳机");
  }

  {
    for (auto pair : {std::pair{"zuangxiu", "装修"}, std::pair{"suangfang", "双方"},
                      std::pair{"fuayuan", "花园"}, std::pair{"fuanjing", "环境"},
                      std::pair{"lihao", "利好"}}) {
      auto typed = TypeAndFastSnap(eng, pair.first);
      assert(FindCand(typed, pair.second) == 0);
      syime_snapshot_free(&typed);
    }
    auto s = TypeAndFastSnap(eng, "nihao");
    PrintSummary(25, "26:nihao", s);
    assert(FindCand(s, "你好") == 0);
    const int idx_ni = FindCand(s, "你");
    assert(idx_ni >= 0 && idx_ni < 20);  // Page-1 single char after full-span homophones!
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "nide");
    PrintSummary(26, "26:nide", s);
    assert(FindCand(s, "你的") == 0);
    assert(FindCand(s, "你的而") < 0);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "kaixin");
    PrintSummary(27, "26:kaixin", s);
    assert(FindCand(s, "开心") == 0);
    assert(FindCand(s, "可爱新") < 0);
    assert(FindCand(s, "可爱心") < 0);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "zheshiyigejuzi");
    PrintSummary(28, "26:zheshiyigejuzi", s);
    assert(FindCand(s, "这是一个句子") == 0);
    assert(std::string_view(s.preedit) == "zhe shi yi ge ju zi");
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "nh");
    PrintSummary(29, "26:nh(abbrev)", s);
    assert(FindCand(s, "你好") == 0);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "zg");
    PrintSummary(30, "26:zg(abbrev)", s);
    assert(FindCand(s, "这个") >= 0 && FindCand(s, "这个") <= 2);
    assert(FindCand(s, "中国") >= 0 && FindCand(s, "中国") <= 2);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "niyeyongclaudema");
    PrintSummary(31, "26:niyeyongclaudema", s);
    assert(FindCand(s, "你也用Claude吗") == 0);
    assert(std::string_view(s.preedit) == "ni ye yong claude ma");
    assert(std::string_view(s.candidates[0].canonical_syllables) == "ni ye yong claude ma");
    if (session) {
      SyImeSnapshot s2{};
      assert(syime_rescore_if_current(eng, s.generation, 0, 24, &s2) == 1);
      PrintSummary(31, "26:niyeyongclaudema(LM)", s2);
      assert(FindCand(s2, "你也用Claude吗") == 0);
      syime_snapshot_free(&s2);
    }
    syime_snapshot_free(&s);
    // Also verify with realistic touchscreen center-tap jitter (0.06..0.22 on every letter)
    // so normal human taps never mutate exact `ye`/`ma` into `he`/`na` in CSW sentences.
    for (int trial = 0; trial < 2; ++trial) {
      syime_clear(eng);
      const std::string_view csw_seq = "niyeyongclaudema";
      for (size_t idx = 0; idx < csw_seq.size(); ++idx) {
        const float dx = (trial == 0) ? 0.06f : ((csw_seq[idx] == 'y') ? -0.22f : 0.08f);
        const float dy = (trial == 0) ? 0.12f : ((csw_seq[idx] == 'y') ? 0.18f : -0.10f);
        syime_input_key(eng, csw_seq[idx], dx, dy);
      }
      SyImeSnapshot st1{}, st2{};
      assert(syime_get_snapshot_fast(eng, 0, 12, &st1) == 1);
      assert(FindCand(st1, "你也用Claude吗") == 0);
      assert(syime_get_snapshot(eng, 0, 12, &st2) == 1);
      assert(FindCand(st2, "你也用Claude吗") == 0);
      syime_snapshot_free(&st1);
      syime_snapshot_free(&st2);
    }
  }
  {
    auto s = TypeAndFastSnap(eng, "wobajavadaimapushdaogithub");
    PrintSummary(32, "26:wobajava(stage1)", s);
    const int idx1 = FindCand(s, "我把Java代码push到GitHub");
    assert(idx1 >= 0 && idx1 <= 4);
    assert(std::string_view(s.preedit).find("java") != std::string_view::npos);
    if (session) {
      SyImeSnapshot s2{};
      assert(syime_rescore_if_current(eng, s.generation, 0, 24, &s2) == 1);
      PrintSummary(32, "26:wobajava(LM-s2)", s2);
      assert(FindCand(s2, "我把Java代码push到GitHub") == 0);
      syime_snapshot_free(&s2);
    }
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "kaigemeetingliaoapi");
    PrintSummary(33, "26:kaigemeetingliaoapi", s);
    assert(s.candidate_count > 0 && s.candidates[0].is_csw == 1);
    assert(std::string_view(s.candidates[0].text).find("meeting") != std::string_view::npos);
    assert(std::string_view(s.candidates[0].text).find("API") != std::string_view::npos);
    syime_snapshot_free(&s);
  }
  {
    for (const char* en : {"AI", "API", "ChatGPT"}) {
      auto s = TypeAndFastSnap(eng, en);
      assert(FindCand(s, en) == 0);
      syime_snapshot_free(&s);
    }
    std::printf("[34] 26:AI/API/ChatGPT      PASS\n");
  }
  {
    auto s = TypeAndFastSnap(eng, "nihao'a");
    PrintSummary(35, "26:nihao'a", s);
    assert(FindCand(s, "你好啊") == 0);
    syime_snapshot_free(&s);
  }
  {
    auto s1 = TypeAndFastSnap(eng, "jintain");
    auto s2 = TypeAndFastSnap(eng, "niihao");
    PrintSummary(36, "26:typo(jintain)", s1);
    assert(FindCand(s1, "今天") == 0);
    assert(FindCand(s2, "你好") == 0);
    syime_snapshot_free(&s1);
    syime_snapshot_free(&s2);
  }

  // =========================================================================
  // GROUP D: Double Pinyin Xiaohe (Scenarios 37-41)
  // =========================================================================
  if (session && fs::exists(prebuilt_dir + "/songyan_double_pinyin.schema.yaml")) {
    assert(api->select_schema(sid, "songyan_double_pinyin"));
    assert(syime_bind_rime_session(eng, static_cast<uintptr_t>(sid), 0));
    // One dropped key from each of two pairs would turn "被告" into "早".
    CheckExactTerm(eng, "vejmuiqiuibzgkjqvidk", "这件事其实被告就知道");
  }

  assert(api->select_schema(sid, "songyan_flypy"));
  assert(syime_bind_rime_session(eng, static_cast<uintptr_t>(sid), /*is_t9=*/0) == 1);

  if (session) {
    CheckExactTerm(eng, "vzmoyuxideuihznikeyijpvukebfheuimmuhihjmdejnfuldfuxi",
                   "周末预习的时候你可以借助课本和市面上常见的教辅来复习");
    // In Xiaohe, even the longer syllables use two keys each.
    CheckExactTerm(eng, "rugoputszowwksveuuyulhfwziyrnameyidgzoheuhwuzoksvesrbusrziyrlhfw",
                   "如果普通座位空着属于浪费资源那么一等座和商务座空着算不算资源浪费");
  }
  {
    auto s = TypeAndFastSnap(eng, "nihc");
    PrintSummary(37, "DP:nihc(nihao)", s);
    assert(FindCand(s, "你好") == 0);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "jbtm");
    PrintSummary(38, "DP:jbtm(jintian)", s);
    assert(FindCand(s, "今天") == 0);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "vsgo");
    PrintSummary(39, "DP:vsgo(zhongguo)", s);
    assert(FindCand(s, "中国") == 0);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "woxlquiffj");
    PrintSummary(40, "DP:woxlquiffj(no-hijack)", s);
    assert(FindCandContains(s, "quiff") < 0);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "niyeysclaudema");
    PrintSummary(41, "DP:niyeysclaudema", s);
    assert(FindCand(s, "你也用Claude吗") == 0);
    syime_snapshot_free(&s);
  }
  if (session && fs::exists(res_dir + "/dicts/songyan_spelling.syki")) {
    // The same short code can be a missing key in a Chinese word or an
    // intended English insertion. Verify both with the deferred scorer.
    auto rank = [&](const char* keys) {
      auto fast = TypeAndFastSnap(eng, keys);
      SyImeSnapshot result{};
      assert(syime_rescore_if_current(eng, fast.generation, 0, 24, &result) == 1);
      syime_snapshot_free(&fast);
      return result;
    };
    auto swapped = rank("dtipvj");
    assert(FindCand(swapped, "地铁站") == 0);
    syime_snapshot_free(&swapped);
    auto mixed = rank("fagebuggwwo");
    assert(FindCand(mixed, "发个bug给我") == 0);
    syime_snapshot_free(&mixed);

    // Backspacing leaves "dip" in the English dictionary, but the Chinese
    // repair must remain selectable and consume the complete composition.
    auto longer = rank("dipvjx");
    syime_snapshot_free(&longer);
    assert(syime_backspace(eng) == 1);
    SyImeSnapshot repaired{};
    assert(syime_get_snapshot(eng, 0, 5, &repaired) == 1);
    const int slot = FindCand(repaired, "地铁站");
    assert(slot >= 0 && syime_select_candidate(eng, size_t(slot)) == 1);
    syime_snapshot_free(&repaired);
    SyImeSnapshot result{};
    assert(syime_get_snapshot_fast(eng, 0, 5, &result) == 1);
    assert(std::string_view(result.commit_text) == "地铁站");
    assert(std::string_view(result.raw_input).empty());
    syime_snapshot_free(&result);
    syime_set_context_left(eng, "");
  }

  // =========================================================================
  // GROUP E: Parity — Date/Time/RMB, Emoji, OpenCC Live Refresh, UserDB/Delete,
  // CSW Toggle, MoveCursor, LM Stage 2 Rescore & Latency (Scenarios 42-52)
  // =========================================================================
  assert(api->select_schema(sid, "songyan_pinyin"));
  assert(syime_bind_rime_session(eng, static_cast<uintptr_t>(sid), /*is_t9=*/0) == 1);

  {
    auto s = TypeAndFastSnap(eng, "rq");
    PrintSummary(42, "Parity:rq(date)", s);
    assert(FindCandContains(s, "-") >= 0 && FindCandContains(s, "-") <= 4);
    assert(FindCandContains(s, "年") >= 0 && FindCandContains(s, "年") <= 4);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "sj");
    PrintSummary(43, "Parity:sj(time)", s);
    assert(FindCandContains(s, ":") >= 0 && FindCandContains(s, ":") <= 4);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "xq");
    PrintSummary(44, "Parity:xq(week)", s);
    assert(FindCandContains(s, "星期") >= 0 && FindCandContains(s, "星期") <= 4);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "rmb1234.56");
    PrintSummary(45, "Parity:rmb1234.56", s);
    assert(FindCand(s, "壹仟贰佰叁拾肆元伍角陆分") == 0);
    syime_snapshot_free(&s);
    // A partial pinyin match must not consume digits that cannot be
    // represented as an amount. Retyping the last digit crosses the limit.
    CheckTermSelection(eng, "rmb10001.02", "壹万零壹元零贰分", 1);
    CheckTermSelection(eng, "rmb1.234", "rmb1.234", 1, "", "4");
    CheckTermSelection(eng, "rmb1x2", "rmb1x2", 1);
    CheckTermSelection(eng, "rmb1.200", "rmb1.200", 1);
    CheckTermSelection(eng, "rmb1..2", "rmb1..2", 1);
    CheckTermSelection(eng, "rmb12345678901234567", "rmb12345678901234567", 1);
  }

  // Scenario 46: Emoji live refresh WITHOUT clearing composition!
  {
    auto session = rime::Service::instance().GetSession(sid);
    assert(session && session->context());
    syime_clear(eng);
    for (char c : std::string_view("kaixin")) syime_input_key(eng, c, 0, 0);
    session->context()->set_option("emoji", true);
    assert(syime_refresh_rime_options(eng, static_cast<uintptr_t>(sid)) == 1);
    SyImeSnapshot s{};
    assert(syime_get_snapshot_fast(eng, 0, 12, &s) == 1);
    PrintSummary(46, "Parity:emoji-live-refresh", s);
    assert(std::string_view(s.raw_input) == "kaixin");  // Composition preserved!
    assert(FindCand(s, "开心") == 0);
    // At least one emoji candidate right after `开心`!
    bool has_emoji = false;
    for (size_t i = 1; i < s.candidate_count && i < 6; ++i) {
      if (std::strlen(s.candidates[i].text) >= 4 &&
          static_cast<unsigned char>(s.candidates[i].text[0]) >= 0xF0u) {
        has_emoji = true;
        break;
      }
    }
    assert(has_emoji);
    syime_snapshot_free(&s);
    // The mapping lists the word itself. It must not come back in the other script.
    session->context()->set_option("zht", true);
    assert(syime_refresh_rime_options(eng, static_cast<uintptr_t>(sid)) == 1);
    syime_clear(eng);
    for (char c : std::string_view("xiexie")) syime_input_key(eng, c, 0, 0);
    assert(syime_get_snapshot_fast(eng, 0, 12, &s) == 1);
    assert(FindCand(s, "謝謝") == 0);
    assert(FindCand(s, "谢谢") < 0);
    assert(s.candidate_count > 2 && static_cast<unsigned char>(s.candidates[1].text[0]) >= 0xE2u &&
           static_cast<unsigned char>(s.candidates[2].text[0]) >= 0xF0u);
    syime_snapshot_free(&s);
    session->context()->set_option("zht", false);
    session->context()->set_option("emoji", false);
    assert(syime_refresh_rime_options(eng, static_cast<uintptr_t>(sid)) == 1);
  }

  // Scenario 47: OpenCC `zht` live refresh WITHOUT wiping composition!
  {
    auto session = rime::Service::instance().GetSession(sid);
    syime_clear(eng);
    for (char c : std::string_view("zhongguo")) syime_input_key(eng, c, 0, 0);
    session->context()->set_option("zht", true);
    assert(syime_refresh_rime_options(eng, static_cast<uintptr_t>(sid)) == 1);
    SyImeSnapshot s{};
    assert(syime_get_snapshot_fast(eng, 0, 6, &s) == 1);
    PrintSummary(47, "Parity:zht-live-refresh", s);
    assert(std::string_view(s.raw_input) == "zhongguo");  // Composition NOT wiped!
    assert(FindCand(s, "中國") == 0);
    syime_snapshot_free(&s);
    session->context()->set_option("zht", false);
    assert(syime_refresh_rime_options(eng, static_cast<uintptr_t>(sid)) == 1);
  }

  // Scenario 48: User learning + syime_delete_candidate + privacy_guard isolation
  {
    syime_set_privacy(eng, 0);
    auto s = TypeAndFastSnap(eng, "songyan");
    const int idx = FindCand(s, "松烟");
    if (idx >= 0) {
      assert(syime_select_candidate(eng, static_cast<size_t>(idx)) == 1);
      auto s2 = TypeAndFastSnap(eng, "songyan");
      const int idx2 = FindCand(s2, "松烟");
      assert(idx2 >= 0 && s2.candidates[idx2].is_user_word == 1);
      assert(syime_delete_candidate(eng, static_cast<size_t>(idx2)) == 1);
      syime_snapshot_free(&s2);
    }
    syime_snapshot_free(&s);
    std::printf("[48] Parity:userdb-delete   PASS\n");
  }

  {
    // 在给 can also be assembled from 在 + 给. Forget the whole selection
    // even when that segmentation won, and leave the learned prefix alone.
    auto find = [&](const char* keys, const char* text) {
      auto s = TypeAndFastSnap(eng, keys);
      const int index = FindCand(s, text);
      assert(index >= 0);
      syime_snapshot_free(&s);
      return size_t(index);
    };
    assert(syime_select_candidate(eng, find("zaigei", "在给")));
    assert(syime_delete_candidate(eng, find("zaigei", "在给")));
    assert(syime_select_candidate(eng, find("zai", "在")));
    assert(!syime_delete_candidate(eng, find("zaigei", "在给")));
    assert(syime_delete_candidate(eng, find("zai", "在")));
    syime_set_context_left(eng, "");
  }

  {
    // Initials and full spelling should learn and forget the same reading.
    auto find = [&](const char* keys, const char* word, bool learned) {
      auto s = TypeAndFastSnap(eng, keys);
      const int idx = FindCand(s, word);
      assert(idx >= 0 && bool(s.candidates[idx].is_user_word) == learned);
      syime_snapshot_free(&s);
      return size_t(idx);
    };
    syime_set_privacy(eng, 1);
    assert(syime_select_candidate(eng, find("sjh", "手机号", false)) == 1);
    syime_set_privacy(eng, 0);
    find("shoujihao", "手机号", false);
    assert(syime_select_candidate(eng, find("sjh", "手机号", false)) == 1);
    find("shoujihao", "手机号", true);
    syime_set_privacy(eng, 1);
    find("sjh", "手机号", false);
    syime_set_privacy(eng, 0);
    assert(syime_delete_candidate(eng, find("sjh", "手机号", true)) == 1);
    find("shoujihao", "手机号", false);

    // A confirmed prefix must not absorb the entire phrase under its own
    // reading when the following word was entered using initials.
    assert(syime_select_candidate(eng, find("kandsj", "看", false)) == 1);
    SyImeSnapshot suffix{};
    assert(syime_get_snapshot_fast(eng, 0, 24, &suffix) == 1);
    const int index = FindCand(suffix, "电视剧");
    assert(index >= 0 && syime_select_candidate(eng, size_t(index)) == 1);
    syime_snapshot_free(&suffix);
    auto prefix = TypeAndFastSnap(eng, "kan");
    assert(FindCand(prefix, "看电视剧") < 0);
    syime_snapshot_free(&prefix);
    find("kandianshiju", "看电视剧", true);
    assert(syime_delete_candidate(eng, find("kdsj", "看电视剧", true)) == 1);
    syime_set_context_left(eng, "");
  }

  // Scenario 49: Respect `enable_csw = false` toggle
  {
    SyImeConfig cfg{};
    cfg.schema_id = "songyan_pinyin";
    cfg.mode = SYIME_MODE_PINYIN_26;
    cfg.allowed_packs = SYIME_PACK_CMN | SYIME_PACK_EN;
    cfg.enable_typo = 1;
    cfg.enable_abbrev = 1;
    cfg.enable_csw = 0;  // OFF!
    cfg.lm_weight = 0.55f;
    syime_set_config(eng, &cfg);
    auto s = TypeAndFastSnap(eng, "niyeyongclaudema");
    for (size_t i = 0; i < s.candidate_count; ++i) {
      assert(s.candidates[i].is_csw == 0 && s.candidates[i].is_english == 0);
    }
    syime_snapshot_free(&s);
    std::printf("[49] Parity:csw-off-guard   PASS\n");
    assert(syime_bind_rime_session(eng, static_cast<uintptr_t>(sid), 0) == 1);
  }

  // Scenario 50: Mid-string MoveCursor + insert + Backspace
  {
    syime_clear(eng);
    for (char c : std::string_view("nihao")) syime_input_key(eng, c, 0, 0);
    assert(syime_move_cursor(eng, 2) == 1);
    assert(syime_input_key(eng, 'm', 0, 0) == 1);  // "nimhao"
    assert(syime_backspace(eng) == 1);             // back to "nihao"
    SyImeSnapshot s{};
    assert(syime_get_snapshot_fast(eng, 0, 6, &s) == 1);
    assert(std::string_view(s.raw_input) == "nihao");
    assert(FindCand(s, "你好") == 0);
    syime_snapshot_free(&s);
    std::printf("[50] Parity:move-cursor     PASS\n");
  }

  // Scenario 51: Stage 2 real LM rescore + next-word prediction
  if (session) {
    syime_clear(eng);
    syime_set_context_left(eng, "今天天气不错，");
    for (char c : std::string_view("woxiangquchifan")) syime_input_key(eng, c, 0, 0);
    SyImeSnapshot s1{}, s2{};
    assert(syime_get_snapshot_fast(eng, 0, 12, &s1) == 1);
    const uint64_t gen = s1.generation;
    assert(syime_rescore_if_current(eng, gen, 0, 12, &s2) == 1);
    PrintSummary(51, "LM:stage2-rescore", s2);
    assert(s2.lm_rescored == 1);
    assert(FindCand(s2, "我想去吃饭") == 0);
    assert(syime_select_candidate(eng, 0) == 1);
    char pred_buf[1024]{};
    const int pcnt = syime_predict_next(eng, 6, pred_buf, sizeof(pred_buf));
    std::printf("  [LM predict_next] count=%d preds='%s'\n", pcnt, pred_buf);
    assert(pcnt > 0);
    syime_snapshot_free(&s1);
    syime_snapshot_free(&s2);
  } else {
    std::printf("[51] LM:skipped (model not present)\n");
  }

  // Scenario 52: Stage 1 warm latency benchmark on REAL 2.29M dict (T9 + 26-key)
  {
    std::vector<double> lat_ms;
    const char* bench_26[] = {"nihao", "zheshiyigejuzi", "niyeyongclaudema", "woxiangquchifan"};
    for (int rep = 0; rep < 5; ++rep) {
      for (const char* seq : bench_26) {
        syime_clear(eng);
        for (const char* p = seq; *p; ++p) {
          auto t0 = std::chrono::steady_clock::now();
          syime_input_key(eng, *p, 0, 0);
          SyImeSnapshot s{};
          syime_get_snapshot_fast(eng, 0, 24, &s);
          auto t1 = std::chrono::steady_clock::now();
          lat_ms.push_back(std::chrono::duration<double, std::milli>(t1 - t0).count());
          syime_snapshot_free(&s);
        }
      }
    }
    std::sort(lat_ms.begin(), lat_ms.end());
    const double p50 = lat_ms[lat_ms.size() / 2];
    const double p95 = lat_ms[(lat_ms.size() * 95) / 100];
    std::printf("[52] 26-key Stage 1 real-2.29M n=%zu p50=%.3f ms p95=%.3f ms\n",
                lat_ms.size(), p50, p95);
  }

  // =========================================================================
  // GROUP G: Exhaustive Regression Gate (Scenarios 53-57)
  // =========================================================================
  auto strip_spaces = [](std::string_view s) {
    std::string out;
    out.reserve(s.size());
    for (char c : s) {
      if (c != ' ') out.push_back(c);
    }
    return out;
  };

  // Scenario 53: ALL 26 single letters a..z on 26-key (Stage 1 + Stage 2 + varied contexts)
  // and Double Pinyin Flypy — ZERO hallucinated letters (e.g. `g` MUST stay `g`, NEVER `gen`).
  {
    assert(api->select_schema(sid, "songyan_pinyin"));
    assert(syime_bind_rime_session(eng, static_cast<uintptr_t>(sid), 0) == 1);
    const char* contexts[] = {"", "我", "你", "他", "我们"};
    for (const char* ctx : contexts) {
      syime_set_context_left(eng, ctx);
      for (char c = 'a'; c <= 'z'; ++c) {
        syime_clear(eng);
        syime_input_key(eng, c, 0, 0);
        SyImeSnapshot s1{}, s2{};
        assert(syime_get_snapshot_fast(eng, 0, 8, &s1) == 1);
        assert(s1.preedit && std::string_view(s1.preedit) == std::string_view(&c, 1));
        assert(syime_get_snapshot(eng, 0, 8, &s2) == 1);
        assert(s2.preedit && std::string_view(s2.preedit) == std::string_view(&c, 1));
        syime_snapshot_free(&s1);
        syime_snapshot_free(&s2);
      }
    }
    syime_set_context_left(eng, "");
    // Double Pinyin Flypy single keys a..z also never expand to full syllables on 1 key.
    assert(api->select_schema(sid, "songyan_flypy"));
    assert(syime_bind_rime_session(eng, static_cast<uintptr_t>(sid), 0) == 1);
    for (char c = 'a'; c <= 'z'; ++c) {
      syime_clear(eng);
      syime_input_key(eng, c, 0, 0);
      SyImeSnapshot s1{};
      assert(syime_get_snapshot_fast(eng, 0, 8, &s1) == 1);
      assert(s1.preedit && std::string_view(s1.preedit) == std::string_view(&c, 1));
      syime_snapshot_free(&s1);
    }
    std::printf("[53] Exhaustive:26-letters  26/26 (26-key S1+S2 x 5 ctx + Flypy) 0 hallucinations PASS\n");
  }

  // Scenario 54: ALL 416 Mandarin syllables + ALL 927 incremental prefixes on 26-key.
  {
    assert(api->select_schema(sid, "songyan_pinyin"));
    assert(syime_bind_rime_session(eng, static_cast<uintptr_t>(sid), 0) == 1);
    size_t prefix_checked = 0;
    size_t full_ok = 0;
    size_t full_zero = 0;
    size_t full_split_rare = 0;
    for (size_t i = 0; i < songyan::ime::kMandarinSyllableCount; ++i) {
      const std::string_view sp = songyan::ime::kMandarinSyllables[i].spelling;
      syime_clear(eng);
      for (size_t k = 0; k < sp.size(); ++k) {
        syime_input_key(eng, sp[k], 0, 0);
        SyImeSnapshot s{};
        assert(syime_get_snapshot_fast(eng, 0, 12, &s) == 1);
        const std::string_view pref = sp.substr(0, k + 1);
        assert(s.preedit && strip_spaces(s.preedit) == pref);
        if (k + 1 < sp.size()) {
          ++prefix_checked;
        } else if (s.candidate_count == 0) {
          ++full_zero;
        } else if (std::string_view(s.preedit) == sp) {
          ++full_ok;
        } else {
          ++full_split_rare;
        }
        syime_snapshot_free(&s);
      }
    }
    // Every single one of the 927 prefixes must have 0 hallucinated letters, and all 413
    // standard Mandarin syllables (all 416 except empty `hng` and ultra-rare `chua`/`rua`)
    // must parse cleanly as their exact single syllable without trailing-prefix hijack.
    assert(prefix_checked == 927);
    assert(full_zero <= 1);
    assert(full_split_rare <= 2);
    assert(full_ok >= 413);
    std::printf("[54] Exhaustive:416-syl-26k ok=%zu/416 (rare_split=%zu empty=%zu) prefixes=%zu/927 0 halluc PASS\n",
                full_ok, full_split_rare, full_zero, prefix_checked);
  }

  // Scenario 55: `bian` Page-1 hygiene, anti-CSW `maya`, and real-sentence regressions.
  {
    auto s_bian = TypeAndFastSnap(eng, "bian", 12);
    assert(s_bian.preedit && std::string_view(s_bian.preedit) == "bian");
    assert(FindCand(s_bian, "便") >= 0 && FindCand(s_bian, "变") >= 0 && FindCand(s_bian, "边") >= 0);
    // Page 1 of 4-letter `bian` must NEVER be polluted by shorter-span `bi` (`比`/`必`).
    assert(FindCand(s_bian, "比") < 0 || FindCand(s_bian, "比") >= 8);
    assert(FindCand(s_bian, "必") < 0 || FindCand(s_bian, "必") >= 8);
    syime_snapshot_free(&s_bian);

    const std::pair<const char*, const char*> must_top1[] = {
        {"bianhua", "变化"},   {"fangbian", "方便"},  {"zhebian", "这边"},
        {"gaibian", "改变"},   {"suibian", "随便"},   {"yibian", "一边"},
        {"biancheng", "变成"}, {"huigun", "回滚"},    {"huiyishi", "会议室"},
    };
    for (const auto& kv : must_top1) {
      auto s = TypeAndFastSnap(eng, kv.first, 8);
      assert(FindCand(s, kv.second) == 0);
      syime_snapshot_free(&s);
    }

    // Multi-syllable Chinese anti-CSW-hijack: `...maya` MUST NOT become `Maya`!
    syime_clear(eng);
    for (char c : std::string_view("zhecitijianbaogaochulailemaya")) syime_input_key(eng, c, 0, 0);
    SyImeSnapshot s_maya{};
    assert(syime_get_snapshot(eng, 0, 8, &s_maya) == 1);
    assert(s_maya.candidate_count > 0 && s_maya.candidates[0].text != nullptr);
    assert(std::string_view(s_maya.candidates[0].text).find("Maya") == std::string_view::npos);
    assert(std::string_view(s_maya.candidates[0].text).find("吗呀") != std::string_view::npos ||
           std::string_view(s_maya.candidates[0].text).find("嘛呀") != std::string_view::npos);
    syime_snapshot_free(&s_maya);
    std::printf("[55] Exhaustive:bian+anti-csw-maya+huigun+huiyishi PASS\n");
  }

  // Scenario 56: ALL 416 Mandarin syllables on 9-key T9 (0 preedit length mismatches) + `4242426`.
  {
    assert(syime_bind_rime_session(eng, static_cast<uintptr_t>(sid), /*is_t9=*/1) == 1);
    for (size_t i = 0; i < songyan::ime::kMandarinSyllableCount; ++i) {
      const std::string_view dg = songyan::ime::kMandarinSyllables[i].digits;
      syime_clear(eng);
      for (char c : dg) syime_input_key(eng, c, 0, 0);
      SyImeSnapshot s{};
      assert(syime_get_snapshot_fast(eng, 0, 12, &s) == 1);
      assert(s.candidate_count > 0);
      assert(s.preedit && strip_spaces(s.preedit).size() == dg.size());
      syime_snapshot_free(&s);
    }
    const std::pair<const char*, const char*> t9_words[] = {
        {"4242426", "改变"}, {"2426482", "变化"}, {"9432426", "这边"}, {"32642426", "方便"},
    };
    for (const auto& kv : t9_words) {
      syime_clear(eng);
      for (char c : std::string_view(kv.first)) syime_input_key(eng, c, 0, 0);
      SyImeSnapshot s{};
      assert(syime_get_snapshot(eng, 0, 8, &s) == 1);
      assert(s.preedit && strip_spaces(s.preedit).size() == std::string_view(kv.first).size());
      assert(FindCand(s, kv.second) == 0);
      syime_snapshot_free(&s);
    }
    std::printf("[56] Exhaustive:416-syl-T9  0/416 preedit len mismatch + 4242426=改变 PASS\n");
  }

  // Scenario 57: Optional 200-sentence real benchmark head-to-head vs librime (`SONGYAN_BENCH200_TSV`).
  const std::string bench200_path = EnvOrDefault("SONGYAN_BENCH200_TSV", "");
  if (!bench200_path.empty() && fs::exists(bench200_path)) {
    struct BenchRow {
      std::string keys;
      std::string digits;
      std::string target;
    };
    std::vector<BenchRow> rows;
    std::ifstream in(bench200_path);
    std::string line;
    while (std::getline(in, line)) {
      const size_t t1 = line.find('\t');
      const size_t t2 = (t1 != std::string::npos) ? line.find('\t', t1 + 1) : std::string::npos;
      if (t1 == std::string::npos || t2 == std::string::npos) continue;
      rows.push_back({line.substr(0, t1), line.substr(t1 + 1, t2 - t1 - 1), line.substr(t2 + 1)});
    }
    assert(syime_bind_rime_session(eng, static_cast<uintptr_t>(sid), 0) == 1);
    size_t rime_ok = 0, ime26_s1 = 0, ime26_s2 = 0;
    std::vector<double> lat26;
    for (const auto& r : rows) {
      api->clear_composition(sid);
      for (char c : r.keys) api->process_key(sid, static_cast<int>(c), 0);
      RimeContext rctx{};
      RIME_STRUCT_INIT(RimeContext, rctx);
      if (api->get_context(sid, &rctx)) {
        if (rctx.menu.num_candidates > 0 && rctx.menu.candidates[0].text &&
            r.target == rctx.menu.candidates[0].text) {
          ++rime_ok;
        }
        api->free_context(&rctx);
      }
      api->clear_composition(sid);

      syime_clear(eng);
      for (char c : r.keys) syime_input_key(eng, c, 0, 0);
      SyImeSnapshot s1{}, s2{};
      auto t0 = std::chrono::steady_clock::now();
      assert(syime_get_snapshot_fast(eng, 0, 8, &s1) == 1);
      auto t1 = std::chrono::steady_clock::now();
      lat26.push_back(std::chrono::duration<double, std::milli>(t1 - t0).count());
      assert(syime_get_snapshot(eng, 0, 8, &s2) == 1);
      assert(s2.candidate_count > 0);
      assert(s2.preedit && strip_spaces(s2.preedit) == r.keys);
      if (s1.candidate_count > 0 && s1.candidates[0].text && r.target == s1.candidates[0].text) ++ime26_s1;
      if (s2.candidates[0].text && r.target == s2.candidates[0].text) ++ime26_s2;
      syime_snapshot_free(&s1);
      syime_snapshot_free(&s2);
    }
    std::sort(lat26.begin(), lat26.end());

    assert(syime_bind_rime_session(eng, static_cast<uintptr_t>(sid), 1) == 1);
    size_t t9_ok = 0;
    std::vector<double> lat9;
    for (const auto& r : rows) {
      syime_clear(eng);
      for (char c : r.digits) syime_input_key(eng, c, 0, 0);
      SyImeSnapshot s1{}, s2{};
      auto t0 = std::chrono::steady_clock::now();
      assert(syime_get_snapshot_fast(eng, 0, 8, &s1) == 1);
      auto t1 = std::chrono::steady_clock::now();
      lat9.push_back(std::chrono::duration<double, std::milli>(t1 - t0).count());
      syime_snapshot_free(&s1);
      assert(syime_get_snapshot(eng, 0, 8, &s2) == 1);
      assert(s2.candidate_count > 0);
      assert(s2.preedit && strip_spaces(s2.preedit).size() == r.digits.size());
      if (s2.candidates[0].text && r.target == s2.candidates[0].text) ++t9_ok;
      syime_snapshot_free(&s2);
    }
    std::sort(lat9.begin(), lat9.end());
    assert(ime26_s2 > rime_ok);
    assert(t9_ok * 100 >= rows.size() * 40);
    std::printf(
        "[57] Bench200 (N=%zu): 26k librime=%zu S1=%zu S2+LM=%zu (p50=%.2fms p95=%.2fms) | "
        "T9 S2+LM=%zu (p50=%.2fms p95=%.2fms) 0 preedit mismatch PASS\n",
        rows.size(), rime_ok, ime26_s1, ime26_s2, lat26[lat26.size() / 2],
        lat26[lat26.size() * 95 / 100], t9_ok, lat9[lat9.size() / 2],
        lat9[lat9.size() * 95 / 100]);
  } else {
    std::printf("[57] Bench200:skipped (SONGYAN_BENCH200_TSV not set)\n");
  }

  // Scenario 58: Long CSW brand sentences, clean compositional phrases, and 26-key typo recovery.
  {
    assert(syime_bind_rime_session(eng, static_cast<uintptr_t>(sid), 0) == 1);

    const std::pair<const char*, const char*> csw_brands_26k[] = {
        {"niyoutubezhanghaoshisha", "你YouTube账号是啥"},
        {"nigooglezhanghaoshisha", "你Google账号是啥"},
        {"wogangzaitwittershangkandaode", "我刚在Twitter上看到的"},
        {"wogangzaiinstagramshangkandaode", "我刚在Instagram上看到的"},
        {"zhegeiphoneshizhendema", "这个iPhone是真的吗"},
        {"nidiscordidshiduoshao", "你DiscordID是多少"},
        {"niweixinhetelegramdouyouma", "你微信和Telegram都有吗"},
        {"bangwokanyixiagithubshangdepr", "帮我看一下GitHub上的PR"},
        {"tijiaoyigepr", "提交一个PR"},
        {"baprhebingdaomain", "把PR合并到main"},
        {"zhegeprkeyimergele", "这个PR可以merge了"},
        {"nizhegeprhebing", "你这个PR合并"},
        {"gaiyixiaui", "改一下UI"},
        {"xiugaiuibuju", "修改UI布局"},
        {"zhaoqaceshi", "找QA测试"},
        {"wodeid", "我的ID"},
        {"chayixiaip", "查一下IP"},
        {"jintianokma", "今天OK吗"},
    };
    for (const auto& kv : csw_brands_26k) {
      syime_clear(eng);
      for (char c : std::string_view(kv.first)) syime_input_key(eng, c, 0, 0);
      SyImeSnapshot s{};
      assert(syime_get_snapshot(eng, 0, 8, &s) == 1);
      assert(s.preedit && strip_spaces(s.preedit) == kv.first);
      assert(FindCand(s, kv.second) == 0);
      syime_snapshot_free(&s);
    }

    // Realistic thumb-edge jitter (|dx|=0.44) must never mutate clean CSW Chinese syllables,
    // and suffix diversity keeps `简历` alive through Stage-2 LM rescoring.
    for (float dx : {0.0f, 0.44f, -0.44f}) {
      syime_clear(eng);
      for (char c : std::string_view("niyongchatgptbangnigaiguojianlima")) {
        syime_input_key(eng, c, dx, 0.0f);
      }
      SyImeSnapshot s{};
      assert(syime_get_snapshot(eng, 0, 8, &s) == 1);
      assert(s.preedit && strip_spaces(s.preedit) == "niyongchatgptbangnigaiguojianlima");
      assert(FindCand(s, "你用ChatGPT帮你改过简历吗") == 0);
      syime_snapshot_free(&s);
    }

    // 1-key typos inside high-frequency CSW brands (`len >= 5`) recover #0 with strict preedit.
    const std::pair<const char*, const char*> csw_brand_typos[] = {
        {"niyoutubzhanghaoshisha", "你YouTube账号是啥"},
        {"niyoutbuezhanghaoshisha", "你YouTube账号是啥"},
        {"niyooutubezhanghaoshisha", "你YouTube账号是啥"},
        {"nigoolgezhanghaoshisha", "你Google账号是啥"},
        {"zhegeiphnoeshizhendema", "这个iPhone是真的吗"},
        {"niyeyongcluadema", "你也用Claude吗"},
        {"wogangzaitwitershangkandaode", "我刚在Twitter上看到的"},
    };
    for (const auto& kv : csw_brand_typos) {
      syime_clear(eng);
      for (char c : std::string_view(kv.first)) syime_input_key(eng, c, 0, 0);
      SyImeSnapshot s{};
      assert(syime_get_snapshot(eng, 0, 8, &s) == 1);
      assert(s.preedit && strip_spaces(s.preedit) == kv.first);
      assert(FindCand(s, kv.second) == 0);
      syime_snapshot_free(&s);
    }

    const std::pair<const char*, const char*> clean_phrases_26k[] = {
        {"duochi", "多吃"},
        {"yedabuchu", "也打不出"},
        {"duochiyedabuchu", "多吃也打不出"},
        {"duociyedabuchu", "多次也打不出"},
        {"yedabuchulai", "也打不出来"},
        {"chibuxiaqu", "吃不下去"},
        {"kanbuchulai", "看不出来"},
        {"xiangbumingbai", "想不明白"},
        {"zoubuguoqu", "走不过去"},
        {"tingbuqingchu", "听不清楚"},
        {"maibudao", "买不到"},
        {"qubuliao", "去不了"},
    };
    for (const auto& kv : clean_phrases_26k) {
      syime_clear(eng);
      for (char c : std::string_view(kv.first)) syime_input_key(eng, c, 0, 0);
      SyImeSnapshot s{};
      assert(syime_get_snapshot(eng, 0, 8, &s) == 1);
      assert(s.preedit && strip_spaces(s.preedit) == kv.first);
      assert(FindCand(s, kv.second) == 0);
      syime_snapshot_free(&s);
    }
    for (const auto& kv : std::initializer_list<std::pair<const char*, const char*>>{
             {"duochiyedabuchulai", "多吃也打不出来"}, {"dabuchulai", "打不出来"}}) {
      syime_clear(eng);
      for (char c : std::string_view(kv.first)) syime_input_key(eng, c, 0, 0);
      SyImeSnapshot s{};
      assert(syime_get_snapshot(eng, 0, 8, &s) == 1);
      assert(s.preedit && strip_spaces(s.preedit) == kv.first);
      const int idx = FindCand(s, kv.second);
      assert(idx >= 0 && idx <= 1);
      syime_snapshot_free(&s);
    }

    const std::pair<const char*, const char*> typo_26k[] = {
        {"beijjng", "北京"},
        {"huigyn", "回滚"},
        {"womne", "我们"},
        {"zhnogguo", "中国"},
        {"nihso", "你好"},
        {"wpxiang", "我想"},
        {"duoc", "多次"},
        {"woxiangquchifna", "我想去吃饭"},
        {"jintiantianqibcuo", "今天天气不错"},
        {"yedabchulai", "也打不出来"},
        {"woyijingdaoole", "我已经到了"},
        {"zhegejiagebuhaoshuoo", "这个价格不好说"},
        {"dengyixiaa", "等一下"},
        {"haoa", "好啊"},
        {"aa", "啊啊"},
        {"jintianwanshangjiabn", "今天晚上加班"},
        {"womenjs", "我们就是"},
        {"woqucd", "我去成都"},
        {"zhegedb", "这个代表"},
        {"zhegepm", "这个排名"},
        {"zhegejs", "这个就是"},
        {"yyds", "永远都是"},
        {"xswl", "笑死我了"},
        {"nsdd", "你说的对"},
        {"bdjw", "不懂就问"},
        {"yysy", "有一说一"},
        {"nhma", "你好吗"},
        {"bsba", "不是吧"},
        {"sjh", "手机号"},
        {"yhk", "银行卡"},
        {"dsj", "电视剧"},
        {"lbq", "了不起"},
        {"deshijian", "的时间"},
        {"denver", "的女儿"},
        {"Denver", "Denver"},
    };
    for (const auto& kv : typo_26k) {
      syime_clear(eng);
      for (char c : std::string_view(kv.first)) syime_input_key(eng, c, 0, 0);
      SyImeSnapshot s{};
      assert(syime_get_snapshot(eng, 0, 8, &s) == 1);
      assert(s.preedit && strip_spaces(s.preedit) == kv.first);
      assert(FindCand(s, kv.second) == 0);
      syime_snapshot_free(&s);
    }

    if (session) {
      syime_clear(eng);
      syime_set_context_left(eng, "今天开会");
      for (char key : std::string_view("dsj")) syime_input_key(eng, key, 0, 0);
      SyImeSnapshot s{};
      assert(syime_get_snapshot(eng, 0, 8, &s) == 1);
      assert(FindCand(s, "的时间") == 0);
      syime_snapshot_free(&s);
      syime_clear(eng);
      syime_set_context_left(eng, "");
    }

    // Systemic Bug #1: 1-2 syllable words must emit full-span candidates BEFORE shorter prefixes.
    for (const char* w : {"wocao", "danshi", "xianzai", "zhege", "bian", "duochi"}) {
      syime_clear(eng);
      const size_t wlen = std::strlen(w);
      for (size_t k = 0; k < wlen; ++k) syime_input_key(eng, w[k], 0, 0);
      SyImeSnapshot s{};
      assert(syime_get_snapshot(eng, 0, 12, &s) == 1);
      const size_t check_n = std::min<size_t>(s.candidate_count, 8);
      assert(check_n >= 6);
      for (size_t ci = 0; ci < check_n; ++ci) {
        assert(s.candidates[ci].span_end == wlen);
      }
      if (std::string_view(w) == "wocao") {
        assert(FindCand(s, "卧槽") == 0);
        assert(FindCand(s, "我操") >= 0 && FindCand(s, "我操") < 6);
        assert(FindCand(s, "我草") >= 0 && FindCand(s, "我草") < 8);
        assert(FindCand(s, "握草") >= 0 && FindCand(s, "握草") < 8);
      }
      syime_snapshot_free(&s);
    }

    // Systemic Bug #3: No English predictive prefix or single-syllable hybrid pollution on pure pinyin.
    for (const auto& kv : std::initializer_list<std::pair<const char*, const char*>>{
             {"ca", "can"}, {"ca", "car"}, {"wo", "won"}, {"wo", "wolf"},
             {"bi", "big"}, {"women", "我men"}}) {
      syime_clear(eng);
      for (char c : std::string_view(kv.first)) syime_input_key(eng, c, 0, 0);
      SyImeSnapshot s{};
      assert(syime_get_snapshot(eng, 0, 12, &s) == 1);
      assert(FindCand(s, kv.second) < 0);
      syime_snapshot_free(&s);
    }

    // T9 long brand sentences (YouTube, Google, Twitter, Instagram, iPhone, Telegram win #0).
    assert(syime_bind_rime_session(eng, static_cast<uintptr_t>(sid), /*is_t9=*/1) == 1);
    const std::pair<const char*, const char*> csw_brands_t9[] = {
        {"649688823", "你YouTube"},
        {"64466453", "你Google"},
        {"96426492489488377426452632633", "我刚在Twitter上看到的"},
        {"9642649244678247267426452632633", "我刚在Instagram上看到的"},
        {"9434347466374494363362", "这个iPhone是真的吗"},
        {"64934946438353472636896862", "你微信和Telegram都有吗"},
    };
    for (const auto& kv : csw_brands_t9) {
      syime_clear(eng);
      for (char c : std::string_view(kv.first)) syime_input_key(eng, c, 0, 0);
      SyImeSnapshot s{};
      assert(syime_get_snapshot(eng, 0, 8, &s) == 1);
      assert(s.preedit && strip_spaces(s.preedit).size() == std::string_view(kv.first).size());
      assert(FindCand(s, kv.second) == 0);
      syime_snapshot_free(&s);
    }
    // T9 exact full-syllable compositional `shaohe` (742643) is not starved by trailing `shang+d`.
    {
      syime_clear(eng);
      for (char c : std::string_view("742643")) syime_input_key(eng, c, 0, 0);
      SyImeSnapshot s{};
      assert(syime_get_snapshot(eng, 0, 20, &s) == 1);
      assert(s.preedit && strip_spaces(s.preedit).size() == 6);
      assert(FindCand(s, "巧合") == 0);
      assert(FindCand(s, "少喝") >= 0);
      syime_snapshot_free(&s);
    }
    std::printf("[58] CSW-Brands(17/17+7typos+T9-6/6)+CleanPhrases(13/13)+Typo(15/15)+T9-shaohe PASS\n");
  }

  // Scenario 59: Optional 445-sentence noisy typo benchmark (`SONGYAN_BENCH_NOISY_TSV`).
  const std::string bench_noisy_path = EnvOrDefault("SONGYAN_BENCH_NOISY_TSV", "");
  if (!bench_noisy_path.empty() && fs::exists(bench_noisy_path)) {
    struct NoisyRow {
      std::string split;
      std::string keys;
      std::string target;
    };
    std::vector<NoisyRow> rows;
    std::ifstream in(bench_noisy_path);
    std::string line;
    while (std::getline(in, line)) {
      const size_t t1 = line.find('\t');
      const size_t t2 = (t1 != std::string::npos) ? line.find('\t', t1 + 1) : std::string::npos;
      if (t1 == std::string::npos || t2 == std::string::npos) continue;
      const std::string split = line.substr(0, t1);
      if (split == "clean_guard") continue;
      const size_t t3 = line.find('\t', t2 + 1);
      const std::string target = (t3 != std::string::npos) ? line.substr(t3 + 1) : line.substr(t2 + 1);
      rows.push_back({split, line.substr(t1 + 1, t2 - t1 - 1), target});
    }
    assert(syime_bind_rime_session(eng, static_cast<uintptr_t>(sid), 0) == 1);
    size_t s1_ok = 0, s2_ok = 0, top5_ok = 0, collapsed = 0;
    std::vector<double> lat_ms;
    lat_ms.reserve(rows.size());
    for (const auto& r : rows) {
      syime_clear(eng);
      for (char c : r.keys) syime_input_key(eng, c, 0, 0);
      SyImeSnapshot s1{}, s2{};
      auto t0 = std::chrono::steady_clock::now();
      assert(syime_get_snapshot_fast(eng, 0, 8, &s1) == 1);
      auto t1 = std::chrono::steady_clock::now();
      lat_ms.push_back(std::chrono::duration<double, std::milli>(t1 - t0).count());
      assert(syime_get_snapshot(eng, 0, 8, &s2) == 1);
      assert(s2.preedit && strip_spaces(s2.preedit) == r.keys);
      if (s2.candidate_count == 0) ++collapsed;
      if (s1.candidate_count > 0 && s1.candidates[0].text && r.target == s1.candidates[0].text) {
        ++s1_ok;
      }
      const int idx = FindCand(s2, r.target);
      if (idx == 0) ++s2_ok;
      if (idx >= 0 && idx < 5) ++top5_ok;
      syime_snapshot_free(&s1);
      syime_snapshot_free(&s2);
    }
    std::sort(lat_ms.begin(), lat_ms.end());
    std::printf(
        "[59] BenchNoisy (N=%zu): S1=%zu S2+LM=%zu (%.1f%%) Top5=%zu (%.1f%%) "
        "collapsed=%zu (p50=%.2fms p95=%.2fms) 0 preedit mismatch\n",
        rows.size(), s1_ok, s2_ok,
        100.0 * static_cast<double>(s2_ok) / static_cast<double>(rows.size()), top5_ok,
        100.0 * static_cast<double>(top5_ok) / static_cast<double>(rows.size()), collapsed,
        lat_ms[lat_ms.size() / 2], lat_ms[lat_ms.size() * 95 / 100]);
    assert(collapsed == 0);
    assert(s2_ok * 100 >= rows.size() * 40);
  } else {
    std::printf("[59] BenchNoisy:skipped (SONGYAN_BENCH_NOISY_TSV not set)\n");
  }

  // Selecting even one character changes future phrases in the user
  // dictionary. Run these contextual selections after both replay sets.
  if (session) {
    assert(syime_bind_rime_session(eng, static_cast<uintptr_t>(sid), 0));
    // A fully typed single syllable can finish a word in the editor.
    CheckExactTerm(eng, "deng", "灯", "晚上记得关", "g");
    if (!EnvOrDefault("SONGYAN_SYGR", "").empty()) {
      // Picking a character once should help on its own, without turning
      // the start of an unrelated phrase into the same character.
      auto single = TypeAndFastSnap(eng, "deng", 1);
      assert(FindCand(single, "灯") == 0 && single.candidates[0].is_user_word);
      syime_snapshot_free(&single);
      auto check_phrase = [&] {
        auto phrase = TypeAndFastSnap(eng, "dengwomen", 1);
        assert(FindCand(phrase, "等我们") == 0);
        syime_snapshot_free(&phrase);
      };
      check_phrase();
      // A less frequent character can come from a later page.
      CheckTermSelection(eng, "deng", "噔", 24);
      check_phrase();
    }
    // The complete homophones 世界 and 时节 stay distinct after editing.
    CheckExactTerm(eng, "shijie", "时节", "每到这个秋高气爽的", "jie");
    CheckLearnedWordInPieces(eng);
    // A later homophone needs the following words to beat the common reading.
    CheckExactTerm(eng, "yixueqibabanjijunfentishengshiduofen",
                   "一学期把班级均分提升十多分", "", "n");
    assert(syime_bind_rime_session(eng, static_cast<uintptr_t>(sid), 1));
    // Same digits and pronunciation as 解释. A dieting context favors 节食.
    CheckExactTerm(eng, "543744", "节食", "我不想为了减肥就天天");
    // The last four digits can finish a Chinese phrase or spell a brand.
    CheckTermSelection(eng, "96339434", "我的WiFi", 5, "", "34");
    assert(api->select_schema(sid, "songyan_flypy"));
    assert(syime_bind_rime_session(eng, static_cast<uintptr_t>(sid), 0));
    CheckExactTerm(eng, "liui", "理事", "协会选举产生新一届", "ui");
    assert(api->select_schema(sid, "songyan_pinyin"));
  }

  CheckKeypadPaging(eng, sid);
  CheckKeypadAcronym(eng, sid);
  CheckPrivatePhrase(eng, sid, false);
  CheckPrivatePhrase(eng, sid, true);

  // An English collision must not hide a learned reading. A deliberate
  // choice on the rail, a change of preference, and forgetting still win.
  assert(syime_bind_rime_session(eng, static_cast<uintptr_t>(sid), 1));
  auto rank = [&](const char* target, const char* lock = nullptr) {
    syime_set_context_left(eng, "");
    auto fast = TypeAndFastSnap(eng, "548464");
    syime_snapshot_free(&fast);
    if (lock) assert(syime_lock_syllable(eng, lock, 0, 2));
    SyImeSnapshot choices{};
    assert(syime_get_snapshot(eng, 0, 24, &choices));
    const int found = FindCand(choices, target);
    syime_snapshot_free(&choices);
    assert(found >= 0);
    return found;
  };
  for (int i = 0; i < 3; ++i) assert(syime_select_candidate(eng, rank("机厅", "ji")));
  assert(rank("机厅") == 0);
  assert(rank("力挺") == 1);
  assert(rank("力挺", "li") == 0);
  for (int i = 0; i < 3; ++i) assert(syime_select_candidate(eng, rank("力挺")));
  assert(rank("力挺") == 0);
  assert(syime_delete_candidate(eng, rank("力挺")));
  assert(rank("机厅") == 0);
  assert(syime_delete_candidate(eng, rank("机厅")));
  assert(rank("力挺") == 0);

  // Narrowing the reading should keep a learned name that fits it.
  auto narrow = [&](const char* reading) {
    syime_set_context_left(eng, "");
    auto typed = TypeAndFastSnap(eng, "93694");
    syime_snapshot_free(&typed);
    assert(syime_lock_syllable(eng, reading, 0, 3));
  };
  auto choice = [&](const char* text) {
    SyImeSnapshot menu{};
    assert(syime_get_snapshot(eng, 0, 24, &menu));
    const int index = FindCand(menu, text);
    syime_snapshot_free(&menu);
    return index;
  };
  for (int i = 0; i < 3; ++i) {
    narrow("wen");
    assert(syime_lock_syllable(eng, "xi", 3, 5));
    if (!i) {
      assert(syime_select_candidate(eng, choice("文")));
      assert(syime_select_candidate(eng, choice("希")));
    } else {
      assert(syime_select_candidate(eng, choice("文希")));
    }
  }
  narrow("wen");
  assert(choice("文希") == 0);
  assert(syime_backspace(eng));
  assert(syime_input_key(eng, '4', 0, 0));
  assert(choice("文希") == 0);
  assert(syime_unlock_last(eng));
  assert(choice("文希") == 0);
  narrow("zen");
  assert(choice("文希") < 0);
  syime_set_privacy(eng, 1);
  narrow("wen");
  assert(choice("文希") < 0);

  syime_destroy(eng);
  CheckPrivateRimeInput(api, sid);
  if (session) sylm_session_free(session);
  if (model) sylm_model_free(model);
  api->destroy_session(sid);
  // Real selections can teach the shared dictionary. Keep them after the ranking checks.
  if (traits.modules) CheckMergedKeySelection(api, prebuilt_dir);
  api->finalize();
  std::printf("\nCompleted live dictionary checks.\n");
  return 0;
}
