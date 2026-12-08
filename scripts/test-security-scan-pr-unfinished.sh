#!/usr/bin/env bash
# test-security-scan-pr-unfinished.sh: rule runs opengrep did not finish, in the opengrep branch of
# security-scan/pr-scan.sh, on a stub opengrep (the real one runs in test-security-scan-pr.sh). What a real opengrep
# 1.33.1 does was measured once (a rule that times out on a file: errors[] holds a "Timeout" of
# level warn and the exit code is 0 without --strict); here the stub replays those reports, and
# the cases are what pr-scan.sh makes of them. Needs git, jq, python3. Exit 0 = all pass.
set -uo pipefail
here=$(cd "$(dirname "$0")/../security-scan" && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

# A repository as actions/checkout leaves it on pull_request: HEAD is the merge, HEAD^1 the base.
# The pull request changes a.js and adds new.js.
git init -q -b main "$T/repo"
cd "$T/repo" || exit 1
git config user.email t@example.invalid; git config user.name t
printf 'a();\n' > a.js; git add a.js; git commit -q -m base
git checkout -q -b pr
printf 'a();\nb();\n' > a.js; printf 'n();\n' > new.js; git add a.js new.js; git commit -q -m change
git checkout -q main; git merge -q --no-ff -m merge pr

# The stub: the baseline scan (--baseline-commit) answers $STUB/head.json with exit $STUB/head.rc;
# a scan of explicit targets answers the Timeout errors of $STUB/base.tsv ("rule<TAB>path") for the
# targets that end in that path. Every call is one line of $STUB/calls.
mkdir "$T/bin" "$T/stub"
cat > "$T/bin/opengrep" <<'EOF'
#!/usr/bin/env bash
out= mode=targets args=()
for a in "$@"; do
  case $a in
    --json-output=*) out=${a#--json-output=} ;;
    --baseline-commit) mode=head ;;
  esac
  args+=("$a")
done
echo "$mode ${out##*/}" >> "$STUB/calls"
if [ "$mode" = head ]; then
  cp "$STUB/head.json" "$out"
  exit "$(cat "$STUB/head.rc")"
fi
errs='[]'
for a in "${args[@]}"; do
  while IFS=$'\t' read -r rule path; do
    [ -n "$rule" ] || continue
    case $a in */"$path") errs=$(jq -c --arg r "$rule" --arg p "$a" '. + [{type: "Timeout", level: "warn", rule_id: $r, path: $p}]' <<< "$errs") ;; esac
  done < "$STUB/base.tsv"
done
jq -n --argjson e "$errs" '{results: [], errors: $e}' > "$out"
EOF
chmod +x "$T/bin/opengrep"

fail=0
# run <name> <want exit> <want calls> <head rc> <head json> <base tsv> [text the output must hold]
run() {
  local name=$1 want=$2 calls=$3 text=${7:-}
  echo "$4" > "$T/stub/head.rc"; printf '%s\n' "$5" > "$T/stub/head.json"; printf '%b' "$6" > "$T/stub/base.tsv"; : > "$T/stub/calls"
  local out rc=0
  out=$(STUB="$T/stub" OPENGREP="$T/bin/opengrep" OPENGREP_RULES=/rules OUT="$T/out" bash "$here/pr-scan.sh" opengrep 2>&1) || rc=$?
  local got; got=$(wc -l < "$T/stub/calls" | tr -d ' ')
  if [ "$rc" != "$want" ] || [ "$got" != "$calls" ] || { [ -n "$text" ] && ! grep -qF -- "$text" <<< "$out"; }; then
    echo "FAIL $name: exit $rc (want $want), $got opengrep call(s) (want $calls)${text:+, output must hold: $text}"; printf '%s\n' "$out"; fail=1
  else
    echo "ok   $name"
  fi
  git worktree prune
}
mkdir "$T/out"
timeout() { printf '{"type": "%s", "level": "warn", "rule_id": "%s", "path": "%s"}' "${3:-Timeout}" "$1" "$2"; }
finding='{"check_id": "r9", "path": "new.js", "start": {"line": 1}, "end": {"line": 1}, "extra": {"lines": "n();"}}'

run "a clean scan"                                    0 1 0 '{"results": [], "errors": []}' ''
run "a file opengrep cannot parse is not a gap"       0 1 0 '{"results": [], "errors": [{"type": ["PartialParsing", []], "level": "warn", "path": "a.js"}, {"type": "Syntax error", "level": "warn", "path": "a.js"}]}' ''
run "a timeout the base has too passes, named"        0 2 0 "{\"results\": [], \"errors\": [$(timeout r1 a.js)]}" 'r1\ta.js\n' '::warning::opengrep did not finish rule r1 on a.js (Timeout), as on the base'
run "a timeout the base does not have fails"          2 2 0 "{\"results\": [], \"errors\": [$(timeout r1 a.js)]}" '' '::error::opengrep did not finish rule r1 on a.js (Timeout) and the base has no such gap'
run "another rule timing out on the base is no excuse" 2 2 0 "{\"results\": [], \"errors\": [$(timeout r1 a.js)]}" 'r2\ta.js\n' '::error::opengrep did not finish rule r1 on a.js'
run "a timeout in a file the PR adds fails"           2 1 0 "{\"results\": [], \"errors\": [$(timeout r1 new.js)]}" '' '::error::opengrep did not finish rule r1 on new.js'
run "too many matches counts as a timeout does"       2 1 0 "{\"results\": [], \"errors\": [$(timeout r1 new.js 'Too many matches')]}" '' '(Too many matches)'
run "a finding with an old timeout is a finding"      1 2 1 "{\"results\": [$finding], \"errors\": [$(timeout r1 a.js)]}" 'r1\ta.js\n' '::warning::opengrep did not finish rule r1 on a.js'
run "a finding with a new timeout is broken"          2 2 1 "{\"results\": [$finding], \"errors\": [$(timeout r1 a.js)]}" '' '::error::opengrep did not finish rule r1 on a.js'
run "opengrep itself failing is broken"               2 1 2 '{"results": [], "errors": []}' ''

[ "$fail" = 0 ] && echo "pr-scan opengrep test ok"
exit "$fail"
