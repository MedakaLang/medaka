#include "session.h"
#include "value.h"
#include "dictionary.h"
#include <gc.h>
#include <stdlib.h>
#include <string.h>

struct mdk_vm_session {
  const mdk_vm_package *package;
  mdk_vm_export_index exports;
  mdk_vm_session **root;
  int closed;
};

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

static const char *input_index(mdk_vm_export_index *index, const mdk_vm_session *session,
                               const mdk_vm_input_binding *inputs, size_t count) {
  if (!count) return NULL;
  if (!inputs || count > SIZE_MAX / sizeof(mdk_vm_native_export)) return "invalid session input table";
  mdk_vm_native_export *rows = calloc(count, sizeof(*rows));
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
    if (!(input->value & 1) && !mdk_vm_cell(input->value, 1) && !mdk_vm_dictionary(source, input->value)) {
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
  if (!reason) reason = mdk_vm_exports_init(index, rows, count);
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
    linked ? session->package : NULL, count ? &bound : NULL, fault);
  /* The temporary index points at words inside the caller's rows. Its malloc
     storage cannot keep a collector-managed input array live during decoding. */
  GC_reachable_here(inputs);
  mdk_vm_exports_destroy(&bound);
  if (program) program->session = session;
  return program;
}

void mdk_vm_session_close(mdk_vm_session *session) {
  if (!session || session->closed) return;
  session->closed = 1;
  session->exports = (mdk_vm_export_index){0};
  session->package = NULL;
  if (session->root) GC_free(session->root);
  session->root = NULL;
}
