// ---------------------------------------------------------------------------
// rime_bridge.c — implementation of the thin C bridge over librime's C API.
//
// Memory model:
//   * rb_engine and copied strings are malloc'd by this file;
//   * commit text retains librime's allocation and is released by free_commit;
//   * rb_snapshot* are malloc'd trees, freed by rb_snapshot_free();
//   * the only state written from another thread is `deploy_state` (atomic
//     int, written by the notification handler on the maintenance thread).
//
// See rime_bridge.h for the concurrency contract.
// ---------------------------------------------------------------------------
#include "rime_bridge.h"

#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdatomic.h>
#include <limits.h>
#include <sys/stat.h>

#include "rime_api.h"

#ifdef RB_WITH_LUA
void rb_require_lua(void);
#endif
#ifdef RB_WITH_T9
void rb_require_t9(void);
#define RB_T9_MODULE "t9_original",
#else
#define RB_T9_MODULE
#endif
#ifdef RB_WITH_PREDICT
void rb_require_predict(void);
#define RB_PREDICT_MODULE "predict",
#else
#define RB_PREDICT_MODULE
#endif
#ifdef RB_WITH_SONGYAN_LM
#include "songyan_lm_rime.h"
#define RB_SONGYAN_LM_MODULE "songyan_lm",
#else
#define RB_SONGYAN_LM_MODULE
#endif
#ifdef RB_WITH_SONGYAN_IME
#include <pthread.h>
#include "songyan_ime_bridge.h"
#endif

struct rb_engine {
  RimeApi* api;
  char* shared_data_dir;
  char* user_data_dir;
  char* app_name;
  char* distribution_version;
  char* prebuilt_dir;
  char error[512];
  atomic_int deploy_state;
  int ready;
};

/* librime owns process-global service/registry/deployer state. All calls are
 * serialized by the wrapper; only the owner may initialize/finalize it. */
static rb_engine* rb_owner;
static int rb_setup_done;
/* glog caches traits.app_name as a raw process-global pointer on the first
 * RimeSetup() call; keep a static copy so rb_engine_destroy() never leaves
 * glog dereferencing freed heap memory across engine restarts. */
static char rb_setup_app_name[128];

#ifdef RB_WITH_SONGYAN_IME
#define RB_IME_MAX_SLOTS 8

typedef struct rb_ime_slot {
  uintptr_t session_id;
  SyImeEngine* ime;
  int active;
} rb_ime_slot;

/* Protects slot table + SyImeEngine* lifetime against concurrent main-thread generation reads/bumps.
 * Never held during decoding, scoring, or snapshot generation. */
static pthread_mutex_t rb_ime_slot_mutex = PTHREAD_MUTEX_INITIALIZER;
static rb_ime_slot rb_ime_slots[RB_IME_MAX_SLOTS];

static rb_ime_slot* rb_ime_find_slot_locked(uintptr_t session_id) {
  if (!session_id) return NULL;
  for (int i = 0; i < RB_IME_MAX_SLOTS; ++i) {
    if (rb_ime_slots[i].session_id == session_id && rb_ime_slots[i].ime != NULL) {
      return &rb_ime_slots[i];
    }
  }
  return NULL;
}

static void rb_ime_destroy_session_slot(uintptr_t session_id) {
  if (!session_id) return;
  pthread_mutex_lock(&rb_ime_slot_mutex);
  rb_ime_slot* slot = rb_ime_find_slot_locked(session_id);
  if (slot) {
    SyImeEngine* doomed = slot->ime;
    slot->session_id = 0;
    slot->ime = NULL;
    slot->active = 0;
    syime_destroy(doomed);
  }
  pthread_mutex_unlock(&rb_ime_slot_mutex);
}

static void rb_ime_destroy_all_slots(void) {
  pthread_mutex_lock(&rb_ime_slot_mutex);
  for (int i = 0; i < RB_IME_MAX_SLOTS; ++i) {
    if (rb_ime_slots[i].ime != NULL) {
      syime_destroy(rb_ime_slots[i].ime);
      rb_ime_slots[i].ime = NULL;
    }
    rb_ime_slots[i].session_id = 0;
    rb_ime_slots[i].active = 0;
  }
  pthread_mutex_unlock(&rb_ime_slot_mutex);
}

static void rb_ime_sync_all_lm_sessions(void* sylm_sess) {
  for (int i = 0; i < RB_IME_MAX_SLOTS; ++i) {
    if (rb_ime_slots[i].ime != NULL) {
      syime_attach_sylm_session(rb_ime_slots[i].ime, sylm_sess);
    }
  }
}

static void rb_ime_sync_all_context_left(const char* utf8, size_t byte_len) {
  char stack_buf[512];
  const char* nul_text = "";
  char* heap_buf = NULL;
  if (utf8 && byte_len > 0) {
    if (byte_len < sizeof(stack_buf)) {
      memcpy(stack_buf, utf8, byte_len);
      stack_buf[byte_len] = '\0';
      nul_text = stack_buf;
    } else {
      heap_buf = (char*)malloc(byte_len + 1);
      if (heap_buf) {
        memcpy(heap_buf, utf8, byte_len);
        heap_buf[byte_len] = '\0';
        nul_text = heap_buf;
      }
    }
  }
  for (int i = 0; i < RB_IME_MAX_SLOTS; ++i) {
    if (rb_ime_slots[i].ime != NULL && rb_ime_slots[i].active) {
      syime_set_context_left(rb_ime_slots[i].ime, nul_text);
    }
  }
  free(heap_buf);
}
#endif

/* Keep librime's commit allocation until snapshot_free: no fallible bridge
 * allocation is allowed after get_commit consumes the pending text. */
typedef struct {
  rb_snapshot snapshot;
  RimeCommit commit;
  RimeApi* api;
} rb_owned_snapshot;

static void rb_set_error(rb_engine* engine, const char* fmt, ...) {
  if (!engine) return;
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(engine->error, sizeof(engine->error), fmt, ap);
  va_end(ap);
}

static char* rb_strdup(const char* s) {
  if (!s) return NULL;
  size_t n = strlen(s) + 1;
  char* p = (char*)malloc(n);
  if (p) memcpy(p, s, n);
  return p;
}

