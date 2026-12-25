#!/bin/sh
# Native structural closure and transactional contract controls for #1700
# step 4. This is a source/IR/link audit plus a memcheck taint run over the
# linked -O2 binary (#3361); it is not a timing benchmark or Wasm claim.
set -eu

ROOT=${MEDAKA_ROOT:?set MEDAKA_ROOT to the repo root}
MEDAKA=${MEDAKA:-"$ROOT/medaka"}

# Every `--keep-ir` build goes through here: the kept module is rewritten by
# pds/tools/ct_ir_canonical.awk, so a located array read audits as the plain
# Index impl call (its site literal stripped), and a site that is anything
# but a literal on the trap path fails the build.
ct_build_ir() {
  "$MEDAKA" "$@" || return
  ct_out=
  ct_prev=
  for ct_arg in "$@"; do
    [ "$ct_prev" = -o ] && ct_out=$ct_arg
    ct_prev=$ct_arg
  done
  [ -n "$ct_out" ] && [ -s "$ct_out.ll" ] || { echo "ct_build_ir: no kept IR for -o '$ct_out'" >&2; return 1; }
  awk -f "$ROOT/pds/tools/ct_ir_canonical.awk" "$ct_out.ll" > "$ct_out.ll.canon" || return 1
  mv "$ct_out.ll.canon" "$ct_out.ll"
}
INTERNAL_SOURCE="$ROOT/pds/test/constant_time_signing_main.mdk"
PUBLIC_SOURCE="$ROOT/pds/test/constant_time_signing_public_main.mdk"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/pds-ct-signing.XXXXXX")
cleanup() {
  if [ "${KEEP_WORK:-0}" = 1 ]; then printf 'kept work directory: %s\n' "$WORK" >&2; else rm -rf "$WORK"; fi
}
trap cleanup EXIT HUP INT TERM

checked=0
pass() { checked=$((checked + 1)); printf 'ok %s - %s\n' "$checked" "$1"; }
fail() { printf 'not ok %s - %s\n' "$((checked + 1))" "$1" >&2; exit 1; }
# A list's grade. A lambda's number counts the lambdas its module lifts before it, so
# one more elsewhere in the module moves it: the grade reads the name without it.
grade_list() {
  sed -E 's/^(mdk\.gen\.lambda\.[0-9a-f]+\.\.)[0-9]+/\1N/' "$1" | cksum
}
blob_hash() { cksum "$1" | awk '{print $1 " " $2}'; }

write_internal_claimed_source_files() {
  for rel in \
    pds/lib/field.mdk \
    pds/lib/scalar.mdk \
    stdlib/crypto/sha256.mdk \
    stdlib/crypto/hmac.mdk \
    stdlib/u32.mdk \
    stdlib/u64.mdk \
    pds/lib/hmac_sha256.mdk \
    pds/lib/secp256k1.mdk \
    pds/test/constant_time_signing_main.mdk
  do
    printf '%s\n' "$rel"
  done
}

write_public_claimed_source_files() {
  for rel in \
    pds/lib/field.mdk \
    pds/lib/scalar.mdk \
    stdlib/crypto/sha256.mdk \
    stdlib/crypto/hmac.mdk \
    stdlib/u32.mdk \
    stdlib/u64.mdk \
    pds/lib/hmac_sha256.mdk \
    pds/lib/secp256k1.mdk \
    pds/lib/sign.mdk \
    pds/test/constant_time_signing_public_main.mdk
  do
    printf '%s\n' "$rel"
  done
}

write_source_manifest() {
  tree=$1 claimed=$2
  while IFS= read -r rel; do
    printf '%s  %s\n' "$(blob_hash "$tree/$rel")" "$rel"
  done < "$claimed"
}

# Re-blessed for N3 (#3424, #3425): stdlib/u32.mdk gained truncateU64 and
# mulWide, neither of which the signing closure calls (SHA-256 uses only the
# N2 word operations), and pds/lib/field.mdk's one change is a comment that
# stopped citing the retired bits64 module by path. Neither moves emitted
# code; every closure and branch check below passes unchanged.
# Re-blessed for N4 (#3427, #3377). field.mdk and scalar.mdk compute their
# limb arithmetic as U64 expressions over Int storage, which brings
# stdlib/u64.mdk into the claim (all three curve modules import it as `U64`);
# the row is the file as the Int-trap branch leaves it. secp256k1.mdk combines
# its secret condition bits through bitAnd/bitOr/bitXor instead of Int
# `+ - *`, and blends the secret RFC 6979 candidate bytes as one U64
# expression (selectBytesGo), so no overflow branch tests a secret. The
# closure and control grades below say what moved.
# Re-blessed for N5. stdlib/crypto/sha256.mdk moved in the emitter commit
# (225ee0bb5): the 64 rounds carry the eight working variables as parameters
# instead of a tuple, so the round loop allocates nothing, with the same
# arithmetic and no branch that tests a word. pds/lib/field.mdk is rewritten on
# 5x52 limbs as straight-line U64 register code (one fold/carry round, an
# unconditional subtract-and-select, a port of libsecp256k1's
# secp256k1_fe_mul_inner), and pds/lib/scalar.mdk on 8 x 32 limbs, straight-line
# with no branch on its secret path. No other claimed source changed. The
# closure and control grades below say what moved in the IR.
# Re-blessed 2026-09-26 for SHA-256 and HMAC on `Bytes` (S-crypto-bytes).
# stdlib/crypto/sha256.mdk and stdlib/crypto/hmac.mdk now take and return
# `Bytes`: the hash reads its message straight from the input's packed block,
# and the byte-domain scan and the `*FixedBytes` entries are gone, since the
# type carries the domain. pds/lib/hmac_sha256.mdk keeps its `Array Int`
# signature and admits the key and message through the unchecked
# `fromArrayAssumeByteDomain`, which masks and never branches, so no scan of a
# secret byte enters the signing closure (pinned in internal_source_routes_ok).
# pds/test/constant_time_signing_main.mdk moved in S-codecs-bytes (hex.encode
# takes `Bytes`, so the carrier prints through a `hexOf` door), outside the
# signing closure, which is rooted at ecdsaSignDigestForTest. The memcheck arm
# below proves the property on the linked binary: zero key-tainted reports.
# pds/test/constant_time_signing_main.mdk re-pinned 2026-09-27: it imports
# `bytes as B` and calls `B.length`, since an imported `length` was shadowed by
# Foldable's and every compile of the carrier warned. Outside the signing
# closure, like the move above.
# Re-blessed 2026-10-13 for `@noinline`: field.mdk, scalar.mdk, hmac_sha256.mdk
# and secp256k1.mdk gained one `@noinline` line above each helper this gate and
# constant_time_public_key.sh require as a linked symbol or disassemble, so LLVM
# keeps those helpers as symbols however it inlines. No definition changed.
# stdlib/crypto/sha256.mdk likewise gained one `@noinline`, above
# sha256ResumeFrom, which both linked-closure lists below require.
# Re-pinned 2026-12-18 for names only: `crypto.sha256` exports `digest`,
# `resumeFrom` and `foldKeyBlock`, `crypto.hmac` exports `sha256`, `sha256Key`
# and `sha256WithKey`, and `mut_bytes.fill` is `fillInPlace`. sha256.mdk,
# hmac.mdk, hmac_sha256.mdk and secp256k1.mdk moved by those names and by the
# `Sha256.` and `Hmac.` qualifiers their call sites now write. No definition
# changed: the closure and control manifests below hold the same rows under
# the new symbol names.
# sha256.mdk re-pinned 2026-12-22: `foldKeyBlock` panics unless its block is 64
# bytes long. It read 64 bytes of any `Bytes`, so an ordinary program could read
# past a shorter one. The test is on the length, which is public, and
# `foldKeyBlock` is in neither linked closure below, so no other row moved.
expected_internal_source_manifest() {
  cat <<'EOF'
2571003349 28636  pds/lib/field.mdk
3298764120 41142  pds/lib/scalar.mdk
3129990068 11875  stdlib/crypto/sha256.mdk
510681749 7219  stdlib/crypto/hmac.mdk
3074298774 10394  stdlib/u32.mdk
2001432321 10382  stdlib/u64.mdk
264066013 1349  pds/lib/hmac_sha256.mdk
756474091 24238  pds/lib/secp256k1.mdk
3551598025 4736  pds/test/constant_time_signing_main.mdk
EOF
}

# sign.mdk re-pinned 2026-09-27: the transitional `Array Int` secret-key
# ingress and its byte-domain fold were deleted once every caller passed
# `Bytes`; neither signing driver reached them.
# sign.mdk re-pinned 2026-09-30 for the `Sign` label: `signDigest` is private
# and unchanged in body, and the two exported signers `signCommitDigest` and
# `signServiceAuthDigest` each delegate to it and differ only in the row they
# declare, which is erased. The public driver signs through
# `signCommitDigest`, so that is the root below.
# sign.mdk re-pinned 2026-09-30 again for a header-comment rewrite only: the
# module doc now states which property the types enforce and which the
# lib_boundary import scan does. No definition changed.
# The four pds/lib rows re-pinned 2026-10-13 for `@noinline` (see above).
expected_public_source_manifest() {
  cat <<'EOF'
2571003349 28636  pds/lib/field.mdk
3298764120 41142  pds/lib/scalar.mdk
3129990068 11875  stdlib/crypto/sha256.mdk
510681749 7219  stdlib/crypto/hmac.mdk
3074298774 10394  stdlib/u32.mdk
2001432321 10382  stdlib/u64.mdk
264066013 1349  pds/lib/hmac_sha256.mdk
756474091 24238  pds/lib/secp256k1.mdk
2451873097 6303  pds/lib/sign.mdk
1008417625 3197  pds/test/constant_time_signing_public_main.mdk
EOF
}

# The signing closure's SHA-256 and HMAC live in stdlib/crypto/, reached by
# `import crypto.sha256` / `import crypto.hmac` rather than `import lib.<mod>`,
# and SHA-256's word arithmetic is stdlib/u32.mdk, reached by `import u32`.
# The field and scalar limbs are stdlib/u64.mdk, reached by `import u64 as U64`.
# Following only the `lib.` form would silently shrink the audited closure to
# the pds half, which is the one failure this whole function exists to
# prevent, so the second arm below follows those stdlib imports too. It is
# restricted to the stdlib modules whose code the signing path actually
# carries: a blanket `^import <anything>` arm would drag in `array`, `string`
# and every transitive leaf. The byte modules `bytes`, `mut_bytes` and `u8` are
# not in the list, yet their symbols reach the emitted closure:
# `mdk_bytes__` byteAt, concat, concatFill, concatLength, lendByteBlockUnsafe
# and length; `mdk_mut_bytes__` fillInPlace, fillFrom, freeze and setInPlace;
# `mdk_u8__truncateU64__rw` and `mdk_u64__fromU8__rw` (the per-symbol notes
# further down this file list them). The manifest is a hand-maintained claim
# about the SIGNING source, not about the stdlib; widening it is open in #3504.
# Entries are paths under stdlib/ without the extension; the import form is
# the path with `/` spelled `.`.
SIGNING_STDLIB_MODULES='crypto/sha256 crypto/hmac u32 u64'

derive_stdlib_imports() {
  file=$1
  for rel in $SIGNING_STDLIB_MODULES; do
    pattern=$(printf '%s' "$rel" | sed 's|/|\\.|g')
    if grep -E -q "^import ${pattern}(\.|\$| )" "$file"; then
      printf 'stdlib/%s.mdk\n' "$rel"
    fi
  done
}

derive_source_files() {
  tree=$1 source=$2 output=$3
  printf '%s\n' "$source" > "$WORK/source-derived.current"
  while :; do
    cp "$WORK/source-derived.current" "$WORK/source-derived.next"
    while IFS= read -r rel; do
      sed -n 's/^import lib\.\([A-Za-z0-9_]*\).*/pds\/lib\/\1.mdk/p' "$tree/$rel" >> "$WORK/source-derived.next"
      derive_stdlib_imports "$tree/$rel" >> "$WORK/source-derived.next"
    done < "$WORK/source-derived.current"
    LC_ALL=C sort -u "$WORK/source-derived.next" > "$WORK/source-derived.sorted"
    if cmp "$WORK/source-derived.current" "$WORK/source-derived.sorted" >/dev/null; then break; fi
    cp "$WORK/source-derived.sorted" "$WORK/source-derived.current"
  done
  cp "$WORK/source-derived.current" "$output"
}

source_claim_matches_derived() {
  tree=$1 claimed=$2 source=$3
  derive_source_files "$tree" "$source" "$WORK/source-derived.actual"
  LC_ALL=C sort -u "$claimed" > "$WORK/source-claimed.sorted"
  cmp "$WORK/source-claimed.sorted" "$WORK/source-derived.actual" >/dev/null
}

internal_source_integrity_ok() {
  tree=$1 claimed=$2
  write_source_manifest "$tree" "$claimed" > "$WORK/source.actual"
  expected_internal_source_manifest > "$WORK/source.expected"
  cmp "$WORK/source.expected" "$WORK/source.actual" >/dev/null || return 1
  source_claim_matches_derived "$tree" "$claimed" pds/test/constant_time_signing_main.mdk || return 1
}

public_source_integrity_ok() {
  tree=$1 claimed=$2
  write_source_manifest "$tree" "$claimed" > "$WORK/public-source.actual"
  expected_public_source_manifest > "$WORK/public-source.expected"
  cmp "$WORK/public-source.expected" "$WORK/public-source.actual" >/dev/null || return 1
  source_claim_matches_derived "$tree" "$claimed" pds/test/constant_time_signing_public_main.mdk || return 1
}

internal_source_routes_ok() {
  tree=$1
  secp="$tree/pds/lib/secp256k1.mdk"
  scalar="$tree/pds/lib/scalar.mdk"
  guard="$tree/pds/lib/hmac_sha256.mdk"
  hmac="$tree/stdlib/crypto/hmac.mdk"
  sha="$tree/stdlib/crypto/sha256.mdk"
  grep -F -q 'let candidate1Bytes = hmacSha256FixedKey rejectionKey rejectionValue' "$secp" || return 1
  grep -F -q 'let signed0 = signCandidate secret digest candidate0' "$secp" || return 1
  grep -F -q 'let signed1 = signCandidate secret digest candidate1' "$secp" || return 1
  grep -F -q 'let safeNonce = scSelect (bitXor nonceValidBit 1) nonce scOne' "$secp" || return 1
  grep -F -q 'let lowS = scSelect (scHighBit rawS) rawS (scNegateCt rawS)' "$secp" || return 1
  tr -s '[:space:]' ' ' < "$secp" | grep -F -q 'if scIsZero r || scIsZero s || scIsHigh s then False' || return 1
  grep -F -q 'let out = MB.make 64' "$secp" || return 1
  grep -F -q 'let signed1 = signCandidate secret digest (injectedCandidate bytes1 valid1)' "$secp" || return 1
  grep -F -q 'let r = scFromFixedBytesReduce (feToBytes x)' "$secp" || return 1
  grep -F -q 'scFromFixedBytesReduce bs = reduce256 (limbsOfBytes bs)' "$scalar" || return 1
  # The HMAC schedule hashes through `Sha256.digest` at every step: normalization,
  # inner hash and outer hash. `digest` takes `Bytes`, whose type carries the
  # byte domain, so it scans nothing; the one scan that could put a
  # secret-derived early exit in the signing closure is a checked `fromArray`
  # door, which the guard below is pinned never to use. The normalization line
  # is shared by `Hmac.sha256` and `Hmac.sha256Key`, hence two; the inner and
  # outer hash are `Hmac.sha256`'s alone.
  [ "$(grep -F -c 'let normalized = if B.length key > blockBytes then Sha256.digest key else key' "$hmac" || true)" -eq 2 ] || return 1
  [ "$(grep -F -c 'let inner = Sha256.digest (concat [keyPad normalized 0x36, message])' "$hmac" || true)" -eq 1 ] || return 1
  [ "$(grep -F -c '  Sha256.digest (concat [keyPad normalized 0x5c, inner])' "$hmac" || true)" -eq 1 ] || return 1
  # The 32-byte guard is the whole of pds/lib/hmac_sha256.mdk: it must still
  # reject every other length, and it hands key and message to the schedule
  # unchanged. Re-pinned 2026-09-27: the guard takes `Bytes`, whose type is
  # the byte domain, so the unchecked doors it had are gone, and no
  # conversion of either kind may come back: the masking door would reopen a
  # path from `Array Int`, and the scanning `fromArray` would branch on each
  # secret byte. Its one test is on the public length.
  grep -F -q 'if B.length key /= keyBytes then' "$guard" || return 1
  [ "$(grep -F -c '    Hmac.sha256 key message' "$guard" || true)" -eq 1 ] || return 1
  if grep -F -q 'fromArrayAssumeByteDomain' "$guard"; then return 1; fi
  if grep -E -q '(^|[^A-Za-z])fromArray([^A-Za-z]|$)' "$guard"; then return 1; fi
  grep -F -q 'digest msg = resumeFrom h0Init 0 msg' "$sha" || return 1
  return 0
}

internal_source_closure_ok() {
  tree=$1 claimed=$2
  internal_source_integrity_ok "$tree" "$claimed" || return 1
  internal_source_routes_ok "$tree"
}

