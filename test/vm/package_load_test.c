#include "vm/package.h"
#include "vm/closure.h"
#include "vm/object.h"
#include "vm/opcodes.h"
#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef struct { unsigned char data[512]; size_t n; } object;
static void word(object *o, uint32_t value) {
  for (unsigned i = 0; i < 4; ++i) o->data[o->n++] = (unsigned char)(value >> (8 * i));
}
static void text(object *o, const char *s) {
  word(o, (uint32_t)strlen(s));
  memcpy(o->data + o->n, s, strlen(s));
  o->n += strlen(s);
}

typedef struct { uint32_t id; const char *path; } site_file;

/* An object whose initializer returns Unit, calling the native `app.mark` first
   when `marks`, so the log shows where the program's own initializer ran. An
   object that names a package lists its [files] after its needs. */
static object build_files(const char *digest, const char *const *needs, uint32_t count, int marks,
                          const site_file *files, uint32_t file_count) {
  object o = {{'M', 'D', 'K', 'B'}, 4};
  word(&o, MDK_BCO_FORMAT_VERSION); word(&o, MDK_BC_ISA_VERSION); word(&o, MDK_ABI_VERSION);
  text(&o, "m");
  if (digest) { o.data[o.n++] = 1; text(&o, digest); } else o.data[o.n++] = 0;
  word(&o, count);
  for (uint32_t i = 0; i < count; ++i) text(&o, needs[i]);
  if (digest) {
    word(&o, file_count);
    for (uint32_t i = 0; i < file_count; ++i) { word(&o, files[i].id); text(&o, files[i].path); }
  }
  word(&o, 1); o.data[o.n++] = 4; /* Unit constant */
  if (marks) { word(&o, 1); o.data[o.n++] = 1; text(&o, "app"); text(&o, "mark"); word(&o, 1); }
  else word(&o, 0);
  word(&o, 1); text(&o, "i"); word(&o, 0); word(&o, 0); word(&o, 0);
  unsigned char code[16]; size_t c = 0;
  code[c++] = MDK_BC_CONST;
  code[c++] = 0; code[c++] = 0; code[c++] = 0; code[c++] = 0;
  if (marks) {
    code[c++] = MDK_BC_CALL_EXACT;
    code[c++] = 0; code[c++] = 0; code[c++] = 0; code[c++] = 0;
    code[c++] = 1; code[c++] = 0; code[c++] = 0; code[c++] = 0;
  }
  code[c++] = MDK_BC_RETURN;
  word(&o, (uint32_t)c);
  memcpy(o.data + o.n, code, c); o.n += c;
  word(&o, file_count ? 2 : 1); o.data[o.n++] = 0;
  if (file_count) {
    o.data[o.n++] = 1; text(&o, files[0].path);
    word(&o, 7); word(&o, 2); word(&o, 9); word(&o, 4);
  }
  o.data[o.n++] = 1; word(&o, 0); /* initializer: function 0 */
  return o;
}

static object build(const char *digest, const char *const *needs, uint32_t count, int marks) {
  return build_files(digest, needs, count, marks, NULL, 0);
}

static char log_text[64];
static size_t log_size;
static void note(char c) { if (log_size + 1 < sizeof(log_text)) log_text[log_size++] = c, log_text[log_size] = 0; }
static void init_core(void) { note('k'); }
static void init_map(void) { note('m'); }
static void init_set(void) { note('s'); }
static void mark(mdk_vm_word self, const mdk_vm_word *args, mdk_vm_native_result *out) {
  (void)self;
  note('P');
  *out = (mdk_vm_native_result){.kind = MDK_VM_NATIVE_VALUE, .value = args[0]};
}

static const mdk_vm_native_export rows[] = {{.module = "app", .name = "mark", .arity = 1, .entry = mark}};
static const mdk_vm_package_module modules[] = {
  {"core", init_core}, {"map", init_map}, {"list", NULL}, {"set", init_set},
};
static const mdk_vm_package package = {"pkg-1", rows, 1, modules, 4, "(interface)", 11};
static const mdk_vm_package rowless = {"pkg-1", NULL, 0, modules, 4, "(interface)", 11};

static mdk_vm_limits limits = {4096, 64, 100000};

