#include "object.h"
#include "exports.h"
#include "session.h"
#include "number.h"
#include "dictionary.h"
#include "constructor.h"
#include "leaf.h"
#include "closure.h"
#include <gc.h>
#include <stdlib.h>
#include <string.h>

const char mdk_vm_program_identity = 0;

extern long long mdk_str_lit(const char *, long long);
extern void mdk_gc_generational_off(void);

typedef struct {
  const unsigned char *bytes;
  size_t size;
  size_t at;
  mdk_vm_fault *fault;
  int failed;
} reader;

static int reject(reader *r, const char *reason) {
  if (!r->failed) mdk_vm_error(r->fault, UINT32_MAX, r->at, reason);
  r->failed = 1;
  return 0;
}

/* The reason is a collector-managed string "<what>: <key>", so a refusal names
   the instance. It outlives the failed program. */
static int reject_key(reader *r, const char *what, const unsigned char *key, uint32_t size) {
  size_t head = strlen(what);
  char *text = GC_malloc_atomic(head + size + 3);
  if (!text) return reject(r, what);
  memcpy(text, what, head);
  memcpy(text + head, ": ", 2);
  memcpy(text + head + 2, key, size);
  text[head + 2 + size] = 0;
  return reject(r, text);
}

/* "<what>: <module>.<name>", so an unresolved native names its export row. */
static int reject_row(reader *r, const char *what, const unsigned char *module, uint32_t module_size,
                      const unsigned char *name, uint32_t name_size) {
  size_t head = strlen(what);
  char *text = GC_malloc_atomic(head + (size_t)module_size + name_size + 4);
  if (!text) return reject(r, what);
  char *at = text;
  memcpy(at, what, head); at += head;
  memcpy(at, ": ", 2); at += 2;
  memcpy(at, module, module_size); at += module_size;
  *at++ = '.';
  memcpy(at, name, name_size); at += name_size;
  *at = 0;
  return reject(r, text);
}

static int need(reader *r, size_t bytes) {
  return !r->failed && (bytes <= r->size - r->at || reject(r, "truncated object"));
}

static unsigned byte(reader *r) {
  if (!need(r, 1)) return 0;
  return r->bytes[r->at++];
}

static uint32_t word(reader *r) {
  if (!need(r, 4)) return 0;
  uint32_t result = mdk_vm_u32(r->bytes + r->at);
  r->at += 4;
  return result;
}

static uint64_t wide(reader *r) {
  uint64_t lo = word(r), hi = word(r);
  return lo | hi << 32;
}

static int utf8(const unsigned char *text, size_t length, int symbolic) {
  if (symbolic && !length) return 0;
  for (size_t i = 0; i < length;) {
    unsigned c = text[i++], extra;
    uint32_t scalar, minimum;
    if (c < 128) {
      if (symbolic && !c) return 0;
      continue;
    }
    if (c >= 0xc2 && c <= 0xdf) { extra = 1; scalar = c & 31; minimum = 128; }
    else if (c >= 0xe0 && c <= 0xef) { extra = 2; scalar = c & 15; minimum = 2048; }
    else if (c >= 0xf0 && c <= 0xf4) { extra = 3; scalar = c & 7; minimum = 65536; }
    else return 0;
    if (extra > length - i) return 0;
    while (extra--) {
      c = text[i++];
      if ((c & 0xc0) != 0x80) return 0;
      scalar = scalar << 6 | (c & 63);
    }
    if (scalar < minimum || scalar > 0x10ffff ||
        (scalar >= 0xd800 && scalar <= 0xdfff)) return 0;
  }
  return 1;
}

static const unsigned char *blob(reader *r, uint32_t *size) {
  *size = word(r);
  if (!need(r, *size)) return NULL;
  const unsigned char *result = r->bytes + r->at;
  r->at += *size;
  return result;
}

static const unsigned char *identity(reader *r, uint32_t *size) {
  const unsigned char *text = blob(r, size);
  if (text && !utf8(text, *size, 1)) reject(r, "invalid symbolic identity");
  return r->failed ? NULL : text;
}

static uint32_t count(reader *r, size_t minimum) {
  uint32_t n = word(r);
  if (!r->failed && n > (r->size - r->at) / minimum)
    reject(r, "table count exceeds remaining bytes");
  return r->failed ? 0 : n;
}

static void *table(reader *r, size_t n, size_t size) {
  if (!n || r->failed) return NULL;
  if (n > SIZE_MAX / size) { reject(r, "table allocation overflow"); return NULL; }
  void *result = calloc(n, size);
  if (!result) reject(r, "out of memory loading object");
  return result;
}

static void *heap_table(reader *r, size_t n, size_t size, int atomic) {
  if (!n || r->failed) return NULL;
  if (n > SIZE_MAX / size) { reject(r, "table allocation overflow"); return NULL; }
  void *result = atomic ? GC_malloc_atomic(n * size) : GC_malloc(n * size);
  if (!result) reject(r, "out of memory loading object");
  else memset(result, 0, n * size);
  return result;
}

static mdk_vm_word tagged(uint64_t value) {
  uint64_t bits = value << 1 | 1;
  mdk_vm_word result;
  memcpy(&result, &bits, sizeof(result));
  return result;
}

static int constants(reader *r, mdk_vm_program *p) {
  p->constant_count = count(r, 1);
  if (r->failed) return 0;
  p->constants = heap_table(r, p->constant_count, sizeof(*p->constants), 0);
  for (uint32_t i = 0; i < p->constant_count && !r->failed; ++i) {
    unsigned tag = byte(r);
    p->constants[i].kind = tag;
    uint64_t value;
    switch (tag) {
      case 0: {
        unsigned kind = byte(r);
        value = wide(r);
        if (kind > MDK_BC_KIND_I64) return reject(r, "unsupported numeric representation");
        if (!mdk_vm_number_fits(kind, value)) return reject(r, "numeric constant exceeds its representation");
        p->constants[i].value = mdk_vm_number(kind, value);
        if (!p->constants[i].value) return reject(r, "numeric constant allocation failed");
        break;
      }
      case 1: {
        uint32_t length;
        const unsigned char *text = blob(r, &length);
        if (r->failed) return 0;
        if (!utf8(text, length, 0)) return reject(r, "invalid UTF-8 string constant");
        p->constants[i].value = mdk_str_lit((const char *)text, length);
        break;
      }
      case 2:
        value = word(r);
        if (value > 0x10ffff || (value >= 0xd800 && value <= 0xdfff))
          return reject(r, "invalid character constant");
        p->constants[i].value = tagged(value);
        break;
      case 3:
        value = byte(r);
        if (value > 1) return reject(r, "invalid boolean constant");
        p->constants[i].value = tagged(value);
        break;
      case 4: p->constants[i].value = 1; break;
      case 5: p->constants[i].reference = word(r); break;
      case 6: {
        mdk_vm_switch *table = heap_table(r, 1, sizeof(*table), 0);
        if (r->failed) break;
        p->constants[i].table = table;
        table->count = count(r, 8);
        table->arms = heap_table(r, table->count, sizeof(*table->arms), 1);
        for (uint32_t j = 0; j < table->count && !r->failed; ++j) {
          table->arms[j].key = word(r);
          table->arms[j].target = word(r);
        }
        table->fallback = word(r);
        break;
      }
      default: return reject(r, "unsupported constant kind");
    }
  }
  return !r->failed;
}

