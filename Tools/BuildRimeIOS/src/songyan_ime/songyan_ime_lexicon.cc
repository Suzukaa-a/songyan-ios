// Original Songyan implementation; GPL-3.0-only (see repository LICENSE).
// Unified lexicon implementation: InMemoryImeLexicon + Phase 1 RimeTableLexicon.
#include "songyan_ime_lexicon.h"

#include <algorithm>
#include <cmath>
#include <cstring>

#ifdef SONGYAN_IME_WITH_RIME
#include <filesystem>
#include <memory>
#include <unordered_set>

#include <opencc/SimpleConverter.hpp>
#include <rime/config.h>
#include <rime/context.h>
#include <rime/deployer.h>
#include <rime/dict/dictionary.h>
#include <rime/dict/table.h>
#include <rime/dict/user_dictionary.h>
#include <rime/schema.h>
#include <rime/service.h>
#include <rime/ticket.h>
#endif

#ifdef SONGYAN_IME_WITH_V10
#include "songyan_grammar.h"
#endif

namespace songyan::ime {

namespace {

std::string ToLowerAscii(std::string_view s) {
  std::string out(s.size(), '\0');
  for (size_t i = 0; i < s.size(); ++i) {
    char c = s[i];
    if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
    out[i] = c;
  }
  return out;
}

float ComputeUserWeight(uint32_t commits, uint64_t age_ticks) {
  const float freq_term = 2.6f + 0.95f * std::log1p(static_cast<float>(commits));
  const float recency_term = 1.5f * std::exp(-0.02f * static_cast<float>(age_ticks));
  return freq_term + recency_term;
}

}  // namespace

std::string InMemoryImeLexicon::PackKey(bool jyutping, const uint16_t* ids, size_t len) {
  std::string key;
  key.resize(1 + len * 2);
  key[0] = jyutping ? 'Y' : 'M';
  for (size_t i = 0; i < len; ++i) {
    key[1 + i * 2] = static_cast<char>(ids[i] & 0xFFu);
    key[2 + i * 2] = static_cast<char>((ids[i] >> 8) & 0xFFu);
  }
  return key;
}

void InMemoryImeLexicon::AddWord(InputMode mode, const std::vector<std::string>& syllables,
                                 std::string text, float log_prob) {
  std::vector<uint16_t> ids;
  ids.reserve(syllables.size());
  for (const auto& s : syllables) {
    const uint16_t id = LookupSyllableId(mode, s);
    if (id == kInvalidSyllableId) return;
    ids.push_back(id);
  }
  AddWordByIds(mode, ids, std::move(text), log_prob);
}

void InMemoryImeLexicon::AddWordByIds(InputMode mode, const std::vector<uint16_t>& ids,
                                      std::string text, float log_prob) {
  if (ids.empty() || text.empty()) return;
  const std::string key = PackKey(IsJyutpingMode(mode), ids.data(), ids.size());
  auto& vec = dict_[key];
  for (auto& existing : vec) {
    if (existing.text == text) {
      if (log_prob > existing.log_prob) existing.log_prob = log_prob;
      std::sort(vec.begin(), vec.end(), [](const LexiconEntry& a, const LexiconEntry& b) {
        return a.log_prob > b.log_prob;
      });
      return;
    }
  }
  vec.push_back({std::move(text), log_prob, false, 0});
  std::sort(vec.begin(), vec.end(), [](const LexiconEntry& a, const LexiconEntry& b) {
    return a.log_prob > b.log_prob;
  });
}

void InMemoryImeLexicon::AddEnglishWord(std::string text, float log_prob) {
  if (text.empty()) return;
  EnItem item;
  item.lower = ToLowerAscii(text);
  item.digits = LettersToT9Digits(item.lower);
  item.text = std::move(text);
  item.log_prob = log_prob;
  const size_t idx = en_words_.size();
  en_words_.push_back(std::move(item));
  const auto& stored = en_words_.back();
  en_by_lower_[stored.lower].push_back(idx);
  if (!stored.digits.empty()) {
    en_by_digits_[stored.digits].push_back(idx);
  }
}

void InMemoryImeLexicon::AddBigram(std::string prev_word, std::string cur_word, float log_prob) {
  std::string key;
  key.reserve(prev_word.size() + 1 + cur_word.size());
  key.append(prev_word);
  key.push_back('\t');
  key.append(cur_word);
  bigrams_[std::move(key)] = log_prob;
}

void InMemoryImeLexicon::SetScriptConverter(std::function<std::string(std::string_view)> fn) {
  script_converter_ = std::move(fn);
}

size_t InMemoryImeLexicon::UserCommitCount(InputMode mode,
                                           const std::vector<std::string>& syllables,
                                           std::string_view text) const {
  std::vector<uint16_t> ids;
  ids.reserve(syllables.size());
  for (const auto& s : syllables) {
    const uint16_t id = LookupSyllableId(mode, s);
    if (id == kInvalidSyllableId) return 0;
    ids.push_back(id);
  }
  const std::string key = PackKey(IsJyutpingMode(mode), ids.data(), ids.size());
  auto it = user_db_.find(key);
  if (it == user_db_.end()) return 0;
  for (const auto& rec : it->second) {
    if (rec.text == text) return rec.commits;
  }
  return 0;
}

void InMemoryImeLexicon::LookupWords(InputMode mode,
                                     const uint16_t* syllable_ids,
                                     size_t len,
                                     size_t max_results,
                                     std::vector<LexiconEntry>& out) const {
  out.clear();
  if (!syllable_ids || len == 0 || max_results == 0) return;
  const std::string key = PackKey(IsJyutpingMode(mode), syllable_ids, len);
  auto it = dict_.find(key);
  if (it == dict_.end()) return;
  const size_t n = std::min(max_results, it->second.size());
  out.reserve(n);
  for (size_t i = 0; i < n; ++i) {
    out.push_back(it->second[i]);
  }
}

void InMemoryImeLexicon::LookupSingleChars(InputMode mode,
                                           uint16_t syllable_id,
                                           size_t offset,
                                           size_t limit,
                                           std::vector<LexiconEntry>& out,
                                           bool& has_more) const {
  out.clear();
  has_more = false;
  const std::string key = PackKey(IsJyutpingMode(mode), &syllable_id, 1);
  auto it = dict_.find(key);
  if (it == dict_.end() || offset >= it->second.size()) return;
  const size_t end = std::min(it->second.size(), offset + limit);
  out.reserve(end - offset);
  for (size_t i = offset; i < end; ++i) {
    out.push_back(it->second[i]);
  }
  has_more = (end < it->second.size());
}

void InMemoryImeLexicon::LookupUserWords(InputMode mode,
                                         const uint16_t* syllable_ids,
                                         size_t len,
                                         size_t max_results,
                                         std::vector<LexiconEntry>& out) const {
  out.clear();
  if (!syllable_ids || len == 0 || max_results == 0) return;
  const std::string key = PackKey(IsJyutpingMode(mode), syllable_ids, len);
  auto it = user_db_.find(key);
  if (it == user_db_.end()) return;
  out.reserve(it->second.size());
  for (const auto& rec : it->second) {
    const uint64_t age = (tick_ >= rec.last_tick) ? (tick_ - rec.last_tick) : 0;
    out.push_back({rec.text, ComputeUserWeight(rec.commits, age), true, rec.commits});
  }
  std::sort(out.begin(), out.end(), [](const LexiconEntry& a, const LexiconEntry& b) {
    return a.log_prob > b.log_prob;
  });
  if (out.size() > max_results) out.resize(max_results);
}

void InMemoryImeLexicon::LookupEnglish(std::string_view key,
                                       bool folded_t9,
                                       bool exact_only,
                                       size_t max_results,
                                       std::vector<EnglishEntry>& out) const {
  out.clear();
  if (key.empty() || max_results == 0) return;
  const std::string norm = folded_t9 ? std::string(key) : ToLowerAscii(key);

  auto append_exact = [&](const std::unordered_map<std::string, std::vector<size_t>>& idx_map) {
    auto it = idx_map.find(norm);
    if (it == idx_map.end()) return;
    for (size_t id : it->second) {
      const auto& w = en_words_[id];
      out.push_back({w.text, w.lower, w.log_prob, true});
    }
  };

  if (folded_t9) {
    append_exact(en_by_digits_);
  } else {
    append_exact(en_by_lower_);
  }

  if (!exact_only && out.size() < max_results && norm.size() >= 2) {
    for (const auto& w : en_words_) {
      const std::string& field = folded_t9 ? w.digits : w.lower;
      if (field.size() > norm.size() && field.compare(0, norm.size(), norm) == 0) {
        out.push_back({w.text, w.lower, w.log_prob - 1.2f, false});
      }
    }
  }

  std::sort(out.begin(), out.end(), [](const EnglishEntry& a, const EnglishEntry& b) {
    if (a.exact_match != b.exact_match) return a.exact_match > b.exact_match;
    return a.log_prob > b.log_prob;
  });
  if (out.size() > max_results) out.resize(max_results);
}

float InMemoryImeLexicon::LookupBigram(std::string_view prev_word,
                                       std::string_view cur_word) const {
  if (prev_word.empty() || cur_word.empty()) return 0.0f;
  std::string key;
  key.reserve(prev_word.size() + 1 + cur_word.size());
  key.append(prev_word);
  key.push_back('\t');
  key.append(cur_word);
  auto it = bigrams_.find(key);
  return (it != bigrams_.end()) ? it->second : 0.0f;
}

void InMemoryImeLexicon::RecordCommit(InputMode mode,
                                      std::string_view text,
                                      const std::vector<uint16_t>& canonical_syllables,
                                      bool privacy_guard) {
  if (privacy_guard || text.empty() || canonical_syllables.empty()) return;
  ++tick_;
  const std::string key =
      PackKey(IsJyutpingMode(mode), canonical_syllables.data(), canonical_syllables.size());
  auto& vec = user_db_[key];
  for (auto& rec : vec) {
    if (rec.text == text) {
      ++rec.commits;
      rec.last_tick = tick_;
      return;
    }
  }
  vec.push_back({std::string(text), 1u, tick_});
}

std::string InMemoryImeLexicon::ConvertScript(std::string_view text) const {
  if (script_converter_) return script_converter_(text);
  return std::string(text);
}

#ifdef SONGYAN_IME_WITH_RIME
namespace {

size_t CountUtf8CodepointsLocal(std::string_view s) {
  size_t n = 0;
  for (unsigned char c : s) {
    if ((c & 0xC0u) != 0x80u) ++n;
  }
  return n;
}

uint32_t ExtractFuzzyFlagsFromConfig(rime::Config* config) {
  if (!config) return kFuzzyNone;
  auto list = config->GetList("speller/algebra");
  if (!list) return kFuzzyNone;
  uint32_t flags = kFuzzyNone;
  for (size_t i = 0; i < list->size(); ++i) {
    std::string rule;
    if (!list->GetValueAt(i) || !list->GetValueAt(i)->GetString(&rule)) continue;
    if (rule.rfind("fuzz/", 0) != 0) continue;
    if (rule == "fuzz/^zh/z/" || rule == "fuzz/^z(?!h)/zh/") flags |= kFuzzyZhZ;
    else if (rule == "fuzz/^ch/c/" || rule == "fuzz/^c(?!h)/ch/") flags |= kFuzzyChC;
    else if (rule == "fuzz/^sh/s/" || rule == "fuzz/^s(?!h)/sh/") flags |= kFuzzyShS;
    else if (rule == "fuzz/^n/l/" || rule == "fuzz/^l/n/") flags |= kFuzzyNL;
    else if (rule == "fuzz/^r/l/" || rule == "fuzz/^l/r/") flags |= kFuzzyRL;
    else if (rule == "fuzz/^f/h/" || rule == "fuzz/^h/f/") flags |= kFuzzyFH;
    else if (rule.find("an$/$1ang/") != std::string::npos ||
             rule.find("ang$/$1an/") != std::string::npos) {
      flags |= kFuzzyAnAng;
    } else if (rule == "fuzz/en$/eng/" || rule == "fuzz/eng$/en/") {
      flags |= kFuzzyEnEng;
    } else if (rule == "fuzz/in$/ing/" || rule == "fuzz/ing$/in/") {
      flags |= kFuzzyInIng;
    } else if (rule == "fuzz/ian$/iang/" || rule == "fuzz/iang$/ian/") {
      flags |= kFuzzyIanIang;
    } else if (rule == "fuzz/uan$/uang/" || rule == "fuzz/uang$/uan/") {
      flags |= kFuzzyUanUang;
    }
  }
  return flags;
}

uint8_t ExtractAllowedPacksFromConfig(rime::Config* config, uint8_t default_packs) {
  if (!config) return default_packs;
  auto list = config->GetList("songyan_lm/allowed_packs");
  if (!list || list->size() == 0) return default_packs;
  uint8_t mask = kPackNone;
  for (size_t i = 0; i < list->size(); ++i) {
    std::string name;
    if (!list->GetValueAt(i) || !list->GetValueAt(i)->GetString(&name)) continue;
    if (name == "cmn") mask |= kPackCmn;
    else if (name == "yue") mask |= kPackYue;
    else if (name == "en") mask |= kPackEn;
  }
  return (mask != kPackNone) ? mask : default_packs;
}

std::string ResolveOpenccConfigPath(const std::string& filename) {
  if (filename.empty()) return {};
  auto& deployer = rime::Service::instance().deployer();
  namespace fs = std::filesystem;
  const fs::path user_p = fs::path(deployer.user_data_dir) / "opencc" / filename;
  if (fs::exists(user_p)) return user_p.string();
  const fs::path shared_p = fs::path(deployer.shared_data_dir) / "opencc" / filename;
  if (fs::exists(shared_p)) return shared_p.string();
  return {};
}

class RimeTableLexicon final : public IImeLexicon {
 public:
  RimeTableLexicon(rime::Schema* schema,
                   rime::Context* context,
                   InputMode mode,
                   const void* sygr_model_ptr,
                   const std::string& fallback_source_schema_id = {})
      : mode_(mode), sygr_model_(sygr_model_ptr) {
    if (!schema) return;

    // 1. Primary Dictionary (zero-copy mmap tables shared with librime).
    if (auto* dict_comp = rime::Dictionary::Require("dictionary")) {
      rime::Ticket dict_ticket(schema, "translator");
      dict_.reset(dict_comp->Create(dict_ticket));
      if (dict_ && !dict_->Load()) dict_.reset();

      // Secondary English dictionary (`songyan_en`). T9 companion schemas (`keyboard_<hash>_9`)
      // may omit the `songyan_en:` block, so fall back to the source schema when available.
      rime::Ticket en_ticket(schema, "songyan_en");
      en_dict_.reset(dict_comp->Create(en_ticket));
      if (en_dict_ && !en_dict_->Load()) en_dict_.reset();
      if (!en_dict_ && !fallback_source_schema_id.empty() &&
          fallback_source_schema_id != schema->schema_id()) {
        rime::Schema source_schema(fallback_source_schema_id);
        rime::Ticket src_en_ticket(&source_schema, "songyan_en");
        en_dict_.reset(dict_comp->Create(src_en_ticket));
        if (en_dict_ && !en_dict_->Load()) en_dict_.reset();
      }
    }

    if (!dict_ || !dict_->loaded() || !dict_->primary_table()) return;

    // 2. Build dense O(1) canonical SyllableId -> rime::SyllableId index & calibrate log-prob norm.
    const size_t count = IsJyutpingMode(mode_) ? kJyutpingSyllableCount : kMandarinSyllableCount;
    our_to_rime_.assign(count, -1);
    auto* primary = dict_->primary_table().get();
    float max_w = 6.0f;
    size_t empty_run = 0;
    for (rime::SyllableId rid = 0; rid < 8192; ++rid) {
      std::string syl = primary->GetSyllableById(rid);
      if (syl.empty()) {
        if (++empty_run > 64 && rid > 1024) break;
        continue;
      }
      empty_run = 0;
      const uint16_t our_id = LookupSyllableId(mode_, syl);
      if (our_id != kInvalidSyllableId && our_id < our_to_rime_.size() &&
          our_to_rime_[our_id] < 0) {
        our_to_rime_[our_id] = rid;
        rime::TableAccessor acc = primary->QueryWords(rid);
        if (!acc.exhausted()) {
          if (const auto* e = acc.entry()) {
            max_w = std::max(max_w, static_cast<float>(e->weight));
          }
        }
      }
    }
    base_norm_ = max_w + 1.5f;

    // Calibrate English dictionary log-prob baseline.
    if (en_dict_ && en_dict_->loaded() && en_dict_->primary_table()) {
      float en_max = 6.0f;
      auto* en_tbl = en_dict_->primary_table().get();
      for (rime::SyllableId rid = 0; rid < 512; ++rid) {
        std::string s = en_tbl->GetSyllableById(rid);
        if (s.empty()) continue;
        rime::TableAccessor acc = en_tbl->QueryWords(rid);
        if (!acc.exhausted()) {
          if (const auto* e = acc.entry()) {
            en_max = std::max(en_max, static_cast<float>(e->weight));
          }
        }
      }
      en_base_norm_ = en_max + 1.5f;
    }

    // 3. Attach live UserDictionary (shared LevelDB handle via Rime db_pool_).
    if (auto* user_comp = rime::UserDictionary::Require("user_dictionary")) {
      rime::Ticket user_ticket(schema, "translator");
      user_dict_.reset(user_comp->Create(user_ticket));
      if (user_dict_) {
        user_dict_->Attach(dict_->primary_table(), dict_->prism());
        if (!user_dict_->Load()) user_dict_.reset();
      }
    }

    // 4. Attach OpenCC SimpleConverter matching active Context script option.
    InitOpencc(schema->config(), context);
    valid_ = true;
  }