public_source_routes_ok() {
  tree=$1
  sign="$tree/pds/lib/sign.mdk"
  driver="$tree/pds/test/constant_time_signing_public_main.mdk"
  # Two imports since 2026-09-27: lib.sign, and the `Bytes` constructors the
  # driver builds its fixed inputs with.
  [ "$(grep -c '^import ' "$driver" || true)" -eq 2 ] || return 1
  grep -F -x -q 'import bytes.{Bytes, fromU8Array}' "$driver" || return 1
  grep -F -q 'import lib.sign.{' "$driver" || return 1
  if grep -E -q '^import lib\.(scalar|secp256k1)' "$driver"; then return 1; fi
  if grep -F -q 'ForTest' "$driver"; then return 1; fi
  for wrapper in \
    secretKeyFromBytes publicKeyFromCompressed publicKeyCompressed publicKeyForSecret \
    signatureFromCompact signatureCompact signCommitDigest verifyDigest
  do
    grep -F -q "$wrapper" "$driver" || return 1
  done
  grep -F -q 'publicKeyForSecret key = PublicKey (publicPointForSecret (secretScalar key))' "$sign" || return 1
  grep -F -q 'let (validBit, signature) = ecdsaSignDigest scalar digest' "$sign" || return 1
  if grep -F -q 'ecdsaSignDigestForTest' "$sign"; then return 1; fi
  return 0
}

public_source_closure_ok() {
  tree=$1 claimed=$2
  public_source_integrity_ok "$tree" "$claimed" || return 1
  public_source_routes_ok "$tree"
}

restore_source_tree() {
  for rel in \
    pds/lib/field.mdk \
    pds/lib/scalar.mdk \
    stdlib/crypto/sha256.mdk \
    stdlib/crypto/hmac.mdk \
    stdlib/u32.mdk \
    stdlib/u64.mdk \
    pds/lib/hmac_sha256.mdk \
    pds/lib/secp256k1.mdk \
    pds/test/constant_time_signing_main.mdk
  do
    cp "$ROOT/$rel" "$WORK/$rel"
    cmp "$ROOT/$rel" "$WORK/$rel" >/dev/null
  done
  internal_source_closure_ok "$WORK" "$WORK/internal-source.claimed" || fail 'restored signing source tree matches its exact manifest and derived closure'
}

restore_public_source_tree() {
  cp "$ROOT/pds/lib/sign.mdk" "$WORK/pds/lib/sign.mdk"
  cp "$ROOT/pds/test/constant_time_signing_public_main.mdk" "$WORK/pds/test/constant_time_signing_public_main.mdk"
  cmp "$ROOT/pds/lib/sign.mdk" "$WORK/pds/lib/sign.mdk" >/dev/null
  cmp "$ROOT/pds/test/constant_time_signing_public_main.mdk" "$WORK/pds/test/constant_time_signing_public_main.mdk" >/dev/null
  public_source_closure_ok "$WORK" "$WORK/public-source.claimed" || fail 'restored public signing source tree matches its exact manifest, routes, and derived closure'
}

apply_mutation() {
  id=$1 file=$2 anchor=$3 program=$4
  matches=$(grep -F -c "$anchor" "$file" || true)
  [ "$matches" -eq 1 ] || fail "$id mutation anchor is unique (got $matches)"
  before=$(blob_hash "$file")
  perl -0pi -e "$program" "$file"
  after=$(blob_hash "$file")
  [ "$before" != "$after" ] || fail "$id mutation changed its target blob"
}

expect_route_red() {
  id=$1
  if internal_source_routes_ok "$WORK"; then fail "$id unexpectedly green"; fi
  pass "$id is rejected by its route-specific source anchor"
  restore_source_tree
}

expect_public_route_red() {
  id=$1
  if public_source_routes_ok "$WORK"; then fail "$id unexpectedly green"; fi
  pass "$id is rejected directly by the public-route audit"
  restore_public_source_tree
}

expect_corpus_red() {
  id=$1
  if python3 "$WORK/pds/tools/signing_corpus_check.py" "$WORK" > "$WORK/corpus-mutation.out" 2>&1; then
    fail "$id unexpectedly green"
  fi
  pass "$id is rejected by the existing signing authority gate"
}

expect_corpus_green() {
  id=$1
  if ! python3 "$WORK/pds/tools/signing_corpus_check.py" "$WORK" > "$WORK/corpus-mutation.out" 2>&1; then
    cat "$WORK/corpus-mutation.out" >&2
    fail "$id unexpectedly red"
  fi
  pass "$id leaves the bound cargo authority intact"
}

# Split once per build: the closure walks look definitions up by name rather
# than rescanning the whole module for every symbol and every fixpoint pass.
# Every definition is indexed, whatever it returns: a raw worker's result is the
# width of its type (`define i32 @..__rw` for a U32), so an i64-only index would
# leave it out. `ir-refs` holds one `<definition> <name it mentions>` line per
# mention, from function bodies and from the constant data that holds a
# function's address.
index_ir_functions() {
  input=$1
  IR_INDEX="$WORK/ir-index"
  IR_REFS="$WORK/ir-refs"
  rm -rf "$IR_INDEX"
  mkdir "$IR_INDEX"
  : > "$IR_REFS"
  awk -v dir="$IR_INDEX" -v refs="$IR_REFS" '
    function mentions(owner, text,   word) {
      while (match(text, /@"?[A-Za-z0-9_.$]+/)) {
        word = substr(text, RSTART + 1, RLENGTH - 1)
        sub(/^"/, "", word)
        print owner " " word > refs
        text = substr(text, RSTART + RLENGTH)
      }
    }
    /^define / {
      match($0, /@"?[A-Za-z0-9_.$]+/)
      name = substr($0, RSTART + 1, RLENGTH - 1)
      sub(/^"/, "", name)
      out = dir "/" name ".ll"
      inside = 1
      print > out
      next
    }
    inside { print > out; mentions(name, $0) }
    inside && /^}/ { inside = 0; close(out); next }
    !inside && /^@/ {
      split($0, side, " = ")
      name = side[1]
      gsub(/[@"]/, "", name)
      mentions(name, substr($0, length(side[1]) + 1))
    }
  ' "$input"
}

extract_ir_function() {
  symbol=$1 output=$2
  [ -s "$IR_INDEX/$symbol.ll" ] || return 1
  cp "$IR_INDEX/$symbol.ll" "$output"
}

is_ir_definition() {
  [ -s "$IR_INDEX/$1.ll" ]
}

# Every definition the root can reach. The walk follows each mention of a
# definition, not each direct call: a lambda or a function passed as a value is
# entered through `__mdk_apply` or `mdk.vectorcall.*`, so its body has no call
# site that names it, only the place that stores its address in a closure. What
# it does not follow is a function value that a module initialiser stored in a
# top-level value before `main`, since the reader mentions only that value.
collect_full_closure() {
  root=$1
  is_ir_definition "$root" || fail "emitted closure root $root exists"
  awk -v root="$root" '
    { callees[$1] = callees[$1] " " $2 }
    END {
      queue[1] = root
      seen[root] = 1
      last = 1
      for (at = 1; at <= last; at++) {
        print queue[at]
        count = split(callees[queue[at]], next_names, " ")
        for (k = 1; k <= count; k++) {
          if (!(next_names[k] in seen)) { seen[next_names[k]] = 1; queue[++last] = next_names[k] }
        }
      }
    }' "$IR_REFS" | while IFS= read -r symbol; do
      if is_ir_definition "$symbol"; then printf '%s\n' "$symbol"; fi
    done | LC_ALL=C sort -u > "$WORK/full-closure.lst"
}

# The control for the walk itself. Each reachable leaf below is one the walk
# must find by a different kind of mention, and `unreached` is one it must not.
closure_walk_control() {
  cat > "$WORK/walk-control.ll" <<'EOF'
@table = private constant { i64, ptr } { i64 1, ptr @by_table }
define i64 @root(i64 %x) {
  %a = call i64 @by_call(i64 %x)
  %b = call i32 @by_narrow_call__rw(i32 7)
  store i64 ptrtoint (ptr @mdk.gen.lambda.6d..0 to i64), ptr %p
  %c = load i64, ptr @table
  ret i64 %a
}
define i64 @by_call(i64 %x) {
  ret i64 %x
}
define i32 @by_narrow_call__rw(i32 %x) {
  %a = call i8 @under_narrow_call__rw(i8 0)
  ret i32 %x
}
define i8 @under_narrow_call__rw(i8 %x) {
  ret i8 %x
}
define i64 @mdk.gen.lambda.6d..0(i64 %clos, i64 %x) {
  call void @under_lambda(i64 %x)
  ret i64 %x
}
define void @under_lambda(i64 %x) {
  ret void
}
define internal i64 @by_table(i64 %x) {
  ret i64 %x
}
define i64 @unreached(i64 %x) {
  %a = call i64 @root(i64 %x)
  ret i64 %x
}
EOF
  index_ir_functions "$WORK/walk-control.ll"
  collect_full_closure root
  printf '%s\n' by_call by_narrow_call__rw by_table mdk.gen.lambda.6d..0 root under_lambda \
    under_narrow_call__rw > "$WORK/walk-control.expected"
  cmp "$WORK/walk-control.expected" "$WORK/full-closure.lst" >&2 || {
    cat "$WORK/full-closure.lst" >&2
    fail 'the closure walk reaches narrow-result workers, lambda bodies and functions held in constant data'
  }
  pass 'the closure walk reaches narrow-result workers, lambda bodies and functions held in constant data'
}

# Columns: symbol, control branches (`br i1` and `switch`), value comparisons,
# indexes, writes, makes, copies, calls, trap branches. A trap branch is one the emitter adds to
# an Int operation that can panic: the overflow check after `+ - *` (#3377,
# `label %intovf`) or the zero-divisor test before `/` and `%`
# (`label %divzero`). They are counted apart so that the control column still
# means "branches the source wrote", and a helper that gains secret control
# cannot hide inside a count that grew for the trap. Whether a trap branch's
# operand is public is checked where it matters: the reductions gate audits
# every limb helper's overflow operands, the public-key gate the ladder's and
# nonzero fold's, and the memcheck arm below reports any key-tainted one.
write_control_manifest() {
  while IFS= read -r symbol; do
    extract_ir_function "$symbol" "$WORK/function.ll" || exit 1
    all_branches=$(grep -E -c 'br i1|^ *switch ' "$WORK/function.ll" || true)
    traps=$(grep -E -c 'br i1 .*label %(intovf|divzero)[0-9]+,' "$WORK/function.ll" || true)
    branches=$((all_branches - traps))
    comparisons=$(grep -E -c 'call i64 @mdk_value_(eq|ne|lt|le|gt|ge)\(' "$WORK/function.ll" || true)
    indices=$(grep -F -c 'call i64 @mdk_impl_Array_index(' "$WORK/function.ll" || true)
    sets=$(grep -F -c 'call i64 @mdk_array__setInPlace(' "$WORK/function.ll" || true)
    makes=$(grep -F -c 'call i64 @mdk_array_make(' "$WORK/function.ll" || true)
    copies=$(grep -F -c 'call i64 @mdk_array_copy(' "$WORK/function.ll" || true)
    total=$(grep -E -c 'call i64 @' "$WORK/function.ll" || true)
    printf '%s %s %s %s %s %s %s %s %s\n' "$symbol" "$branches" "$comparisons" "$indices" "$sets" "$makes" "$copies" "$total" "$traps"
  done < "$WORK/full-closure.lst"
}

physical_symbol() {
  logical=$1
  case $logical in
    mdk_lib_scalar__*) module=lib.scalar ;;
    mdk_lib_field__*) module=lib.field ;;
    mdk_lib_secp256k1__*) module=lib.secp256k1 ;;
    mdk_lib_sign__*) module=lib.sign ;;
    mdk_lib_jwt__*) module=lib.jwt ;;
    mdk_lib_credential__*) module=lib.credential ;;
    mdk_crypto_sha256__*) module=crypto.sha256 ;;
    mdk_lib_hmac_sha256__*) module=lib.hmac_sha256 ;;
    mdk_bit_witness__*) module=bit_witness ;;
    *) printf '%s\n' "$logical"; return ;;
  esac
  name=${logical#*__}
  family=mdk.user.
  case $name in *__rw) name=${name%__rw}; family=mdk.worker.raw. ;; esac
  hex=$(printf %s "$module" | od -An -tx1 | tr -d ' \n')
  encoded=$(printf %s "m${hex}__${name}" | od -An -tx1 | tr -d ' \n')
  printf '%s%s\n' "$family" "$encoded"
}

require_native_symbol() {
  symbol=$(physical_symbol "$1")
  nm "$BIN" | awk -v wanted="$symbol" '{ name=$3; sub(/^_/, "", name); if (name == wanted) found=1 } END { exit !found }' || fail "linked native closure contains $symbol"
}

disassemble() {
  symbol=$(physical_symbol "$1") output=$2
  case $(uname -s) in
    Darwin) otool -tvV "$BIN" | awk -v label="_$symbol:" '$0 == label { p=1; next } p && /^_[A-Za-z0-9_.$]+:$/ { exit } p { print }' > "$output" ;;
    *) objdump -d --disassemble="$symbol" "$BIN" > "$output" ;;
  esac
  [ -s "$output" ] || fail "native disassembly exists for $symbol"
}

conditional_jumps() {
  case $(uname -m) in
    x86_64|amd64) grep -E -c '[[:space:]]j[a-z]+[[:space:]]' "$1" || true ;;
    arm64|aarch64) grep -E -c '[[:space:]](b\.[a-z]+|cbz|cbnz|tbz|tbnz)[[:space:]]' "$1" || true ;;
    *) return 2 ;;
  esac
}

cp -R "$ROOT/pds" "$WORK/pds"
# Four of the claimed signing sources live in stdlib/, and the scratch tree
# is what every source-shape control runs against, so it needs them too.
mkdir -p "$WORK/stdlib/crypto"
cp "$ROOT/stdlib/crypto/sha256.mdk" "$ROOT/stdlib/crypto/hmac.mdk" "$WORK/stdlib/crypto/"
cp "$ROOT/stdlib/u32.mdk" "$ROOT/stdlib/u64.mdk" "$WORK/stdlib/"
write_internal_claimed_source_files > "$WORK/internal-source.claimed"
write_public_claimed_source_files > "$WORK/public-source.claimed"
internal_source_closure_ok "$ROOT" "$WORK/internal-source.claimed" || fail 'baseline internal signing source matches the exact manifest and independently derived closure'
public_source_closure_ok "$ROOT" "$WORK/public-source.claimed" || fail 'baseline public signing source matches the exact manifest, public-only route, and independently derived closure'
pass 'dual source claims separate internal injected evidence from the public field/scalar, SHA/HMAC, signing, key, and carrier closure'

printf '\n-- integrity-only comment drift\n' >> "$WORK/pds/lib/secp256k1.mdk"
if internal_source_integrity_ok "$WORK" "$WORK/internal-source.claimed"; then fail 'comment-only source drift unexpectedly preserves integrity'; fi
internal_source_routes_ok "$WORK" || fail 'comment-only source drift changed a semantic route anchor'
pass 'comment-only checksum drift is integrity evidence, not route-mutation evidence'
restore_source_tree

# Public-route controls are compile-coherent mutations of the deployment-shaped
# graph. Each must turn the direct public audit red and restore byte-exactly.
apply_mutation P01 "$WORK/pds/lib/sign.mdk" \
  'let (validBit, signature) = ecdsaSignDigest scalar digest' \
  's/let \(validBit, signature\) = ecdsaSignDigest scalar digest/let signature = match ecdsaSignatureFromCompact (B.fromU8Array (arrayMake 64 1))\n        Ok fixed => fixed\n        Err message => panic message\n      let validBit = 1/'
expect_public_route_red 'P01 public signDigest replaced by fixed compact parsing'

apply_mutation P02 "$WORK/pds/lib/sign.mdk" \
  'publicKeyForSecret key = PublicKey (publicPointForSecret (secretScalar key))' \
  's/publicKeyForSecret key = PublicKey \(publicPointForSecret \(secretScalar key\)\)/publicKeyForSecret _ = match pointFromCompressed (B.fromU8Array (arrayMake 33 0))\n  Ok point => PublicKey point\n  Err message => panic message/'
expect_public_route_red 'P02 public publicKeyForSecret replaced by fixed public-key parsing'

apply_mutation P03 "$WORK/pds/test/constant_time_signing_public_main.mdk" \
  'import lib.sign.{' \
  's/import lib\.sign\.\{/import lib.secp256k1.{pointFromUncompressedForTest}\nimport lib.sign.{/; s/main =/main =\n  let _ = pointFromUncompressedForTest generatorCompressed/'
expect_public_route_red 'P03 ForTest import/use injected into the public driver'

apply_mutation P04 "$WORK/pds/lib/sign.mdk" \
  '  ecdsaSignDigest,' \
  's/  ecdsaSignDigest,/  ecdsaSignDigestForTest,/; s/let \(validBit, signature\) = ecdsaSignDigest scalar digest/let (validBit, _, _, _, _, compact) = ecdsaSignDigestForTest scalar digest\n      let signature = match ecdsaSignatureFromCompact compact\n        Ok parsed => parsed\n        Err message => panic message/'
expect_public_route_red 'P04 production signing delegated through ecdsaSignDigestForTest'

# Contract mutations 7--14 and 16. Mutation 15 remains independently owned by
# constant_time_public_key.sh's parser aggregate controls.
apply_mutation M07 "$WORK/pds/lib/secp256k1.mdk" \
  'let candidate1Bytes = hmacSha256FixedKey rejectionKey rejectionValue' \
  's/let candidate1Bytes = hmacSha256FixedKey rejectionKey rejectionValue/let candidate1Bytes = candidate0Bytes/'
expect_route_red 'M07 two RFC candidates reduced to one'

apply_mutation M08 "$WORK/pds/lib/secp256k1.mdk" \
  'let signed1 = signCandidate secret digest (injectedCandidate bytes1 valid1)' \
  's/let signed1 = signCandidate secret digest \(injectedCandidate bytes1 valid1\)/let signed1 = if valid0 == 1 then signed0 else signCandidate secret digest (injectedCandidate bytes1 valid1)/'
expect_route_red 'M08 candidate validity changed to an early skip of complete candidate 1'

apply_mutation M08-zero "$WORK/pds/lib/secp256k1.mdk" \
  'let safeNonce = scSelect (bitXor nonceValidBit 1) nonce scOne' \
  's/let safeNonce = scSelect \(bitXor nonceValidBit 1\) nonce scOne/let safeNonce = if nonceValidBit == 1 then nonce else scOne/'