static int references(reader *r, mdk_vm_program *p, const mdk_vm_export_index *exports,
                      const mdk_vm_export_index *inputs) {
  p->reference_count = count(r, 5);
  p->references = heap_table(r, p->reference_count, sizeof(*p->references), 0);
  for (uint32_t i = 0; i < p->reference_count && !r->failed; ++i) {
    mdk_vm_reference *ref = p->references + i;
    ref->kind = byte(r);
    if (ref->kind == 0) ref->function = word(r);
    else if (ref->kind == 1 && exports) {
      uint32_t module_size, name_size;
      const unsigned char *module = identity(r, &module_size);
      const unsigned char *name = identity(r, &name_size);
      uint32_t arity = word(r);
      if (r->failed) break;
      const mdk_vm_native_export *entry = mdk_vm_exports_find(exports, module, module_size, name, name_size);
      if (!entry)
        return reject_row(r, "unresolved native function", module, module_size, name, name_size);
      if (entry->global) return reject(r, "native export is a global value");
      if (entry->slots) return reject(r, "native export is a dictionary instance");
      if (entry->arity != arity) return reject(r, "native export arity mismatch");
      uint32_t takes;
      if (entry->closure ? !mdk_vm_native_closure(entry->closure, &takes) || takes != arity
                         : !entry->entry) return reject(r, "invalid native export");
      ref->native = entry->closure ? entry->closure
                                   : mdk_vm_native_new(p, arity, entry->entry, 0, NULL);
      if (!ref->native) return reject(r, "native closure allocation failed");
      ref->native_entry = mdk_vm_resolve_native_entry(exports->adapters, ref->native,
          entry->entry ? entry->entry : mdk_vm_native_closure_call);
    }
    else if (ref->kind == 2) {
      uint32_t length;
      const unsigned char *name = identity(r, &length);
      if (r->failed) break;
      ref->external = mdk_vm_extern_find(name, length);
      if (!ref->external) return reject(r, "unsupported runtime extern");
    } else if (ref->kind == 5 && (exports || inputs)) {
      /* An instance of the library or of an earlier session input: the
         template is the row's slot words. */
      uint32_t size;
      identity(r, &size);
      const unsigned char *key = identity(r, &size);
      uint32_t supers = word(r), requirements = word(r), slots = word(r);
      if (r->failed) break;
      const mdk_vm_native_export *row = exports ? mdk_vm_exports_find_instance(exports, key, size) : NULL;
      if (!row && inputs) row = mdk_vm_exports_find_instance(inputs, key, size);
      if (!row) return reject_key(r, "unresolved native instance", key, size);
      if (row->supers != supers || row->requirements != requirements || row->slot_count != slots)
        return reject_key(r, "native instance counts disagree with the reference", key, size);
      if ((uint64_t)supers + slots + requirements > UINT32_MAX)
        return reject(r, "dictionary field count overflow");
      mdk_vm_dictionary_template *t = heap_table(r, 1, sizeof(*t), 0);
      mdk_vm_word *closures = heap_table(r, slots, sizeof(*closures), 0);
      if (r->failed) break;
      for (uint32_t j = 0; j < slots; ++j) closures[j] = row->slots[j];
      ref->kind = 9;
      ref->dictionary = t;
      t->owner = p; t->reference = i;
      t->header = mdk_vm_dictionary_hash(key, size);
      t->key = key; t->key_size = size;
      t->method_count = slots; t->closures = closures; t->imported = 1;
      t->supers = supers; t->requirements = requirements;
    } else if (ref->kind == 9) {
      uint32_t size;
      identity(r, &size);
      const unsigned char *key = identity(r, &size);
      mdk_vm_dictionary_template *t = heap_table(r, 1, sizeof(*t), 0);
      if (r->failed) break;
      ref->dictionary = t;
      t->owner = p; t->reference = i;
      t->header = mdk_vm_dictionary_hash(key, size);
      t->key = key; t->key_size = size;
      t->method_count = count(r, 4);
      t->methods = heap_table(r, t->method_count, sizeof(*t->methods), 1);
      for (uint32_t j = 0; j < t->method_count && !r->failed; ++j) t->methods[j] = word(r);
      t->supers = word(r); t->requirements = word(r);
      if ((uint64_t)t->supers + t->method_count + t->requirements > UINT32_MAX)
        return reject(r, "dictionary field count overflow");
    } else if (ref->kind == 3 || ref->kind == 10) {
      uint32_t module_size, name_size;
      const unsigned char *module = identity(r, &module_size);
      const unsigned char *name = identity(r, &name_size);
      if (r->failed) break;
      if (ref->kind == 3) {
        ref->runtime_type = mdk_vm_builtin_type(module, module_size, name, name_size);
        if (!ref->runtime_type) return reject(r, "unsupported type identity");
      } else {
        ref->type_id = word(r); ref->type_name = name; ref->type_name_size = name_size;
        if (module_size != p->module_size || memcmp(module, p->module, module_size))
          return reject(r, "type definition has a foreign owner");
        if (!ref->type_id || ref->type_id >= MDK_RESERVED_BASE)
          return reject(r, "invalid planned type identity");
        if (module_size == 4 && !memcmp(module, "core", 4) &&
            (mdk_vm_builtin_type(module, module_size, name, name_size) ||
             (name_size == 4 && (!memcmp(name, "Bool", 4) || !memcmp(name, "List", 4)))))
          return reject(r, "runtime type cannot be redefined");
      }
    } else if (ref->kind == 4) {
      mdk_vm_constructor *constructor = heap_table(r, 1, sizeof(*constructor), 0);
      if (r->failed) break;
      ref->constructor = constructor;
      constructor->type_ref = word(r);
      constructor->name = identity(r, &constructor->name_size);
      constructor->ordinal = word(r);
      constructor->arity = word(r);
    } else if (ref->kind == 6) {
      mdk_vm_global *global = heap_table(r, 1, sizeof(*global), 0);
      if (r->failed) break;
      ref->global = global;
      global->name = identity(r, &global->name_size);
      ++p->global_count;
    } else if (ref->kind == 7 && (exports || inputs)) {
      uint32_t module_size, name_size;
      const unsigned char *module = identity(r, &module_size);
      const unsigned char *name = identity(r, &name_size);
      if (r->failed) break;
      const mdk_vm_native_export *binding = inputs
        ? mdk_vm_exports_find(inputs, module, module_size, name, name_size) : NULL;
      if (binding) {
        /* The caller lends its import rows for this load only. The scanned
           reference holds the frozen value for the entire program lifetime. */
        ref->native = *binding->global;
        ref->cell = &ref->native;
        continue;
      }
      if (!exports) return reject_row(r, "unresolved session global", module, module_size, name, name_size);
      const mdk_vm_native_export *entry = mdk_vm_exports_find(exports, module, module_size, name, name_size);
      if (!entry)
        return reject_row(r, "unresolved native global", module, module_size, name, name_size);
      if (!entry->global) return reject(r, "native export is not a global value");
      ref->cell = entry->global;
    } else return reject(r, "unsupported reference kind");
  }
  return !r->failed;
}

