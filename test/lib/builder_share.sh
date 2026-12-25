# builder_share.sh: which tree may store its `medaka` as the builder other trees
# take (BUILDER_KEY in test/build_native_medaka.sh), and which worktree's builder a
# tree with none may take (builder_kin).
#
# A stored builder compiles trees it was not built from, so a wrong one is wrong in
# every tree that takes it. The rule is that its compiler, stdlib and runtime are
# those of a commit the merge queue tested: a commit on the first-parent line of
# origin/main. A commit that reached main inside a merged branch was not tested on
# its own, so it does not count, and neither does a tree with an edit or a new file
# under those three directories. A change anywhere else leaves the binary the same.
#
# Sourced, never run. Tested by test/diff_compiler_preflight_base.sh.

# builder_sources_on_main ROOT: true when ROOT's compiler/, stdlib/ and runtime/ are
# those of a first-parent commit of origin/main.
builder_sources_on_main() {
  command -v git >/dev/null 2>&1 || return 1
  _bs_base="$(git -C "$1" merge-base HEAD refs/remotes/origin/main 2>/dev/null)" || return 1
  [ -n "$_bs_base" ] || return 1
  # The last 2,000 merges are months of main; a base older than that takes two stages.
  git -C "$1" rev-list --first-parent -n 2000 refs/remotes/origin/main 2>/dev/null | grep -qx "$_bs_base" || return 1
  git -C "$1" diff --quiet "$_bs_base" -- compiler stdlib runtime 2>/dev/null || return 1
  [ -z "$(git -C "$1" ls-files --others --exclude-standard -- compiler stdlib runtime 2>/dev/null | head -n 1)" ]
}

