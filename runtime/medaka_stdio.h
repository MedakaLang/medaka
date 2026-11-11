#ifndef MEDAKA_STDIO_H
#define MEDAKA_STDIO_H

/* One stdio byte channel per process. `open` pins the original fd 0 and fd 1
   (CLOEXEC, >= 10, O_NONBLOCK), then repoints fd 0 to /dev/null and fd 1 to
   stderr (or /dev/null when fd 1 and fd 2 are one file), so stray output
   cannot reach the protocol descriptor. `release` flushes stdio, puts fd 0/1
   and their file status flags back, and closes the pins.

   Every entry returns a Result whose Err payload is (kind, errno, message).
   Kinds: */
#define MDK_STDIO_BUSY 1    /* a channel is already open */
#define MDK_STDIO_CLOSED 2  /* token is stale, unknown or already released */
#define MDK_STDIO_INVALID 3 /* bad direction, limit, offset or count */
#define MDK_STDIO_FAILED 4  /* system call failed; errno is the second field */

long long mdk_stdio_open(long long unit);
long long mdk_stdio_try_read(long long token, long long limit);
long long mdk_stdio_try_write(long long token, long long block, long long offset,
                              long long count);
long long mdk_stdio_fd(long long token, long long direction);
long long mdk_stdio_release(long long token);

#endif
