// SPDX-License-Identifier: GPL-3.0-only
// Zero-dependency C ABI for SongyanASR (.syasr v1) on-device streaming speech recognition.
// Designed for static linking into songyan-android (libsongyan_asr.so) and songyan-ios.

#ifndef SONGYAN_ASR_H
#define SONGYAN_ASR_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct syasr_model syasr_model_t;
typedef struct syasr_session syasr_session_t;
typedef struct syasr_postproc syasr_postproc_t;

typedef enum syasr_mode {
  SYASR_MODE_SMOOTH = 0,   // Spoken-to-clean: disfluency removal, self-repair, ITN, punct
  SYASR_MODE_VERBATIM = 1, // Literal transcript (instant KV-cache rollback switch)
} syasr_mode_t;

typedef enum syasr_event_kind {
  SYASR_EVENT_NONE = 0,
  SYASR_EVENT_PARTIAL_DRAFT = 1,   // Fast Aux-CTC streaming draft (<350 ms)
  SYASR_EVENT_CLAUSE_POLISHED = 2, // Decoder-polished clause committed at VAD boundary
  SYASR_EVENT_SPEECH_START = 3,
  SYASR_EVENT_SPEECH_END = 4,
} syasr_event_kind_t;

typedef struct syasr_model_info {
  uint32_t version;
  uint32_t tier; // 0=S, 1=M, 2=L
  uint32_t flags;
  uint32_t n_mels;
  uint32_t chunk_tokens;
  uint32_t lookahead_tokens;
  uint32_t enc_layers;
  uint32_t enc_dim;
  uint32_t dec_layers;
  uint32_t dec_dim;
  uint32_t vocab_size;
  uint64_t file_size_bytes;
} syasr_model_info_t;

typedef struct syasr_stream_result {
  syasr_event_kind_t kind;
  float rms_level; // Normalized [0.0, 1.0] instantaneous audio level for UI waveform
  int vad_active;  // 1 while speech is detected
  size_t text_len; // UTF-8 byte length written into caller buffer (excluding NUL)
} syasr_stream_result_t;

// Open a .syasr v1 file via read-only mmap. Returns NULL on validation error.
syasr_model_t* syasr_model_open(const char* path, char* err_buf, size_t err_cap);
void syasr_model_close(syasr_model_t* model);
int syasr_model_get_info(const syasr_model_t* model, syasr_model_info_t* out_info);

// Create a streaming recognition session bound to a loaded model.
syasr_session_t* syasr_session_create(const syasr_model_t* model, int num_threads);
void syasr_session_destroy(syasr_session_t* session);

// Begin a new utterance with optional host context/hotwords (NULL/empty in privacy fields).
int syasr_session_begin(syasr_session_t* session, const char* context_utf8, syasr_mode_t mode);

// Update the utterance context/hotwords before syasr_session_finish() (e.g., draft-matched hotwords).
void syasr_session_set_context(syasr_session_t* session, const char* context_utf8);

// Configure hotwords / user-lexicon terms (comma/newline-separated UTF-8) for acoustic-gated
// Trie shallow fusion during decoding. Pass "" or NULL to clear.
void syasr_session_set_hotwords(syasr_session_t* session, const char* hotwords_csv_utf8);

// Feed 16 kHz mono signed 16-bit PCM samples (typically 160 ms = 2560 samples).
// Writes UTF-8 partial or polished clause text into out_text (always NUL-terminated).
int syasr_session_feed_pcm(
    syasr_session_t* session,
    const int16_t* pcm16,
    size_t num_samples,
    char* out_text,
    size_t out_cap,
    syasr_stream_result_t* out_res);

// Finish the active utterance, flush remaining audio chunks, and emit the final polished text.
int syasr_session_finish(
    syasr_session_t* session,
    char* out_text,
    size_t out_cap,
    size_t* out_len);

// Re-decode the last completed utterance in the alternate mode (<smooth> <-> <verbatim>)
// using KV-cache pointer rollback without re-encoding the audio.
int syasr_session_rerun_mode(
    syasr_session_t* session,
    syasr_mode_t new_mode,
    char* out_text,
    size_t out_cap,
    size_t* out_len);

// Immediately release temporary KV/audio buffers (e.g., on Android onTrimMemory or iOS Jetsam guard).
void syasr_session_trim_memory(syasr_session_t* session);

// Enable or disable low-memory / Jetsam-safe mode (e.g., iOS KeyboardExtension).
// When enabled (non-zero): uses Q8_G32 KV-cache (~47% smaller KV footprint),
// 32-token prefill tiles, and aggressive page reclamation between encoder & decoder.
void syasr_session_set_low_memory(syasr_session_t* session, int enabled);

// Query current process physical memory footprint in bytes
// (XNU task_vm_info phys_footprint on Apple platforms; /proc/self/statm RSS on Linux; 0 if unavailable).
uint64_t syasr_get_process_footprint_bytes(void);

