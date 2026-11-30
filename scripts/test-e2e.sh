#!/usr/bin/env bash
#
# Self-check for the e2e jobs of mcf-build.yml: the tests/e2e/ detection (only with
# tests/package.json, not on LocalizationPull), the wiring of e2e-stand (the hot-test
# conditions but renovate/*, plus tests/e2e/, no input, stand-prefix e2e, the static artifact) and e2e
# (only unless e2e: false, on a stand with a route, advisory unless e2e-required or renovate/*, never
# holds the image), the
# Vault credentials (step outputs only, never printed), the e2e step summary from
# Playwright JUnit and the release-time e2e-image (its Dockerfile from tests/node_modules, a
# root workspace's hoisted packages copied in, linked local packages by content; release waits
# for it only with tests/e2e/).
# Runs the inline blocks of the reusable workflow itself.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
wf="$here/../.github/workflows/mcf-build.yml"
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT

eq() { [ "$1" = "$2" ] || { printf 'FAIL %s\n  got:  %s\n  want: %s\n' "$3" "$1" "$2"; exit 1; }; }
has() { grep -qF -- "$2" <<<"$1" || { printf 'FAIL %s: no line %s\n%s\n' "$3" "$2" "$1"; exit 1; }; }
hasnt() { if grep -qF -- "$2" <<<"$1"; then printf 'FAIL %s: unexpected %s\n%s\n' "$3" "$2" "$1"; exit 1; fi; }
block() {
  local prog
  prog=$(sed -n "/# >>> $1/,/# <<< $1/p" "$wf" | sed 's/^          //')
  [ -n "$prog" ] || { echo "$1 block not found in $wf" >&2; exit 1; }
  printf '%s\n' "$prog"
}
# job <name> <key>: the value of a top-level key (needs, if) of a job in the workflow
job() { awk -v j="  $1:" -v k="    $2: " '$0 == j { on = 1; next } on && /^  [a-z]/ { exit }
  on && index($0, k) == 1 { print substr($0, length(k) + 1); exit }' "$wf"; }
# jobtext <name>: every line of a job
jobtext() { awk -v j="  $1:" '$0 == j { on = 1; next } on && /^  [a-z#]/ { exit } on' "$wf"; }

detect_prog=$(block tests-detect)
# detect <repo dir> <playwright event>; prints the step outputs
detect() {
  : > "$root/detect.out"
  (cd "$1" && PLAYWRIGHT_EVENT="$2" GITHUB_HEAD_REF=LocalizationPull GITHUB_OUTPUT="$root/detect.out" \
    bash -c "set -eo pipefail; $detect_prog") > "$root/detect.log" 2>&1 \
    || { echo "FAIL detect exited non-zero in $1"; cat "$root/detect.log"; exit 1; }
  tr '\n' ' ' < "$root/detect.out" | sed 's/ $//'
}
repo() { # repo <name> <file under it>...
  local d="$root/repos/$1"; shift; mkdir -p "$d"
  for f in "$@"; do mkdir -p "$d/$(dirname "$f")"; echo '{}' > "$d/$f"; done
  echo "$d"
}
e2e_cfg=tests/e2e/playwright.config.ts
fn_cfg=tests/functional/playwright.config.ts
lockfile=$(repo lockfile package.json tests/package.json tests/package-lock.json "$e2e_cfg")
workspace=$(repo workspace package.json tests/package.json "$e2e_cfg")
both=$(repo both package.json tests/package.json tests/package-lock.json "$e2e_cfg" "$fn_cfg")
cfg_only=$(repo config-only package.json "$e2e_cfg")
eq "$(detect "$lockfile" true)" "tests=true tests-layout=lockfile functional=false e2e=true" "e2e, tests/ with its own lockfile"
eq "$(detect "$workspace" true)" "tests=true tests-layout=workspace functional=false e2e=true" "e2e, tests/ as a root workspace"
eq "$(detect "$both" true)" "tests=true tests-layout=lockfile functional=true e2e=true" "functional and e2e"
eq "$(detect "$lockfile" false)" "tests=true tests-layout=lockfile functional=false e2e=false" "excluded branch"
grep -qF 'no e2e tests on LocalizationPull' "$root/detect.log" || { echo "FAIL excluded branch is not named in the log"; exit 1; }
eq "$(detect "$cfg_only" true)" "tests=false tests-layout=none functional=false e2e=false" "e2e config without tests/package.json"
grep -qF '::warning::tests/e2e/playwright.config.ts without tests/package.json' "$root/detect.log" \
  || { echo "FAIL e2e config without tests/package.json emits no ::warning::"; exit 1; }
grep -qxF '            tests/e2e/playwright.config.ts' "$wf" || { echo "FAIL the version job does not check out the e2e config"; exit 1; }
echo "e2e detect: ok"

# shellcheck disable=SC2016 # the expressions are matched literally
{
  eq "$(job e2e-stand if)" '${{ needs.version.outputs.e2e-stand == '"'true'"' }}' "e2e-stand runs on the version job's verdict"
  grep -qF 'e2e-stand: ${{ steps.v.outputs.e2e-stand == '"'true'"' && steps.tests.outputs.e2e == '"'true'"' }}' "$wf" \
    || { echo "FAIL e2e-stand is not E2E_STAND && e2e"; exit 1; }
  grep -qF 'E2E_STAND: ${{ github.event_name == '"'pull_request'"' && github.event.pull_request.head.repo.full_name == github.repository && github.head_ref != '"'LocalizationPull'"' }}' "$wf" \
    || { echo "FAIL E2E_STAND is not pull_request, no fork, no LocalizationPull (renovate/* included)"; exit 1; }
  grep -qF 'echo "e2e-stand=$E2E_STAND"' "$wf" || { echo "FAIL the v step does not output E2E_STAND"; exit 1; }
  grep -qF 'if [ "$PR_STANDS" = true ] && [ "$HOT_TEST_INPUT" = true ]; then HOT_TEST=true; fi' "$wf" \
    || { echo "FAIL hot-test is not pr-stands && input hot-test"; exit 1; }
  grep -qF 'PR_STANDS: ${{ github.event_name == '"'pull_request'"' && github.event.pull_request.head.repo.full_name == github.repository && !startsWith(github.head_ref, '"'renovate/'"') && github.head_ref != '"'LocalizationPull'"' }}' "$wf" \
    || { echo "FAIL PR_STANDS is not pull_request, no fork, no renovate/*, no LocalizationPull"; exit 1; }
  grep -qF "needs.version.outputs.e2e-stand == 'true'" <<<"$(jobtext build)" || { echo "FAIL build does not upload static for e2e-stand"; exit 1; }
}
eq "$(job e2e-stand needs)" "[version, build]" "e2e-stand needs"
if grep -qE 'inputs\.e2e-stand|^      e2e-stand:$' "$wf"; then echo "FAIL e2e-stand is behind an input: the stand is unconditional"; exit 1; fi
eq "$(awk '/^      e2e:$/ { on = 1; next } on && /default:/ { print $2; exit }' "$wf")" "true" "e2e runs by default, e2e: false opts a repo out"
grep -qF "      e2e: \${{ steps.tests.outputs.e2e }}" "$wf" || { echo "FAIL the e2e detection output depends on more than the files"; exit 1; }
stand=$(jobtext e2e-stand); hot=$(jobtext hot-test)
has "$stand" "      stand-prefix: e2e" "e2e-stand prefix"
eq "$(grep -A20 '^    with:' <<<"$stand" | grep -v stand-prefix)" "$(grep -A20 '^    with:' <<<"$hot" | grep -v '^      pages:')" "e2e-stand passes the hot-test inputs but pages"
eq "$(job e2e-stand uses)" "$(job hot-test uses)" "e2e-stand calls the same workflow as hot-test"
echo "e2e-stand wiring: ok"

eq "$(job e2e needs)" "[version, install, tests-install, e2e-stand]" "e2e needs"
# shellcheck disable=SC2016 # the expressions are matched literally
{
  eq "$(job e2e continue-on-error)" '${{ needs.version.outputs.e2e-required != '"'true'"' }}' "e2e failure is advisory only when not required"
  grep -qxF '      e2e-required: ${{ inputs.e2e-required || startsWith(github.head_ref, '"'renovate/'"') }}' "$wf" \
    || { echo "FAIL e2e-required is not the input or a renovate/* branch"; exit 1; }
  has "$(jobtext e2e)" '          REQUIRED: ${{ needs.version.outputs.e2e-required }}' "e2e summary reads the effective e2e-required"
  if grep -n 'inputs\.e2e-required' "$wf" | grep -v '      e2e-required: ${{ inputs.e2e-required ||'; then
    echo "FAIL inputs.e2e-required read past the version job's e2e-required"; exit 1
  fi
  e2e_if=$(job e2e if)
  for c in '!cancelled()' 'inputs.e2e &&' "needs.e2e-stand.result == 'success'" "needs.e2e-stand.outputs.route == 'true'" \
    "needs.version.outputs.e2e == 'true'" "needs.install.result == 'success'" \
    "(needs.tests-install.result == 'success' || needs.tests-install.result == 'skipped')"; do
    has "$e2e_if" "$c" "e2e if"
  done
}
eq "$(job e2e timeout-minutes)" "60" "e2e timeout"
for j in image release sourcemaps bake; do
  if grep -qE '(\[|, )e2e(,|\])' <<<"$(job "$j" needs)"; then echo "FAIL $j waits for e2e: it is advisory"; exit 1; fi
done
echo "e2e gate: ok"

e2e=$(jobtext e2e)
pw_line="v=\$(node -p \"require('@playwright/test/package.json').version\" || true)"
has "$e2e" "$pw_line" "e2e Playwright version"
# No job downloads a browser (issues-maestra#1649): the tests run in PLAYWRIGHT_IMAGE.
if grep -nE 'playwright install|ms-playwright' "$wf"; then echo "FAIL a job downloads a Playwright browser"; exit 1; fi
eq "$(grep -cF "$pw_line" "$wf")" "$(grep -cF '# >>> playwright-image' "$wf")" "every image tag reads @playwright/test/package.json"
eq "$(grep -c '^  PLAYWRIGHT_IMAGE: packages.maestra.io/mcr/playwright$' "$wf")" "1" "PLAYWRIGHT_IMAGE through nora"
img_prog=$(awk 'index($0,"# >>> playwright-image"){n++} n==1{print} n==1&&index($0,"# <<< playwright-image"){exit}' "$wf" | sed 's/^          //')
eq "$(sed -n '/# >>> playwright-image/,/# <<< playwright-image/p' "$wf" | sed 's/^          //')" \
  "$(printf '%s\n%s' "$img_prog" "$img_prog")" "playwright-image: functional and e2e carry the same copy"
has "$e2e" "          # >>> nora-cred-helper (scripts/test-dotnet-service-build.sh runs this block; all copies equal)" "e2e pulls the image through nora"
has "$e2e" "            -e PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1 -e CI -e BASE_URL -e ADMINSITE_USERNAME -e ADMINSITE_PASSWORD \\" "e2e env into the container by name"
has "$e2e" "          docker run --rm --init --ipc=host --network host --user \"\$(id -u):\$(id -g)\" \\" "e2e runs in the image"
has "$e2e" "            -e TEST_ENVIRONMENT -e RETRIES -e WORKERS \"\$IMAGE\" npm run e2e:ci 2>&1 | tee \"\$RUNNER_TEMP/e2e.log\"" "e2e in the image"
# A fake docker: imagetools knows v1.56.1 only, pull records its argument.
fake="$root/fake-docker"; mkdir -p "$fake/bin" "$fake/home/.docker"; echo '{}' > "$fake/home/.docker/config.json"
cat > "$fake/bin/docker" <<'D'
#!/usr/bin/env bash
case "$*" in
  "buildx imagetools inspect packages.maestra.io/mcr/playwright:v1.56.1-noble --format {{json .Manifest}}") echo '{"digest":"sha256:abc"}' ;;
  "pull -q "*) echo "$3" >> "${FAKE_PULLS:?}" ;;
  *) echo "ERROR: not found" >&2; exit 1 ;;
