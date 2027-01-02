#define _GNU_SOURCE
#include "medaka_process.h"
#include "medaka_runtime.h"
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#define GC_THREADS
#define GC_NO_THREAD_REDIRECTS
#include <gc.h>
#include <stdatomic.h>
#include <semaphore.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>
#ifdef __linux__
#include <linux/close_range.h>
#include <linux/sched.h>
#include <sys/mman.h>
#ifdef MDK_PROCESS_TESTING
#include <sys/prctl.h>
#endif
#include <sys/syscall.h>
#include <limits.h>
/* waitid's id type for a pidfd. glibc's headers name it from 2.36; the kernel
   has it from 5.4. */
#if defined(__GLIBC__) && !__GLIBC_PREREQ(2, 36)
#define P_PIDFD 3
#endif
#endif

typedef struct { int operation, error; const char *message; } MdkProcessError;
/* `image` is the file to execute: the real path the program was judged by, or
   the file found for a name; NULL when `program` runs as written. The child's
   argv[0] is `program` either way. `named` marks a program given as a name. */
typedef struct { char *program, *cwd; char **argv, **env; int mode[3], group; char *image; int named; } MdkSpawnSpec;
typedef enum { MDK_LAUNCH_PENDING, MDK_LAUNCH_OWNED, MDK_LAUNCH_FAILED,
  MDK_LAUNCH_ABORTED, MDK_LAUNCH_LOST_WAIT, MDK_LAUNCH_ERROR } MdkLaunchStep;
typedef enum { SUBMITTED, LAUNCHING, FAILING, ABORTING, RUNNING, REAPED, LOST, DISPOSED } State;
struct MdkProcess {
  struct MdkProcess *next, *previous;
  State state;
  MdkLaunchStep launch_step;
  int pidfd, error_fd, streams[3], signalled;
  int status_kind, status_value, status_core;
  unsigned char record[2 * sizeof(int)];
  size_t record_len;
  MdkProcessError failure;
  unsigned submission_slot;
  uint64_t submission_generation;
  int stop_requested;
  /* The child's process id; it names this child only while its exit is uncollected. */
  pid_t pid;
  /* Nonzero only for an owned group: the leader's pid, pinned by its unreaped zombie. */
  pid_t pgid;
  /* The file the child was to execute, for what is said when it may not. */
  char *image;
  /* The address of owner_mark: no block this file did not allocate holds it. */
  const void *mark;
#ifdef MDK_PROCESS_TESTING
  pid_t test_pid;
#endif
};
static const char owner_mark;
static pthread_mutex_t process_lock = PTHREAD_MUTEX_INITIALIZER;
static MdkProcess *process_roots;
#ifdef MDK_PROCESS_TESTING
static int test_gate = -1, test_ready = -1;
static int test_signal_error, test_wait_error, test_poll_error;
static int test_signals, test_waits, test_polls, test_group_signals, test_group_error;
static int test_read_error, test_write_error;
#endif

static long long box_int(int n) { return (long long)n * 2 + 1; }
static long long error_tuple_of(int op, int err, long long message) {
  long long *tuple = mdk_alloc(4 * sizeof(long long));
  tuple[0] = MDK_TUPLE_TAG; tuple[1] = box_int(op); tuple[2] = box_int(err);
  tuple[3] = message;
  return (long long)tuple;
}
static long long error_tuple(int op, int err, const char *message) {
  return error_tuple_of(op, err, mdk_runtime_string(message));
}
static long long error_result(int op, int err, const char *message) {
  return mdk_err(error_tuple(op, err, message));
}
static long long start_error_of(int op, int err, long long message, MdkProcess *ticket) {
  long long *tuple = mdk_alloc(5 * sizeof(long long));
  tuple[0] = MDK_TUPLE_TAG; tuple[1] = box_int(op);
  tuple[2] = box_int(err); tuple[3] = message;
  tuple[4] = ticket ? mdk_some((long long)ticket) : mdk_none();
  mdk_gc_wb(tuple);
  return mdk_err((long long)tuple);
}
static long long start_error(MdkProcessError error, MdkProcess *ticket) {
  return start_error_of(error.operation, error.error, mdk_runtime_string(error.message), ticket);
}
static long long launch_result(MdkLaunchStep step, MdkProcess *p, MdkProcessError error) {
  if (step == MDK_LAUNCH_ERROR) return error_result(error.operation, error.error, error.message);
  int kind = step == MDK_LAUNCH_OWNED ? 1 : step == MDK_LAUNCH_ABORTED ? 3 :
             step == MDK_LAUNCH_PENDING ? 0 : 2;
  long long *tuple = mdk_alloc(4 * sizeof(long long));
  tuple[0] = MDK_TUPLE_TAG; tuple[1] = box_int(kind);
  tuple[2] = kind == 1 ? mdk_some((long long)p) : mdk_none();
  mdk_gc_wb(tuple);
  tuple[3] = kind == 2 ? mdk_some(error_tuple(error.operation, error.error, error.message)) : mdk_none();
  mdk_gc_wb(tuple);
  return mdk_ok((long long)tuple);
}
static void root(MdkProcess *p) {
  p->next = process_roots;
  mdk_gc_wb_private(p);
  if (process_roots) { process_roots->previous = p; mdk_gc_wb_private(process_roots); }
  process_roots = p;
}
static void unroot(MdkProcess *p) {
  if (p->previous) { p->previous->next = p->next; mdk_gc_wb_private(p->previous); }
  else if (process_roots == p) process_roots = p->next;
  else return;
  if (p->next) { p->next->previous = p->previous; mdk_gc_wb_private(p->next); }
  p->next = p->previous = NULL;
}
static int close_once(int *slot) {
  int fd = *slot; *slot = -1;
  return fd < 0 ? 0 : close(fd);
}
static void close_streams(MdkProcess *p) {
  for (int i = 0; i < 3; ++i) close_once(&p->streams[i]);
}
static void free_spec(MdkSpawnSpec *s) {
  free(s->program); free(s->image); free(s->cwd);
  if (s->argv) { for (size_t i = 0; s->argv[i]; ++i) free(s->argv[i]); free(s->argv); }
  if (s->env) { for (size_t i = 0; s->env[i]; ++i) free(s->env[i]); free(s->env); }
}
static char *copy_string(long long word) {
  const long long *cell = (const long long *)word;
  long long len = cell[MDK_STRING_BYTE_LENGTH_SLOT];
  if (len < 0 || (uint64_t)len >= SIZE_MAX) { errno = EINVAL; return NULL; }
  const char *bytes = (const char *)cell + MDK_STRING_BYTES_OFFSET;
  if (memchr(bytes, 0, (size_t)len)) { errno = EINVAL; return NULL; }
  char *out = malloc((size_t)len + 1);
  if (out) { memcpy(out, bytes, (size_t)len); out[len] = 0; }
  return out;
}
static size_t list_length(long long list) {
  size_t n = 0;
  while (!(list & 1)) { ++n; list = ((long long *)list)[2]; }
  return n;
}
/* Why spawn options are refused.  Each is the whole message of an
   `InvalidSpawn`, so it names the option and the rule it breaks. */
static const char refused_stream[] = "a stream choice is not a pipe, the null device or an inherited stream, or, for standard error, standard output";
/* Tagged stream choices: 1 a pipe, 3 the null device, 5 this program's own stream. */
/* Modes 0 to 2 are a pipe, the null device and an inherited stream; mode 3,
   standard error only, is whatever the child's standard output is. */
static int stream_choice_ok(long long m, int stream) {
  return m == 1 || m == 3 || m == 5 || (stream == 2 && m == 7);
}
static const char refused_group[] = "the group choice is neither the caller's group nor a new one";
static const char refused_program[] = "the program is not an absolute path; `fs.findProgram` looks a name up in PATH";
static const char refused_cwd[] = "`cwd` is not an absolute path; `currentDir ()` is the caller's directory";
static const char refused_nul[] = "a string holds a NUL character";
static const char refused_count[] = "there are more arguments or variables than memory can index";
static const char refused_size[] = "the arguments and environment together exceed the system's limit (`ARG_MAX`)";
static const char refused_name[] = "an environment variable's name is empty or holds `=`";
static const char refused_twice[] = "the environment names a variable twice";
static const char refused_loader[] = "the environment gives the child a variable that loads code into it (`LD_*`, `DYLD_*` or `GCONV_PATH`), with a value this program does not have itself";
static const char refused_memory[] = "out of memory";

/* Whether a variable makes a program run code from a library it did not choose.
   The dynamic loader reads `LD_*` on Linux and `DYLD_*` on macOS, and glibc's
   iconv loads its converters from GCONV_PATH.  Interpreters and tools have
   variables of their own that do as much (PYTHONPATH, GIT_SSH_COMMAND), and
   those are not here: no list of them could be complete. */
static int loads_code(const char *name) {
  return !strncmp(name, "LD_", 3) || !strncmp(name, "DYLD_", 5) || !strcmp(name, "GCONV_PATH");
}
/* Whether this program was itself started with the variable at this value.  No
   extern changes the program's own environment, and the runtime changes only
   `TMPDIR` (runtime/medaka_rt.c, a run's temporary directory), so whoever
   started it chose the value, and passing it on adds nothing. */
static int is_own_variable(const char *name, const char *value) {
  const char *own = getenv(name);
  return own && !strcmp(own, value);
}

/* The sizes the copies of a child's options take. */
typedef struct { size_t bytes, argc, envc; } InputSize;
/* The system's limit on the bytes of a program's arguments and environment,
   which `execve` enforces too. */
static size_t arg_limit(void) {
  long n = sysconf(_SC_ARG_MAX);
  return n > 0 ? (size_t)n : 131072;
}
/* Adds the string at [word] to [used], counting its terminator and its
   pointer as the kernel does; 0 when that passes [limit]. */
static int add_length(long long word, size_t limit, size_t *used) {
  long long length = ((const long long *)word)[MDK_STRING_BYTE_LENGTH_SLOT];
  if (length < 0 || (uint64_t)length > limit - *used - 1 - sizeof(char *)) return 0;
  *used += (size_t)length + 1 + sizeof(char *); return 1;
}
/* NULL when the strings together fit the system's limit, with *size filled;
   otherwise why not.  Only lengths are read here, so a length past the limit
   is refused before any of its bytes are. */
