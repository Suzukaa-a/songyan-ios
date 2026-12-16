// Original Songyan implementation; GPL-3.0-only (see repository LICENSE).
// Unified 3-stage native Songyan IME engine implementation.
#include "songyan_ime_engine.h"

#include <algorithm>
#include <cmath>
#include <limits>
#include <unordered_set>

namespace songyan::ime {

namespace {

constexpr size_t kBeamWidth = 16;
constexpr size_t kMaxPhraseSyllables = 6;
constexpr size_t kMaxChainsPerPos = 512;
constexpr size_t kMaxEnglishSpanLen = 18;
constexpr size_t kRescoreTopK = 12;

constexpr float kMultiSylCohesion = 1.25f;
constexpr float kUserWordBoost = 1.65f;
constexpr float kFoldedEnMinWeight2 = -9.5f;
constexpr float kFoldedEnMinWeight3Plus = -12.3f;
constexpr float kCswBridgeBonus = 0.35f;
constexpr float kCswShortPenalty = -2.50f;

struct BeamNode {
  std::string canonical_text;
  std::string display_text;
  std::vector<uint16_t> syllable_ids;
  std::string last_word;
  float score = -1e9f;
  bool has_cjk = false;
  bool has_english = false;
  bool has_user_word = false;
  bool has_typo = false;
  uint16_t word_count = 0;
};

struct SylChain {
  uint16_t end = 0;
  uint8_t len = 0;
  std::array<uint16_t, kMaxPhraseSyllables> ids{};
  float penalty = 0.0f;
  bool has_typo = false;
};

std::string FormatSyllablesPreedit(InputMode mode, const std::vector<uint16_t>& ids) {
  std::string out;
  for (size_t i = 0; i < ids.size(); ++i) {
    if (i > 0) out.push_back(' ');
    out.append(SyllableSpelling(mode, ids[i]));
  }
  return out;
}

bool IsAllAsciiAlpha(std::string_view s) {
  if (s.empty()) return false;
  for (char c : s) {
    if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'))) return false;
  }
  return true;
}

}  // namespace

ImeEngine::ImeEngine(std::shared_ptr<IImeLexicon> lexicon,
                     std::shared_ptr<IImeScorer> scorer)
    : lexicon_(std::move(lexicon)), scorer_(std::move(scorer)) {}

void ImeEngine::SetConfig(const ImeConfig& config) {
  config_ = config;
  locks_.clear();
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

void ImeEngine::SetContextLeft(std::string context_left) {
  context_left_ = std::move(context_left);
  InvalidateDecode();
}

void ImeEngine::SetPrivacyGuard(bool enabled) {
  if (config_.privacy_guard == enabled) return;
  config_.privacy_guard = enabled;
  InvalidateDecode();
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
  if (!IsModeInputKey(ch, config_.mode, config_.dp_layout)) return false;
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

  // 1. If cursor is at the end and there is an active prefix lock, pop latest lock first.
  if (cursor_pos_ == raw_input_.size() && !locks_.empty()) {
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
    touch_trace_.clear();
    InvalidateDecode();
    return true;
  }

  return false;
}

void ImeEngine::Clear() {
  raw_input_.clear();
  cursor_pos_ = 0;
  touch_trace_.clear();
  confirmed_.clear();
  locks_.clear();
  last_commit_text_.clear();
  InvalidateDecode();
}

bool ImeEngine::MoveCursor(size_t pos) {
  if (pos > raw_input_.size()) return false;
  cursor_pos_ = pos;
  generation_.fetch_add(1, std::memory_order_acq_rel);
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

void ImeEngine::DecodeViterbiAndCsw() {
  primary_candidates_.clear();
  paged_homophones_.clear();
  homophone_sources_.clear();

  const size_t n = raw_input_.size();
  if (n == 0 || !lexicon_) return;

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
  BeamNode root;
  root.score = 0.0f;
  if (!confirmed_.empty()) root.last_word = confirmed_.back().canonical_text;
  dp[0].push_back(std::move(root));

  std::vector<LexiconEntry> dict_hits;
  std::vector<LexiconEntry> user_hits;
  std::vector<EnglishEntry> en_hits;
  std::vector<SylChain> chains;
  dict_hits.reserve(8);
  user_hits.reserve(8);
  en_hits.reserve(8);
  chains.reserve(kMaxChainsPerPos);

  auto push_beam = [](std::vector<BeamNode>& dst, BeamNode&& node) {
    // Deduplicate identical canonical_text keeping highest score.
    for (auto& ex : dst) {
      if (ex.canonical_text == node.canonical_text) {
        if (node.score > ex.score) ex = std::move(node);
        return;
      }
    }
    if (dst.size() < kBeamWidth) {
      dst.push_back(std::move(node));
      return;
    }
    auto worst = std::min_element(dst.begin(), dst.end(),
                                  [](const BeamNode& a, const BeamNode& b) {
                                    return a.score < b.score;
                                  });
    if (node.score > worst->score) *worst = std::move(node);
  };

  auto skip_sep = [&](size_t p) {
    while (p < n && raw_input_[p] == '\'') ++p;
    return p;
  };

  // Enumerate bounded syllable chains starting at `start_pos` in BFS order so
  // exact, lowest-penalty syllables are always expanded before abbrev/fuzzy edges.
  auto collect_chains = [&](size_t start_pos) {
    chains.clear();
    struct Frame {
      size_t pos;
      uint8_t depth;
      std::array<uint16_t, kMaxPhraseSyllables> ids;
      float penalty;
      bool has_typo;
    };
    std::vector<Frame> queue;
    queue.reserve(128);
    queue.push_back({start_pos, 0, {}, 0.0f, false});

    const size_t max_chains = (n <= 4) ? 1024 : kMaxChainsPerPos;
    for (size_t qhead = 0; qhead < queue.size() && chains.size() < max_chains; ++qhead) {
      const Frame cur = queue[qhead];
      const size_t p = skip_sep(cur.pos);
      if (p >= n) continue;

      const auto& edges = lattice_.edges[p];
      // Allow wide fanout at trailing leaf edges (p + 1 == n) so single-digit
      // trailing abbreviations (e.g. 436943642 -> hen zheng chang) never miss.
      const bool at_last_key = (p + 1 == n);
      const size_t fanout_cap =
          at_last_key ? 64
                      : ((cur.depth == 0) ? (n <= 4 ? 32 : 18)
                                          : (cur.depth == 1 ? 8 : (cur.depth == 2 ? 4 : 2)));
      size_t used = 0;
      for (const auto& e : edges) {
        if (used >= fanout_cap || chains.size() >= max_chains) break;
        const size_t nxt = skip_sep(e.end);
        // Only follow edges that can continue toward end (unless nothing reaches end).
        if (lattice_.can_reach_end[p] && !lattice_.can_reach_end[nxt] &&
            !config_.enable_csw) {
          continue;
        }
        ++used;
        SylChain sc;
        sc.ids = cur.ids;
        sc.ids[cur.depth] = e.syllable_id;
        sc.len = static_cast<uint8_t>(cur.depth + 1);
        sc.end = static_cast<uint16_t>(nxt);
        sc.penalty = cur.penalty + e.penalty;
        sc.has_typo = cur.has_typo || e.is_typo;
        chains.push_back(sc);

        if (sc.len < kMaxPhraseSyllables && nxt < n &&
            !(config_.mode == InputMode::kT9NineKey && sc.len >= 4 && edges.size() > 6)) {
          queue.push_back({nxt, sc.len, sc.ids, sc.penalty, sc.has_typo});
        }
      }
    }
  };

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

    // A. Syllable chains -> Chinese/Cantonese dictionary + UserDB transitions.
    collect_chains(pos);
    for (const auto& ch : chains) {
      lexicon_->LookupUserWords(config_.mode, ch.ids.data(), ch.len, 4, user_hits);
      lexicon_->LookupWords(config_.mode, ch.ids.data(), ch.len, (ch.len == 1 ? 4 : 6), dict_hits);
      if (user_hits.empty() && dict_hits.empty()) continue;

      auto expand_entry = [&](const LexiconEntry& entry) {
        const float cohesion = kMultiSylCohesion * static_cast<float>(ch.len - 1);
        const float user_boost = entry.is_user_word ? kUserWordBoost : 0.0f;
        const size_t beam_lim = std::min<size_t>(dp[pos].size(), ch.len == 1 ? 4 : 8);
        for (size_t bi = 0; bi < beam_lim; ++bi) {
          const auto& prev = dp[pos][bi];
          const float bg = prev.last_word.empty()
                               ? 0.0f
                               : lexicon_->LookupBigram(prev.last_word, entry.text);
          BeamNode nxt = prev;
          nxt.canonical_text.append(entry.text);
          nxt.display_text.append(lexicon_->ConvertScript(entry.text));
          nxt.syllable_ids.insert(nxt.syllable_ids.end(), ch.ids.begin(),
                                  ch.ids.begin() + ch.len);
          nxt.last_word = entry.text;
          nxt.score = prev.score + entry.log_prob + cohesion + user_boost + bg - ch.penalty;
          nxt.has_cjk = true;
          nxt.has_user_word = prev.has_user_word || entry.is_user_word;
          nxt.has_typo = prev.has_typo || ch.has_typo;
          nxt.word_count = static_cast<uint16_t>(prev.word_count + 1);
          push_beam(dp[ch.end], std::move(nxt));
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

      for (const auto& u : user_hits) expand_entry(u);
      for (const auto& d : dict_hits) expand_entry(d);
    }

    // B. Native One-Breath CSW & English Span Transitions (ALL 4 modes, zero Lua!).
    if (config_.enable_csw) {
      const bool is_t9 = (config_.mode == InputMode::kT9NineKey);
      const size_t max_en = std::min(kMaxEnglishSpanLen, n - pos);
      for (size_t len = 2; len <= max_en; ++len) {
        if (raw_input_[pos + len - 1] == '\'') break;
        const std::string_view slice(raw_input_.data() + pos, len);
        if (!is_t9 && !IsAllAsciiAlpha(slice)) break;

        // Avoid tiny 2-letter mid-sentence English hijack; allow >=3 mid-sentence,
        // or >=2 for pure full-input English.
        const bool is_full_input = (pos == 0 && pos + len == n);
        if (!is_full_input && len < 3) continue;

        const bool exact_only = !is_full_input;
        lexicon_->LookupEnglish(slice, is_t9, exact_only, 3, en_hits);
        if (en_hits.empty()) continue;

        // Check if `slice` is ALSO a valid single CJK syllable (guards against pure-Chinese hijack).
        const bool collides_with_syl =
            !is_t9 && (LookupSyllableId(config_.mode, slice) != kInvalidSyllableId);

        const size_t nxt_pos = skip_sep(pos + len);
        for (const auto& en : en_hits) {
          if (is_t9) {
            const float floor_w = (len == 2) ? kFoldedEnMinWeight2 : kFoldedEnMinWeight3Plus;
            if (en.log_prob < floor_w) continue;
          }
          const float span_bonus =
              (len >= 4 ? (0.45f * static_cast<float>(len - 2)) : 0.0f) +
              (collides_with_syl ? kCswShortPenalty : kCswBridgeBonus);
          const size_t beam_lim = std::min<size_t>(dp[pos].size(), 4);
          for (size_t bi = 0; bi < beam_lim; ++bi) {
            const auto& prev = dp[pos][bi];
            BeamNode nxt = prev;
            nxt.canonical_text.append(en.text);
            nxt.display_text.append(en.text);
            nxt.last_word = en.text;
            nxt.score = prev.score + en.log_prob + span_bonus;
            nxt.has_english = true;
            nxt.word_count = static_cast<uint16_t>(prev.word_count + 1);
            push_beam(dp[nxt_pos], std::move(nxt));
          }
        }
      }
    }
  }

  // Gather full-span candidates from dp[n].
  std::sort(dp[n].begin(), dp[n].end(),
            [](const BeamNode& a, const BeamNode& b) { return a.score > b.score; });

  std::unordered_set<std::string> seen_text;
  for (const auto& node : dp[n]) {
    if (!seen_text.insert(node.display_text).second) continue;
    ImeCandidate c;
    c.text = node.display_text;
    c.canonical_text = node.canonical_text;
    c.syllable_ids = node.syllable_ids;
    c.span_start = 0;
    c.span_end = static_cast<uint16_t>(n);
    c.score = node.score;
    c.is_sentence = (node.word_count >= 2 || node.syllable_ids.size() >= 2);
    c.is_english = (node.has_english && !node.has_cjk);
    c.is_csw = (node.has_english && node.has_cjk);
    c.is_user_word = node.has_user_word;
    c.is_typo_repaired = node.has_typo;
    primary_candidates_.push_back(std::move(c));
  }

  // Note: Stage 2 (v10 neural rescoring) is intentionally decoupled from Stage 1
  // so GetSnapshotFast() never blocks on neural inference (<0.5 ms p95).
  // Append top partial-prefix words (strictly after full-span candidates).
  std::sort(prefix_words.begin(), prefix_words.end(),
            [](const ImeCandidate& a, const ImeCandidate& b) {
              if (a.span_end != b.span_end) return a.span_end > b.span_end;
              return a.score > b.score;
            });
  size_t prefix_added = 0;
  for (auto& pc : prefix_words) {
    if (prefix_added >= 8) break;
    if (!seen_text.insert(pc.text).second) continue;
    primary_candidates_.push_back(std::move(pc));
    ++prefix_added;
  }

  // Register lazy unbounded single-character homophone sources at pos 0 (respecting locks_[0]).
  // When only a single key remains (e.g. trailing `2` after confirming `很正`),
  // include single-key initial-abbreviation syllables alongside exact 1-letter `a/e/o`.
  const size_t first_pos = skip_sep(0);
  if (first_pos < n) {
    const bool single_key_left = (first_pos + 1 == n);
    std::unordered_set<uint16_t> seen_syl;
    for (const auto& e : lattice_.edges[first_pos]) {
      if (e.is_typo) continue;
      if (e.is_abbrev && !single_key_left) continue;
      if (!seen_syl.insert(e.syllable_id).second) continue;
      HomophoneSource src;
      src.syllable_id = e.syllable_id;
      src.span_start = e.start;
      src.span_end = e.end;
      src.next_offset = 0;
      src.exhausted = false;
      homophone_sources_.push_back(src);
    }
  }
}

bool ImeEngine::ApplyNeuralRescoring(uint64_t expected_generation) {
  if (CurrentGeneration() != expected_generation) return false;
  if (!scorer_ || primary_candidates_.size() <= 1) {
    lm_rescored_ = true;
    return true;
  }
  // Only rescore full-span candidates (not partial-prefix words appended after them).
  size_t full_span_count = 0;
  for (const auto& c : primary_candidates_) {
    if (c.span_start == 0 && c.span_end == raw_input_.size()) {
      ++full_span_count;
    } else {
      break;
    }
  }
  const size_t count = std::min(full_span_count, kRescoreTopK);
  if (count <= 1) {
    lm_rescored_ = true;
    return true;
  }

  std::vector<std::string_view> texts;
  texts.reserve(count);
  for (size_t i = 0; i < count; ++i) {
    texts.emplace_back(primary_candidates_[i].canonical_text);
  }
  // Check generation immediately before calling v10 so burst keystrokes waste 0 ms.
  if (CurrentGeneration() != expected_generation) return false;

  std::vector<float> lm_scores;
  scorer_->ScoreCandidates(context_left_, config_.allowed_packs, texts, lm_scores);

  // Check generation again after scoring; strictly discard stale scores if a newer key arrived!
  if (CurrentGeneration() != expected_generation) return false;
  if (lm_scores.size() != count) return false;

  for (size_t i = 0; i < count; ++i) {
    primary_candidates_[i].score += config_.lm_weight * lm_scores[i];
  }
  std::stable_sort(primary_candidates_.begin(),
                   primary_candidates_.begin() + static_cast<std::ptrdiff_t>(count),
                   [](const ImeCandidate& a, const ImeCandidate& b) {
                     return a.score > b.score;
                   });
  lm_rescored_ = true;
  return true;
}

void ImeEngine::EnsureHomophonesLoaded(size_t target_count) {
  if (!lexicon_) return;
  std::unordered_set<std::string> seen;
  seen.reserve(primary_candidates_.size() + paged_homophones_.size() + 32);
  for (const auto& c : primary_candidates_) seen.insert(c.text);
  for (const auto& c : paged_homophones_) seen.insert(c.text);

  std::vector<LexiconEntry> page;
  constexpr size_t kChunkSize = 32;

  while (primary_candidates_.size() + paged_homophones_.size() < target_count) {
    bool any_progress = false;
    for (auto& src : homophone_sources_) {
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
      if (primary_candidates_.size() + paged_homophones_.size() >= target_count) break;
    }
    if (!any_progress) break;
  }
}

void ImeEngine::RefreshPreeditAndRail() {
  preedit_.clear();
  for (const auto& sp : confirmed_) preedit_.append(sp.text);

  if (!raw_input_.empty()) {
    if (!primary_candidates_.empty() &&
        !primary_candidates_[0].syllable_ids.empty() &&
        !primary_candidates_[0].is_csw &&
        !primary_candidates_[0].is_english) {
      if (!preedit_.empty()) preedit_.push_back(' ');
      preedit_.append(FormatSyllablesPreedit(config_.mode, primary_candidates_[0].syllable_ids));
    } else if (!primary_candidates_.empty() && primary_candidates_[0].is_csw) {
      if (!preedit_.empty()) preedit_.push_back(' ');
      preedit_.append(raw_input_);
    } else {
      if (!preedit_.empty()) preedit_.push_back(' ');
      preedit_.append(raw_input_);
    }
  }

  const size_t frontier = LockFrontier();
  rail_options_ = ComputeRailOptions(lattice_, frontier, 24);
}

void ImeEngine::EnsureDecodedFast() {
  if (!dirty_) return;
  dirty_ = false;
  lm_rescored_ = false;
  decoded_generation_ = CurrentGeneration();
  DecodeViterbiAndCsw();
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
  const std::string consumed_raw = raw_input_.substr(0, span_end);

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
      if (sp.is_english) all_cjk = false;
      full_syls.insert(full_syls.end(), sp.canonical_syllables.begin(),
                       sp.canonical_syllables.end());
    }
    final_text.append(cand.text);
    canonical_commit.append(cand.canonical_text);
    if (cand.is_english || cand.is_csw) all_cjk = false;
    full_syls.insert(full_syls.end(), cand.syllable_ids.begin(), cand.syllable_ids.end());

    // Record user learning with canonical syllable provenance (strictly NO-OP if privacy_guard).
    if (lexicon_ && all_cjk && !full_syls.empty()) {
      lexicon_->RecordCommit(config_.mode, canonical_commit, full_syls, config_.privacy_guard);
    }

    if (!config_.privacy_guard) {
      context_left_.append(canonical_commit);
      if (context_left_.size() > 128) {
        size_t cut = context_left_.size() - 128;
        while (cut < context_left_.size() &&
               (static_cast<unsigned char>(context_left_[cut]) & 0xC0u) == 0x80u) {
          ++cut;
        }
        context_left_.erase(0, cut);
      }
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
  sp.raw_keys = consumed_raw;
  sp.text = cand.text;
  sp.canonical_text = cand.canonical_text;
  sp.canonical_syllables = cand.syllable_ids;
  sp.is_english = cand.is_english;
  confirmed_.push_back(std::move(sp));

  raw_input_.erase(0, rem_start);
  cursor_pos_ = raw_input_.size();
  locks_.clear();
  touch_trace_.clear();
  last_commit_text_.clear();
  InvalidateDecode();
  if (out_committed) out_committed->clear();
  return true;
}

std::vector<std::string> ImeEngine::PredictNextWords(size_t max_results) const {
  std::vector<std::string> out;
  if (config_.privacy_guard || !scorer_ || context_left_.empty() || max_results == 0) {
    return out;
  }
  std::vector<std::pair<std::string, float>> raw;
  scorer_->PredictNext(context_left_, config_.allowed_packs, max_results, raw);
  out.reserve(raw.size());
  for (const auto& kv : raw) {
    out.push_back(lexicon_ ? lexicon_->ConvertScript(kv.first) : kv.first);
  }
  return out;
}

}  // namespace songyan::ime
