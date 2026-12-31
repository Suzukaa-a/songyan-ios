// Original Songyan implementation; GPL-3.0-only (see repository LICENSE).
// Unified 3-stage native Songyan IME engine:
//   Stage 1: Pluggable frontend (26-key / 6 Double Pinyin / 9-key T9 / Jyutping) -> SyllableLattice
//   Stage 2: Unified Beam Viterbi Lattice + UserDB + Native One-Breath CSW & English spans
//   Stage 3: On-device language model + OpenCC + lazy pagination
#ifndef SONGYAN_IME_ENGINE_H_
#define SONGYAN_IME_ENGINE_H_

#include <array>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <string>
#include <string_view>
#include <vector>

#include "songyan_ime_lattice.h"
#include "songyan_ime_lexicon.h"
#include "songyan_ime_syllables.h"

namespace songyan::ime {

class IImeScorer {
 public:
  virtual ~IImeScorer() = default;
  // Only models calibrated on both original and approximate spellings may mix their scores.
  virtual bool SupportsSpellingRescore() const { return false; }

  // A just-ranked sentence can reuse its per-character prefix cache.
  virtual std::vector<float> CharacterScores(const std::string&, const ImeGeneration&) const {
    return {};
  }

  // The schema limits which readings the spelling search may add.
  virtual void ScoreCandidates(std::string_view context_left,
                               uint8_t allowed_packs,
                               const std::vector<std::string_view>& candidates,
                               std::vector<float>& out_scores,
                               const ImeGeneration& generation) const = 0;

  // Optional next-word prediction when composing buffer is empty after commit.
  virtual void PredictNext(std::string_view context_left,
                           uint8_t allowed_packs,
                           size_t max_results,
                           std::vector<std::pair<std::string, float>>& out,
                           const ImeGeneration&) const {
    (void)context_left;
    (void)allowed_packs;
    (void)max_results;
    out.clear();
  }
};

struct ImeConfig {
  std::string schema_id = "songyan_pinyin";
  InputMode mode = InputMode::kPinyin26;
  DoublePinyinLayout dp_layout = DoublePinyinLayout::kXiaohe;
  uint32_t fuzzy_flags = kFuzzyNone;
  uint8_t allowed_packs = kPackCmn | kPackEn;
  bool enable_typo = true;
  bool enable_abbrev = true;
  bool enable_csw = true;
  bool enable_jyutping_forgiving = true;
  bool enable_date_triggers = false;
  bool enable_emoji = false;
  bool privacy_guard = false;  // IME_FLAG_NO_PERSONALIZED_LEARNING / password field.
  float lm_weight = 0.55f;
};

struct ConfirmedSpan {
  std::string raw_keys;
  std::string text;            // Display text (may be OpenCC-converted).
  std::string canonical_text;  // Pre-OpenCC canonical text for UserDB/bigrams/LM.
  std::vector<uint16_t> canonical_syllables;
  bool is_english = false;
};

struct ImeCandidate {
  std::string text;                      // OpenCC-converted display/commit text.
  std::string canonical_text;            // Pre-OpenCC canonical text for learning/LM.
  std::vector<uint16_t> syllable_ids;    // Exact canonical syllable provenance.
  std::string display_syllables;         // Full segmented tokens (includes English spans in CSW).
  uint16_t frontier_syllable_id = kInvalidSyllableId;  // Winning syllable at LockFrontier().
  uint16_t span_start = 0;               // Byte offset in active raw_input.
  uint16_t span_end = 0;                 // Exclusive byte offset in active raw_input.
  float score = 0.0f;
  bool is_sentence = false;
  bool is_english = false;
  bool is_csw = false;
  bool is_user_word = false;
  bool is_typo_repaired = false;
  bool is_phonetic_repair = false;
  bool is_exact_word = false;
  bool is_special = false;               // Date/time/emoji/custom-phrase non-sentence trigger.
  bool is_continued_name = false;        // One exact T9 name followed by Chinese.
  uint8_t preferred_t9_rank = 0;         // One-based lexical rank before personalization.
};

struct ImeSnapshot {
  uint64_t generation = 0;
  bool lm_rescored = false;
  std::string preedit;
  std::string committed_prefix;
  std::string raw_input;
  size_t cursor_pos = 0;
  uint8_t allowed_packs = kPackCmn | kPackEn;
  std::vector<ImeCandidate> candidates;
  std::vector<PrefixLock> rail_locked;
  std::vector<RailOption> rail_options;
  std::string commit_text;               // Non-empty when a selection finished composition.
  bool has_more = false;
  size_t total_loaded = 0;
};

// Precomputes exact CJK reachability for offsets [0, min(max_len, 30)] from `pos`.
// Bit `k` is set iff `[pos, pos + k)` can be completely segmented by exact CJK edges.
uint32_t ExactCjkReachMask(const SyllableLattice& lattice,
                           std::string_view raw_input,
                           size_t pos,
                           size_t max_len);

class ImeEngine {
 public:
  explicit ImeEngine(std::shared_ptr<IImeLexicon> lexicon,
                     std::shared_ptr<IImeScorer> scorer = nullptr);

  // Configuration & schema routing.
  void SetConfig(const ImeConfig& config);
  // Updates runtime options (OpenCC/emoji/csw/typo/privacy/date) WITHOUT clearing composition.
  void UpdateOptionsPreservingComposition(const ImeConfig& config);
  const ImeConfig& Config() const { return config_; }
  // Routes by schema_id; returns false (fail closed to librime) for non-Songyan schemas.
  bool ConfigureForSchema(std::string_view schema_id, bool is_t9_layout = false);