static const char *measure_inputs(long long program, long long argv, long long cwd, long long env,
                                  InputSize *size) {
  size_t limit = arg_limit(), used = 0;
  *size = (InputSize){0, 0, 0};
  if (limit < 2 * (1 + sizeof(char *))) return refused_size;
  if (!add_length(program, limit, &used) || !add_length(cwd, limit, &used)) return refused_size;
  for (; !(argv & 1); argv = ((const long long *)argv)[2]) {
    ++size->argc;
    if (!add_length(((const long long *)argv)[1], limit, &used)) return refused_size;
  }
  for (; !(env & 1); env = ((const long long *)env)[2]) {
    const long long *pair = (const long long *)((const long long *)env)[1];
    ++size->envc;
    if (!add_length(pair[1], limit, &used) || !add_length(pair[2], limit, &used)) return refused_size;
  }
  size->bytes = used; return NULL;
}
/* A copy of the string, or NULL with *why set to the reason there is none.  The
   performed log says that a call given a NUL was refused. */
static char *copy_or_why(long long word, const char **why) {
  errno = 0;
  char *copy = copy_string(word);
  if (copy) return copy;
  int nul = errno == EINVAL;
  if (nul) mdk_performed_line("refused\n", 8);
  *why = nul ? refused_nul : refused_memory;
  return NULL;
}
/* NULL when the spec is filled, otherwise why the options are refused. With
   `search`, a program written without a `/` is a name: s->named is set, and
   the caller looks it up before anything runs. */
static const char *fill_spec(MdkSpawnSpec *s, long long program, long long argv,
                             long long cwd, long long env, long long in, long long out, long long err,
                             int search) {
  const char *why = NULL;
  long long modes[] = {in, out, err};
  for (int i = 0; i < 3; ++i) { if (!stream_choice_ok(modes[i], i)) return refused_stream; s->mode[i] = (int)(modes[i] >> 1); }
  InputSize size;
  if ((why = measure_inputs(program, argv, cwd, env, &size))) return why;
  if (!(s->program = copy_or_why(program, &why)) || !(s->cwd = copy_or_why(cwd, &why))) return why;
  if (s->program[0] != '/') {
    if (!search || strchr(s->program, '/')) return refused_program;
    s->named = 1;
  }
  if (s->cwd[0] != '/' && strcmp(s->cwd, ".")) return refused_cwd;
  size_t n = list_length(argv), m = list_length(env);
  if (n > SIZE_MAX / sizeof(char *) - 2 || m > SIZE_MAX / sizeof(char *) - 1) return refused_count;
  s->argv = calloc(n + 2, sizeof(char *)); s->env = calloc(m + 1, sizeof(char *));
  if (!s->argv || !s->env || !(s->argv[0] = strdup(s->program))) return refused_memory;
  for (size_t i = 0; i < n; ++i) {
    long long *c = (long long *)argv; s->argv[i + 1] = copy_or_why(c[1], &why); argv = c[2];
    if (!s->argv[i + 1]) return why;
  }
  for (size_t i = 0; i < m; ++i) {
    long long *c = (long long *)env, *pair = (long long *)c[1]; env = c[2];
    char *key = copy_or_why(pair[1], &why), *value = key ? copy_or_why(pair[2], &why) : NULL;
    if (!key || !value) { free(key); free(value); return why; }
    if (!*key || strchr(key, '=')) { free(key); free(value); return refused_name; }
    if (loads_code(key) && !is_own_variable(key, value)) { free(key); free(value); return refused_loader; }
    size_t k = strlen(key), v = strlen(value);
    for (size_t j = 0; j < i; ++j) if (!strncmp(s->env[j], key, k) && s->env[j][k] == '=') { free(key); free(value); return refused_twice; }
    if (k > SIZE_MAX - v - 2 || !(s->env[i] = malloc(k + v + 2))) { free(key); free(value); return refused_memory; }
    memcpy(s->env[i], key, k); s->env[i][k] = '='; memcpy(s->env[i] + k + 1, value, v + 1);
    free(key); free(value);
  }
  return NULL;
}
#ifdef __linux__
/* Whether the call's grant and the `Exec` bounds in force admit the program, an
   absolute path with no NUL. When they do, *image is a new copy of the real
   path to run, or NULL when nothing confines the program. Otherwise
   *operation and *message are the error's. */
static int program_admitted(long long program, long long grant, char **image,
                            int *absent, int *operation, long long *message) {
  char file[PATH_MAX];
  int missing = 0;
  *image = NULL;
  *absent = 0;
  *operation = MDK_PROCESS_REFUSED;
  switch (mdk_program_judge(program, grant, file, &missing, message)) {
  case MDK_PROGRAM_REFUSED: return 0;
  case MDK_PROGRAM_JUDGED:
    if ((*image = strdup(file))) return 1;
    *operation = 0; *message = mdk_runtime_string(refused_memory); return 0;
  case MDK_PROGRAM_MISSING: *absent = missing ? missing : ENOENT; return 1;
  default: return 1;
  }
}
static int move_fd(int fd) {
  if (fd > 2) return fd;
  int moved = fcntl(fd, F_DUPFD_CLOEXEC, 3);
  int saved = errno; close(fd); errno = saved; return moved;
}
static int make_pipe(int fd[2]) {
  if (pipe2(fd, O_CLOEXEC)) return -1;
  fd[0] = move_fd(fd[0]);
  if (fd[0] < 0) { int e = errno; close_once(&fd[1]); errno = e; return -1; }
  fd[1] = move_fd(fd[1]);
  if (fd[1] < 0) { int e = errno; close(fd[0]); fd[0] = -1; errno = e; return -1; }
  return 0;
}
static int nonblock(int fd) {
  int flags = fcntl(fd, F_GETFL);
  return flags < 0 ? -1 : fcntl(fd, F_SETFL, flags | O_NONBLOCK);
}
static int capability(void) {
  errno = 0;
  if (syscall(SYS_pidfd_send_signal, -1, 0, NULL, 0) != -1 || errno != EBADF) return -1;
  siginfo_t info = {0};
  errno = 0;
  if (waitid(P_PIDFD, (id_t)INT_MAX, &info, WEXITED | WNOHANG) != -1 || errno != EBADF) return -1;
  return (int)syscall(SYS_close_range, UINT_MAX, UINT_MAX, CLOSE_RANGE_CLOEXEC);
}

/* The inactive callback owns native memory only; its result moves after acknowledgement. */
typedef struct {
  MdkSpawnSpec spec;
  _Atomic int *stop;
  int pidfd, error_fd, streams[3], created, cancelled;
  /* Written only when a child was made: see `stop_unpublished`. The kernel writes it,
     except for a copying child of clone: the thread that made that one does, after the call. */
  pid_t child_tid;
  pid_t pgid;
  MdkProcessError failure;
#ifdef MDK_PROCESS_TESTING
  pid_t test_pid;
  int child_gate, child_ready;
#endif
} NativeLaunch;
enum { SUBMISSION_FREE, SUBMISSION_QUEUED, SUBMISSION_WORKING, SUBMISSION_DONE };
typedef struct {
  _Atomic int phase, stop;
  uint64_t generation;
  NativeLaunch launch;
  /* Native copies of the options, sized at submission and freed when the
     slot is released. */
  char *arena, **argv, **env;
  size_t bytes, argc, envc;
  /* The launch's `image`, set at submission and freed with the slot. */
  char *image;
  /* Why the options were not copied, or NULL.  Set at submission; the launch
     thread reports it. */
  const char *refused;
} Submission;
static Submission submissions[8];
static MdkProcess *submission_owners[8];
static sem_t submission_jobs;
static int submission_available, submission_init_error;
/* Which launch thread serves the queue.  A thread of an earlier number leaves
 * without launching (mdk_process_launch_thread_retire). */
static _Atomic unsigned submission_serving;
#ifdef MDK_PROCESS_TESTING
static _Atomic int test_submit_gate = -1, test_submit_ready = -1, test_submit_stage;
static _Atomic int test_child_gate = -1, test_child_ready = -1, test_borrowed_hold;
#endif

static void native_init(NativeLaunch *p) {
  memset(p, 0, sizeof(*p));
  p->pidfd = p->error_fd = -1;
  for (int i = 0; i < 3; ++i) p->streams[i] = -1;
}
#ifdef MDK_PROCESS_TESTING
static void submission_hold(int stage) {
  int gate = atomic_load_explicit(&test_submit_gate, memory_order_acquire);
  if (gate >= 0 && atomic_load_explicit(&test_submit_stage, memory_order_acquire) == stage) {
    char byte = 1;
    int ready = atomic_load_explicit(&test_submit_ready, memory_order_acquire);
    if (write(ready, &byte, 1) != 1 || read(gate, &byte, 1) != 1) abort();
  }
}
#endif
/* What the child needs to become the program: prepared by the parent before
   the child exists, and only read by the child. */
typedef struct {
  const MdkSpawnSpec *spec;
  int child[3], error_fd;
  /* The working directory, opened by the parent with no link followed, or -1
     and why it could not be. */
  int cwd, cwd_error;
  sigset_t mask;
#ifdef MDK_PROCESS_TESTING
  int gate, ready;
#endif
} ChildSetup;

/* The child, from its first instruction to execve. It may be running in the
   parent's address space (`borrowed_child`), so it makes system calls and
   writes nothing but its own stack. It does not return. */
