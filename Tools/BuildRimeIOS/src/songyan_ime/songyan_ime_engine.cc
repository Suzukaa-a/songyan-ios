// Original Songyan implementation; GPL-3.0-only (see repository LICENSE).
// Unified 3-stage native Songyan IME engine implementation.
#include "songyan_ime_engine.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <ctime>
#include <iterator>
#include <limits>
#include <optional>
#include <unordered_set>

namespace songyan::ime {

namespace {

constexpr size_t kBeamWidth = 20;
constexpr size_t kT9BeamWidth = 24;
constexpr size_t kMaxInnerSyllables = 6;
constexpr size_t kMaxPhraseSyllables = 8;  // Maximum length of an imported hotword.
constexpr size_t kMaxChainsPerPos = 512;
constexpr size_t kT9WholeWordSyllables = 4;
constexpr size_t kMaxEnglishSpanLen = 18;
static_assert(kMaxEnglishSpanLen < 31, "exact_reach_mask requires kMaxEnglishSpanLen < 31");
constexpr size_t kMaxEnTypoProbesPerDecode = 84;
constexpr size_t kMaxEnTypoFastProbesPerPos = 16;
constexpr size_t kMaxEnTypoInsProbesPerDecode = 16;
constexpr size_t kRescoreTopK = 20;
constexpr size_t kPrimaryBudget = 6;
constexpr float kT9NameMargin = 6.f;
constexpr size_t kMaxContextBytes = 192;
constexpr size_t kKeepContextBytes = 128;

constexpr float kMultiSylCohesion = 1.25f;
constexpr float kWordBoundaryPenalty = -1.15f;
constexpr float kCswBridgeBonus = 0.35f;
constexpr float kCswShortPenalty = -2.50f;
constexpr float kFrequentT9English = -5.8f;
constexpr float kSpellingEvidence = 3.f;
constexpr float kMinPhoneticLogProb = -11.f;
constexpr float kPhoneticPenalty = 1.f;

struct BeamNode {
  std::string canonical_text;
  std::string display_text;
  std::vector<uint16_t> syllable_ids;
  std::vector<std::pair<uint16_t, uint16_t>> syl_pos_ids;  // (start_pos, syllable_id).
  std::vector<std::string> display_tokens;  // CJK syllables + English tokens for preedit.
  std::vector<std::pair<uint16_t, uint16_t>> token_spans;  // (start, end) in raw_input_.
  std::string last_word;
  float score = -1e9f;
  bool has_cjk = false;
  bool has_english = false;
  bool has_upper_acronym = false;
  bool has_user_word = false;
  bool has_typo = false;
  bool phonetic_repair = false;
  bool exact_word = false;
  uint16_t word_count = 0;
};

struct SylChain {
  uint16_t end = 0;
  uint8_t len = 0;
  std::array<uint16_t, kMaxPhraseSyllables> ids{};
  std::array<uint16_t, kMaxPhraseSyllables> ends{};
  float penalty = 0.0f;
  bool has_typo = false;
  bool has_non_exact = false;
};

bool HasAsciiUpper(std::string_view text) {
  return std::any_of(text.begin(), text.end(), [](char c) { return c >= 'A' && c <= 'Z'; });
}

uint32_t HashSpanKey(std::string_view key) {
  uint32_t h = 2166136261u;
  for (unsigned char c : key) {
    h ^= c;
    h *= 16777619u;
  }
  return h;
}

// Only the Latin spelling may differ. Both sides of the word must still
// read the same when a name and a lowercase word share a digit code.
bool IsT9NameVariant(std::string_view name, std::string_view lower) {
  if (name.size() != lower.size()) return false;
  bool named = false;
  for (size_t i = 0; i < name.size(); ++i) {
    if (name[i] == lower[i]) continue;
    const char digit = LetterToT9Digit(name[i]);
    if (!digit || digit != LetterToT9Digit(lower[i])) return false;
    if (name[i] >= 'A' && name[i] <= 'Z') named = true;
  }
  return named;
}

size_t InitialWidth(std::string_view raw, size_t i) {
  const char c = raw[i];
  return i + 1 < raw.size() && raw[i + 1] == 'h' && (c == 'z' || c == 'c' || c == 's') ? 2 : 1;
}

// The dictionary accepts up to eight syllables. zh, ch and sh take
// two keys, so a valid abbreviation can be longer than eight letters.
size_t InitialCount(std::string_view raw) {
  if (raw.size() > 16 || raw.find_first_not_of("bcdfghjklmnpqrstwxyz") != std::string_view::npos)
    return 0;
  size_t count = 0;
  for (size_t i = 0; i < raw.size(); i += InitialWidth(raw, i)) ++count;
  return count <= 8 ? count : 0;
}

// A clipped chat fragment and an independent utterance can share the same
// initials. Distinguish attached particles from lexical readings such as liao.
bool StartsWithParticle(const ImeCandidate& c) {
  const auto head = SyllableSpelling(InputMode::kPinyin26, c.syllable_ids.front());
  const auto& text = c.canonical_text;
  return (head == "de" && text.starts_with("的")) || (head == "le" && text.starts_with("了")) ||
         (head == "zhe" && text.starts_with("着")) || (head == "ma" && text.starts_with("吗")) ||
         (head == "ne" && text.starts_with("呢")) || (head == "ba" && text.starts_with("吧"));
}

// Only abbreviate the final two syllables. A partial final, a corrected
// prefix or a different segmentation should keep its normal score.
bool EndsInInitialPair(std::string_view raw, const std::vector<uint16_t>& ids) {
  if (ids.size() < 3) return false;
  for (size_t i = 0; i < ids.size(); ++i) {
    auto spelling = SyllableSpelling(InputMode::kPinyin26, ids[i]);
    if (i + 2 >= ids.size()) {
      if (spelling.size() < 2) return false;
      spelling = spelling.substr(0, 1);
    }
    if (!raw.starts_with(spelling)) return false;
    raw.remove_prefix(spelling.size());
  }
  return raw.empty();
}

bool MatchesT9Keys(std::string_view raw, const std::vector<uint16_t>& ids) {
  size_t pos = 0;
  for (auto id : ids) {
    for (char c : SyllableSpelling(InputMode::kT9NineKey, id)) {
      if (pos >= raw.size() || LetterToT9Digit(c) != raw[pos++]) return false;
    }
  }
  return pos == raw.size();
}

bool MatchesSpelledKeys(std::string_view raw, const std::vector<uint16_t>& ids, InputMode mode) {
  for (auto id : ids) {
    const auto spelling = SyllableSpelling(mode, id);
    if (!raw.starts_with(spelling)) return false;
    raw.remove_prefix(spelling.size());
  }
  return raw.empty();
}

// A complete double-pinyin lattice path uses exactly two keys per
// syllable. Only the last syllable may have a single-key prefix.
bool MatchesFullSpelling(std::string_view raw, const ImeCandidate& c, InputMode mode) {
  if (c.is_user_word || c.is_typo_repaired || c.is_english || c.is_csw) return false;
  if (mode == InputMode::kDoublePinyin) return c.syllable_ids.size() * 2 == raw.size();
  if (mode == InputMode::kT9NineKey) return MatchesT9Keys(raw, c.syllable_ids);
  return MatchesSpelledKeys(raw, c.syllable_ids, mode);
}

// A reading without the opening initial may outscore every reading with it, but
// the first choice should still spell each key. Leave the shorter one right after.
void PreferOpeningInitial(std::string_view raw, size_t width, std::vector<ImeCandidate>& ranked) {
  if (!width || ranked.empty() || ranked.front().syllable_ids.empty()) return;
  const auto head = [](const ImeCandidate& c) {
    return SyllableSpelling(InputMode::kPinyin26, c.syllable_ids.front());
  };
  const auto rest = raw.substr(width);
  const auto first = head(ranked.front());
  if (first[0] != rest[0]) return;
  // Two swapped keys, such as `hz` for `zh`, use both of them.
  if (first.size() > 1 && first[1] == raw[0] && !rest.starts_with(first)) return;
  const auto kept = std::find_if(ranked.begin() + 1, ranked.end(), [&](const ImeCandidate& c) {
    return c.syllable_ids.size() > 1 && head(c).starts_with(raw.substr(0, width)) &&
           MatchesSpelledKeys(rest, {c.syllable_ids.begin() + 1, c.syllable_ids.end()},
                              InputMode::kPinyin26);
  });
  if (kept != ranked.end()) std::rotate(ranked.begin(), kept, kept + 1);
}

void MergeUserAndDictEntries(const std::vector<LexiconEntry>& user_hits,
                             const std::vector<LexiconEntry>& dict_hits,
                             size_t syl_len,
                             bool fragment,
                             std::vector<LexiconEntry>& merged) {
  merged.clear();
  if (user_hits.empty()) {
    merged = dict_hits;
    return;
  }
  const float max_delta = (syl_len <= 1) ? 0.85f : 1.40f;
  const float floor_above_top = (syl_len <= 1) ? 0.20f : 0.35f;
  for (const auto& u : user_hits) {
    const uint32_t c = std::max<uint32_t>(1u, u.commit_count);
    const float delta =
        (syl_len <= 1)
            ? std::min(max_delta, 0.25f + 0.20f * std::log1p(static_cast<float>(c - 1u)))
            : std::min(max_delta, 0.35f + 0.35f * std::log1p(static_cast<float>(c - 1u)));
    float anchored_lp = std::min(-0.50f, u.log_prob);
    if (!dict_hits.empty()) {
      const float top_dict_lp = dict_hits[0].log_prob;
      bool in_dict = false;
      float dict_lp = top_dict_lp;
      for (const auto& d : dict_hits) {
        if (d.text == u.text) {
          in_dict = true;
          dict_lp = d.log_prob;
          break;
        }
      }
      // A single character picked once is weak evidence for a different
      // phrase. Keep its learning bonus without forcing it above the usual reading.
      float raw_lp = top_dict_lp + ((syl_len <= 1) ? floor_above_top : delta);
      if (in_dict) {
        raw_lp = dict_lp + delta;
        if (!fragment || u.commit_count != 1)
          raw_lp = std::max(raw_lp, top_dict_lp + floor_above_top);
      }
      anchored_lp = std::min(-0.25f, std::min(raw_lp, top_dict_lp + max_delta));
    }
    merged.push_back({u.text, anchored_lp, /*is_user_word=*/true, u.commit_count});
  }
  for (const auto& d : dict_hits) {
    bool seen = false;
    for (const auto& m : merged) {
      if (m.text == d.text) {
        seen = true;
        break;
      }
    }
    if (!seen) merged.push_back(d);
  }
}

std::string JoinTokens(const std::vector<std::string>& toks) {
  std::string out;
  for (size_t i = 0; i < toks.size(); ++i) {
    if (i > 0) out.push_back(' ');
    out.append(toks[i]);
  }
  return out;
}

std::string FormatDisplayTokensWithSeparators(
    const std::vector<std::string>& toks,
    const std::vector<std::pair<uint16_t, uint16_t>>& spans,
    std::string_view raw_input) {
  if (toks.empty()) return {};
  if (spans.size() != toks.size()) return JoinTokens(toks);
  auto has_sep = [raw_input](size_t from, size_t to) {
    const size_t hi = std::min(to, raw_input.size());
    for (size_t p = from; p < hi; ++p) {
      if (raw_input[p] == '\'') return true;
    }
    return false;
  };
  std::string out = toks[0];
  for (size_t i = 1; i < toks.size(); ++i) {
    out.push_back(has_sep(spans[i - 1].second, spans[i].first) ? '\'' : ' ');
    out.append(toks[i]);
  }
  if (has_sep(spans.back().second, raw_input.size())) {
    out.push_back('\'');
  }
  return out;
}

// Moves syllable spans of a corrected key string onto the keys as typed.
// Keys outside the edit match from the front or from the back.
void MapSpansToTypedKeys(std::string_view fixed, std::string_view typed,
                         std::vector<std::pair<uint16_t, uint16_t>>& spans) {
  const size_t same = size_t(
      std::mismatch(fixed.begin(), fixed.end(), typed.begin(), typed.end()).first - fixed.begin());
  uint16_t from = 0;
  size_t kept = 0;
  for (const auto& span : spans) {
    const size_t back = fixed.size() - span.second;
    const size_t end = back && span.second <= same ? span.second
                       : back < typed.size() ? typed.size() - back : from;
    if (end <= from) continue;
    spans[kept++] = {from, static_cast<uint16_t>(end)};
    from = static_cast<uint16_t>(end);
  }
  spans.resize(kept);
}

bool IsAmountKey(char key) {
  return (key >= '0' && key <= '9') || key == '.';
}

std::string FormatRmbUpper(std::string_view num_str) {
  static constexpr const char* kDigits[] = {"零", "壹", "贰", "叁", "肆",
                                            "伍", "陆", "柒", "捌", "玖"};
  static constexpr const char* kSmall[] = {"", "拾", "佰", "仟"};
  static constexpr const char* kBig[] = {"", "万", "亿", "兆"};
  size_t dot = num_str.find('.');
  std::string_view int_part = (dot == std::string_view::npos) ? num_str : num_str.substr(0, dot);
  std::string_view dec_part =
      (dot == std::string_view::npos) ? std::string_view{} : num_str.substr(dot + 1);
  if (int_part.empty() || dec_part.size() > 2) return {};
  for (char c : int_part) {
    if (c < '0' || c > '9') return {};
  }
  for (char c : dec_part) {
    if (c < '0' || c > '9') return {};
  }
  while (int_part.size() > 1 && int_part.front() == '0') int_part.remove_prefix(1);
  if (int_part.size() > 16) return {};
  std::string int_zh;
  if (int_part == "0") {
    int_zh = "零";
  } else {
    std::vector<std::string_view> groups;
    size_t pos = int_part.size();
    while (pos > 0) {
      size_t s = (pos >= 4) ? (pos - 4) : 0;
      groups.push_back(int_part.substr(s, pos - s));
      pos = s;
    }
    std::reverse(groups.begin(), groups.end());
    bool need_zero = false;
    for (size_t gi = 0; gi < groups.size(); ++gi) {
      const size_t big_idx = groups.size() - gi - 1;
      const auto grp = groups[gi];
      bool has_nz = false;
      std::string grp_out;
      for (size_t i = 0; i < grp.size(); ++i) {
        const int d = grp[i] - '0';
        const size_t unit = grp.size() - i - 1;
        if (d == 0) {
          if (has_nz || !int_zh.empty()) need_zero = true;
        } else {
          if (need_zero) {
            grp_out.append(kDigits[0]);
            need_zero = false;
          }
          grp_out.append(kDigits[d]);
          grp_out.append(kSmall[unit]);
          has_nz = true;
        }
      }
      if (has_nz) {
        int_zh.append(grp_out);
        int_zh.append(kBig[big_idx]);
        need_zero = false;
      } else if (!int_zh.empty()) {
        need_zero = true;
      }
    }
  }
  if (dec_part.empty() || dec_part == "0" || dec_part == "00") {
    return int_zh + "元整";
  }
  const int jiao = dec_part[0] - '0';
  const int fen = (dec_part.size() >= 2) ? (dec_part[1] - '0') : 0;
  std::string out = int_zh + "元";
  if (jiao > 0) {
    out.append(kDigits[jiao]);
    out.append("角");
  } else if (fen > 0) {
    out.append("零");
  }
  if (fen > 0) {
    out.append(kDigits[fen]);
    out.append("分");
  } else {
    out.append("整");
  }
  return out;
}

void CollectDateTriggers(std::string_view raw, std::vector<std::string>& out) {
  out.clear();
  if (raw.empty() || raw.size() > 24) return;
  auto fmt_time = [](const char* fmt) -> std::string {
    std::time_t now = std::time(nullptr);
    std::tm tm_buf{};
#if defined(_WIN32)
    localtime_s(&tm_buf, &now);
#else
    localtime_r(&now, &tm_buf);
#endif
    char buf[64];
    const size_t n = std::strftime(buf, sizeof(buf), fmt, &tm_buf);
    return std::string(buf, n);
  };
  if (raw == "rq" || raw == "date") {
    out.push_back(fmt_time("%Y-%m-%d"));
    out.push_back(fmt_time("%Y年%m月%d日"));
    out.push_back(fmt_time("%Y/%m/%d"));
    out.push_back(fmt_time("%Y%m%d"));
    return;
  }
  if (raw == "sj" || raw == "time") {
    out.push_back(fmt_time("%H:%M"));
    out.push_back(fmt_time("%H:%M:%S"));
    out.push_back(fmt_time("%H时%M分%S秒"));
    return;
  }
  if (raw == "xq" || raw == "week") {
    static constexpr const char* kWkZh[] = {"日", "一", "二", "三", "四", "五", "六"};
    static constexpr const char* kWkEn[] = {"Sunday", "Monday", "Tuesday", "Wednesday",
                                            "Thursday", "Friday", "Saturday"};
    std::time_t now = std::time(nullptr);
    std::tm tm_buf{};
#if defined(_WIN32)
    localtime_s(&tm_buf, &now);
#else
    localtime_r(&now, &tm_buf);
#endif
    const int w = (tm_buf.tm_wday >= 0 && tm_buf.tm_wday <= 6) ? tm_buf.tm_wday : 0;
    out.push_back(std::string("星期") + kWkZh[w]);
    out.push_back(std::string("周") + kWkZh[w]);
    out.push_back(kWkEn[w]);
    return;
  }
  if (raw == "dt" || raw == "datetime") {
    out.push_back(fmt_time("%Y-%m-%d %H:%M:%S"));
    out.push_back(fmt_time("%Y-%m-%dT%H:%M:%S"));
    return;
  }
  if (raw == "ts" || raw == "timestamp") {
    out.push_back(std::to_string(static_cast<long long>(std::time(nullptr))));
    return;
  }
}

std::string FormatSyllablesPreedit(InputMode mode, const std::vector<uint16_t>& ids) {
  std::string out;
  for (size_t i = 0; i < ids.size(); ++i) {
    if (i > 0) out.push_back(' ');
    out.append(SyllableSpelling(mode, ids[i]));
  }
  return out;
}

enum class PhoneticSearch { kBroken, kFragmented, kAlternative };

// A nonstandard initial can split into individually valid syllables, such
// as "fu an jing" for "huan jing". Require a common dictionary word with
// one unchanged syllable instead of adding fuzzy edges to the whole beam.
std::optional<BeamNode> PhoneticWord(const std::string& raw, SyllableLattice& lattice,
                                     const IImeLexicon& lexicon, float threshold,
                                     PhoneticSearch search, size_t locked_prefix,
                                     DoublePinyinLayout layout = DoublePinyinLayout::kXiaohe) {
  const auto mode = lattice.mode;
  const auto n = raw.size();
  std::optional<BeamNode> result;
  LatticeEdge repaired;
  std::vector<LexiconEntry> hits;
  auto check = [&](size_t split, bool first) {
    const auto input = first ? raw.substr(0, split) : raw.substr(split);
    for (const auto& alt : LookupFuzzyReadings(input, mode, layout)) {
      if (search == PhoneticSearch::kAlternative) {
        // An intact reading may suggest one sound change, never a combination.
        constexpr auto allowed = kFuzzyNL | kFuzzyZhZ | kFuzzyChC | kFuzzyShS | kFuzzyFH |
                                 kFuzzyInIng | kFuzzyAnAng | kFuzzyEnEng;
        if (!(alt.flags & allowed) || (alt.flags & (alt.flags - 1))) continue;
      } else {
        if (!(alt.flags == kFuzzyZhZ || alt.flags == kFuzzyChC ||
              alt.flags == kFuzzyShS || alt.flags == kFuzzyFH)) continue;
        const bool dropped_h = mode == InputMode::kPinyin26 && search == PhoneticSearch::kFragmented &&
                               n >= 6 && alt.flags != kFuzzyFH && alt.spelling[1] != 'h';
        if (!dropped_h && LookupMandarinId(alt.spelling) != kInvalidSyllableId) continue;
      }
      for (const auto& e : lattice.edges[first ? split : 0]) {
        if (!e.is_exact || e.end != (first ? n : split)) continue;
        const uint16_t ids[] = {first ? alt.id : e.syllable_id, first ? e.syllable_id : alt.id};
        lexicon.LookupWords(mode, ids, 2, 1, hits);
        if (hits.empty() || hits.front().log_prob <= threshold) continue;
        const auto& hit = hits.front();
        threshold = hit.log_prob;
        auto& candidate = result.emplace();
        candidate.canonical_text = hit.text;
        candidate.display_text = lexicon.ConvertScript(hit.text);
        candidate.syllable_ids.assign(ids, ids + 2);
        candidate.score = hit.log_prob - kPhoneticPenalty;
        if (search == PhoneticSearch::kAlternative) continue;
        candidate.syl_pos_ids = {{0, ids[0]}, {static_cast<uint16_t>(split), ids[1]}};
        if (mode == InputMode::kT9NineKey) {
          const std::string exact(SyllableSpelling(mode, e.syllable_id));
          candidate.display_tokens = {first ? alt.spelling : exact, first ? exact : alt.spelling};
        } else {
          candidate.display_tokens = {raw.substr(0, split), raw.substr(split)};
        }
        candidate.has_cjk = true;
        candidate.has_typo = true;
        candidate.phonetic_repair = true;
        candidate.word_count = 1;
        repaired.start = static_cast<uint16_t>(first ? 0 : split);
        repaired.end = static_cast<uint16_t>(first ? split : n);
        repaired.syllable_id = alt.id;
        repaired.is_fuzzy = true;
      }
    }
  };
  for (size_t split = 2; split <= kMaxSyllableKeys && split + 2 <= n; ++split) {
    if (n - split > kMaxSyllableKeys) continue;
    if (locked_prefix && split != locked_prefix) continue;
    if (!locked_prefix) check(split, true);
    check(split, false);
  }
  if (result && search != PhoneticSearch::kAlternative)
    lattice.edges[repaired.start].push_back(repaired);
  return result;
}

// The user may have typed a valid but different pronunciation. Offer a
// dictionary-backed alternative after ranking, without changing the reading
// rail or spending a model slot on a speculative correction.
void SuggestPhoneticWord(const std::string& raw, SyllableLattice& lattice,
                         const IImeLexicon& lexicon, DoublePinyinLayout layout,
                         std::vector<ImeCandidate>& candidates) {
  constexpr size_t kKeep = 4;
  const auto ordinary = [&](const ImeCandidate& c) {
    return !c.is_special && !c.is_user_word && !c.is_english && !c.is_csw &&
           c.span_start == 0 && c.span_end == raw.size();
  };
  const auto& lead = candidates.front();
  if (!ordinary(lead) || lead.syllable_ids.size() != 2) return;
  auto repair = PhoneticWord(raw, lattice, lexicon, kMinPhoneticLogProb,
                             PhoneticSearch::kAlternative, 0, layout);
  if (!repair) return;
  auto existing = std::find_if(candidates.begin(), candidates.end(), [&](const auto& c) {
    return c.text == repair->display_text || c.canonical_text == repair->canonical_text;
  });
  const size_t limit = existing - candidates.begin();
  if (existing != candidates.end() &&
      (limit <= kKeep || !ordinary(*existing) || existing->is_exact_word)) return;

  // Compare dictionary frequencies, never the model scores of different
  // tokenizations. A competing exact reading also counts as evidence.
  std::vector<LexiconEntry> words;
  for (size_t i = 0; i < std::min(kKeep, candidates.size()); ++i) {
    const auto& c = candidates[i];
    if (!ordinary(c) || c.is_typo_repaired || c.syllable_ids.size() != 2 ||
        (i && (!c.is_exact_word || c.syllable_ids == lead.syllable_ids))) continue;
    lexicon.LookupWords(lattice.mode, c.syllable_ids.data(), 2, 1, words);
    if (!words.empty() &&
        repair->score + kPhoneticPenalty <= words.front().log_prob + kSpellingEvidence) return;
  }

  ImeCandidate option;
  if (existing != candidates.end()) {
    option = std::move(*existing);
  } else {
    option.text = std::move(repair->display_text);
    option.canonical_text = std::move(repair->canonical_text);
    option.syllable_ids = std::move(repair->syllable_ids);
    option.frontier_syllable_id = option.syllable_ids.front();
    option.span_end = static_cast<uint16_t>(raw.size());
    option.score = repair->score;
    option.is_sentence = option.is_typo_repaired = option.is_phonetic_repair = true;
    option.display_syllables = FormatSyllablesPreedit(lattice.mode, option.syllable_ids);
  }
  for (size_t i = kKeep; i < limit; ++i) {
    auto& c = candidates[i];
    if (!ordinary(c) || c.is_exact_word) continue;
    // Rare words may reach the first page as two characters even though
    // the dictionary contains the complete word under the same reading.
    if (i == kKeep && !c.is_typo_repaired && c.syllable_ids.size() == 2) {
      lexicon.LookupWords(lattice.mode, c.syllable_ids.data(), 2, kShortPhraseScanLimit, words);
      if (std::any_of(words.begin(), words.end(), [&](const auto& word) {
            return word.text == c.canonical_text;
          })) continue;
    }
    std::swap(c, option);
  }
  if (existing == candidates.end()) candidates.push_back(std::move(option));
  else *existing = std::move(option);
}

// A fuzzy reading consumes the keys for "zuang" even though the dictionary
// records "zhuang". Keep the spelling aligned with the user's digits.
std::string_view T9Spelling(uint16_t id, std::string_view digits, uint32_t flags) {
  const auto& syllable = kMandarinSyllables[id];
  // The same digits can be a full fuzzy reading (si) and the start of shi.
  const std::string_view code = syllable.digits;
  if ((flags ? code : code.substr(0, digits.size())) != digits) {
    for (const auto& reading : LookupFuzzyReadings(std::string(digits), InputMode::kT9NineKey)) {
      if (reading.id == id && (!flags || (reading.flags & flags) == reading.flags))
        return reading.spelling;
    }
  }
  return std::string_view(syllable.spelling).substr(0, digits.size());
}

// Dictionary readings omit the user's fuzzy initials and finals. Recover their
// original widths, including contractions such as zheng -> zen, on the live lattice.
std::string FuzzySpelling(const SyllableLattice& lattice, const std::vector<uint16_t>& ids,
                          std::string_view raw, uint32_t flags) {
  const size_t n = raw.size();
  std::string text;
  std::vector<bool> dead(n * ids.size());
  int total = 0;
  auto visit = [&](auto&& self, size_t i, size_t pos) -> bool {
    if (pos == n || i == ids.size()) return pos == n && i == ids.size();
    if (dead[i * n + pos]) return false;
    for (const auto& e : lattice.edges[pos]) {
      if (e.syllable_id != ids[i] || (!e.is_exact && !e.is_fuzzy)) continue;
      const auto digits = raw.substr(pos, e.end - pos);
      const auto start = text.size();
      if (i) text.push_back(' ');
      text.append(lattice.mode == InputMode::kT9NineKey ? T9Spelling(ids[i], digits, flags) : digits);
      if (self(self, i + 1, e.end)) {
        total += e.is_fuzzy || (lattice.mode == InputMode::kT9NineKey &&
                                 std::string_view(kMandarinSyllables[ids[i]].digits) != digits);
        return true;
      }
      text.resize(start);
    }
    dead[i * n + pos] = true;
    return false;
  };
  if (!visit(visit, 0, 0) || total < 2) return {};
  return text;
}

// Even without a full dictionary hit the phonetic path still belongs to the user.
std::string T9Reading(const SyllableLattice& lattice, std::string_view raw, uint32_t flags) {
  std::string text;
  for (size_t pos = 0; pos < raw.size();) {
    if (raw[pos] < '2' || raw[pos] > '9') {
      text += raw[pos++];
      continue;
    }
    if (!text.empty() && text.back() != '\'') text += ' ';
    const LatticeEdge* best = nullptr;
    for (const auto& edge : lattice.edges[pos]) {
      if (edge.is_typo || !lattice.can_reach_end[edge.end]) continue;
      if (!best || edge.end > best->end || (edge.end == best->end && edge.penalty < best->penalty))
        best = &edge;
    }
    if (best) {
      text.append(T9Spelling(best->syllable_id, raw.substr(pos, best->end - pos), flags));
      pos = best->end;
    } else {
      constexpr std::string_view initials = "adgjmptw";
      text += initials[raw[pos++] - '2'];
    }
  }
  return text;
}

bool IsAllAsciiAlpha(std::string_view s) {
  if (s.empty()) return false;
  for (char c : s) {
    if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'))) return false;
  }
  return true;
}

// An exact Latin word can cost several model tokens. A lower LM score alone
// should not delete it from a mixed-language phrase.
std::string LatinWords(std::string_view text) {
  std::string words;
  bool in_word = false;
  for (char c : text) {
    if (c >= 'A' && c <= 'Z') c += 'a' - 'A';
    if (c >= 'a' && c <= 'z') {
      if (!in_word && !words.empty()) words += ' ';
      words += c;
      in_word = true;
    } else {
      in_word = false;
    }
  }
  return words;
}

ImeCandidate SpellingCandidate(const SpellingMatch& match, std::string text, size_t end) {
  ImeCandidate c;
  c.text = std::move(text);
  c.canonical_text = match.text;
  c.syllable_ids = match.ids;
  c.span_end = static_cast<uint16_t>(end);
  c.is_sentence = c.syllable_ids.size() > 1;
  c.is_typo_repaired = match.edit > 0;
  c.frontier_syllable_id = match.ids.front();
  return c;
}

// Insert from the back at a fixed boundary. A partial reading, user phrase
// or special candidate can occupy the first slot without reversing the offers.
void InsertSpellingAlternatives(std::vector<ImeCandidate>& candidates,
                                std::vector<ImeCandidate>& alternatives, size_t end,
                                size_t first, bool keep_exact) {
  for (auto it = alternatives.rbegin(); it != alternatives.rend(); ++it) {
    for (size_t i = first; i < candidates.size(); ++i) {
      auto& c = candidates[i];
      if (c.is_special || c.is_user_word || c.span_start || c.span_end != end ||
          (keep_exact && c.is_exact_word)) continue;
      std::swap(*it, c);
    }
    candidates.push_back(std::move(*it));
  }
}

// A two-letter abbreviation can share every key with a valid reading.
// Keep it out of the Chinese beam. Picking only the abbreviation must
// leave the rest of a mixed phrase editable.
void OfferAcronym(const IImeLexicon& lexicon, InputMode mode, std::string_view raw,
                  std::vector<ImeCandidate>& menu) {
  const size_t n = raw.size();
  if (n < 2 || n > kMaxEnglishSpanLen || menu.empty() || menu.front().is_special ||
      (mode == InputMode::kDoublePinyin && n % 2 != 0) || raw.find('\'') != raw.npos)
    return;
  const bool digits = mode == InputMode::kT9NineKey;
  const float floor = digits ? -8.f : -9.5f;
  std::vector<EnglishEntry> words;
  std::vector<ImeCandidate> added;
  for (size_t offset : {size_t{0}, n - 2}) {
    auto prefix = menu.end();
    if (offset) {
      prefix = std::find_if(menu.begin(), menu.end(), [&](const auto& c) {
        return c.span_start == 0 && c.span_end == offset && !c.syllable_ids.empty() &&
               !c.is_typo_repaired && !c.is_special && !c.is_csw && !c.is_english && !c.is_user_word;
      });
      if (prefix == menu.end()) break;
    }
    lexicon.LookupEnglish(raw.substr(offset, 2), digits, true, 8, words);
    for (const auto& word : words) {
      if (word.log_prob < floor) break;
      if (!word.exact_match || word.text.size() != 2 || word.lower.size() != 2 ||
          !std::all_of(word.text.begin(), word.text.end(), [](char c) { return c >= 'A' && c <= 'Z'; }))
        continue;
      ImeCandidate offer;
      if (offset) {
        offer = *prefix;
        offer.is_exact_word = false;
        offer.is_sentence = offer.is_csw = true;
        // The preedit follows the typed reading, not this later option.
        offer.display_syllables.clear();
      } else {
        offer.is_english = true;
      }
      offer.text += word.text;
      offer.canonical_text += word.text;
      offer.span_end = static_cast<uint16_t>(offset + 2);
      offer.score += word.log_prob;
      const auto same = [&](const auto& c) { return c.text == offer.text; };
      if (std::any_of(menu.begin(), menu.end(), same) || std::any_of(added.begin(), added.end(), same))
        continue;
      added.push_back(std::move(offer));
      if (added.size() == (n == 2 ? 3u : 2u)) break;
    }
    if (n == 2 || !added.empty()) break;
  }
  if (added.size() > 1 && added.front().span_end < n)
    std::reverse(added.begin(), added.end());
  InsertSpellingAlternatives(menu, added, n, 9, true);
}

}  // namespace

uint32_t ExactCjkReachMask(const SyllableLattice& lattice,
                           std::string_view raw_input,
                           size_t pos,
                           size_t max_len) {
  if (pos >= raw_input.size() || max_len == 0) return 1u;
  const size_t limit = std::min<size_t>({max_len, raw_input.size() - pos, 30u});
  uint32_t mask = 1u;
  for (size_t off = 0; off < limit; ++off) {
    if ((mask & (1u << off)) == 0) continue;
    const size_t p = pos + off;
    if (raw_input[p] == '\'') {
      mask |= (1u << (off + 1));
      continue;
    }
    if (p >= lattice.edges.size()) continue;
    for (const auto& e : lattice.edges[p]) {
      if (!e.is_exact) continue;
      if (e.end <= pos + limit) {
        mask |= (1u << (e.end - pos));
      }
    }
  }
  return mask;
}

ImeEngine::ImeEngine(std::shared_ptr<IImeLexicon> lexicon,
                     std::shared_ptr<IImeScorer> scorer)
    : lexicon_(std::move(lexicon)), scorer_(std::move(scorer)) {}

void ImeEngine::SetConfig(const ImeConfig& config) {
  config_ = config;
  ApplyPrivacy(config.privacy_guard);
  locks_.clear();
  InvalidateDecode();
}

void ImeEngine::UpdateOptionsPreservingComposition(const ImeConfig& config) {
  config_.allowed_packs = config.allowed_packs;
  config_.fuzzy_flags = config.fuzzy_flags;
  config_.enable_typo = config.enable_typo;
  config_.enable_abbrev = config.enable_abbrev;
  config_.enable_csw = config.enable_csw;
  config_.enable_jyutping_forgiving = config.enable_jyutping_forgiving;
  config_.enable_date_triggers = config.enable_date_triggers;
  config_.enable_emoji = config.enable_emoji;
  ApplyPrivacy(config.privacy_guard);
  InvalidateDecode();
}

bool ImeEngine::ConfigureForSchema(std::string_view schema_id, bool is_t9_layout) {
  const SchemaRoute route = RouteSongyanSchema(schema_id, is_t9_layout);
  if (!route.handled) return false;
  config_.schema_id = std::string(schema_id);
  config_.mode = route.mode;
  config_.dp_layout = route.dp_layout;
  config_.allowed_packs = route.allowed_packs;
  locks_.clear();
  InvalidateDecode();
  return true;
}

void ImeEngine::SetLexicon(std::shared_ptr<IImeLexicon> lexicon) {
  lexicon_ = std::move(lexicon);
  Clear();
}

void ImeEngine::SetScorer(std::shared_ptr<IImeScorer> scorer) {
  scorer_ = std::move(scorer);
  InvalidateDecode();
}

const std::string& ImeEngine::SetContextLeft(std::string context_left) {
  if (config_.privacy_guard || context_left_ == context_left) return context_left_;
  // Editors echo a wider slice, also after punctuation or a paste that did not go
  // through the decoder. Reinstating the discarded prefix would force another full prefill.
  const size_t at = context_windowed_ && !context_left_.empty() ? context_left.rfind(context_left_)
                                                                : std::string::npos;
  if (at != std::string::npos) context_left.erase(0, at);
  if (context_left == context_left_) return context_left_;
  context_windowed_ = at != std::string::npos;
  context_left_ = std::move(context_left);
  // A new window starts at the size the next commits can append to.
  TrimContext(context_windowed_ ? kMaxContextBytes : kKeepContextBytes);
  InvalidateDecode();
  return context_left_;
}

void ImeEngine::TrimContext(size_t limit) {
  if (context_left_.size() <= limit) return;
  // Leave room for the next words. Dropping just the first character on
  // every commit would invalidate the entire cached attention prefix.
  size_t cut = context_left_.size() - kKeepContextBytes;
  while (cut < context_left_.size() &&
         (static_cast<unsigned char>(context_left_[cut]) & 0xC0u) == 0x80u) {
    ++cut;
  }
  context_left_.erase(0, cut);
  context_windowed_ = true;
}

void ImeEngine::SetPrivacyGuard(bool enabled) {
  if (config_.privacy_guard == enabled) return;
  ApplyPrivacy(enabled);
  InvalidateDecode();
}

void ImeEngine::ApplyPrivacy(bool enabled) {
  config_.privacy_guard = enabled;
  if (enabled) {
    context_left_.clear();
    context_windowed_ = false;
  }
}

void ImeEngine::InvalidateDecode() {
  generation_.fetch_add(1, std::memory_order_acq_rel);
  dirty_ = true;
  lm_rescored_ = false;
  primary_candidates_.clear();
  paged_homophones_.clear();
  homophone_sources_.clear();
}

size_t ImeEngine::LockFrontier() const {
  size_t frontier = 0;
  for (const auto& lk : locks_) {
    if (lk.end > frontier) frontier = lk.end;
  }
  while (frontier < raw_input_.size() && raw_input_[frontier] == '\'') ++frontier;
  return frontier;
}

bool ImeEngine::InputKey(char ch, float dx, float dy) {
  const bool rmb_amount_char =
      IsAmountKey(ch) && config_.enable_date_triggers && confirmed_.empty() &&
      (config_.mode == InputMode::kPinyin26 || config_.mode == InputMode::kDoublePinyin) &&
      raw_input_.starts_with("rmb");
  if (!rmb_amount_char && !IsModeInputKey(ch, config_.mode, config_.dp_layout)) return false;
  last_commit_text_.clear();

  const size_t pos = std::min(cursor_pos_, raw_input_.size());
  raw_input_.insert(raw_input_.begin() + static_cast<std::ptrdiff_t>(pos), ch);
  cursor_pos_ = pos + 1;

  // Drop locks & touch samples at or after edit position.
  locks_.erase(std::remove_if(locks_.begin(), locks_.end(),
                              [pos](const PrefixLock& lk) { return lk.end > pos; }),
               locks_.end());
  touch_trace_.erase(
      std::remove_if(touch_trace_.begin(), touch_trace_.end(),
                     [pos](const TouchOffset& t) { return t.pos >= pos; }),
      touch_trace_.end());
  if (dx != 0.0f || dy != 0.0f) {
    char lc = ch;
    if (lc >= 'A' && lc <= 'Z') lc = static_cast<char>(lc - 'A' + 'a');
    touch_trace_.push_back({static_cast<uint16_t>(pos), lc, dx, dy});
  }
  InvalidateDecode();
  return true;
}

bool ImeEngine::InputString(std::string_view keys) {
  bool ok = true;
  for (char c : keys) {
    if (!InputKey(c)) ok = false;
  }
  return ok;
}

bool ImeEngine::Backspace() {
  last_commit_text_.clear();

  // 1. Pop latest prefix lock ONLY when cursor is at or before that lock's end.
  //    If the user typed more digits after locking (e.g. locked `hen` [0..3],
  //    mistyped `7` at pos 9), Backspace MUST delete `7` first while keeping `hen`!
  if (!locks_.empty() && cursor_pos_ <= locks_.back().end) {
    locks_.pop_back();
    InvalidateDecode();
    return true;
  }

  // 2. Delete key before cursor in raw_input_.
  if (cursor_pos_ > 0 && !raw_input_.empty()) {
    const size_t del_pos = cursor_pos_ - 1;
    raw_input_.erase(raw_input_.begin() + static_cast<std::ptrdiff_t>(del_pos));
    cursor_pos_ = del_pos;
    locks_.erase(std::remove_if(locks_.begin(), locks_.end(),
                                [del_pos](const PrefixLock& lk) { return lk.end > del_pos; }),
                 locks_.end());
    touch_trace_.erase(
        std::remove_if(touch_trace_.begin(), touch_trace_.end(),
                       [del_pos](const TouchOffset& t) { return t.pos >= del_pos; }),
        touch_trace_.end());
    // Never leave a zombie state with empty raw_input_ + non-empty confirmed_ (0 candidates).
    if (raw_input_.empty() && !confirmed_.empty()) {
      const ConfirmedSpan last = std::move(confirmed_.back());
      confirmed_.pop_back();
      raw_input_ = last.raw_keys;
      cursor_pos_ = raw_input_.size();
      locks_.clear();
      touch_trace_.clear();
    }
    InvalidateDecode();
    return true;
  }

  // 3. Unconfirm most recent partially confirmed span back into raw_input_.
  if (!confirmed_.empty()) {
    const ConfirmedSpan last = std::move(confirmed_.back());
    confirmed_.pop_back();
    raw_input_.insert(0, last.raw_keys);
    cursor_pos_ = last.raw_keys.size();
    locks_.clear();
    for (auto& t : touch_trace_) t.pos += cursor_pos_;
    InvalidateDecode();
    return true;
  }

  return false;
}

void ImeEngine::ClearEnTypoCache() {
  for (auto& entry : en_typo_cache_) {
    entry.valid = false;
    entry.key.clear();
    entry.best = {};
    entry.penalty = 0.0f;
  }
}

void ImeEngine::Clear() {
  raw_input_.clear();
  cursor_pos_ = 0;
  touch_trace_.clear();
  confirmed_.clear();
  locks_.clear();
  last_commit_text_.clear();
  ClearEnTypoCache();
  InvalidateDecode();
}

bool ImeEngine::MoveCursor(size_t pos) {
  if (pos > raw_input_.size()) return false;
  cursor_pos_ = pos;
  // Spelling repair is available only with the caret at the end.
  InvalidateDecode();
  return true;
}

bool ImeEngine::LockSyllable(std::string_view spelling, uint16_t span_start, uint16_t span_end) {
  if (span_start >= span_end || span_end > raw_input_.size()) return false;
  const uint16_t sid = LookupSyllableId(config_.mode, spelling);
  if (sid == kInvalidSyllableId) return false;

  // Keep only locks strictly before span_start to maintain monotonic chained locks.
  locks_.erase(std::remove_if(locks_.begin(), locks_.end(),
                              [span_start](const PrefixLock& lk) { return lk.end > span_start; }),
               locks_.end());
  PrefixLock lk;
  lk.start = span_start;
  lk.end = span_end;
  lk.syllable_id = sid;
  lk.spelling = std::string(SyllableSpelling(config_.mode, sid));
  locks_.push_back(std::move(lk));
  InvalidateDecode();
  return true;
}

bool ImeEngine::UnlockLast() {
  if (locks_.empty()) return false;
  locks_.pop_back();
  InvalidateDecode();
  return true;
}

void ImeEngine::ClearLocks() {
  if (locks_.empty()) return;
  locks_.clear();
  InvalidateDecode();
}

bool ImeEngine::DecodeViterbiAndCsw() {
  has_initial_word_ = false;
  phrase_page_loaded_ = false;
  primary_candidates_.clear();
  paged_homophones_.clear();
  homophone_sources_.clear();

  const size_t n = raw_input_.size();
  if (n == 0 || !lexicon_) {
    lattice_ = {};
    return true;
  }

  // Optional custom_phrase.txt exact matches (highest priority on exact code match).
  std::unordered_set<std::string> emitted_text;
  auto push_unique_cand = [&](ImeCandidate&& c) {
    if (!emitted_text.insert(c.text).second) return false;
    primary_candidates_.push_back(std::move(c));
    return true;
  };

  if (!config_.privacy_guard && confirmed_.empty()) {
    std::vector<LexiconEntry> custom_hits;
    lexicon_->LookupCustomPhrases(raw_input_, 4, custom_hits);
    for (const auto& cp : custom_hits) {
      ImeCandidate c;
      c.text = lexicon_->ConvertScript(cp.text);
      c.canonical_text = cp.text;
      c.span_start = 0;
      c.span_end = static_cast<uint16_t>(n);
      c.score = cp.log_prob;
      c.is_special = true;
      push_unique_cand(std::move(c));
    }
  }

  // A pinyin path may skip digits while claiming the whole composition.
  // Keep an edited or unrepresentable amount verbatim.
  if ((config_.mode == InputMode::kPinyin26 || config_.mode == InputMode::kDoublePinyin) &&
      std::any_of(raw_input_.begin(), raw_input_.end(), IsAmountKey)) {
    lattice_ = {};
    ImeCandidate amount;
    if (config_.enable_date_triggers && confirmed_.empty() && raw_input_.starts_with("rmb")) {
      amount.text = FormatRmbUpper(std::string_view(raw_input_).substr(3));
    }
    if (amount.text.empty()) amount.text = raw_input_;
    amount.canonical_text = amount.text;
    amount.span_end = static_cast<uint16_t>(n);
    amount.score = 1.0f;
    amount.is_special = true;
    push_unique_cand(std::move(amount));
    return true;
  }

  FrontendOptions fopts;
  fopts.mode = config_.mode;
  fopts.dp_layout = config_.dp_layout;
  fopts.fuzzy_flags = config_.fuzzy_flags;
  fopts.enable_typo = config_.enable_typo;
  fopts.enable_abbrev = config_.enable_abbrev;
  fopts.enable_jyutping_forgiving = config_.enable_jyutping_forgiving;

  lattice_ = BuildSyllableLattice(raw_input_, fopts, locks_, touch_trace_);

  // Pre-sort edges at each position by tier (exact -> fuzzy -> typo -> abbrev/prefix),
  // then by (penalty, common_rank) so bounded chain search never lets single-letter
  // abbrev edges crowd out localized typo repairs.
  auto edge_tier = [](const LatticeEdge& e) -> int {
    if (e.is_exact) return 0;
    if (e.is_fuzzy) return 1;
    if (e.is_typo) return 2;
    return 3;
  };
  for (auto& bucket : lattice_.edges) {
    std::sort(bucket.begin(), bucket.end(),
              [this, &edge_tier](const LatticeEdge& a, const LatticeEdge& b) {
                const int ta = edge_tier(a);
                const int tb = edge_tier(b);
                if (ta != tb) return ta < tb;
                if (std::abs(a.penalty - b.penalty) > 1e-4f) return a.penalty < b.penalty;
                const uint16_t ra = SyllableCommonRank(config_.mode, a.syllable_id);
                const uint16_t rb = SyllableCommonRank(config_.mode, b.syllable_id);
                if (ra != rb) return ra < rb;
                return a.end > b.end;
              });
  }

  std::vector<std::vector<BeamNode>> dp(n + 1);
  const bool keep_names = config_.mode == InputMode::kT9NineKey && config_.enable_csw &&
                          scorer_ && config_.lm_weight > 0 && !config_.privacy_guard &&
                          locks_.empty() && !config_.fuzzy_flags && cursor_pos_ == n;
  std::vector<BeamNode> continuations;
  BeamNode root;
  root.score = 0.0f;
  if (!confirmed_.empty()) root.last_word = confirmed_.back().canonical_text;
  dp[0].push_back(std::move(root));

  std::vector<LexiconEntry> dict_hits;
  std::vector<LexiconEntry> user_hits;
  std::vector<LexiconEntry> merged_hits;
  std::vector<EnglishEntry> en_hits;
  std::vector<SylChain> chains;
  dict_hits.reserve(8);
  user_hits.reserve(8);
  merged_hits.reserve(16);
  en_hits.reserve(8);
  chains.reserve(kMaxChainsPerPos);

  auto merge_words = [&](const uint16_t* ids, size_t len, bool whole) {
    const bool fragment = !whole && len == 1 && !IsJyutpingMode(config_.mode);
    if (fragment && !user_hits.empty() && !dict_hits.empty()) {
      // A learned character on a later page is still a dictionary match.
      // Look up its weight without widening the ordinary search beam.
      std::vector<std::string_view> missing;
      for (const auto& u : user_hits) {
        if (u.commit_count == 1 &&
            std::none_of(dict_hits.begin(), dict_hits.end(),
                         [&](const auto& d) { return d.text == u.text; }))
          missing.push_back(u.text);
      }
      size_t offset = dict_hits.size();
      std::vector<LexiconEntry> page;
      while (!missing.empty()) {
        bool more;
        lexicon_->LookupSingleChars(config_.mode, ids[0], offset, 32, page, more);
        for (auto& d : page) {
          auto match = std::find(missing.begin(), missing.end(), d.text);
          if (match == missing.end()) continue;
          dict_hits.push_back(std::move(d));
          missing.erase(match);
          if (missing.empty()) break;
        }
        if (!more) break;
        offset += page.size();
      }
    }
    MergeUserAndDictEntries(user_hits, dict_hits, len, fragment, merged_hits);
  };

  const size_t beam_width =
      (config_.mode == InputMode::kT9NineKey) ? kT9BeamWidth : kBeamWidth;
  // A full beam can only replace an entry with a better one. Its last
  // observed minimum stays a lower bound even after deduplication or a
  // suffix replacement. Reject losing paths before copying their histories.
  std::vector<float> floor(n + 1, -std::numeric_limits<float>::infinity());
  auto push_beam = [beam_width](std::vector<BeamNode>& dst, BeamNode&& node,
                                size_t max_same_last = 5, float* lower_bound = nullptr) {
    // Deduplicate identical canonical_text keeping highest score.
    for (auto& ex : dst) {
      if (ex.canonical_text == node.canonical_text) {
        if (node.score > ex.score) ex = std::move(node);
        return;
      }
    }
    // Suffix diversity cap: prevent one high-frequency multi-char ending (`建立`, `再见`) from
    // monopolizing every intermediate beam slot and starving homophones (`简历`) before neural ranking,
    // without throttling 1-char particles (`的`, `了`, `吗`, `吧`, UTF-8 size <= 3).
    if (max_same_last > 0 && node.last_word.size() >= 6) {
      size_t same_cnt = 0;
      size_t worst_same_idx = dst.size();
      for (size_t i = 0; i < dst.size(); ++i) {
        if (dst[i].last_word == node.last_word) {
          ++same_cnt;
          if (worst_same_idx == dst.size() || dst[i].score < dst[worst_same_idx].score) {
            worst_same_idx = i;
          }
        }
      }
      if (same_cnt >= max_same_last) {
        if (node.score > dst[worst_same_idx].score) {
          dst[worst_same_idx] = std::move(node);
        }
        return;
      }
    }
    if (dst.size() < beam_width) {
      dst.push_back(std::move(node));
      return;
    }
    auto worst = std::min_element(dst.begin(), dst.end(),
                                  [](const BeamNode& a, const BeamNode& b) {
                                    return a.score < b.score;
                                  });
    if (lower_bound) *lower_bound = worst->score;
    if (node.score > worst->score) *worst = std::move(node);
  };

  auto skip_sep = [&](size_t p) {
    while (p < n && raw_input_[p] == '\'') ++p;
    return p;
  };

  size_t en_typo_probes_used = 0;
  size_t en_typo_ins_probes_used = 0;
  // Track positions reachable from 0 by exact CJK edges or exact non-typo English spans
  // so 1-edit English typo recovery is not wasted on mid-syllable abbrev/skip positions.
  std::vector<uint8_t> exact_from_start(n + 1, 0);
  exact_from_start[0] = 1;
  for (size_t p = 0; p < n; ++p) {
    if (!exact_from_start[p]) continue;
    if (raw_input_[p] == '\'') {
      exact_from_start[p + 1] = 1;
      continue;
    }
    for (const auto& e : lattice_.edges[p]) {
      if (e.is_exact && e.end <= n) exact_from_start[e.end] = 1;
    }
  }

  // Enumerate bounded syllable chains starting at `start_pos` in BFS order so
  // exact, lowest-penalty syllables are always expanded before abbrev/fuzzy edges.
  auto collect_chains = [&](size_t start_pos) {
    chains.clear();
    struct Frame {
      size_t pos;
      uint8_t depth;
      std::array<uint16_t, kMaxPhraseSyllables> ids;
      std::array<uint16_t, kMaxPhraseSyllables> ends;
      float penalty;
      bool has_typo;
      bool has_non_exact;
    };
    std::vector<Frame> queue;
    queue.reserve(128);
    queue.push_back({start_pos, 0, {}, {}, 0.0f, false, false});

    const bool is_t9_mode = (config_.mode == InputMode::kT9NineKey);
    const size_t max_chains = (n <= 4) ? 1024 : (is_t9_mode ? 768 : kMaxChainsPerPos);
    for (size_t qhead = 0; qhead < queue.size() && chains.size() < max_chains; ++qhead) {
      const Frame cur = queue[qhead];
      const size_t p = skip_sep(cur.pos);
      if (p >= n) continue;

      const auto& edges = lattice_.edges[p];
      // Allow wide fanout at trailing leaf edges (p + 1 == n) so single-digit
      // trailing abbreviations (e.g. 436943642 -> hen zheng chang) never miss.
      const bool at_last_key = (p + 1 == n);
      const size_t fanout_cap =
          at_last_key
              ? 64
              : ((cur.depth == 0)
                     ? (n <= 4 ? 32 : (is_t9_mode ? 22 : 18))
                     : (cur.depth == 1 ? (is_t9_mode ? 10 : 8)
                                       : (cur.depth == 2 ? (is_t9_mode ? 5 : 4) : 2)));
      size_t used = 0;
      size_t typo_used = 0;
      for (const auto& e : edges) {
        if (chains.size() >= max_chains) break;
        if (used >= fanout_cap) {
          // Keep a complete final syllable even when shorter readings fill
          // the fanout (e.g. ta, tan before tang). T9 may also need a rare
          // interior reading. Both stay within the same total chain budget.
          const size_t remaining =
              is_t9_mode && start_pos == 0 && cur.depth < kT9WholeWordSyllables
                  ? kT9WholeWordSyllables - cur.depth
                  : 1;
          if ((!is_t9_mode && config_.mode != InputMode::kPinyin26) ||
              !e.is_exact || cur.has_typo || cur.has_non_exact ||
              n - p > remaining * kMaxSyllableKeys) break;
          if (n - e.end > (remaining - 1) * kMaxSyllableKeys) continue;
        }
        // Never mix typo + abbrev inside the same multi-syllable chain (`huigyn` ->
        // `hui + gu(typo) + n(abbrev)` = `灰姑娘` beating `回滚`).
        if ((cur.has_typo && e.is_abbrev) || (cur.has_non_exact && e.is_typo)) continue;
        if (e.is_typo) {
          if (cur.has_typo || typo_used >= 3) continue;
          ++typo_used;
        }
        const size_t nxt = skip_sep(e.end);
        // Only follow edges that can continue toward end (unless nothing reaches end).
        if (lattice_.can_reach_end[p] && !lattice_.can_reach_end[nxt] &&
            !config_.enable_csw) {
          continue;
        }
        ++used;
        SylChain sc;
        sc.ids = cur.ids;
        sc.ends = cur.ends;
        sc.ids[cur.depth] = e.syllable_id;
        sc.ends[cur.depth] = e.end;
        sc.len = static_cast<uint8_t>(cur.depth + 1);
        sc.end = static_cast<uint16_t>(nxt);
        sc.penalty = cur.penalty + e.penalty;
        sc.has_typo = cur.has_typo || e.is_typo;
        sc.has_non_exact = cur.has_non_exact || e.is_prefix || e.is_abbrev;
        chains.push_back(sc);

        if (sc.len < kMaxInnerSyllables && nxt < n &&
            !(is_t9_mode && sc.len >= kT9WholeWordSyllables && edges.size() > 6)) {
          queue.push_back(
              {nxt, sc.len, sc.ids, sc.ends, sc.penalty, sc.has_typo, sc.has_non_exact});
        }
      }
    }

    // Keep the regular beam for fragments and use the table only for
    // complete readings beyond the length it explores reliably.
    const size_t min_length = 1 + (is_t9_mode ? kT9WholeWordSyllables : kMaxInnerSyllables);
    const bool paired = config_.mode == InputMode::kDoublePinyin;
    if (start_pos || n < 2 * min_length || n > kMaxPhraseSyllables * kMaxSyllableKeys ||
        (paired ? (n % 2 || n > 2 * kMaxPhraseSyllables)
                : !is_t9_mode && config_.mode != InputMode::kPinyin26) ||
        !lattice_.strict_can_reach_end[0] || raw_input_.find('\'') != std::string::npos) return;
    const auto readings = lexicon_->LookupLongReadings(lattice_, min_length, kMaxPhraseSyllables,
                                                       !config_.privacy_guard);
    for (const auto& word : readings) {
      SylChain full;
      size_t pos = 0;
      for (const auto id : word) {
        full.ids[full.len] = id;
        pos += paired ? 2 : SyllableSpelling(config_.mode, id).size();
        full.ends[full.len++] = static_cast<uint16_t>(pos);
      }
      if (pos != n) continue;
      full.end = static_cast<uint16_t>(n);
      chains.push_back(full);
    }
  };

  // Precompute locked character positions so English/CSW spans NEVER overwrite prefix locks.
  std::vector<bool> pos_locked(n, false);
  for (const auto& lk : locks_) {
    for (size_t p = lk.start; p < lk.end && p < n; ++p) pos_locked[p] = true;
  }
  auto span_touches_lock = [&](size_t s, size_t e) {
    for (size_t p = s; p < e; ++p) {
      if (pos_locked[p]) return true;
    }
    return false;
  };

  // Compare whole-word choices before equivalent paths merge in the beam.
  // A more frequent split into separate characters carries no word count.
  // A reading lock already restricts the lattice to compatible choices.
  const bool use_t9_history = config_.mode == InputMode::kT9NineKey &&
      !config_.privacy_guard && context_left_.empty() && confirmed_.empty();
  LexiconEntry preference;
  uint32_t runner_up_uses = 0;

  // Also collect prefix multi-syllable words starting at 0 for partial selection.
  std::vector<ImeCandidate> prefix_words;

  for (size_t pos = 0; pos < n; ++pos) {
    if (dp[pos].empty()) continue;
    if (raw_input_[pos] == '\'') {
      for (auto node : dp[pos]) push_beam(dp[pos + 1], std::move(node));
      continue;
    }

    // Sort active beam descending before expanding.
    std::sort(dp[pos].begin(), dp[pos].end(),
              [](const BeamNode& a, const BeamNode& b) { return a.score > b.score; });

    // A named prefix can survive the beam but miss the per-word fanout.
    // Track one exact continuation separately so it cannot evict Chinese paths.
    const BeamNode* name = nullptr;
    if (keep_names && lattice_.strict_can_reach_end[pos]) {
      if (!continuations.empty() && continuations[pos].has_english) name = &continuations[pos];
      for (const auto& b : dp[pos]) {
        if ((name && b.score <= name->score) || b.score + kT9NameMargin < dp[pos].front().score)
          break;
        if (b.has_cjk && b.has_english && !b.has_typo && IsAllAsciiAlpha(b.last_word) &&
            HasAsciiUpper(b.last_word) &&
            MatchesT9Keys(std::string_view(raw_input_).substr(0, b.token_spans.back().first),
                          b.syllable_ids)) {
          name = &b;
          break;
        }
      }
      if (name && continuations.empty()) continuations.resize(n + 1);
    }

    // A. Syllable chains -> Chinese/Cantonese dictionary + UserDB transitions.
    collect_chains(pos);
    const bool is_t9_cur = (config_.mode == InputMode::kT9NineKey);
    const bool is_dp_cur = (config_.mode == InputMode::kDoublePinyin);
    for (const auto& ch : chains) {
      if (!config_.privacy_guard)
        lexicon_->LookupUserWords(config_.mode, ch.ids.data(), ch.len, 4, user_hits);
      if (use_t9_history && !user_hits.empty() && pos == 0 && ch.end == n &&
          ch.len >= 2 && !ch.has_non_exact && !ch.has_typo && ch.penalty == 0.f) {
        for (const auto& hit : user_hits) {
          if (hit.text == preference.text) {
            preference.commit_count = std::max(preference.commit_count, hit.commit_count);
          } else if (hit.commit_count > preference.commit_count) {
            runner_up_uses = preference.commit_count;
            preference = hit;
          } else {
            runner_up_uses = std::max(runner_up_uses, hit.commit_count);
          }
        }
      }
      // Fetch deeper homophone sets for exact full-span 1-2 syllable inputs (`wocao`, `bian`)
      // so legitimate full-span words (`握草`, `卧草`, `我糙`) are never truncated before ranking.
      const size_t dict_lim =
          (pos == 0 && ch.end == n) ? (ch.len == 1 ? 16 : 12) : (ch.len == 1 ? 8 : 6);
      lexicon_->LookupWords(config_.mode, ch.ids.data(), ch.len, dict_lim, dict_hits);
      if (user_hits.empty() && dict_hits.empty()) continue;
      merge_words(ch.ids.data(), ch.len, pos == 0 && ch.end == n);

      auto expand_entry = [&](const LexiconEntry& entry) {
        // Award full cohesion for exact chains, partial cohesion (0.70x) for typo-repaired
        // multi-syllable dict phrases (`beijjng` -> `北京`, `huigyn` -> `回滚`, `damgchu` ->
        // `当初` — safe because Pass 2 already blocks exact-syllable overwrites unless a
        // >=0.38 edge slip occurs and adds +1.25 overwrite penalty), and 0.65x for abbrev
        // dict phrases (`nh` -> `你好`, `436943642` -> `很正常`).
        const float cohesion =
            ch.has_typo
                ? ((ch.len >= 2) ? (0.70f * kMultiSylCohesion * static_cast<float>(ch.len - 1))
                                 : 0.0f)
                : (!ch.has_non_exact
                       ? (kMultiSylCohesion * static_cast<float>(ch.len - 1))
                       : ((ch.len >= 2)
                              ? (0.65f * kMultiSylCohesion * static_cast<float>(ch.len - 1))
                              : 0.0f));
        // When the entire 26-key lowercase input is one exact Mandarin syllable (`lia`, `qia`,
        // `dia`, `chua`, `rua`, `xian`, `bian`), prefer the maximal single syllable over
        // splitting it into 2 shorter syllables (`li + a`, `qi + a`) unless separated by `'`.
        // Skip when the user explicitly typed uppercase (`AI`, `OK`, `Go`).
        bool has_upper_raw = false;
        if (pos == 0 && ch.end == n && ch.len == 1) {
          for (char c : raw_input_) {
            if (c >= 'A' && c <= 'Z') {
              has_upper_raw = true;
              break;
            }
          }
        }
        const float full_single_syl_bonus =
            (config_.mode == InputMode::kPinyin26 && pos == 0 && ch.end == n && ch.len == 1 &&
             !ch.has_non_exact && !has_upper_raw)
                ? 4.80f
                : 0.0f;
        const float user_boost = 0.0f;
        const size_t beam_lim = std::min<size_t>(
            dp[pos].size(),
            (ch.end == n) ? 14 : (ch.len == 1 ? (is_t9_cur ? 7 : 6) : (is_t9_cur ? 10 : 8)));
        const bool extend = name && &entry == &merged_hits.front() && !ch.has_non_exact &&
                            !ch.has_typo && lattice_.strict_can_reach_end[ch.end];
        for (size_t bi = 0; bi < beam_lim + extend; ++bi) {
          const bool reserved = bi == beam_lim;
          const auto& prev = reserved ? *name : dp[pos][bi];
          const float bg = prev.last_word.empty()
                               ? 0.0f
                               : lexicon_->LookupBigram(prev.last_word, entry.text);
          const float boundary_pen = (prev.word_count > 0) ? kWordBoundaryPenalty : 0.0f;
          const float score = prev.score + entry.log_prob + cohesion + full_single_syl_bonus +
                              user_boost + bg + boundary_pen - ch.penalty;
          if (score <= (reserved ? continuations[ch.end].score : floor[ch.end])) continue;
          BeamNode nxt = prev;
          nxt.canonical_text.append(entry.text);
          nxt.display_text.append(lexicon_->ConvertScript(entry.text));
          nxt.syllable_ids.insert(nxt.syllable_ids.end(), ch.ids.begin(),
                                  ch.ids.begin() + ch.len);
          for (size_t si = 0; si < ch.len; ++si) {
            // The previous end determines the start even with explicit separators.
            const size_t span_start = si ? skip_sep(ch.ends[si - 1]) : pos;
            nxt.syl_pos_ids.push_back({static_cast<uint16_t>(span_start), ch.ids[si]});
            const size_t span_len = ch.ends[si] - span_start;
            if (is_t9_cur) {
              // On 9-key T9, trim displayed syllable to exact digit span length so preedit
              // never hallucinates more letters than digits typed (`4` -> `h`, `242` -> `bia`).
              if (config_.fuzzy_flags || !locks_.empty()) {
                const auto digits = std::string_view(raw_input_).substr(span_start, span_len);
                nxt.display_tokens.emplace_back(T9Spelling(ch.ids[si], digits, config_.fuzzy_flags));
              } else {
                const auto spelling = SyllableSpelling(config_.mode, ch.ids[si]);
                nxt.display_tokens.emplace_back(spelling.substr(0, span_len));
              }
            } else if (is_dp_cur) {
              // On Double Pinyin, show canonical syllable for complete 2-key pairs and raw
              // typed letter for a trailing odd 1-key prefix (`g` -> `g`, never `ge`).
              if (span_len == 2) {
                nxt.display_tokens.emplace_back(SyllableSpelling(config_.mode, ch.ids[si]));
              } else {
                nxt.display_tokens.emplace_back(raw_input_.substr(span_start, span_len));
              }
            } else {
              // On 26-key Full Pinyin & Jyutping, preedit MUST show ONLY the actual typed
              // characters segmented by syllable boundaries (`g` -> `g`, `bia` -> `bia`).
              nxt.display_tokens.emplace_back(raw_input_.substr(span_start, span_len));
            }
            nxt.token_spans.emplace_back(static_cast<uint16_t>(span_start),
                                         static_cast<uint16_t>(ch.ends[si]));
          }
          nxt.last_word = entry.text;
          nxt.score = score;
          nxt.has_cjk = true;
          nxt.has_user_word = prev.has_user_word || entry.is_user_word;
          nxt.has_typo = prev.has_typo || ch.has_typo;
          nxt.exact_word = pos == 0 && ch.end == n && !ch.has_non_exact &&
                           !ch.has_typo && ch.penalty == 0.f;
          nxt.word_count = static_cast<uint16_t>(prev.word_count + 1);
          if (reserved)
            continuations[ch.end] = std::move(nxt);
          else
            push_beam(dp[ch.end], std::move(nxt), (ch.end == n) ? 0 : 8, &floor[ch.end]);
        }

        // Record partial prefix words starting at 0 (covering strictly less than n).
        if (pos == 0 && ch.end < n && ch.len >= 2) {
          ImeCandidate pc;
          pc.canonical_text = entry.text;
          pc.text = lexicon_->ConvertScript(entry.text);
          pc.syllable_ids.assign(ch.ids.begin(), ch.ids.begin() + ch.len);
          pc.span_start = 0;
          pc.span_end = ch.end;
          pc.score = entry.log_prob + cohesion + user_boost - ch.penalty;
          pc.is_user_word = entry.is_user_word;
          pc.is_typo_repaired = ch.has_typo;
          prefix_words.push_back(std::move(pc));
        }
      };

      for (const auto& m : merged_hits) expand_entry(m);
    }

    // B. Native One-Breath CSW & English Span Transitions (ALL 4 modes, zero Lua!).
    if (config_.enable_csw) {
      const bool is_t9 = (config_.mode == InputMode::kT9NineKey);
      const bool is_dp = (config_.mode == InputMode::kDoublePinyin);
      const bool clean_dp_input =
          is_dp && (n % 2 == 0) && !lattice_.strict_can_reach_end.empty() &&
          lattice_.strict_can_reach_end[0];
      const size_t max_en = std::min(kMaxEnglishSpanLen, n - pos);
      const uint32_t exact_reach_mask =
          is_t9 ? 0u : ExactCjkReachMask(lattice_, raw_input_, pos, max_en);
      const size_t en_beam_lim = std::min<size_t>(dp[pos].size(), 4);
      float best_en_prev_with_boundary = -1e9f;
      for (size_t bi = 0; bi < en_beam_lim; ++bi) {
        const float bpen = (dp[pos][bi].word_count > 0) ? kWordBoundaryPenalty : 0.0f;
        best_en_prev_with_boundary =
            std::max(best_en_prev_with_boundary, dp[pos][bi].score + bpen);
      }
      size_t pos_fast_typo_probes_used = 0;
      for (size_t len = 2; len <= max_en; ++len) {
        if (raw_input_[pos + len - 1] == '\'') break;
        if (span_touches_lock(pos, pos + len)) break;
        const std::string_view slice(raw_input_.data() + pos, len);
        if (!is_t9 && !IsAllAsciiAlpha(slice)) break;

        const bool is_full_input = (pos == 0 && pos + len == n);
        // On T9, never allow 2-digit English collisions (`43` -> `he/if/ID`) to hijack Chinese.
        if (is_t9 && len < 3) continue;
        // Mid-sentence 2-letter English (`id`, `ip`, `ui`, `os`, `ok`, `pr`, `db`) is allowed
        // ONLY when it does NOT collide with any exact CJK syllable (`(exact_reach_mask & (1u << len)) == 0`)
        // or when explicitly capitalized (`AI`, `Go`).
        bool slice_has_upper = false;
        for (char c : slice) {
          if (c >= 'A' && c <= 'Z') {
            slice_has_upper = true;
            break;
          }
        }
        const bool full_input_is_exact_cjk =
            !is_t9 && !lattice_.strict_can_reach_end.empty() && lattice_.strict_can_reach_end[0];
        const bool is_single_syl =
            !is_t9 && (LookupSyllableId(config_.mode, slice) != kInvalidSyllableId);
        const bool covered_by_exact_cjk =
            !is_t9 && ((exact_reach_mask & (1u << len)) != 0);
        const bool collides_with_syl =
            !is_t9 && !slice_has_upper &&
            (is_single_syl || (len <= 8 && covered_by_exact_cjk));
        if (!is_full_input && len == 2 && (collides_with_syl || is_dp)) continue;
        // Block mid-sentence lowercase single-syllable English fragments (`men` in `women` ->
        // `我men`) when the entire input is already exact lowercase Chinese.
        if (full_input_is_exact_cjk && !is_full_input && !slice_has_upper && is_single_syl) {
          continue;
        }
        // On Double Pinyin, avoid hijacking valid DP key pairs (`woxlquiffj` -> `quiff`).
        if (is_dp && !is_full_input && clean_dp_input && len < 6) continue;

        // Disable predictive English prefix completions (`ca`->`can/car/cap`, `wo`->`won/woo`,
        // `nishi`->`Nishinomiya`) whenever the full lowercase input is a valid CJK/Double-Pinyin parse
        // (`dp[n]` may still be populated at a later `pos`, so never gate on `!dp[n].empty()` at `pos == 0`).
        const size_t nxt_pos = skip_sep(pos + len);
        const bool can_be_typo_span =
            !is_t9 && !is_dp && config_.enable_typo && len >= 5 && len <= 14 &&
            !collides_with_syl && !lattice_.strict_can_reach_end.empty() &&
            !lattice_.strict_can_reach_end[0] && !covered_by_exact_cjk &&
            exact_from_start[pos] &&
            (nxt_pos == n || lattice_.strict_can_reach_end[nxt_pos]);
        // Prune dominated non-acronym English spans when no English word (log_prob <= 0.0f)
        // can beat the existing beam floor at `nxt_pos`.
        if (!is_t9 && !is_full_input && len > 2 && floor[nxt_pos] > -1e8f) {
          const float max_span_bonus =
              collides_with_syl
                  ? kCswShortPenalty
                  : ((len >= 4 ? (0.45f * static_cast<float>(len - 2)) : 0.0f) + kCswBridgeBonus);
          if (best_en_prev_with_boundary + 0.0f + max_span_bonus <= floor[nxt_pos]) {
            continue;
          }
        }
        // Collision-audited 2-letter ALL-CAPS CSW acronym table aligned with songyan-pinyin's
        // 12-entry EXACT2 list plus `ID`/`IP` (zero Mandarin syllable or high-freq 2-initial
        // 简拼 collisions; high-freq 简拼 pairs like `js`/`pm`/`db`/`cd`/`hr`/`pc` are excluded
        // mid-sentence unless explicitly capitalized by the user).
        static constexpr std::pair<const char*, const char*> kExact2Acronyms[] = {
            {"ui", "UI"}, {"ok", "OK"}, {"pr", "PR"}, {"ux", "UX"}, {"os", "OS"},
            {"qa", "QA"}, {"vr", "VR"}, {"vs", "VS"}, {"tv", "TV"}, {"io", "IO"},
            {"vm", "VM"}, {"uv", "UV"}, {"id", "ID"}, {"ip", "IP"},
        };
        const char* audited_exact2_display = nullptr;
        char low2[3] = {'\0', '\0', '\0'};
        if (!is_t9 && !is_dp && !is_full_input && len == 2 && !collides_with_syl) {
          low2[0] =
              static_cast<char>((slice[0] >= 'A' && slice[0] <= 'Z') ? slice[0] + 32 : slice[0]);
          low2[1] =
              static_cast<char>((slice[1] >= 'A' && slice[1] <= 'Z') ? slice[1] + 32 : slice[1]);
          for (const auto& kv : kExact2Acronyms) {
            if (low2[0] == kv.first[0] && low2[1] == kv.first[1]) {
              audited_exact2_display = kv.second;
              break;
            }
          }
          if (!audited_exact2_display && !slice_has_upper) {
            // Do not let unaudited 2-letter lowercase entries (`cd`, `pm`, `pc`, `js`, `db`)
            // hijack Mandarin 2-initial abbreviations mid-sentence (`woqucd`, `zhegepm`, `zhegejs`).
            continue;
          }
        }

        const bool exact_only =
            !is_full_input || (full_input_is_exact_cjk && !slice_has_upper);
        lexicon_->LookupEnglish(slice, is_t9, exact_only, 3, en_hits);

        if (audited_exact2_display) {
          bool has_upper2 = false;
          for (const auto& eh : en_hits) {
            if (eh.text.size() == 2 && eh.text[0] >= 'A' && eh.text[0] <= 'Z' &&
                eh.text[1] >= 'A' && eh.text[1] <= 'Z') {
              has_upper2 = true;
              break;
            }
          }
          if (!has_upper2) {
            en_hits.push_back({audited_exact2_display, low2, -6.20f, true});
          }
        }

        // Bounded 1-edit typo recovery for high-frequency English/CSW words (`len >= 5`,
        // e.g. `niyoutubzhanghaoshisha`, `niyoutbuezhanghaoshisha`, `nigoolgezhanghaoshisha`,
        // `zhegeiphnoeshizhendema`, `niyeyongcluadema`) ONLY on broken 26-key non-CJK islands.
        bool en_is_typo_repaired = false;
        float en_typo_pen = 0.0f;
        if (en_hits.empty() && can_be_typo_span) {
          // Prune dominated typo spans before entering 1-edit recovery.
          const float typo_span_bonus =
              (0.45f * static_cast<float>(len - 2)) + kCswBridgeBonus;
          const float typo_upper_bound =
              best_en_prev_with_boundary + 0.0f + typo_span_bonus - 1.50f;
          if (typo_upper_bound > floor[nxt_pos]) {
            if (CurrentGeneration() != decoded_generation_) return false;
            std::string low_en(len, '\0');
            for (size_t k = 0; k < len; ++k) {
              char c = slice[k];
              if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
              low_en[k] = c;
            }
            const size_t cache_slot = HashSpanKey(low_en) & (kEnTypoCacheSize - 1);
            auto& cache_entry = en_typo_cache_[cache_slot];
            if (cache_entry.valid && cache_entry.key == low_en) {
              if (!cache_entry.best.text.empty()) {
                en_hits.push_back(cache_entry.best);
                en_is_typo_repaired = true;
                en_typo_pen = cache_entry.penalty;
              }
            } else if (en_typo_probes_used < kMaxEnTypoProbesPerDecode &&
                       pos_fast_typo_probes_used < kMaxEnTypoFastProbesPerPos) {
              std::vector<EnglishEntry> tmp_en;
              EnglishEntry best_rep{};
              float best_rep_score = -1e9f;
              float best_rep_pen = 0.0f;
              bool budget_truncated = false;
              bool gen_aborted = false;
              const size_t pos_fast_limit =
                  (pos_fast_typo_probes_used == 0)
                      ? std::max(kMaxEnTypoFastProbesPerPos, 2 * len)
                      : kMaxEnTypoFastProbesPerPos;
              auto consider_rep = [&](const std::string& cand, float pen, float min_lp,
                                      bool is_ins) {
                if (en_typo_probes_used >= kMaxEnTypoProbesPerDecode ||
                    (is_ins ? (en_typo_ins_probes_used >= kMaxEnTypoInsProbesPerDecode)
                            : (pos_fast_typo_probes_used >= pos_fast_limit))) {
                  budget_truncated = true;
                  return false;
                }
                ++en_typo_probes_used;
                if (is_ins) {
                  ++en_typo_ins_probes_used;
                } else {
                  ++pos_fast_typo_probes_used;
                }
                lexicon_->LookupEnglish(cand, false, /*exact_only=*/true, 2, tmp_en);
                if (CurrentGeneration() != decoded_generation_) {
                  gen_aborted = true;
                  return false;
                }
                for (const auto& e : tmp_en) {
                  if (e.log_prob < min_lp) continue;
                  const float sc = e.log_prob - pen;
                  if (sc > best_rep_score) {
                    best_rep_score = sc;
                    best_rep = e;
                    best_rep_pen = pen;
                  }
                }
                return true;
              };
              std::string eb;
              eb.reserve(len + 2);
              // 1. Adjacent transposition (`youtbue`->`youtube`, `goolge`->`google`, `iphnoe`->`iphone`).
              for (size_t k = 0; k + 1 < len && !gen_aborted && !budget_truncated; ++k) {
                if (low_en[k] == low_en[k + 1]) continue;
                eb = low_en;
                std::swap(eb[k], eb[k + 1]);
                consider_rep(eb, 1.80f, -6.8f, false);
              }
              // 2. Accidental duplicate deletion (`yooutube`->`youtube`, `gooogle`->`google`).
              for (size_t k = 1; k < len && !gen_aborted && !budget_truncated; ++k) {
                if (low_en[k] != low_en[k - 1]) continue;
                if (k >= 2 && low_en[k] == low_en[k - 2]) continue;
                eb.assign(low_en, 0, k);
                eb.append(low_en, k + 1, std::string::npos);
                consider_rep(eb, 1.50f, -6.8f, false);
              }
              if (gen_aborted) return false;
              // Stop early when a transposition or duplicate deletion already achieves a
              // high-confidence score that later higher-penalty insertions cannot beat.
              if (!budget_truncated && best_rep_score < -3.40f) {
                // 3. Trailing 1-char omission via Prism prefix (`youtub`->`youtube`, `instagra`->`instagram`).
                if (en_typo_probes_used >= kMaxEnTypoProbesPerDecode ||
                    pos_fast_typo_probes_used >= pos_fast_limit) {
                  budget_truncated = true;
                } else {
                  ++en_typo_probes_used;
                  ++pos_fast_typo_probes_used;
                  lexicon_->LookupEnglish(low_en, false, /*exact_only=*/false, 4, tmp_en);
                  if (CurrentGeneration() != decoded_generation_) return false;
                  for (const auto& e : tmp_en) {
                    if (e.lower.size() == len + 1 && e.log_prob >= -7.7f) {
                      // Prefix lookup already subtracted 1.2f, so undo 1.2f and apply clean 1.95f typo pen.
                      const float raw_lp = e.log_prob + 1.2f;
                      if (raw_lp < -6.5f) continue;
                      const float sc = raw_lp - 1.95f;
                      if (sc > best_rep_score) {
                        best_rep_score = sc;
                        best_rep = e;
                        best_rep.log_prob = raw_lp;
                        best_rep_pen = 1.95f;
                      }
                    }
                  }
                }
                // 4a. Internal double-letter omission (`twiter`->`twitter`, `gogle`->`google`).
                for (size_t k = 1; k < len && !gen_aborted && !budget_truncated; ++k) {
                  if (k >= 2 && low_en[k - 1] == low_en[k - 2]) continue;
                  eb.assign(low_en, 0, k);
                  eb.push_back(low_en[k - 1]);
                  eb.append(low_en, k, std::string::npos);
                  consider_rep(eb, 1.90f, -6.9f, false);
                }
                if (gen_aborted) return false;
                // 4b. Internal vowel/h omission (`yotube`->`youtube`, `ipone`->`iphone`).
                if (!budget_truncated && best_rep_score < -3.55f && len <= 7) {
                  static constexpr char kEnInsChars[] = {'a', 'e', 'i', 'o', 'u', 'h'};
                  for (size_t k = 1; k < len && !gen_aborted && !budget_truncated; ++k) {
                    for (char ch : kEnInsChars) {
                      if (ch == low_en[k - 1] || ch == low_en[k]) continue;
                      eb.assign(low_en, 0, k);
                      eb.push_back(ch);
                      eb.append(low_en, k, std::string::npos);
                      if (!consider_rep(eb, 2.05f, -6.6f, true)) break;
                    }
                  }
                }
              }
              if (gen_aborted) return false;
              if (!budget_truncated) {
                cache_entry.valid = true;
                cache_entry.key = std::move(low_en);
                cache_entry.best = best_rep;
                cache_entry.penalty = best_rep_pen;
              }
              if (!best_rep.text.empty()) {
                en_hits.push_back(std::move(best_rep));
                en_is_typo_repaired = true;
                en_typo_pen = best_rep_pen;
              }
            }
          }
        }
        if (en_hits.empty()) continue;
        if (!en_is_typo_repaired && len >= 3 && exact_from_start[pos] && nxt_pos <= n) {
          exact_from_start[nxt_pos] = 1;
          for (size_t p = nxt_pos; p < n; ++p) {
            if (!exact_from_start[p]) continue;
            if (raw_input_[p] == '\'') {
              exact_from_start[p + 1] = 1;
              continue;
            }
            for (const auto& e : lattice_.edges[p]) {
              if (e.is_exact && e.end <= n) exact_from_start[e.end] = 1;
            }
          }
        }

        for (const auto& en : en_hits) {
          float span_bonus = 0.0f;
          bool token_is_upper_acronym = false;
          if (is_t9) {
            const float floor_w = (len <= 3) ? kFrequentT9English : -6.8f;
            if (en.log_prob < floor_w) continue;
            // Strict T9 folded-English disambiguation penalty for 3-5 digit collisions
            // (`gamma`, `women`, `big`, `gun`), relaxing for 6+ digit brand words
            // (`google`, `youtube`, `iphone`, `twitter`, `discord`, `telegram`).
            span_bonus = (len == 3) ? -7.40f
                                    : (len == 4 ? -6.40f : (len == 5 ? -5.80f : -2.20f));
          } else if (!is_full_input && len == 2) {
            // Only accept high-frequency 2-letter acronyms (`ID`, `UI`, `IP`, `OS`, `OK`, `PR`,
            // `CD`, `TV`) mid-sentence so obscure 2-letter strings never pollute Chinese.
            // Canonical ALL-CAPS acronyms (`PR` at lp=-9.11) are accepted down to -9.5f and
            // normalized to beat Pass-2 deletion/insertion rewrites (`epr`->`er`, `ui`->`dui`).
            const bool is_upper_acronym =
                (en.text.size() == 2 && en.text[0] >= 'A' && en.text[0] <= 'Z' &&
                 en.text[1] >= 'A' && en.text[1] <= 'Z');
            if (is_upper_acronym) {
              if (en.log_prob < -9.5f) continue;
              span_bonus = 2.40f + std::max(0.0f, -6.5f - en.log_prob);
              token_is_upper_acronym = true;
            } else {
              if (en.log_prob < -7.2f) continue;
              span_bonus = 2.00f;
            }
          } else if (collides_with_syl) {
            span_bonus = (is_full_input && full_input_is_exact_cjk && !slice_has_upper)
                             ? -3.80f
                             : kCswShortPenalty;
          } else {
            span_bonus = (len >= 4 ? (0.45f * static_cast<float>(len - 2)) : 0.0f) +
                         kCswBridgeBonus;
          }
          const size_t beam_lim = std::min<size_t>(dp[pos].size(), 4);
          for (size_t bi = 0; bi < beam_lim; ++bi) {
            const auto& prev = dp[pos][bi];
            const float boundary_pen = (prev.word_count > 0) ? kWordBoundaryPenalty : 0.0f;
            const float score = prev.score + en.log_prob + span_bonus + boundary_pen - en_typo_pen;
            if (score <= floor[nxt_pos]) continue;
            BeamNode nxt = prev;
            nxt.canonical_text.append(en.text);
            nxt.display_text.append(en.text);
            if (is_t9) {
              const std::string& tok = en.lower.empty() ? en.text : en.lower;
              nxt.display_tokens.emplace_back(tok.substr(0, std::min(tok.size(), len)));
            } else {
              nxt.display_tokens.emplace_back(raw_input_.substr(pos, len));
            }
            nxt.token_spans.emplace_back(static_cast<uint16_t>(pos),
                                         static_cast<uint16_t>(pos + len));
            nxt.last_word = en.text;
            nxt.score = score;
            nxt.has_english = true;
            nxt.has_upper_acronym = prev.has_upper_acronym || token_is_upper_acronym;
            nxt.has_typo = prev.has_typo || en_is_typo_repaired;
            nxt.word_count = static_cast<uint16_t>(prev.word_count + 1);
            push_beam(dp[nxt_pos], std::move(nxt), 5, &floor[nxt_pos]);
          }
        }
      }
    }

    // Skipping a key consumes it on selection. Without correction, leave the
    // unmatched suffix editable after the user picks the preceding word.
    if (config_.enable_typo && pos < n) {
      bool any_ahead = false;
      for (size_t k = pos + 1; k <= n; ++k) {
        if (!dp[k].empty()) {
          any_ahead = true;
          break;
        }
      }
      if (!any_ahead && !dp[pos].empty() && (pos + 1 < n || !dp[pos][0].canonical_text.empty())) {
        BeamNode nxt = dp[pos][0];
        nxt.display_tokens.emplace_back(raw_input_.substr(pos, 1));
        nxt.token_spans.emplace_back(static_cast<uint16_t>(pos),
                                     static_cast<uint16_t>(pos + 1));
        nxt.score -= 5.50f;
        nxt.has_typo = true;
        push_beam(dp[pos + 1], std::move(nxt));
      }
    }
  }

  // D0. Native Prism+Table full-span 简拼 (initial abbreviation) lookup for pure/mixed
  // 简拼 inputs (`yyds`->`永远都是`, `xswl`->`笑死我了`, `sjh`->`手机号`, `yhk`->`银行卡`,
  // `bdjw`->`不懂就问`, `awsl`->`啊我死了`, `wsmle`->`我失眠了`) without Cartesian explosion.
  // An exact interjection with no dictionary entry must not suppress initials
  // such as "hm". The prism still has ordinary multi-word readings for them.
  const bool empty_initials = dp[n].empty() && raw_input_.find_first_of("aeiouv'") == std::string::npos;
  if (config_.enable_abbrev && config_.mode == InputMode::kPinyin26 && locks_.empty() &&
      n >= 2 && (n <= 8 ? lattice_.is_jianpin_abbrev || empty_initials
                        : InitialCount(raw_input_) != 0)) {
    std::string lower_jp(n, '\0');
    for (size_t i = 0; i < n; ++i) {
      char c = raw_input_[i];
      if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
      lower_jp[i] = c;
    }
    std::vector<AbbrevPhrase> jp_hits;
    lexicon_->LookupAbbrevPhrases(config_.mode, lower_jp, 12, !config_.privacy_guard, jp_hits);
    if (!jp_hits.empty()) {
      has_initial_word_ = true;
      // Build clean P0-1-invariant spaced preedit tokens (preferring existing exact+abbrev
      // segmentation when available, otherwise 1-char initial tokens).
      std::vector<std::string> jp_tokens;
      if (n <= 8 && !dp[n].empty() && !dp[n][0].display_tokens.empty()) {
        std::string joined;
        for (const auto& t : dp[n][0].display_tokens) joined.append(t);
        if (joined == raw_input_) jp_tokens = dp[n][0].display_tokens;
      }
      if (jp_tokens.empty()) {
        // Segment exact tail if present (e.g. `wsmle` -> `w s m le`, `nhma` -> `n h ma`).
        size_t pos_t = 0;
        while (pos_t < n) {
          if (raw_input_[pos_t] == '\'') {
            ++pos_t;
            continue;
          }
          size_t step = n > 8 ? InitialWidth(raw_input_, pos_t) : 1;
          if (n <= 8 && pos_t + 2 <= n && !lattice_.strict_can_reach_end.empty() &&
              lattice_.strict_can_reach_end[pos_t]) {
            for (const auto& e : lattice_.edges[pos_t]) {
              if (e.is_exact && (e.end - e.start) >= 2 &&
                  lattice_.strict_can_reach_end[e.end]) {
                step = e.end - e.start;
                break;
              }
            }
          }
          jp_tokens.emplace_back(raw_input_.substr(pos_t, step));
          pos_t += step;
        }
      }
      for (auto& hit : jp_hits) {
        size_t cp_cnt = 0;
        for (unsigned char ch : hit.text) {
          if ((ch & 0xC0u) != 0x80u) ++cp_cnt;
        }
        if (cp_cnt < 2) continue;
        BeamNode bn;
        bn.canonical_text = hit.text;
        bn.display_text = lexicon_->ConvertScript(hit.text);
        bn.display_tokens = jp_tokens;
        bn.syllable_ids = std::move(hit.syllable_ids);
        bn.has_user_word = hit.is_user_word;
        bn.last_word = hit.text;
        // Full-span dictionary 简拼 phrase (`hit.log_prob` from Prism+Table already includes
        // librime's abbrev credibility; do not double-penalize).
        const float coh = kMultiSylCohesion * static_cast<float>(cp_cnt - 1);
        const float familiarity = std::min(1.4f, std::log1p(static_cast<float>(hit.commit_count)));
        bn.score = hit.log_prob + coh + familiarity;
        bn.has_cjk = true;
        bn.word_count = 1;
        push_beam(dp[n], std::move(bn), 0);
      }
    }
  }

  // D. Whole-Input Localized 1-Edit Key Repairs for 26-Key Full Pinyin (cross-syllable
  // transpositions like `gangaci`->`gangcai`, `shantgou`->`shangtou`, `duchdeule`->`duchedule`,
  // accidental extra keys like `huiiyi`/`joinwan`/`dengyixiaa`, and omissions like `meiweti`).
  // Skip when `dp[n]` already has a clean zero-typo path containing an ALL-CAPS CSW acronym
  // (`UI`, `PR`, `OK`, `ID`) so typo repair never overwrites `gaiyixiaui` -> `改一下对`,
  // while still repairing Chinese typos that accidentally match lowercase English (`joinwan`).
  bool has_clean_acronym_path = false;
  for (const auto& bn : dp[n]) {
    if (!bn.has_typo && bn.has_upper_acronym) {
      has_clean_acronym_path = true;
      break;
    }
  }
  if (!has_clean_acronym_path && !lattice_.is_jianpin_abbrev &&
      config_.mode == InputMode::kPinyin26 && config_.enable_typo && locks_.empty() && n >= 4 &&
      n <= 96 && !lattice_.strict_can_reach_end.empty() && !lattice_.strict_can_reach_end[0]) {
    std::string lower_raw(n, '\0');
    bool all_lower_alpha = true;
    for (size_t i = 0; i < n; ++i) {
      char c = raw_input_[i];
      if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
      if (c < 'a' || c > 'z') {
        all_lower_alpha = false;
        break;
      }
      lower_raw[i] = c;
    }
    if (all_lower_alpha) {
      std::vector<bool> sfwd(n + 1, false), sbwd(n + 1, false);
      sfwd[0] = true;
      for (size_t i = 0; i < n; ++i) {
        if (!sfwd[i]) continue;
        const size_t ml = std::min(kMaxSyllableKeys, n - i);
        for (size_t l = 1; l <= ml; ++l) {
          if (LookupMandarinId(std::string_view(lower_raw.data() + i, l)) != kInvalidSyllableId) {
            sfwd[i + l] = true;
          }
        }
      }
      sbwd[n] = true;
      for (size_t i = n; i-- > 0;) {
        const size_t ml = std::min(kMaxSyllableKeys, n - i);
        for (size_t l = 1; l <= ml; ++l) {
          if (sbwd[i + l] &&
              LookupMandarinId(std::string_view(lower_raw.data() + i, l)) != kInvalidSyllableId) {
            sbwd[i] = true;
            break;
          }
        }
      }
      size_t max_f = 0;
      for (size_t i = n; i > 0; --i) {
        if (sfwd[i]) {
          max_f = i;
          break;
        }
      }
      size_t min_b = n;
      for (size_t i = 0; i < n; ++i) {
        if (sbwd[i]) {
          min_b = i;
          break;
        }
      }
      // Skip pure acronyms (`nh`, `zg`, `zgs`, `jttqzbc`).
      if (!sfwd[n] && (max_f + (n - min_b) >= n / 2)) {
        auto min_strict_syls = [](std::string_view cand) -> int {
          const size_t m = cand.size();
          std::vector<int> d(m + 1, 10000);
          d[0] = 0;
          for (size_t i = 0; i < m; ++i) {
            if (d[i] >= 10000) continue;
            const size_t ml = std::min(kMaxSyllableKeys, m - i);
            for (size_t l = 1; l <= ml; ++l) {
              if (LookupMandarinId(cand.substr(i, l)) != kInvalidSyllableId) {
                if (d[i] + 1 < d[i + l]) d[i + l] = d[i] + 1;
              }
            }
          }
          return (d[m] < 10000) ? d[m] : -1;
        };
        auto window_ok = [&](size_t a, size_t b_in, size_t b_out, size_t m) -> bool {
          bool left = false;
          const size_t i0 = (a >= kMaxSyllableKeys - 1) ? (a - (kMaxSyllableKeys - 1)) : 0;
          for (size_t i = i0; i <= a; ++i) {
            if (sfwd[i]) {
              left = true;
              break;
            }
          }
          if (!left) return false;
          const size_t jmax = std::min(m, b_out + kMaxSyllableKeys - 1);
          for (size_t j = b_out; j <= jmax; ++j) {
            if (sbwd[j - b_out + b_in]) return true;
          }
          return false;
        };
        auto is_nb = [](char a, char b) -> bool {
          if (a == b) return true;
          for (const auto& nb : GetQwertyNeighbors(a)) {
            if (nb.key == b) return true;
          }
          return false;
        };

        const size_t lo_edge = std::min(max_f, min_b);
        const size_t hi_edge = std::max(max_f, min_b);
        const size_t focus_hi = (hi_edge > 0) ? (hi_edge - 1) : 0;
        const size_t lo = (lo_edge > 6) ? (lo_edge - 6) : 0;
        const size_t hi = std::min(n, hi_edge + 6);
        auto pos_bias = [&](size_t p) -> float {
          const size_t d = (p < lo_edge) ? (lo_edge - p) : (p > focus_hi ? (p - focus_hi) : 0);
          return 0.01f * static_cast<float>(std::min<size_t>(d, 8));
        };

        struct RepMeta {
          float cost;
          int syls;
          size_t edit_pos;
        };
        std::unordered_map<std::string, RepMeta> repairs;
        auto add_rep = [&](const std::string& cand, float cost, size_t edit_pos) {
          const int sc = min_strict_syls(cand);
          if (sc <= 0) return;
          auto it = repairs.find(cand);
          if (it == repairs.end()) {
            repairs.emplace(cand, RepMeta{cost, sc, edit_pos});
          } else if (cost < it->second.cost) {
            it->second = {cost, sc, edit_pos};
          }
        };

        std::string buf;
        buf.reserve(n + 2);
        for (size_t p = lo; p < hi; ++p) {
          // 1. Neighbor substitution.
          if (window_ok(p, p + 1, p + 1, n)) {
            float dx = 0.0f, dy = 0.0f;
            for (auto it = touch_trace_.rbegin(); it != touch_trace_.rend(); ++it) {
              if (it->pos == p && it->key == lower_raw[p]) {
                dx = it->dx;
                dy = it->dy;
                break;
              }
            }
            for (const auto& nb : GetQwertyNeighbors(lower_raw[p])) {
              buf = lower_raw;
              buf[p] = nb.key;
              const float tc = TouchAdjustedNeighborCost(lower_raw[p], nb.key, nb.dist, dx, dy);
              add_rep(buf, 0.95f + 0.55f * tc + pos_bias(p), p);
            }
          }
          // 2. Adjacent transposition (both within-syllable and cross-syllable!).
          if (p + 1 < n && lower_raw[p] != lower_raw[p + 1] && window_ok(p, p + 2, p + 2, n)) {
            buf = lower_raw;
            std::swap(buf[p], buf[p + 1]);
            add_rep(buf, 1.05f + pos_bias(p), p);
          }
          // 3. Accidental extra-key deletion (double-tap, adjacent graze, or stray key).
          // Never delete a live trailing non-duplicate consonant (`duoc` = `duo + c`).
          if (window_ok(p, p + 1, p, n - 1)) {
            const bool is_dup = (p > 0 && lower_raw[p] == lower_raw[p - 1]) ||
                                (p + 1 < n && lower_raw[p] == lower_raw[p + 1]);
            if (p + 1 == n && sfwd[n - 1] && !is_dup) {
              // Live trailing consonant: let abbrev completion handle it (`duoc` -> `多次`).
            } else {
              const bool is_graze =
                  !is_dup && (!lattice_.opening_initial || p > lattice_.opening_initial) &&
                  ((p > 0 && is_nb(lower_raw[p], lower_raw[p - 1])) ||
                              (p + 1 < n && is_nb(lower_raw[p], lower_raw[p + 1])));
              buf.assign(lower_raw, 0, p);
              buf.append(lower_raw, p + 1, std::string::npos);
              add_rep(buf, (is_dup ? 0.85f : (is_graze ? 1.15f : 3.60f)) + pos_bias(p), p);
            }
          }
        }
        // 4. Dropped-key / omission single-letter insertion.
        const size_t ins_lo = (lo_edge > 2) ? (lo_edge - 2) : 0;
        const size_t ins_hi = std::min(n, hi_edge + 2);
        for (size_t p = ins_lo; p <= ins_hi; ++p) {
          if (!window_ok(p, p, p + 1, n + 1)) continue;
          for (char ch = 'a'; ch <= 'z'; ++ch) {
            buf.assign(lower_raw, 0, p);
            buf.push_back(ch);
            buf.append(lower_raw, p, std::string::npos);
            add_rep(buf, 1.40f + pos_bias(p), p);
          }
        }

        if (!repairs.empty()) {
          struct RepCand {
            std::string keys;
            float cost;
            int syls;
            float rank_bonus;
          };
          auto local_lex_bonus = [&](std::string_view cand, size_t ep) -> float {
            const size_t m = cand.size();
            if (m == 0) return 0.0f;
            const size_t cpos = std::min(ep, m - 1);
            // Find the longest valid syllable spanning cpos whose left/right boundaries match.
            uint16_t best_sid = kInvalidSyllableId;
            size_t bs = 0, be = 0;
            const size_t s0 = (cpos >= kMaxSyllableKeys - 1) ? (cpos - (kMaxSyllableKeys - 1)) : 0;
            for (size_t s = s0; s <= cpos; ++s) {
              if (s <= n && !sfwd[s]) continue;
              const size_t emax = std::min(m, s + kMaxSyllableKeys);
              for (size_t e = cpos + 1; e <= emax; ++e) {
                const size_t orig_e = (m > n && e > ep) ? (e - 1) : e;
                if (orig_e <= n && !sbwd[orig_e]) continue;
                const uint16_t sid = LookupMandarinId(cand.substr(s, e - s));
                if (sid != kInvalidSyllableId && (e - s) >= (be - bs)) {
                  best_sid = sid;
                  bs = s;
                  be = e;
                }
              }
            }
            if (best_sid == kInvalidSyllableId) return 0.0f;
            float bonus = 0.0f;
            lexicon_->LookupWords(config_.mode, &best_sid, 1, 1, dict_hits);
            if (!dict_hits.empty()) {
              bonus += 0.12f * std::max(-12.0f, dict_hits[0].log_prob);
            }
            // Check 2-syllable word formation with immediate right neighbor (`bu cuo` -> `不错`).
            if (be < m) {
              const size_t rmax = std::min(m, be + kMaxSyllableKeys);
              for (size_t re = rmax; re > be; --re) {
                const uint16_t rsid = LookupMandarinId(cand.substr(be, re - be));
                if (rsid == kInvalidSyllableId) continue;
                uint16_t pair_ids[2] = {best_sid, rsid};
                lexicon_->LookupWords(config_.mode, pair_ids, 2, 1, dict_hits);
                if (!dict_hits.empty()) {
                  bonus += 1.20f + 0.08f * std::max(-12.0f, dict_hits[0].log_prob);
                  break;
                }
              }
            }
            // Check 2-syllable word formation with immediate left neighbor (`wen ti` -> `问题`).
            if (bs > 0) {
              const size_t lmin = (bs >= kMaxSyllableKeys) ? (bs - kMaxSyllableKeys) : 0;
              for (size_t ls = lmin; ls < bs; ++ls) {
                const uint16_t lsid = LookupMandarinId(cand.substr(ls, bs - ls));
                if (lsid == kInvalidSyllableId) continue;
                uint16_t pair_ids[2] = {lsid, best_sid};
                lexicon_->LookupWords(config_.mode, pair_ids, 2, 1, dict_hits);
                if (!dict_hits.empty()) {
                  bonus += 1.20f + 0.08f * std::max(-12.0f, dict_hits[0].log_prob);
                  break;
                }
              }
            }
            return bonus;
          };
          std::vector<RepCand> non_ins, ins_only;
          for (auto& kv : repairs) {
            const bool is_ins = (kv.first.size() > n);
            const float rb = is_ins ? local_lex_bonus(kv.first, kv.second.edit_pos) : 0.0f;
            RepCand rc{kv.first, kv.second.cost, kv.second.syls, rb};
            if (is_ins) ins_only.push_back(std::move(rc));
            else non_ins.push_back(std::move(rc));
          }
          auto cmp_rc = [](const RepCand& a, const RepCand& b) {
            const float sa = a.cost + 0.18f * static_cast<float>(a.syls) - a.rank_bonus;
            const float sb = b.cost + 0.18f * static_cast<float>(b.syls) - b.rank_bonus;
            return (sa != sb) ? (sa < sb) : (a.keys < b.keys);
          };
          std::sort(non_ins.begin(), non_ins.end(), cmp_rc);
          std::sort(ins_only.begin(), ins_only.end(), cmp_rc);

          std::vector<RepCand> top_reps;
          constexpr size_t kMaxRepDecode = 6;
          const size_t ins_take = std::min<size_t>(ins_only.size(), 3);
          const size_t non_take = std::min<size_t>(non_ins.size(), kMaxRepDecode - ins_take);
          for (size_t i = 0; i < non_take; ++i) top_reps.push_back(std::move(non_ins[i]));
          for (size_t i = 0; i < ins_take; ++i) top_reps.push_back(std::move(ins_only[i]));
          for (size_t i = non_take; i < non_ins.size() && top_reps.size() < kMaxRepDecode; ++i) {
            top_reps.push_back(std::move(non_ins[i]));
          }

          // Lightweight exact-only Viterbi decode on each clean repaired key string.
          FrontendOptions rep_fopts;
          rep_fopts.mode = InputMode::kPinyin26;
          rep_fopts.fuzzy_flags = config_.fuzzy_flags;
          rep_fopts.enable_typo = false;
          rep_fopts.enable_abbrev = false;
          std::vector<PrefixLock> no_locks;
          std::vector<TouchOffset> no_touch;

          for (const auto& rc : top_reps) {
            SyllableLattice rlat = BuildSyllableLattice(rc.keys, rep_fopts, no_locks, no_touch);
            const size_t m = rc.keys.size();
            if (rlat.strict_can_reach_end.empty() || !rlat.strict_can_reach_end[0]) continue;
            std::vector<std::vector<BeamNode>> rdp(m + 1);
            std::vector<float> repair_floor(m + 1, -std::numeric_limits<float>::infinity());
            BeamNode rroot;
            rroot.score = -rc.cost;
            if (!confirmed_.empty()) rroot.last_word = confirmed_.back().canonical_text;
            rdp[0].push_back(std::move(rroot));

            for (size_t rp = 0; rp < m; ++rp) {
              if (rdp[rp].empty()) continue;
              std::sort(rdp[rp].begin(), rdp[rp].end(),
                        [](const BeamNode& a, const BeamNode& b) { return a.score > b.score; });
              if (rdp[rp].size() > kBeamWidth) rdp[rp].resize(kBeamWidth);
              // Collect exact chains starting at rp (depth <= 5 for high-accuracy repair decode).
              struct RFrame {
                size_t pos;
                uint8_t depth;
                std::array<uint16_t, 5> ids;
                std::array<uint16_t, 5> ends;
                float penalty;
              };
              std::vector<RFrame> rq;
              rq.reserve(64);
              rq.push_back({rp, 0, {}, {}, 0.0f});
              for (size_t qh = 0; qh < rq.size() && qh < 128; ++qh) {
                const RFrame cur = rq[qh];
                if (cur.pos >= m) continue;
                for (const auto& e : rlat.edges[cur.pos]) {
                  if (!e.is_exact && !e.is_fuzzy) continue;
                  if (!rlat.strict_can_reach_end[e.end]) continue;
                  RFrame nxt = cur;
                  nxt.ids[cur.depth] = e.syllable_id;
                  nxt.ends[cur.depth] = static_cast<uint16_t>(e.end);
                  nxt.depth = static_cast<uint8_t>(cur.depth + 1);
                  nxt.pos = e.end;
                  nxt.penalty += e.penalty;

                  if (!config_.privacy_guard)
                    lexicon_->LookupUserWords(config_.mode, nxt.ids.data(), nxt.depth, 3, user_hits);
                  lexicon_->LookupWords(config_.mode, nxt.ids.data(), nxt.depth,
                                        (nxt.depth == 1 ? 8 : 6), dict_hits);
                  merge_words(nxt.ids.data(), nxt.depth, rp == 0 && nxt.pos == m);
                  const float coh = kMultiSylCohesion * static_cast<float>(nxt.depth - 1);
                  auto push_rep_entry = [&](const LexiconEntry& entry) {
                    const size_t bl = std::min<size_t>(rdp[rp].size(), nxt.depth == 1 ? 5 : 8);
                    for (size_t bi = 0; bi < bl; ++bi) {
                      const auto& prev = rdp[rp][bi];
                      const float bg = prev.last_word.empty()
                                           ? 0.0f
                                           : lexicon_->LookupBigram(prev.last_word, entry.text);
                      const float bpen = (prev.word_count > 0) ? kWordBoundaryPenalty : 0.0f;
                      const float score = prev.score + entry.log_prob + coh + bg + bpen - nxt.penalty;
                      if (score <= repair_floor[nxt.pos]) continue;
                      BeamNode bn = prev;
                      bn.canonical_text.append(entry.text);
                      bn.display_text.append(lexicon_->ConvertScript(entry.text));
                      bn.syllable_ids.insert(bn.syllable_ids.end(), nxt.ids.begin(),
                                             nxt.ids.begin() + nxt.depth);
                      for (size_t si = 0; si < nxt.depth; ++si)
                        bn.token_spans.emplace_back(
                            si ? nxt.ends[si - 1] : static_cast<uint16_t>(rp), nxt.ends[si]);
                      bn.last_word = entry.text;
                      bn.score = score;
                      bn.has_cjk = true;
                      bn.has_user_word = prev.has_user_word || entry.is_user_word;
                      bn.has_typo = true;
                      bn.word_count = static_cast<uint16_t>(prev.word_count + 1);
                      push_beam(rdp[nxt.pos], std::move(bn), 5, &repair_floor[nxt.pos]);
                    }
                  };
                  for (const auto& m : merged_hits) push_rep_entry(m);

                  if (nxt.depth < 5 && nxt.pos < m) rq.push_back(nxt);
                }
              }
            }
            if (!rdp[m].empty()) {
              std::sort(rdp[m].begin(), rdp[m].end(),
                        [](const BeamNode& a, const BeamNode& b) { return a.score > b.score; });
              const size_t take = std::min<size_t>(rdp[m].size(), 10);
              for (size_t ti = 0; ti < take; ++ti) {
                BeamNode merged = std::move(rdp[m][ti]);
                // Show the typed keys, never the corrected ones.
                MapSpansToTypedKeys(rc.keys, raw_input_, merged.token_spans);
                merged.display_tokens.clear();
                for (const auto& [from, to] : merged.token_spans)
                  merged.display_tokens.push_back(raw_input_.substr(from, to - from));
                merged.syl_pos_ids.clear();
                push_beam(dp[n], std::move(merged));
              }
            }
          }
        }
      }
    }
  }

  // Only weak, unconfirmed input needs another dictionary probe. Never
  // promote a pronunciation change over a user word or a Latin reading.
  if (config_.enable_typo && !config_.fuzzy_flags && n >= 5 &&
      (locks_.empty() || (locks_.size() == 1 && locks_.front().start == 0)) &&
      n <= 2 * kMaxSyllableKeys && !lattice_.is_jianpin_abbrev &&
      (config_.mode == InputMode::kT9NineKey || config_.mode == InputMode::kPinyin26) &&
      raw_input_.find_first_not_of(config_.mode == InputMode::kT9NineKey
                                       ? "23456789" : "abcdefghijklmnopqrstuvwxyz") == std::string::npos) {
    const auto best = std::max_element(dp[n].begin(), dp[n].end(),
                                       [](const auto& a, const auto& b) { return a.score < b.score; });
    if (best == dp[n].end() || (best->score < -12.f && !best->has_english && !best->has_user_word)) {
      const float threshold = best == dp[n].end() ? kMinPhoneticLogProb
                                                 : std::max(kMinPhoneticLogProb, best->score + 4.f);
      const auto search = best != dp[n].end() && best->word_count > 1
                              ? PhoneticSearch::kFragmented : PhoneticSearch::kBroken;
      if (auto repair = PhoneticWord(raw_input_, lattice_, *lexicon_, threshold, search, LockFrontier()))
        push_beam(dp[n], std::move(*repair));
    }
  }

  // A common lowercase English word can share all its digits with a single
  // Chinese dictionary entry. Keep the English alternative, but give priority
  // to an exact multi-syllable reading. Proper names and mixed input keep their rank.
  if (config_.mode == InputMode::kT9NineKey && n >= 6 &&
      std::any_of(dp[n].begin(), dp[n].end(), [](const BeamNode& node) {
        return node.has_english && !node.has_cjk;
      })) {
    const auto exact_word = [&](const BeamNode& node) {
      if (node.word_count != 1 || node.has_english || node.syllable_ids.size() < 2) return false;
      return MatchesT9Keys(raw_input_, node.syllable_ids);
    };
    if (std::any_of(dp[n].begin(), dp[n].end(), exact_word)) {
      for (auto& node : dp[n]) {
        if (node.has_english && !node.has_cjk &&
            std::all_of(node.canonical_text.begin(), node.canonical_text.end(),
                        [](char c) { return c >= 'a' && c <= 'z'; })) {
          node.score -= 3.60f;
        }
      }
    }
  }

  // Gather full-span candidates from dp[n].
  std::sort(dp[n].begin(), dp[n].end(),
            [](const BeamNode& a, const BeamNode& b) { return a.score > b.score; });

  // Preserve an existing name even when another one folds to the same digits.
  const bool offer_name = !continuations.empty() && continuations[n].has_english &&
                          dp[n].size() >= kPrimaryBudget &&
                          continuations[n].score + kT9NameMargin >= dp[n].front().score &&
                          std::none_of(dp[n].begin(), dp[n].end(), [](const BeamNode& b) {
                            return b.has_english && HasAsciiUpper(b.canonical_text);
                          });
  if (offer_name) dp[n].push_back(std::move(continuations[n]));

  const size_t frontier = LockFrontier();
  std::vector<ImeCandidate> full_span_cands;
  std::unordered_set<std::string> seen_text;
  for (const auto& node : dp[n]) {
    // Input made of separators alone spells nothing.
    if (node.display_text.empty() || !seen_text.insert(node.display_text).second) continue;
    ImeCandidate c;
    c.text = node.display_text;
    c.canonical_text = node.canonical_text;
    c.syllable_ids = node.syllable_ids;
    c.display_syllables =
        FormatDisplayTokensWithSeparators(node.display_tokens, node.token_spans, raw_input_);
    for (const auto& sp : node.syl_pos_ids) {
      if (sp.first == frontier) {
        c.frontier_syllable_id = sp.second;
        break;
      }
    }
    c.span_start = 0;
    c.span_end = static_cast<uint16_t>(n);
    c.score = node.score;
    c.is_sentence = (node.word_count >= 2 || node.syllable_ids.size() >= 2);
    c.is_english = (node.has_english && !node.has_cjk);
    c.is_csw = (node.has_english && node.has_cjk);
    c.is_user_word = node.has_user_word;
    c.is_typo_repaired = node.has_typo;
    c.is_phonetic_repair = node.phonetic_repair;
    c.is_exact_word = node.exact_word;
    if (offer_name && &node == &dp[n].back()) {
      if (full_span_cands.size() < kPrimaryBudget) continue;
      c.is_continued_name = true;
      full_span_cands.insert(full_span_cands.begin() + kPrimaryBudget, std::move(c));
    } else {
      full_span_cands.push_back(std::move(c));
    }
  }

  // Sort partial prefix words (longest span first, then highest score).
  std::sort(prefix_words.begin(), prefix_words.end(),
            [](const ImeCandidate& a, const ImeCandidate& b) {
              if (a.span_end != b.span_end) return a.span_end > b.span_end;
              return a.score > b.score;
            });

  // Register lazy unbounded single-character homophone sources at pos 0 (respecting locks_[0]),
  // prioritizing the winning top-1 candidate's leading syllable FIRST!
  const size_t first_pos = skip_sep(0);
  uint16_t leading_top1_syl = kInvalidSyllableId;
  if (!full_span_cands.empty() && !full_span_cands[0].syllable_ids.empty()) {
    leading_top1_syl = full_span_cands[0].syllable_ids[0];
  }
  if (first_pos < n) {
    const bool single_key_left = (first_pos + 1 == n);
    std::vector<const LatticeEdge*> ordered_edges;
    ordered_edges.reserve(lattice_.edges[first_pos].size());
    for (const auto& e : lattice_.edges[first_pos]) {
      if (e.is_typo) continue;
      if (e.is_abbrev && !single_key_left) continue;
      ordered_edges.push_back(&e);
    }
    std::stable_sort(ordered_edges.begin(), ordered_edges.end(),
                     [leading_top1_syl](const LatticeEdge* a, const LatticeEdge* b) {
                       const bool a_top =
                           (leading_top1_syl != kInvalidSyllableId &&
                            a->syllable_id == leading_top1_syl);
                       const bool b_top =
                           (leading_top1_syl != kInvalidSyllableId &&
                            b->syllable_id == leading_top1_syl);
                       if (a_top != b_top) return a_top > b_top;
                       if (a->is_exact != b->is_exact) return a->is_exact > b->is_exact;
                       return (a->end - a->start) > (b->end - b->start);
                     });
    std::unordered_set<uint16_t> seen_syl;
    for (const LatticeEdge* ep : ordered_edges) {
      if (!seen_syl.insert(ep->syllable_id).second) continue;
      HomophoneSource src;
      src.syllable_id = ep->syllable_id;
      src.span_start = ep->start;
      src.span_end = ep->end;
      src.next_offset = 0;
      src.exhausted = false;
      homophone_sources_.push_back(src);
    }
  }

  // Pull top 4 high-frequency single characters for Page-1 interleaving when composing
  // multi-key input (so `你`/`很`/`我` are ALWAYS reachable on Page 1 at index <= 6!).
  constexpr float kFirstReadingBoost = 1.5f;
  std::vector<ImeCandidate> page1_chars;
  if (n >= 2 && !homophone_sources_.empty()) {
    std::vector<LexiconEntry> char_buf;
    // Merge top candidates from up to 2 leading homophone sources that share the same
    // leading span (`span_end`). Never mix shorter-span `bi` chars (`比`/`必`) into Page 1
    // of a longer exact syllable like `bian` (`0..4`).
    const uint16_t primary_span_end = homophone_sources_[0].span_end;
    const size_t src_lim = std::min<size_t>(homophone_sources_.size(), 2);
    for (size_t si = 0; si < src_lim; ++si) {
      auto& src = homophone_sources_[si];
      if (si > 0 && src.span_end != primary_span_end) continue;
      bool more = false;
      lexicon_->LookupSingleChars(config_.mode, src.syllable_id, 0, 6, char_buf, more);
      for (const auto& entry : char_buf) {
        std::string disp = lexicon_->ConvertScript(entry.text);
        ImeCandidate hc;
        hc.text = std::move(disp);
        hc.canonical_text = entry.text;
        hc.syllable_ids = {src.syllable_id};
        hc.display_syllables = std::string(SyllableSpelling(config_.mode, src.syllable_id));
        hc.span_start = src.span_start;
        hc.span_end = src.span_end;
        // Prefer the winning top-1 leading syllable's single characters first on Page 1.
        hc.score = entry.log_prob + (si == 0 ? kFirstReadingBoost : 0.0f);
        page1_chars.push_back(std::move(hc));
      }
    }
    std::sort(page1_chars.begin(), page1_chars.end(),
              [](const ImeCandidate& a, const ImeCandidate& b) { return a.score > b.score; });
  }

  // Optional date, time and weekday shortcuts.
  std::vector<std::string> date_hits;
  if (config_.enable_date_triggers && confirmed_.empty()) {
    CollectDateTriggers(raw_input_, date_hits);
  }

  // A repeated choice can lead the fast result without changing which
  // alternatives enter the model. Explicit readings and mixed text win.
  if (preference.commit_count >= 3 && preference.commit_count / 2 >= runner_up_uses &&
      !full_span_cands.empty() && !full_span_cands.front().is_english &&
      !full_span_cands.front().is_csw && primary_candidates_.empty()) {
    const auto end = full_span_cands.begin() + std::min(full_span_cands.size(), kPrimaryBudget);
    auto pick = std::find_if(full_span_cands.begin(), end, [&](const auto& word) {
      return word.canonical_text == preference.text && MatchesT9Keys(raw_input_, word.syllable_ids);
    });
    if (pick != end) {
      pick->preferred_t9_rank = static_cast<uint8_t>(pick - full_span_cands.begin() + 1);
      std::rotate(full_span_cands.begin(), pick, pick + 1);
    }
  }

  PreferOpeningInitial(raw_input_, lattice_.opening_initial, full_span_cands);

  // Page-1 ordering (aligned with standard Chinese IME / librime):
  //   - For 1-2 syllable inputs (`wocao`, `bian`, `danshi`, `xianzai`, `zhege`): emit ALL
  //     full-span candidates (up to 12) BEFORE shorter-span single chars / prefix words so
  //     full-span homophones (`我草`/`握草`/`卧草`) are never buried behind `我/喔/窝/握`.
  //   - For >= 3 syllable sentences: emit Top 6 full-span candidates first, then up to 2
  //     high-freq multi-syllable prefix words + top 4 single chars for partial confirmation,
  //     then remaining full-span candidates.
  const size_t best_syl_count =
      (!full_span_cands.empty()) ? full_span_cands[0].syllable_ids.size() : 0;
  const size_t head_full = std::min<size_t>(
      full_span_cands.size(),
      (best_syl_count <= 2) ? 12 : 6);
  std::vector<std::string> emoji_buf;
  for (size_t i = 0; i < head_full; ++i) {
    const std::string canon = full_span_cands[i].canonical_text;
    const uint16_t se = full_span_cands[i].span_end;
    push_unique_cand(std::move(full_span_cands[i]));
    if (i == 0 && !date_hits.empty()) {
      for (const auto& dh : date_hits) {
        ImeCandidate dc;
        dc.text = dh;
        dc.canonical_text = dh;
        dc.span_start = 0;
        dc.span_end = static_cast<uint16_t>(n);
        dc.score = -5.0f;
        dc.is_special = true;
        push_unique_cand(std::move(dc));
      }
    }
    if (config_.enable_emoji && i < 2) {
      lexicon_->LookupEmoji(canon, 2, emoji_buf);
      for (const auto& em : emoji_buf) {
        ImeCandidate ec;
        ec.text = em;
        ec.canonical_text = em;
        ec.span_start = 0;
        ec.span_end = se;
        ec.score = -6.0f;
        ec.is_special = true;
        push_unique_cand(std::move(ec));
      }
    }
  }

  // Date shortcuts also work without a full-span pinyin candidate.
  if (head_full == 0 && !date_hits.empty()) {
    for (const auto& dh : date_hits) {
      ImeCandidate dc;
      dc.text = dh;
      dc.canonical_text = dh;
      dc.span_start = 0;
      dc.span_end = static_cast<uint16_t>(n);
      dc.score = -5.0f;
      dc.is_special = true;
      push_unique_cand(std::move(dc));
    }
  }

  size_t prefix_emitted = 0;
  for (size_t i = 0; i < prefix_words.size() && prefix_emitted < 2; ++i) {
    // Only promote genuinely high-frequency multi-syllable prefix words ahead of
    // Page-1 single characters (never low-frequency junk like `你噶`).
    if (prefix_words[i].score < -7.5f) continue;
    if (push_unique_cand(std::move(prefix_words[i]))) ++prefix_emitted;
  }

  const size_t chars_begin = primary_candidates_.size();
  size_t chars_emitted = 0;
  for (auto& hc : page1_chars) {
    if (chars_emitted >= 4) break;
    if (push_unique_cand(std::move(hc))) ++chars_emitted;
  }

  for (size_t i = head_full; i < full_span_cands.size(); ++i) {
    push_unique_cand(std::move(full_span_cands[i]));
  }
  for (size_t i = 0; i < prefix_words.size() && prefix_emitted < 8; ++i) {
    if (!prefix_words[i].text.empty() && push_unique_cand(std::move(prefix_words[i]))) {
      ++prefix_emitted;
    }
  }
  // After both readings are confirmed, let the user take just the
  // leading character of the winning word. Keep the first row, complete
  // choices and the opening characters of other visible words intact.
  if (config_.mode == InputMode::kPinyin26 && locks_.size() == 2 && locks_.back().end == n &&
      cursor_pos_ == n && !config_.privacy_guard && !config_.fuzzy_flags &&
      chars_begin >= 9 && chars_emitted == 4) {
    const auto& lead = primary_candidates_.front();
    const auto& lock = locks_.front();
    auto& last = primary_candidates_[chars_begin + chars_emitted - 1];
    const auto keep_preview = [&] {
      const auto visible = std::min<size_t>(24, primary_candidates_.size());
      for (size_t i = 0; i < visible; ++i) {
        const auto& c = primary_candidates_[i];
        if (c.span_end != n && lead.canonical_text.starts_with(c.canonical_text)) return true;
        if (c.span_end == n && (i < 9 || c.is_exact_word || c.is_user_word) &&
            c.canonical_text.starts_with(last.canonical_text)) return true;
      }
      return false;
    };
    if (!lead.is_special && !lead.is_english && !lead.is_csw && !lead.is_typo_repaired &&
        lead.syllable_ids.size() == 2 && lead.syllable_ids.front() == lock.syllable_id &&
        last.span_end == lock.end && last.syllable_ids.front() == lock.syllable_id &&
        MatchesSpelledKeys(raw_input_, lead.syllable_ids, config_.mode) && !keep_preview()) {
      std::vector<LexiconEntry> chars;
      bool more = false;
      lexicon_->LookupSingleChars(config_.mode, lock.syllable_id, 0, 32, chars, more);
      for (const auto& ch : chars) {
        if (!lead.canonical_text.starts_with(ch.text)) continue;
        auto display = lexicon_->ConvertScript(ch.text);
        if (emitted_text.count(display)) break;
        last.canonical_text = ch.text;
        last.text = std::move(display);
        last.score = ch.log_prob + kFirstReadingBoost;
        break;
      }
    }
  }
  // A keyboard without the neural pass still needs a way to pick a nearby
  // word. Preserve the first five choices and all exact dictionary matches.
  if (!scorer_ && config_.mode == InputMode::kT9NineKey && config_.enable_typo &&
      !config_.fuzzy_flags && !config_.privacy_guard && locks_.empty() &&
      cursor_pos_ == n && n >= 4 && n <= 2 * kMaxSyllableKeys &&
      primary_candidates_.size() >= 5 && !primary_candidates_.front().is_special &&
      !primary_candidates_.front().is_user_word && !primary_candidates_.front().is_english &&
      !primary_candidates_.front().is_exact_word &&
      raw_input_.find_first_not_of("23456789") == std::string::npos) {
    const float min_score = primary_candidates_.front().score + kSpellingEvidence;
    const auto words = lexicon_->LookupSpellings(
        raw_input_, "", {generation_, decoded_generation_}, SpellingSearch::kKeypadTerm);
    std::vector<ImeCandidate> alternatives;
    for (const auto& word : words) {
      if (word.ids.size() < 2 || word.edit <= 0.f || word.edit > 1.f ||
          word.lexical_logp < min_score) continue;
      auto text = lexicon_->ConvertScript(word.text);
      if (!emitted_text.insert(text).second) continue;
      auto c = SpellingCandidate(word, std::move(text), n);
      c.display_syllables = FormatSyllablesPreedit(config_.mode, word.ids);
      c.score = word.score();
      alternatives.push_back(std::move(c));
      if (alternatives.size() == 2) break;
    }
    InsertSpellingAlternatives(primary_candidates_, alternatives, n, 5, true);
  }
  return true;
}

// The first pass can prune a word before its last syllable. Reconsider one
// span that matches the keys exactly, keeping the rest of the sentence intact.
void ImeEngine::RevisitSentence(std::vector<ImeCandidate>& batch, std::vector<size_t>& slots,
                                const ImeGeneration& generation) {
  const auto& lead = batch.front();
  const auto& text = lead.canonical_text;
  if (lead.is_special || lead.is_continued_name || lead.is_phonetic_repair ||
      lead.syllable_ids.size() < 6 || lead.syllable_ids.size() > kMaxReviewSyllables ||
      !MatchesFullSpelling(raw_input_, lead, config_.mode)) return;

  auto profile = scorer_->CharacterScores(text, generation);
  if (profile.empty() || generation.stale()) return;
  auto options = lexicon_->SentenceAlternatives(raw_input_, text, lead.syllable_ids, profile, generation);
  if (options.empty() || generation.stale()) return;

  // Ending at the first different character uses the original prefix KV
  // cache. Distinct words that start the same way share this comparison.
  auto through = [](std::string_view value, size_t at) {
    ++at;
    while (at < value.size() && (static_cast<uint8_t>(value[at]) & 0xc0) == 0x80) ++at;
    return value.substr(0, at);
  };
  std::vector<std::string_view> prefixes;
  std::vector<std::pair<size_t, size_t>> indices;
  prefixes.reserve(2 * options.size());
  indices.reserve(options.size());
  auto index = [&](std::string_view prefix) {
    auto it = std::find(prefixes.begin(), prefixes.end(), prefix);
    const size_t i = it - prefixes.begin();
    if (it == prefixes.end()) prefixes.push_back(prefix);
    return i;
  };
  for (const auto& option : options) {
    const auto at = std::mismatch(text.begin(), text.end(), option.text.begin(),
                                  option.text.end()).first - text.begin();
    const size_t old = index(through(text, at));
    indices.emplace_back(old, index(through(option.text, at)));
  }
  std::vector<float> parts;
  scorer_->ScoreCandidates({}, config_.allowed_packs, prefixes, parts, generation);
  if (parts.size() != prefixes.size() || generation.stale()) return;

  // A single substituted character needs a clearer lead: it has no
  // neighbouring syllable in the dictionary to support its reading.
  constexpr float kMargin = 1.35f;
  float estimate = 0;
  size_t winner = options.size();
  for (size_t i = 0; i < options.size(); ++i) {
    const auto [a, b] = indices[i];
    const float score = parts[b] - parts[a] + .5f * options[i].grammar_delta;
    if (score > estimate) {
      estimate = score;
      winner = i;
    }
  }
  if (winner == options.size()) return;
  auto& pick = options[winner];
  if (pick.single && estimate < kMargin) return;
  const auto display = lexicon_->ConvertScript(pick.text);
  if (display == lead.text) return;

  const auto [a, b] = indices[winner];
  const bool letters = config_.mode != InputMode::kT9NineKey;
  auto same = [&](const auto& c) { return c.text == display; };
  // A homophone on a later page need not have made the model batch.
  // Compare it only when the changed character has a continuation.
  if (letters && (prefixes[a].size() == text.size() ||
                  std::any_of(batch.begin(), batch.end(), same))) return;
  float delta = parts[b] - parts[a];
  if (prefixes[a].size() != text.size()) {
    std::vector<float> full;
    const auto score = [&](std::string_view original, std::string_view changed) {
      scorer_->ScoreCandidates({}, config_.allowed_packs, {original, changed}, full, generation);
      if (full.size() != 2 || generation.stale()) return false;
      delta = full[1] - full[0];
      // On letter keys a strong n-gram can favor the wrong homophone.
      // Require neural support from both the local continuation and the whole sentence.
      return !letters || delta > kMargin;
    };
    // A poor continuation can reject an option early. It must still win
    // over the complete sentence before it can change what the user sees.
    auto preview = [&](std::string_view phrase, size_t from) {
      for (size_t i = 0; i < 4 && from < phrase.size(); ++i) from = through(phrase, from).size();
      return phrase.substr(0, from);
    };
    const auto old = preview(text, prefixes[a].size());
    const auto changed = preview(pick.text, prefixes[b].size());
    if (!score(old, changed)) return;
    if (old.size() < text.size()) {
      if (delta + .25f * pick.grammar_delta < 0 || !score(text, pick.text)) return;
    }
  }
  const float margin = delta + .25f * pick.grammar_delta;
  if (margin <= kMargin) return;

  // Reuse an existing selectable item together with its learning metadata.
  auto known = std::find_if(batch.begin(), batch.end(), same);
  if (known != batch.end()) {
    if (!known->is_special && !known->is_csw && !known->is_english &&
        !known->is_typo_repaired && !known->is_continued_name)
      std::rotate(batch.begin(), known, known + 1);
    return;
  }
  auto visible = std::find_if(primary_candidates_.begin(), primary_candidates_.end(), same);
  if (visible != primary_candidates_.end()) {
    if (visible->is_special || visible->is_english || visible->is_csw ||
        visible->is_typo_repaired || visible->is_user_word || visible->is_continued_name ||
        visible->span_start || visible->span_end != raw_input_.size()) return;
    slots.push_back(visible - primary_candidates_.begin());
    batch.insert(batch.begin(), *visible);
    return;
  }
  ImeCandidate c;
  c.text = display;
  c.canonical_text = std::move(pick.text);
  c.syllable_ids = std::move(pick.ids);
  c.frontier_syllable_id = c.syllable_ids.front();
  c.span_end = static_cast<uint16_t>(raw_input_.size());
  c.display_syllables = FormatSyllablesPreedit(config_.mode, c.syllable_ids);
  c.score = lead.score + margin;
  c.is_sentence = true;
  batch.insert(batch.begin(), std::move(c));
}

bool ImeEngine::ApplyNeuralRescoring(uint64_t expected_generation) {
  if (CurrentGeneration() != expected_generation) return false;
  if (!scorer_) {
    lm_rescored_ = true;
    return true;
  }

  // A partial selection is still absent from the editor. Include it only
  // while ranking this suffix so that undo and the final commit cannot
  // append the selected words twice.
  std::string composed;
  if (!config_.privacy_guard && !confirmed_.empty()) {
    composed = context_left_;
    for (const auto& span : confirmed_) composed += span.canonical_text;
  }
  const auto& context = composed.empty() ? context_left_ : composed;

  std::vector<size_t> slots;
  slots.reserve(kRescoreTopK);
  for (size_t i = 0; i < primary_candidates_.size() && slots.size() < kRescoreTopK; ++i) {
    const auto& c = primary_candidates_[i];
    if (!c.is_special && c.span_start == 0 && c.span_end == raw_input_.size()) slots.push_back(i);
  }

  // Score the original lexical order. Otherwise the prior for the leading
  // entry would also change the order of unrelated words on the same keys.
  const auto preferred = slots.empty() ? 0 : primary_candidates_[slots.front()].preferred_t9_rank;
  if (preferred) std::rotate(slots.begin(), slots.begin() + 1, slots.begin() + preferred);
  if (!slots.empty() && config_.mode != InputMode::kT9NineKey) {
    const auto& first = primary_candidates_[slots.front()];
    // Capitalization is an explicit choice. A multi-token name shouldn't
    // turn into an unrelated Chinese phrase as the deferred pass finishes.
    if (first.is_english && first.canonical_text == raw_input_ &&
        std::any_of(raw_input_.begin(), raw_input_.end(),
                    [](char c) { return c >= 'A' && c <= 'Z'; })) {
      slots.resize(1);
    } else if (first.is_csw && !first.is_typo_repaired) {
      const auto words = LatinWords(first.canonical_text);
      slots.erase(std::remove_if(slots.begin() + 1, slots.end(),
                                 [&](size_t slot) {
                                   const auto& c = primary_candidates_[slot];
                                   return !c.is_csw || LatinWords(c.canonical_text) != words;
                                 }),
                  slots.end());
    }
  }

  // Keep English digit collisions in the order chosen during exact
  // lookup. A CJK prefix shouldn't promote an unrelated lowercase word.
  if (!slots.empty() && config_.mode == InputMode::kT9NineKey && raw_input_.size() >= 6) {
    const auto& first = primary_candidates_[slots.front()];
    if (!first.is_english && !first.is_csw && !first.is_typo_repaired &&
        first.syllable_ids.size() >= 2 && LettersToT9Digits(first.display_syllables) == raw_input_ &&
        (context.empty() || static_cast<unsigned char>(context.back()) >= 0x80)) {
      slots.erase(std::remove_if(slots.begin() + 1, slots.end(), [&](size_t slot) {
                    const auto& c = primary_candidates_[slot];
                    return c.is_english &&
                           std::all_of(c.canonical_text.begin(), c.canonical_text.end(),
                                       [](char ch) { return ch >= 'a' && ch <= 'z'; });
                  }), slots.end());
    }
  }

  // A T9 digit run can spell both Chinese and an English word. The user
  // hasn't chosen a language until they lock a reading or select a candidate.
  std::vector<SpellingMatch> matches;
  const bool paired = config_.mode == InputMode::kDoublePinyin;
  const bool odd_pair = paired && raw_input_.size() % 2 != 0;
  const bool short_word = raw_input_.size() < kMinSentenceSpellingKeys;
  // The keyboard is still guessing the vowels. Only expand a pure run
  // of initials when the first pass has no whole phrase for those keys.
  // The whole-word lookup includes learned phrases. A sentence using
  // just one learned fragment still needs help with its other words.
  const bool initials = config_.mode == InputMode::kPinyin26 && !short_word &&
                        config_.enable_abbrev && !has_initial_word_ &&
                        config_.lm_weight > 0 && !config_.privacy_guard &&
                        InitialCount(raw_input_) >= kMinSentenceSpellingKeys;
  bool extend_fuzzy = false;
  bool keep_learned = false;
  bool alternatives_only = false;
  bool suggest_phonetic = false;
  bool exact_letters = false;
  // Short phrases already fit in the primary lookup. Only long spellings
  // need another pass to recover readings lost at earlier word boundaries.
  const bool fuzzy_sentence = config_.fuzzy_flags && raw_input_.size() >= kMinExactSentenceKeys &&
                              !paired && !initials && !config_.privacy_guard &&
                              config_.lm_weight > 0;
  if ((config_.enable_typo || initials || fuzzy_sentence) &&
      scorer_->SupportsSpellingRescore() && lexicon_ &&
      (config_.allowed_packs & kPackCmn) && !IsJyutpingMode(config_.mode) &&
      raw_input_.size() >= (paired ? 3 : 4) && cursor_pos_ == raw_input_.size() &&
      (locks_.empty() || (fuzzy_sentence && config_.mode == InputMode::kT9NineKey)) &&
      std::all_of(raw_input_.begin(), raw_input_.end(), [&](char c) {
        if (config_.mode == InputMode::kT9NineKey) return c >= '2' && c <= '9';
        return (c >= 'a' && c <= 'z') ||
               (paired && config_.dp_layout == DoublePinyinLayout::kMicrosoft && c == ';');
      })) {
    const auto* top = slots.empty() ? nullptr : &primary_candidates_[slots.front()];
    suggest_phonetic = top && !top->is_user_word && !top->is_english && !top->is_csw &&
                       config_.lm_weight > 0 && !config_.fuzzy_flags && !config_.privacy_guard &&
                       (paired ? confirmed_.empty() && raw_input_.size() == 4
                               : raw_input_.size() <= 2 * kMaxSyllableKeys);
    // A missing key can turn part of a double-pinyin word into an English
    // token. Keep real mixed text intact while offering the Chinese repair.
    const bool mixed_pairs = odd_pair && top && top->is_csw;
    const bool single_reading = short_word && !paired && top && !top->is_typo_repaired &&
                                top->syllable_ids.size() == 1;
    // A learned word can be just one part of a longer phrase.
    keep_learned = fuzzy_sentence && config_.mode == InputMode::kT9NineKey && top &&
                   top->is_user_word && !top->is_csw && !top->is_english &&
                   top->syllable_ids.size() > kMaxPhraseSyllables &&
                   std::none_of(slots.begin(), slots.end(), [&](size_t slot) {
                     const auto& c = primary_candidates_[slot];
                     return !c.is_csw && MatchesT9Keys(raw_input_, c.syllable_ids);
                   });
    if (keep_learned) extend_fuzzy = true;
    if (!top || ((initials || !top->is_user_word) && !top->is_english && !single_reading &&
                 (!top->is_csw || config_.mode == InputMode::kT9NineKey || mixed_pairs))) {
      // A complete spelling can still split a word in the middle of a
      // sentence. Only look for extra segmentations for plain Chinese text.
      exact_letters = !initials && raw_input_.size() >= kMinExactSentenceKeys &&
                      (paired || config_.mode == InputMode::kPinyin26) &&
                      context.empty() && !config_.privacy_guard && config_.lm_weight > 0 &&
                      !config_.fuzzy_flags && confirmed_.empty() && slots.size() >= kPrimaryBudget &&
                      std::none_of(slots.begin(), slots.begin() + kPrimaryBudget, [&](size_t slot) {
                        const auto& c = primary_candidates_[slot];
                        return c.is_user_word || c.is_english || c.is_csw || c.is_exact_word;
                      });
      auto search = SpellingSearch::kSentence;
      if (initials) search = SpellingSearch::kInitials;
      else if (short_word || mixed_pairs) search = SpellingSearch::kWord;
      else if (exact_letters) search = SpellingSearch::kSentenceWithExact;
      extend_fuzzy = fuzzy_sentence && (!top || (!top->is_exact_word && !top->is_csw));
      // The index only holds full spellings, so it would drop a lone initial again.
      if ((config_.enable_typo || initials) && locks_.empty() && !lattice_.opening_initial)
        matches = lexicon_->LookupSpellings(raw_input_, context,
                                            {generation_, expected_generation}, search);
      if (CurrentGeneration() != expected_generation) return false;
      // A valid short reading or a whole-word repair the first pass already
      // found keeps its normal scoring. Only a broken chord needs a new winner.
      alternatives_only = mixed_pairs || (short_word && !paired);
      if (short_word && paired && top) {
        const bool complete = !top->is_typo_repaired &&
                              top->syllable_ids.size() == (raw_input_.size() + 1) / 2;
        const bool recovered = top->is_typo_repaired &&
            2 * top->syllable_ids.size() == raw_input_.size() &&
            std::any_of(matches.begin(), matches.end(),
                        [&](const auto& m) { return m.text == top->canonical_text; });
        alternatives_only = alternatives_only || complete || recovered;
      }
    }
  }

  // Limit the combined batch to the existing model budget. Reuse original
  // candidates, including their segmentation and learning metadata, whenever possible.
  // With only initials, a word-frequency beam tends to keep many variants
  // of the same incorrect sentence. Give the grammar more of this batch.
  // Mixed-language input already fills the batch with original choices.
  const bool exact_digits = config_.mode == InputMode::kT9NineKey && !slots.empty() &&
                            !primary_candidates_[slots.front()].is_csw;
  const bool continued = slots.size() > kPrimaryBudget &&
                         primary_candidates_[slots[kPrimaryBudget]].is_continued_name;
  size_t spelling_budget = initials ? 10 : kSpellingChoices + (exact_digits ? kExactChoices : 0);
  size_t primary_budget = kPrimaryBudget;
  if (exact_letters && matches.size() > kSpellingChoices) {
    // A new segmentation must preserve the beginning that all of the
    // fast candidates agree on, including names missing from the index.
    std::string_view prefix = primary_candidates_[slots.front()].canonical_text;
    for (size_t i = 1; i < kPrimaryBudget && !prefix.empty(); ++i) {
      const auto& text = primary_candidates_[slots[i]].canonical_text;
      auto end = std::mismatch(prefix.begin(), prefix.end(), text.begin(), text.end()).first;
      while (end != prefix.begin() && end != prefix.end() &&
             (static_cast<uint8_t>(*end) & 0xc0) == 0x80) --end;
      prefix = prefix.substr(0, end - prefix.begin());
    }
    matches.erase(std::remove_if(matches.begin() + kSpellingChoices, matches.end(),
                                 [&](const auto& m) { return !m.text.starts_with(prefix); }),
                  matches.end());
    // Only one new path may increase neural scoring work per keystroke.
    ++spelling_budget;
  }
  if (exact_digits && matches.size() > spelling_budget) {
    // Trade four literal variants for repairs within the same model batch.
    // A shared reading, learned choice or English name keeps its usual slots.
    const bool keep = preferred || continued || config_.fuzzy_flags || !confirmed_.empty() ||
                      config_.privacy_guard || config_.lm_weight <= 0 || slots.size() < kPrimaryBudget ||
                      std::any_of(slots.begin(), slots.begin() + kPrimaryBudget, [&](size_t slot) {
                        const auto& c = primary_candidates_[slot];
                        return c.is_user_word || c.is_english || c.is_csw || c.is_continued_name ||
                               std::any_of(matches.begin(), matches.begin() + kSpellingChoices,
                                           [&](const auto& m) { return m.text == c.canonical_text; });
                      });
    spelling_budget = matches.size() - (keep ? kT9RepairChoices : 0);
    if (!keep) primary_budget -= kT9RepairChoices;
  }
  if (matches.size() > spelling_budget) matches.resize(spelling_budget);
  // A pair of initials after full syllables is an intentional abbreviation
  // when the only competing explanations require distant substitutions.
  // Double-pinyin chords and ambiguous digits have different edit costs.
  if (config_.mode == InputMode::kPinyin26 && !matches.empty() && !slots.empty() &&
      std::none_of(matches.begin(), matches.end(), [](const auto& m) { return m.edit <= 1.f; })) {
    const auto& first = primary_candidates_[slots.front()];
    size_t letters = 0;
    for (auto id : first.syllable_ids) letters += SyllableSpelling(config_.mode, id).size();
    if (!first.is_typo_repaired &&
        (lattice_.is_jianpin_abbrev || letters >= raw_input_.size() + 2))
      matches.clear();
  }
  // Keep all original readings and typo repairs. A full alphabetic reading
  // already spells the requested sounds; digits alone cannot disambiguate them.
  const size_t ordinary = matches.size();
  std::vector<std::string> keyed;
  if (extend_fuzzy && (config_.mode == InputMode::kT9NineKey ||
                       std::none_of(matches.begin(), matches.end(),
                                    [](const auto& m) { return !m.edit; }))) {
    auto paths = lexicon_->LookupSpellings(raw_input_, context,
                                           {generation_, expected_generation},
                                           SpellingSearch::kSentence, &lattice_);
    if (CurrentGeneration() != expected_generation) return false;
    for (auto& m : paths) {
      if (std::any_of(matches.begin(), matches.end(), [&](const auto& old) {
            return m.text == old.text;
          })) continue;
      auto display = FuzzySpelling(lattice_, m.ids, raw_input_, config_.fuzzy_flags);
      if (display.empty()) continue;
      keyed.push_back(std::move(display));
      matches.push_back(std::move(m));
      if (keyed.size() == kFuzzyChoices) break;
    }
  }
  // Without an ordinary spelling beam, switching ranking formulas can
  // displace even the winning literal reading. Offer the extra phrases
  // beside that reading without trimming or reranking the original batch.
  const bool literal_first = keep_learned || (!ordinary && !keyed.empty() && locks_.empty() &&
      std::any_of(slots.begin(), slots.end(), [&](size_t i) {
        return MatchesFullSpelling(raw_input_, primary_candidates_[i], config_.mode);
      }));
  const bool expanded = !matches.empty() && !alternatives_only && !literal_first;
  std::vector<ImeCandidate> alternatives;
  const bool mixed_digits = expanded && !slots.empty() && config_.mode == InputMode::kT9NineKey &&
                            primary_candidates_[slots.front()].is_csw;
  // Reuse one overlapping fuzzy slot only when the next sentence can
  // share its opening character with an existing neural prefix.
  if (!ordinary && !keyed.empty() && config_.mode == InputMode::kPinyin26 &&
      slots.size() > primary_budget) {
    const auto end = slots.begin() + primary_budget;
    const auto& next = primary_candidates_[slots[primary_budget]].canonical_text;
    size_t n = 1;
    while (n < next.size() && (static_cast<unsigned char>(next[n]) & 0xc0) == 0x80) ++n;
    const auto prefix = std::string_view(next).substr(0, n);
    const bool shared = std::any_of(slots.begin(), end, [&](size_t i) {
      return primary_candidates_[i].canonical_text.starts_with(prefix);
    });
    if (shared && std::any_of(matches.begin(), matches.end(), [&](const auto& m) {
          return std::any_of(slots.begin(), end, [&](size_t i) {
            return primary_candidates_[i].canonical_text == m.text;
          });
        })) ++primary_budget;
  }
  const size_t keep = mixed_digits ? kRescoreTopK - spelling_budget
                                  : initials ? 2 : primary_budget + continued;
  if (expanded && slots.size() > keep) slots.resize(keep);
  const size_t originals = slots.size();
  std::vector<ImeCandidate> batch;
  batch.reserve(kRescoreTopK);
  for (auto slot : slots) batch.push_back(primary_candidates_[slot]);
  const float best = batch.empty() ? 0.f : batch.front().score;
  for (size_t index = 0; index < matches.size(); ++index) {
    const auto& match = matches[index];
    if (alternatives_only) {
      if (alternatives.size() == 2) break;
      if (match.ids.size() < 2 || match.edit != 1.f) continue;
      // A speculative edit must pay the same spelling penalty as a scored
      // repair, unless a key is missing from a double-pinyin pair.
      if (!odd_pair && !batch.empty() && match.lexical_logp < best + kSpellingEvidence) continue;
    } else if (!literal_first && batch.size() == kRescoreTopK) {
      break;
    }
    auto display = lexicon_->ConvertScript(match.text);
    auto& destination = expanded ? batch : alternatives;
    if (std::any_of(destination.begin(), destination.end(),
                    [&](const auto& c) { return c.text == display; }))
      continue;
    auto it = std::find_if(primary_candidates_.begin(), primary_candidates_.end(),
                           [&](const auto& c) { return c.text == display; });
    if (it != primary_candidates_.end()) {
      if (!expanded) continue;
      if (it->is_special || it->span_start || it->span_end != raw_input_.size()) continue;
      slots.push_back(it - primary_candidates_.begin());
      batch.push_back(*it);
      continue;
    }
    auto c = SpellingCandidate(match, std::move(display), raw_input_.size());
    if (index >= ordinary)
      c.display_syllables = std::move(keyed[index - ordinary]);
    else if (initials)
      c.display_syllables = preedit_;
    else if (!c.is_typo_repaired || config_.mode != InputMode::kPinyin26)
      c.display_syllables = FormatSyllablesPreedit(config_.mode, match.ids);
    destination.push_back(std::move(c));
  }

  auto finish = [&]() {
    // Keep the first five personalized choices and every learned word.
    const size_t offset = literal_first && !keep_learned ? 1 : odd_pair ? 3 : 5;
    InsertSpellingAlternatives(primary_candidates_, alternatives, raw_input_.size(), offset, false);
    if (suggest_phonetic)
      SuggestPhoneticWord(raw_input_, lattice_, *lexicon_, config_.dp_layout, primary_candidates_);
    OfferT9Names();
    lm_rescored_ = true;
    return true;
  };
  if (batch.empty() || (!expanded && batch.size() == 1)) return finish();
  std::vector<std::string_view> texts;
  texts.reserve(batch.size());
  for (const auto& c : batch) texts.emplace_back(c.canonical_text);
  if (CurrentGeneration() != expected_generation) return false;
  std::vector<float> scores;
  scorer_->ScoreCandidates(context, config_.allowed_packs, texts, scores,
                           {generation_, expected_generation});
  if (CurrentGeneration() != expected_generation || scores.size() != batch.size()) return false;

  const auto han_length = [](std::string_view text) {
    return std::count_if(text.begin(), text.end(), [](unsigned char ch) { return ch >= 0xc0u; });
  };
  const auto base_length = han_length(batch.front().canonical_text);
  // One digit sequence can encode many different syllable counts. A repeated
  // final letter can likewise become a standalone vowel after a double tap.
  const bool ambiguous_length = config_.mode == InputMode::kT9NineKey ||
                                (config_.mode == InputMode::kPinyin26 && raw_input_.size() >= 2 &&
                                 raw_input_.back() == raw_input_[raw_input_.size() - 2]);
  const auto& first = batch.front();
  const bool no_context = context.empty() && originals > 0 && !first.is_csw &&
                          !first.is_english && !IsJyutpingMode(config_.mode);
  // For short input at the start of a field, changing the first
  // dictionary word requires more evidence than choosing a continuation.
  // Longer phrases already have context within the same composition.
  const bool short_input = no_context && base_length <= 5;
  constexpr float kShortMargin = 1.1f;
  const auto initial_margin = [=](float gap) {
    return std::clamp(gap, .2f, kShortMargin);
  };
  const bool complete_pair = no_context && config_.mode == InputMode::kT9NineKey &&
                             first.syllable_ids.size() == 2 && first.is_exact_word &&
                             !first.is_user_word && locks_.empty() && confirmed_.empty() &&
                             !config_.privacy_guard && config_.lm_weight > 0;
  // The unchanged Latin span is not a pinyin abbreviation. Honor the
  // dictionary's short-phrase prior for the surrounding Han characters too.
  const bool short_mixed = first.is_csw && !first.is_typo_repaired && base_length <= 5 &&
                           context.empty() && config_.mode != InputMode::kT9NineKey;
  auto spelling_for = [&](const ImeCandidate& c) {
    return std::find_if(matches.cbegin(), matches.cend(),
                        [&](const auto& m) { return m.text == c.canonical_text; });
  };
  const auto lead = spelling_for(first);
  // The grammar shortlist can drop an exact T9 reading. Keep its lexical
  // evidence when the same digits match the leading candidate in full.
  const bool exact_lead = expanded && short_input && config_.mode == InputMode::kT9NineKey &&
                          lead == matches.end() && !first.is_typo_repaired &&
                          MatchesT9Keys(raw_input_, first.syllable_ids);
  // The spelling index may omit a whole term or rebuild it from fragments.
  // Use the dictionary's exact reading without overriding a learned choice.
  const bool standalone = expanded && no_context && !initials && !preferred &&
                          confirmed_.empty() && !config_.privacy_guard && config_.lm_weight > 0 &&
                          std::none_of(batch.begin(), batch.begin() + originals,
                                       [](const auto& c) { return c.is_user_word; });
  const bool sentence = standalone && !short_input && !config_.fuzzy_flags;
  const bool whole_term = standalone && short_input && base_length >= 3 && first.is_exact_word;
  const bool direct_word =
      whole_term && (lead == matches.end() || lead->tail_offset || lead->edit) &&
      first.score - kMultiSylCohesion * float(base_length - 1) >= kMinPhoneticLogProb;
  // Keep a winning mixed phrase first. If the original model preferred
  // Chinese, keep the mixed reading reachable beside the best repair.
  std::string protected_text;
  size_t priority = 0;
  float mixed_lead = 0.f;
  if (preferred) {
    protected_text = primary_candidates_.front().text;
  } else if (mixed_digits) {
    size_t winner = 0;
    auto original_score = [&](size_t i) { return batch[i].score + config_.lm_weight * scores[i]; };
    float runner_up = -std::numeric_limits<float>::infinity();
    for (size_t i = 1; i < originals; ++i) {
      runner_up = std::max(runner_up, std::min(original_score(i), original_score(winner)));
      if (original_score(i) > original_score(winner)) winner = i;
    }
    if (batch[winner].is_csw || batch[winner].is_english) {
      // An extra path may be offered beside the winner without displacing it.
      if (batch[winner].is_continued_name) priority = 1;
      mixed_lead = original_score(winner) - runner_up;
      protected_text = batch[winner].text;
    } else {
      priority = 1;
      // A proper name may cost several model tokens. With no prior context,
      // keep it only when both the English index and the full phrase agree.
      const bool named = !first.is_typo_repaired && context.empty() &&
          std::any_of(first.canonical_text.begin(), first.canonical_text.end(),
                      [](char c) { return c >= 'A' && c <= 'Z'; });
      if (named && std::none_of(batch.begin(), batch.begin() + originals, [&](const auto& c) {
            return c.is_user_word || (!c.is_csw && !c.is_english && c.score + std::log(4.f) >= best);
          })) {
        const auto name = LatinWords(first.canonical_text);
        std::vector<EnglishEntry> hits;
        lexicon_->LookupEnglish(LettersToT9Digits(name), true, true, 1, hits);
        if (!hits.empty() && hits.front().lower == name &&
            hits.front().log_prob >= kFrequentT9English)
          priority = 0;
      }
      protected_text = first.text;
    }
  } else if (expanded && originals && lead == matches.end() && first.is_exact_word &&
             first.syllable_ids.size() >= 3 &&
             std::none_of(batch.begin() + 1, batch.begin() + originals, [&](const auto& c) {
               return c.is_user_word || c.score + std::log(4.f) >= best;
             })) {
    // The bundled spelling index cannot include later imports. Keep a clear
    // whole-word dictionary match beside the model's preferred alternative.
    protected_text = first.text;
    priority = 1;
  }
  constexpr float kPriorWeight = .3f;
  constexpr float kUnrankedPrior = -4.5f;
  // A common term may cost more tokens than an accidental combination
  // of homophones. Require both lexical searches to agree on the word.
  bool keep_term = whole_term && lead == matches.begin() && !lead->tail_offset &&
                   !lead->edit && lead->lexical_logp >= kMinPhoneticLogProb;
  // An edit needs stronger evidence when both searches independently
  // agree on an unchanged reading. Other exact alternatives can still win.
  bool keep_reading = sentence && !ambiguous_length && lead == matches.begin() &&
                      !lead->edit && !first.is_typo_repaired;
  for (size_t i = 0; i < batch.size(); ++i) {
    auto& c = batch[i];
    if (!expanded) {
      // Omitting a key can join two syllables into one. Compensate
      // for the extra model token when comparing two nearby repairs.
      const bool repairs = c.is_typo_repaired && first.is_typo_repaired &&
                           !ambiguous_length && !c.is_english && !c.is_csw;
      const auto length = han_length(c.canonical_text);
      const bool longer = repairs && length == base_length + 1;
      const float word_gap = best - c.score;
      c.score += config_.lm_weight * (scores[i] + (longer ? 2.5f : 0.f));
      if (i && complete_pair && c.syllable_ids.size() == 2 && !c.is_exact_word &&
          !c.is_english && !c.is_csw && !c.is_user_word && !c.is_typo_repaired) {
        // A single final digit can stand for dozens of syllables. Give a
        // fully spelled word more weight unless both finals agree.
        const std::string_view head = kMandarinSyllables[c.syllable_ids.front()].digits;
        if (head.size() + 1 == raw_input_.size() && raw_input_.starts_with(head) &&
            first.syllable_ids.back() != c.syllable_ids.back() &&
            SyllableSpelling(config_.mode, c.syllable_ids.back()).size() > 1)
          c.score -= std::log(2.f);
      }
      if (i && length == base_length && (short_mixed || (short_input && !c.is_csw))) {
        // On initials, let the LM break near-ties while keeping a clear
        // dictionary preference. Two T9 syllables have many valid readings.
        if (short_mixed)
          c.score -= std::log(2.f);
        else if (first.syllable_ids.empty() || lattice_.is_jianpin_abbrev)
          c.score -= initial_margin(word_gap);
        else
          c.score -= config_.mode == InputMode::kT9NineKey && length <= 2 ? std::log(4.f) : kShortMargin;
      }
      continue;
    }
    // Correct the short-sequence bias in v9's log likelihood up to the original
    // reading length. Extra syllables on ambiguous keys must earn their place.
    const float prior = i < originals ? c.score - best : kUnrankedPrior;
    auto it = spelling_for(c);
    // When both the primary list and the language model favour a competing
    // reading, a duplicate fuzzy hit is not independent spelling evidence.
    if (i < originals && config_.mode == InputMode::kPinyin26 &&
        it != matches.end() && size_t(it - matches.begin()) >= ordinary) {
      for (size_t j = 0; j < i; ++j) {
        if (scores[j] > scores[i] &&
            han_length(batch[j].canonical_text) == han_length(c.canonical_text)) {
          it = matches.cend();
          break;
        }
      }
    }
    // Falling outside the grammar shortlist does not imply a typo.
    // Preserve the rank penalty, but check the actual keys for a sentence.
    const bool verified = (!i && (exact_lead || direct_word)) ||
                          (sentence && i < originals && it == matches.end() &&
                           MatchesFullSpelling(raw_input_, c, config_.mode));
    // Recovering a fuzzy reading is useful evidence for recall, but it
    // should not earn the bonus reserved for a literal spelling.
    const bool fuzzy_hit = it != matches.end() && size_t(it - matches.begin()) >= ordinary;
    const float spelling = (initials || c.is_phonetic_repair || fuzzy_hit) ? 0.f
                           : verified ? kSpellingEvidence
                           : it == matches.end() ? -1.8f
                                                 : kSpellingEvidence - kSpellingEvidence * it->edit;
    const auto spelling_rank =
        c.is_phonetic_repair || (!i && direct_word) ? 0 : it - matches.begin();
    auto length = han_length(c.canonical_text);
    if (ambiguous_length) length = std::min(length, base_length);
    float stability = 0;
    if (i && no_context) {
      if (lead == matches.end() && !first.is_typo_repaired && short_input) stability = .5f;
      if (whole_term && !c.is_exact_word && !c.is_user_word && !c.is_csw && !c.is_english &&
          c.syllable_ids == first.syllable_ids) {
        stability = std::max(stability, kShortMargin);
      }
      // If both paths end in a dictionary phrase with the same reading,
      // use its frequency. Extending this prior to free combinations of
      // individual characters would erase useful sentence context.
      if (it != matches.end() && lead < it && it->ids == lead->ids && it->edit == lead->edit &&
          lead->tail_offset == it->tail_offset &&
          lead->text.compare(0, lead->tail_offset, it->text, 0, it->tail_offset) == 0 &&
          han_length(std::string_view(lead->text).substr(lead->tail_offset)) >= 3) {
        stability = std::clamp(4.f * (lead->lexical_logp - it->lexical_logp), 0.f, 3.6f);
      }
    }
    c.score = scores[i] + 4.f * float(length) + kPriorWeight * prior + spelling - stability -
              std::log1p(float(spelling_rank));
    // Leave the model order intact if even one stronger reading is a
    // real competing word, a correction, or a close lexical alternative.
    if (i && keep_term && c.score > first.score) {
      keep_term = !c.is_exact_word && !c.is_user_word && it != matches.end() &&
                  it->tail_offset && !it->edit &&
                  lead->lexical_logp > it->lexical_logp + kSpellingEvidence &&
                  c.score - first.score <
                      std::min(kSpellingEvidence, kPriorWeight * (lead->logp - it->logp));
    }
    if (i && keep_reading && c.score > first.score) {
      keep_reading = c.is_typo_repaired && it != matches.end() && it->edit &&
                     it->ids.size() == lead->ids.size() &&
                     c.score - first.score <
                         std::min(kShortMargin, kPriorWeight * (lead->score() - it->score()));
    }
  }
  if (keep_term || keep_reading) protected_text = first.text;
  // A path seen only in the grammar beam has no measured first-pass
  // score. If that fixed prior alone overrules a clear neural preference
  // between two complete homophones, keep the evidence from the actual
  // spelling and grammar ranks. Only compare choices already in the top five.
  if (sentence && protected_text.empty() && batch.size() > originals) {
    const auto by_score = [](const auto& x, const auto& y) { return x.score < y.score; };
    const auto split = batch.begin() + originals;
    const auto winner = std::max_element(batch.begin(), split, by_score);
    const auto extra = std::max_element(split, batch.end(), by_score);
    constexpr float kPenalty = -kPriorWeight * kUnrankedPrior;
    if (winner->score >= extra->score && winner->score < extra->score + kPenalty &&
        scores[extra - batch.begin()] - scores[winner - batch.begin()] > kPenalty &&
        !winner->is_exact_word && !extra->is_exact_word &&
        winner->syllable_ids == extra->syllable_ids &&
        MatchesFullSpelling(raw_input_, *winner, config_.mode) &&
        MatchesFullSpelling(raw_input_, *extra, config_.mode) &&
        std::count_if(batch.begin(), split, [&](const auto& c) {
          return c.score >= extra->score;
        }) < 5) {
      extra->score += kPenalty;
    }
  }
  // A second segmentation is useful when the model actually prefers
  // it. A weaker guess should not displace the original alternatives.
  const bool weaker_split =
      exact_letters && matches.size() > kSpellingChoices && batch.size() > originals &&
      batch.back().canonical_text == matches.back().text &&
      scores.back() < *std::max_element(scores.begin(), scores.end());
  // Frequency already influences both the dictionary and model scores.
  // Let clear left context favor a complete homophone already on the first
  // page, without moving learned words or replacing the typed reading.
  if (!expanded && !context.empty() && protected_text.empty() && !initials &&
      !lattice_.is_jianpin_abbrev && !config_.privacy_guard && !config_.fuzzy_flags &&
      config_.lm_weight > 0 && locks_.empty() && confirmed_.empty() && slots.front() == 0 &&
      cursor_pos_ == raw_input_.size() && !IsJyutpingMode(config_.mode) &&
      std::none_of(batch.begin(), batch.end(), [](const auto& c) { return c.is_user_word; })) {
    const auto best_context = std::max_element(scores.begin(), scores.end());
    const auto& word = batch[best_context - scores.begin()];
    const auto& head = *std::max_element(
        batch.begin(), batch.end(), [](const auto& a, const auto& b) { return a.score < b.score; });
    if (&head != &word && head.is_exact_word && word.is_exact_word &&
        !word.syllable_ids.empty() && word.syllable_ids == head.syllable_ids &&
        MatchesFullSpelling(raw_input_, head, config_.mode) &&
        MatchesFullSpelling(raw_input_, word, config_.mode) &&
        std::count_if(scores.begin(), scores.end(), [&](float score) {
          return *best_context <= score + kSpellingEvidence;
        }) == 1) {
      const auto ahead = std::count_if(batch.begin(), batch.end(), [&](const auto& c) {
        return &c != &word && c.score >= word.score;
      });
      if (ahead < 5 && slots[ahead] < 5) protected_text = word.text;
    }
  }
  std::stable_sort(batch.begin(), batch.end(),
                   [](const auto& a, const auto& b) { return a.score > b.score; });
  // Keep a repeated double-pinyin syllable eligible for deduplication.
  // Dropping a distinct, fully typed syllable takes two independent edits.
  // For a closer repair, prefer the literal grammar winner only when its
  // lead covers the edit penalty and the reranking gain does not. A
  // digit string may represent several equally valid syllable counts.
  if (sentence && protected_text.empty() && batch.size() >= 2 &&
      batch[0].is_typo_repaired && !batch[1].is_typo_repaired) {
    const auto repair = spelling_for(batch[0]);
    if (repair != matches.end() && repair->edit &&
        MatchesFullSpelling(raw_input_, batch[1], config_.mode)) {
      const auto& ids = batch[1].syllable_ids;
      const bool drops_pair = paired && repair->edit >= 2.f &&
                              batch[0].syllable_ids.size() + 1 == ids.size();
      const float cost = kSpellingEvidence * repair->edit;
      const auto& literal = matches.front();
      const bool prefer_literal =
          drops_pair ? std::adjacent_find(ids.begin(), ids.end()) == ids.end()
                     : (!ambiguous_length || ids.size() == batch[0].syllable_ids.size()) &&
                           !literal.edit && literal.text == batch[1].canonical_text &&
                           literal.score() - repair->score() >= cost &&
                           batch[0].score - batch[1].score < cost;
      if (prefer_literal) std::swap(batch[0], batch[1]);
    }
  }
  // At the start of a field, let repeated choices break a tie between exact homophones.
  if (!expanded && no_context && !config_.privacy_guard && config_.lm_weight > 0 &&
      config_.mode != InputMode::kT9NineKey && locks_.empty() && originals > 1 &&
      slots[0] == 0 && slots[1] == 1) {
    auto& winner = batch[0];
    auto& alt = batch[1];
    if (alt.is_user_word && alt.is_exact_word && winner.is_exact_word &&
        primary_candidates_.front().text == alt.text &&
        alt.syllable_ids.size() > 1 && alt.syllable_ids == winner.syllable_ids) {
      std::vector<LexiconEntry> words;
      lexicon_->LookupUserWords(config_.mode, alt.syllable_ids.data(), alt.syllable_ids.size(),
                                4, words);
      uint32_t chosen = 0, other = 1;
      for (const auto& word : words) {
        if (word.text == alt.canonical_text) chosen = word.commit_count;
        else other = std::max(other, word.commit_count);
      }
      // A single selection can be accidental. Cap the odds even for long histories.
      if (chosen >= 3 && chosen / 2 >= other) {
        alt.score += std::log(std::min(8.f, static_cast<float>(chosen) / other));
        if (alt.score > winner.score) std::swap(alt, winner);
      }
    } else if (config_.mode == InputMode::kPinyin26 && config_.enable_abbrev &&
               cursor_pos_ == raw_input_.size() && confirmed_.empty() && raw_input_.size() >= 3 &&
               !winner.is_user_word && !alt.is_user_word && !winner.is_csw && !alt.is_csw &&
               !winner.is_english && !alt.is_english && !winner.is_typo_repaired && !alt.is_typo_repaired) {
      // Resolve only the first pair, keeping both readings directly accessible.
      if (lattice_.is_jianpin_abbrev && winner.syllable_ids.size() == raw_input_.size() &&
          alt.syllable_ids.size() == raw_input_.size() && winner.score - alt.score < std::log(4.f) &&
          StartsWithParticle(winner) && !StartsWithParticle(alt)) {
        std::swap(winner, alt);
      } else if (short_input && !lattice_.is_jianpin_abbrev &&
                 winner.score - alt.score < .5f * kShortMargin &&
                 EndsInInitialPair(raw_input_, primary_candidates_.front().syllable_ids)) {
        // The prefix is fully typed. Split the difference between the
        // full-spelling margin and the prior used for a run of initials.
        const auto adjustment = [&](const ImeCandidate& c) {
          if (c.syllable_ids.size() != primary_candidates_.front().syllable_ids.size() ||
              !EndsInInitialPair(raw_input_, c.syllable_ids)) return 0.f;
          for (size_t i = 1; i < originals; ++i) {
            const auto& original = primary_candidates_[slots[i]];
            if (original.text == c.text)
              return .5f * (kShortMargin - initial_margin(best - original.score));
          }
          return 0.f;
        };
        if (alt.score + adjustment(alt) > winner.score + adjustment(winner))
          std::swap(winner, alt);
      }
    }
  }
  // Initials can spell a whole word that costs the model several tokens.
  // Keep the first four choices. Restore a frequent whole term only if
  // it wins both the initials and its full pronunciation. A tie for the
  // initials is not evidence to displace the model's fifth choice.
  constexpr size_t kShortcutRank = 5;
  if (!expanded && no_context && !config_.privacy_guard && config_.lm_weight > 0 &&
      config_.mode == InputMode::kPinyin26 && lattice_.is_jianpin_abbrev &&
      raw_input_.size() >= 3 && cursor_pos_ == raw_input_.size() &&
      locks_.empty() && confirmed_.empty() && slots.size() > kShortcutRank &&
      slots[kShortcutRank - 1] == kShortcutRank - 1 &&
      std::all_of(raw_input_.begin(), raw_input_.end(),
                  [](char c) { return c >= 'a' && c <= 'z'; })) {
    const auto& initial = primary_candidates_.front();
    if (!initial.is_typo_repaired && initial.score > primary_candidates_[1].score &&
        initial.syllable_ids.size() == raw_input_.size() &&
        std::none_of(batch.begin(), batch.begin() + kShortcutRank,
                     [&](const auto& c) { return c.text == initial.text; }) &&
        std::none_of(batch.begin(), batch.end(),
                     [](const auto& c) { return c.is_user_word || c.is_english || c.is_csw; })) {
      std::vector<LexiconEntry> words;
      lexicon_->LookupWords(config_.mode, initial.syllable_ids.data(), initial.syllable_ids.size(),
                            1, words);
      if (!words.empty() && words.front().text == initial.canonical_text &&
          words.front().log_prob >= kMinPhoneticLogProb) {
        protected_text = initial.text;
        priority = kShortcutRank - 1;
      }
    }
  }
  if (!protected_text.empty()) {
    auto pos = std::find_if(batch.begin(), batch.end(),
                            [&](const auto& c) { return c.text == protected_text; });
    // Frequent lowercase English words can accidentally match the middle of
    // a digit run. Keep a real brand or acronym even if it costs more tokens.
    const bool named = std::any_of(protected_text.begin(), protected_text.end(),
                                   [](char c) { return c >= 'A' && c <= 'Z'; });
    // A whole dictionary reading can be absent from the spelling index.
    // A correction alone need not displace a clearly preferred exact term.
    if (priority == 1 && sentence && !ambiguous_length && batch.front().is_typo_repaired &&
        pos != batch.end() && pos->is_exact_word && pos->syllable_ids.size() > kMaxInnerSyllables &&
        MatchesFullSpelling(raw_input_, *pos, config_.mode)) priority = 0;
    if (pos != batch.end() && pos > batch.begin() + priority) {
      constexpr float kMixedMargin = 6.f;
      // A folded name can also be one mistyped syllable. Keep the name
      // second only if both searches agree, the Chinese prefix is intact,
      // and the repair covers its original lead plus the Latin token cost.
      const auto& repair = batch.front();
      if (mixed_digits && !priority && named && context.empty() &&
          matches.front().edit == 1.f && matches.front().text == repair.canonical_text &&
          repair.score > batch[1].score + kSpellingEvidence) {
        const auto& text = pos->canonical_text;
        const auto latin = [](char c) { return LetterToT9Digit(c) != 0; };
        const auto start = std::find_if(text.begin(), text.end(), latin);
        const size_t prefix = start - text.begin();
        if (repair.canonical_text.compare(0, prefix, text, 0, prefix) == 0 &&
            repair.score > pos->score + mixed_lead + kMixedMargin * std::count_if(start, text.end(), latin))
          priority = 1;
      }
      if (!mixed_digits || named || pos->score + kMixedMargin > batch[priority].score) {
        std::rotate(batch.begin() + priority, pos, pos + 1);
      } else {
        // A rejected lowercase collision should not hide the original name.
        // Leave the leading Chinese interpretation in place.
        const auto& initial = primary_candidates_[slots.front()];
        if (!initial.is_typo_repaired && IsT9NameVariant(initial.canonical_text, pos->canonical_text)) {
          auto name = std::find_if(batch.begin() + 1, batch.end(),
                                   [&](const auto& c) { return c.text == initial.text; });
          if (name != batch.end()) std::rotate(batch.begin() + 1, name, name + 1);
        }
      }
    }
  }
  if (weaker_split) {
    const auto end = batch.begin() + originals;
    auto extra = std::find_if(batch.begin() + 1, end, [&](const auto& c) {
      return c.canonical_text == matches.back().text;
    });
    if (extra != end) std::rotate(extra, extra + 1, end);
  }
  if ((config_.mode == InputMode::kT9NineKey || exact_letters) &&
      expanded && !mixed_digits && !preferred &&
      !config_.privacy_guard && !config_.fuzzy_flags && config_.lm_weight > 0 &&
      confirmed_.empty() && locks_.empty() && context.empty() && protected_text.empty() &&
      !slots.empty() && slots.front() == 0 && !batch.empty() &&
      std::none_of(batch.begin(), batch.end(), [](const auto& c) { return c.is_user_word; })) {
    RevisitSentence(batch, slots, {generation_, expected_generation});
    if (CurrentGeneration() != expected_generation) return false;
  }

  PreferOpeningInitial(raw_input_, lattice_.opening_initial, batch);

  // Prefixes and special triggers stay in their original slots. No visible
  // state changes until both passes have finished for the same generation.
  std::sort(slots.begin(), slots.end());
  if (slots.empty()) {
    primary_candidates_.insert(primary_candidates_.begin(), std::make_move_iterator(batch.begin()),
                               std::make_move_iterator(batch.end()));
  } else if ((config_.mode == InputMode::kT9NineKey || paired || initials) && expanded &&
             !mixed_digits) {
    // Fill full-input slots in score order. Partial readings stay in their own
    // positions, so users can still confirm one character at a time.
    size_t ranked = 0, matched = 0;
    batch.reserve(primary_candidates_.size() + batch.size() - slots.size());
    for (size_t i = slots.front(); i < primary_candidates_.size(); ++i) {
      auto& c = primary_candidates_[i];
      if (matched < slots.size() && slots[matched] == i) {
        ++matched;
      } else {
        if (c.is_special || c.is_english || c.is_csw || c.span_start != 0 ||
            c.span_end != raw_input_.size()) continue;
        batch.push_back(std::move(c));
      }
      c = std::move(batch[ranked++]);
    }
    primary_candidates_.insert(primary_candidates_.end(),
                               std::make_move_iterator(batch.begin() + ranked),
                               std::make_move_iterator(batch.end()));
  } else {
    for (size_t i = 0; i < slots.size(); ++i) primary_candidates_[slots[i]] = std::move(batch[i]);
    // Keep code-switched alternatives next to the protected bilingual candidate.
    auto at = primary_candidates_.end();
    if (mixed_digits) at = primary_candidates_.begin() + slots.back() + 1;
    primary_candidates_.insert(at, std::make_move_iterator(batch.begin() + slots.size()),
                               std::make_move_iterator(batch.end()));
  }
  return finish();
}

void ImeEngine::EnsureHomophonesLoaded(size_t target_count) {
  if (!lexicon_ || target_count <= primary_candidates_.size()) return;
  std::unordered_set<std::string> seen;
  seen.reserve(primary_candidates_.size() + paged_homophones_.size() + 32);
  for (const auto& c : primary_candidates_) seen.insert(c.text);
  for (const auto& c : paged_homophones_) seen.insert(c.text);

  std::vector<LexiconEntry> page;
  constexpr size_t kChunkSize = 32;

  // The fast pass may already have fetched individual characters. Wait
  // for the final order before adding whole words to avoid offering a
  // homophone twice when the model brings one onto the first page.
  // Keep single-syllable pages for readings like xia instead of xi a.
  if (!phrase_page_loaded_ && (!scorer_ || lm_rescored_) && !IsJyutpingMode(config_.mode) &&
      !primary_candidates_.empty() && primary_candidates_.front().syllable_ids.size() != 1) {
    phrase_page_loaded_ = true;
    std::vector<const ImeCandidate*> readings;
    std::vector<ImeCandidate> extra;
    for (const auto& word : primary_candidates_) {
      const auto& ids = word.syllable_ids;
      if (!word.is_exact_word || word.is_user_word || ids.size() < 2 || ids.size() > 3 ||
          std::any_of(readings.begin(), readings.end(),
                      [&](const auto* prior) { return prior->syllable_ids == ids; })) continue;
      readings.push_back(&word);
      lexicon_->LookupWords(config_.mode, ids.data(), ids.size(), kShortPhraseScanLimit, page);
      for (const auto& entry : page) {
        auto text = lexicon_->ConvertScript(entry.text);
        if (!seen.insert(text).second) continue;
        auto& offer = extra.emplace_back(word);
        offer.text = std::move(text);
        offer.canonical_text = entry.text;
        offer.score = entry.log_prob;
      }
    }
    std::stable_sort(extra.begin(), extra.end(),
                     [](const auto& a, const auto& b) { return a.score > b.score; });
    if (extra.size() > kChunkSize) extra.resize(kChunkSize);
    primary_candidates_.insert(primary_candidates_.end(), std::make_move_iterator(extra.begin()),
                               std::make_move_iterator(extra.end()));
  }

  while (primary_candidates_.size() + paged_homophones_.size() < target_count) {
    bool any_progress = false;
    for (auto it = homophone_sources_.begin(); it != homophone_sources_.end(); ++it) {
      auto& src = *it;
      if (src.exhausted) continue;
      bool has_more = false;
      lexicon_->LookupSingleChars(config_.mode, src.syllable_id, src.next_offset, kChunkSize,
                                  page, has_more);
      if (page.empty()) {
        src.exhausted = true;
        continue;
      }
      src.next_offset += page.size();
      src.exhausted = !has_more;
      any_progress = true;
      for (const auto& entry : page) {
        std::string disp = lexicon_->ConvertScript(entry.text);
        if (!seen.insert(disp).second) continue;
        ImeCandidate hc;
        hc.text = std::move(disp);
        hc.canonical_text = entry.text;
        hc.syllable_ids = {src.syllable_id};
        hc.span_start = src.span_start;
        hc.span_end = src.span_end;
        hc.score = entry.log_prob - 20.0f;
        paged_homophones_.push_back(std::move(hc));
      }
      if (primary_candidates_.size() + paged_homophones_.size() >= target_count) {
        // Resume with the next reading, as a single larger request would.
        std::rotate(homophone_sources_.begin(), it + 1, homophone_sources_.end());
        return;
      }
    }
    if (!any_progress) break;
  }
}

// A folded acronym can share every key with frequent Chinese text.
// Keep the dictionary's spelling selectable without feeding it to the beam.
void ImeEngine::OfferT9Names() {
  const size_t n = raw_input_.size();
  if (lexicon_ && config_.enable_csw && (config_.allowed_packs & kPackEn) &&
      !config_.privacy_guard && !IsJyutpingMode(config_.mode) && locks_.empty() && cursor_pos_ == n)
    OfferAcronym(*lexicon_, config_.mode, raw_input_, primary_candidates_);
  if (config_.mode != InputMode::kT9NineKey || !(config_.allowed_packs & kPackEn) ||
      !config_.enable_csw || config_.privacy_guard || !confirmed_.empty() || !locks_.empty() ||
      n < 3 || n > kMaxEnglishSpanLen || cursor_pos_ != n || primary_candidates_.empty()) return;
  // A mixed-case name may share all its keys with several Chinese syllables.
  // Keep the leading four choices and every partial or learned word in place.
  auto& menu = primary_candidates_;
  const auto& top = menu.front();
  if (n >= 5 && menu.size() > 5 && !top.is_csw && !top.is_english &&
      !top.is_special && !top.is_user_word && !top.is_exact_word &&
      !config_.fuzzy_flags && scorer_ && config_.lm_weight > 0) {
    for (size_t i = 0; i < menu.size(); ++i) {
      const auto& c = menu[i];
      if (!c.is_csw || c.span_start || c.span_end != n || c.is_typo_repaired ||
          c.is_user_word || c.is_special || c.syllable_ids.empty()) continue;
      const std::string_view text = c.canonical_text;
      size_t offset = text.size();
      while (offset && LetterToT9Digit(text[offset - 1])) --offset;
      const auto word = text.substr(offset);
      if (!offset || word.size() < 3 || word.size() >= n || !HasAsciiUpper(word.substr(1)) ||
          std::none_of(word.begin(), word.end(), [](char ch) { return ch >= 'a' && ch <= 'z'; }) ||
          !top.canonical_text.starts_with(text.substr(0, offset)) ||
          !MatchesT9Keys(std::string_view(raw_input_).substr(0, n - word.size()),
                         c.syllable_ids) ||
          !raw_input_.ends_with(LettersToT9Digits(word))) continue;
      size_t next = i;
      for (size_t j = i; j > 4; --j) {
        auto& other = menu[j - 1];
        if (other.span_start || other.span_end != n || other.is_special ||
            other.is_user_word || other.is_exact_word || other.is_csw || other.is_english) continue;
        std::swap(other, menu[next]);
        next = j - 1;
      }
      break;
    }
  }

  std::vector<EnglishEntry> words;
  lexicon_->LookupEnglish(raw_input_, true, true, 2, words);
  std::vector<ImeCandidate> names;
  for (const auto& word : words) {
    if (!HasAsciiUpper(word.text) ||
        std::any_of(primary_candidates_.begin(), primary_candidates_.end(),
                    [&](const auto& c) { return c.text == word.text; })) continue;
    auto& term = names.emplace_back();
    term.canonical_text = term.display_syllables = term.text = word.text;
    term.is_english = true;
    term.span_end = static_cast<uint16_t>(n);
    term.score = word.log_prob;
  }
  if (names.empty()) return;
  // Leave early choices and existing typo repairs in place.
  size_t at = 9;
  for (size_t i = at; i < primary_candidates_.size(); ++i)
    if (primary_candidates_[i].is_typo_repaired) at = i + 1;
  InsertSpellingAlternatives(primary_candidates_, names, n, at, true);
}

void ImeEngine::RefreshPreeditAndRail() {
  // Ranking reorders the rows of the same keys.
  const std::string shown = lm_rescored_ ? preedit_ : std::string();
  preedit_.clear();
  for (const auto& sp : confirmed_) preedit_.append(sp.text);

  uint16_t top1_frontier_syl = kInvalidSyllableId;
  const size_t frontier = LockFrontier();
  size_t shown_end = 0;
  if (!raw_input_.empty()) {
    if (config_.mode == InputMode::kT9NineKey && lexicon_) {
      if (!preedit_.empty()) preedit_.push_back(' ');
      // The first row may be English, a partial candidate, or a typo repair.
      // Show a reading for the actual keys, never a corrected digit sequence.
      auto digits = raw_input_;
      digits.erase(std::remove(digits.begin(), digits.end(), '\''), digits.end());
      const auto display = std::find_if(primary_candidates_.begin(), primary_candidates_.end(),
                                        [&](const ImeCandidate& c) {
        return c.span_start == 0 && c.span_end == raw_input_.size() &&
               !c.display_syllables.empty() &&
               LettersToT9Digits(c.display_syllables) == digits;
      });
      if (display != primary_candidates_.end()) {
        preedit_.append(display->display_syllables);
        top1_frontier_syl = display->frontier_syllable_id;
        if (config_.fuzzy_flags && !display->is_csw && digits.size() == raw_input_.size()) {
          std::string_view rest(display->display_syllables);
          size_t start = 0;
          for (auto id : display->syllable_ids) {
            const size_t length = rest.substr(0, rest.find(' ')).size();
            if (start == frontier) {
              top1_frontier_syl = id;
              shown_end = start + length;
              break;
            }
            if (length == rest.size()) break;
            start += length;
            rest.remove_prefix(length + 1);
          }
        }
      } else {
        preedit_.append(T9Reading(lattice_, raw_input_, config_.fuzzy_flags));
      }
    } else if (!primary_candidates_.empty()) {
      const auto& top = primary_candidates_[0];
      top1_frontier_syl = top.frontier_syllable_id;
      const bool covers_full_raw = (top.span_start == 0 && top.span_end == raw_input_.size());
      // A repaired or completed row from the spelling index does not split the
      // typed keys. Keep the syllables shown before ranking.
      if (!shown.empty() && covers_full_raw && top.is_typo_repaired &&
          top.display_syllables.empty() && config_.mode == InputMode::kPinyin26) {
        preedit_ = shown;
      } else if (covers_full_raw && !top.display_syllables.empty() && !top.is_english) {
        if (!preedit_.empty()) preedit_.push_back(' ');
        preedit_.append(top.display_syllables);
      } else if (covers_full_raw && !top.syllable_ids.empty() && !top.is_csw && !top.is_english &&
                 config_.mode == InputMode::kDoublePinyin) {
        if (!preedit_.empty()) preedit_.push_back(' ');
        preedit_.append(FormatSyllablesPreedit(config_.mode, top.syllable_ids));
      } else if (!config_.enable_typo && config_.mode == InputMode::kPinyin26 &&
                 top.span_end < raw_input_.size() && !top.syllable_ids.empty() &&
                 MatchesSpelledKeys(std::string_view(raw_input_).substr(0, top.span_end),
                                    top.syllable_ids, config_.mode)) {
        if (!preedit_.empty()) preedit_.push_back(' ');
        preedit_.append(FormatSyllablesPreedit(config_.mode, top.syllable_ids));
        preedit_.push_back(' ');
        preedit_.append(raw_input_, top.span_end);
      } else {
        if (!preedit_.empty()) preedit_.push_back(' ');
        preedit_.append(raw_input_);
      }
    } else {
      if (!preedit_.empty()) preedit_.push_back(' ');
      preedit_.append(raw_input_);
    }
  }

  rail_options_ = ComputeRailOptions(lattice_, frontier, 24, top1_frontier_syl, shown_end);
}

void ImeEngine::EnsureDecodedFast() {
  if (!dirty_) return;
  lm_rescored_ = false;
  decoded_generation_ = CurrentGeneration();
  if (!DecodeViterbiAndCsw()) {
    dirty_ = true;
    return;
  }
  dirty_ = false;
  if (!scorer_) OfferT9Names();
  RefreshPreeditAndRail();
}

ImeSnapshot ImeEngine::BuildSnapshotLocked(size_t offset, size_t limit) {
  const size_t want_total = offset + limit + 1;  // +1 to determine has_more accurately.
  EnsureHomophonesLoaded(want_total);

  ImeSnapshot snap;
  snap.generation = decoded_generation_;
  snap.lm_rescored = lm_rescored_;
  snap.preedit = preedit_;
  for (const auto& sp : confirmed_) snap.committed_prefix.append(sp.text);
  snap.raw_input = raw_input_;
  snap.cursor_pos = cursor_pos_;
  snap.allowed_packs = config_.allowed_packs;
  snap.rail_locked = locks_;
  snap.rail_options = rail_options_;
  snap.commit_text = last_commit_text_;

  const size_t total = primary_candidates_.size() + paged_homophones_.size();
  snap.total_loaded = total;
  if (offset < total) {
    const size_t end = std::min(total, offset + limit);
    snap.candidates.reserve(end - offset);
    for (size_t i = offset; i < end; ++i) {
      if (i < primary_candidates_.size()) {
        snap.candidates.push_back(primary_candidates_[i]);
      } else {
        snap.candidates.push_back(paged_homophones_[i - primary_candidates_.size()]);
      }
    }
  }

  bool more_sources = false;
  for (const auto& src : homophone_sources_) {
    if (!src.exhausted) {
      more_sources = true;
      break;
    }
  }
  snap.has_more = (offset + snap.candidates.size() < total) || more_sources;
  return snap;
}

ImeSnapshot ImeEngine::GetSnapshotFast(size_t offset, size_t limit) {
  EnsureDecodedFast();
  return BuildSnapshotLocked(offset, limit);
}

bool ImeEngine::RescoreIfCurrent(uint64_t expected_generation) {
  if (CurrentGeneration() != expected_generation) return false;
  EnsureDecodedFast();
  if (decoded_generation_ != expected_generation ||
      CurrentGeneration() != expected_generation) {
    return false;
  }
  if (lm_rescored_) return true;
  if (!ApplyNeuralRescoring(expected_generation)) return false;
  RefreshPreeditAndRail();
  return true;
}

ImeSnapshot ImeEngine::GetSnapshot(size_t offset, size_t limit) {
  EnsureDecodedFast();
  if (!lm_rescored_) {
    if (ApplyNeuralRescoring(decoded_generation_)) {
      RefreshPreeditAndRail();
    }
  }
  return BuildSnapshotLocked(offset, limit);
}

bool ImeEngine::SelectCandidate(size_t candidate_index, std::string* out_committed) {
  EnsureDecodedFast();
  EnsureHomophonesLoaded(candidate_index + 1);
  const size_t total = primary_candidates_.size() + paged_homophones_.size();
  if (candidate_index >= total) return false;

  const ImeCandidate& cand =
      (candidate_index < primary_candidates_.size())
          ? primary_candidates_[candidate_index]
          : paged_homophones_[candidate_index - primary_candidates_.size()];

  const size_t span_end = std::min<size_t>(cand.span_end, raw_input_.size());

  // Full composition commit vs partial span confirmation.
  size_t rem_start = span_end;
  while (rem_start < raw_input_.size() && raw_input_[rem_start] == '\'') ++rem_start;

  if (rem_start >= raw_input_.size()) {
    std::string final_text;
    std::string canonical_commit;
    std::vector<uint16_t> full_syls;
    bool all_cjk = true;

    for (const auto& sp : confirmed_) {
      final_text.append(sp.text);
      canonical_commit.append(sp.canonical_text);
      if (sp.is_english || sp.canonical_syllables.empty()) all_cjk = false;
      full_syls.insert(full_syls.end(), sp.canonical_syllables.begin(),
                       sp.canonical_syllables.end());
    }
    final_text.append(cand.text);
    canonical_commit.append(cand.canonical_text);
    if (cand.is_english || cand.is_csw || cand.syllable_ids.empty()) all_cjk = false;
    full_syls.insert(full_syls.end(), cand.syllable_ids.begin(), cand.syllable_ids.end());

    // Record user learning with canonical syllable provenance (strictly NO-OP if privacy_guard).
    if (lexicon_ && all_cjk && !full_syls.empty()) {
      lexicon_->RecordCommit(config_.mode, canonical_commit, full_syls, config_.privacy_guard);
    }

    if (!config_.privacy_guard) {
      context_left_.append(canonical_commit);
      TrimContext(kMaxContextBytes);
    }

    raw_input_.clear();
    cursor_pos_ = 0;
    touch_trace_.clear();
    confirmed_.clear();
    locks_.clear();
    last_commit_text_ = final_text;
    InvalidateDecode();
    if (out_committed) *out_committed = final_text;
    return true;
  }

  // Partial confirm: push span onto confirmed_, keep remaining raw keys editable.
  ConfirmedSpan sp;
  // Unconfirming a prefix must restore its spelling boundary (xi'an vs xian).
  sp.raw_keys = raw_input_.substr(0, rem_start);
  sp.text = cand.text;
  sp.canonical_text = cand.canonical_text;
  sp.canonical_syllables = cand.syllable_ids;
  sp.is_english = cand.is_english;
  confirmed_.push_back(std::move(sp));

  raw_input_.erase(0, rem_start);
  cursor_pos_ = raw_input_.size();
  // A partial choice consumes only its own readings. Rebase later locks
  // past both the selected keys and any following syllable separators.
  const auto remaining = std::find_if(locks_.begin(), locks_.end(),
                                      [rem_start](const PrefixLock& lock) {
                                        return lock.start >= rem_start;
                                      });
  locks_.erase(locks_.begin(), remaining);
  for (auto& lock : locks_) {
    lock.start -= rem_start;
    lock.end -= rem_start;
  }
  // The remaining keys still carry the user's original touch positions.
  touch_trace_.erase(
      std::remove_if(touch_trace_.begin(), touch_trace_.end(),
                     [rem_start](const TouchOffset& t) { return t.pos < rem_start; }),
      touch_trace_.end());
  for (auto& t : touch_trace_) t.pos -= rem_start;
  last_commit_text_.clear();
  InvalidateDecode();
  if (out_committed) out_committed->clear();
  return true;
}

bool ImeEngine::DeleteCandidate(size_t candidate_index) {
  EnsureDecodedFast();
  EnsureHomophonesLoaded(candidate_index + 1);
  const size_t total = primary_candidates_.size() + paged_homophones_.size();
  if (candidate_index >= total || !lexicon_) return false;

  const ImeCandidate& cand =
      (candidate_index < primary_candidates_.size())
          ? primary_candidates_[candidate_index]
          : paged_homophones_[candidate_index - primary_candidates_.size()];
  // A composed phrase can outrank its learned copy, or contain just one
  // learned word. Only the lexicon knows if the entire selection was learned.
  if (config_.privacy_guard || cand.is_special || cand.is_english || cand.is_csw ||
      cand.canonical_text.empty() || cand.syllable_ids.empty()) {
    return false;
  }
  const bool ok = lexicon_->ForgetUserWord(config_.mode, cand.canonical_text, cand.syllable_ids);
  if (ok) InvalidateDecode();
  return ok;
}

std::vector<std::string> ImeEngine::PredictNextWords(size_t max_results) const {
  std::vector<std::string> out;
  if (config_.privacy_guard || !scorer_ || context_left_.empty() || max_results == 0) {
    return out;
  }
  std::vector<std::pair<std::string, float>> raw;
  const ImeGeneration generation{generation_, CurrentGeneration()};
  scorer_->PredictNext(context_left_, config_.allowed_packs, max_results, raw, generation);
  if (generation.stale()) return {};
  out.reserve(raw.size());
  for (const auto& kv : raw) {
    out.push_back(lexicon_ ? lexicon_->ConvertScript(kv.first) : kv.first);
  }
  return out;
}

}  // namespace songyan::ime