static int link_references(reader *r, mdk_vm_program *p) {
  for (uint32_t i = 0; i < p->reference_count; ++i)
    if (p->references[i].kind == 0) {
      if (p->references[i].function >= p->function_count)
        return reject(r, "function reference out of bounds");
      if (p->references[i].function == p->initializer)
        return reject(r, "initializer cannot be a function reference");
    }
  for (uint32_t i = 0; i < p->reference_count && !r->failed; ++i) {
    mdk_vm_constructor *constructor = p->references[i].constructor;
    if (constructor) {
      uint32_t type = constructor->type_ref;
      if (type >= p->reference_count ||
          (p->references[type].kind != 3 && p->references[type].kind != 10))
        return reject(r, "constructor type reference is invalid");
      if (p->references[type].kind == 10)
        constructor->header = (mdk_vm_word)p->references[type].type_id * MDK_TAG_SHIFT + constructor->ordinal;
      else if (!mdk_vm_link_constructor(p->references[type].runtime_type, constructor))
        return reject(r, "constructor metadata disagrees with runtime ABI");
      if (constructor->header == MDK_REF_TAG || constructor->header == MDK_TUPLE_TAG)
        return reject(r, "constructor header collides with reserved layout");
    }
    mdk_vm_dictionary_template *t = p->references[i].dictionary;
    if (!t || t->imported) continue;
    t->closures = heap_table(r, t->method_count, sizeof(*t->closures), 0);
    for (uint32_t j = 0; j < t->method_count && !r->failed; ++j) {
      uint32_t ref = t->methods[j];
      if (ref >= p->reference_count || p->references[ref].kind != 0)
        return reject(r, "dictionary method is not a bytecode function");
      uint32_t target = p->references[ref].function;
      if (p->functions[target].captures || !p->functions[target].arguments)
        return reject(r, "dictionary method needs a closed receiver function");
      t->closures[j] = mdk_vm_closure_new(p, target, NULL);
      if (!t->closures[j]) return reject(r, "dictionary method allocation failed");
    }
  }
  return !r->failed;
}

static int compare_header(const void *left, const void *right) {
  mdk_vm_word a = ((const mdk_vm_switch_arm *)left)->header;
  mdk_vm_word b = ((const mdk_vm_switch_arm *)right)->header;
  return (a > b) - (a < b);
}

static int compare_target(const void *left, const void *right) {
  uint32_t a = *(const uint32_t *)left, b = *(const uint32_t *)right;
  return (a > b) - (a < b);
}

static int link_constants(reader *r, mdk_vm_program *p) {
  for (uint32_t i = 0; i < p->constant_count; ++i)
    if (p->constants[i].kind == 5) {
      uint32_t ref = p->constants[i].reference;
      if (ref >= p->reference_count || p->references[ref].kind != 4)
        return reject(r, "constructor constant names a non-constructor");
    }
  for (uint32_t i = 0; i < p->constant_count && !r->failed; ++i) {
    mdk_vm_switch *table = p->constants[i].table;
    if (!table) continue;
    table->targets = heap_table(r, (size_t)table->count + 1, sizeof(*table->targets), 1);
    if (r->failed) break;
    table->targets[0] = table->fallback;
    for (uint32_t j = 0; j < table->count; ++j) {
      uint32_t key = table->arms[j].key;
      if (key >= p->constant_count || p->constants[key].kind != 5)
        return reject(r, "switch key is not a constructor constant");
      table->arms[j].header = p->references[p->constants[key].reference].constructor->header;
      table->targets[(size_t)j + 1] = table->arms[j].target;
    }
    if (table->count) qsort(table->arms, table->count, sizeof(*table->arms), compare_header);
    for (uint32_t j = 1; j < table->count; ++j)
      if (table->arms[j - 1].header == table->arms[j].header)
        return reject(r, "duplicate switch constructor");
    uint32_t options = 0;
    for (uint32_t j = 0; j < table->count; ++j)
      options += table->arms[j].header == MDK_TAG_SOME || table->arms[j].header == MDK_TAG_NONE;
    if (options && options != table->count)
      return reject(r, "switch names an Option constructor beside another type's");
    table->option = options != 0;
    qsort(table->targets, (size_t)table->count + 1, sizeof(*table->targets), compare_target);
    table->target_count = 1;
    for (size_t j = 1; j <= table->count; ++j)
      if (table->targets[j] != table->targets[table->target_count - 1])
        table->targets[table->target_count++] = table->targets[j];
  }
  return !r->failed;
}

static uint64_t name_hash(const unsigned char *name, size_t length) {
  uint64_t hash = UINT64_C(14695981039346656037);
  for (size_t i = 0; i < length; ++i) hash = (hash ^ name[i]) * UINT64_C(1099511628211);
  return hash;
}

static int unique_globals(reader *r, const mdk_vm_program *p) {
  if (!p->global_count) return 1;
  size_t capacity = 1;
  while (capacity < (size_t)p->global_count * 2) capacity *= 2;
  uint32_t *names = table(r, capacity, sizeof(*names));
  if (r->failed) return 0;
  for (uint32_t i = 0; i < p->reference_count && !r->failed; ++i) {
    const mdk_vm_global *global = p->references[i].global;
    if (!global) continue;
    size_t slot = (size_t)name_hash(global->name, global->name_size) & (capacity - 1);
    while (names[slot]) {
      const mdk_vm_global *other = p->references[names[slot] - 1].global;
      if (global->name_size == other->name_size && !memcmp(global->name, other->name, global->name_size)) {
        reject(r, "duplicate global identity"); break;
      }
      slot = (slot + 1) & (capacity - 1);
    }
    names[slot] = i + 1;
  }
  free(names);
  return !r->failed;
}

static int compare_instance(const void *left, const void *right) {
  const mdk_vm_instance *a = left, *b = right;
  if (a->header != b->header) return (a->header > b->header) - (a->header < b->header);
  int order = memcmp(a->key, b->key, a->key_size < b->key_size ? a->key_size : b->key_size);
  return order ? order : (a->key_size > b->key_size) - (a->key_size < b->key_size);
}

static int same_counts(const mdk_vm_instance *a, const mdk_vm_instance *b) {
  return a->supers == b->supers && a->requirements == b->requirements && a->slots == b->slots;
}

/* The instance table outlives the export index: a row's key is copied, a
   template's key already lives in the program image. One key may arrive as a
   template and as a row; its counts must agree. Keys sharing a header with
   equal counts merge; with differing counts the header is marked ambiguous.
   The same key twice must agree with its own earlier occurrence, wherever it
   sits in the header group (the sort puts equal keys next to each other). */
static int instance_table(reader *r, mdk_vm_program *p, const mdk_vm_export_index *exports) {
  size_t n = 0;
  for (uint32_t i = 0; i < p->reference_count; ++i) n += p->references[i].dictionary != NULL;
  for (size_t i = 0; exports && i < exports->count; ++i) n += exports->entries[i].slots != NULL;
  p->instances = heap_table(r, n, sizeof(*p->instances), 0);
  if (r->failed) return 0;
  for (uint32_t i = 0; i < p->reference_count; ++i) {
    const mdk_vm_dictionary_template *t = p->references[i].dictionary;
    if (t)
      p->instances[p->instance_count++] = (mdk_vm_instance){
        t->header, t->supers, t->requirements, t->method_count, t->key, t->key_size, 0};
  }
  for (size_t i = 0; exports && i < exports->count; ++i) {
    const mdk_vm_native_export *row = exports->entries + i;
    if (!row->slots) continue;
    size_t size = strlen(row->name);
    if (size > UINT32_MAX || !utf8((const unsigned char *)row->name, size, 1))
      return reject(r, "invalid native instance key");
    if ((uint64_t)row->supers + row->slot_count + row->requirements > UINT32_MAX)
      return reject(r, "dictionary field count overflow");
    unsigned char *key = heap_table(r, size, 1, 1);
    if (r->failed) return 0;
    memcpy(key, row->name, size);
    p->instances[p->instance_count++] = (mdk_vm_instance){
      mdk_vm_dictionary_hash(key, size), row->supers, row->requirements, row->slot_count,
      key, (uint32_t)size, 0};
  }
  if (n) qsort(p->instances, n, sizeof(*p->instances), compare_instance);
  size_t kept = 0;
  for (size_t i = 0; i < n; ++i) {
    mdk_vm_instance *a = p->instances + i, *b = kept ? p->instances + kept - 1 : NULL;
    const mdk_vm_instance *before = i ? a - 1 : NULL;
    if (before && before->header == a->header && !compare_instance(a, before) &&
        !same_counts(a, before))
      return reject(r, "dictionary instance counts disagree");
    if (b && b->header == a->header) {
      if (!same_counts(a, b)) b->ambiguous = 1;
      continue;
    }
    p->instances[kept++] = *a;
  }
  p->instance_count = kept;
  return 1;
}