expect_route_red 'M08-zero invalid nonce placeholder changed to a secret branch'

apply_mutation M09 "$WORK/pds/lib/secp256k1.mdk" \
  'let lowS = scSelect (scHighBit rawS) rawS (scNegateCt rawS)' \
  's/let lowS = scSelect \(scHighBit rawS\) rawS \(scNegateCt rawS\)/let lowS = if scIsHigh rawS then scNegateCt rawS else rawS/'
expect_route_red 'M09 arithmetic low-S selection changed to a branch'

apply_mutation M10 "$WORK/pds/lib/secp256k1.mdk" \
  'else if scIsZero r || scIsZero s || scIsHigh s then' \
  's/else if scIsZero r \|\| scIsZero s \|\| scIsHigh s then/else if scIsZero r || scIsZero s then/'
expect_route_red 'M10 verifier high-S boundary disabled'

apply_mutation M11 "$WORK/pds/lib/secp256k1.mdk" \
  'let out = MB.make 64' \
  's/let out = MB\.make 64/let out = MB.make 65/'
expect_route_red 'M11 compact output fixed width drifted'

cp "$WORK/pds/test/vectors/wycheproof_secp256k1_sha256_p1363.txt" "$WORK/wycheproof.baseline"
sed '1d' "$WORK/wycheproof.baseline" > "$WORK/pds/test/vectors/wycheproof_secp256k1_sha256_p1363.txt"
expect_corpus_red 'M12-delete Wycheproof row deletion'
cp "$WORK/wycheproof.baseline" "$WORK/pds/test/vectors/wycheproof_secp256k1_sha256_p1363.txt"
perl -0pi -e 's/ high reject\n/ high accept\n/' "$WORK/pds/test/vectors/wycheproof_secp256k1_sha256_p1363.txt"
expect_corpus_red 'M12-flip Wycheproof expectation flip'
cp "$ROOT/pds/test/vectors/wycheproof_secp256k1_sha256_p1363.txt" "$WORK/pds/test/vectors/wycheproof_secp256k1_sha256_p1363.txt"
cmp "$ROOT/pds/test/vectors/wycheproof_secp256k1_sha256_p1363.txt" "$WORK/pds/test/vectors/wycheproof_secp256k1_sha256_p1363.txt" >/dev/null

cp "$WORK/pds/tools/gen_signing_corpus.sh" "$WORK/generator.baseline"
apply_mutation M13-cargo-shim "$WORK/pds/tools/gen_signing_corpus.sh" \
  '# ORACLE_MODE_SETUP_COMPLETE' \
  's|# ORACLE_MODE_SETUP_COMPLETE|cat > "\$WORK/cargo" <<"EOF"\n#!/bin/sh\necho cargo-shim-executed >&2\nfor final_arg do :; done\nexec "\$ORACLE_WORK/libsecp-sign" "\$final_arg"\nEOF\nchmod +x "\$WORK/cargo"\nPATH="\$WORK:\$PATH"\nexport PATH\n# ORACLE_MODE_SETUP_COMPLETE|'
expect_corpus_green 'M13-cargo-shim task-local delegating cargo PATH shim'
cp "$WORK/generator.baseline" "$WORK/pds/tools/gen_signing_corpus.sh"
apply_mutation M13-cargo-invocation-alias "$WORK/pds/tools/gen_signing_corpus.sh" \
  '# ORACLE_MODE_SETUP_COMPLETE' \
  's|# ORACLE_MODE_SETUP_COMPLETE|ln -s "\$WORK/control-cargo" "\$WORK/control-cargo-alias"\nCARGO_EXECUTABLE="\$WORK/control-cargo-alias"\n# ORACLE_MODE_SETUP_COMPLETE|'
expect_corpus_red 'M13-cargo-invocation-alias selected cargo path changed to a same-target symlink after setup'
cp "$WORK/generator.baseline" "$WORK/pds/tools/gen_signing_corpus.sh"
apply_mutation M13-delegate "$WORK/pds/tools/gen_signing_corpus.sh" \
  '# ORACLE_MODE_SETUP_COMPLETE' \
  's|# ORACLE_MODE_SETUP_COMPLETE|cat > "\$WORK/k256-runner" <<"EOF"\n#!/bin/sh\nexec "\$ORACLE_WORK/libsecp-sign" "\$1"\nEOF\n# ORACLE_MODE_SETUP_COMPLETE|'
expect_corpus_red 'M13-delegate bound k256 wrapper rewritten after setup to delegate to libsecp'
cp "$WORK/generator.baseline" "$WORK/pds/tools/gen_signing_corpus.sh"
apply_mutation M13-expected-omit "$WORK/pds/tools/gen_signing_corpus.sh" \
  'K256_WRAPPER_EXPECTED_SHA=d6688538deb92f1818904a6cc1b937a8fb167ecd80623263f029b7613e5b3554' \
  's/K256_WRAPPER_EXPECTED_SHA=d6688538deb92f1818904a6cc1b937a8fb167ecd80623263f029b7613e5b3554/K256_WRAPPER_EXPECTED_SHA= # omit expected implementation digest/'
expect_corpus_red 'M13-expected-omit fixed k256 implementation digest omitted'
cp "$WORK/generator.baseline" "$WORK/pds/tools/gen_signing_corpus.sh"
apply_mutation M13-expected-forge "$WORK/pds/tools/gen_signing_corpus.sh" \
  'K256_WRAPPER_EXPECTED_SHA=d6688538deb92f1818904a6cc1b937a8fb167ecd80623263f029b7613e5b3554' \
  's/K256_WRAPPER_EXPECTED_SHA=d6688538deb92f1818904a6cc1b937a8fb167ecd80623263f029b7613e5b3554/K256_WRAPPER_EXPECTED_SHA=6708ecba7c620de643c573e90ff5cf2e6502342ffd118cc7553d5ea42a38d6dc/; s|# ORACLE_MODE_SETUP_COMPLETE|cat > "\$WORK/k256-runner" <<"EOF"\n#!/bin/sh\nexec "\$ORACLE_WORK/libsecp-sign" "\$1"\nEOF\n# ORACLE_MODE_SETUP_COMPLETE|'
expect_corpus_red 'M13-expected-forge delegating wrapper paired with a forged expected digest'
cp "$WORK/generator.baseline" "$WORK/pds/tools/gen_signing_corpus.sh"
apply_mutation M13-alias "$WORK/pds/tools/gen_signing_corpus.sh" \
  'K256_RUNNER="$WORK/k256-runner"' \
  's|K256_RUNNER="\$WORK/k256-runner"|K256_RUNNER="\$WORK/k256-runner"\n  K256_RUNNER="\$WORK/libsecp-sign" # alias the prepared k256 slot to libsecp|'
expect_corpus_red 'M13-alias real k256 runner directly rebound to libsecp with cargo anchor retained'
cp "$WORK/generator.baseline" "$WORK/pds/tools/gen_signing_corpus.sh"
apply_mutation M13-copy "$WORK/pds/tools/gen_signing_corpus.sh" \
  'chmod +x "$WORK/libsecp-control-runner" "$WORK/k256-control-runner" "$WORK/control-cargo"' \
  's|chmod \+x "\$WORK/libsecp-control-runner" "\$WORK/k256-control-runner" "\$WORK/control-cargo"|chmod +x "\$WORK/libsecp-control-runner" "\$WORK/k256-control-runner" "\$WORK/control-cargo"\n  cp "\$WORK/libsecp-control-runner" "\$WORK/k256-control-runner" # same bytes, distinct path|'
expect_corpus_red 'M13-copy second runner replaced by a same-content copy at a distinct path'
cp "$WORK/generator.baseline" "$WORK/pds/tools/gen_signing_corpus.sh"
apply_mutation M13-identity-omit "$WORK/pds/tools/gen_signing_corpus.sh" \
  '"$cargo_expected_content_sha" "$receipt"' \
  's|"\$cargo_expected_content_sha" "\$receipt"|"\$cargo_expected_content_sha" "\$receipt"\n  : > "\$receipt" # omit runtime runner identity receipt|'
expect_corpus_red 'M13-identity-omit runtime runner identity receipt omitted'
cp "$WORK/generator.baseline" "$WORK/pds/tools/gen_signing_corpus.sh"
apply_mutation M13-identity-forge "$WORK/pds/tools/gen_signing_corpus.sh" \
  '"$LIBSECP_RUNNER_EXPECTED_SHA" "$LIBSECP_RUNNER_CONTENT_SHA" >> "$receipt"' \
  's|"\$LIBSECP_RUNNER_EXPECTED_SHA" "\$LIBSECP_RUNNER_CONTENT_SHA" >> "\$receipt"|"forged-\$LIBSECP_RUNNER_EXPECTED_SHA" "\$LIBSECP_RUNNER_CONTENT_SHA" >> "\$receipt"|'
expect_corpus_red 'M13-identity-forge runtime runner identity receipt forged'
cp "$WORK/generator.baseline" "$WORK/pds/tools/gen_signing_corpus.sh"
apply_mutation M13-libsecp "$WORK/pds/tools/gen_signing_corpus.sh" \
  'ORACLE_WORK="$WORK" "$libsecp_runner" "$input" > "$libsecp_output"' \
  's/ORACLE_WORK="\$WORK" "\$libsecp_runner" "\$input" > "\$libsecp_output"/: > "\$libsecp_output" # disable common-path libsecp runner/'
expect_corpus_red 'M13-libsecp common-path first signing oracle disabled'
cp "$WORK/generator.baseline" "$WORK/pds/tools/gen_signing_corpus.sh"
apply_mutation M13-k256 "$WORK/pds/tools/gen_signing_corpus.sh" \
  'ORACLE_CARGO="$CARGO_EXECUTABLE" ORACLE_WORK="$WORK" "$k256_runner" "$input" > "$k256_output"' \
  's/ORACLE_CARGO="\$CARGO_EXECUTABLE" ORACLE_WORK="\$WORK" "\$k256_runner" "\$input" > "\$k256_output"/: > "\$k256_output" # disable common-path k256 runner/'
expect_corpus_red 'M13-k256 common-path second signing oracle disabled'
cp "$WORK/generator.baseline" "$WORK/pds/tools/gen_signing_corpus.sh"
apply_mutation M13-early "$WORK/pds/tools/gen_signing_corpus.sh" \
  '# ORACLE_MODE_SETUP_COMPLETE' \
  's/# ORACLE_MODE_SETUP_COMPLETE/# ORACLE_MODE_SETUP_COMPLETE\nexit 0 # disable common execution while preserving real command text/'
expect_corpus_red 'M13-early post-setup exit with both real command strings retained'
cp "$WORK/generator.baseline" "$WORK/pds/tools/gen_signing_corpus.sh"
apply_mutation M13-compare "$WORK/pds/tools/gen_signing_corpus.sh" \
  'compare_oracle_outputs "$libsecp_output" "$k256_output" "$receipt"' \
  's/compare_oracle_outputs "\$libsecp_output" "\$k256_output" "\$receipt"/: # skip common-path oracle comparison/'
expect_corpus_red 'M13-compare common-path output comparison skipped'
cp "$WORK/generator.baseline" "$WORK/pds/tools/gen_signing_corpus.sh"
apply_mutation M13-stale "$WORK/pds/tools/gen_signing_corpus.sh" \
  'rm -f "$receipt" "$libsecp_output" "$k256_output"' \
  's/rm -f "\$receipt" "\$libsecp_output" "\$k256_output"/: # retain stale pre-existing oracle outputs/'
expect_corpus_red 'M13-stale pre-existing oracle outputs retained for reuse'
cp "$ROOT/pds/tools/gen_signing_corpus.sh" "$WORK/pds/tools/gen_signing_corpus.sh"
cmp "$ROOT/pds/tools/gen_signing_corpus.sh" "$WORK/pds/tools/gen_signing_corpus.sh" >/dev/null

cp "$WORK/internal-source.claimed" "$WORK/manifest.baseline"
sed '/pds\/lib\/hmac_sha256.mdk/d' "$WORK/manifest.baseline" > "$WORK/manifest.mutated"
if source_claim_matches_derived "$ROOT" "$WORK/manifest.mutated" pds/test/constant_time_signing_main.mdk; then fail 'M14 closure omission unexpectedly green'; fi
pass 'M14 claimed HMAC wrapper omission is rejected by independently derived source closure'
cmp "$WORK/manifest.baseline" "$WORK/internal-source.claimed" >/dev/null || fail 'M14 claimed source manifest restores byte-exactly'

# M15: the same control for the stdlib half of the claim. Without the crypto.*
# arm in derive_source_files the derived closure would stop at pds/lib, so
# dropping stdlib/crypto/sha256.mdk from the claim would go UNNOTICED -- which is the
# state this gate was in the moment SHA-256 moved out of pds/lib. Proving the
# omission reds is what makes the new arm load-bearing rather than decorative.
sed '/stdlib\/crypto\/sha256.mdk/d' "$WORK/manifest.baseline" > "$WORK/manifest.mutated"
if source_claim_matches_derived "$ROOT" "$WORK/manifest.mutated" pds/test/constant_time_signing_main.mdk; then fail 'M15 stdlib closure omission unexpectedly green'; fi
sed '/stdlib\/crypto\/hmac.mdk/d' "$WORK/manifest.baseline" > "$WORK/manifest.mutated"
if source_claim_matches_derived "$ROOT" "$WORK/manifest.mutated" pds/test/constant_time_signing_main.mdk; then fail 'M15 stdlib HMAC omission unexpectedly green'; fi
sed '/stdlib\/u32.mdk/d' "$WORK/manifest.baseline" > "$WORK/manifest.mutated"
if source_claim_matches_derived "$ROOT" "$WORK/manifest.mutated" pds/test/constant_time_signing_main.mdk; then fail 'M15 stdlib U32 omission unexpectedly green'; fi
sed '/stdlib\/u64.mdk/d' "$WORK/manifest.baseline" > "$WORK/manifest.mutated"
if source_claim_matches_derived "$ROOT" "$WORK/manifest.mutated" pds/test/constant_time_signing_main.mdk; then fail 'M15 stdlib U64 omission unexpectedly green'; fi
pass 'M15 claimed stdlib SHA-256/HMAC/U32/U64 omission is rejected by independently derived source closure'
cmp "$WORK/manifest.baseline" "$WORK/internal-source.claimed" >/dev/null || fail 'M15 claimed source manifest restores byte-exactly'

apply_mutation M16 "$WORK/pds/lib/secp256k1.mdk" \
  'let signed1 = signCandidate secret digest (injectedCandidate bytes1 valid1)' \
  's/let signed1 = signCandidate secret digest \(injectedCandidate bytes1 valid1\)/let signed1 = signed0/'
expect_route_red 'M16 candidate-1 and exhaustion signing seam disconnected'

apply_mutation M-secret-reducer "$WORK/pds/lib/secp256k1.mdk" \
  'let r = scFromFixedBytesReduce (feToBytes x)' \
  's/let r = scFromFixedBytesReduce \(feToBytes x\)/let r = scFromBytesReduce (feToBytes x)/'
expect_route_red 'secret r conversion restored to the public branch-bearing reducer'

cmp "$ROOT/pds/lib/secp256k1.mdk" "$WORK/pds/lib/secp256k1.mdk" >/dev/null
cmp "$ROOT/pds/test/vectors/wycheproof_secp256k1_sha256_p1363.txt" "$WORK/pds/test/vectors/wycheproof_secp256k1_sha256_p1363.txt" >/dev/null
cmp "$ROOT/pds/tools/gen_signing_corpus.sh" "$WORK/pds/tools/gen_signing_corpus.sh" >/dev/null
pass 'all contract mutations restored task-owned blobs byte-exactly'

closure_walk_control

MEDAKA_ROOT="$ROOT" MEDAKA_STRICT=1 ct_build_ir build "$INTERNAL_SOURCE" -o "$WORK/signing-internal" --keep-ir > "$WORK/internal-build.log" 2>&1 || {
  cat "$WORK/internal-build.log" >&2
  fail 'native internal signing evidence probe builds'
}
BIN="$WORK/signing-internal"
IR="$WORK/signing-internal.ll"
index_ir_functions "$IR"
"$BIN" > "$WORK/run.out" 2>&1 || { cat "$WORK/run.out" >&2; fail 'native signing closure carrier runs'; }
[ "$(tail -1 "$WORK/run.out")" = 'PASS signing-value-carrier' ] || fail 'native signing closure carrier returns expected signature and witnesses'
pass 'native internal carrier retains the exact signature plus candidate-1/exhaustion and raw rejection witnesses'

