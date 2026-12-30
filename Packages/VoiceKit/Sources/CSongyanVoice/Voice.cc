// SPDX-License-Identifier: GPL-3.0-only
#include "SongyanVoice.h"
#include "songyan_asr.h"
#include "songyan_dictation.h"
#include <cstdio>
#include <cstring>
#include <memory>
#include <new>
#include <string>
#include <vector>

struct sy_voice {
  sym_aed* model = nullptr;
  sym_recording* take = nullptr;
  bool keyboard = false;
  bool review = false;
  bool spaced = false;
  int ending = SYASR_ENDING_ON;
  int (*cancelled)(void*) = nullptr;
  syasr_postproc_t* editor = nullptr;

  ~sy_voice() {
    if (editor) syasr_postproc_close(editor);
    sym_recording_close(take);
    sym_aed_close(model);
  }

  // Drafts and final text share one form, so nothing changes shape on release.
  int show(char* text, int n, size_t capacity) const {
    text[n] = 0;
    std::vector<char> shown(capacity);
    const auto bytes = syasr_format_dictation(text, spaced, shown.data(), capacity);
    if (bytes < capacity - 1) {
      std::memcpy(text, shown.data(), bytes);
      n = int(bytes);
    }
    return int(syasr_trim_ending(text, size_t(n), ending));
  }
};

extern "C" sy_voice* sy_voice_open(const char* folder, int polish, int spaced, int ending, int keyboard,
                                  int (*cancelled)(void*), int* status_out) {
  auto set_status = [status_out](int rc) {
    if (status_out) *status_out = rc;
  };
  set_status(SYM_INVALID);
  if (!folder) return nullptr;
  try {
    std::string dir(folder);
    auto voice = std::make_unique<sy_voice>();
    int rc = sym_aed_open((dir + "/mandarin.syad").c_str(), &voice->model);
    if (rc != SYM_OK) {
      set_status(rc);
      return nullptr;
    }
    rc = sym_aed_attach_activity(voice->model, (dir + "/voice.syav").c_str());
    if (rc != SYM_OK) {
      set_status(rc);
      return nullptr;
    }
    voice->cancelled = cancelled;
    sym_aed_set_cancel_check(voice->model, cancelled, nullptr);
    voice->keyboard = keyboard != 0;
    voice->spaced = spaced != 0;
    voice->ending = ending;
    if (polish) {
      char error[128]{};
      voice->editor = syasr_postproc_open((dir + "/voice.sypost").c_str(), error, sizeof(error));
      if (!voice->editor) {
        // Optional post-processor failed to open: continue with unpolished dictation.
        std::fprintf(stderr, "songyan_voice: voice.sypost unavailable (%s), continuing unpolished\n", error);
      }
    }
    set_status(SYM_OK);
    return voice.release();
  } catch (const std::bad_alloc&) {
    set_status(SYM_MEMORY);
    return nullptr;
  } catch (...) {
    set_status(SYM_INVALID);
    return nullptr;
  }
}

extern "C" int sy_voice_has_editor(const sy_voice* voice) { return voice && voice->editor ? 1 : 0; }

extern "C" void sy_voice_close(sy_voice* voice) { delete voice; }

extern "C" void sy_voice_enable_review(sy_voice* voice) { voice->review = true; }

extern "C" size_t sy_voice_format(const char* text, int spaced, char* out, size_t capacity) {
  return syasr_format_dictation(text, spaced, out, capacity);
}

extern "C" int sy_voice_review(sy_voice* voice, const char* text, size_t length, char* json,
                                size_t capacity) {
  return sym_recording_review(voice->take, text, length, json, capacity);
}

extern "C" int sy_voice_append(sy_voice* voice, const uint8_t* bytes, size_t size) try {
  if (!voice->take) {
    // The model opens on touch-down, while the typing cache is still live.
    // Size the take on the first frame after the keyboard has released it.
    // Leave room for the S decoder and UI under the 64 MiB budget. Long
    // 10/8/7 s windows add about 10/8/7 MiB including temporary buffers.
    // Keep the window fixed for this recording, regardless of packet sizes.
    // Long English windows read better but take about 22 MiB.
    constexpr uint64_t mib = 1024 * 1024;
    const auto used = voice->keyboard ? syasr_get_process_footprint_bytes() : 0;
    const uint32_t seconds = used >= 57 * mib ? 6 : used >= 55 * mib ? 7 : used >= 53 * mib ? 8 : 10;
    const int rc = used <= 40 * mib ? sym_recording_open(voice->model, nullptr, &voice->take)
                                    : sym_recording_open_windowed(voice->model, seconds, &voice->take);
    if (rc != SYM_OK) return rc;
    if (voice->review) sym_recording_enable_review(voice->take);
  }
  return sym_recording_append(voice->take, bytes, size);
} catch (const std::bad_alloc&) {
  return SYM_MEMORY;
} catch (...) {
  return SYM_INVALID;
}

extern "C" int sy_voice_preview(sy_voice* voice, char* text, size_t capacity,
                                int (*stop)(void*, uint32_t), void* context) try {
  // Only the serial recognition worker invokes the callback, while
  // this preview owns the recording. A zero deadline marks a draft.
  struct Request {
    sym_recording* take;
    int (*stop)(void*, uint32_t);
    void* context;
  } request{voice->take, stop, context};
  sym_aed_set_cancel_check(voice->model, [](void* opaque) -> int {
    const auto& r = *static_cast<const Request*>(opaque);
    return r.stop && r.stop(r.context, sym_recording_required_samples(r.take));
  }, &request);
  const int n = sym_recording_preview(voice->take, text, capacity - 1);
  sym_aed_set_cancel_check(voice->model, voice->cancelled, nullptr);
  return n > 0 ? voice->show(text, n, capacity) : n;
} catch (...) {
  sym_aed_set_cancel_check(voice->model, voice->cancelled, nullptr);
  return -1;
}

extern "C" int sy_voice_finish(sy_voice* voice, char* text, size_t capacity) {
  try {
    if (!voice->take) return 0;
    int n = sym_recording_finish(voice->take, text, capacity - 1);
    if (n < 0) return n;
    if (n && voice->editor) {
      text[n] = 0;
      std::vector<char> edited(capacity);
      auto bytes = syasr_postproc_apply(nullptr, voice->editor, text, edited.data(), capacity);
      if (bytes && bytes < capacity - 1) {
        std::memcpy(text, edited.data(), bytes);
        n = int(bytes);
      }
    }
    return n ? voice->show(text, n, capacity) : 0;
  } catch (const std::bad_alloc&) {
    return SYM_MEMORY;
  } catch (...) {
    return SYM_INVALID;
  }
}
