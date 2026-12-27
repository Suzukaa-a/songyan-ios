// Original Songyan implementation; GPL-3.0-only (see repository LICENSE).
#ifndef SONGYAN_IME_SPELLING_H_
#define SONGYAN_IME_SPELLING_H_

#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstring>
#include <memory>
#include <string_view>
#include <type_traits>
#include <vector>

#include "songyan_ime_lexicon.h"

namespace songyan::ime {

// The dictionary is indexed once by canonical syllable. Only the small keyboard
// alphabet changes between layouts. A word can use one edit and a sentence two.
class SpellingIndex {
  float EditCost(std::string_view input, std::string_view correct) const {
    const size_t n = std::min(input.size(), correct.size());
    size_t p = 0;
    while (p < n && input[p] == correct[p]) ++p;
    if (input.size() != correct.size()) {
      auto a = input.size() < correct.size() ? input : correct;
      auto b = input.size() < correct.size() ? correct : input;
      return a.substr(p) == b.substr(p + 1) ? 1.f : -1.f;
    }
    if (p == n) return 0.f;
    if (p + 1 < n && input[p] == correct[p + 1] && input[p + 1] == correct[p] &&
        input.substr(p + 2) == correct.substr(p + 2))
      return 1.f;
    if (input.substr(p + 1) != correct.substr(p + 1)) return -1.f;
    if (numeric) {
      int x = int(input[p]) - '1', y = int(correct[p]) - '1';
      return std::abs(x / 3 - y / 3) + std::abs(x % 3 - y % 3) == 1 ? 1.f : 1.65f;
    }
    if (input[p] < 'a' || input[p] > 'z' || correct[p] < 'a' || correct[p] > 'z') return 1.65f;
    if (!fold.empty())
      return neighbors[input[p] - 'a'] & (1u << (correct[p] - 'a')) ? 1.f : -1.f;
    auto& centers = QwertyKeyCenters();
    auto a = centers[input[p] - 'a'], b = centers[correct[p] - 'a'];
    float dx = a.col - b.col, dy = a.row - b.row;
    return dx * dx + dy * dy <= 1.5625f ? 1.f : 1.65f;
  }

  struct SpellingArc {
    uint16_t id;
    uint16_t end;
    float edit;
    uint16_t second = kInvalidSyllableId;
  };
  struct CandidateStep {
    std::vector<SpellingArc> arcs;
    std::vector<SpellingMatch> best;
    float suffix = 3.f;
  };

  struct Header {
    char magic[4];
    uint32_t version, count, nodes, size;
  };
#pragma pack(push, 1)
  struct Node {
    uint32_t first, offset;
    uint16_t id;
  };
#pragma pack(pop)
  struct Letter {
    std::string keys;
    uint16_t id;
  };
  void* mapping = MAP_FAILED;
  size_t bytes = 0;
  const Node* nodes = nullptr;
  const char* words = nullptr;
  std::vector<uint16_t> names;
  std::vector<Letter> alphabet;
  uint32_t count = 0, size = 0;
  bool numeric = false;
  bool is_double_pinyin = false;
  static constexpr size_t kMaxFoldedKeys = 40;
  std::string fold;
  std::array<uint32_t, 26> neighbors{};

 public:
  template <class Visit>
  void VisitWords(uint32_t child, size_t length, Visit visit) const {
    uint32_t offset = nodes[child].offset, stop = nodes[child + 1].offset;
    if (stop > size || stop < offset || stop - offset > 12 * (3 + 4 * length)) return;
    while (offset < stop) {
      if (stop - offset < 3) break;
      int16_t val;
      std::memcpy(&val, words + offset, 2);
      size_t len = uint8_t(words[offset + 2]);
      offset += 3;
      if (!len || len > stop - offset) break;
      auto piece = std::string_view(words + offset, len);
      offset += len;
      if (val <= 0 && IsHanWord(piece, length) && !visit(piece, val)) break;
    }
  }

  SpellingIndex() = default;
  SpellingIndex(const SpellingIndex&) = delete;
  SpellingIndex& operator=(const SpellingIndex&) = delete;
  ~SpellingIndex() {
    if (mapping != MAP_FAILED) munmap(mapping, bytes);
  }
  bool CanSwapPairs(std::string_view raw) const {
    return is_double_pinyin && !fold.empty() && raw.size() <= 10 && raw.size() % 2 == 0;
  }

