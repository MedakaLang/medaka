/* A socket closed on one thread while a call on another is blocked in it. No
   Medaka program runs two threads, so this drives the externs directly. The
   blocked call must end, with EBADF, and must not touch the descriptor that
   takes the closed one's number. */
#if defined(__APPLE__)
#define _DARWIN_C_SOURCE 1
#endif
#define _POSIX_C_SOURCE 200809L
#define GC_THREADS
#include "medaka_abi.h"
#include <gc.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

extern long long mdk_str_lit(const char *, long long);
extern long long mdk_net_tcp_listen(long long, long long);
extern long long mdk_net_tcp_connect(long long, long long);
extern long long mdk_net_tcp_accept(long long);
extern long long mdk_net_listen_port(long long);
extern long long mdk_net_set_timeout(long long, long long);
extern long long mdk_net_send(long long, long long);
extern long long mdk_net_recv(long long, long long);
extern long long mdk_net_close(long long);
extern long long mdk_io_poll(long long, long long, long long);

#define TAG(n) (((long long)(n) << 1) | 1)
static long long field(long long cell) { return ((const long long *)cell)[1]; }
static int is_ok(long long result) {
  return *(const long long *)result == MDK_TAG_OK;
}
static int is_ebadf(long long result) {
  return !is_ok(result) && !strncmp((const char *)field(result) + 24, "EBADF: ", 7);
}
static long long host(void) { return mdk_str_lit("127.0.0.1", 9); }
static void pause_ms(long ms) {
  struct timespec t = {ms / 1000, ms % 1000 * 1000000L};
  nanosleep(&t, NULL);
}

typedef struct {
  long long (*run)(long long);
  long long handle, result;
} blocked_call;

static long long receive(long long s) { return mdk_net_recv(s, TAG(64)); }
static long long poll_one(long long s) {
  static long long fds[2] = {1}, interests[2] = {1, TAG(1)};
  fds[1] = s;
  return mdk_io_poll((long long)fds, (long long)interests, TAG(5000));
}
static void *run_blocked(void *arg) {
  blocked_call *call = arg;
  call->result = call->run(call->handle);
  return NULL;
}

/* Closes `handle` under a call blocked in it, then opens a connection to
   `port`, which would have the closed one's number, and sends it a byte. */
static int close_under(blocked_call *call, long long listener, long long port) {
  pthread_t thread;
  if (GC_pthread_create(&thread, NULL, run_blocked, call)) return 1;
  pause_ms(100);
  int failed = !is_ok(mdk_net_close(call->handle));
  long long client = mdk_net_tcp_connect(host(), port);
  long long server = mdk_net_tcp_accept(listener);
  long long byte[2] = {1, TAG(7)};
  failed |= !is_ok(client) || !is_ok(server) ||
            !is_ok(mdk_net_send(field(client), (long long)byte)) ||
            !is_ok(mdk_net_send(field(server), (long long)byte));
  GC_pthread_join(thread, NULL);
  if (failed) return 1;
  mdk_net_set_timeout(field(client), TAG(5000));
  mdk_net_set_timeout(field(server), TAG(5000));
  long long at_client = receive(field(client)), at_server = receive(field(server));
  failed = !is_ok(at_client) || *(const long long *)field(at_client) != 1 ||
           !is_ok(at_server) || *(const long long *)field(at_server) != 1;
  return failed | !is_ebadf(mdk_net_close(call->handle)) |
         !is_ok(mdk_net_close(field(client))) | !is_ok(mdk_net_close(field(server)));
}

int vm_net_handle_tests(void) {
  long long opened = mdk_net_tcp_listen(host(), TAG(0));
  if (!is_ok(opened)) goto fail;
  long long listener = field(opened), port = field(mdk_net_listen_port(listener));
  for (int polls = 0; polls < 2; polls++) {
    long long client = mdk_net_tcp_connect(host(), port), server = mdk_net_tcp_accept(listener);
    if (!is_ok(client) || !is_ok(server)) goto fail;
    mdk_net_set_timeout(field(client), TAG(5000));
    blocked_call call = {polls ? poll_one : receive, field(client), 0};
    if (close_under(&call, listener, port)) goto fail;
    if (polls ? !is_ok(call.result) || ((const long long *)field(call.result))[1] != TAG(3)
              : !is_ebadf(call.result)) goto fail;
    mdk_net_close(field(server));
  }
#if defined(__linux__)
  /* Closing a listener under a blocked accept wakes it on Linux alone. */
  long long other = mdk_net_tcp_listen(host(), TAG(0));
  if (!is_ok(other)) goto fail;
  blocked_call call = {mdk_net_tcp_accept, field(other), 0};
  if (close_under(&call, listener, port) || !is_ebadf(call.result)) goto fail;
#endif
  return !is_ok(mdk_net_close(listener));
fail:
  fprintf(stderr, "a socket closed under a blocked call was not isolated\n");
  return 1;
}