esac
D
chmod 755 "$fake/bin/docker"
image() { # image <playwright version>: the step's output, fails the test when the block fails unexpectedly
  : > "$fake/out"; : > "$fake/pulls"
  PATH="$fake/bin:$PATH" HOME="$fake/home" PLAYWRIGHT_IMAGE=packages.maestra.io/mcr/playwright PLAYWRIGHT="$1" \
    GITHUB_OUTPUT="$fake/out" FAKE_PULLS="$fake/pulls" bash -c "set -eo pipefail; $img_prog" > "$fake/log" 2>&1
}
image 1.56.1 || { cat "$fake/log"; echo "FAIL playwright-image exited non-zero"; exit 1; }
eq "$(cat "$fake/out")" "$(printf 'image=packages.maestra.io/mcr/playwright@sha256:abc\ndigest=abc')" "playwright-image runs by digest"
eq "$(cat "$fake/pulls")" "" "playwright-image only resolves the digest: playwright-pull pulls it"
eq "$(jq -c .credHelpers "$fake/home/.docker/config.json")" '{"packages.maestra.io":"nora"}' "playwright-image nora credentials"
# The image cache (issues-maestra#1649): functional and e2e carry the same steps, keyed by the digest.
cache_steps=$(awk '/# >>> playwright-cache restore/{on=1} on{print} /# <<< playwright-cache save/{on=0}' "$wf")
cache_first=$(awk '/# >>> playwright-cache restore/{on=1} on{print} /# <<< playwright-cache save/{exit}' "$wf")
eq "$(grep -c '# >>> playwright-cache restore' "$wf")" "2" "playwright-cache in functional and e2e"
eq "$cache_steps" "$(printf '%s\n%s' "$cache_first" "$cache_first")" "playwright-cache: functional and e2e carry the same copy"
has "$e2e" "      # >>> playwright-cache restore" "e2e restores the Playwright image cache"
has "$(jobtext functional)" "      # >>> playwright-cache restore" "functional restores the Playwright image cache"
key='          key: playwright-image-${{ runner.os }}-${{ runner.arch }}-${{ steps.image.outputs.digest }}'
eq "$(grep -cF -- "$key" <<<"$cache_first")" "2" "restore and save use the digest key"
hasnt "$cache_first" "restore-keys" "no prefix restore: only this digest is loaded"
for s in restore pack save; do
  has "$(awk -v n="playwright image cache ($s)" 'index($0,n){on=1} on&&/continue-on-error/{print;exit}' <<<"$cache_first")" \
    "continue-on-error: true" "cache $s never fails the job"