  // Keep repeated taps and hits on neighboring keys eligible for removal.
  bool HasDistinctTrailingKey(std::string_view raw) const {
    if (is_double_pinyin) return false;
    const char from = raw[raw.size() - 2], to = raw.back();
    return from != to && !(neighbors[from - 'a'] & (1u << (to - 'a'))) &&
           !HasBrokenFoldedSpelling(raw.substr(0, raw.size() - 1));
  }

  // An omitted key must be inside the last syllable. Earlier syllables
  // must be fully spelled, so an extra key after a complete word stays live.
  bool CompletesFoldedFinal(std::string_view raw, const SpellingMatch& word) const {
    if (is_double_pinyin || fold.empty() || word.tail_offset || word.ids.size() < 2) return false;
    for (size_t i = 0; i + 1 < word.ids.size(); ++i) {
      for (char c : SyllableSpelling(InputMode::kPinyin26, word.ids[i])) {
        if (raw.empty() || raw.front() != fold[c - 'a']) return false;
        raw.remove_prefix(1);
      }
    }
    const auto last = SyllableSpelling(InputMode::kPinyin26, word.ids.back());
    return raw.size() >= 2 && last.size() == raw.size() + 1 &&
           raw.front() == fold[last.front() - 'a'] && raw.back() == fold[last.back() - 'a'];
  }

  // Project both the spelling and the touch neighborhood onto physical keys.
  void Fold(const std::string& keys) {
    fold = keys;
    for (auto& entry : alphabet)
      for (char& ch : entry.keys)
        if (ch >= 'a' && ch <= 'z') ch = fold[ch - 'a'];
    for (char ch = 'a'; ch <= 'z'; ++ch) {
      auto& mask = neighbors[fold[ch - 'a'] - 'a'];
      for (auto key : GetQwertyNeighbors(ch))
        mask |= 1u << (fold[key.key - 'a'] - 'a');
    }
  }

  bool AcceptsFoldedKeys(std::string_view raw) const {
    return raw.size() >= 4 && raw.size() <= kMaxFoldedKeys &&
           raw.find_first_not_of(fold) == std::string_view::npos;
  }

  bool HasBrokenFoldedSpelling(std::string_view raw) const {
    std::array<bool, kMaxFoldedKeys + 1> hit{};
    hit[0] = true;
    for (size_t i = 0; i < raw.size(); ++i) {
      if (!hit[i]) continue;
      for (const auto& entry : alphabet) {
        if (raw.substr(i, entry.keys.size()) == entry.keys) hit[i + entry.keys.size()] = true;
      }
    }
    return !hit[raw.size()];
  }

  bool Open(const char* path, InputMode mode, DoublePinyinLayout layout) {
    is_double_pinyin = (mode == InputMode::kDoublePinyin);
    const int fd = open(path, O_RDONLY);
    if (fd < 0) return false;
    struct stat st{};
    if (fstat(fd, &st) || !S_ISREG(st.st_mode) || st.st_size < off_t(sizeof(Header))) {
      close(fd);
      return false;
    }
    bytes = size_t(st.st_size);
    mapping = mmap(nullptr, bytes, PROT_READ, MAP_PRIVATE, fd, 0);
    close(fd);
    if (mapping == MAP_FAILED) return false;
    Header h{};
    std::memcpy(&h, mapping, sizeof(h));
    if (std::memcmp(h.magic, "SYKI", 4) || h.version != 1 || !h.count || h.count > 1024 || !h.nodes ||
        sizeof(h) + 8ull * h.count + (1ull + h.nodes) * sizeof(Node) + h.size != bytes)
      return false;
    const char* symbols = static_cast<const char*>(mapping) + sizeof(h);
    nodes = reinterpret_cast<const Node*>(symbols + 8 * h.count);
    words = reinterpret_cast<const char*>(nodes + size_t(h.nodes) + 1);
    count = h.nodes;
    size = h.size;
    numeric = mode == InputMode::kT9NineKey;
    for (uint32_t i = 0; i < h.count; ++i) {
      const char* s = symbols + i * 8;
      if (!*s || s[7]) return false;
      auto id = LookupSyllableId(mode, s);
      names.push_back(id);
      if (id == kInvalidSyllableId) continue;
      std::string code(s), other;
      if (numeric)
        code = LettersToT9Digits(code);
      else if (mode == InputMode::kDoublePinyin)
        code = EncodeDoublePinyin(code, layout, &other);
      if (!code.empty()) alphabet.push_back({std::move(code), uint16_t(i)});
      if (!other.empty()) alphabet.push_back({std::move(other), uint16_t(i)});
    }
    return !alphabet.empty() && nodes[0].first == 1 && nodes[0].offset == 0 &&
           nodes[count].first == count && nodes[count].offset == size;
  }