// The v2 character tagger stores its own vocabulary. V1 uses the ASR tokenizer.
syasr_postproc_t* syasr_postproc_open(const char* path, char* err_buf, size_t err_cap);
void syasr_postproc_close(syasr_postproc_t* pp);
int syasr_session_set_postproc(syasr_session_t* session, const syasr_postproc_t* pp);
// Pass model=NULL for standalone v2 editing. Passing pp=NULL runs only the text rules.
size_t syasr_postproc_apply(
    const syasr_model_t* model,
    const syasr_postproc_t* pp,
    const char* input_utf8,
    char* out_utf8,
    size_t out_cap);

// The form dictated text is shown in, for drafts and final text alike. Letters read out one by one
// become capitals (usb -> USB, x y z -> X Y Z). Text with any Chinese in it also gets Chinese
// punctuation throughout and no spaces around English, or one on each side when spaced is nonzero.
// Text without Chinese keeps its punctuation and spaces.
size_t syasr_format_dictation(const char* input_utf8, int spaced, char* out_utf8, size_t out_cap);

// Whether dictated text keeps the punctuation at its very end. Marks inside the text always stay.
#define SYASR_ENDING_OFF 0
#define SYASR_ENDING_LONG 1  // Only when the text has more than 15 Chinese characters and words.
#define SYASR_ENDING_ON 2
// Removes the closing marks the setting leaves out, in place, and returns the new length.
size_t syasr_trim_ending(char* text_utf8, size_t length, int ending);

// Per-token acoustic confidence and Top-3 alternatives captured during final ASR decoding.
// Enables zero-hallucination downstream LM/grammar surgical correction (e.g., Songyan .sylm + .sygr)
// strictly gated on acoustically uncertain spans.
typedef struct syasr_token_conf {
  int32_t byte_offset;     // UTF-8 byte offset in final emitted text (-1 if unaligned after ITN)
  int32_t byte_len;        // UTF-8 byte length in final emitted text
  int32_t top1_id;
  float margin_top1_top2;  // Exact logit1 - logit2 (higher = more confident)
  float alt1_delta_logit;  // Exact logit2 - logit1 (<= 0.0f)
  float alt2_delta_logit;  // Exact logit3 - logit1 (<= 0.0f)
  char top1_text[32];
  char alt1_text[32];
  char alt2_text[32];
} syasr_token_conf_t;

// Query per-token acoustic confidence entries from the last completed utterance.
// Pass out=NULL to query the total count without copying.
size_t syasr_session_get_last_token_conf(
    const syasr_session_t* session,
    syasr_token_conf_t* out,
    size_t max_items);

// Full-sentence alternative hypothesis produced by uncertainty-triggered sparse N-best decoding.
typedef struct syasr_nbest_hyp {
  char text[1024];
  float asr_logprob;   // Sum of calibrated step log-probabilities (<= 0.0f)
  int32_t token_count;
} syasr_nbest_hyp_t;

// Query deduplicated N-best hypotheses from the last completed utterance.
// Index 0 is always the primary hypothesis. Pass out=NULL to query total count.
size_t syasr_session_get_nbest(
    const syasr_session_t* session,
    syasr_nbest_hyp_t* out,
    size_t max_items);

// Host-provided batched LM sentence scorer (e.g., Songyan IME's sylm_score_candidates + .sygr).
// Scores `count` sentences in one shared-KV-prefix pass and writes non-length-normalized log-scores
// into `out_scores[0..count-1]`. Returns 0 on success.
typedef int (*syasr_lm_score_batch_fn)(
    void* user_data,
    const char* context_utf8,
    const char* const* sentences_utf8,
    size_t count,
    float* out_scores);

// Optional host-provided known-word check (e.g., .sygr unigram/bigram + user Rime dictionary).
// Returns non-zero if `word_utf8` is a known valid word.
typedef int (*syasr_known_word_fn)(
    void* user_data,
    const char* word_utf8);

// Optional host-provided phonetic/homophone candidate enumerator (Pinyin / Jyutping / user lexicon).
// Writes NUL-separated UTF-8 candidates into `out_buf` (terminated by double-NUL) and returns count.
typedef size_t (*syasr_homophone_fn)(
    void* user_data,
    const char* span_utf8,
    int is_cantonese,
    char* out_buf,
    size_t out_cap);

// Optional host-provided local N-gram grammar scorer (e.g., Songyan IME's sygr_query).
// Returns log-probability of `word_utf8` given `prev_utf8` (e.g. -14.0 for OOV).
typedef float (*syasr_span_grammar_fn)(
    void* user_data,
    const char* prev_utf8,
    const char* word_utf8);

// Optional host-provided zero-cost per-character conditional log-probability profile
// (e.g., SongyanLM's sylm_score_token_profile() reading from cand_pool KV-cache, <0.05 ms).
// Writes logP(c_i | ctx, c_<i) for each UTF-8 codepoint of `sentence_utf8` into `out_char_scores`
// and returns the number of codepoints written (<= max_chars), or <= 0 if unavailable.
typedef int (*syasr_char_profile_fn)(
    void* user_data,
    const char* context_utf8,
    const char* sentence_utf8,
    float* out_char_scores,
    size_t max_chars);

