// SPDX-License-Identifier: GPL-3.0-only
// Zero-dependency C++20 + ARM NEON mmap runtime for SongyanASR (.syasr v1).
// Implements exact Whisper/Qwen3 128-bin Log-Mel, 3x Conv2D FP16 subsampler,
// Block-Causal AuT Encoder + tied Aux-CTC streaming draft, Compact GQA Decoder
// (RMSNorm + QK-Norm + RoPE + SwiGLU + 4bg32 split-half NEON + KV rollback),
// and embedded ByteLevel BPE tokenizer.

#include "songyan_asr.h"

#include <algorithm>
#include <array>
#include <atomic>
#include <cctype>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <functional>
#include <limits>
#include <memory>
#include <mutex>
#include <span>
#include <string>
#include <string_view>
#include <thread>
#include <unordered_map>
#include <unordered_set>
#include <utility>
#include <vector>

#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#if defined(__APPLE__)
#include <mach/mach.h>
#include <malloc/malloc.h>
#endif

#if defined(__ARM_NEON)
#include <arm_neon.h>
#endif

#if defined(__aarch64__) && defined(__linux__)
#include <sys/auxv.h>
#ifndef HWCAP_ASIMDDP
#define HWCAP_ASIMDDP (1UL << 20)
#endif
#elif defined(__aarch64__) && defined(__APPLE__)
#include <sys/sysctl.h>
#endif
// The generic Android and iOS targets predate SDOT, while nearly every phone in use has it.
#if defined(__aarch64__) && (defined(__linux__) || defined(__APPLE__)) && !defined(__ARM_FEATURE_DOTPROD)
#define SYASR_RUNTIME_DOTPROD 1
#endif

namespace {

// Anonymous mmap-backed buffer that returns dirty pages directly to the OS kernel (XNU/Linux)
// on release/destruction, bypassing Darwin libmalloc magazine retention for iOS Jetsam safety.
template <typename T>
class MmapBuf {
 public:
  MmapBuf() = default;
  explicit MmapBuf(size_t count) { resize(count); }
  ~MmapBuf() { release(); }

  MmapBuf(const MmapBuf&) = delete;
  MmapBuf& operator=(const MmapBuf&) = delete;

  MmapBuf(MmapBuf&& o) noexcept
      : ptr_(o.ptr_), count_(o.count_), cap_bytes_(o.cap_bytes_), is_mmap_(o.is_mmap_) {
    o.ptr_ = nullptr;
    o.count_ = 0;
    o.cap_bytes_ = 0;
    o.is_mmap_ = false;
  }
  MmapBuf& operator=(MmapBuf&& o) noexcept {
    if (this != &o) {
      release();
      ptr_ = o.ptr_;
      count_ = o.count_;
      cap_bytes_ = o.cap_bytes_;
      is_mmap_ = o.is_mmap_;
      o.ptr_ = nullptr;
      o.count_ = 0;
      o.cap_bytes_ = 0;
      o.is_mmap_ = false;
    }
    return *this;
  }

  void resize(size_t count) {
    if (count == 0) {
      count_ = 0;
      return;
    }
    const size_t need_bytes = count * sizeof(T);
    if (need_bytes <= cap_bytes_ && ptr_ != nullptr) {
      count_ = count;
      return;
    }
    T* old_ptr = ptr_;
    const size_t old_count = count_;
    const size_t old_cap = cap_bytes_;
    const bool old_mmap = is_mmap_;

    T* new_ptr = nullptr;
    size_t new_cap = 0;
    bool new_mmap = false;
    constexpr size_t kMmapThreshold = 64 * 1024;
    if (need_bytes >= kMmapThreshold) {
      const size_t page_sz = 16384; // Safe multiple of both 4 KB and 16 KB (Apple Silicon/Android) pages
      new_cap = ((need_bytes + page_sz - 1) / page_sz) * page_sz;
      void* p = mmap(nullptr, new_cap, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
      if (p != MAP_FAILED) {
        new_ptr = static_cast<T*>(p);
        new_mmap = true;
      }
    }
    if (!new_ptr) {
      new_cap = need_bytes;
      new_ptr = static_cast<T*>(std::calloc(1, need_bytes));
      new_mmap = false;
    }
    if (old_ptr && old_count > 0 && new_ptr) {
      std::memcpy(new_ptr, old_ptr, std::min(old_count, count) * sizeof(T));
    }
    if (old_ptr) {
      if (old_mmap) munmap(old_ptr, old_cap);
      else std::free(old_ptr);
    }
    ptr_ = new_ptr;
    count_ = new_ptr ? count : 0;
    cap_bytes_ = new_ptr ? new_cap : 0;
    is_mmap_ = new_mmap;
  }

  void assign_zero(size_t count) {
    resize(count);
    if (ptr_ && count > 0) {
      std::memset(ptr_, 0, count * sizeof(T));
    }
  }

  void release() {
    if (ptr_) {
      if (is_mmap_) munmap(ptr_, cap_bytes_);
      else std::free(ptr_);
    }
    ptr_ = nullptr;
    count_ = 0;
    cap_bytes_ = 0;
    is_mmap_ = false;
  }

  T* data() { return ptr_; }
  const T* data() const { return ptr_; }
  size_t size() const { return count_; }
  bool empty() const { return count_ == 0; }
  T& operator[](size_t i) { return ptr_[i]; }
  const T& operator[](size_t i) const { return ptr_[i]; }

 private:
  T* ptr_ = nullptr;
  size_t count_ = 0;
  size_t cap_bytes_ = 0;
  bool is_mmap_ = false;
};

inline void purge_platform_memory() {
#if defined(__APPLE__)
  vm_address_t* zones = nullptr;
  unsigned int count = 0;
  if (malloc_get_all_zones(mach_task_self(), nullptr, &zones, &count) == KERN_SUCCESS && zones) {
    for (unsigned int i = 0; i < count; ++i) {
      malloc_zone_pressure_relief(reinterpret_cast<malloc_zone_t*>(zones[i]), 0);
    }
  } else {
    malloc_zone_pressure_relief(nullptr, 0);
  }
#endif
}

inline uint64_t query_process_footprint_bytes() {
#if defined(__APPLE__)
  task_vm_info_data_t info{};
  mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
  if (task_info(mach_task_self(), TASK_VM_INFO, reinterpret_cast<task_info_t>(&info), &count) == KERN_SUCCESS) {
    return static_cast<uint64_t>(info.phys_footprint);
  }
  return 0;
#elif defined(__linux__)
  FILE* f = std::fopen("/proc/self/statm", "r");
  if (!f) return 0;
  unsigned long long size_pages = 0, resident_pages = 0;
  int ok = std::fscanf(f, "%llu %llu", &size_pages, &resident_pages);
  std::fclose(f);
  if (ok == 2) {
    long ps = sysconf(_SC_PAGESIZE);
    if (ps > 0) return static_cast<uint64_t>(resident_pages) * static_cast<uint64_t>(ps);
  }
  return 0;
#else
  return 0;
#endif
}

constexpr size_t kHeaderSize = 256;
constexpr uint32_t kExpectedVersion = 1;
constexpr uint32_t kFlagHadamardG32 = 1u << 4;
constexpr uint32_t kFlagDualWindow = 1u << 5;
constexpr int kSampleRate = 16000;
constexpr int kFftSize = 400;   // 25 ms window (exact Whisper/Qwen3 n_fft=400)
constexpr int kHopLength = 160; // 10 ms hop (100 Hz)
constexpr int kNumBins = kFftSize / 2 + 1; // 201 frequency bins
constexpr float kPi = 3.14159265358979323846f;

constexpr int32_t kTokPad = 0;
constexpr int32_t kTokBos = 1;
constexpr int32_t kTokEos = 2;
constexpr int32_t kTokAudioStart = 3;
constexpr int32_t kTokAudioEnd = 4;
constexpr int32_t kTokCtxStart = 5;
constexpr int32_t kTokCtxEnd = 6;
constexpr int32_t kTokSmooth = 7;
constexpr int32_t kTokVerbatim = 8;
constexpr int32_t kTokBlank = 9;

#pragma pack(push, 1)
struct SyasrRawHeader {
  char magic[4];
  uint32_t version;
  uint32_t tier;
  uint32_t flags;
  uint32_t n_mels;
  uint32_t conv_downsample;
  uint32_t chunk_tokens;
  uint32_t lookahead_tokens;
  uint32_t left_window_tokens;
  uint32_t enc_layers;
  uint32_t enc_dim;
  uint32_t enc_heads;
  uint32_t enc_ffn_dim;
  uint32_t ctc_vocab_size;
  uint32_t vocab_size;
  uint32_t dec_layers;
  uint32_t dec_dim;
  uint32_t dec_heads;
  uint32_t dec_kv_heads;
  uint32_t dec_head_dim;
  uint32_t dec_ffn_dim;
  float rope_theta;
  float rms_norm_eps;
  uint64_t tok_off;
  uint64_t tok_len;
  uint64_t vad_off;
  uint64_t vad_len;
  uint64_t weights_off;
  uint64_t weights_len;
  uint64_t index_off;
  uint64_t index_len;
};
#pragma pack(pop)

static_assert(sizeof(SyasrRawHeader) <= kHeaderSize, "SyasrRawHeader exceeds 256 bytes");

void set_err(char* buf, size_t cap, const char* msg) {
  if (!buf || cap == 0) return;
  std::snprintf(buf, cap, "%s", msg ? msg : "unknown error");
}

inline uint16_t fp32_to_fp16(float f) {
#if defined(__aarch64__) && defined(__ARM_FP16_FORMAT_IEEE)
  __fp16 h = static_cast<__fp16>(f);
  uint16_t out;
  std::memcpy(&out, &h, sizeof(out));
  return out;
#else
  uint32_t x;
  std::memcpy(&x, &f, sizeof(x));
  uint32_t sign = (x >> 16) & 0x8000u;
  int32_t exp = static_cast<int32_t>((x >> 23) & 0xFFu) - 127 + 15;
  uint32_t mant = x & 0x007FFFFFu;
  if (exp <= 0) return static_cast<uint16_t>(sign);
  if (exp >= 31) return static_cast<uint16_t>(sign | 0x7C00u);
  return static_cast<uint16_t>(sign | (static_cast<uint32_t>(exp) << 10) | (mant >> 13));
#endif
}

inline float fp16_to_fp32(uint16_t h) {
#if defined(__aarch64__) && defined(__ARM_FP16_FORMAT_IEEE)
  __fp16 f;
  std::memcpy(&f, &h, sizeof(f));
  return static_cast<float>(f);
#else
  uint32_t sign = static_cast<uint32_t>(h >> 15) << 31;
  uint32_t exp = (h >> 10) & 0x1F;
  uint32_t mant = h & 0x3FF;
  uint32_t bits;
  if (exp == 0) {
    if (mant == 0) {
      bits = sign;
    } else {
      exp = 1;
      while ((mant & 0x400) == 0) {
        mant <<= 1;
        --exp;
      }
      mant &= 0x3FF;
      bits = sign | ((exp + (127 - 15)) << 23) | (mant << 13);
    }
  } else if (exp == 31) {
    bits = sign | 0x7F800000u | (mant << 13);
  } else {
    bits = sign | ((exp + (127 - 15)) << 23) | (mant << 13);
  }
  float out;
  std::memcpy(&out, &bits, sizeof(out));
  return out;
#endif
}

inline float gelu_exact(float x) {
  constexpr float kInvSqrt2 = 0.70710678118654752440f;
  return 0.5f * x * (1.0f + std::erff(x * kInvSqrt2));
}

inline float silu_fn(float x) {
  return x / (1.0f + std::exp(-x));
}

// ---------------------------------------------------------------------------
// Minimal zero-dependency JSON parser for tensor_index & HuggingFace tokenizer.json
// ---------------------------------------------------------------------------

struct JsonVal {
  enum Kind { Null, Bool, Num, Str, Arr, Obj } kind = Null;
  bool b = false;
  double num = 0.0;
  std::string str;
  std::vector<JsonVal> arr;
  std::unordered_map<std::string, JsonVal> obj;

  const JsonVal* get(const std::string& k) const {
    if (kind != Obj) return nullptr;
    auto it = obj.find(k);
    return it == obj.end() ? nullptr : &it->second;
  }
};

class JsonParser {
 public:
  explicit JsonParser(std::string_view src) : s_(src) {}

  bool parse(JsonVal& out) {
    skip_ws();
    if (!parse_val(out)) return false;
    skip_ws();
    return true;
  }

 private:
  std::string_view s_;
  size_t pos_ = 0;

  void skip_ws() {
    while (pos_ < s_.size()) {
      char c = s_[pos_];
      if (c == ' ' || c == '\t' || c == '\r' || c == '\n') {
        ++pos_;
      } else {
        break;
      }
    }
  }

  static void append_utf8(std::string& dst, uint32_t cp) {
    if (cp <= 0x7F) {
      dst.push_back(static_cast<char>(cp));
    } else if (cp <= 0x7FF) {
      dst.push_back(static_cast<char>(0xC0 | (cp >> 6)));
      dst.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    } else if (cp <= 0xFFFF) {
      dst.push_back(static_cast<char>(0xE0 | (cp >> 12)));
      dst.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
      dst.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    } else if (cp <= 0x10FFFF) {
      dst.push_back(static_cast<char>(0xF0 | (cp >> 18)));
      dst.push_back(static_cast<char>(0x80 | ((cp >> 12) & 0x3F)));
      dst.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
      dst.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    }
  }

  bool parse_hex4(uint32_t& out) {
    if (pos_ + 4 > s_.size()) return false;
    uint32_t v = 0;
    for (int i = 0; i < 4; ++i) {
      char c = s_[pos_++];
      v <<= 4;
      if (c >= '0' && c <= '9') v |= static_cast<uint32_t>(c - '0');
      else if (c >= 'a' && c <= 'f') v |= static_cast<uint32_t>(c - 'a' + 10);
      else if (c >= 'A' && c <= 'F') v |= static_cast<uint32_t>(c - 'A' + 10);
      else return false;
    }
    out = v;
    return true;
  }

  bool parse_string(std::string& out) {
    if (pos_ >= s_.size() || s_[pos_] != '"') return false;
    ++pos_;
    out.clear();
    while (pos_ < s_.size()) {
      char c = s_[pos_++];
      if (c == '"') return true;
      if (c == '\\') {
        if (pos_ >= s_.size()) return false;
        char e = s_[pos_++];
        switch (e) {
          case '"': out.push_back('"'); break;
          case '\\': out.push_back('\\'); break;
          case '/': out.push_back('/'); break;
          case 'b': out.push_back('\b'); break;
          case 'f': out.push_back('\f'); break;
          case 'n': out.push_back('\n'); break;
          case 'r': out.push_back('\r'); break;
          case 't': out.push_back('\t'); break;
          case 'u': {
            uint32_t cp = 0;
            if (!parse_hex4(cp)) return false;
            if (cp >= 0xD800 && cp <= 0xDBFF && pos_ + 2 <= s_.size() && s_[pos_] == '\\' && s_[pos_ + 1] == 'u') {
              pos_ += 2;
              uint32_t lo = 0;
              if (!parse_hex4(lo)) return false;
              if (lo >= 0xDC00 && lo <= 0xDFFF) {
                cp = 0x10000 + (((cp - 0xD800) << 10) | (lo - 0xDC00));
              }
            }
            append_utf8(out, cp);
            break;
          }
          default: out.push_back(e); break;
        }
      } else {
        out.push_back(c);
      }
    }
    return false;
  }

 public:
  bool parse_int(int64_t& out) {
    skip_ws();
    if (pos_ >= s_.size()) return false;
    bool neg = false;
    if (s_[pos_] == '-') {
      neg = true;
      ++pos_;
    }
    if (pos_ >= s_.size() || s_[pos_] < '0' || s_[pos_] > '9') return false;
    int64_t v = 0;
    while (pos_ < s_.size() && s_[pos_] >= '0' && s_[pos_] <= '9') {
      v = v * 10 + (s_[pos_++] - '0');
    }
    out = neg ? -v : v;
    return true;
  }

  bool skip_val() {
    skip_ws();
    if (pos_ >= s_.size()) return false;
    char c = s_[pos_];
    if (c == '"') {
      ++pos_;
      while (pos_ < s_.size()) {
        char ch = s_[pos_++];
        if (ch == '"') return true;
        if (ch == '\\') {
          if (pos_ >= s_.size()) return false;
          ++pos_;
        }
      }
      return false;
    }
    if (c == '{') {
      ++pos_;
      skip_ws();
      if (pos_ < s_.size() && s_[pos_] == '}') {
        ++pos_;
        return true;
      }
      while (pos_ < s_.size()) {
        if (!skip_val()) return false;
        skip_ws();
        if (pos_ >= s_.size() || s_[pos_] != ':') return false;
        ++pos_;
        if (!skip_val()) return false;
        skip_ws();
        if (pos_ >= s_.size()) return false;
        if (s_[pos_] == '}') {
          ++pos_;
          return true;
        }
        if (s_[pos_] != ',') return false;
        ++pos_;
      }
      return false;
    }
    if (c == '[') {
      ++pos_;
      skip_ws();
      if (pos_ < s_.size() && s_[pos_] == ']') {
        ++pos_;
        return true;
      }
      while (pos_ < s_.size()) {
        if (!skip_val()) return false;
        skip_ws();
        if (pos_ >= s_.size()) return false;
        if (s_[pos_] == ']') {
          ++pos_;
          return true;
        }
        if (s_[pos_] != ',') return false;
        ++pos_;
      }
      return false;
    }
    while (pos_ < s_.size()) {
      char ch = s_[pos_];
      if (ch == ',' || ch == '}' || ch == ']' || ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n') break;
      ++pos_;
    }
    return true;
  }

  size_t pos() const { return pos_; }
  std::string_view view() const { return s_; }
  bool expect_char(char ch) {
    skip_ws();
    if (pos_ < s_.size() && s_[pos_] == ch) {
      ++pos_;
      return true;
    }
    return false;
  }
  bool peek_char(char ch) {
    skip_ws();
    return pos_ < s_.size() && s_[pos_] == ch;
  }
  bool read_string(std::string& out) {
    skip_ws();
    return parse_string(out);
  }

  // An imported file must not be able to exhaust the stack.
  static constexpr int kMaxDepth = 32;

  bool parse_val(JsonVal& out, int depth = 0) {
    skip_ws();
    if (pos_ >= s_.size() || depth > kMaxDepth) return false;
    char c = s_[pos_];
    if (c == '"') {
      out.kind = JsonVal::Str;
      return parse_string(out.str);
    }
    if (c == '{') {
      ++pos_;
      out.kind = JsonVal::Obj;
      skip_ws();
      if (pos_ < s_.size() && s_[pos_] == '}') {
        ++pos_;
        return true;
      }
      while (pos_ < s_.size()) {
        skip_ws();
        std::string key;
        if (!parse_string(key)) return false;
        skip_ws();
        if (pos_ >= s_.size() || s_[pos_] != ':') return false;
        ++pos_;
        JsonVal val;
        if (!parse_val(val, depth + 1)) return false;
        out.obj.emplace(std::move(key), std::move(val));
        skip_ws();
        if (pos_ >= s_.size()) return false;
        if (s_[pos_] == '}') {
          ++pos_;
          return true;
        }
        if (s_[pos_] != ',') return false;
        ++pos_;
      }
      return false;
    }
    if (c == '[') {
      ++pos_;
      out.kind = JsonVal::Arr;
      skip_ws();
      if (pos_ < s_.size() && s_[pos_] == ']') {
        ++pos_;
        return true;
      }
      while (pos_ < s_.size()) {
        JsonVal elem;
        if (!parse_val(elem, depth + 1)) return false;
        out.arr.push_back(std::move(elem));
        skip_ws();
        if (pos_ >= s_.size()) return false;
        if (s_[pos_] == ']') {
          ++pos_;
          return true;
        }
        if (s_[pos_] != ',') return false;
        ++pos_;
      }
      return false;
    }
    if (c == 't' && s_.substr(pos_, 4) == "true") {
      pos_ += 4;
      out.kind = JsonVal::Bool;
      out.b = true;
      return true;
    }
    if (c == 'f' && s_.substr(pos_, 5) == "false") {
      pos_ += 5;
      out.kind = JsonVal::Bool;
      out.b = false;
      return true;
    }
    if (c == 'n' && s_.substr(pos_, 4) == "null") {
      pos_ += 4;
      out.kind = JsonVal::Null;
      return true;
    }
    if (c == '-' || (c >= '0' && c <= '9')) {
      size_t start = pos_;
      if (s_[pos_] == '-') ++pos_;
      while (pos_ < s_.size() && s_[pos_] >= '0' && s_[pos_] <= '9') ++pos_;
      if (pos_ < s_.size() && s_[pos_] == '.') {
        ++pos_;
        while (pos_ < s_.size() && s_[pos_] >= '0' && s_[pos_] <= '9') ++pos_;
      }
      if (pos_ < s_.size() && (s_[pos_] == 'e' || s_[pos_] == 'E')) {
        ++pos_;
        if (pos_ < s_.size() && (s_[pos_] == '+' || s_[pos_] == '-')) ++pos_;
        while (pos_ < s_.size() && s_[pos_] >= '0' && s_[pos_] <= '9') ++pos_;
      }
      std::string tmp(s_.substr(start, pos_ - start));
      out.kind = JsonVal::Num;
      out.num = std::strtod(tmp.c_str(), nullptr);
      return true;
    }
    return false;
  }
};

// ---------------------------------------------------------------------------
// Zero-DOM Compact ByteLevel BPE Tokenizer (~0.5 MB dirty RAM at open!)
// ---------------------------------------------------------------------------

class ByteLevelBpeTokenizer {
 public:
  bool load_from_json(std::string_view json_sv, uint32_t expected_vocab) {
    init_byte_tables();
    json_sv_ = json_sv;
    expected_vocab_ = expected_vocab;
    vocab_arena_.clear();
    vocab_arena_.reserve(expected_vocab * 6);
    id_off_.assign(expected_vocab, 0);
    id_len_.assign(expected_vocab, 0);
    vocab_count_ = 0;

    // Stream-parse ONLY "vocab" and "added_tokens" without building a heap DOM tree (~15 MB saved!).
    JsonParser p(json_sv);
    if (!p.expect_char('{')) return false;
    if (!p.peek_char('}')) {
      std::string key;
      while (true) {
        if (!p.read_string(key) || !p.expect_char(':')) return false;
        if (key == "model") {
          if (!parse_model_section(p, /*load_merges=*/false)) return false;
        } else if (key == "added_tokens") {
          if (!parse_added_tokens(p)) return false;
        } else {
          if (!p.skip_val()) return false;
        }
        if (p.expect_char('}')) break;
        if (!p.expect_char(',')) return false;
      }
    }
    vocab_arena_.shrink_to_fit();
    return vocab_count_ > 0;
  }

  void encode_text(const std::string& utf8, std::vector<int32_t>& out) const {
    if (utf8.empty()) return;
    ensure_encoder_tables();
    std::vector<std::string> symbols;
    symbols.reserve(utf8.size());
    for (unsigned char b : utf8) {
      symbols.push_back(byte_to_uni_[b]);
    }
    while (symbols.size() >= 2) {
      int best_rank = std::numeric_limits<int>::max();
      size_t best_idx = std::string::npos;
      for (size_t i = 0; i + 1 < symbols.size(); ++i) {
        int r = lookup_merge_rank(symbols[i], symbols[i + 1]);
        if (r >= 0 && r < best_rank) {
          best_rank = r;
          best_idx = i;
        }
      }
      if (best_idx == std::string::npos) break;
      symbols[best_idx] += symbols[best_idx + 1];
      symbols.erase(symbols.begin() + static_cast<std::ptrdiff_t>(best_idx + 1));
    }
    for (const auto& sym : symbols) {
      int32_t id = lookup_piece_id(sym);
      if (id >= 0) {
        out.push_back(id);
      } else {
        for (size_t pos = 0; pos < sym.size();) {
          size_t len = utf8_char_len(static_cast<unsigned char>(sym[pos]));
          int32_t bid = lookup_piece_id(std::string_view(sym).substr(pos, len));
          if (bid >= 0) out.push_back(bid);
          pos += len;
        }
      }
    }
  }

  std::string decode_ids(const std::vector<int32_t>& ids, bool skip_special = true) const {
    std::string raw_bytes;
    raw_bytes.reserve(ids.size() * 3);
    for (int32_t id : ids) {
      if (id < 0 || static_cast<uint32_t>(id) >= expected_vocab_) continue;
      if (skip_special && id < 10) continue;
      const uint32_t len_p = id_len_[static_cast<size_t>(id)];
      if (len_p == 0) continue;
      std::string_view piece(vocab_arena_.data() + id_off_[static_cast<size_t>(id)], len_p);
      for (size_t pos = 0; pos < piece.size();) {
        size_t len = utf8_char_len(static_cast<unsigned char>(piece[pos]));
        if (pos + len > piece.size()) break;
        auto it = uni_to_byte_.find(std::string(piece.substr(pos, len)));
        if (it != uni_to_byte_.end()) {
          raw_bytes.push_back(static_cast<char>(it->second));
        } else {
          raw_bytes.append(piece.data() + pos, len);
        }
        pos += len;
      }
    }
    return sanitize_utf8(raw_bytes);
  }

 private:
  struct PieceRef {
    uint32_t off;
    uint16_t len;
    int32_t id;
  };
  struct MergeRef {
    uint32_t off;
    uint16_t len;
    int32_t rank;
  };

  std::string_view json_sv_; // Points directly into read-only mmap (.syasr)
  uint32_t expected_vocab_ = 0;
  size_t vocab_count_ = 0;
  std::string vocab_arena_;
  std::vector<uint32_t> id_off_;
  std::vector<uint16_t> id_len_;

  // Lazily populated compact sorted arrays ONLY if encode_text(<ctx>) is ever called!
  mutable std::mutex enc_mu_;
  mutable bool enc_loaded_ = false;
  mutable std::vector<PieceRef> sorted_pieces_;
  mutable std::string merge_arena_;
  mutable std::vector<MergeRef> sorted_merges_;

  std::array<std::string, 256> byte_to_uni_;
  std::unordered_map<std::string, uint8_t> uni_to_byte_;

  void store_piece(int32_t id, const std::string& piece) {
    if (id < 0 || static_cast<uint32_t>(id) >= expected_vocab_) return;
    const uint32_t off = static_cast<uint32_t>(vocab_arena_.size());
    vocab_arena_.append(piece);
    id_off_[static_cast<size_t>(id)] = off;
    id_len_[static_cast<size_t>(id)] = static_cast<uint16_t>(std::min<size_t>(piece.size(), 65535));
    ++vocab_count_;
  }

  bool parse_model_section(JsonParser& p, bool load_merges) {
    if (!p.expect_char('{')) return false;
    if (p.expect_char('}')) return true;
    std::string key;
    while (true) {
      if (!p.read_string(key) || !p.expect_char(':')) return false;
      if (key == "vocab" && !load_merges) {
        if (!p.expect_char('{')) return false;
        if (!p.expect_char('}')) {
          std::string tok;
          int64_t id = 0;
          while (true) {
            if (!p.read_string(tok) || !p.expect_char(':') || !p.parse_int(id)) return false;
            store_piece(static_cast<int32_t>(id), tok);
            if (p.expect_char('}')) break;
            if (!p.expect_char(',')) return false;
          }
        }
      } else if (key == "merges" && load_merges) {
        if (!p.expect_char('[')) return false;
        if (!p.expect_char(']')) {
          int32_t rank = 0;
          std::string a, b;
          while (true) {
            if (p.peek_char('"')) {
              if (!p.read_string(a)) return false;
              size_t sp = a.find(' ');
              if (sp != std::string::npos) {
                uint32_t off = static_cast<uint32_t>(merge_arena_.size());
                merge_arena_.append(a, 0, sp);
                merge_arena_.push_back('\x01');
                merge_arena_.append(a, sp + 1, std::string::npos);
                uint16_t len = static_cast<uint16_t>(merge_arena_.size() - off);
                sorted_merges_.push_back({off, len, rank++});
              }
            } else if (p.expect_char('[')) {
              if (!p.read_string(a) || !p.expect_char(',') || !p.read_string(b) || !p.expect_char(']')) return false;
              uint32_t off = static_cast<uint32_t>(merge_arena_.size());
              merge_arena_.append(a);
              merge_arena_.push_back('\x01');
              merge_arena_.append(b);
              uint16_t len = static_cast<uint16_t>(merge_arena_.size() - off);
              sorted_merges_.push_back({off, len, rank++});
            } else {
              if (!p.skip_val()) return false;
            }
            if (p.expect_char(']')) break;
            if (!p.expect_char(',')) return false;
          }
        }
      } else {
        if (!p.skip_val()) return false;
      }
      if (p.expect_char('}')) break;
      if (!p.expect_char(',')) return false;
    }
    return true;
  }

  bool parse_added_tokens(JsonParser& p) {
    if (!p.expect_char('[')) return false;
    if (p.expect_char(']')) return true;
    while (true) {
      if (!p.expect_char('{')) return false;
      int64_t id = -1;
      std::string content;
      if (!p.expect_char('}')) {
        std::string key;
        while (true) {
          if (!p.read_string(key) || !p.expect_char(':')) return false;
          if (key == "id") {
            if (!p.parse_int(id)) return false;
          } else if (key == "content") {
            if (!p.read_string(content)) return false;
          } else {
            if (!p.skip_val()) return false;
          }
          if (p.expect_char('}')) break;
          if (!p.expect_char(',')) return false;
        }
      }
      if (id >= 0 && !content.empty()) {
        store_piece(static_cast<int32_t>(id), content);
      }
      if (p.expect_char(']')) break;
      if (!p.expect_char(',')) return false;
    }
    return true;
  }

  void ensure_encoder_tables() const {
    std::lock_guard<std::mutex> lk(enc_mu_);
    if (enc_loaded_) return;
    sorted_pieces_.reserve(expected_vocab_);
    for (uint32_t id = 0; id < expected_vocab_; ++id) {
      if (id_len_[id] > 0) {
        sorted_pieces_.push_back({id_off_[id], id_len_[id], static_cast<int32_t>(id)});
      }
    }
    std::sort(sorted_pieces_.begin(), sorted_pieces_.end(), [this](const PieceRef& a, const PieceRef& b) {
      return std::string_view(vocab_arena_.data() + a.off, a.len) <
             std::string_view(vocab_arena_.data() + b.off, b.len);
    });
    // Stream-parse merges directly from mmap'd json_sv_.
    JsonParser p(json_sv_);
    if (p.expect_char('{') && !p.peek_char('}')) {
      std::string key;
      while (true) {
        if (!p.read_string(key) || !p.expect_char(':')) break;
        if (key == "model") {
          const_cast<ByteLevelBpeTokenizer*>(this)->parse_model_section(p, /*load_merges=*/true);
          break;
        } else {
          if (!p.skip_val()) break;
        }
        if (p.expect_char('}')) break;
        if (!p.expect_char(',')) break;
      }
    }
    std::sort(sorted_merges_.begin(), sorted_merges_.end(), [this](const MergeRef& a, const MergeRef& b) {
      return std::string_view(merge_arena_.data() + a.off, a.len) <
             std::string_view(merge_arena_.data() + b.off, b.len);
    });
    merge_arena_.shrink_to_fit();
    sorted_merges_.shrink_to_fit();
    enc_loaded_ = true;
  }

  int32_t lookup_piece_id(std::string_view piece) const {
    auto it = std::lower_bound(
        sorted_pieces_.begin(), sorted_pieces_.end(), piece,
        [this](const PieceRef& a, std::string_view key) {
          return std::string_view(vocab_arena_.data() + a.off, a.len) < key;
        });
    if (it != sorted_pieces_.end() && std::string_view(vocab_arena_.data() + it->off, it->len) == piece) {
      return it->id;
    }
    return -1;
  }

  int lookup_merge_rank(const std::string& a, const std::string& b) const {
    std::string key;
    key.reserve(a.size() + 1 + b.size());
    key.append(a);
    key.push_back('\x01');
    key.append(b);
    std::string_view ksv(key);
    auto it = std::lower_bound(
        sorted_merges_.begin(), sorted_merges_.end(), ksv,
        [this](const MergeRef& m, std::string_view k) {
          return std::string_view(merge_arena_.data() + m.off, m.len) < k;
        });
    if (it != sorted_merges_.end() && std::string_view(merge_arena_.data() + it->off, it->len) == ksv) {
      return it->rank;
    }
    return -1;
  }

  static size_t utf8_char_len(unsigned char c) {
    if ((c & 0x80) == 0) return 1;
    if ((c & 0xE0) == 0xC0) return 2;
    if ((c & 0xF0) == 0xE0) return 3;
    if ((c & 0xF8) == 0xF0) return 4;
    return 1;
  }

  static std::string cp_to_utf8(uint32_t cp) {
    std::string s;
    if (cp <= 0x7F) {
      s.push_back(static_cast<char>(cp));
    } else if (cp <= 0x7FF) {
      s.push_back(static_cast<char>(0xC0 | (cp >> 6)));
      s.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    } else {
      s.push_back(static_cast<char>(0xE0 | (cp >> 12)));
      s.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
      s.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    }
    return s;
  }

  // Drop incomplete trailing UTF-8 bytes so streaming partial drafts are always valid UTF-8.
  static std::string sanitize_utf8(const std::string& in) {
    std::string out;
    out.reserve(in.size());
    size_t i = 0;
    while (i < in.size()) {
      unsigned char c = static_cast<unsigned char>(in[i]);
      size_t len = utf8_char_len(c);
      if (len == 1 && (c & 0x80) != 0) {
        ++i;
        continue;
      }
      if (i + len > in.size()) break;
      bool valid = true;
      for (size_t k = 1; k < len; ++k) {
        if ((static_cast<unsigned char>(in[i + k]) & 0xC0) != 0x80) {
          valid = false;
          break;
        }
      }
      if (valid) {
        out.append(in, i, len);
        i += len;
      } else {
        ++i;
      }
    }
    return out;
  }

  void init_byte_tables() {
    std::array<bool, 256> direct{};
    for (int b = 33; b <= 126; ++b) direct[b] = true;
    for (int b = 161; b <= 172; ++b) direct[b] = true;
    for (int b = 174; b <= 255; ++b) direct[b] = true;
    uint32_t extra = 0;
    for (int b = 0; b < 256; ++b) {
      uint32_t cp = direct[b] ? static_cast<uint32_t>(b) : (256u + extra++);
      std::string u = cp_to_utf8(cp);
      byte_to_uni_[b] = u;
      uni_to_byte_[u] = static_cast<uint8_t>(b);
    }
  }
};

// ---------------------------------------------------------------------------
// Reusable Lightweight ThreadPool (Zero per-call thread creation overhead)
// ---------------------------------------------------------------------------

class ThreadPool {
 public:
  explicit ThreadPool(int n_threads) : n_threads_(std::max(1, std::min(n_threads, 8))) {
    workers_.reserve(static_cast<size_t>(n_threads_ - 1));
    for (int i = 1; i < n_threads_; ++i) {
      workers_.emplace_back([this, i]() { worker_loop(i); });
    }
  }

  ~ThreadPool() {
    {
      std::lock_guard<std::mutex> lk(mu_);
      stop_.store(true, std::memory_order_release);
      gen_.fetch_add(1, std::memory_order_release);
    }
    cv_start_.notify_all();
    for (auto& t : workers_) {
      if (t.joinable()) t.join();
    }
  }

  void parallel_for(size_t total, const std::function<void(size_t, size_t)>& fn) {
    if (total == 0) return;
    if (n_threads_ == 1 || total < 4) {
      fn(0, total);
      return;
    }
    task_fn_ = &fn;
    task_total_ = total;
    remaining_.store(n_threads_ - 1, std::memory_order_release);
    // Paired with the seq_cst operations of a worker going to sleep: either this sees the sleeper or the
    // worker sees the new generation. Release and acquire alone allow neither, and the worker sleeps on.
    gen_.fetch_add(1, std::memory_order_seq_cst);
    if (sleeping_.load(std::memory_order_seq_cst) > 0) {
      std::lock_guard<std::mutex> lk(mu_);
      cv_start_.notify_all();
    }

    // Main thread executes chunk 0.
    const size_t chunk = (total + static_cast<size_t>(n_threads_) - 1) / static_cast<size_t>(n_threads_);
    const size_t end0 = std::min(total, chunk);
    if (0 < end0) fn(0, end0);

    // Hybrid brief spin then sleep for zero-overhead inference bursts.
    for (int spin = 0; spin < 4000; ++spin) {
      if (remaining_.load(std::memory_order_acquire) == 0) return;
    }
    if (remaining_.load(std::memory_order_acquire) != 0) {
      std::unique_lock<std::mutex> lk(mu_);
      cv_done_.wait(lk, [this]() { return remaining_.load(std::memory_order_acquire) == 0; });
    }
  }

  int size() const { return n_threads_; }

 private:
  void worker_loop(int tid) {
    uint64_t seen_gen = 0;
    while (true) {
      // Spin briefly between consecutive layers to avoid 200x futex wakeups per token.
      uint64_t cur = gen_.load(std::memory_order_acquire);
      if (cur == seen_gen) {
        for (int spin = 0; spin < 4000; ++spin) {
          cur = gen_.load(std::memory_order_acquire);
          if (cur != seen_gen) break;
        }
      }
      if (cur == seen_gen) {
        std::unique_lock<std::mutex> lk(mu_);
        sleeping_.fetch_add(1, std::memory_order_seq_cst);
        cv_start_.wait(lk, [this, seen_gen]() { return gen_.load(std::memory_order_seq_cst) != seen_gen; });
        sleeping_.fetch_sub(1, std::memory_order_acq_rel);
        cur = gen_.load(std::memory_order_acquire);
      }
      if (stop_.load(std::memory_order_acquire)) return;
      seen_gen = cur;
      const auto* fn = task_fn_;
      const size_t total = task_total_;
      const size_t chunk = (total + static_cast<size_t>(n_threads_) - 1) / static_cast<size_t>(n_threads_);
      const size_t begin = static_cast<size_t>(tid) * chunk;
      const size_t end = std::min(total, begin + chunk);
      if (begin < end && fn) (*fn)(begin, end);

      if (remaining_.fetch_sub(1, std::memory_order_acq_rel) == 1) {
        std::lock_guard<std::mutex> lk(mu_);
        cv_done_.notify_one();
      }
    }
  }

