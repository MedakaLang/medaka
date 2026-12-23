# builder_share.sh: which tree may store its `medaka` as the builder other trees
# take (BUILDER_KEY in test/build_native_medaka.sh).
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