static int child_main(void *arg) {
  const ChildSetup *c = arg;
  const MdkSpawnSpec *s = c->spec;
  int failure[2] = {1, 0};
#ifdef MDK_PROCESS_TESTING
  if (c->gate >= 0) {
    char byte = 1;
    /* A held child has a copy of its gate's writing end, so a test that ends
       without opening the gate never closes it. The child dies with the
       thread that made it for as long as it is held. */
    prctl(PR_SET_PDEATHSIG, SIGKILL);
    if (write(c->ready, &byte, 1) != 1 || read(c->gate, &byte, 1) != 1) _exit(126);
    prctl(PR_SET_PDEATHSIG, 0);
  }
#endif
  for (int sig = 1; sig < NSIG; ++sig) {
    if (sig == SIGKILL || sig == SIGSTOP) continue;
    struct sigaction prior;
    if (sigaction(sig, NULL, &prior)) { if (errno == EINVAL) continue; goto child_failure; }
    if (prior.sa_handler != SIG_DFL && (sig == SIGPIPE || prior.sa_handler != SIG_IGN)) {
      struct sigaction reset = {0}; reset.sa_handler = SIG_DFL; sigemptyset(&reset.sa_mask);
      if (sigaction(sig, &reset, NULL)) goto child_failure;
    }
  }
  if (sigprocmask(SIG_SETMASK, &c->mask, NULL)) goto child_failure;
  for (int i = 0; i < 3; ++i) if (dup2(c->child[i], i) < 0) goto child_failure;
  failure[0] = 10; if (s->group && setpgid(0, 0)) goto child_failure;
  if (syscall(SYS_close_range, 3U, UINT_MAX, CLOSE_RANGE_CLOEXEC) < 0) goto child_failure;
  /* The directory is entered by the descriptor the parent opened, so it is
     the one the path named when the parent walked it: a link put on the path
     since leads nowhere else. */
  failure[0] = 3;
  if (c->cwd < 0) { failure[1] = c->cwd_error; goto child_report; }
  if (fchdir(c->cwd) < 0) goto child_failure;
  const char *image = s->image ? s->image : s->program;
  failure[0] = 4; execve(image, s->argv, s->env);
  /* ENOENT for a program file that exists: the file `execve` did not find
     is the interpreter its `#!` line names. */
  if (errno == ENOENT && !access(image, F_OK)) { failure[0] = 14; errno = ENOENT; }
child_failure:
  failure[1] = errno;
child_report:
  while (write(c->error_fd, failure, sizeof(failure)) < 0 && errno == EINTR) {}
  _exit(127);
}

/* A filter that cannot read clone3's arguments, which are in memory, answers
   ENOSYS so that its caller uses clone: the default filter of a container does.
   These are clone's flags for the same child. The exit signal is their low
   byte, and the kernel stores the pidfd where the third argument points, so
   CLONE_PARENT_SETTID, which would use that argument too, is refused beside
   CLONE_PIDFD. A kernel without CLONE_PIDFD would ignore it: `capability` has
   refused one by then, since close_range is newer. EPERM is a refusal and is
   not answered with another call. */
enum { CLONE_FLAGS = CLONE_PIDFD | SIGCHLD };

#if defined(__x86_64__)
/* A clone3 or clone call for a child that starts on a stack of its own. The
   kernel resumes such a child with that stack empty, so there is no frame for C
   to return into: the child calls `fn(arg)` here and exits with what it returns.
   The parent gets the system call's result, a negated errno on failure. `arg`
   is in the register of clone's fifth argument, which the kernel reads only
   under CLONE_SETTLS. */
long mdk_process_clone_call(long number, uintptr_t a, uintptr_t b, uintptr_t c, uintptr_t d,
                            int (*fn)(void *), void *arg);
__asm__(
  ".text\n"
  ".globl mdk_process_clone_call\n"
  ".hidden mdk_process_clone_call\n"
  ".type mdk_process_clone_call,@function\n"
  "mdk_process_clone_call:\n"
  "  movq %rdi, %rax\n"
  "  movq %rsi, %rdi\n"
  "  movq %rdx, %rsi\n"
  "  movq %rcx, %rdx\n"
  "  movq %r8, %r10\n"
  "  movq 8(%rsp), %r8\n"
  "  syscall\n"
  "  testq %rax, %rax\n"
  "  jnz 1f\n"
  "  xorl %ebp, %ebp\n"
  "  movq %r8, %rdi\n"
  "  callq *%r9\n"
  "  movl %eax, %edi\n"
  "  movl $60, %eax\n"
  "  syscall\n"
  "  hlt\n"
  "1:\n"
  "  ret\n"
  ".size mdk_process_clone_call, .-mdk_process_clone_call\n");
enum { CHILD_STACK_BYTES = 65536 };

/* Creates the child in this process's address space, on a stack of its own,
   and returns once it has called execve or exited (CLONE_VM | CLONE_VFORK).
   A child with a copy of the address space costs the copy of the page tables
   at clone3 and their release at execve, which grows with the parent's heap.
   The calling thread does not run again until then. A waiting start's caller
   waits for the outcome of the launch anyway. A submitted launch is made on
   the submission worker while its owner runs on, and the owner can end a
   child whose execve is slow through `stop_unpublished`.
   -2 when no stack could be mapped: the caller then makes the copying child. */
static long borrowed_child(struct clone_args *args, ChildSetup *setup, const char **made_by) {
  void *stack = mmap(NULL, CHILD_STACK_BYTES, PROT_READ | PROT_WRITE,
                     MAP_PRIVATE | MAP_ANONYMOUS | MAP_STACK, -1, 0);
  if (stack == MAP_FAILED) return -2;
  struct clone_args borrowed = *args;
  borrowed.flags |= CLONE_VM | CLONE_VFORK;
  borrowed.stack = (uintptr_t)stack; borrowed.stack_size = CHILD_STACK_BYTES;
  long pid = mdk_process_clone_call(SYS_clone3, (uintptr_t)&borrowed, sizeof(borrowed), 0, 0,
                                    child_main, setup);
  if (pid == -ENOSYS) {
    /* clone takes the end of the stack. The child's id goes through
       CLONE_CHILD_SETTID: the child writes it in the kernel, before its first
       instruction, into the memory it shares with this process. */
    *made_by = "clone";
    pid = mdk_process_clone_call(SYS_clone, CLONE_FLAGS | CLONE_VM | CLONE_VFORK | CLONE_CHILD_SETTID,
                                 (uintptr_t)stack + CHILD_STACK_BYTES, args->pidfd, args->parent_tid,
                                 child_main, setup);
  }
  int saved = pid < 0 ? (int)-pid : 0;
  /* The child is past execve or gone, or was never made. */
  munmap(stack, CHILD_STACK_BYTES);
  if (pid < 0) { errno = saved; return -1; }
  return pid;
}
#endif

/* Whether this program was started with its standard stream `i`.  A closed one
   has a stand-in that closes at exec (runtime/medaka_rt.c); 0 sets EBADF. */
static int own_stream_open(int i) {
  int flags = fcntl(i, F_GETFD);
  if (flags >= 0 && !(flags & FD_CLOEXEC)) return 1;
  errno = EBADF;
  return 0;
}

static void *construct_native(void *arg) {
  NativeLaunch *p = arg;
  const MdkSpawnSpec *s = &p->spec;
  MdkProcessError *error = &p->failure;
  if (p->stop && atomic_load_explicit(p->stop, memory_order_acquire)) {
    p->cancelled = 1; return NULL;
  }
#ifdef MDK_PROCESS_TESTING
  if (p->stop) submission_hold(1);
#endif
  struct sigaction action;
  if (sigaction(SIGCHLD, NULL, &action)) {
    *error = (MdkProcessError){7, errno, "SIGCHLD wait ownership unavailable"}; return NULL;
  }
  if (action.sa_handler != SIG_DFL || (action.sa_flags & SA_NOCLDWAIT)) {
    *error = (MdkProcessError){7, 0, "SIGCHLD wait ownership unavailable"}; return NULL;
  }
  if (capability()) { *error = (MdkProcessError){10, errno, "required process facility unavailable"}; return NULL; }
  int child[3] = {-1, -1, -1}, ep[2] = {-1, -1}, cwd = -1, cwd_error = 0;
  for (int i = 0; i < 3; ++i) {
    if (s->mode[i] == 3) {
      /* Standard error joins standard output, as `2>&1` does: the child's
         two streams are one, written in the order the child writes. */
      if ((child[i] = fcntl(child[1], F_DUPFD_CLOEXEC, 3)) < 0) goto fail;
      continue;
    }
    if (s->mode[i] == 2) {
      /* The child gets a copy of this program's own stream; one this program
         does not have open is replaced by the null device. */
      child[i] = own_stream_open(i) ? fcntl(i, F_DUPFD_CLOEXEC, 3) : -1;
      if (child[i] >= 0) continue;
      if (errno != EBADF) goto fail;
    }
    if (s->mode[i] != 0) {
      int fd = open("/dev/null", (i ? O_WRONLY : O_RDONLY) | O_CLOEXEC);
      if (fd < 0 || (child[i] = move_fd(fd)) < 0) goto fail;
    } else {
      int pair[2]; if (make_pipe(pair)) goto fail;
      child[i] = pair[i == 0 ? 0 : 1]; p->streams[i] = pair[i == 0 ? 1 : 0];
      if (nonblock(p->streams[i])) goto fail;
    }
  }
  if (make_pipe(ep) || nonblock(ep[0])) goto fail;
  /* A directory that cannot be opened is the child's failure to enter it,
     reported by the child as every step of its own is. */
  /* `.` is this process's own directory, opened as the directory it is: its
     path, which may not be text and may name another directory by now, is
     not read. */
  cwd = strcmp(s->cwd, ".") ? mdk_open_plain_dir(s->cwd)
                            : open(".", O_PATH | O_DIRECTORY | O_CLOEXEC);
  if (cwd < 0) cwd_error = errno;
  else if ((cwd = move_fd(cwd)) < 0) goto fail;
  struct clone_args args = {0};
  args.flags = CLONE_PIDFD | CLONE_PARENT_SETTID; args.exit_signal = SIGCHLD;
  args.pidfd = (uintptr_t)&p->pidfd; args.parent_tid = (uintptr_t)&p->child_tid;
  if (p->stop && atomic_load_explicit(p->stop, memory_order_acquire)) {
    p->cancelled = 1; goto cleanup;
  }
  sigset_t blocked, old_mask;
  sigfillset(&blocked);
  int mask_error = pthread_sigmask(SIG_BLOCK, &blocked, &old_mask);
  if (mask_error) { *error = (MdkProcessError){10, mask_error, "signal mask"}; goto cleanup; }
#ifdef MDK_PROCESS_TESTING
  if (p->stop) submission_hold(2);
#endif
  ChildSetup setup = {.spec = s, .child = {child[0], child[1], child[2]}, .error_fd = ep[1],
                      .cwd = cwd, .cwd_error = cwd_error, .mask = old_mask};
  int copied = 0;
#ifdef MDK_PROCESS_TESTING
  /* A test that holds the child before its execve needs this thread running,
     unless it asks for the borrowed child of a submitted launch, which only
     the submission worker waits on. */
  setup.gate = p->child_gate; setup.ready = p->child_ready;
  if (p->child_gate >= 0 &&
      !(p->stop && atomic_load_explicit(&test_borrowed_hold, memory_order_acquire))) copied = 1;
#endif
  long pid = -2;
  const char *made_by = "clone3";
#if defined(__x86_64__)
  if (!copied) pid = borrowed_child(&args, &setup, &made_by);
#endif
  if (pid == -2) {
    (void)copied;
    pid = syscall(SYS_clone3, &args, sizeof(args));
    if (pid < 0 && errno == ENOSYS) {
      made_by = "clone";
      pid = syscall(SYS_clone, CLONE_FLAGS, 0, &p->pidfd, 0, 0);
    }
    if (!pid) child_main(&setup);
  }
  int saved = errno;
  /* A copying child of clone has no memory here to write its id in. Until this
     store an abort finds no id, and asks again. */
  if (pid > 0) __atomic_store_n(&p->child_tid, (pid_t)pid, __ATOMIC_RELEASE);
  /* The kernel may have written a number for a descriptor it then took back. */
  if (pid < 0) __atomic_store_n(&p->pidfd, -1, __ATOMIC_RELEASE);
  pthread_sigmask(SIG_SETMASK, &old_mask, NULL);
  errno = saved;
  if (pid < 0) { int e = errno; *error = (MdkProcessError){e == ENOSYS || e == EPERM ? 10 : 2, e, made_by}; goto cleanup; }
#ifdef MDK_PROCESS_TESTING
  if (p->stop) submission_hold(3);
#endif
  for (int i = 0; i < 3; ++i) close(child[i]);
  if (cwd >= 0) close(cwd);
  close(ep[1]); p->error_fd = ep[0]; p->created = 1;
  p->pgid = s->group ? (pid_t)pid : 0;
#ifdef MDK_PROCESS_TESTING
  p->test_pid = (pid_t)pid;
#endif
  return NULL;
fail:
  *error = (MdkProcessError){1, errno, "pipe or descriptor setup"};
cleanup:
  for (int i = 0; i < 3; ++i) if (child[i] >= 0) close(child[i]);
  if (cwd >= 0) close(cwd);
  if (ep[0] >= 0) close(ep[0]); if (ep[1] >= 0) close(ep[1]);
  for (int i = 0; i < 3; ++i) close_once(&p->streams[i]);
  return NULL;
}

