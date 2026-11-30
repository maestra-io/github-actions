#!/usr/bin/env bash
# nora-tool/cache-save-key.sh: a fetched archive is saved under the 5-day counter, a restored one
# only when its counter is older; a fetch after a rejected restore of this counter gets -fixed.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../nora-tool/cache-save-key.sh"
root=$(mktemp -d); trap 'rm -rf "$root"' EXIT
mkdir -p "$root/full" "$root/empty"; echo archive > "$root/full/a.tgz"
c=$(($(date +%s) / 432000))
key() { : > "$root/out"; env KEY=k MATCHED= FETCHED= DIR="$root/full" "$@" GITHUB_OUTPUT="$root/out" bash "$script"; cat "$root/out"; }
eq() { [ "$1" = "$2" ] || { printf 'FAIL %s\n  got:  %s\n  want: %s\n' "$3" "$1" "$2"; exit 1; }; }
eq "$(key FETCHED=true)" "key=k-$c" "a miss saves under the counter"
eq "$(key MATCHED="k-$c")" "" "an entry of this counter is not saved again"
eq "$(key MATCHED="k-$((c - 1))")" "key=k-$c" "an entry of an older counter is saved again"
eq "$(key MATCHED=k)" "key=k-$c" "an entry saved before the counter is saved again"
eq "$(key MATCHED="k-$((c - 1))-fixed")" "key=k-$c" "an older fixed entry is saved again"
eq "$(key MATCHED="k-$c" FETCHED=true)" "key=k-$c-fixed" "a fetch after a rejected entry of this counter is saved as fixed"
eq "$(key MATCHED="k-$((c - 1))" FETCHED=true)" "key=k-$c" "a fetch after a rejected older entry takes the counter"
eq "$(key FETCHED=true DIR="$root/empty")" "" "nothing to upload, no save"
eq "$(key KEY= FETCHED=true)" "" "no cache key (the tool is installed), no save"
echo "ok: nora cache-save-key"
