target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128-ni:1"
target triple = "x86_64-pc-linux-gnu"
declare ptr addrspace(1) @callee(ptr addrspace(1), i64)
define ptr addrspace(1) @forward(ptr addrspace(1) %v, i64 %n) gc "statepoint-example" {
  %r = musttail call ptr addrspace(1) @callee(ptr addrspace(1) %v, i64 %n)
  ret ptr addrspace(1) %r
}
