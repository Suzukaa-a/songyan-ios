// Original Songyan implementation; GPL-3.0-only (see repository LICENSE).
#ifndef SONGYAN_IME_SCORER_H_
#define SONGYAN_IME_SCORER_H_

#include <cstddef>
#include <cstdint>
#include <memory>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "songyan_ime_engine.h"

namespace songyan::ime {

#ifdef SONGYAN_IME_WITH_SYLM

// The keyboard borrows the active Rime session until the model is unloaded.
std::shared_ptr<IImeScorer> CreateSylmImeScorer(void* sylm_session_ptr);

#endif  // SONGYAN_IME_WITH_SYLM

}  // namespace songyan::ime

#endif  // SONGYAN_IME_SCORER_H_
