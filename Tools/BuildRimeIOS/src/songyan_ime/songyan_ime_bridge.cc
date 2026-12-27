// Original Songyan implementation; GPL-3.0-only (see repository LICENSE).
// Single-turn atomic C ABI (`syime_*`) wrapper over songyan::ime::ImeEngine.
#include "songyan_ime_bridge.h"

#include <algorithm>
#include <cstring>
#include <memory>
#include <string>
#include <vector>

#include "songyan_ime_engine.h"
#include "songyan_ime_lexicon.h"
#include "songyan_ime_syllables.h"
#include "songyan_ime_scorer.h"

struct SyImeEngine {
  std::shared_ptr<songyan::ime::InMemoryImeLexicon> mem_lexicon;
  std::shared_ptr<songyan::ime::IImeLexicon> lexicon;
  std::shared_ptr<songyan::ime::IImeScorer> scorer;
  std::unique_ptr<songyan::ime::ImeEngine> engine;
};

namespace {

class CallbackScorer final : public songyan::ime::IImeScorer {
 public:
  CallbackScorer(SyImeScorerFn fn, void* user_data)
      : fn_(fn), user_data_(user_data) {}

  void ScoreCandidates(std::string_view context_left,
                       uint8_t allowed_packs,
                       const std::vector<std::string_view>& candidates,
                       std::vector<float>& out_scores,
                       const songyan::ime::ImeGeneration&) const override {
    out_scores.assign(candidates.size(), 0.0f);
    if (!fn_ || candidates.empty()) return;
    std::string ctx(context_left);
    std::vector<std::string> owned;
    std::vector<const char*> ptrs;
    owned.reserve(candidates.size());
    ptrs.reserve(candidates.size());
    for (auto sv : candidates) {
      owned.emplace_back(sv);
      ptrs.push_back(owned.back().c_str());
    }
    fn_(user_data_, ctx.c_str(), allowed_packs, ptrs.data(), ptrs.size(),
        out_scores.data());
  }

 private:
  SyImeScorerFn fn_;
  void* user_data_;
};

struct SnapshotArena {
  std::string preedit;
  std::string committed_prefix;
  std::string raw_input;
  std::string commit_text;
  std::vector<std::string> cand_texts;
  std::vector<std::string> cand_syls;
  std::vector<SyImeCandidate> cands;
  std::vector<std::string> locked_spellings;
  std::vector<SyImeRailItem> locked_items;
  std::vector<std::string> option_spellings;
  std::vector<SyImeRailItem> option_items;
};

std::string JoinSyllables(songyan::ime::InputMode mode,
                          const std::vector<uint16_t>& ids) {
  std::string out;
  for (size_t i = 0; i < ids.size(); ++i) {
    if (i > 0) out.push_back(' ');
    out.append(songyan::ime::SyllableSpelling(mode, ids[i]));
  }
  return out;
}

}  // namespace