  int n_threads_ = 1;
  std::vector<std::thread> workers_;
  std::mutex mu_;
  std::condition_variable cv_start_;
  std::condition_variable cv_done_;
  std::atomic<bool> stop_{false};
  std::atomic<uint64_t> gen_{0};
  std::atomic<int> remaining_{0};
  std::atomic<int> sleeping_{0};
  size_t task_total_ = 0;
  const std::function<void(size_t, size_t)>* task_fn_ = nullptr;
};

// ---------------------------------------------------------------------------
// Zero-Copy mmap Tensor Views & ARM NEON Kernels (4bg32, q8_row, f16, f32)
// ---------------------------------------------------------------------------

enum class TensorDtype { Unknown, F32, F16, Q8Row, Q4G32, Q3G32 };

struct TensorView {
  const uint8_t* data = nullptr;
  size_t nbytes = 0;
  TensorDtype dtype = TensorDtype::Unknown;
  std::vector<size_t> shape;

  bool valid() const { return data != nullptr && dtype != TensorDtype::Unknown; }
  const float* f32() const { return reinterpret_cast<const float*>(data); }
  const uint16_t* f16() const { return reinterpret_cast<const uint16_t*>(data); }
};

struct Q8ActView {
  const int8_t* q = nullptr;
  const float* scales = nullptr; // 1 scale per group of 32
};

[[maybe_unused]] inline float quantize_row_i8(const float* x, size_t cols, int8_t* dst) {
  float amax = 0.0f;
  size_t c = 0;
#if defined(__aarch64__) && defined(__ARM_NEON)
  float32x4_t vmax0 = vdupq_n_f32(0.0f);
  float32x4_t vmax1 = vdupq_n_f32(0.0f);
  for (; c + 8 <= cols; c += 8) {
    vmax0 = vmaxq_f32(vmax0, vabsq_f32(vld1q_f32(x + c)));
    vmax1 = vmaxq_f32(vmax1, vabsq_f32(vld1q_f32(x + c + 4)));
  }
  amax = vmaxvq_f32(vmaxq_f32(vmax0, vmax1));
#endif
  for (; c < cols; ++c) amax = std::max(amax, std::fabs(x[c]));
  const float sc = amax > 1e-8f ? (amax / 127.0f) : 1.0f;
  const float inv = amax > 1e-8f ? (127.0f / amax) : 0.0f;
  c = 0;
#if defined(__aarch64__) && defined(__ARM_NEON)
  const float32x4_t vinv = vdupq_n_f32(inv);
  const int8x16_t vmin8 = vdupq_n_s8(-127);
  const int8x16_t vmax8 = vdupq_n_s8(127);
  for (; c + 16 <= cols; c += 16) {
    int32x4_t q0 = vcvtnq_s32_f32(vmulq_f32(vld1q_f32(x + c + 0), vinv));
    int32x4_t q1 = vcvtnq_s32_f32(vmulq_f32(vld1q_f32(x + c + 4), vinv));
    int32x4_t q2 = vcvtnq_s32_f32(vmulq_f32(vld1q_f32(x + c + 8), vinv));
    int32x4_t q3 = vcvtnq_s32_f32(vmulq_f32(vld1q_f32(x + c + 12), vinv));
    int16x8_t p0 = vcombine_s16(vqmovn_s32(q0), vqmovn_s32(q1));
    int16x8_t p1 = vcombine_s16(vqmovn_s32(q2), vqmovn_s32(q3));
    int8x16_t packed = vcombine_s8(vqmovn_s16(p0), vqmovn_s16(p1));
    vst1q_s8(dst + c, vminq_s8(vmaxq_s8(packed, vmin8), vmax8));
  }
#endif
  for (; c < cols; ++c) {
    int v = static_cast<int>(std::lrintf(x[c] * inv));
    dst[c] = static_cast<int8_t>(std::max(-127, std::min(127, v)));
  }
  return sc;
}

inline void fwht32_inplace(float v[32]) {
  for (size_t s = 1; s < 32; s <<= 1) {
    for (size_t i = 0; i < 32; i += (s << 1)) {
      for (size_t j = 0; j < s; ++j) {
        const float a = v[i + j];
        const float b = v[i + j + s];
        v[i + j] = a + b;
        v[i + j + s] = a - b;
      }
    }
  }
  constexpr float kInvSqrt32 = 0.17677669529663688f;
  for (size_t i = 0; i < 32; ++i) v[i] *= kInvSqrt32;
}

// Flat contiguous Q8_G32 activation batch: zero per-token mallocs, MmapBuf-backed for large batches!
struct Q8ActBatch {
  MmapBuf<int8_t> q;
  std::vector<float> scales;
  size_t cols = 0;
  size_t ng = 0;

  void prepare(const float* x_batch, size_t batch, size_t c, bool hadamard = false) {
    cols = c;
    ng = c / 32;
    q.resize(batch * c);
    scales.resize(batch * ng);
    for (size_t bi = 0; bi < batch; ++bi) {
      const float* xb = x_batch + bi * c;
      int8_t* qb = q.data() + bi * c;
      float* sb = scales.data() + bi * ng;
      if (hadamard) {
        float tmp[32];
        for (size_t g = 0; g < ng; ++g) {
          std::memcpy(tmp, xb + g * 32, 32 * sizeof(float));
          fwht32_inplace(tmp);
          sb[g] = quantize_row_i8(tmp, 32, qb + g * 32);
        }
      } else {
        for (size_t g = 0; g < ng; ++g) {
          sb[g] = quantize_row_i8(xb + g * 32, 32, qb + g * 32);
        }
      }
    }
  }

