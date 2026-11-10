/* Retention probe for #5060: does a free list of small cells survive collections
 * when its heads sit in an uncollectable block found only through a __thread
 * variable?  argv[1] is the mode: "ptrfree" (control: GC_I_PTRFREE, the head-only
 * list), "kind" (candidate b: a private kind whose descriptor traces word 0 only),
 * or candidate (c) on GC_I_PTRFREE lists, a push-other-roots callback that walks
 * every thread's lists and either pushes each cell's link word ("push",
 * GC_push_all), scans it at once ("eager", GC_push_all_eager) or sets each cell's
 * mark bit ("setmark", GC_set_mark_bit).  argv[2] = refill batches per list.
 * The list is filled once per thread (main + one GC_pthread_create worker), its
 * cell addresses recorded (hidden) in malloc memory, then the main thread runs
 * collections and churns the SAME kind, counting churned cells that are still on
 * a live list (a collision = a list cell freed and handed out again), then each
 * thread walks its list again and compares. */
#define GC_THREADS
#include <gc.h>
#define GC_ASSERT(expr) ((void)0)
#include <gc/gc_inline.h>
#include <gc/gc_mark.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define HIDE(p) (~(GC_word)(p))
static int kind;
static __thread void **heads;
static void **all_heads[2]; /* the registry candidate (c) needs: every thread's heads */
static int n_heads = 0;
static int batches = 4;
static int cmode = 0; /* 1 = push each link word, 2 = set each cell's mark bit */
static GC_push_other_roots_proc prev_push;
static void push_lists(void) {
  if (prev_push) prev_push();
  for (int t = 0; t < n_heads; t++)
    for (void *p = all_heads[t][1]; p; p = *(void **)p) {
      if (cmode == 1) GC_push_all(p, (char *)p + sizeof(void *));
      else if (cmode == 3) GC_push_all_eager(p, (char *)p + sizeof(void *));
      else GC_set_mark_bit(p);
    }
}

typedef struct { GC_word *a; size_t n; } Snap;
static Snap snaps[2];

static int cmpw(const void *x, const void *y) {
  GC_word a = *(const GC_word *)x, b = *(const GC_word *)y;
  return a < b ? -1 : a > b;
}

static pthread_mutex_t reg_mu = PTHREAD_MUTEX_INITIALIZER;
static Snap fill(void) {
  heads = GC_malloc_uncollectable(GC_TINY_FREELISTS * sizeof(void *));
  pthread_mutex_lock(&reg_mu); all_heads[n_heads++] = heads; pthread_mutex_unlock(&reg_mu);
  for (int b = 0; b < batches; b++) { /* pull several batches onto list 1 (16 B) */
    void *more = 0;
    GC_generic_malloc_many(16, kind, &more);
    void *t = more;
    while (*(void **)t) t = *(void **)t;
    *(void **)t = heads[1];
    heads[1] = more;
  }
  Snap s = {0, 0};
  for (void *p = heads[1]; p; p = *(void **)p) s.n++;
  s.a = malloc(s.n * sizeof(GC_word));
  size_t i = 0;
  for (void *p = heads[1]; p; p = *(void **)p) s.a[i++] = HIDE(p);
  qsort(s.a, s.n, sizeof(GC_word), cmpw);
  return s;
}

static size_t walk_ok(Snap s) {
  size_t i = 0, ok = 0;
  GC_word *now = malloc(s.n * sizeof(GC_word) + 8);
  for (void *p = heads[1]; p && i < s.n + 1; p = *(void **)p) now[i++] = HIDE(p);
  if (i == s.n) {
    qsort(now, i, sizeof(GC_word), cmpw);
    ok = memcmp(now, s.a, s.n * sizeof(GC_word)) == 0;
  }
  free(now);
  return ok ? i : (size_t)-1 - i;
}

static size_t churn(void) {
  size_t hits = 0;
  for (int k = 0; k < 2000; k++) {
    void *l = 0;
    GC_generic_malloc_many(16, kind, &l);
    for (void *p = l; p; p = *(void **)p) {
      GC_word h = HIDE(p);
      for (int t = 0; t < 2; t++)
        if (snaps[t].a && bsearch(&h, snaps[t].a, snaps[t].n, sizeof(GC_word), cmpw)) hits++;
    }
  }
  return hits;
}

static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t cv = PTHREAD_COND_INITIALIZER;
static int stage = 0;

static void *worker(void *arg) {
  (void)arg;
  snaps[1] = fill();
  pthread_mutex_lock(&mu); stage = 1; pthread_cond_broadcast(&cv);
  while (stage != 2) pthread_cond_wait(&cv, &mu);
  pthread_mutex_unlock(&mu);
  size_t w = walk_ok(snaps[1]);
  printf("worker list: %zu cells recorded, walk after collections: %s\n", snaps[1].n,
         w == snaps[1].n ? "intact" : "BROKEN");
  return 0;
}

int main(int argc, char **argv) {
  GC_set_all_interior_pointers(0);
  GC_INIT();
  int ptrfree = argc > 1 && strcmp(argv[1], "ptrfree") == 0;
  if (argc > 1 && strcmp(argv[1], "push") == 0) cmode = 1;
  if (argc > 1 && strcmp(argv[1], "setmark") == 0) cmode = 2;
  if (argc > 1 && strcmp(argv[1], "eager") == 0) cmode = 3;
  if (cmode) { ptrfree = 1; prev_push = GC_get_push_other_roots(); GC_set_push_other_roots(push_lists); }
  if (argc > 2) batches = atoi(argv[2]);
  kind = ptrfree ? GC_I_PTRFREE
                 : (int)GC_new_kind(GC_new_free_list(), (GC_word)8 | GC_DS_LENGTH, 0, 0);
  printf("mode %s batches %d kind %d interior %d\n", argc > 1 ? argv[1] : "kind", batches, kind,
         GC_get_all_interior_pointers());
  pthread_t t;
  GC_pthread_create(&t, 0, worker, 0);
  pthread_mutex_lock(&mu);
  while (stage != 1) pthread_cond_wait(&cv, &mu);
  pthread_mutex_unlock(&mu);
  snaps[0] = fill();
  size_t hits = 0;
  for (int r = 0; r < 5; r++) { GC_gcollect(); hits += churn(); }
  printf("main list: %zu cells recorded, walk after collections: %s\n", snaps[0].n,
         walk_ok(snaps[0]) == snaps[0].n ? "intact" : "BROKEN");
  printf("churned cells that were still on a live list: %zu\n", hits);
  pthread_mutex_lock(&mu); stage = 2; pthread_cond_broadcast(&cv); pthread_mutex_unlock(&mu);
  GC_pthread_join(t, 0);
  return 0;
}
