// Original Songyan implementation; GPL-3.0-only (see repository LICENSE).
// Live v10 neural LM scorer (`Syv10ImeScorer`) adapting syv10_session_t /
// sylm_session_t into songyan::ime::IImeScorer with KV-cache preserving pack
// routing and graceful fallback when no model is loaded.
#ifndef SONGYAN_IME_V10_SCORER_H_
#define SONGYAN_IME_V10_SCORER_H_

#include <cstddef>
#include <cstdint>
#include <memory>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "songyan_ime_engine.h"

namespace songyan::ime {

#ifdef SONGYAN_IME_WITH_V10

// Creates an IImeScorer backed by a live borrowed `syv10_session_t*`.
// Returns nullptr when `syv10_session_ptr` is null (graceful lexicon/grammar fallback).
std::shared_ptr<IImeScorer> CreateSyv10ImeScorer(void* syv10_session_ptr);

// Creates an IImeScorer from a `sylm_session_t*` (unwraps v10 via
// `syv10_session_from_sylm_session`, or falls back to `sylm_score_candidates`
// / `sylm_predict_next` on legacy v9 `.sylm` sessions).
std::shared_ptr<IImeScorer> CreateSylmImeScorer(void* sylm_session_ptr);

#endif  // SONGYAN_IME_WITH_V10

}  // namespace songyan::ime

#endif  // SONGYAN_IME_V10_SCORER_H_