collect_full_closure mdk_lib_secp256k1__ecdsaSignDigestForTest
closure_grade=$(grade_list "$WORK/full-closure.lst" | awk '{print $1 " " $2}')
# Re-derived when `sha256AssumeByteDomain` was parameterized into
# `sha256ResumeFrom` (State/prior-byte-count) plus its zero-offset
# caller (S-hmac-midstate). Measured against the previous closure, symbol by
# symbol: `mdk_crypto_sha256__buildTail` is gone (folded into
# `mdk_crypto_sha256__buildTailWithTotal`, now called directly), and
# `mdk_crypto_sha256__sha256ResumeFrom` is new; every other symbol,
# including `mdk_crypto_sha256__sha256AssumeByteDomain` itself, is unchanged.
# `mdk_crypto_sha256__sha256FoldKeyBlock` is NOT in this closure — the direct-call
# `hmacSha256FixedBytes` path this carrier reaches never calls it, only
# `hmacSha256Key`/`hmacSha256WithKey` do, and neither is on this route. 172
# definitions after, 171 before.
# Re-derived when SHA-256's words moved from masked `Int` to `U32`, measured
# symbol by symbol against the previous closure: `mdk_crypto_sha256__mask32`,
# `mdk_crypto_sha256__rotr32` and the `mdk_force_crypto_sha256__{h0Init,k}`
# thunks are gone; eleven `mdk_u32__` helpers entered (`bitAnd`, `bitOr`,
# `bitXor`, `bitNot`, `shiftLeft`, `shiftRight`, `rotateLeft`, `rotateRight`,
# `rotateAmount`, `truncate`, `toInt`), plus `mdk_impl_Int_display`, which only
# the shift helpers' negative-amount panic message calls. 180 definitions.
# Re-derived when the field and scalar limb arithmetic moved to U64
# expressions over Int storage (#3427), symbol by symbol against the grade
# above. Seven lazy-constant thunks left, because the masks and fold constants
# are U64 constants and a U64 constant is static data:
# `mdk_force_lib_field__{foldHi,foldLow,limbMask,r0,r1,topMask}` and
# `mdk_force_lib_scalar__limbMask`. One u64 helper entered,
# `mdk_u64__shiftLeft`: the byte codecs' `limbsOfBytesGo`/`toBytesGo` in
# field.mdk shift by the public counter `accBits`, and a non-literal shift is
# a wrapper call (its only branches test the amount). Every other U64
# operation is an inline kernel. `mdk_impl_Int_display`, which that wrapper's
# negative-amount panic calls, was already present. 174 definitions.
# Re-derived at N5 against the base 157-definition closure (the N5 emitter
# commit with the 10x26 field and 16 x 16 scalar), as the union of the two
# re-limbings measured separately. The field's move to 5x52 retires its per-limb
# loops (addGo, carryChain, carryFoldRound, carryPass, carryPassGo,
# feNegateCtGo, feSelectGo, feZeroBorrow, foldCopy, foldGo, foldHigh,
# limbsOfBytesGo, mulAccum, mulAccumRow, reduceCarry, selectPCandidate,
# subPCandidate, subPSelect, toBytesGo), the pLimbs force and u64's shiftLeft
# worker, and enters the raw workers canonicalizeLimbs__rw, subPSelect__rw,
# carryOut__rw, zeroBitOf__rw, wordAt__rw, putWord__rw and u64's bitNot__rw:
# 143 definitions alone. The scalar's move to 8 x 32 retires 28 (the four lazy
# Int constant arrays and nWide, every per-limb recursive loop, reduceFixed,
# reduceWide, subNSelect's array form and wideOfRaw) and enters 5 (beWord,
# reduce256, zeroLimbsBit, reduce512__rw, subNSelect__rw): 134 alone. Together
# 157 - 14 - 23 = 120, and no definition outside the two modules differs
# between the branches.
# Re-derived when SHA-256 and HMAC moved onto `Bytes` (S-crypto-bytes),
# symbol by symbol against the 120-definition closure above. Out:
# `mdk_crypto_hmac__hmacSha256FixedBytes`, `mdk_crypto_sha256__sha256FixedBytes`
# and `mdk_crypto_sha256__sha256AssumeByteDomain` (the entries themselves are
# gone), and the five `Array Int` helpers the old schedule's key-pad `concat`
# reached (`mdk_array__{blit,concat,concatBlitAll,concatLookup,concatTotal}`).
# In: `mdk_crypto_hmac__hmacSha256` and `mdk_crypto_sha256__sha256` (the
# entries the schedule now calls), `mdk_crypto_hmac__fillPad` (the key pad is
# a 64-byte block filled with the pad byte, then xored with the key), and eight
# `mdk_bytes__` helpers: `fromArrayAssumeByteDomain`/`toArray` (the guard's
# doors), `lendByteBlockUnsafe`/`adoptByteBlockUnsafe` (the hash reads its
# input's block and adopts its digest block), `length`, and
# `concat`/`concatFill`/`concatLength` (the ipad/opad concatenation, over a
# two-element list). None of the eight reads a byte to decide anything; the
# control grade below counts their branches. 123 definitions.
# Re-derived 2026-09-27 when the signing stack moved to `Bytes`, symbol by
# symbol against the 123 above. Out: the field
# and scalar public byte validators (`byteArrayOk`, `byteRangeGo` in each),
# the scalar's per-element byte scan (`scanSecretBytes`, `secretByteBit`),
# `copySignatureHalf` (the one `copyBytesInto` now serves), the guard's two
# doors (`mdk_bytes__fromArrayAssumeByteDomain`, `mdk_bytes__toArray`) and
# `mdk_core__not`, which only the validators called. In: the `Bytes` index
# (`mdk_impl_zZbytes_2e_Bytes_index`, `mdk_bytes__byteAt`), the constant
# tables' `mdk_bytes__fromU8Array`/`fromU8ArrayFill`, the scratch buffers'
# `mdk_mut_bytes__{make,setInPlace,fill,fillFrom,freeze}`, the scalar's
# `putLimb__rw`, the RFC 6979 `filledBytes`, and the byte conversions
# `mdk_u8__toInt`, `mdk_u8__truncateU64__rw`, `mdk_u64__fromU8__rw`. 127
# definitions.
# Re-derived 2026-11-05 for literal-only top-level values becoming eager
# static globals (a global is lazy only when its initializer is not
# speculation-safe, and the Num Int `fromInt` fold leaves a literal constant
# with nothing that makes it so), symbol by symbol against the 127 above.
# Out, and nothing in: the eight lazy-constant thunks
# `mdk_force_crypto_hmac__blockBytes`, `mdk_force_lib_field__{feOne,feZero}`,
# `mdk_force_lib_hmac_sha256__keyBytes`, `mdk_force_lib_scalar__{scOne,scZero}`
# and `mdk_force_lib_secp256k1__{pointInfinity,rfc6979ByteCount}`. Each was a
# constant whose only control was its own public init-state switch; its
# callers now load the static global. The five thunks left
# (`expPMinus2`, `expNMinus2`, `generatorX`, `generatorY`, `pointGenerator`)
# are constants too, with public initializers. 119 definitions.
# The closure holds no definition that only forwards its parameters to an
# extern or a constructor (or returns its one parameter): the Core IR pass
# `inline-trivial-calls` unfolds those into their callers, so the pin counts
# 113 definitions and a branch-free wrapper must not reappear as a symbol.
# Re-derived for strict top-level initialisation (#4945): every top-level
# value is computed once by its module's initialiser before `main`, so no
# signing path calls a value thunk. Measured against the 113 above, symbol by
# symbol. Out, and nothing in: the five remaining thunks
# `mdk_force_lib_field__expPMinus2`, `mdk_force_lib_scalar__expNMinus2` and
# `mdk_force_lib_secp256k1__{generatorX,generatorY,pointGenerator}`, and the
# helpers only their public initializers called: `mdk_bytes__fromU8Array`,
# `mdk_bytes__fromU8ArrayFill`, `mdk_lib_field__{canonicalize,feFromBytesReduce,limbsOfBytes,wordAt__rw}`.
# 102 definitions.
# Re-derived for the Core inliner (`inline-small-calls`), symbol by symbol
# against the 102 above. Out, and nothing in: `mdk_mut_bytes__make`. Every
# scratch buffer on this route has a literal length, which decides make's
# negative-length guard, so each caller allocates the MutBytes cell around
# `mdk_byteblock_make` itself. 101 definitions.
# Re-derived for the literal-forwarding unfolding (`ForwardWithLiteral` in
# compiler/ir/core_opt_unfold.mdk), symbol by symbol against the 101 above:
# this list plus `mdk_u64__bitNot__rw`, sorted, grades as the earlier pin
# `502766612 2949`. Out, and nothing in: that worker. `U64.bitNot x` is
# `u64BitXor x 0xFFFFFFFFFFFFFFFF`, a wrapper that forwards its parameter and
# one literal, so each caller now does the xor itself against the same static
# U64 constant the worker read. 100 definitions.
# Re-derived 2026-12-18 for the stdlib renames, symbol by symbol against the
# 100 above: `mdk_crypto_hmac__hmacSha256` is `mdk_crypto_hmac__sha256`,
# `mdk_crypto_sha256__sha256` is `mdk_crypto_sha256__digest`,
# `mdk_crypto_sha256__sha256ResumeFrom` is `mdk_crypto_sha256__resumeFrom` and
# `mdk_mut_bytes__fill` is `mdk_mut_bytes__fillInPlace`. The earlier list with
# those four names rewritten, sorted, is this list byte for byte. Nothing
# entered or left. 100 definitions.
# Re-derived when the walk began to follow every mention of a definition rather
# than each `call i64` alone, symbol by symbol against the 100 above. Two enter
# and none leaves: the byte accessor `processFullBlocks` passes to
# `compressBlock` (`mdk.gen.lambda.<crypto.sha256>..N`, which reads a message
# byte) and `mdk.vectorcall.1`, the adapter an unknown call enters it through.
# No narrow-result worker is reachable today. 102 definitions.
[ "$closure_grade" = '2629888741 3028' ] || fail "emitted transitive closure drifted ($closure_grade)"
# Two of the modules live in stdlib/crypto/, which mangles as `crypto_` rather
# than `lib_`, and one is stdlib/u32.mdk, so the prefixes are spelled out
# rather than built from a module name.
for prefix in mdk_lib_field__ mdk_lib_scalar__ mdk_crypto_sha256__ mdk_crypto_hmac__ mdk_u64__ \
  mdk_u32__ mdk_lib_hmac_sha256__ mdk_lib_secp256k1__
do
  grep -F -q "$prefix" "$WORK/full-closure.lst" || fail "emitted closure reaches $prefix"
done
if grep -F -q 'mdk_crypto_sha256__byteDomainOk' "$WORK/full-closure.lst"; then
  fail 'signing HMAC closure re-entered the secret-derived public byte-domain scan'
fi
pass "emitted LLVM closes every transitive helper from the signing carrier ($(wc -l < "$WORK/full-closure.lst") definitions)"

cp "$WORK/full-closure.lst" "$WORK/signing-full-closure.lst"
collect_full_closure mdk_lib_secp256k1__signCandidate
if grep -E -q 'mdk_lib_scalar__(byteArrayOk|byteRangeGo)' "$WORK/full-closure.lst"; then
  fail 'secret signCandidate closure reaches the public byte validator'
fi
grep -F -q 'mdk_lib_scalar__scFromFixedBytesReduce' "$WORK/full-closure.lst" || fail 'secret signCandidate closure contains the admitted-byte scalar reducer'
pass 'secret signCandidate LLVM closure excludes byteArrayOk/byteRangeGo and contains the admitted-byte reducer'
cp "$WORK/signing-full-closure.lst" "$WORK/full-closure.lst"

write_control_manifest > "$WORK/control.manifest"
control_grade=$(grade_list "$WORK/control.manifest" | awk '{print $1 " " $2}')
# Same closure change as above (S-hmac-midstate). Measured row-wise: the
# `mdk_crypto_sha256__buildTail` row is gone, `mdk_crypto_sha256__sha256ResumeFrom`
# gains a row identical in shape to the one `mdk_crypto_sha256__sha256AssumeByteDomain`
# already carried (a straight-line fold, no branch), and every other row is
# unchanged; no branch anywhere in the closure tests a byte.
# Re-derived for the same `U32` move as the closure grade above, row by row.
# The SHA-256 rows keep their branch counts (compressRounds 2, compressBlock 1,
# extendSchedule 1, the rest 0) and lose calls, since `+` on a `U32` is inline;
# digestWord gains the one `toInt` call. The new rows' branches all test the
# shift or rotate amount, never the word: shiftLeft and shiftRight 3 each
# (amount below 0, amount 32 or more, the guard chain's closing `otherwise`),
# rotateAmount 2 (the constant 32 divisor's zero checks), rotateLeft 1
# (amount 0). Every SHA-256 call site passes a literal amount. The bit helpers,
# truncate and toInt have no branch, and Int_display has none either.
# Re-derived for #3427 and the Int overflow trap (#3377), row by row against
# the grade above, with a trap-branch column added (see
# write_control_manifest). No row's control-branch column grew. Four fell,
# because zero-divisor tests they already had now count as traps:
# processTail 1 -> 0, sha256ResumeFrom 1 -> 0, scalarLadder 3 -> 1,
# u32 rotateAmount 2 -> 0. The index column fell by one in feSelectGo,
# scSelectGo and the scalar toBytesGo, each now reading a limb once and
# binding it. The trap branches are all on counters, lengths, indexes and
# shift/rotate amounts: the limb helpers' are proven public by
# constant_time_reductions.sh (ovf_operands_public) and the ladder's by
# constant_time_public_key.sh (branches_public), and the memcheck arm below
# reports any that a key byte reaches. In the call column the limb helpers
# fell, since Int bit calls and constant forces became inline U64 kernels
# (carryPassGo 13 -> 7, subPCandidate 17 -> 9, feZeroBorrow 7 -> 3, ...);
# secretByteBit fell 3 -> 0. The secret condition bits combine through the
# Int bit helpers instead of `* -` and carry zero trap branches:
# signCandidate 17 -> 24, selectSigningCandidates 5 -> 8, pointAddComplete
# 40 -> 43, scSecretCandidate32 7 -> 9, scHighBit 2 -> 3, secretNonzeroBit
# 1 -> 2. U64 arithmetic allocates nothing in any of these rows.
# Re-derived at N5, row by row: every field row equals the field branch's and
# every scalar row the scalar branch's, and the only other row that moved is
# u64's shiftLeft__rw (2 branches, the public codec counter) giving way to
# bitNot__rw (none). Every row on the arithmetic path of either module has 0
# control branches and 0 trap branches; the index column counts literal-index
# limb reads. The rows with branches test public values only: powGo and
# expBit the public exponent and bit counter, byteArrayOk/byteRangeGo and
# fe/scFromBytesReduce the public byte validation, scanSecretBytes and
# scSecretCandidate its public counter and length, rawFe/rawSc the constructor
# dispatch; wordAt__rw/putWord__rw's 7 traps each are the public `off + k`
# offsets of the field's byte codecs.
# Re-derived for SHA-256 and HMAC on `Bytes` (S-crypto-bytes), row by row
# against the grade above; the closure change is the one described at the
# closure grade. Every row that left had only public control. Of the rows that
# entered, the branches all test public shape: `mdk_bytes__concat`,
# `adoptByteBlockUnsafe` and `fromArrayAssumeByteDomain` have none;
# `lendByteBlockUnsafe`, `length` and `toArray` have 1 each, the `Bytes`
# constructor tag; `concatLength` 2 and `concatFill` 3, the two-element list's
# cons/nil and the `Bytes` tag; `hmacSha256` 1, the public key-length test
# before normalization; `fillPad` 1 branch and 1 trap, its counter against the
# constant 64. No surviving row's branch column moved. The byte reads and
# writes are now runtime block accesses, which none of the Array columns
# count: `fillKeyPad` lost its index and write (1 -> 0 each), and
# `buildTailWithTotal` (1 -> 0), `digestWord__rw` (4 -> 0) and `writeLenGo`
# (1 -> 0) lost their `setInPlace` writes. The call column moved with them:
# buildTailWithTotal 5 -> 3, digestWord__rw 12 -> 8, writeLenGo 4 -> 3,
# digestBytes 9 -> 10, processTail 1 -> 2, sha256ResumeFrom 4 -> 6,
# keyPad 3 -> 6, and the guard hmacSha256FixedKey 2 -> 5 (its two unchecked
# doors and the `toArray` back).
# Re-derived 2026-09-27 for the signing stack on `Bytes`, row by row
# against the grade above; the closure change is the one at the closure
# grade. No surviving row's branch column grew, and two fell:
# feFromBytesReduce and scFromBytesReduce 2 -> 1, their byte-domain scan gone
# (the one left is the public length test). Every row that left held only
# public control or, in scanSecretBytes and secretByteBit, the fixed-control
# scan the type now makes unnecessary. The rows that entered branch on public
# shape only: the `Bytes` index 3 and MutBytes.setInPlace 3 (the constructor
# tag and the two tests of the public index), MutBytes.make 1 (a negative
# length), freeze 1 (the tag), fill 1 and fillFrom 2 (the tag and the public
# counter), fromU8ArrayFill 2 (its counter over a public constant table);
# byteAt, filledBytes, putLimb__rw's three traps (the public offset) and the
# u8/u64 conversions have no source branch. The byte reads and writes are now
# `Bytes`/MutBytes calls, which the index/write/make columns (Array calls)
# do not count, so those columns fell to 0 in wordAt__rw, putWord__rw,
# feToBytes, limbsOfBytes, expBit (both), scalarLadder, copyBytesInto,
# rfc6979Initialize, rfc6979Message33/97, scSecretCandidate32 and
# signatureBytes, and the call column rose with them (wordAt__rw and
# putWord__rw 8 -> 16, scToBytes 9 -> 19, beWord 0 -> 4, and so on).
# hmacSha256FixedKey fell 5 -> 3 calls, its doors gone.
# Re-derived 2026-10-12 for the emitters reading binder stamps (#4047), row
# by row against the grade above. Two rows moved and no branch column did:
# `mdk_bytes__concatLength` and `mdk_bytes__concatFill` each went from 3
# calls and 0 traps to 2 calls and 1 trap. The `acc + length b` and
# `off + n` sums, whose operands now have Int stamps, are inline
# overflow-checked adds instead of a generic numeric call; the trap tests the
# public running length.
# Re-derived 2026-10-14 for flat String `++` chains, row by row against the
# grade above. Five rows moved and only the call column did: a chain of three
# or more String operands is now one `mdk_string_append_n` call, where the
# left-nested chain was one `mdk_string_append` per `++`. The chains are the
# interpolated messages of panics on public guards, not on the emitter's own
# trap branches: the u32 shift wrappers' negative-amount guard, inlined into
# the SHA round and schedule, and the 32-byte length checks. Every chain is
# three operands, a literal around `Int_display` of a literal-derived shift
# amount or of the public input length, or a caller's literal label. So
# `compressRounds__rw` went 63 -> 51 (12 chains) and `extendSchedule` 54 -> 44
# (10), and `feFromBytesReduce`, `scFromBytesReduce` and `rfc6979Require32`
# each lost one. In all 127 rows the callee multiset differs only by
# `mdk_string_append` giving way to `mdk_string_append_n`, and no branch,
# comparison, index, set, make, copy or trap column moved. Each chain also
# adds a three-word stack `alloca` and its stores in the panic block, which no
# column counts. Other constant names (`@.strc`, `@.u64c`, one lifted lambda)
# are renumbered, with identical definitions.
# Re-derived 2026-11-05 for the eager literal constants at the closure grade,
# row by row against the 127 rows above. The eight thunk rows left; each was
# `0 0 0 0 0 0 0 0` but pointInfinity's (3 calls, its JPoint fields), since
# a thunk's init dispatch is a `switch` on the public init state, which no
# column counts. Fourteen rows lost exactly one call, the force of a thunk
# that left, and moved in no other column: fillPad 2 -> 1, hmacSha256 9 -> 8
# and keyPad 6 -> 5 (blockBytes), hmacSha256FixedKey 3 -> 2 (keyBytes),
# feInverse 2 -> 1 and the pointGenerator thunk 3 -> 2 (feOne), scInverse
# 2 -> 1 and signCandidate 24 -> 23 (scOne), scSecretCandidate 3 -> 2 (scZero),
# filledBytes 4 -> 3 and rfc6979Require32 3 -> 2 (rfc6979ByteCount),
# pointAddComplete 43 -> 42, pointCanonicalize 3 -> 2 and scalarMultiplySecret
# 3 -> 2 (pointInfinity). One row grew: `mdk_crypto_sha256__fillFirst16` went
# from `1 0 0 1 0 0 2 1` to `5 0 0 1 0 0 12 8`, because scheduleWord is now
# lowered inline there instead of called as `scheduleWord__rw`. That worker
# returns `i32`, and the closure walk follows `call i64 @` only, so its body
# was in the binary but never in this manifest; the inlined block equals it
# instruction for instruction (SSA names and labels aside). Its four control
# branches test the `byteOf` closure's header word on the call fast path (the
# accessor's arity, never a byte), its seven traps are the overflow checks of
# `i * 4` and `i * 4 + k` on the public counter, and its ten calls are the four
# `__mdk_apply` slow paths, three `mdk_shift_left` by a literal amount and
# three `mdk_bit_or`. The bytes reach only the shifts and ors. No other row moved.
# Re-derived for strict top-level initialisation (#4945), row by row against
# the rows above. The eleven rows that left the closure grade left here. Three
# rows lost exactly one call, the force of a thunk that left, now a load of
# the initialised global, and moved in no other column: the field `expBit`
# 7 -> 6 (expPMinus2), the scalar `expBit` 7 -> 6 (expNMinus2) and
# signCandidate 23 -> 22 (pointGenerator). No other row moved.
# Re-derived for the Core inliner (`inline-small-calls`), row by row against
# the rows above. The `mdk_mut_bytes__make` row left with its closure symbol.
# compressRounds__rw lost 12 branches and extendSchedule 14, each a test the
# inliner decides: the U32 helpers inlined into both carry a guard whose last
# arm is `otherwise`, which used to load core's `otherwise` and branch on it
# (12 and 10), and two shifts by a literal amount in extendSchedule no longer
# test the amount against zero (4 branches, with the panic message's two
# `mdk_int_to_string` and two `mdk_string_append_n` calls, 44 -> 40). Every
# branch that left tested a constant; no column grew and no other row moved.
# The control grade pins every surviving row's branch, comparison, index, write,
# copy and trap columns, and counts each call to an unfolded wrapper as no call.
# A row's call column therefore excludes `adoptByteBlockUnsafe` (the `Bytes`
# constructor's allocation is not a call), `u32.toInt`, `u8.toInt` and the
# `String` display of a public length-panic message. The `make` column counts
# `arrayMake`, the extern that an `array.make` call unfolds to.
# Re-derived for the literal-forwarding unfolding, row by row against the rows
# above. The `mdk_u64__bitNot__rw` row (no branch, no call) left with its
# closure symbol, and `mdk_lib_field__carryOut__rw`, the one body that still
# called it, lost that call (1 -> 0) and moved in no other column. No other
# row moved.
# Re-derived for the simplifier's `otherwise` fold (a guard on the prelude's
# `otherwise` is its arm, wherever no binder rebinds it), row by row against
# the rows above. `mdk_mut_bytes__fillFrom` lost one branch (2 -> 1): its
# second guard is `| otherwise`, which loaded core's `otherwise` and branched
# on it. The branch tested a constant; no column grew and no other row moved.
# Re-derived 2026-12-18 for the stdlib renames: the four rows named at the
# closure grade above carry their new symbol names and the same eight counts,
# and no other row moved.
# Re-derived for the walk that follows every mention, row by row against the
# rows above. The two rows of the two symbols that entered are new and no other
# row moved: the lambda has no control branch, one call (the runtime block read)
# and one trap, the overflow check of the public offset `base + j`; the adapter
# is straight-line. A `switch` counts in the branch column with `br i1`; no
# definition in the closure has one.
[ "$control_grade" = '1701481707 4688' ] || fail "emitted control/index/allocation manifest drifted ($control_grade)"
pass 'emitted helper bodies retain the audited branch/index/allocation shape; only fixed public controls remain'

