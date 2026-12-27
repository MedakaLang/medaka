#ifndef MEDAKA_VM_OBJECT_H
#define MEDAKA_VM_OBJECT_H

#include "vm.h"
#include "stack.h"
#include "opcodes.h"
#include "externs.h"
#include "../medaka_abi.h"
#include "../medaka_runtime.h"

/* Only the loader's private, validated code image can contain these opcodes. */
enum {
  MDK_VM_SLOT_CONST_INT = MDK_BC_OPCODE_COUNT, MDK_VM_SLOT_INT_BRANCH,
  MDK_VM_SLOT_INT_CALL,
  MDK_VM_SLOT_MOVE, MDK_VM_SLOT_PAIR, MDK_VM_SLOT_FIELD, MDK_VM_SLOT_FIELD_STORE,
  MDK_VM_SLOT_TEST_BRANCH, MDK_VM_SLOT_SLOT_INT, MDK_VM_SLOT_INT_RIGHT,
  MDK_VM_U64_CHAIN_ADD, MDK_VM_U64_CHAIN_SUB, MDK_VM_U64_CHAIN_MUL,
  MDK_VM_U64_CHAIN_AND, MDK_VM_U64_CHAIN_OR, MDK_VM_U64_CHAIN_XOR,
  MDK_VM_U64_CHAIN_TRUNCATE, MDK_VM_U64_CHAIN_SHL, MDK_VM_U64_CHAIN_SHR,
  MDK_VM_DISPATCH_COUNT
};
_Static_assert(MDK_VM_DISPATCH_COUNT - 1 <= UINT8_MAX, "VM dispatch opcodes fit a byte");

typedef struct {
  const unsigned char *name;
  uint32_t name_size;
  uint32_t arguments;
  uint32_t slots;
  uint32_t captures;
  const unsigned char *code;
  uint32_t code_size;
  /* Of a function a leaf run may finish (`leaf.h`), the words that needs and a
     bound on its steps. Zero for any other function. */
  uint16_t leaf_words, leaf_steps;
  /* How often a leaf run of this did not finish, less how often one did. Threads
     that lose an update to it lose some speed. */
  uint16_t leaf_misses;
  /* Zero inside an instruction. At its start, subtract one to get the
     operand count in the low two bits and the stack inputs above them. */
  unsigned char *layout;
} mdk_vm_function;

extern const char mdk_vm_program_identity;

/* A language program's stack: its nested executions share it. */
enum { MDK_VM_LANGUAGE_WORDS = 64000000, MDK_VM_LANGUAGE_FRAMES = 4000000 };

typedef struct mdk_vm_dictionary_template {
  const mdk_vm_program *owner;
  uint32_t reference;
  uint32_t supers, requirements, method_count;
  uint32_t *methods;
  mdk_vm_word *closures;
  mdk_vm_word header;
  const unsigned char *key; /* Instance key inside the program's image. */
  uint32_t key_size;
  mdk_vm_word prepared, prepared_witness;
  int imported; /* Slot words come from a native instance row, not bytecode functions. */
} mdk_vm_dictionary_template;

/* One known dictionary instance: a template of this program or an instance row
   of the native export table. A native cell whose first word is `header` is
   read with these counts. The key is owned by the program. */
typedef struct {
  mdk_vm_word header;
  uint32_t supers, requirements, slots;
  const unsigned char *key;
  uint32_t key_size;
  int ambiguous; /* Keys of one header disagree on counts: no native cell is read. */
} mdk_vm_instance;

typedef struct {
  const unsigned char *name;
  uint32_t name_size;
  mdk_vm_word value;
  int written;
} mdk_vm_global;

typedef struct {
  uint32_t type_ref;
  const unsigned char *name;
  uint32_t name_size, ordinal, arity;
  mdk_vm_word header;
} mdk_vm_constructor;

/* A constructor's header, and the words of its cell: 0 in an empty place. */
typedef struct {
  mdk_vm_word header;
  uint64_t words;
} mdk_vm_arity;