 public:
  // The package is external input. Validate only the accessed ranges so opening
  // a scheme does not page the entire word list into the keyboard.
  static bool IsHanWord(std::string_view text, size_t length) {
    for (size_t i = 0; i < length; ++i) {
      if (text.empty()) return false;
      const auto first = static_cast<uint8_t>(text[0]);
      const size_t n = first == 0xf0 ? 4 : first >= 0xe3 && first <= 0xe9 ? 3 : 0;
      if (!n || n > text.size()) return false;
      uint32_t cp = first & (0x7f >> n);
      for (size_t j = 1; j < n; ++j) {
        auto b = static_cast<uint8_t>(text[j]);
        if ((b & 0xc0u) != 0x80u) return false;
        cp = (cp << 6) | (b & 0x3fu);
      }
      if (!(n == 3 && cp >= 0x3400 && cp <= 0x9fff) && !(n == 4 && cp >= 0x20000 && cp <= 0x323af))
        return false;
      text.remove_prefix(n);
    }
    return text.empty();
  }

 private:
  uint32_t next(uint32_t at, uint16_t label) const {
    uint32_t left = nodes[at].first, right = nodes[at + 1].first;
    if (right > count || left <= at || left >= right) return 0;
    uint32_t end = right;
    while (left < right) {
      uint32_t mid = left + (right - left) / 2;
      if (nodes[mid].id < label)
        left = mid + 1;
      else
        right = mid;
    }
    return left != end && nodes[left].id == label ? left : 0;
  }
  template <class Generation>
  void expand(std::vector<CandidateStep>& paths, std::string_view raw,
              const Generation& generation, bool swaps_only, float limit) const {
    const size_t n = raw.size();
    paths[n].suffix = 0;
    for (int start = int(n) - 1; start >= 0; --start) {
      if (generation.stale()) return;
      auto& path = paths[start];
      for (auto& entry : alphabet) {
        auto& code = entry.keys;
        const size_t k = code.size();
        // A single insertion, deletion, substitution or swap leaves at least
        // one key in common between the first two positions on either side.
        if (k > 1 && raw[start] != code[0] && raw[start] != code[1] &&
            (size_t(start + 1) == n ||
             (raw[start + 1] != code[0] && raw[start + 1] != code[1])))
          continue;
        for (size_t len = std::max<size_t>(1, k - 1); len <= k + 1 && start + len <= n; ++len) {
          if (swaps_only && len != k) continue;
          auto& end = paths[start + len];
          if (end.suffix + (len != k) > limit) continue;
          auto cost = EditCost(raw.substr(start, len), code);
          if (cost < 0 || cost + end.suffix > limit) continue;
          if (swaps_only && cost > 0.f &&
              (len != 2 || raw[start] != code[1] || raw[start + 1] != code[0])) continue;
          path.arcs.push_back({entry.id, uint16_t(start + len), cost});
          path.suffix = std::min(path.suffix, cost + end.suffix);
        }
        // One transposition may straddle two syllables in a single word.
        const auto split = start + k;
        if (split < n && raw[split - 1] != raw[split] && code.back() == raw[split] &&
            raw.substr(start, k - 1) == std::string_view(code).substr(0, k - 1)) {
          for (auto& other : alphabet) {
            const auto end = split + other.keys.size();
            if (end > n || paths[end].suffix + 1.f > limit || other.keys.front() != raw[split - 1]) continue;
            if (raw.substr(split + 1, other.keys.size() - 1) !=
                std::string_view(other.keys).substr(1))
              continue;
            path.arcs.push_back({entry.id, uint16_t(end), 1.f, other.id});
            path.suffix = std::min(path.suffix, 1.f + paths[end].suffix);
          }
        }
      }
      std::sort(path.arcs.begin(), path.arcs.end(), [](auto& x, auto& y) { return x.edit < y.edit; });
    }
  }

