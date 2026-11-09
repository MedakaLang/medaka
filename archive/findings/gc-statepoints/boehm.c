#include <stdint.h>
#include <stdio.h>
#include <inttypes.h>
static uint64_t allocations;
extern void *mdk_alloc(long long);
void *allocate_c(uint64_t bytes, uintptr_t sp, uintptr_t pc) {
    (void)sp; (void)pc;
    ++allocations;
    return mdk_alloc((long long)bytes);
}
void poll_c(uintptr_t sp, uintptr_t pc) { (void)sp; (void)pc; }
uintptr_t boundary_sp;
void report_stats(void) { fprintf(stderr,"allocations=%" PRIu64 "\n",allocations); }
int mdk_program_main(int argc, char **argv) { (void)argc; (void)argv; return 0; }