static MdkProcess *new_owner(void) {
  MdkProcess *p = mdk_alloc_private(sizeof(*p));
  memset(p, 0, sizeof(*p));
  p->mark = &owner_mark;
  p->pidfd = p->error_fd = -1;
  for (int i = 0; i < 3; ++i) p->streams[i] = -1;
  return p;
}
static void adopt_native(MdkProcess *p, NativeLaunch *n) {
  p->pidfd = n->pidfd; n->pidfd = -1;
  p->error_fd = n->error_fd; n->error_fd = -1;
  for (int i = 0; i < 3; ++i) { p->streams[i] = n->streams[i]; n->streams[i] = -1; }
  p->pgid = n->pgid;
  p->pid = n->child_tid;
  const char *image = n->spec.image ? n->spec.image : n->spec.program;
  p->image = GC_malloc_atomic(strlen(image) + 1);
  strcpy(p->image, image);
  mdk_gc_wb_private(p);
  p->state = LAUNCHING;
#ifdef MDK_PROCESS_TESTING
  p->test_pid = n->test_pid;
#endif
}
static MdkProcess *process_begin(const MdkSpawnSpec *s, MdkProcessError *error) {
  MdkProcess *p = new_owner();
  NativeLaunch native;
  native_init(&native); native.spec = *s;
#ifdef MDK_PROCESS_TESTING
  native.child_gate = test_gate; native.child_ready = test_ready;
#endif
  GC_do_blocking(construct_native, &native);
  if (!native.created) { *error = native.failure; return NULL; }
  adopt_native(p, &native); root(p); return p;
}
/* NULL when the string holds no NUL, and is absolute when `absolute` names
   the refusal of one that is not; otherwise why it is refused. */
static const char *checked_string(long long word, const char *absolute) {
  const long long *cell = (const long long *)word;
  size_t length = (size_t)cell[MDK_STRING_BYTE_LENGTH_SLOT];
  const char *bytes = (const char *)cell + MDK_STRING_BYTES_OFFSET;
  if (memchr(bytes, 0, length)) return refused_nul;
  if (absolute && (!length || bytes[0] != '/')) return absolute;
  return NULL;
}
/* As checked_string, for a working directory: an absolute path, or `.`, which
   is the caller's own directory. */
static const char *checked_cwd(long long word) {
  const long long *cell = (const long long *)word;
  size_t length = (size_t)cell[MDK_STRING_BYTE_LENGTH_SLOT];
  const char *bytes = (const char *)cell + MDK_STRING_BYTES_OFFSET;
  if (length == 1 && bytes[0] == '.') return NULL;
  return checked_string(word, refused_cwd);
}
/* NULL when the options are within bounds, with *size filled; otherwise why
   they are refused. */
static const char *bounded_inputs(long long program, long long argv, long long cwd, long long env,
                                  long long in, long long out, long long err, InputSize *size) {
  if (!stream_choice_ok(in, 0) || !stream_choice_ok(out, 1) || !stream_choice_ok(err, 2)) return refused_stream;
  const char *why;
  if ((why = measure_inputs(program, argv, cwd, env, size))) return why;
  if ((why = checked_string(program, refused_program))) return why;
  if ((why = checked_cwd(cwd))) return why;
  for (; !(argv & 1); argv = ((const long long *)argv)[2])
    if ((why = checked_string(((const long long *)argv)[1], NULL))) return why;
  for (; !(env & 1); env = ((const long long *)env)[2]) {
    const long long *pair = (const long long *)((const long long *)env)[1];
    if ((why = checked_string(pair[1], NULL)) || (why = checked_string(pair[2], NULL))) return why;
  }
  return NULL;
}
/* Frees a slot's copies of its options. */
static void free_copies(Submission *q) {
  free(q->arena); free(q->argv); free(q->env);
  q->arena = NULL; q->argv = q->env = NULL;
}
static char *snapshot_string(char **cursor, long long word) {
  const long long *cell = (const long long *)word;
  size_t length = (size_t)cell[MDK_STRING_BYTE_LENGTH_SLOT];
  char *out = *cursor;
  memcpy(out, (const char *)cell + MDK_STRING_BYTES_OFFSET, length);
  out[length] = 0; *cursor += length + 1; return out;
}
/* NULL when the submission's strings are copied, otherwise why they are not.
   Called by the submitting thread before the slot is queued: the launch thread
   is handed these copies and reads no cell of the program's, which may be gone
   (a region left, runtime/medaka_rt.c) by the time it runs.  An environment
   entry is left as its name and its value, each terminated, for
   join_environment. */
static const char *snapshot_submission(Submission *q, long long program, long long argv,
                                       long long cwd, long long env) {
  NativeLaunch *n = &q->launch;
  free_copies(q);
  q->arena = malloc(q->bytes);
  q->argv = calloc(q->argc + 2, sizeof(char *)); q->env = calloc(q->envc + 1, sizeof(char *));
  if (!q->arena || !q->argv || !q->env) { free_copies(q); return refused_memory; }
  char *cursor = q->arena;
  n->spec.program = snapshot_string(&cursor, program);
  n->spec.cwd = snapshot_string(&cursor, cwd);
  n->spec.argv = q->argv; n->spec.env = q->env;
  q->argv[0] = n->spec.program;
  long long list = argv; unsigned count = 1;
  while (!(list & 1)) {
    const long long *cell = (const long long *)list;
    q->argv[count++] = snapshot_string(&cursor, cell[1]); list = cell[2];
  }
  q->argv[count] = NULL;
  list = env; count = 0;
  while (!(list & 1)) {
    const long long *cell = (const long long *)list, *pair = (const long long *)cell[1];
    q->env[count++] = snapshot_string(&cursor, pair[1]);
    snapshot_string(&cursor, pair[2]);
    list = cell[2];
  }
  q->env[count] = NULL; return NULL;
}
/* NULL when each entry of the copied environment is joined into `name=value`,
   otherwise why the environment is refused.  Called by the launch thread: the
   search for a name given twice is quadratic in the entries, and a submission
   does not wait for it. */
