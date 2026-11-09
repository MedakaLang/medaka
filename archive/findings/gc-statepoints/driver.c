#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <inttypes.h>
#include <string.h>
#include <valgrind/callgrind.h>
extern uint64_t kernel(uint64_t), live(uint64_t);
extern uint64_t graph(uint64_t), branch(uint64_t), reference_boundary(uint64_t), erased_boundary(uint64_t);
extern uint64_t invoke(uint64_t (*)(uint64_t), uint64_t);
extern void report_stats(void);
uint64_t opaque_word(uint64_t x) { return x; }
static volatile uint64_t observed;
void observe(uint64_t *p) { observed += p[0]; }
int main(int argc, char **argv) {
    uint64_t n=argc>1?strtoull(argv[1],0,10):1000;
    uint64_t (*fn)(uint64_t)=argc>2 && !strcmp(argv[2],"live")?live:kernel;
    if (argc>2 && !strcmp(argv[2],"graph")) fn=graph;
    if (argc>2 && !strcmp(argv[2],"branch")) fn=branch;
    if (argc>2 && !strcmp(argv[2],"reference")) fn=reference_boundary;
    if (argc>2 && !strcmp(argv[2],"erased")) fn=erased_boundary;
    uint64_t sum=0;
    CALLGRIND_START_INSTRUMENTATION;
    CALLGRIND_TOGGLE_COLLECT;
    for (uint64_t i=0;i<n;++i) sum+=invoke(fn,2*(i%256)+1)>>1;
    CALLGRIND_TOGGLE_COLLECT;
    CALLGRIND_STOP_INSTRUMENTATION;
    printf("%" PRIu64 "\n",sum);
    report_stats();
}