static int functions(reader *r, mdk_vm_program *p) {
  p->function_count = count(r, 21);
  if (p->function_count > MDK_VM_CALL_SITE_FRAME) return reject(r, "too many bytecode functions");
  p->functions = heap_table(r, p->function_count, sizeof(*p->functions), 0);
  if (r->failed) return 0;
  size_t name_capacity = 1;
  while (name_capacity < (size_t)p->function_count * 2) name_capacity *= 2;
  uint32_t *names = table(r, name_capacity, sizeof(*names));
  for (uint32_t i = 0; i < p->function_count && !r->failed; ++i) {
    mdk_vm_function *f = p->functions + i;
    f->name = identity(r, &f->name_size);
    f->arguments = word(r);
    f->slots = word(r);
    f->captures = word(r);
    f->code = blob(r, &f->code_size);
    if (r->failed) break;
    if (f->arguments > f->slots || !f->code_size) {
      reject(r, "invalid function frame or empty code"); break;
    }
    size_t slot = (size_t)name_hash(f->name, f->name_size) & (name_capacity - 1);
    while (names[slot]) {
      const mdk_vm_function *other = p->functions + names[slot] - 1;
      if (other->name_size == f->name_size && !memcmp(other->name, f->name, f->name_size)) {
        reject(r, "duplicate function identity"); break;
      }
      slot = (slot + 1) & (name_capacity - 1);
    }
    names[slot] = i + 1;
  }
  free(names);
  return !r->failed;
}

int mdk_vm_opcode_supported(unsigned op) {
  const struct mdk_bc_shape *shape = mdk_bc_shape_at(op);
  return shape && shape->implemented;
}

static int operands(const mdk_vm_program *p, uint32_t owner, uint32_t at,
                    unsigned op, const uint32_t *args, mdk_vm_fault *fault) {
  const mdk_vm_function *f = p->functions + owner;
  const char *reason = NULL;
  switch (op) {
    case MDK_BC_EXTERN_CALL:
      if (args[0] >= p->reference_count || p->references[args[0]].kind != 2)
        reason = "reference is not a runtime extern";
      else if (args[1] != p->references[args[0]].external->arity)
        reason = "runtime extern arity mismatch";
      else if (args[2] >= p->site_count) reason = "source site out of bounds";
      break;
    case MDK_BC_GLOBAL_GET: case MDK_BC_GLOBAL_INIT:
      if (args[0] >= p->reference_count ||
          (p->references[args[0]].kind != 6 &&
           (op == MDK_BC_GLOBAL_INIT || p->references[args[0]].kind != 7)))
        reason = "reference is not a global definition";
      else if (op == MDK_BC_GLOBAL_INIT && owner != p->initializer)
        reason = "global write outside module initializer";
      break;
    case MDK_BC_MAKE_DICT:
      if (args[0] >= p->reference_count || p->references[args[0]].kind != 9)
        reason = "reference is not a dictionary template";
      else {
        const mdk_vm_dictionary_template *t = p->references[args[0]].dictionary;
        if (args[1] != (uint64_t)t->supers + t->requirements)
          reason = "dictionary witness count disagrees with template";
      }
      break;
    case MDK_BC_CONST: case MDK_BC_TEST_LITERAL:
      if (args[0] >= p->constant_count) reason = "constant index out of bounds";
      else if (p->constants[args[0]].kind > 4) reason = "constant is not a literal";
      break;
    case MDK_BC_CONSTRUCTOR: case MDK_BC_TEST_TAG: case MDK_BC_VARIANT_CHECK:
      if (args[0] >= p->constant_count || p->constants[args[0]].kind != 5)
        reason = "expected constructor constant";
      else if (op == MDK_BC_CONSTRUCTOR &&
          args[1] != p->references[p->constants[args[0]].reference].constructor->arity)
        reason = "constructor field count disagrees with metadata";
      else if (op == MDK_BC_VARIANT_CHECK && args[1] >= p->site_count)
        reason = "source site out of bounds";
      break;
    case MDK_BC_SWITCH_HEADER:
      if (args[0] >= p->constant_count || p->constants[args[0]].kind != 6)
        reason = "switch operand is not a switch table";
      break;
    case MDK_BC_LOAD_SLOT: case MDK_BC_STORE_SLOT:
      if (args[0] >= f->slots) reason = "slot index out of bounds";
      break;
    case MDK_BC_LOAD_CAPTURE:
      if (args[0] >= f->captures) reason = "capture index out of bounds";
      break;
    case MDK_BC_CLOSURE:
    case MDK_BC_CALL_PARTIAL: case MDK_BC_CALL_OVER:
    case MDK_BC_CALL_EXACT: case MDK_BC_TAIL_EXACT:
    case MDK_BC_CALL_EXACT_AT: case MDK_BC_TAIL_EXACT_AT: case MDK_BC_CALL_OVER_AT:
      if (args[0] >= p->reference_count) reason = "function reference out of bounds";
      else if ((op == MDK_BC_CALL_EXACT_AT || op == MDK_BC_TAIL_EXACT_AT || op == MDK_BC_CALL_OVER_AT) &&
               args[2] >= p->site_count) reason = "source site out of bounds";
      else if (p->references[args[0]].kind > 1) reason = "reference is not a callable function";
      else {
        const mdk_vm_reference *ref = p->references + args[0];
        uint32_t arity, captures;
        if (ref->kind == 1) {
          arity = (uint32_t)((const mdk_vm_word *)(uintptr_t)ref->native)[0];
          captures = 0;
        } else {
          arity = p->functions[ref->function].arguments;
          captures = p->functions[ref->function].captures;
        }
        if (op == MDK_BC_CLOSURE) {
          if (args[1] != captures) reason = "closure capture count disagrees with target";
        } else if (captures) reason = "direct call targets capturing function";
        else if (op == MDK_BC_CALL_PARTIAL || op == MDK_BC_CALL_OVER || op == MDK_BC_CALL_OVER_AT) {
          if (op == MDK_BC_CALL_PARTIAL ? args[1] >= arity : args[1] <= arity)
            reason = "call mode disagrees with target arity";
        } else if (args[1] != arity) reason = "call arity disagrees with target";
      }
      break;
    case MDK_BC_CALL_DYNAMIC_AT: case MDK_BC_TAIL_DYNAMIC_AT:
      if (args[1] >= p->site_count) reason = "source site out of bounds";
      break;
    case MDK_BC_MATCH_FAIL: case MDK_BC_LET_REFUTED: case MDK_BC_VARIANT_MISS:
    case MDK_BC_ARRAY_INDEX:
      if (args[0] >= p->site_count) reason = "source site out of bounds";
      break;
    case MDK_BC_ADD: case MDK_BC_SUB: case MDK_BC_MUL: case MDK_BC_DIV:
    case MDK_BC_REM: case MDK_BC_NEGATE:
      if (args[0] > MDK_BC_KIND_I64) reason = "unsupported arithmetic representation";
      break;
    case MDK_BC_ADD_CHECKED: case MDK_BC_SUB_CHECKED: case MDK_BC_MUL_CHECKED:
    case MDK_BC_DIV_CHECKED: case MDK_BC_REM_CHECKED: case MDK_BC_NEGATE_CHECKED:
      if (args[0] > MDK_BC_KIND_I64 || args[0] == MDK_BC_KIND_FLOAT)
        reason = "unsupported arithmetic representation";
      else if (args[1] >= p->site_count) reason = "source site out of bounds";
      break;
    case MDK_BC_EQ: case MDK_BC_NE:
      if (args[0] == MDK_BC_KIND_UNIT) break;
      /* fall through */
    case MDK_BC_LT: case MDK_BC_LE: case MDK_BC_GT: case MDK_BC_GE:
      if (args[0] > MDK_BC_KIND_I64 && args[0] != MDK_BC_KIND_CHAR &&
          args[0] != MDK_BC_KIND_BOOL && args[0] != MDK_BC_KIND_STRING)
        reason = "unsupported comparison representation";
      break;
    case MDK_BC_FLOAT_TO_INT:
      if (args[0] >= p->site_count) reason = "source site out of bounds";
      break;
    case MDK_BC_APPEND:
      if (args[0] != MDK_BC_KIND_STRING) reason = "unsupported append representation";
      break;
    default: break;
  }
  return reason ? mdk_vm_error(fault, owner, at, reason) : 1;
}

