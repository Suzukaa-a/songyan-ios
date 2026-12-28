// Original Songyan implementation; GPL-3.0-only (see repository LICENSE).
// Live End-to-End test linking songyan_ime against real librime, real
// songyan-pinyin schemas/dicts/OpenCC, and a real .sylm typing model.
#include <algorithm>
#include <atomic>
#include <cassert>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <string>
#include <string_view>
#include <thread>
#include <vector>

#include <rime_api.h>
#include <rime/deployer.h>
#include <rime/service.h>

#include "songyan_ime_bridge.h"
#include "songyan_lm.h"
#include "songyan_lm_rime.h"

namespace fs = std::filesystem;

namespace {

std::string EnvOrDefault(const char* name, const char* fallback) {
  const char* v = std::getenv(name);
  return (v != nullptr && v[0] != '\0') ? std::string(v) : std::string(fallback);
}

std::string SongyanPinyinSchemaDir() {
  return EnvOrDefault("SONGYAN_PINYIN_SCHEMA_DIR", "../songyan-pinyin/schema");
}
std::string OpenccShareDir() {
  return EnvOrDefault("SONGYAN_OPENCC_SHARE_DIR", ".local/engine/prefix/share/opencc");
}
void WriteTextFile(const fs::path& path, const std::string& content) {
  fs::create_directories(path.parent_path());
  std::ofstream out(path, std::ios::binary | std::ios::trunc);
  assert(out.good());
  out.write(content.data(), static_cast<std::streamsize>(content.size()));
  assert(out.good());
}

void CopyIfExists(const fs::path& src, const fs::path& dst) {
  if (!fs::exists(src)) return;
  fs::create_directories(dst.parent_path());
  fs::copy_file(src, dst, fs::copy_options::overwrite_existing);
}

// Builds a real Rime workspace combining real songyan-pinyin schemas, real
// songyan_jyutping_chars.dict.yaml (full 26k+ entries), real songyan_en.dict.yaml
// (full 40k+ entries), real OpenCC .ocd2/.json data, a fast real-weight Mandarin
// dictionary for sub-2s deployment, and a third-party wubi86 schema.
void PrepareRealRimeWorkspace(const fs::path& shared_dir, const fs::path& user_dir) {
  fs::create_directories(shared_dir / "dicts");
  fs::create_directories(shared_dir / "opencc");
  fs::create_directories(user_dir);

  // Copy real songyan-pinyin YAML configs & schemas.
  const char* schema_files[] = {
      "songyan_algebra.yaml",
      "songyan_app_settings.yaml",
      "songyan_base.yaml",
      "songyan_symbols.yaml",
      "songyan_pinyin.schema.yaml",
      "songyan_flypy.schema.yaml",
      "songyan_double_pinyin.schema.yaml",
      "songyan_mspy.schema.yaml",
      "songyan_jyutping.schema.yaml",
      "songyan_en.schema.yaml",
      "songyan_jyutping.dict.yaml",
      "songyan_en.dict.yaml",
  };
  const fs::path schema_root(SongyanPinyinSchemaDir());
  for (const char* name : schema_files) {
    CopyIfExists(schema_root / name, shared_dir / name);
  }

  // Copy real full Jyutping & English dictionaries from songyan-pinyin.
  CopyIfExists(schema_root / "dicts/songyan_jyutping_chars.dict.yaml",
               shared_dir / "dicts/songyan_jyutping_chars.dict.yaml");
  CopyIfExists(schema_root / "dicts/songyan_en.dict.yaml",
               shared_dir / "dicts/songyan_en.dict.yaml");
  CopyIfExists(schema_root / "dicts/songyan_en_hotwords.dict.yaml",
               shared_dir / "dicts/songyan_en_hotwords.dict.yaml");

  // Copy real compiled OpenCC dictionaries & configs.
  for (const auto& entry : fs::directory_iterator(OpenccShareDir())) {
    if (entry.is_regular_file()) {
      CopyIfExists(entry.path(), shared_dir / "opencc" / entry.path().filename());
    }
  }
  CopyIfExists(schema_root / "opencc/songyan_emoji.json",
               shared_dir / "opencc/songyan_emoji.json");

  // Clean default.yaml listing Songyan schemas + third-party wubi86 fail-closed schema.
  WriteTextFile(shared_dir / "default.yaml",
                "config_version: \"1.0\"\n"
                "schema_list:\n"
                "  - schema: songyan_pinyin\n"
                "  - schema: songyan_flypy\n"
                "  - schema: songyan_jyutping\n"
                "  - schema: wubi86\n");

  // Minimal third-party wubi86 schema to verify live fail-closed routing.
  WriteTextFile(shared_dir / "wubi86.schema.yaml",
                "schema:\n"
                "  schema_id: wubi86\n"
                "  name: 五笔86\n"
                "engine:\n"
                "  processors:\n"
                "    - speller\n"
                "  segmentors:\n"
                "    - abc_segmentor\n"
                "speller:\n"
                "  alphabet: zyxwvutsrqponmlkjihgfedcba\n");

  // Real-weight Mandarin dictionary (fast compile for E2E & ASan/UBSan runs).
  WriteTextFile(shared_dir / "dicts/songyan_hotwords.dict.yaml",
                "---\n"
                "name: dicts/songyan_hotwords\n"
                "version: \"1\"\n"
                "...\n"
                "液态玻璃\tye tai bo li\t3000\n"
                "药屋少女的呢喃\tyao wu shao nv de ni nan\t3196\n"
                "苦尽柑来遇见你\tku jin gan lai yu jian ni\t1800\n");
  WriteTextFile(shared_dir / "songyan_pinyin.dict.yaml",
                "---\n"
                "name: songyan_pinyin\n"
                "version: \"2026-12-16\"\n"
                "sort: by_weight\n"
                "use_preset_vocabulary: false\n"
                "import_tables:\n"
                "  - dicts/songyan_hotwords\n"
                "...\n"
                "叶\tye\t1500\n"
                "液\tye\t900\n"
                "太\ttai\t8000\n"
                "态\ttai\t900\n"
                "玻\tbo\t900\n"
                "璃\tli\t900\n"
                "的\tde\t10000000\n"
                "是\tshi\t8000000\n"
                "不\tbu\t6000000\n"
                "我\two\t5500000\n"
                "你\tni\t5000000\n"
                "好\thao\t4500000\n"
                "个\tge\t4200000\n"
                "把\tba\t3800000\n"
                "到\tdao\t3600000\n"
                "跟\tgen\t3200000\n"
                "很\then\t3000000\n"
                "分\tfen\t2000000\n"
                "正\tzheng\t2400000\n"
                "整\tzheng\t1800000\n"
                "啊\ta\t2100000\n"
                "阿\ta\t900000\n"
                "常\tchang\t1900000\n"
                "出\tchu\t2200000\n"
                "聊\tliao\t1700000\n"
                "了\tle\t4800000\n"
                "了\tliao\t300\n"
                "开\tkai\t2000000\n"
                "用\tyong\t2100000\n"
                "也\tye\t3900000\n"
                "吗\tma\t3100000\n"
                "看\tkan\t2200000\n"
                "人\tren\t3000000\n"
                "中\tzhong\t2800000\n"
                "国\tguo\t2600000\n"
                "很正常\then zheng chang\t320000\n"
                "正常\tzheng chang\t450000\n"
                "很正\then zheng\t40000\n"
                "更正\tgen zheng\t80000\n"
                "你好\tni hao\t900000\n"
                "今天\tjin tian\t850000\n"
                "天气\ttian qi\t600000\n"
                "不错\tbu cuo\t550000\n"
                "中国\tzhong guo\t950000\n"
                "中国人\tzhong guo ren\t500000\n"
                "双拼\tshuang pin\t350000\n"
                "我把\two ba\t420000\n"
                "代码\tdai ma\t520000\n"
                "开个\tkai ge\t380000\n"
                "办公室\tban gong shi\t480000\n"
                "火锅\thuo guo\t80000\n"
                "货过\thuo guo\t250000\n"
                "送烟\tsong yan\t180000\n"
                "松烟\tsong yan\t12000\n"
                "药物\tyao wu\t14000\n"
                "少女\tshao nv\t5000\n"
                "呢喃\tni nan\t2000\n"
                "苦尽甘来\tku jin gan lai\t10000\n"
                "菜\tcai\t85000\n"
                "遇见\tyu jian\t10000\n");
}

void FeedKeys(SyImeEngine* eng, std::string_view keys) {
  for (char c : keys) {
    assert(syime_input_key(eng, c, 0.0f, 0.0f) == 1);
  }
}

int FindSnapCand(const SyImeSnapshot& s, std::string_view text) {
  for (size_t i = 0; i < s.candidate_count; ++i) {
    if (s.candidates[i].text && text == s.candidates[i].text) {
      return static_cast<int>(i);
    }
  }
  return -1;
}

bool HasSnapRail(const SyImeSnapshot& s, std::string_view spelling) {
  for (size_t i = 0; i < s.rail_options_count; ++i) {
    if (s.rail_options[i].spelling && spelling == s.rail_options[i].spelling) {
      return true;
    }
  }
  return false;
}

}  // namespace