static int load_fails(const object *o, const mdk_vm_package *p, const char *const *parts) {
  mdk_vm_fault fault = {0};
  mdk_vm_program *program = p ? mdk_vm_load_with_package(o->data, o->n, p, &fault)
                              : mdk_vm_load(o->data, o->n, &fault);
  if (program) { mdk_vm_program_destroy(program); return 0; }
  for (; *parts; ++parts)
    if (!fault.reason || !strstr(fault.reason, *parts)) {
      fprintf(stderr, "refusal lacks '%s': %s\n", *parts, fault.reason ? fault.reason : "(none)");
      return 0;
    }
  return 1;
}

static int initialize(const object *o, const char *expected_log) {
  mdk_vm_fault fault = {0};
  mdk_vm_program *program = mdk_vm_load_with_package(o->data, o->n, &package, &fault);
  if (!program) { fprintf(stderr, "load: %s\n", fault.reason); return 0; }
  if (log_size) { fprintf(stderr, "load ran code: %s\n", log_text); return 0; }
  if (!mdk_vm_initialize(program, limits, &fault)) {
    fprintf(stderr, "initialize: %s\n", fault.reason); return 0;
  }
  mdk_vm_program_destroy(program);
  if (strcmp(log_text, expected_log)) {
    fprintf(stderr, "initialiser log '%s', expected '%s'\n", log_text, expected_log); return 0;
  }
  log_size = 0; log_text[0] = 0;
  return 1;
}

static int has_path(unsigned id, const char *path) {
  struct mdk_source_location source;
  unsigned long long site = ((unsigned long long)id << MDK_SITE_FILE_SHIFT) |
                            (3ULL << MDK_SITE_LINE_SHIFT) | 7;
  if (!mdk_packed_site_source(site, &source)) return path == NULL;
  return path && source.line == 3 && source.column == 7 &&
         source.file_size == strlen(path) && !memcmp(source.file, path, source.file_size);
}

static int package_ranges(const char *file, const char *bytecode) {
  const uint64_t base = UINT64_C(1) << (MDK_SITE_FILE_BITS + MDK_SITE_FILE_SHIFT);
  struct mdk_source_location first, second;
  if (mdk_packed_site_source(2 * base, &first) ||
      !mdk_packed_site_source(2 * base + 1, &first) ||
      first.file_size != strlen(bytecode) || memcmp(first.file, bytecode, first.file_size) ||
      first.line != 7 || first.column != 2 || first.end_line != 9 || first.end_column != 4 ||
      mdk_packed_site_source(2 * base + 2, &first)) return 0;
  return mdk_packed_site_source(base, &first) && mdk_packed_site_source(base + 1, &second) &&
         first.file_size == strlen(file) && !memcmp(first.file, file, first.file_size) &&
         second.file == first.file && first.line == 3 && first.column == 7 &&
         second.line == 3 && second.column == 7 && first.end_line == 3 && first.end_column == 10 &&
         second.end_line == 4 && second.end_column == 1 && !mdk_packed_site_source(base + 3, &first);
}

/* A native range can use a file the executable already owns, even if the
   linked object contributes no extra file IDs. */
static int host_range(const mdk_vm_package *pkg) {
  object bare = build("pkg-1", NULL, 0, 0);
  mdk_vm_fault fault;
  mdk_vm_program *p = mdk_vm_load_with_package(bare.data, bare.n, pkg, &fault);
  if (!p) return 0;
  struct mdk_source_location source;
  const struct mdk_site_file_table *previous = mdk_swap_site_files(&p->site_files);
  uint64_t base = UINT64_C(1) << (MDK_SITE_FILE_BITS + MDK_SITE_FILE_SHIFT);
  int ok = mdk_packed_site_source(base + 2, &source) && source.file_size == strlen("cli/one.mdk") &&
           !memcmp(source.file, "cli/one.mdk", source.file_size) && source.line == 3 &&
           source.column == 7 && source.end_line == 5 && source.end_column == 1;
  mdk_swap_site_files(previous);
  mdk_vm_program_destroy(p);
  return ok;
}

static mdk_vm_program *inner_program;
static int visiting_inner, site_visits, site_failures;