for symbol in \
  mdk_lib_secp256k1__ecdsaSignDigestForTest \
  mdk_lib_secp256k1__ecdsaSignFixed \
  mdk_lib_secp256k1__signCandidate \
  mdk_lib_secp256k1__selectSigningCandidates \
  mdk_lib_secp256k1__rfc6979NonceSchedule \
  mdk_lib_hmac_sha256__hmacSha256FixedKey \
  mdk_crypto_hmac__sha256 \
  mdk_crypto_sha256__resumeFrom \
  mdk_lib_secp256k1__scalarLadder \
  mdk_lib_secp256k1__pointAddComplete \
  mdk_lib_scalar__scInverse \
  mdk_lib_scalar__scSelect \
  mdk_lib_scalar__scHighBit \
  mdk_lib_scalar__scNegateCt
do
  grep -F -q "$symbol" "$WORK/full-closure.lst" || fail "emitted closure manifest contains $symbol"
done
pass 'emitted closure contains RFC/HMAC/SHA, both complete point paths, inverse, arithmetic validity/low-S/first-valid, and compact carrier'

# Clang may inline wrappers, so require the audited non-inlined leaves rather
# than pretending every emitted definition survives as a symbol.
# The HMAC schedule, `Hmac.sha256`, is inlined into its only caller here, the
# 32-byte guard, so the leaf pinned for it is the guard,
# mdk_lib_hmac_sha256__hmacSha256FixedKey, which carries the inlined schedule,
# and beside it the SHA-256 body that schedule calls,
# mdk_crypto_sha256__resumeFrom. The schedule is still pinned by
# source text above and by the IR closure manifests, which read definitions
# rather than surviving link-time symbols.
#
# mdk_crypto_sha256__compressRounds and mdk_lib_scalar__scNegateCt stood in this list
# until `medaka build` linked the runtime through ThinLTO (#3374). That link
# inlines both into their callers, so neither survives as a symbol. What is
# lost is only the claim that each is a distinct function in the linked binary.
# Their constant-time shape is still caught where their definitions always
# exist: scNegateCt by the low-S route pin in internal_source_routes_ok (red
# under M09) and by the emitted closure manifest above; compressRounds by the
# exact control grade over the emitted closure, which counts its branches,
# comparisons and indexing. Every symbol below carries `@noinline` in its
# source, so it survives however the link inlines; the HMAC/SHA leaves among
# them keep the schedule in the link.
for symbol in \
  mdk_lib_secp256k1__signCandidate \
  mdk_lib_secp256k1__rfc6979NonceSchedule \
  mdk_lib_hmac_sha256__hmacSha256FixedKey \
  mdk_crypto_sha256__resumeFrom \
  mdk_lib_secp256k1__scalarLadder \
  mdk_lib_secp256k1__pointAddComplete \
  mdk_lib_secp256k1__pointDoubleComplete \
  mdk_lib_scalar__scInverse \
  mdk_lib_scalar__scSelect
do require_native_symbol "$symbol"; done
pass 'linked native code retains the audited HMAC/SHA, two-signature, point, inverse, and arithmetic-selection topology'

disassemble mdk_lib_secp256k1__signCandidate "$WORK/signCandidate.asm"
if grep -F -e "$(physical_symbol mdk_lib_scalar__scFromBytesReduce)" \
  -e "$(physical_symbol mdk_lib_scalar__byteArrayOk)" \
  -e "$(physical_symbol mdk_lib_scalar__byteRangeGo)" "$WORK/signCandidate.asm" >/dev/null; then
  fail 'linked signCandidate path calls the public branch-bearing scalar reducer'
fi
pass 'linked signCandidate path excludes scFromBytesReduce/byteArrayOk/byteRangeGo'

# The runtime bit helpers are C, below every generated Medaka helper, and a
# helper that grew a conditional jump would invalidate the arithmetic proof.
# They are not checked as linked symbols of their own: `medaka build` links the
# runtime into the program's ThinLTO unit (#3374), which inlines them into each
# caller, so no such symbol survives. Instead a straight-line witness over
# exactly the helpers under audit is built, and it is reached only as a function
# value, so its body survives as a linked symbol. A helper that grew a branch
# puts a conditional jump into that body wherever it is inlined. Under the plain
# link (MEDAKA_NO_LTO, or a toolchain without lld) the helpers stay calls, and
# every function the witness calls is disassembled in turn.
witness_disassemble() {
  case $(uname -s) in
    Darwin) otool -tvV "$1" | awk -v label="_$2:" '$0 == label { p=1; next } p && /^_[A-Za-z0-9_.$]+:$/ { exit } p { print }' > "$3" ;;
    *) objdump -d --disassemble="$2" "$1" > "$3" ;;
  esac
  [ -s "$3" ] || fail "native disassembly exists for $2"
}

# One line per control transfer: `target <symbol>` for a direct call or tail
# jump to a named function, `stray <mnemonic>` for anything else (a conditional
# jump, an indirect transfer, a jump within the function). A straight-line
# function has no strays.
witness_transfers() {
  awk '
    match($0, /[[:space:]](j[a-z]+|call[a-z]*|b|bl|br|blr|b\.[a-z]+|cbn?z|tbn?z)[[:space:]]/) {
      op = substr($0, RSTART + 1, RLENGTH - 2)
      rest = substr($0, RSTART + RLENGTH)
      if (op ~ /^(jmp[a-z]*|call[a-z]*|b|bl)$/) {
        if (rest ~ /^[[:space:]]*([0-9a-f]+[[:space:]]+)?<[A-Za-z0-9_.$]+>[[:space:]]*$/) {
          sub(/^[^<]*</, "", rest); sub(/>.*$/, "", rest); print "target " rest; next
        }
        if (rest ~ /^[[:space:]]*_[A-Za-z0-9_.$]+[[:space:]]*$/) {
          gsub(/[[:space:]]/, "", rest); sub(/^_/, "", rest); print "target " rest; next
        }
      }
      print "stray " op
    }' "$1"
}

check_bit_witness() {
  expected_one=$1
  expected_two=$2
  expr=$3
  shift 3
  helpers=" $* "
  # @noinline keeps the witness a linked symbol: whether clang folds the
  # one-element list and drops the eta wrapper varies with the clang version.
  src="$WORK/bit_witness.mdk"
  bin="$WORK/bit_witness"
  printf '%s\n' \
    '@noinline' \
    'ctBitWitness : Int -> Int -> Int' \
    "ctBitWitness a b = $expr" \
    '' \
    'applyWitness : List (Int -> Int -> Int) -> Int -> Int -> Int' \
    'applyWitness [] acc _ = acc' \
    'applyWitness (f :: rest) acc b = applyWitness rest (f acc b) b' \
    '' \
    'otherWitness : Int -> Int -> Int' \
    'otherWitness a b = bitOr a b' \
    '' \
    'main =' \
    '  let n = length (args ())' \
    '  let fs = if n > 0 then [ctBitWitness] else [otherWitness]' \
    '  println (applyWitness fs (12345 + n) (678 + n))' > "$src"
  MEDAKA_STRICT=1 ct_build_ir build "$src" -o "$bin" --keep-ir > "$WORK/bit-witness-build.log" 2>&1 || {
    cat "$WORK/bit-witness-build.log" >&2
    fail 'bit-helper witness builds'
  }
  # Runtime selection keeps the audited closure reachable through optimization.
  [ "$("$bin")" = 12991 ] || fail 'bit-helper alternate path executes'
  [ "$("$bin" one)" = "$expected_one" ] || fail 'bit-helper witness executes with one argument'
  [ "$("$bin" one two)" = "$expected_two" ] || fail 'bit-helper witness executes with two arguments'
  pass 'bit-helper runtime selection and operands produce the expected results'
  awk '/^define i64 @[A-Za-z0-9_]*__ctBitWitness\(/ { p=1 } p { print } p && /^}/ { exit }' "$bin.ll" > "$WORK/bit-witness.ll"
  [ -s "$WORK/bit-witness.ll" ] || fail 'emitted bit-helper witness exists'
  [ "$(grep -c '^  br ' "$WORK/bit-witness.ll" || true)" -eq 0 ] || fail 'emitted bit-helper witness is straight-line'
  for helper in $helpers; do
    grep -F -q "call i64 @$helper(" "$WORK/bit-witness.ll" || fail "emitted bit-helper witness calls $helper"
  done
  pass "emitted bit-helper witness is straight-line over $*"
  witness_symbol=mdk.user.6d363236393734356637373639373436653635373337335f5f63744269745769746e657373
  pending=$(nm "$bin" | awk -v prefix="$witness_symbol" '{ name=$3; sub(/^_/, "", name); if (index(name, prefix) == 1) print name }')
  [ -n "$pending" ] || fail 'linked bit-helper witness symbol exists'
  pass 'linked bit-helper witness symbol exists'
  visited=' '
  while [ -n "$pending" ]; do
    next_round=
    for symbol in $pending; do
      case $visited in *" $symbol "*) continue ;; esac
      visited="$visited$symbol "
      witness_disassemble "$bin" "$symbol" "$WORK/witness-$symbol.asm"
      witness_transfers "$WORK/witness-$symbol.asm" > "$WORK/witness-$symbol.transfers"
      strays=$(grep -c '^stray ' "$WORK/witness-$symbol.transfers" || true)
      [ "$strays" -eq 0 ] || fail "linked $symbol has no conditional jumps (got $strays: $(grep '^stray ' "$WORK/witness-$symbol.transfers" | tr '\n' ' '))"
      for target in $(sed -n 's/^target //p' "$WORK/witness-$symbol.transfers"); do
        case "$helpers" in *" $target "*) next_round="$next_round $target"; continue ;; esac
        case $target in
          "$witness_symbol"|"$witness_symbol".llvm.*) next_round="$next_round $target" ;;
          *) fail "linked $symbol calls only the witness and its helpers (found $target)" ;;
        esac
      done
    done
    pending=$next_round
  done
  pass "linked bit-helper witness and every helper it still calls have no conditional jumps"
}

# Since #3377 the Int shift helpers branch on the AMOUNT (a negative amount
# panics; 63 or more saturates), never on the shifted value. Every witness
# amount here is a literal or `bitAnd b 7`, which the optimizer proves lies in
# 0..7, so both amount tests fold away and the linked body must still be
# straight-line. A surviving conditional jump would therefore be a branch on
# the value, which is what this witness exists to catch. The limb and ladder
# shift amounts are public (docs/design/ATPROTO-PDS-CONSTANT-TIME.md §5.1).
check_bit_witness -21694 -17709 'bitXor (bitAnd a b) (bitOr (shiftRight a (bitAnd b 7)) (shiftLeft (bitNot b) 5))' \
  mdk_bit_and mdk_bit_or mdk_bit_xor mdk_bit_not mdk_shift_left mdk_shift_right

MEDAKA_ROOT="$ROOT" MEDAKA_STRICT=1 ct_build_ir build "$PUBLIC_SOURCE" -o "$WORK/signing-public" --keep-ir > "$WORK/public-build.log" 2>&1 || {
  cat "$WORK/public-build.log" >&2
  fail 'native public signing consumer builds'
}
BIN="$WORK/signing-public"
IR="$WORK/signing-public.ll"
index_ir_functions "$IR"
"$BIN" > "$WORK/public-run.out" 2>&1 || { cat "$WORK/public-run.out" >&2; fail 'native public signing consumer runs'; }
[ "$(tail -1 "$WORK/public-run.out")" = 'PASS public-signing-consumer' ] || fail 'public signing consumer returns its distinct PASS'
pass 'public-only carrier exercises all eight APIs at compressed G, the RFC 6979 compact bytes, and self-verification'

for symbol in \
  mdk_lib_sign__secretKeyFromBytes \
  mdk_lib_sign__publicKeyFromCompressed \
  mdk_lib_sign__publicKeyCompressed \
  mdk_lib_sign__publicKeyForSecret \
  mdk_lib_sign__signatureFromCompact \
  mdk_lib_sign__signatureCompact \
  mdk_lib_sign__signCommitDigest \
  mdk_lib_sign__verifyDigest
do
  grep -F -q "define i64 @$symbol(" "$IR" || fail "public driver IR defines wrapper $symbol"
done
pass 'public driver IR defines all eight consumer wrappers'

collect_full_closure mdk_lib_sign__signCommitDigest
cp "$WORK/full-closure.lst" "$WORK/public-signing-closure.lst"
collect_full_closure mdk_lib_sign__publicKeyForSecret
cp "$WORK/full-closure.lst" "$WORK/public-key-closure.lst"
LC_ALL=C sort -u "$WORK/public-signing-closure.lst" "$WORK/public-key-closure.lst" > "$WORK/public-union-closure.lst"
cp "$WORK/public-union-closure.lst" "$WORK/full-closure.lst"