static char* rb_strdup_or_empty(const char* s) {
  return rb_strdup(s ? s : "");
}

void rb_grammar_diagnostics_free(char* json) { free(json); }
#ifndef RB_WITH_GRAMMAR
#ifdef RB_WITH_T9
int rb_t9_component_available(const char* name);
int rb_component_available(const char* name) { return rb_t9_component_available(name); }
#else
int rb_component_available(const char* name) { (void)name; return 0; }
#endif
int rb_grammar_session_loaded(size_t session_id, const char* model_path) {
  (void)session_id; (void)model_path; return 0;
}
void rb_grammar_diagnostics_reset(int enabled) { (void)enabled; }
char* rb_grammar_diagnostics_json(void) {
  return rb_strdup("{\"recording\":false,\"queryCount\":0,\"lookupCount\":0,\"matchCount\":0,\"loads\":[],\"samples\":[]}");
}
#endif

/* Deploy notification handler; runs on the maintenance thread. */
static void rb_notify(void* context_object, RimeSessionId session_id,
                      const char* message_type, const char* message_value) {
  (void)session_id;
  rb_engine* engine = (rb_engine*)context_object;
  if (!engine || !message_type || !message_value) return;
  if (strcmp(message_type, "deploy") == 0) {
    if (strcmp(message_value, "start") == 0) {
      engine->deploy_state = RB_DEPLOY_START;
    } else if (strcmp(message_value, "success") == 0) {
      engine->deploy_state = RB_DEPLOY_SUCCESS;
    } else if (strcmp(message_value, "failure") == 0) {
      engine->deploy_state = RB_DEPLOY_FAILURE;
    }
  }
}

static rb_engine* rb_engine_create_impl(const char* shared_data_dir,
                                        const char* user_data_dir, const char* app_name,
                                        const char* distribution_version,
                                        const char* prebuilt_dir) {
  if (!shared_data_dir || !user_data_dir || !app_name) {
    return NULL;
  }
  rb_engine* engine = (rb_engine*)calloc(1, sizeof(rb_engine));
  if (!engine) return NULL;
  atomic_init(&engine->deploy_state, RB_DEPLOY_NONE);
  if (rb_owner) {
    rb_set_error(engine, "another RimeEngine is active in this process; shut it down before starting this instance");
    return engine;
  }
  engine->api = rime_get_api();
  if (!engine->api) {
    rb_set_error(engine, "rime_get_api() returned NULL");
    free(engine);
    return NULL;
  }
  engine->shared_data_dir = rb_strdup(shared_data_dir);
  engine->user_data_dir = rb_strdup(user_data_dir);
  engine->app_name = rb_strdup(app_name);
  engine->distribution_version = rb_strdup(distribution_version);
  engine->prebuilt_dir = rb_strdup(prebuilt_dir);
  if (!engine->shared_data_dir || !engine->user_data_dir || !engine->app_name ||
      (distribution_version && !engine->distribution_version) ||
      (prebuilt_dir && !engine->prebuilt_dir)) {
    rb_set_error(engine, "out of memory");
    rb_engine_destroy(engine);
    return NULL;
  }

  RIME_STRUCT(RimeTraits, traits);
  traits.shared_data_dir = engine->shared_data_dir;
  traits.user_data_dir = engine->user_data_dir;
  traits.distribution_name = "songyan-rime";
  traits.distribution_code_name = "songyan-rime";
  traits.distribution_version = engine->distribution_version;
  traits.app_name = engine->app_name;
  traits.min_log_level = 1; /* WARNING: keep INFO noise out of the log */
  /* "" -> stderr only. glog holds an fcntl lock on its log files for the whole
   * process lifetime; iOS kills a suspended keyboard extension holding any file
   * lock (0xdead10cc), so the engine must never create a log file. */
  traits.log_dir = "";
  if (engine->prebuilt_dir) {
    traits.prebuilt_data_dir = engine->prebuilt_dir;
    // Deployed resolver normally tries user/build before shared/build. Point
    // BOTH deployed roots at this immutable generation to avoid stale private
    // compiled files shadowing it. No maintenance may run in this mode.
    traits.staging_dir = engine->prebuilt_dir;
  }
#if defined(RB_WITH_LUA) && defined(RB_WITH_GRAMMAR)
  extern void rb_require_grammar(void);
  static const char* modules[] = {"default", "lua", "octagram", RB_T9_MODULE RB_PREDICT_MODULE RB_SONGYAN_LM_MODULE NULL};
  rb_require_lua();
  rb_require_grammar();
  traits.modules = modules;
#elif defined(RB_WITH_GRAMMAR)
  extern void rb_require_grammar(void);
  static const char* modules[] = {"default", "octagram", RB_T9_MODULE RB_PREDICT_MODULE RB_SONGYAN_LM_MODULE NULL};
  rb_require_grammar();
  traits.modules = modules;
#elif defined(RB_WITH_LUA)
  static const char* modules[] = {"default", "lua", RB_T9_MODULE RB_PREDICT_MODULE RB_SONGYAN_LM_MODULE NULL};
  rb_require_lua();
  traits.modules = modules;
#elif defined(RB_WITH_T9)
  static const char* modules[] = {"default", RB_T9_MODULE RB_PREDICT_MODULE RB_SONGYAN_LM_MODULE NULL};
  traits.modules = modules;
#endif
#ifdef RB_WITH_T9
  rb_require_t9();
#endif
#ifdef RB_WITH_PREDICT
  rb_require_predict();
#endif
#ifdef RB_WITH_SONGYAN_LM
  sylm_rime_register_module();
#endif

  engine->deploy_state = RB_DEPLOY_NONE;
  rb_owner = engine;
  if (!rb_setup_done) {
    snprintf(rb_setup_app_name, sizeof(rb_setup_app_name), "%s", engine->app_name);
    traits.app_name = rb_setup_app_name;
    engine->api->setup(&traits);
    rb_setup_done = 1;
  } else if (rb_setup_app_name[0] != '\0') {
    traits.app_name = rb_setup_app_name;
  }
  engine->api->set_notification_handler(&rb_notify, engine);
  engine->api->initialize(&traits);

  engine->deploy_state = RB_DEPLOY_NONE;
  if (engine->prebuilt_dir) {
    RimeConfig config = {0};
    char version[64] = {0};
    int valid = engine->api->config_open("default", &config) &&
        engine->api->config_get_string(&config, "__build_info/rime_version", version, sizeof(version)) &&
        strcmp(version, engine->api->get_version()) == 0;
    if (config.ptr) engine->api->config_close(&config);
    if (!valid) {
      rb_set_error(engine, "prebuilt default.yaml missing or version mismatch: compiled=%s runtime=%s; republish from the host App",
                   version[0] ? version : "missing", engine->api->get_version());
      return engine;
    }
    engine->ready = RB_TRUE;
    return engine;
  }
  int started = engine->api->start_maintenance(RB_TRUE);
  engine->api->join_maintenance_thread();
  if (!started || engine->deploy_state == RB_DEPLOY_FAILURE) {
    /* Keep the engine object alive so the caller can read the error; it must
     * call rb_engine_destroy() to release it. `ready` stays RB_FALSE. */
    rb_set_error(engine,
                 "initial deployment failed (deploy notification reported "
                 "failure); check the schema/lexicon in %s",
                 engine->shared_data_dir);
    return engine;
  }
  engine->ready = RB_TRUE;
  return engine;
}