static int edge(uint32_t target, uint32_t height, const mdk_vm_function *f,
                uint32_t *heights, uint32_t *queue, size_t *tail,
                uint32_t owner, uint32_t at, mdk_vm_fault *fault) {
  if (target >= f->code_size || !f->layout[target])
    return mdk_vm_error(fault, owner, at, "target is not an instruction start");
  if (heights[target] == UINT32_MAX) {
    heights[target] = height;
    queue[(*tail)++] = target;
  } else if (heights[target] != height)
    return mdk_vm_error(fault, owner, at, "inconsistent stack height at join");
  return 1;
}

typedef struct {
  mdk_vm_unary_call *rows;
  size_t used, capacity;
} unary_call_table;

/* Only the load-slot instruction changes meaning. Its operand indexes the
   decoded call; each interior instruction keeps its original operands. */
static void specialize_unary_call(mdk_vm_program *p, unary_call_table *calls,
                                  unsigned char *load, const unsigned char *binary,
                                  unsigned binary_words, uint32_t target, uint32_t return_pc) {
  if (calls->used == calls->capacity) {
    size_t capacity = calls->capacity ? calls->capacity * 2 : 8;
    if (capacity <= calls->capacity || capacity > SIZE_MAX / sizeof(*calls->rows) ||
        calls->used > UINT32_MAX) return;
    size_t bytes = capacity * sizeof(*calls->rows);
    /* The constant is a tagged scalar. Its source, if any, belongs to p->sites. */
    void *rows = calls->rows ? GC_realloc(calls->rows, bytes) : GC_malloc_atomic(bytes);
    if (!rows) return;
    calls->rows = rows;
    calls->capacity = capacity;
  }
  uint32_t index = (uint32_t)calls->used++;
  calls->rows[index] = (mdk_vm_unary_call){
    .slot = mdk_vm_u32(load + 1), .constant = p->constants[mdk_vm_u32(load + 6)].value,
    .opcode = *binary, .source = binary_words == 2 ? &p->sites[mdk_vm_u32(binary + 5)] : NULL,
    .target = target, .return_pc = return_pc
  };
  *load = MDK_VM_SLOT_INT_CALL;
  for (unsigned i = 0; i < 4; ++i) load[1 + i] = (unsigned char)(index >> (8 * i));
}

/* Each marker names an original U64 producer. A branch to that byte offset
   can start execution there with ordinary boxed operands. */
static unsigned u64_producer(const unsigned char *code) {
  switch (*code) {
    case MDK_BC_ADD: return mdk_vm_u32(code + 1) == MDK_BC_KIND_U64 ? MDK_VM_U64_CHAIN_ADD : 0;
    case MDK_BC_SUB: return mdk_vm_u32(code + 1) == MDK_BC_KIND_U64 ? MDK_VM_U64_CHAIN_SUB : 0;
    case MDK_BC_MUL: return mdk_vm_u32(code + 1) == MDK_BC_KIND_U64 ? MDK_VM_U64_CHAIN_MUL : 0;
    case MDK_BC_U64_AND: return MDK_VM_U64_CHAIN_AND;
    case MDK_BC_U64_OR: return MDK_VM_U64_CHAIN_OR;
    case MDK_BC_U64_XOR: return MDK_VM_U64_CHAIN_XOR;
    case MDK_BC_U64_TRUNCATE: return MDK_VM_U64_CHAIN_TRUNCATE;
    case MDK_BC_U64_SHL: return MDK_VM_U64_CHAIN_SHL;
    case MDK_BC_U64_SHR: return MDK_VM_U64_CHAIN_SHR;
    default: return 0;
  }
}

static int u64_binary_producer(unsigned opcode) {
  return opcode >= MDK_VM_U64_CHAIN_ADD && opcode <= MDK_VM_U64_CHAIN_XOR;
}

/* After a binary producer the temporary load fits in the operand space just
   vacated. A unary truncate alone does not provide that stack word. */
static int u64_loaded_right(const unsigned char *code, uint32_t remaining) {
  if (remaining <= 5 || (*code != MDK_BC_CONST && *code != MDK_BC_LOAD_SLOT)) return 0;
  unsigned consumer = u64_producer(code + 5);
  return u64_binary_producer(consumer) ||
         consumer == MDK_VM_U64_CHAIN_SHL || consumer == MDK_VM_U64_CHAIN_SHR;
}

/* Keep every byte offset and instruction entry point. Branches into the
   middle of a sequence still execute the original constant or binary op. */