  Q8ActView view(size_t bi) const {
    return Q8ActView{q.data() + bi * cols, scales.data() + bi * ng};
  }
};

#if defined(__aarch64__) && (defined(__ARM_FEATURE_DOTPROD) || defined(SYASR_RUNTIME_DOTPROD))
inline bool cpu_has_dotprod() {
#if defined(__ARM_FEATURE_DOTPROD)
  return true;
#elif defined(__linux__)
  static const bool cached = (getauxval(AT_HWCAP) & HWCAP_ASIMDDP) != 0;
  return cached;
#elif defined(__APPLE__)
  static const bool cached = [] {
    int value = 0;
    size_t size = sizeof(value);
    return sysctlbyname("hw.optional.arm.FEAT_DotProd", &value, &size, nullptr, 0) == 0 && value != 0;
  }();
  return cached;
#else
  return false;
#endif
}

#if defined(SYASR_RUNTIME_DOTPROD)
__attribute__((target("dotprod")))
#endif
float dot_q4_g32_row_sdot(
    const uint16_t* scales_f16,
    const uint8_t* packed_q4,
    const Q8ActView* x_q8,
    size_t cols) {
  const size_t ng = cols / 32;
  float total = 0.0f;
  const uint8x16_t vmask = vdupq_n_u8(0x0F);
  const int8x16_t vbias = vdupq_n_s8(8);
  for (size_t g = 0; g < ng; ++g) {
    const float scale = fp16_to_fp32(scales_f16[g]) * x_q8->scales[g];
    const uint8_t* p = packed_q4 + g * 16;
    const int8_t* qx = x_q8->q + g * 32;
    uint8x16_t vp = vld1q_u8(p);
    int8x16_t w_lo = vsubq_s8(vreinterpretq_s8_u8(vandq_u8(vp, vmask)), vbias);
    int8x16_t w_hi = vsubq_s8(vreinterpretq_s8_u8(vshrq_n_u8(vp, 4)), vbias);
    int32x4_t acc = vdupq_n_s32(0);
    acc = vdotq_s32(acc, w_lo, vld1q_s8(qx));
    acc = vdotq_s32(acc, w_hi, vld1q_s8(qx + 16));
    total += static_cast<float>(vaddvq_s32(acc)) * scale;
  }
  return total;
}

#if defined(SYASR_RUNTIME_DOTPROD)
__attribute__((target("dotprod")))
#endif
void dot_q4_g32_row_sdot_4x(
    const uint16_t* scales_f16,
    const uint8_t* packed_q4,
    const Q8ActView* x0,
    const Q8ActView* x1,
    const Q8ActView* x2,
    const Q8ActView* x3,
    size_t cols,
    float out4[4]) {
  const size_t ng = cols / 32;
  float32x4_t vacc = vdupq_n_f32(0.0f);
  const uint8x16_t vmask = vdupq_n_u8(0x0F);
  const int8x16_t vbias = vdupq_n_s8(8);
  const int8_t* q0 = x0->q;
  const int8_t* q1 = x1->q;
  const int8_t* q2 = x2->q;
  const int8_t* q3 = x3->q;
  const float* s0 = x0->scales;
  const float* s1 = x1->scales;
  const float* s2 = x2->scales;
  const float* s3 = x3->scales;
  for (size_t g = 0; g < ng; ++g) {
    const float wsc = fp16_to_fp32(scales_f16[g]);
    const uint8x16_t vp = vld1q_u8(packed_q4 + g * 16);
    const int8x16_t w_lo = vsubq_s8(vreinterpretq_s8_u8(vandq_u8(vp, vmask)), vbias);
    const int8x16_t w_hi = vsubq_s8(vreinterpretq_s8_u8(vshrq_n_u8(vp, 4)), vbias);
    const size_t off = g * 32;
    int32x4_t a0 = vdotq_s32(vdotq_s32(vdupq_n_s32(0), w_lo, vld1q_s8(q0 + off)), w_hi, vld1q_s8(q0 + off + 16));
    int32x4_t a1 = vdotq_s32(vdotq_s32(vdupq_n_s32(0), w_lo, vld1q_s8(q1 + off)), w_hi, vld1q_s8(q1 + off + 16));
    int32x4_t a2 = vdotq_s32(vdotq_s32(vdupq_n_s32(0), w_lo, vld1q_s8(q2 + off)), w_hi, vld1q_s8(q2 + off + 16));
    int32x4_t a3 = vdotq_s32(vdotq_s32(vdupq_n_s32(0), w_lo, vld1q_s8(q3 + off)), w_hi, vld1q_s8(q3 + off + 16));
    int32x4_t p01 = vpaddq_s32(a0, a1);
    int32x4_t p23 = vpaddq_s32(a2, a3);
    int32x4_t sums4 = vpaddq_s32(p01, p23);
    float sc_arr[4] = {wsc * s0[g], wsc * s1[g], wsc * s2[g], wsc * s3[g]};
    vacc = vfmaq_f32(vacc, vcvtq_f32_s32(sums4), vld1q_f32(sc_arr));
  }
  vst1q_f32(out4, vacc);
}

#if defined(SYASR_RUNTIME_DOTPROD)
__attribute__((target("dotprod")))
#endif
void dot_q4_g32_4rows_sdot(
    const uint16_t* sc0, const uint8_t* pk0,
    const uint16_t* sc1, const uint8_t* pk1,
    const uint16_t* sc2, const uint8_t* pk2,
    const uint16_t* sc3, const uint8_t* pk3,
    const Q8ActView* x,
    size_t cols,
    float out4[4]) {
  const size_t ng = cols / 32;
  float32x4_t vacc = vdupq_n_f32(0.0f);
  const uint8x16_t vmask = vdupq_n_u8(0x0F);
  const int8x16_t vbias = vdupq_n_s8(8);
  const int8_t* qx = x->q;
  const float* xs = x->scales;
  for (size_t g = 0; g < ng; ++g) {
    const size_t off = g * 32;
    const size_t poff = g * 16;
    const int8x16_t x_lo = vld1q_s8(qx + off);
    const int8x16_t x_hi = vld1q_s8(qx + off + 16);
    const float xsc = xs[g];

    const uint8x16_t p0 = vld1q_u8(pk0 + poff);
    int32x4_t a0 = vdotq_s32(
        vdotq_s32(vdupq_n_s32(0), vsubq_s8(vreinterpretq_s8_u8(vandq_u8(p0, vmask)), vbias), x_lo),
        vsubq_s8(vreinterpretq_s8_u8(vshrq_n_u8(p0, 4)), vbias), x_hi);

    const uint8x16_t p1 = vld1q_u8(pk1 + poff);
    int32x4_t a1 = vdotq_s32(
        vdotq_s32(vdupq_n_s32(0), vsubq_s8(vreinterpretq_s8_u8(vandq_u8(p1, vmask)), vbias), x_lo),
        vsubq_s8(vreinterpretq_s8_u8(vshrq_n_u8(p1, 4)), vbias), x_hi);

    const uint8x16_t p2 = vld1q_u8(pk2 + poff);
    int32x4_t a2 = vdotq_s32(
        vdotq_s32(vdupq_n_s32(0), vsubq_s8(vreinterpretq_s8_u8(vandq_u8(p2, vmask)), vbias), x_lo),
        vsubq_s8(vreinterpretq_s8_u8(vshrq_n_u8(p2, 4)), vbias), x_hi);

    const uint8x16_t p3 = vld1q_u8(pk3 + poff);
    int32x4_t a3 = vdotq_s32(
        vdotq_s32(vdupq_n_s32(0), vsubq_s8(vreinterpretq_s8_u8(vandq_u8(p3, vmask)), vbias), x_lo),
        vsubq_s8(vreinterpretq_s8_u8(vshrq_n_u8(p3, 4)), vbias), x_hi);

    int32x4_t sums4 = vpaddq_s32(vpaddq_s32(a0, a1), vpaddq_s32(a2, a3));
    float sc_arr[4] = {
        fp16_to_fp32(sc0[g]) * xsc,
        fp16_to_fp32(sc1[g]) * xsc,
        fp16_to_fp32(sc2[g]) * xsc,
        fp16_to_fp32(sc3[g]) * xsc};
    vacc = vfmaq_f32(vacc, vcvtq_f32_s32(sums4), vld1q_f32(sc_arr));
  }
  vst1q_f32(out4, vacc);
}

#if defined(SYASR_RUNTIME_DOTPROD)
__attribute__((target("dotprod")))
#endif
void dot_i8_4rows_sdot(
    const int8_t* w0,
    const int8_t* w1,
    const int8_t* w2,
    const int8_t* w3,
    const int8_t* x,
    size_t cols,
    int32_t out4[4]) {
  int32x4_t a0 = vdupq_n_s32(0);
  int32x4_t a1 = vdupq_n_s32(0);
  int32x4_t a2 = vdupq_n_s32(0);
  int32x4_t a3 = vdupq_n_s32(0);
  size_t c = 0;
  for (; c + 32 <= cols; c += 32) {
    int8x16_t x0 = vld1q_s8(x + c);
    int8x16_t x1 = vld1q_s8(x + c + 16);
    a0 = vdotq_s32(a0, vld1q_s8(w0 + c), x0);
    a1 = vdotq_s32(a1, vld1q_s8(w1 + c), x0);
    a2 = vdotq_s32(a2, vld1q_s8(w2 + c), x0);
    a3 = vdotq_s32(a3, vld1q_s8(w3 + c), x0);
    a0 = vdotq_s32(a0, vld1q_s8(w0 + c + 16), x1);
    a1 = vdotq_s32(a1, vld1q_s8(w1 + c + 16), x1);
    a2 = vdotq_s32(a2, vld1q_s8(w2 + c + 16), x1);
    a3 = vdotq_s32(a3, vld1q_s8(w3 + c + 16), x1);
  }
  for (; c + 16 <= cols; c += 16) {
    int8x16_t x0 = vld1q_s8(x + c);
    a0 = vdotq_s32(a0, vld1q_s8(w0 + c), x0);
    a1 = vdotq_s32(a1, vld1q_s8(w1 + c), x0);
    a2 = vdotq_s32(a2, vld1q_s8(w2 + c), x0);
    a3 = vdotq_s32(a3, vld1q_s8(w3 + c), x0);
  }
  int32x4_t sums4 = vpaddq_s32(vpaddq_s32(a0, a1), vpaddq_s32(a2, a3));
  vst1q_s32(out4, sums4);
  for (; c < cols; ++c) {
    int32_t xv = static_cast<int32_t>(x[c]);
    out4[0] += static_cast<int32_t>(w0[c]) * xv;
    out4[1] += static_cast<int32_t>(w1[c]) * xv;
    out4[2] += static_cast<int32_t>(w2[c]) * xv;
    out4[3] += static_cast<int32_t>(w3[c]) * xv;
  }
}

#if defined(SYASR_RUNTIME_DOTPROD)
__attribute__((target("dotprod")))
#endif
int32_t dot_i8_sdot(const int8_t* a, const int8_t* b, size_t cols) {
  int32x4_t acc0 = vdupq_n_s32(0);
  int32x4_t acc1 = vdupq_n_s32(0);
  int32x4_t acc2 = vdupq_n_s32(0);
  int32x4_t acc3 = vdupq_n_s32(0);
  size_t c = 0;
  for (; c + 64 <= cols; c += 64) {
    acc0 = vdotq_s32(acc0, vld1q_s8(a + c + 0), vld1q_s8(b + c + 0));
    acc1 = vdotq_s32(acc1, vld1q_s8(a + c + 16), vld1q_s8(b + c + 16));
    acc2 = vdotq_s32(acc2, vld1q_s8(a + c + 32), vld1q_s8(b + c + 32));
    acc3 = vdotq_s32(acc3, vld1q_s8(a + c + 48), vld1q_s8(b + c + 48));
  }
  acc0 = vaddq_s32(vaddq_s32(acc0, acc1), vaddq_s32(acc2, acc3));
  for (; c + 16 <= cols; c += 16) {
    acc0 = vdotq_s32(acc0, vld1q_s8(a + c), vld1q_s8(b + c));
  }
  int32_t isum = vaddvq_s32(acc0);
  for (; c < cols; ++c) isum += static_cast<int32_t>(a[c]) * static_cast<int32_t>(b[c]);
  return isum;
}

#if defined(SYASR_RUNTIME_DOTPROD)
__attribute__((target("dotprod")))
#endif
void dot_i8_sdot_4x(
    const int8_t* w,
    const int8_t* x0,
    const int8_t* x1,
    const int8_t* x2,
    const int8_t* x3,
    size_t cols,
    int32_t out4[4]) {
  int32x4_t a0 = vdupq_n_s32(0);
  int32x4_t a1 = vdupq_n_s32(0);
  int32x4_t a2 = vdupq_n_s32(0);
  int32x4_t a3 = vdupq_n_s32(0);
  size_t c = 0;
  for (; c + 32 <= cols; c += 32) {
    int8x16_t w0 = vld1q_s8(w + c);
    int8x16_t w1 = vld1q_s8(w + c + 16);
    a0 = vdotq_s32(a0, w0, vld1q_s8(x0 + c));
    a1 = vdotq_s32(a1, w0, vld1q_s8(x1 + c));
    a2 = vdotq_s32(a2, w0, vld1q_s8(x2 + c));
    a3 = vdotq_s32(a3, w0, vld1q_s8(x3 + c));
    a0 = vdotq_s32(a0, w1, vld1q_s8(x0 + c + 16));
    a1 = vdotq_s32(a1, w1, vld1q_s8(x1 + c + 16));
    a2 = vdotq_s32(a2, w1, vld1q_s8(x2 + c + 16));
    a3 = vdotq_s32(a3, w1, vld1q_s8(x3 + c + 16));
  }
  for (; c + 16 <= cols; c += 16) {
    int8x16_t w0 = vld1q_s8(w + c);
    a0 = vdotq_s32(a0, w0, vld1q_s8(x0 + c));
    a1 = vdotq_s32(a1, w0, vld1q_s8(x1 + c));
    a2 = vdotq_s32(a2, w0, vld1q_s8(x2 + c));
    a3 = vdotq_s32(a3, w0, vld1q_s8(x3 + c));
  }
  int32_t s0 = vaddvq_s32(a0);
  int32_t s1 = vaddvq_s32(a1);
  int32_t s2 = vaddvq_s32(a2);
  int32_t s3 = vaddvq_s32(a3);
  for (; c < cols; ++c) {
    int32_t wc = static_cast<int32_t>(w[c]);
    s0 += wc * static_cast<int32_t>(x0[c]);
    s1 += wc * static_cast<int32_t>(x1[c]);
    s2 += wc * static_cast<int32_t>(x2[c]);
    s3 += wc * static_cast<int32_t>(x3[c]);
  }
  out4[0] = s0;
  out4[1] = s1;
  out4[2] = s2;
  out4[3] = s3;
}
#endif

#if defined(__ARM_NEON)
inline float neon_hsum_f32(float32x4_t v) {
#if defined(__aarch64__)
  return vaddvq_f32(v);
#else
  float32x2_t pair = vadd_f32(vget_low_f32(v), vget_high_f32(v));
  return vget_lane_f32(vpadd_f32(pair, pair), 0);
#endif
}
#endif

// 4bg32 split-half INT4 dot product with runtime-dispatched ARM NEON SDOT (vdotq_s32)
// on ARMv8.2+ Android/Apple Silicon, or universal ARMv8.0 NEON FP32 unpack fallback.
inline float dot_q4_g32_row(
    const uint16_t* scales_f16,
    const uint8_t* packed_q4,
    const float* x,
    const Q8ActView* x_q8,
    size_t cols) {
#if defined(__aarch64__) && (defined(__ARM_FEATURE_DOTPROD) || defined(SYASR_RUNTIME_DOTPROD))
  if (x_q8 != nullptr && cpu_has_dotprod()) {
    return dot_q4_g32_row_sdot(scales_f16, packed_q4, x_q8, cols);
  }
#endif
  (void)x_q8;
  const size_t ng = cols / 32;
  float total = 0.0f;
#if defined(__ARM_NEON)
  const uint8x16_t vmask = vdupq_n_u8(0x0F);
  const int8x16_t vbias = vdupq_n_s8(8);
#endif
  for (size_t g = 0; g < ng; ++g) {
    const float scale = fp16_to_fp32(scales_f16[g]);
    const uint8_t* p = packed_q4 + g * 16;
    const float* xg = x + g * 32;
    float acc = 0.0f;
#if defined(__ARM_NEON)
    uint8x16_t vp = vld1q_u8(p);
    int8x16_t w_lo = vsubq_s8(vreinterpretq_s8_u8(vandq_u8(vp, vmask)), vbias);
    int8x16_t w_hi = vsubq_s8(vreinterpretq_s8_u8(vshrq_n_u8(vp, 4)), vbias);
    int16x8_t w0 = vmovl_s8(vget_low_s8(w_lo));
    int16x8_t w1 = vmovl_s8(vget_high_s8(w_lo));
    int16x8_t w2 = vmovl_s8(vget_low_s8(w_hi));
    int16x8_t w3 = vmovl_s8(vget_high_s8(w_hi));
    float32x4_t vacc = vdupq_n_f32(0.0f);
    vacc = vmlaq_f32(vacc, vcvtq_f32_s32(vmovl_s16(vget_low_s16(w0))), vld1q_f32(xg + 0));
    vacc = vmlaq_f32(vacc, vcvtq_f32_s32(vmovl_s16(vget_high_s16(w0))), vld1q_f32(xg + 4));
    vacc = vmlaq_f32(vacc, vcvtq_f32_s32(vmovl_s16(vget_low_s16(w1))), vld1q_f32(xg + 8));
    vacc = vmlaq_f32(vacc, vcvtq_f32_s32(vmovl_s16(vget_high_s16(w1))), vld1q_f32(xg + 12));
    vacc = vmlaq_f32(vacc, vcvtq_f32_s32(vmovl_s16(vget_low_s16(w2))), vld1q_f32(xg + 16));
    vacc = vmlaq_f32(vacc, vcvtq_f32_s32(vmovl_s16(vget_high_s16(w2))), vld1q_f32(xg + 20));
    vacc = vmlaq_f32(vacc, vcvtq_f32_s32(vmovl_s16(vget_low_s16(w3))), vld1q_f32(xg + 24));
    vacc = vmlaq_f32(vacc, vcvtq_f32_s32(vmovl_s16(vget_high_s16(w3))), vld1q_f32(xg + 28));
    acc = neon_hsum_f32(vacc);
#else
    for (int i = 0; i < 16; ++i) {
      int q_lo = static_cast<int>(p[i] & 0x0F) - 8;
      int q_hi = static_cast<int>(p[i] >> 4) - 8;
      acc += static_cast<float>(q_lo) * xg[i] + static_cast<float>(q_hi) * xg[i + 16];
    }
#endif
    total += acc * scale;
  }
  return total;
}

inline void unpack_q3_g32(const uint8_t* p, int8_t out[32]) {
  uint32_t hi_mask = 0;
  std::memcpy(&hi_mask, p + 8, sizeof(uint32_t));
  for (int k = 0; k < 8; ++k) {
    const uint8_t b = p[k];
    out[k + 0] = static_cast<int8_t>(((b >> 0) & 3u) | (((hi_mask >> (k + 0)) & 1u) << 2)) - 4;
    out[k + 8] = static_cast<int8_t>(((b >> 2) & 3u) | (((hi_mask >> (k + 8)) & 1u) << 2)) - 4;
    out[k + 16] = static_cast<int8_t>(((b >> 4) & 3u) | (((hi_mask >> (k + 16)) & 1u) << 2)) - 4;
    out[k + 24] = static_cast<int8_t>(((b >> 6) & 3u) | (((hi_mask >> (k + 24)) & 1u) << 2)) - 4;
  }
}

#if defined(__aarch64__) && (defined(__ARM_FEATURE_DOTPROD) || defined(SYASR_RUNTIME_DOTPROD))
// Pure ARM64 NEON 32-weight Q3_G32 unpacker (zero scalar loops, zero stack traffic).
inline void unpack_q3_g32_neon(
    const uint8_t* p,
    uint8x8_t vmask3,
    uint8x16_t vbit_mask,
    uint8x16_t v4,
    int8x16_t vbias4,
    int8x16_t& w_lo,
    int8x16_t& w_hi) {
  const uint8x8_t b = vld1_u8(p);
  const uint8x16_t q_lo = vcombine_u8(vand_u8(b, vmask3), vand_u8(vshr_n_u8(b, 2), vmask3));
  const uint8x16_t q_hi = vcombine_u8(vand_u8(vshr_n_u8(b, 4), vmask3), vshr_n_u8(b, 6));
  const uint8x16_t h01 = vcombine_u8(vdup_n_u8(p[8]), vdup_n_u8(p[9]));
  const uint8x16_t h23 = vcombine_u8(vdup_n_u8(p[10]), vdup_n_u8(p[11]));
  const uint8x16_t b2_lo = vandq_u8(vtstq_u8(h01, vbit_mask), v4);
  const uint8x16_t b2_hi = vandq_u8(vtstq_u8(h23, vbit_mask), v4);
  w_lo = vsubq_s8(vreinterpretq_s8_u8(vorrq_u8(q_lo, b2_lo)), vbias4);
  w_hi = vsubq_s8(vreinterpretq_s8_u8(vorrq_u8(q_hi, b2_hi)), vbias4);
}

#if defined(SYASR_RUNTIME_DOTPROD)
__attribute__((target("dotprod")))
#endif
float dot_q3_g32_row_sdot(
    const uint16_t* scales_f16,
    const uint8_t* packed_q3,
    const Q8ActView* x_q8,
    size_t cols) {
  const size_t ng = cols / 32;
  float total = 0.0f;
  static constexpr uint8_t kBitMaskBytes[16] = {
      1, 2, 4, 8, 16, 32, 64, 128, 1, 2, 4, 8, 16, 32, 64, 128};
  const uint8x8_t vmask3 = vdup_n_u8(3);
  const uint8x16_t vbit_mask = vld1q_u8(kBitMaskBytes);
  const uint8x16_t v4 = vdupq_n_u8(4);
  const int8x16_t vbias4 = vdupq_n_s8(4);
  for (size_t g = 0; g < ng; ++g) {
    const float scale = fp16_to_fp32(scales_f16[g]) * x_q8->scales[g];
    int8x16_t w_lo, w_hi;
    unpack_q3_g32_neon(packed_q3 + g * 12, vmask3, vbit_mask, v4, vbias4, w_lo, w_hi);
    const int8_t* qx = x_q8->q + g * 32;
    int32x4_t acc = vdupq_n_s32(0);
    acc = vdotq_s32(acc, w_lo, vld1q_s8(qx));
    acc = vdotq_s32(acc, w_hi, vld1q_s8(qx + 16));
    total += static_cast<float>(vaddvq_s32(acc)) * scale;
  }
  return total;
}

#if defined(SYASR_RUNTIME_DOTPROD)
__attribute__((target("dotprod")))
#endif
void dot_q3_g32_row_sdot_4x(
    const uint16_t* scales_f16,
    const uint8_t* packed_q3,
    const Q8ActView* x0,
    const Q8ActView* x1,
    const Q8ActView* x2,
    const Q8ActView* x3,
    size_t cols,
    float out4[4]) {
  const size_t ng = cols / 32;
  float32x4_t vacc = vdupq_n_f32(0.0f);
  static constexpr uint8_t kBitMaskBytes[16] = {
      1, 2, 4, 8, 16, 32, 64, 128, 1, 2, 4, 8, 16, 32, 64, 128};
  const uint8x8_t vmask3 = vdup_n_u8(3);
  const uint8x16_t vbit_mask = vld1q_u8(kBitMaskBytes);
  const uint8x16_t v4 = vdupq_n_u8(4);
  const int8x16_t vbias4 = vdupq_n_s8(4);
  const int8_t* q0 = x0->q;
  const int8_t* q1 = x1->q;
  const int8_t* q2 = x2->q;
  const int8_t* q3 = x3->q;
  const float* s0 = x0->scales;
  const float* s1 = x1->scales;
  const float* s2 = x2->scales;
  const float* s3 = x3->scales;
  for (size_t g = 0; g < ng; ++g) {
    const float wsc = fp16_to_fp32(scales_f16[g]);
    int8x16_t w_lo, w_hi;
    unpack_q3_g32_neon(packed_q3 + g * 12, vmask3, vbit_mask, v4, vbias4, w_lo, w_hi);
    const size_t off = g * 32;
    int32x4_t a0 = vdotq_s32(vdotq_s32(vdupq_n_s32(0), w_lo, vld1q_s8(q0 + off)), w_hi, vld1q_s8(q0 + off + 16));
    int32x4_t a1 = vdotq_s32(vdotq_s32(vdupq_n_s32(0), w_lo, vld1q_s8(q1 + off)), w_hi, vld1q_s8(q1 + off + 16));
    int32x4_t a2 = vdotq_s32(vdotq_s32(vdupq_n_s32(0), w_lo, vld1q_s8(q2 + off)), w_hi, vld1q_s8(q2 + off + 16));
    int32x4_t a3 = vdotq_s32(vdotq_s32(vdupq_n_s32(0), w_lo, vld1q_s8(q3 + off)), w_hi, vld1q_s8(q3 + off + 16));
    int32x4_t sums4 = vpaddq_s32(vpaddq_s32(a0, a1), vpaddq_s32(a2, a3));
    float sc_arr[4] = {wsc * s0[g], wsc * s1[g], wsc * s2[g], wsc * s3[g]};
    vacc = vfmaq_f32(vacc, vcvtq_f32_s32(sums4), vld1q_f32(sc_arr));
  }
  vst1q_f32(out4, vacc);
}

#if defined(SYASR_RUNTIME_DOTPROD)
__attribute__((target("dotprod")))
#endif
void dot_q3_g32_4rows_sdot(
    const uint16_t* sc0, const uint8_t* pk0,
    const uint16_t* sc1, const uint8_t* pk1,
    const uint16_t* sc2, const uint8_t* pk2,
    const uint16_t* sc3, const uint8_t* pk3,
    const Q8ActView* x,
    size_t cols,
    float out4[4]) {
  const size_t ng = cols / 32;
  float32x4_t vacc = vdupq_n_f32(0.0f);
  static constexpr uint8_t kBitMaskBytes[16] = {
      1, 2, 4, 8, 16, 32, 64, 128, 1, 2, 4, 8, 16, 32, 64, 128};
  const uint8x8_t vmask3 = vdup_n_u8(3);
  const uint8x16_t vbit_mask = vld1q_u8(kBitMaskBytes);
  const uint8x16_t v4 = vdupq_n_u8(4);
  const int8x16_t vbias4 = vdupq_n_s8(4);
  const int8_t* qx = x->q;
  const float* xs = x->scales;
  for (size_t g = 0; g < ng; ++g) {
    const size_t off = g * 32;
    const size_t poff = g * 12;
    const int8x16_t x_lo = vld1q_s8(qx + off);
    const int8x16_t x_hi = vld1q_s8(qx + off + 16);
    const float xsc = xs[g];

    int8x16_t w0_lo, w0_hi, w1_lo, w1_hi, w2_lo, w2_hi, w3_lo, w3_hi;
    unpack_q3_g32_neon(pk0 + poff, vmask3, vbit_mask, v4, vbias4, w0_lo, w0_hi);
    int32x4_t a0 = vdotq_s32(vdotq_s32(vdupq_n_s32(0), w0_lo, x_lo), w0_hi, x_hi);

    unpack_q3_g32_neon(pk1 + poff, vmask3, vbit_mask, v4, vbias4, w1_lo, w1_hi);
    int32x4_t a1 = vdotq_s32(vdotq_s32(vdupq_n_s32(0), w1_lo, x_lo), w1_hi, x_hi);

    unpack_q3_g32_neon(pk2 + poff, vmask3, vbit_mask, v4, vbias4, w2_lo, w2_hi);
    int32x4_t a2 = vdotq_s32(vdotq_s32(vdupq_n_s32(0), w2_lo, x_lo), w2_hi, x_hi);

    unpack_q3_g32_neon(pk3 + poff, vmask3, vbit_mask, v4, vbias4, w3_lo, w3_hi);
    int32x4_t a3 = vdotq_s32(vdotq_s32(vdupq_n_s32(0), w3_lo, x_lo), w3_hi, x_hi);

    int32x4_t sums4 = vpaddq_s32(vpaddq_s32(a0, a1), vpaddq_s32(a2, a3));
    float sc_arr[4] = {
        fp16_to_fp32(sc0[g]) * xsc,
        fp16_to_fp32(sc1[g]) * xsc,
        fp16_to_fp32(sc2[g]) * xsc,
        fp16_to_fp32(sc3[g]) * xsc};
    vacc = vfmaq_f32(vacc, vcvtq_f32_s32(sums4), vld1q_f32(sc_arr));
  }
  vst1q_f32(out4, vacc);
}
#endif

inline float dot_q3_g32_row(
    const uint16_t* scales_f16,
    const uint8_t* packed_q3,
    const float* x,
    const Q8ActView* x_q8,
    size_t cols) {
#if defined(__aarch64__) && (defined(__ARM_FEATURE_DOTPROD) || defined(SYASR_RUNTIME_DOTPROD))
  if (x_q8 != nullptr && cpu_has_dotprod()) {
    return dot_q3_g32_row_sdot(scales_f16, packed_q3, x_q8, cols);
  }
#endif
  (void)x_q8;
  const size_t ng = cols / 32;
  float total = 0.0f;
  int8_t w32[32];
  for (size_t g = 0; g < ng; ++g) {
    const float scale = fp16_to_fp32(scales_f16[g]);
    unpack_q3_g32(packed_q3 + g * 12, w32);
    const float* xg = x + g * 32;
    float acc = 0.0f;
    for (int i = 0; i < 32; ++i) acc += static_cast<float>(w32[i]) * xg[i];
    total += acc * scale;
  }
  return total;
}

inline float dot_f32(const float* a, const float* b, size_t n) {
  float sum = 0.0f;
  size_t i = 0;
#if defined(__ARM_NEON)
  float32x4_t vsum = vdupq_n_f32(0.0f);
  for (; i + 4 <= n; i += 4) {
    vsum = vmlaq_f32(vsum, vld1q_f32(a + i), vld1q_f32(b + i));
  }
  sum = neon_hsum_f32(vsum);
#endif
  for (; i < n; ++i) sum += a[i] * b[i];
  return sum;
}

void linear_batch(
    const TensorView& w,
    const TensorView* bias,
    const float* x_batch, // [B, cols]
    float* y_batch,       // [B, rows]
    size_t batch,
    ThreadPool& pool,
    bool hadamard_q4 = false) {
  if (batch == 0) return;
  const size_t rows = w.shape[0];
  const size_t cols = w.shape[1];
  const float* b = (bias && bias->valid()) ? bias->f32() : nullptr;

  if (w.dtype == TensorDtype::Q4G32) {
    const size_t ng = cols / 32;
    const uint16_t* scales_base = reinterpret_cast<const uint16_t*>(w.data);
    const uint8_t* packed_base = w.data + rows * ng * sizeof(uint16_t);
    Q8ActBatch x_q8;
    std::vector<float> x_rot;
    const float* x_eff = x_batch;
    bool use_q8 = false;
#if defined(__aarch64__) && (defined(__ARM_FEATURE_DOTPROD) || defined(SYASR_RUNTIME_DOTPROD))
    if (cpu_has_dotprod()) {
      use_q8 = true;
      x_q8.prepare(x_batch, batch, cols, hadamard_q4);
    }
#endif
    if (!use_q8 && hadamard_q4) {
      x_rot.assign(x_batch, x_batch + batch * cols);
      for (size_t bi = 0; bi < batch; ++bi) {
        for (size_t g = 0; g < ng; ++g) {
          fwht32_inplace(x_rot.data() + bi * cols + g * 32);
        }
      }
      x_eff = x_rot.data();
    }
    // Read each 4bg32 weight row ONCE from DRAM and reuse across 4-token or 4-row NEON register tiles!
    pool.parallel_for(rows, [&](size_t r0, size_t r1) {
      size_t r = r0;
#if defined(__aarch64__) && (defined(__ARM_FEATURE_DOTPROD) || defined(SYASR_RUNTIME_DOTPROD))
      if (use_q8 && batch == 1) {
        const size_t pk_stride = cols / 2;
        const Q8ActView v0 = x_q8.view(0);
        for (; r + 4 <= r1; r += 4) {
          float o4[4];
          dot_q4_g32_4rows_sdot(
              scales_base + (r + 0) * ng, packed_base + (r + 0) * pk_stride,
              scales_base + (r + 1) * ng, packed_base + (r + 1) * pk_stride,
              scales_base + (r + 2) * ng, packed_base + (r + 2) * pk_stride,
              scales_base + (r + 3) * ng, packed_base + (r + 3) * pk_stride,
              &v0, cols, o4);
          y_batch[r + 0] = o4[0] + (b ? b[r + 0] : 0.0f);
          y_batch[r + 1] = o4[1] + (b ? b[r + 1] : 0.0f);
          y_batch[r + 2] = o4[2] + (b ? b[r + 2] : 0.0f);
          y_batch[r + 3] = o4[3] + (b ? b[r + 3] : 0.0f);
        }
      }
#endif
      for (; r < r1; ++r) {
        const uint16_t* sc_r = scales_base + r * ng;
        const uint8_t* pk_r = packed_base + r * (cols / 2);
        const float br = b ? b[r] : 0.0f;
        size_t bi = 0;
#if defined(__aarch64__) && (defined(__ARM_FEATURE_DOTPROD) || defined(SYASR_RUNTIME_DOTPROD))
        if (use_q8) {
          for (; bi + 4 <= batch; bi += 4) {
            float o4[4];
            const Q8ActView v0 = x_q8.view(bi + 0);
            const Q8ActView v1 = x_q8.view(bi + 1);
            const Q8ActView v2 = x_q8.view(bi + 2);
            const Q8ActView v3 = x_q8.view(bi + 3);
            dot_q4_g32_row_sdot_4x(sc_r, pk_r, &v0, &v1, &v2, &v3, cols, o4);
            y_batch[(bi + 0) * rows + r] = o4[0] + br;
            y_batch[(bi + 1) * rows + r] = o4[1] + br;
            y_batch[(bi + 2) * rows + r] = o4[2] + br;
            y_batch[(bi + 3) * rows + r] = o4[3] + br;
          }
        }
#endif
        for (; bi < batch; ++bi) {
          const Q8ActView v = use_q8 ? x_q8.view(bi) : Q8ActView{};
          float val = dot_q4_g32_row(sc_r, pk_r, x_eff + bi * cols, use_q8 ? &v : nullptr, cols);
          y_batch[bi * rows + r] = val + br;
        }
      }
    });
  } else if (w.dtype == TensorDtype::Q3G32) {
    const size_t ng = cols / 32;
    const size_t pk_stride = ng * 12;
    const uint16_t* scales_base = reinterpret_cast<const uint16_t*>(w.data);
    const uint8_t* packed_base = w.data + rows * ng * sizeof(uint16_t);
    Q8ActBatch x_q8;
    std::vector<float> x_rot;
    const float* x_eff = x_batch;
    bool use_q8 = false;
#if defined(__aarch64__) && (defined(__ARM_FEATURE_DOTPROD) || defined(SYASR_RUNTIME_DOTPROD))
    if (cpu_has_dotprod()) {
      use_q8 = true;
      x_q8.prepare(x_batch, batch, cols, hadamard_q4);
    }
#endif
    if (!use_q8 && hadamard_q4) {
      x_rot.assign(x_batch, x_batch + batch * cols);
      for (size_t bi = 0; bi < batch; ++bi) {
        for (size_t g = 0; g < ng; ++g) {
          fwht32_inplace(x_rot.data() + bi * cols + g * 32);
        }
      }
      x_eff = x_rot.data();
    }
    pool.parallel_for(rows, [&](size_t r0, size_t r1) {
      size_t r = r0;
#if defined(__aarch64__) && (defined(__ARM_FEATURE_DOTPROD) || defined(SYASR_RUNTIME_DOTPROD))
      if (use_q8 && batch == 1) {
        const Q8ActView v0 = x_q8.view(0);
        for (; r + 4 <= r1; r += 4) {
          float o4[4];
          dot_q3_g32_4rows_sdot(
              scales_base + (r + 0) * ng, packed_base + (r + 0) * pk_stride,
              scales_base + (r + 1) * ng, packed_base + (r + 1) * pk_stride,
              scales_base + (r + 2) * ng, packed_base + (r + 2) * pk_stride,
              scales_base + (r + 3) * ng, packed_base + (r + 3) * pk_stride,
              &v0, cols, o4);
          y_batch[r + 0] = o4[0] + (b ? b[r + 0] : 0.0f);
          y_batch[r + 1] = o4[1] + (b ? b[r + 1] : 0.0f);
          y_batch[r + 2] = o4[2] + (b ? b[r + 2] : 0.0f);
          y_batch[r + 3] = o4[3] + (b ? b[r + 3] : 0.0f);
        }
      }
#endif
      for (; r < r1; ++r) {
        const uint16_t* sc_r = scales_base + r * ng;
        const uint8_t* pk_r = packed_base + r * pk_stride;
        const float br = b ? b[r] : 0.0f;
        size_t bi = 0;
#if defined(__aarch64__) && (defined(__ARM_FEATURE_DOTPROD) || defined(SYASR_RUNTIME_DOTPROD))
        if (use_q8) {
          for (; bi + 4 <= batch; bi += 4) {
            float o4[4];
            const Q8ActView v0 = x_q8.view(bi + 0);
            const Q8ActView v1 = x_q8.view(bi + 1);
            const Q8ActView v2 = x_q8.view(bi + 2);
            const Q8ActView v3 = x_q8.view(bi + 3);
            dot_q3_g32_row_sdot_4x(sc_r, pk_r, &v0, &v1, &v2, &v3, cols, o4);
            y_batch[(bi + 0) * rows + r] = o4[0] + br;
            y_batch[(bi + 1) * rows + r] = o4[1] + br;
            y_batch[(bi + 2) * rows + r] = o4[2] + br;
            y_batch[(bi + 3) * rows + r] = o4[3] + br;
          }
        }
#endif
        for (; bi < batch; ++bi) {
          const Q8ActView v = use_q8 ? x_q8.view(bi) : Q8ActView{};
          float val = dot_q3_g32_row(sc_r, pk_r, x_eff + bi * cols, use_q8 ? &v : nullptr, cols);
          y_batch[bi * rows + r] = val + br;
        }
      }
    });
  } else if (w.dtype == TensorDtype::F32) {
    const float* wf = w.f32();
    pool.parallel_for(rows, [&](size_t r0, size_t r1) {
      for (size_t r = r0; r < r1; ++r) {
        const float* wr = wf + r * cols;
        const float br = b ? b[r] : 0.0f;
        for (size_t bi = 0; bi < batch; ++bi) {
          y_batch[bi * rows + r] = dot_f32(wr, x_batch + bi * cols, cols) + br;
        }
      }
    });
  } else if (w.dtype == TensorDtype::Q8Row) {
    const float* scales = reinterpret_cast<const float*>(w.data);
    const int8_t* q = reinterpret_cast<const int8_t*>(w.data + rows * sizeof(float));
#if defined(__aarch64__) && (defined(__ARM_FEATURE_DOTPROD) || defined(SYASR_RUNTIME_DOTPROD))
    if (cpu_has_dotprod()) {
      // Quantize each activation row once with NEON and run 4-token tiled SDOT per weight row.
      std::vector<int8_t> x_q8(batch * cols);
      std::vector<float> x_scales(batch, 1.0f);
      for (size_t bi = 0; bi < batch; ++bi) {
        x_scales[bi] = quantize_row_i8(x_batch + bi * cols, cols, x_q8.data() + bi * cols);
      }
      pool.parallel_for(rows, [&](size_t r0, size_t r1) {
        size_t r = r0;
        if (batch == 1) {
          const float xsc = x_scales[0];
          const int8_t* x0 = x_q8.data();
          for (; r + 4 <= r1; r += 4) {
            int32_t o4[4];
            dot_i8_4rows_sdot(
                q + (r + 0) * cols, q + (r + 1) * cols, q + (r + 2) * cols, q + (r + 3) * cols,
                x0, cols, o4);
            y_batch[r + 0] = static_cast<float>(o4[0]) * (scales[r + 0] * xsc) + (b ? b[r + 0] : 0.0f);
            y_batch[r + 1] = static_cast<float>(o4[1]) * (scales[r + 1] * xsc) + (b ? b[r + 1] : 0.0f);
            y_batch[r + 2] = static_cast<float>(o4[2]) * (scales[r + 2] * xsc) + (b ? b[r + 2] : 0.0f);
            y_batch[r + 3] = static_cast<float>(o4[3]) * (scales[r + 3] * xsc) + (b ? b[r + 3] : 0.0f);
          }
        }
        for (; r < r1; ++r) {
          const float sc = scales[r];
          const int8_t* qr = q + r * cols;
          const float br = b ? b[r] : 0.0f;
          size_t bi = 0;
          for (; bi + 4 <= batch; bi += 4) {
            int32_t o4[4];
            dot_i8_sdot_4x(
                qr,
                x_q8.data() + (bi + 0) * cols,
                x_q8.data() + (bi + 1) * cols,
                x_q8.data() + (bi + 2) * cols,
                x_q8.data() + (bi + 3) * cols,
                cols,
                o4);
            y_batch[(bi + 0) * rows + r] = static_cast<float>(o4[0]) * (sc * x_scales[bi + 0]) + br;
            y_batch[(bi + 1) * rows + r] = static_cast<float>(o4[1]) * (sc * x_scales[bi + 1]) + br;
            y_batch[(bi + 2) * rows + r] = static_cast<float>(o4[2]) * (sc * x_scales[bi + 2]) + br;
            y_batch[(bi + 3) * rows + r] = static_cast<float>(o4[3]) * (sc * x_scales[bi + 3]) + br;
          }
          for (; bi < batch; ++bi) {
            const int32_t isum = dot_i8_sdot(qr, x_q8.data() + bi * cols, cols);
            y_batch[bi * rows + r] = static_cast<float>(isum) * (sc * x_scales[bi]) + br;
          }
        }
      });
      return;
    }
#endif
    pool.parallel_for(rows, [&](size_t r0, size_t r1) {
#if defined(__APPLE__) && defined(__aarch64__) && !defined(__ARM_FEATURE_DOTPROD) && defined(SONGYAN_QUANT_KERNELS_ONLY)
      // The generic iOS target has no SDOT. Give each lane a separate output
      // so the FP32 products are still added in their original column order.
      if (!b && batch >= 4 && cols % 64 == 0 && r1 - r0 >= 4) {
        std::vector<float32x4_t> packed(cols);
        for (; r0 + 4 <= r1; r0 += 4) {
          const int8_t* w = q + r0 * cols;
          for (size_t c = 0; c < cols; ++c) {
            packed[c] = {float(w[c]), float(w[cols+c]), float(w[2*cols+c]), float(w[3*cols+c])};
          }
          const auto scale = vld1q_f32(scales + r0);
          size_t bi = 0;
          for (; bi + 8 <= batch; bi += 8) {
            float32x4_t acc[8]{};
            for (size_t c = 0; c < cols; ++c) {
              for (size_t j = 0; j < 8; ++j) {
                // Keep multiplication separate, matching the complete scalar blocks.
                const auto product = packed[c] * x_batch[(bi+j)*cols+c];
                acc[j] += product;
              }
            }
            for (size_t j = 0; j < 8; ++j) {
              vst1q_f32(y_batch + (bi+j)*rows + r0, acc[j]*scale + vdupq_n_f32(0.f));
            }
          }
          for (; bi < batch; ++bi) {
            float32x4_t acc{};
            for (size_t c = 0; c < cols; ++c) {
              const auto product = packed[c] * x_batch[bi*cols+c];
              acc += product;
            }
            vst1q_f32(y_batch + bi*rows + r0, acc*scale + vdupq_n_f32(0.f));
          }
        }
      }
#endif
      for (size_t r = r0; r < r1; ++r) {
        const float sc = scales[r];
        const int8_t* qr = q + r * cols;
        const float br = b ? b[r] : 0.0f;
        for (size_t bi = 0; bi < batch; ++bi) {
          const float* xb = x_batch + bi * cols;
          float acc = 0.0f;
          for (size_t c = 0; c < cols; ++c) acc += static_cast<float>(qr[c]) * xb[c];
          y_batch[bi * rows + r] = acc * sc + br;
        }
      }
    });
  }
}

inline float dot_f32_f16(const float* a, const uint16_t* b_f16, size_t n) {
  float sum = 0.0f;
  size_t i = 0;
#if defined(__aarch64__) && defined(__ARM_FP16_FORMAT_IEEE)
  float32x4_t vsum0 = vdupq_n_f32(0.0f);
  float32x4_t vsum1 = vdupq_n_f32(0.0f);
  for (; i + 8 <= n; i += 8) {
    float16x8_t bh = vld1q_f16(reinterpret_cast<const __fp16*>(b_f16 + i));
    vsum0 = vfmaq_f32(vsum0, vld1q_f32(a + i), vcvt_f32_f16(vget_low_f16(bh)));
    vsum1 = vfmaq_f32(vsum1, vld1q_f32(a + i + 4), vcvt_f32_f16(vget_high_f16(bh)));
  }
  sum = neon_hsum_f32(vaddq_f32(vsum0, vsum1));
#endif
  for (; i < n; ++i) sum += a[i] * fp16_to_fp32(b_f16[i]);
  return sum;
}

inline void axpy_f16_to_f32(float p, const uint16_t* v_f16, float* dst, size_t n) {
  size_t i = 0;
#if defined(__aarch64__) && defined(__ARM_FP16_FORMAT_IEEE)
  const float32x4_t vp = vdupq_n_f32(p);
  for (; i + 8 <= n; i += 8) {
    float16x8_t vh = vld1q_f16(reinterpret_cast<const __fp16*>(v_f16 + i));
    vst1q_f32(dst + i, vfmaq_f32(vld1q_f32(dst + i), vp, vcvt_f32_f16(vget_low_f16(vh))));
    vst1q_f32(dst + i + 4, vfmaq_f32(vld1q_f32(dst + i + 4), vp, vcvt_f32_f16(vget_high_f16(vh))));
  }
#endif
  for (; i < n; ++i) dst[i] += p * fp16_to_fp32(v_f16[i]);
}

inline void store_f32_as_f16(const float* src, uint16_t* dst, size_t n) {
  size_t i = 0;
#if defined(__aarch64__) && defined(__ARM_FP16_FORMAT_IEEE)
  for (; i + 8 <= n; i += 8) {
    float16x4_t lo = vcvt_f16_f32(vld1q_f32(src + i));
    float16x4_t hi = vcvt_f16_f32(vld1q_f32(src + i + 4));
    vst1q_f16(reinterpret_cast<__fp16*>(dst + i), vcombine_f16(lo, hi));
  }
#endif
  for (; i < n; ++i) dst[i] = fp32_to_fp16(src[i]);
}

// Q8_G32 KV-cache helpers (~47% smaller KV RAM than FP16 for iOS Jetsam survival).
inline void store_f32_as_q8_g32(const float* src, int8_t* dst_q, uint16_t* dst_sc, size_t n) {
  const size_t ng = n / 32;
  for (size_t g = 0; g < ng; ++g) {
    float sc = quantize_row_i8(src + g * 32, 32, dst_q + g * 32);
    dst_sc[g] = fp32_to_fp16(sc);
  }
}

#if defined(__aarch64__) && (defined(__ARM_FEATURE_DOTPROD) || defined(SYASR_RUNTIME_DOTPROD))
#if defined(SYASR_RUNTIME_DOTPROD)
__attribute__((target("dotprod")))
#endif
float dot_q8_g32_kv_sdot(
    const int8_t* q_i8,
    const float* q_sc,
    const int8_t* k_i8,
    const uint16_t* k_sc_f16,
    size_t hd) {
  const size_t ng = hd / 32;
  float total = 0.0f;
  for (size_t g = 0; g < ng; ++g) {
    int32x4_t acc = vdupq_n_s32(0);
    acc = vdotq_s32(acc, vld1q_s8(q_i8 + g * 32), vld1q_s8(k_i8 + g * 32));
    acc = vdotq_s32(acc, vld1q_s8(q_i8 + g * 32 + 16), vld1q_s8(k_i8 + g * 32 + 16));
    total += static_cast<float>(vaddvq_s32(acc)) * (q_sc[g] * fp16_to_fp32(k_sc_f16[g]));
  }
  return total;
}
#endif

inline float dot_q8_g32_kv(
    const int8_t* q_i8,
    const float* q_sc,
    const int8_t* k_i8,
    const uint16_t* k_sc_f16,
    size_t hd) {
#if defined(__aarch64__) && (defined(__ARM_FEATURE_DOTPROD) || defined(SYASR_RUNTIME_DOTPROD))
  if (cpu_has_dotprod()) {
    return dot_q8_g32_kv_sdot(q_i8, q_sc, k_i8, k_sc_f16, hd);
  }
#endif
  const size_t ng = hd / 32;
  float total = 0.0f;
  for (size_t g = 0; g < ng; ++g) {
    int32_t acc = 0;
    for (size_t i = 0; i < 32; ++i) {
      acc += static_cast<int32_t>(q_i8[g * 32 + i]) * static_cast<int32_t>(k_i8[g * 32 + i]);
    }
    total += static_cast<float>(acc) * (q_sc[g] * fp16_to_fp32(k_sc_f16[g]));
  }
  return total;
}

inline void axpy_q8_g32_to_f32(float p, const int8_t* v_i8, const uint16_t* v_sc_f16, float* dst, size_t hd) {
  const size_t ng = hd / 32;
  for (size_t g = 0; g < ng; ++g) {
    const float ps = p * fp16_to_fp32(v_sc_f16[g]);
    const int8_t* vg = v_i8 + g * 32;
    float* dg = dst + g * 32;
#if defined(__ARM_NEON)
    const float32x4_t vps = vdupq_n_f32(ps);
    int8x16_t v0 = vld1q_s8(vg);
    int8x16_t v1 = vld1q_s8(vg + 16);
    int16x8_t w0 = vmovl_s8(vget_low_s8(v0));
    int16x8_t w1 = vmovl_s8(vget_high_s8(v0));
    int16x8_t w2 = vmovl_s8(vget_low_s8(v1));
    int16x8_t w3 = vmovl_s8(vget_high_s8(v1));
    vst1q_f32(dg + 0, vmlaq_f32(vld1q_f32(dg + 0), vps, vcvtq_f32_s32(vmovl_s16(vget_low_s16(w0)))));
    vst1q_f32(dg + 4, vmlaq_f32(vld1q_f32(dg + 4), vps, vcvtq_f32_s32(vmovl_s16(vget_high_s16(w0)))));
    vst1q_f32(dg + 8, vmlaq_f32(vld1q_f32(dg + 8), vps, vcvtq_f32_s32(vmovl_s16(vget_low_s16(w1)))));
    vst1q_f32(dg + 12, vmlaq_f32(vld1q_f32(dg + 12), vps, vcvtq_f32_s32(vmovl_s16(vget_high_s16(w1)))));
    vst1q_f32(dg + 16, vmlaq_f32(vld1q_f32(dg + 16), vps, vcvtq_f32_s32(vmovl_s16(vget_low_s16(w2)))));
    vst1q_f32(dg + 20, vmlaq_f32(vld1q_f32(dg + 20), vps, vcvtq_f32_s32(vmovl_s16(vget_high_s16(w2)))));
    vst1q_f32(dg + 24, vmlaq_f32(vld1q_f32(dg + 24), vps, vcvtq_f32_s32(vmovl_s16(vget_low_s16(w3)))));
    vst1q_f32(dg + 28, vmlaq_f32(vld1q_f32(dg + 28), vps, vcvtq_f32_s32(vmovl_s16(vget_high_s16(w3)))));
#else
    for (size_t i = 0; i < 32; ++i) dg[i] += ps * static_cast<float>(vg[i]);
#endif
  }
}

// Fused Q+K projection (Q4_G32 or Q3_G32) sharing ONE input quantization and ONE thread barrier!
void linear_pair_q4_batch(
    const TensorView& w_a,
    const TensorView& w_b,
    const float* x_batch,
    float* out_a,
    float* out_b,
    size_t batch,
    ThreadPool& pool,
    bool hadamard_q4 = false) {
  if (batch == 0) return;
  const bool both_q4 = (w_a.dtype == TensorDtype::Q4G32 && w_b.dtype == TensorDtype::Q4G32);
  const bool both_q3 = (w_a.dtype == TensorDtype::Q3G32 && w_b.dtype == TensorDtype::Q3G32);
  if (!both_q4 && !both_q3) {
    linear_batch(w_a, nullptr, x_batch, out_a, batch, pool, hadamard_q4);
    linear_batch(w_b, nullptr, x_batch, out_b, batch, pool, hadamard_q4);
    return;
  }
  const size_t rows_a = w_a.shape[0];
  const size_t rows_b = w_b.shape[0];
  const size_t cols = w_a.shape[1];
  const size_t ng = cols / 32;
  const size_t pk_stride = both_q4 ? (cols / 2) : (ng * 12);
  const uint16_t* sc_a_base = reinterpret_cast<const uint16_t*>(w_a.data);
  const uint8_t* pk_a_base = w_a.data + rows_a * ng * sizeof(uint16_t);
  const uint16_t* sc_b_base = reinterpret_cast<const uint16_t*>(w_b.data);
  const uint8_t* pk_b_base = w_b.data + rows_b * ng * sizeof(uint16_t);

  Q8ActBatch x_q8;
  std::vector<float> x_rot;
  const float* x_eff = x_batch;
  bool use_q8 = false;
#if defined(__aarch64__) && (defined(__ARM_FEATURE_DOTPROD) || defined(SYASR_RUNTIME_DOTPROD))
  if (cpu_has_dotprod()) {
    use_q8 = true;
    x_q8.prepare(x_batch, batch, cols, hadamard_q4);
  }
#endif
  if (!use_q8 && hadamard_q4) {
    x_rot.assign(x_batch, x_batch + batch * cols);
    for (size_t bi = 0; bi < batch; ++bi) {
      for (size_t g = 0; g < ng; ++g) {
        fwht32_inplace(x_rot.data() + bi * cols + g * 32);
      }
    }
    x_eff = x_rot.data();
  }
  const size_t total_rows = rows_a + rows_b;
  pool.parallel_for(total_rows, [&](size_t idx0, size_t idx1) {
    auto run_range = [&](size_t start, size_t end, const uint16_t* sc_base, const uint8_t* pk_base,
                         size_t nrows, float* dst) {
      size_t r = start;
#if defined(__aarch64__) && (defined(__ARM_FEATURE_DOTPROD) || defined(SYASR_RUNTIME_DOTPROD))
      if (use_q8 && batch == 1) {
        const Q8ActView v0 = x_q8.view(0);
        for (; r + 4 <= end; r += 4) {
          float o4[4];
          if (both_q4) {
            dot_q4_g32_4rows_sdot(
                sc_base + (r + 0) * ng, pk_base + (r + 0) * pk_stride,
                sc_base + (r + 1) * ng, pk_base + (r + 1) * pk_stride,
                sc_base + (r + 2) * ng, pk_base + (r + 2) * pk_stride,
                sc_base + (r + 3) * ng, pk_base + (r + 3) * pk_stride,
                &v0, cols, o4);
          } else {
            dot_q3_g32_4rows_sdot(
                sc_base + (r + 0) * ng, pk_base + (r + 0) * pk_stride,
                sc_base + (r + 1) * ng, pk_base + (r + 1) * pk_stride,
                sc_base + (r + 2) * ng, pk_base + (r + 2) * pk_stride,
                sc_base + (r + 3) * ng, pk_base + (r + 3) * pk_stride,
                &v0, cols, o4);
          }
          dst[r + 0] = o4[0];
          dst[r + 1] = o4[1];
          dst[r + 2] = o4[2];
          dst[r + 3] = o4[3];
        }
      }
#endif
      for (; r < end; ++r) {
        const uint16_t* sc_r = sc_base + r * ng;
        const uint8_t* pk_r = pk_base + r * pk_stride;
        size_t bi = 0;
#if defined(__aarch64__) && (defined(__ARM_FEATURE_DOTPROD) || defined(SYASR_RUNTIME_DOTPROD))
        if (use_q8) {
          for (; bi + 4 <= batch; bi += 4) {
            float o4[4];
            const Q8ActView v0 = x_q8.view(bi + 0);
            const Q8ActView v1 = x_q8.view(bi + 1);
            const Q8ActView v2 = x_q8.view(bi + 2);
            const Q8ActView v3 = x_q8.view(bi + 3);
            if (both_q4) {
              dot_q4_g32_row_sdot_4x(sc_r, pk_r, &v0, &v1, &v2, &v3, cols, o4);
            } else {
              dot_q3_g32_row_sdot_4x(sc_r, pk_r, &v0, &v1, &v2, &v3, cols, o4);
            }
            dst[(bi + 0) * nrows + r] = o4[0];
            dst[(bi + 1) * nrows + r] = o4[1];
            dst[(bi + 2) * nrows + r] = o4[2];
            dst[(bi + 3) * nrows + r] = o4[3];
          }
        }
#endif
        for (; bi < batch; ++bi) {
          const Q8ActView v = use_q8 ? x_q8.view(bi) : Q8ActView{};
          dst[bi * nrows + r] = both_q4
              ? dot_q4_g32_row(sc_r, pk_r, x_eff + bi * cols, use_q8 ? &v : nullptr, cols)
              : dot_q3_g32_row(sc_r, pk_r, x_eff + bi * cols, use_q8 ? &v : nullptr, cols);
        }
      }
    };
    if (idx0 < rows_a) {
      run_range(idx0, std::min(idx1, rows_a), sc_a_base, pk_a_base, rows_a, out_a);
    }
    if (idx1 > rows_a) {
      run_range(idx0 > rows_a ? (idx0 - rows_a) : 0, idx1 - rows_a, sc_b_base, pk_b_base, rows_b, out_b);
    }
  });
}

// Fused SwiGLU gate_proj + up_proj (Q4_G32 or Q3_G32) sharing ONE input quantization and ONE thread barrier!
void linear_swiglu_batch(
    const TensorView& w_gate,
    const TensorView& w_up,
    const float* x_batch, // [B, cols]
    float* out_batch,     // [B, rows]
    size_t batch,
    ThreadPool& pool,
    bool hadamard_q4 = false) {
  if (batch == 0) return;
  const bool both_q4 = (w_gate.dtype == TensorDtype::Q4G32 && w_up.dtype == TensorDtype::Q4G32);
  const bool both_q3 = (w_gate.dtype == TensorDtype::Q3G32 && w_up.dtype == TensorDtype::Q3G32);
  if (!both_q4 && !both_q3) {
    const size_t rows = w_gate.shape[0];
    std::vector<float> up_tmp(batch * rows);
    linear_batch(w_gate, nullptr, x_batch, out_batch, batch, pool, hadamard_q4);
    linear_batch(w_up, nullptr, x_batch, up_tmp.data(), batch, pool, hadamard_q4);
    for (size_t i = 0; i < batch * rows; ++i) out_batch[i] = silu_fn(out_batch[i]) * up_tmp[i];
    return;
  }
  const size_t rows = w_gate.shape[0];
  const size_t cols = w_gate.shape[1];
  const size_t ng = cols / 32;
  const size_t pk_stride = both_q4 ? (cols / 2) : (ng * 12);
  const uint16_t* sc_g_base = reinterpret_cast<const uint16_t*>(w_gate.data);
  const uint8_t* pk_g_base = w_gate.data + rows * ng * sizeof(uint16_t);
  const uint16_t* sc_u_base = reinterpret_cast<const uint16_t*>(w_up.data);
  const uint8_t* pk_u_base = w_up.data + rows * ng * sizeof(uint16_t);

  Q8ActBatch x_q8;
  std::vector<float> x_rot;
  const float* x_eff = x_batch;
  bool use_q8 = false;
#if defined(__aarch64__) && (defined(__ARM_FEATURE_DOTPROD) || defined(SYASR_RUNTIME_DOTPROD))
  if (cpu_has_dotprod()) {
    use_q8 = true;
    x_q8.prepare(x_batch, batch, cols, hadamard_q4);
  }
#endif
  if (!use_q8 && hadamard_q4) {
    x_rot.assign(x_batch, x_batch + batch * cols);
    for (size_t bi = 0; bi < batch; ++bi) {
      for (size_t g = 0; g < ng; ++g) {
        fwht32_inplace(x_rot.data() + bi * cols + g * 32);
      }
    }
    x_eff = x_rot.data();
  }
  pool.parallel_for(rows, [&](size_t r0, size_t r1) {
    size_t r = r0;
#if defined(__aarch64__) && (defined(__ARM_FEATURE_DOTPROD) || defined(SYASR_RUNTIME_DOTPROD))
    if (use_q8 && batch == 1) {
      const Q8ActView v0 = x_q8.view(0);
      for (; r + 4 <= r1; r += 4) {
        float g4[4], u4[4];
        if (both_q4) {
          dot_q4_g32_4rows_sdot(
              sc_g_base + (r + 0) * ng, pk_g_base + (r + 0) * pk_stride,
              sc_g_base + (r + 1) * ng, pk_g_base + (r + 1) * pk_stride,
              sc_g_base + (r + 2) * ng, pk_g_base + (r + 2) * pk_stride,
              sc_g_base + (r + 3) * ng, pk_g_base + (r + 3) * pk_stride,
              &v0, cols, g4);
          dot_q4_g32_4rows_sdot(
              sc_u_base + (r + 0) * ng, pk_u_base + (r + 0) * pk_stride,
              sc_u_base + (r + 1) * ng, pk_u_base + (r + 1) * pk_stride,
              sc_u_base + (r + 2) * ng, pk_u_base + (r + 2) * pk_stride,
              sc_u_base + (r + 3) * ng, pk_u_base + (r + 3) * pk_stride,
              &v0, cols, u4);
        } else {
          dot_q3_g32_4rows_sdot(
              sc_g_base + (r + 0) * ng, pk_g_base + (r + 0) * pk_stride,
              sc_g_base + (r + 1) * ng, pk_g_base + (r + 1) * pk_stride,
              sc_g_base + (r + 2) * ng, pk_g_base + (r + 2) * pk_stride,
              sc_g_base + (r + 3) * ng, pk_g_base + (r + 3) * pk_stride,
              &v0, cols, g4);
          dot_q3_g32_4rows_sdot(
              sc_u_base + (r + 0) * ng, pk_u_base + (r + 0) * pk_stride,
              sc_u_base + (r + 1) * ng, pk_u_base + (r + 1) * pk_stride,
              sc_u_base + (r + 2) * ng, pk_u_base + (r + 2) * pk_stride,
              sc_u_base + (r + 3) * ng, pk_u_base + (r + 3) * pk_stride,
              &v0, cols, u4);
        }
        out_batch[r + 0] = silu_fn(g4[0]) * u4[0];
        out_batch[r + 1] = silu_fn(g4[1]) * u4[1];
        out_batch[r + 2] = silu_fn(g4[2]) * u4[2];
        out_batch[r + 3] = silu_fn(g4[3]) * u4[3];
      }
    }
#endif
    for (; r < r1; ++r) {
      const uint16_t* sc_g = sc_g_base + r * ng;
      const uint8_t* pk_g = pk_g_base + r * pk_stride;
      const uint16_t* sc_u = sc_u_base + r * ng;
      const uint8_t* pk_u = pk_u_base + r * pk_stride;
      size_t bi = 0;
#if defined(__aarch64__) && (defined(__ARM_FEATURE_DOTPROD) || defined(SYASR_RUNTIME_DOTPROD))
      if (use_q8) {
        for (; bi + 4 <= batch; bi += 4) {
          float g4[4], u4[4];
          const Q8ActView v0 = x_q8.view(bi + 0);
          const Q8ActView v1 = x_q8.view(bi + 1);
          const Q8ActView v2 = x_q8.view(bi + 2);
          const Q8ActView v3 = x_q8.view(bi + 3);
          if (both_q4) {
            dot_q4_g32_row_sdot_4x(sc_g, pk_g, &v0, &v1, &v2, &v3, cols, g4);
            dot_q4_g32_row_sdot_4x(sc_u, pk_u, &v0, &v1, &v2, &v3, cols, u4);
          } else {
            dot_q3_g32_row_sdot_4x(sc_g, pk_g, &v0, &v1, &v2, &v3, cols, g4);
            dot_q3_g32_row_sdot_4x(sc_u, pk_u, &v0, &v1, &v2, &v3, cols, u4);
          }
          out_batch[(bi + 0) * rows + r] = silu_fn(g4[0]) * u4[0];
          out_batch[(bi + 1) * rows + r] = silu_fn(g4[1]) * u4[1];
          out_batch[(bi + 2) * rows + r] = silu_fn(g4[2]) * u4[2];
          out_batch[(bi + 3) * rows + r] = silu_fn(g4[3]) * u4[3];
        }
      }
#endif
      for (; bi < batch; ++bi) {
        const Q8ActView v = use_q8 ? x_q8.view(bi) : Q8ActView{};
        const float gv = both_q4
            ? dot_q4_g32_row(sc_g, pk_g, x_eff + bi * cols, use_q8 ? &v : nullptr, cols)
            : dot_q3_g32_row(sc_g, pk_g, x_eff + bi * cols, use_q8 ? &v : nullptr, cols);
        const float uv = both_q4
            ? dot_q4_g32_row(sc_u, pk_u, x_eff + bi * cols, use_q8 ? &v : nullptr, cols)
            : dot_q3_g32_row(sc_u, pk_u, x_eff + bi * cols, use_q8 ? &v : nullptr, cols);
        out_batch[bi * rows + r] = silu_fn(gv) * uv;
      }
    }
  });
}

void embed_lookup(const TensorView& emb, int32_t token_id, float* out) {
  const size_t rows = emb.shape[0];
  const size_t dim = emb.shape[1];
  if (token_id < 0 || static_cast<size_t>(token_id) >= rows) {
    std::memset(out, 0, dim * sizeof(float));
    return;
  }
  const size_t r = static_cast<size_t>(token_id);
  if (emb.dtype == TensorDtype::Q8Row) {
    const float* scales = reinterpret_cast<const float*>(emb.data);
    const int8_t* q = reinterpret_cast<const int8_t*>(emb.data + rows * sizeof(float));
    const float sc = scales[r];
    const int8_t* qr = q + r * dim;
    for (size_t c = 0; c < dim; ++c) out[c] = static_cast<float>(qr[c]) * sc;
  } else if (emb.dtype == TensorDtype::Q4G32) {
    const size_t ng = dim / 32;
    const uint16_t* sc_r = reinterpret_cast<const uint16_t*>(emb.data) + r * ng;
    const uint8_t* pk_r = emb.data + rows * ng * sizeof(uint16_t) + r * (dim / 2);
    for (size_t g = 0; g < ng; ++g) {
      const float sc = fp16_to_fp32(sc_r[g]);
      const uint8_t* gp = pk_r + g * 16;
      float* dst = out + g * 32;
      for (size_t j = 0; j < 16; ++j) {
        const uint8_t byte = gp[j];
        const int32_t q0 = static_cast<int32_t>(byte & 0x0Fu) - 8;
        const int32_t q1 = static_cast<int32_t>(byte >> 4) - 8;
        // Split-half layout matching export_syasr.py: low nibbles -> [0..15], high nibbles -> [16..31]
        dst[j] = static_cast<float>(q0) * sc;
        dst[j + 16] = static_cast<float>(q1) * sc;
      }
    }
  } else if (emb.dtype == TensorDtype::F32) {
    std::memcpy(out, emb.f32() + r * dim, dim * sizeof(float));
  }
}

struct ArgmaxTop3 {
  int32_t ids[3] = {kTokEos, kTokEos, kTokEos};
  float vals[3] = {-1e30f, -1e30f, -1e30f};
  inline void push(int32_t id, float v) {
    if (v <= vals[2]) return;
    if (v > vals[0]) {
      vals[2] = vals[1]; ids[2] = ids[1];
      vals[1] = vals[0]; ids[1] = ids[0];
      vals[0] = v; ids[0] = id;
    } else if (v > vals[1]) {
      vals[2] = vals[1]; ids[2] = ids[1];
      vals[1] = v; ids[1] = id;
    } else {
      vals[2] = v; ids[2] = id;
    }
  }
};

// Fast batched multi-threaded argmax (+ zero-overhead Top-3 acoustic alternatives) over tied
// embed_tokens [vocab_size, dec_dim] (q8_row or q4_g32).
// Reads the embedding table ONCE across all `batch` vectors (up to 65x less DRAM traffic!).
void argmax_q8_row_batch(
    const TensorView& emb,
    const float* x_batch,
    size_t batch,
    int32_t* out_ids,
    ThreadPool& pool,
    ArgmaxTop3* out_top3 = nullptr) {
  if (batch == 0) return;
  const size_t rows = emb.shape[0];
  const size_t cols = emb.shape[1];
  const int n_chunks = std::max(1, pool.size());
  std::vector<ArgmaxTop3> chunk_top3(static_cast<size_t>(n_chunks) * batch);
  const size_t stride = (rows + static_cast<size_t>(n_chunks) - 1) / static_cast<size_t>(n_chunks);
  [[maybe_unused]] const bool use_sdot =
#if defined(__aarch64__) && (defined(__ARM_FEATURE_DOTPROD) || defined(SYASR_RUNTIME_DOTPROD))
      cpu_has_dotprod();
#else
      false;
#endif

  if (emb.dtype == TensorDtype::Q4G32) {
    const size_t ng = cols / 32;
    const uint16_t* scales_base = reinterpret_cast<const uint16_t*>(emb.data);
    const uint8_t* packed_base = emb.data + rows * ng * sizeof(uint16_t);
    Q8ActBatch x_q8;
    bool use_q8 = false;
#if defined(__aarch64__) && (defined(__ARM_FEATURE_DOTPROD) || defined(SYASR_RUNTIME_DOTPROD))
    if (use_sdot) {
      use_q8 = true;
      x_q8.prepare(x_batch, batch, cols, /*hadamard=*/false);
    }
#endif
    pool.parallel_for(static_cast<size_t>(n_chunks), [&](size_t c0, size_t c1) {
      const size_t pk_stride = cols / 2;
      for (size_t ci = c0; ci < c1; ++ci) {
        const size_t r0 = ci * stride;
        const size_t r1 = std::min(rows, r0 + stride);
        ArgmaxTop3* lt = chunk_top3.data() + ci * batch;
        size_t r = r0;
#if defined(__aarch64__) && (defined(__ARM_FEATURE_DOTPROD) || defined(SYASR_RUNTIME_DOTPROD))
        if (use_q8 && batch == 1) {
          const Q8ActView v0 = x_q8.view(0);
          for (; r + 4 <= r1; r += 4) {
            float o4[4];
            dot_q4_g32_4rows_sdot(
                scales_base + (r + 0) * ng, packed_base + (r + 0) * pk_stride,
                scales_base + (r + 1) * ng, packed_base + (r + 1) * pk_stride,
                scales_base + (r + 2) * ng, packed_base + (r + 2) * pk_stride,
                scales_base + (r + 3) * ng, packed_base + (r + 3) * pk_stride,
                &v0, cols, o4);
            for (size_t k = 0; k < 4; ++k) {
              lt[0].push(static_cast<int32_t>(r + k), o4[k]);
            }
          }
        }
#endif
        for (; r < r1; ++r) {
          const uint16_t* sc_r = scales_base + r * ng;
          const uint8_t* pk_r = packed_base + r * pk_stride;
          size_t bi = 0;
#if defined(__aarch64__) && (defined(__ARM_FEATURE_DOTPROD) || defined(SYASR_RUNTIME_DOTPROD))
          if (use_q8) {
            for (; bi + 4 <= batch; bi += 4) {
              float o4[4];
              const Q8ActView v0 = x_q8.view(bi + 0);
              const Q8ActView v1 = x_q8.view(bi + 1);
              const Q8ActView v2 = x_q8.view(bi + 2);
              const Q8ActView v3 = x_q8.view(bi + 3);
              dot_q4_g32_row_sdot_4x(sc_r, pk_r, &v0, &v1, &v2, &v3, cols, o4);
              for (size_t k = 0; k < 4; ++k) {
                lt[bi + k].push(static_cast<int32_t>(r), o4[k]);
              }
            }
          }
#endif
          for (; bi < batch; ++bi) {
            const Q8ActView v = use_q8 ? x_q8.view(bi) : Q8ActView{};
            const float sc = dot_q4_g32_row(sc_r, pk_r, x_batch + bi * cols, use_q8 ? &v : nullptr, cols);
            lt[bi].push(static_cast<int32_t>(r), sc);
          }
        }
      }
    });
    for (size_t bi = 0; bi < batch; ++bi) {
      ArgmaxTop3 merged;
      for (int ci = 0; ci < n_chunks; ++ci) {
        const ArgmaxTop3& ct = chunk_top3[static_cast<size_t>(ci) * batch + bi];
        for (int j = 0; j < 3; ++j) {
          if (ct.vals[j] > -1e29f) merged.push(ct.ids[j], ct.vals[j]);
        }
      }
      out_ids[bi] = merged.ids[0];
      if (out_top3) out_top3[bi] = merged;
    }
    return;
  }

  const float* scales = reinterpret_cast<const float*>(emb.data);
  const int8_t* q_base = reinterpret_cast<const int8_t*>(emb.data + rows * sizeof(float));

  std::vector<int8_t> x_q8(batch * cols);
  std::vector<float> x_scales(batch, 1.0f);
  for (size_t bi = 0; bi < batch; ++bi) {
    x_scales[bi] = quantize_row_i8(x_batch + bi * cols, cols, x_q8.data() + bi * cols);
  }

  pool.parallel_for(static_cast<size_t>(n_chunks), [&](size_t c0, size_t c1) {
    for (size_t ci = c0; ci < c1; ++ci) {
      const size_t r0 = ci * stride;
      const size_t r1 = std::min(rows, r0 + stride);
      ArgmaxTop3* lt = chunk_top3.data() + ci * batch;
      size_t r = r0;
#if defined(__aarch64__) && (defined(__ARM_FEATURE_DOTPROD) || defined(SYASR_RUNTIME_DOTPROD))
      if (use_sdot && batch == 1) {
        const int8_t* xb = x_q8.data();
        for (; r + 4 <= r1; r += 4) {
          int32_t o4[4];
          dot_i8_4rows_sdot(
              q_base + (r + 0) * cols, q_base + (r + 1) * cols,
              q_base + (r + 2) * cols, q_base + (r + 3) * cols,
              xb, cols, o4);
          for (size_t k = 0; k < 4; ++k) {
            const float sc = static_cast<float>(o4[k]) * scales[r + k];
            lt[0].push(static_cast<int32_t>(r + k), sc);
          }
        }
      }
#endif
      for (; r < r1; ++r) {
        const int8_t* qr = q_base + r * cols;
        const float rsc = scales[r];
        size_t bi = 0;
#if defined(__aarch64__) && (defined(__ARM_FEATURE_DOTPROD) || defined(SYASR_RUNTIME_DOTPROD))
        if (use_sdot) {
          for (; bi + 4 <= batch; bi += 4) {
            int32_t o4[4];
            dot_i8_sdot_4x(
                qr,
                x_q8.data() + (bi + 0) * cols,
                x_q8.data() + (bi + 1) * cols,
                x_q8.data() + (bi + 2) * cols,
                x_q8.data() + (bi + 3) * cols,
                cols,
                o4);
            for (size_t k = 0; k < 4; ++k) {
              const float sc = static_cast<float>(o4[k]) * rsc;
              lt[bi + k].push(static_cast<int32_t>(r), sc);
            }
          }
        }
#endif
        for (; bi < batch; ++bi) {
          int32_t isum = 0;
          const int8_t* xb = x_q8.data() + bi * cols;
#if defined(__aarch64__) && (defined(__ARM_FEATURE_DOTPROD) || defined(SYASR_RUNTIME_DOTPROD))
          if (use_sdot) {
            isum = dot_i8_sdot(qr, xb, cols);
          } else {
            for (size_t c = 0; c < cols; ++c) isum += static_cast<int32_t>(qr[c]) * static_cast<int32_t>(xb[c]);
          }
#else
          for (size_t c = 0; c < cols; ++c) isum += static_cast<int32_t>(qr[c]) * static_cast<int32_t>(xb[c]);
#endif
          const float sc = static_cast<float>(isum) * rsc;
          lt[bi].push(static_cast<int32_t>(r), sc);
        }
      }
    }
  });

  for (size_t bi = 0; bi < batch; ++bi) {
    ArgmaxTop3 merged;
    for (int ci = 0; ci < n_chunks; ++ci) {
      const ArgmaxTop3& ct = chunk_top3[static_cast<size_t>(ci) * batch + bi];
      for (int j = 0; j < 3; ++j) {
        if (ct.vals[j] > -1e29f) merged.push(ct.ids[j], ct.vals[j]);
      }
    }
    const float xs = x_scales[bi];
    for (int j = 0; j < 3; ++j) {
      if (merged.vals[j] > -1e29f) merged.vals[j] *= xs;
    }
    out_ids[bi] = merged.ids[0];
    if (out_top3) out_top3[bi] = merged;
  }
}

int32_t argmax_q8_row(const TensorView& emb, const float* x, ThreadPool& pool, ArgmaxTop3* out_top3 = nullptr) {
  int32_t id = kTokEos;
  argmax_q8_row_batch(emb, x, 1, &id, pool, out_top3);
  return id;
}

void layer_norm(const float* x, const float* w, const float* b, float* y, size_t d, float eps = 1e-5f) {
  float mean = 0.0f;
  for (size_t i = 0; i < d; ++i) mean += x[i];
  mean /= static_cast<float>(d);
  float var = 0.0f;
  for (size_t i = 0; i < d; ++i) {
    float diff = x[i] - mean;
    var += diff * diff;
  }
  const float inv = 1.0f / std::sqrt(var / static_cast<float>(d) + eps);
  for (size_t i = 0; i < d; ++i) {
    y[i] = (x[i] - mean) * inv * w[i] + b[i];
  }
}

void rms_norm(const float* x, const float* w, float* y, size_t d, float eps) {
  float ss = 0.0f;
  for (size_t i = 0; i < d; ++i) ss += x[i] * x[i];
  const float inv = 1.0f / std::sqrt(ss / static_cast<float>(d) + eps);
  for (size_t i = 0; i < d; ++i) y[i] = x[i] * inv * w[i];
}

// ---------------------------------------------------------------------------
// Exact Whisper/Qwen3 128-bin 100 Hz Log-Mel Extractor (N=400 DFT, reflect pad)
// ---------------------------------------------------------------------------

inline float hz_to_mel_slaney(float hz) {
  constexpr float f_sp = 200.0f / 3.0f;
  constexpr float min_log_hz = 1000.0f;
  constexpr float min_log_mel = min_log_hz / f_sp;
  const float logstep = std::log(6.4f) / 27.0f;
  return (hz >= min_log_hz) ? (min_log_mel + std::log(hz / min_log_hz) / logstep) : (hz / f_sp);
}

inline float mel_to_hz_slaney(float mel) {
  constexpr float f_sp = 200.0f / 3.0f;
  constexpr float min_log_hz = 1000.0f;
  constexpr float min_log_mel = min_log_hz / f_sp;
  const float logstep = std::log(6.4f) / 27.0f;
  return (mel >= min_log_mel) ? (min_log_hz * std::exp(logstep * (mel - min_log_mel))) : (mel * f_sp);
}

struct MelExtractor {
  int n_mels = 128;
  std::vector<float> hann;
  std::vector<float> dft_cos; // [kNumBins * kFftSize]
  std::vector<float> dft_sin; // [kNumBins * kFftSize]
  std::vector<float> mel_fb;  // [n_mels * kNumBins]