  bool IsValid() const { return valid_; }

  void LookupWords(InputMode mode,
                   const uint16_t* syllable_ids,
                   size_t len,
                   size_t max_results,
                   std::vector<LexiconEntry>& out) const override {
    out.clear();
    if (!valid_ || !dict_ || !syllable_ids || len == 0 || max_results == 0) return;
    if (IsJyutpingMode(mode) != IsJyutpingMode(mode_)) return;

    rime::Code code;
    code.reserve(len);
    for (size_t i = 0; i < len; ++i) {
      if (syllable_ids[i] >= our_to_rime_.size()) return;
      const rime::SyllableId rid = our_to_rime_[syllable_ids[i]];
      if (rid < 0) return;
      code.push_back(rid);
    }

    const size_t max_scan = (len > 3) ? 128 : 48;
    for (const auto& table : dict_->tables()) {
      if (!table || !table->IsOpen()) continue;
      rime::TableAccessor acc =
          (len == 1) ? table->QueryWords(code[0]) : table->QueryPhrases(code);
      size_t scanned = 0;
      size_t taken = 0;
      while (!acc.exhausted() && taken < max_results && scanned < max_scan) {
        ++scanned;
        if (len > 3) {
          const auto* ec = acc.extra_code();
          if (!ec || ec->size != len - 3) {
            acc.Next();
            continue;
          }
          bool match = true;
          for (size_t j = 0; j < len - 3; ++j) {
            if (ec->at[j] != code[3 + j]) {
              match = false;
              break;
            }
          }
          if (!match) {
            acc.Next();
            continue;
          }
        }
        if (const auto* e = acc.entry()) {
          std::string txt = table->GetEntryText(*e);
          if (!txt.empty() && CountUtf8CodepointsLocal(txt) == len) {
            const float lp = static_cast<float>(e->weight) - base_norm_;
            bool merged = false;
            for (auto& existing : out) {
              if (existing.text == txt) {
                if (lp > existing.log_prob) existing.log_prob = lp;
                merged = true;
                break;
              }
            }
            if (!merged) {
              out.push_back({std::move(txt), lp, false, 0});
              ++taken;
            }
          }
        }
        acc.Next();
      }
    }
    std::sort(out.begin(), out.end(), [](const LexiconEntry& a, const LexiconEntry& b) {
      return a.log_prob > b.log_prob;
    });
    if (out.size() > max_results) out.resize(max_results);
  }

