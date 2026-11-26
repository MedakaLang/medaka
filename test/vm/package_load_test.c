#include "vm/package.h"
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

/* The binary's own site table, which the loader joins an object's files to. */
static const char *const own_table[] = {"cli/one.mdk", "cli/two.mdk", NULL};
static const char *const *site_table = own_table;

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
  word(&o, 1); o.data[o.n++] = 0; /* no source site */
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

/* A package id resolves, a program id resolves, the ids between the binary's own
   table and the first file name no file, and an id at or below the binary's own
   files, or repeated, is refused with the table left as it was. */
static int install_site_files(void) {
  const char *all[] = {"core"};
  const site_file joined[] = {{5, "pkg/a.mdk"}, {7, "prog.mdk"}};
  const site_file below[] = {{2, "pkg/a.mdk"}};
  const site_file twice[] = {{5, "pkg/a.mdk"}, {5, "prog.mdk"}};
  const site_file zero[] = {{0, "pkg/a.mdk"}};
  const site_file later[] = {{3, "later.mdk"}};
  mdk_vm_package_use_site_cell(&site_table);
  object ok = build_files("pkg-1", all, 1, 0, joined, 2);
  object under = build_files("pkg-1", all, 1, 0, below, 1);
  object repeats = build_files("pkg-1", all, 1, 0, twice, 2);
  object nil = build_files("pkg-1", all, 1, 0, zero, 1);
  object second = build_files("pkg-1", all, 1, 0, later, 1);
  if (!load_fails(&under, &package, (const char *[]){"at or below", NULL}) ||
      !load_fails(&repeats, &package, (const char *[]){"repeated", NULL}) ||
      !load_fails(&nil, &package, (const char *[]){"out of range", NULL}) ||
      site_table != own_table) {
    fputs("site file refusal failed\n", stderr); return 1;
  }
  mdk_vm_fault fault = {0};
  mdk_vm_program *program = mdk_vm_load_with_package(ok.data, ok.n, &package, &fault);
  if (!program) { fprintf(stderr, "load: %s\n", fault.reason); return 1; }
  /* Installed by the load, before any initialiser can run. */
  const char *const *t = site_table;
  if (log_size || t == own_table || strcmp(t[0], "cli/one.mdk") || strcmp(t[1], "cli/two.mdk") ||
      strcmp(t[2], "") || strcmp(t[3], "") || strcmp(t[4], "pkg/a.mdk") || strcmp(t[5], "") ||
      strcmp(t[6], "prog.mdk") || t[7]) {
    fputs("site files not joined\n", stderr); return 1;
  }
  mdk_vm_program_destroy(program);
  program = mdk_vm_load_with_package(second.data, second.n, &package, &fault);
  if (!program) { fprintf(stderr, "load: %s\n", fault.reason); return 1; }
  t = site_table;
  if (strcmp(t[2], "later.mdk") || t[3]) {
    fputs("second object not joined to the binary's own table\n", stderr); return 1;
  }
  mdk_vm_program_destroy(program);
  mdk_vm_package_use_site_cell(NULL);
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
  return install_site_files();
}