static const char *join_environment(Submission *q) {
  for (unsigned count = 0; q->env[count]; ++count) {
    char *key = q->env[count];
    size_t length = strlen(key);
    if (!length || strchr(key, '=')) return refused_name;
    for (unsigned j = 0; j < count; ++j)
      if (!strncmp(q->env[j], key, length) && q->env[j][length] == '=') return refused_twice;
    /* Reuse the key terminator for '='; the validated two-string budget is exact. */
    key[length] = '=';
  }
  return NULL;
}
static void *wait_submission(void *unused) {
  (void)unused;
  while (sem_wait(&submission_jobs) && errno == EINTR) {}
  return NULL;
}
static void *submission_worker(void *number) {
  unsigned mine = (unsigned)(uintptr_t)number;
  unsigned next = 0;
  for (;;) {
    GC_do_blocking(wait_submission, NULL);
    if (atomic_load_explicit(&submission_serving, memory_order_acquire) != mine) {
      /* The job that woke this thread is its successor's. */
      sem_post(&submission_jobs);
      return NULL;
    }
    for (unsigned offset = 0; offset < 8; ++offset) {
      unsigned i = (next + offset) % 8;
      Submission *q = &submissions[i]; int expected = SUBMISSION_QUEUED;
      if (!atomic_compare_exchange_strong_explicit(&q->phase, &expected, SUBMISSION_WORKING,
                                                    memory_order_acquire, memory_order_relaxed)) continue;
#ifdef MDK_PROCESS_TESTING
      q->launch.child_gate = atomic_load_explicit(&test_child_gate, memory_order_acquire);
      q->launch.child_ready = atomic_load_explicit(&test_child_ready, memory_order_acquire);
#endif
      const char *refused = q->refused ? q->refused : join_environment(q);
      if (refused) q->launch.failure = (MdkProcessError){0, 0, refused};
      else GC_do_blocking(construct_native, &q->launch);
      atomic_store_explicit(&q->phase, SUBMISSION_DONE, memory_order_release);
      next = (i + 1) % 8;
      break;
    }
  }
  return NULL;
}
static void release_submission(MdkProcess *p) {
  if (!p->submission_slot) return;
  unsigned i = p->submission_slot - 1; Submission *q = &submissions[i];
  if (q->generation != p->submission_generation || submission_owners[i] != p ||
      atomic_load_explicit(&q->phase, memory_order_acquire) != SUBMISSION_DONE) abort();
  submission_owners[i] = NULL;
  free_copies(q);
  free(q->image); q->image = NULL;
  p->submission_slot = 0;
  atomic_store_explicit(&q->phase, SUBMISSION_FREE, memory_order_release);
}
static int adopt_submission(MdkProcess *p) {
  if (p->state != SUBMITTED) return 1;
  unsigned i = p->submission_slot - 1; Submission *q = &submissions[i];
  if (q->generation != p->submission_generation || submission_owners[i] != p) abort();
  if (atomic_load_explicit(&q->phase, memory_order_acquire) != SUBMISSION_DONE) return 0;
  NativeLaunch *n = &q->launch;
  if (!n->created) {
    p->failure = n->cancelled ? (MdkProcessError){12, 0, "launch cancelled"} : n->failure;
    p->launch_step = n->cancelled ? MDK_LAUNCH_ABORTED : MDK_LAUNCH_FAILED;
    p->state = REAPED;
    release_submission(p); unroot(p); return 1;
  }
  adopt_native(p, n);
  if (p->stop_requested) { p->state = ABORTING; close_once(&p->error_fd); close_streams(p); }
  return 1;
}
static int kill_group(MdkProcess *p, int sig) {
  int result;
#ifdef MDK_PROCESS_TESTING
  ++test_group_signals;
  if (test_group_error) { errno = test_group_error; result = -1; }
  else
#endif
  result = kill(-p->pgid, sig);
  return result && errno != ESRCH ? errno : 0;
}
static int kill_leader(MdkProcess *p, int sig) {
  int result;
#ifdef MDK_PROCESS_TESTING
  ++test_signals;
  if (test_signal_error) { errno = test_signal_error; result = -1; }
  else
#endif
  result = (int)syscall(SYS_pidfd_send_signal, p->pidfd, sig, NULL, 0);
  return result && errno != ESRCH ? errno : 0;
}
/* A grouped signal first confirms, without reaping, that this owner still holds the leader:
   only then does the leader's pid, alive or a zombie, pin the pgid against reuse. A foreign
   reaper on another thread between this peek and the kill is outside the trusted-supervisor
   model. */
static int peek_leader(MdkProcess *p) {
  siginfo_t info = {0};
  int result;
#ifdef MDK_PROCESS_TESTING
  ++test_waits;
  if (test_wait_error) { errno = test_wait_error; result = -1; }
  else
#endif
  result = waitid(P_PIDFD, p->pidfd, &info, WEXITED | WNOHANG | WNOWAIT);
  if (!result) return 0;
  int e = errno;
  if (e == ECHILD) { close_once(&p->pidfd); p->state = LOST; }
  return e;
}
static int observe(MdkProcess *p, MdkProcessError *error) {
  siginfo_t info = {0};
  int result;
  /* A group leader is observed without reaping first: its zombie keeps the pgid from
     being reused while the group is killed, so no reap is ever followed by a group signal. */
  int peek = p->pgid ? WNOWAIT : 0;
#ifdef MDK_PROCESS_TESTING
  ++test_waits;
  if (test_wait_error) { errno = test_wait_error; result = -1; }
  else
#endif
  result = waitid(P_PIDFD, p->pidfd, &info, WEXITED | WNOHANG | peek);
  if (result) {
    if (errno == EINTR) return 0;
    *error = (MdkProcessError){5, errno, "waitid"};
    if (errno == ECHILD) { close_once(&p->pidfd); p->state = LOST; return -1; }
    return -2;
  }
  if (!info.si_pid) return 0;
  if (peek) {
    /* A group kill this supervisor may not deliver (EPERM) must not leave the leader
       unreapable; the members it could not signal are uncovered, like an escape. */
    if (kill_group(p, SIGKILL)) kill_leader(p, SIGKILL);
    siginfo_t reaped = {0};
    while ((result = waitid(P_PIDFD, p->pidfd, &reaped, WEXITED | WNOHANG)) && errno == EINTR) {}
    if (result || !reaped.si_pid) { *error = (MdkProcessError){5, result ? errno : EIO, "waitid"}; return -2; }
  }
  p->status_kind = info.si_code == CLD_EXITED ? 0 : 1;
  p->status_value = info.si_status; p->status_core = info.si_code == CLD_DUMPED;
  close_once(&p->pidfd); p->state = REAPED; return 1;
}
static MdkLaunchStep process_check_start(MdkProcess *p, MdkProcessError *error) {
  if (!adopt_submission(p)) return MDK_LAUNCH_PENDING;
  if (p->launch_step == MDK_LAUNCH_OWNED) {
    if (p->state != DISPOSED) return MDK_LAUNCH_OWNED;
    *error = (MdkProcessError){8, 0, "process closed"}; return MDK_LAUNCH_ERROR;
  }
  if (p->launch_step != MDK_LAUNCH_PENDING) {
    *error = p->failure; return p->launch_step;
  }
  if (p->state == LAUNCHING) {
    ssize_t n = read(p->error_fd, p->record + p->record_len, sizeof(p->record) - p->record_len);
    if (n < 0 && (errno == EAGAIN || errno == EINTR)) return MDK_LAUNCH_PENDING;
    if (n > 0) p->record_len += (size_t)n;
    if (p->record_len == sizeof(p->record)) {
      int pair[2]; memcpy(pair, p->record, sizeof(pair));
      p->failure = pair[0] == 14
        ? (MdkProcessError){4, pair[1], "interpreter missing"}
        : (MdkProcessError){pair[0] == 1 || pair[0] == 3 || pair[0] == 4 || pair[0] == 10 ? pair[0] : 11, pair[1], "child setup"};
      if (pair[0] == 4 && pair[1] == EACCES) {
        enum { size = PATH_MAX + 512 };
        static const char head[] = "permission denied: ";
        char *why = GC_malloc_atomic(size);
        memcpy(why, head, sizeof head);
        if (mdk_start_refused(p->image, NULL, why + sizeof head - 1, size - (sizeof head - 1))) {
          p->failure.message = why;
          mdk_gc_wb_private(p);
        }
      }
      close_once(&p->error_fd); close_streams(p); p->state = FAILING;
    } else if (!n) {
      close_once(&p->error_fd);
      if (!p->record_len) { p->state = RUNNING; p->launch_step = MDK_LAUNCH_OWNED; release_submission(p); return MDK_LAUNCH_OWNED; }
      p->failure = (MdkProcessError){11, 0, "partial launch record"}; close_streams(p); p->state = FAILING;
    } else if (n < 0) {
      p->failure = (MdkProcessError){11, errno, "launch handshake"}; close_once(&p->error_fd); close_streams(p); p->state = FAILING;
    } else return MDK_LAUNCH_PENDING;
  }
  if (p->state == FAILING || p->state == ABORTING) {
    State before = p->state;
    int signal_error = 0;
    if (!p->signalled) {
      int result;
#ifdef MDK_PROCESS_TESTING
      ++test_signals;
      if (test_signal_error) { errno = test_signal_error; result = -1; }
      else
#endif
      result = (int)syscall(SYS_pidfd_send_signal, p->pidfd, SIGKILL, NULL, 0);
      if (result && errno != ESRCH) signal_error = errno;
      else p->signalled = 1;
    }
    int r = observe(p, error);
    if (!r) {
      if (!signal_error) return MDK_LAUNCH_PENDING;
      *error = (MdkProcessError){5, signal_error, "pidfd_send_signal"}; return MDK_LAUNCH_ERROR;
    }
    if (r == -2) return MDK_LAUNCH_ERROR;
    close_once(&p->error_fd); close_streams(p); release_submission(p); unroot(p);
    if (r == -1) { p->failure = *error; p->launch_step = MDK_LAUNCH_LOST_WAIT; }
    else if (before == ABORTING) {
      p->failure = (MdkProcessError){12, 0, "launch cancelled"}; p->launch_step = MDK_LAUNCH_ABORTED;
    } else p->launch_step = MDK_LAUNCH_FAILED;
    *error = p->failure; return p->launch_step;
  }
  *error = (MdkProcessError){0, 0, "invalid launch state"};
  return MDK_LAUNCH_ERROR;
}
/* Kills the child of a launch that its worker has not published. The worker
   does not run while a borrowed child is on its way to execve, so the owner
   reads what the kernel wrote into the launch. The kernel writes the
   descriptor's number before it knows the child will exist, and a clone3 or
   clone that then fails leaves a number that names nothing, or whatever this
   process opens next. It writes the child's id last, once the child and its
   descriptor exist and before the child's first instruction. So the id is
   the evidence, and the descriptor is read only after it. With no id there
   is no child to signal: the worker sees `stop` before it makes one, or a
   later call finds the id. A child already past execve is one the abort
   kills next anyway. */