rb_engine* rb_engine_create(const char* shared_data_dir,
                            const char* user_data_dir, const char* app_name,
                            const char* distribution_version) {
  return rb_engine_create_impl(shared_data_dir, user_data_dir, app_name,
                               distribution_version, NULL);
}

rb_engine* rb_engine_create_prebuilt(const char* shared_data_dir,
                                    const char* user_data_dir, const char* app_name,
                                    const char* distribution_version,
                                    const char* compiled_dir) {
  if (!compiled_dir || !*compiled_dir) return NULL;
  return rb_engine_create_impl(shared_data_dir, user_data_dir, app_name,
                               distribution_version, compiled_dir);
}

void rb_engine_destroy(rb_engine* engine) {
  if (!engine) return;
#ifdef RB_WITH_SONGYAN_IME
  rb_ime_destroy_all_slots();
#endif
  rb_spelling_reset();
  if (engine == rb_owner && engine->api) {
    engine->api->join_maintenance_thread();
    engine->api->set_notification_handler(NULL, NULL);
    engine->api->finalize();
    rb_owner = NULL;
  }
  free(engine->shared_data_dir);
  free(engine->user_data_dir);
  free(engine->app_name);
  free(engine->distribution_version);
  free(engine->prebuilt_dir);
  free(engine);
}

const char* rb_engine_last_error(const rb_engine* engine) {
  return engine ? engine->error : "engine is NULL";
}

int rb_engine_ready(const rb_engine* engine) {
  return (engine && engine->ready) ? RB_TRUE : RB_FALSE;
}

const char* rb_engine_version(const rb_engine* engine) {
  if (!engine || !engine->api || !engine->api->get_version) return "-";
  const char* v = engine->api->get_version();
  return v ? v : "-";
}

uintptr_t rb_session_create(rb_engine* engine) {
  if (!engine || !engine->api || !engine->ready) return 0;
  /* Fresh sessions follow (re)deployment; drop any decoded dictionary so stale
   * table/prism paths cannot survive a rebuild. */
  rb_spelling_reset();
  return engine->api->create_session();
}

void rb_session_destroy(rb_engine* engine, uintptr_t session_id) {
  if (!engine || !engine->api || !session_id) return;
#ifdef RB_WITH_SONGYAN_IME
  rb_ime_destroy_session_slot(session_id);
#endif
  engine->api->destroy_session(session_id);
}

int rb_process_key(rb_engine* engine, uintptr_t session_id, int keycode,
                   int mask) {
  if (!engine || !engine->api) return RB_FALSE;
  return engine->api->process_key(session_id, keycode, mask) ? RB_TRUE
                                                             : RB_FALSE;
}

int rb_process_key_brief(rb_engine* engine, uintptr_t session_id, int keycode,
                         int mask, rb_key_result* out) {
  if (!out) return RB_FALSE;
  memset(out, 0, sizeof(*out));
  if (!engine || !engine->api) return RB_FALSE;
  /* A missing session makes process_key a no-op, so checking it afterwards
   * costs no extra status read on the normal path. */
  int consumed = engine->api->process_key(session_id, keycode, mask);
  RIME_STRUCT(RimeStatus, status);
  if (!engine->api->get_status(session_id, &status)) return RB_FALSE;
  out->consumed = consumed ? RB_TRUE : RB_FALSE;
  out->is_composing = status.is_composing ? RB_TRUE : RB_FALSE;
  engine->api->free_status(&status);
  const char* input = engine->api->get_input(session_id);
  out->has_input = (input && input[0]) ? RB_TRUE : RB_FALSE;
  RIME_STRUCT(RimeCommit, commit);
  if (engine->api->get_commit(session_id, &commit)) out->commit_text = commit.text;
  return RB_TRUE;
}

void rb_key_result_free(rb_engine* engine, rb_key_result* result) {
  if (!result || !result->commit_text) return;
  if (engine && engine->api) {
    RIME_STRUCT(RimeCommit, commit);
    commit.text = result->commit_text;
    engine->api->free_commit(&commit);
  }
  result->commit_text = NULL;
}

int rb_commit_composition(rb_engine* engine, uintptr_t session_id) {
  if (!engine || !engine->api) return RB_FALSE;
  return engine->api->commit_composition(session_id) ? RB_TRUE : RB_FALSE;
}

int rb_select_candidate_on_current_page(rb_engine* engine,
                                        uintptr_t session_id, size_t index) {
  if (!engine || !engine->api) return RB_FALSE;
  return engine->api->select_candidate_on_current_page(session_id, index)
             ? RB_TRUE
             : RB_FALSE;
}

int rb_select_candidate(rb_engine* engine, uintptr_t session_id, size_t index) {
  if (!engine || !engine->api || index > INT_MAX) return RB_FALSE;
  return engine->api->select_candidate(session_id, index) ? RB_TRUE : RB_FALSE;
}

