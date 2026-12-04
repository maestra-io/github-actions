#!/usr/bin/env bash
#
# Self-check for the create-release block of create-github-release/action.yml (between its
# markers) against a fake `gh`: the calls softprops/action-gh-release@v0.1.15 made, through gh.
# A new tag is created (title "Release <n>", the changelog plus a newline as notes, no target,
# not a draft); an existing release, or one that appears while creating, is edited (draft=false);
# prerelease follows the input (left out when it is empty); `url` is the release page.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
prog=$(sed -n '/# >>> create-release/,/# <<< create-release/p' "$here/../create-github-release/action.yml" | sed 's/^        //')
[ -n "$prog" ] || { echo "create-release block not found in create-github-release/action.yml"; exit 1; }
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
cat > "$tmp/bin/gh" <<'SH'
#!/usr/bin/env bash
# fake gh: FAKE_EXISTS=1 = the release exists; FAKE_CREATE=ok|fail|race (race: fails, then exists)
d=$(dirname "$0")
echo "$*" >> "$d/calls"
case "$1 $2" in
  "release view")
    if [ -n "${FAKE_EXISTS:-}" ] || [ -e "$d/raced" ]; then
      case "$*" in *"--json url"*) echo "https://github.com/o/r/releases/tag/$3" ;; esac; exit 0
    fi
    echo "release not found" >&2; exit 1 ;;
  "release create")
    cp "$(awk '{for (i = 1; i < NF; i++) if ($i == "--notes-file") print $(i + 1)}' <<< "$*")" "$d/notes"
    case "$FAKE_CREATE" in ok) touch "$d/raced"; exit 0 ;; race) touch "$d/raced"; exit 1 ;; *) exit 1 ;; esac ;;
  "release edit")
    cp "$(awk '{for (i = 1; i < NF; i++) if ($i == "--notes-file") print $(i + 1)}' <<< "$*")" "$d/notes"; exit 0 ;;
  *) echo "unexpected gh $*" >&2; exit 2 ;;
esac
SH
chmod +x "$tmp/bin/gh"
body=$'[View latest commits in Github](https://github.com/o/r/commits/abc)<br/> - abc fix: one\n - def feat: two'
run() { # <exists> <create> <prerelease> -> rc; calls in $tmp/bin/calls, output in $tmp/out
  rm -f "$tmp/bin/calls" "$tmp/bin/notes" "$tmp/bin/raced" "$tmp/out"
  rc=0; FAKE_EXISTS="$1" FAKE_CREATE="$2" PRERELEASE="$3" TAG=42 BODY="$body" GITHUB_REPOSITORY=o/r \
    RUNNER_TEMP="$tmp" GITHUB_OUTPUT="$tmp/out" PATH="$tmp/bin:$PATH" bash -c "$prog" > "$tmp/log" 2>&1 || rc=$?
  echo "$rc"
}
eq() { [ "$1" = "$2" ] || { printf 'FAIL %s\n  got:  %s\n  want: %s\n---\n' "$3" "$1" "$2"; cat "$tmp/log"; exit 1; }; }
calls() { grep -v -- '--json url' "$tmp/bin/calls" | tr '\n' '|'; }
url="url=https://github.com/o/r/releases/tag/42"
notes="$tmp/create-github-release-notes.md"

eq "$(run "" ok false)" 0 "new tag: rc"
eq "$(calls)" "release view 42 --repo o/r|release create 42 --repo o/r --title Release 42 --notes-file $notes --prerelease=false|" "new tag: create, no target, not a draft"
eq "$(cat "$tmp/out")" "$url" "new tag: url output"
eq "$(cat "$tmp/bin/notes")" "$(printf '%s\n' "$body")" "notes: the changelog as given"
eq "$(tail -c 1 "$tmp/bin/notes" | od -An -c | tr -d ' ')" '\n' "notes: plus the newline of the action's | block"

eq "$(run 1 fail false)" 0 "existing release: rc"
eq "$(calls)" "release view 42 --repo o/r|release edit 42 --repo o/r --title Release 42 --notes-file $notes --draft=false --prerelease=false|" "existing release: edited, published"
eq "$(cat "$tmp/out")" "$url" "existing release: url output"

eq "$(run "" ok true)" 0 "prerelease: rc"
grep -q -- 'release create .* --prerelease=true$' "$tmp/bin/calls" || { echo "FAIL prerelease=true is not passed"; exit 1; }
eq "$(run 1 fail "")" 0 "empty prerelease: rc"
if grep -q -- '--prerelease' "$tmp/bin/calls"; then echo "FAIL an empty prerelease input must leave the flag out"; exit 1; fi

eq "$(run "" race false)" 0 "race: rc"
eq "$(calls)" "release view 42 --repo o/r|release create 42 --repo o/r --title Release 42 --notes-file $notes --prerelease=false|release view 42 --repo o/r|release edit 42 --repo o/r --title Release 42 --notes-file $notes --draft=false --prerelease=false|" "race: the release that appeared is edited"
grep -q '^::warning::release 42 appeared' "$tmp/log" || { echo "FAIL race: no ::warning::"; exit 1; }

eq "$(run "" fail false)" 1 "create fails and no release: the step fails"
[ ! -s "$tmp/out" ] || { echo "FAIL a failed create wrote a url"; exit 1; }
echo "create-github-release: ok"