static void stop_unpublished(Submission *q) {
  if (__atomic_load_n(&q->launch.child_tid, __ATOMIC_ACQUIRE) <= 0) return;
  syscall(SYS_pidfd_send_signal, __atomic_load_n(&q->launch.pidfd, __ATOMIC_ACQUIRE), SIGKILL, NULL, 0);
}
static MdkLaunchStep process_abort_start(MdkProcess *p, MdkProcessError *error) {
  if (p->state == SUBMITTED) {
    Submission *q = &submissions[p->submission_slot - 1];
    p->stop_requested = 1;
    atomic_store_explicit(&q->stop, 1, memory_order_release);
    if (!adopt_submission(p)) { stop_unpublished(q); return MDK_LAUNCH_PENDING; }
  }
  if (p->launch_step == MDK_LAUNCH_OWNED) { *error = (MdkProcessError){0, 0, "launch ownership already transferred"}; return MDK_LAUNCH_ERROR; }
  if (p->state == LAUNCHING || p->state == FAILING) { p->state = ABORTING; close_once(&p->error_fd); close_streams(p); }
  return process_check_start(p, error);
}
static MdkLaunchStep drive_start(MdkProcess *p, MdkProcessError *error) {
  MdkLaunchStep step;
  while ((step = process_check_start(p, error)) == MDK_LAUNCH_PENDING) {
    if (p->state == SUBMITTED) {
      pthread_mutex_unlock(&process_lock);
      struct timespec pause = {0, 1000000}; nanosleep(&pause, NULL);
      pthread_mutex_lock(&process_lock); continue;
    }
    int operation = p->state == LAUNCHING ? 11 : 5;
    int fd = p->state == LAUNCHING ? p->error_fd : p->pidfd;
    int held = fcntl(fd, F_DUPFD_CLOEXEC, 3);
    if (held < 0) { *error = (MdkProcessError){operation, errno, "launch readiness duplicate"}; return MDK_LAUNCH_ERROR; }
    struct pollfd ready = {held, POLLIN, 0};
    int injected = 0;
#ifdef MDK_PROCESS_TESTING
    ++test_polls; injected = test_poll_error;
#endif
    /* An alias may release the original fd while this caller waits without the mutex. */
    pthread_mutex_unlock(&process_lock);
    int result = injected ? -1 : poll(&ready, 1, -1);
    int saved = injected ? injected : errno;
    close(held);
    pthread_mutex_lock(&process_lock);
    if (p->launch_step != MDK_LAUNCH_PENDING) continue;
    if (result < 0 && saved == EINTR) continue;
    if (result < 0 || (ready.revents & (POLLERR | POLLNVAL))) {
      *error = (MdkProcessError){operation, result < 0 ? saved : EIO, "launch readiness wait"};
      return MDK_LAUNCH_ERROR;
    }
  }
  return step;
}
#ifdef MDK_PROCESS_TESTING
int mdk_process_test_roots(void) {
  int n = 0;
  pthread_mutex_lock(&process_lock);
  for (MdkProcess *p = process_roots; p; p = p->next) ++n;
  pthread_mutex_unlock(&process_lock);
  return n;
}
int mdk_process_test_fd(long long word, int stream) {
  return ((MdkProcess *)word)->streams[stream];
}
int mdk_process_test_flags(long long word, int stream) {
  MdkProcess *p = (MdkProcess *)word;
  return fcntl(p->streams[stream], F_GETFL);
}
int mdk_process_test_pidfd(long long word) { return ((MdkProcess *)word)->pidfd; }
int mdk_process_test_pid(long long word) { return ((MdkProcess *)word)->test_pid; }
void mdk_process_test_faults(int signal_error, int wait_error, int poll_error) {
  pthread_mutex_lock(&process_lock);
  test_signal_error = signal_error; test_wait_error = wait_error; test_poll_error = poll_error;
  pthread_mutex_unlock(&process_lock);
}
void mdk_process_test_group_fault(int group_error) {
  pthread_mutex_lock(&process_lock);
  test_group_error = group_error;
  pthread_mutex_unlock(&process_lock);
}
int mdk_process_test_calls(int operation) {
  pthread_mutex_lock(&process_lock);
  int n = operation == 0 ? test_signals : operation == 1 ? test_waits :
          operation == 2 ? test_polls : test_group_signals;
  pthread_mutex_unlock(&process_lock);
  return n;
}
long long mdk_process_test_begin(int gate, int ready) {
  char *argv[] = {"/bin/true", NULL};
  char *env[] = {NULL};
  MdkSpawnSpec spec = {"/bin/true", "/tmp", argv, env, {1, 1, 1}, 0, NULL};
  MdkProcessError error = {0};
  test_gate = gate; test_ready = ready;
  pthread_mutex_lock(&process_lock);
  MdkProcess *p = process_begin(&spec, &error);
  pthread_mutex_unlock(&process_lock);
  test_gate = test_ready = -1;
  return (long long)p;
}
/* A launch of `/bin/sleep 30` in `cwd`, its child held at the gate as
   mdk_process_test_begin holds one: the parent has opened `cwd` by then, and
   the child has not entered it. */
long long mdk_process_test_begin_in(int gate, int ready, const char *cwd) {
  char *argv[] = {"/bin/sleep", "30", NULL};
  char *env[] = {NULL};
  MdkSpawnSpec spec = {"/bin/sleep", (char *)cwd, argv, env, {1, 1, 1}, 0, NULL};
  MdkProcessError error = {0};
  test_gate = gate; test_ready = ready;
  pthread_mutex_lock(&process_lock);
  MdkProcess *p = process_begin(&spec, &error);
  pthread_mutex_unlock(&process_lock);
  test_gate = test_ready = -1;
  return (long long)p;
}
int mdk_process_test_abort(long long word) {
  MdkProcessError error = {0};
  pthread_mutex_lock(&process_lock);
  MdkLaunchStep step = process_abort_start((MdkProcess *)word, &error);
  pthread_mutex_unlock(&process_lock);
  return (int)step;
}
#endif
#endif

/* The typechecker lets only a producer below make a Process or a LaunchTicket.
   The bytecode VM does not take that on trust: before a guest's word reaches
   an entry below as one, it asks whether the word is the start of a collector
   block large enough to be an owner and carrying the mark. A disposed owner
   still is one; each entry answers for its state. */
int mdk_process_owner(long long word) {
  if (!word || (word & 7)) return 0;
  void *block = (void *)word;
  return GC_base(block) == block && GC_size(block) >= sizeof(MdkProcess) &&
         ((const MdkProcess *)block)->mark == &owner_mark;
}

#ifdef __linux__
static int start_submission_worker(void) {
  pthread_attr_t attr;
  int error = pthread_attr_init(&attr);
  if (error) return error;
  error = pthread_attr_setstacksize(&attr, 512 * 1024);
  if (!error) error = pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
  pthread_t worker;
  uintptr_t number = atomic_load_explicit(&submission_serving, memory_order_acquire);
  if (!error) error = GC_pthread_create(&worker, &attr, submission_worker, (void *)number);
  pthread_attr_destroy(&attr);
  return error;
}
#endif
void mdk_process_submission_init(void) {
#ifdef __linux__
#ifdef MDK_PROCESS_TESTING
  if (getenv("MEDAKA_TEST_SUBMISSION_INIT_FAIL")) { submission_init_error = EAGAIN; return; }
#endif
  if (sem_init(&submission_jobs, 0, 0)) { submission_init_error = errno; return; }
  int error = start_submission_worker();
  if (error) { submission_init_error = error; sem_destroy(&submission_jobs); return; }
  submission_available = 1;
#endif
}
/* A kernel profile (Landlock) holds the thread that takes it and the threads
   and processes that thread makes afterwards, so the launch thread made at
   start-up is outside a profile the run takes later. The runtime retires it
   before it takes one and makes its successor from the held thread, which puts
   every launch in the program's own domain: the program can then signal what
   it launched. */
void mdk_process_launch_thread_retire(void) {
#ifdef __linux__
  if (!submission_available) return;
  atomic_fetch_add_explicit(&submission_serving, 1, memory_order_acq_rel);
  sem_post(&submission_jobs);
#endif
}
/* 0, or the error that left the run with no launch thread. */
int mdk_process_launch_thread_make(void) {
#ifdef __linux__
  if (!submission_available) return 0;
  int error = start_submission_worker();
  if (error) { submission_available = 0; submission_init_error = error; }
  return error;
#else
  return 0;
#endif
}
long long mdk_process_submit_granted(long long program, long long argv, long long cwd, long long env,
                                    long long in, long long out, long long err, long long group,
                                    long long grant) {
  mdk_performed_extern("processSubmitRaw", 1, program);
  mdk_session_withheld("start a subprocess", MDK_SESSION_BUILD_INSTEAD);
  mdk_stdout_sync();
#ifndef __linux__
  (void)program; (void)argv; (void)cwd; (void)env; (void)in; (void)out; (void)err; (void)group; (void)grant;
  return error_result(10, 0, "native process submission unsupported");
#else
  if (!submission_available) return error_result(10, submission_init_error, "native process submission unavailable");
  InputSize size;
  const char *refused = group != 1 && group != 3 ? refused_group
                      : bounded_inputs(program, argv, cwd, env, in, out, err, &size);
  if (refused) return error_result(0, 0, refused);
  /* Judged here and not on the worker, which has none of the caller's bounds. */
  char *image;
  int operation;
  long long message;
  int absent;
  if (!program_admitted(program, grant, &image, &absent, &operation, &message))
    return mdk_err(error_tuple_of(operation, 0, message));
  MdkProcess *p = new_owner();
  if (pthread_mutex_trylock(&process_lock)) { free(image); return error_result(MDK_PROCESS_BUSY, 0, "process busy"); }
  unsigned i;
  for (i = 0; i < 8; ++i)
    if (atomic_load_explicit(&submissions[i].phase, memory_order_acquire) == SUBMISSION_FREE &&
        submissions[i].generation != UINT64_MAX) break;
  if (i == 8) { pthread_mutex_unlock(&process_lock); free(image); return error_result(MDK_PROCESS_QUEUE_FULL, 0, "submission queue full"); }
  Submission *q = &submissions[i];
  ++q->generation; native_init(&q->launch);
  q->bytes = size.bytes; q->argc = size.argc; q->envc = size.envc;
  atomic_store_explicit(&q->stop, 0, memory_order_relaxed);
  q->launch.stop = &q->stop;
  q->image = q->launch.spec.image = image;
  q->launch.spec.mode[0] = (int)(in >> 1);
  q->launch.spec.mode[1] = (int)(out >> 1);
  q->launch.spec.mode[2] = (int)(err >> 1);
  q->launch.spec.group = (int)(group >> 1);
  q->refused = snapshot_submission(q, program, argv, cwd, env);
  submission_owners[i] = p;
  p->state = SUBMITTED; p->submission_slot = i + 1; p->submission_generation = q->generation;
  root(p);
  atomic_store_explicit(&q->phase, SUBMISSION_QUEUED, memory_order_release);
  pthread_mutex_unlock(&process_lock);
  sem_post(&submission_jobs);
  return mdk_ok((long long)p);
#endif
}
long long mdk_process_submit_group(long long program, long long argv, long long cwd, long long env,
                                  long long in, long long out, long long err, long long group) {
  return mdk_process_submit_granted(program, argv, cwd, env, in, out, err, group, mdk_nil());
}
long long mdk_process_submit(long long program, long long argv, long long cwd, long long env,
                            long long in, long long out, long long err) {
  return mdk_process_submit_group(program, argv, cwd, env, in, out, err, 1);
}

