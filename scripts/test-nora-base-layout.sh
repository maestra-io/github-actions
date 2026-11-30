#!/usr/bin/env bash
# nora-base-layout/nora-base-layout.sh (stub docker): the Dockerfile's nora references by digest
# become build contexts; a restored layout pulls nothing, one under an older counter or without
# a layer is saved again, a failed export is a warning and no context.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../nora-base-layout/nora-base-layout.sh"
root=$(mktemp -d); trap 'rm -rf "$root"' EXIT
eq() { [ "$1" = "$2" ] || { printf 'FAIL %s\n  got:  %s\n  want: %s\n' "$3" "$1" "$2"; cat "$root/log" 2>/dev/null; exit 1; }; }
d1=$(printf 'a%.0s' {1..64}); d2=$(printf 'b%.0s' {1..64})
a="packages.maestra.io/mcr/dotnet/sdk:10.0@sha256:$d1"; b="packages.maestra.io/ecr-public/x/nora-apt:1.0.0@sha256:$d2"
cat > "$root/Dockerfile" <<EOF
FROM $a AS build
FROM docker.io/library/alpine:3.22@sha256:$d1
RUN --mount=type=bind,from=$b,source=/x,target=/x true
COPY --from=$a /a /a
FROM packages.maestra.io/mcr/untagged-by-digest:1
EOF
mkdir -p "$root/bin"
cat > "$root/bin/docker" <<'D'
#!/usr/bin/env bash
echo "$(cat) | $*" >> "${FAKE_CALLS:?}"
[ -z "${FAKE_FAIL:-}" ] || exit 1
dest=$(sed -n 's/.*dest=\([^,]*\),tar=false.*/\1/p' <<<"$*"); mkdir -p "$dest/blobs/sha256"
echo config > "$dest/blobs/sha256/c1"; echo layer > "$dest/blobs/sha256/l1"
echo '{"config":{"digest":"sha256:c1"},"layers":[{"digest":"sha256:l1"}]}' > "$dest/blobs/sha256/m1"
echo '{"manifests":[{"digest":"sha256:m1"}]}' > "$dest/index.json"
D
chmod 755 "$root/bin/docker"
run() { # run <mode> [VAR=value...]: stdout in $root/stdout, the step output in $root/out
  local mode=$1; shift
  : > "$root/out"; : > "$root/calls"
  env MATCHED= "$@" PATH="$root/bin:$PATH" DOCKERFILE="$root/Dockerfile" ROOT="$root/layouts" KEY=k- \
    GITHUB_OUTPUT="$root/out" FAKE_CALLS="$root/calls" bash "$script" "$mode" > "$root/stdout" 2> "$root/log" \
    || { cat "$root/log"; echo "FAIL $mode exited non-zero"; exit 1; }
}

run refs
eq "$(cat "$root/stdout")" "$(printf '%s\n%s' "$b" "$a")" "refs: nora references by digest, once each, sorted"
eq "$(cat "$root/out")" "$(printf 'hash=%s\ncount=2' "$(printf '%s\n%s\n' "$b" "$a" | sha256sum | cut -c1-16)")" "refs: hash and count"
echo 'FROM alpine' > "$root/none"
: > "$root/out"; DOCKERFILE="$root/none" GITHUB_OUTPUT="$root/out" bash "$script" refs > "$root/stdout"
eq "$(sed -n 2p "$root/out")" "count=0" "refs: a Dockerfile without nora digests counts 0"

dir() { echo "$root/layouts/$(sha256sum <<<"$1" | cut -c1-16)"; }
key="k-$(($(date +%s) / 432000))"
want=$(printf 'contexts<<__CTX__\n%s=oci-layout://%s@sha256:m1\n%s=oci-layout://%s@sha256:m1\n__CTX__' "$b" "$(dir "$b")" "$a" "$(dir "$a")")
run layouts
eq "$(cat "$root/out")" "$(printf '%s\nkey=%s' "$want" "$key")" "layouts: a miss exports both and saves"
eq "$(grep -c . "$root/calls")" "2" "layouts: one export per reference"
eq "$(sed -n 1p "$root/calls" | cut -d'|' -f1)" "FROM $b " "layouts: the export is a FROM-only build"
run layouts MATCHED="$key"
eq "$(cat "$root/out")" "$want" "layouts: restored layouts are used as they are"
eq "$(cat "$root/calls")" "" "layouts: restored layouts pull nothing"
run layouts MATCHED=k-1
eq "$(cat "$root/out")" "$(printf '%s\nkey=%s' "$want" "$key")" "layouts: an entry under an older counter is saved again"
eq "$(cat "$root/calls")" "" "layouts: saving again pulls nothing"
rm -f "$(dir "$a")/blobs/sha256/l1"
run layouts MATCHED="$key"
eq "$(cat "$root/out")" "$(printf '%s\nkey=%s' "$want" "$key")" "layouts: a layout without a layer is exported again and saved"
eq "$(grep -c . "$root/calls")" "1" "layouts: only the broken one is exported"
rm -rf "${root:?}/layouts"
run layouts FAKE_FAIL=1
eq "$(cat "$root/out")" "$(printf 'contexts<<__CTX__\n__CTX__')" "layouts: a failed export gives no context and no save"
eq "$(grep -c '::warning::nora-base-layout: no OCI layout' "$root/stdout")" "2" "layouts: a failed export is a warning"
echo "ok: nora-base-layout"
