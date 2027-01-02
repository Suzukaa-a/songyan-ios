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

#ifdef __cplusplus
}
#endif

#endif // SONGYAN_ASR_H