typedef struct mdk_vm_native_result mdk_vm_native_result;
typedef void (*mdk_vm_native_fn)(mdk_vm_word, const mdk_vm_word *, mdk_vm_native_result *);

typedef struct {
  unsigned kind;
  uint32_t function;
  /* Of a local function that captures nothing, its closure once one was made. */
  mdk_vm_word native;
  mdk_vm_dictionary_template *dictionary;
  mdk_vm_global *global;
  const mdk_vm_word *cell;
  union {
    const mdk_vm_extern *external;
    mdk_vm_native_fn native_entry;
  };
  unsigned runtime_type;
  uint32_t type_id, type_name_size;
  const unsigned char *type_name;
  mdk_vm_constructor *constructor;
} mdk_vm_reference;

enum mdk_vm_init_state { MDK_VM_LOADED, MDK_VM_INITIALIZING, MDK_VM_READY, MDK_VM_INIT_FAILED };

typedef struct {
  uint32_t key, target;
  mdk_vm_word header;
} mdk_vm_switch_arm;

typedef struct {
  uint32_t count, fallback;
  /* The arms are `Some` and `None`, whose values have no header to look up. */
  int option;
  mdk_vm_switch_arm *arms;
  uint32_t *targets;
  size_t target_count;
} mdk_vm_switch;

typedef struct {
  unsigned kind;
  uint32_t reference;
  mdk_vm_word value;
  mdk_vm_switch *table;
} mdk_vm_constant;

/* Decoded operands of a validated slot/constant/arithmetic/local-call sequence. */
typedef struct {
  mdk_vm_word constant;
  const struct mdk_source_location *source;
  uint32_t slot, opcode, return_pc, target;
} mdk_vm_unary_call;

struct mdk_vm_program {
  const void *identity;
  const struct mdk_vm_session *session;
  struct mdk_vm_program **root;
  mdk_vm_word arguments; /* Zero preserves an embedding caller's argument scope. */
  unsigned char *image;
  const unsigned char *module;
  uint32_t module_size;
  /* The program's constructors with a cell, by header: a closed hash table of a
     power of two of places, at most half full. */
  mdk_vm_arity *arities;
  size_t arity_mask;
  mdk_vm_constant *constants;
  uint32_t constant_count;
  mdk_vm_reference *references;
  uint32_t reference_count;
  mdk_vm_function *functions;
  uint32_t function_count;
  const mdk_vm_unary_call *unary_calls;
  mdk_vm_instance *instances; /* Sorted by header; headers are distinct. */
  size_t instance_count;
  uint32_t site_count;
  struct mdk_source_location *sites;
  uint32_t initializer;
  uint32_t global_count;
  const struct mdk_vm_adapters *adapters;
  const void *library; /* The mdk_vm_package it was loaded against; NULL when none. */
  uint32_t *needed;    /* Indices into that package's modules, in the object's order. */
  uint32_t needed_count;
  struct mdk_site_file_table site_files;
  enum mdk_vm_init_state init_state;
  const mdk_vm_dictionary_template *prepared_layouts[32];
};

static inline uint32_t mdk_vm_u32(const unsigned char *p) {
  return (uint32_t)p[0] | (uint32_t)p[1] << 8 |
         (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
}

/* Larger variable-arity instructions get their full count from the bytecode. */
#define MDK_VM_WIDE_POPS 62u

static inline uint64_t mdk_vm_stack_inputs(const struct mdk_bc_shape *shape,
                                            const unsigned char *operands) {
  uint64_t pops = (unsigned)shape->pops;
  if (shape->count_operand >= 0)
    pops += mdk_vm_u32(operands + 4 * shape->count_operand);
  return pops;
}

static inline int mdk_vm_error(mdk_vm_fault *fault, uint32_t function,
                               size_t offset, const char *reason) {
  if (fault) *fault = (mdk_vm_fault){reason, function, offset, 0};
  return 0;
}

int mdk_vm_opcode_supported(unsigned opcode);

#endif
