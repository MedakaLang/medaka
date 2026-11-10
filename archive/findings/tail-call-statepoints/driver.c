#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <valgrind/callgrind.h>

extern uint64_t entry(uint64_t);
extern uint64_t invoke(uint64_t (*)(uint64_t), uint64_t);
extern void report_stats(void);
extern void report_stack(void);
/* The address is used as an opaque code pointer; C never calls this declaration. */
extern void worker(void);
int heap_mode;
static uint64_t continuations;
void *identity(void *value) { return value; }
void *target(void) { return (void *)(uintptr_t)&worker; }
void post_step(void) { ++continuations; }

int main(int argc, char **argv) {
    if (argc != 4) return 64;
    uint64_t depth = strtoull(argv[1], NULL, 10);
    uint64_t iterations = strtoull(argv[2], NULL, 10), sum = 0;
    heap_mode = atoi(argv[3]);
    CALLGRIND_START_INSTRUMENTATION;
    CALLGRIND_TOGGLE_COLLECT;
    for (uint64_t i = 0; i < iterations; ++i) {
        uint64_t value = invoke(entry, depth);
        if (value != 20) {
            fprintf(stderr, "wrong result: %" PRIu64 "\n", value);
            return 90;
        }
        sum += value;
    }
    CALLGRIND_TOGGLE_COLLECT;
    CALLGRIND_STOP_INSTRUMENTATION;
    printf("%" PRIu64 "\n", sum);
    fprintf(stderr, "continuations=%" PRIu64 "\n", continuations);
    report_stats();
    report_stack();
    return 0;
}