grep -F -x -q 'mdk_lib_sign__signCommitDigest' "$WORK/full-closure.lst" || fail 'public union contains signCommitDigest root'
grep -F -x -q 'mdk_lib_sign__publicKeyForSecret' "$WORK/full-closure.lst" || fail 'public union contains publicKeyForSecret root'
if grep -F -q 'ForTest' "$WORK/full-closure.lst"; then
  fail 'public consumer closure reaches a ForTest symbol'
fi
for prefix in mdk_lib_field__ mdk_lib_scalar__ mdk_crypto_sha256__ mdk_crypto_hmac__ mdk_u64__ \
  mdk_u32__ mdk_lib_hmac_sha256__ mdk_lib_secp256k1__ mdk_lib_sign__
do
  grep -F -q "$prefix" "$WORK/full-closure.lst" || fail "public union reaches $prefix"
done
for symbol in \
  mdk_lib_secp256k1__ecdsaSignFixed \
  mdk_lib_secp256k1__signCandidate \
  mdk_lib_secp256k1__selectSigningCandidates \
  mdk_lib_secp256k1__rfc6979NonceSchedule \
  mdk_lib_hmac_sha256__hmacSha256FixedKey \
  mdk_crypto_hmac__sha256 \
  mdk_crypto_sha256__resumeFrom \
  mdk_lib_secp256k1__scalarLadder \
  mdk_lib_secp256k1__pointAddComplete \
  mdk_lib_secp256k1__pointDoubleComplete \
  mdk_lib_scalar__scInverse \
  mdk_lib_scalar__scSelect \
  mdk_lib_scalar__scHighBit \
  mdk_lib_scalar__scNegateCt
do
  grep -F -q "$symbol" "$WORK/full-closure.lst" || fail "public union manifest contains $symbol"
done
write_control_manifest > "$WORK/public-control.manifest"
public_closure_grade=$(grade_list "$WORK/full-closure.lst" | awk '{print $1 " " $2}')
public_control_grade=$(grade_list "$WORK/public-control.manifest" | awk '{print $1 " " $2}')
# Re-derived for SecretKey's at-rest Bytes representation, measured row by row
# against the previous 189-row union. Two definitions entered (189 -> 191):
# sign.secretScalar (1 branch, the public SecretKey tag; 2 calls, toArray and
# scFromFixedBytesReduce) and bytes.toArray (1 branch, the public Bytes tag;
# 1 call, the runtime byte-block copy). publicKeyForSecret went from 1 to 0
# branches and 1 to 2 calls, and signDigest from 5 to 4 branches and 5 to 6
# calls: each lost its SecretKey pattern's tag branch and gained the
# secretScalar call. No other row moved in any column.
# Re-derived again for the byteAt/wordAt indexing change (S-sha256-rounds),
# same shape as the internal-carrier grades above: `mdk_crypto_sha256__byteAt`'s row
# is gone (191 -> 190, inlined), `mdk_crypto_sha256__wordAt` moved to
# `0 0 1 0 0 0 1`, everything else unchanged.
# Re-derived again for the same `sha256AssumeByteDomain` parameterization as
# the internal-carrier grades above (S-hmac-midstate): `mdk_crypto_sha256__buildTail`'s
# row is gone, `mdk_crypto_sha256__sha256ResumeFrom` gains a row shaped
# like `mdk_crypto_sha256__sha256AssumeByteDomain`'s own (straight-line, no branch),
# 190 -> 191. `mdk_crypto_sha256__sha256FoldKeyBlock` does not appear — this route
# never reaches `hmacSha256Key`/`hmacSha256WithKey`, only `hmacSha256FixedBytes`.
# Re-derived again for SHA-256's move to `U32`, the same row changes as the
# internal-carrier grades above and no others: four SHA-256 definitions leave,
# the eleven `mdk_u32__` helpers and `mdk_impl_Int_display` enter (191 -> 199),
# and every new branch tests a public shift or rotate amount.
# Re-derived for #3427 and the Int trap (#3377): the same closure and row
# changes as the internal grades above (199 -> 193), plus feEqualBorrow (calls
# 11 -> 5) and dblGo (7 -> 6, the public scIsHigh path, three counter traps),
# and pointIsCanonicalInfinity (5 -> 7 calls, zero traps: its bit product is
# two bitAnd calls).
# Re-derived at N5 as for the internal grades above, against the base public
# union of 175 definitions: 160 with the field alone (its internal changes plus
# feEqualBorrow leaving, feEqualBit's row becoming 0 0 10 0 0 0 13 0), 149 with
# the scalar alone (its internal changes plus dblGo, equalGo, gteNGo and
# isZeroGo leaving the verify path's Bool predicates, and scEqualBit entering
# now that scEqual is `scEqualBit a b == 1`), 134 together. Every field row
# equals the field branch's, every scalar row the scalar branch's, and the only
# other row that moved is u64's shiftLeft__rw giving way to bitNot__rw.
# Re-derived for SHA-256 and HMAC on `Bytes` (S-crypto-bytes): the same
# closure and row changes as the internal grades above and no others, except
# that `mdk_bytes__toArray` was already in this union (secretScalar reads the
# at-rest key through it), so seven `mdk_bytes__` helpers enter here rather
# than eight. 134 -> 136 definitions.
# Re-derived 2026-09-27 for the signing stack on `Bytes`: the same closure
# and row changes as the internal grades above, plus three
# rows that only the public consumer reaches. sign.digestBytesOk and
# secp256k1.publicBytesOk leave (the digest's byte domain is the type's), so
# signDigest falls 4 -> 3 branches and ecdsaVerifyDigest 7 -> 6, each keeping
# only its public length test; secretScalar falls 2 -> 1 calls, since the
# at-rest key is passed to the reducer as it is stored, with no `toArray`.
# 136 -> 138 definitions.
# Re-derived 2026-09-30 for the `Sign` label, against the base union run
# side by side: the root moved to `signCommitDigest`, whose one row enters
# (0 branches, 1 call, to `signDigest`), and no other row moved in any
# column. 138 -> 139 definitions.
# Re-derived 2026-10-12 for the emitters reading binder stamps (#4047): the
# same two row changes as the internal grade above (concatLength and
# concatFill, 3 calls and 0 traps to 2 calls and 1 trap) and no others. The
# closure is unchanged.
# Re-derived 2026-10-14 for flat String `++` chains: the same five call-column
# changes as the internal grade above (compressRounds__rw 63 -> 51,
# extendSchedule 54 -> 44, and one call each off feFromBytesReduce,
# scFromBytesReduce and rfc6979Require32), with the same causes, no other row
# moved in any column across the 139, the callee multisets differ only by the
# append giving way to `mdk_string_append_n`, and the closure is unchanged.
# Re-derived 2026-11-05 for the eager literal constants: the same eight thunks
# leave (139 -> 131, nothing enters), the same fourteen one-call drops and the
# same fillFirst16 row as the internal grade above, plus two rows only the
# public consumer reaches, each losing the feOne/feZero forces and moving in
# no other column: affineToPoint 1 -> 0 calls and pointIsCanonicalInfinity
# 7 -> 5.
# Re-derived for strict top-level initialisation (#4945): the same eleven rows
# leave (125 -> 114, nothing enters) and the same three one-call drops as the
# internal grade above, plus two rows only the public consumer reaches, each
# losing the pointGenerator force and moving in no other column:
# ecdsaVerifyDigest 18 -> 17 and publicPointForSecret 3 -> 2.
# Re-derived for the Core inliner (`inline-small-calls`): `mdk_mut_bytes__make`
# leaves (114 -> 113, nothing enters) with the same two sha256 rows as the
# internal grade above (compressRounds__rw 43 -> 31 and extendSchedule 35 -> 21
# branches, extendSchedule 44 -> 40 calls); no public-only row moved.
# Re-derived for the literal-forwarding unfolding: `mdk_u64__bitNot__rw` leaves
# (113 -> 112, nothing enters) and carryOut__rw loses its call to it (1 -> 0),
# the same two rows as the internal grade above; no public-only row moved.
# Re-derived for the simplifier's `otherwise` fold: fillFrom loses its
# `otherwise` branch (2 -> 1), the same row as the internal grade above; the
# closure is unchanged and no public-only row moved.
# The public union is the internal grade's closure and control rows under the
# same unfolding rule, with no row beyond the public-only rows above.
# Re-derived 2026-12-18 for the stdlib renames: the same four symbols renamed
# as in the internal grade above, in the closure and in the control rows. The
# counts are unchanged and no public-only row moved.
# Re-derived for the walk that follows every mention: the same two symbols enter
# as in the internal grades above (112 -> 114, none leaves) with the same two
# control rows, and no other row moved.
if [ "$public_closure_grade" != '2893236926 3383' ] || [ "$public_control_grade" != '3433186204 5240' ]; then
  fail "public union exact grades drifted (closure=$public_closure_grade control=$public_control_grade)"
fi
pass "public-root LLVM union excludes ForTest and retains the audited signing/key topology ($(wc -l < "$WORK/full-closure.lst") definitions)"

# Same inlined-guard reasoning as the internal native-symbol list above.
# The ThinLTO link (#3374) inlines compressRounds and scNegateCt, so they left
# this list as they left the internal one. What is lost is only the claim that
# each is a distinct function in this linked binary. Both stay in the public
# union above, whose exact control grade pins their branches, comparisons and
# indexing, and scNegateCt's low-S route is pinned in source (red under M09).
# rfc6979NonceSchedule, which the link inlined in this consumer only, carries
# `@noinline` like every symbol below, and is required here again.
for symbol in \
  mdk_lib_secp256k1__signCandidate \
  mdk_lib_secp256k1__rfc6979NonceSchedule \
  mdk_lib_hmac_sha256__hmacSha256FixedKey \
  mdk_crypto_sha256__resumeFrom \
  mdk_lib_secp256k1__scalarLadder \
  mdk_lib_secp256k1__pointAddComplete \
  mdk_lib_secp256k1__pointDoubleComplete \
  mdk_lib_scalar__scInverse \
  mdk_lib_scalar__scSelect
do require_native_symbol "$symbol"; done
pass 'linked public consumer retains the audited HMAC/SHA, signing, point, inverse, and arithmetic-selection leaves'

# ── Memcheck taint over the linked -O2 binary (#3361) ─────────────────────
#
# The audits above read source, IR and disassembly. This arm runs the linked
# binary: a probe-only C shim marks the 32 key bytes undefined with a memcheck
# client request, hands them to Medaka through user FFI externs, and memcheck
# reports every conditional jump, and every address or syscall argument, that
# depends on them. The signing path must produce no such report at all.
#
# The probe drives the internal entry points (scSecretCandidate,
# publicPointForSecret/pointCompressed, ecdsaSignDigest,
# ecdsaSignatureCompact), not lib.sign. The two aggregate validity bits are
# declassified results, and the only branches on them are in lib.sign, which is
# pure and so cannot call a declassification hook. The probe takes those two
# branches itself, each on a ctDeclassify'd copy, and declassifies the public
# key and signature bytes before printing them. Those ctDeclassify calls are
# the whole of the licensed set: no PC inside the -O2 signing code is exempt.
#
# Scope: the collector is held off (GC_DONT_GC=1, asserted by the probe's own
# collection count), so this covers the Medaka code and the runtime helpers it
# calls, not Boehm's conservative marking. With collections running, marking
# branches on key-derived heap words. That is exaggerated under valgrind,
# whose collector heap sits near 2^26-2^27 where small key-derived integers
# can pass for pointers, against about 2^47 natively. It is still not
# eliminated, and is disclosed rather than measured here (#3361).
#
# The mutant control gives the scalar's subtract-and-select a checked
# selection bit: a panic guard on `keep > 1`, which the proof in
# docs/design/ATPROTO-PDS-CONSTANT-TIME.md §5 rules out, so it is never taken,
# but it is a branch on a secret bit (the carry-guard twin of the retired
# 16 x 16 carry pass). It must be reported, at a conditional jump that survived
# -O2 inside subNSelect's raw worker. The unmutated run must mention no scalar
# function at all.

TAINT_PROBE="$WORK/pds/test/constant_time_taint_probe_main.mdk"
TAINT_KEYS='0 8 9'

taint_toolchain_ok() {
  command -v valgrind >/dev/null 2>&1 || return 1
  printf '#include <valgrind/memcheck.h>\n' > "$WORK/memcheck-header.c"
  clang -E "$WORK/memcheck-header.c" -o /dev/null > /dev/null 2>&1
}

if ! taint_toolchain_ok; then
  if [ -n "${CI:-}" ]; then fail 'valgrind and valgrind/memcheck.h are installed for the memcheck taint arm'; fi
  printf 'skip: valgrind (with valgrind/memcheck.h) not on PATH; the memcheck taint arm needs it\n' >&2
  exit 2
fi

write_taint_probe() {
  cat > "$TAINT_PROBE" <<'EOF'
import bytes.{Bytes, fromArrayAssumeByteDomain, length}
import hex.{encode}
import u8 as U8
import u64 as U64
import lib.scalar.{scSecretCandidate}
import lib.secp256k1.{
  ecdsaSignDigest,
  ecdsaSignatureCompact,
  pointCompressed,
  publicPointForSecret,
}

extern ctTaintLoad : Int -> <FFI "c"> Int
extern ctSecretByte : Int -> <FFI "c"> Int
extern ctDeclassify : Int -> <FFI "c"> Int
extern ctVbits : Int -> <FFI "c"> Int
extern ctGcCount : Int -> <FFI "c"> Int
extern ctLoadAddress : Int -> <FFI "c"> Int

digestBytes : Bytes
digestBytes = fromArrayAssumeByteDomain (arrayMake 32 0)

declassifyAll : Bytes -> <FFI "c*"> Array Int
declassifyAll bytes =
  arrayMakeWith (length bytes) (i => ctDeclassify (U8.toInt bytes[i]))

probeKey : Int -> <IO, FFI "c*"> Unit
probeKey k =
  let _ = ctTaintLoad k
  let secretBytes = fromArrayAssumeByteDomain (arrayMakeWith 32 ctSecretByte)
  let (secretValid, scalar) = scSecretCandidate secretBytes
  if ctDeclassify secretValid /= 1 then
    println "key \{k} rejected"
  else
    let pub = pointCompressed (publicPointForSecret scalar)
    let pubPublic = declassifyAll pub
    let (validBit, signature) = ecdsaSignDigest scalar digestBytes
    let validVbits = ctVbits validBit
    if ctDeclassify validBit == 1 then
      let compact = ecdsaSignatureCompact signature
      let sigPublic = declassifyAll compact
      println
        "key \{k} vbits \{validVbits} \{ctVbits (U8.toInt pub[5])} \{ctVbits (U8.toInt compact[0])} pub \{encode (fromArrayAssumeByteDomain pubPublic)} sig \{encode (fromArrayAssumeByteDomain sigPublic)}"
    else
      println "key \{k} exhausted"

-- The sum runs on U64, as secret arithmetic in the signing path does: an Int
-- `+` would add an overflow branch on the two tainted bytes (#3377), which
-- memcheck would rightly report here in the probe itself.
tagProbe : Unit -> <IO, FFI "c*"> Unit
tagProbe () =
  let _ = ctTaintLoad 1
  let heapBytes = arrayMakeWith 32 ctSecretByte
  let sum = U64.truncate heapBytes[30] + U64.truncate heapBytes[31]
  println
    "tag \{ctVbits heapBytes[31]} \{ctVbits heapBytes[0]} \{ctVbits (U64.toIntTruncating sum)}"

main : <IO, FFI "c*"> Unit
main =
  let gc0 = ctGcCount 0
  let () = println "load \{ctLoadAddress 0}"
  let () = tagProbe ()
  let () = probeKey 0
  let () = probeKey 1
  let () = probeKey 2
  println "gc \{ctGcCount 0 - gc0}"
EOF
}

# The key rows come from the signing corpus inputs, in file order.
write_taint_shim() {
  awk -v wanted=" $TAINT_KEYS " '$1 == "key" && index(wanted, " " $2 " ") {
    printf "  {"
    for (i = 0; i < 32; i++) printf "%s0x%s", (i ? ", " : ""), substr($3, 2 * i + 1, 2)
    printf "},\n"
  }' "$ROOT/pds/tools/signing_inputs.txt" > "$WORK/taint-keys.rows"
  [ "$(wc -l < "$WORK/taint-keys.rows")" -eq 3 ] || fail 'taint probe keys 0, 8 and 9 come from pds/tools/signing_inputs.txt'
  {
    cat <<'EOF'
#include <stdint.h>
#include <string.h>
#include <valgrind/memcheck.h>

extern unsigned long GC_get_gc_no(void);

static const uint8_t ct_keys[3][32] = {
EOF
    cat "$WORK/taint-keys.rows"
    cat <<'EOF'
};

static uint8_t secret[32];

/* Loads one key and marks all 32 bytes undefined: memcheck then tracks
   every value computed from them. A no-op outside valgrind. */
int64_t ctTaintLoad(int64_t k) {
  memcpy(secret, ct_keys[k], 32);
  VALGRIND_MAKE_MEM_UNDEFINED(secret, 32);
  return 0;
}

int64_t ctSecretByte(int64_t i) { return secret[i]; }

/* Returns a copy of v that memcheck treats as defined. */
int64_t ctDeclassify(int64_t v) {
  volatile int64_t t = v;
  VALGRIND_MAKE_MEM_DEFINED((void *)&t, sizeof t);
  return t;
}

/* The undefined-bit mask of v (1 bits undefined), read without branching
   on v. */
int64_t ctVbits(int64_t v) {
  int64_t word = v;
  uint64_t vbits = 0;
  VALGRIND_GET_VBITS(&word, &vbits, sizeof word);
  return (int64_t)vbits;
}

/* Hex text of key k between a space and a newline, upper case for k = 1 and
   with a letter past 'f' for k = 3, whose digits are key 0's. The 64 digits
   are marked undefined; the two whitespace bytes stay defined. */
static uint8_t text[66];

int64_t ctTextLoad(int64_t k) {
  const char *digits = k == 1 ? "0123456789ABCDEF" : "0123456789abcdef";
  const uint8_t *key = ct_keys[k == 3 ? 0 : k];
  text[0] = ' ';
  text[65] = '\n';
  for (int i = 0; i < 32; i++) {
    text[1 + 2 * i] = digits[key[i] >> 4];
    text[2 + 2 * i] = digits[key[i] & 15];
  }
  if (k == 3) text[40] = 'g';
  VALGRIND_MAKE_MEM_UNDEFINED(text + 1, 64);
  return 0;
}

int64_t ctTextByte(int64_t i) { return text[i]; }

/* Writes a section line into memcheck's log, so a report belongs to the
   section whose line precedes it. */
int64_t ctSection(int64_t n) {
  VALGRIND_PRINTF("ct-section %d\n", (int)n);
  return 0;
}

int64_t ctGcCount(int64_t unused) { (void)unused; return (int64_t)GC_get_gc_no(); }

/* The run-time address of ctTaintLoad; minus its link-time address, the
   load bias that maps a reported PC back into the objdump listing. */
int64_t ctLoadAddress(int64_t unused) { (void)unused; return (int64_t)(intptr_t)&ctTaintLoad; }
EOF
  } > "$WORK/taint-shim.c"
}

