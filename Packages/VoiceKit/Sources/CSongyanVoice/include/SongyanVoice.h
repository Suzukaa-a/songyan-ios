// SPDX-License-Identifier: GPL-3.0-only
#pragma once

#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

#pragma GCC visibility push(default)

typedef struct sy_voice sy_voice;
sy_voice* sy_voice_open(const char* folder, int polish, int keyboard, int (*cancelled)(void*));
void sy_voice_close(sy_voice* voice);
void sy_voice_enable_review(sy_voice* voice);
int sy_voice_append(sy_voice* voice, const uint8_t* bytes, size_t size);
int sy_voice_preview(sy_voice* voice, char* text, size_t capacity, int (*stop)(void*, uint32_t), void* context);
int sy_voice_finish(sy_voice* voice, char* text, size_t capacity);
int sy_voice_review(sy_voice* voice, const char* text, size_t length, char* json, size_t capacity);

#pragma GCC visibility pop

#ifdef __cplusplus
}
#endif
