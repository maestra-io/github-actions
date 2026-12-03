#!/usr/bin/env bash
# fetch-pinned.sh <url> <sha256> <file> [<direct url>]: a scanner binary/archive from nora, pinned by sha256.
# When <file> is already there with the pinned sha256 nothing is fetched. Else the RunsOn stack's S3
# cache bucket (cache/*, shared by every repository on the stack; the GitHub cache, Magic Cache
# included, is per repository and per PR, so it missed on nearly every PR scan) is asked for the
# pin's sha256, and its copy is used only when it is the pin. Else <file> is fetched from nora with
# the job's GitHub OIDC token, checked, and saved to the bucket for the next jobs. A bucket that
# fails or holds anything else costs only the nora fetch. A nora fetch writes fetched=true to
# $GITHUB_OUTPUT. Needs id-token: write, except with <direct url>: a job without an OIDC token
# (gitleaks.yml, whose callers may not grant it, and fork PRs) gets the file from there, under the
# same sha256. With a token a refusal by nora is final. Env: RUNS_ON_S3_BUCKET_CACHE,
# RUNS_ON_AWS_REGION (no bucket or no aws CLI: nora only).
set -euo pipefail
url=${1:?url} sum=${2:?sha256} f=${3:?file}
ok() { [ -s "$f" ] && echo "${sum}  ${f}" | sha256sum -c --status - 2>/dev/null; }
if ok; then
  echo "${f##*/}: from the runner cache (sha256 ${sum}), nothing fetched from nora"
  exit 0
fi
[ ! -e "$f" ] || { echo "::warning::${f##*/}: cached copy is not the sha256 pin, fetching it from nora"; rm -f "$f"; }
mkdir -p "$(dirname "$f")"
s3=
if [[ "$sum" =~ ^[0-9a-f]{64}$ ]] && [ -n "${RUNS_ON_S3_BUCKET_CACHE:-}" ] && command -v aws > /dev/null; then
  s3="s3://$RUNS_ON_S3_BUCKET_CACHE/cache/maestra-io/pinned/sha256/$sum"
  s3cp() { timeout 120 aws s3 cp --only-show-errors ${RUNS_ON_AWS_REGION:+--region "$RUNS_ON_AWS_REGION"} "$@"; }
  if s3cp "$s3" "$f" 2> /dev/null; then
    if ok; then echo "${f##*/}: from the runner cache bucket (sha256 ${sum}), nothing fetched from nora"; exit 0; fi
    echo "::warning::${f##*/}: the cache bucket copy is not the sha256 pin, fetching it from nora"
  fi
  rm -f "$f"
fi
if [ -z "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ] && [ -n "${4:-}" ]; then
  url=$4
  curl -fsSL --retry 5 --retry-delay 5 --retry-all-errors -o "$f" "$url"
else
  : "${ACTIONS_ID_TOKEN_REQUEST_URL:?no GitHub OIDC token available: the job needs permissions: id-token: write}"
  oidc=$(curl -fsS -H "Authorization: bearer ${ACTIONS_ID_TOKEN_REQUEST_TOKEN}" \
    "${ACTIONS_ID_TOKEN_REQUEST_URL}&audience=packages.maestra.io" | jq -r .value)
  echo "::add-mask::${oidc}"
  # the credential reaches curl as a config on stdin, never on its command line
  printf 'user = "oidc:%s"\n' "$oidc" | curl -sfL --retry 5 --retry-delay 5 --retry-all-errors -K - -o "$f" "$url"
fi
ok || { rm -f "$f"; echo "::error::${url}: sha256 is not the pin ${sum}"; exit 1; }
echo "${f##*/}: fetched from ${url}"
[ -z "${GITHUB_OUTPUT:-}" ] || echo "fetched=true" >> "$GITHUB_OUTPUT"
if [ -n "$s3" ]; then
  if s3cp "$f" "$s3"; then echo "${f##*/}: saved to the runner cache bucket"; else echo "::warning::${f##*/}: saving to the cache bucket failed"; fi
fi
