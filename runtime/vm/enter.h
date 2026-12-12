#ifndef MEDAKA_VM_ENTER_H
#define MEDAKA_VM_ENTER_H

long long mdk_vm_load_object(long long bytes, long long arguments);
/* The interface text of the package this binary links, `Some` of a String, or `None`
   when the binary carries no package. */
long long mdk_vm_package_interface(long long unit);
/* Session arguments and previously published results are retained by opaque
   handles. Reusing an input value never runs the earlier entry again. */
long long mdk_vm_open_session(long long arguments);
long long mdk_vm_load_input(long long session, long long bytes, long long bindings);
long long mdk_vm_run_value(long long program, long long entry);
long long mdk_vm_read_binding(long long program, long long reference);
long long mdk_vm_value_scalar(long long value, long long kind);
long long mdk_vm_run_int(long long program, long long entry);

long long mdk_vm_run_scalar(long long program, long long entry, long long kind);
/* Templates use the compiler's diagnostic serializer and trusted placeholder
   framing; ingress validates their native representations, not JSON syntax. */
long long mdk_vm_execute_reported(long long bytes, long long arguments, long long entry,
                                long long reports, long long fallback,
                                long long envelope, long long clean);

#endif
