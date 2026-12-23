/* What a call's `Net` grant and the bounds in force admit, read from the
   externs themselves: the checker refuses a program that names a host outside
   its bound, so no program reaches most of these. A refused call must reach
   nothing, so the loopback listener here counts the connections made to it. */
#include "medaka_abi.h"
#include "medaka_runtime.h"
#include <gc.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

extern long long mdk_str_lit(const char *, long long);
extern long long mdk_cons(long long, long long);
extern long long mdk_net_resolve_granted(long long, long long);
extern long long mdk_net_tcp_connect(long long, long long);
extern long long mdk_net_tcp_connect_granted(long long, long long, long long);
extern long long mdk_net_connect_start_granted(long long, long long, long long);
extern long long mdk_net_tcp_listen_granted(long long, long long, long long);
extern long long mdk_net_set_nonblock(long long, long long);
extern long long mdk_net_try_accept(long long);
extern long long mdk_net_listen_port(long long);
extern long long mdk_net_close(long long);

#define TAG(n) (((long long)(n) << 1) | 1)
#define TEXT(s) mdk_str_lit((s), sizeof(s) - 1)

static long long field(long long cell) { return ((const long long *)cell)[1]; }
static int is_ok(long long result) { return *(const long long *)result == MDK_TAG_OK; }
static int is_refused(long long result) {
  return !is_ok(result) && !strncmp((const char *)field(result) + 24, "ENOTCAPABLE: ", 13);
}
static long long only(long long element) { return mdk_cons(element, mdk_nil()); }

static long long listener, port;

/* How many connections reached the listener since the last call, waiting up to
   two seconds for `expected` of them: a connection made is not at once one the
   listener can accept. */
static int reached(int expected) {
  int count = 0;
  for (int waits = 0;;) {
    long long got = mdk_net_try_accept(listener);
    if (is_ok(got) && field(got) != mdk_none()) {
      mdk_net_close(field(field(got)));
      count++;
    } else if (count >= expected || waits++ == 200) {
      return count;
    } else {
      nanosleep(&(struct timespec){0, 10000000}, NULL);
    }
  }
}

/* Whether each opening call admits `host` under `grant`: 1 when all do, 0 when
   all refuse and nothing reached the listener, else -1. */
static int admits(long long host, long long grant) {
  long long made[2] = {mdk_net_tcp_connect_granted(host, port, grant),
                       mdk_net_connect_start_granted(host, port, grant)};
  long long found = mdk_net_resolve_granted(host, grant);
  long long opened = mdk_net_tcp_listen_granted(host, TAG(0), grant);
  int refused = is_refused(made[0]) + is_refused(made[1]) + is_refused(found) + is_refused(opened);
  int allowed = is_ok(made[0]) + is_ok(made[1]) + is_ok(found) + is_ok(opened);
  int connections = reached(is_ok(made[0]) + is_ok(made[1]));
  for (int i = 0; i < 2; i++) if (is_ok(made[i])) mdk_net_close(field(made[i]));
  if (is_ok(opened)) mdk_net_close(field(opened));
  if (allowed == 4 && connections == 2) return 1;
  return refused == 4 && connections == 0 ? 0 : -1;
}

static int judge(const char *name, int expected, long long host, long long grant) {
  int got = admits(host, grant);
  if (got == expected) return 0;
  fprintf(stderr, "Net bound, %s: expected %d, got %d\n", name, expected, got);
  return 1;
}