static void specialize_int_sequences(mdk_vm_program *p, const mdk_vm_function *f,
                                     unary_call_table *calls) {
  unsigned char *code = p->image + (f->code - p->image);
  unsigned previous = 0;
  uint32_t previous_at = 0;
  for (uint32_t at = 0; at < f->code_size;) {
    unsigned operands = (f->layout[at] - 1u) & 3u;
    unsigned producer = u64_producer(code + at);
    if (previous && (u64_binary_producer(producer) || code[at] == MDK_BC_U64_TO_INT ||
                     (previous != MDK_VM_U64_CHAIN_TRUNCATE &&
                      u64_loaded_right(code + at, f->code_size - at))))
      code[previous_at] = (unsigned char)previous;
    previous = producer;
    previous_at = at;
    if (f->code_size - at >= 15 && code[at] == MDK_BC_LOAD_SLOT && code[at + 5] == MDK_BC_CONST) {
      const unsigned char *binary = code + at + 10;
      if (*binary >= MDK_BC_ADD && *binary <= MDK_BC_GE &&
          mdk_vm_u32(binary + 1) == MDK_BC_KIND_INT &&
          (p->constants[mdk_vm_u32(code + at + 6)].value & 1)) {
        code[at] = MDK_VM_SLOT_CONST_INT;
        unsigned binary_words = (f->layout[at + 10] - 1u) & 3u;
        uint32_t next = at + 11 + 4 * binary_words;
        if (*binary >= MDK_BC_EQ && next < f->code_size && code[next] == MDK_BC_BRANCH_FALSE)
          code[at] = MDK_VM_SLOT_INT_BRANCH;
        else if (f->code_size - next >= 9 &&
                 (code[next] == MDK_BC_CALL_EXACT || code[next] == MDK_BC_CALL_EXACT_AT) &&
                 mdk_vm_u32(code + next + 5) == 1) {
          const mdk_vm_reference *ref = p->references + mdk_vm_u32(code + next + 1);
          if (ref->kind == 0 && p->functions[ref->function].slots == 1)
            specialize_unary_call(p, calls, code + at, binary, binary_words, ref->function,
                                  next + (code[next] == MDK_BC_CALL_EXACT_AT ? 13 : 9));
        }
      }
    }
    at += 1 + 4 * operands;
  }
}

static int int_binary(const unsigned char *code) {
  return *code >= MDK_BC_ADD && *code <= MDK_BC_GE && mdk_vm_u32(code + 1) == MDK_BC_KIND_INT;
}

static int branch_at(const mdk_vm_function *f, const unsigned char *code, uint32_t at) {
  return at < f->code_size && code[at] == MDK_BC_BRANCH_FALSE;
}

/* What the slot load at `at` and the instructions after it run as, or 0. */
static unsigned slot_sequence(const mdk_vm_program *p, const mdk_vm_function *f,
                              const unsigned char *code, uint32_t at) {
  uint32_t next = at + 5;
  if (next >= f->code_size) return 0;
  switch (code[next]) {
    case MDK_BC_STORE_SLOT: return MDK_VM_SLOT_MOVE;
    case MDK_BC_FIELD_GET:
      return next + 5 < f->code_size && code[next + 5] == MDK_BC_STORE_SLOT
        ? MDK_VM_SLOT_FIELD_STORE : MDK_VM_SLOT_FIELD;
    case MDK_BC_TEST_LITERAL:
      return (p->constants[mdk_vm_u32(code + next + 1)].value & 1) && branch_at(f, code, next + 5)
        ? MDK_VM_SLOT_TEST_BRANCH : 0;
    case MDK_BC_TEST_TAG: case MDK_BC_TEST_TUPLE:
      return branch_at(f, code, next + 5) ? MDK_VM_SLOT_TEST_BRANCH : 0;
    case MDK_BC_TEST_NIL: case MDK_BC_TEST_CONS: case MDK_BC_TEST_UNIT:
      return branch_at(f, code, next + 1) ? MDK_VM_SLOT_TEST_BRANCH : 0;
    case MDK_BC_LOAD_SLOT:
      return next + 5 < f->code_size && int_binary(code + next + 5) ? MDK_VM_SLOT_SLOT_INT : 0;
    default: return int_binary(code + next) ? MDK_VM_SLOT_INT_RIGHT : 0;
  }
}

/* A slot load and the instructions that consume its value run as one
   instruction, dispatched where the load was. As above, every byte offset,
   operand and entry point stays: only the load's opcode changes, so a branch
   into the sequence runs the original instructions. A load that a U64
   sequence reads as its right operand is followed by a U64 consumer, which
   is none of the consumers here, and so keeps its opcode.

   Two loads in a row run as one last, and only where the second starts no
   sequence of its own: running that one whole saves more. */
static void specialize_slot_sequences(mdk_vm_program *p, const mdk_vm_function *f) {
  unsigned char *code = p->image + (f->code - p->image);
  for (uint32_t at = 0; at < f->code_size; at += 1 + 4 * ((f->layout[at] - 1u) & 3u))
    if (code[at] == MDK_BC_LOAD_SLOT) {
      unsigned sequence = slot_sequence(p, f, code, at);
      if (sequence) code[at] = (unsigned char)sequence;
    }
  for (uint32_t at = 0; at < f->code_size; at += 1 + 4 * ((f->layout[at] - 1u) & 3u))
    if (code[at] == MDK_BC_LOAD_SLOT && at + 5 < f->code_size && code[at + 5] == MDK_BC_LOAD_SLOT)
      code[at] = MDK_VM_SLOT_PAIR;
}

/* Whether some path through the checked code reaches a return by instructions
   a leaf run gets past. A leaf run takes no jump back, so one backward pass
   settles every instruction; `finishes`, a word for each byte of the code, is
   scratch. */
static int leaf_finishes(const mdk_vm_program *p, const mdk_vm_function *f, uint32_t *finishes) {
  for (uint32_t at = f->code_size; at--;) {
    if (!f->layout[at]) continue;
    const struct mdk_bc_shape *shape = mdk_bc_shape_at(f->code[at]);
    uint32_t next = at + 1 + 4 * (uint32_t)shape->operands;
    uint32_t operand = shape->operands ? mdk_vm_u32(f->code + at + 1) : 0;
    finishes[at] = 0;
    if (!mdk_vm_leaf_instruction(p, f->code + at)) continue;
    switch (shape->flow) {
      case MDK_BC_FLOW_RETURN: finishes[at] = 1; break;
      case MDK_BC_FLOW_JUMP: finishes[at] = operand > at && finishes[operand]; break;
      case MDK_BC_FLOW_BRANCH:
        finishes[at] = (operand > at && finishes[operand]) || (next < f->code_size && finishes[next]);
        break;
      case MDK_BC_FLOW_NEXT: finishes[at] = next < f->code_size && finishes[next]; break;
      case MDK_BC_FLOW_DISPATCH: {
        const mdk_vm_switch *table = p->constants[operand].table;
        for (size_t j = 0; j < table->target_count; ++j)
          if (table->targets[j] > at && finishes[table->targets[j]]) finishes[at] = 1;
        break;
      }
      default: break;
    }
  }
  return f->code_size && finishes[0];
}