  void LookupSingleChars(InputMode mode,
                         uint16_t syllable_id,
                         size_t offset,
                         size_t limit,
                         std::vector<LexiconEntry>& out,
                         bool& has_more) const override {
    out.clear();
    has_more = false;
    if (!valid_ || !dict_ || IsJyutpingMode(mode) != IsJyutpingMode(mode_)) return;
    if (syllable_id >= our_to_rime_.size()) return;
    const rime::SyllableId rid = our_to_rime_[syllable_id];
    if (rid < 0) return;

    std::unordered_set<std::string> seen;
    size_t idx = 0;
    for (const auto& table : dict_->tables()) {
      if (!table || !table->IsOpen()) continue;
      rime::TableAccessor acc = table->QueryWords(rid);
      while (!acc.exhausted()) {
        if (const auto* e = acc.entry()) {
          std::string txt = table->GetEntryText(*e);
          if (!txt.empty() && CountUtf8CodepointsLocal(txt) == 1 && seen.insert(txt).second) {
            if (idx >= offset && out.size() < limit) {
              out.push_back(
                  {std::move(txt), static_cast<float>(e->weight) - base_norm_, false, 0});
            } else if (out.size() >= limit) {
              has_more = true;
              return;
            }
            ++idx;
          }
        }
        acc.Next();
      }
    }
  }