  explicit MelExtractor(int mels)
      : n_mels(mels),
        hann(kFftSize),
        dft_cos(kNumBins * kFftSize),
        dft_sin(kNumBins * kFftSize),
        mel_fb(static_cast<size_t>(mels) * kNumBins, 0.0f) {
    // Periodic Hann window matching torch.hann_window(400)
    for (int i = 0; i < kFftSize; ++i) {
      hann[i] = 0.5f * (1.0f - std::cos(2.0f * kPi * static_cast<float>(i) / static_cast<float>(kFftSize)));
    }
    // Precompute exact 400-point DFT basis folded with Hann window.
    for (int k = 0; k < kNumBins; ++k) {
      const float base = -2.0f * kPi * static_cast<float>(k) / static_cast<float>(kFftSize);
      for (int n = 0; n < kFftSize; ++n) {
        const float ang = base * static_cast<float>(n);
        dft_cos[static_cast<size_t>(k) * kFftSize + n] = std::cos(ang) * hann[n];
        dft_sin[static_cast<size_t>(k) * kFftSize + n] = std::sin(ang) * hann[n];
      }
    }
    // Exact Slaney-normalized triangular Mel filterbank for n_fft=400, sr=16000.
    const float mel_min = hz_to_mel_slaney(0.0f);
    const float mel_max = hz_to_mel_slaney(static_cast<float>(kSampleRate) * 0.5f);
    std::vector<float> f_pts(static_cast<size_t>(n_mels + 2));
    for (int i = 0; i < n_mels + 2; ++i) {
      float m = mel_min + (mel_max - mel_min) * static_cast<float>(i) / static_cast<float>(n_mels + 1);
      f_pts[static_cast<size_t>(i)] = mel_to_hz_slaney(m);
    }
    for (int m = 0; m < n_mels; ++m) {
      float f_l = f_pts[static_cast<size_t>(m)];
      float f_c = f_pts[static_cast<size_t>(m + 1)];
      float f_r = f_pts[static_cast<size_t>(m + 2)];
      float enorm = 2.0f / std::max(f_r - f_l, 1e-6f);
      for (int k = 0; k < kNumBins; ++k) {
        float freq = static_cast<float>(k) * (static_cast<float>(kSampleRate) / static_cast<float>(kFftSize));
        float w = 0.0f;
        if (freq >= f_l && freq <= f_c) {
          w = (freq - f_l) / std::max(f_c - f_l, 1e-6f);
        } else if (freq > f_c && freq <= f_r) {
          w = (f_r - freq) / std::max(f_r - f_c, 1e-6f);
        }
        mel_fb[static_cast<size_t>(m) * kNumBins + k] = w * enorm;
      }
    }
  }

  // Extract full Whisper-compatible [n_mels, T] log-Mel from a PCM utterance (exact center reflect pad).
  void extract_utterance(
      const std::vector<float>& pcm,
      MmapBuf<float>& out_mel_ft,
      size_t& out_frames,
      ThreadPool& pool,
      float* out_max_log = nullptr,
      size_t max_samples = 0) const {
    const size_t n = (max_samples > 0 && max_samples < pcm.size()) ? max_samples : pcm.size();
    if (n == 0) {
      out_mel_ft.release();
      out_frames = 0;
      if (out_max_log) *out_max_log = -1e30f;
      return;
    }
    constexpr int kPad = kFftSize / 2; // 200
    MmapBuf<float> padded;
    padded.assign_zero(n + 2 * kPad);
    for (int i = 0; i < kPad; ++i) {
      size_t src = std::min(n - 1, static_cast<size_t>(kPad - i));
      padded[static_cast<size_t>(i)] = pcm[src];
      size_t src_r = (n > static_cast<size_t>(i + 2)) ? (n - 2 - static_cast<size_t>(i)) : 0;
      padded[kPad + n + static_cast<size_t>(i)] = pcm[src_r];
    }
    std::memcpy(padded.data() + kPad, pcm.data(), n * sizeof(float));

    const size_t raw_frames = (padded.size() - kFftSize) / kHopLength + 1;
    out_frames = raw_frames > 1 ? (raw_frames - 1) : raw_frames;
    out_mel_ft.assign_zero(static_cast<size_t>(n_mels) * out_frames);

    std::vector<float> frame_max(out_frames, -1e30f);
    pool.parallel_for(out_frames, [&](size_t t0, size_t t1) {
      float mag2[kNumBins];
      for (size_t t = t0; t < t1; ++t) {
        const float* frame = padded.data() + t * kHopLength;
        for (int k = 0; k < kNumBins; ++k) {
          const float re = dot_f32(dft_cos.data() + static_cast<size_t>(k) * kFftSize, frame, kFftSize);
          const float im = dot_f32(dft_sin.data() + static_cast<size_t>(k) * kFftSize, frame, kFftSize);
          mag2[k] = re * re + im * im;
        }
        float local_max = -1e30f;
        for (int m = 0; m < n_mels; ++m) {
          const float e = std::max(1e-10f, dot_f32(mel_fb.data() + static_cast<size_t>(m) * kNumBins, mag2, kNumBins));
          const float lv = std::log10(e);
          out_mel_ft[static_cast<size_t>(m) * out_frames + t] = lv;
          if (lv > local_max) local_max = lv;
        }
        frame_max[t] = local_max;
      }
    });
    float max_log = -1e30f;
    for (float fm : frame_max) {
      if (fm > max_log) max_log = fm;
    }
    if (out_max_log) *out_max_log = max_log;
    const float floor_log = max_log - 8.0f;
    const size_t total = out_mel_ft.size();
    float* mel_ptr = out_mel_ft.data();
    for (size_t i = 0; i < total; ++i) {
      mel_ptr[i] = (std::max(mel_ptr[i], floor_log) + 4.0f) * 0.25f;
    }
  }
};

// ---------------------------------------------------------------------------
// Pre-resolved Model Weight Pointers (Zero hash-map lookups during inference)
// ---------------------------------------------------------------------------

struct EncLayerWeights {
  TensorView ln1_w, ln1_b;
  TensorView q_w, q_b, k_w, k_b, v_w, v_b, o_w, o_b;
  TensorView ln2_w, ln2_b;
  TensorView fc1_w, fc1_b, fc2_w, fc2_b;
};

struct DecLayerWeights {
  TensorView in_norm_w;
  TensorView q_w, k_w, v_w, o_w;
  TensorView q_norm_w, k_norm_w;
  TensorView post_norm_w;
  TensorView gate_w, up_w, down_w;
};

struct ModelWeights {
  TensorView conv1_w, conv1_b, conv2_w, conv2_b, conv3_w, conv3_b;
  TensorView subsampler_out_w;
  std::vector<EncLayerWeights> enc_layers;
  TensorView enc_ln_post_w, enc_ln_post_b;
  TensorView proj1_w, proj1_b, proj2_w, proj2_b;
  TensorView ctc_norm_w, ctc_proj_w; // Optional tied Aux-CTC
  TensorView embed_tokens;
  std::vector<DecLayerWeights> dec_layers;
  TensorView final_norm_w;
  bool has_ctc = false;
  bool complete = false;
};

// Pre-quantized INT8 Conv2D filter bank (computed ONCE per encoder call, not per 100-frame chunk!).
struct Conv2dQ8Weight {
  MmapBuf<int8_t> w_q8;
  std::vector<float> w_sc;
  size_t c_out = 0;
  size_t k_elems = 0;

  bool ready() const { return !w_q8.empty(); }
  void release() {
    w_q8.release();
    w_sc.clear();
    w_sc.shrink_to_fit();
    c_out = 0;
    k_elems = 0;
  }

  void prepare(const TensorView& weight, size_t c_in, ThreadPool& pool) {
    c_out = weight.shape[0];
    k_elems = c_in * 9;
    w_q8.resize(c_out * k_elems);
    w_sc.assign(c_out, 1.0f);
    const uint16_t* wf16 = weight.dtype == TensorDtype::F16 ? weight.f16() : nullptr;
    const float* wf32 = weight.dtype == TensorDtype::F32 ? weight.f32() : nullptr;
    pool.parallel_for(c_out, [&](size_t oc0, size_t oc1) {
      std::vector<float> wf_tmp(k_elems);
      for (size_t oc = oc0; oc < oc1; ++oc) {
        const float* wrow = wf32 ? (wf32 + oc * k_elems) : wf_tmp.data();
        if (wf16) {
          const uint16_t* src = wf16 + oc * k_elems;
          size_t k = 0;
#if defined(__aarch64__) && defined(__ARM_FP16_FORMAT_IEEE)
          for (; k + 4 <= k_elems; k += 4) {
            vst1q_f32(wf_tmp.data() + k, vcvt_f32_f16(vld1_f16(reinterpret_cast<const __fp16*>(src + k))));
          }
#endif
          for (; k < k_elems; ++k) wf_tmp[k] = fp16_to_fp32(src[k]);
        }
        w_sc[oc] = quantize_row_i8(wrow, k_elems, w_q8.data() + oc * k_elems);
      }
    });
  }
};

// 2D Convolution: input [C_in, H_in, W_in], weight [C_out, C_in, 3, 3] FP16/F32, stride=2, pad=1, GELU.
// Uses L2-resident 32-pixel im2col tiling + MmapBuf output + optional pre-quantized INT8 filter cache.
void conv2d_3x3_s2_p1_gelu(
    const float* in,
    size_t c_in,
    size_t h_in,
    size_t w_in,
    const TensorView& weight,
    const TensorView& bias,
    MmapBuf<float>& out,
    size_t& h_out,
    size_t& w_out,
    ThreadPool& pool,
    const Conv2dQ8Weight* pre_q8 = nullptr) {
  const size_t c_out = weight.shape[0];
  h_out = (h_in + 1) / 2;
  w_out = (w_in + 1) / 2;
  const size_t n_pix = h_out * w_out;
  out.assign_zero(c_out * n_pix);

  const uint16_t* wf16 = weight.dtype == TensorDtype::F16 ? weight.f16() : nullptr;
  const float* wf32 = weight.dtype == TensorDtype::F32 ? weight.f32() : nullptr;
  const float* bf = bias.f32();
  const size_t k_elems = c_in * 9;

  // Tile pixels in strips of 32 (~0.55 MB im2col -> stays L2-resident & minimal iOS Jetsam footprint!).
  constexpr size_t kPixTile = 32;
  MmapBuf<float> im2col;
  im2col.resize(std::min(n_pix, kPixTile) * k_elems);
  (void)pre_q8;

#if defined(__aarch64__) && (defined(__ARM_FEATURE_DOTPROD) || defined(SYASR_RUNTIME_DOTPROD))
  if (c_in >= 64 && cpu_has_dotprod()) {
    Conv2dQ8Weight local_q8;
    const Conv2dQ8Weight* q8w = pre_q8;
    if (!q8w || !q8w->ready()) {
      local_q8.prepare(weight, c_in, pool);
      q8w = &local_q8;
    }

    MmapBuf<int8_t> im_q8;
    im_q8.resize(std::min(n_pix, kPixTile) * k_elems);
    std::vector<float> im_sc(std::min(n_pix, kPixTile), 1.0f);

    for (size_t tile_p0 = 0; tile_p0 < n_pix; tile_p0 += kPixTile) {
      const size_t tile_n = std::min(kPixTile, n_pix - tile_p0);
      pool.parallel_for(tile_n, [&](size_t lp0, size_t lp1) {
        for (size_t lp = lp0; lp < lp1; ++lp) {
          const size_t p = tile_p0 + lp;
          const size_t oh = p / w_out;
          const size_t ow = p % w_out;
          const int ih0 = static_cast<int>(oh * 2) - 1;
          const int iw0 = static_cast<int>(ow * 2) - 1;
          float* dst = im2col.data() + lp * k_elems;
          for (size_t ic = 0; ic < c_in; ++ic) {
            const float* in_c = in + ic * h_in * w_in;
            for (int kh = 0; kh < 3; ++kh) {
              const int ih = ih0 + kh;
              const bool h_ok = (ih >= 0 && ih < static_cast<int>(h_in));
              const float* row = h_ok ? (in_c + static_cast<size_t>(ih) * w_in) : nullptr;
              for (int kw = 0; kw < 3; ++kw) {
                const int iw = iw0 + kw;
                *dst++ = (h_ok && iw >= 0 && iw < static_cast<int>(w_in)) ? row[iw] : 0.0f;
              }
            }
          }
          im_sc[lp] = quantize_row_i8(im2col.data() + lp * k_elems, k_elems, im_q8.data() + lp * k_elems);
        }
      });

      pool.parallel_for(c_out, [&](size_t oc0, size_t oc1) {
        for (size_t oc = oc0; oc < oc1; ++oc) {
          const int8_t* wq = q8w->w_q8.data() + oc * k_elems;
          const float w_sc = q8w->w_sc[oc];
          const float b_oc = bf[oc];
          float* dst_oc = out.data() + oc * n_pix + tile_p0;
          size_t lp = 0;
          for (; lp + 4 <= tile_n; lp += 4) {
            int32_t o4[4];
            dot_i8_sdot_4x(
                wq,
                im_q8.data() + (lp + 0) * k_elems,
                im_q8.data() + (lp + 1) * k_elems,
                im_q8.data() + (lp + 2) * k_elems,
                im_q8.data() + (lp + 3) * k_elems,
                k_elems,
                o4);
            dst_oc[lp + 0] = gelu_exact(static_cast<float>(o4[0]) * (w_sc * im_sc[lp + 0]) + b_oc);
            dst_oc[lp + 1] = gelu_exact(static_cast<float>(o4[1]) * (w_sc * im_sc[lp + 1]) + b_oc);
            dst_oc[lp + 2] = gelu_exact(static_cast<float>(o4[2]) * (w_sc * im_sc[lp + 2]) + b_oc);
            dst_oc[lp + 3] = gelu_exact(static_cast<float>(o4[3]) * (w_sc * im_sc[lp + 3]) + b_oc);
          }
          for (; lp < tile_n; ++lp) {
            const int32_t isum = dot_i8_sdot(wq, im_q8.data() + lp * k_elems, k_elems);
            dst_oc[lp] = gelu_exact(static_cast<float>(isum) * (w_sc * im_sc[lp]) + b_oc);
          }
        }
      });
    }
    return;
  }
#endif

  // Exact FP32/FP16 tiled fallback (also used for conv1 where k_elems=9).
  for (size_t tile_p0 = 0; tile_p0 < n_pix; tile_p0 += kPixTile) {
    const size_t tile_n = std::min(kPixTile, n_pix - tile_p0);
    pool.parallel_for(tile_n, [&](size_t lp0, size_t lp1) {
      for (size_t lp = lp0; lp < lp1; ++lp) {
        const size_t p = tile_p0 + lp;
        const size_t oh = p / w_out;
        const size_t ow = p % w_out;
        const int ih0 = static_cast<int>(oh * 2) - 1;
        const int iw0 = static_cast<int>(ow * 2) - 1;
        float* dst = im2col.data() + lp * k_elems;
        for (size_t ic = 0; ic < c_in; ++ic) {
          const float* in_c = in + ic * h_in * w_in;
          for (int kh = 0; kh < 3; ++kh) {
            const int ih = ih0 + kh;
            const bool h_ok = (ih >= 0 && ih < static_cast<int>(h_in));
            const float* row = h_ok ? (in_c + static_cast<size_t>(ih) * w_in) : nullptr;
            for (int kw = 0; kw < 3; ++kw) {
              const int iw = iw0 + kw;
              *dst++ = (h_ok && iw >= 0 && iw < static_cast<int>(w_in)) ? row[iw] : 0.0f;
            }
          }
        }
      }
    });
    pool.parallel_for(c_out, [&](size_t oc0, size_t oc1) {
      std::vector<float> wf_tmp(k_elems);
      for (size_t oc = oc0; oc < oc1; ++oc) {
        const float* wrow = wf32 ? (wf32 + oc * k_elems) : wf_tmp.data();
        if (wf16) {
          const uint16_t* src = wf16 + oc * k_elems;
          for (size_t k = 0; k < k_elems; ++k) wf_tmp[k] = fp16_to_fp32(src[k]);
        }
        const float b_oc = bf[oc];
        float* dst_oc = out.data() + oc * n_pix + tile_p0;
        for (size_t lp = 0; lp < tile_n; ++lp) {
          dst_oc[lp] = gelu_exact(b_oc + dot_f32(wrow, im2col.data() + lp * k_elems, k_elems));
        }
      }
    });
  }
}

} // namespace

// ---------------------------------------------------------------------------
// Public C Struct Definitions
// ---------------------------------------------------------------------------

struct syasr_model {
  int fd = -1;
  void* mapped = MAP_FAILED;
  size_t file_size = 0;
  SyasrRawHeader hdr{};
  std::unique_ptr<MelExtractor> mel;
  ByteLevelBpeTokenizer tokenizer;
  std::unordered_map<std::string, TensorView> tensors;
  ModelWeights weights;
  std::vector<float> enc_pos_emb; // [2048 * enc_dim]
  std::vector<float> rope_cos;    // [max_seq * dec_head_dim/2]
  std::vector<float> rope_sin;    // [max_seq * dec_head_dim/2]
  static constexpr size_t kMaxSeq = 1024;

  ~syasr_model() {
    if (mapped != MAP_FAILED && mapped != nullptr) {
      munmap(mapped, file_size);
    }
    if (fd >= 0) {
      close(fd);
    }
  }
};

struct HotwordTrieNode {
  std::vector<std::pair<int32_t, int32_t>> children;
  bool is_terminal = false;
  uint8_t depth = 0;
};

struct syasr_session {
  const syasr_model* model = nullptr;
  const syasr_postproc* postproc = nullptr;
  std::unique_ptr<ThreadPool> pool;
  syasr_mode_t mode = SYASR_MODE_SMOOTH;
  bool low_memory = false;
  std::string context;

  // Accumulated PCM samples (16 kHz normalized float32) for the current utterance
  std::vector<float> pcm_utterance;
  size_t samples_since_draft = 0;

  // Incremental 100-frame Conv2D chunk cache (avoids recomputing completed 1.0s chunks across stream_feed -> finish!)
  MmapBuf<float> cached_conv_flat;
  size_t cached_conv_chunks = 0;
  float cached_mel_max_log = -1e30f;

  // Streaming VAD & cheap DSP front-end state (sample-accurate so chunk size doesn't skew detection!)
  bool speech_active = false;
  bool had_speech = false;
  bool noise_floor_init = false;
  size_t silence_samples = 0;
  size_t speech_samples = 0;
  float noise_floor = 0.0020f;
  // 80 Hz 2nd-order Butterworth high-pass filter (Direct Form II Transposed) + speech-gated AGC
  float hp_z1 = 0.0f;
  float hp_z2 = 0.0f;
  float agc_gain = 1.0f;

  // Unified anonymous-mmap Decoder KV-Cache (immediately returned to XNU/Linux via munmap on trim_memory!).
  // FP16 mode (default): kv_f16 [2 * dec_layers * kv_capacity * n_kv_heads * head_dim].
  // Q8_G32 mode (low_memory=true): kv_q8 [2 * dec_layers * kv_capacity * n_kv_heads * head_dim]
  //   + kv_sc [2 * dec_layers * kv_capacity * n_kv_heads * (head_dim / 32)] (~47% smaller KV RAM!).
  bool kv_is_q8 = false;
  MmapBuf<uint16_t> kv_f16;
  MmapBuf<int8_t> kv_q8;
  MmapBuf<uint16_t> kv_sc;
  size_t kv_capacity = 0;
  size_t kv_len = 0;
  size_t audio_end_kv_pos = 0;
  bool has_prefilled_audio = false;

  // Cached decoded transcripts, speculative prefix IDs & freshness watermark
  std::string last_smooth;
  std::string last_verbatim;
  std::vector<int32_t> last_ctc_draft;
  std::vector<int32_t> last_preview_ids;
  std::vector<syasr_token_conf_t> last_token_confs;
  std::vector<syasr_nbest_hyp_t> last_nbest;

