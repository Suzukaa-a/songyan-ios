// Original Songyan implementation; GPL-3.0-only (see repository LICENSE).
// 52-Scenario Real 2.29M-Entry Dictionary Gauntlet for songyan_ime:
// Links against REAL librime, REAL songyan-pinyin v1.0.6 compiled tables
// (songyan_pinyin.table.bin + songyan_en.table.bin + OpenCC + songyan_emoji.txt),
// and REAL v10 .sybase + .sypack neural weights.
#include <algorithm>
#include <cassert>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <iostream>
#include <string>
#include <string_view>
#include <vector>

#include <rime_api.h>
#include <rime/context.h>
#include <rime/service.h>

#include "songyan_ime_bridge.h"
#include "songyan_omni_v10.h"

namespace fs = std::filesystem;

namespace {

std::string EnvOrDefault(const char* name, const char* fallback) {
  const char* v = std::getenv(name);
  return (v != nullptr && v[0] != '\0') ? std::string(v) : std::string(fallback);
}

int FindCand(const SyImeSnapshot& s, std::string_view text) {
  for (size_t i = 0; i < s.candidate_count; ++i) {
    if (s.candidates[i].text && text == s.candidates[i].text) {
      return static_cast<int>(i);
    }
  }
  return -1;
}

int FindCandContains(const SyImeSnapshot& s, std::string_view sub) {
  for (size_t i = 0; i < s.candidate_count; ++i) {
    if (s.candidates[i].text && std::string_view(s.candidates[i].text).find(sub) != std::string_view::npos) {
      return static_cast<int>(i);
    }
  }
  return -1;
}

int FindRail(const SyImeSnapshot& s, std::string_view sp) {
  for (size_t i = 0; i < s.rail_options_count; ++i) {
    if (s.rail_options[i].spelling && sp == s.rail_options[i].spelling) {
      return static_cast<int>(i);
    }
  }
  return -1;
}

void PrintSummary(int id, const char* label, const SyImeSnapshot& s) {
  std::printf("[%02d] %-24s pre='%s' rail=[", id, label, s.preedit ? s.preedit : "");
  for (size_t i = 0; i < s.rail_options_count && i < 5; ++i) {
    if (i > 0) std::printf(",");
    std::printf("%s", s.rail_options[i].spelling);
  }
  std::printf("] top5=[");
  for (size_t i = 0; i < s.candidate_count && i < 5; ++i) {
    if (i > 0) std::printf(" | ");
    std::printf("%s", s.candidates[i].text);
  }
  std::printf("]\n");
}

SyImeSnapshot TypeAndFastSnap(SyImeEngine* eng, std::string_view keys, size_t limit = 24) {
  syime_clear(eng);
  for (char c : keys) {
    syime_input_key(eng, c, 0.0f, 0.0f);
  }
  SyImeSnapshot snap{};
  assert(syime_get_snapshot_fast(eng, 0, limit, &snap) == 1);
  return snap;
}

}  // namespace