# builder_commit_on_main ROOT COMMIT: COMMIT is in the history of a `main` this
# repository knows (its own, or any remote's), on the first-parent line or inside a
# merged branch.
builder_commit_on_main() {
  for _bm_ref in $(git -C "$1" for-each-ref --format='%(refname)' refs/heads/main refs/remotes 2>/dev/null); do
    # A remote's name may hold a slash, which a for-each-ref pattern's `*` does not cross.
    case "$_bm_ref" in
      refs/heads/main|refs/remotes/*/main) ;;
      *) continue ;;
    esac
    git -C "$1" merge-base --is-ancestor "$2" "$_bm_ref" 2>/dev/null && return 0
  done
  return 1
}

# builder_digest FILE: the digest a `main` stamp holds of the builder it speaks of.
builder_digest() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum < "$1" 2>/dev/null | cut -d' ' -f1
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 < "$1" 2>/dev/null | cut -d' ' -f1
  else
    cksum < "$1" 2>/dev/null | cut -d' ' -f1
  fi
}

# builder_stamped_main DIR: the builder in DIR is stamped `main`, by a stamp that holds
# its digest. A script from before the stamp leaves it beside a builder it replaces,
# and the digest is what says so.
builder_stamped_main() {
  _sm="$(builder_digest "$1/medaka_emitter")"
  [ -n "$_sm" ] && [ "$(cat "$1/sources" 2>/dev/null)" = "main $_sm" ]
}

# builder_kin_basis ROOT HEAD OTHER: how a tree at commit OTHER stands to ROOT at HEAD.
# Prints the number of commits between them and one word: `branch` when the older of
# the two is in no main's history, so both stand on one unmerged branch, and `main`
# when it is, so only a builder of main's sources may pass between them. Returns 1
# when neither commit is an ancestor of the other, or the repository has no
# origin/main to tell a branch from main by.
builder_kin_basis() {
  git -C "$1" rev-parse --verify -q refs/remotes/origin/main >/dev/null 2>&1 || return 1
  if [ "$3" = "$2" ]; then
    _kb_d=0
    _kb_old="$2"
  elif git -C "$1" merge-base --is-ancestor "$3" "$2" 2>/dev/null; then
    _kb_d="$(git -C "$1" rev-list --count "$3..$2" 2>/dev/null)"
    _kb_old="$3"
  elif git -C "$1" merge-base --is-ancestor "$2" "$3" 2>/dev/null; then
    _kb_d="$(git -C "$1" rev-list --count "$2..$3" 2>/dev/null)"
    _kb_old="$2"
  else
    return 1
  fi
  case "$_kb_d" in ''|*[!0-9]*) return 1 ;; esac
  if builder_commit_on_main "$1" "$_kb_old"; then
    printf '%s main\n' "$_kb_d"
  else
    printf '%s branch\n' "$_kb_d"
  fi
}

# builder_kin ROOT GENERATION CODEGEN: print the worktree of ROOT's repository whose
# builder ROOT may take, and return 0; print nothing and return 1 when there is none.
#
# The builder of a tree is a `medaka` that tree built at some earlier state of its
# work, and every one-stage build of the tree is compiled by it. A new worktree of
# the same branch would otherwise build one of its own from the same line of
# commits, in two stages. Taking the other tree's instead leaves the new tree where
# the other one already is: its `medaka` compiled by that builder.
#
# That holds only for a tree on the same line of work, so a worktree counts when
#   - its builder is of GENERATION and has ROOT's code generator (CODEGEN, which
#     the builder's stamp names), with a kept package beside it, and
#   - its HEAD is ROOT's, an ancestor of it or a descendant of it, and
#   - the older of the two HEADs is in no main's history, so both trees stand on one
#     branch that has not merged (builder_kin_basis); or the builder is stamped
#     `main` (builder_sources_on_main held when it was built, or the box's cache gave
#     it).
# A commit of main, or of a branch that has merged, is in the history of every tree
# made after it, so two trees related through one may be unrelated work, and a
# builder one of them built from its own edits is not handed to the other. What
# still counts is the case the rule is for: the trees of one branch, among them
# several made from the same unmerged commit, each of which may have built its
# builder from edits it has not committed. The tree that gives such a builder is
# itself compiled by it.
#
# Of the worktrees that count, the one whose HEAD is nearest to ROOT's is printed,
# and of two equally near, one whose builder is stamped `main`: its last emission is
# of the sources most like ROOT's. The build script, which copies the builder, asks
# builder_kin_basis and the stamp again of what it copied.
builder_kin() {
  command -v git >/dev/null 2>&1 || return 1
  _bk_head="$(git -C "$1" rev-parse --verify -q HEAD 2>/dev/null)" || return 1
  [ -n "$_bk_head" ] || return 1
  git -C "$1" rev-parse --verify -q refs/remotes/origin/main >/dev/null 2>&1 || return 1
  _bk_trees="$(git -C "$1" worktree list --porcelain 2>/dev/null \
    | awk '/^worktree /{p=substr($0,10)} /^HEAD /{print $2 " " p}')"
  _bk_best=""
  _bk_best_d=""
  _bk_best_main=0
  while read -r _bk_h _bk_p; do
    [ -n "$_bk_p" ] || continue
    [ "$_bk_p" -ef "$1" ] && continue
    [ -x "$_bk_p/.medaka/builder/medaka_emitter" ] && [ -s "$_bk_p/.medaka/package/package.o" ] || continue
    [ "$(cat "$_bk_p/.medaka/builder/generation" 2>/dev/null)" = "$2" ] || continue
    [ "$(cat "$_bk_p/.medaka/builder/codegen.srcstamp" 2>/dev/null)" = "$3" ] || continue
    [ -s "$_bk_p/.medaka/builder/backend.srcstamp" ] || continue
    _bk_basis="$(builder_kin_basis "$1" "$_bk_head" "$_bk_h")" || continue
    _bk_d="${_bk_basis%% *}"
    _bk_main=0
    if [ -s "$_bk_p/.medaka/builder/sources" ] && builder_stamped_main "$_bk_p/.medaka/builder"; then _bk_main=1; fi
    case "$_bk_basis" in
      *" main") [ "$_bk_main" = 1 ] || continue ;;
    esac
    if [ -z "$_bk_best" ] || [ "$_bk_d" -lt "$_bk_best_d" ] \
       || { [ "$_bk_d" = "$_bk_best_d" ] && [ "$_bk_main" = 1 ] && [ "$_bk_best_main" = 0 ]; }; then
      _bk_best="$_bk_p"
      _bk_best_d="$_bk_d"
      _bk_best_main="$_bk_main"
    fi
  done <<BUILDER_KIN_TREES
$_bk_trees
BUILDER_KIN_TREES
  [ -n "$_bk_best" ] || return 1
  printf '%s\n' "$_bk_best"
}

# builder_stored_other CACHE HEAD TAIL OWN: the key of the stored builder a tree with
# none takes when the box stores none for its code generator OWN: of the entries
# CACHE/HEAD<code generator>-TAIL.bin, the one used last (the cache touches an entry
# it hands out), OWN's aside.
#
# Every stored builder is of a tested commit of main, so any of them may compile
# this tree, and the build holds one with another code generator to the comparison
# of the stdlib package before its binary stands. Which of them is a matter of
# speed alone: the one whose code generator prints what this tree's does saves a
# stage, and the entry the box's trees took or stored last is the nearest guess at
# the main this tree left.
builder_stored_other() {
  [ -d "$1" ] || return 1
  for _so in $(ls -t "$1" 2>/dev/null); do
    case "$_so" in
      "$2"?*"-$3.bin") ;;
      *) continue ;;
    esac
    _so="${_so%.bin}"
    [ "$_so" != "$2$4-$3" ] || continue
    printf '%s\n' "$_so"
    return 0
  done
  return 1
}