  // Compact acoustic-gated hotword / user-lexicon prefix Trie for shallow fusion.
  std::vector<HotwordTrieNode> hotword_trie;
  std::unordered_map<int32_t, int32_t> hotword_root_edges;
  std::string hotword_csv_cached;
  size_t last_decoded_speech_samples = 0;
  size_t last_decoded_pcm_samples = 0;
  bool last_decoded_from_pause = false;
  size_t speech_audio_samples = 0;
  size_t last_speech_sample_pos = 0;
  std::string last_decoded_context;
};

namespace {

bool parse_tensor_index(syasr_model& m, char* err_buf, size_t err_cap) {
  const auto* base = static_cast<const uint8_t*>(m.mapped);
  std::string_view sv(reinterpret_cast<const char*>(base + m.hdr.index_off), static_cast<size_t>(m.hdr.index_len));
  JsonVal root;
  JsonParser parser(sv);
  if (!parser.parse(root) || root.kind != JsonVal::Obj) {
    set_err(err_buf, err_cap, "failed to parse .syasr tensor index JSON");
    return false;
  }
  for (const auto& kv : root.obj) {
    const JsonVal& v = kv.second;
    const JsonVal* off = v.get("offset");
    const JsonVal* nb = v.get("nbytes");
    const JsonVal* dt = v.get("dtype");
    const JsonVal* sh = v.get("shape");
    if (!off || !nb || !dt || !sh || sh->kind != JsonVal::Arr) continue;
    uint64_t uoff = static_cast<uint64_t>(off->num);
    uint64_t unb = static_cast<uint64_t>(nb->num);
    if (uoff > m.file_size || unb > m.file_size - uoff) {
      set_err(err_buf, err_cap, "tensor offset out of .syasr file bounds");
      return false;
    }
    TensorView tv;
    tv.data = base + uoff;
    tv.nbytes = static_cast<size_t>(unb);
    if (dt->str == "q4_g32") tv.dtype = TensorDtype::Q4G32;
    else if (dt->str == "q3_g32") tv.dtype = TensorDtype::Q3G32;
    else if (dt->str == "q8_row") tv.dtype = TensorDtype::Q8Row;
    else if (dt->str == "f16") tv.dtype = TensorDtype::F16;
    else if (dt->str == "f32") tv.dtype = TensorDtype::F32;
    for (const auto& dim : sh->arr) tv.shape.push_back(static_cast<size_t>(dim.num));
    m.tensors.emplace(kv.first, std::move(tv));
  }

  auto lookup = [&](const std::string& name) -> TensorView {
    auto it = m.tensors.find(name);
    return it == m.tensors.end() ? TensorView{} : it->second;
  };

  auto& w = m.weights;
  w.conv1_w = lookup("encoder.subsampler.conv1.weight");
  w.conv1_b = lookup("encoder.subsampler.conv1.bias");
  w.conv2_w = lookup("encoder.subsampler.conv2.weight");
  w.conv2_b = lookup("encoder.subsampler.conv2.bias");
  w.conv3_w = lookup("encoder.subsampler.conv3.weight");
  w.conv3_b = lookup("encoder.subsampler.conv3.bias");
  w.subsampler_out_w = lookup("encoder.subsampler.out_proj.weight");
  w.enc_ln_post_w = lookup("encoder.ln_post.weight");
  w.enc_ln_post_b = lookup("encoder.ln_post.bias");
  w.proj1_w = lookup("encoder.proj1.weight");
  w.proj1_b = lookup("encoder.proj1.bias");
  w.proj2_w = lookup("encoder.proj2.weight");
  w.proj2_b = lookup("encoder.proj2.bias");
  w.ctc_norm_w = lookup("encoder.ctc_norm.weight");
  w.ctc_proj_w = lookup("encoder.ctc_proj.weight");
  w.has_ctc = w.ctc_norm_w.valid() && w.ctc_proj_w.valid();
  w.embed_tokens = lookup("embed_tokens.weight");
  w.final_norm_w = lookup("norm.weight");

  w.enc_layers.resize(m.hdr.enc_layers);
  for (uint32_t i = 0; i < m.hdr.enc_layers; ++i) {
    std::string p = "encoder.layers." + std::to_string(i) + ".";
    auto& L = w.enc_layers[i];
    L.ln1_w = lookup(p + "ln1.weight");
    L.ln1_b = lookup(p + "ln1.bias");
    L.q_w = lookup(p + "q_proj.weight");
    L.q_b = lookup(p + "q_proj.bias");
    L.k_w = lookup(p + "k_proj.weight");
    L.k_b = lookup(p + "k_proj.bias");
    L.v_w = lookup(p + "v_proj.weight");
    L.v_b = lookup(p + "v_proj.bias");
    L.o_w = lookup(p + "o_proj.weight");
    L.o_b = lookup(p + "o_proj.bias");
    L.ln2_w = lookup(p + "ln2.weight");
    L.ln2_b = lookup(p + "ln2.bias");
    L.fc1_w = lookup(p + "fc1.weight");
    L.fc1_b = lookup(p + "fc1.bias");
    L.fc2_w = lookup(p + "fc2.weight");
    L.fc2_b = lookup(p + "fc2.bias");
  }

  w.dec_layers.resize(m.hdr.dec_layers);
  for (uint32_t i = 0; i < m.hdr.dec_layers; ++i) {
    std::string p = "layers." + std::to_string(i) + ".";
    auto& L = w.dec_layers[i];
    L.in_norm_w = lookup(p + "input_layernorm.weight");
    L.q_w = lookup(p + "q_proj.weight");
    L.k_w = lookup(p + "k_proj.weight");
    L.v_w = lookup(p + "v_proj.weight");
    L.o_w = lookup(p + "o_proj.weight");
    L.q_norm_w = lookup(p + "q_norm.weight");
    L.k_norm_w = lookup(p + "k_norm.weight");
    L.post_norm_w = lookup(p + "post_attention_layernorm.weight");
    L.gate_w = lookup(p + "gate_proj.weight");
    L.up_w = lookup(p + "up_proj.weight");
    L.down_w = lookup(p + "down_proj.weight");
  }

  w.complete = w.conv1_w.valid() && w.conv2_w.valid() && w.conv3_w.valid() &&
               w.subsampler_out_w.valid() && w.proj1_w.valid() && w.proj2_w.valid() &&
               w.embed_tokens.valid() && w.final_norm_w.valid();
  m.tensors.clear(); // All tensor pointers are now resolved in m.weights; free hash map RAM!
  return w.complete;
}

size_t post_cnn_length(size_t n_frames) {
  if (n_frames == 0) return 0;
  size_t x = (n_frames - 1) / 2 + 1;
  x = (x - 1) / 2 + 1;
  return (x - 1) / 2 + 1;
}

void init_pos_and_rope(syasr_model& m) {
  // Exact Qwen3-ASR / Whisper SinusoidsPositionEmbedding: split-half [sin, cos].
  // Only positions 0..12 (100-frame chunk) are ever indexed, saving ~8.3 MB of dirty RAM!
  const size_t ed = m.hdr.enc_dim;
  const size_t half = ed / 2;
  const float log_inc = std::log(10000.0f) / std::max(1.0f, static_cast<float>(half - 1));
  constexpr size_t kEncPosSlots = 16;
  m.enc_pos_emb.assign(kEncPosSlots * ed, 0.0f);
  for (size_t i = 0; i < half; ++i) {
    const float inv = std::exp(-log_inc * static_cast<float>(i));
    for (size_t pos = 0; pos < kEncPosSlots; ++pos) {
      const float ang = static_cast<float>(pos) * inv;
      m.enc_pos_emb[pos * ed + i] = std::sin(ang);
      m.enc_pos_emb[pos * ed + half + i] = std::cos(ang);
    }
  }
  const size_t hd = m.hdr.dec_head_dim;
  const size_t hd2 = hd / 2;
  m.rope_cos.assign(syasr_model::kMaxSeq * hd2, 0.0f);
  m.rope_sin.assign(syasr_model::kMaxSeq * hd2, 0.0f);
  for (size_t i = 0; i < hd2; ++i) {
    const float inv_freq = 1.0f / std::pow(m.hdr.rope_theta, static_cast<float>(2 * i) / static_cast<float>(hd));
    for (size_t pos = 0; pos < syasr_model::kMaxSeq; ++pos) {
      const float ang = static_cast<float>(pos) * inv_freq;
      m.rope_cos[pos * hd2 + i] = std::cos(ang);
      m.rope_sin[pos * hd2 + i] = std::sin(ang);
    }
  }
}

// Run 100-frame chunked 3x Conv2D + AuT Encoder (block-causal or native 104-token 8s bidirectional) -> audio_embeds.
void run_audio_encoder(
    const syasr_model& m,
    const MmapBuf<float>& mel_ft,
    size_t t_frames,
    ThreadPool& pool,
    MmapBuf<float>& out_audio_embeds,
    size_t& out_ta,
    std::vector<int32_t>* out_ctc_tokens,
    bool bidirectional_104 = false,
    syasr_session* cache_sess = nullptr,
    float mel_max_log = -1e30f,
    float cache_max_log_tol = 1e-5f) {
  const auto& w = m.weights;
  const bool hadamard_q4 = (m.hdr.flags & kFlagHadamardG32) != 0;
  const size_t n_mels = m.hdr.n_mels;
  const size_t ed = m.hdr.enc_dim;
  const size_t e_heads = m.hdr.enc_heads;
  const size_t e_hd = ed / e_heads;
  const size_t e_ff = m.hdr.enc_ffn_dim;
  const size_t dd = m.hdr.dec_dim;
  if (t_frames == 0) {
    out_audio_embeds.release();
    out_ta = 0;
    return;
  }

  constexpr size_t kChunkFrames = 100;
  constexpr size_t kChunkTokens = 13; // post_cnn_length(100) == 13
  const size_t num_chunks = (t_frames + kChunkFrames - 1) / kChunkFrames;
  const size_t rem_frames = t_frames - (num_chunks - 1) * kChunkFrames;
  const size_t valid_tot = (num_chunks - 1) * kChunkTokens + post_cnn_length(rem_frames);
  const size_t t_a = std::min(valid_tot, size_t{2048});
  out_ta = t_a;

  const size_t c_out = w.conv3_w.shape[0];
  const size_t h_out_expected = (((n_mels - 1) / 2 + 1 - 1) / 2 + 1 - 1) / 2 + 1;
  const size_t flat_dim = c_out * h_out_expected;
  const bool prof = std::getenv("SYASR_PROFILE") != nullptr;
  auto now_ms = []() {
    return std::chrono::duration<double, std::milli>(
               std::chrono::steady_clock::now().time_since_epoch())
        .count();
  };
  const double t_enc0 = prof ? now_ms() : 0.0;

  // Reuse previously computed completed 100-frame Conv2D chunks when Mel normalization matches.
  // Move cached_conv_flat into flat_all (instead of holding two 4 MB buffers simultaneously!).
  const bool low_mem = (cache_sess != nullptr && cache_sess->low_memory);
  MmapBuf<float> flat_all;
  size_t start_chunk = 0;
  size_t out_tok_cursor = 0;
  if (cache_sess && cache_sess->cached_conv_chunks > 0 &&
      std::fabs(mel_max_log - cache_sess->cached_mel_max_log) <= cache_max_log_tol) {
    const size_t full_chunks_now = t_frames / kChunkFrames;
    start_chunk = std::min(cache_sess->cached_conv_chunks, full_chunks_now);
    const size_t reuse_toks = std::min(start_chunk * kChunkTokens, t_a);
    if (reuse_toks > 0 && cache_sess->cached_conv_flat.size() >= reuse_toks * flat_dim) {
      flat_all = std::move(cache_sess->cached_conv_flat);
      flat_all.resize(t_a * flat_dim);
      if (t_a > reuse_toks) {
        std::memset(flat_all.data() + reuse_toks * flat_dim, 0, (t_a - reuse_toks) * flat_dim * sizeof(float));
      }
      out_tok_cursor = reuse_toks;
    } else {
      start_chunk = 0;
      cache_sess->cached_conv_flat.release();
      cache_sess->cached_conv_chunks = 0;
    }
  } else if (cache_sess) {
    cache_sess->cached_conv_flat.release();
    cache_sess->cached_conv_chunks = 0;
  }
  if (flat_all.empty()) {
    flat_all.assign_zero(t_a * flat_dim);
  }

  if (start_chunk < num_chunks && out_tok_cursor < t_a) {
    std::vector<float> mel_chunk(n_mels * kChunkFrames, 0.0f);
    MmapBuf<float> c1, c2, c3;
    const size_t rem_chunks = num_chunks - start_chunk;
    // Pre-quantize conv2 & conv3 INT8 filter banks ONCE when >=2 chunks need computing AND not in low_memory mode.
    // In low_memory (iOS Jetsam) or 1-chunk streaming mode, quantize & free each layer sequentially to save ~8 MB peak!
    Conv2dQ8Weight w2_q8, w3_q8;
#if defined(__aarch64__) && (defined(__ARM_FEATURE_DOTPROD) || defined(SYASR_RUNTIME_DOTPROD))
    if (cpu_has_dotprod() && rem_chunks >= 2 && !low_mem) {
      if (w.conv1_w.shape[0] >= 64) w2_q8.prepare(w.conv2_w, w.conv1_w.shape[0], pool);
      if (w.conv2_w.shape[0] >= 64) w3_q8.prepare(w.conv3_w, w.conv2_w.shape[0], pool);
    }
#endif
    for (size_t ci = start_chunk; ci < num_chunks && out_tok_cursor < t_a; ++ci) {
      const size_t f_start = ci * kChunkFrames;
      const size_t f_valid = std::min(kChunkFrames, t_frames - f_start);
      // Trim trailing pure-zero frames on partial tail chunks while keeping exact Conv2D receptive field!
      // 3x stride-2 pad-1 convs need at most +8 frames of right zero-padding past f_valid for bit-exact output.
      const size_t w_eff = (f_valid >= kChunkFrames) ? kChunkFrames : std::min(kChunkFrames, ((f_valid + 15) / 8) * 8);
      std::fill(mel_chunk.begin(), mel_chunk.begin() + n_mels * w_eff, 0.0f);
      for (size_t mb = 0; mb < n_mels; ++mb) {
        std::memcpy(
            mel_chunk.data() + mb * w_eff,
            mel_ft.data() + mb * t_frames + f_start,
            f_valid * sizeof(float));
      }
      size_t h1, w1, h2, w2, h3, w3;
      conv2d_3x3_s2_p1_gelu(mel_chunk.data(), 1, n_mels, w_eff, w.conv1_w, w.conv1_b, c1, h1, w1, pool);
      conv2d_3x3_s2_p1_gelu(
          c1.data(), w.conv1_w.shape[0], h1, w1, w.conv2_w, w.conv2_b, c2, h2, w2, pool,
          w2_q8.ready() ? &w2_q8 : nullptr);
      if (low_mem || rem_chunks == 1) c1.release(); // Free 6.1 MB before conv3 allocates its INT8 filter bank!
      conv2d_3x3_s2_p1_gelu(
          c2.data(), w.conv2_w.shape[0], h2, w2, w.conv3_w, w.conv3_b, c3, h3, w3, pool,
          w3_q8.ready() ? &w3_q8 : nullptr);
      if (low_mem || rem_chunks == 1) c2.release();

      const size_t keep_toks = std::min(post_cnn_length(f_valid), std::min(w3, t_a - out_tok_cursor));
      for (size_t t = 0; t < keep_toks; ++t) {
        float* dst = flat_all.data() + (out_tok_cursor + t) * flat_dim;
        for (size_t c = 0; c < c_out; ++c) {
          for (size_t f = 0; f < h3; ++f) {
            dst[c * h3 + f] = c3[(c * h3 + f) * w3 + t];
          }
        }
      }
      out_tok_cursor += keep_toks;
    }
    w2_q8.release();
    w3_q8.release();
    c1.release();
    c2.release();
    c3.release();
  }

  // Update incremental Conv2D cache during streaming previews too (even when bidirectional_104=true!)
  // so subsequent streaming previews & finish() skip all already-computed 1.0s Conv2D chunks!
  if (cache_sess && (cache_max_log_tol > 1e-4f || !bidirectional_104)) {
    const size_t full_chunks_now = t_frames / kChunkFrames;
    const size_t full_toks = std::min(full_chunks_now * kChunkTokens, t_a);
    if (full_chunks_now > 0 && full_toks > 0) {
      cache_sess->cached_conv_flat.resize(full_toks * flat_dim);
      std::memcpy(cache_sess->cached_conv_flat.data(), flat_all.data(), full_toks * flat_dim * sizeof(float));
      cache_sess->cached_conv_chunks = full_chunks_now;
      cache_sess->cached_mel_max_log = mel_max_log;
    }
  }
  const double t_conv1 = prof ? now_ms() : 0.0;

  MmapBuf<float> x;
  x.assign_zero(t_a * ed);
  linear_batch(w.subsampler_out_w, nullptr, flat_all.data(), x.data(), t_a, pool, hadamard_q4);
  flat_all.release();
  for (size_t t = 0; t < t_a; ++t) {
    const float* pe = m.enc_pos_emb.data() + (t % kChunkTokens) * ed;
    for (size_t d = 0; d < ed; ++d) x[t * ed + d] += pe[d];
  }

  // Block-Causal AuT Transformer layers (batched across all t_a frames -> 1 weight read/layer!).
  const size_t chunk_sz = std::max<size_t>(1, m.hdr.chunk_tokens);
  const size_t lookahead = m.hdr.lookahead_tokens;
  const size_t left_win = m.hdr.left_window_tokens;
  const float attn_scale = 1.0f / std::sqrt(static_cast<float>(e_hd));

  MmapBuf<float> norm_buf(t_a * ed);
  MmapBuf<float> q_all(t_a * ed);
  MmapBuf<float> k_all(t_a * ed);
  MmapBuf<float> v_all(t_a * ed);
  MmapBuf<float> ctx_all(t_a * ed);
  MmapBuf<float> proj_all(t_a * ed);
  MmapBuf<float> ff_all(t_a * e_ff);

  for (size_t li = 0; li < m.hdr.enc_layers; ++li) {
    const auto& L = w.enc_layers[li];
    for (size_t t = 0; t < t_a; ++t) {
      layer_norm(x.data() + t * ed, L.ln1_w.f32(), L.ln1_b.f32(), norm_buf.data() + t * ed, ed);
    }
    linear_batch(L.q_w, &L.q_b, norm_buf.data(), q_all.data(), t_a, pool, hadamard_q4);
    linear_batch(L.k_w, &L.k_b, norm_buf.data(), k_all.data(), t_a, pool, hadamard_q4);
    linear_batch(L.v_w, &L.v_b, norm_buf.data(), v_all.data(), t_a, pool, hadamard_q4);

    // Dual-mode multi-head attention parallel over query positions:
    //   - bidirectional_104=true  (finish() on v4 FLAG_DUAL_WINDOW): exact Qwen3-ASR 104-token (8.0s) window
    //   - bidirectional_104=false (stream_feed() or v3 models): block-causal streaming window
    pool.parallel_for(t_a, [&](size_t t0, size_t t1) {
      std::vector<float> scores(t_a);
      for (size_t t = t0; t < t1; ++t) {
        size_t left = 0;
        size_t right = t_a;
        if (bidirectional_104) {
          const size_t wid = t / 104;
          left = wid * 104;
          right = std::min(t_a, (wid + 1) * 104);
        } else {
          const size_t cid = t / chunk_sz;
          left = (cid * chunk_sz > left_win) ? (cid * chunk_sz - left_win) : 0;
          right = std::min(t_a, (cid + 1) * chunk_sz + lookahead);
        }
        for (size_t h = 0; h < e_heads; ++h) {
          const float* qh = q_all.data() + t * ed + h * e_hd;
          float max_s = -1e30f;
          for (size_t j = left; j < right; ++j) {
            const float* kh = k_all.data() + j * ed + h * e_hd;
            float s = dot_f32(qh, kh, e_hd) * attn_scale;
            scores[j] = s;
            if (s > max_s) max_s = s;
          }
          float sum_e = 0.0f;
          for (size_t j = left; j < right; ++j) {
            scores[j] = std::exp(scores[j] - max_s);
            sum_e += scores[j];
          }
          const float inv_e = 1.0f / std::max(sum_e, 1e-12f);
          float* out_h = ctx_all.data() + t * ed + h * e_hd;
          std::memset(out_h, 0, e_hd * sizeof(float));
          for (size_t j = left; j < right; ++j) {
            const float p = scores[j] * inv_e;
            const float* vh = v_all.data() + j * ed + h * e_hd;
            for (size_t d = 0; d < e_hd; ++d) out_h[d] += p * vh[d];
          }
        }
      }
    });

    linear_batch(L.o_w, &L.o_b, ctx_all.data(), proj_all.data(), t_a, pool, hadamard_q4);
    for (size_t i = 0; i < t_a * ed; ++i) x[i] += proj_all[i];

    for (size_t t = 0; t < t_a; ++t) {
      layer_norm(x.data() + t * ed, L.ln2_w.f32(), L.ln2_b.f32(), norm_buf.data() + t * ed, ed);
    }
    linear_batch(L.fc1_w, &L.fc1_b, norm_buf.data(), ff_all.data(), t_a, pool, hadamard_q4);
    for (size_t i = 0; i < t_a * e_ff; ++i) ff_all[i] = gelu_exact(ff_all[i]);
    linear_batch(L.fc2_w, &L.fc2_b, ff_all.data(), proj_all.data(), t_a, pool, hadamard_q4);
    for (size_t i = 0; i < t_a * ed; ++i) x[i] += proj_all[i];
  }

  // Release transformer scratch before final projection & Aux-CTC.
  q_all.release();
  k_all.release();
  v_all.release();
  ctx_all.release();
  ff_all.release();

  // ln_post -> batched proj1 + GELU -> batched proj2 -> audio_embeds [t_a * dec_dim]
  out_audio_embeds.resize(t_a * dd);
  for (size_t t = 0; t < t_a; ++t) {
    layer_norm(x.data() + t * ed, w.enc_ln_post_w.f32(), w.enc_ln_post_b.f32(), norm_buf.data() + t * ed, ed);
  }
  x.release();
  linear_batch(w.proj1_w, &w.proj1_b, norm_buf.data(), proj_all.data(), t_a, pool);
  norm_buf.release();
  for (size_t i = 0; i < t_a * ed; ++i) proj_all[i] = gelu_exact(proj_all[i]);
  linear_batch(w.proj2_w, &w.proj2_b, proj_all.data(), out_audio_embeds.data(), t_a, pool);
  proj_all.release();
  const double t_tr1 = prof ? now_ms() : 0.0;

  if (out_ctc_tokens) {
    out_ctc_tokens->clear();
    if (w.has_ctc) {
      MmapBuf<float> ctc_n(t_a * dd), ctc_h(t_a * dd);
      for (size_t t = 0; t < t_a; ++t) {
        rms_norm(out_audio_embeds.data() + t * dd, w.ctc_norm_w.f32(), ctc_n.data() + t * dd, dd, m.hdr.rms_norm_eps);
      }
      linear_batch(w.ctc_proj_w, nullptr, ctc_n.data(), ctc_h.data(), t_a, pool);
      ctc_n.release();
      std::vector<int32_t> frame_ids(t_a, kTokBlank);
      argmax_q8_row_batch(w.embed_tokens, ctc_h.data(), t_a, frame_ids.data(), pool);
      int32_t prev_ctc = -1;
      for (size_t t = 0; t < t_a; ++t) {
        const int32_t tid = frame_ids[t];
        if (tid != prev_ctc && tid != kTokBlank && tid >= 10) {
          out_ctc_tokens->push_back(tid);
        }
        prev_ctc = tid;
      }
    }
  }
  if (prof) {
    const double t_ctc1 = now_ms();
    std::fprintf(
        stderr,
        "[prof enc t_a=%zu reused=%zu/%zu] conv2d=%.1fms trans+proj=%.1fms ctc=%.1fms\n",
        t_a,
        start_chunk,
        num_chunks,
        t_conv1 - t_enc0,
        t_tr1 - t_conv1,
        t_ctc1 - t_tr1);
  }
}

void ensure_kv_capacity(syasr_session& s, size_t need_tokens) {
  const auto& m = *s.model;
  const size_t capped = std::min(need_tokens, syasr_model::kMaxSeq);
  const bool want_q8 = s.low_memory;
  const size_t n_layers = m.hdr.dec_layers;
  const size_t stride = m.hdr.dec_kv_heads * m.hdr.dec_head_dim;
  const size_t sc_stride = stride / 32;

  const bool buf_ready = want_q8 ? (!s.kv_q8.empty() && !s.kv_sc.empty()) : !s.kv_f16.empty();
  if (s.kv_is_q8 == want_q8 && buf_ready && s.kv_capacity >= capped) return;

  const size_t new_cap = std::min(syasr_model::kMaxSeq, ((capped + 31) / 32) * 32);
  if (want_q8) {
    s.kv_f16.release();
    MmapBuf<int8_t> new_q8;
    MmapBuf<uint16_t> new_sc;
    new_q8.assign_zero(2 * n_layers * new_cap * stride);
    new_sc.assign_zero(2 * n_layers * new_cap * sc_stride);
    if (s.kv_is_q8 && !s.kv_q8.empty() && s.kv_len > 0 && s.kv_capacity > 0) {
      const size_t copy_t = std::min(s.kv_len, new_cap);
      for (size_t kv = 0; kv < 2; ++kv) {
        for (size_t li = 0; li < n_layers; ++li) {
          const size_t old_off_q = (kv * n_layers + li) * s.kv_capacity * stride;
          const size_t new_off_q = (kv * n_layers + li) * new_cap * stride;
          std::memcpy(new_q8.data() + new_off_q, s.kv_q8.data() + old_off_q, copy_t * stride * sizeof(int8_t));
          const size_t old_off_s = (kv * n_layers + li) * s.kv_capacity * sc_stride;
          const size_t new_off_s = (kv * n_layers + li) * new_cap * sc_stride;
          std::memcpy(new_sc.data() + new_off_s, s.kv_sc.data() + old_off_s, copy_t * sc_stride * sizeof(uint16_t));
        }
      }
    }
    s.kv_q8 = std::move(new_q8);
    s.kv_sc = std::move(new_sc);
  } else {
    s.kv_q8.release();
    s.kv_sc.release();
    MmapBuf<uint16_t> new_f16;
    new_f16.assign_zero(2 * n_layers * new_cap * stride);
    if (!s.kv_is_q8 && !s.kv_f16.empty() && s.kv_len > 0 && s.kv_capacity > 0) {
      const size_t copy_t = std::min(s.kv_len, new_cap);
      for (size_t kv = 0; kv < 2; ++kv) {
        for (size_t li = 0; li < n_layers; ++li) {
          const size_t old_off = (kv * n_layers + li) * s.kv_capacity * stride;
          const size_t new_off = (kv * n_layers + li) * new_cap * stride;
          std::memcpy(new_f16.data() + new_off, s.kv_f16.data() + old_off, copy_t * stride * sizeof(uint16_t));
        }
      }
    }
    s.kv_f16 = std::move(new_f16);
  }
  s.kv_is_q8 = want_q8;
  s.kv_capacity = new_cap;
}

// Run a batch of `batch` decoder steps starting at `session.kv_len` (causal GQA).
// Used for ultra-fast batched audio prefill AND INTERSPEECH 2026 Self-Speculative CTC Verification.
void decoder_steps_batch(
    syasr_session& s,
    const float* emb_batch, // [batch, dec_dim]
    size_t batch,
    float* out_normed) {    // optional [batch, dec_dim]
  if (batch == 0) return;
  const auto& m = *s.model;
  const auto& w = m.weights;
  const bool hadamard_q4 = (m.hdr.flags & kFlagHadamardG32) != 0;
  const size_t dd = m.hdr.dec_dim;
  const size_t n_heads = m.hdr.dec_heads;
  const size_t n_kv = m.hdr.dec_kv_heads;
  const size_t hd = m.hdr.dec_head_dim;
  const size_t hd2 = hd / 2;
  const size_t kv_rep = n_heads / n_kv;
  const size_t ffn = m.hdr.dec_ffn_dim;
  const float eps = m.hdr.rms_norm_eps;
  const float attn_scale = 1.0f / std::sqrt(static_cast<float>(hd));
  const size_t base_pos = s.kv_len;
  if (base_pos >= syasr_model::kMaxSeq) return;
  const size_t B = std::min(batch, syasr_model::kMaxSeq - base_pos);
  ensure_kv_capacity(s, base_pos + B);

  MmapBuf<float> x(B * dd);
  std::memcpy(x.data(), emb_batch, B * dd * sizeof(float));
  MmapBuf<float> h(B * dd);
  MmapBuf<float> q(B * n_heads * hd);
  MmapBuf<float> k(B * n_kv * hd);
  MmapBuf<float> v(B * n_kv * hd);
  MmapBuf<float> attn_out(B * n_heads * hd);
  MmapBuf<float> o_buf(B * dd);
  MmapBuf<float> gate(B * ffn);

  const size_t n_layers = m.hdr.dec_layers;
  const size_t kv_stride = n_kv * hd;
  const size_t kv_sc_stride = kv_stride / 32;
  const size_t cap = s.kv_capacity;

  for (size_t li = 0; li < n_layers; ++li) {
    const auto& L = w.dec_layers[li];
    for (size_t b = 0; b < B; ++b) {
      rms_norm(x.data() + b * dd, L.in_norm_w.f32(), h.data() + b * dd, dd, eps);
    }

    linear_pair_q4_batch(L.q_w, L.k_w, h.data(), q.data(), k.data(), B, *s.pool, hadamard_q4);
    linear_batch(L.v_w, nullptr, h.data(), v.data(), B, *s.pool, hadamard_q4);

    uint16_t* kc_f16 = s.kv_is_q8 ? nullptr : (s.kv_f16.data() + li * cap * kv_stride);
    uint16_t* vc_f16 = s.kv_is_q8 ? nullptr : (s.kv_f16.data() + (n_layers + li) * cap * kv_stride);
    int8_t* kc_q8 = s.kv_is_q8 ? (s.kv_q8.data() + li * cap * kv_stride) : nullptr;
    int8_t* vc_q8 = s.kv_is_q8 ? (s.kv_q8.data() + (n_layers + li) * cap * kv_stride) : nullptr;
    uint16_t* ksc_q8 = s.kv_is_q8 ? (s.kv_sc.data() + li * cap * kv_sc_stride) : nullptr;
    uint16_t* vsc_q8 = s.kv_is_q8 ? (s.kv_sc.data() + (n_layers + li) * cap * kv_sc_stride) : nullptr;

    for (size_t b = 0; b < B; ++b) {
      const size_t pos = base_pos + b;
      const float* cos_p = m.rope_cos.data() + pos * hd2;
      const float* sin_p = m.rope_sin.data() + pos * hd2;
      for (size_t hh = 0; hh < n_heads; ++hh) {
        float* qh = q.data() + b * n_heads * hd + hh * hd;
        rms_norm(qh, L.q_norm_w.f32(), qh, hd, eps);
        for (size_t i = 0; i < hd2; ++i) {
          float x1 = qh[i];
          float x2 = qh[i + hd2];
          qh[i] = x1 * cos_p[i] - x2 * sin_p[i];
          qh[i + hd2] = x2 * cos_p[i] + x1 * sin_p[i];
        }
      }
      for (size_t kh_idx = 0; kh_idx < n_kv; ++kh_idx) {
        float* kh = k.data() + b * kv_stride + kh_idx * hd;
        rms_norm(kh, L.k_norm_w.f32(), kh, hd, eps);
        for (size_t i = 0; i < hd2; ++i) {
          float x1 = kh[i];
          float x2 = kh[i + hd2];
          kh[i] = x1 * cos_p[i] - x2 * sin_p[i];
          kh[i + hd2] = x2 * cos_p[i] + x1 * sin_p[i];
        }
      }
      if (s.kv_is_q8) {
        store_f32_as_q8_g32(k.data() + b * kv_stride, kc_q8 + pos * kv_stride, ksc_q8 + pos * kv_sc_stride, kv_stride);
        store_f32_as_q8_g32(v.data() + b * kv_stride, vc_q8 + pos * kv_stride, vsc_q8 + pos * kv_sc_stride, kv_stride);
      } else {
        store_f32_as_f16(k.data() + b * kv_stride, kc_f16 + pos * kv_stride, kv_stride);
        store_f32_as_f16(v.data() + b * kv_stride, vc_f16 + pos * kv_stride, kv_stride);
      }
    }

    // Causal GQA attention over 0..(base_pos + b) reading FP16 or Q8_G32 KV-cache.
    s.pool->parallel_for(B * n_heads, [&](size_t idx0, size_t idx1) {
      std::vector<float> scores(base_pos + B);
      const size_t hd_ng = hd / 32;
      int8_t q_i8[256];
      float q_sc[8];
      for (size_t idx = idx0; idx < idx1; ++idx) {
        const size_t b = idx / n_heads;
        const size_t hh = idx % n_heads;
        const size_t pos = base_pos + b;
        const size_t kv_h = hh / kv_rep;
        const float* qh = q.data() + b * n_heads * hd + hh * hd;
        float max_s = -1e30f;
        if (s.kv_is_q8 && hd <= 256) {
          for (size_t g = 0; g < hd_ng; ++g) {
            q_sc[g] = quantize_row_i8(qh + g * 32, 32, q_i8 + g * 32);
          }
          for (size_t t = 0; t <= pos; ++t) {
            const int8_t* kt = kc_q8 + t * kv_stride + kv_h * hd;
            const uint16_t* kst = ksc_q8 + t * kv_sc_stride + kv_h * hd_ng;
            float sc = dot_q8_g32_kv(q_i8, q_sc, kt, kst, hd) * attn_scale;
            scores[t] = sc;
            if (sc > max_s) max_s = sc;
          }
        } else {
          for (size_t t = 0; t <= pos; ++t) {
            const uint16_t* kt = kc_f16 + t * kv_stride + kv_h * hd;
            float sc = dot_f32_f16(qh, kt, hd) * attn_scale;
            scores[t] = sc;
            if (sc > max_s) max_s = sc;
          }
        }
        float sum_e = 0.0f;
        for (size_t t = 0; t <= pos; ++t) {
          scores[t] = std::exp(scores[t] - max_s);
          sum_e += scores[t];
        }
        const float inv_e = 1.0f / std::max(sum_e, 1e-12f);
        float* ah = attn_out.data() + b * n_heads * hd + hh * hd;
        std::memset(ah, 0, hd * sizeof(float));
        if (s.kv_is_q8) {
          for (size_t t = 0; t <= pos; ++t) {
            const float p = scores[t] * inv_e;
            const int8_t* vt = vc_q8 + t * kv_stride + kv_h * hd;
            const uint16_t* vst = vsc_q8 + t * kv_sc_stride + kv_h * hd_ng;
            axpy_q8_g32_to_f32(p, vt, vst, ah, hd);
          }
        } else {
          for (size_t t = 0; t <= pos; ++t) {
            const float p = scores[t] * inv_e;
            const uint16_t* vt = vc_f16 + t * kv_stride + kv_h * hd;
            axpy_f16_to_f32(p, vt, ah, hd);
          }
        }
      }
    });

    linear_batch(L.o_w, nullptr, attn_out.data(), o_buf.data(), B, *s.pool, hadamard_q4);
    for (size_t i = 0; i < B * dd; ++i) x[i] += o_buf[i];

    for (size_t b = 0; b < B; ++b) {
      rms_norm(x.data() + b * dd, L.post_norm_w.f32(), h.data() + b * dd, dd, eps);
    }
    linear_swiglu_batch(L.gate_w, L.up_w, h.data(), gate.data(), B, *s.pool, hadamard_q4);
    linear_batch(L.down_w, nullptr, gate.data(), o_buf.data(), B, *s.pool, hadamard_q4);
    for (size_t i = 0; i < B * dd; ++i) x[i] += o_buf[i];
  }

  s.kv_len = base_pos + B;
  if (out_normed != nullptr) {
    for (size_t b = 0; b < B; ++b) {
      rms_norm(x.data() + b * dd, w.final_norm_w.f32(), out_normed + b * dd, dd, eps);
    }
  }
}

void decoder_step(
    syasr_session& s,
    const float* emb_in,
    float* out_normed) {
  decoder_steps_batch(s, emb_in, 1, out_normed);
}

std::string run_sypost_on_ids(
    const syasr_model& model,
    const syasr_postproc* pp,
    const std::vector<int32_t>& ids,
    ThreadPool* ext_pool = nullptr);

inline int32_t trie_find_child(const syasr_session& s, int32_t node, int32_t tok) {
  if (node == 0) {
    auto it = s.hotword_root_edges.find(tok);
    return (it != s.hotword_root_edges.end()) ? it->second : -1;
  }
  if (node < 0 || static_cast<size_t>(node) >= s.hotword_trie.size()) return -1;
  for (const auto& kv : s.hotword_trie[static_cast<size_t>(node)].children) {
    if (kv.first == tok) return kv.second;
  }
  return -1;
}

inline int32_t apply_trie_shallow_fusion(
    const syasr_session& s,
    const std::vector<int32_t>& active_nodes,
    const ArgmaxTop3& t3) {
  const int32_t top0 = t3.ids[0];
  if (s.hotword_trie.size() <= 1 || top0 == kTokEos || top0 == kTokPad) return top0;
  int32_t best_id = top0;
  float best_score = t3.vals[0];
  for (int k = 0; k < 3; ++k) {
    const int32_t id = t3.ids[k];
    const float v = t3.vals[k];
    if (id <= kTokBlank || v <= -1e29f) continue;
    const float gap = t3.vals[0] - v;
    if (gap > 2.6f) continue;
    float bonus = 0.0f;
    for (int32_t node : active_nodes) {
      const int32_t child = trie_find_child(s, node, id);
      if (child <= 0) continue;
      const auto& cn = s.hotword_trie[static_cast<size_t>(child)];
      if (node != 0) {
        // Already inside an acoustically matched prefix: gentle nudge to complete the hotword.
        bonus = std::max(bonus, cn.is_terminal ? 1.85f : 1.35f);
      } else {
        // Root entry: stricter acoustic gate so unrelated speech is never hijacked.
        if (cn.is_terminal && gap <= 1.8f) {
          bonus = std::max(bonus, 1.35f);
        } else if (!cn.is_terminal && gap <= 1.5f) {
          bonus = std::max(bonus, 0.95f);
        }
      }
    }
    if (v + bonus > best_score) {
      best_score = v + bonus;
      best_id = id;
    }
  }
  return best_id;
}

inline void advance_trie_states(
    const syasr_session& s,
    std::vector<int32_t>& active_nodes,
    int32_t chosen_tok) {
  if (s.hotword_trie.size() <= 1) return;
  std::vector<int32_t> next;
  next.reserve(active_nodes.size() + 2);
  next.push_back(0);
  for (int32_t node : active_nodes) {
    const int32_t child = trie_find_child(s, node, chosen_tok);
    if (child > 0 && !s.hotword_trie[static_cast<size_t>(child)].children.empty()) {
      if (std::find(next.begin(), next.end(), child) == next.end() && next.size() < 12) {
        next.push_back(child);
      }
    }
  }
  active_nodes.swap(next);
}

inline float step_logprob_top3(const ArgmaxTop3& t3, int32_t chosen_id) {
  const float m = t3.vals[0];
  if (m <= -1e29f) return 0.0f;
  float chosen_v = m;
  for (int k = 0; k < 3; ++k) {
    if (t3.ids[k] == chosen_id) {
      chosen_v = t3.vals[k];
      break;
    }
  }
  double denom = 1.0;
  for (int k = 1; k < 3; ++k) {
    if (t3.vals[k] > -1e29f) {
      const float d = t3.vals[k] - m;
      if (d > -20.0f) denom += std::exp(static_cast<double>(d));
    }
  }
  return static_cast<float>(static_cast<double>(chosen_v - m) - std::log(denom));
}

bool is_punct_only_utf8(const std::string& s) {
  if (s.empty()) return true;
  size_t i = 0;
  while (i < s.size()) {
    const uint8_t c = static_cast<uint8_t>(s[i]);
    if (c < 0x80) {
      if (std::isalnum(c)) return false;
      ++i;
      continue;
    }
    // Check common CJK punctuation (U+3000..U+303F, U+FF01..U+FF1F, U+2010..U+2027)
    if ((c & 0xF0) == 0xE0 && i + 2 < s.size()) {
      uint32_t cp = ((c & 0x0Fu) << 12) |
                    ((static_cast<uint8_t>(s[i + 1]) & 0x3Fu) << 6) |
                    (static_cast<uint8_t>(s[i + 2]) & 0x3Fu);
      const bool is_p = (cp >= 0x3000 && cp <= 0x303F) ||
                        (cp >= 0xFF01 && cp <= 0xFF1F) ||
                        (cp >= 0x2010 && cp <= 0x2027);
      if (!is_p) return false;
      i += 3;
      continue;
    }
    return false;
  }
  return true;
}

void rebuild_hotword_trie(syasr_session& s, const std::string& csv) {
  s.hotword_csv_cached = csv;
  s.hotword_trie.clear();
  s.hotword_root_edges.clear();
  if (!s.model || csv.empty()) return;
  s.hotword_trie.push_back(HotwordTrieNode{});

  auto insert_seq = [&](const std::vector<int32_t>& seq) {
    if (seq.empty() || seq.size() > 8) return;
    int32_t cur = 0;
    for (size_t i = 0; i < seq.size(); ++i) {
      const int32_t tok = seq[i];
      if (tok <= kTokBlank) return;
      int32_t child = trie_find_child(s, cur, tok);
      if (child < 0) {
        child = static_cast<int32_t>(s.hotword_trie.size());
        HotwordTrieNode node{};
        node.depth = static_cast<uint8_t>(i + 1);
        s.hotword_trie.push_back(std::move(node));
        if (cur == 0) {
          s.hotword_root_edges[tok] = child;
        } else {
          s.hotword_trie[static_cast<size_t>(cur)].children.emplace_back(tok, child);
        }
      }
      cur = child;
    }
    s.hotword_trie[static_cast<size_t>(cur)].is_terminal = true;
  };

  auto utf8_char_count = [](const std::string& str) -> size_t {
    size_t n = 0;
    for (uint8_t b : str) {
      if ((b & 0xC0) != 0x80) ++n;
    }
    return n;
  };

  std::unordered_set<std::string> seen;
  size_t count = 0;
  size_t pos = 0;
  while (pos < csv.size() && count < 512) {
    size_t next = pos;
    while (next < csv.size()) {
      const char ch = csv[next];
      if (ch == ',' || ch == '\n' || ch == '\r' || ch == ';') break;
      // Full-width comma (EF BC 8C), ideographic comma (E3 80 81), full-width semicolon (EF BC 9B)
      if (next + 2 < csv.size()) {
        const uint8_t b0 = static_cast<uint8_t>(csv[next]);
        const uint8_t b1 = static_cast<uint8_t>(csv[next + 1]);
        const uint8_t b2 = static_cast<uint8_t>(csv[next + 2]);
        if ((b0 == 0xEF && b1 == 0xBC && (b2 == 0x8C || b2 == 0x9B)) ||
            (b0 == 0xE3 && b1 == 0x80 && b2 == 0x81)) {
          break;
        }
      }
      ++next;
    }
    std::string term = csv.substr(pos, next - pos);
    // Advance past delimiter
    if (next < csv.size()) {
      const uint8_t b0 = static_cast<uint8_t>(csv[next]);
      pos = (b0 >= 0xE0) ? std::min(csv.size(), next + 3) : (next + 1);
    } else {
      pos = csv.size();
    }
    // Trim whitespace
    while (!term.empty() && std::isspace(static_cast<unsigned char>(term.front()))) term.erase(term.begin());
    while (!term.empty() && std::isspace(static_cast<unsigned char>(term.back()))) term.pop_back();
    if (term.empty() || term.size() > 48) continue;
    const size_t nchars = utf8_char_count(term);
    if (nchars < 2) continue;
    // Skip 2-letter ASCII acronyms in Trie shallow fusion (prevents "ph" -> "PR" / "go" -> "GO").
    bool all_ascii = true;
    for (unsigned char ch : term) {
      if (ch >= 0x80) {
        all_ascii = false;
        break;
      }
    }
    if (all_ascii && term.size() < 3) continue;
    if (!seen.insert(term).second) continue;
    ++count;

    std::vector<int32_t> toks;
    s.model->tokenizer.encode_text(term, toks);
    insert_seq(toks);
    // For ASCII-leading words (e.g. "GitHub", "PR", "Docker"), also insert space-prefixed BPE form.
    if (std::isalpha(static_cast<unsigned char>(term[0]))) {
      toks.clear();
      s.model->tokenizer.encode_text(" " + term, toks);
      insert_seq(toks);
    }
  }
}

std::string decode_from_audio_end(
    syasr_session& s,
    syasr_mode_t mode,
    size_t max_new_tokens = 160,
    std::vector<int32_t>* out_gen_ids = nullptr,
    std::vector<ArgmaxTop3>* out_top3_list = nullptr) {
  const auto& m = *s.model;
  const size_t dd = m.hdr.dec_dim;
  // KV-cache pointer rollback to immediately after <audio_end>!
  s.kv_len = s.audio_end_kv_pos;

  constexpr size_t kSpecBlock = 12; // Verify up to 12 draft tokens in ONE batched weight read
  std::vector<int32_t> gen_ids;
  gen_ids.reserve(max_new_tokens);
  std::vector<ArgmaxTop3> gen_top3;
  if (out_top3_list) gen_top3.reserve(max_new_tokens);
  const bool use_trie = (s.hotword_trie.size() > 1);
  std::vector<int32_t> trie_states = {0};

  int32_t curr_tok = (mode == SYASR_MODE_VERBATIM) ? kTokVerbatim : kTokSmooth;
  size_t draft_cursor = 0;
  // Prefer the previous real-decoder preview prefix as speculative draft (~95%+ acceptance!)
  // over raw Aux-CTC, falling back to Aux-CTC on the very first pass.
  std::vector<int32_t> spec_draft;
  if (s.last_preview_ids.size() > 1) {
    spec_draft.assign(s.last_preview_ids.begin(), s.last_preview_ids.end() - 1);
  } else {
    spec_draft = s.last_ctc_draft;
  }
  const auto& draft = spec_draft;
  std::vector<float> emb_batch((kSpecBlock + 1) * dd);
  std::vector<float> normed_batch((kSpecBlock + 1) * dd);

  auto hit_repeat_guard = [&]() -> bool {
    const size_t n = gen_ids.size();
    // Catch runaway decoder loops while preserving genuine 3x human stutters (e.g. "我我我..."):
    //   - span == 1 requires 5 consecutive identical tokens (avoids aborting 3x stutters!)
    //   - span == 2..6 requires 3 consecutive repeated spans.
    if (n >= 5 && gen_ids[n - 1] == gen_ids[n - 2] && gen_ids[n - 1] == gen_ids[n - 3] &&
        gen_ids[n - 1] == gen_ids[n - 4] && gen_ids[n - 1] == gen_ids[n - 5]) {
      gen_ids.resize(n - 4);
      return true;
    }
    for (size_t span = 2; span <= 6; ++span) {
      if (n >= span * 3) {
        bool match = true;
        for (size_t j = 0; j < span; ++j) {
          const int32_t a = gen_ids[n - span + j];
          if (a != gen_ids[n - 2 * span + j] || a != gen_ids[n - 3 * span + j]) {
            match = false;
            break;
          }
        }
        if (match) {
          gen_ids.resize(n - 2 * span);
          return true;
        }
      }
    }
    return false;
  };

  while (gen_ids.size() < max_new_tokens && s.kv_len < syasr_model::kMaxSeq - 1) {
    // Self-Speculative CTC Verification (INTERSPEECH 2026, arXiv:2603.11243):
    // Verify up to kSpecBlock CTC draft tokens in parallel; mathematically 100% lossless greedy!
    const size_t avail_kv = syasr_model::kMaxSeq - 1 - s.kv_len;
    const size_t k_draft =
        (draft_cursor < draft.size() && avail_kv > 1)
            ? std::min({kSpecBlock, draft.size() - draft_cursor, avail_kv - 1, max_new_tokens - gen_ids.size()})
            : 0;

    if (k_draft > 0) {
      const size_t base_kv = s.kv_len;
      const size_t B = k_draft + 1;
      embed_lookup(m.weights.embed_tokens, curr_tok, emb_batch.data());
      for (size_t i = 0; i < k_draft; ++i) {
        embed_lookup(m.weights.embed_tokens, draft[draft_cursor + i], emb_batch.data() + (i + 1) * dd);
      }
      decoder_steps_batch(s, emb_batch.data(), B, normed_batch.data());

      // Batch argmax across all B = k_draft + 1 speculative positions in ONE embed_tokens pass!
      std::array<int32_t, kSpecBlock + 1> spec_preds{};
      std::array<ArgmaxTop3, kSpecBlock + 1> spec_top3{};
      argmax_q8_row_batch(
          m.weights.embed_tokens,
          normed_batch.data(),
          B,
          spec_preds.data(),
          *s.pool,
          (out_top3_list || use_trie) ? spec_top3.data() : nullptr);

      bool done = false;
      bool all_matched = true;
      for (size_t i = 0; i < k_draft; ++i) {
        const int32_t pred = use_trie ? apply_trie_shallow_fusion(s, trie_states, spec_top3[i]) : spec_preds[i];
        if (pred == kTokEos || pred == kTokPad) {
          done = true;
          all_matched = false;
          break;
        }
        gen_ids.push_back(pred);
        if (out_top3_list) gen_top3.push_back(spec_top3[i]);
        if (use_trie) advance_trie_states(s, trie_states, pred);
        if (gen_ids.size() >= max_new_tokens || hit_repeat_guard()) {
          if (out_top3_list && gen_top3.size() > gen_ids.size()) gen_top3.resize(gen_ids.size());
          done = true;
          all_matched = false;
          break;
        }
        if (pred != draft[draft_cursor + i]) {
          // Roll back KV cache to the exact accepted prefix (curr_tok + matched draft tokens)
          s.kv_len = base_kv + i + 1;
          curr_tok = pred;
          // Try to resync draft cursor if pred appears shortly ahead in CTC draft (smooth deletion!)
          size_t resync = draft_cursor + i + 1;
          bool found = false;
          for (size_t look = 1; look <= 4 && draft_cursor + i + look < draft.size(); ++look) {
            if (draft[draft_cursor + i + look] == pred) {
              resync = draft_cursor + i + look + 1;
              found = true;
              break;
            }
          }
          draft_cursor = found ? resync : (draft_cursor + i + 1);
          all_matched = false;
          break;
        }
      }
      if (done) break;
      if (all_matched) {
        // Bonus token from position k_draft for FREE (k_draft + 1 tokens in ONE weight read!)
        const int32_t bonus = use_trie ? apply_trie_shallow_fusion(s, trie_states, spec_top3[k_draft]) : spec_preds[k_draft];
        if (bonus == kTokEos || bonus == kTokPad) break;
        gen_ids.push_back(bonus);
        if (out_top3_list) gen_top3.push_back(spec_top3[k_draft]);
        if (use_trie) advance_trie_states(s, trie_states, bonus);
        if (hit_repeat_guard()) {
          if (out_top3_list && gen_top3.size() > gen_ids.size()) gen_top3.resize(gen_ids.size());
          break;
        }
        curr_tok = bonus;
        draft_cursor += k_draft;
      }
    } else {
      // Pure AR fallback once CTC draft is exhausted.
      embed_lookup(m.weights.embed_tokens, curr_tok, emb_batch.data());
      decoder_step(s, emb_batch.data(), normed_batch.data());
      ArgmaxTop3 t3{};
      const int32_t raw_pred = argmax_q8_row(
          m.weights.embed_tokens, normed_batch.data(), *s.pool, (out_top3_list || use_trie) ? &t3 : nullptr);
      const int32_t pred = use_trie ? apply_trie_shallow_fusion(s, trie_states, t3) : raw_pred;
      if (pred == kTokEos || pred == kTokPad) break;
      gen_ids.push_back(pred);
      if (out_top3_list) gen_top3.push_back(t3);
      if (use_trie) advance_trie_states(s, trie_states, pred);
      if (hit_repeat_guard()) {
        if (out_top3_list && gen_top3.size() > gen_ids.size()) gen_top3.resize(gen_ids.size());
        break;
      }
      curr_tok = pred;
    }
  }
  if (out_gen_ids) *out_gen_ids = gen_ids;
  if (out_top3_list) *out_top3_list = std::move(gen_top3);
  return m.tokenizer.decode_ids(gen_ids, /*skip_special=*/true);
}

// Zero-RAM right-to-left uncertainty-triggered sparse N-best rollout.
// Reuses the existing decoder KV cache in-place by processing fork positions from right to left,
// and uses beam 0's remaining suffix as speculative draft so each fork finishes in ~1-2 batches!
void collect_sparse_nbest(
    syasr_session& s,
    const std::vector<int32_t>& beam0_ids,
    const std::vector<ArgmaxTop3>& beam0_top3,
    const std::string& beam0_emitted,
    size_t max_toks) {
  s.last_nbest.clear();
  if (beam0_ids.empty() || beam0_emitted.empty() || beam0_top3.size() != beam0_ids.size()) return;
  const auto& m = *s.model;
  const size_t N = beam0_ids.size();

  // Precompute prefix calibrated log-probs for beam 0.
  std::vector<float> prefix_lp(N + 1, 0.0f);
  for (size_t i = 0; i < N; ++i) {
    prefix_lp[i + 1] = prefix_lp[i] + step_logprob_top3(beam0_top3[i], beam0_ids[i]);
  }

  auto push_hyp = [&](const std::string& txt, float lp, int32_t ntok) {
    if (txt.empty()) return;
    for (const auto& existing : s.last_nbest) {
      if (txt == existing.text) return;
    }
    syasr_nbest_hyp_t h{};
    const size_t copy_n = std::min<size_t>(txt.size(), sizeof(h.text) - 1);
    std::memcpy(h.text, txt.data(), copy_n);
    h.text[copy_n] = '\0';
    h.asr_logprob = lp;
    h.token_count = ntok;
    s.last_nbest.push_back(h);
  };
  push_hyp(beam0_emitted, prefix_lp[N], static_cast<int32_t>(N));

  // Find up to 3 most acoustically uncertain non-punctuation fork positions.
  struct ForkPoint {
    size_t pos;
    float margin;
    int32_t alt_tok;
  };
  std::vector<ForkPoint> cands;
  cands.reserve(N);
  for (size_t i = 0; i < N; ++i) {
    const auto& t3 = beam0_top3[i];
    const int32_t alt = (beam0_ids[i] == t3.ids[0]) ? t3.ids[1] : t3.ids[0];
    const float alt_v = (beam0_ids[i] == t3.ids[0]) ? t3.vals[1] : t3.vals[0];
    const float chosen_v = (beam0_ids[i] == t3.ids[0]) ? t3.vals[0] : t3.vals[1];
    if (alt <= kTokBlank || alt == kTokEos || alt == kTokPad || alt_v <= -1e29f) continue;
    const float margin = chosen_v - alt_v;
    if (margin >= 1.35f) continue;
    if (s.audio_end_kv_pos + i + 1 > s.kv_len) continue;
    std::vector<int32_t> one_top = {beam0_ids[i]};
    std::vector<int32_t> one_alt = {alt};
    if (is_punct_only_utf8(m.tokenizer.decode_ids(one_top, true)) &&
        is_punct_only_utf8(m.tokenizer.decode_ids(one_alt, true))) {
      continue;
    }
    cands.push_back(ForkPoint{i, margin, alt});
  }
  if (cands.empty()) return;

  std::sort(cands.begin(), cands.end(), [](const ForkPoint& a, const ForkPoint& b) {
    return a.margin < b.margin;
  });
  constexpr size_t kMaxForks = 2;
  std::vector<ForkPoint> chosen;
  chosen.reserve(kMaxForks);
  for (const auto& c : cands) {
    bool too_close = false;
    for (const auto& prev : chosen) {
      if (prev.pos == c.pos) {
        too_close = true;
        break;
      }
    }
    if (!too_close) chosen.push_back(c);
    if (chosen.size() >= kMaxForks) break;
  }
  // CRITICAL: sort descending by `pos` so each fork overwrites only KV slots >= audio_end + pos + 1,
  // preserving 100% of beam 0's KV prefix for all subsequent forks with ZERO extra KV memory!
  std::sort(chosen.begin(), chosen.end(), [](const ForkPoint& a, const ForkPoint& b) {
    return a.pos > b.pos;
  });

  const size_t dd = m.hdr.dec_dim;
  constexpr size_t kSpecBlock = 12;
  const bool use_trie = (s.hotword_trie.size() > 1);
  const size_t fork_max_toks = std::min<size_t>(max_toks, N + 10);
  std::vector<float> emb_batch((kSpecBlock + 1) * dd);
  std::vector<float> normed_batch((kSpecBlock + 1) * dd);

  for (const auto& fk : chosen) {
    const size_t pos = fk.pos;
    if (s.audio_end_kv_pos + pos + 1 > s.kv_capacity) continue;
    s.kv_len = s.audio_end_kv_pos + pos + 1;

    std::vector<int32_t> fork_ids(beam0_ids.begin(), beam0_ids.begin() + static_cast<std::ptrdiff_t>(pos));
    fork_ids.reserve(fork_max_toks);
    fork_ids.push_back(fk.alt_tok);
    float fork_lp = prefix_lp[pos] + step_logprob_top3(beam0_top3[pos], fk.alt_tok);

    std::vector<int32_t> trie_states = {0};
    if (use_trie) {
      for (int32_t id : fork_ids) advance_trie_states(s, trie_states, id);
    }

    int32_t curr_tok = fk.alt_tok;
    size_t draft_cursor = pos + 1;

    auto hit_repeat = [&]() -> bool {
      const size_t n = fork_ids.size();
      if (n >= 5 && fork_ids[n - 1] == fork_ids[n - 2] && fork_ids[n - 1] == fork_ids[n - 3] &&
          fork_ids[n - 1] == fork_ids[n - 4] && fork_ids[n - 1] == fork_ids[n - 5]) {
        fork_ids.resize(n - 4);
        return true;
      }
      for (size_t span = 2; span <= 6; ++span) {
        if (n >= span * 3) {
          bool match = true;
          for (size_t j = 0; j < span; ++j) {
            const int32_t a = fork_ids[n - span + j];
            if (a != fork_ids[n - 2 * span + j] || a != fork_ids[n - 3 * span + j]) {
              match = false;
              break;
            }
          }
          if (match) {
            fork_ids.resize(n - 2 * span);
            return true;
          }
        }
      }
      return false;
    };

    while (fork_ids.size() < fork_max_toks && s.kv_len < syasr_model::kMaxSeq - 1) {
      const size_t avail_kv = syasr_model::kMaxSeq - 1 - s.kv_len;
      const size_t k_draft =
          (draft_cursor < N && avail_kv > 1)
              ? std::min({kSpecBlock, N - draft_cursor, avail_kv - 1, fork_max_toks - fork_ids.size()})
              : 0;
      if (k_draft > 0) {
        const size_t base_kv = s.kv_len;
        const size_t B = k_draft + 1;
        embed_lookup(m.weights.embed_tokens, curr_tok, emb_batch.data());
        for (size_t i = 0; i < k_draft; ++i) {
          embed_lookup(m.weights.embed_tokens, beam0_ids[draft_cursor + i], emb_batch.data() + (i + 1) * dd);
        }
        decoder_steps_batch(s, emb_batch.data(), B, normed_batch.data());
        std::array<int32_t, kSpecBlock + 1> spec_preds{};
        std::array<ArgmaxTop3, kSpecBlock + 1> spec_top3{};
        argmax_q8_row_batch(m.weights.embed_tokens, normed_batch.data(), B, spec_preds.data(), *s.pool, spec_top3.data());

        bool done = false;
        bool all_matched = true;
        for (size_t i = 0; i < k_draft; ++i) {
          const int32_t pred = use_trie ? apply_trie_shallow_fusion(s, trie_states, spec_top3[i]) : spec_preds[i];
          if (pred == kTokEos || pred == kTokPad) {
            done = true;
            all_matched = false;
            break;
          }
          fork_ids.push_back(pred);
          fork_lp += step_logprob_top3(spec_top3[i], pred);
          if (use_trie) advance_trie_states(s, trie_states, pred);
          if (fork_ids.size() >= fork_max_toks || hit_repeat()) {
            done = true;
            all_matched = false;
            break;
          }
          if (pred != beam0_ids[draft_cursor + i]) {
            s.kv_len = base_kv + i + 1;
            curr_tok = pred;
            size_t resync = draft_cursor + i + 1;
            bool found = false;
            for (size_t look = 1; look <= 4 && draft_cursor + i + look < N; ++look) {
              if (beam0_ids[draft_cursor + i + look] == pred) {
                resync = draft_cursor + i + look + 1;
                found = true;
                break;
              }
            }
            draft_cursor = found ? resync : (draft_cursor + i + 1);
            all_matched = false;
            break;
          }
        }
        if (done) break;
        if (all_matched) {
          const int32_t bonus = use_trie ? apply_trie_shallow_fusion(s, trie_states, spec_top3[k_draft]) : spec_preds[k_draft];
          if (bonus == kTokEos || bonus == kTokPad) break;
          fork_ids.push_back(bonus);
          fork_lp += step_logprob_top3(spec_top3[k_draft], bonus);
          if (use_trie) advance_trie_states(s, trie_states, bonus);
          if (hit_repeat()) break;
          curr_tok = bonus;
          draft_cursor += k_draft;
        }
      } else {
        embed_lookup(m.weights.embed_tokens, curr_tok, emb_batch.data());
        decoder_step(s, emb_batch.data(), normed_batch.data());
        ArgmaxTop3 t3{};
        const int32_t raw_pred = argmax_q8_row(m.weights.embed_tokens, normed_batch.data(), *s.pool, &t3);
        const int32_t pred = use_trie ? apply_trie_shallow_fusion(s, trie_states, t3) : raw_pred;
        if (pred == kTokEos || pred == kTokPad) break;
        fork_ids.push_back(pred);
        fork_lp += step_logprob_top3(t3, pred);
        if (use_trie) advance_trie_states(s, trie_states, pred);
        if (hit_repeat()) break;
        curr_tok = pred;
      }
    }

    std::string raw_fork = m.tokenizer.decode_ids(fork_ids, /*skip_special=*/true);
    std::string emitted_fork =
        (s.postproc != nullptr && s.mode == SYASR_MODE_SMOOTH)
            ? run_sypost_on_ids(m, s.postproc, fork_ids, s.pool.get())
            : raw_fork;
    push_hyp(emitted_fork, fork_lp, static_cast<int32_t>(fork_ids.size()));
  }
  // Reset KV pointer to audio_end so any subsequent syasr_session_rerun_mode starts cleanly.
  s.kv_len = s.audio_end_kv_pos;
}

void build_aligned_token_confs(
    const syasr_model& m,
    const std::vector<ArgmaxTop3>& top3_list,
    const std::string& final_text,
    std::vector<syasr_token_conf_t>& out_confs) {
  out_confs.clear();
  if (top3_list.empty() || final_text.empty()) return;
  out_confs.reserve(top3_list.size());
  size_t cursor = 0;
  auto copy_str = [](char dst[32], const std::string& src) {
    const size_t n = std::min<size_t>(src.size(), 31);
    if (n > 0) std::memcpy(dst, src.data(), n);
    dst[n] = '\0';
  };
  for (const auto& t3 : top3_list) {
    if (t3.ids[0] <= kTokBlank) continue;
    std::vector<int32_t> one0 = {t3.ids[0]};
    const std::string s0 = m.tokenizer.decode_ids(one0, /*skip_special=*/true);
    if (s0.empty()) continue;

    syasr_token_conf_t c{};
    c.top1_id = t3.ids[0];
    c.margin_top1_top2 = (t3.vals[1] > -1e29f) ? (t3.vals[0] - t3.vals[1]) : 99.0f;
    c.alt1_delta_logit = (t3.vals[1] > -1e29f) ? (t3.vals[1] - t3.vals[0]) : -99.0f;
    c.alt2_delta_logit = (t3.vals[2] > -1e29f) ? (t3.vals[2] - t3.vals[0]) : -99.0f;
    copy_str(c.top1_text, s0);
    if (t3.ids[1] > kTokBlank && t3.vals[1] > -1e29f) {
      std::vector<int32_t> one1 = {t3.ids[1]};
      copy_str(c.alt1_text, m.tokenizer.decode_ids(one1, /*skip_special=*/true));
    }
    if (t3.ids[2] > kTokBlank && t3.vals[2] > -1e29f) {
      std::vector<int32_t> one2 = {t3.ids[2]};
      copy_str(c.alt2_text, m.tokenizer.decode_ids(one2, /*skip_special=*/true));
    }
    const size_t pos = final_text.find(s0, cursor);
    if (pos != std::string::npos && pos <= cursor + 24) {
      c.byte_offset = static_cast<int32_t>(pos);
      c.byte_len = static_cast<int32_t>(s0.size());
      cursor = pos + s0.size();
    } else {
      c.byte_offset = -1;
      c.byte_len = 0;
    }
    out_confs.push_back(c);
  }
}

std::string run_full_utterance_decode(syasr_session& s, bool is_preview = false, bool from_pause = false) {
  const auto& m = *s.model;
  if (!m.weights.complete || s.pcm_utterance.empty()) return "";

  // Zero-ms cache hit: ONLY reuse a completed SPEECH_END pause decode when NO meaningful new
  // audio has arrived since (prevents returning truncated mid-sentence previews on fast speech!).
  if (!is_preview &&
      s.last_decoded_from_pause &&
      s.last_decoded_pcm_samples > 0 &&
      s.pcm_utterance.size() <= s.last_decoded_pcm_samples + 4800 &&
      s.last_decoded_speech_samples == s.speech_audio_samples &&
      s.last_decoded_context == s.context) {
    const std::string& cached = (s.mode == SYASR_MODE_VERBATIM) ? s.last_verbatim : s.last_smooth;
    if (!cached.empty()) {
      if (s.low_memory) {
        s.cached_conv_flat.release();
        s.cached_conv_chunks = 0;
        s.kv_f16.release();
        s.kv_q8.release();
        s.kv_sc.release();
        s.kv_capacity = 0;
        s.kv_len = 0;
        s.has_prefilled_audio = false;
        purge_platform_memory();
      }
      return cached;
    }
  }

  const bool prof = std::getenv("SYASR_PROFILE") != nullptr;
  auto now_ms = []() {
    return std::chrono::duration<double, std::milli>(
               std::chrono::steady_clock::now().time_since_epoch())
        .count();
  };
  const double t0 = prof ? now_ms() : 0.0;
  MmapBuf<float> mel_ft;
  size_t t_frames = 0;
  float mel_max_log = -1e30f;
  // During live preview, trim trailing silence > 400 ms to keep preview latency crisp;
  // during final finish(), keep up to 1.5 s after the last energy-detected speech so soft
  // trailing clauses (e.g. quiet whispers or falling intonation) are NEVER chopped off!
  const size_t trail_keep = is_preview ? 4800 : 24000;
  const size_t trail_gate = is_preview ? 6400 : 28800;
  const size_t trimmed_pcm_n =
      (s.last_speech_sample_pos > 0 && s.pcm_utterance.size() > s.last_speech_sample_pos + trail_gate)
          ? (s.last_speech_sample_pos + trail_keep)
          : s.pcm_utterance.size();
  m.mel->extract_utterance(s.pcm_utterance, mel_ft, t_frames, *s.pool, &mel_max_log, trimmed_pcm_n);
  const double t1 = prof ? now_ms() : 0.0;
  if (t_frames < 4) return "";

  MmapBuf<float> audio_embeds;
  size_t t_a = 0;
  s.last_ctc_draft.clear();
  const bool use_bidir_104 = (m.hdr.flags & kFlagDualWindow) != 0;
  // During preview, keep Aux-CTC skipped when we already have a real decoder prefix (saves ~15-30 ms!).
  std::vector<int32_t>* ctc_out = (is_preview && s.last_preview_ids.size() > 1) ? nullptr : &s.last_ctc_draft;
  run_audio_encoder(
      m, mel_ft, t_frames, *s.pool, audio_embeds, t_a, ctc_out,
      use_bidir_104, &s, mel_max_log, /*cache_max_log_tol=*/is_preview ? 0.02f : 1e-5f);
  mel_ft.release();
  if (!is_preview) {
    // Release incremental Conv2D cache once final audio_embeds are computed (saves ~4 MB before decoder!).
    s.cached_conv_flat.release();
    s.cached_conv_chunks = 0;
    s.cached_mel_max_log = -1e30f;
    if (s.low_memory && m.mapped != MAP_FAILED && m.mapped != nullptr) {
      madvise(m.mapped, m.file_size, MADV_DONTNEED);
      purge_platform_memory();
    }
  }
  const double t2 = prof ? now_ms() : 0.0;
  if (t_a == 0) return "";

  // Build prefix tokens: <bos> [<ctx_start> ... <ctx_end>] <audio_start>
  std::vector<int32_t> prefix;
  prefix.push_back(kTokBos);
  if (!s.context.empty()) {
    prefix.push_back(kTokCtxStart);
    m.tokenizer.encode_text(s.context, prefix);
    prefix.push_back(kTokCtxEnd);
  }
  prefix.push_back(kTokAudioStart);

  // Concatenate prefix + audio_embeds + <audio_end> into ONE batched prefill pass!
  const size_t dd = m.hdr.dec_dim;
  const size_t max_audio = (syasr_model::kMaxSeq > prefix.size() + 33) ? (syasr_model::kMaxSeq - prefix.size() - 33) : 0;
  const size_t use_ta = std::min(t_a, max_audio);
  const size_t prefill_len = prefix.size() + use_ta + 1;

  // Pre-size KV cache tightly to prefill + typical output (~48 tokens) to minimize peak Jetsam footprint!
  s.kv_len = 0;
  ensure_kv_capacity(s, prefill_len + 48);

  MmapBuf<float> prefill_emb(prefill_len * dd);
  for (size_t i = 0; i < prefix.size(); ++i) {
    embed_lookup(m.weights.embed_tokens, prefix[i], prefill_emb.data() + i * dd);
  }
  if (use_ta > 0) {
    std::memcpy(prefill_emb.data() + prefix.size() * dd, audio_embeds.data(), use_ta * dd * sizeof(float));
  }
  audio_embeds.release();
  embed_lookup(m.weights.embed_tokens, kTokAudioEnd, prefill_emb.data() + (prefix.size() + use_ta) * dd);

  // Prefill in chunks of 32 (low-memory/iOS Jetsam) or 128 (desktop/Android max speed).
  const size_t kPrefillChunk = s.low_memory ? 32 : 128;
  for (size_t off = 0; off < prefill_len; off += kPrefillChunk) {
    const size_t chunk = std::min(kPrefillChunk, prefill_len - off);
    decoder_steps_batch(s, prefill_emb.data() + off * dd, chunk, nullptr);
  }
  prefill_emb.release();

  s.audio_end_kv_pos = s.kv_len;
  s.has_prefilled_audio = true;
  const double t3 = prof ? now_ms() : 0.0;

  std::vector<int32_t> gen_ids;
  std::vector<ArgmaxTop3> gen_top3;
  const size_t max_toks = is_preview ? std::min<size_t>(160, t_a + 32) : 256;
  std::string text = decode_from_audio_end(s, s.mode, max_toks, &gen_ids, &gen_top3);
  s.last_preview_ids = gen_ids;
  s.last_decoded_speech_samples = s.speech_audio_samples;
  s.last_decoded_pcm_samples = trimmed_pcm_n;
  s.last_decoded_from_pause = (!is_preview || from_pause);
  s.last_decoded_context = s.context;

  if (prof) {
    const double t4 = now_ms();
    std::fprintf(
        stderr,
        "[prof %s] mel=%.1fms enc=%.1fms dec_prefill=%.1fms dec_gen=%.1fms total=%.1fms\n",
        is_preview ? "prev" : "full",
        t1 - t0,
        t2 - t1,
        t3 - t2,
        t4 - t3,
        t4 - t0);
  }
  if (s.postproc != nullptr) {
    // Pure ASR + .sypost dual-layer path: run Layer 2 directly on exact ASR-emitted BPE IDs
    // reusing s.pool (zero pthread spawn churn!) and cache BOTH strings for 0.0 ms toggle.
    s.last_verbatim = text;
    s.last_smooth = run_sypost_on_ids(m, s.postproc, gen_ids, s.pool.get());
    const std::string& emitted = (s.mode == SYASR_MODE_VERBATIM) ? s.last_verbatim : s.last_smooth;
    build_aligned_token_confs(m, gen_top3, emitted, s.last_token_confs);
    if (!is_preview || from_pause) {
      collect_sparse_nbest(s, gen_ids, gen_top3, emitted, max_toks);
    }
    if (!is_preview && s.low_memory) {
      // Both <smooth> and <verbatim> strings are already cached! Release KV & PCM immediately!
      s.kv_f16.release();
      s.kv_q8.release();
      s.kv_sc.release();
      s.kv_capacity = 0;
      s.kv_len = 0;
      s.has_prefilled_audio = false;
      purge_platform_memory();
    }
    return emitted;
  }
  if (s.mode == SYASR_MODE_VERBATIM) {
    s.last_verbatim = text;
  } else {
    s.last_smooth = text;
  }
  build_aligned_token_confs(m, gen_top3, text, s.last_token_confs);
  if (!is_preview || from_pause) {
    collect_sparse_nbest(s, gen_ids, gen_top3, text, max_toks);
  }
  return text;
}

size_t write_out_string(const std::string& src, char* out_text, size_t out_cap) {
  if (!out_text || out_cap == 0) return 0;
  const size_t copy_n = std::min(src.size(), out_cap - 1);
  if (copy_n > 0) std::memcpy(out_text, src.data(), copy_n);
  out_text[copy_n] = '\0';
  return copy_n;
}

} // namespace

// ---------------------------------------------------------------------------
// Public C API Implementation
// ---------------------------------------------------------------------------

syasr_model_t* syasr_model_open(const char* path, char* err_buf, size_t err_cap) {
  if (!path || path[0] == '\0') {
    set_err(err_buf, err_cap, "empty model path");
    return nullptr;
  }
  int fd = open(path, O_RDONLY);
  if (fd < 0) {
    set_err(err_buf, err_cap, "cannot open .syasr file");
    return nullptr;
  }
  struct stat st{};
  if (fstat(fd, &st) != 0 || st.st_size < static_cast<off_t>(kHeaderSize)) {
    close(fd);
    set_err(err_buf, err_cap, ".syasr file too small");
    return nullptr;
  }
  const size_t fsize = static_cast<size_t>(st.st_size);
  void* mapped = mmap(nullptr, fsize, PROT_READ, MAP_PRIVATE, fd, 0);
  if (mapped == MAP_FAILED) {
    close(fd);
    set_err(err_buf, err_cap, "mmap failed");
    return nullptr;
  }

  SyasrRawHeader hdr{};
  std::memcpy(&hdr, mapped, sizeof(SyasrRawHeader));
  if (std::memcmp(hdr.magic, "SYAR", 4) != 0) {
    munmap(mapped, fsize);
    close(fd);
    set_err(err_buf, err_cap, "invalid .syasr magic");
    return nullptr;
  }
  if (hdr.version != kExpectedVersion) {
    munmap(mapped, fsize);
    close(fd);
    set_err(err_buf, err_cap, "unsupported .syasr version");
    return nullptr;
  }
  auto in_bounds = [fsize](uint64_t off, uint64_t len) {
    return off <= fsize && len <= fsize - off;
  };
  if (!in_bounds(hdr.tok_off, hdr.tok_len) ||
      !in_bounds(hdr.vad_off, hdr.vad_len) ||
      !in_bounds(hdr.weights_off, hdr.weights_len) ||
      !in_bounds(hdr.index_off, hdr.index_len)) {
    munmap(mapped, fsize);
    close(fd);
    set_err(err_buf, err_cap, ".syasr section bounds invalid");
    return nullptr;
  }

  auto m = std::make_unique<syasr_model>();
  m->fd = fd;
  m->mapped = mapped;
  m->file_size = fsize;
  m->hdr = hdr;
  m->mel = std::make_unique<MelExtractor>(static_cast<int>(hdr.n_mels));

  const auto* base = static_cast<const char*>(mapped);
  std::string_view tok_sv(base + hdr.tok_off, static_cast<size_t>(hdr.tok_len));
  if (!m->tokenizer.load_from_json(tok_sv, hdr.vocab_size)) {
    set_err(err_buf, err_cap, "failed to load embedded .syasr tokenizer");
    return nullptr;
  }
  if (!parse_tensor_index(*m, err_buf, err_cap)) {
    if (err_buf && err_cap > 0 && err_buf[0] == '\0') {
      set_err(err_buf, err_cap, "incomplete .syasr tensor index");
    }
    return nullptr;
  }
  init_pos_and_rope(*m);
  return m.release();
}

void syasr_model_close(syasr_model_t* model) {
  delete model;
  purge_platform_memory();
}

int syasr_model_get_info(const syasr_model_t* model, syasr_model_info_t* out_info) {
  if (!model || !out_info) return -1;
  out_info->version = model->hdr.version;
  out_info->tier = model->hdr.tier;
  out_info->flags = model->hdr.flags;
  out_info->n_mels = model->hdr.n_mels;
  out_info->chunk_tokens = model->hdr.chunk_tokens;
  out_info->lookahead_tokens = model->hdr.lookahead_tokens;
  out_info->enc_layers = model->hdr.enc_layers;
  out_info->enc_dim = model->hdr.enc_dim;
  out_info->dec_layers = model->hdr.dec_layers;
  out_info->dec_dim = model->hdr.dec_dim;
  out_info->vocab_size = model->hdr.vocab_size;
  out_info->file_size_bytes = model->file_size;
  return 0;
}

syasr_session_t* syasr_session_create(const syasr_model_t* model, int num_threads) {
  if (!model) return nullptr;
  auto s = std::make_unique<syasr_session>();
  s->model = model;
  s->pool = std::make_unique<ThreadPool>(num_threads);
  return s.release();
}

void syasr_session_destroy(syasr_session_t* session) {
  delete session;
}

int syasr_session_begin(syasr_session_t* session, const char* context_utf8, syasr_mode_t mode) {
  if (!session) return -1;
  session->mode = mode;
  session->context = context_utf8 ? context_utf8 : "";
  session->pcm_utterance.clear();
  session->samples_since_draft = 0;
  session->cached_conv_flat.release();
  session->cached_conv_chunks = 0;
  session->cached_mel_max_log = -1e30f;
  session->speech_active = false;
  session->had_speech = false;
  session->noise_floor_init = false;
  session->silence_samples = 0;
  session->speech_samples = 0;
  session->noise_floor = 0.0020f;
  session->hp_z1 = 0.0f;
  session->hp_z2 = 0.0f;
  session->agc_gain = 1.0f;
  session->kv_len = 0;
  session->audio_end_kv_pos = 0;
  session->has_prefilled_audio = false;
  session->last_smooth.clear();
  session->last_verbatim.clear();
  session->last_ctc_draft.clear();
  session->last_preview_ids.clear();
  session->last_token_confs.clear();
  session->last_nbest.clear();
  session->last_decoded_speech_samples = 0;
  session->last_decoded_pcm_samples = 0;
  session->last_decoded_from_pause = false;
  session->speech_audio_samples = 0;
  session->last_speech_sample_pos = 0;
  session->last_decoded_context.clear();
  return 0;
}

void syasr_session_set_context(syasr_session_t* session, const char* context_utf8) {
  if (!session) return;
  session->context = context_utf8 ? context_utf8 : "";
}

void syasr_session_set_hotwords(syasr_session_t* session, const char* hotwords_csv_utf8) {
  if (!session) return;
  const std::string next = hotwords_csv_utf8 ? hotwords_csv_utf8 : "";
  if (next == session->hotword_csv_cached) return;
  rebuild_hotword_trie(*session, next);
}

int syasr_session_feed_pcm(
    syasr_session_t* session,
    const int16_t* pcm16,
    size_t num_samples,
    char* out_text,
    size_t out_cap,
    syasr_stream_result_t* out_res) {
  if (!session || !session->model || (!pcm16 && num_samples > 0)) return -1;
  if (out_text && out_cap > 0) out_text[0] = '\0';

  // 1. Cheap 75 Hz 1st-order DC/sub-bass high-pass filter (@ 16 kHz) for Mel audio, while keeping
  //    VAD RMS on zero-ringing DC-removed input so SPEECH_END timing is sample-accurate to the ms.
  constexpr float kHpR = 0.970f;
  double sum_raw = 0.0;
  std::vector<float> raw_chunk(num_samples);
  for (size_t i = 0; i < num_samples; ++i) {
    const float x = static_cast<float>(pcm16[i]) * (1.0f / 32768.0f);
    raw_chunk[i] = x;
    sum_raw += static_cast<double>(x);
  }
  const float raw_mean = num_samples > 0 ? static_cast<float>(sum_raw / static_cast<double>(num_samples)) : 0.0f;
  double sum_sq = 0.0;
  std::vector<float> chunk(num_samples);
  float prev_x = session->hp_z1;
  float prev_y = session->hp_z2;
  for (size_t i = 0; i < num_samples; ++i) {
    const float x = raw_chunk[i];
    const float x_ac = x - raw_mean;
    sum_sq += static_cast<double>(x_ac) * static_cast<double>(x_ac);
    const float y = kHpR * (prev_y + x - prev_x);
    prev_x = x;
    prev_y = y;
    chunk[i] = y;
  }
  session->hp_z1 = prev_x;
  session->hp_z2 = prev_y;
  const float rms = num_samples > 0 ? static_cast<float>(std::sqrt(sum_sq / static_cast<double>(num_samples))) : 0.0f;

  // Sample-accurate adaptive real-room energy VAD + speech-gated gentle AGC + mid-sentence pause
  // compression (evaluated in <=160 ms sub-frames so drained multi-chunk buffers keep exact timing).
  constexpr size_t kSubFrame = 2560; // 160 ms @ 16 kHz
  constexpr size_t kSpeechStartSamples = 3200; // 200 ms of speech -> SPEECH_START
  constexpr size_t kSpeechEndSamples = 10240;  // 640 ms of post-speech silence -> SPEECH_END
  constexpr size_t kMaxMidPauseKeepSamples = 8000; // Keep <= 500 ms of mid-sentence dead air
  syasr_event_kind_t event = SYASR_EVENT_NONE;
  std::vector<float> kept_chunk;
  kept_chunk.reserve(num_samples);
  size_t last_speech_in_kept = 0;
  for (size_t sub_off = 0; sub_off < num_samples; sub_off += kSubFrame) {
    const size_t sub_n = std::min(kSubFrame, num_samples - sub_off);
    double sub_mean_acc = 0.0;
    for (size_t j = 0; j < sub_n; ++j) sub_mean_acc += static_cast<double>(raw_chunk[sub_off + j]);
    const float sub_mean = static_cast<float>(sub_mean_acc / static_cast<double>(sub_n));
    double sub_sq = 0.0;
    for (size_t j = 0; j < sub_n; ++j) {
      const float v = raw_chunk[sub_off + j] - sub_mean;
      sub_sq += static_cast<double>(v) * static_cast<double>(v);
    }
    const float sub_rms = static_cast<float>(std::sqrt(sub_sq / static_cast<double>(sub_n)));
    if (!session->noise_floor_init) {
      // Cap initial floor at 0.0008 (~-62 dBFS) so speaking immediately on mic open — even softly
      // at -44 dBFS (rms ~0.006) — never locks vad_thresh above the voice and drops speech!
      session->noise_floor = std::clamp(sub_rms, 0.00010f, 0.0008f);
      session->noise_floor_init = true;
    }
    const float vad_thresh = std::max(0.00025f, session->noise_floor * 2.0f);
    const bool is_speech_sub = (sub_rms > vad_thresh);
    if (is_speech_sub) {
      session->silence_samples = 0;
      session->speech_samples += sub_n;
      session->speech_audio_samples += sub_n;
      // Gently drift noise floor upward only if steady low-level hum sits right near threshold
      if (!session->speech_active && sub_rms < 0.015f && sub_rms < session->noise_floor * 3.0f) {
        session->noise_floor = std::min(0.020f, session->noise_floor * 0.985f + sub_rms * 0.015f);
      }
      if (!session->speech_active && session->speech_samples >= kSpeechStartSamples) {
        session->speech_active = true;
        session->had_speech = true;
        event = SYASR_EVENT_SPEECH_START;
      }
    } else {
      const float alpha = (sub_rms < session->noise_floor) ? 0.30f : 0.05f;
      session->noise_floor = std::clamp(session->noise_floor * (1.0f - alpha) + sub_rms * alpha, 0.00010f, 0.020f);
      session->silence_samples += sub_n;
      if (session->speech_active && session->silence_samples >= kSpeechEndSamples) {
        session->speech_active = false;
        session->speech_samples = 0;
        event = SYASR_EVENT_SPEECH_END;
      } else if (!session->speech_active && session->silence_samples >= 4800) {
        session->speech_samples = 0;
      }
    }

    // 2. Mid-sentence excess silence compression: retain up to 500 ms of natural clause pause,
    //    skip dead air beyond 500 ms so 3s-5s thinking pauses never waste encoder frames!
    //    (Zero per-chunk dynamic gain jumps so real microphone consonant/vowel dynamics stay intact.)
    const bool keep_sub =
        (!session->had_speech) || is_speech_sub || (session->silence_samples <= kMaxMidPauseKeepSamples);
    if (keep_sub) {
      const size_t base_kept = kept_chunk.size();
      kept_chunk.resize(base_kept + sub_n);
      for (size_t j = 0; j < sub_n; ++j) {
        float v = chunk[sub_off + j];
        if (std::fabs(v) > 0.96f) {
          v = 0.96f * std::tanh(v / 0.96f);
        }
        kept_chunk[base_kept + j] = v;
      }
      if (is_speech_sub) {
        last_speech_in_kept = kept_chunk.size();
      }
    }
  }

  // Cap single utterance buffer at 30 seconds (480,000 samples) to bound memory & KV length.
  // Before speech begins, retain a generous 1.5 s rolling pre-speech lead-in (only trimming once
  // > 3.0 s of non-speech has accumulated) so quiet onsets and short bursts are NEVER clipped!
  constexpr size_t kMaxUtteranceSamples = kSampleRate * 30;
  constexpr size_t kPreSpeechKeepSamples = 24000; // 1.5 s lead-in before speech onset
  if (!session->had_speech && session->pcm_utterance.size() + kept_chunk.size() > kPreSpeechKeepSamples * 2) {
    const size_t drop = session->pcm_utterance.size() > kPreSpeechKeepSamples
                            ? (session->pcm_utterance.size() - kPreSpeechKeepSamples)
                            : 0;
    if (drop > 0) {
      session->pcm_utterance.erase(session->pcm_utterance.begin(), session->pcm_utterance.begin() + static_cast<std::ptrdiff_t>(drop));
      session->cached_conv_flat.release();
      session->cached_conv_chunks = 0;
    }
  }
  const size_t avail = session->pcm_utterance.size() < kMaxUtteranceSamples
                           ? (kMaxUtteranceSamples - session->pcm_utterance.size())
                           : 0;
  const size_t keep = std::min(kept_chunk.size(), avail);
  const size_t old_sz = session->pcm_utterance.size();
  session->pcm_utterance.resize(old_sz + keep);
  if (keep > 0) {
    std::memcpy(session->pcm_utterance.data() + old_sz, kept_chunk.data(), keep * sizeof(float));
    if (last_speech_in_kept > 0) {
      session->last_speech_sample_pos = old_sz + std::min(last_speech_in_kept, keep);
    }
  }
  if (session->speech_active) {
    session->samples_since_draft += keep;
  }

  // Emit accurate self-speculative real-decoder + .sypost previews instead of noisy Aux-CTC drafts.
  // - First preview fires after ~0.6s of speech (~0.9s utterance) for crisp visual feedback.
  // - Subsequent previews adapt interval (1.1s -> 1.6s -> 2.4s) to keep phone CPU headroom smooth.
  // - On SPEECH_END (~640 ms pause), refresh once with the full decoder while PRESERVING
  //   event = SYASR_EVENT_SPEECH_END so callers display accurate paused text without cutting off
  //   a hesitating speaker, and subsequent finish() hits the 0 ms freshness cache!
  size_t written = 0;
  const bool has_new_speech = session->speech_audio_samples > session->last_decoded_speech_samples;
  const bool has_new_audio =
      has_new_speech || (session->pcm_utterance.size() > session->last_decoded_pcm_samples + 2560);
  const size_t preview_interval =
      (session->pcm_utterance.size() < 96000) ? 17600 :   // < 6s: every 1.1s
      (session->pcm_utterance.size() < 192000) ? 25600 :  // 6..12s: every 1.6s
      38400;                                              // >= 12s: every 2.4s
  const bool want_pause_refresh =
      (event == SYASR_EVENT_SPEECH_END) &&
      has_new_audio &&
      session->pcm_utterance.size() >= 6400;
  const bool want_live_preview =
      (event != SYASR_EVENT_SPEECH_END) &&
      session->speech_active &&
      has_new_speech &&
      ((session->last_decoded_speech_samples == 0 &&
        session->speech_audio_samples >= 9600 &&
        session->pcm_utterance.size() >= 14400) ||
       (session->last_decoded_speech_samples > 0 &&
        session->samples_since_draft >= preview_interval));

  if ((want_pause_refresh || want_live_preview) && session->model->weights.complete) {
    session->samples_since_draft = 0;
    std::string draft = run_full_utterance_decode(*session, /*is_preview=*/true, /*from_pause=*/want_pause_refresh);
    if (session->low_memory) {
      // Keep cached transcripts, speculative prefix IDs, and Conv2D chunk cache,
      // while returning temporary decoder KV pages to XNU immediately.
      session->kv_f16.release();
      session->kv_q8.release();
      session->kv_sc.release();
      session->kv_capacity = 0;
      session->kv_len = 0;
      session->has_prefilled_audio = false;
      purge_platform_memory();
    }
    if (!draft.empty()) {
      written = write_out_string(draft, out_text, out_cap);
      if (event == SYASR_EVENT_NONE) {
        event = SYASR_EVENT_PARTIAL_DRAFT;
      }
    }
  }

  if (out_res) {
    out_res->kind = event;
    out_res->rms_level = std::min(1.0f, rms * 5.0f);
    out_res->vad_active = session->speech_active ? 1 : 0;
    out_res->text_len = written;
  }
  return 0;
}

int syasr_session_finish(
    syasr_session_t* session,
    char* out_text,
    size_t out_cap,
    size_t* out_len) {
  if (!session || !session->model) return -1;
  if (out_text && out_cap > 0) out_text[0] = '\0';
  std::string text = run_full_utterance_decode(*session);
  const size_t len = write_out_string(text, out_text, out_cap);
  if (out_len) *out_len = len;
  return 0;
}

int syasr_session_rerun_mode(
    syasr_session_t* session,
    syasr_mode_t new_mode,
    char* out_text,
    size_t out_cap,
    size_t* out_len) {
  if (!session || !session->model) return -1;
  session->mode = new_mode;
  const std::string& cached = (new_mode == SYASR_MODE_VERBATIM) ? session->last_verbatim : session->last_smooth;
  std::string result;
  if (!cached.empty()) {
    result = cached;
  } else if (session->has_prefilled_audio) {
    // True KV-cache pointer rollback: zero audio re-encoding!
    result = decode_from_audio_end(*session, new_mode);
    if (new_mode == SYASR_MODE_VERBATIM) session->last_verbatim = result;
    else session->last_smooth = result;
  } else {
    result = run_full_utterance_decode(*session);
  }
  const size_t len = write_out_string(result, out_text, out_cap);
  if (out_len) *out_len = len;
  return 0;
}

void syasr_session_trim_memory(syasr_session_t* session) {
  if (!session) return;
  session->pcm_utterance.clear();
  session->pcm_utterance.shrink_to_fit();
  session->cached_conv_flat.release();
  session->cached_conv_chunks = 0;
  session->cached_mel_max_log = -1e30f;
  session->kv_f16.release();
  session->kv_q8.release();
  session->kv_sc.release();
  session->kv_capacity = 0;
  session->kv_len = 0;
  session->audio_end_kv_pos = 0;
  session->has_prefilled_audio = false;
  session->last_smooth.clear();
  session->last_smooth.shrink_to_fit();
  session->last_verbatim.clear();
  session->last_verbatim.shrink_to_fit();
  session->last_ctc_draft.clear();
  session->last_ctc_draft.shrink_to_fit();
  session->last_preview_ids.clear();
  session->last_preview_ids.shrink_to_fit();
  session->last_token_confs.clear();
  session->last_token_confs.shrink_to_fit();
  session->last_nbest.clear();
  session->last_nbest.shrink_to_fit();
  session->last_decoded_speech_samples = 0;
  session->last_decoded_pcm_samples = 0;
  session->last_decoded_from_pause = false;
  session->speech_audio_samples = 0;
  session->last_speech_sample_pos = 0;
  session->last_decoded_context.clear();
  session->last_decoded_context.shrink_to_fit();
  if (session->model && session->model->mapped != MAP_FAILED && session->model->mapped != nullptr) {
    madvise(session->model->mapped, session->model->file_size, MADV_DONTNEED);
  }
  purge_platform_memory();
}

void syasr_session_set_low_memory(syasr_session_t* session, int enabled) {
  if (!session) return;
  const bool want = (enabled != 0);
  if (session->low_memory != want) {
    session->low_memory = want;
    // Drop existing KV allocation so next utterance/step allocates in the requested KV format.
    session->kv_f16.release();
    session->kv_q8.release();
    session->kv_sc.release();
    session->kv_capacity = 0;
    session->kv_len = 0;
    session->has_prefilled_audio = false;
    purge_platform_memory();
  }
}

uint64_t syasr_get_process_footprint_bytes(void) {
  return query_process_footprint_bytes();
}

// ---------------------------------------------------------------------------
// Zero-Hallucination Dual-Layer Post-Processor (.sypost v1 + Layer 1 C++20 Rules)
// ---------------------------------------------------------------------------

namespace {

constexpr size_t kSypostHeaderSize = 128;

#pragma pack(push, 1)
struct SypostRawHeader {
  char magic[4];
  uint32_t version;
  uint32_t vocab_size;
  uint32_t embed_dim;
  uint32_t d_model;
  uint32_t n_layers;
  uint32_t n_heads;
  uint32_t ffn_dim;
  uint32_t num_classes;
  float rope_theta;
  float rms_norm_eps;
  uint64_t weights_off;
  uint64_t weights_len;
  uint64_t index_off;
  uint64_t index_len;
};
#pragma pack(pop)

static_assert(sizeof(SypostRawHeader) <= kSypostHeaderSize, "SypostRawHeader exceeds 128 bytes");

struct SypostLayerWeights {
  TensorView in_norm_w;
  TensorView q_w, k_w, v_w, o_w;
  TensorView post_norm_w;
  TensorView gate_w, up_w, down_w;
};

// Conservative, zero-hallucination Chinese spoken-number ITN for Layer 1 (<0.02 ms):
//   - 4-digit years: "二零二六年" -> "2026年", "一九九八年" -> "1998年"
//   - Percentages: "百分之九十六点五" -> "96.5%", "百分之八十" -> "80%"
//   - Decimals: "三点二" -> "3.2", "零点五" -> "0.5" (strictly excludes "一点儿"/"两点钟")
//   - Multi-digit quantities & clock/date numbers before explicit unit suffixes ("三百五十块" -> "350块",
//     "三千五百" -> "3500", "一百二十个" -> "120个", "五月三号" -> "5月3号", "下午三点" -> "下午3点")
//   - Strictly preserves idioms ("一个人", "一会儿", "一般", "一起", "两回事", "三心二意").
std::string apply_chinese_itn(const std::string& input) {
  auto zh_digit = [](const std::string& cp) -> int {
    if (cp == "零" || cp == "〇") return 0;
    if (cp == "一") return 1;
    if (cp == "二" || cp == "两" || cp == "兩") return 2;
    if (cp == "三") return 3;
    if (cp == "四") return 4;
    if (cp == "五") return 5;
    if (cp == "六") return 6;
    if (cp == "七") return 7;
    if (cp == "八") return 8;
    if (cp == "九") return 9;
    return -1;
  };
  auto is_num_cp = [&](const std::string& cp) -> bool {
    return zh_digit(cp) >= 0 || cp == "十" || cp == "百" || cp == "千";
  };
  auto parse_zh_int = [&](const std::vector<std::string>& cps, size_t lo, size_t hi, int64_t& out_val) -> bool {
    if (lo >= hi || hi - lo > 18) return false;
    int64_t total = 0;
    int64_t cur = 0;
    bool has_unit = false;
    for (size_t k = lo; k < hi; ++k) {
      int d = zh_digit(cps[k]);
      if (d >= 0) {
        // Adjacent nonzero digits often express an approximate range. Never
        // turn "两三天" into 23 days or silently drop the first digit of "五六百".
        if (d && cur) return false;
        cur = d;
      } else if (cps[k] == "十") {
        has_unit = true;
        total += (cur == 0 && k == lo ? 1 : cur) * 10;
        cur = 0;
      } else if (cps[k] == "百") {
        has_unit = true;
        total += (cur == 0 ? 1 : cur) * 100;
        cur = 0;
      } else if (cps[k] == "千") {
        has_unit = true;
        total += (cur == 0 ? 1 : cur) * 1000;
        cur = 0;
      } else {
        return false;
      }
    }
    if (cur > 0 && hi - lo >= 2) {
      const std::string& prev = cps[hi - 2];
      if (prev == "千") cur *= 100;
      else if (prev == "百") cur *= 10;
    }
    total += cur;
    if (!has_unit && (hi - lo) >= 2) {
      int64_t seq = 0;
      for (size_t k = lo; k < hi; ++k) {
        int d = zh_digit(cps[k]);
        if (d < 0) return false;
        seq = seq * 10 + d;
      }
      total = seq;
    }
    out_val = total;
    return true;
  };
  auto is_measure_suffix = [](const std::string& cp) -> bool {
    static const char* kUnits[] = {
        "个", "個", "块", "塊", "元", "米", "厘", "毫", "公", "斤", "克", "吨", "度",
        "岁", "歲", "天", "月", "号", "號", "日", "年", "分", "秒", "倍", "名", "人",
        "家", "台", "部", "辆", "輛", "间", "間", "套", "份", "箱", "瓶", "杯", "碗",
        "张", "張", "页", "頁", "条", "條", "次", "遍", "码", "碼", "万", "萬", "亿", "億",
    };
    for (const char* u : kUnits) {
      if (cp == u) return true;
    }
    return false;
  };
  auto is_time_prefix = [](const std::string& cp) -> bool {
    return cp == "上" || cp == "下" || cp == "中" || cp == "晚" || cp == "早" || cp == "午" || cp == "晨" || cp == "明" || cp == "今" || cp == "后" || cp == "後" || cp == "天";
  };

  std::vector<std::string> cps;
  for (size_t i = 0; i < input.size();) {
    unsigned char c = static_cast<unsigned char>(input[i]);
    size_t len = (c < 0x80) ? 1 : ((c & 0xE0) == 0xC0 ? 2 : ((c & 0xF0) == 0xE0 ? 3 : 4));
    if (i + len > input.size()) len = input.size() - i;
    cps.emplace_back(input.substr(i, len));
    i += len;
  }

  std::string out;
  out.reserve(input.size());
  auto literal = [&](size_t from, size_t to) {
    for (size_t k = from; k < to; ++k) out += cps[k];
  };
  for (size_t i = 0; i < cps.size();) {
    if (i + 3 < cps.size() && cps[i] == "百" && cps[i + 1] == "分" && cps[i + 2] == "之" && is_num_cp(cps[i + 3])) {
      size_t j = i + 3;
      while (j < cps.size() && is_num_cp(cps[j])) ++j;
      int64_t iv = 0;
      if (parse_zh_int(cps, i + 3, j, iv)) {
        std::string frac;
        size_t end_j = j;
        if (j + 1 < cps.size() && cps[j] == "点" && zh_digit(cps[j + 1]) >= 0) {
          size_t fk = j + 1;
          while (fk < cps.size() && zh_digit(cps[fk]) >= 0) {
            frac += static_cast<char>('0' + zh_digit(cps[fk]));
            ++fk;
          }
          end_j = fk;
        }
        out += std::to_string(iv);
        if (!frac.empty()) {
          out += '.';
          out += frac;
        }
        out += '%';
        i = end_j;
        continue;
      }
      literal(i, j);
      i = j;
      continue;
    }

    if (i + 4 < cps.size() && (cps[i] == "一" || cps[i] == "二") && cps[i + 4] == "年") {
      int d0 = zh_digit(cps[i]), d1 = zh_digit(cps[i + 1]), d2 = zh_digit(cps[i + 2]), d3 = zh_digit(cps[i + 3]);
      if (d0 >= 1 && d1 >= 0 && d2 >= 0 && d3 >= 0) {
        out += static_cast<char>('0' + d0);
        out += static_cast<char>('0' + d1);
        out += static_cast<char>('0' + d2);
        out += static_cast<char>('0' + d3);
        out += "年";
        i += 5;
        continue;
      }
    }

    if (is_num_cp(cps[i])) {
      size_t j = i;
      while (j < cps.size() && is_num_cp(cps[j])) ++j;
      int64_t iv = 0;
      // "百度", "千万别", "几百块" and "十分感谢" are words, "十分之一" is a fraction. None of
      // them states an exact quantity.
      const auto next = [&](size_t k) { return k < cps.size() ? std::string_view(cps[k]) : std::string_view(); };
      const auto before = i ? std::string_view(cps[i - 1]) : std::string_view();
      const bool wordy = cps[i] == "百" || cps[i] == "千" || before == "几" || before == "幾" ||
                         before == "数" || before == "數" ||
                         (next(j) == "分" && (next(j + 1) == "之" ||
                                              (j == i + 1 && cps[i] == "十" && next(j + 1) != "钟" &&
                                               next(j + 1) != "鐘")));
      // Decide the whole expression before converting any suffix in isolation.
      if (wordy || !parse_zh_int(cps, i, j, iv)) {
        literal(i, j);
        i = j;
        continue;
      }
      if (j < cps.size() && cps[j] == "点") {
        const size_t from = j + 1;
        size_t end = from;
        bool units = false;
        while (end < cps.size() && is_num_cp(cps[end])) {
          units |= zh_digit(cps[end]) < 0;
          ++end;
        }
        const std::string_view suffix = end < cps.size() ? std::string_view(cps[end]) : std::string_view();
        const bool quarter = end == from + 1 && suffix == "刻" && (cps[from] == "一" || cps[from] == "三");
        const bool half = end == from && suffix == "半";
        const bool period = i && is_time_prefix(cps[i - 1]) &&
                            (end == cps.size() || !is_measure_suffix(cps[end]) || suffix == "分");
        // "三十分" is a minute field. Reading its first digit as a decimal
        // would leave the remaining unit to be converted a second time.
        if (iv <= 24 && (quarter || half || period || units || (suffix == "分" && end > from + 1))) {
          int64_t minute = 0;
          if (quarter || half || end == from) {
            out += std::to_string(iv) + "点";
            literal(from, end);
          } else if (parse_zh_int(cps, from, end, minute) && minute < 60) {
            out += std::to_string(iv) + "点";
            if (minute < 10 && end > from + 1 && zh_digit(cps[from]) == 0) out += '0';
            out += std::to_string(minute);
          } else {
            literal(i, end);
          }
        } else if (units || end == from || suffix == "分" || suffix == "钟" || suffix == "鐘" ||
                   (end == from + 1 && (suffix == "滴" || suffix == "线" || suffix == "点"))) {
          literal(i, end);
        } else {
          out += std::to_string(iv) + ".";
          for (size_t k = from; k < end; ++k) out += static_cast<char>('0' + zh_digit(cps[k]));
        }
        i = end;
        continue;
      }
      const bool has_big_unit = [&]() {
        for (size_t k = i; k < j; ++k) {
          if (cps[k] == "百" || cps[k] == "千") return true;
        }
        return false;
      }();
      const bool after_wan = (i > 0 && (cps[i - 1] == "万" || cps[i - 1] == "萬"));
      const bool idiom_wan =
          (j + 2 < cps.size() && (cps[j] == "万" || cps[j] == "萬") &&
           (cps[j + 1] == "八" || cps[j + 1] == "九") && cps[j + 2] == "千");
      const bool followed_by_measure = (j < cps.size() && is_measure_suffix(cps[j]));
      const bool is_typhoon_signal =
          (j + 1 < cps.size() && (cps[j] == "号" || cps[j] == "號") &&
           (cps[j + 1] == "风" || cps[j + 1] == "風"));
      const bool is_date_unit =
          (j < cps.size() && !is_typhoon_signal &&
           (cps[j] == "月" || cps[j] == "号" || cps[j] == "號" || cps[j] == "日"));
      const bool safe_single_qty =
          (j - i == 1 && iv >= 3 && iv <= 9 && followed_by_measure && !is_typhoon_signal &&
           !(j + 1 < cps.size() && cps[j] == "个" && cps[j + 1] == "人"));
      if (idiom_wan || after_wan) {
        literal(i, j);
        i = j;
        continue;
      }
      if ((has_big_unit && followed_by_measure) || (iv >= 10 && followed_by_measure && !is_typhoon_signal) ||
          (is_date_unit && iv >= 1 && iv <= 31) || safe_single_qty) {
        out += std::to_string(iv);
        i = j;
        continue;
      }
    }

    out += cps[i];
    ++i;
  }
  return out;
}

// Layer 1 deterministic UTF-8 fast cleaner (<0.05 ms, 0 MB, conservative & zero-hallucination):
//   - Collapses immediate 1..3-char CJK stutters (e.g. "我我我想" -> "我想", "你帮我你帮我" -> "你帮我")
//   - Collapses immediate repeated ASCII words (e.g. "I I I think" -> "I think")
//   - Strips safe clause-initial pure hesitation fillers followed by comma/pause
//   - Cleans orphaned/duplicate punctuation & post-deletion English sentence capitalization
//   - Conservative zero-hallucination Chinese spoken-number ITN ("百分之九十六点五" -> "96.5%")
std::string apply_layer1_rules(std::string_view input) {
  std::string s(input);
  while (!s.empty() && (s.front() == ' ' || s.front() == '\t')) s.erase(s.begin());
  while (!s.empty() && (s.back() == ' ' || s.back() == '\t')) s.pop_back();
  if (s.empty()) return s;

  static const char* kLeadFillers[] = {
      "嗯，", "呃，", "啊，", "额，", "那个，", "就是说，", "其实吧，", "然后呢，", "怎么说呢，",
      "嗯、", "呃、", "啊、", "嗯,", "呃,", "Um, ", "Uh, ", "Er, ", "Ah, ", "um, ", "uh, ",
  };
  bool changed = true;
  while (changed) {
    changed = false;
    for (const char* f : kLeadFillers) {
      const size_t flen = std::strlen(f);
      if (s.size() > flen && s.compare(0, flen, f) == 0) {
        s.erase(0, flen);
        while (!s.empty() && s.front() == ' ') s.erase(s.begin());
        changed = true;
        break;
      }
    }
  }

  // Collapse immediate repeated ASCII words (case-insensitive, e.g. "I I think" -> "I think")
  {
    std::string out_w;
    out_w.reserve(s.size());
    std::string prev_word_lo;
    for (size_t i = 0; i < s.size();) {
      unsigned char c = static_cast<unsigned char>(s[i]);
      if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z')) {
        size_t j = i;
        while (j < s.size()) {
          unsigned char cj = static_cast<unsigned char>(s[j]);
          if ((cj >= 'A' && cj <= 'Z') || (cj >= 'a' && cj <= 'z') || cj == '\'') ++j;
          else break;
        }
        std::string w = s.substr(i, j - i);
        std::string wlo = w;
        for (char& ch : wlo) {
          if (ch >= 'A' && ch <= 'Z') ch = static_cast<char>(ch - 'A' + 'a');
        }
        if (!prev_word_lo.empty() && wlo == prev_word_lo && !out_w.empty() && out_w.back() == ' ') {
          out_w.pop_back();
        } else {
          out_w += w;
          prev_word_lo = wlo;
        }
        i = j;
      } else {
        if (c != ' ') prev_word_lo.clear();
        out_w.push_back(s[i]);
        ++i;
      }
    }
    s = std::move(out_w);
  }