done
hasnt "$(awk '/name: playwright image \(pull\)/{on=1} on&&/run: \|/{exit} on' <<<"$cache_first")" "continue-on-error" "the pull itself fails the job"
pull_prog=$(awk 'index($0,"# >>> playwright-pull"){n++} n==1{print} n==1&&index($0,"# <<< playwright-pull"){exit}' "$wf" | sed 's/^          //')
# A fake docker for playwright-pull: load prints FAKE_LOADED, the image's ID is FAKE_ID.
cat > "$fake/bin/docker" <<'D'
#!/usr/bin/env bash
case "$*" in
  "load -q") cat > /dev/null; [ -n "${FAKE_LOADED:-}" ] || exit 1; echo "Loaded image ID: $FAKE_LOADED" ;;
  "pull -q "*) echo "$3" >> "${FAKE_PULLS:?}" ;;
  "image inspect -f {{.Id}} "*) echo "$FAKE_ID" ;;
  *) echo "ERROR: $*" >&2; exit 1 ;;
esac
D
pull() { # pull <cache-hit> <loaded ID>: playwright-pull with a cache file, the image is sha256:cfg
  : > "$fake/out"; : > "$fake/pulls"; mkdir -p "$fake/tmp/playwright-image"
  echo data | zstd -q -f -o "$fake/tmp/playwright-image/image.tar.zst"
  PATH="$fake/bin:$PATH" HIT="$1" FAKE_LOADED="$2" FAKE_ID=sha256:cfg RUNNER_TEMP="$fake/tmp" \
    IMAGE=packages.maestra.io/mcr/playwright@sha256:abc GITHUB_OUTPUT="$fake/out" FAKE_PULLS="$fake/pulls" \
    bash -c "set -eo pipefail; $pull_prog" > "$fake/log" 2>&1 || { cat "$fake/log"; echo "FAIL playwright-pull exited non-zero"; exit 1; }
  eq "$(cat "$fake/pulls")" "packages.maestra.io/mcr/playwright@sha256:abc" "playwright-pull pulls the digest (hit=$1)"
  eq "$(cat "$fake/out")" "id=sha256:cfg" "playwright-pull image ID (hit=$1)"
}
pull true sha256:cfg; grep -qF "playwright image cache: hit, packages.maestra.io/mcr/playwright@sha256:abc (sha256:cfg) verified" "$fake/log" \
  || { cat "$fake/log"; echo "FAIL playwright-pull: hit not logged"; exit 1; }