int rb_change_page(rb_engine* engine, uintptr_t session_id, int backward) {
  if (!engine || !engine->api) return RB_FALSE;
  return engine->api->change_page(session_id, backward ? RB_TRUE : RB_FALSE)
             ? RB_TRUE
             : RB_FALSE;
}

int rb_clear_composition(rb_engine* engine, uintptr_t session_id) {
  if (!engine || !engine->api) return RB_FALSE;
  engine->api->clear_composition(session_id);
  return RB_TRUE;
}

int rb_simulate_key_sequence(rb_engine* engine, uintptr_t session_id,
                             const char* key_sequence) {
  if (!engine || !engine->api || !key_sequence) return RB_FALSE;
  return engine->api->simulate_key_sequence(session_id, key_sequence)
             ? RB_TRUE
             : RB_FALSE;
}

int rb_set_option(rb_engine* engine, uintptr_t session_id, const char* option,
                  int value) {
  if (!engine || !engine->api || !option) return RB_FALSE;
  engine->api->set_option(session_id, option, value ? RB_TRUE : RB_FALSE);
  return RB_TRUE;
}

int rb_get_option(rb_engine* engine, uintptr_t session_id, const char* option) {
  if (!engine || !engine->api || !option) return RB_FALSE;
  return engine->api->get_option(session_id, option) ? RB_TRUE : RB_FALSE;
}

int rb_select_schema(rb_engine* engine, uintptr_t session_id,
                     const char* schema_id) {
  if (!engine || !engine->api || !schema_id) return RB_FALSE;
  if (!session_id) return RB_FALSE;
  return engine->api->select_schema(session_id, schema_id) ? RB_TRUE
                                                           : RB_FALSE;
}

int rb_get_current_schema(rb_engine* engine, uintptr_t session_id, char* buf,
                          size_t buf_size) {
  if (!engine || !engine->api || !buf || buf_size == 0) return RB_FALSE;
  return engine->api->get_current_schema(session_id, buf, buf_size) ? RB_TRUE
                                                                    : RB_FALSE;
}

rb_snapshot* rb_snapshot_get(rb_engine* engine, uintptr_t session_id) {
  if (!engine || !engine->api) return NULL;
  rb_owned_snapshot* owned = (rb_owned_snapshot*)calloc(1, sizeof(*owned));
  if (!owned) return NULL;
  rb_snapshot* snap = &owned->snapshot;
  owned->api = engine->api;
  RIME_STRUCT_INIT(RimeCommit, owned->commit);
  int failed = 0;
#define SNAP_FAIL() do { failed = 1; } while (0)

  RIME_STRUCT(RimeStatus, status);
  if (engine->api->get_status(session_id, &status)) {
    snap->schema_id = rb_strdup_or_empty(status.schema_id);
    snap->schema_name = rb_strdup_or_empty(status.schema_name);
    snap->is_composing = status.is_composing ? RB_TRUE : RB_FALSE;
    snap->is_ascii_mode = status.is_ascii_mode ? RB_TRUE : RB_FALSE;
    snap->is_full_shape = status.is_full_shape ? RB_TRUE : RB_FALSE;
    snap->is_ascii_punct = status.is_ascii_punct ? RB_TRUE : RB_FALSE;
    engine->api->free_status(&status);
  } else {
    SNAP_FAIL();
  }

  const char* input = engine->api->get_input(session_id);
  snap->input = rb_strdup_or_empty(input);

  RIME_STRUCT(RimeContext, context);
  if (engine->api->get_context(session_id, &context)) {
    RimeComposition* comp = &context.composition;
    if (comp->preedit) {
      snap->preedit = rb_strdup(comp->preedit);
      snap->preedit_cursor = comp->cursor_pos;
      snap->preedit_sel_start = comp->sel_start;
      snap->preedit_sel_end = comp->sel_end;
    }
    if (comp->preedit && !snap->preedit) SNAP_FAIL();
    RimeMenu* menu = &context.menu;
    snap->page_no = menu->page_no;
    snap->page_size = menu->page_size;
    snap->is_last_page = menu->is_last_page ? RB_TRUE : RB_FALSE;
    snap->highlighted_index = menu->highlighted_candidate_index;
    snap->num_candidates = menu->num_candidates;
    if (menu->num_candidates > 0 && menu->candidates) {
      snap->candidates =
          (rb_candidate*)calloc((size_t)menu->num_candidates,
                                sizeof(rb_candidate));
      if (!snap->candidates) SNAP_FAIL();
      for (int i = 0; snap->candidates && i < menu->num_candidates; ++i) {
        snap->candidates[i].text =
            rb_strdup_or_empty(menu->candidates[i].text);
        if (menu->candidates[i].comment) {
          snap->candidates[i].comment =
              rb_strdup(menu->candidates[i].comment);
          if (!snap->candidates[i].comment) SNAP_FAIL();
        }
        if (!snap->candidates[i].text) SNAP_FAIL();
      }
    }
    /* Page-level select metadata. Copied verbatim from the live menu/context;
     * an absent declaration stays NULL (never synthesized as 1..9). librime
     * only emits select_keys when non-empty, and emits select_labels with
     * exactly `page_size` entries (each a NUL-terminated owned string). Both
     * allocations are freed by librime's free_context below, so we must copy
     * here before releasing it. */
    if (menu->select_keys && menu->select_keys[0] != '\0') {
      snap->select_keys = rb_strdup(menu->select_keys);
      if (!snap->select_keys) SNAP_FAIL();
    }
    if (RIME_STRUCT_HAS_MEMBER(context, context.select_labels) &&
        context.select_labels && menu->page_size > 0) {
      snap->select_labels =
          (char**)calloc((size_t)menu->page_size, sizeof(char*));
      if (!snap->select_labels) SNAP_FAIL();
      snap->num_select_labels = menu->page_size;
      for (int i = 0; snap->select_labels && i < menu->page_size; ++i) {
        snap->select_labels[i] =
            rb_strdup_or_empty(context.select_labels[i]);
        if (!snap->select_labels[i]) SNAP_FAIL();
      }
    }
    if (RIME_STRUCT_HAS_MEMBER(context, context.commit_text_preview) &&
        context.commit_text_preview) {
      snap->commit_text_preview = rb_strdup(context.commit_text_preview);
      if (!snap->commit_text_preview) SNAP_FAIL();
    }
    engine->api->free_context(&context);
  } else {
    SNAP_FAIL();
  }
#undef SNAP_FAIL

  if (!snap->preedit) snap->preedit = rb_strdup("");
  // Candidate spelling is NOT computed here: the front end requests it (through
  // rb_copy_highlighted_spelling) only for its reduced layouts, so an ordinary
  // 26-key snapshot performs no translator/dictionary work.
  snap->commit_text = rb_strdup("");
  if (!snap->preedit || !snap->schema_id || !snap->schema_name ||
      !snap->input || !snap->commit_text) failed = 1;

  if (failed) {
    rb_snapshot_free(snap);
    return NULL;
  }
  if (engine->api->get_commit(session_id, &owned->commit)) {
    free(snap->commit_text);
    snap->commit_text = owned->commit.text;
  }
  return snap;
}

