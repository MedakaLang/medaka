#define _GNU_SOURCE
#include "medaka_process.h"
#include "medaka_runtime.h"
const long long MDK_PROGRAM_ABI_SYMBOL = MDK_ABI_VERSION;
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

extern int mdk_process_test_calls(int);
extern int mdk_process_test_pid(long long);
extern void mdk_process_test_group_fault(int);
static int checks;
#define CHECK(x) do { ++checks; if (!(x)) { fprintf(stderr,"FAIL line %d: %s\n",__LINE__,#x); _exit(1); } } while (0)
static long long nil(void) { return (MDK_TAG_NIL << 1) | 1; }
static long long cons(long long head, long long tail) { long long *p=mdk_alloc(24); p[0]=MDK_TAG_CONS;p[1]=head;p[2]=tail;return (long long)p; }
static long long field(long long v, int i) { return ((long long *)v)[i]; }
static long long str(const char *s) { return mdk_runtime_string(s); }
static int error_code(long long r) { CHECK(field(r,0)==MDK_TAG_ERR); return (int)(field(field(r,1),1)>>1); }
static char dir[64];
static int serial;

/* The script records its grandchild's pid in a fresh file; the pid is read from there,
   never from the owner, so every liveness verdict below is external to the primitive. */
static long long script_args(const char *script, char *record) {
  snprintf(record,64,"%s/pid%d",dir,++serial);
  return cons(str("-c"),cons(str(script),cons(str("sh"),cons(str(record),nil()))));
}
static long long start(const char *script, int group, char *record) {
  long long r=mdk_process_start_group(str("/bin/sh"),script_args(script,record),str("/tmp"),nil(),3,3,3,group ? 3 : 1);
  CHECK(field(r,0)==MDK_TAG_OK); return field(r,1);
}
static pid_t recorded(const char *record) {
  for (int i=0;i<5000;++i) {
    FILE *f=fopen(record,"r"); int pid=0;
    if (f) { int n=fscanf(f,"%d",&pid); fclose(f); if (n==1 && pid>0) return pid; }
    usleep(1000);
  }
  CHECK(0); return 0;
}
/* A killed grandchild is reparented and may linger as a zombie until its new parent reaps it. */
static int dead(pid_t pid) {
  char path[64]; snprintf(path,sizeof path,"/proc/%d/stat",pid);
  FILE *f=fopen(path,"r"); if (!f) return 1;
  char state='?'; int n=fscanf(f,"%*d (%*[^)]) %c",&state); fclose(f);
  return n==1 && (state=='Z' || state=='X');
}
static int dies(pid_t pid) {
  for (int i=0;i<2000;++i) { if (dead(pid)) return 1; usleep(1000); }
  return 0;
}
static long long wait_exit(long long p) {
  for (int i=0;i<10000;++i) {
    long long r=mdk_process_poll_exit(p); CHECK(field(r,0)==MDK_TAG_OK);
    long long o=field(r,1); if (!(o&1)) return field(o,1); usleep(1000);
  }
  CHECK(0); return 0;
}
static int calls(void) { return mdk_process_test_calls(0)+mdk_process_test_calls(1)+mdk_process_test_calls(3); }
static void refused_without_syscall(long long p, int code) {
  for (int which=0;which<2;++which) {
    int before=calls();
    CHECK(error_code(mdk_process_signal(p,which*2+1))==code);
    CHECK(calls()-before==0);
  }
}
static const char lingering[]="sleep 100 & echo $! > \"$1\"; exit 0";
static const char waiting[]="sleep 100 & echo $! > \"$1\"; wait";

static void reap_kills_group(void) {
  char record[64]; long long p=start(lingering,1,record);
  pid_t grandchild=recorded(record);
  long long t=wait_exit(p); CHECK(field(t,1)==1 && field(t,2)==1);
  CHECK(dies(grandchild));
  refused_without_syscall(p,8);
  CHECK(field(mdk_process_dispose(p),0)==MDK_TAG_OK);
  printf("reap of an owned group kills its grandchild: passed\n");
}
static void ungrouped_reap_spares_grandchild(void) {
  char record[64]; long long p=start(lingering,0,record);
  pid_t grandchild=recorded(record);
  long long t=wait_exit(p); CHECK(field(t,2)==1);
  usleep(100000); CHECK(!dead(grandchild));
  refused_without_syscall(p,8);
  CHECK(field(mdk_process_dispose(p),0)==MDK_TAG_OK);
  CHECK(kill(grandchild,SIGKILL)==0);
  printf("reap of an ungrouped child spares its grandchild: passed\n");
}
static void lost_refuses_without_syscall(int group) {
  char record[64]; long long p=start("exit 4",group,record);
  int status; CHECK(waitpid(mdk_process_test_pid(p),&status,0)>0);
  CHECK(error_code(mdk_process_poll_exit(p))==5);
  refused_without_syscall(p,5);
  CHECK(error_code(mdk_process_dispose(p))==5);
  printf("signal after lost wait ownership (group %d) makes no syscall: passed\n",group);
}
static void group_term_reaches_grandchild(void) {
  char record[64]; long long p=start(waiting,1,record);
  pid_t grandchild=recorded(record);
  int before=mdk_process_test_calls(3);
  CHECK(field(mdk_process_signal(p,1),0)==MDK_TAG_OK);
  CHECK(mdk_process_test_calls(3)-before==1);
  CHECK(dies(grandchild));
  long long t=wait_exit(p); CHECK(field(t,1)==3 && field(t,2)==2*SIGTERM+1);
  CHECK(field(mdk_process_dispose(p),0)==MDK_TAG_OK);
  printf("group TERM before the leader exits reaches the grandchild: passed\n");
}
static void abort_kills_group(void) {
  char record[64];
  long long r=mdk_process_submit_group(str("/bin/sh"),script_args(waiting,record),str("/tmp"),nil(),3,3,3,3);
  CHECK(field(r,0)==MDK_TAG_OK); long long ticket=field(r,1);
  pid_t grandchild=recorded(record);
  int kind=0;
  for (int i=0;i<10000 && kind==0;++i) {
    long long a=mdk_process_abort_start(ticket); CHECK(field(a,0)==MDK_TAG_OK);
    kind=(int)(field(field(a,1),1)>>1); if (!kind) usleep(1000);
  }
  CHECK(kind==3);
  CHECK(dies(grandchild));
  printf("abort of an owned-group launch kills the group: passed\n");
}
/* A foreign reap frees the leader's pid, so its number may already name another group;
   signal must find that out before any group syscall. */
