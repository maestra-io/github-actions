#!/usr/bin/env bash
# push-helm-chart-to-aws-ecr "cosign sign + verify chart" step (extracted from
# action.yml): signs the published digest unless its .sig tag exists, always
# verifies with the clusters' identity, fails on a missing digest or a failed
# sign/verify. A failed sign is retried, and stops when its .sig is there.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
dir=$(mktemp -d); trap 'rm -rf "$dir"' EXIT
yq -r '.runs.steps[] | select(.id=="sign") | .run' "${here}/../push-helm-chart-to-aws-ecr/action.yml" > "$dir/sign.sh"

mkdir -p "$dir/bin"
cat > "$dir/bin/aws" <<'STUB'
#!/usr/bin/env bash
echo "aws $*" >> "$CALLS"
case "$2" in
  describe-images)
    case "$*" in
      *imageTag=sha256-*.sig*)
        [ -e "$CALLS.sig" ] && exit 0
        case "$STUB_SIGNED" in
          yes) ;;
          err) echo "An error occurred (ThrottlingException)" >&2; exit 254 ;;
          *) echo "An error occurred (ImageNotFoundException)" >&2; exit 254 ;;
        esac ;;
      *) [ "$STUB_DIGEST" = none ] && echo None || echo "sha256:abc" ;;
    esac ;;
  get-login-password) echo pw ;;
esac
STUB
cat > "$dir/bin/cosign" <<'STUB'
#!/usr/bin/env bash
echo "cosign $*" >> "$CALLS"
[ "$1" = login ] && { cat >/dev/null; exit 0; }
if [ "$1" = sign ]; then
  [ "${STUB_SIGN_FAIL:-}" = yes ] && exit 1
  if [ "$(grep -c '^cosign sign' "$CALLS")" -le "${STUB_SIGN_FAILS:-0}" ]; then
    [ "${STUB_SIGN_PUSHES:-}" = yes ] && : > "$CALLS.sig"
    exit 1
  fi
fi
[ "$1" = verify ] && [ "${STUB_VERIFY_FAIL:-}" = yes ] && exit 1
exit 0
STUB
cat > "$dir/bin/sleep" <<'STUB'
#!/usr/bin/env bash
echo "sleep $*" >> "$CALLS"
STUB
chmod +x "$dir/bin/aws" "$dir/bin/cosign" "$dir/bin/sleep"

fails=0
run() { # <STUB_SIGNED> <STUB_DIGEST> [env...]
  local signed="$1" digest="$2"; shift 2
  : > "$dir/calls"; rm -f "$dir/calls.sig"; : > "$dir/out"
  if env PATH="$dir/bin:$PATH" CALLS="$dir/calls" STUB_SIGNED="$signed" STUB_DIGEST="$digest" GITHUB_OUTPUT="$dir/out" \
     REGISTRY=reg REPOSITORY=helm-charts/mcf-upload VERSION=3.0.0 "$@" \
     bash "$dir/sign.sh" >"$dir/stdout" 2>&1; then rc=0; else rc=$?; fi
}
expect() { local case="$1" what="$2"; shift 2
  if "$@"; then echo "ok   $case: $what"; else echo "FAIL $case: $what"; cat "$dir/calls" "$dir/stdout"; fails=$((fails+1)); fi; }
has() { grep -q -- "$1" "$dir/calls"; }
lacks() { ! grep -q -- "$1" "$dir/calls"; }
lacks_out() { ! grep -q digest= "$dir/out"; }

run no sha
expect unsigned "rc 0" [ "$rc" -eq 0 ]
expect unsigned "signs the digest" has "cosign sign --yes reg/helm-charts/mcf-upload@sha256:abc"
expect unsigned "verifies with the maestra-io identity" has "cosign verify .*--certificate-identity-regexp ^https://github\\\\.com/maestra-io/ reg/helm-charts/mcf-upload@sha256:abc"
expect unsigned "digest output" grep -qx "digest=sha256:abc" "$dir/out"

run yes sha
expect signed "rc 0" [ "$rc" -eq 0 ]
expect signed "no sign" lacks "cosign sign"
expect signed "still verifies" has "cosign verify"

run no none
expect no-digest "rc != 0" [ "$rc" -ne 0 ]
expect no-digest "no sign" lacks "cosign sign"

run no sha STUB_SIGN_FAIL=yes
expect sign-fails "rc != 0" [ "$rc" -ne 0 ]
expect sign-fails "5 attempts" [ "$(grep -c '^cosign sign' "$dir/calls")" -eq 5 ]
expect sign-fails "4 waits" [ "$(grep -c '^sleep' "$dir/calls")" -eq 4 ]
expect sign-fails "no verify" lacks "cosign verify"

run no sha STUB_SIGN_FAILS=2
expect sign-retry "rc 0" [ "$rc" -eq 0 ]
expect sign-retry "3 attempts" [ "$(grep -c '^cosign sign' "$dir/calls")" -eq 3 ]
expect sign-retry "waits 15s then 30s" [ "$(grep '^sleep' "$dir/calls" | tr '\n' ' ')" = "sleep 15 sleep 30 " ]
expect sign-retry "verifies" has "cosign verify"

run no sha STUB_SIGN_FAILS=9 STUB_SIGN_PUSHES=yes
expect sign-pushed "rc 0" [ "$rc" -eq 0 ]
expect sign-pushed "no second sign over the pushed .sig" [ "$(grep -c '^cosign sign' "$dir/calls")" -eq 1 ]
expect sign-pushed "verifies" has "cosign verify"

run yes sha STUB_VERIFY_FAIL=yes
expect verify-fails "rc != 0" [ "$rc" -ne 0 ]
expect verify-fails "no digest output" lacks_out

run err sha
expect sig-probe-error "rc != 0" [ "$rc" -ne 0 ]
expect sig-probe-error "no sign" lacks "cosign sign"

[ "$fails" -eq 0 ] || { echo "$fails failure(s)"; exit 1; }
echo "all passed"