  void LookupUserWords(InputMode mode,
                       const uint16_t* syllable_ids,
                       size_t len,
                       size_t max_results,
                       std::vector<LexiconEntry>& out) const override {
    out.clear();
    if (!valid_ || !user_dict_ || !user_dict_->loaded() || !syllable_ids || len == 0 ||
        max_results == 0) {
      return;
    }
    if (IsJyutpingMode(mode) != IsJyutpingMode(mode_)) return;

    // UserDictionary::LookupWords expects space-separated syllables with NO trailing space
    // (it checks key[len] == ' ' against stored "<syl1> <syl2> \t<text>").
    std::string key;
    for (size_t i = 0; i < len; ++i) {
      if (i > 0) key.push_back(' ');
      key.append(SyllableSpelling(mode, syllable_ids[i]));
    }
    if (auto cit = user_lookup_cache_.find(key); cit != user_lookup_cache_.end()) {
      const size_t n = std::min(max_results, cit->second.size());
      out.assign(cit->second.begin(), cit->second.begin() + static_cast<std::ptrdiff_t>(n));
      return;
    }

    const std::string exact_custom_code = key + " ";
    std::vector<LexiconEntry> cached;
    rime::UserDictEntryIterator it;
    user_dict_->LookupWords(&it, key, /*predictive=*/false, 8);
    while (!it.exhausted() && cached.size() < 8) {
      if (auto e = it.Peek()) {
        if (e->custom_code == exact_custom_code && !e->text.empty() && e->commit_count > 0) {
          const float w = ComputeUserWeight(static_cast<uint32_t>(e->commit_count), 0);
          cached.push_back({e->text, w, true, static_cast<uint32_t>(e->commit_count)});
        }
      }
      it.Next();
    }
    std::sort(cached.begin(), cached.end(), [](const LexiconEntry& a, const LexiconEntry& b) {
      return a.log_prob > b.log_prob;
    });
    const size_t n = std::min(max_results, cached.size());
    out.assign(cached.begin(), cached.begin() + static_cast<std::ptrdiff_t>(n));
    if (user_lookup_cache_.size() >= 4096) user_lookup_cache_.clear();
    user_lookup_cache_.emplace(std::move(key), std::move(cached));
  }