  void SetLexicon(std::shared_ptr<IImeLexicon> lexicon);
  void SetScorer(std::shared_ptr<IImeScorer> scorer);
  const std::string& SetContextLeft(std::string context_left);
  void SetPrivacyGuard(bool enabled);

  // Editing actions (pure state transitions on immutable session buffer).
  bool InputKey(char ch, float dx = 0.0f, float dy = 0.0f);
  bool InputString(std::string_view keys);
  bool Backspace();
  void Clear();
  bool MoveCursor(size_t pos);

  // First-class left-rail / syllable disambiguation prefix locks (1..N chained).
  bool LockSyllable(std::string_view spelling, uint16_t span_start, uint16_t span_end);
  bool UnlockLast();
  void ClearLocks();

  // Candidate selection (partial confirm or full commit with user learning).
  // Returns true if selection succeeded; fills `out_committed` when composition completes.
  bool SelectCandidate(size_t candidate_index, std::string* out_committed = nullptr);
  // Deletes/forgets a user-learned candidate (returns true if removed from UserDB).
  bool DeleteCandidate(size_t candidate_index);

  // Two-stage Keystroke Response vs Neural Rescoring Separation:
  //   - CurrentGeneration() / BumpGenerationHint() are lock-free atomics callable
  //     from the key-input thread to immediately cancel pending Stage 2 work.
  //   - GetSnapshotFast() runs Stage 1 ONLY (lattice + lexicon + UserDB + CSW,
  //     <0.5 ms p95, ZERO neural LM wait, lm_rescored=false).
  //   - RescoreIfCurrent(expected_gen) runs Stage 2 (neural LM) ONLY while
  //     CurrentGeneration() == expected_gen, aborting immediately if a newer key
  //     arrived before or during scoring (never overwrites a newer snapshot).
  //   - GetSnapshot() runs Stage 1 + Stage 2 synchronously (convenience/fallback).
  uint64_t CurrentGeneration() const {
    return generation_.load(std::memory_order_acquire);
  }
  uint64_t BumpGenerationHint() {
    return generation_.fetch_add(1, std::memory_order_acq_rel) + 1;
  }

  ImeSnapshot GetSnapshotFast(size_t offset = 0, size_t limit = 32);
  bool RescoreIfCurrent(uint64_t expected_generation);
  ImeSnapshot GetSnapshot(size_t offset = 0, size_t limit = 32);

  // Next-word prediction after commit (respects privacy_guard & allowed_packs).
  std::vector<std::string> PredictNextWords(size_t max_results = 8) const;

  bool IsComposing() const { return !raw_input_.empty() || !confirmed_.empty(); }

 private:
  struct HomophoneSource {
    uint16_t syllable_id = 0;
    uint16_t span_start = 0;
    uint16_t span_end = 0;
    size_t next_offset = 0;
    bool exhausted = false;
  };

  void ApplyPrivacy(bool enabled);
  void InvalidateDecode();
  void TrimContext(size_t limit);
  void EnsureDecodedFast();
  void EnsureHomophonesLoaded(size_t target_count);
  bool DecodeViterbiAndCsw();
  void ClearEnTypoCache();
  void RevisitSentence(std::vector<ImeCandidate>& batch, std::vector<size_t>& slots,
                       const ImeGeneration& generation);
  bool ApplyNeuralRescoring(uint64_t expected_generation);
  void OfferT9Names();
  void RefreshPreeditAndRail();
  ImeSnapshot BuildSnapshotLocked(size_t offset, size_t limit);
  size_t LockFrontier() const;

  std::shared_ptr<IImeLexicon> lexicon_;
  std::shared_ptr<IImeScorer> scorer_;
  ImeConfig config_;

  // Monotonic generation counter (bumped on every mutation + lock-free keystroke hint).
  std::atomic<uint64_t> generation_{1};
  uint64_t decoded_generation_ = 0;

  // Session state.
  std::string context_left_;
  bool context_windowed_ = false;  // context_left_ starts later than the editor's text
  std::string raw_input_;
  size_t cursor_pos_ = 0;
  std::vector<TouchOffset> touch_trace_;
  std::vector<ConfirmedSpan> confirmed_;
  std::vector<PrefixLock> locks_;
  std::string last_commit_text_;

  // Cached decode state (rebuilt lazily on demand).
  bool dirty_ = true;
  bool lm_rescored_ = false;
  bool phrase_page_loaded_ = false;
  bool has_initial_word_ = false;
  SyllableLattice lattice_;
  std::vector<ImeCandidate> primary_candidates_;
  std::vector<ImeCandidate> paged_homophones_;
  std::vector<HomophoneSource> homophone_sources_;
  std::string preedit_;
  std::vector<RailOption> rail_options_;

  static constexpr size_t kEnTypoCacheSize = 128;
  struct EnTypoCacheEntry {
    bool valid = false;
    std::string key;
    EnglishEntry best;
    float penalty = 0.0f;
  };
  std::array<EnTypoCacheEntry, kEnTypoCacheSize> en_typo_cache_{};
};

}  // namespace songyan::ime

#endif  // SONGYAN_IME_ENGINE_H_