static void check_site(mdk_vm_word self, const mdk_vm_word *args, mdk_vm_native_result *out) {
  (void)self;
  const char *expected = visiting_inner ? "later.mdk" : "pkg/a.mdk";
  ++site_visits;
  if (!has_path(1, "cli/one.mdk") || !has_path(3, NULL) || !has_path(5, expected) ||
      !has_path(65535, visiting_inner ? NULL : "prog.mdk") || !package_ranges(expected, visiting_inner ? "later.mdk" : "prog.mdk")) ++site_failures;
  if (!visiting_inner) {
    mdk_vm_result value = {0};
    mdk_vm_fault fault = {0};
    visiting_inner = 1;
    mdk_vm_word closure = mdk_vm_closure_new(inner_program, 0, NULL);
    if (!mdk_vm_apply(closure, NULL, 0, limits, &value, &fault)) ++site_failures;
    mdk_vm_result_destroy(&value);
    visiting_inner = 0;
    if (!has_path(5, expected)) ++site_failures;
  }
  *out = (mdk_vm_native_result){.kind = MDK_VM_NATIVE_VALUE, .value = args[0]};
}

static void jump_to_input(mdk_vm_word self, const mdk_vm_word *args, mdk_vm_native_result *out) {
  (void)args;
  mdk_vm_word target = ((mdk_vm_word *)(uintptr_t)self)[MDK_VM_NATIVE_CAPTURE_START];
  mdk_vm_native_transfer(out, target, 0, NULL);
}

static int program_site_files(void) {
  const site_file joined[] = {{65535, "prog.mdk"}, {5, "pkg/a.mdk"}};
  const site_file below[] = {{2, "bad.mdk"}}, twice[] = {{5, "a"}, {5, "b"}};
  const site_file zero[] = {{0, "bad.mdk"}}, later[] = {{5, "later.mdk"}};
  object under = build_files("pkg-1", NULL, 0, 0, below, 1);
  object repeats = build_files("pkg-1", NULL, 0, 0, twice, 2);
  object nil = build_files("pkg-1", NULL, 0, 0, zero, 1);
  if (!load_fails(&under, &package, (const char *[]){"binary's own", NULL}) ||
      !load_fails(&repeats, &package, (const char *[]){"repeated", NULL}) ||
      !load_fails(&nil, &package, (const char *[]){"out of range", NULL})) return 1;

  static const mdk_vm_native_export probe[] = {
    {.module = "app", .name = "mark", .arity = 1, .entry = check_site}
  };
  mdk_vm_package pack = package;
  pack.exports = probe;
  const uint64_t start = (UINT64_C(5) << MDK_SITE_FILE_SHIFT) | (UINT64_C(3) << MDK_SITE_LINE_SHIFT) | 7;
  static struct mdk_package_site locations[3];
  locations[0] = (struct mdk_package_site){start, 3, 10};
  locations[1] = (struct mdk_package_site){start, 4, 1};
  locations[2] = (struct mdk_package_site){(UINT64_C(1) << MDK_SITE_FILE_SHIFT) | (UINT64_C(3) << MDK_SITE_LINE_SHIFT) | 7, 5, 1};
  mdk_register_package_sites(probe, locations, 3);
  if (!host_range(&pack) || !mdk_vm_package_sites(&pack) || mdk_vm_package_sites(&package)) return 1;

  object first = build_files("pkg-1", NULL, 0, 1, joined, 2);
  object second = build_files("pkg-1", NULL, 0, 1, later, 1);
  /* Function zero is a public entry in the second object. */
  second.n -= 4;
  second.data[second.n - 1] = 0;
  mdk_vm_fault fault = {0};
  mdk_vm_session *session = mdk_vm_session_open(&pack, &fault);
  if (!session) return 1;
  mdk_vm_program *outer = mdk_vm_session_load(session, first.data, first.n, NULL, 0, &fault);
  object wrong = build("other-package", NULL, 0, 0);
  if (mdk_vm_session_load(session, wrong.data, wrong.n, NULL, 0, &fault) ||
      !fault.reason || !strstr(fault.reason, "other-package")) return 1;
  inner_program = mdk_vm_session_load(session, second.data, second.n, NULL, 0, &fault);
  mdk_vm_session_close(session);
  if (!outer || !inner_program || !has_path(5, NULL)) return 1;
  mdk_vm_word target = mdk_vm_native_new(outer, 1, mark, 0, NULL);
  mdk_vm_word jump = mdk_vm_native_new(inner_program, 0, jump_to_input, 1, &target);
  mdk_vm_result value = {0};
  int ok = !mdk_vm_apply(jump, NULL, 0, limits, &value, &fault) && fault.reason &&
           strstr(fault.reason, "not initialized");
  ok = ok && mdk_vm_initialize(outer, limits, &fault);
  /* A native transfer from the first input enters bytecode in the second. */
  target = mdk_vm_closure_new(inner_program, 0, NULL);
  jump = mdk_vm_native_new(outer, 0, jump_to_input, 1, &target);
  visiting_inner = 1;
  ok = ok && mdk_vm_apply(jump, NULL, 0, limits, &value, &fault);
  mdk_vm_result_destroy(&value);
  ok = ok && mdk_vm_run(inner_program, 0, limits, &value, &fault);
  mdk_vm_result_destroy(&value);
  mdk_vm_program_destroy(inner_program);
  mdk_vm_program_destroy(outer);
  inner_program = NULL;
  if (!ok || site_visits != 4 || site_failures || !has_path(5, NULL) ||
      !has_path(2, "cli/two.mdk")) {
    fputs("native file ids did not follow the executing bytecode object\n", stderr);
    return 1;
  }
  return 0;
}