void rb_snapshot_free(rb_snapshot* snapshot) {
  if (!snapshot) return;
  free(snapshot->schema_id);
  free(snapshot->schema_name);
  free(snapshot->input);
  free(snapshot->preedit);
  rb_owned_snapshot* owned = (rb_owned_snapshot*)snapshot;
  if (owned->commit.text) owned->api->free_commit(&owned->commit);
  else free(snapshot->commit_text);
  if (snapshot->candidates) {
    for (int i = 0; i < snapshot->num_candidates; ++i) {
      free(snapshot->candidates[i].text);
      free(snapshot->candidates[i].comment);
    }
    free(snapshot->candidates);
  }
  free(snapshot->select_keys);
  free(snapshot->commit_text_preview);
  if (snapshot->select_labels) {
    for (int i = 0; i < snapshot->num_select_labels; ++i) {
      free(snapshot->select_labels[i]);
    }
    free(snapshot->select_labels);
  }
  free(snapshot);
}

int rb_sync_user_data(rb_engine* engine) {
  if (!engine || !engine->api) return RB_FALSE;
  if (engine->prebuilt_dir) return RB_FALSE;
#ifdef RB_WITH_SONGYAN_IME
  rb_ime_destroy_all_slots();
#endif
  engine->deploy_state = RB_DEPLOY_NONE;
  return engine->api->sync_user_data() ? RB_TRUE : RB_FALSE;
}

int rb_start_maintenance(rb_engine* engine, int full_check) {
  if (!engine || !engine->api) return RB_FALSE;
  if (engine->prebuilt_dir) return RB_FALSE;
  engine->deploy_state = RB_DEPLOY_NONE;
  return engine->api->start_maintenance(full_check ? RB_TRUE : RB_FALSE)
             ? RB_TRUE
             : RB_FALSE;
}

void rb_join_maintenance(rb_engine* engine) {
  if (!engine || !engine->api) return;
  engine->api->join_maintenance_thread();
}

int rb_last_deploy_state(const rb_engine* engine) {
  return engine ? engine->deploy_state : RB_DEPLOY_NONE;
}

int rb_lm_load_model(const char* sylm_path) {
#ifdef RB_WITH_SONGYAN_LM
#ifdef RB_WITH_SONGYAN_IME
  rb_ime_sync_all_lm_sessions(NULL);
#endif
  int ok = sylm_rime_load_model(sylm_path) == 0 ? RB_TRUE : RB_FALSE;
#ifdef RB_WITH_SONGYAN_IME
  if (ok) rb_ime_sync_all_lm_sessions(sylm_rime_current_session());
#endif
  return ok;
#else
  (void)sylm_path;
  return RB_FALSE;
#endif
}

void rb_lm_unload_model(void) {
#ifdef RB_WITH_SONGYAN_LM
#ifdef RB_WITH_SONGYAN_IME
  rb_ime_sync_all_lm_sessions(NULL);
#endif
  sylm_rime_unload_model();
#endif
}

int rb_lm_is_loaded(void) {
#ifdef RB_WITH_SONGYAN_LM
  return sylm_rime_is_loaded() != 0 ? RB_TRUE : RB_FALSE;
#else
  return RB_FALSE;
#endif
}

void rb_lm_set_enabled(int enabled) {
#ifdef RB_WITH_SONGYAN_LM
  sylm_rime_set_enabled(enabled ? 1 : 0);
#else
  (void)enabled;
#endif
}

void rb_lm_set_prediction_enabled(int enabled) {
#ifdef RB_WITH_SONGYAN_LM
  sylm_rime_set_prediction_enabled(enabled ? 1 : 0);
#else
  (void)enabled;
#endif
}

void rb_lm_set_pending_keys(int pending_keys) {
#ifdef RB_WITH_SONGYAN_LM
  sylm_rime_set_pending_keys(pending_keys);
#else
  (void)pending_keys;
#endif
}

int rb_lm_set_context(const char* utf8_before_cursor, size_t byte_len) {
#ifdef RB_WITH_SONGYAN_IME
  rb_ime_sync_all_context_left(utf8_before_cursor, byte_len);
#endif
#ifdef RB_WITH_SONGYAN_LM
  return sylm_rime_set_context(utf8_before_cursor, byte_len) == 0 ? RB_TRUE : RB_FALSE;
#else
  (void)utf8_before_cursor;
  (void)byte_len;
  return RB_FALSE;
#endif
}

void rb_lm_trim_memory(void) {
#ifdef RB_WITH_SONGYAN_LM
  sylm_rime_trim_memory();
#endif
}

int rb_lm_load_grammar(const char* sygr_path) {
#ifdef RB_WITH_SONGYAN_LM
  return sylm_rime_load_grammar(sygr_path) == 0 ? RB_TRUE : RB_FALSE;
#else
  (void)sygr_path;
  return RB_FALSE;
#endif
}

void rb_lm_unload_grammar(void) {
#ifdef RB_WITH_SONGYAN_LM
  sylm_rime_unload_grammar();
#endif
}

