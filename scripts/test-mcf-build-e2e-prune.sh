#!/usr/bin/env bash
#
# Self-check for the e2e-prune block of mcf-build.yml: the e2e image keeps what the tests
# workspace needs without DEPS_PRUNE tooling, adds the app's dependencies only when the tests
# do not list without them, and keeps the full tree when they still do not.
# Runs the inline block of the reusable workflow itself on synthetic lockfiles (real node/npm).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
wf="$here/../.github/workflows/mcf-build.yml"

prog=$(sed -n '/# >>> e2e-prune/,/# <<< e2e-prune/p' "$wf" | sed 's/^          //')
[ -n "$prog" ] || { echo "e2e-prune block not found in $wf"; exit 1; }

work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
# root -> app-lib (app code), lefthook + eslint (tooling).
# tests -> playwright, shared-configs -> lefthook + npm (pruned) + vite (optional peer) + kept-dep.
lock='{
  "lockfileVersion": 3,
  "packages": {
    "": { "dependencies": { "app-lib": "1" }, "devDependencies": { "lefthook": "1", "eslint": "1" } },
    "tests": { "devDependencies": { "playwright": "1", "shared-configs": "1" } },
    "node_modules/tests": { "resolved": "tests", "link": true },
    "node_modules/app-lib": {},
    "node_modules/lefthook": { "optionalDependencies": { "lefthook-linux-x64": "1" } },
    "node_modules/lefthook-linux-x64": {},
    "node_modules/eslint": { "dependencies": { "minimatch": "3" } },
    "node_modules/minimatch": {},
    "node_modules/playwright": {},
    "node_modules/shared-configs": { "dependencies": { "lefthook": "1", "npm": "11", "kept-dep": "1" }, "peerDependencies": { "vite": "8" }, "peerDependenciesMeta": { "vite": { "optional": true } } },
    "node_modules/npm": {},
    "node_modules/kept-dep": {},
    "node_modules/vite": {}
  }
}'
# setup <dir> <require list for e2e:ci>
setup() {
  rm -rf "$1"; mkdir -p "$1/tests" "$1/.rt"
  printf '%s\n' "$lock" > "$1/package-lock.json"
  jq -r '.packages | keys[] | select(contains("node_modules/")) | select(. != "node_modules/tests")' "$1/package-lock.json" \
    | while read -r d; do mkdir -p "$1/$d"; echo 'module.exports = {};' > "$1/$d/index.js"; done
  ln -s ../tests "$1/node_modules/tests"
  mkdir -p "$1/node_modules/.bin"; ln -s ../lefthook/index.js "$1/node_modules/.bin/lefthook"; ln -s ../playwright/index.js "$1/node_modules/.bin/playwright"
  printf '{"name":"t","version":"1.0.0","scripts":{"e2e:ci":"node list.js"}}\n' > "$1/tests/package.json"
  printf 'for (const m of %s) require(m);\nif (!process.argv.includes("--list")) process.exit(3);\nconsole.log("Total: 1 test");\n' "$2" > "$1/tests/list.js"
}
run() { (cd "$1" && DEPS_PRUNE='lefthook lefthook-* eslint eslint-* npm' LAYOUT="$2" RUNNER_TEMP="$1/.rt" bash -c "set -eo pipefail; $prog") 2>&1; }
left() { (cd "$1" && { find node_modules tests/node_modules -name index.js 2>/dev/null || true; } | sed 's#/index.js$##' | sort | tr '\n' ' '); }

# Tests-only closure: tooling, the app and the optional peer go; the dangling .bin link goes.
r="$work/ws"; setup "$r" '["playwright", "shared-configs", "kept-dep"]'
out=$(run "$r" workspace)
want='node_modules/kept-dep node_modules/playwright node_modules/shared-configs '
[ "$(left "$r")" = "$want" ] || { printf 'FAIL tests closure\n  got:  %s\n  want: %s\n%s\n' "$(left "$r")" "$want" "$out"; exit 1; }
grep -qx 'pruned 8 of 11 packages for tests' <<<"$out" || { echo "FAIL summary: $out"; exit 1; }
[ ! -L "$r/node_modules/.bin/lefthook" ] && [ -L "$r/node_modules/.bin/playwright" ] || { echo "FAIL .bin links"; exit 1; }
[ ! -e "$r/.rt/e2e-full" ] || { echo "FAIL the hard-link copy is left behind"; exit 1; }
echo "mcf-build e2e-prune tests closure: ok"