int vm_net_bound_tests(void) {
  long long address = TEXT("127.0.0.1"), local = TEXT("localhost");
  long long nil = mdk_nil();
  long long opened = mdk_net_tcp_listen_granted(address, TAG(0), nil);
  if (!is_ok(opened)) { fprintf(stderr, "Net bound: no loopback listener\n"); return 1; }
  listener = field(opened);
  port = field(mdk_net_listen_port(listener));
  mdk_net_set_nonblock(listener, TAG(1));

  int failed = 0;
  failed |= judge("no grant", 1, address, nil);
  failed |= judge("exact", 1, address, only(address));
  failed |= judge("second element", 1, address, mdk_cons(TEXT("a.example"), only(address)));
  failed |= judge("another host", 0, address, only(TEXT("127.0.0.2")));
  failed |= judge("a longer host", 0, address, only(TEXT("127.0.0")));
  failed |= judge("prefix", 1, address, only(TEXT("127.0.*")));
  failed |= judge("another prefix", 0, address, only(TEXT("127.1.*")));
  failed |= judge("everything", 1, address, only(TEXT("*")));
  failed |= judge("nothing", 0, address, only(TEXT("")));
  failed |= judge("an element holding a NUL", 0, address, only(TEXT("127.0.0.1\0*")));
  failed |= judge("another spelling of the address", 0, TEXT("127.1"), only(address));
  failed |= judge("the name of an address", 0, local, only(address));
  failed |= judge("a dot before a prefix's own", 0, TEXT("localhost."), only(TEXT("localhost.*")));

  /* Only a connection is asked of these: a resolver may answer the name with
     an address of another family first, for `listen`. */
  long long spelled[][2] = {
      {TEXT("LocalHost"), TEXT("localhost")}, {TEXT("localhost"), TEXT("LOCALHOST")},
      {TEXT("localhost."), TEXT("localhost")}, {TEXT("localhost"), TEXT("localhost.")},
      {TEXT("LOCALHOST"), TEXT("local*")}, {TEXT("localhost"), TEXT("LOCAL*")}};
  for (size_t i = 0; i < sizeof spelled / sizeof spelled[0]; i++) {
    long long made = mdk_net_tcp_connect_granted(spelled[i][0], port, only(spelled[i][1]));
    if (is_refused(made)) { fprintf(stderr, "Net bound: spelling %zu refused\n", i); failed = 1; }
    reached(is_ok(made));
    if (is_ok(made)) mdk_net_close(field(made));
  }

  long long every = mdk_net_tcp_listen_granted(TEXT(""), TAG(0), only(address));
  if (!is_refused(every)) { fprintf(stderr, "Net bound: listened on every interface\n"); failed = 1; }
  if (!is_refused(mdk_net_tcp_listen_granted(TEXT(""), TAG(0), only(TEXT(""))))) {
    fprintf(stderr, "Net bound: the empty element admitted every interface\n"); failed = 1;
  }

  /* A bound around the call holds beside the call's own grant, and holds the
     calls of an older compiler, which give none. A file bound does not. */
  struct mdk_file_bound outer, inner, file;
  struct mdk_file_bound *before = mdk_file_bound_checkpoint();
  mdk_file_bound_push(&file, MDK_BOUND_READ, only(TEXT("nothing-here")));
  failed |= judge("under a file bound", 1, address, only(address));
  mdk_file_bound_push(&outer, MDK_BOUND_NET, only(TEXT("127.*")));
  failed |= judge("within a wider bound", 1, address, only(address));
  if (mdk_file_bound_push(&inner, MDK_BOUND_NET, only(TEXT("127.*")))) {
    fprintf(stderr, "Net bound: an equal bound was entered again\n"); failed = 1;
  }
  mdk_file_bound_push(&inner, MDK_BOUND_NET, only(TEXT("127.0.0.2")));
  failed |= judge("under a narrower bound", 0, address, only(address));
  failed |= judge("under a narrower bound, no grant", 0, address, nil);
  if (!is_refused(mdk_net_tcp_connect(address, port)) || reached(0)) {
    fprintf(stderr, "Net bound: a call that gives no grant left the bound\n"); failed = 1;
  }
  mdk_file_bound_restore(&outer);
  failed |= judge("after the narrower bound", 1, address, only(address));
  mdk_file_bound_restore(before);
  mdk_net_close(listener);
  return failed;
}
