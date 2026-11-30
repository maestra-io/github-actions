#!/usr/bin/env bash
# The nora images a Dockerfile names by digest, as OCI layouts for `docker buildx build
# --build-context`. Two modes, by the first argument:
#   refs     prints the Dockerfile's `packages.maestra.io/...@sha256:<digest>` references (FROM,
#            COPY --from, RUN --mount from=), sorted, and writes hash=<16 hex of that list> and
#            count=<n> to $GITHUB_OUTPUT.
#   layouts  for every reference: a layout under $ROOT that holds its config and every layer is
#            used as it is; anything else is exported by a FROM-only build (the registry's own
#            layer blobs, the pinned digest checked by that pull). Writes contexts (one
#            `<ref>=oci-layout://<dir>@<manifest digest>` per line) and, when the cache entry
#            has to be saved, key=<KEY><5-day counter> to $GITHUB_OUTPUT.
# A reference that cannot be exported is a warning and gets no context: the build pulls it.
# Env: DOCKERFILE; layouts also ROOT, KEY (cache key prefix), MATCHED (the restored key, or empty).
set -euo pipefail
: "${DOCKERFILE:?}"
refs() { grep -oE 'packages\.maestra\.io/[A-Za-z0-9._/:-]+@sha256:[0-9a-f]{64}' "$DOCKERFILE" | sort -u || true; }

case "${1:?refs|layouts}" in
  refs)
    r=$(refs)
    [ -z "$r" ] || echo "$r"
    {
      echo "hash=$(sha256sum <<<"$r" | cut -c1-16)"
      echo "count=$(grep -c . <<<"$r" || true)"
    } >> "$GITHUB_OUTPUT"
    ;;
  layouts)
    : "${ROOT:?}" "${KEY:?}"
    layout() { # <dir>: the manifest digest of a layout that holds its config and every layer
      local m l
      m=$(jq -er '.manifests[0].digest' "$1/index.json" 2>/dev/null) || return 1
      for l in $(jq -er '.config.digest, .layers[].digest' "$1/blobs/sha256/${m#sha256:}" 2>/dev/null || echo missing); do
        [ -s "$1/blobs/sha256/${l#sha256:}" ] || return 1
      done
      echo "$m"
    }
    matched=${MATCHED:-}
    mkdir -p "$ROOT/.ctx"
    contexts=""
    while IFS= read -r ref; do
      [ -n "$ref" ] || continue
      dir="$ROOT/$(sha256sum <<<"$ref" | cut -c1-16)"
      if ! m=$(layout "$dir"); then
        rm -rf "${dir:?}"
        if ! { docker buildx build --provenance=false --sbom=false --output "type=oci,dest=$dir,tar=false" \
                 -f - "$ROOT/.ctx" <<<"FROM $ref" && m=$(layout "$dir"); }; then
          echo "::warning::nora-base-layout: no OCI layout of $ref, the build pulls it from nora"
          rm -rf "${dir:?}"
          continue
        fi
        matched=
      fi
      contexts+="$ref=oci-layout://$dir@$m"$'\n'
      echo "nora-base-layout: $ref from $(du -sh "$dir" | cut -f1) of layout"
    done <<<"$(refs)"
    rmdir "$ROOT/.ctx"
    {
      echo 'contexts<<__CTX__'
      printf '%s' "$contexts"
      echo '__CTX__'
    } >> "$GITHUB_OUTPUT"
    # The cache bucket drops an entry 10 days after it was written, used or not: an entry
    # restored under an older 5-day counter is saved again from this runner.
    key="$KEY$(($(date +%s) / 432000))"
    [ "$key" = "$matched" ] || [ -z "$contexts" ] || echo "key=$key" >> "$GITHUB_OUTPUT"
    ;;
  *) echo "usage: $0 refs|layouts" >&2; exit 2 ;;
esac