pull false sha256:cfg; grep -qF "playwright image cache: miss" "$fake/log" || { cat "$fake/log"; echo "FAIL playwright-pull: a miss loads nothing"; exit 1; }
pull true sha256:other; grep -qF "::warning::playwright image cache: loaded sha256:other, but" "$fake/log" \
  || { cat "$fake/log"; echo "FAIL playwright-pull: a cached image of another digest is not reported"; exit 1; }
pull true ""; grep -qF "::warning::playwright image cache: docker load failed" "$fake/log" \
  || { cat "$fake/log"; echo "FAIL playwright-pull: a failed load is not reported"; exit 1; }
echo "playwright image cache: ok"
# back to the imagetools fake for the cases below
cat > "$fake/bin/docker" <<'D'
#!/usr/bin/env bash
case "$*" in
  "buildx imagetools inspect packages.maestra.io/mcr/playwright:v1.56.1-noble --format {{json .Manifest}}") echo '{"digest":"sha256:abc"}' ;;
  "pull -q "*) echo "$3" >> "${FAKE_PULLS:?}" ;;
  *) echo "ERROR: not found" >&2; exit 1 ;;
esac
D
if image 9.9.9; then echo "FAIL playwright-image passed for a tag nora does not serve"; exit 1; fi
grep -qF '::error::nora does not serve packages.maestra.io/mcr/playwright:v9.9.9-noble' "$fake/log" \
  || { cat "$fake/log"; echo "FAIL playwright-image: no error for a missing tag"; exit 1; }
eq "$(cat "$fake/pulls")" "" "playwright-image pulls nothing for a missing tag"
has "$e2e" "path: *root-node-modules" "e2e restores the root cache with the shared path list"
has "$e2e" "npm run e2e:ci 2>&1 | tee \"\$RUNNER_TEMP/e2e.log\"" "e2e log captured"
# shellcheck disable=SC2016 # the expressions are matched literally
for env in 'CI: "true"' 'BASE_URL: ${{ needs.e2e-stand.outputs.url }}' 'TEST_ENVIRONMENT: pull-request' \
  'RETRIES: "2"' 'WORKERS: ${{ inputs.e2e-workers }}'; do
  has "$e2e" "          $env" "e2e run env"
done
echo "e2e run: ok"

