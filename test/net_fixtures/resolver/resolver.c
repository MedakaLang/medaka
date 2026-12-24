/* A resolver loaded ahead of libc's, for two names no real one knows.
 * `slow-lookup.invalid` answers after three seconds, as a name does whose
 * server never answers; `two-addresses.invalid` is 127.0.0.2, then 127.0.0.1.
 * A lookup that only parses an address (AI_NUMERICHOST) asks no server. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <netdb.h>
#include <string.h>
#include <unistd.h>

typedef int lookup(const char *, const char *, const struct addrinfo *, struct addrinfo **);

int getaddrinfo(const char *host, const char *port, const struct addrinfo *hints,
                struct addrinfo **found) {
  lookup *next;
  *(void **)&next = dlsym(RTLD_NEXT, "getaddrinfo");
  int by_name = host && !(hints && hints->ai_flags & AI_NUMERICHOST);
  if (by_name && strcmp(host, "slow-lookup.invalid") == 0) {
    sleep(3);
    return EAI_AGAIN;
  }
  if (by_name && strcmp(host, "two-addresses.invalid") == 0) {
    struct addrinfo *second;
    int failed = next("127.0.0.2", port, hints, found);
    if (failed) return failed;
    failed = next("127.0.0.1", port, hints, &second);
    if (failed) { freeaddrinfo(*found); return failed; }
    (*found)->ai_next = second;
    return 0;
  }
  return next(host, port, hints, found);
}
