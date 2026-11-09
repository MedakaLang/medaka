; Candidate generic ABI: odd immediates or exact managed bases in address space 1.
; Hand-authored feasibility probe, not compiler output or a portable ABI guarantee.
target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128-ni:1"
target triple = "x86_64-pc-linux-gnu"
declare noalias align 8 ptr addrspace(1) @allocate(i64) allockind("alloc,uninitialized") allocsize(0) "alloc-family"="pilot"
declare void @poll()

define internal ptr addrspace(1) @leaf(i64 %n) gc "statepoint-example" {
  %p = call ptr addrspace(1) @allocate(i64 16)
  store i64 0, ptr addrspace(1) %p
  %slot = getelementptr i8, ptr addrspace(1) %p, i64 8
  store i64 %n, ptr addrspace(1) %slot
  ret ptr addrspace(1) %p
}

declare ptr addrspace(1) @generic_id(ptr addrspace(1) %v)

declare i64 @scalar_id(i64 %v)

define internal i64 @decode(ptr addrspace(1) %v) gc "statepoint-example" {
  %bits = ptrtoint ptr addrspace(1) %v to i64
  %tag = and i64 %bits, 1
  %immediate = icmp ne i64 %tag, 0
  br i1 %immediate, label %scalar, label %object
scalar:
  ret i64 %bits
object:
  %slot = getelementptr i8, ptr addrspace(1) %v, i64 8
  %n = load i64, ptr addrspace(1) %slot
  ret i64 %n
}

define i64 @scalar(i64 %n) gc "statepoint-example" {
  %v = call i64 @scalar_id(i64 %n)
  ret i64 %v
}

define i64 @immediate(i64 %n) gc "statepoint-example" {
  %p = inttoptr i64 %n to ptr addrspace(1)
  %v = call ptr addrspace(1) @generic_id(ptr addrspace(1) %p)
  %bits = ptrtoint ptr addrspace(1) %v to i64
  ret i64 %bits
}

define i64 @mixed(i64 %n) gc "statepoint-example" {
  %tag = and i64 %n, 2
  %flag = icmp eq i64 %tag, 0
  br i1 %flag, label %scalar, label %object
scalar:
  %p = inttoptr i64 %n to ptr addrspace(1)
  br label %join
object:
  %q = call ptr addrspace(1) @leaf(i64 %n)
  br label %join
join:
  %value = phi ptr addrspace(1) [ %p, %scalar ], [ %q, %object ]
  %v = call ptr addrspace(1) @generic_id(ptr addrspace(1) %value)
  %n2 = call i64 @decode(ptr addrspace(1) %v)
  ret i64 %n2
}

define internal ptr addrspace(1) @box(ptr addrspace(1) %value) gc "statepoint-example" {
  %b = call ptr addrspace(1) @allocate(i64 16)
  store i64 1, ptr addrspace(1) %b
  %slot = getelementptr i8, ptr addrspace(1) %b, i64 8
  store ptr addrspace(1) %value, ptr addrspace(1) %slot
  ret ptr addrspace(1) %b
}

define i64 @field(i64 %n) gc "statepoint-example" {
  %tag = and i64 %n, 2
  %flag = icmp eq i64 %tag, 0
  br i1 %flag, label %scalar, label %object
scalar:
  %p = inttoptr i64 %n to ptr addrspace(1)
  br label %join
object:
  %q = call ptr addrspace(1) @leaf(i64 %n)
  br label %join
join:
  %value = phi ptr addrspace(1) [ %p, %scalar ], [ %q, %object ]
  %b = call ptr addrspace(1) @box(ptr addrspace(1) %value)
  %moved = call ptr addrspace(1) @generic_id(ptr addrspace(1) %b)
  %slot = getelementptr i8, ptr addrspace(1) %moved, i64 8
  %v = load ptr addrspace(1), ptr addrspace(1) %slot
  %moved2 = call ptr addrspace(1) @generic_id(ptr addrspace(1) %v)
  %n2 = call i64 @decode(ptr addrspace(1) %moved2)
  ret i64 %n2
}

; Allocation elimination control with no opaque call or forced collection.
define i64 @eliminate(i64 %n) gc "statepoint-example" {
  %p = inttoptr i64 %n to ptr addrspace(1)
  %b = call ptr addrspace(1) @box(ptr addrspace(1) %p)
  %slot = getelementptr i8, ptr addrspace(1) %b, i64 8
  %v = load ptr addrspace(1), ptr addrspace(1) %slot
  %bits = ptrtoint ptr addrspace(1) %v to i64
  ret i64 %bits
}
