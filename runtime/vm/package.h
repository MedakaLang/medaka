#ifndef MEDAKA_VM_PACKAGE_H
#define MEDAKA_VM_PACKAGE_H

#include "exports.h"

/* A library compiled once and linked by many objects. `modules` lists its
   library modules in initialisation order; `init` is NULL for a module with no
   values. The digest is NUL-terminated and compared with the object's by bytes.
   `interface` is the package's interface text, byte for byte the `.mdkp` file,
   `interface_length` bytes long. `site_files` is the cell the package's
   `mdk_site_files` names (the NULL-terminated table of source paths the runtime
   prints trap locations from), writable so a loader can replace the table; NULL
   for a record with no table. The record, its tables and its init functions must
   outlive every program loaded against it. */
typedef struct { const char *name; void (*init)(void); } mdk_vm_package_module;
typedef struct {
  const char *digest;
  const mdk_vm_native_export *exports; size_t export_count;
  const mdk_vm_package_module *modules; size_t module_count;
  const char *interface; size_t interface_length;
  const char *const **site_files;
} mdk_vm_package;

/* Loads like mdk_vm_load_with_exports over `package->exports`, after checking
   that the object names this package's digest and that every module it needs is
   one of `package->modules`. Executes no code: mdk_vm_initialize runs the
   initialiser of each needed module, in the order the object lists them, once
   per process for the package, before the program's own initialiser. */
mdk_vm_program *mdk_vm_load_with_package(const void *, size_t, const mdk_vm_package *,
                                         mdk_vm_fault *);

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
