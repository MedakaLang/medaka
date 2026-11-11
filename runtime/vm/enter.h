#ifndef MEDAKA_VM_ENTER_H
#define MEDAKA_VM_ENTER_H

long long mdk_vm_load_object(long long bytes, long long arguments);
long long mdk_vm_run_int(long long program, long long entry);

long long mdk_vm_run_scalar(long long program, long long entry, long long kind);

#endif