# A test imports what only the app declares: the second pass keeps the app's dependencies.
r="$work/app"; setup "$r" '["playwright", "app-lib"]'
out=$(run "$r" workspace)
want='node_modules/app-lib node_modules/kept-dep node_modules/playwright node_modules/shared-configs '
[ "$(left "$r")" = "$want" ] || { printf 'FAIL app dependencies\n  got:  %s\n  want: %s\n%s\n' "$(left "$r")" "$want" "$out"; exit 1; }
grep -qx 'pruned 7 of 11 packages for tests and the app dependencies' <<<"$out" || { echo "FAIL summary: $out"; exit 1; }
echo "mcf-build e2e-prune app dependencies: ok"

# A test needs tooling: the full tree stays, with a warning, and the step does not fail.
r="$work/full"; setup "$r" '["playwright", "eslint"]'
before=$(left "$r")
out=$(run "$r" workspace)
[ "$(left "$r")" = "$before" ] || { printf 'FAIL full tree not restored\n  got:  %s\n  want: %s\n' "$(left "$r")" "$before"; exit 1; }
grep -qF '::warning::the tests do not list without DEPS_PRUNE' <<<"$out" || { echo "FAIL no warning: $out"; exit 1; }
[ -L "$r/node_modules/.bin/lefthook" ] || { echo "FAIL .bin not restored"; exit 1; }
echo "mcf-build e2e-prune full fallback: ok"

# A suite that does not list even with every package (data from globalSetup): the pruned tree
# is kept when it fails with the same first error, and not when it fails on a module it lost.
r="$work/base"; setup "$r" '["playwright"]'
printf 'require("playwright");\nthrow new Error("Cannot read .tmp/manifests.json");\n' > "$r/tests/list.js"
out=$(run "$r" workspace)
want='node_modules/kept-dep node_modules/playwright node_modules/shared-configs '
[ "$(left "$r")" = "$want" ] || { printf 'FAIL same first error\n  got:  %s\n  want: %s\n%s\n' "$(left "$r")" "$want" "$out"; exit 1; }
grep -q 'same first error: .*Cannot read .tmp/manifests.json' <<<"$out" || { echo "FAIL no same-error line: $out"; exit 1; }
r="$work/base2"; setup "$r" '["playwright"]'
printf 'require("playwright"); require("eslint");\nthrow new Error("Cannot read .tmp/manifests.json");\n' > "$r/tests/list.js"
before=$(left "$r")
out=$(run "$r" workspace)
[ "$(left "$r")" = "$before" ] || { printf 'FAIL lost module accepted\n  got:  %s\n' "$(left "$r")"; exit 1; }
grep -qF '::warning::the tests do not list without DEPS_PRUNE' <<<"$out" || { echo "FAIL no warning: $out"; exit 1; }
echo "mcf-build e2e-prune suite that never lists: ok"

# tests/ with its own lockfile: tests/node_modules is pruned from tests/package-lock.json.
r="$work/lf"; rm -rf "$r"; mkdir -p "$r/tests" "$r/.rt"
jq '{lockfileVersion, packages: (.packages | {"": .tests} + with_entries(select(.key | startswith("node_modules/") and . != "node_modules/tests" and . != "node_modules/app-lib" and . != "node_modules/eslint" and . != "node_modules/minimatch")))}' \
  <<<"$lock" > "$r/tests/package-lock.json"
jq -r '.packages | keys[] | select(contains("node_modules/"))' "$r/tests/package-lock.json" \
  | while read -r d; do mkdir -p "$r/tests/$d"; echo 'module.exports = {};' > "$r/tests/$d/index.js"; done
printf '{"name":"t","version":"1.0.0","scripts":{"e2e:ci":"node list.js"}}\n' > "$r/tests/package.json"
printf 'require("playwright");\nconsole.log("Total: 1 test");\n' > "$r/tests/list.js"
out=$(run "$r" lockfile)
want='tests/node_modules/kept-dep tests/node_modules/playwright tests/node_modules/shared-configs '
[ "$(left "$r")" = "$want" ] || { printf 'FAIL lockfile layout\n  got:  %s\n  want: %s\n%s\n' "$(left "$r")" "$want" "$out"; exit 1; }
echo "mcf-build e2e-prune lockfile layout: ok"