int vm_package_load_tests(void) {
  const char *all[] = {"set", "core", "list"};
  const char *absent[] = {"core", "zip"};
  const char *twice[] = {"core", "core"};
  const char *mapped[] = {"map", "core"};
  const char *apart[] = {"core", "map", "core"};
  object right = build("pkg-1", all, 3, 1);
  object other = build("pkg-2", all, 3, 1);
  object none = build(NULL, NULL, 0, 0);
  object missing = build("pkg-1", absent, 2, 1);
  object repeated = build("pkg-1", twice, 2, 1);
  object orphan = build(NULL, all, 3, 0);
  object later = build("pkg-1", mapped, 2, 1);
  object bare = build("pkg-1", NULL, 0, 1);
  object separated = build("pkg-1", apart, 3, 1);

  if (!load_fails(&other, &package, (const char *[]){"pkg-2", "pkg-1", NULL}) ||
      !load_fails(&none, &package, (const char *[]){"no package", "pkg-1", NULL})) {
    fputs("package digest refusal failed\n", stderr); return 1;
  }
  if (!load_fails(&missing, &package, (const char *[]){"package has no module zip", NULL}) ||
      !load_fails(&repeated, &package, (const char *[]){"duplicate required module", NULL}) ||
      !load_fails(&separated, &package, (const char *[]){"duplicate required module", NULL}) ||
      !load_fails(&right, &rowless, (const char *[]){"unresolved native function: app.mark", NULL}) ||
      !load_fails(&orphan, &package, (const char *[]){"without a package", NULL}) ||
      !load_fails(&orphan, NULL, (const char *[]){"without a package", NULL})) {
    fputs("package module refusal failed\n", stderr); return 1;
  }
  if (!load_fails(&right, NULL, (const char *[]){"pkg-1", "mdk_vm_load_with_package", NULL})) {
    fputs("package-naming object loaded without a package\n", stderr); return 1;
  }
  {
    mdk_vm_fault fault = {0};
    mdk_vm_program *program = mdk_vm_load_with_exports(right.data, right.n, rows, 1, &fault);
    if (program || !fault.reason || !strstr(fault.reason, "mdk_vm_load_with_package")) {
      fputs("package-naming object loaded with exports\n", stderr); return 1;
    }
  }
  if (log_size) { fputs("a refusal ran an initialiser\n", stderr); return 1; }

  /* Needed: set and core (list has no init); map is not needed. The object lists set
     first, so its initialiser runs first although core precedes it in the package. */
  if (!initialize(&right, "skP")) { fputs("needed initialisers failed\n", stderr); return 1; }
  /* A second object against the same package runs only what has not run. */
  if (!initialize(&later, "mP") || !initialize(&bare, "P") || !initialize(&right, "P")) {
    fputs("per-process initialisation failed\n", stderr); return 1;
  }
  {
    mdk_vm_fault fault = {0};
    mdk_vm_program *program = mdk_vm_load(none.data, none.n, &fault);
    if (!program || !mdk_vm_initialize(program, limits, &fault) || log_size) {
      fputs("package-less object changed\n", stderr); return 1;
    }
    mdk_vm_program_destroy(program);
  }
  return program_site_files();
}
