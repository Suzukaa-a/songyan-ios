// Original Songyan implementation; GPL-3.0-only (see repository LICENSE).
// The schema's speller/prism owns the ambiguous phone-key spelling space.
#include <algorithm>
#include <cmath>
#include <string>
#include <unordered_set>
#include <vector>
#include <rime_api.h>
#include <rime/candidate.h>
#include <rime/component.h>
#include <rime/context.h>
#include <rime/engine.h>
#include <rime/filter.h>
#include <rime/key_event.h>
#include <rime/key_table.h>
#include <rime/processor.h>
#include <rime/registry.h>
#include <rime/schema.h>
#include <rime/config.h>
#include <rime/translation.h>
#include <rime/gear/speller.h>
#include <rime/gear/translator_commons.h>
#include "rime_t9_keys.h"

static_assert(XK_KP_2 == songyan::kKeypad2 && XK_KP_9 == songyan::kKeypad9,
              "keypad keysyms must match the tested T9 mapping");

namespace rime {

class T9Processor : public Processor {
 public:
  explicit T9Processor(const Ticket& ticket) : Processor(ticket), speller_(ticket) {
    string alphabet;
    if (ticket.schema && ticket.schema->config() &&
        ticket.schema->config()->GetString("speller/alphabet", &alphabet)) {
      enabled_ = alphabet.find_first_of("23456789") != string::npos;
    }
  }

  ProcessResult ProcessKeyEvent(const KeyEvent& event) override {
    const int digit = songyan::PhoneDigit(
        event.keycode(), event.release() || event.ctrl() || event.alt() ||
        event.super() || event.shift(), engine_->context()->get_option("ascii_mode"));
    if (!enabled_ || !digit) return kNoop;
    return speller_.ProcessKeyEvent(KeyEvent(digit, 0));
  }

 private:
  Speller speller_;
  bool enabled_ = false;
};

namespace {

constexpr size_t kMaxFoldedEnScan = 64;
constexpr size_t kMaxFoldedEnDeferred = 8;
constexpr size_t kLeadChineseBeforeEn = 2;
constexpr size_t kMidChineseBeforeDeferredEn = 6;
// Log-probability floors in songyan_en.table.bin: common words (OK=-9.21, WiFi=-9.50,
// hello=-8.92, good=-8.63, cool=-11.63, Apple=-12.15) sit well above rare collision noise
// (Mk=-12.90, hoof=-13.64, amok=-14.40, ogham=-14.78).
constexpr double kFoldedEnMinWeight2 = -9.5;
constexpr double kFoldedEnMinWeight3Plus = -12.3;

bool IsFoldedAsciiEnglish(const an<Candidate>& cand, size_t span_start, size_t span_end) {
  if (!cand || cand->start() != span_start || cand->end() != span_end) return false;
  auto genuine = Candidate::GetGenuineCandidate(cand);
  const string& ctype = genuine ? genuine->type() : cand->type();
  if (ctype != "table") return false;
  const string& text = cand->text();
  if (text.empty()) return false;
  bool has_alpha = false;
  for (unsigned char c : text) {
    if (c >= 0x80) return false;
    if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')) has_alpha = true;
  }
  return has_alpha;
}

double FoldedEnWeight(const an<Candidate>& cand) {
  auto genuine = Candidate::GetGenuineCandidate(cand);
  if (auto phrase = std::dynamic_pointer_cast<Phrase>(genuine)) {
    return phrase->weight();
  }
  return cand->quality();
}

// Lazily interleaves frequency-sorted English mixed-input matches after the top 2 full-span
// Chinese candidates on folded keyboards (9/14/18-key), keeping pure Chinese #1/#2 intact while
// surfacing common English words (WiFi, hello, Apple, good, book, OK, App) in the visible bar.
class FoldedEnTranslation : public Translation {
 public:
  FoldedEnTranslation(an<Translation> upstream,
                      std::vector<an<Candidate>> promoted,
                      std::vector<an<Candidate>> deferred,
                      size_t span_start,
                      size_t span_end)
      : upstream_(std::move(upstream)),
        promoted_(std::move(promoted)),
        deferred_(std::move(deferred)),
        span_start_(span_start),
        span_end_(span_end) {
    Advance();
  }

  bool Next() override {
    if (exhausted()) return false;
    Advance();
    return !exhausted();
  }

  an<Candidate> Peek() override { return current_; }

