; Hand-authored ABI feasibility probe. Not output from the Medaka compiler.
target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128-ni:1"
target triple = "x86_64-pc-linux-gnu"
%Leaf = type { i64, i64 }
%Pair = type { i64, ptr addrspace(1), ptr addrspace(1) }

declare noalias align 8 ptr addrspace(1) @allocate(i64) allockind("alloc,uninitialized") allocsize(0) "alloc-family"="pilot"
declare void @poll()
declare void @observe(ptr addrspace(1)) "gc-leaf-function"
declare i64 @opaque_word(i64) "gc-leaf-function"

define internal ptr addrspace(1) @leaf(i64 %n) gc "statepoint-example" {
  %p = call ptr addrspace(1) @allocate(i64 16)
  store i64 0, ptr addrspace(1) %p
  %f = getelementptr %Leaf, ptr addrspace(1) %p, i32 0, i32 1
  store i64 %n, ptr addrspace(1) %f
  ret ptr addrspace(1) %p
}

define internal ptr addrspace(1) @pair(ptr addrspace(1) %a, ptr addrspace(1) %b) gc "statepoint-example" {
  %p = call ptr addrspace(1) @allocate(i64 24)
  store i64 1, ptr addrspace(1) %p
  %left = getelementptr %Pair, ptr addrspace(1) %p, i32 0, i32 1
  store ptr addrspace(1) %a, ptr addrspace(1) %left
  %right = getelementptr %Pair, ptr addrspace(1) %p, i32 0, i32 2
  store ptr addrspace(1) %b, ptr addrspace(1) %right
  ret ptr addrspace(1) %p
}

define internal ptr addrspace(1) @choose(i1 %flag, ptr addrspace(1) %old) gc "statepoint-example" {
  br i1 %flag, label %yes, label %no
yes:
  %a = call ptr addrspace(1) @leaf(i64 181)
  %p = call ptr addrspace(1) @pair(ptr addrspace(1) %old, ptr addrspace(1) %a)
  %l = getelementptr %Pair, ptr addrspace(1) %p, i32 0, i32 1
  %v = load ptr addrspace(1), ptr addrspace(1) %l
  br label %done
no:
  %b = call ptr addrspace(1) @leaf(i64 161)
  %q = call ptr addrspace(1) @pair(ptr addrspace(1) %b, ptr addrspace(1) %old)
  %r = getelementptr %Pair, ptr addrspace(1) %q, i32 0, i32 2
  %w = load ptr addrspace(1), ptr addrspace(1) %r
  br label %done
done:
  %result = phi ptr addrspace(1) [ %v, %yes ], [ %w, %no ]
  ret ptr addrspace(1) %result
}

define internal i64 @score(ptr addrspace(1) %p) gc "statepoint-example" {
  %l = getelementptr %Pair, ptr addrspace(1) %p, i32 0, i32 1
  %a = load ptr addrspace(1), ptr addrspace(1) %l
  %r = getelementptr %Pair, ptr addrspace(1) %p, i32 0, i32 2
  %b = load ptr addrspace(1), ptr addrspace(1) %r
  %af = getelementptr %Leaf, ptr addrspace(1) %a, i32 0, i32 1
  %an = load i64, ptr addrspace(1) %af
  %bf = getelementptr %Leaf, ptr addrspace(1) %b, i32 0, i32 1
  %bn = load i64, ptr addrspace(1) %bf
  %sum = add i64 %an, %bn
  %tagged = sub i64 %sum, 1
  ret i64 %tagged
}

define i64 @kernel(i64 %n) gc "statepoint-example" {
  %first = call ptr addrspace(1) @leaf(i64 %n)
  %flag = icmp slt i64 %n, 201
  %second = call ptr addrspace(1) @choose(i1 %flag, ptr addrspace(1) %first)
  %flag2 = icmp sgt i64 %n, 201
  %third = call ptr addrspace(1) @choose(i1 %flag2, ptr addrspace(1) %first)
  %two = call ptr addrspace(1) @leaf(i64 5)
  %p = call ptr addrspace(1) @pair(ptr addrspace(1) %second, ptr addrspace(1) %two)
  %x = call i64 @score(ptr addrspace(1) %p)
  %t = getelementptr %Leaf, ptr addrspace(1) %third, i32 0, i32 1
  %y = load i64, ptr addrspace(1) %t
  %sum = add i64 %x, %y
  %tagged = sub i64 %sum, 1
  ret i64 %tagged
}

; A record must survive an opaque potential collection.
define i64 @live(i64 %n) gc "statepoint-example" {
  %p = call ptr addrspace(1) @leaf(i64 %n)
  call void @observe(ptr addrspace(1) %p)
  call void @poll()
  %f = getelementptr %Leaf, ptr addrspace(1) %p, i32 0, i32 1
  %v = load i64, ptr addrspace(1) %f
  ret i64 %v
}

define i64 @graph(i64 %n) gc "statepoint-example" {
  %a = call ptr addrspace(1) @leaf(i64 %n)
  %b = call ptr addrspace(1) @leaf(i64 5)
  %p = call ptr addrspace(1) @pair(ptr addrspace(1) %a, ptr addrspace(1) %b)
  call void @observe(ptr addrspace(1) %p)
  call void @poll()
  %v = call i64 @score(ptr addrspace(1) %p)
  ret i64 %v
}

define i64 @branch(i64 %n) gc "statepoint-example" {
  %flag = icmp ult i64 %n, 257
  br i1 %flag, label %yes, label %no
yes:
  %a = call ptr addrspace(1) @leaf(i64 %n)
  br label %join
no:
  %b = call ptr addrspace(1) @leaf_next(i64 %n)
  br label %join
join:
  %p = phi ptr addrspace(1) [%a, %yes], [%b, %no]
  call void @observe(ptr addrspace(1) %p)
  call void @poll()
  %f = getelementptr %Leaf, ptr addrspace(1) %p, i32 0, i32 1
  %v = load i64, ptr addrspace(1) %f
  ret i64 %v
}

define internal ptr addrspace(1) @leaf_next(i64 %n) gc "statepoint-example" {
  %next = add i64 %n, 2
  %p = call ptr addrspace(1) @leaf(i64 %next)
  ret ptr addrspace(1) %p
}

; A call boundary whose reference identity survives in LLVM's type.
define internal ptr addrspace(1) @reference_id(ptr addrspace(1) %p) noinline gc "statepoint-example" {
  call void @observe(ptr addrspace(1) %p)
  call void @poll()
  ret ptr addrspace(1) %p
}
define i64 @reference_boundary(i64 %n) gc "statepoint-example" {
  %p = call ptr addrspace(1) @leaf(i64 %n)
  %q = call ptr addrspace(1) @reference_id(ptr addrspace(1) %p)
  %f = getelementptr %Leaf, ptr addrspace(1) %q, i32 0, i32 1
  %v = load i64, ptr addrspace(1) %f
  ret i64 %v
}

; Deliberately broken control: an opaque i64 ABI loses managed identity.
define i64 @erased_boundary(i64 %n) gc "statepoint-example" {
  %p = call ptr addrspace(1) @leaf(i64 %n)
  %bits = ptrtoint ptr addrspace(1) %p to i64
  %word = call i64 @opaque_word(i64 %bits)
  call void @poll()
  %q = inttoptr i64 %word to ptr addrspace(1)
  %f = getelementptr %Leaf, ptr addrspace(1) %q, i32 0, i32 1
  %v = load i64, ptr addrspace(1) %f
  ret i64 %v
}
