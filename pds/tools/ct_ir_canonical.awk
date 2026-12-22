# Canonicalizes a `medaka build --keep-ir` module for the constant-time gates
# (constant_time_reductions.sh, constant_time_public_key.sh,
# constant_time_signing.sh), so a located array read is the same operation as
# the plain one they audit.
#
# A located `xs[i]` on an Array calls the Index impl's body
# `mdk_core__arrayIndexAt(site, xs, i)` straight, where the impl itself,
# `mdk_impl_Array_index(xs, i)`, forwards to it with site 0 (tagged 1). The site
# is a compile-time packed source location. This rewrite admits it only as an
# integer literal at every call site, and only if the body uses it for nothing
# but the out-of-range trap call (`ashr` to untag, then `@mdk_oob_at_at`). A
# literal on an abort path is public data, so stripping it changes no claim.
# Then:
#   - each `call i64 @mdk_core__arrayIndexAt(i64 <literal>, ` becomes
#     `call i64 @mdk_impl_Array_index(`;
#   - the forwarding impl definition is dropped;
#   - the body is renamed `mdk_impl_Array_index`, so callers and closures
#     reach one definition with the impl's control shape.
# Anything else (a register site, a site used by a branch or a load, a changed
# forwarder) exits 1, and the build wrapper fails the gate.
# The List and String twins are left alone: no audited helper reads one, and a
# helper that began to would move its pinned shape.
#
# First, every `define internal` becomes `define`. A whole-program build gives
# each function internal linkage; the gates audit control shape and call
# graphs, which linkage and calling convention do not change, so their patterns name a define the
# same way whatever its linkage. The linked-symbol and disassembly checks read
# the binary, not this text.
#
# The convention keyword goes the same way, `tailcc` and `fastcc` alike, from
# a definition and from each call. Only a `tailcc` function is a native target
# a bridge may forward to: a `fastcc` function is called directly and never
# through a pointer, so a bridge that names one is rejected.

function bad(msg) {
  print "ct_ir_canonical: " msg > "/dev/stderr"
  failed = 1
  exit 1
}

# Decode descriptor components into the previous audit vocabulary, retaining a
# one-to-one map so two physical definitions can never collapse into one row.
function unhex(s,    out,i,a,b) {
  if (length(s) % 2) bad("odd descriptor component " s)
  out = ""
  for (i = 1; i <= length(s); i += 2) {
    a = index("0123456789abcdef", substr(s, i, 1)) - 1
    b = index("0123456789abcdef", substr(s, i + 1, 1)) - 1
    if (a < 0 || b < 0) bad("invalid descriptor component " s)
    out = out sprintf("%c", a * 16 + b)
  }
  return out
}
function logical(s,    name,parts,module) {
  name = unhex(s)
  if (match(name, /^m[0-9a-f]+__/)) {
    module = unhex(substr(name, 2, RLENGTH - 3))
    gsub(/\./, "_", module)
    return module "__" substr(name, RLENGTH + 1)
  }
  return name
}
function translate(symbol,    x,a,n) {
  if (symbol ~ /^mdk[.]user[.]/) return "mdk_" logical(substr(symbol, 10))
  if (symbol ~ /^mdk[.]force[.]/) return "mdk_force_" logical(substr(symbol, 11))
  if (symbol ~ /^mdk[.]worker[.]raw[.]/) return "mdk_" logical(substr(symbol, 16)) "__rw"
  if (symbol ~ /^mdk[.]impl[.]/) {
    x = substr(symbol, 10); n = split(x, a, "[.]")
    if (n == 2) return "mdk_impl_" unhex(a[1]) "_" unhex(a[2])
  }
  return symbol
}

function operandType(part) {
  sub(/^ +/, "", part)
  if (part !~ /^(i[0-9]+|double|ptr)( |$)/) bad("unsupported bridge operand: " part)
  sub(/ .*/, "", part)
  return part
}
function argumentTypes(text,    i,c,depth,part,out) {
  depth = 0; part = ""; out = ""
  for (i = 1; i <= length(text); i++) {
    c = substr(text, i, 1)
    if (c == ")" && depth == 0)
      return out (part == "" ? "" : operandType(part) "|")
    if (c == "," && depth == 0) {
      out = out operandType(part) "|"; part = ""
    } else {
      if (c == "(") depth++
      if (c == ")") depth--
      part = part c
    }
  }
  bad("unterminated bridge argument list")
}