build_taint_probe() {
  output=$1
  MEDAKA_ROOT="$ROOT" MEDAKA_STRICT=1 MEDAKA_CLANG_OPT=-O2 MEDAKA_NO_LTO=1 MEDAKA_RT_OBJ="$WORK/taint-rt-shim.o" \
    "$MEDAKA" build "$TAINT_PROBE" -o "$output" > "$output.build.log" 2>&1 || {
    cat "$output.build.log" >&2
    fail "memcheck taint probe builds at -O2 ($output)"
  }
}

run_memcheck() {
  bin=$1
  GC_DONT_GC=1 valgrind --tool=memcheck --error-limit=no --num-callers=30 --track-origins=yes \
    "$bin" > "$bin.out" 2> "$bin.memcheck" || {
    tail -40 "$bin.memcheck" >&2
    fail "memcheck taint probe runs to completion ($bin)"
  }
}

# One row per uninitialised-value report: top-frame PC, top-frame function,
# origin (client = the key taint, other = a stack or heap allocation, none =
# memcheck recorded no origin).
memcheck_uninit_reports() {
  awk '
    function emit() {
      if (kind != "") printf "%s\t%s\t%s\n", pc, fn, origin
      kind = ""
    }
    { sub(/^==[0-9]+== ?/, "") }
    /^(Conditional jump or move depends on uninitialised|Use of uninitialised value|Syscall param .* uninitialised)/ {
      emit(); kind = $0; pc = "-"; fn = "-"; origin = "none"; next
    }
    kind != "" && pc == "-" && /^ +(at|by) 0x/ { pc = $2; sub(/:$/, "", pc); fn = $3; next }
    kind != "" && /Uninitialised value was created by a client request/ { origin = "client"; next }
    kind != "" && /Uninitialised value was created by/ { origin = "other"; next }
    kind != "" && /^$/ { emit() }
    END { emit() }
  ' "$1"
}

# The probe must see real taint, or a clean report proves nothing: the key
# bytes survive the tagged heap round trip with exactly their eight bits
# undefined, and the validity bit, public key and signature all carry taint
# before they are declassified.
taint_run_is_live() {
  bin=$1
  [ "$(grep -c '^key ' "$bin.out")" -eq 3 ] || return 1
  grep -x -q 'tag 255 255 511' "$bin.out" || return 1
  grep -x -q 'gc 0' "$bin.out" || return 1
  if awk '$1 == "key" && ($4 == 0 || $5 == 0 || $6 == 0 || $3 != "vbits")' "$bin.out" | grep -q .; then return 1; fi
  return 0
}

is_conditional_jump() {
  case $(uname -m) in
    x86_64|amd64) grep -E -q '[[:space:]]j(a|ae|b|be|c|e|g|ge|l|le|na|nae|nb|nbe|nc|ne|ng|nge|nl|nle|no|np|ns|nz|o|p|pe|po|s|z)[[:space:]]' ;;
    arm64|aarch64) grep -E -q '[[:space:]](b\.[a-z]+|cbz|cbnz|tbz|tbnz)[[:space:]]' ;;
    *) return 2 ;;
  esac
}

write_taint_probe
write_taint_shim
# The shim is merged into the runtime with `ld -r`, which needs a native
# object, so this probe and its builds take the plain link (MEDAKA_NO_LTO)
# rather than the ThinLTO link `medaka build` ships.
MEDAKA_ROOT="$ROOT" MEDAKA_STRICT=1 MEDAKA_CLANG_OPT=-O2 MEDAKA_NO_LTO=1 "$MEDAKA" build --emit-rt-obj "$WORK/taint-rt.o" > "$WORK/taint-rt.log" 2>&1 || {
  cat "$WORK/taint-rt.log" >&2
  fail 'runtime object for the memcheck taint probe builds'
}
clang -O2 -c "$WORK/taint-shim.c" -o "$WORK/taint-shim.o" || fail 'memcheck taint shim compiles'
ld -r "$WORK/taint-rt.o" "$WORK/taint-shim.o" -o "$WORK/taint-rt-shim.o" || fail 'memcheck taint shim links into the runtime object'

apply_mutation M-carry-guard "$WORK/pds/lib/scalar.mdk" \
  '  let keep = U64.bitOr carry (1 - b7)' \
  's/  let keep = U64.bitOr carry \(1 - b7\)/  let keep = U64.bitOr carry (1 - b7)\n  let () = if U64.shiftRight keep 1 \/= 0 then panic "scalar: selection bit above 1" else ()/'
build_taint_probe "$WORK/taint-mutant"
cp "$ROOT/pds/lib/scalar.mdk" "$WORK/pds/lib/scalar.mdk"
cmp "$ROOT/pds/lib/scalar.mdk" "$WORK/pds/lib/scalar.mdk" >/dev/null || fail 'M-carry-guard restores scalar.mdk byte-exactly'
run_memcheck "$WORK/taint-mutant"
taint_run_is_live "$WORK/taint-mutant" || { cat "$WORK/taint-mutant.out" >&2; fail 'M-carry-guard probe carries live taint with no collection'; }
memcheck_uninit_reports "$WORK/taint-mutant.memcheck" > "$WORK/taint-mutant.reports"
awk -F '\t' '$3 == "client"' "$WORK/taint-mutant.reports" > "$WORK/taint-mutant.tainted"
[ -s "$WORK/taint-mutant.tainted" ] || fail 'M-carry-guard secret carry branch unexpectedly unreported by memcheck'
if awk -F '\t' -v symbol="$(physical_symbol mdk_lib_scalar__subNSelect__rw)" '$2 != symbol' "$WORK/taint-mutant.tainted" | grep -q .; then
  cat "$WORK/taint-mutant.tainted" >&2
  fail 'M-carry-guard reports land only in mdk_lib_scalar__subNSelect__rw'
fi
load_runtime=$(awk '$1 == "load" { print $2 }' "$WORK/taint-mutant.out")
load_link=$(nm "$WORK/taint-mutant" | awk '{ name = $3; sub(/^_/, "", name); if (name == "ctTaintLoad") print $1 }')
[ -n "$load_runtime" ] && [ -n "$load_link" ] || fail 'M-carry-guard load bias is derivable from the probe and its symbol table'
load_bias=$((load_runtime - 0x$load_link))
cut -f1 "$WORK/taint-mutant.tainted" | LC_ALL=C sort -u > "$WORK/taint-mutant.pcs"
while IFS= read -r pc; do
  offset=$(printf '%x' $((pc - load_bias)))
  objdump -d --start-address="0x$offset" --stop-address=$((0x$offset + 16)) "$WORK/taint-mutant" > "$WORK/taint-mutant.pc.asm"
  grep -F -q "<$(physical_symbol mdk_lib_scalar__subNSelect__rw)+" "$WORK/taint-mutant.pc.asm" || fail "M-carry-guard PC $pc (0x$offset) lies inside mdk_lib_scalar__subNSelect__rw"
  grep -E "^ *$offset:" "$WORK/taint-mutant.pc.asm" > "$WORK/taint-mutant.pc.insn" || fail "M-carry-guard PC $pc (0x$offset) is an instruction boundary"
  is_conditional_jump < "$WORK/taint-mutant.pc.insn" || fail "M-carry-guard PC $pc is a conditional jump ($(cat "$WORK/taint-mutant.pc.insn"))"
  printf 'receipt: M-carry-guard reported at 0x%s:%s\n' "$offset" "$(cut -f3- "$WORK/taint-mutant.pc.insn")"
done < "$WORK/taint-mutant.pcs"
pass "M-carry-guard checked selection bit is caught by memcheck at an -O2 conditional jump in subNSelect ($(wc -l < "$WORK/taint-mutant.tainted") reports)"

# M-int-arith: since Int traps on overflow (#3377), an Int `+`, `-` or `*` on
# a secret value is an overflow branch on that value. Computing the first limb
# of scNegateCt's `n - a` (reached through low-S on the secret s) as an Int
# subtraction must be reported, at a conditional jump, which proves this arm
# sees trap branches and not only source-written ones. The operand is a limb
# read from an array, so -O2 cannot prove the subtraction in range and remove
# the check. (The site was the nonce validity bit, `nonceRangeBit * (1 -
# scZeroBit nonce)`, until the 8 x 32 scalar: its zero bit is now a straight-line
# `lshr 63`, -O2 infers the product of two bits cannot overflow, and the check
# is gone from the linked binary, so that mutant no longer tested anything.)
apply_mutation M-int-arith "$WORK/pds/lib/scalar.mdk" \
  '  let t0 = 0xd0364141 + 0x100000000 - U64.truncate a[0]' \
  's/  let t0 = 0xd0364141 \+ 0x100000000 - U64.truncate a\[0\]/  let t0 = U64.truncate (0x1d0364141 - a[0])/'
build_taint_probe "$WORK/taint-arith"
cp "$ROOT/pds/lib/scalar.mdk" "$WORK/pds/lib/scalar.mdk"
cmp "$ROOT/pds/lib/scalar.mdk" "$WORK/pds/lib/scalar.mdk" >/dev/null || fail 'M-int-arith restores scalar.mdk byte-exactly'
run_memcheck "$WORK/taint-arith"
taint_run_is_live "$WORK/taint-arith" || { cat "$WORK/taint-arith.out" >&2; fail 'M-int-arith probe carries live taint with no collection'; }
memcheck_uninit_reports "$WORK/taint-arith.memcheck" > "$WORK/taint-arith.reports"
awk -F '\t' '$3 == "client"' "$WORK/taint-arith.reports" > "$WORK/taint-arith.tainted"
[ -s "$WORK/taint-arith.tainted" ] || fail 'M-int-arith overflow branch on a secret limb unexpectedly unreported by memcheck'
arith_load_runtime=$(awk '$1 == "load" { print $2 }' "$WORK/taint-arith.out")
arith_load_link=$(nm "$WORK/taint-arith" | awk '{ name = $3; sub(/^_/, "", name); if (name == "ctTaintLoad") print $1 }')
arith_bias=$((arith_load_runtime - 0x$arith_load_link))
arith_pc=$(cut -f1 "$WORK/taint-arith.tainted" | sed -n '1p')
arith_offset=$(printf '%x' $((arith_pc - arith_bias)))
objdump -d --start-address="0x$arith_offset" --stop-address=$((0x$arith_offset + 16)) "$WORK/taint-arith" > "$WORK/taint-arith.pc.asm"
grep -E "^ *$arith_offset:" "$WORK/taint-arith.pc.asm" > "$WORK/taint-arith.pc.insn" || fail "M-int-arith PC $arith_pc is an instruction boundary"
is_conditional_jump < "$WORK/taint-arith.pc.insn" || fail "M-int-arith PC $arith_pc is a conditional jump ($(cat "$WORK/taint-arith.pc.insn"))"
printf 'receipt: M-int-arith reported at 0x%s:%s\n' "$arith_offset" "$(cut -f3- "$WORK/taint-arith.pc.insn")"
pass "M-int-arith secret-limb Int arithmetic is caught by memcheck at an -O2 conditional jump ($(wc -l < "$WORK/taint-arith.tainted") reports)"

for rel in pds/lib/field.mdk pds/lib/scalar.mdk pds/lib/hmac_sha256.mdk pds/lib/secp256k1.mdk; do
  cmp "$ROOT/$rel" "$WORK/$rel" >/dev/null || fail "memcheck taint probe builds against the unmutated $rel"
done
build_taint_probe "$WORK/taint-clean"
run_memcheck "$WORK/taint-clean"
taint_run_is_live "$WORK/taint-clean" || { cat "$WORK/taint-clean.out" >&2; fail 'memcheck taint probe carries live taint with no collection'; }
corpus_row=$(awk '$1 == "sign" && $2 == 0 { print "pub " $5 " sig " $10 }' "$ROOT/pds/test/vectors/prehashed_signing_corpus.txt")
[ "$(awk '$1 == "key" && $2 == 0 { print $7, $8, $9, $10 }' "$WORK/taint-clean.out")" = "$corpus_row" ] ||
  fail 'memcheck taint probe key 0 reproduces the corpus public key and RFC 6979 signature'
memcheck_uninit_reports "$WORK/taint-clean.memcheck" > "$WORK/taint-clean.reports"
if awk -F '\t' '$3 == "client" || $3 == "none"' "$WORK/taint-clean.reports" | grep -q .; then
  cat "$WORK/taint-clean.reports" >&2
  fail 'signing path has no memcheck report tainted by the key'
fi
if grep -F -q 'mdk.user.6d36633639363232653733363336313663363137325f5f' "$WORK/taint-clean.memcheck" || grep -F -q 'mdk.worker.raw.6d36633639363232653733363336313663363137325f5f' "$WORK/taint-clean.memcheck"; then
  fail 'memcheck run mentions no scalar function'
fi
pass "linked -O2 signing path for keys $TAINT_KEYS has zero key-tainted memcheck reports, none in a scalar function"
# ── Memcheck taint over a secret's hex text (#5124) ───────────────────────
#
# The same harness over `pds/lib/secret_text.mdk`: the 64 digits of a secret
# file are undefined, and finding the digits, decoding them, counting distinct
# bytes and writing the digits back must give no report. The probe calls the
# functions that return a verdict as a value and declassifies the whitespace
# counts and the validity bit itself, as the Result-returning wrappers do by
# branching on them.
#
# Sections 1 to 4 are those four steps. Sections 5 and 6 are controls that must
# report in every build: `hex.decode` on the same digits, and a table indexed
# by secret bytes, which is what counting distinct bytes with a table does.
#
# That the server's secret files go through this module is check 7 of
# pds/test/lib_boundary_test.mdk.

INGRESS_PROBE="$WORK/pds/test/constant_time_ingress_probe_main.mdk"

cat > "$INGRESS_PROBE" <<'EOF'
import bytes as B
import bytes.{Bytes, fromArrayAssumeByteDomain}
import hex as Hex
import u8 as U8
import lib.secret_text.{
  decodeDigits, distinctAtLeastBit, hexDigitBytes, hexLayout
}

extern ctTextLoad : Int -> <FFI "c"> Int
extern ctTextByte : Int -> <FFI "c"> Int
extern ctSection : Int -> <FFI "c"> Int
extern ctDeclassify : Int -> <FFI "c"> Int
extern ctVbits : Int -> <FFI "c"> Int
extern ctGcCount : Int -> <FFI "c"> Int

declassifyAll : Bytes -> <FFI "c*"> Bytes
declassifyAll bytes =
  fromArrayAssumeByteDomain
    (arrayMakeWith (B.length bytes) (i => ctDeclassify (U8.toInt bytes[i])))

probeText : Int -> <IO, FFI "c*"> Unit
probeText k =
  let _ = ctTextLoad k
  let text = fromArrayAssumeByteDomain (arrayMakeWith 66 ctTextByte)
  let _ = ctSection 1
  let (leading, trailing) = hexLayout text
  let start = ctDeclassify leading
  let count = (66 - start - ctDeclassify trailing) / 2
  let _ = ctSection 2
  let (validBit, bytes) = decodeDigits text start count
  let _ = ctSection 3
  let distinctBit = distinctAtLeastBit 8 bytes
  let _ = ctSection 4
  let digits = hexDigitBytes bytes
  let _ = ctSection 0
  let () =
    println
      "vbits \{ctVbits (U8.toInt text[1])} \{ctVbits leading} \{ctVbits validBit} \{ctVbits (U8.toInt bytes[0])} \{ctVbits distinctBit} \{ctVbits (U8.toInt digits[0])}"
  if ctDeclassify validBit == 1 then
    println
      "text \{k} start \{start} count \{count} distinct \{ctDeclassify distinctBit} bytes \{Hex.encode (declassifyAll bytes)} digits \{B.decodeUtf8Lossy (declassifyAll digits)}"
  else
    println "text \{k} start \{start} count \{count} invalid"

controlDecode : Unit -> <IO, FFI "c*"> Unit
controlDecode () =
  let _ = ctTextLoad 0
  let text =
    fromArrayAssumeByteDomain (arrayMakeWith 64 (i => ctTextByte (i + 1)))
  let string = B.decodeUtf8Lossy text
  let _ = ctSection 5
  match Hex.decode string
    Ok _ => println "control decode"
    Err message => println message

controlTable : Unit -> <IO, FFI "c*"> Unit
controlTable () =
  let _ = ctTextLoad 0
  let table = arrayMake 256 0
  let _ = ctSection 6
  println "control table \{ctDeclassify table[ctTextByte 1]}"

main : <IO, FFI "c*"> Unit
main =
  let gc0 = ctGcCount 0
  let () = probeText 0
  let () = probeText 1
  let () = probeText 2
  let () = probeText 3
  let () = controlDecode ()
  let () = controlTable ()
  let _ = ctSection 0
  println "gc \{ctGcCount 0 - gc0}"