  void LookupEnglish(std::string_view key,
                     bool folded_t9,
                     bool exact_only,
                     size_t max_results,
                     std::vector<EnglishEntry>& out) const override {
    out.clear();
    if (!en_dict_ || !en_dict_->loaded() || key.empty() || max_results == 0) return;

    if (folded_t9) {
      EnsureEnT9Index();
      const std::string digits(key);
      auto it = en_t9_index_.find(digits);
      if (it != en_t9_index_.end()) {
        for (const auto& item : it->second) {
          out.push_back({item.text, item.lower, item.log_prob, true});
          if (out.size() >= max_results) break;
        }
      }
      return;
    }

    const std::string lower = ToLowerAscii(key);
    // O(len) zero-allocation Prism double-array fast-reject for exact CSW span checks.
    if (exact_only && en_dict_->prism()) {
      int prism_val = -1;
      if (!en_dict_->prism()->GetValue(lower, &prism_val) || prism_val < 0) return;
    }
    rime::DictEntryIterator dit;
    en_dict_->LookupWords(&dit, lower, /*predictive=*/!exact_only, max_results * 4);
    std::unordered_set<std::string> seen;
    while (!dit.exhausted() && out.size() < max_results * 2) {
      if (auto e = dit.Peek()) {
        if (!e->text.empty() && seen.insert(e->text).second) {
          const std::string elow = ToLowerAscii(e->text);
          const bool exact = (elow == lower);
          if (!exact_only || exact) {
            // `Dictionary::LookupWords` returns normalized negative log-probabilities
            // (`log(freq / total)` ~ -6..-14), whereas `Table::QueryWords` returns positive
            // `log(count)` calibrated against `en_base_norm_`. Align both onto the CJK
            // log-prob scale without double-subtracting `en_base_norm_`.
            const float raw_w = static_cast<float>(e->weight);
            const float norm_lp = (raw_w <= 0.0f) ? (raw_w + 3.5f) : (raw_w - en_base_norm_);
            const float lp = norm_lp - (exact ? 0.0f : 1.2f);
            out.push_back({e->text, elow, lp, exact});
          }
        }
      }
      dit.Next();
    }
    std::sort(out.begin(), out.end(), [](const EnglishEntry& a, const EnglishEntry& b) {
      if (a.exact_match != b.exact_match) return a.exact_match > b.exact_match;
      return a.log_prob > b.log_prob;
    });
    if (out.size() > max_results) out.resize(max_results);
  }

