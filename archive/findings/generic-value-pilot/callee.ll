target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128-ni:1"
target triple = "x86_64-pc-linux-gnu"
declare void @poll()
define ptr addrspace(1) @generic_id(ptr addrspace(1) %v) noinline gc "statepoint-example" {
  call void @poll()
  ret ptr addrspace(1) %v
}
define i64 @scalar_id(i64 %v) noinline gc "statepoint-example" {
  call void @poll()
  ret i64 %v
}