# The credentials leave the Vault step only as masked outputs into the run step's env.
has "$e2e" "          exportEnv: false" "vault-action does not export the credentials to every later step"
has "$e2e" "          role: \${{ inputs.e2e-vault-role }}" "vault role input"
has "$e2e" "            \${{ inputs.e2e-vault-secret }} ADMINSITE_PASSWORD | ADMINSITE_PASSWORD" "vault password line"
has "$e2e" "            \${{ inputs.e2e-vault-secret }} ADMINSITE_USERNAME | ADMINSITE_USERNAME ;" "vault username line"
eq "$(grep -v '^ *#' "$wf" | grep -c 'ADMINSITE_PASSWORD')" "3" "ADMINSITE_PASSWORD only in the Vault secret line, the run env and docker run -e by name"
if grep -n 'ADMINSITE_[A-Z]*=' "$wf"; then echo "FAIL a credential value on a command line"; exit 1; fi
has "$e2e" "          ADMINSITE_PASSWORD: \${{ steps.vault.outputs.ADMINSITE_PASSWORD }}" "password from the Vault step output"
has "$e2e" "          ADMINSITE_USERNAME: \${{ steps.vault.outputs.ADMINSITE_USERNAME }}" "username from the Vault step output"
if grep -nE '(echo|printf|tee|cat|::add-mask::|set -x).*ADMINSITE_' "$wf"; then echo "FAIL a step prints the credentials"; exit 1; fi
echo "e2e credentials: ok"

eq "$(job e2e-image needs)" "[version, install, tests-install, checks, test, build, tests-checks, functional]" "e2e-image needs"
# shellcheck disable=SC2016 # the expressions are matched literally
{
  e2e_image_if=$(job e2e-image if)
  image_if=$(job image if)
  # image's gate verbatim first: e2e-image pushes alongside image, never before the tests pass.
  [[ "$e2e_image_if" == "${image_if%' }}'} && "* ]] || { printf 'FAIL e2e-image if does not start with the gate of image\n  got:  %s\n' "$e2e_image_if"; exit 1; }
  for c in "needs.version.outputs.e2e == 'true'" \
    "needs.install.result == 'success'" "(needs.tests-install.result == 'success' || needs.tests-install.result == 'skipped')"; do
    has "$e2e_image_if" "$c" "e2e-image if"
  done
  hasnt "$e2e_image_if" "needs.image" "e2e-image does not wait for image"
  eq "$(job e2e-image runs-on)" "runs-on=\${{ github.run_id }}-e2e-image/pool=build" "e2e-image on pool=build (CPU-bound build and syft)"
  hasnt "$e2e_image_if" "inputs.e2e" "e2e-image does not depend on the PR e2e input"
  has "$(job release needs)" "e2e-image" "release waits for e2e-image"
  has "$(job release if)" "(needs.version.outputs.e2e != 'true' || needs.e2e-image.result == 'success')" "a skipped e2e-image holds nothing"
}
ei=$(jobtext e2e-image); deps=$(jobtext deps-image)
for l in "          repositories: \${{ needs.version.outputs.image }}-e2e" "          context: tests" \
  "          file: \${{ runner.temp }}/Dockerfile.e2e" \
  "          tags: \${{ steps.ecr.outputs.registry }}/\${{ needs.version.outputs.image }}-e2e:\${{ needs.version.outputs.release }}" \
  "          cache-from: type=gha,scope=mcf-e2e-\${{ needs.version.outputs.image }}" \
  "          cache-to: type=gha,mode=max,ignore-error=true,scope=mcf-e2e-\${{ needs.version.outputs.image }}" \
  "          image: \${{ steps.ecr.outputs.registry }}/\${{ needs.version.outputs.image }}-e2e" \
  "          path: *root-node-modules" "          path: tests/node_modules"; do
  has "$ei" "$l" "e2e-image"
done
eq "$(grep -A3 '^          labels: |$' <<<"$ei")" "$(grep -A3 '^          labels: |$' <<<"$deps")" "e2e-image labels as with-deps"
eq "$(grep -B1 'uses: maestra-io/github-actions/sign-image@' <<<"$ei")" "$(grep -B1 'uses: maestra-io/github-actions/sign-image@' <<<"$deps")" "e2e-image signs best-effort with the with-deps pin"
eq "$(grep 'uses: maestra-io/github-actions/push-to-aws-ecr-repository@' <<<"$ei")" "$(grep 'uses: maestra-io/github-actions/push-to-aws-ecr-repository@' <<<"$deps")" "e2e-image ECR action pin as with-deps"
hasnt "$ei" "mcr.microsoft.com/playwright:" "e2e-image pulls the Playwright base through nora"
has "$ei" "          jq --arg h \"\${PLAYWRIGHT_IMAGE%%/*}\" '.credHelpers[\$h] = \"nora\"' \"\$cfg\" > \"\$cfg.t\" && mv \"\$cfg.t\" \"\$cfg\"" "e2e-image nora credentials for PLAYWRIGHT_IMAGE's host"
has "$ei" "          # >>> nora-cred-helper (scripts/test-dotnet-service-build.sh runs this block; all copies equal)" "e2e-image pulls DEPS_BASE through nora"
has "$ei" "          jq --arg h \"\${DEPS_BASE%%/*}\" '.credHelpers[\$h] = \"nora\"' \"\$cfg\" > \"\$cfg.t\" && mv \"\$cfg.t\" \"\$cfg\"" "e2e-image nora credentials for DEPS_BASE's host"
has "$ei" "          package-manager-cache: false" "e2e-image publishes: no package manager cache from setup-node"
echo "e2e-image wiring: ok"

