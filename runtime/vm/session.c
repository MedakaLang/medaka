#include "session.h"
#include "value.h"
#include "dictionary.h"
#include <gc.h>
#include <stdlib.h>
#include <string.h>

/* An instance a ready input defined. The template and its slot closures belong
   to `source`, which the row keeps reachable; `module` and `key` are the
   NUL-terminated names a later load finds the row by. */
typedef struct {
  const mdk_vm_program *source;
  const mdk_vm_dictionary_template *layout;
  char *module, *key;
} session_instance;

struct mdk_vm_session {
  const mdk_vm_package *package;
  mdk_vm_export_index exports;
  mdk_vm_session **root;
  int closed;
  session_instance *instances; /* One row per key; a later input's row replaces an earlier one. */
  size_t instance_count, instance_capacity;
};

/* An instance row needs a slot pointer even when its interface has no method. */
static const mdk_vm_word no_slots;

mdk_vm_session *mdk_vm_session_managed(const mdk_vm_package *package, mdk_vm_fault *fault) {
  if (!GC_is_init_called() || (package && !package->digest)) {
    mdk_vm_error(fault, UINT32_MAX, 0, "invalid session package or collector not initialized");
    return NULL;
  }
  mdk_vm_session *session = GC_malloc(sizeof(*session));
  if (!session) {
    mdk_vm_error(fault, UINT32_MAX, 0, "could not allocate VM session");
    return NULL;
  }
  session->package = package;
  if (package) {
    const char *reason = mdk_vm_exports_managed(&session->exports, package->exports, package->export_count);
    if (reason) {
      mdk_vm_error(fault, UINT32_MAX, 0, reason);
      return NULL;
    }
  }
  return session;
}

mdk_vm_session *mdk_vm_session_open(const mdk_vm_package *package, mdk_vm_fault *fault) {
  mdk_vm_session *session = mdk_vm_session_managed(package, fault);
  if (!session) return NULL;
  session->root = GC_malloc_uncollectable(sizeof(*session->root));
  if (!session->root) {
    mdk_vm_error(fault, UINT32_MAX, 0, "out of memory rooting VM session");
    return NULL;
  }
  *session->root = session;
  return session;
}

/* The rows one load resolves its session references by: each value the host
   lends, then each instance the session's ready inputs defined. */
static const char *input_index(mdk_vm_export_index *index, const mdk_vm_session *session,
                               const mdk_vm_input_binding *inputs, size_t count) {
  size_t instances = session->instance_count;
  if (!count && !instances) return NULL;
  if ((count && !inputs) || count > SIZE_MAX / sizeof(mdk_vm_native_export) - instances)
    return "invalid session input table";
  mdk_vm_native_export *rows = calloc(count + instances, sizeof(*rows));
  if (!rows) return "could not allocate session input table";
  const char *reason = NULL;
  for (size_t i = 0; i < count; ++i) {
    const mdk_vm_input_binding *input = inputs + i;
    const mdk_vm_program *source = input->source;
    if (!source || source->session != session || source->init_state != MDK_VM_READY ||
        !input->module || strlen(input->module) != source->module_size ||
        memcmp(input->module, source->module, source->module_size) || !input->name || !*input->name) {
      reason = "invalid session input binding";
      break;
    }
    if (!(input->value & 1) && !mdk_vm_option_word(input->value) && !mdk_vm_cell(input->value, 1) &&
        !mdk_vm_dictionary(source, input->value)) {
      reason = "session input is not a value";
      break;
    }
    if (mdk_vm_exports_find(&session->exports, source->module, source->module_size,
                            (const unsigned char *)input->name, strlen(input->name))) {
      reason = "session input collides with native export";
      break;
    }
    rows[i] = (mdk_vm_native_export){.module = input->module, .name = input->name, .global = &input->value};
  }
  for (size_t i = 0; i < instances && !reason; ++i) {
    const session_instance *instance = session->instances + i;
    const mdk_vm_dictionary_template *layout = instance->layout;
    rows[count + i] = (mdk_vm_native_export){
      .module = instance->module, .name = instance->key,
      .slots = layout->method_count ? layout->closures : &no_slots,
      .supers = layout->supers, .requirements = layout->requirements,
      .slot_count = layout->method_count};
  }
  if (!reason) reason = mdk_vm_exports_init(index, rows, count + instances);
  free(rows);
  return reason;
}

mdk_vm_program *mdk_vm_session_load(mdk_vm_session *session, const void *bytes, size_t length,
                                    const mdk_vm_input_binding *inputs, size_t count, mdk_vm_fault *fault) {
  if (!session || session->closed) {
    mdk_vm_error(fault, UINT32_MAX, 0, "VM session is closed");
    return NULL;
  }
  mdk_vm_export_index bound = {0};
  const char *reason = input_index(&bound, session, inputs, count);
  if (reason) { mdk_vm_error(fault, UINT32_MAX, 0, reason); return NULL; }
  int linked = session->package && bytes && mdk_vm_object_names_package(bytes, length);
  mdk_vm_program *program = mdk_vm_link_object(bytes, length, linked ? &session->exports : NULL,
    linked ? session->package : NULL, bound.count ? &bound : NULL, fault);
  /* The temporary index points at words inside the caller's rows. Its malloc
     storage cannot keep a collector-managed input array live during decoding. */
  GC_reachable_here(inputs);
  mdk_vm_exports_destroy(&bound);
  if (program) program->session = session;
  return program;
}

static char *terminated(const unsigned char *bytes, size_t size) {
  char *text = GC_malloc_atomic(size + 1);
  if (!text) return NULL;
  memcpy(text, bytes, size);
  text[size] = 0;
  return text;
}

const char *mdk_vm_session_publish(mdk_vm_session *session, const mdk_vm_program *program) {
  if (!session || session->closed || !program || program->session != session ||
      program->init_state != MDK_VM_READY) return "invalid session input";
  for (uint32_t i = 0; i < program->reference_count; ++i) {
    const mdk_vm_dictionary_template *layout =
      program->references[i].kind == 9 ? program->references[i].dictionary : NULL;
    if (!layout || layout->imported) continue;
    size_t at = 0;
    while (at < session->instance_count &&
           (strlen(session->instances[at].key) != layout->key_size ||
            memcmp(session->instances[at].key, layout->key, layout->key_size))) ++at;
    if (at == session->instance_capacity) {
      size_t capacity = at ? 2 * at : 8;
      session_instance *grown = GC_malloc(capacity * sizeof(*grown));
      if (!grown) return "could not allocate session instance table";
      if (at) memcpy(grown, session->instances, at * sizeof(*grown));
      session->instances = grown;
      session->instance_capacity = capacity;
    }
    char *module = terminated(program->module, program->module_size);
    char *key = terminated(layout->key, layout->key_size);
    if (!module || !key) return "could not allocate session instance name";
    session->instances[at] = (session_instance){program, layout, module, key};
    if (at == session->instance_count) ++session->instance_count;
  }
  return NULL;
}

void mdk_vm_session_close(mdk_vm_session *session) {
  if (!session || session->closed) return;
  session->closed = 1;
  session->exports = (mdk_vm_export_index){0};
  session->package = NULL;
  session->instances = NULL;
  session->instance_count = session->instance_capacity = 0;
  if (session->root) GC_free(session->root);
  session->root = NULL;
}