static void foreign_reap_refuses_group_signal(void) {
  char record[64]; long long p=start("exit 4",1,record);
  int status; CHECK(waitpid(mdk_process_test_pid(p),&status,0)>0);
  for (int which=0;which<2;++which) {
    int before=mdk_process_test_calls(3);
    CHECK(error_code(mdk_process_signal(p,which*2+1))==5);
    CHECK(mdk_process_test_calls(3)-before==0);
  }
  CHECK(error_code(mdk_process_dispose(p))==5);
  printf("signal after a foreign reap of a group leader makes no group syscall: passed\n");
}
/* The leader joins this fixture's own group, so only a pidfd signal can reach it. */
static void moved_leader_is_signalled(int which) {
  char exe[256]; ssize_t n=readlink("/proc/self/exe",exe,sizeof exe-1); CHECK(n>0); exe[n]=0;
  char record[64], target[16]; snprintf(record,64,"%s/pid%d",dir,++serial);
  snprintf(target,sizeof target,"%d",(int)getpgrp());
  long long r=mdk_process_start_group(str(exe),cons(str("moveout"),cons(str(record),cons(str(target),nil()))),str("/tmp"),nil(),3,3,3,3);
  CHECK(field(r,0)==MDK_TAG_OK); long long p=field(r,1);
  pid_t leader=recorded(record);
  CHECK(leader==mdk_process_test_pid(p) && getpgid(leader)==getpgrp());
  CHECK(field(mdk_process_signal(p,which*2+1),0)==MDK_TAG_OK);
  CHECK(dies(leader));
  long long t=wait_exit(p); CHECK(field(t,1)==3 && field(t,2)==2*(which ? SIGKILL : SIGTERM)+1);
  CHECK(field(mdk_process_dispose(p),0)==MDK_TAG_OK);
  printf("a leader that left its group is stopped by %s: passed\n",which ? "KILL" : "TERM");
}
static int moveout(char **argv) {
  if (setpgid(0,atoi(argv[3]))) return 2;
  FILE *f=fopen(argv[2],"w"); if (!f) return 2;
  fprintf(f,"%d\n",(int)getpid()); fclose(f);
  for (int i=0;i<200;++i) usleep(100000);
  return 0;
}
/* A group kill the supervisor may not deliver must still let the leader be reaped. */
static void group_kill_failure_still_reaps(void) {
  char record[64]; long long p=start("exit 6",1,record);
  mdk_process_test_group_fault(EPERM);
  long long t=wait_exit(p);
  mdk_process_test_group_fault(0);
  CHECK(field(t,1)==1 && field(t,2)==2*6+1);
  CHECK(field(mdk_process_dispose(p),0)==MDK_TAG_OK);
  printf("a failed pre-reap group kill still reaps the leader: passed\n");
}

static void fixture_alarm(int sig) {
  static const char msg[]="group_smoke: fixture alarm(30) fired\n";
  (void)!write(2,msg,sizeof(msg)-1);
  signal(sig,SIG_DFL); raise(sig);
}
int mdk_program_main(int argc, char **argv) {
  if (argc==4 && !strcmp(argv[1],"moveout")) return moveout(argv);
  signal(SIGALRM,fixture_alarm); alarm(30);
  snprintf(dir,sizeof dir,"/tmp/group_smoke.XXXXXX"); CHECK(mkdtemp(dir));
  reap_kills_group();
  ungrouped_reap_spares_grandchild();
  lost_refuses_without_syscall(0);
  lost_refuses_without_syscall(1);
  group_term_reaches_grandchild();
  abort_kills_group();
  foreign_reap_refuses_group_signal();
  moved_leader_is_signalled(0);
  moved_leader_is_signalled(1);
  group_kill_failure_still_reaps();
  char command[96]; snprintf(command,sizeof command,"rm -rf %s",dir); CHECK(system(command)==0);
  printf("group checks: %d passed\n",checks); return 0;
}