  std::vector<std::string> cps;
  for (size_t i = 0; i < s.size();) {
    unsigned char c = static_cast<unsigned char>(s[i]);
    size_t len = (c < 0x80) ? 1 : ((c & 0xE0) == 0xC0 ? 2 : ((c & 0xF0) == 0xE0 ? 3 : 4));
    if (i + len > s.size()) len = s.size() - i;
    cps.emplace_back(s.substr(i, len));
    i += len;
  }
  auto is_cjk_cp = [](const std::string& cp) -> bool {
    if (cp.size() != 3) return false;
    const uint32_t v = ((static_cast<uint32_t>(static_cast<unsigned char>(cp[0])) & 0x0Fu) << 12) |
                       ((static_cast<uint32_t>(static_cast<unsigned char>(cp[1])) & 0x3Fu) << 6) |
                       (static_cast<uint32_t>(static_cast<unsigned char>(cp[2])) & 0x3Fu);
    return (v >= 0x4E00u && v <= 0x9FFFu);
  };
  std::vector<std::string> out_cps;
  out_cps.reserve(cps.size());
  for (size_t i = 0; i < cps.size();) {
    if (is_cjk_cp(cps[i]) && i + 2 < cps.size() && cps[i] == cps[i + 1] && cps[i] == cps[i + 2]) {
      out_cps.push_back(cps[i]);
      const std::string& ch = cps[i];
      while (i < cps.size() && cps[i] == ch) ++i;
      continue;
    }
    bool collapsed_phrase = false;
    for (size_t span = 4; span >= 2; --span) {
      if (i + 2 * span <= cps.size() && is_cjk_cp(cps[i])) {
        bool eq = true;
        for (size_t k = 0; k < span; ++k) {
          if (cps[i + k] != cps[i + span + k] || !is_cjk_cp(cps[i + k])) {
            eq = false;
            break;
          }
        }
        if (eq) {
          for (size_t k = 0; k < span; ++k) out_cps.push_back(cps[i + k]);
          i += 2 * span;
          collapsed_phrase = true;
          break;
        }
      }
    }
    if (!collapsed_phrase) {
      out_cps.push_back(cps[i]);
      ++i;
    }
  }
  std::string res;
  res.reserve(s.size());
  for (const auto& cp : out_cps) res += cp;

