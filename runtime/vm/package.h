#ifndef MEDAKA_VM_PACKAGE_H
#define MEDAKA_VM_PACKAGE_H

#include "exports.h"

/* A library compiled once and linked by many objects. `modules` lists its
   library modules in initialisation order; `init` is NULL for a module with no
   values. The digest is NUL-terminated and compared with the object's by bytes.
   `interface` is the package's interface text, byte for byte the `.mdkp` file,
   `interface_length` bytes long. The record, its tables and its init functions
   must outlive every program loaded against it. */
typedef struct { const char *name; void (*init)(void); } mdk_vm_package_module;
typedef struct {
  const char *digest;
  const mdk_vm_native_export *exports; size_t export_count;
  const mdk_vm_package_module *modules; size_t module_count;
  const char *interface; size_t interface_length;
} mdk_vm_package;

void mdk_register_package_sites(const void *exports, const struct mdk_package_site *, long long count);
const struct mdk_package_sites *mdk_vm_package_sites(const mdk_vm_package *);

/* Loads like mdk_vm_load_with_exports over `package->exports`, after checking
   that the object names this package's digest and that every module it needs is
   one of `package->modules`. Executes no code: mdk_vm_initialize runs the
   initialiser of each needed module, in the order the object lists them, once
   per process for the package, before the program's own initialiser. */
mdk_vm_program *mdk_vm_load_with_package(const void *, size_t, const mdk_vm_package *,
                                         mdk_vm_fault *);

/* A session shares the native package index across inputs. Closed objects can
   also join. The host owns the session handle and serializes load and close.
   The package must outlive the session and its loaded programs. Closing
   releases the index; previously loaded programs and closures remain usable. */
typedef struct mdk_vm_session mdk_vm_session;
mdk_vm_session *mdk_vm_session_open(const mdk_vm_package *, mdk_vm_fault *);
/* Each imported word is a checked result from a ready input. Its module is
   the source program's serialized identity. The host supplies the published
   binding name and keeps the inputs live while linking. */
typedef struct {
  const mdk_vm_program *source;
  const char *module, *name;
  mdk_vm_word value;
} mdk_vm_input_binding;

mdk_vm_program *mdk_vm_session_load(mdk_vm_session *, const void *, size_t,
                                    const mdk_vm_input_binding *, size_t, mdk_vm_fault *);
void mdk_vm_session_close(mdk_vm_session *);

/* Used by the loader and mdk_vm_initialize; not part of the embedding surface. */

/* NULL when the object's digest (NULL for none) is the package's, else a
   collector-managed refusal naming both digests. */
const char *mdk_vm_package_check_digest(const mdk_vm_package *, const unsigned char *digest,
                                        uint32_t size);
/* The refusal of a package-naming object loaded without a package. */
const char *mdk_vm_package_unsupplied(const unsigned char *digest, uint32_t size);
/* The index of the package module named `name`, or the refusal naming it. */
const char *mdk_vm_package_find_module(const mdk_vm_package *, const unsigned char *name,
                                       uint32_t size, uint32_t *index);
/* Nonzero when `indices` (indices into `package->modules`) names a module twice.
   The order is the object's own and is kept. */
int mdk_vm_package_repeat(const mdk_vm_package *, const uint32_t *indices, uint32_t count);
/* Nonzero when the object's header names a package (a digest), whether or not that
   package is the one a loader holds; zero for a malformed header. */
int mdk_vm_object_names_package(const void *, size_t);
/* Runs the initialiser of each needed module not yet run for this package. */
void mdk_vm_package_initialize(const mdk_vm_package *, const uint32_t *needed, uint32_t count);

#endif