long long mdk_process_start_granted(long long program, long long argv, long long cwd, long long env,
                                   long long in, long long out, long long err, long long group,
                                   long long grant) {
  mdk_performed_extern("processStartRaw", 1, program);
  mdk_session_withheld("start a subprocess", MDK_SESSION_BUILD_INSTEAD);
  mdk_stdout_sync();
  MdkSpawnSpec spec = {0};
  /* The group word: 1 for a group of the child's own, and 2 for a program
     name that is looked up in PATH. */
  int choice = (int)(group >> 1);
  const char *refused = !(group & 1) || group < 1 || group > 7 ? refused_group
                      : fill_spec(&spec, program, argv, cwd, env, in, out, err, choice & 2);
  if (refused) { free_spec(&spec); return start_error((MdkProcessError){0, 0, refused}, NULL); }
  spec.group = choice & 1;
#ifndef __linux__
  (void)grant;
  free_spec(&spec); return start_error((MdkProcessError){10, 0, "native process unsupported"}, NULL);
#else
  MdkProcessError error = {0};
  int operation;
  long long message;
  int absent;
  if (!program_admitted(program, grant, &spec.image, &absent, &operation, &message)) {
    free_spec(&spec); return start_error_of(operation, 0, message, NULL);
  }
  /* A name is turned into a file here, once, so the child never searches: it
     would search from its own directory. Under a bound the file is the one
     that was judged, and a name the judge found no program for is not looked
     up again, since a file that has appeared since was never judged. */
  if (spec.named && !spec.image) {
    char file[PATH_MAX];
    int found = !absent && mdk_program_file(spec.program, file);
    int why = absent ? absent : errno;
    if (found && !(spec.image = strdup(file))) { found = 0; why = ENOMEM; }
    if (!found) { free_spec(&spec); return start_error((MdkProcessError){4, why, "program lookup"}, NULL); }
  }
  pthread_mutex_lock(&process_lock);
  MdkProcess *p = process_begin(&spec, &error);
  free_spec(&spec);
  if (!p) { pthread_mutex_unlock(&process_lock); return start_error(error, NULL); }
  MdkLaunchStep step = drive_start(p, &error);
  MdkProcess *ticket = step == MDK_LAUNCH_ERROR && p->launch_step == MDK_LAUNCH_PENDING ? p : NULL;
  pthread_mutex_unlock(&process_lock);
  if (step == MDK_LAUNCH_OWNED) return mdk_ok((long long)p);
  return start_error(error, ticket);
#endif
}
long long mdk_process_start_group(long long program, long long argv, long long cwd, long long env,
                                 long long in, long long out, long long err, long long group) {
  return mdk_process_start_granted(program, argv, cwd, env, in, out, err, group, mdk_nil());
}
long long mdk_process_start(long long program, long long argv, long long cwd, long long env,
                            long long in, long long out, long long err) {
  return mdk_process_start_group(program, argv, cwd, env, in, out, err, 1);
}
long long mdk_process_retry_start(long long word) {
  mdk_performed_extern("processRetryStartRaw", 0);
#ifndef __linux__
  (void)word;
  return start_error((MdkProcessError){10, 0, "native process unsupported"}, NULL);
#else
  MdkProcess *p = (MdkProcess *)word;
  MdkProcessError error = {0};
  pthread_mutex_lock(&process_lock);
  MdkLaunchStep step = drive_start(p, &error);
  MdkProcess *ticket = step == MDK_LAUNCH_ERROR && p->launch_step == MDK_LAUNCH_PENDING ? p : NULL;
  pthread_mutex_unlock(&process_lock);
  if (step == MDK_LAUNCH_OWNED) return mdk_ok(word);
  return start_error(error, ticket);
#endif
}
long long mdk_process_check_start(long long word) {
  mdk_performed_extern("processCheckStartRaw", 0);
#ifndef __linux__
  (void)word;
  return error_result(10, 0, "native process unsupported");
#else
  MdkProcess *p = (MdkProcess *)word;
  MdkProcessError error = {0};
  if (pthread_mutex_trylock(&process_lock)) return error_result(MDK_PROCESS_BUSY, 0, "process busy");
  MdkLaunchStep step = process_check_start(p, &error);
  pthread_mutex_unlock(&process_lock);
  return launch_result(step, p, error);
#endif
}
long long mdk_process_abort_start(long long word) {
  mdk_performed_extern("processAbortStartRaw", 0);
#ifndef __linux__
  (void)word;
  return error_result(10, 0, "native process unsupported");
#else
  MdkProcess *p = (MdkProcess *)word;
  MdkProcessError error = {0};
  if (pthread_mutex_trylock(&process_lock)) return error_result(MDK_PROCESS_BUSY, 0, "process busy");
  MdkLaunchStep step = process_abort_start(p, &error);
  pthread_mutex_unlock(&process_lock);
  return launch_result(step, p, error);
#endif
}
long long mdk_process_poll_exit(long long word) {
  mdk_performed_extern("processPollExitRaw", 0);
  MdkProcess *p = (MdkProcess *)word;
  if (pthread_mutex_trylock(&process_lock)) return error_result(MDK_PROCESS_BUSY, 0, "process busy");
  if (p->launch_step != MDK_LAUNCH_OWNED) { pthread_mutex_unlock(&process_lock); return error_result(0, 0, "launch ownership not transferred"); }
  if (p->state == DISPOSED) { pthread_mutex_unlock(&process_lock); return error_result(8, 0, "process closed"); }
#ifdef __linux__
  if (p->state == RUNNING) {
    MdkProcessError error = {0}; int r = observe(p, &error);
    if (r < 0) { pthread_mutex_unlock(&process_lock); return error_result(error.operation, error.error, error.message); }
  }
#endif
  if (p->state == LOST) { pthread_mutex_unlock(&process_lock); return error_result(5, ECHILD, "wait ownership lost"); }
  if (p->state == RUNNING) { pthread_mutex_unlock(&process_lock); return mdk_ok(mdk_none()); }
  int kind = p->status_kind, value = p->status_value, core = p->status_core;
  pthread_mutex_unlock(&process_lock);
  long long *tuple = mdk_alloc(4 * sizeof(long long));
  tuple[0] = MDK_TUPLE_TAG; tuple[1] = box_int(kind); tuple[2] = box_int(value); tuple[3] = box_int(core);
  return mdk_ok(mdk_some((long long)tuple));
}
long long mdk_process_signal(long long word, long long which_word) {
  mdk_performed_extern("processSignalRaw", 0);
#ifndef __linux__
  (void)word; (void)which_word;
  return error_result(10, 0, "native process unsupported");
#else
  long long which = which_word >> 1;
  if (which != 0 && which != 1) return error_result(0, 0, "invalid signal");
  int sig = which ? SIGKILL : SIGTERM;
  MdkProcess *p = (MdkProcess *)word;
  if (pthread_mutex_trylock(&process_lock)) return error_result(MDK_PROCESS_BUSY, 0, "process busy");
  if (p->launch_step != MDK_LAUNCH_OWNED) { pthread_mutex_unlock(&process_lock); return error_result(0, 0, "launch ownership not transferred"); }
  if (p->state == DISPOSED) { pthread_mutex_unlock(&process_lock); return error_result(8, 0, "process closed"); }
  if (p->state == LOST) { pthread_mutex_unlock(&process_lock); return error_result(5, ECHILD, "wait ownership lost"); }
  if (p->state != RUNNING) { pthread_mutex_unlock(&process_lock); return error_result(8, 0, "process already reaped"); }
  int e;
  if (p->pgid) {
    int peek = peek_leader(p);
    if (peek == ECHILD) { pthread_mutex_unlock(&process_lock); return error_result(5, ECHILD, "wait ownership lost"); }
    if (peek == EINTR) { pthread_mutex_unlock(&process_lock); return error_result(MDK_PROCESS_BUSY, 0, "process busy"); }
    if (peek) { pthread_mutex_unlock(&process_lock); return error_result(5, peek, "waitid"); }
    /* A leader that left its group (or a group the supervisor cannot signal) is signalled by
       pidfd; otherwise the group signal already reached it exactly once. The unreaped
       leader's pid is pinned, so getpgid cannot name a reused process. */
    int group_error = kill_group(p, sig);
    int leader_error = group_error || getpgid(p->pgid) != p->pgid ? kill_leader(p, sig) : 0;
    e = group_error && leader_error ? group_error : 0;
  } else e = kill_leader(p, sig);
  const char *operation = p->pgid ? "kill process group" : "pidfd_send_signal";
  pthread_mutex_unlock(&process_lock);
  if (e) return error_result(5, e, operation);
  return mdk_ok(1);
#endif
}
long long mdk_process_close_stdin(long long word) {
  mdk_performed_extern("processCloseStdinRaw", 0);
#ifndef __linux__
  (void)word;
  return error_result(10, 0, "native process unsupported");
#else
  MdkProcess *p = (MdkProcess *)word;
  if (pthread_mutex_trylock(&process_lock)) return error_result(MDK_PROCESS_BUSY, 0, "process busy");
  if (p->launch_step != MDK_LAUNCH_OWNED) { pthread_mutex_unlock(&process_lock); return error_result(0, 0, "launch ownership not transferred"); }
  if (p->state == DISPOSED) { pthread_mutex_unlock(&process_lock); return error_result(8, 0, "process closed"); }
  int r = close_once(&p->streams[0]), e = errno;
  pthread_mutex_unlock(&process_lock);
  return r ? error_result(6, e, "close stdin") : mdk_ok(1);
#endif
}
long long mdk_process_dispose(long long word) {
  mdk_performed_extern("processDisposeRaw", 0);
  MdkProcess *p = (MdkProcess *)word;
  if (pthread_mutex_trylock(&process_lock)) return error_result(MDK_PROCESS_BUSY, 0, "process busy");
  if (p->launch_step != MDK_LAUNCH_OWNED) { pthread_mutex_unlock(&process_lock); return error_result(0, 0, "launch ownership not transferred"); }
  if (p->state == DISPOSED) { pthread_mutex_unlock(&process_lock); return mdk_ok(1); }
  if (p->state == RUNNING) { pthread_mutex_unlock(&process_lock); return error_result(9, 0, "process still running"); }
  int lost = p->state == LOST, e = 0;
  for (int i = 0; i < 3; ++i) if (close_once(&p->streams[i]) && !e) e = errno;
  close_once(&p->pidfd); p->state = DISPOSED; unroot(p);
  pthread_mutex_unlock(&process_lock);
  if (lost) return error_result(5, ECHILD, "wait ownership lost");
  return e ? error_result(6, e, "close process stream") : mdk_ok(1);
}

