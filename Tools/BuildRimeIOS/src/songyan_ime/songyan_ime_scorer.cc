// Original Songyan implementation; GPL-3.0-only (see repository LICENSE).
#include "songyan_ime_scorer.h"

#ifdef SONGYAN_IME_WITH_SYLM

#include <algorithm>
#include <array>

#include "songyan_lm.h"

namespace songyan::ime {

namespace {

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

class SylmImeScorer final : public IImeScorer {
 public:
  explicit SylmImeScorer(sylm_session_t* session) : sylm_(session) {}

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

  std::vector<float> CharacterScores(const std::string& text,
                                      const ImeGeneration& generation) const override {
    ScopedCancellation cancellation(sylm_, generation);
    if (!SyncContext({}) || generation.stale()) return {};
    std::vector<float> result(kMaxT9ReviewSyllables);
    const int n = sylm_score_token_profile(sylm_, text.c_str(), result.data(), result.size());
    if (n <= 0 || generation.stale()) return {};
    result.resize(n);
    return result;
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
    // The shared session owns the prefix cache. A memory warning or a
    // dictation can clear it without changing the text before the cursor.
    return sylm_session_set_context(sylm_, context_left.data(), context_left.size()) >= 0;
  }

  sylm_session_t* sylm_;
};

}  // namespace

std::shared_ptr<IImeScorer> CreateSylmImeScorer(void* sylm_session_ptr) {
  if (!sylm_session_ptr) return nullptr;
  auto* sess = static_cast<sylm_session_t*>(sylm_session_ptr);
  return std::make_shared<SylmImeScorer>(sess);
}

}  // namespace songyan::ime

#endif  // SONGYAN_IME_WITH_SYLM
