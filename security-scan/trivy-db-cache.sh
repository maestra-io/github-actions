#!/usr/bin/env bash
# trivy-db-cache.sh: trivy's vulnerability DB (and the Java DB when the tree has a JAR-like file)
# into $TRIVY_CACHE_DIR before the scan, pulled through nora once per DB build for the whole
# RunsOn stack instead of once per job (03.12.2026: 630 pulls of 141 MiB a day saturated nora).
#
# The DB is the layer blob of the OCI artifact nora serves for $TRIVY_DB_REPOSITORY (set by
# trivy-nora-env.sh, credentials from its $DOCKER_CONFIG). One manifest request names the
# layer's sha256; the blob is looked up under that sha256 in the stack's S3 cache bucket
# (cache/*, shared by every repository on the stack: the GitHub cache, Magic Cache included,
# is per repository and branch, and callers scan only PRs, so it never hit). A copy is used
# only when its sha256 is the digest nora names right now: a new upstream build (every 6 h) is
# a new digest and a miss, a tampered or truncated copy is dropped. A miss pulls the blob from
# nora, checks it and saves it for the next jobs. The DB is unpacked as trivy unpacks it, with
# DownloadedAt set as trivy sets it after its own download, so trivy does not fetch it again.
# Anything failing leaves the DB directory empty: trivy then downloads it from nora as before.
# Always exits 0. Env: TRIVY_CACHE_DIR, TRIVY_DB_REPOSITORY, TRIVY_JAVA_DB_REPOSITORY,
# DOCKER_CONFIG; RUNS_ON_S3_BUCKET_CACHE, RUNS_ON_AWS_REGION (no bucket: nora only, no save).
set -uo pipefail

warn() { echo "::warning::trivy-db-cache: $*"; }

# fetch <dir under TRIVY_CACHE_DIR> <DB file> <repository:tag> <layer media type>
fetch() {
  local dir=$1 file=$2 ref=$3 type=$4 host path auth manifest digest hex blob s3 tmp
  host=${ref%%/*} path=${ref#*/}
  auth=$(jq -er --arg h "$host" '.auths[$h].auth' "${DOCKER_CONFIG:?}/config.json") || { warn "no nora credential for $host"; return 1; }
  # the credential reaches curl as a config on stdin, never on its command line
  nora() { printf 'header = "Authorization: Basic %s"\n' "$auth" | curl -K - "$@"; }
  manifest=$(nora -fsS --retry 3 --retry-all-errors --connect-timeout 10 --max-time 30 \
    -H 'Accept: application/vnd.oci.image.manifest.v1+json' "https://$host/v2/${path%:*}/manifests/${path##*:}") \
    || { warn "$ref: no manifest from nora"; return 1; }
  digest=$(jq -r --arg t "$type" '[.layers[]? | select(.mediaType == $t)] | if length == 1 then .[0].digest else empty end' <<< "$manifest")
  [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || { warn "$ref: no single $type layer in the manifest"; return 1; }
  hex=${digest#sha256:}
  blob="$TRIVY_CACHE_DIR/$hex.tar.gz"
  ok() { [ -s "$blob" ] && echo "$hex  $blob" | sha256sum -c --status -; }
  s3=
  if [ -n "${RUNS_ON_S3_BUCKET_CACHE:-}" ] && command -v aws > /dev/null; then
    s3="s3://$RUNS_ON_S3_BUCKET_CACHE/cache/maestra-io/oci-blobs/sha256/$hex"
    s3cp() { timeout 300 aws s3 cp --only-show-errors ${RUNS_ON_AWS_REGION:+--region "$RUNS_ON_AWS_REGION"} "$@"; }
  fi
  mkdir -p "$TRIVY_CACHE_DIR"
  if [ -n "$s3" ] && s3cp "$s3" "$blob" 2> /dev/null && ok; then
    echo "$ref $digest: from the runner cache bucket, nothing pulled from nora"
  else
    [ ! -s "$blob" ] || warn "$ref: the cached copy is not $digest, pulling it from nora"
    rm -f "$blob"
    nora -fsSL --retry 4 --retry-delay 5 --retry-all-errors --connect-timeout 10 --speed-limit 102400 --speed-time 60 \
      --max-time 480 --retry-max-time 480 -o "$blob" "https://$host/v2/${path%:*}/blobs/$digest" \
      || { rm -f "$blob"; warn "$ref: pulling $digest from nora failed"; return 1; }
    ok || { rm -f "$blob"; warn "$ref: the blob from nora is not $digest"; return 1; }
    echo "$ref $digest: pulled from nora"
    if [ -n "$s3" ]; then
      if s3cp "$blob" "$s3"; then echo "saved to the runner cache bucket for the next jobs"; else warn "saving $digest to the cache bucket failed"; fi
    fi
  fi
  tmp=$(mktemp -d "$TRIVY_CACHE_DIR/.$dir.XXXXXX")
  if ! { tar --no-same-owner -xzf "$blob" -C "$tmp" && [ -s "$tmp/$file" ] \
    && jq -e '.Version' "$tmp/metadata.json" > /dev/null \
    && jq '.DownloadedAt = (now | todate)' "$tmp/metadata.json" > "$tmp/m"; }; then
    rm -rf "$tmp" "$blob"; warn "$ref: $digest does not unpack to $file + metadata.json"; return 1
  fi
  rm -f "$blob" && mv "$tmp/m" "$tmp/metadata.json" && rm -rf "${TRIVY_CACHE_DIR:?}/$dir" && mv "$tmp" "$TRIVY_CACHE_DIR/$dir"
}

get() { # <dir> <DB file> <repository:tag> <layer media type>
  fetch "$@" || { rm -rf "${TRIVY_CACHE_DIR:?}/$1"; warn "$3: trivy downloads it from nora itself"; }
}

: "${TRIVY_CACHE_DIR:?}"
get db trivy.db "${TRIVY_DB_REPOSITORY:?}" application/vnd.aquasec.trivy.db.layer.v1.tar+gzip
# trivy reads the Java DB (963 MiB) only for these files (its jar analyzer): only then.
if [ -n "$(git ls-files -- '*.jar' '*.war' '*.ear' '*.par' 2> /dev/null | head -1)" ]; then
  get java-db trivy-java.db "${TRIVY_JAVA_DB_REPOSITORY:?}" application/vnd.aquasec.trivy.javadb.layer.v1.tar+gzip
fi
exit 0