 public:
  template <class Generation, class Prepare = std::nullptr_t, class Delta = std::nullptr_t>
  std::vector<SpellingMatch> Match(
      std::string_view raw, const Generation& generation,
      const std::function<float(const std::string&)>& grammar = {}, bool swaps_only = false,
      Prepare prepare = nullptr, bool initials = false, Delta score_tail = nullptr) const {
    size_t n = raw.size();
    // Bound the lattice before allocation, allowing up to 64 full-length syllables.
    if (n < 3 || n > 64 * kMaxSyllableKeys) return {};
    const bool single_word = swaps_only || (fold.empty() && n < kMinSentenceSpellingKeys);
    const float limit = single_word || !fold.empty() ? 1.f : 2.1f;
    std::vector<CandidateStep> paths(n + 1);
    if (initials) {
      // A missing vowel here is deliberate. Match initials directly, then
      // rank prefixes with the same grammar beam as other ambiguous codes.
      for (auto& path : paths) path.suffix = 0;
      for (size_t i = 0; i < n; ++i) {
        const bool digraph = i + 1 < n && raw[i + 1] == 'h';
        for (const auto& entry : alphabet) {
          if (entry.keys.front() != raw[i]) continue;
          if (digraph && entry.keys.size() > 1 && entry.keys[1] == 'h')
            paths[i].arcs.push_back({entry.id, uint16_t(i + 2), 0});
          paths[i].arcs.push_back({entry.id, uint16_t(i + 1), 0});
        }
      }
    } else {
      expand(paths, raw, generation, swaps_only, limit);
    }
    if (generation.stale() || paths[0].suffix > limit) return {};
    // A valid digit string already has many readings. Two speculative
    // corrections can exhaust the visit budget before reaching the last key.
    // Keep one neighboring edit, or the full budget for an invalid spelling.
    const bool needs_repair = paths[0].suffix > 0.f;
    const float max_edit = numeric && !needs_repair ? 1.f : limit;
    // Only ambiguous keys and broken spellings need extra context before
    // pruning. Exact alphabetic readings benefit more from their word prior.
    const bool ambiguous = initials || numeric || !fold.empty() || needs_repair;
    // A valid compact spelling only needs alternatives beneath the original choices.
    const bool suggestions_only = !fold.empty() && !needs_repair;
    constexpr size_t max_width = 36;
    constexpr bool incremental = !std::is_same_v<Delta, std::nullptr_t>;
    const bool ranked = incremental || grammar;
    const size_t width = ranked && !suggestions_only ? (ambiguous ? max_width : 20) : 12;
    const size_t survivors = suggestions_only ? 6 : (ambiguous ? 14 : 10);
    auto rank = [&](std::vector<SpellingMatch>& choices) {
      if (!ranked) return;
      if constexpr (!std::is_same_v<Prepare, std::nullptr_t>) {
        if (choices.empty() || generation.stale()) return;
        // Every beam entry will be scored. Give the kernel a head start before
        // the first lookup blocks on a cold grammar page.
        std::array<const char*, max_width> words;
        for (size_t i = 0; i < choices.size(); ++i) words[i] = choices[i].text.c_str();
        prepare(words.data(), choices.size());
      }
      for (auto& c : choices) {
        if (generation.stale()) return;
        float context;
        if constexpr (incremental) {
          c.grammar_sum += score_tail(c.text, c.tail_offset);
          context = static_cast<float>(c.grammar_sum);
        } else {
          context = grammar(c.text);
        }
        c.logp = ambiguous ? .35f * c.lexical_logp + .65f * context
                           : .6f * c.lexical_logp + .4f * context;
        if (numeric) c.logp -= 2.f * c.edit;
      }
      std::stable_sort(choices.begin(), choices.end(),
                       [](const auto& x, const auto& y) { return x.score() > y.score(); });
      if (choices.size() > survivors) choices.resize(survivors);
    };
    // Bound work for very ambiguous digits and imported dictionaries.
    size_t visits = 0;
    constexpr size_t max_visits = 180000;
    paths[0].best.push_back({});
    std::array<uint16_t, 12> ids{};
    // Word frequency alone can prune the right sentence before its final
    // word meets the grammar. Track a small set of complete T9 readings
    // scored at each word boundary. They never consume the repair beam.
    constexpr size_t kExactWidth = 4;
    struct ExactPath {
      SpellingMatch match;
      float score;
    };
    const bool track_exact =
        incremental && numeric && n >= 20 && !needs_repair && !initials && !single_word;
    std::vector<std::vector<ExactPath>> exact(track_exact ? n + 1 : 0);
    if (track_exact) exact[0].push_back({{}, 0.f});
    auto extend_exact = [&](auto& incoming, uint32_t child, size_t length, size_t end) {
      if constexpr (incremental) {
        auto& out = exact[end];
        size_t words_seen = 0;
        VisitWords(child, length, [&](std::string_view piece, int16_t val) {
          const float lp = float(val) / 256.f + 2.f;
          // Invert build_key_index.py's bundled .35 length bias and 1.35
          // scale for this proposal only. log(weight / 1e8) plus the
          // default SYGR edge prior is approximately
          // 1.35 * (lp + 3.2 - .35 * (length - 1)) - log(10) - 4.
          // The ordinary scorer still receives the original lexical lp.
          const float word_score = 1.35f * lp - 1.51f - .4725f * float(length);
          for (auto& path : incoming) {
            const float prior = path.score + word_score;
            if (out.size() == kExactWidth && out.back().score >= prior) break;
            // Most extensions never survive. Borrow the prefix buffer and
            // copy text and reading IDs only when the new path qualifies.
            auto& prefix = path.match.text;
            const size_t offset = prefix.size();
            prefix.append(piece);
            const double delta = score_tail(prefix, offset);
            prefix.resize(offset);
            const float score = prior + float(delta);
            if (out.size() == kExactWidth && out.back().score >= score) continue;
            auto text = prefix;
            text.append(piece);
            auto same = std::find_if(out.begin(), out.end(),
                                     [&](const auto& p) { return p.match.text == text; });
            if (same != out.end()) {
              if (same->score >= score) continue;
              out.erase(same);
            }
            auto spell = path.match.ids;
            spell.insert(spell.end(), ids.begin(), ids.begin() + length);
            auto where = std::lower_bound(out.begin(), out.end(), score,
                                          [](const auto& p, float v) { return p.score > v; });
            const float lexical = path.match.lexical_logp + lp;
            const double sum = path.match.grammar_sum + delta;
            const float blended = .35f * lexical + .65f * float(sum);
            out.insert(where, ExactPath{{std::move(text), std::move(spell), blended, 0.f,
                                         lexical, offset, sum}, score});
            if (out.size() > kExactWidth) out.pop_back();
          }
          return ++words_seen < 3;
        });
      }
    };
    // Short corrections need one multi-syllable entry covering all the keys.
    // Free combinations of single characters swamp the existing choices.
    const size_t starts = single_word ? 1 : n;
    for (size_t start = 0; start < starts; ++start) {
      if (start) rank(paths[start].best);
      if (generation.stale()) return {};
      const auto& left = paths[start].best;
      if (left.empty()) continue;
      const auto cheapest = std::min_element(left.begin(), left.end(),
          [](const auto& a, const auto& b) { return a.edit < b.edit; });
      const float budget = max_edit - cheapest->edit;
      // No later syllable can extend the prefixes at this position.
      auto incoming = track_exact ? std::move(exact[start]) : std::vector<ExactPath>{};
      auto walk = [&](auto&& self, uint32_t parent, size_t pos, size_t depth, float edit) -> void {
        auto cursor = nodes[parent].first;
        const auto stop = nodes[parent + 1].first;
        if (cursor == stop) return;
        // Only the initials above emit arcs in syllable ID order. Intersect
        // them with the sorted children instead of rescanning each subtree.
        if (initials) {
          const auto& arcs = paths[pos].arcs;
          if (cursor <= parent || stop > count || stop < cursor || stop - cursor > names.size() ||
              arcs.empty() || nodes[cursor].id > arcs.back().id || nodes[stop - 1].id < arcs.front().id)
            return;
          if (stop - cursor > 16) {
            cursor = std::lower_bound(nodes + cursor, nodes + stop, arcs.front().id,
                                      [](const Node& node, uint16_t id) { return node.id < id; }) - nodes;
          }
        }
        for (auto& arc : paths[pos].arcs) {
          const float cost = edit + arc.edit;
          if (cost > budget || (edit && arc.edit)) break;
          const auto end = arc.end;
          if (cost + paths[end].suffix > budget) continue;
          if (++visits > max_visits || ((visits & 255) == 0 && generation.stale())) return;
          if (initials) {
            while (cursor < stop && nodes[cursor].id < arc.id) ++cursor;
            if (cursor == stop) return;
            if (nodes[cursor].id != arc.id) continue;
          }
          uint32_t child = initials ? cursor : next(parent, arc.id);
          if (!child) continue;
          ids[depth] = names[arc.id];
          size_t length = depth + 1;
          if (arc.second != kInvalidSyllableId) {
            if (length >= ids.size()) continue;
            child = next(child, arc.second);
            if (!child) continue;
            ids[length++] = names[arc.second];
          }
          if (track_exact && !cost && !paths[end].suffix && !incoming.empty())
            extend_exact(incoming, child, length, end);
          auto& right = paths[end].best;
          if (!single_word || (end == n && cost > 0.f && length >= 2)) {
            VisitWords(child, length, [&](std::string_view piece, int16_t val) {
              float lp = float(val) / 256.f + 2.f;
              if (right.size() == width &&
                  left.front().score() + lp - 6.f * cost <= right.back().score())
                return false;
              for (const auto& prefix : left) {
                const float value = prefix.score() + lp - 6.f * cost;
                if (right.size() == width && value <= right.back().score()) break;
                if (prefix.edit + cost + paths[end].suffix > max_edit) continue;
                auto same = std::find_if(right.begin(), right.end(), [&](const auto& r) {
                  return r.text.size() == prefix.text.size() + piece.size() &&
                         !r.text.compare(0, prefix.text.size(), prefix.text) &&
                         !r.text.compare(prefix.text.size(), piece.size(), piece);
                });
                if (same != right.end()) {
                  if (same->score() >= value) continue;
                  right.erase(same);
                }
                auto spell = prefix.ids;
                spell.insert(spell.end(), ids.begin(), ids.begin() + length);
                auto where = std::lower_bound(right.begin(), right.end(), value,
                                              [](const auto& r, float s) { return r.score() > s; });
                auto text = prefix.text;
                text.append(piece);
                right.insert(where, {std::move(text), std::move(spell), prefix.logp + lp,
                                     prefix.edit + cost, prefix.lexical_logp + lp, prefix.text.size(),
                                     prefix.grammar_sum});
                if (right.size() > width) right.pop_back();
              }
              return true;
            });
          }
          if (end < n && length < ids.size()) self(self, child, end, length, cost);
          if (visits > max_visits || generation.stale()) return;
        }
      };
      walk(walk, 0, start, 0, 0.f);
      if (visits > max_visits) return {};
    }
    rank(paths.back().best);
    // Reserve the original eight places for the ordinary T9 beam,
    // including corrections. Only distinct exact readings get extra slots.
    auto& finalists = paths.back().best;
    if (numeric && finalists.size() > 8) finalists.resize(8);
    if (track_exact) {
      for (size_t j = 0; j < std::min<size_t>(2, exact[n].size()); ++j) {
        auto& candidate = exact[n][j].match;
        if (std::none_of(finalists.begin(), finalists.end(),
                         [&](const auto& entry) { return entry.text == candidate.text; }))
          finalists.push_back(std::move(candidate));
      }
    }
    return std::move(paths.back().best);
  }
};
}  // namespace songyan::ime
#endif  // SONGYAN_IME_SPELLING_H_