EOF

# The number of digit-tainted reports in section $2 of the run of binary $1.
# The section's log lines are left in $1.section.
ingress_reports() {
  awk -v wanted="$2" '
    /ct-section [0-9]+$/ { section = $NF; next }
    section == wanted { print }
  ' "$1.memcheck" > "$1.section"
  memcheck_uninit_reports "$1.section" | awk -F '\t' '$3 != "other"' | wc -l | tr -d ' '
}

# The values are right, every verdict and decoded byte still carried taint
# before it was declassified, no collection ran, and both controls reported.
# The written digits are the last field and are checked on the unmutated build
# only: a digit loaded from a constant table is defined, whatever its address.
ingress_run_is_live() {
  bin=$1
  for k in 0 1 2; do
    row=$(sed -n "$((k + 1))p" "$WORK/taint-keys.rows" | sed 's/0x//g; s/[^0-9a-f]//g')
    grep -x -q "text $k start 1 count 32 distinct [01] bytes $row digits $row" "$bin.out" || return 1
  done
  grep -x -q 'text 3 start 1 count 32 invalid' "$bin.out" || return 1
  grep -x -q 'gc 0' "$bin.out" || return 1
  [ "$(awk '$1 == "vbits" && $2 && $3 && $4 && $5 && $6' "$bin.out" | wc -l)" -eq 4 ] || return 1
  [ "$(ingress_reports "$bin" 5)" -gt 0 ] && [ "$(ingress_reports "$bin" 6)" -gt 0 ]
}

TAINT_PROBE=$INGRESS_PROBE
apply_mutation M-ingress-layout "$WORK/pds/lib/secret_text.mdk" 'if left == 0 then' \
  's/if left == 0 then/if left == 0 || open == 0 then/'
apply_mutation M-ingress-decode "$WORK/pds/lib/secret_text.mdk" 'if i >= MB.length out then' \
  's/if i >= MB\.length out then/if i >= MB.length out || valid == 0 then/'
apply_mutation M-ingress-distinct "$WORK/pds/lib/secret_text.mdk" 'if i >= B.length bytes then' \
  's/if i >= B\.length bytes then/if i >= B.length bytes || present == 1 then/'
apply_mutation M-ingress-encode "$WORK/pds/lib/secret_text.mdk" 'digitChar n = U8.truncateU64 (n + 48 + 39 * inRangeBit 10 15 n)' \
  's/^digitChar n = .*$/digitChar n = digitTable[U64.toIntTruncating n]\n\ndigitTable : Bytes\ndigitTable = encodeUtf8 "0123456789abcdef"/m'
build_taint_probe "$WORK/ingress-mutant"
cp "$ROOT/pds/lib/secret_text.mdk" "$WORK/pds/lib/secret_text.mdk"
run_memcheck "$WORK/ingress-mutant"
ingress_run_is_live "$WORK/ingress-mutant" || { cat "$WORK/ingress-mutant.out" >&2; fail 'M-ingress probe computes the right values from live taint, and its controls report'; }
for section in 1 2 3 4; do
  [ "$(ingress_reports "$WORK/ingress-mutant" "$section")" -gt 0 ] || fail "M-ingress planted secret branch or index in section $section unexpectedly unreported by memcheck"
done
pass 'M-ingress early exits and digit table in the secret text code are each caught by memcheck'

cmp "$ROOT/pds/lib/secret_text.mdk" "$WORK/pds/lib/secret_text.mdk" >/dev/null || fail "secret text probe builds against the unmutated pds/lib/secret_text.mdk"
build_taint_probe "$WORK/ingress-clean"
run_memcheck "$WORK/ingress-clean"
ingress_run_is_live "$WORK/ingress-clean" || { cat "$WORK/ingress-clean.out" >&2; fail 'secret text probe computes the right values from live taint, and its controls report'; }
[ "$(awk '$1 == "vbits" && $7' "$WORK/ingress-clean.out" | wc -l)" -eq 4 ] || fail 'the written digits carry live taint'
for section in 1 2 3 4; do
  if [ "$(ingress_reports "$WORK/ingress-clean" "$section")" -ne 0 ]; then
    cat "$WORK/ingress-clean.section" >&2
    fail "secret text section $section has no memcheck report tainted by the digits"
  fi
done
pass "linked -O2 secret text code has zero digit-tainted memcheck reports; hex.decode has $(ingress_reports "$WORK/ingress-clean" 5) and a secret-indexed table $(ingress_reports "$WORK/ingress-clean" 6)"

# ── Memcheck taint over the token and password checks (#3392) ─────────────
#
# The same harness over `lib.jwt` and `lib.credential`. The session-token
# secret, the presented password and the stored password digest are undefined;
# the token and its signature are the client's, and defined.
#
#   1. `hs256Matches`, for a forged and for the right MAC: no report.
#   2. `verifyToken` whole, for a good token, a forged one and one whose
#      signature is not a MAC's text: the branch on the answer and nothing else.
#   3. `credentialVerify`, for a wrong and for the right password: no report.
#   4. `loginCheckAdvance`, the check in slices that the server runs, for the
#      same two passwords: the branch on the answer and nothing else.
#   5. `hs256Signature`, a control that must report: the base64 encoder
#      branches on the digits of the MAC.
#
# The answers of sections 1 and 3 are read back with their undefined bits,
# which a comparison that had branched on the secret would have lost.
#
# `verifySegments` and `loginCheckAdvance` each branch on the answer once, and
# that compiles to one jump for each constructor of `Bool`. So sections 2 and 4
# allow two places, both in that function.

VERIFY_PROBE="$WORK/pds/test/constant_time_verify_probe_main.mdk"

cat > "$VERIFY_PROBE" <<'EOF'
import bytes as B
import bytes.{Bytes, encodeUtf8, fromArrayAssumeByteDomain}
import crypto.hmac as Hmac
import u8 as U8
import lib.credential.{
  LoginCheck,
  LoginOutcome(..),
  Password,
  credentialDigest,
  credentialVerify,
  loginCheckAdvance,
  loginCheckBegin,
  loginCheckVerdict,
  loginOutcome,
  makeCredential,
  passwordFromText,
}
import lib.jwt.{
  Claims,
  JwtError,
  JwtError(..),
  Mint,
  SessionKey,
  hs256Matches,
  hs256Signature,
  mintAccessToken,
  sessionKeyFromBytes,
  verifyToken,
}
import lib.pbkdf2.{Kdf}

extern ctTaintLoad : Int -> <FFI "c"> Int
extern ctSecretByte : Int -> <FFI "c"> Int
extern ctTextLoad : Int -> <FFI "c"> Int
extern ctTextByte : Int -> <FFI "c"> Int
extern ctSection : Int -> <FFI "c"> Int
extern ctDeclassify : Int -> <FFI "c"> Int
extern ctVbits : Int -> <FFI "c"> Int
extern ctGcCount : Int -> <FFI "c"> Int

declassifyAll : Bytes -> <FFI "c*"> Bytes
declassifyAll bytes =
  fromArrayAssumeByteDomain
    (arrayMakeWith (B.length bytes) (i => ctDeclassify (U8.toInt bytes[i])))

loadSecret : Int -> <FFI "c*"> Bytes
loadSecret k =
  let _ = ctTaintLoad k
  fromArrayAssumeByteDomain (arrayMakeWith 32 ctSecretByte)

sessionKey : Bytes -> SessionKey
sessionKey bytes =
  resultOrPanic "verify probe: session key" (sessionKeyFromBytes bytes)

-- `mac` with bit 0 of its last byte changed, so an early exit has 31 equal
-- bytes to run over.
flipLast : Bytes -> Bytes
flipLast mac =
  fromArrayAssumeByteDomain
    (arrayMakeWith
      32
      (i => bitXor (U8.toInt mac[i]) (if i == 31 then 1 else 0)))

describe : Result JwtError Claims -> String
describe (Ok _) = "ok"
describe (Err JwtBadSignature) = "bad-signature"
describe (Err _) = "other"

answerLine : String -> Bool -> <IO, FFI "c*"> Unit
answerLine label matched =
  let bit = if matched then 1 else 0
  println "\{label} \{ctDeclassify bit} vbits \{ctVbits bit}"

probeToken : Int -> <IO, FFI "c*", Mint "access"> Unit
probeToken k =
  let secret = loadSecret k
  let known = declassifyAll secret
  let token =
    mintAccessToken
      (sessionKey known)
      "did:plc:probe"
      "did:web:probe"
      "id"
      1000
      2000
  let input = "probe.\{k}"
  let mac = Hmac.sha256 known (encodeUtf8 input)
  let forgedMac = flipLast mac
  let _ = ctSection 1
  let forged = hs256Matches secret input forgedMac
  let good = hs256Matches secret input mac
  let _ = ctSection 0
  let () = answerLine "mac \{k} forged" forged
  let () = answerLine "mac \{k} good" good
  let altered = "x\{token}"
  let truncated = stringSlice 0 (stringLength token - 1) token
  let key = sessionKey secret
  let _ = ctSection 2
  let accepted = verifyToken key "did:plc:probe" "did:web:probe" 1500 token
  let refused = verifyToken key "did:plc:probe" "did:web:probe" 1500 altered
  let unspelled = verifyToken key "did:plc:probe" "did:web:probe" 1500 truncated
  let _ = ctSection 0
  println
    "token \{k} vbits \{ctVbits (U8.toInt secret[0])} \{describe accepted} \{describe refused} \{describe unspelled}"

loadPassword : Int -> <FFI "c*"> Password
loadPassword k =
  let _ = ctTextLoad k
  passwordFromText
    (B.decodeUtf8Lossy
      (fromArrayAssumeByteDomain (arrayMakeWith 64 (i => ctTextByte (i + 1)))))

-- `check` advanced two HMAC calls at a time until it settles.
settle : LoginCheck -> <Kdf> LoginCheck
settle check = match loginCheckVerdict check
  Some _ => check
  None => settle (loginCheckAdvance 2 check)

probePassword : Unit -> <IO, FFI "c*", Kdf> Unit
probePassword () =
  let right = loadPassword 0
  let wrong = loadPassword 2
  let salt = fromArrayAssumeByteDomain (arrayMake 16 7)
  let record =
    resultOrPanic "verify probe: credential" (makeCredential salt 3 right)
  let _ = ctSection 3
  let refused = credentialVerify wrong record
  let accepted = credentialVerify right record
  let _ = ctSection 0
  let () = answerLine "password wrong" refused
  let () = answerLine "password right" accepted
  let checkWrong = loginCheckBegin wrong salt 3 record
  let checkRight = loginCheckBegin right salt 3 record
  let _ = ctSection 4
  let settledWrong = settle checkWrong
  let settledRight = settle checkRight
  let _ = ctSection 0
  let grade = settled => match loginCheckVerdict settled
    None => "unsettled"
    Some verdict => match loginOutcome verdict record
      LoginAccepted => "accepted"
      _ => "refused"
  println "login \{grade settledWrong} \{grade settledRight}"
  println "digest vbits \{ctVbits (U8.toInt (credentialDigest record)[0])}"

controlEncode : Unit -> <IO, FFI "c*"> Unit
controlEncode () =
  let secret = loadSecret 0
  let _ = ctSection 5
  println "control \{stringLength (hs256Signature secret "probe.0")}"

main : <IO, FFI "c*", Kdf, Mint "access"> Unit
main =
  let gc0 = ctGcCount 0
  let () = probeToken 0
  let () = probeToken 1
  let () = probeToken 2
  let () = probePassword ()
  let () = controlEncode ()
  let _ = ctSection 0
  println "gc \{ctGcCount 0 - gc0}"
EOF

# The answers are right and no collection ran.
verify_run_is_right() {
  bin=$1
  for k in 0 1 2; do
    grep -q "^mac $k forged 0 vbits " "$bin.out" || return 1
    grep -q "^mac $k good 1 vbits " "$bin.out" || return 1
    grep -x -q "token $k vbits 255 ok bad-signature bad-signature" "$bin.out" || return 1
  done
  grep -q '^password wrong 0 vbits ' "$bin.out" || return 1
  grep -q '^password right 1 vbits ' "$bin.out" || return 1
  grep -x -q 'login refused accepted' "$bin.out" || return 1
  grep -x -q 'digest vbits 255' "$bin.out" || return 1
  grep -x -q 'control 43' "$bin.out" || return 1
  grep -x -q 'gc 0' "$bin.out"
}

# Whether section $2 reports the branch on the answer in function $3 and
# nothing else.
verify_only_answer_reports() {
  ingress_reports "$1" "$2" > /dev/null
  memcheck_uninit_reports "$1.section" | awk -F '\t' -v symbol="$(physical_symbol "$3")" '
    $3 == "other" { next }
    $2 != symbol { elsewhere = 1; next }
    !seen[$1]++ { places++ }
    END { exit !(!elsewhere && (places == 1 || places == 2)) }'
}

TAINT_PROBE=$VERIFY_PROBE
apply_mutation M-verify-encode "$WORK/pds/lib/jwt.mdk" '  ctEq (hs256Mac secret signingInput) presented' \
  's/  ctEq \(hs256Mac secret signingInput\) presented/  ctEq (encodeUtf8 (hs256Signature secret signingInput)) (encodeUtf8 (b64uEncode presented))/'
build_taint_probe "$WORK/verify-encode"
cp "$ROOT/pds/lib/jwt.mdk" "$WORK/pds/lib/jwt.mdk"
run_memcheck "$WORK/verify-encode"
verify_run_is_right "$WORK/verify-encode" || { cat "$WORK/verify-encode.out" >&2; fail 'M-verify-encode probe answers rightly'; }
encode_reports=$(ingress_reports "$WORK/verify-encode" 1)
[ "$encode_reports" -gt 0 ] || fail 'M-verify-encode text comparison unexpectedly unreported by memcheck'
pass "M-verify-encode comparison of the expected MAC as base64 text is caught by memcheck ($encode_reports reports)"

apply_mutation M-verify-error "$WORK/pds/lib/jwt.mdk" '    Err JwtBadSignature' \
  's/    Err JwtBadSignature/    if B.take 1 secret == encodeUtf8 "?" then Err JwtMalformed else Err JwtBadSignature/'
apply_mutation M-verify-password "$WORK/pds/lib/credential.mdk" '  ctEq digest derived' \
  's/^  ctEq digest derived$/  digest == derived/m'
apply_mutation M-verify-login "$WORK/pds/lib/credential.mdk" 'derived = ctEq digest derived' \
  's/derived = ctEq digest derived/derived = digest == derived/'
build_taint_probe "$WORK/verify-mutant"
for rel in pds/lib/jwt.mdk pds/lib/credential.mdk; do cp "$ROOT/$rel" "$WORK/$rel"; done
run_memcheck "$WORK/verify-mutant"
verify_run_is_right "$WORK/verify-mutant" || { cat "$WORK/verify-mutant.out" >&2; fail 'M-verify-error, M-verify-password and M-verify-login probe answers rightly'; }
if verify_only_answer_reports "$WORK/verify-mutant" 2 mdk_lib_jwt__verifySegments; then fail 'M-verify-error branch on a secret byte unexpectedly unreported by memcheck'; fi
[ "$(ingress_reports "$WORK/verify-mutant" 3)" -gt 0 ] || fail 'M-verify-password early-exit comparison unexpectedly unreported by memcheck'
if verify_only_answer_reports "$WORK/verify-mutant" 4 mdk_lib_credential__loginCheckAdvance; then fail 'M-verify-login early-exit comparison unexpectedly unreported by memcheck'; fi
pass 'M-verify-error, M-verify-password and M-verify-login, a secret-dependent error and two early-exit digest comparisons, are each caught by memcheck'

for rel in pds/lib/jwt.mdk pds/lib/credential.mdk pds/lib/hmac_sha256.mdk; do
  cmp "$ROOT/$rel" "$WORK/$rel" >/dev/null || fail "token and password probe builds against the unmutated $rel"
done
build_taint_probe "$WORK/verify-clean"
run_memcheck "$WORK/verify-clean"
verify_run_is_right "$WORK/verify-clean" || { cat "$WORK/verify-clean.out" >&2; fail 'token and password probe answers rightly and its control reports'; }
[ "$(awk '($1 == "mac" || $1 == "password") && $NF != 0' "$WORK/verify-clean.out" | wc -l)" -eq 8 ] || fail 'every token and password answer carries live taint'
for section in 1 3; do
  if [ "$(ingress_reports "$WORK/verify-clean" "$section")" -ne 0 ]; then
    cat "$WORK/verify-clean.section" >&2
    fail "token and password section $section has no memcheck report tainted by the secret"
  fi
done
for spec in 2:mdk_lib_jwt__verifySegments 4:mdk_lib_credential__loginCheckAdvance; do
  verify_only_answer_reports "$WORK/verify-clean" "${spec%%:*}" "${spec#*:}" || {
    cat "$WORK/verify-clean.section" >&2
    fail "${spec#*:} has no secret-tainted memcheck report but the branch on its answer"
  }
done
control_reports=$(ingress_reports "$WORK/verify-clean" 5)
[ "$control_reports" -gt 0 ] || fail 'the base64 encoder control reports'
pass "linked -O2 token and password checks have zero secret-tainted memcheck reports before the answer; the base64 encoder has $control_reports"

printf 'receipt: %s\n' "$(valgrind --version)"
printf 'receipt: memcheck %s\n' "$(grep 'ERROR SUMMARY' "$WORK/taint-clean.memcheck" | sed 's/^==[0-9]*== //')"

printf 'receipt: target=%s %s\n' "$(uname -s)" "$(uname -m)"
printf 'receipt: compiler=%s\n' "$(clang --version | sed -n '1p')"
[ "$checked" -ge 57 ] || fail "assertion floor (expected at least 57, got $checked)"
printf 'PASS: native signing constant-time closure — %s assertions\n' "$checked"
