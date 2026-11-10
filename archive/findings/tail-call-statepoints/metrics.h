#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>

extern uintptr_t boundary_sp;
static uint64_t polls, max_stack;
static void note_poll(uintptr_t sp) {
    ++polls;
    uint64_t bytes = boundary_sp - sp;
    if (bytes > max_stack) max_stack = bytes;
}
void report_stack(void) {
    fprintf(stderr, "polls=%" PRIu64 " max_stack=%" PRIu64 "\n", polls, max_stack);
}