int rb_lm_mount_pack(const char* sypack_path) {
#ifdef RB_WITH_SONGYAN_LM
  return sylm_rime_mount_pack(sypack_path) == 0 ? RB_TRUE : RB_FALSE;
#else
  (void)sypack_path;
  return RB_FALSE;
#endif
}

int rb_lm_unmount_pack(const char* pack_name) {
#ifdef RB_WITH_SONGYAN_LM
  return sylm_rime_unmount_pack(pack_name) == 0 ? RB_TRUE : RB_FALSE;
#else
  (void)pack_name;
  return RB_FALSE;
#endif
}

int rb_lm_set_allowed_packs(const char* const* pack_names, size_t count) {
#ifdef RB_WITH_SONGYAN_LM
  return sylm_rime_set_allowed_packs(pack_names, count) == 0 ? RB_TRUE : RB_FALSE;
#else
  (void)pack_names;
  (void)count;
  return RB_FALSE;
#endif
}

int rb_lm_inspect_file(const char* path, rb_lm_file_info_t* out_info) {
#ifdef RB_WITH_SONGYAN_LM
  if (!path || !out_info) return RB_FALSE;
  syv10_base_info_t info;
  memset(&info, 0, sizeof(info));
  if (sylm_rime_inspect_file(path, &info) != 0) return RB_FALSE;
  memcpy(out_info->format_magic, info.format_magic, sizeof(out_info->format_magic));
  out_info->format_version = info.format_version;
  memcpy(out_info->tier, info.tier, sizeof(out_info->tier));
  out_info->capabilities = info.capabilities;
  out_info->file_bytes = info.file_bytes;
  out_info->est_active_ram_bytes = info.est_active_ram_bytes;
  out_info->vocab_size = info.vocab_size;
  out_info->d_model = info.d_model;
  out_info->n_layers = info.n_layers;
  out_info->n_heads = info.n_heads;
  out_info->n_kv_heads = info.n_kv_heads;
  out_info->head_dim = info.head_dim;
  out_info->shared_ffn_dim = info.shared_ffn_dim;
  out_info->pack_ffn_dim = info.pack_ffn_dim;
  out_info->max_seq_len = info.max_seq_len;
  out_info->mhc_streams = info.mhc_streams;
  out_info->qat_bits = info.qat_bits;
  out_info->num_embedded_packs = info.num_embedded_packs;
  memcpy(out_info->arch_hash, info.arch_hash, sizeof(out_info->arch_hash));
  return RB_TRUE;
#else
  (void)path;
  (void)out_info;
  return RB_FALSE;
#endif
}

/* ---- SongyanIME (native C++20 two-stage decoder middleware) -------------- */

#ifdef RB_WITH_SONGYAN_IME
typedef struct rb_ime_snapshot_box {
  SyImeSnapshot raw;
  rb_ime_candidate* candidates;
  rb_ime_rail_item* rail_locked;
  rb_ime_rail_item* rail_options;
} rb_ime_snapshot_box;

static int rb_ime_pack_snapshot(const SyImeSnapshot* raw, rb_ime_snapshot* out) {
  memset(out, 0, sizeof(*out));
  rb_ime_snapshot_box* box = (rb_ime_snapshot_box*)calloc(1, sizeof(rb_ime_snapshot_box));
  if (!box) {
    SyImeSnapshot tmp = *raw;
    syime_snapshot_free(&tmp);
    return RB_FALSE;
  }
  box->raw = *raw;

  if (raw->candidate_count > 0 && raw->candidates != NULL) {
    box->candidates = (rb_ime_candidate*)calloc(raw->candidate_count, sizeof(rb_ime_candidate));
    if (!box->candidates) goto oom;
    for (size_t i = 0; i < raw->candidate_count; ++i) {
      box->candidates[i].text = raw->candidates[i].text;
      box->candidates[i].canonical_syllables = raw->candidates[i].canonical_syllables;
      box->candidates[i].span_start = raw->candidates[i].span_start;
      box->candidates[i].span_end = raw->candidates[i].span_end;
      box->candidates[i].score = raw->candidates[i].score;
      box->candidates[i].is_sentence = raw->candidates[i].is_sentence;
      box->candidates[i].is_english = raw->candidates[i].is_english;
      box->candidates[i].is_csw = raw->candidates[i].is_csw;
      box->candidates[i].is_user_word = raw->candidates[i].is_user_word;
      box->candidates[i].is_typo_repaired = raw->candidates[i].is_typo_repaired;
    }
  }
  if (raw->rail_locked_count > 0 && raw->rail_locked != NULL) {
    box->rail_locked = (rb_ime_rail_item*)calloc(raw->rail_locked_count, sizeof(rb_ime_rail_item));
    if (!box->rail_locked) goto oom;
    for (size_t i = 0; i < raw->rail_locked_count; ++i) {
      box->rail_locked[i].spelling = raw->rail_locked[i].spelling;
      box->rail_locked[i].syllable_id = raw->rail_locked[i].syllable_id;
      box->rail_locked[i].span_start = raw->rail_locked[i].span_start;
      box->rail_locked[i].span_end = raw->rail_locked[i].span_end;
      box->rail_locked[i].is_exact = raw->rail_locked[i].is_exact;
      box->rail_locked[i].is_fuzzy = raw->rail_locked[i].is_fuzzy;
    }
  }
  if (raw->rail_options_count > 0 && raw->rail_options != NULL) {
    box->rail_options = (rb_ime_rail_item*)calloc(raw->rail_options_count, sizeof(rb_ime_rail_item));
    if (!box->rail_options) goto oom;
    for (size_t i = 0; i < raw->rail_options_count; ++i) {
      box->rail_options[i].spelling = raw->rail_options[i].spelling;
      box->rail_options[i].syllable_id = raw->rail_options[i].syllable_id;
      box->rail_options[i].span_start = raw->rail_options[i].span_start;
      box->rail_options[i].span_end = raw->rail_options[i].span_end;
      box->rail_options[i].is_exact = raw->rail_options[i].is_exact;
      box->rail_options[i].is_fuzzy = raw->rail_options[i].is_fuzzy;
    }
  }

  out->generation = raw->generation;
  out->lm_rescored = raw->lm_rescored;
  out->preedit = raw->preedit;
  out->committed_prefix = raw->committed_prefix;
  out->raw_input = raw->raw_input;
  out->commit_text = raw->commit_text;
  out->cursor_pos = raw->cursor_pos;
  out->allowed_packs = raw->allowed_packs;
  out->has_more = raw->has_more;
  out->total_loaded = raw->total_loaded;
  out->candidates = box->candidates;
  out->candidate_count = box->candidates ? raw->candidate_count : 0;
  out->rail_locked = box->rail_locked;
  out->rail_locked_count = box->rail_locked ? raw->rail_locked_count : 0;
  out->rail_options = box->rail_options;
  out->rail_options_count = box->rail_options ? raw->rail_options_count : 0;
  out->internal_arena = box;
  return RB_TRUE;

oom:
  syime_snapshot_free(&box->raw);
  free(box->candidates);
  free(box->rail_locked);
  free(box->rail_options);
  free(box);
  return RB_FALSE;
}
#endif

