// SPDX-License-Identifier: GPL-3.0-only
#pragma once

#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

#pragma GCC visibility push(default)

typedef struct sy_voice sy_voice;
/* ending is a SYASR_ENDING value: 0 drops closing punctuation, 1 keeps it on long text, 2 keeps it. */
sy_voice* sy_voice_open(const char* folder, int polish, int spaced, int ending, int keyboard,
                        int (*cancelled)(void*), int* status_out);
int sy_voice_has_editor(const sy_voice* voice);
void sy_voice_close(sy_voice* voice);
void sy_voice_enable_review(sy_voice* voice);
int sy_voice_append(sy_voice* voice, const uint8_t* bytes, size_t size);
int sy_voice_preview(sy_voice* voice, char* text, size_t capacity, int (*stop)(void*, uint32_t), void* context);
int sy_voice_finish(sy_voice* voice, char* text, size_t capacity);
/* The display form used for drafts and final text, for wording that comes from elsewhere. */
size_t sy_voice_format(const char* text, int spaced, char* out, size_t capacity);
int sy_voice_review(sy_voice* voice, const char* text, size_t length, char* json, size_t capacity);

#pragma GCC visibility pop

#ifdef __cplusplus
}
#endif