  auto replace_all = [](std::string& str, const char* from, const char* to) {
    const size_t fl = std::strlen(from);
    const size_t tl = std::strlen(to);
    size_t pos = 0;
    while ((pos = str.find(from, pos)) != std::string::npos) {
      str.replace(pos, fl, to, tl);
      if (tl == 0 || pos >= str.size()) continue;
    }
  };
  replace_all(res, "，，", "，");
  replace_all(res, "，。", "。");
  replace_all(res, "，？", "？");
  replace_all(res, "，！", "！");
  replace_all(res, "  ", " ");
  replace_all(res, " ,", ",");
  replace_all(res, " .", ".");
  replace_all(res, " ?", "?");
  while (res.size() >= 3 && (res.compare(0, 3, "，") == 0 || res.compare(0, 3, "、") == 0 || res.compare(0, 3, "。") == 0)) {
    res.erase(0, 3);
  }
  while (!res.empty() && (res.front() == ',' || res.front() == ' ' || res.front() == '.')) res.erase(res.begin());
  while (!res.empty() && res.back() == ' ') res.pop_back();

  if (!res.empty() && res[0] >= 'a' && res[0] <= 'z') {
    res[0] = static_cast<char>(res[0] - 'a' + 'A');
  }
  res = apply_chinese_itn(res);
  return res;
}

} // namespace

struct syasr_postproc {
  int fd = -1;
  void* mapped = MAP_FAILED;
  size_t file_size = 0;
  SypostRawHeader hdr{};
  std::span<const uint32_t> codepoints;
  TensorView embed_tokens;
  TensorView embed_proj;
  std::vector<SypostLayerWeights> layers;
  TensorView final_norm_w;
  TensorView head_w, head_b;
  std::vector<float> rope_cos;
  std::vector<float> rope_sin;
  static constexpr size_t kMaxPostSeq = 512;