int rb_ime_bind_session(uintptr_t session_id, int is_t9_layout) {
#ifdef RB_WITH_SONGYAN_IME
  if (!session_id) return RB_FALSE;
  SyImeEngine* ime = NULL;
  pthread_mutex_lock(&rb_ime_slot_mutex);
  rb_ime_slot* slot = rb_ime_find_slot_locked(session_id);
  if (!slot) {
    for (int i = 0; i < RB_IME_MAX_SLOTS; ++i) {
      if (rb_ime_slots[i].ime == NULL) {
        slot = &rb_ime_slots[i];
        slot->ime = syime_create_in_memory();
        if (slot->ime != NULL) {
          slot->session_id = session_id;
          slot->active = 0;
        }
        break;
      }
    }
  }
  if (slot && slot->ime) {
    ime = slot->ime;
  }
  pthread_mutex_unlock(&rb_ime_slot_mutex);
  if (!ime) return RB_FALSE;

  int bound = syime_bind_rime_session(ime, session_id, is_t9_layout ? 1 : 0) != 0 ? RB_TRUE : RB_FALSE;
#ifdef RB_WITH_SONGYAN_LM
  syime_attach_sylm_session(ime, bound ? sylm_rime_current_session() : NULL);
#endif
  pthread_mutex_lock(&rb_ime_slot_mutex);
  rb_ime_slot* updated = rb_ime_find_slot_locked(session_id);
  if (updated) updated->active = bound;
  pthread_mutex_unlock(&rb_ime_slot_mutex);
  return bound;
#else
  (void)session_id;
  (void)is_t9_layout;
  return RB_FALSE;
#endif
}

int rb_ime_refresh_options(uintptr_t session_id) {
#ifdef RB_WITH_SONGYAN_IME
  if (!session_id) return RB_FALSE;
  rb_ime_slot* slot = rb_ime_find_slot_locked(session_id);
  if (!slot || !slot->active || !slot->ime) return RB_FALSE;
  return syime_refresh_rime_options(slot->ime, session_id) != 0 ? RB_TRUE : RB_FALSE;
#else
  (void)session_id;
  return RB_FALSE;
#endif
}

int rb_ime_is_active(uintptr_t session_id) {
#ifdef RB_WITH_SONGYAN_IME
  int active = RB_FALSE;
  pthread_mutex_lock(&rb_ime_slot_mutex);
  rb_ime_slot* slot = rb_ime_find_slot_locked(session_id);
  if (slot && slot->active) active = RB_TRUE;
  pthread_mutex_unlock(&rb_ime_slot_mutex);
  return active;
#else
  (void)session_id;
  return RB_FALSE;
#endif
}

uint64_t rb_ime_current_generation(uintptr_t session_id) {
#ifdef RB_WITH_SONGYAN_IME
  uint64_t gen = 0;
  pthread_mutex_lock(&rb_ime_slot_mutex);
  rb_ime_slot* slot = rb_ime_find_slot_locked(session_id);
  if (slot && slot->ime) gen = syime_current_generation(slot->ime);
  pthread_mutex_unlock(&rb_ime_slot_mutex);
  return gen;
#else
  (void)session_id;
  return 0;
#endif
}

uint64_t rb_ime_bump_generation_hint(uintptr_t session_id) {
#ifdef RB_WITH_SONGYAN_IME
  uint64_t gen = 0;
  pthread_mutex_lock(&rb_ime_slot_mutex);
  rb_ime_slot* slot = rb_ime_find_slot_locked(session_id);
  if (slot && slot->ime) gen = syime_bump_generation_hint(slot->ime);
  pthread_mutex_unlock(&rb_ime_slot_mutex);
  return gen;
#else
  (void)session_id;
  return 0;
#endif
}

int rb_ime_process_key(uintptr_t session_id, char ch, float dx, float dy) {
#ifdef RB_WITH_SONGYAN_IME
  rb_ime_slot* slot = rb_ime_find_slot_locked(session_id);
  if (!slot || !slot->active) return RB_FALSE;
  return syime_input_key(slot->ime, ch, dx, dy) != 0 ? RB_TRUE : RB_FALSE;
#else
  (void)session_id;
  (void)ch;
  (void)dx;
  (void)dy;
  return RB_FALSE;
#endif
}

int rb_ime_backspace(uintptr_t session_id) {
#ifdef RB_WITH_SONGYAN_IME
  rb_ime_slot* slot = rb_ime_find_slot_locked(session_id);
  if (!slot || !slot->active) return RB_FALSE;
  return syime_backspace(slot->ime) != 0 ? RB_TRUE : RB_FALSE;
#else
  (void)session_id;
  return RB_FALSE;
#endif
}

void rb_ime_clear(uintptr_t session_id) {
#ifdef RB_WITH_SONGYAN_IME
  rb_ime_slot* slot = rb_ime_find_slot_locked(session_id);
  if (slot && slot->active) syime_clear(slot->ime);
#else
  (void)session_id;
#endif
}

int rb_ime_move_cursor(uintptr_t session_id, size_t pos) {
#ifdef RB_WITH_SONGYAN_IME
  rb_ime_slot* slot = rb_ime_find_slot_locked(session_id);
  if (!slot || !slot->active) return RB_FALSE;
  return syime_move_cursor(slot->ime, pos) != 0 ? RB_TRUE : RB_FALSE;
#else
  (void)session_id;
  (void)pos;
  return RB_FALSE;
#endif
}

