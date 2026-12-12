#ifndef MEDAKA_VM_SESSION_H
#define MEDAKA_VM_SESSION_H

#include "package.h"

/* A language-level opaque handle owns reachability directly. */
mdk_vm_session *mdk_vm_session_managed(const mdk_vm_package *, mdk_vm_fault *);

/* Lends each instance the ready input `program` defined to the session's later
   loads, which name it by its key. NULL, or the refusal. */
const char *mdk_vm_session_publish(mdk_vm_session *, const mdk_vm_program *);

/* Internal decoder shared by ordinary loads and session inputs. Both
   validated indices are borrowed only during linking. */
mdk_vm_program *mdk_vm_link_object(const void *, size_t, const mdk_vm_export_index *,
                                   const mdk_vm_package *, const mdk_vm_export_index *, mdk_vm_fault *);

#endif
