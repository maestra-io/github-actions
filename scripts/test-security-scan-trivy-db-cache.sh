#!/usr/bin/env bash
# security-scan/trivy-db-cache.sh with stub `curl` (nora) and `aws` (the stack's cache bucket):
# a miss pulls the blob nora's manifest names, with the credential on stdin, saves it under its
# sha256 and unpacks it with DownloadedAt set; the next job restores it and asks nora only for
# the manifest; a new upstream digest is a miss; a cached copy that is not the digest and a blob
# from nora that is not the digest are dropped; a blob that is no DB leaves the directory empty
# (trivy downloads it itself); no bucket: nora only; the Java DB only for a tree with a JAR.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="${here}/../security-scan/trivy-db-cache.sh"
root=$(mktemp -d); trap 'rm -rf "$root"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
mkdir -p "$root/bin" "$root/blobs" "$root/s3" "$root/docker"
cat > "$root/bin/curl" <<'STUB'
#!/usr/bin/env bash
cfg=$(cat)
[ "$cfg" = "header = \"Authorization: Basic $AUTH\"" ] || { echo "bad credential config: $cfg" >&2; exit 22; }
url=${*: -1}; echo "$url" >> "$ROOT/calls"
case "$url" in
  https://packages.maestra.io/v2/ghcr/aquasecurity/*/manifests/*) n=${url%/manifests/*}; cat "$ROOT/manifest-${n##*/}" ;;
  https://packages.maestra.io/v2/ghcr/aquasecurity/*/blobs/sha256:*)
    b="$ROOT/blobs/${url##*sha256:}"; [ ! -e "$ROOT/tamper" ] || b="$ROOT/tamper"
    while [ $# -gt 1 ]; do if [ "$1" = -o ]; then cp "$b" "$2"; exit 0; fi; shift; done; exit 22 ;;
  *) echo "unexpected curl: $*" >&2; exit 22 ;;