  float LookupBigram(std::string_view prev_word,
                     std::string_view cur_word) const override {
#ifdef SONGYAN_IME_WITH_V10
    if (sygr_model_ && !prev_word.empty() && !cur_word.empty()) {
      std::string p(prev_word);
      std::string c(cur_word);
      const double q = sygr_query(static_cast<const SygrModel*>(sygr_model_), p.c_str(), c.c_str(), 0);
      // Offset default -4.0 edge penalty so bigram boost is centered around 0.
      return static_cast<float>(std::clamp(q + 4.0, -3.0, 3.0));
    }
#else
    (void)prev_word;
    (void)cur_word;
#endif
    return 0.0f;
  }

  void RecordCommit(InputMode mode,
                    std::string_view text,
                    const std::vector<uint16_t>& canonical_syllables,
                    bool privacy_guard) override {
    if (privacy_guard || !valid_ || !user_dict_ || !user_dict_->loaded() || text.empty() ||
        canonical_syllables.empty()) {
      return;
    }
    if (IsJyutpingMode(mode) != IsJyutpingMode(mode_)) return;

    rime::DictEntry entry;
    entry.text.assign(text);
    entry.code.reserve(canonical_syllables.size());
    for (uint16_t sid : canonical_syllables) {
      if (sid >= our_to_rime_.size() || our_to_rime_[sid] < 0) return;
      entry.code.push_back(our_to_rime_[sid]);
      entry.custom_code.append(SyllableSpelling(mode, sid));
      entry.custom_code.push_back(' ');
    }
    user_dict_->UpdateEntry(entry, /*commits=*/1);
    user_lookup_cache_.clear();
  }