int rb_ime_lock_syllable(uintptr_t session_id, const char* spelling,
                         uint16_t span_start, uint16_t span_end) {
#ifdef RB_WITH_SONGYAN_IME
  rb_ime_slot* slot = rb_ime_find_slot_locked(session_id);
  if (!slot || !slot->active) return RB_FALSE;
  return syime_lock_syllable(slot->ime, spelling, span_start, span_end) != 0 ? RB_TRUE : RB_FALSE;
#else
  (void)session_id;
  (void)spelling;
  (void)span_start;
  (void)span_end;
  return RB_FALSE;
#endif
}

int rb_ime_unlock_last(uintptr_t session_id) {
#ifdef RB_WITH_SONGYAN_IME
  rb_ime_slot* slot = rb_ime_find_slot_locked(session_id);
  if (!slot || !slot->active) return RB_FALSE;
  return syime_unlock_last(slot->ime) != 0 ? RB_TRUE : RB_FALSE;
#else
  (void)session_id;
  return RB_FALSE;
#endif
}

int rb_ime_select_candidate(uintptr_t session_id, size_t candidate_index) {
#ifdef RB_WITH_SONGYAN_IME
  rb_ime_slot* slot = rb_ime_find_slot_locked(session_id);
  if (!slot || !slot->active) return RB_FALSE;
  return syime_select_candidate(slot->ime, candidate_index) != 0 ? RB_TRUE : RB_FALSE;
#else
  (void)session_id;
  (void)candidate_index;
  return RB_FALSE;
#endif
}

int rb_ime_delete_candidate(uintptr_t session_id, size_t candidate_index) {
#ifdef RB_WITH_SONGYAN_IME
  rb_ime_slot* slot = rb_ime_find_slot_locked(session_id);
  if (!slot || !slot->active) return RB_FALSE;
  return syime_delete_candidate(slot->ime, candidate_index) != 0 ? RB_TRUE : RB_FALSE;
#else
  (void)session_id;
  (void)candidate_index;
  return RB_FALSE;
#endif
}

void rb_ime_set_privacy(uintptr_t session_id, int enabled) {
#ifdef RB_WITH_SONGYAN_IME
  rb_ime_slot* slot = rb_ime_find_slot_locked(session_id);
  if (slot && slot->ime) syime_set_privacy(slot->ime, enabled ? 1 : 0);
#else
  (void)session_id;
  (void)enabled;
#endif
}

void rb_ime_set_context_left(uintptr_t session_id, const char* context_left) {
#ifdef RB_WITH_SONGYAN_IME
  rb_ime_slot* slot = rb_ime_find_slot_locked(session_id);
  if (slot && slot->ime) syime_set_context_left(slot->ime, context_left ? context_left : "");
#else
  (void)session_id;
  (void)context_left;
#endif
}

int rb_ime_get_snapshot_fast(uintptr_t session_id, size_t offset, size_t limit,
                             rb_ime_snapshot* out_snapshot) {
#ifdef RB_WITH_SONGYAN_IME
  if (!out_snapshot) return RB_FALSE;
  memset(out_snapshot, 0, sizeof(*out_snapshot));
  rb_ime_slot* slot = rb_ime_find_slot_locked(session_id);
  if (!slot || !slot->active) return RB_FALSE;
  SyImeSnapshot raw;
  memset(&raw, 0, sizeof(raw));
  if (!syime_get_snapshot_fast(slot->ime, offset, limit, &raw)) return RB_FALSE;
  return rb_ime_pack_snapshot(&raw, out_snapshot);
#else
  (void)session_id;
  (void)offset;
  (void)limit;
  if (out_snapshot) memset(out_snapshot, 0, sizeof(*out_snapshot));
  return RB_FALSE;
#endif
}

int rb_ime_rescore_if_current(uintptr_t session_id, uint64_t expected_generation,
                              size_t offset, size_t limit,
                              rb_ime_snapshot* out_snapshot) {
#ifdef RB_WITH_SONGYAN_IME
  if (!out_snapshot) return RB_FALSE;
  memset(out_snapshot, 0, sizeof(*out_snapshot));
  rb_ime_slot* slot = rb_ime_find_slot_locked(session_id);
  if (!slot || !slot->active) return RB_FALSE;
  SyImeSnapshot raw;
  memset(&raw, 0, sizeof(raw));
  if (!syime_rescore_if_current(slot->ime, expected_generation, offset, limit, &raw)) {
    return RB_FALSE;
  }
  return rb_ime_pack_snapshot(&raw, out_snapshot);
#else
  (void)session_id;
  (void)expected_generation;
  (void)offset;
  (void)limit;
  if (out_snapshot) memset(out_snapshot, 0, sizeof(*out_snapshot));
  return RB_FALSE;
#endif
}

void rb_ime_snapshot_free(rb_ime_snapshot* snapshot) {
#ifdef RB_WITH_SONGYAN_IME
  if (!snapshot) return;
  rb_ime_snapshot_box* box = (rb_ime_snapshot_box*)snapshot->internal_arena;
  if (box) {
    syime_snapshot_free(&box->raw);
    free(box->candidates);
    free(box->rail_locked);
    free(box->rail_options);
    free(box);
  }
  memset(snapshot, 0, sizeof(*snapshot));
#else
  if (snapshot) memset(snapshot, 0, sizeof(*snapshot));
#endif
}

int rb_ime_predict_next(uintptr_t session_id, size_t max_results,
                        char* out_newline_utf8, size_t out_buf_bytes) {
#ifdef RB_WITH_SONGYAN_IME
  rb_ime_slot* slot = rb_ime_find_slot_locked(session_id);
  if (!slot || !slot->active) return 0;
  return (int)syime_predict_next(slot->ime, max_results, out_newline_utf8, out_buf_bytes);
#else
  (void)session_id;
  (void)max_results;
  (void)out_newline_utf8;
  (void)out_buf_bytes;
  return 0;
#endif
}
