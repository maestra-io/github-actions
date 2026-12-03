#!/usr/bin/env bash
# security-scan/fetch-pinned.sh (stub curl): a miss fetches with the OIDC credential on stdin and
# writes fetched=true; a cached copy with the pinned sha256 fetches nothing; a cached copy that
# is not the pin is refetched; a download that is not the pin fails and leaves no file. Without an
# OIDC token: refused, or from the direct URL under the same pin when one is given; with a token the
# direct URL is never asked, nora's refusal included.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="${here}/../security-scan/fetch-pinned.sh"
root=$(mktemp -d); trap 'rm -rf "$root"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
mkdir -p "$root/bin"
cat > "$root/bin/curl" <<'STUB'
#!/usr/bin/env bash
case "${*: -1}" in
  *audience=packages.maestra.io) echo '{"value":"eyJ.stub.jwt"}' ;;
  https://packages.maestra.io/github/*)
    echo "${*: -1}" >> "$BODY.calls"
    cfg=$(cat)
    [ "$cfg" = 'user = "oidc:eyJ.stub.jwt"' ] || { echo "bad credential config: $cfg" >&2; exit 22; }
    while [ $# -gt 1 ]; do if [ "$1" = -o ]; then cp "$BODY" "$2"; exit 0; fi; shift; done; exit 22 ;;
  https://github.com/*)
    echo "${*: -1}" >> "$BODY.calls"
    while [ $# -gt 1 ]; do if [ "$1" = -o ]; then cp "$BODY" "$2"; exit 0; fi; shift; done; exit 22 ;;
  *) echo "unexpected curl: $*" >&2; exit 22 ;;
esac
STUB
chmod +x "$root/bin/curl"
echo good > "$root/body"; sum=$(sha256sum "$root/body" | cut -d' ' -f1)
f="$root/cache/tool.tar.gz" url=https://packages.maestra.io/github/o/r/releases/download/v1/tool.tar.gz
run() {
  rm -f "$root/body.calls"; : > "$root/out"
  env -u RUNS_ON_S3_BUCKET_CACHE PATH="$root/bin:$PATH" BODY="$root/body" GITHUB_OUTPUT="$root/out" \
  ACTIONS_ID_TOKEN_REQUEST_URL='https://idtok.example/x?api-version=2.0' ACTIONS_ID_TOKEN_REQUEST_TOKEN=req \
  bash "$script" "$url" "$sum" "$f" > "$root/log" 2>&1
}
run || fail "miss: $(cat "$root/log")"
{ [ -s "$root/body.calls" ] && cmp -s "$root/body" "$f"; } || fail "miss: not fetched into $f"
grep -qx fetched=true "$root/out" || fail "miss: no fetched=true"
echo tampered > "$root/body" # a hit must not ask nora
run || fail "hit: $(cat "$root/log")"
[ ! -e "$root/body.calls" ] || fail "hit fetched from nora"
! grep -q fetched "$root/out" || fail "hit asked for a save"
echo good > "$root/body"; echo poisoned > "$f"
run || fail "poisoned cache: $(cat "$root/log")"
{ [ -s "$root/body.calls" ] && cmp -s "$root/body" "$f"; } || fail "poisoned cache copy was used"
grep -q "not the sha256 pin" "$root/log" || fail "poisoned cache not reported"
echo tampered > "$root/body"; rm -f "$f"
if run; then fail "a download that is not the pin was accepted"; fi
[ ! -e "$f" ] || fail "the refused download was left in place"
direct=https://github.com/o/r/releases/download/v1/tool.tar.gz
run_no_oidc() { # [<direct url>]
  rm -f "$root/body.calls" "$f"
  env -u ACTIONS_ID_TOKEN_REQUEST_URL -u RUNS_ON_S3_BUCKET_CACHE PATH="$root/bin:$PATH" BODY="$root/body" GITHUB_OUTPUT= \
    bash "$script" "$url" "$sum" "$f" "$@" > "$root/log" 2>&1
}
echo good > "$root/body"
if run_no_oidc; then fail "no OIDC token and no direct url was accepted"; fi
run_no_oidc "$direct" || fail "direct: $(cat "$root/log")"
[ "$(cat "$root/body.calls")" = "$direct" ] || fail "direct: asked $(cat "$root/body.calls")"
echo tampered > "$root/body"
if run_no_oidc "$direct"; then fail "a direct download that is not the pin was accepted"; fi
[ ! -e "$f" ] || fail "the refused direct download was left in place"
run_oidc_direct() {
  rm -f "$root/body.calls" "$f"
  env -u RUNS_ON_S3_BUCKET_CACHE PATH="$root/bin:$PATH" BODY="$root/body" GITHUB_OUTPUT= ACTIONS_ID_TOKEN_REQUEST_URL='https://idtok.example/x?api-version=2.0' \
    ACTIONS_ID_TOKEN_REQUEST_TOKEN=req bash "$script" "$1" "$sum" "$f" "$direct" > "$root/log" 2>&1
}
echo good > "$root/body"
run_oidc_direct "$url" || fail "nora with a direct url: $(cat "$root/log")"
[ "$(cat "$root/body.calls")" = "$url" ] || fail "with a token asked $(cat "$root/body.calls")"
if run_oidc_direct https://packages.maestra.io/held; then fail "nora's refusal was bypassed"; fi
[ ! -e "$root/body.calls" ] || fail "nora's refusal fell through to the direct url"
# The stack's cache bucket (stub aws): a miss fetches from nora and saves under the pin; the next
# job takes the bucket copy and asks nora nothing; a bucket copy that is not the pin is dropped and
# replaced from nora; a failing bucket costs only the nora fetch; without an OIDC token the bucket
# copy spares the direct url too.
cat > "$root/bin/aws" <<'STUB'
#!/usr/bin/env bash
[ "$1 $2" = "s3 cp" ] || { echo "unexpected aws: $*" >&2; exit 2; }
[ ! -e "$BUCKET.down" ] || exit 1
src=${*: -2:1} dst=${*: -1}
p() { case "$1" in s3://bucket/cache/*) echo "$BUCKET/${1#s3://bucket/}" ;; s3://*) exit 3 ;; *) echo "$1" ;; esac; }
s=$(p "$src") d=$(p "$dst"); [ -e "$s" ] || exit 1; mkdir -p "$(dirname "$d")"; cp "$s" "$d"
STUB
chmod +x "$root/bin/aws"
key="$root/bucket/cache/maestra-io/pinned/sha256/$sum"
run_bucket() { # [env args]
  rm -f "$root/body.calls" "$f"
  env PATH="$root/bin:$PATH" BODY="$root/body" BUCKET="$root/bucket" GITHUB_OUTPUT= RUNS_ON_S3_BUCKET_CACHE=bucket \
    ACTIONS_ID_TOKEN_REQUEST_URL='https://idtok.example/x?api-version=2.0' ACTIONS_ID_TOKEN_REQUEST_TOKEN=req \
    "$@" bash "$script" "$url" "$sum" "$f" "$direct" > "$root/log" 2>&1
}
echo good > "$root/body"
run_bucket || fail "bucket miss: $(cat "$root/log")"
[ -s "$root/body.calls" ] || fail "bucket miss: nora not asked"
cmp -s "$root/body" "$key" || fail "bucket miss: not saved under the pin"
echo tampered > "$root/body" # a bucket hit must not ask nora
run_bucket || fail "bucket hit: $(cat "$root/log")"
{ [ ! -e "$root/body.calls" ] && cmp -s "$key" "$f"; } || fail "bucket hit: fetched from nora or wrong file"
grep -q 'from the runner cache bucket' "$root/log" || fail "bucket hit not reported"
run_bucket env -u ACTIONS_ID_TOKEN_REQUEST_URL || fail "bucket hit without OIDC: $(cat "$root/log")"
[ ! -e "$root/body.calls" ] || fail "bucket hit without OIDC: asked the direct url"
echo good > "$root/body"; echo poisoned > "$key"
run_bucket || fail "poisoned bucket: $(cat "$root/log")"
{ [ -s "$root/body.calls" ] && cmp -s "$root/body" "$f"; } || fail "poisoned bucket copy was used"
grep -q 'bucket copy is not the sha256 pin' "$root/log" || fail "poisoned bucket not reported"
cmp -s "$root/body" "$key" || fail "poisoned bucket copy not replaced"
touch "$root/bucket.down"
run_bucket || fail "bucket down: $(cat "$root/log")"
{ [ -s "$root/body.calls" ] && cmp -s "$root/body" "$f"; } || fail "bucket down: not fetched from nora"
grep -q 'saving to the cache bucket failed' "$root/log" || fail "bucket down: failed save not reported"
rm -f "$root/bucket.down"; echo tampered > "$root/body"; rm -f "$key"
if run_bucket; then fail "bucket: a download that is not the pin was accepted"; fi
{ [ ! -e "$key" ] && [ ! -e "$f" ]; } || fail "bucket: the refused download was saved or left"
echo "fetch-pinned: ok"
