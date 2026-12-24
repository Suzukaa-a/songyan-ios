// Original Songyan implementation; GPL-3.0-only (see repository LICENSE).
// Live v10 / v9 neural LM scorer implementation for songyan_ime.
#include "songyan_ime_v10_scorer.h"

#ifdef SONGYAN_IME_WITH_V10

#include <algorithm>
#include <array>

#include "songyan_lm.h"
#include "songyan_omni_v10.h"

namespace songyan::ime {

namespace {

class Syv10ImeScorer final : public IImeScorer {
 public:
  explicit Syv10ImeScorer(syv10_session_t* session) : v10_(session) {}

  void ScoreCandidates(std::string_view context_left,
                       uint8_t allowed_packs,
                       const std::vector<std::string_view>& candidates,
                       std::vector<float>& out_scores,
                       const ImeGeneration&) const override {
    out_scores.assign(candidates.size(), 0.0f);
    if (!v10_ || candidates.empty()) return;

    SyncAllowedPacks(allowed_packs);
    SyncContext(context_left);

    std::vector<std::string> owned;
    std::vector<const char*> ptrs;
    owned.reserve(candidates.size());
    ptrs.reserve(candidates.size());
    for (auto sv : candidates) {
      owned.emplace_back(sv);
      ptrs.push_back(owned.back().c_str());
    }
    const syv10_status_t st =
        syv10_score_candidates(v10_, ptrs.data(), ptrs.size(), out_scores.data(), 0);
    if (st != SYV10_OK) {
      out_scores.assign(candidates.size(), 0.0f);
    }
  }

  void PredictNext(std::string_view context_left,
                   uint8_t allowed_packs,
                   size_t max_results,
                   std::vector<std::pair<std::string, float>>& out,
                   const ImeGeneration&) const override {
    out.clear();
    if (!v10_ || max_results == 0) return;

    SyncAllowedPacks(allowed_packs);
    SyncContext(context_left);

    const int top_k = static_cast<int>(std::min<size_t>(max_results, 16));
    std::array<syv10_prediction_t, 16> preds{};
    const int n = syv10_predict_next(v10_, /*beam_width=*/4, /*max_steps=*/2, top_k, preds.data());
    if (n <= 0) return;
    out.reserve(static_cast<size_t>(n));
    for (int i = 0; i < n; ++i) {
      if (preds[static_cast<size_t>(i)].text[0] != '\0') {
        out.emplace_back(preds[static_cast<size_t>(i)].text,
                         preds[static_cast<size_t>(i)].score);
      }
    }
  }

 private:
  void SyncAllowedPacks(uint8_t allowed_packs) const {
    if (packs_synced_ && last_allowed_packs_ == allowed_packs) return;
    const char* names[4];
    size_t count = 0;
    if ((allowed_packs & kPackCmn) != 0u) names[count++] = "cmn";
    if ((allowed_packs & kPackEn) != 0u) names[count++] = "en";
    if ((allowed_packs & kPackYue) != 0u) names[count++] = "yue";
    syv10_session_set_allowed_packs(v10_, count > 0 ? names : nullptr, count);
    last_allowed_packs_ = allowed_packs;
    packs_synced_ = true;
    // Changing allowed_packs resets the v10 session KV-cache; force context re-sync.
    ctx_synced_ = false;
  }

  void SyncContext(std::string_view context_left) const {
    if (ctx_synced_ && last_context_ == context_left) return;
    syv10_session_set_context(v10_, context_left.data(), context_left.size());
    last_context_.assign(context_left);
    ctx_synced_ = true;
  }