function collectNativeTargets(    i,header,parts,name,args,types) {
  for (i = 1; i <= n; i++) {
    if (!nativeHeaders[i]) continue
    header = lines[i]; split(header, parts, " ")
    name = parts[3]; sub(/\(.*/, "", name)
    args = header; sub(/^[^(]*\(/, "", args)
    types = argumentTypes(args)
    if (name in nativeReturn && (nativeReturn[name] != parts[2] || nativeTypes[name] != types))
      bad("conflicting native target signatures: " name)
    nativeReturn[name] = parts[2]; nativeTypes[name] = types
  }
}

# A native bridge is transparent only when it forwards every typed argument in
# order and immediately returns. Dynamic calls and unknown bodies fail closed.
function collectBridges(    i,header,name,ret,args,parts,call,result) {
  for (i = 1; i <= n; i++) {
    header = lines[i]
    if (header !~ /^define (i[0-9]+|double|void) @mdk[.]nativebridge[.][0-9a-f]+\(/) continue
    split(header, parts, " "); ret = parts[2]
    name = parts[3]; sub(/\(.*/, "", name)
    args = header
    sub(/^[^(]*\(ptr %callee, /, "", args)
    sub(/\) noinline \{$/, "", args)
    if (header != "define " ret " " name "(ptr %callee, " args ") noinline {")
      bad("unexpected native bridge signature: " header)
    call = "  " (ret == "void" ? "" : "%result = ") "call " ret " %callee(" args ")"
    result = "  ret " ret (ret == "void" ? "" : " %result")
    if (lines[i + 1] != "entry:" || lines[i + 2] != call ||
        lines[i + 3] != result || lines[i + 4] != "}")
      bad("native bridge is not an exact forwarding body: " name)
    if (name in bridgeReturn) bad("duplicate native bridge: " name)
    bridgeReturn[name] = ret
    bridgeTypes[name] = argumentTypes(args ")")
  }
}

function expandBridge(line,    fragment,parts,name,target,head,tail) {
  while (match(line, /call (i[0-9]+|double|void) @mdk[.]nativebridge[.][0-9a-f]+\(ptr @[A-Za-z0-9_.$]+, /)) {
    head = substr(line, 1, RSTART - 1)
    tail = substr(line, RSTART + RLENGTH)
    fragment = substr(line, RSTART, RLENGTH)
    split(fragment, parts, " ")
    name = parts[3]; sub(/\(ptr$/, "", name)
    target = parts[4]; sub(/,$/, "", target)
    if (!(name in bridgeReturn) || bridgeReturn[name] != parts[2])
      bad("call to an unverified native bridge: " name)
    if (!(target in nativeReturn) || nativeReturn[target] != parts[2] ||
        nativeTypes[target] != bridgeTypes[name] || argumentTypes(tail) != bridgeTypes[name])
      bad("native bridge target or operand signature mismatch: " target)
    line = head "call " parts[2] " " target "(" tail
  }
  return line
}
{
  line = $0
  nativeHeader = line ~ /^(define (internal )?|declare )tailcc /
  sub(/^define internal /, "define ", line)
  sub(/^define (tailcc|fastcc) /, "define ", line)
  sub(/^declare tailcc /, "declare ", line)
  gsub(/(musttail |notail |tail )?call (tailcc|fastcc) /, "call ", line)
  gsub(/notail call /, "call ", line)
  rest = line; line = ""
  while (match(rest, /@mdk[._][A-Za-z0-9_.$]+/)) {
    start = RSTART; len = RLENGTH
    physical = substr(rest, start + 1, len - 1)
    canonical = translate(physical)
    if (canonical in physicalOf && physicalOf[canonical] != physical)
      bad("descriptor collision at " canonical)
    physicalOf[canonical] = physical
    line = line substr(rest, 1, start - 1) "@" canonical
    rest = substr(rest, start + len)
  }
  lines[++n] = line rest
  nativeHeaders[n] = nativeHeader
}

END {
  if (failed) exit 1
  collectNativeTargets()
  collectBridges()
  for (i = 1; i <= n; i++) {
    lines[i] = expandBridge(lines[i])
    if (index(lines[i], "@mdk.nativebridge.") &&
        lines[i] !~ /^define (i[0-9]+|double|void) @mdk[.]nativebridge[.][0-9a-f]+\(/)
      bad("native bridge reference is not a verified direct call: " lines[i])
  }
  twin = "@mdk_core__arrayIndexAt("
  impl = "@mdk_impl_Array_index("
  # Locate the twin's and the forwarder's definitions.
  for (i = 1; i <= n; i++) {
    if (index(lines[i], "define i64 " twin) == 1) {
      if (twinStart) bad("duplicate arrayIndexAt definition")
      twinStart = i
    }
    if (index(lines[i], "define i64 " impl) == 1) {
      if (implStart) bad("duplicate Array index definition")
      implStart = i
    }
  }
  if (!twinStart) {
    for (i = 1; i <= n; i++)
      if (index(lines[i], twin) && index(lines[i], "declare ") != 1)
        bad("arrayIndexAt reference without a definition")
    for (i = 1; i <= n; i++) print lines[i]
    exit 0
  }
  if (lines[twinStart] != "define i64 @mdk_core__arrayIndexAt(i64 %arg0, i64 %arg1, i64 %arg2) {")
    bad("unexpected arrayIndexAt signature: " lines[twinStart])
  for (twinEnd = twinStart; twinEnd <= n && lines[twinEnd] != "}"; twinEnd++) ;
  # The site parameter feeds only `%t = ashr i64 %arg0, 1`, and that register
  # only the trap call.
  siteReg = ""
  for (i = twinStart + 1; i < twinEnd; i++) {
    if (lines[i] ~ /%arg0([^0-9]|$)/) {
      if (siteReg != "" || lines[i] !~ /^  %t[0-9]+ = ashr i64 %arg0, 1$/)
        bad("arrayIndexAt uses its site beyond the trap: " lines[i])
      siteReg = lines[i]
      sub(/^  /, "", siteReg)
      sub(/ .*/, "", siteReg)
    }
  }
  if (siteReg == "") bad("arrayIndexAt has no site untag")
  for (i = twinStart + 1; i < twinEnd; i++) {
    rest = lines[i]
    if (index(rest, "  " siteReg " = ") == 1) continue
    if (match(rest, siteReg "([^0-9]|$)") && rest !~ /^  call void @mdk_oob_at_at\(i64 %t[0-9]+, i64 %t[0-9]+\)$/)
      bad("arrayIndexAt site reaches more than the trap: " rest)
  }
  if (implStart) {
    if (lines[implStart] != "define i64 @mdk_impl_Array_index(i64 %arg0, i64 %arg1) {" ||
        lines[implStart + 1] != "entry:" ||
        lines[implStart + 2] != "  %t0 = call i64 @mdk_core__arrayIndexAt(i64 1, i64 %arg0, i64 %arg1)" ||
        lines[implStart + 3] != "  ret i64 %t0" ||
        lines[implStart + 4] != "}")
      bad("mdk_impl_Array_index is not the plain forwarder to arrayIndexAt")
  }
  for (i = 1; i <= n; i++) {
    if (implStart && i >= implStart && i <= implStart + 4) continue
    line = lines[i]
    if (i == twinStart) {
      sub(/@mdk_core__arrayIndexAt\(/, "@mdk_impl_Array_index(", line)
      print line
      continue
    }
    while (match(line, /call i64 @mdk_core__arrayIndexAt\(/)) {
      head = substr(line, 1, RSTART - 1)
      tail = substr(line, RSTART + RLENGTH)
      if (!match(tail, /^i64 -?[0-9]+, /))
        bad("arrayIndexAt called with a non-literal site: " lines[i])
      line = head "call i64 @mdk_impl_Array_index(" substr(tail, RLENGTH + 1)
    }
    if (index(line, "@mdk_core__arrayIndexAt") && index(line, "declare ") != 1)
      bad("arrayIndexAt referenced other than by a direct call: " lines[i])
    print line
  }
}