static int stream_owner(MdkProcess *p, int stream) {
  return p->launch_step == MDK_LAUNCH_OWNED && p->state != DISPOSED && p->streams[stream] >= 0;
}
static long long stream_busy(void) { return error_result(MDK_PROCESS_BUSY, 0, "process busy"); }
static long long stream_closed(void) { return error_result(8, 0, "process stream closed"); }
long long mdk_process_stream_fd(long long word, long long stream_word) {
  mdk_performed_extern("processStreamFdRaw", 0);
#ifndef __linux__
  (void)word; (void)stream_word;
  return error_result(10, 0, "native process unsupported");
#else
  long long stream = stream_word >> 1;
  if (stream < 0 || stream > 3) return error_result(MDK_PROCESS_INVALID_IO, 0, "invalid stream");
  if (pthread_mutex_trylock(&process_lock)) return stream_busy();
  MdkProcess *p = (MdkProcess *)word;
  /* Stream 3 is the child itself: its descriptor reads as ready once the child
     has exited, and is closed when the exit is collected. */
  int fd = -1;
  if (stream == 3) {
    if (p->launch_step == MDK_LAUNCH_OWNED && p->state == RUNNING) fd = p->pidfd;
  } else if (stream_owner(p, (int)stream)) {
    fd = p->streams[stream];
  }
  pthread_mutex_unlock(&process_lock);
  return fd < 0 ? stream_closed() : mdk_ok(box_int(fd));
#endif
}
long long mdk_process_pid(long long word) {
  mdk_performed_extern("processPidRaw", 0);
#ifndef __linux__
  (void)word;
  return error_result(10, 0, "native process unsupported");
#else
  if (pthread_mutex_trylock(&process_lock)) return stream_busy();
  MdkProcess *p = (MdkProcess *)word;
  /* An uncollected exit leaves the child a zombie, which keeps its number from
     naming another process. */
  int pid = p->launch_step == MDK_LAUNCH_OWNED && p->state == RUNNING ? (int)p->pid : -1;
  pthread_mutex_unlock(&process_lock);
  return pid <= 0 ? error_result(8, 0, "process already reaped") : mdk_ok(box_int(pid));
#endif
}
long long mdk_process_try_read(long long word, long long stream_word, long long limit_word) {
  mdk_performed_extern("processTryReadRaw", 0);
#ifndef __linux__
  (void)word; (void)stream_word; (void)limit_word;
  return error_result(10, 0, "native process unsupported");
#else
  long long stream = stream_word >> 1, limit = limit_word >> 1;
  if ((stream != 1 && stream != 2) || limit < 1 || limit > 65536)
    return error_result(MDK_PROCESS_INVALID_IO, 0, "invalid read stream or limit");
  unsigned char buf[65536];
  if (pthread_mutex_trylock(&process_lock)) return stream_busy();
  MdkProcess *p = (MdkProcess *)word;
  if (!stream_owner(p, (int)stream)) { pthread_mutex_unlock(&process_lock); return stream_closed(); }
  ssize_t n;
#ifdef MDK_PROCESS_TESTING
  if (test_read_error) { errno = test_read_error; test_read_error = 0; n = -1; }
  else
#endif
  n = read(p->streams[stream], buf, (size_t)limit);
  int e = errno;
  pthread_mutex_unlock(&process_lock);
  if (n < 0 && (e == EAGAIN || e == EWOULDBLOCK || e == EINTR)) return mdk_ok(mdk_none());
  if (n < 0) return error_result(MDK_PROCESS_READ_FAILED, e, "read process stream");
  size_t size = 16 + ((size_t)n + 7) / 8 * 8;
  long long *block = mdk_alloc_atomic((long long)size);
  memset(block, 0, size); block[0] = MDK_BYTEBLOCK_TAG; block[1] = n;
  memcpy((char *)block + 16, buf, (size_t)n);
  return mdk_ok(mdk_some((long long)block));
#endif
}
long long mdk_process_try_write(long long word, long long block_word, long long offset_word, long long count_word) {
#ifndef __linux__
  (void)word; (void)block_word; (void)offset_word; (void)count_word;
  return error_result(10, 0, "native process unsupported");
#else
  mdk_performed_extern("processTryWriteRaw", 0);
  long long offset = offset_word >> 1, count = count_word >> 1;
  long long *block = (long long *)block_word;
  long long length = block[1];
  if (offset < 0 || count < 0 || offset > length || count > length - offset)
    return error_result(MDK_PROCESS_INVALID_IO, 0, "invalid write window");
  if (count > 65536) count = 65536;
  if (pthread_mutex_trylock(&process_lock)) return stream_busy();
  MdkProcess *p = (MdkProcess *)word;
  if (!stream_owner(p, 0)) { pthread_mutex_unlock(&process_lock); return stream_closed(); }
  if (!count) { pthread_mutex_unlock(&process_lock); return mdk_ok(mdk_some(box_int(0))); }
  sigset_t set, prior, pending;
  sigemptyset(&set); sigaddset(&set, SIGPIPE);
  int mask_error = pthread_sigmask(SIG_BLOCK, &set, &prior);
  if (mask_error) { pthread_mutex_unlock(&process_lock); return error_result(MDK_PROCESS_WRITE_FAILED, mask_error, "block SIGPIPE"); }
  int pending_error = sigpending(&pending);
  int pending_errno = errno;
  if (pending_error) {
    pthread_sigmask(SIG_SETMASK, &prior, NULL); pthread_mutex_unlock(&process_lock);
    return error_result(MDK_PROCESS_WRITE_FAILED, pending_errno, "query SIGPIPE");
  }
  int was_pending = sigismember(&pending, SIGPIPE);
  ssize_t n;
#ifdef MDK_PROCESS_TESTING
  if (test_write_error) { errno = test_write_error; test_write_error = 0; n = -1; }
  else
#endif
  n = write(p->streams[0], (char *)block + 16 + offset, (size_t)count);
  int e = errno;
  if (n < 0 && e == EPIPE && !was_pending) {
    struct timespec zero = {0, 0};
    while (sigtimedwait(&set, NULL, &zero) < 0 && errno == EINTR) {}
  }
  int restore_error = pthread_sigmask(SIG_SETMASK, &prior, NULL);
  pthread_mutex_unlock(&process_lock);
  if (restore_error) return error_result(MDK_PROCESS_WRITE_FAILED, restore_error, "restore SIGPIPE mask");
  if (n < 0 && (e == EAGAIN || e == EWOULDBLOCK || e == EINTR)) return mdk_ok(mdk_none());
  if (n < 0 || !n) return error_result(MDK_PROCESS_WRITE_FAILED, n < 0 ? e : EIO, "write process stream");
  return mdk_ok(mdk_some(box_int((int)n)));
#endif
}

#ifdef MDK_PROCESS_TESTING
void mdk_process_test_io_faults(int read_error, int write_error) {
  test_read_error = read_error; test_write_error = write_error;
}
#endif

#ifdef MDK_PROCESS_TESTING
int mdk_process_test_pipe(int fd[2]) {
#ifdef __linux__
  return make_pipe(fd);
#else
  (void)fd; return -1;
#endif
}
int mdk_process_test_workers(void) {
#ifdef __linux__
  return submission_available;
#else
  return 0;
#endif
}
void mdk_process_test_submit_hold(int stage, int gate, int ready) {
#ifdef __linux__
  atomic_store_explicit(&test_submit_ready, ready, memory_order_release);
  atomic_store_explicit(&test_submit_stage, stage, memory_order_release);
  atomic_store_explicit(&test_submit_gate, gate, memory_order_release);
#endif
}
void mdk_process_test_child_hold(int gate, int ready) {
#ifdef __linux__
  atomic_store_explicit(&test_child_ready, ready, memory_order_release);
  atomic_store_explicit(&test_child_gate, gate, memory_order_release);
#endif
}
/* Whether a submitted launch whose child a test holds keeps the borrowed child. */
void mdk_process_test_borrowed_hold(int on) {
#ifdef __linux__
  atomic_store_explicit(&test_borrowed_hold, on, memory_order_release);
#else
  (void)on;
#endif
}
int mdk_process_test_permits(void) {
  int count = 0;
#ifdef __linux__
  pthread_mutex_lock(&process_lock);
  for (unsigned i = 0; i < 8; ++i)
    count += atomic_load_explicit(&submissions[i].phase, memory_order_acquire) != SUBMISSION_FREE;
  pthread_mutex_unlock(&process_lock);
#endif
  return count;
}
void mdk_process_test_lock(int lock) {
  if (lock) pthread_mutex_lock(&process_lock); else pthread_mutex_unlock(&process_lock);
}
#endif