esac
STUB
cat > "$root/bin/aws" <<'STUB'
#!/usr/bin/env bash
[ "$1 $2" = "s3 cp" ] || { echo "unexpected aws: $*" >&2; exit 2; }
src=${*: -2:1} dst=${*: -1}; echo "aws $src $dst" >> "$ROOT/calls"
p() { case "$1" in s3://bucket/cache/*) echo "$ROOT/s3/${1#s3://bucket/}" ;; s3://*) exit 3 ;; *) echo "$1" ;; esac; }
s=$(p "$src") d=$(p "$dst"); [ -e "$s" ] || exit 1; mkdir -p "$(dirname "$d")"; cp "$s" "$d"
STUB
chmod +x "$root/bin/curl" "$root/bin/aws"
# the docker config trivy-nora-env.sh writes, with a stub session token
AUTH=$(printf 'token:%s' nrs_1_stub | base64); export AUTH
jq -n --arg a "$AUTH" '{auths: {"packages.maestra.io": {auth: $a}}}' > "$root/docker/config.json"
# db <name> <db file> <tag>: a DB build of that name, its blob in the stub nora, manifest serving it
db() {
  local d; d=$(mktemp -d)
  echo "$3" > "$d/$2"; printf '{"Version":2,"NextUpdate":"2026-12-03T18:00:00Z","DownloadedAt":"0001-01-01T00:00:00Z"}' > "$d/metadata.json"
  tar -czf "$root/b" -C "$d" "$2" metadata.json; rm -rf "$d"
  h=$(sha256sum "$root/b" | cut -d' ' -f1); mv "$root/b" "$root/blobs/$h"
  printf '{"layers":[{"mediaType":"application/vnd.aquasec.trivy.%s.layer.v1.tar+gzip","digest":"sha256:%s"}]}' \
    "$([ "$1" = trivy-db ] && echo db || echo javadb)" "$h" > "$root/manifest-$1"
}
mkdir -p "$root/tree"; git -C "$root/tree" init -q
run() { # [env...]
  rm -f "$root/calls"; rm -rf "$root/cache"
  (cd "$root/tree" && env PATH="$root/bin:$PATH" ROOT="$root" DOCKER_CONFIG="$root/docker" TRIVY_CACHE_DIR="$root/cache" \
    TRIVY_DB_REPOSITORY=packages.maestra.io/ghcr/aquasecurity/trivy-db:2 \
    TRIVY_JAVA_DB_REPOSITORY=packages.maestra.io/ghcr/aquasecurity/trivy-java-db:1 \
    RUNS_ON_S3_BUCKET_CACHE=bucket RUNS_ON_AWS_REGION=eu-central-1 "$@" bash "$script") > "$root/log" 2>&1 \
    || fail "exit code: $(cat "$root/log")"
}
blob_asked() { grep -q '/blobs/' "$root/calls"; }
db_is() { # <tag>
  [ "$(cat "$root/cache/db/trivy.db" 2>/dev/null)" = "$1" ] || fail "db is not $1: $(cat "$root/log")"
  jq -e '.Version == 2 and (.DownloadedAt | startswith("0001") | not)' "$root/cache/db/metadata.json" > /dev/null \
    || fail "metadata: $(cat "$root/cache/db/metadata.json")"
  ! ls "$root/cache"/*.tar.gz > /dev/null 2>&1 || fail "blob left in the cache dir"
}

db trivy-db trivy.db build-1; h1=$h
run; db_is build-1
blob_asked || fail "miss: nora not asked"
cmp -s "$root/blobs/$h1" "$root/s3/cache/maestra-io/oci-blobs/sha256/$h1" || fail "miss: not saved under its sha256"
run; db_is build-1
! blob_asked || fail "hit: blob pulled from nora"
grep -q 'from the runner cache bucket' "$root/log" || fail "hit not reported"
! grep -q 'trivy-java-db' "$root/calls" || fail "java DB asked without a JAR"
db trivy-db trivy.db build-2 # a new upstream build: a new digest
run; db_is build-2
blob_asked || fail "new digest: not pulled from nora"
echo poisoned > "$root/s3/cache/maestra-io/oci-blobs/sha256/$h"
run; db_is build-2
blob_asked || fail "poisoned copy: not pulled from nora"
grep -q 'cached copy is not' "$root/log" || fail "poisoned copy not reported"
cmp -s "$root/blobs/$h" "$root/s3/cache/maestra-io/oci-blobs/sha256/$h" || fail "poisoned copy not replaced"
db trivy-db trivy.db build-3; echo tampered > "$root/tamper"
run; [ ! -e "$root/cache/db" ] || fail "tampered nora blob unpacked"
{ grep -q 'is not sha256:' "$root/log" && grep -q 'trivy downloads it from nora itself' "$root/log"; } || fail "tampered: $(cat "$root/log")"
[ ! -e "$root/s3/cache/maestra-io/oci-blobs/sha256/$h" ] || fail "tampered blob saved"
echo junk | gzip > "$root/tamper"; h=$(sha256sum "$root/tamper" | cut -d' ' -f1); mv "$root/tamper" "$root/blobs/$h"
printf '{"layers":[{"mediaType":"application/vnd.aquasec.trivy.db.layer.v1.tar+gzip","digest":"sha256:%s"}]}' "$h" > "$root/manifest-trivy-db"
run; [ ! -e "$root/cache/db" ] || fail "a blob that is no DB left a db dir"
grep -q 'does not unpack' "$root/log" || fail "no-DB blob: $(cat "$root/log")"
db trivy-db trivy.db build-4
run env -u RUNS_ON_S3_BUCKET_CACHE; db_is build-4
! grep -q '^aws ' "$root/calls" || fail "no bucket: aws called"
echo '{}' > "$root/manifest-trivy-db"
run; [ ! -e "$root/cache/db" ] || fail "no layer: db dir left"
grep -q 'no single' "$root/log" || fail "no layer not reported"
db trivy-db trivy.db build-5; db trivy-java-db trivy-java.db java-1
touch "$root/tree/app.jar"; git -C "$root/tree" add app.jar
run; db_is build-5
[ "$(cat "$root/cache/java-db/trivy-java.db")" = java-1 ] || fail "java DB: $(cat "$root/log")"
echo "trivy-db-cache: ok"
