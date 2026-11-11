#include "vm/externs.h"
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static mdk_vm_word tagged(int64_t value) {
  return (mdk_vm_word)((uint64_t)value * UINT64_C(2) + UINT64_C(1));
}

int vm_bit_tests(void) {
  const char *names[][2] = {
    {"bitAnd", "intBitAnd"}, {"bitOr", "intBitOr"},
    {"bitXor", "intBitXor"}, {"bitNot", "intBitNot"},
    {"shiftLeft", "intShiftLeft"}, {"shiftRight", "intShiftRight"}
  };
  struct bit_case { size_t operation; int64_t left, right, expected; };
  const struct bit_case cases[] = {
    {0, 6, 3, 2}, {1, 6, 3, 7}, {2, 6, 3, 5}, {3, 0, 0, -1},
    {0, -1, INT64_C(4611686018427387903), INT64_C(4611686018427387903)},
    {1, -INT64_C(4611686018427387904), INT64_C(4611686018427387903), -1},
    {2, -1, INT64_C(4611686018427387903), -INT64_C(4611686018427387904)},
    {3, -INT64_C(4611686018427387904), 0, INT64_C(4611686018427387903)},
    {4, 1, 62, -INT64_C(4611686018427387904)}, {4, -1, 1, -2},
    {4, 1, 63, 0}, {4, -1, INT64_C(4611686018427387903), 0},
    {5, -4, 1, -2}, {5, -4, 63, -1},
    {5, -INT64_C(4611686018427387904), 62, -1},
    {5, 42, INT64_C(4611686018427387903), 0}
  };
  for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); ++i) {
    const struct bit_case *c = cases + i;
    for (size_t alias = 0; alias < 2; ++alias) {
      const char *name = names[c->operation][alias];
      const mdk_vm_extern *call = mdk_vm_extern_find((const unsigned char *)name, strlen(name));
      mdk_vm_word args[] = {tagged(c->left), tagged(c->right)}, result;
      size_t arity = c->operation == 3 ? 1 : 2;
      if (!call || call->arity != arity || !call->invoke(args, &result, NULL) ||
          result != tagged(c->expected)) {
        fprintf(stderr, "VM bit adapter regression: %s case %zu\n", name, i);
        return 1;
      }
      for (size_t argument = 0; argument < arity; ++argument) {
        mdk_vm_word saved = args[argument];
        args[argument] = 0;
        if (call->invoke(args, &result, NULL)) return 1;
        args[argument] = 2;
        if (call->invoke(args, &result, NULL)) return 1;
        args[argument] = saved;
      }
    }
  }
  return 0;
}