  std::string ConvertScript(std::string_view text) const override {
    if (!opencc_ || text.empty()) return std::string(text);
    try {
      return opencc_->Convert(std::string(text));
    } catch (...) {
      return std::string(text);
    }
  }

 private:
  struct EnT9Item {
    std::string text;
    std::string lower;
    float log_prob = -10.0f;
  };

  void InitOpencc(rime::Config* config, rime::Context* context) {
    if (!context) return;
    std::string cfg_name;
    if (IsJyutpingMode(mode_)) {
      if (context->get_option("simplification")) {
        cfg_name = "hk2s.json";
        if (config) config->GetString("simplification/opencc_config", &cfg_name);
      }
    } else {
      if (context->get_option("zht")) {
        cfg_name = "s2t.json";
        if (config) config->GetString("zht/opencc_config", &cfg_name);
      } else if (context->get_option("zh_tw")) {
        cfg_name = "s2twp.json";
        if (config) config->GetString("zh_tw/opencc_config", &cfg_name);
      } else if (context->get_option("zh_hk")) {
        cfg_name = "s2hk.json";
        if (config) config->GetString("zh_hk/opencc_config", &cfg_name);
      }
    }
    if (cfg_name.empty()) return;
    const std::string resolved = ResolveOpenccConfigPath(cfg_name);
    if (resolved.empty()) return;
    try {
      opencc_ = std::make_unique<opencc::SimpleConverter>(resolved);
    } catch (...) {
      opencc_.reset();
    }
  }

