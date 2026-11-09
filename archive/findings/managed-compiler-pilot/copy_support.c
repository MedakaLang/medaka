/* The admitted kernels only need scalar output and a nonreturning overflow path.
 * Keep the copying arm independent of Boehm's conservative startup stack scan.
 */
#include <stdint.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>

void mdk_set_args(int argc, char **argv) { (void)argc; (void)argv; }
void mdk_print_int(int64_t n) { printf("%" PRId64 "\n", n); }
void mdk_print_bool(int64_t n) { puts(n ? "True" : "False"); }
_Noreturn void mdk_int_overflow(int64_t op, int64_t a, int64_t b) {
    (void)op; (void)a; (void)b;
    fputs("managed pilot: integer overflow\n", stderr);
    abort();
}