extern "C" {

int32_t syime_route_schema(const char* schema_id,
                           int32_t is_t9_layout,
                           SyImeSchemaRoute* out_route) {
  if (!schema_id) return 0;
  const auto route = songyan::ime::RouteSongyanSchema(schema_id, is_t9_layout != 0);
  if (out_route) {
    out_route->handled = route.handled ? 1 : 0;
    out_route->mode = static_cast<int32_t>(route.mode);
    out_route->dp_layout = static_cast<int32_t>(route.dp_layout);
    out_route->allowed_packs = route.allowed_packs;
  }
  return route.handled ? 1 : 0;
}

SyImeEngine* syime_create_in_memory(void) {
  auto* h = new SyImeEngine();
  h->mem_lexicon = std::make_shared<songyan::ime::InMemoryImeLexicon>();
  h->lexicon = h->mem_lexicon;
  h->engine = std::make_unique<songyan::ime::ImeEngine>(h->lexicon);
  return h;
}

void syime_destroy(SyImeEngine* engine) { delete engine; }

int32_t syime_bind_rime_session(SyImeEngine* engine,
                                uintptr_t rime_session_id,
                                int32_t is_t9_layout) {
#ifdef SONGYAN_IME_WITH_RIME
  if (!engine || !engine->engine) return 0;
  songyan::ime::RimeSessionBindingInfo info;
  auto rime_lex = songyan::ime::CreateRimeTableLexiconForSession(
      rime_session_id, is_t9_layout != 0, &info);
  if (!rime_lex || !info.valid) return 0;

  // Keep engine->engine immutable for SyImeEngine*'s entire lifetime so lock-free
  // generation atomics remain safe from key-input threads across schema switches
  // and generation stays strictly monotonic.
  engine->mem_lexicon.reset();
  engine->lexicon = std::move(rime_lex);
  engine->engine->SetLexicon(engine->lexicon);

  songyan::ime::ImeConfig cfg;
  cfg.schema_id = info.schema_id;
  cfg.mode = info.mode;
  cfg.dp_layout = info.dp_layout;
  cfg.allowed_packs = info.allowed_packs;
  cfg.fuzzy_flags = info.fuzzy_flags;
  cfg.enable_csw = info.enable_csw;
  cfg.enable_typo = info.enable_typo;
  cfg.enable_date_triggers = info.enable_date_triggers;
  cfg.enable_emoji = info.enable_emoji;
  cfg.privacy_guard = info.privacy_guard;
  engine->engine->SetConfig(cfg);
  if (!info.context_left.empty()) {
    engine->engine->SetContextLeft(info.context_left);
  }
  return 1;
#else
  (void)engine;
  (void)rime_session_id;
  (void)is_t9_layout;
  return 0;
#endif
}

int32_t syime_refresh_rime_options(SyImeEngine* engine,
                                   uintptr_t rime_session_id) {
#ifdef SONGYAN_IME_WITH_RIME
  if (!engine || !engine->engine || !engine->lexicon) return 0;
  engine->lexicon->RefreshSessionOptions(rime_session_id);
  songyan::ime::ImeConfig cfg = engine->engine->Config();
  songyan::ime::RimeSessionBindingInfo info;
  info.enable_csw = cfg.enable_csw;
  if (!songyan::ime::ReadRimeSessionOptions(rime_session_id, cfg.mode, &info)) return 0;
  cfg.fuzzy_flags = info.fuzzy_flags;
  cfg.enable_csw = info.enable_csw;
  cfg.enable_typo = info.enable_typo;
  cfg.enable_date_triggers = info.enable_date_triggers;
  cfg.enable_emoji = info.enable_emoji;
  cfg.privacy_guard = info.privacy_guard;
  engine->engine->UpdateOptionsPreservingComposition(cfg);
  return 1;
#else
  (void)engine;
  (void)rime_session_id;
  return 0;
#endif
}

int32_t syime_attach_sylm_session(SyImeEngine* engine, void* sylm_session_ptr) {
#ifdef SONGYAN_IME_WITH_SYLM
  if (!engine || !engine->engine) return 0;
  engine->scorer = songyan::ime::CreateSylmImeScorer(sylm_session_ptr);
  engine->engine->SetScorer(engine->scorer);
  return (sylm_session_ptr == nullptr || engine->scorer != nullptr) ? 1 : 0;
#else
  (void)engine;
  (void)sylm_session_ptr;
  return 0;
#endif
}

char* syime_copy_voice_choices_json(SyImeEngine* engine, uintptr_t lookup_session,
                                    const char* text_utf8,
                                    int32_t start_utf16, int32_t end_utf16, int32_t max_results) {
  if (!text_utf8 || start_utf16 < 0 || end_utf16 <= start_utf16 || max_results < 1 ||
      (engine && engine->engine->Config().privacy_guard))
    return nullptr;
  auto lexicon = engine ? engine->lexicon : nullptr;
#ifdef SONGYAN_IME_WITH_RIME
  // Merged-key layouts can keep their Rime composition and still review a spoken phrase.
  if (lookup_session) {
    const std::string_view schema = engine && !engine->mem_lexicon
                                         ? std::string_view(engine->engine->Config().schema_id)
                                         : std::string_view{};
    lexicon = songyan::ime::ResolveVoiceLexicon(lookup_session, lexicon, schema);
  }
#else
  (void)lookup_session;
#endif
  if (!lexicon) return nullptr;
  const auto choices = lexicon->VoiceChoices(text_utf8, start_utf16, end_utf16,
                                              std::min(max_results, 8));
  if (choices.empty()) return nullptr;

  // Only validated Han replacements cross this boundary. The draft stays with the host.
  std::string json = "[";
  for (const auto& choice : choices) {
    if (json.size() > 1) json += ',';
    json += "{\"start\":" + std::to_string(choice.start) + ",\"end\":" +
            std::to_string(choice.end) + ",\"replacement\":\"" + choice.replacement + '"';
    if (!choice.label.empty()) json += ",\"label\":\"" + choice.label + '"';
    json += '}';
  }
  json += ']';
  return ::strdup(json.c_str());
}

int32_t syime_predict_next(SyImeEngine* engine,
                           size_t max_results,
                           char* out_newline_utf8,
                           size_t out_buf_bytes) {
  if (!engine || !engine->engine || !out_newline_utf8 || out_buf_bytes == 0) return 0;
  out_newline_utf8[0] = '\0';
  const auto preds = engine->engine->PredictNextWords(max_results);
  size_t written = 0;
  int32_t count = 0;
  for (const auto& p : preds) {
    const size_t need = p.size() + (count > 0 ? 1 : 0) + 1;
    if (written + need > out_buf_bytes) break;
    if (count > 0) out_newline_utf8[written++] = '\n';
    std::memcpy(out_newline_utf8 + written, p.data(), p.size());
    written += p.size();
    out_newline_utf8[written] = '\0';
    ++count;
  }
  return count;
}

int32_t syime_configure_schema(SyImeEngine* engine,
                               const char* schema_id,
                               int32_t is_t9_layout) {
  if (!engine || !engine->engine || !schema_id) return 0;
  return engine->engine->ConfigureForSchema(schema_id, is_t9_layout != 0) ? 1 : 0;
}

void syime_set_config(SyImeEngine* engine, const SyImeConfig* config) {
  if (!engine || !engine->engine || !config) return;
  songyan::ime::ImeConfig cfg;
  cfg.schema_id = config->schema_id ? config->schema_id : "songyan_pinyin";
  if (config->mode < SYIME_MODE_PINYIN_26 || config->mode > SYIME_MODE_JYUTPING) {
    cfg.mode = songyan::ime::InputMode::kPinyin26;
  } else {
    cfg.mode = static_cast<songyan::ime::InputMode>(config->mode);
  }
  if (config->dp_layout < SYIME_DP_XIAOHE || config->dp_layout > SYIME_DP_ZIGUANG) {
    cfg.dp_layout = songyan::ime::DoublePinyinLayout::kXiaohe;
  } else {
    cfg.dp_layout = static_cast<songyan::ime::DoublePinyinLayout>(config->dp_layout);
  }
  cfg.fuzzy_flags = config->fuzzy_flags;
  cfg.allowed_packs = config->allowed_packs;
  cfg.enable_typo = (config->enable_typo != 0);
  cfg.enable_abbrev = (config->enable_abbrev != 0);
  cfg.enable_csw = (config->enable_csw != 0);
  cfg.enable_jyutping_forgiving = (config->enable_jyutping_forgiving != 0);
  cfg.privacy_guard = (config->privacy_guard != 0);
  cfg.lm_weight = config->lm_weight;
  engine->engine->SetConfig(cfg);
}

void syime_set_privacy(SyImeEngine* engine, int32_t enabled) {
  if (!engine || !engine->engine) return;
  engine->engine->SetPrivacyGuard(enabled != 0);
}

void syime_set_context_left(SyImeEngine* engine, const char* context_left) {
  if (!engine || !engine->engine) return;
  engine->engine->SetContextLeft(context_left ? context_left : "");
}

const char* syime_sync_context_left(SyImeEngine* engine, const char* utf8, size_t length) {
  if (!engine || !engine->engine) return nullptr;
  return engine->engine->SetContextLeft(utf8 ? std::string(utf8, length) : std::string()).c_str();
}

void syime_set_scorer_callback(SyImeEngine* engine,
                               SyImeScorerFn fn,
                               void* user_data) {
  if (!engine || !engine->engine) return;
  if (!fn) {
    engine->scorer.reset();
    engine->engine->SetScorer(nullptr);
    return;
  }
  engine->scorer = std::make_shared<CallbackScorer>(fn, user_data);
  engine->engine->SetScorer(engine->scorer);
}

int32_t syime_add_memory_word(SyImeEngine* engine,
                              int32_t mode,
                              const char* space_sep_syllables,
                              const char* text,
                              float log_prob) {
  if (!engine || !engine->mem_lexicon || !space_sep_syllables || !text) return 0;
  if (mode < SYIME_MODE_PINYIN_26 || mode > SYIME_MODE_JYUTPING) return 0;
  std::vector<std::string> syls;
  const char* p = space_sep_syllables;
  while (*p) {
    while (*p == ' ') ++p;
    const char* s = p;
    while (*p && *p != ' ') ++p;
    if (p > s) syls.emplace_back(s, static_cast<size_t>(p - s));
  }
  if (syls.empty()) return 0;
  engine->mem_lexicon->AddWord(static_cast<songyan::ime::InputMode>(mode),
                               syls, text, log_prob);
  return 1;
}

int32_t syime_add_memory_english(SyImeEngine* engine,
                                 const char* text,
                                 float log_prob) {
  if (!engine || !engine->mem_lexicon || !text) return 0;
  engine->mem_lexicon->AddEnglishWord(text, log_prob);
  return 1;
}

int32_t syime_input_key(SyImeEngine* engine, char ch, float dx, float dy) {
  if (!engine || !engine->engine) return 0;
  return engine->engine->InputKey(ch, dx, dy) ? 1 : 0;
}

int32_t syime_backspace(SyImeEngine* engine) {
  if (!engine || !engine->engine) return 0;
  return engine->engine->Backspace() ? 1 : 0;
}

void syime_clear(SyImeEngine* engine) {
  if (!engine || !engine->engine) return;
  engine->engine->Clear();
}

int32_t syime_move_cursor(SyImeEngine* engine, size_t pos) {
  if (!engine || !engine->engine) return 0;
  return engine->engine->MoveCursor(pos) ? 1 : 0;
}

int32_t syime_lock_syllable(SyImeEngine* engine,
                            const char* spelling,
                            uint16_t span_start,
                            uint16_t span_end) {
  if (!engine || !engine->engine || !spelling) return 0;
  return engine->engine->LockSyllable(spelling, span_start, span_end) ? 1 : 0;
}

int32_t syime_unlock_last(SyImeEngine* engine) {
  if (!engine || !engine->engine) return 0;
  return engine->engine->UnlockLast() ? 1 : 0;
}

void syime_clear_locks(SyImeEngine* engine) {
  if (!engine || !engine->engine) return;
  engine->engine->ClearLocks();
}

int32_t syime_select_candidate(SyImeEngine* engine, size_t candidate_index) {
  if (!engine || !engine->engine) return 0;
  return engine->engine->SelectCandidate(candidate_index) ? 1 : 0;
}

int32_t syime_delete_candidate(SyImeEngine* engine, size_t candidate_index) {
  if (!engine || !engine->engine) return 0;
  return engine->engine->DeleteCandidate(candidate_index) ? 1 : 0;
}

static int32_t PackSnapshot(songyan::ime::InputMode mode,
                            songyan::ime::ImeSnapshot&& snap,
                            SyImeSnapshot* out_snapshot) {
  std::memset(out_snapshot, 0, sizeof(SyImeSnapshot));
  auto* arena = new SnapshotArena();

  arena->preedit = std::move(snap.preedit);
  arena->committed_prefix = std::move(snap.committed_prefix);
  arena->raw_input = std::move(snap.raw_input);
  arena->commit_text = std::move(snap.commit_text);

  arena->cand_texts.reserve(snap.candidates.size());
  arena->cand_syls.reserve(snap.candidates.size());
  arena->cands.reserve(snap.candidates.size());
  for (auto& c : snap.candidates) {
    arena->cand_texts.push_back(std::move(c.text));
    if (!c.display_syllables.empty()) {
      arena->cand_syls.push_back(std::move(c.display_syllables));
    } else {
      arena->cand_syls.push_back(JoinSyllables(mode, c.syllable_ids));
    }
  }
  for (size_t i = 0; i < snap.candidates.size(); ++i) {
    const auto& src = snap.candidates[i];
    SyImeCandidate sc{};
    sc.text = arena->cand_texts[i].c_str();
    sc.canonical_syllables = arena->cand_syls[i].c_str();
    sc.span_start = src.span_start;
    sc.span_end = src.span_end;
    sc.score = src.score;
    sc.is_sentence = src.is_sentence ? 1 : 0;
    sc.is_english = src.is_english ? 1 : 0;
    sc.is_csw = src.is_csw ? 1 : 0;
    sc.is_user_word = src.is_user_word ? 1 : 0;
    sc.is_typo_repaired = src.is_typo_repaired ? 1 : 0;
    arena->cands.push_back(sc);
  }

  arena->locked_spellings.reserve(snap.rail_locked.size());
  arena->locked_items.reserve(snap.rail_locked.size());
  for (auto& lk : snap.rail_locked) {
    arena->locked_spellings.push_back(std::move(lk.spelling));
  }
  for (size_t i = 0; i < snap.rail_locked.size(); ++i) {
    SyImeRailItem ri{};
    ri.spelling = arena->locked_spellings[i].c_str();
    ri.syllable_id = snap.rail_locked[i].syllable_id;
    ri.span_start = snap.rail_locked[i].start;
    ri.span_end = snap.rail_locked[i].end;
    ri.is_exact = 1;
    ri.is_fuzzy = 0;
    arena->locked_items.push_back(ri);
  }

  arena->option_spellings.reserve(snap.rail_options.size());
  arena->option_items.reserve(snap.rail_options.size());
  for (auto& opt : snap.rail_options) {
    arena->option_spellings.push_back(std::move(opt.spelling));
  }
  for (size_t i = 0; i < snap.rail_options.size(); ++i) {
    SyImeRailItem ri{};
    ri.spelling = arena->option_spellings[i].c_str();
    ri.syllable_id = snap.rail_options[i].syllable_id;
    ri.span_start = snap.rail_options[i].span_start;
    ri.span_end = snap.rail_options[i].span_end;
    ri.is_exact = snap.rail_options[i].is_exact ? 1 : 0;
    ri.is_fuzzy = snap.rail_options[i].is_fuzzy ? 1 : 0;
    arena->option_items.push_back(ri);
  }

  out_snapshot->generation = snap.generation;
  out_snapshot->lm_rescored = snap.lm_rescored ? 1 : 0;
  out_snapshot->preedit = arena->preedit.c_str();
  out_snapshot->committed_prefix = arena->committed_prefix.c_str();
  out_snapshot->raw_input = arena->raw_input.c_str();
  out_snapshot->commit_text = arena->commit_text.c_str();
  out_snapshot->cursor_pos = snap.cursor_pos;
  out_snapshot->allowed_packs = snap.allowed_packs;
  out_snapshot->has_more = snap.has_more ? 1 : 0;
  out_snapshot->total_loaded = snap.total_loaded;
  out_snapshot->candidates = arena->cands.empty() ? nullptr : arena->cands.data();
  out_snapshot->candidate_count = arena->cands.size();
  out_snapshot->rail_locked =
      arena->locked_items.empty() ? nullptr : arena->locked_items.data();
  out_snapshot->rail_locked_count = arena->locked_items.size();
  out_snapshot->rail_options =
      arena->option_items.empty() ? nullptr : arena->option_items.data();
  out_snapshot->rail_options_count = arena->option_items.size();
  out_snapshot->internal_arena = arena;
  return 1;
}

uint64_t syime_current_generation(const SyImeEngine* engine) {
  if (!engine || !engine->engine) return 0;
  return engine->engine->CurrentGeneration();
}

uint64_t syime_bump_generation_hint(SyImeEngine* engine) {
  if (!engine || !engine->engine) return 0;
  return engine->engine->BumpGenerationHint();
}

int32_t syime_get_snapshot_fast(SyImeEngine* engine,
                                size_t offset,
                                size_t limit,
                                SyImeSnapshot* out_snapshot) {
  if (!engine || !engine->engine || !out_snapshot) return 0;
  auto snap = engine->engine->GetSnapshotFast(offset, limit);
  return PackSnapshot(engine->engine->Config().mode, std::move(snap), out_snapshot);
}

int32_t syime_rescore_if_current(SyImeEngine* engine,
                                 uint64_t expected_generation,
                                 size_t offset,
                                 size_t limit,
                                 SyImeSnapshot* out_snapshot) {
  if (!engine || !engine->engine || !out_snapshot) return 0;
  std::memset(out_snapshot, 0, sizeof(SyImeSnapshot));
  if (!engine->engine->RescoreIfCurrent(expected_generation)) return 0;
  auto snap = engine->engine->GetSnapshotFast(offset, limit);
  if (snap.generation != expected_generation ||
      engine->engine->CurrentGeneration() != expected_generation) {
    return 0;
  }
  return PackSnapshot(engine->engine->Config().mode, std::move(snap), out_snapshot);
}

int32_t syime_get_snapshot(SyImeEngine* engine,
                           size_t offset,
                           size_t limit,
                           SyImeSnapshot* out_snapshot) {
  if (!engine || !engine->engine || !out_snapshot) return 0;
  auto snap = engine->engine->GetSnapshot(offset, limit);
  return PackSnapshot(engine->engine->Config().mode, std::move(snap), out_snapshot);
}

void syime_snapshot_free(SyImeSnapshot* snapshot) {
  if (!snapshot) return;
  auto* arena = static_cast<SnapshotArena*>(snapshot->internal_arena);
  delete arena;
  std::memset(snapshot, 0, sizeof(SyImeSnapshot));
}

}  // extern "C"