ctx_prog=$(block e2e-image-context)
# ctx <repo dir> <layout>; prints the Dockerfile, fails the test when the block fails
ctx() {
  (cd "$1" && PATH="$fake/bin:$PATH" PLAYWRIGHT_IMAGE=packages.maestra.io/mcr/playwright DEPS_BASE='node:24-slim@sha256:0' LAYOUT="$2" RUNNER_TEMP="$1/.tmp" bash -c "set -eo pipefail; mkdir -p \"\$RUNNER_TEMP\"; $ctx_prog") > "$root/ctx.log" 2>&1 \
    || { echo "FAIL e2e-image-context exited non-zero in $1"; cat "$root/ctx.log"; exit 1; }
  cat "$1/.tmp/Dockerfile.e2e"
}
ctx_fails() { # ctx_fails <repo dir> <layout> <error>
  if (cd "$1" && PATH="$fake/bin:$PATH" PLAYWRIGHT_IMAGE=packages.maestra.io/mcr/playwright DEPS_BASE='node:24-slim@sha256:0' LAYOUT="$2" RUNNER_TEMP="$1/.tmp" bash -c "set -eo pipefail; mkdir -p \"\$RUNNER_TEMP\"; $ctx_prog") > "$root/ctx.log" 2>&1; then
    echo "FAIL e2e-image-context passed in $1"; exit 1
  fi
  grep -qF -- "$3" "$root/ctx.log" || { echo "FAIL e2e-image-context in $1: no $3"; cat "$root/ctx.log"; exit 1; }
}
pkg() { mkdir -p "$1"; printf '{"name":"%s","version":"%s"}\n' "${1##*/node_modules/}" "$2" > "$1/package.json"; }
want=$(printf '%s\n' 'FROM node:24-slim@sha256:0 AS npm' 'FROM packages.maestra.io/mcr/playwright:v1.56.1-noble@sha256:abc' \
  'ARG BASE_REFRESH' \
  'RUN --mount=type=secret,id=PRIVATE_PACKAGES_TOKEN,required=true --mount=type=bind,from=packages.maestra.io/ecr-public/g5f9s8a4/nora-apt:1.0.0@sha256:cd5fcec38f8b7c4fdd283d41f49ac656751d4deed168111f89f44976a43a8178,target=/nora-apt,rw . /nora-apt/env.sh && apt-get update && DEBIAN_FRONTEND=noninteractive apt-get upgrade -y && rm -rf /var/lib/apt/lists/*' \
  'RUN rm -rf /usr/lib/node_modules/npm' 'COPY --from=npm /usr/local/lib/node_modules/npm /usr/lib/node_modules/npm' \
  'WORKDIR /tests' 'RUN chown pwuser:pwuser /tests' \
  'COPY --chown=pwuser:pwuser node_modules node_modules' 'COPY --chown=pwuser:pwuser --exclude=node_modules . .' \
  'USER pwuser' 'CMD ["npm","run","e2e:ci"]')

pkg "$lockfile/tests/node_modules/@playwright/test" 1.56.1
pkg "$lockfile/node_modules/@playwright/test" 1.40.0
eq "$(ctx "$lockfile" lockfile)" "$want" "Dockerfile.e2e, tests/ with its own lockfile"
[ ! -e "$lockfile/tests/node_modules/@playwright/test/node_modules" ] || { echo "FAIL lockfile layout copied the root node_modules"; exit 1; }

pkg "$workspace/node_modules/@playwright/test" 1.56.1
pkg "$workspace/node_modules/dotenv" 17.0.0
pkg "$workspace/node_modules/eslint" 9.0.0
pkg "$workspace/tests/node_modules/eslint" 8.57.0
mkdir -p "$workspace/node_modules/.bin" "$workspace/tests/node_modules/.bin"
ln -s ../@playwright/test/cli.js "$workspace/node_modules/.bin/playwright"
ln -s ../eslint/bin/eslint.js "$workspace/node_modules/.bin/eslint"
ln -s ../eslint/bin/eslint.js "$workspace/tests/node_modules/.bin/eslint"
ln -s ../tests "$workspace/node_modules/frontend-x-tests"
mkdir -p "$workspace/packages/helpers"; pkg "$workspace/packages/helpers/node_modules/x" 1.0.0
printf '{"name":"@x/helpers","version":"2.0.0"}\n' > "$workspace/packages/helpers/package.json"
mkdir -p "$workspace/node_modules/@x"; ln -s ../../packages/helpers "$workspace/node_modules/@x/helpers"
ln -s ../missing "$workspace/node_modules/dangling"
eq "$(ctx "$workspace" workspace)" "$want" "Dockerfile.e2e, tests/ as a root workspace"
eq "$(jq -r .version "$workspace/tests/node_modules/@playwright/test/package.json")" "1.56.1" "hoisted @playwright/test copied into tests/node_modules"
eq "$(jq -r .version "$workspace/tests/node_modules/dotenv/package.json")" "17.0.0" "hoisted package copied"
eq "$(jq -r .version "$workspace/tests/node_modules/eslint/package.json")" "8.57.0" "tests/node_modules keeps its own version over the root's"
eq "$(ls "$workspace/tests/node_modules/eslint")" "package.json" "the root's eslint is not copied into the tests/ one"
eq "$(readlink "$workspace/tests/node_modules/.bin/playwright")" "../@playwright/test/cli.js" "root .bin link copied as a link"
[ ! -e "$workspace/tests/node_modules/frontend-x-tests" ] && [ ! -L "$workspace/tests/node_modules/frontend-x-tests" ] \
  || { echo "FAIL the link to the tests workspace itself is copied"; exit 1; }
