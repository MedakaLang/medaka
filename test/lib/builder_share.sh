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
#   - the older of the two HEADs is not on the first-parent line of origin/main, so
#     both trees stand on one unmerged branch; or the builder is stamped `main`
#     (builder_sources_on_main held when it was built, or the box's cache gave it).
# Two trees that only share a commit of main may be unrelated work, and a builder
# one of them built from its own edits is not handed to the other.
#
# Of the worktrees that count, the one whose HEAD is nearest to ROOT's is printed:
# its last emission is of the sources most like ROOT's.
builder_kin() {
  command -v git >/dev/null 2>&1 || return 1
  _bk_head="$(git -C "$1" rev-parse --verify -q HEAD 2>/dev/null)" || return 1
  [ -n "$_bk_head" ] || return 1
  _bk_main="$(git -C "$1" rev-list --first-parent -n 2000 refs/remotes/origin/main 2>/dev/null)"
  [ -n "$_bk_main" ] || return 1
  _bk_trees="$(git -C "$1" worktree list --porcelain 2>/dev/null \
    | awk '/^worktree /{p=substr($0,10)} /^HEAD /{print $2 " " p}')"
  _bk_best=""
  _bk_best_d=""
  while read -r _bk_h _bk_p; do
    [ -n "$_bk_p" ] || continue
    [ "$_bk_p" -ef "$1" ] && continue
    [ -x "$_bk_p/.medaka/builder/medaka_emitter" ] && [ -s "$_bk_p/.medaka/package/package.o" ] || continue
    [ "$(cat "$_bk_p/.medaka/builder/generation" 2>/dev/null)" = "$2" ] || continue
    [ "$(cat "$_bk_p/.medaka/builder/codegen.srcstamp" 2>/dev/null)" = "$3" ] || continue
    if [ "$_bk_h" = "$_bk_head" ]; then
      _bk_d=0
      _bk_old="$_bk_head"
    elif git -C "$1" merge-base --is-ancestor "$_bk_h" "$_bk_head" 2>/dev/null; then
      _bk_d="$(git -C "$1" rev-list --count "$_bk_h..$_bk_head" 2>/dev/null)"
      _bk_old="$_bk_h"
    elif git -C "$1" merge-base --is-ancestor "$_bk_head" "$_bk_h" 2>/dev/null; then
      _bk_d="$(git -C "$1" rev-list --count "$_bk_head..$_bk_h" 2>/dev/null)"
      _bk_old="$_bk_head"
    else
      continue
    fi
    case "$_bk_d" in ''|*[!0-9]*) continue ;; esac
    if [ "$(cat "$_bk_p/.medaka/builder/sources" 2>/dev/null)" != "main" ] \
       && printf '%s\n' "$_bk_main" | grep -qx "$_bk_old"; then
      continue
    fi
    if [ -z "$_bk_best" ] || [ "$_bk_d" -lt "$_bk_best_d" ]; then
      _bk_best="$_bk_p"
      _bk_best_d="$_bk_d"
    fi
  done <<BUILDER_KIN_TREES
$_bk_trees
BUILDER_KIN_TREES
  [ -n "$_bk_best" ] || return 1
  printf '%s\n' "$_bk_best"
}
