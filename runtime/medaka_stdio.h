#ifndef MEDAKA_STDIO_H
#define MEDAKA_STDIO_H

/* One stdio byte channel per process. `open` pins the original fd 0 and fd 1
   (CLOEXEC, >= 10, O_NONBLOCK), then repoints fd 0 to /dev/null and fd 1 to
   stderr, so stray output cannot reach the protocol descriptor. `release`
   flushes stdio, puts fd 0/1 and their file status flags back, closes the
   pins and clears libc's sticky stdin EOF.

   `open` refuses (UNSUPPORTED, before any effect) when a legacy stdin reader
   already ran (libc read-ahead may hold protocol bytes) and when fd 1 and
   fd 2 are the same file (every stray byte would land on the protocol
   descriptor) or fd 0 and fd 2 are (the pin's O_NONBLOCK would reach stderr). Bytes written to stdout before `open` are not part of the
   protocol: they reach stdout or stderr depending on libc buffer state and
   the endpoint.

   An atexit handler registered at the first successful `open` performs the
   `release` restore when main returns or exit() runs with the channel still
   open. abort, _exit and fatal signals leave the descriptors repointed.

   While the channel is open, the first SIGHUP, SIGINT or SIGTERM does not
   end the process: every read of the channel from then on reports end of
   input, so the program ends the way it does when its peer hangs up. When it
   exits, the hook above raises the signal again, and the process is seen to
   have been terminated by it, whatever status it exited with. Clients
   repeat themselves and send SIGINT and then SIGTERM, so any further one is
   ignored for three seconds; one that comes later than that has its default
   effect at once. A signal that is
   ignored, or has a handler, when `open` runs is left alone, and one the
   program watches (`signalWatchRaw`) goes to the watch. The request
   outlasts the channel: one opened later reads end of input too, and takes no
   signals over.

   Every entry returns a Result whose Err payload is (kind, errno, message).
   Kinds: */
#define MDK_STDIO_BUSY 1    /* a channel is already open */
#define MDK_STDIO_CLOSED 2  /* token is stale, unknown or already released */
#define MDK_STDIO_INVALID 3 /* bad direction, limit, offset or count */
#define MDK_STDIO_FAILED 4  /* system call failed; errno is the second field */
#define MDK_STDIO_UNSUPPORTED 5 /* endpoint or process state cannot host the channel */

long long mdk_stdio_open(long long unit);
long long mdk_stdio_try_read(long long token, long long limit);
long long mdk_stdio_try_write(long long token, long long block, long long offset,
                              long long count);
long long mdk_stdio_fd(long long token, long long direction);
long long mdk_stdio_release(long long token);

#endif