[ ! -L "$workspace/tests/node_modules/@x/helpers" ] || { echo "FAIL a local package is copied as its link"; exit 1; }
eq "$(jq -r .version "$workspace/tests/node_modules/@x/helpers/package.json")" "2.0.0" "a linked local package copied with its contents"
eq "$(jq -r .version "$workspace/tests/node_modules/@x/helpers/node_modules/x/package.json")" "1.0.0" "a linked local package keeps its own node_modules"
[ ! -e "$workspace/tests/node_modules/dangling" ] && [ ! -L "$workspace/tests/node_modules/dangling" ] \
  || { echo "FAIL a dangling link is copied"; exit 1; }

nopw=$(repo no-playwright package.json tests/package.json tests/package-lock.json "$e2e_cfg")
pkg "$nopw/node_modules/@playwright/test" 1.56.1
ctx_fails "$nopw" lockfile "::error::no @playwright/test in tests/node_modules"
pre=$(repo prerelease package.json tests/package.json tests/package-lock.json "$e2e_cfg")
pkg "$pre/tests/node_modules/@playwright/test" 1.57.0-alpha-2025-10-01
ctx_fails "$pre" lockfile "has no mcr.microsoft.com/playwright image"
echo "e2e-image Dockerfile: ok"

# The Playwright base as an OCI layout: a fake buildx writes one, the block hands it to the build.
oci_prog=$(block playwright-oci)
oci="$root/oci"; mkdir -p "$oci/bin"
cat > "$oci/bin/docker" <<'D'
#!/usr/bin/env bash
echo "$*" >> "${FAKE_CALLS:?}"
[ -z "${FAKE_FAIL:-}" ] || exit 1
dest=$(sed -n 's/.*dest=\([^,]*\),tar=false.*/\1/p' <<<"$*"); mkdir -p "$dest/blobs/sha256"
echo config > "$dest/blobs/sha256/c1"; echo layer > "$dest/blobs/sha256/l1"
echo '{"config":{"digest":"sha256:c1"},"layers":[{"digest":"sha256:l1"}]}' > "$dest/blobs/sha256/m1"
echo '{"manifests":[{"digest":"sha256:m1"}]}' > "$dest/index.json"
D
chmod 755 "$oci/bin/docker"
oci_run() { # oci_run [FAKE_FAIL=1]: the block's step output; the calls land in $oci/calls
  : > "$oci/out"; : > "$oci/calls"
  env KEY=pw- MATCHED= "$@" PATH="$oci/bin:$PATH" RUNNER_TEMP="$oci/tmp" BASE=nora/pw:v1@sha256:abc GITHUB_OUTPUT="$oci/out" \
    FAKE_CALLS="$oci/calls" bash -c "set -eo pipefail; $oci_prog" > "$oci/log" 2>&1 \
    || { cat "$oci/log"; echo "FAIL playwright-oci exited non-zero"; exit 1; }
}
want_ctx="ctx=nora/pw:v1@sha256:abc=oci-layout://$oci/tmp/playwright-oci@sha256:m1"
want_key="pw-$(($(date +%s) / 432000))" # the 5-day counter: an entry under an older one is saved again
oci_run; eq "$(cat "$oci/out")" "$(printf 'key=%s\n%s' "$want_key" "$want_ctx")" "playwright-oci: a miss builds the layout and saves it"
has "$(cat "$oci/calls")" "type=oci,dest=$oci/tmp/playwright-oci,tar=false" "playwright-oci: the layout is a directory"
oci_run MATCHED="$want_key"; eq "$(cat "$oci/out")" "$want_ctx" "playwright-oci: a restored layout is used as is"
eq "$(cat "$oci/calls")" "" "playwright-oci: a restored layout pulls nothing"
oci_run MATCHED=pw-1; eq "$(cat "$oci/out")" "$(printf 'key=%s\n%s' "$want_key" "$want_ctx")" "playwright-oci: a layout under an older counter is saved again"
eq "$(cat "$oci/calls")" "" "playwright-oci: saving again pulls nothing"
rm -f "$oci/tmp/playwright-oci/blobs/sha256/l1"
oci_run MATCHED="$want_key"; eq "$(cat "$oci/out")" "$(printf 'key=%s\n%s' "$want_key" "$want_ctx")" "playwright-oci: a layout without a layer is rebuilt and saved"
rm -rf "$oci/tmp"
oci_run FAKE_FAIL=1; eq "$(cat "$oci/out")" "" "playwright-oci: no layout, no build context"
has "$(cat "$oci/log")" "::warning::playwright base: no OCI layout" "playwright-oci: a failed export is a warning, the build pulls from nora"
has "$(jobtext e2e-image)" '          build-contexts: ${{ steps.base.outputs.ctx }}' "e2e-image builds on the layout"
echo "e2e-image base layout: ok"

