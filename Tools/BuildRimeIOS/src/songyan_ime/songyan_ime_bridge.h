// Original Songyan implementation; GPL-3.0-only (see repository LICENSE).
// Single-turn atomic C ABI (`syime_*`) for Swift (iOS) and JNI (Android) FFI.
#ifndef SONGYAN_IME_BRIDGE_H_
#define SONGYAN_IME_BRIDGE_H_

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct SyImeEngine SyImeEngine;

typedef enum SyImeMode {
  SYIME_MODE_PINYIN_26 = 0,
  SYIME_MODE_DOUBLE_PINYIN = 1,
  SYIME_MODE_T9_NINE_KEY = 2,
  SYIME_MODE_JYUTPING = 3,
} SyImeMode;

typedef enum SyImeDoublePinyinLayout {
  SYIME_DP_XIAOHE = 0,
  SYIME_DP_ZIRANMA = 1,
  SYIME_DP_MICROSOFT = 2,
  SYIME_DP_ABC = 3,
  SYIME_DP_SOGOU = 4,
  SYIME_DP_ZIGUANG = 5,
} SyImeDoublePinyinLayout;

typedef enum SyImeAllowedPack {
  SYIME_PACK_CMN = 1 << 0,
  SYIME_PACK_YUE = 1 << 1,
  SYIME_PACK_EN = 1 << 2,
} SyImeAllowedPack;

typedef struct SyImeSchemaRoute {
  int32_t handled;  // 0 => fail closed to native librime.
  int32_t mode;
  int32_t dp_layout;
  uint8_t allowed_packs;
} SyImeSchemaRoute;

typedef struct SyImeConfig {
  const char* schema_id;
  int32_t mode;
  int32_t dp_layout;
  uint32_t fuzzy_flags;
  uint8_t allowed_packs;
  int32_t enable_typo;
  int32_t enable_abbrev;
  int32_t enable_csw;
  int32_t enable_jyutping_forgiving;
  int32_t privacy_guard;
  float lm_weight;
} SyImeConfig;

typedef struct SyImeCandidate {
  const char* text;
  const char* canonical_syllables;  // Space-separated canonical syllables.
  uint16_t span_start;
  uint16_t span_end;
  float score;
  uint8_t is_sentence;
  uint8_t is_english;
  uint8_t is_csw;
  uint8_t is_user_word;
  uint8_t is_typo_repaired;
} SyImeCandidate;

typedef struct SyImeRailItem {
  const char* spelling;
  uint16_t syllable_id;
  uint16_t span_start;
  uint16_t span_end;
  uint8_t is_exact;
  uint8_t is_fuzzy;
} SyImeRailItem;

typedef struct SyImeSnapshot {
  uint64_t generation;
  uint8_t lm_rescored;
  const char* preedit;
  const char* committed_prefix;
  const char* raw_input;
  const char* commit_text;
  size_t cursor_pos;
  uint8_t allowed_packs;
  uint8_t has_more;
  size_t total_loaded;

  SyImeCandidate* candidates;
  size_t candidate_count;

  SyImeRailItem* rail_locked;
  size_t rail_locked_count;

  SyImeRailItem* rail_options;
  size_t rail_options_count;

  void* internal_arena;  // Owned heap arena; freed by syime_snapshot_free.
} SyImeSnapshot;

// The scorer receives the languages enabled for the active scheme.
typedef void (*SyImeScorerFn)(void* user_data,
                              const char* context_left,
                              uint8_t allowed_packs,
                              const char* const* candidates,
                              size_t candidate_count,
                              float* out_scores);

// Routes schema_id to songyan_ime or returns 0 (fail closed to librime).
int32_t syime_route_schema(const char* schema_id,
                           int32_t is_t9_layout,
                           SyImeSchemaRoute* out_route);

// Lifecycle.
SyImeEngine* syime_create_in_memory(void);
void syime_destroy(SyImeEngine* engine);

// Live librime session and neural LM attachment (returns 1 on success, 0 fail-closed
// when compiled without SONGYAN_IME_WITH_RIME / SONGYAN_IME_WITH_SYLM or when the active
// RIME schema is a non-Songyan third-party schema).
int32_t syime_bind_rime_session(SyImeEngine* engine,
                                uintptr_t rime_session_id,
                                int32_t is_t9_layout);