static int validate_function(mdk_vm_program *p, uint32_t owner, size_t *switch_budget, mdk_vm_fault *fault) {
  mdk_vm_function *f = p->functions + owner;
  mdk_vm_word previous = 0;
  int known_witness = 0;
  uint32_t instructions = 0;
  f->layout = GC_malloc_atomic(f->code_size);
  if (!f->layout) return mdk_vm_error(fault, owner, 0, "out of memory validating code");
  memset(f->layout, 0, f->code_size);
  for (uint32_t at = 0; at < f->code_size;) {
    unsigned op = f->code[at];
    const struct mdk_bc_shape *shape = mdk_bc_shape_at(op);
    if (!shape || !mdk_vm_opcode_supported(op))
      return mdk_vm_error(fault, owner, at, "unsupported opcode");
    if (shape->operands > 3 || (unsigned)shape->operands > (f->code_size - at - 1) / 4)
      return mdk_vm_error(fault, owner, at, "truncated instruction");
    uint32_t args[3] = {0, 0, 0};
    for (int i = 0; i < shape->operands; ++i) args[i] = mdk_vm_u32(f->code + at + 1 + 4 * i);
    if (!operands(p, owner, at, op, args, fault)) return 0;
    if (op == MDK_BC_MAKE_DICT && (!args[1] || (args[1] == 1 && known_witness))) {
      previous = mdk_vm_prepare_dictionary(p, p->references[args[0]].dictionary,
                                           args[1] ? &previous : NULL);
      known_witness = previous != 0;
    } else {
      previous = 0;
      known_witness = op == MDK_BC_NULL_DICT;
    }
    uint64_t pops = mdk_vm_stack_inputs(shape, f->code + at + 1);
    unsigned compact = pops < MDK_VM_WIDE_POPS ? (unsigned)pops : MDK_VM_WIDE_POPS;
    f->layout[at] = (unsigned char)(1 + (compact << 2) + (unsigned)shape->operands);
    ++instructions;
    at += 1 + 4 * (uint32_t)shape->operands;
  }
  for (uint32_t at = 0; at < f->code_size;) {
    const struct mdk_bc_shape *shape = mdk_bc_shape_at(f->code[at]);
    if (shape->flow == MDK_BC_FLOW_JUMP || shape->flow == MDK_BC_FLOW_BRANCH) {
      uint32_t target = mdk_vm_u32(f->code + at + 1);
      if (target >= f->code_size || !f->layout[target])
        return mdk_vm_error(fault, owner, at, "target is not an instruction start");
    }
    if (shape->flow == MDK_BC_FLOW_DISPATCH) {
      const mdk_vm_switch *table = p->constants[mdk_vm_u32(f->code + at + 1)].table;
      if (table->target_count > *switch_budget)
        return mdk_vm_error(fault, owner, at, "switch validation work limit exceeded");
      *switch_budget -= table->target_count;
      for (size_t j = 0; j < table->target_count; ++j)
        if (table->targets[j] >= f->code_size || !f->layout[table->targets[j]])
          return mdk_vm_error(fault, owner, at, "target is not an instruction start");
    }
    at += 1 + 4 * (uint32_t)shape->operands;
  }
  uint32_t *heights = malloc((size_t)f->code_size * sizeof(*heights));
  uint32_t *queue = malloc((size_t)instructions * sizeof(*queue));
  if (!heights || !queue) {
    free(heights); free(queue);
    return mdk_vm_error(fault, owner, 0, "out of memory validating control flow");
  }
  memset(heights, 0xff, (size_t)f->code_size * sizeof(*heights));
  size_t head = 0, tail = 1;
  heights[0] = 0; queue[0] = 0;
  int ok = 1;
  uint32_t deepest = 0;
  while (head < tail && ok) {
    uint32_t at = queue[head++], height = heights[at];
    const struct mdk_bc_shape *shape = mdk_bc_shape_at(f->code[at]);
    uint32_t next = at + 1 + 4 * (uint32_t)shape->operands;
    uint64_t pops = mdk_vm_stack_inputs(shape, f->code + at + 1);
    if (pops > height) {
      ok = mdk_vm_error(fault, owner, at, "operand stack underflow"); break;
    }
    uint64_t after = height - pops + (unsigned)shape->pushes;
    if (after >= UINT32_MAX) {
      ok = mdk_vm_error(fault, owner, at, "operand stack height overflow"); break;
    }
    if (after > deepest) deepest = (uint32_t)after;
    switch (shape->flow) {
      case MDK_BC_FLOW_RETURN: case MDK_BC_FLOW_TAIL:
        if (height != pops) ok = mdk_vm_error(fault, owner, at, "terminal instruction leaves operands");
        break;
      case MDK_BC_FLOW_TRAP: break;
      case MDK_BC_FLOW_DISPATCH: {
        const mdk_vm_switch *table = p->constants[mdk_vm_u32(f->code + at + 1)].table;
        if (table->target_count > *switch_budget) {
          ok = mdk_vm_error(fault, owner, at, "switch validation work limit exceeded"); break;
        }
        *switch_budget -= table->target_count;
        for (size_t j = 0; ok && j < table->target_count; ++j)
          ok = edge(table->targets[j], (uint32_t)after, f, heights, queue, &tail, owner, at, fault);
        break;
      }
      case MDK_BC_FLOW_JUMP:
        ok = edge(mdk_vm_u32(f->code + at + 1), (uint32_t)after, f, heights, queue, &tail, owner, at, fault);
        break;
      case MDK_BC_FLOW_BRANCH:
        ok = edge(mdk_vm_u32(f->code + at + 1), (uint32_t)after, f, heights, queue, &tail, owner, at, fault);
        if (!ok) break;
        /* fall through */
      case MDK_BC_FLOW_NEXT:
        ok = edge(next, (uint32_t)after, f, heights, queue, &tail, owner, at, fault);
        break;
      default: ok = mdk_vm_error(fault, owner, at, "unsupported instruction flow"); break;
    }
  }
  /* No loop and a step for the application: `tail` instructions at most. */
  if (ok && owner != p->initializer && (uint64_t)f->slots + 1 + deepest <= MDK_VM_LEAF_WORDS &&
      tail < UINT16_MAX && leaf_finishes(p, f, heights)) {
    f->leaf_words = (uint16_t)(f->slots + 1 + deepest);
    f->leaf_steps = (uint16_t)(tail + 1);
  }
  free(heights); free(queue);
  return ok;
}

void mdk_vm_program_destroy(mdk_vm_program *p) {
  if (!p || !p->root) return;
  mdk_vm_program **root = p->root;
  p->root = NULL;
  *root = NULL;
  GC_free(root);
}

static int site_file_order(const void *a, const void *b) {
  const struct mdk_site_file *left = a, *right = b;
  return (left->id > right->id) - (left->id < right->id);
}

/* The two header checks run before any reference is resolved, so an object of
   the wrong package is refused by its digest and not by a missing symbol. */
static void package_header(reader *r, mdk_vm_program *p, const mdk_vm_package *library) {
  const unsigned char *digest = NULL;
  uint32_t digest_size = 0;
  unsigned tag = byte(r);
  if (tag == 1) digest = identity(r, &digest_size);
  else if (tag != 0) reject(r, "invalid package tag");
  uint32_t n = count(r, 4);
  if (r->failed) return;
  if (!digest && n) { reject(r, "required modules without a package"); return; }
  const char *reason = NULL;
  if (library) reason = mdk_vm_package_check_digest(library, digest, digest_size);
  else if (digest) reason = mdk_vm_package_unsupplied(digest, digest_size);
  if (reason) { reject(r, reason); return; }
  p->library = library;
  p->needed = heap_table(r, n, sizeof(*p->needed), 1);
  for (uint32_t i = 0; i < n && !r->failed; ++i) {
    uint32_t size;
    const unsigned char *name = identity(r, &size);
    if (r->failed) return;
    reason = mdk_vm_package_find_module(library, name, size, p->needed + i);
    if (reason) reject(r, reason);
  }
  if (!r->failed && mdk_vm_package_repeat(library, p->needed, n)) reject(r, "duplicate required module");
  p->needed_count = n;
  if (!digest || r->failed) return;
  p->site_files.ranges = mdk_vm_package_sites(library);
  uint32_t files = count(r, 8);
  if (!files) return;
  struct mdk_site_file *rows = heap_table(r, files, sizeof(*rows), 0);
  for (uint32_t i = 0; i < files && !r->failed; ++i) {
    rows[i].id = word(r);
    rows[i].path = identity(r, &rows[i].size);
    if (r->failed) return;
    if (!rows[i].id || rows[i].id >= 1u << 16) reject(r, "site file id out of range");
    else if (mdk_binary_has_site_file(rows[i].id)) reject(r, "site file id is one of the binary's own");
  }
  if (r->failed) return;
  qsort(rows, files, sizeof(*rows), site_file_order);
  for (uint32_t i = 1; i < files; ++i)
    if (rows[i - 1].id == rows[i].id) { reject(r, "site file id repeated"); return; }
  p->site_files.count = files;
  p->site_files.rows = rows;
}