# Every nora image cache key ends in the 5-day counter (the bucket drops entries by age), and the line runs.
wfdir="$here/../.github/workflows"
keys=$(grep -h 'key="nora-images-' "$wfdir"/*.yml | sed 's/^ *//')
eq "$(grep -c . <<<"$keys")" "$(grep -cF -- '-$(( $(date +%s) / 432000 ))"' <<<"$keys")" "nora image cache keys carry the counter"
while IFS= read -r line; do
  key=$(ids=sha256:a bash -c "set -eu; $line; echo \"\$key\"") || { echo "FAIL the key line does not run: $line"; exit 1; }
  [[ "$key" =~ ^nora-images-[a-z0-9-]+-[0-9a-f]{16}-[0-9]+$ ]] || { echo "FAIL nora image cache key $key"; exit 1; }
done <<<"$keys"
echo "nora image cache keys: ok"

summary_prog=$(block e2e-summary)
# summary <junit fixture name|-> <outcome> <required> [log]; prints the summary
summary() {
  local junit="$root/missing.xml"
  [ "$1" = - ] || junit="$root/junit/$1.xml"
  : > "$root/summary.md"
  JUNIT="$junit" LOG="${4:-$root/missing.log}" OUTCOME="$2" REQUIRED="$3" STAND=https://e2e-frontend-x-pr-1.testing-env.omicron.maestra.io \
    GITHUB_STEP_SUMMARY="$root/summary.md" bash -c "set -eo pipefail; $summary_prog" || { echo "FAIL summary exited non-zero for $1"; exit 1; }
  cat "$root/summary.md"
}
mkdir -p "$root/junit"
cat > "$root/junit/mixed.xml" <<'XML'
<testsuites id="" name="" tests="5" failures="1" skipped="1" errors="0" time="42.5">
<testsuite name="smoke.test.ts" hostname="chromium">
<testcase name="smoke › list loads" classname="smoke.test.ts" time="10"><system-out>ok</system-out></testcase>
<testcase name="smoke › card opens" classname="smoke.test.ts" time="12"></testcase>
<testcase name="smoke › saves" classname="smoke.test.ts" time="9"><failure message="expect" type="expect.toBe">x</failure></testcase>
<testcase name="smoke › retried" classname="smoke.test.ts" time="7"><flakyFailure message="m" type="FAILURE"><stackTrace>s</stackTrace></flakyFailure></testcase>
<testcase name="smoke › ru only" classname="smoke.test.ts" time="0"><skipped/></testcase>
</testsuite>
</testsuites>
XML
cat > "$root/junit/green.xml" <<'XML'
<testsuites id="" name="" tests="1" failures="0" skipped="0" errors="0" time="20">
<testsuite name="smoke.test.ts" hostname="chromium">
<testcase name="smoke › list loads" classname="smoke.test.ts" time="20"></testcase>
</testsuite>
</testsuites>
XML
printf '  1 flaky\n    [chromium] › smoke.test.ts:3:1 › smoke › list loads\n  1 passed (20s)\n' > "$root/flaky.log"

out=$(summary mixed failure false)
has "$out" "### e2e tests" "heading"
has "$out" "Stand: https://e2e-frontend-x-pr-1.testing-env.omicron.maestra.io" "stand URL"
has "$out" ":x: 1 of 5 failed" "mixed"
has "$out" "| 5 | 3 | 1 | 1 | 1 | 42.5 s |" "mixed: passed, failed, flaky, skipped"
has "$out" "- \`smoke.test.ts › smoke › saves\`" "failed test named"
has "$out" "not blocking: e2e-required is false" "advisory"
out=$(summary green success true "$root/flaky.log")
has "$out" ":white_check_mark: 1 of 1 passed" "green"
has "$out" "| 1 | 1 | 0 | 1 | 0 | 20.0 s |" "green, flaky from the line reporter"
hasnt "$out" "not blocking" "required"
out=$(summary green failure false)
has "$out" ":x: \`e2e:ci\` failed (failure) with no failed test in the report" "red exit, green report"
out=$(summary - failure false)
has "$out" ":x: \`e2e:ci\` failed (failure) and wrote no JUnit report at" "no report, red exit"
has "$out" "Stand: https://" "no report still names the stand"
out=$(summary - skipped false)
has "$out" ":x: the tests did not run: an earlier step failed" "run step skipped"
echo "e2e summary: ok"