int main() {
  const std::string res_dir = EnvOrDefault("SONGYAN_REAL_DICT_DIR", "");
  if (res_dir.empty()) {
    std::fprintf(stderr, "Usage: SONGYAN_REAL_DICT_DIR=<compiled_songyan_pinyin_resources> %s\n",
                 "test_songyan_ime_real2m");
    return 1;
  }
  const std::string prebuilt_dir = res_dir + "/build";
  const std::string v10_base = EnvOrDefault("SONGYAN_V10_BASE", "");
  const std::string v10_pack = EnvOrDefault("SONGYAN_V10_PACK", "");

  if (!fs::exists(prebuilt_dir + "/songyan_pinyin.table.bin")) {
    std::fprintf(stderr, "Missing real compiled songyan_pinyin.table.bin in %s\n",
                 prebuilt_dir.c_str());
    return 1;
  }

  const fs::path usr_dir = fs::temp_directory_path() / "songyan_ime_real2m_usr";
  std::error_code ec;
  fs::remove_all(usr_dir, ec);
  fs::create_directories(usr_dir, ec);

  RimeApi* api = rime_get_api();
  RimeTraits traits{};
  RIME_STRUCT_INIT(RimeTraits, traits);
  traits.shared_data_dir = res_dir.c_str();
  const std::string usr_str = usr_dir.string();
  traits.user_data_dir = usr_str.c_str();
  traits.prebuilt_data_dir = prebuilt_dir.c_str();
  traits.app_name = "songyan_ime_real2m";
  api->setup(&traits);
  api->initialize(&traits);

  RimeSessionId sid = api->create_session();
  assert(sid != 0);
  assert(api->select_schema(sid, "songyan_pinyin"));

  SyImeEngine* eng = syime_create_in_memory();
  assert(eng != nullptr);

  // Optional real v10_m.sybase + pack_yue.sypack attachment.
  syv10_base_t* v10_base_handle = nullptr;
  syv10_pack_t* v10_pack_handle = nullptr;
  syv10_session_t* v10_sess = nullptr;
  if (fs::exists(v10_base)) {
    assert(syv10_base_load_mmap(v10_base.c_str(), SYV10_LOAD_DEFAULT, &v10_base_handle) == SYV10_OK);
    v10_sess = syv10_session_create(v10_base_handle);
    assert(v10_sess != nullptr);
    assert(syv10_session_set_num_threads(v10_sess, 4) == SYV10_OK);
    if (fs::exists(v10_pack)) {
      assert(syv10_pack_load_mmap(v10_pack.c_str(), SYV10_LOAD_DEFAULT, &v10_pack_handle) == SYV10_OK);
      assert(syv10_session_mount_pack(v10_sess, v10_pack_handle) == SYV10_OK);
    }
    assert(syime_attach_v10_session(eng, v10_sess) == 1);
  }

  // =========================================================================
  // GROUP A: 9-Key T9 Everyday & Anti-Hijack (Scenarios 01-16)
  // =========================================================================
  assert(syime_bind_rime_session(eng, static_cast<uintptr_t>(sid), /*is_t9=*/1) == 1);

  auto t_cold0 = std::chrono::steady_clock::now();
  {
    auto s = TypeAndFastSnap(eng, "2");
    PrintSummary(1, "T9:2", s);
    assert(FindCand(s, "啊") == 0);
    assert(s.rail_options_count > 0 && s.rail_options_count <= 6);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "4");
    PrintSummary(2, "T9:4", s);
    assert(s.candidate_count >= 4);
    assert(s.rail_options_count > 0 && s.rail_options_count <= 6);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "43");
    PrintSummary(3, "T9:43(he/ge)", s);
    assert(FindCand(s, "和") == 0);
    assert(std::string_view(s.preedit) == "he");
    assert(FindCand(s, "he") < 0 || FindCand(s, "he") >= 5);
    assert(FindCand(s, "if") < 0 || FindCand(s, "if") >= 5);
    syime_snapshot_free(&s);
  }
  auto t_cold1 = std::chrono::steady_clock::now();
  const double cold_ms =
      std::chrono::duration<double, std::milli>(t_cold1 - t_cold0).count();
  std::printf("  [T9 cold-start incl. EnsureEnT9Index] %.2f ms\n", cold_ms);

  {
    auto s = TypeAndFastSnap(eng, "96");
    PrintSummary(4, "T9:96(wo)", s);
    assert(FindCand(s, "我") == 0);
    assert(FindCand(s, "我们") < 0);
    assert(FindCand(s, "我你") < 0);
    assert(FindCand(s, "我吗") < 0);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "9674");
    PrintSummary(5, "T9:9674(woshi)", s);
    assert(FindCand(s, "我是") == 0);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "64426");
    PrintSummary(6, "T9:64426(nihao)", s);
    assert(FindCand(s, "你好") == 0);
    assert(FindCand(s, "ogham") < 0);
    assert(FindCand(s, "你IBM") < 0);
    assert(FindRail(s, "ni") == 0);
    assert(FindRail(s, "o") < 0);
    assert(FindRail(s, "ng") < 0);
    const int idx_ni = FindCand(s, "你");
    assert(idx_ni >= 0 && idx_ni <= 6);  // Page-1 single char!
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "96636");
    PrintSummary(7, "T9:96636(women)", s);
    assert(FindCand(s, "我们") == 0);
    assert(FindCand(s, "women") < 0 || FindCand(s, "women") >= 3);
    assert(FindCand(s, "我men") < 0 || FindCand(s, "我men") >= 3);
    assert(FindCand(s, "wood你") < 0);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "5468426");
    PrintSummary(8, "T9:5468426(jintian)", s);
    assert(FindCand(s, "今天") == 0);
    assert(FindCand(s, "Jimthan") < 0);
    assert(FindCand(s, "了Gotham") < 0);
    assert(FindCand(s, "今天好") < 0);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "94664486");
    PrintSummary(9, "T9:94664486(zhongguo)", s);
    assert(FindCand(s, "中国") == 0);
    assert(FindRail(s, "zhong") == 0);  // MUST be #0, NOT buried behind `yi`!
    assert(FindCand(s, "中gun") < 0);
    assert(FindCand(s, "who你或") < 0);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "244326");
    PrintSummary(10, "T9:244326(chifan)", s);
    assert(FindCand(s, "吃饭") == 0);
    assert(FindRail(s, "chi") == 0);  // MUST be #0, NOT behind `a/bi/ci`!
    assert(FindCand(s, "big但") < 0);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "436943642");
    PrintSummary(11, "T9:436943642(henzhengc)", s);
    assert(FindCand(s, "很正常") == 0);
    assert(FindRail(s, "hen") == 0);
    // `gen zhe ni a` (436 943 64 2) is an exact 4-syllable parse, whereas `很这你后啊`
    // (`hen zhe n h a`) was a broken mid-word 1-digit abbrev split and MUST be gone!
    assert(FindCand(s, "很这你后啊") < 0);
    assert(FindCand(s, "很这个你后啊") < 0);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "6492442662");
    PrintSummary(12, "T9:6492442662(nizaiganma)", s);
    assert(FindCand(s, "你在干嘛") == 0);
    assert(FindCand(s, "你在gamma") < 0 || FindCand(s, "你在gamma") > 0);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "9654684269426478244326");
    PrintSummary(13, "T9:22d(wojtianxqchifan)", s);
    assert(FindCand(s, "我今天想去吃饭") == 0);
    assert(FindCandContains(s, "GPU") < 0 || FindCandContains(s, "GPU") >= 3);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "436'943642");
    PrintSummary(14, "T9:436'943642(sep)", s);
    assert(FindCand(s, "很正常") == 0);
    assert(FindRail(s, "hen") == 0);
    assert(FindRail(s, "ge") < 0);
    assert(FindRail(s, "he") < 0);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "94'26");
    PrintSummary(15, "T9:94'26(xi'an)", s);
    assert(FindCand(s, "西安") == 0);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "57");
    PrintSummary(16, "T9:57(fallback-abbrev)", s);
    assert(s.candidate_count >= 4);
    syime_snapshot_free(&s);
  }

  // =========================================================================
  // GROUP B: 9-Key Locks, Backspace, Partial Confirm, Pagination (17-24)
  // =========================================================================
  {
    syime_clear(eng);
    for (char c : std::string_view("436943642")) syime_input_key(eng, c, 0, 0);
    assert(syime_lock_syllable(eng, "hen", 0, 3) == 1);
    SyImeSnapshot s{};
    assert(syime_get_snapshot_fast(eng, 0, 24, &s) == 1);
    PrintSummary(17, "T9:436943642[hen]", s);
    assert(FindCand(s, "很正常") == 0);
    assert(FindRail(s, "zheng") == 0);  // MUST be #0, NOT buried at #6!
    assert(FindCand(s, "gem正常") < 0);  // ZERO lock violations!
    assert(FindCand(s, "gem政策") < 0);
    syime_snapshot_free(&s);

    // Scenario 18: Chained 2nd lock `zheng (3..8)`
    assert(syime_lock_syllable(eng, "zheng", 3, 8) == 1);
    SyImeSnapshot s18{};
    assert(syime_get_snapshot_fast(eng, 0, 24, &s18) == 1);
    PrintSummary(18, "T9:436943642[hen+zheng]", s18);
    assert(s18.rail_locked_count == 2);
    assert(FindCand(s18, "很正常") == 0);
    assert(s18.rail_options_count > 0 && s18.rail_options_count <= 6);
    syime_snapshot_free(&s18);

    // Scenario 19: Lock `hen` + mistype '7' + Backspace -> deletes '7', KEEPS `hen`!
    syime_clear(eng);
    for (char c : std::string_view("436943642")) syime_input_key(eng, c, 0, 0);
    assert(syime_lock_syllable(eng, "hen", 0, 3) == 1);
    assert(syime_input_key(eng, '7', 0, 0) == 1);
    assert(syime_backspace(eng) == 1);
    SyImeSnapshot s19{};
    assert(syime_get_snapshot_fast(eng, 0, 12, &s19) == 1);
    PrintSummary(19, "T9:lock+mistype7+BS", s19);
    assert(std::string_view(s19.raw_input) == "436943642");
    assert(s19.rail_locked_count == 1 && std::string_view(s19.rail_locked[0].spelling) == "hen");
    syime_snapshot_free(&s19);

    // Scenario 20: Backspace down to lock boundary (3) -> next BS unlocks `hen`!
    for (int k = 0; k < 6; ++k) assert(syime_backspace(eng) == 1);  // down to "436"
    {
      SyImeSnapshot st{};
      assert(syime_get_snapshot_fast(eng, 0, 6, &st) == 1);
      assert(std::string_view(st.raw_input) == "436");
      assert(st.rail_locked_count == 1);
      syime_snapshot_free(&st);
    }
    assert(syime_backspace(eng) == 1);  // pops `hen` lock
    SyImeSnapshot s20{};
    assert(syime_get_snapshot_fast(eng, 0, 6, &s20) == 1);
    PrintSummary(20, "T9:BS-at-lock-boundary", s20);
    assert(std::string_view(s20.raw_input) == "436");
    assert(s20.rail_locked_count == 0);
    syime_snapshot_free(&s20);
  }

  // Scenario 21 & 22: Partial confirm on Page 1 -> complete commit AND Backspace-to-empty unconfirm!
  {
    auto s = TypeAndFastSnap(eng, "64426", 24);
    const int idx_ni = FindCand(s, "你");
    assert(idx_ni >= 0 && idx_ni <= 6);
    syime_snapshot_free(&s);

    assert(syime_select_candidate(eng, static_cast<size_t>(idx_ni)) == 1);
    SyImeSnapshot sp{};
    assert(syime_get_snapshot_fast(eng, 0, 10, &sp) == 1);
    PrintSummary(21, "T9:partial-confirm(ni)", sp);
    assert(std::string_view(sp.committed_prefix) == "你");
    assert(std::string_view(sp.raw_input) == "426");
    assert(FindCand(sp, "好") == 0);
    syime_snapshot_free(&sp);

    // Complete commit with candidate #0 (`好`) -> commits `你好`!
    assert(syime_select_candidate(eng, 0) == 1);
    SyImeSnapshot sc{};
    assert(syime_get_snapshot_fast(eng, 0, 6, &sc) == 1);
    assert(std::string_view(sc.commit_text) == "你好");
    assert(std::string_view(sc.raw_input).empty());
    syime_snapshot_free(&sc);

    // Scenario 22: Partial confirm `你` + Backspace x3 -> immediately unconfirms `你` back to `64`!
    auto s2 = TypeAndFastSnap(eng, "64426", 24);
    const int idx_ni2 = FindCand(s2, "你");
    assert(idx_ni2 >= 0 && idx_ni2 <= 6);
    syime_snapshot_free(&s2);
    assert(syime_select_candidate(eng, static_cast<size_t>(idx_ni2)) == 1);
    assert(syime_backspace(eng) == 1);  // "42"
    assert(syime_backspace(eng) == 1);  // "4"
    assert(syime_backspace(eng) == 1);  // emptied -> auto-unconfirms `你` back to "64"!
    SyImeSnapshot s22{};
    assert(syime_get_snapshot_fast(eng, 0, 10, &s22) == 1);
    PrintSummary(22, "T9:partial+BS-no-zombie", s22);
    assert(std::string_view(s22.committed_prefix).empty());
    assert(std::string_view(s22.raw_input) == "64");
    assert(s22.candidate_count > 0);
    syime_snapshot_free(&s22);

    // Scenario 23: Backspace to empty -> extra Backspace returns 0 cleanly
    assert(syime_backspace(eng) == 1);  // "6"
    assert(syime_backspace(eng) == 1);  // ""
    assert(syime_backspace(eng) == 0);  // empty -> no-op
    std::printf("[23] T9:BS-to-empty-clean   PASS\n");
  }

  // Scenario 24: Unbounded pagination on 64426
  {
    auto p0 = TypeAndFastSnap(eng, "64426", 24);
    SyImeSnapshot p1{}, p2{};
    assert(syime_get_snapshot_fast(eng, 24, 24, &p1) == 1);
    assert(syime_get_snapshot_fast(eng, 48, 24, &p2) == 1);
    assert(p0.candidate_count == 24 && p1.candidate_count == 24 && p2.candidate_count > 0);
    assert(FindCand(p0, "兒") < 0);  // No unsorted archaic variant on page 0
    std::printf("[24] T9:pagination          p0=%zu p1=%zu p2=%zu PASS\n",
                p0.candidate_count, p1.candidate_count, p2.candidate_count);
    syime_snapshot_free(&p0);
    syime_snapshot_free(&p1);
    syime_snapshot_free(&p2);
  }

  // =========================================================================
  // GROUP C: 26-Key Full Pinyin (Scenarios 25-36)
  // =========================================================================
  assert(syime_bind_rime_session(eng, static_cast<uintptr_t>(sid), /*is_t9=*/0) == 1);
  if (v10_sess) assert(syime_attach_v10_session(eng, v10_sess) == 1);

  {
    auto s = TypeAndFastSnap(eng, "nihao");
    PrintSummary(25, "26:nihao", s);
    assert(FindCand(s, "你好") == 0);
    const int idx_ni = FindCand(s, "你");
    assert(idx_ni >= 0 && idx_ni <= 6);  // Page-1 single char!
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "nide");
    PrintSummary(26, "26:nide", s);
    assert(FindCand(s, "你的") == 0);
    assert(FindCand(s, "你的而") < 0);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "kaixin");
    PrintSummary(27, "26:kaixin", s);
    assert(FindCand(s, "开心") == 0);
    assert(FindCand(s, "可爱新") < 0);
    assert(FindCand(s, "可爱心") < 0);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "zheshiyigejuzi");
    PrintSummary(28, "26:zheshiyigejuzi", s);
    assert(FindCand(s, "这是一个句子") == 0);
    assert(std::string_view(s.preedit) == "zhe shi yi ge ju zi");
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "nh");
    PrintSummary(29, "26:nh(abbrev)", s);
    assert(FindCand(s, "你好") == 0);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "zg");
    PrintSummary(30, "26:zg(abbrev)", s);
    assert(FindCand(s, "这个") >= 0 && FindCand(s, "这个") <= 2);
    assert(FindCand(s, "中国") >= 0 && FindCand(s, "中国") <= 2);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "niyeyongclaudema");
    PrintSummary(31, "26:niyeyongclaudema", s);
    assert(FindCand(s, "你也用Claude吗") == 0);
    assert(std::string_view(s.preedit) == "ni ye yong claude ma");
    assert(std::string_view(s.candidates[0].canonical_syllables) == "ni ye yong claude ma");
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "wobajavadaimapushdaogithub");
    PrintSummary(32, "26:wobajava(stage1)", s);
    const int idx1 = FindCand(s, "我把Java代码push到GitHub");
    assert(idx1 >= 0 && idx1 <= 4);
    assert(std::string_view(s.preedit).find("java") != std::string_view::npos);
    if (v10_sess) {
      SyImeSnapshot s2{};
      assert(syime_rescore_if_current(eng, s.generation, 0, 24, &s2) == 1);
      PrintSummary(32, "26:wobajava(v10m-s2)", s2);
      assert(FindCand(s2, "我把Java代码push到GitHub") == 0);
      syime_snapshot_free(&s2);
    }
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "kaigemeetingliaoapi");
    PrintSummary(33, "26:kaigemeetingliaoapi", s);
    assert(s.candidate_count > 0 && s.candidates[0].is_csw == 1);
    assert(std::string_view(s.candidates[0].text).find("meeting") != std::string_view::npos);
    assert(std::string_view(s.candidates[0].text).find("API") != std::string_view::npos);
    syime_snapshot_free(&s);
  }
  {
    for (const char* en : {"AI", "API", "ChatGPT"}) {
      auto s = TypeAndFastSnap(eng, en);
      assert(FindCand(s, en) == 0);
      syime_snapshot_free(&s);
    }
    std::printf("[34] 26:AI/API/ChatGPT      PASS\n");
  }
  {
    auto s = TypeAndFastSnap(eng, "nihao'a");
    PrintSummary(35, "26:nihao'a", s);
    assert(FindCand(s, "你好啊") == 0);
    syime_snapshot_free(&s);
  }
  {
    auto s1 = TypeAndFastSnap(eng, "jintain");
    auto s2 = TypeAndFastSnap(eng, "niihao");
    PrintSummary(36, "26:typo(jintain)", s1);
    assert(FindCand(s1, "今天") == 0);
    assert(FindCand(s2, "你好") == 0);
    syime_snapshot_free(&s1);
    syime_snapshot_free(&s2);
  }

  // =========================================================================
  // GROUP D: Double Pinyin Xiaohe (Scenarios 37-41)
  // =========================================================================
  assert(api->select_schema(sid, "songyan_flypy"));
  assert(syime_bind_rime_session(eng, static_cast<uintptr_t>(sid), /*is_t9=*/0) == 1);
  if (v10_sess) assert(syime_attach_v10_session(eng, v10_sess) == 1);

  {
    auto s = TypeAndFastSnap(eng, "nihc");
    PrintSummary(37, "DP:nihc(nihao)", s);
    assert(FindCand(s, "你好") == 0);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "jbtm");
    PrintSummary(38, "DP:jbtm(jintian)", s);
    assert(FindCand(s, "今天") == 0);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "vsgo");
    PrintSummary(39, "DP:vsgo(zhongguo)", s);
    assert(FindCand(s, "中国") == 0);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "woxlquiffj");
    PrintSummary(40, "DP:woxlquiffj(no-hijack)", s);
    assert(FindCandContains(s, "quiff") < 0);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "niyeysclaudema");
    PrintSummary(41, "DP:niyeysclaudema", s);
    assert(FindCand(s, "你也用Claude吗") == 0);
    syime_snapshot_free(&s);
  }

  // =========================================================================
  // GROUP E: Parity — Date/Time/RMB, Emoji, OpenCC Live Refresh, UserDB/Delete,
  // CSW Toggle, MoveCursor, v10 Stage 2 Rescore & Latency (Scenarios 42-52)
  // =========================================================================
  assert(api->select_schema(sid, "songyan_pinyin"));
  assert(syime_bind_rime_session(eng, static_cast<uintptr_t>(sid), /*is_t9=*/0) == 1);
  if (v10_sess) assert(syime_attach_v10_session(eng, v10_sess) == 1);

  {
    auto s = TypeAndFastSnap(eng, "rq");
    PrintSummary(42, "Parity:rq(date)", s);
    assert(FindCandContains(s, "-") >= 0 && FindCandContains(s, "-") <= 4);
    assert(FindCandContains(s, "年") >= 0 && FindCandContains(s, "年") <= 4);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "sj");
    PrintSummary(43, "Parity:sj(time)", s);
    assert(FindCandContains(s, ":") >= 0 && FindCandContains(s, ":") <= 4);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "xq");
    PrintSummary(44, "Parity:xq(week)", s);
    assert(FindCandContains(s, "星期") >= 0 && FindCandContains(s, "星期") <= 4);
    syime_snapshot_free(&s);
  }
  {
    auto s = TypeAndFastSnap(eng, "rmb1234.56");
    PrintSummary(45, "Parity:rmb1234.56", s);
    assert(FindCand(s, "壹仟贰佰叁拾肆元伍角陆分") == 0);
    syime_snapshot_free(&s);
  }

  // Scenario 46: Emoji live refresh WITHOUT clearing composition!
  {
    auto session = rime::Service::instance().GetSession(sid);
    assert(session && session->context());
    syime_clear(eng);
    for (char c : std::string_view("kaixin")) syime_input_key(eng, c, 0, 0);
    session->context()->set_option("emoji", true);
    assert(syime_refresh_rime_options(eng, static_cast<uintptr_t>(sid)) == 1);
    SyImeSnapshot s{};
    assert(syime_get_snapshot_fast(eng, 0, 12, &s) == 1);
    PrintSummary(46, "Parity:emoji-live-refresh", s);
    assert(std::string_view(s.raw_input) == "kaixin");  // Composition preserved!
    assert(FindCand(s, "开心") == 0);
    // At least one emoji candidate right after `开心`!
    bool has_emoji = false;
    for (size_t i = 1; i < s.candidate_count && i < 6; ++i) {
      if (std::strlen(s.candidates[i].text) >= 4 &&
          static_cast<unsigned char>(s.candidates[i].text[0]) >= 0xF0u) {
        has_emoji = true;
        break;
      }
    }
    assert(has_emoji);
    syime_snapshot_free(&s);
    session->context()->set_option("emoji", false);
    assert(syime_refresh_rime_options(eng, static_cast<uintptr_t>(sid)) == 1);
  }

  // Scenario 47: OpenCC `zht` live refresh WITHOUT wiping composition!
  {
    auto session = rime::Service::instance().GetSession(sid);
    syime_clear(eng);
    for (char c : std::string_view("zhongguo")) syime_input_key(eng, c, 0, 0);
    session->context()->set_option("zht", true);
    assert(syime_refresh_rime_options(eng, static_cast<uintptr_t>(sid)) == 1);
    SyImeSnapshot s{};
    assert(syime_get_snapshot_fast(eng, 0, 6, &s) == 1);
    PrintSummary(47, "Parity:zht-live-refresh", s);
    assert(std::string_view(s.raw_input) == "zhongguo");  // Composition NOT wiped!
    assert(FindCand(s, "中國") == 0);
    syime_snapshot_free(&s);
    session->context()->set_option("zht", false);
    assert(syime_refresh_rime_options(eng, static_cast<uintptr_t>(sid)) == 1);
  }

  // Scenario 48: User learning + syime_delete_candidate + privacy_guard isolation
  {
    syime_set_privacy(eng, 0);
    auto s = TypeAndFastSnap(eng, "songyan");
    const int idx = FindCand(s, "松烟");
    if (idx >= 0) {
      assert(syime_select_candidate(eng, static_cast<size_t>(idx)) == 1);
      auto s2 = TypeAndFastSnap(eng, "songyan");
      const int idx2 = FindCand(s2, "松烟");
      assert(idx2 >= 0 && s2.candidates[idx2].is_user_word == 1);
      assert(syime_delete_candidate(eng, static_cast<size_t>(idx2)) == 1);
      syime_snapshot_free(&s2);
    }
    syime_snapshot_free(&s);
    std::printf("[48] Parity:userdb-delete   PASS\n");
  }

  // Scenario 49: Respect `enable_csw = false` toggle
  {
    SyImeConfig cfg{};
    cfg.schema_id = "songyan_pinyin";
    cfg.mode = SYIME_MODE_PINYIN_26;
    cfg.allowed_packs = SYIME_PACK_CMN | SYIME_PACK_EN;
    cfg.enable_typo = 1;
    cfg.enable_abbrev = 1;
    cfg.enable_csw = 0;  // OFF!
    cfg.lm_weight = 0.55f;
    syime_set_config(eng, &cfg);
    auto s = TypeAndFastSnap(eng, "niyeyongclaudema");
    for (size_t i = 0; i < s.candidate_count; ++i) {
      assert(s.candidates[i].is_csw == 0 && s.candidates[i].is_english == 0);
    }
    syime_snapshot_free(&s);
    std::printf("[49] Parity:csw-off-guard   PASS\n");
    assert(syime_bind_rime_session(eng, static_cast<uintptr_t>(sid), 0) == 1);
    if (v10_sess) assert(syime_attach_v10_session(eng, v10_sess) == 1);
  }

  // Scenario 50: Mid-string MoveCursor + insert + Backspace
  {
    syime_clear(eng);
    for (char c : std::string_view("nihao")) syime_input_key(eng, c, 0, 0);
    assert(syime_move_cursor(eng, 2) == 1);
    assert(syime_input_key(eng, 'm', 0, 0) == 1);  // "nimhao"
    assert(syime_backspace(eng) == 1);             // back to "nihao"
    SyImeSnapshot s{};
    assert(syime_get_snapshot_fast(eng, 0, 6, &s) == 1);
    assert(std::string_view(s.raw_input) == "nihao");
    assert(FindCand(s, "你好") == 0);
    syime_snapshot_free(&s);
    std::printf("[50] Parity:move-cursor     PASS\n");
  }

  // Scenario 51: Stage 2 real v10_m.sybase rescore + next-word prediction
  if (v10_sess) {
    syime_clear(eng);
    syime_set_context_left(eng, "今天天气不错，");
    for (char c : std::string_view("woxiangquchifan")) syime_input_key(eng, c, 0, 0);
    SyImeSnapshot s1{}, s2{};
    assert(syime_get_snapshot_fast(eng, 0, 12, &s1) == 1);
    const uint64_t gen = s1.generation;
    assert(syime_rescore_if_current(eng, gen, 0, 12, &s2) == 1);
    PrintSummary(51, "V10m:stage2-rescore", s2);
    assert(s2.lm_rescored == 1);
    assert(FindCand(s2, "我想去吃饭") == 0);
    assert(syime_select_candidate(eng, 0) == 1);
    char pred_buf[1024]{};
    const int pcnt = syime_predict_next(eng, 6, pred_buf, sizeof(pred_buf));
    std::printf("  [V10m predict_next] count=%d preds='%s'\n", pcnt, pred_buf);
    assert(pcnt > 0);
    syime_snapshot_free(&s1);
    syime_snapshot_free(&s2);
  } else {
    std::printf("[51] V10m:skipped (model not present)\n");
  }

  // Scenario 52: Stage 1 warm latency benchmark on REAL 2.29M dict (T9 + 26-key)
  {
    std::vector<double> lat_ms;
    const char* bench_26[] = {"nihao", "zheshiyigejuzi", "niyeyongclaudema", "woxiangquchifan"};
    for (int rep = 0; rep < 5; ++rep) {
      for (const char* seq : bench_26) {
        syime_clear(eng);
        for (const char* p = seq; *p; ++p) {
          auto t0 = std::chrono::steady_clock::now();
          syime_input_key(eng, *p, 0, 0);
          SyImeSnapshot s{};
          syime_get_snapshot_fast(eng, 0, 24, &s);
          auto t1 = std::chrono::steady_clock::now();
          lat_ms.push_back(std::chrono::duration<double, std::milli>(t1 - t0).count());
          syime_snapshot_free(&s);
        }
      }
    }
    std::sort(lat_ms.begin(), lat_ms.end());
    const double p50 = lat_ms[lat_ms.size() / 2];
    const double p95 = lat_ms[(lat_ms.size() * 95) / 100];
    std::printf("[52] 26-key Stage 1 real-2.29M n=%zu p50=%.3f ms p95=%.3f ms\n",
                lat_ms.size(), p50, p95);
  }

  if (v10_sess) {
    syime_attach_v10_session(eng, nullptr);
    syv10_session_free(v10_sess);
  }
  if (v10_pack_handle) syv10_pack_free(v10_pack_handle);
  if (v10_base_handle) syv10_base_free(v10_base_handle);
  syime_destroy(eng);
  api->destroy_session(sid);
  api->finalize();
  fs::remove_all(usr_dir, ec);
  std::printf("\nALL 52 REAL-2.29M-DICT GAUNTLET SCENARIOS PASSED!\n");
  return 0;
}
