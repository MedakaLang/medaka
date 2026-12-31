# test/lint_rule_lists.sh -- the lint rule lists that an installed commit hook derives.
#
# Kept for hooks installed (.git/hooks/pre-commit) before `medaka-lint.toml`: they
# source this file from whichever tree they commit in. The hook and the gate of this
# tree do not read it. Nothing here names a rule; the caller defines `rule_names`.

csv() { paste -sd, - ; }

derive_lint_rules() {
  _cross_nl="$(rule_names --ratchet=gated --tier=cross)"
  LINT_CROSS="$(printf '%s\n' "$_cross_nl" | grep -v '^$' | csv)"
  LINT_BASELINED="$(rule_names --ratchet=baselined | grep -v '^$' | csv)"
  _gated_file=""
  for _n in $(rule_names --ratchet=gated); do
    case "
$_cross_nl
" in
      *"
$_n
"*) ;;
      *) _gated_file="$_gated_file,$_n" ;;
    esac
  done
  LINT_GATED_FILE="${_gated_file#,}"
  LINT_DENY="$LINT_GATED_FILE"
  [ -n "$LINT_CROSS" ] && LINT_DENY="${LINT_DENY:+$LINT_DENY,}$LINT_CROSS"
  LINT_ONLY="$LINT_DENY"
  [ -n "$LINT_BASELINED" ] && LINT_ONLY="${LINT_ONLY:+$LINT_ONLY,}$LINT_BASELINED"
  return 0
}