// Optional host-provided phonetic/homophone equivalence check (same syllable or fuzzy confusable).
// Returns: 2 = exact homophone (same Pinyin/Jyutping ignoring tone),
//          1 = fuzzy near-homophone (e.g., n/l, zh/z, ch/c, sh/s, in/ing, en/eng, an/ang, f/h),
//          0 = phonetically unrelated.
typedef int (*syasr_phonetic_match_fn)(
    void* user_data,
    const char* span_a_utf8,
    const char* span_b_utf8,
    int is_cantonese);

// Optional host-provided KV-cached constrained span beam search (e.g., SongyanLM's sylm_patch_span()).
// Reuses `prefix_utf8` KV-cache (0 forward passes on cache hit) and jointly searches 1..4 char
// phonetic combinations for `span_utf8` given `suffix_utf8` and optional per-position ASR alt chars.
// Writes NUL-separated candidate replacement spans (NOT full sentences) into `out_buf`
// (terminated by double-NUL) and returns candidate count.
typedef size_t (*syasr_patch_span_fn)(
    void* user_data,
    const char* context_utf8,
    const char* prefix_utf8,
    const char* span_utf8,
    const char* suffix_utf8,
    const char* const* asr_alt_chars_per_pos,
    int is_cantonese,
    char* out_buf,
    size_t out_cap);

typedef struct syasr_corrector_hooks {
  void* user_data;
  syasr_lm_score_batch_fn score_batch;
  syasr_known_word_fn is_known_word;          // optional
  syasr_homophone_fn get_homophones;          // optional (still uses ASR Top-3 acoustic alts + hotwords)
  syasr_span_grammar_fn score_span_grammar;   // optional (.sygr local span synergy)
  syasr_char_profile_fn score_char_profile;   // optional (Mode 5a zero-cost surprise profile)
  syasr_phonetic_match_fn phonetic_match;     // optional (homophone-aware acoustic weighting)
  syasr_patch_span_fn patch_span;             // optional (Mode 5b KV-cached constrained span beam search)
} syasr_corrector_hooks_t;

typedef struct syasr_corrector_config {
  float confident_margin;          // Skip acoustic trigger when margin_top1_top2 >= this (default 2.4f)
  float max_alt_delta_logit;       // Consider ASR alt2/alt3 if delta_logit >= -this (default 3.8f)
  float acoustic_weight;           // Weight of non-homophone acoustic delta_logit vs LM gain (default 0.45f)
  float homophone_acoustic_weight; // Gentler weight when ASR alt is an exact homophone (default 0.20f)
  float grammar_weight;            // Weight of local bi-directional .sygr span delta (default 0.30f)
  float min_asr_alt_gain;          // Min joint gain for ASR's own Top-2/3 acoustic alt (default 0.90f)
  float min_homophone_gain;        // Min joint gain for dictionary/beam homophone (default 2.20f)
  float known_word_extra_margin;   // Extra gain when original multi-char span is known (default 2.0f)
  float hotword_bonus;             // Prior bonus when edit creates an explicit user hotword (default 3.8f)
  float surprise_char_threshold;   // Mode 5a char logP trigger for overconfident Mandarin ASR (default -7.4f; 0=off)
  float min_surprise_gain;         // Strict anti-hijack gain for Mode 5a surprise-only edits (default 4.6f)
  int right_context_chars;         // Local right-context window in UTF-8 chars for zero-eviction KV-cache (default 8)
  int max_edits;                   // Maximum surgical edits per utterance (default 3)
} syasr_corrector_config_t;

void syasr_corrector_default_config(syasr_corrector_config_t* out_cfg);

// Apply acoustic-confidence-gated surgical correction to ASR output via host LM/grammar/lexicon hooks.
// Returns UTF-8 byte length written to out_utf8 (excluding NUL).
size_t syasr_apply_lm_correction(
    const char* asr_utf8,
    const syasr_token_conf_t* token_confs,
    size_t token_conf_count,
    const char* host_context_utf8,
    const char* hotwords_csv_utf8,
    const syasr_corrector_hooks_t* hooks,
    const syasr_corrector_config_t* cfg,
    char* out_utf8,
    size_t out_cap,
    int* out_num_edits);

// Extended LM correction that first jointly rescores sparse ASR N-best hypotheses with the host LM
// + hotwords/user-lexicon prior before running span-level surgical correction and CSW ASCII rescue.
size_t syasr_apply_lm_correction_nbest(
    const char* asr_utf8,
    const syasr_token_conf_t* token_confs,
    size_t token_conf_count,
    const syasr_nbest_hyp_t* nbest,
    size_t nbest_count,
    const char* host_context_utf8,
    const char* hotwords_csv_utf8,
    const syasr_corrector_hooks_t* hooks,
    const syasr_corrector_config_t* cfg,
    char* out_utf8,
    size_t out_cap,
    int* out_num_edits);

#ifdef __cplusplus
}
#endif

#endif // SONGYAN_ASR_H