 private:
  void Advance() {
    current_.reset();
    while (true) {
      if (phase_ == 0) {
        if (lead_emitted_ < kLeadChineseBeforeEn && upstream_ && !upstream_->exhausted()) {
          auto c = upstream_->Peek();
          if (c && c->start() == span_start_ && c->end() == span_end_) {
            upstream_->Next();
            ++lead_emitted_;
            current_ = std::move(c);
            return;
          }
        }
        phase_ = 1;
      } else if (phase_ == 1) {
        if (promoted_idx_ < promoted_.size()) {
          current_ = std::move(promoted_[promoted_idx_++]);
          return;
        }
        phase_ = 2;
      } else if (phase_ == 2) {
        if (mid_emitted_ < kMidChineseBeforeDeferredEn && upstream_ && !upstream_->exhausted()) {
          auto c = upstream_->Peek();
          upstream_->Next();
          if (c) {
            ++mid_emitted_;
            current_ = std::move(c);
            return;
          }
        } else {
          phase_ = 3;
        }
      } else if (phase_ == 3) {
        if (deferred_idx_ < deferred_.size()) {
          current_ = std::move(deferred_[deferred_idx_++]);
          return;
        }
        phase_ = 4;
      } else {
        if (upstream_ && !upstream_->exhausted()) {
          current_ = upstream_->Peek();
          upstream_->Next();
          if (current_) return;
        } else {
          set_exhausted(true);
          return;
        }
      }
    }
  }

  an<Translation> upstream_;
  std::vector<an<Candidate>> promoted_;
  std::vector<an<Candidate>> deferred_;
  an<Candidate> current_;
  size_t span_start_ = 0;
  size_t span_end_ = 0;
  size_t lead_emitted_ = 0;
  size_t promoted_idx_ = 0;
  size_t mid_emitted_ = 0;
  size_t deferred_idx_ = 0;
  int phase_ = 0;
};

}  // namespace

class FoldedEnFilter : public Filter {
 public:
  explicit FoldedEnFilter(const Ticket& ticket) : Filter(ticket) {}

  an<Translation> Apply(an<Translation> translation, CandidateList* /*candidates*/) override {
    if (!translation || translation->exhausted() || !engine_ || !engine_->context()) {
      return translation;
    }
    const size_t input_len = engine_->context()->input().size();
    auto first = translation->Peek();
    if (!first || input_len == 0 || first->end() != input_len || first->start() >= input_len) {
      return translation;
    }
    const size_t span_start = first->start();
    const size_t span_end = input_len;
    const size_t span_len = span_end - span_start;
    if (!IsFoldedAsciiEnglish(first, span_start, span_end)) {
      return translation;
    }

    std::vector<std::pair<double, an<Candidate>>> en_cands;
    std::unordered_set<string> seen;
    while (!translation->exhausted() && en_cands.size() < kMaxFoldedEnScan) {
      auto cand = translation->Peek();
      if (!IsFoldedAsciiEnglish(cand, span_start, span_end)) break;
      translation->Next();
      if (seen.insert(cand->text()).second) {
        en_cands.emplace_back(FoldedEnWeight(cand), std::move(cand));
      }
    }
    if (en_cands.empty()) return translation;

    std::stable_sort(en_cands.begin(), en_cands.end(),
                     [](const auto& a, const auto& b) { return a.first > b.first; });

    const size_t max_promote = (span_len < 2) ? 0 : (span_len == 2 ? 1 : 2);
    const double min_weight =
        (span_len == 2) ? kFoldedEnMinWeight2 : kFoldedEnMinWeight3Plus;
    std::vector<an<Candidate>> promoted;
    std::vector<an<Candidate>> deferred;
    for (auto& [w, cand] : en_cands) {
      if (promoted.size() < max_promote && w >= min_weight) {
        promoted.push_back(std::move(cand));
      } else if (deferred.size() < kMaxFoldedEnDeferred) {
        deferred.push_back(std::move(cand));
      }
    }

    return New<FoldedEnTranslation>(
        std::move(translation), std::move(promoted), std::move(deferred), span_start, span_end);
  }
};

}  // namespace rime

static void rime_t9_original_initialize() {
  rime::Registry::instance().Register(
      "t9_processor", new rime::Component<rime::T9Processor>);
  rime::Registry::instance().Register(
      "folded_en_filter", new rime::Component<rime::FoldedEnFilter>);
}

static void rime_t9_original_finalize() {
  rime::Registry::instance().Unregister("folded_en_filter");
  rime::Registry::instance().Unregister("t9_processor");
}

RIME_REGISTER_MODULE(t9_original)

extern "C" void rb_require_t9(void) { rime_require_module_t9_original(); }

extern "C" int rb_t9_processor_registered(void) {
  return rime::Processor::Require("t9_processor") != nullptr;
}

extern "C" int rb_t9_component_available(const char* name) {
  return name && rime::Registry::instance().Find(name) != nullptr;
}