  void EnsureEnT9Index() const {
    if (en_t9_built_ || !en_dict_ || !en_dict_->primary_table()) return;
    en_t9_built_ = true;
    auto* tbl = en_dict_->primary_table().get();
    size_t empty_run = 0;
    for (rime::SyllableId rid = 0; rid < 120000; ++rid) {
      std::string syl = tbl->GetSyllableById(rid);
      if (syl.empty()) {
        if (++empty_run > 128 && rid > 1024) break;
        continue;
      }
      empty_run = 0;
      if (syl.size() < 2 || syl.size() > 18) continue;
      const std::string digits = LettersToT9Digits(syl);
      if (digits.size() != syl.size()) continue;
      rime::TableAccessor acc = tbl->QueryWords(rid);
      int taken = 0;
      while (!acc.exhausted() && taken < 2) {
        if (const auto* e = acc.entry()) {
          std::string txt = tbl->GetEntryText(*e);
          if (!txt.empty()) {
            const float lp = static_cast<float>(e->weight) - en_base_norm_;
            auto& vec = en_t9_index_[digits];
            vec.push_back({std::move(txt), syl, lp});
            std::sort(vec.begin(), vec.end(), [](const EnT9Item& a, const EnT9Item& b) {
              return a.log_prob > b.log_prob;
            });
            if (vec.size() > 4) vec.resize(4);
            ++taken;
          }
        }
        acc.Next();
      }
    }
  }

  InputMode mode_ = InputMode::kPinyin26;
  const void* sygr_model_ = nullptr;
  std::unique_ptr<rime::Dictionary> dict_;
  std::unique_ptr<rime::Dictionary> en_dict_;
  std::unique_ptr<rime::UserDictionary> user_dict_;
  std::unique_ptr<opencc::SimpleConverter> opencc_;
  std::vector<rime::SyllableId> our_to_rime_;
  float base_norm_ = 16.0f;
  float en_base_norm_ = 14.0f;
  mutable bool en_t9_built_ = false;
  mutable std::unordered_map<std::string, std::vector<EnT9Item>> en_t9_index_;
  mutable std::unordered_map<std::string, std::vector<LexiconEntry>> user_lookup_cache_;
  bool valid_ = false;
};

}  // namespace

std::shared_ptr<IImeLexicon> CreateRimeTableLexiconForSession(
    uintptr_t rime_session_id,
    bool is_t9_layout,
    RimeSessionBindingInfo* out_info,
    const void* sygr_model_ptr) {
  if (out_info) *out_info = RimeSessionBindingInfo{};
  auto session = rime::Service::instance().GetSession(rime_session_id);
  if (!session || !session->schema()) return nullptr;

  rime::Schema* schema = session->schema();
  rime::Context* ctx = session->context();
  std::string effective_schema_id = schema->schema_id();
  SchemaRoute route = RouteSongyanSchema(effective_schema_id, is_t9_layout);
  if (!route.handled && is_t9_layout && schema->config()) {
    // Generated 9-key companion schemas (`keyboard_<hash>_9`) declare their canonical parent
    // under `keyboard_adapter/source_schema`; route them natively when T9 layout is active.
    std::string source_schema_id;
    if (schema->config()->GetString("keyboard_adapter/source_schema", &source_schema_id) &&
        !source_schema_id.empty()) {
      const SchemaRoute src_route = RouteSongyanSchema(source_schema_id, /*is_t9_layout=*/true);
      if (src_route.handled) {
        effective_schema_id = source_schema_id;
        route = src_route;
      }
    }
  }
  if (!route.handled) return nullptr;  // Fail closed to librime for non-Songyan schemas.

  auto lex =
      std::make_shared<RimeTableLexicon>(schema, ctx, route.mode, sygr_model_ptr, effective_schema_id);
  if (!lex->IsValid()) return nullptr;

  if (out_info) {
    out_info->valid = true;
    out_info->schema_id = effective_schema_id;
    out_info->mode = route.mode;
    out_info->dp_layout = route.dp_layout;
    out_info->allowed_packs =
        ExtractAllowedPacksFromConfig(schema->config(), route.allowed_packs);
    out_info->fuzzy_flags = ExtractFuzzyFlagsFromConfig(schema->config());
    if (ctx) {
      // Strictly decoupled from `songyan_lm.enabled` so disabling the neural LM in
      // settings never silently disables normal UserDictionary learning.
      out_info->privacy_guard = (ctx->get_property("no_personalized_learning") == "1");
      out_info->context_left = ctx->get_property("songyan_lm.context");
    }
  }
  return lex;
}
#endif

}  // namespace songyan::ime