// Refreshes OpenCC script, emoji, csw, typo, date, and privacy options from a live
// Rime session without clearing the active composing buffer.
int32_t syime_refresh_rime_options(SyImeEngine* engine,
                                   uintptr_t rime_session_id);
int32_t syime_attach_sylm_session(SyImeEngine* engine, void* sylm_session_ptr);
char* syime_copy_voice_choices_json(SyImeEngine* engine, uintptr_t lookup_session,
                                    const char* text_utf8,
                                    int32_t start_utf16, int32_t end_utf16, int32_t max_results);

int32_t syime_predict_next(SyImeEngine* engine,
                           size_t max_results,
                           char* out_newline_utf8,
                           size_t out_buf_bytes);

// Configuration & lexicon helpers (for host tests / standalone loading).
int32_t syime_configure_schema(SyImeEngine* engine,
                               const char* schema_id,
                               int32_t is_t9_layout);
void syime_set_config(SyImeEngine* engine, const SyImeConfig* config);
void syime_set_privacy(SyImeEngine* engine, int32_t enabled);
void syime_set_context_left(SyImeEngine* engine, const char* context_left);
// The effective window belongs to the engine and is valid until its next mutation.
const char* syime_sync_context_left(SyImeEngine* engine, const char* utf8, size_t length);
void syime_set_scorer_callback(SyImeEngine* engine,
                               SyImeScorerFn fn,
                               void* user_data);

// In-memory lexicon population helpers (no-op for RimeTableLexicon).
int32_t syime_add_memory_word(SyImeEngine* engine,
                              int32_t mode,
                              const char* space_sep_syllables,
                              const char* text,
                              float log_prob);
int32_t syime_add_memory_english(SyImeEngine* engine,
                                 const char* text,
                                 float log_prob);

// Pure state-transition input actions.
int32_t syime_input_key(SyImeEngine* engine, char ch, float dx, float dy);
int32_t syime_backspace(SyImeEngine* engine);
void syime_clear(SyImeEngine* engine);
int32_t syime_move_cursor(SyImeEngine* engine, size_t pos);

int32_t syime_lock_syllable(SyImeEngine* engine,
                            const char* spelling,
                            uint16_t span_start,
                            uint16_t span_end);
int32_t syime_unlock_last(SyImeEngine* engine);
void syime_clear_locks(SyImeEngine* engine);

int32_t syime_select_candidate(SyImeEngine* engine, size_t candidate_index);
int32_t syime_delete_candidate(SyImeEngine* engine, size_t candidate_index);

// Lock-free atomic generation helpers (safe to call from key-input thread to
// cancel in-flight Stage 2 neural rescoring immediately on rapid typing bursts).
uint64_t syime_current_generation(const SyImeEngine* engine);
uint64_t syime_bump_generation_hint(SyImeEngine* engine);

// Stage 1 — Fast Lattice + Lexicon + UserDB + CSW snapshot (<0.5 ms p95, ZERO LM wait).
int32_t syime_get_snapshot_fast(SyImeEngine* engine,
                                size_t offset,
                                size_t limit,
                                SyImeSnapshot* out_snapshot);

// Stage 2 — Generation-guarded LM rescore. Checks current generation before AND
// after neural scoring; returns 1 and populates out_snapshot (lm_rescored=1) ONLY if
// expected_generation is still current, else returns 0 immediately (0 ms wasted).
int32_t syime_rescore_if_current(SyImeEngine* engine,
                                 uint64_t expected_generation,
                                 size_t offset,
                                 size_t limit,
                                 SyImeSnapshot* out_snapshot);

// Convenience synchronous Stage 1 + Stage 2 snapshot. Caller must call syime_snapshot_free.
int32_t syime_get_snapshot(SyImeEngine* engine,
                           size_t offset,
                           size_t limit,
                           SyImeSnapshot* out_snapshot);
void syime_snapshot_free(SyImeSnapshot* snapshot);

#ifdef __cplusplus
}
#endif

#endif  // SONGYAN_IME_BRIDGE_H_
