#ifndef MEDAKA_PROCESS_H
#define MEDAKA_PROCESS_H

typedef struct MdkProcess MdkProcess;
void mdk_process_submission_init(void);
/* Whether the word is a Process or LaunchTicket this runtime produced. */
int mdk_process_owner(long long word);
long long mdk_process_submit(long long program, long long argv, long long cwd,
                            long long env, long long in_mode, long long out_mode,
                            long long err_mode);
long long mdk_process_start(long long program, long long argv, long long cwd,
                            long long env, long long in_mode, long long out_mode,
                            long long err_mode);
/* group is a boxed Int: 1 launches as before, 3 makes the child an owned process group. */
long long mdk_process_submit_group(long long program, long long argv, long long cwd,
                                  long long env, long long in_mode, long long out_mode,
                                  long long err_mode, long long group);
long long mdk_process_start_group(long long program, long long argv, long long cwd,
                                 long long env, long long in_mode, long long out_mode,
                                 long long err_mode, long long group);
/* grant is the `Exec` authority of the call, Nil for the whole domain; the
   program must lie within it and within every `Exec` bound in force. */
long long mdk_process_submit_granted(long long program, long long argv, long long cwd,
                                    long long env, long long in_mode, long long out_mode,
                                    long long err_mode, long long group, long long grant);
long long mdk_process_start_granted(long long program, long long argv, long long cwd,
                                   long long env, long long in_mode, long long out_mode,
                                   long long err_mode, long long group, long long grant);
long long mdk_process_retry_start(long long ticket);
long long mdk_process_check_start(long long ticket);
long long mdk_process_abort_start(long long ticket);
long long mdk_process_poll_exit(long long process);
/* which is a boxed Int: 0 sends SIGTERM, 1 SIGKILL. */
long long mdk_process_signal(long long process, long long which);
long long mdk_process_close_stdin(long long process);
long long mdk_process_dispose(long long process);

long long mdk_process_try_read(long long, long long, long long);
long long mdk_process_try_write(long long, long long, long long, long long);
long long mdk_process_stream_fd(long long, long long);
long long mdk_process_pid(long long);

/* runtime/medaka_rt.c: the directory an absolute path names, opened for search
   with every name on it required to be a directory that is no link.  A
   descriptor that closes at exec, or -1 with errno (ELOOP for a link). */
int mdk_open_plain_dir(const char *canon);

#endif