  syv10_session_t* v10_ = nullptr;
  mutable bool packs_synced_ = false;
  mutable uint8_t last_allowed_packs_ = 0;
  mutable bool ctx_synced_ = false;
  mutable std::string last_context_;
};

// The keyboard shares its session with Rime. Never leave the generation
// callback installed on other users of that session.
class ScopedCancellation {
 public:
  ScopedCancellation(sylm_session_t* session, const ImeGeneration& generation) : session_(session) {
    sylm_session_set_cancel_callback(
        session_,
        [](const void* data) -> int { return static_cast<const ImeGeneration*>(data)->stale(); },
        &generation);
  }
  ~ScopedCancellation() { sylm_session_set_cancel_callback(session_, nullptr, nullptr); }

 private:
  sylm_session_t* session_;
};

class LegacySylmImeScorer final : public IImeScorer {
 public:
  explicit LegacySylmImeScorer(sylm_session_t* session) : sylm_(session) {}

  bool SupportsSpellingRescore() const override { return true; }

  void ScoreCandidates(std::string_view context_left,
                       uint8_t /*allowed_packs*/,
                       const std::vector<std::string_view>& candidates,
                       std::vector<float>& out_scores,
                       const ImeGeneration& generation) const override {
    out_scores.clear();
    if (!sylm_ || candidates.empty()) return;
    ScopedCancellation cancellation(sylm_, generation);
    if (!SyncContext(context_left) || generation.stale()) return;
    out_scores.resize(candidates.size());
    std::vector<std::string> owned;
    std::vector<const char*> ptrs;
    owned.reserve(candidates.size());
    ptrs.reserve(candidates.size());
    for (auto sv : candidates) {
      owned.emplace_back(sv);
      ptrs.push_back(owned.back().c_str());
    }
    if (sylm_score_candidates(sylm_, ptrs.data(), ptrs.size(), out_scores.data(), 0) != 0) {
      out_scores.clear();
    }
  }

  void PredictNext(std::string_view context_left,
                   uint8_t /*allowed_packs*/,
                   size_t max_results,
                   std::vector<std::pair<std::string, float>>& out,
                   const ImeGeneration& generation) const override {
    out.clear();
    if (!sylm_ || max_results == 0) return;
    ScopedCancellation cancellation(sylm_, generation);
    if (!SyncContext(context_left) || generation.stale()) return;
    const int top_k = static_cast<int>(std::min<size_t>(max_results, 16));
    std::array<sylm_prediction_t, 16> preds{};
    const int n = sylm_predict_next(sylm_, 4, 2, top_k, preds.data());
    if (n <= 0) return;
    out.reserve(static_cast<size_t>(n));
    for (int i = 0; i < n; ++i) {
      if (preds[static_cast<size_t>(i)].text[0] != '\0') {
        out.emplace_back(preds[static_cast<size_t>(i)].text,
                         preds[static_cast<size_t>(i)].score);
      }
    }
  }

 private:
  bool SyncContext(std::string_view context_left) const {
    if (ctx_synced_ && last_context_ == context_left) return true;
    ctx_synced_ = sylm_session_set_context(sylm_, context_left.data(), context_left.size()) >= 0;
    if (ctx_synced_) last_context_.assign(context_left);
    return ctx_synced_;
  }

  sylm_session_t* sylm_ = nullptr;
  mutable bool ctx_synced_ = false;
  mutable std::string last_context_;
};

}  // namespace

std::shared_ptr<IImeScorer> CreateSyv10ImeScorer(void* syv10_session_ptr) {
  if (!syv10_session_ptr) return nullptr;
  return std::make_shared<Syv10ImeScorer>(static_cast<syv10_session_t*>(syv10_session_ptr));
}

std::shared_ptr<IImeScorer> CreateSylmImeScorer(void* sylm_session_ptr) {
  if (!sylm_session_ptr) return nullptr;
  auto* sess = static_cast<sylm_session_t*>(sylm_session_ptr);
  if (syv10_session_t* v10 = syv10_session_from_sylm_session(sess)) {
    return std::make_shared<Syv10ImeScorer>(v10);
  }
  return std::make_shared<LegacySylmImeScorer>(sess);
}

}  // namespace songyan::ime

#endif  // SONGYAN_IME_WITH_V10