mdk_vm_program *mdk_vm_link_object(const void *bytes, size_t length,
                                   const mdk_vm_export_index *exports, const mdk_vm_package *library,
                                   const mdk_vm_export_index *inputs, mdk_vm_fault *fault) {
  if (fault) *fault = (mdk_vm_fault){NULL, UINT32_MAX, 0, 0};
  if (!bytes || length < 16 || !GC_is_init_called()) {
    mdk_vm_error(fault, UINT32_MAX, 0, "invalid input or collector not initialized");
    return NULL;
  }
  /* The VM's stores into cells call no write barrier. */
  mdk_gc_generational_off();
  mdk_vm_program *p = GC_malloc(sizeof(*p));
  if (!p) { mdk_vm_error(fault, UINT32_MAX, 0, "out of memory loading object"); return NULL; }
  memset(p, 0, sizeof(*p));
  p->initializer = UINT32_MAX;
  p->identity = &mdk_vm_program_identity;
  p->adapters = exports ? exports->adapters : NULL;
  p->root = GC_malloc_uncollectable(sizeof(*p->root));
  if (!p->root) {
    mdk_vm_error(fault, UINT32_MAX, 0, "out of memory rooting program"); return NULL;
  }
  *p->root = p;
  p->image = GC_malloc_atomic(length);
  if (!p->image) {
    mdk_vm_error(fault, UINT32_MAX, 0, "out of memory copying object");
    mdk_vm_program_destroy(p); return NULL;
  }
  memcpy(p->image, bytes, length);
  reader r = {p->image, length, 0, fault, 0};
  if (memcmp(p->image, "MDKB", 4)) reject(&r, "invalid object magic");
  r.at = 4;
  if (word(&r) != MDK_BCO_FORMAT_VERSION) reject(&r, "incompatible object format");
  if (word(&r) != MDK_BC_ISA_VERSION) reject(&r, "incompatible instruction set");
  if (word(&r) != MDK_ABI_VERSION) reject(&r, "incompatible native ABI");
  p->module = identity(&r, &p->module_size);
  if (!r.failed) package_header(&r, p, library);
  if (!r.failed) constants(&r, p);
  if (!r.failed) references(&r, p, exports, inputs);
  if (!r.failed) functions(&r, p);
  if (!r.failed) {
    p->site_count = count(&r, 1);
    p->sites = heap_table(&r, p->site_count, sizeof(*p->sites), 0);
    for (uint32_t i = 0; i < p->site_count && !r.failed; ++i) {
      unsigned kind = byte(&r);
      if (kind == 1) {
        uint32_t size;
        p->sites[i].file = (const char *)identity(&r, &size);
        p->sites[i].file_size = size;
        p->sites[i].line = word(&r);
        p->sites[i].column = word(&r);
        p->sites[i].end_line = word(&r);
        p->sites[i].end_column = word(&r);
        if (!r.failed && (!p->sites[i].line ||
            p->sites[i].end_line < p->sites[i].line ||
            (p->sites[i].end_line == p->sites[i].line &&
             p->sites[i].end_column < p->sites[i].column)))
          reject(&r, "source site needs an ordered positive range");
      } else if (kind != 0) reject(&r, "unknown source site tag");
    }
    p->site_files.object_count = p->site_count;
    p->site_files.object_sites = p->sites;
    unsigned has_initializer = byte(&r);
    if (has_initializer == 1) {
      p->initializer = word(&r);
      if (!r.failed && p->initializer >= p->function_count)
        reject(&r, "initializer function out of bounds");
    }
    else if (has_initializer != 0) reject(&r, "invalid initializer option");
    if (r.at != r.size) reject(&r, "trailing object bytes");
  }
  if (!r.failed && p->initializer != UINT32_MAX) {
    if (p->initializer >= p->function_count)
      reject(&r, "initializer function out of bounds");
    else if (p->functions[p->initializer].arguments || p->functions[p->initializer].captures)
      reject(&r, "initializer must be closed and nullary");
  }
  if (!r.failed && p->global_count && p->initializer == UINT32_MAX)
    reject(&r, "globals require a module initializer");
  if (!r.failed) unique_globals(&r, p);
  if (!r.failed) instance_table(&r, p, exports);
  if (!r.failed) link_references(&r, p);
  if (!r.failed) {
    const char *error = mdk_vm_constructor_registry(p);
    if (error) reject(&r, error);
  }
  if (!r.failed) link_constants(&r, p);
  size_t switch_budget = length > SIZE_MAX / 16 ? SIZE_MAX : length * 16;
  for (uint32_t i = 0; i < p->function_count && !r.failed; ++i)
    if (!validate_function(p, i, &switch_budget, fault)) r.failed = 1;
  if (r.failed) { mdk_vm_program_destroy(p); return NULL; }
  unary_call_table calls = {0};
  for (uint32_t i = 0; i < p->function_count; ++i) {
    specialize_int_sequences(p, &p->functions[i], &calls);
    specialize_slot_sequences(p, &p->functions[i]);
  }
  p->unary_calls = calls.rows;
  p->init_state = p->initializer == UINT32_MAX && !p->needed_count ? MDK_VM_READY : MDK_VM_LOADED;
  return p;
}

int mdk_vm_object_names_package(const void *bytes, size_t length) {
  reader r = {bytes, length, 0, NULL, 0};
  if (length < 4 || memcmp(bytes, "MDKB", 4)) return 0;
  r.at = 4;
  word(&r); word(&r); word(&r);
  uint32_t size;
  blob(&r, &size);
  return byte(&r) == 1 && !r.failed;
}

mdk_vm_program *mdk_vm_load(const void *bytes, size_t length, mdk_vm_fault *fault) {
  return mdk_vm_link_object(bytes, length, NULL, NULL, NULL, fault);
}

static mdk_vm_program *load_with_index(const void *bytes, size_t length,
                                       const mdk_vm_native_export *exports, size_t count,
                                       const mdk_vm_package *package, mdk_vm_fault *fault) {
  mdk_vm_export_index index;
  const char *reason = package ? mdk_vm_exports_package(&index, exports, count)
                              : mdk_vm_exports_init(&index, exports, count);
  if (reason) { mdk_vm_error(fault, UINT32_MAX, 0, reason); return NULL; }
  return mdk_vm_link_object(bytes, length, &index, package, NULL, fault);
}

mdk_vm_program *mdk_vm_load_with_exports(const void *bytes, size_t length,
                                        const mdk_vm_native_export *exports, size_t count,
                                        mdk_vm_fault *fault) {
  return load_with_index(bytes, length, exports, count, NULL, fault);
}

mdk_vm_program *mdk_vm_load_with_package(const void *bytes, size_t length,
                                        const mdk_vm_package *package, mdk_vm_fault *fault) {
  if (!package || !package->digest) {
    mdk_vm_error(fault, UINT32_MAX, 0, "invalid package");
    return NULL;
  }
  return load_with_index(bytes, length, package->exports, package->export_count, package, fault);
}