int main(int argc, char** argv) {
  assert(argc >= 2);
  const fs::path work_root(argv[1]);
  const fs::path shared_dir = work_root / "shared";
  const fs::path user_dir = work_root / "user";
  PrepareRealRimeWorkspace(shared_dir, user_dir);

  // 1. Initialize real librime & deploy real tables/prisms.
  RimeApi* api = rime_get_api();
  assert(api != nullptr);
  RimeTraits traits{};
  RIME_STRUCT_INIT(RimeTraits, traits);
  const std::string shared_str = shared_dir.string();
  const std::string user_str = user_dir.string();
  traits.shared_data_dir = shared_str.c_str();
  traits.user_data_dir = user_str.c_str();
  traits.distribution_name = "SongyanTest";
  traits.distribution_code_name = "songyan_test";
  traits.distribution_version = "1.0.0";
  traits.app_name = "songyan_ime_rime_test";
  api->setup(&traits);
  api->initialize(&traits);
  api->start_maintenance(True);
  api->join_maintenance_thread();

  const RimeSessionId rime_sid = api->create_session();
  assert(rime_sid != 0);

  const std::string weights = EnvOrDefault("SONGYAN_SYLM", "");
  auto* model = sylm_model_load_mmap(weights.c_str());
  assert(model);
  auto* session = sylm_session_create(model);
  assert(session);

  SyImeEngine* eng = syime_create_in_memory();
  assert(eng != nullptr);
  assert(syime_attach_sylm_session(eng, session) == 1);

  // ---------------------------------------------------------------------------
  // E2E 1: Live User T9 Bug (#86) `436943642` on REAL RIME tables + REAL LM!
  // ---------------------------------------------------------------------------
  assert(api->select_schema(rime_sid, "songyan_pinyin") == True);
  assert(syime_bind_rime_session(eng, rime_sid, /*is_t9_layout=*/1) == 1);

  // A deployed hotword can be newer than the optional keyboard spelling index.
  char* choices = syime_copy_voice_choices_json(eng, rime_sid, "叶太玻璃", 1, 2, 8);
  assert(choices && std::string_view(choices).find("液态") != std::string_view::npos);
  std::free(choices);

  FeedKeys(eng, "436943642");
  SyImeSnapshot s0{};
  assert(syime_get_snapshot(eng, 0, 32, &s0) == 1);
  assert(HasSnapRail(s0, "hen"));
  assert(FindSnapCand(s0, "很正常") >= 0);
  syime_snapshot_free(&s0);

  assert(syime_lock_syllable(eng, "hen", 0, 3) == 1);
  SyImeSnapshot s1{};
  assert(syime_get_snapshot(eng, 0, 32, &s1) == 1);
  assert(std::strncmp(s1.preedit, "hen ", 4) == 0);
  assert(FindSnapCand(s1, "很正常") >= 0);
  assert(FindSnapCand(s1, "很正啊") >= 0);
  const int idx_hen = FindSnapCand(s1, "很");
  assert(idx_hen >= 0);
  syime_snapshot_free(&s1);

  // Partial confirm `很` -> remaining `943642` surfaces `正常`.
  assert(syime_select_candidate(eng, static_cast<size_t>(idx_hen)) == 1);
  SyImeSnapshot s2{};
  assert(syime_get_snapshot(eng, 0, 32, &s2) == 1);
  assert(std::strcmp(s2.raw_input, "943642") == 0);
  assert(FindSnapCand(s2, "正常") >= 0);
  const int idx_zheng = FindSnapCand(s2, "正");
  assert(idx_zheng >= 0);
  syime_snapshot_free(&s2);

  // Partial confirm `正` -> remaining `2` surfaces `a/b/c` initial-matched chars.
  assert(syime_select_candidate(eng, static_cast<size_t>(idx_zheng)) == 1);
  SyImeSnapshot s3{};
  assert(syime_get_snapshot(eng, 0, 64, &s3) == 1);
  assert(std::strcmp(s3.raw_input, "2") == 0);
  assert(FindSnapCand(s3, "啊") >= 0);
  assert(FindSnapCand(s3, "不") >= 0);
  assert(FindSnapCand(s3, "常") >= 0);
  syime_snapshot_free(&s3);
  std::printf("[PASS] LiveE2E_1_T9Bug436943642_RealRimeAndLM\n");

  // ---------------------------------------------------------------------------
  // E2E 2: 26-Key Full Pinyin + Typo + Live LM Context Rerank + PredictNext
  // ---------------------------------------------------------------------------
  assert(syime_bind_rime_session(eng, rime_sid, /*is_t9_layout=*/0) == 1);
  syime_set_context_left(eng, "今晚吃");
  FeedKeys(eng, "huoguo");
  SyImeSnapshot sh{};
  assert(syime_get_snapshot(eng, 0, 16, &sh) == 1);
  assert(sh.candidate_count >= 2);
  // Context should outweigh the higher dictionary frequency of the homophone.
  assert(std::strcmp(sh.candidates[0].text, "火锅") == 0);
  assert(sh.allowed_packs == (SYIME_PACK_CMN | SYIME_PACK_EN));
  syime_snapshot_free(&sh);

  // Typo repair on real RIME tables: `nihap` -> `你好`, `jintain` -> `今天`.
  syime_clear(eng);
  FeedKeys(eng, "nihap");
  SyImeSnapshot st{};
  assert(syime_get_snapshot(eng, 0, 16, &st) == 1);
  assert(FindSnapCand(st, "你好") >= 0);
  syime_snapshot_free(&st);

  syime_clear(eng);
  FeedKeys(eng, "jintain");
  assert(syime_get_snapshot(eng, 0, 16, &st) == 1);
  assert(FindSnapCand(st, "今天") >= 0);
  syime_snapshot_free(&st);

  // Live LM next-word prediction.
  char pred_buf[512] = {};
  const int npreds = syime_predict_next(eng, 4, pred_buf, sizeof(pred_buf));
  assert(npreds > 0 && pred_buf[0] != '\0');
  std::printf("[PASS] LiveE2E_2_Pinyin26_Typo_LMRerank_Predict (preds=%d)\n", npreds);

  // ---------------------------------------------------------------------------
  // E2E 3: Xiaohe Double Pinyin (`songyan_flypy`) on REAL RIME tables
  // ---------------------------------------------------------------------------
  assert(api->select_schema(rime_sid, "songyan_flypy") == True);
  assert(syime_bind_rime_session(eng, rime_sid, /*is_t9_layout=*/1) == 0);
  assert(syime_bind_rime_session(eng, rime_sid, 0) == 1);
  FeedKeys(eng, "ulpb");
  SyImeSnapshot sdp{};
  assert(syime_get_snapshot(eng, 0, 16, &sdp) == 1);
  assert(FindSnapCand(sdp, "双拼") == 0);
  syime_snapshot_free(&sdp);
  std::printf("[PASS] LiveE2E_3_XiaoheDoublePinyin_RealRime\n");

  // ---------------------------------------------------------------------------
  // E2E 4: Cantonese Jyutping (`songyan_jyutping`) on REAL 26k dict + REAL pack_yue
  // ---------------------------------------------------------------------------
  assert(api->select_schema(rime_sid, "songyan_jyutping") == True);
  assert(syime_bind_rime_session(eng, rime_sid, 0) == 1);
  syime_set_context_left(eng, "");
  char* yue_choices = syime_copy_voice_choices_json(eng, rime_sid, "我哋去飲查", 4, 5, 8);
  assert(yue_choices && std::string_view(yue_choices).find("飲茶") != std::string_view::npos);
  std::free(yue_choices);
  FeedKeys(eng, "neisikzofaanmei");
  SyImeSnapshot syue{};
  assert(syime_get_snapshot(eng, 0, 16, &syue) == 1);
  assert(syue.allowed_packs == (SYIME_PACK_YUE | SYIME_PACK_CMN | SYIME_PACK_EN));
  assert(FindSnapCand(syue, "你食咗飯未") == 0);
  syime_snapshot_free(&syue);

  syime_clear(eng);
  FeedKeys(eng, "ngodeiheoijamcaa");
  assert(syime_get_snapshot(eng, 0, 16, &syue) == 1);
  assert(FindSnapCand(syue, "我哋去飲茶") == 0);
  syime_snapshot_free(&syue);
  api->set_option(rime_sid, "simplification", True);
  char* simplified = syime_copy_voice_choices_json(nullptr, rime_sid, "我哋去饮查", 4, 5, 8);
  assert(simplified && std::string_view(simplified).find("饮茶") != std::string_view::npos);
  std::free(simplified);
  api->set_option(rime_sid, "simplification", False);
  std::printf("[PASS] LiveE2E_4_Jyutping_Real26kDict_RealPackYue\n");

  // ---------------------------------------------------------------------------
  // E2E 5: One-Breath CSW on REAL 40k `songyan_en.dict.yaml` + REAL LM!
  // ---------------------------------------------------------------------------
  assert(api->select_schema(rime_sid, "songyan_pinyin") == True);
  assert(syime_bind_rime_session(eng, rime_sid, 0) == 1);
  syime_set_context_left(eng, "");

  FeedKeys(eng, "wobajavadaimapushdaogithub");
  SyImeSnapshot scsw{};
  assert(syime_get_snapshot(eng, 0, 16, &scsw) == 1);
  assert(FindSnapCand(scsw, "我把Java代码push到GitHub") == 0);
  assert(scsw.candidates[0].is_csw == 1);
  syime_snapshot_free(&scsw);

  syime_clear(eng);
  FeedKeys(eng, "kaigemeetingliaoapi");
  assert(syime_get_snapshot(eng, 0, 16, &scsw) == 1);
  assert(FindSnapCand(scsw, "开个meeting聊API") == 0);
  assert(scsw.candidates[0].is_csw == 1);
  syime_snapshot_free(&scsw);

  syime_clear(eng);
  FeedKeys(eng, "niyeyongclaudema");
  assert(syime_get_snapshot(eng, 0, 16, &scsw) == 1);
  assert(FindSnapCand(scsw, "你也用Claude吗") == 0);
  assert(scsw.candidates[0].is_csw == 1);
  syime_snapshot_free(&scsw);

  // T9 CSW on real `songyan_en` table!
  assert(syime_bind_rime_session(eng, rime_sid, /*is_t9_layout=*/1) == 1);
  FeedKeys(eng, "524436338464");  // kai ge meeting
  assert(syime_get_snapshot(eng, 0, 16, &scsw) == 1);
  assert(FindSnapCand(scsw, "开个meeting") >= 0);
  syime_snapshot_free(&scsw);
  // 224 spells both "cai" and "ABI". Keep the Chinese reading first
  // while allowing the user to select the acronym from the same digits.
  syime_clear(eng);
  FeedKeys(eng, "224");
  assert(syime_get_snapshot(eng, 0, 24, &scsw) == 1);
  assert(FindSnapCand(scsw, "菜") == 0);
  const int abi = FindSnapCand(scsw, "ABI");
  assert(abi > 0);
  syime_snapshot_free(&scsw);
  assert(syime_select_candidate(eng, static_cast<size_t>(abi)) == 1);
  assert(syime_get_snapshot(eng, 0, 24, &scsw) == 1);
  assert(std::string_view(scsw.commit_text) == "ABI" && !scsw.raw_input[0]);
  syime_snapshot_free(&scsw);
  std::printf("[PASS] LiveE2E_5_OneBreathCSW_RealSongyanEnAndLM\n");

  // ---------------------------------------------------------------------------
  // E2E 6: OpenCC s2t on REAL OpenCC .ocd2 + Canonical UserDB Provenance
  // ---------------------------------------------------------------------------
  api->set_option(rime_sid, "zht", True);
  assert(syime_bind_rime_session(eng, rime_sid, 0) == 1);
  char* traditional = syime_copy_voice_choices_json(eng, rime_sid, "叶太玻璃", 1, 2, 8);
  assert(traditional && std::string_view(traditional).find("液態") != std::string_view::npos);
  std::free(traditional);
  FeedKeys(eng, "zhongguo");
  SyImeSnapshot soc{};
  assert(syime_get_snapshot(eng, 0, 16, &soc) == 1);
  assert(std::strcmp(soc.candidates[0].text, "中國") == 0);
  assert(std::strcmp(soc.candidates[0].canonical_syllables, "zhong guo") == 0);
  syime_snapshot_free(&soc);
  api->set_option(rime_sid, "zht", False);
  std::printf("[PASS] LiveE2E_6_OpenCC_s2t_RealOcd2\n");

  // ---------------------------------------------------------------------------
  // E2E 7: Real LevelDB UserDictionary Learning + Strict Privacy Guard
  // ---------------------------------------------------------------------------
  // Privacy ON (`no_personalized_learning = "1"`): selecting `松烟` writes 0 entries!
  api->set_property(rime_sid, "no_personalized_learning", "1");
  assert(syime_bind_rime_session(eng, rime_sid, 0) == 1);
  FeedKeys(eng, "songyan");
  SyImeSnapshot sp0{};
  assert(syime_get_snapshot(eng, 0, 16, &sp0) == 1);
  const int idx_sy_priv = FindSnapCand(sp0, "松烟");
  assert(idx_sy_priv > 0);
  syime_snapshot_free(&sp0);
  assert(syime_select_candidate(eng, static_cast<size_t>(idx_sy_priv)) == 1);

  // Explicit `syime_set_privacy(eng, 1)` also blocks writes even when property is "0".
  api->set_property(rime_sid, "no_personalized_learning", "0");
  assert(syime_bind_rime_session(eng, rime_sid, 0) == 1);
  syime_set_privacy(eng, 1);
  FeedKeys(eng, "songyan");
  SyImeSnapshot sp1{};
  assert(syime_get_snapshot(eng, 0, 16, &sp1) == 1);
  assert(std::strcmp(sp1.candidates[0].text, "送烟") == 0);
  const int idx_sy_priv2 = FindSnapCand(sp1, "松烟");
  assert(idx_sy_priv2 > 0);
  syime_snapshot_free(&sp1);
  assert(syime_select_candidate(eng, static_cast<size_t>(idx_sy_priv2)) == 1);

  // Turning off neural LM (`songyan_lm.enabled = "0"`) with `no_personalized_learning = "0"`
  // MUST still allow normal UserDictionary learning!
  api->set_property(rime_sid, "songyan_lm.enabled", "0");
  api->set_property(rime_sid, "no_personalized_learning", "0");
  assert(syime_bind_rime_session(eng, rime_sid, 0) == 1);
  FeedKeys(eng, "songyan");
  SyImeSnapshot sp2{};
  assert(syime_get_snapshot(eng, 0, 16, &sp2) == 1);
  assert(std::strcmp(sp2.candidates[0].text, "送烟") == 0);  // Still 0 prior writes!
  const int idx_sy_learn = FindSnapCand(sp2, "松烟");
  assert(idx_sy_learn >= 0);
  syime_snapshot_free(&sp2);
  assert(syime_select_candidate(eng, static_cast<size_t>(idx_sy_learn)) == 1);

  // Re-bind fresh RimeTableLexicon to prove persistence in real Rime LevelDB UserDictionary!
  api->set_property(rime_sid, "songyan_lm.enabled", "1");
  assert(syime_bind_rime_session(eng, rime_sid, 0) == 1);
  FeedKeys(eng, "songyan");
  SyImeSnapshot sp3{};
  assert(syime_get_snapshot(eng, 0, 16, &sp3) == 1);
  assert(std::strcmp(sp3.candidates[0].text, "松烟") == 0);
  assert(sp3.candidates[0].is_user_word == 1);
  syime_snapshot_free(&sp3);
  std::printf("[PASS] LiveE2E_7_RealLevelDB_UserDict_And_PrivacyGuard\n");

  // ---------------------------------------------------------------------------
  // E2E 8: Fail-Closed Third-Party Schema Bypass on Live RIME Session
  // ---------------------------------------------------------------------------
  assert(api->select_schema(rime_sid, "wubi86") == True);
  assert(syime_bind_rime_session(eng, rime_sid, 0) == 0);  // Fail closed to librime!
  std::printf("[PASS] LiveE2E_8_FailClosed_ThirdPartySchema\n");

  // ---------------------------------------------------------------------------
  // E2E 9: Two-Stage Keystroke vs LM Separation + Multi-Threaded Stale Cancellation (#109)
  // ---------------------------------------------------------------------------
  const uint64_t gen_before_rebind = syime_current_generation(eng);
  assert(api->select_schema(rime_sid, "songyan_pinyin") == True);
  {
    // Verify lock-free generation atomics stay safe & strictly monotonic across
    // syime_bind_rime_session even under concurrent key-thread hints.
    std::atomic<bool> rebind_done{false};
    std::thread hint_reader([&]() {
      uint64_t last = gen_before_rebind;
      while (!rebind_done.load(std::memory_order_acquire)) {
        const uint64_t g = syime_current_generation(eng);
        assert(g >= last);
        last = g;
      }
    });
    assert(syime_bind_rime_session(eng, rime_sid, 0) == 1);
    rebind_done.store(true, std::memory_order_release);
    hint_reader.join();
  }
  assert(syime_current_generation(eng) > gen_before_rebind);
  assert(syime_attach_sylm_session(eng, session) == 1);
  syime_set_context_left(eng, "今晚吃");

  // 9a. Rapid burst typing: Stage 1 fast snapshot NEVER waits on LM (p95 < 1.0 ms).
  std::vector<double> stage1_ms;
  uint64_t prev_gen = syime_current_generation(eng);
  const std::string burst = "huoguo";
  uint64_t stale_gen = 0;
  for (int rep = 0; rep < 10; ++rep) {
    syime_clear(eng);
    for (size_t i = 0; i < burst.size(); ++i) {
      const auto t0 = std::chrono::steady_clock::now();
      assert(syime_input_key(eng, burst[i], 0.0f, 0.0f) == 1);
      SyImeSnapshot sf{};
      assert(syime_get_snapshot_fast(eng, 0, 16, &sf) == 1);
      const auto t1 = std::chrono::steady_clock::now();
      assert(sf.lm_rescored == 0);
      assert(sf.generation > prev_gen);
      if (i == 3) stale_gen = sf.generation;
      prev_gen = sf.generation;
      stage1_ms.push_back(std::chrono::duration<double, std::milli>(t1 - t0).count());
      syime_snapshot_free(&sf);
    }
  }
  std::sort(stage1_ms.begin(), stage1_ms.end());
  const double s1_p50 = stage1_ms[stage1_ms.size() * 50 / 100];
  const double s1_p95 = stage1_ms[stage1_ms.size() * 95 / 100];
  std::printf("[LIVE-2STAGE] Stage1 fast burst n=%zu  p50=%.4f ms  p95=%.4f ms\n",
              stage1_ms.size(), s1_p50, s1_p95);
  assert(s1_p95 < 1.0);

  // 9b. Stale Stage 2 call aborts immediately in <0.05 ms (0 ms wasted on LM).
  {
    SyImeSnapshot aborted{};
    const auto t0 = std::chrono::steady_clock::now();
    const int32_t ok = syime_rescore_if_current(eng, stale_gen, 0, 16, &aborted);
    const auto t1 = std::chrono::steady_clock::now();
    const double abort_ms = std::chrono::duration<double, std::milli>(t1 - t0).count();
    assert(ok == 0);
    assert(aborted.internal_arena == nullptr);
    assert(abort_ms < 0.05);
  }

  // 9c. Multi-threaded mid-rescore cancellation: concurrent keystroke thread bumps
  // generation hint while Stage 2 is running -> stale LM result MUST be dropped!
  {
    syime_clear(eng);
    FeedKeys(eng, "huoguo");
    SyImeSnapshot pre{};
    assert(syime_get_snapshot_fast(eng, 0, 16, &pre) == 1);
    assert(pre.lm_rescored == 0);
    // Without LM, static dict has 货过 (250k) > 火锅 (80k).
    assert(std::strcmp(pre.candidates[0].text, "货过") == 0);
    const uint64_t target_gen = pre.generation;
    syime_snapshot_free(&pre);

    std::atomic<bool> start_flag{false};
    std::thread key_burst([&]() {
      while (!start_flag.load(std::memory_order_acquire)) {}
      // Bump generation immediately as if user tapped another key during burst.
      syime_bump_generation_hint(eng);
    });
    start_flag.store(true, std::memory_order_release);
    key_burst.join();

    SyImeSnapshot dropped{};
    assert(syime_rescore_if_current(eng, target_gen, 0, 16, &dropped) == 0);
    assert(dropped.internal_arena == nullptr);
    // Candidates must remain untouched (still lm_rescored=0, never mutated by stale Stage 2).
    SyImeSnapshot after_drop{};
    assert(syime_get_snapshot_fast(eng, 0, 16, &after_drop) == 1);
    assert(after_drop.lm_rescored == 0);
    assert(std::strcmp(after_drop.candidates[0].text, "货过") == 0);
    syime_snapshot_free(&after_drop);
  }

  // 9d. Pause completes: Stage 2 runs for latest generation and lifts `火锅` to #1!
  {
    syime_clear(eng);
    FeedKeys(eng, "huoguo");
    SyImeSnapshot fast_snap{};
    assert(syime_get_snapshot_fast(eng, 0, 16, &fast_snap) == 1);
    assert(fast_snap.lm_rescored == 0);
    const uint64_t cur_gen = fast_snap.generation;
    syime_snapshot_free(&fast_snap);

    SyImeSnapshot lm_snap{};
    assert(syime_rescore_if_current(eng, cur_gen, 0, 16, &lm_snap) == 1);
    assert(lm_snap.lm_rescored == 1);
    assert(lm_snap.generation == cur_gen);
    assert(std::strcmp(lm_snap.candidates[0].text, "火锅") == 0);
    syime_snapshot_free(&lm_snap);
  }
  std::printf("[PASS] LiveE2E_9_TwoStage_RapidBurst_And_StaleGenerationCancellation\n");

  // ---------------------------------------------------------------------------
  // E2E 10: Real-RIME + Real-LM End-to-End Latency Benchmark (lexicon-only & LM)
  // ---------------------------------------------------------------------------
  auto run_bench = [&](const char* label, const char* schema, int is_t9,
                       bool with_lm, const std::vector<std::string>& seqs) {
    assert(api->select_schema(rime_sid, schema) == True);
    assert(syime_bind_rime_session(eng, rime_sid, is_t9) == 1);
    assert(syime_attach_sylm_session(eng, with_lm ? static_cast<void*>(session) : nullptr) == 1);
    syime_set_context_left(eng, "");
    std::vector<double> ms_samples;
    for (int rep = 0; rep < (with_lm ? 4 : 15); ++rep) {
      for (const auto& seq : seqs) {
        syime_clear(eng);
        for (char c : seq) {
          const auto t0 = std::chrono::steady_clock::now();
          syime_input_key(eng, c, 0.0f, 0.0f);
          SyImeSnapshot s{};
          syime_get_snapshot(eng, 0, 16, &s);
          syime_snapshot_free(&s);
          const auto t1 = std::chrono::steady_clock::now();
          ms_samples.push_back(std::chrono::duration<double, std::milli>(t1 - t0).count());
        }
      }
    }
    std::sort(ms_samples.begin(), ms_samples.end());
    const double p50 = ms_samples[ms_samples.size() * 50 / 100];
    const double p95 = ms_samples[ms_samples.size() * 95 / 100];
    std::printf("[LIVE-BENCH] %-28s n=%zu  p50=%.3f ms  p95=%.3f ms\n",
                label, ms_samples.size(), p50, p95);
  };

  run_bench("RealRime T9 (no-LM)", "songyan_pinyin", 1, false, {"436943642", "94664486736"});
  run_bench("RealRime Pinyin26 (no-LM)", "songyan_pinyin", 0, false, {"jintiantianqibucuo", "wobajavadaimapushdaogithub"});
  run_bench("RealRime Xiaohe (no-LM)", "songyan_flypy", 0, false, {"ulpb", "vsgo"});
  run_bench("RealRime Jyutping26k (no-LM)", "songyan_jyutping", 0, false, {"neisikzofaanmei", "ngodeiheoijamcaa"});
  run_bench("RealRime+LM T9", "songyan_pinyin", 1, true, {"436943642", "94664486"});
  run_bench("RealRime+LM Pinyin26+CSW", "songyan_pinyin", 0, true, {"huoguo", "kaigemeetingliaoapi"});
  run_bench("RealRime+LM+Yue Jyutping", "songyan_jyutping", 0, true, {"neisikzofaanmei"});

  // The newly deployed readings are absent from the bundled spelling index.
  // A correction must not displace an exact long phrase.
  const auto grammar = EnvOrDefault("SONGYAN_SYGR", "");
  const auto dicts = EnvOrDefault("SONGYAN_REAL_DICT_DIR", "");
  if (!dicts.empty() && !grammar.empty()) {
    const auto spelling = fs::path("dicts/songyan_spelling.syki");
    if (!fs::exists(shared_dir / spelling))
      fs::create_symlink(fs::absolute(fs::path(dicts) / spelling), shared_dir / spelling);
    assert(sylm_rime_load_grammar(grammar.c_str()) == 0);
  }
  auto check_import = [&](const char* schema, const char* keys,
                          const char* expected, size_t visible) {
    assert(api->select_schema(rime_sid, schema) == True);
    assert(syime_bind_rime_session(eng, rime_sid, 0));
    syime_set_context_left(eng, "");
    FeedKeys(eng, keys);
    assert(syime_backspace(eng));
    SyImeSnapshot s{};
    assert(syime_get_snapshot_fast(eng, 0, visible, &s));
    const std::string_view typed(keys);
    assert(std::string_view(s.raw_input) == typed.substr(0, typed.size() - 1));
    syime_snapshot_free(&s);
    assert(syime_input_key(eng, typed.back(), 0, 0));
    assert(syime_get_snapshot(eng, 0, visible, &s));
    const int index = FindSnapCand(s, expected);
    assert(index >= 0);
    syime_snapshot_free(&s);
    assert(syime_select_candidate(eng, index));
    assert(syime_get_snapshot_fast(eng, 0, visible, &s));
    assert(std::string_view(s.commit_text) == expected && !s.raw_input[0]);
    syime_snapshot_free(&s);
  };
  check_import("songyan_pinyin", "yaowushaonvdeninan", "药屋少女的呢喃", 1);
  check_import("songyan_flypy", "kujbgjldyujmni", "苦尽柑来遇见你", 5);
  sylm_rime_unload_grammar();

  syime_destroy(eng);
  sylm_session_free(session);
  sylm_model_free(model);
  api->destroy_session(rime_sid);
  api->finalize();
  std::printf("ALL 10 LIVE RIME + LM SONGYAN_IME E2E TESTS PASSED.\n");
  return 0;
}
