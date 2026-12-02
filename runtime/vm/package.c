#include "package.h"
#include <gc.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

/* Process-wide record of the modules already initialised, one entry per package
   record. Entries are never freed: a package outlives every program loaded
   against it, and initialisation runs under exclusive ownership. */
typedef struct package_state {
  const mdk_vm_package *package;
  unsigned char *done;
  struct package_state *next;
} package_state;

static package_state *states;

/* Each native image registers its immutable rows once, before main. The address
   of its export table identifies it even when a host loads several packages. */
struct range_image {
  const struct range_image *next;
  const void *exports;
  struct mdk_package_sites sites;
};
static _Atomic(const struct range_image *) range_images;

void mdk_register_package_sites(const void *exports, const struct mdk_package_site *rows, long long count) {
  if (!exports || !rows || count <= 0 || (uint64_t)count > SIZE_MAX / sizeof(*rows)) abort();
  struct range_image *image = malloc(sizeof(*image));
  if (!image) abort();
  image->exports = exports;
  image->sites = (struct mdk_package_sites){(size_t)count, rows};
  image->next = atomic_load_explicit(&range_images, memory_order_relaxed);
  while (!atomic_compare_exchange_weak_explicit(&range_images, &image->next, image,
                                                memory_order_release, memory_order_relaxed)) {}
}

const struct mdk_package_sites *mdk_vm_package_sites(const mdk_vm_package *pkg) {
  const struct range_image *image = atomic_load_explicit(&range_images, memory_order_acquire);
  for (; image; image = image->next)
    if (image->exports == pkg->exports) return &image->sites;
  return NULL;
}

/* The package a binary was built with. The object `make medaka` links defines it
   strongly; every other link of this file (a stage-A emitter, a seed bootstrap,
   a package-free host) has none, and gets this record: no digest and no
   modules, which a loader reads as "this binary carries no package". Retained
   so a link that drops unreferenced sections still shows the default. */
__attribute__((weak, used, retain)) const mdk_vm_package mdk_pkg = {0};

static char *join(const char *a, const unsigned char *b, size_t b_size, const char *c,
                  const unsigned char *d, size_t d_size) {
  size_t la = strlen(a), lc = c ? strlen(c) : 0;
  char *text = GC_malloc_atomic(la + b_size + lc + d_size + 1);
  if (!text) return NULL;
  char *at = text;
  memcpy(at, a, la);
  at += la;
  if (b_size) memcpy(at, b, b_size);
  at += b_size;
  if (lc) memcpy(at, c, lc);
  at += lc;
  if (d_size) memcpy(at, d, d_size);
  at += d_size;
  *at = 0;
  return text;
}

const char *mdk_vm_package_check_digest(const mdk_vm_package *package,
                                        const unsigned char *digest, uint32_t size) {
  size_t length = strlen(package->digest);
  if (digest && size == length && !memcmp(digest, package->digest, length)) return NULL;
  const char *text = digest
    ? join("object compiled against package ", digest, size, ", loaded with package ",
           (const unsigned char *)package->digest, length)
    : join("object names no package, loaded with package ",
           (const unsigned char *)package->digest, length, NULL, NULL, 0);
  return text ? text : "package digest mismatch";
}

const char *mdk_vm_package_unsupplied(const unsigned char *digest, uint32_t size) {
  const char *text = join("object names package ", digest, size,
                          "; load it with mdk_vm_load_with_package", NULL, 0);
  return text ? text : "object names a package; load it with mdk_vm_load_with_package";
}

const char *mdk_vm_package_find_module(const mdk_vm_package *package, const unsigned char *name,
                                       uint32_t size, uint32_t *index) {
  for (size_t i = 0; i < package->module_count; ++i) {
    const char *candidate = package->modules[i].name;
    if (strlen(candidate) == size && !memcmp(candidate, name, size)) {
      *index = (uint32_t)i;
      return NULL;
    }
  }
  const char *text = join("package has no module ", name, size, NULL, NULL, 0);
  return text ? text : "package lacks a needed module";
}

int mdk_vm_package_repeat(const mdk_vm_package *package, const uint32_t *indices, uint32_t count) {
  if (count < 2) return 0;
  unsigned char *seen = calloc(package->module_count ? package->module_count : 1, 1);
  if (!seen) abort();
  int repeated = 0;
  for (uint32_t i = 0; i < count && !repeated; ++i) {
    repeated = seen[indices[i]];
    seen[indices[i]] = 1;
  }
  free(seen);
  return repeated;
}

static package_state *state_of(const mdk_vm_package *package) {
  for (package_state *s = states; s; s = s->next)
    if (s->package == package) return s;
  package_state *s = malloc(sizeof(*s));
  if (!s) return NULL;
  s->done = calloc(package->module_count ? package->module_count : 1, 1);
  if (!s->done) {
    free(s);
    return NULL;
  }
  s->package = package;
  s->next = states;
  states = s;
  return s;
}

void mdk_vm_package_initialize(const mdk_vm_package *package, const uint32_t *needed,
                               uint32_t count) {
  if (!package || !count) return;
  package_state *s = state_of(package);
  if (!s) abort();
  for (uint32_t i = 0; i < count; ++i) {
    uint32_t module = needed[i];
    if (s->done[module]) continue;
    s->done[module] = 1;
    if (package->modules[module].init) package->modules[module].init();
  }
}