  ~syasr_postproc() {
    if (mapped != MAP_FAILED && mapped != nullptr) munmap(mapped, file_size);
    if (fd >= 0) close(fd);
  }
};

syasr_postproc_t* syasr_postproc_open(const char* path, char* err_buf, size_t err_cap) {
  if (!path || path[0] == '\0') {
    set_err(err_buf, err_cap, "empty .sypost path");
    return nullptr;
  }
  int fd = open(path, O_RDONLY);
  if (fd < 0) {
    set_err(err_buf, err_cap, "cannot open .sypost file");
    return nullptr;
  }
  struct stat st{};
  if (fstat(fd, &st) != 0 || st.st_size < static_cast<off_t>(kSypostHeaderSize)) {
    close(fd);
    set_err(err_buf, err_cap, ".sypost file too small");
    return nullptr;
  }
  const size_t fsize = static_cast<size_t>(st.st_size);
  void* mapped = mmap(nullptr, fsize, PROT_READ, MAP_PRIVATE, fd, 0);
  if (mapped == MAP_FAILED) {
    close(fd);
    set_err(err_buf, err_cap, "mmap failed for .sypost");
    return nullptr;
  }
  SypostRawHeader hdr{};
  std::memcpy(&hdr, mapped, sizeof(SypostRawHeader));
  if (std::memcmp(hdr.magic, "SYPT", 4) != 0 || (hdr.version != 1 && hdr.version != 2)) {
    munmap(mapped, fsize);
    close(fd);
    set_err(err_buf, err_cap, "invalid .sypost magic/version");
    return nullptr;
  }
  const size_t table_bytes = hdr.version == 2 ? sizeof(uint32_t) * size_t(hdr.vocab_size) : 0;
  if (hdr.vocab_size < 2 || hdr.vocab_size > 0x110000 ||
      !hdr.n_layers || hdr.n_layers > 64 || !hdr.n_heads || !hdr.d_model || hdr.d_model > 4096 ||
      hdr.n_heads > hdr.d_model || hdr.d_model % (2 * hdr.n_heads) != 0 ||
      !hdr.embed_dim || hdr.embed_dim > 4096 || !hdr.ffn_dim || hdr.ffn_dim > 16384 ||
      !(hdr.rope_theta > 0) || !(hdr.rms_norm_eps > 0) ||
      (hdr.version == 2 ? hdr.num_classes != 6 : (hdr.num_classes < 2 || hdr.num_classes > 3)) ||
      hdr.weights_off < kSypostHeaderSize + table_bytes || hdr.weights_off > fsize ||
      hdr.weights_len > fsize - hdr.weights_off || hdr.index_off < hdr.weights_off + hdr.weights_len ||
      hdr.index_off > fsize || hdr.index_len > fsize - hdr.index_off) {
    munmap(mapped, fsize);
    close(fd);
    set_err(err_buf, err_cap, "invalid .sypost geometry or file bounds");
    return nullptr;
  }
  auto pp = std::make_unique<syasr_postproc>();
  pp->fd = fd;
  pp->mapped = mapped;
  pp->file_size = fsize;
  pp->hdr = hdr;

  const auto* base = static_cast<const uint8_t*>(mapped);
  if (hdr.version == 2) {
    pp->codepoints = {reinterpret_cast<const uint32_t*>(base + kSypostHeaderSize), hdr.vocab_size};
    const auto table = pp->codepoints;
    if (table[0] != 0 || table[1] != 1 || table.back() > 0x10ffff ||
        std::adjacent_find(table.begin(), table.end(), std::greater_equal<uint32_t>()) != table.end()) {
      set_err(err_buf, err_cap, "invalid .sypost character table");
      return nullptr;
    }
  }
  std::string_view sv(reinterpret_cast<const char*>(base + hdr.index_off), static_cast<size_t>(hdr.index_len));
  JsonVal root;
  JsonParser parser(sv);
  if (!parser.parse(root) || root.kind != JsonVal::Obj) {
    set_err(err_buf, err_cap, "failed to parse .sypost tensor index");
    return nullptr;
  }
  std::unordered_map<std::string, TensorView> tmap;
  for (const auto& kv : root.obj) {
    const JsonVal& v = kv.second;
    const JsonVal* off = v.get("offset");
    const JsonVal* nb = v.get("nbytes");
    const JsonVal* dt = v.get("dtype");
    const JsonVal* sh = v.get("shape");
    if (!off || !nb || !dt || !sh || sh->kind != JsonVal::Arr || sh->arr.size() > 2 ||
        off->kind != JsonVal::Num || nb->kind != JsonVal::Num ||
        !(off->num >= hdr.weights_off && off->num < hdr.weights_off + hdr.weights_len) ||
        !(nb->num > 0 && nb->num <= hdr.weights_off + hdr.weights_len - off->num) ||
        std::fmod(off->num, sizeof(float)) || std::floor(nb->num) != nb->num) continue;
    TensorView tv;
    tv.data = base + static_cast<size_t>(off->num);
    tv.nbytes = static_cast<size_t>(nb->num);
    if (dt->str == "q8_row") tv.dtype = TensorDtype::Q8Row;
    else if (dt->str == "f32") tv.dtype = TensorDtype::F32;
    for (const auto& d : sh->arr) {
      if (d.kind != JsonVal::Num || !(d.num >= 1 && d.num <= 0x110000) || std::floor(d.num) != d.num) {
        set_err(err_buf, err_cap, "invalid .sypost tensor shape");
        return nullptr;
      }
      tv.shape.push_back(static_cast<size_t>(d.num));
    }
    tmap.emplace(kv.first, std::move(tv));
  }
  bool complete = true;
  auto lookup = [&](const std::string& k, size_t rows, size_t cols = 0, bool q8 = true) -> TensorView {
    auto it = tmap.find(k);
    const auto dtype = cols && q8 ? TensorDtype::Q8Row : TensorDtype::F32;
    const size_t stride = dtype == TensorDtype::Q8Row ? cols + sizeof(float)
                                                      : std::max<size_t>(1, cols) * sizeof(float);
    if (it == tmap.end() || it->second.dtype != dtype || it->second.nbytes != rows * stride ||
        it->second.shape.size() != (cols ? 2u : 1u) || it->second.shape[0] != rows ||
        (cols && it->second.shape[1] != cols)) {
      complete = false;
      return {};
    }
    return std::move(it->second);
  };
  const auto width = hdr.d_model;
  pp->embed_tokens = lookup("embed_tokens.weight", hdr.vocab_size, hdr.embed_dim);
  pp->embed_proj = lookup("embed_proj.weight", width, hdr.embed_dim);
  pp->final_norm_w = lookup("norm.weight", width);
  pp->head_w = lookup("head.weight", hdr.num_classes, width, false);
  pp->head_b = lookup("head.bias", hdr.num_classes);
  pp->layers.resize(hdr.n_layers);
  for (uint32_t i = 0; i < hdr.n_layers; ++i) {
    std::string p = "layers." + std::to_string(i) + ".";
    auto& L = pp->layers[i];
    L.in_norm_w = lookup(p + "in_norm.weight", width);
    L.q_w = lookup(p + "q_proj.weight", width, width);
    L.k_w = lookup(p + "k_proj.weight", width, width);
    L.v_w = lookup(p + "v_proj.weight", width, width);
    L.o_w = lookup(p + "o_proj.weight", width, width);
    L.post_norm_w = lookup(p + "post_norm.weight", width);
    L.gate_w = lookup(p + "gate_proj.weight", hdr.ffn_dim, width);
    L.up_w = lookup(p + "up_proj.weight", hdr.ffn_dim, width);
    L.down_w = lookup(p + "down_proj.weight", width, hdr.ffn_dim);
  }
  if (!complete) {
    set_err(err_buf, err_cap, "incomplete .sypost tensor table");
    return nullptr;
  }

  const size_t hd = hdr.d_model / std::max<uint32_t>(1, hdr.n_heads);
  const size_t hd2 = hd / 2;
  pp->rope_cos.assign(syasr_postproc::kMaxPostSeq * hd2, 0.0f);
  pp->rope_sin.assign(syasr_postproc::kMaxPostSeq * hd2, 0.0f);
  for (size_t i = 0; i < hd2; ++i) {
    const float inv_f = 1.0f / std::pow(hdr.rope_theta, static_cast<float>(2 * i) / static_cast<float>(hd));
    for (size_t pos = 0; pos < syasr_postproc::kMaxPostSeq; ++pos) {
      const float ang = static_cast<float>(pos) * inv_f;
      pp->rope_cos[pos * hd2 + i] = std::cos(ang);
      pp->rope_sin[pos * hd2 + i] = std::sin(ang);
    }
  }
  return pp.release();
}

void syasr_postproc_close(syasr_postproc_t* pp) {
  delete pp;
  purge_platform_memory();
}

int syasr_session_set_postproc(syasr_session_t* session, const syasr_postproc_t* pp) {
  if (!session) return -1;
  session->postproc = pp;
  return 0;
}

namespace {

std::vector<float> post_logits(const syasr_postproc* pp, std::span<const int32_t> ids,
                               ThreadPool* ext_pool) {
  const size_t T = ids.size();
  const size_t ed = pp->hdr.embed_dim;
  const size_t d = pp->hdr.d_model;
  const size_t n_heads = pp->hdr.n_heads;
  const size_t hd = d / n_heads;
  const size_t hd2 = hd / 2;
  const size_t ffn = pp->hdr.ffn_dim;
  const float eps = pp->hdr.rms_norm_eps;
  const float attn_scale = 1.0f / std::sqrt(static_cast<float>(hd));

  std::unique_ptr<ThreadPool> owned_pool;
  ThreadPool* pool_ptr = ext_pool;
  if (!pool_ptr) {
    owned_pool = std::make_unique<ThreadPool>(1);
    pool_ptr = owned_pool.get();
  }
  ThreadPool& pool = *pool_ptr;
  std::vector<float> emb_in(T * ed, 0.0f);
  for (size_t t = 0; t < T; ++t) {
    embed_lookup(pp->embed_tokens, ids[t], emb_in.data() + t * ed);
  }
  std::vector<float> x(T * d, 0.0f);
  linear_batch(pp->embed_proj, nullptr, emb_in.data(), x.data(), T, pool);

  std::vector<float> h(T * d), q(T * d), k(T * d), v(T * d), ctx(T * d), proj(T * d), gate(T * ffn), up(T * ffn);
  for (size_t li = 0; li < pp->hdr.n_layers; ++li) {
    const auto& L = pp->layers[li];
    for (size_t t = 0; t < T; ++t) {
      rms_norm(x.data() + t * d, L.in_norm_w.f32(), h.data() + t * d, d, eps);
    }
    linear_batch(L.q_w, nullptr, h.data(), q.data(), T, pool);
    linear_batch(L.k_w, nullptr, h.data(), k.data(), T, pool);
    linear_batch(L.v_w, nullptr, h.data(), v.data(), T, pool);

    for (size_t t = 0; t < T; ++t) {
      const float* cp = pp->rope_cos.data() + t * hd2;
      const float* sp = pp->rope_sin.data() + t * hd2;
      for (size_t hh = 0; hh < n_heads; ++hh) {
        float* qh = q.data() + t * d + hh * hd;
        float* kh = k.data() + t * d + hh * hd;
        for (size_t i = 0; i < hd2; ++i) {
          float q1 = qh[i], q2 = qh[i + hd2];
          qh[i] = q1 * cp[i] - q2 * sp[i];
          qh[i + hd2] = q2 * cp[i] + q1 * sp[i];
          float k1 = kh[i], k2 = kh[i + hd2];
          kh[i] = k1 * cp[i] - k2 * sp[i];
          kh[i + hd2] = k2 * cp[i] + k1 * sp[i];
        }
      }
    }

    pool.parallel_for(T, [&](size_t t0, size_t t1) {
      std::vector<float> scores(T);
      for (size_t t = t0; t < t1; ++t) {
        for (size_t hh = 0; hh < n_heads; ++hh) {
          const float* qh = q.data() + t * d + hh * hd;
          float max_s = -1e30f;
          for (size_t j = 0; j < T; ++j) {
            float sc = dot_f32(qh, k.data() + j * d + hh * hd, hd) * attn_scale;
            scores[j] = sc;
            if (sc > max_s) max_s = sc;
          }
          float sum_e = 0.0f;
          for (size_t j = 0; j < T; ++j) {
            scores[j] = std::exp(scores[j] - max_s);
            sum_e += scores[j];
          }
          const float inv_e = 1.0f / std::max(sum_e, 1e-12f);
          float* out_h = ctx.data() + t * d + hh * hd;
          std::memset(out_h, 0, hd * sizeof(float));
          for (size_t j = 0; j < T; ++j) {
            const float p = scores[j] * inv_e;
            const float* vh = v.data() + j * d + hh * hd;
            for (size_t j2 = 0; j2 < hd; ++j2) out_h[j2] += p * vh[j2];
          }
        }
      }
    });

    linear_batch(L.o_w, nullptr, ctx.data(), proj.data(), T, pool);
    for (size_t i = 0; i < T * d; ++i) x[i] += proj[i];

    for (size_t t = 0; t < T; ++t) {
      rms_norm(x.data() + t * d, L.post_norm_w.f32(), h.data() + t * d, d, eps);
    }
    linear_batch(L.gate_w, nullptr, h.data(), gate.data(), T, pool);
    linear_batch(L.up_w, nullptr, h.data(), up.data(), T, pool);
    for (size_t i = 0; i < T * ffn; ++i) gate[i] = silu_fn(gate[i]) * up[i];
    linear_batch(L.down_w, nullptr, gate.data(), proj.data(), T, pool);
    for (size_t i = 0; i < T * d; ++i) x[i] += proj[i];
  }

  for (size_t t = 0; t < T; ++t) {
    rms_norm(x.data() + t * d, pp->final_norm_w.f32(), h.data() + t * d, d, eps);
  }
  const size_t nc = pp->hdr.num_classes;
  std::vector<float> logits(T * nc, 0.0f);
  linear_batch(pp->head_w, &pp->head_b, h.data(), logits.data(), T, pool);
  return logits;
}

// An apology or an explanation after a name does not retract the name.
// Only accept a parallel replacement that fits the same grammatical slot.
struct RepairSpan {
  size_t keep = 0, skip = 0;
};

static bool english_replacement(std::string_view original, std::string_view after,
                                std::string_view before, RepairSpan& span) {
  std::string clause(after.substr(0, after.find_first_of(",;.!?\r\n")));
  std::transform(clause.begin(), clause.end(), clause.begin(),
                 [](char c) { return c >= 'A' && c <= 'Z' ? char(c + ('a' - 'A')) : c; });
  const std::string_view next = clause;
  auto prep = [](std::string_view s) -> std::string_view {
    for (std::string_view p : {"to ", "on ", "at ", "in ", "from "})
      if (s.starts_with(p)) return p;
    return {};
  };
  const auto slot = prep(next);
  auto value = next.substr(slot.size());
  if (value.empty()) return false;
  constexpr std::string_view instead = " instead";
  if (!slot.empty() && prep(original) == slot) {
    // "to be clear" can introduce an explanation after "to Sarah".
    if (value.ends_with(instead)) return true;
    if (value.ends_with(" first")) value.remove_suffix(6);
    return value.find(' ') == value.npos;
  }
  // A tag can start just before or just after "to" in "to Alex, sorry,
  // to Pat instead". Replace the noun and retain the preposition once.
  if (value.ends_with(instead) && value.find(' ') == value.size()-instead.size()) {
    const auto last = original.rfind(' ');
    if (last != original.npos) {
      const auto lead = original.substr(0, last+1);
      const auto old = prep(lead.substr(lead.rfind(' ', last-1)+1));
      if (old.empty() || (!slot.empty() && old != slot)) return false;
      span.keep = last+1;
    } else if (!slot.empty() && !before.ends_with(slot)) {
      return false;
    }
    span.skip = slot.size();
    return true;
  }
  if (original.find(' ') != original.npos) return false;
  auto weekday = [](std::string_view s) {
    for (std::string_view day : {"monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"})
      if (s == day) return true;
    return false;
  };
  return weekday(original) && weekday(next.substr(0, next.find(' ')));
}

// A deletion is irreversible once the user commits the transcript. Require a
// whole filler, an adjacent repeat, or a delimited correction, not isolated tags.
static bool safe_spoken_cut(std::string_view before, std::string_view cut, std::string_view after,
                            RepairSpan& span) {
  auto joins_word = [](unsigned char c) {
    return c < 128 && (std::isalnum(c) || c == '_' || c == '\'' || c == '-');
  };
  if (after.empty() || (joins_word(cut.back()) && joins_word(after.front())) ||
      (!before.empty() && joins_word(before.back()) && joins_word(cut.front()))) return false;

  auto lower = [](char c) { return c >= 'A' && c <= 'Z' ? char(c + ('a' - 'A')) : c; };
  std::string folded(cut);
  std::transform(folded.begin(), folded.end(), folded.begin(), lower);
  std::string_view part = folded;
  auto trim = [](std::string_view& s) {
    const auto size = s.size();
    while (!s.empty()) {
      if (s.ends_with("，") || s.ends_with("、")) s.remove_suffix(3);
      else if (s.ends_with(",") || s.ends_with(" ") || s.ends_with("\t")) s.remove_suffix(1);
      else break;
    }
    return size != s.size();
  };
  auto skip_pause = [](std::string_view& s) {
    while (!s.empty()) {
      if (s.starts_with("，") || s.starts_with("、")) s.remove_prefix(3);
      else if (s.starts_with(",") || s.starts_with(" ") || s.starts_with("\t")) s.remove_prefix(1);
      else break;
    }
  };
  bool paused = trim(part);
  auto comma = [](std::string_view s) {
    return s.find(',') != std::string_view::npos || s.find("，") != std::string_view::npos ||
           s.find("、") != std::string_view::npos;
  };
  const auto next = after;
  const auto trailing = std::string_view(folded).substr(part.size());
  skip_pause(part);
  skip_pause(after);
  const bool trailing_pause = comma(next.substr(0, next.size() - after.size())) || comma(trailing);
  if (part.empty() || after.empty()) return false;
  if (before.empty() && part == "嗯" && (after.starts_with("好") || after.starts_with("对") ||
      after.starts_with("行") || after.starts_with("是") || after.starts_with("可以"))) return false;

  // A contrast or a negative statement must survive even when another clause follows.
  for (std::string_view marker : {"不对", "哦不对", "啊不", "不是", "哦不", "算了", "算了还是",
                                  "准确说是", "改成", "换成", "唔係", "哦唔係", "唔對", "改做",
                                  "應該係", "算啦", "no wait", "sorry", "i mean", "actually", "wait no"}) {
    if (!part.ends_with(marker)) continue;
    auto original = part.substr(0, part.size() - marker.size());
    if (!trim(original) || original.empty() || original.size() > 60) continue;
    if (original.find_first_of(",;.!?\r\n") != std::string_view::npos ||
        original.find("。") != std::string_view::npos || original.find("，") != std::string_view::npos) continue;
    bool negative = false;
    for (std::string_view neg : {"不", "别", "没", "未", "唔", "冇", "not ", "n't", "no "})
      negative |= original.find(neg) != std::string_view::npos;
    if (negative) return false;
    if (marker.front() >= 'a' && marker.front() <= 'z') {
      if (!english_replacement(original, after, before, span)) return false;
      if (span.keep) span.keep += size_t(original.data()-folded.data());
      if (span.skip) span.skip += next.size()-after.size();
      return true;
    }
    // Without a break, 不对 and 不是 can start an ordinary negative clause.
    return trailing_pause || (marker == "算了" && after.starts_with("还是"));
  }
  // Strip only complete, paused fillers. Outside a pause, demonstratives and
  // conjunctions often carry meaning. Interjections can also precede a repeat.
  bool hesitation = false;
  while (!part.empty()) {
    bool found = false;
    for (std::string_view filler : {"嗯", "呃", "啊", "那个什么", "那个", "那個", "嗰個", "就是说",
                                    "即係話", "即係", "其实吧", "其實呢", "怎么说呢", "我想想啊",
                                    "然后呢", "um", "uh", "er", "ah", "basically", "you know"}) {
      if (!part.starts_with(filler)) continue;
      auto rest = part.substr(filler.size());
      skip_pause(rest);
      bool boundary = rest.empty() ? paused : rest.size() < part.size()-filler.size();
      if (!boundary && filler != "嗯" && filler != "呃" && filler != "啊") continue;
      // Spaces mark word boundaries, not a pause in "do you know" or "那个 file".
      const bool demonstrative = filler == "那个" || filler == "那個" || filler == "嗰個";
      if (filler == "basically" || filler == "you know" || demonstrative) {
        const auto gap = part.substr(filler.size(), part.size() - filler.size() - rest.size());
        // A hesitation followed by a separate filler can mark a false start
        // even in unpunctuated Mandarin. Keep a following English noun intact.
        const bool cluster = demonstrative && hesitation && !joins_word(after.front());
        if (!cluster && !(rest.empty() ? trailing_pause : comma(gap))) continue;
      }
      hesitation = filler == "呃" || filler == "啊" || filler == "嗯";
      part = rest;
      found = true;
      break;
    }
    if (!found) break;
  }
  if (part.empty()) return true;
  // An object at the end of a clause may also be the next subject (他帮我我帮他).
  // Without a restart boundary, a repeated prefix is not enough evidence.
  while (!before.empty() && (before.back() == ' ' || before.back() == '\t')) before.remove_suffix(1);
  const bool initial = before.empty() || before.ends_with("，") || before.ends_with("。") ||
                       before.ends_with(",") || before.ends_with("\n");
  if (!initial && !hesitation) return false;
  // The tagger sometimes groups the abandoned phrase and a hesitation.
  // Drop the whole group only when the complete phrase starts again.
  for (std::string_view tail : {"，呃", "，嗯", "，就是", ", uh", ", um"}) {
    if (part.size() > tail.size() && part.ends_with(tail)) {
      part.remove_suffix(tail.size());
      break;
    }
  }
  // Match a whole run of false starts to one retained pronoun.
  bool pronoun = false;
  for (std::string_view word : {"i", "we", "you", "he", "she", "they", "it", "我", "你", "他",
                                "她", "这", "這", "我们", "你们", "他们", "我們", "你們", "他們"}) {
    auto rest = part;
    while (rest.size() > word.size() && rest.starts_with(word) &&
           (!joins_word(word.back()) || rest[word.size()] == ' ')) {
      rest.remove_prefix(word.size());
      if (rest.starts_with(' ')) rest.remove_prefix(1);
    }
    if (rest == word) {
      part = word;
      pronoun = true;
      break;
    }
  }
  if (after.size() <= part.size() || !std::equal(part.begin(), part.end(), after.begin(),
      [&](char a, char b) { return a == lower(b); })) return false;
  if (joins_word(part.back()) && joins_word(after[part.size()])) return false;
  // Preserve emphatic words, negation and lexical overlaps ("can can", 研究研究生).
  if (pronoun) return true;
  if (part.find(' ') == std::string_view::npos &&
      (part.size() < 9 || static_cast<unsigned char>(part.front()) < 0xe0)) return false;
  for (std::string_view neg : {"不", "别", "没", "勿", "唔", "冇", "not", "n't", "no ", "never"})
    if (part.find(neg) != std::string_view::npos) return false;
  return true;
}

// A dictated account or telephone number often goes straight into a form.
// Keep the label attached to its value without inventing a trailing period.
size_t reference_boundary(std::string_view input) {
  auto trim = [](std::string_view s) {
    return s.substr(0, s.find_last_not_of(" \t") + 1);
  };
  auto previous = [trim](std::string_view& s) {
    const auto start = s.find_last_of(" \t") + 1;
    auto word = s.substr(start);
    s = trim(s.substr(0, start));
    return word;
  };
  auto equal = [](std::string_view a, std::string_view b) {
    return std::equal(a.begin(), a.end(), b.begin(), b.end(),
                      [](unsigned char x, char y) { return std::tolower(x) == y; });
  };

  auto label = trim(input);
  size_t digits = 0;
  while (!label.empty()) {
    const auto c = static_cast<unsigned char>(label.back());
    if (c >= '0' && c <= '9') {
      ++digits;
    } else if (digits && (c == ' ' || c == '\t')) {
      auto group = trim(label);
      if (group.empty() || group.back() < '0' || group.back() > '9') break;
      label = group;
      continue;
    } else if (c >= 0x80 && label.size() >= 3 &&
               std::string_view("零〇一二三四五六七八九幺").find(label.substr(label.size()-3)) != input.npos) {
      ++digits;
      label.remove_suffix(3);
      continue;
    } else if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '-' || c == '+')) {
      break;
    }
    label.remove_suffix(1);
  }
  if (digits < 2) return input.npos;
  label = trim(label);
  if (label.ends_with("：")) label.remove_suffix(3);
  else if (label.ends_with(':')) label.remove_suffix(1);
  label = trim(label);
  if (label.ends_with("是") || label.ends_with("为") || label.ends_with("為") || label.ends_with("係"))
    label = trim(label.substr(0, label.size()-3));
  for (std::string_view field : {"号", "號", "码", "碼", "电话", "電話", "邮编", "郵編"})
    if (label.ends_with(field)) return label.size();
  auto key = previous(label);
  if (equal(key, "is")) key = previous(label);
  if (equal(key, "id") || equal(key, "number") || equal(key, "code") || equal(key, "phone"))
    return label.size();
  return input.npos;
}


std::string edit_transcript(const syasr_postproc* pp, std::string_view input, ThreadPool* pool) {
  // The user is waiting for this text, and every window can share the same helper thread.
  std::unique_ptr<ThreadPool> owned_pool;
  if (!pool) {
    owned_pool = std::make_unique<ThreadPool>(2);
    pool = owned_pool.get();
  }
  const auto table = pp->codepoints;
  std::vector<size_t> offsets;
  std::vector<int32_t> ids;
  for (size_t i = 0; i < input.size();) {
    offsets.push_back(i);
    const auto first = static_cast<uint8_t>(input[i++]);
    const int extra = first < 0x80 ? 0 : first < 0xc2 || first > 0xf4 ? -1 :
                      first < 0xe0 ? 1 : first < 0xf0 ? 2 : 3;
    if (extra < 0 || input.size() - i < size_t(extra)) return std::string(input);
    uint32_t cp = extra ? first & (0x7f >> (extra + 1)) : first;
    for (int j = 0; j < extra; ++j) {
      const auto ch = static_cast<uint8_t>(input[i++]);
      if ((ch & 0xc0) != 0x80) return std::string(input);
      cp = (cp << 6) | (ch & 63);
    }
    if ((extra == 2 && cp < 0x800) || (extra == 3 && cp < 0x10000) ||
        (cp >= 0xd800 && cp <= 0xdfff) || cp > 0x10ffff) return std::string(input);
    const auto it = std::lower_bound(table.begin(), table.end(), cp);
    ids.push_back(it == table.end() || *it != cp ? 1 : int32_t(it - table.begin()));
  }
  offsets.push_back(input.size());
  // A standalone acknowledgement like “嗯” is meaningful.
  if (ids.size() < 3) return std::string(input);
  auto symbol = [&](size_t i) { return input.substr(offsets[i], offsets[i+1] - offsets[i]); };
  auto sign = [](std::string_view s) {
    return std::string_view("，。、？！：；,.:;!?…\n\r").find(s) != std::string_view::npos;
  };
  auto word = [](std::string_view s) {
    return s.size() == 1 && (std::isalnum(static_cast<unsigned char>(s.front())) ||
                             s.front() == '\'' || s.front() == '_' || s.front() == '-');
  };

  // Keep nearby context on both sides of a window, but emit each character exactly once.
  constexpr size_t core = 160, overlap = 32;
  constexpr float punctuation_margin = 1.40f;
  constexpr std::u32string_view final_particles = U"了嗎吗吧呢啊呀啦呗嘛哦哇噢哟喔嘞喇囉啫㗎";
  const auto reference = reference_boundary(input);
  const size_t last_content = input.find_last_not_of(" \t");
  std::vector<uint8_t> tags(ids.size());
  for (size_t from = 0; from < ids.size(); from += core) {
    const size_t lo = from > overlap ? from - overlap : 0;
    const size_t to = std::min(ids.size(), from + core);
    const auto window = std::span<const int32_t>(ids).subspan(lo, std::min(ids.size(), to+overlap)-lo);
    const auto logits = post_logits(pp, window, pool);
    for (size_t i = from; i < to; ++i) {
      if (ids[i] <= 1) continue;
      const auto* row = logits.data() + (i-lo)*6;
      float best = row[0];
      for (uint8_t tag = 1; tag < 6; ++tag) {
        const float score = row[tag] - (tag == 1 ? 2.6f : punctuation_margin);
        if (score > best) {
          best = score;
          tags[i] = tag;
        }
      }
      if ((tags[i] != 2 && tags[i] != 3) || offsets[i+1] > last_content) continue;
      const char32_t cp = table[ids[i]];
      if (final_particles.find(cp) != final_particles.npos) continue;
      if (tags[i] == 3) {
        // A script change can look like a sentence boundary. Without a final
        // particle, require a clear lead over both no break and other marks.
        const auto alternative = std::max({row[0] + punctuation_margin, row[2], row[4], row[5]});
        if (row[3] - alternative < punctuation_margin) tags[i] = 0;
        continue;
      }
      if (std::abs(row[2] - row[3]) >= punctuation_margin) continue;
      const bool han = (cp >= 0x3400 && cp <= 0x4DBF) || (cp >= 0x4E00 && cp <= 0x9FFF);
      if (!han) continue;
      // At a language switch even a comma can split the first Chinese phrase.
      size_t prev = i;
      while (prev && (symbol(prev-1) == " " || symbol(prev-1) == "\t")) --prev;
      if (prev && word(symbol(prev-1))) tags[i] = 0;
    }
  }

  for (size_t i = 0; i < tags.size();) {
    if (tags[i] != 1) {
      ++i;
      continue;
    }
    const size_t start = i;
    while (i < tags.size() && tags[i] == 1) ++i;
    RepairSpan span;
    if (!safe_spoken_cut(input.substr(0, offsets[start]),
                         input.substr(offsets[start], offsets[i] - offsets[start]),
                         input.substr(offsets[i]), span)) {
      std::fill(tags.begin() + start, tags.begin() + i, 0);
    } else {
      for (size_t j = start; offsets[j] < offsets[start]+span.keep; ++j) tags[j] = 0;
      const auto end = offsets[i] + span.skip;
      while (offsets[i] < end) tags[i++] = 1;
    }
  }

  constexpr std::string_view cn[] = {"，", "。", "？", "！"};
  constexpr std::string_view en[] = {",", ".", "?", "!"};
  std::string out;
  out.reserve(input.size());
  bool content = false;
  for (size_t i = 0; i < tags.size(); ++i) {
    if (tags[i] == 1) continue;
    const auto current = symbol(i);
    // A removed Mandarin hesitation can be the only word boundary between
    // English words or two separate numbers, as in "20呃30".
    if (i && tags[i-1] == 1 && !out.empty() && word(current)) {
      const auto last = std::string_view(out).substr(out.size()-1);
      if (word(last) || std::string_view(",.;:!?").find(last) != std::string_view::npos)
        out.push_back(' ');
    }
    out.append(current);
    if (current == " " || current == "\t" || sign(current)) continue;
    content = true;
    if (tags[i] < 2 || (tags[i] <= 3 && offsets[i+1] >= reference)) continue;
    size_t next = i+1;
    while (next < tags.size() && (tags[next] == 1 || symbol(next) == " ")) ++next;
    if (next < tags.size()) {
      const auto right = symbol(next);
      if (sign(right) || (word(current) && word(right) && next == i+1)) continue;
    } else if (tags[i] == 2) continue;
    out.append((word(current) ? en : cn)[tags[i]-2]);
  }
  if (!content) return std::string(input);
  return apply_chinese_itn(out);
}

// Letters the speaker read out one by one. The recognizer writes every word in
// lowercase, so an initialism only differs from a word by its spelling.
std::string initialism(std::string_view word, bool alone) {
  static constexpr std::string_view known[] = {
      "ACG", "AED", "AGI", "AI", "AIGC", "API", "APK", "APM", "ASMR", "ASR", "ATM", "AWS",
      "BMI", "CBA", "CEO", "CFO", "CIA", "CIO", "COO", "CPA", "CPI", "CPU", "DIY", "DNA",
      "EDM", "EMBA", "EMS", "EP", "EPC", "EQ", "ERP", "ETF", "EU", "EV", "FAQ",
      "FBI", "GDP", "GPA", "GPU", "GUI", "HDMI", "HIV", "IBM", "ICU", "ID", "IDC", "IDE",
      "IE", "IMF", "IO", "IP", "IPO", "IPTV", "IQ", "ISBN", "ISO", "ISP", "KOL", "KPI",
      "LCD", "MBA", "MBTI", "MCU", "MIT", "MRI", "NBA", "NGO", "NPU", "OA", "OCR", "ODM",
      "OEM", "OK", "OKR", "OLED", "OTA", "OTC", "PUA", "QA", "RNA", "ROI", "SEO", "SOP",
      "SOS", "SUV", "TPU", "UFC", "UFO", "UGC", "UI", "UID", "UK", "URI", "URL",
      "USA", "USB", "USD", "USDT", "UTC", "UUID", "UV", "UX", "VIP", "VOA", "WTO", "iOS", "PhD",
  };
  // These are also English words, so they need Chinese on both sides.
  static constexpr std::string_view words[] = {"AA", "ABS", "AR", "ETC", "IT", "LED", "PE", "UPS", "US"};
  // Abbreviations read as whole words, units and interjections.
  static constexpr std::string_view lowercase[] = {
      "brr", "cm", "dr", "ft", "ghz", "grr", "hm", "hmm", "hz", "jr", "kg", "khz", "km", "lb", "lbs", "ltd",
      "mg", "mhz", "ml", "mm", "mmm", "mph", "mr", "mrs", "ms", "nd", "ng", "nth", "pfft", "pls", "psst", "pst",
      "rd", "sh", "shh", "shhh", "sr", "st", "th", "thx", "tsk", "vs", "zzz",
  };
  const auto same = [word](std::string_view other) {
    return std::equal(word.begin(), word.end(), other.begin(), other.end(),
                      [](char a, char b) { return a == (b | 0x20); });
  };
  for (const auto item : known) if (same(item)) return std::string(item);
  if (alone) for (const auto item : words) if (same(item)) return std::string(item);
  if (word.size() < 2 || word.size() > 6) return {};
  for (const auto item : lowercase) if (word == item) return {};
  bool alphabet = word.size() >= 3;
  for (size_t i = 1; i < word.size(); ++i) alphabet &= word[i] == word[i-1] + 1;
  if (!alphabet && word.find_first_of("aeiouy") != word.npos) return {};
  std::string upper(word);
  for (char& c : upper) c = char(c & ~0x20);
  return upper;
}

bool ascii_letter(char c) { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'); }
bool ascii_digit(char c) { return c >= '0' && c <= '9'; }

// The input is valid UTF-8. CJK ideographs take three bytes up to U+9FFF and four from U+20000.
bool han_lead(std::string_view s, size_t at) {
  if (at >= s.size()) return false;
  const auto a = uint8_t(s[at]);
  if (a == 0xf0) return at+1 < s.size() && uint8_t(s[at+1]) >= 0xa0;
  if (at+2 >= s.size()) return false;
  const auto b = uint8_t(s[at+1]);
  return (a == 0xe3 && (b >= 0x90 || (b == 0x80 && uint8_t(s[at+2]) == 0x87))) || (a >= 0xe4 && a <= 0xe9);
}

bool han_before(std::string_view s, size_t end) {
  size_t at = end;
  while (at && (uint8_t(s[--at]) & 0xc0) == 0x80) {}
  return end && han_lead(s, at);
}

void capitalize_letters(std::string& s, bool mixed) {
  const auto part = [](char c) { return ascii_letter(c) || ascii_digit(c); };
  // Length of the word that only spaces separate from this position.
  const auto left = [&](size_t at) {
    while (at && s[at-1] == ' ') --at;
    size_t n = 0;
    while (at && (part(s[at-1]) || s[at-1] == '\'')) --at, ++n;
    return n;
  };
  const auto right = [&](size_t at) {
    while (at < s.size() && s[at] == ' ') ++at;
    size_t n = 0;
    while (at < s.size() && (part(s[at]) || s[at] == '\'')) ++at, ++n;
    return n;
  };
  for (size_t i = 0; i < s.size();) {
    if (!part(s[i])) {
      ++i;
      continue;
    }
    const size_t begin = i;
    bool lower = true, digits = false;
    for (; i < s.size() && (part(s[i]) || s[i] == '\''); ++i) {
      lower &= s[i] < 'A' || s[i] > 'Z';
      digits |= ascii_digit(s[i]);
    }
    // Leave names that already have their own capitals, and addresses, alone.
    const auto address = [&](size_t at, size_t beyond) {
      return at < s.size() && beyond < s.size() && std::string_view("._@/\\").find(s[at]) != std::string_view::npos &&
             part(s[beyond]);
    };
    if (!lower || address(i, i+1) || (begin > 1 && address(begin-1, begin-2))) continue;
    const auto word = std::string_view(s).substr(begin, i-begin);
    if (word.find('\'') != word.npos) {
      if (word.starts_with("i'")) s[begin] = 'I';
      continue;
    }
    const size_t before = left(begin), after = right(i);
    const bool alone = mixed && !before && !after;
    for (size_t j = begin; j < i;) {
      if (ascii_digit(s[j])) {
        ++j;
        continue;
      }
      const size_t from = j;
      while (j < i && !ascii_digit(s[j])) ++j;
      const auto run = std::string_view(s).substr(from, j-from);
      const bool counted = from ? ascii_digit(s[from-1]) || (from > 1 && s[from-1] == ' ' && ascii_digit(s[from-2])) : false;
      if (run.size() == 1) {
        const bool hyphen = !digits && ((begin && s[begin-1] == '-') || (i < s.size() && s[i] == '-'));
        const bool article = run == "a" && !digits && after > 1;
        const bool plural = run == "s" && counted;
        if (!hyphen && !article && !plural) s[from] = char(run[0] & ~0x20);
      } else if (!(counted && (run == "am" || run == "pm"))) {
        const auto spelled = initialism(run, alone && !digits);
        std::copy(spelled.begin(), spelled.end(), s.begin()+from);
      }
    }
  }
}

// Chinese text takes Chinese punctuation, also after an English word. A mark
// inside a token belongs to it: 3.5, 8:30, node.js, U.S.
std::string widen_punctuation(std::string_view s) {
  static constexpr std::string_view narrow = ",.?!:;";
  static constexpr std::string_view wide[] = {"，", "。", "？", "！", "：", "；"};
  std::string out;
  out.reserve(s.size() + 16);
  for (size_t i = 0; i < s.size(); ++i) {
    const auto mark = narrow.find(s[i]);
    const char next = i+1 < s.size() ? s[i+1] : ' ';
    bool keep = mark == narrow.npos ||
                !(next == ' ' || uint8_t(next) >= 0x80 || next == '?' || next == '!' || next == '"' || next == ')');
    if (!keep && s[i] == '.') {
      size_t from = i;
      while (from && (ascii_letter(s[from-1]) || s[from-1] == '.')) --from;
      auto word = s.substr(from, i-from);
      keep = i && s[i-1] == '.';
      // U.S. keeps its last point, but "node.js." ends a sentence.
      if (word.size() > 2 && word[1] == '.' && word[word.size()-2] == '.') keep = true;
      // A title is always followed by a name.
      if (i+2 < s.size() && next == ' ' && ascii_letter(s[i+2]))
        for (std::string_view title : {"mr", "mrs", "ms", "dr"})
          keep |= std::equal(word.begin(), word.end(), title.begin(), title.end(),
                             [](char a, char b) { return (a | 0x20) == b; });
    }
    if (keep) {
      out.push_back(s[i]);
      continue;
    }
    while (!out.empty() && out.back() == ' ') out.pop_back();
    out += wide[mark];
    while (i+1 < s.size() && s[i+1] == ' ') ++i;
  }
  return out;
}

std::string format_dictation(std::string_view input, bool spaced) {
  std::string s(input);
  bool mixed = false;
  for (size_t i = 0; i < s.size() && !mixed; ++i) mixed = han_lead(s, i);
  capitalize_letters(s, mixed);
  if (!mixed) return s;
  s = widen_punctuation(s);
  std::string out;
  out.reserve(s.size() + 32);
  for (size_t i = 0; i < s.size();) {
    if (uint8_t(s[i]) >= 0x80 || s[i] == '\n' || s[i] == '\r' || s[i] == '\t') {
      out.push_back(s[i++]);
      continue;
    }
    const size_t begin = i;
    bool english = false;
    for (; i < s.size() && uint8_t(s[i]) < 0x80 && uint8_t(s[i]) >= ' '; ++i) english |= ascii_letter(s[i]);
    auto run = std::string_view(s).substr(begin, i-begin);
    const auto first = run.find_first_not_of(' ');
    if (first == run.npos) {
      // A space between two Chinese phrases marks a pause. Punctuation already does.
      if (han_before(s, begin) && han_lead(s, i)) out.push_back(' ');
      continue;
    }
    run = run.substr(first, run.find_last_not_of(' ')-first+1);
    if (spaced && english && han_before(s, begin)) out.push_back(' ');
    out += run;
    if (spaced && english && han_lead(s, i)) out.push_back(' ');
  }
  return out;
}

// Length of text without its closing punctuation. The point of U.S. or a.m. is part of the word.
size_t without_ending(std::string_view s) {
  static constexpr std::string_view marks[] = {"。", "，", "？", "！", "：", "；", "、", "…", "．",
                                               ".", ",", "?", "!", ":", ";", " "};
  for (;;) {
    const auto mark = std::find_if(std::begin(marks), std::end(marks), [&](auto m) { return s.ends_with(m); });
    if (mark == std::end(marks)) return s.size();
    if (*mark == ".") {
      const auto word = s.substr(0, s.size()-1);
      if (word.size() > 2 && ascii_letter(word.back()) && word[word.size()-2] == '.' &&
          ascii_letter(word[word.size()-3]))
        return s.size();
    }
    s.remove_suffix(mark->size());
  }
}

// Chinese characters and words, the way a reader counts how long a message is.
size_t count_words(std::string_view s) {
  size_t count = 0;
  for (size_t i = 0; i < s.size();) {
    if (han_lead(s, i)) {
      ++count;
      i += (uint8_t(s[i]) >= 0xf0) ? 4 : 3;
    } else if (ascii_letter(s[i]) || ascii_digit(s[i])) {
      ++count;
      while (i < s.size() && (ascii_letter(s[i]) || ascii_digit(s[i]) || s[i] == '\'' || s[i] == '.')) ++i;
    } else {
      ++i;
    }
  }
  return count;
}

std::string run_sypost_on_ids(
    const syasr_model& model,
    const syasr_postproc* pp,
    const std::vector<int32_t>& ids,
    ThreadPool* ext_pool) {
  if (ids.empty()) return "";
  if (!pp || pp->hdr.version == 2) {
    const auto input = model.tokenizer.decode_ids(ids, /*skip_special=*/true);
    return pp ? edit_transcript(pp, input, ext_pool) : apply_layer1_rules(input);
  }
  const size_t T = std::min(ids.size(), syasr_postproc::kMaxPostSeq);
  const size_t nc = pp->hdr.num_classes;
  const auto logits = post_logits(pp, std::span<const int32_t>(ids).first(T), ext_pool);

  // Require high confidence (P(DELETE) >= ~93%, logit margin >= 2.6) before deleting a token
  // so genuine fillers/repairs are cleaned while Cantonese/Mandarin/English content words are preserved.
  constexpr float kSypostDeleteLogitMargin = 2.6f;
  std::vector<int32_t> kept_ids;
  kept_ids.reserve(ids.size());
  for (size_t t = 0; t < T; ++t) {
    int best_c = 0;
    float best_v = logits[t * nc];
    for (size_t c = 1; c < nc; ++c) {
      const float adjusted = logits[t * nc + c] - kSypostDeleteLogitMargin;
      if (adjusted > best_v) {
        best_v = adjusted;
        best_c = static_cast<int>(c);
      }
    }
    if (best_c == 0) kept_ids.push_back(ids[t]);
  }
  for (size_t t = T; t < ids.size(); ++t) kept_ids.push_back(ids[t]);
  return apply_layer1_rules(model.tokenizer.decode_ids(kept_ids, /*skip_special=*/true));
}

} // namespace

size_t syasr_postproc_apply(
    const syasr_model_t* model,
    const syasr_postproc_t* pp,
    const char* input_utf8,
    char* out_utf8,
    size_t out_cap) {
  if (!input_utf8 || input_utf8[0] == '\0') {
    return write_out_string("", out_utf8, out_cap);
  }
  if (pp && pp->hdr.version == 2) {
    return write_out_string(edit_transcript(pp, input_utf8, nullptr), out_utf8, out_cap);
  }
  if (!pp || !model) {
    return write_out_string(apply_layer1_rules(input_utf8), out_utf8, out_cap);
  }
  std::vector<int32_t> ids;
  model->tokenizer.encode_text(input_utf8, ids);
  if (ids.empty()) {
    return write_out_string(apply_layer1_rules(input_utf8), out_utf8, out_cap);
  }
  std::string cleaned = run_sypost_on_ids(*model, pp, ids);
  return write_out_string(cleaned, out_utf8, out_cap);
}

size_t syasr_format_dictation(const char* input_utf8, int spaced, char* out_utf8, size_t out_cap) {
  return write_out_string(input_utf8 ? format_dictation(input_utf8, spaced != 0) : std::string(), out_utf8, out_cap);
}

size_t syasr_trim_ending(char* text_utf8, size_t length, int ending) {
  if (!text_utf8 || ending == SYASR_ENDING_ON) return length;
  constexpr size_t kShortMessage = 15;
  const std::string_view text(text_utf8, length);
  if (ending == SYASR_ENDING_LONG && count_words(text) > kShortMessage) return length;
  const size_t kept = without_ending(text);
  if (kept < length) text_utf8[kept] = 0;
  return kept;
}

size_t syasr_session_get_last_token_conf(
    const syasr_session_t* session,
    syasr_token_conf_t* out,
    size_t max_items) {
  if (!session) return 0;
  const size_t n = session->last_token_confs.size();
  if (!out || max_items == 0) return n;
  const size_t copy_n = std::min(n, max_items);
  if (copy_n > 0) {
    std::memcpy(out, session->last_token_confs.data(), copy_n * sizeof(syasr_token_conf_t));
  }
  return copy_n;
}

size_t syasr_session_get_nbest(
    const syasr_session_t* session,
    syasr_nbest_hyp_t* out,
    size_t max_items) {
  if (!session) return 0;
  const size_t n = session->last_nbest.size();
  if (!out || max_items == 0) return n;
  const size_t copy_n = std::min(n, max_items);
  if (copy_n > 0) {
    std::memcpy(out, session->last_nbest.data(), copy_n * sizeof(syasr_nbest_hyp_t));
  }
  return copy_n;
}
