#define _GNU_SOURCE
#include <link.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <limits.h>

/* Linux/ELF only. This measures Boehm cumulative allocated bytes, not libc
   allocations, retained heap, or RSS. The wrapper validates the ELF symbols. */
struct lookup { uintptr_t a, b; int mains, a_ok, b_ok; };

static int find_main(struct dl_phdr_info *info, size_t size, void *arg) {
  (void)size;
  struct lookup *p = arg;
  if (info->dlpi_name[0]) return 0;
  p->mains++;
  uintptr_t base = (uintptr_t)info->dlpi_addr;
  if (p->a > UINTPTR_MAX - base || p->b > UINTPTR_MAX - base) return 1;
  p->a += base;
  p->b += base;
  for (int i = 0; i < info->dlpi_phnum; i++) {
    const ElfW(Phdr) *h = &info->dlpi_phdr[i];
    if (h->p_type != PT_LOAD || !(h->p_flags & PF_X)) continue;
    if (h->p_vaddr > UINTPTR_MAX - base) continue;
    uintptr_t start = base + h->p_vaddr;
    if (h->p_memsz > UINTPTR_MAX - start) continue;
    uintptr_t end = start + h->p_memsz;
    if (p->a >= start && p->a < end) p->a_ok = 1;
    if (p->b >= start && p->b < end) p->b_ok = 1;
  }
  return 0;
}

static int offset(const char *s, uintptr_t *out) {
  if (!s || !*s || *s == '-') return 0;
  char *end;
  unsigned long long n = strtoull(s, &end, 16);
  if (*end || n == 0 || n > UINTPTR_MAX) return 0;
  *out = (uintptr_t)n;
  return 1;
}

__attribute__((destructor)) static void report_total(void) {
  char exe[PATH_MAX], actual[PATH_MAX], expected[PATH_MAX];
  ssize_t n = readlink("/proc/self/exe", exe, sizeof(exe) - 1);
  const char *want = getenv("MEDAKA_GC_PROBE_EXE");
  struct lookup p = {0};
  if (n < 0 || (size_t)n >= sizeof(exe) - 1 || !want) goto bad;
  exe[n] = 0;
  if (!realpath(exe, actual) || !realpath(want, expected) || strcmp(actual, expected)) goto bad;
  if (!offset(getenv("MEDAKA_GC_PROBE_TOTAL"), &p.a) ||
      !offset(getenv("MEDAKA_GC_PROBE_INIT"), &p.b)) goto bad;
  dl_iterate_phdr(find_main, &p);
  if (p.mains != 1 || !p.a_ok || !p.b_ok || p.a == p.b) goto bad;
  int (*is_initialized)(void) = (int (*)(void))p.b;
  size_t (*total_bytes)(void) = (size_t (*)(void))p.a;
  if (!is_initialized()) goto bad;
  fprintf(stderr, "[gc-total] %ld %zu\n", (long)getpid(), total_bytes());
  return;
bad:
  fprintf(stderr, "[gc-total-error] probe validation failed\n");
}
