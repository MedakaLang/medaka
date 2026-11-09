"""Hand-authored LLVM fixtures; no Medaka compiler output is rewritten."""

HEADER = '''target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128-ni:1"
target triple = "x86_64-pc-linux-gnu"
'''


def modules(shape, kind, marker):
    ty = 'i64' if kind == 'scalar' else 'ptr addrspace(1)'
    indirect = shape == 'indirect'
    extra = ', ptr %fn' if indirect else ''
    signature = f'{ty} %v, i64 %n{extra}'
    names = ['worker', 'other'] if shape == 'mutual' else ['worker']
    result = {}
    for name in names:
        target = '%fn' if indirect else '@' + ('other' if name == 'worker' and shape == 'mutual' else 'worker')
        declaration = f'declare {ty} {target}({signature})\n' if shape == 'mutual' else ''
        call_marker = {'auto': '', 'musttail': 'musttail ', 'non-tail': 'notail '}[marker]
        continuation = '  call void @post_step() #0\n' if marker == 'non-tail' else ''
        result[name] = HEADER + declaration + f'''
declare void @poll()
declare void @post_step() #0
define {ty} @{name}({signature}) noinline gc "statepoint-example" {{
entry:
  call void @poll()
  %done = icmp eq i64 %n, 0
  br i1 %done, label %finish, label %again
finish:
  ret {ty} %v
again:
  %next = sub i64 %n, 1
  %r = {call_marker}call {ty} {target}({ty} %v, i64 %next{extra})
{continuation}  ret {ty} %r
}}
attributes #0 = {{ "gc-leaf-function" }}
'''
    if kind == 'scalar':
        value = ''
        argument = 'i64 3'
        decode = '  %bits = add i64 %r, 0\n'
    else:
        value = '''
  %mode = load i32, ptr @heap_mode
  %is_heap = icmp ne i32 %mode, 0
  br i1 %is_heap, label %object, label %immediate
object:
  %obj = call ptr addrspace(1) @allocate(i64 16)
  store i64 0, ptr addrspace(1) %obj
  %obj_slot = getelementptr i8, ptr addrspace(1) %obj, i64 8
  store i64 3, ptr addrspace(1) %obj_slot
  br label %join
immediate:
  br label %join
join:
  %v = phi ptr addrspace(1) [ %obj, %object ], [ inttoptr (i64 3 to ptr addrspace(1)), %immediate ]
'''
        argument = 'ptr addrspace(1) %v'
        decode = '''
  %raw = ptrtoint ptr addrspace(1) %r to i64
  %tag = and i64 %raw, 1
  %is_immediate = icmp ne i64 %tag, 0
  br i1 %is_immediate, label %unboxed, label %boxed
unboxed:
  br label %decoded
boxed:
  %r_slot = getelementptr i8, ptr addrspace(1) %r, i64 8
  %payload = load i64, ptr addrspace(1) %r_slot
  br label %decoded
decoded:
  %bits = phi i64 [ %raw, %unboxed ], [ %payload, %boxed ]
'''
    get_target = '  %fn = call ptr @target() #0\n' if indirect else ''
    entry_target = '%fn' if indirect else '@worker'
    result['entry'] = HEADER + f'''
@heap_mode = external global i32
declare noalias align 8 ptr addrspace(1) @allocate(i64) allockind("alloc,uninitialized") allocsize(0) "alloc-family"="pilot"
declare ptr addrspace(1) @identity(ptr addrspace(1)) #0
declare ptr @target() #0
declare {ty} @worker({signature})
define i64 @entry(i64 %n) gc "statepoint-example" {{
start:
  %keep = call ptr addrspace(1) @allocate(i64 16)
  store i64 0, ptr addrspace(1) %keep
  %keep_slot = getelementptr i8, ptr addrspace(1) %keep, i64 8
  store i64 17, ptr addrspace(1) %keep_slot
  %opaque_keep = call ptr addrspace(1) @identity(ptr addrspace(1) %keep) #0
{value}{get_target}  %r = call {ty} {entry_target}({argument}, i64 %n{extra})
{decode}  %saved_slot = getelementptr i8, ptr addrspace(1) %opaque_keep, i64 8
  %saved = load i64, ptr addrspace(1) %saved_slot
  %answer = add i64 %bits, %saved
  ret i64 %answer
}}
attributes #0 = {{ "gc-leaf-function" }}
'''
    return result
