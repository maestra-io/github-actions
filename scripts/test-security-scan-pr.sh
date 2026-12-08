#!/usr/bin/env bash
# Tests for security-scan/pr-scan.sh (the pull_request mode of security-scan.yml) with the real
# scanners on fixture repos: each case is a base commit, a PR commit and the merge commit
# GitHub checks out on pull_request (HEAD^1 = base). Only findings the PR introduces fail.
# Needs GITLEAKS, GITLEAKS_CONFIG, TRIVY, OPENGREP, OPENGREP_RULES (security-scan-selftest.yml
# installs them as security-scan.yml does). The secret is generated per run, never committed
# and never printed: scanner output goes to files, shown only redacted on a failure.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail=0

# A GitHub-token-shaped dummy (gitleaks rule github-pat): random, valid nowhere.
dummy_token() { printf 'ghp_%s' "$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 36)"; }

sqli() { # <function name> <SQL verb>
	printf '\n@app.route("/%s")\ndef %s():\n    name = flask.request.args.get("name")\n    return engine.execute("%s FROM person WHERE name = '"'"'" + name + "'"'"'")\n' "$1" "$1" "$2"
}

# base files: README.md, app/db.py (flask app), requirements.txt (a safe pin).
repo() {
	rm -rf "$work/repo"; mkdir -p "$work/repo/app"; cd "$work/repo"
	git init -q -b main . && git config user.email t@t && git config user.name t
	echo base > README.md
	printf 'import flask\n\napp = flask.Flask(__name__)\nengine = None\n' > app/db.py
	echo 'PyYAML==6.0.1' > requirements.txt
}
base_commit() { git add -A && git commit -qm base && git checkout -qb pr; }
# the PR commit, then the merge commit HEAD as on pull_request
pr_commit() { git add -A && git commit -qm pr && git checkout -q main && git merge -q --no-ff -m merge pr; }

run() { # <case> <tool> <want exit>
	local got=0
	OUT="$work/out" bash "$root/security-scan/pr-scan.sh" "$2" > "$work/log" 2>&1 || got=$?
	if grep -qE 'ghp_[A-Za-z0-9]{36}' "$work/log"; then echo "FAIL $1: $2 printed the secret"; fail=1
	elif [ "$got" = "$3" ]; then echo "ok   $1: $2 exit $got"
	else echo "FAIL $1: $2 exit $got, want $3"; sed 's/ghp_[A-Za-z0-9]*/ghp_REDACTED/g' "$work/log" | tail -40; fail=1; fi
}
mkdir -p "$work/out"

# 1. a new secret in the PR fails gitleaks and trivy
repo; base_commit
printf 'TOKEN = "%s"\n' "$(dummy_token)" > app/settings.py
pr_commit
run "new secret" gitleaks 1
run "new secret" trivy 1

# 1b. two secrets on one line: gitleaks redacts only a finding's own secret in its line, so
# --verbose printed the other one; the findings are named from the JSON report, nothing printed
t1=$(dummy_token) t2=$(dummy_token)
repo; base_commit
printf 'TOKENS = ["%s", "%s"]\n' "$t1" "$t2" > app/settings.py
pr_commit
run "two secrets on one line" gitleaks 1
if grep -qF -e "${t1: -12}" -e "${t2:4:12}" "$work/log"; then echo "FAIL two secrets on one line: part of a secret printed"; fail=1
else echo "ok   two secrets on one line: no part of either printed"; fi
if grep -q '^::error::gitleaks github-pat in commit .*app/settings.py:1\.' "$work/log"; then echo "ok   two secrets on one line: named by rule and place"; else echo "FAIL two secrets on one line: no annotation"; fail=1; fi

# 1c. gitleaks that cannot scan (config missing) is broken (2), never read as findings (1)
GITLEAKS_CONFIG="$work/missing.toml" run "gitleaks cannot start (config missing)" gitleaks 2

# 2. a secret already on the base, untouched by the PR: passes
repo; printf 'TOKEN = "%s"\n' "$(dummy_token)" > app/settings.py; base_commit
echo change >> README.md
pr_commit
run "old secret untouched" gitleaks 0
run "old secret untouched" trivy 0

# 2b. the old secret replaced by another token of the same length on the same line: new (trivy
# redacts both to the same Match; the key hashes the real line)
repo; printf 'TOKEN = "%s"\n' "$(dummy_token)" > app/settings.py; base_commit
printf 'TOKEN = "%s"\n' "$(dummy_token)" > app/settings.py
pr_commit
run "secret replaced in place" trivy 1

# 2c. a secret that only a conflict resolution in the PR's merge of main adds: fails gitleaks;
# a clean merge of main into the PR adds nothing
repo; echo one > app/notes.txt; base_commit
echo pr > app/notes.txt; git commit -qam pr1
git checkout -q main; echo main > app/notes.txt; echo m > app/main.txt; git add -A; git commit -qm main2
git checkout -q pr; git merge -q main > /dev/null 2>&1 || true  # conflicts by design
printf 'TOKEN = "%s"\n' "$(dummy_token)" > app/notes.txt; git add -A; git commit -qm "merge main, resolved"
git checkout -q main; git merge -q --no-ff -m merge pr
run "secret only in a conflict resolution" gitleaks 1
repo; base_commit
echo pr > app/pr.txt; git add -A; git commit -qm pr1
git checkout -q main; printf 'TOKEN = "%s"\n' "$(dummy_token)" > app/old.py; git add -A; git commit -qm "main: an old secret"
git checkout -q pr; git merge -q --no-edit main; git checkout -q main; git merge -q --no-ff -m merge pr
run "clean merge of main (main has a secret)" gitleaks 0

# 3. a new SQL injection fails opengrep
repo; base_commit
sqli new_one DELETE >> app/db.py
pr_commit
run "new sqli" opengrep 1
n=$(jq '.results | length' "$work/out/opengrep.json" 2>/dev/null || echo 0)
if [ "$n" -gt 0 ]; then echo "ok   new sqli: $n result(s) in the report"; else echo "FAIL new sqli: no result in the opengrep report"; fail=1; fi
# 3b. the SOC report (report.py, as the full mode's Report step) of a finding whose rule message
# holds matched code (python subprocess-shell-true interpolates '$FUNC'): no matched code in a
# message, checked against the raw report; not vacuous, the raw message holds it
repo; base_commit
printf 'import subprocess\n\n\ndef run_it(cmd):\n    return subprocess.run(cmd, shell=True)\n' > app/sh.py
pr_commit
run "new shell=True call" opengrep 1
mkdir -p "$work/rep"
if python3 "$root/security-scan/report.py" opengrep "$work/out/opengrep.json" "$work/rep/opengrep.json" \
	&& python3 "$root/security-scan/report.py" check "$work/rep" "$work/out/opengrep.json" > "$work/check" 2>&1
then echo "ok   new shell=True call: report check passes"; else echo "FAIL new shell=True call: report check"; cat "$work/check"; fail=1; fi
# the raw message holds the matched function, the report holds the rule's template ('$FUNC'):
# OPENGREP_RULES is set, so report.py reads the template from the rule files
held=$(python3 - "$work/out/opengrep.json" "$work/rep/opengrep.json" <<'EOF'
import json, sys
raw, rep = (json.load(open(p))["results"] for p in sys.argv[1:3])
# the raw message is the template with '$FUNC' filled in from the code
print("raw" if any("$FUNC" not in r["extra"]["message"] and r["extra"]["message"] != x["extra"]["message"] for r, x in zip(raw, rep)) else "no-raw",
      "leak" if any(r["extra"]["message"] == x["extra"]["message"] and x["extra"]["message"] for r, x in zip(raw, rep) if r["extra"].get("metavars")) else "clean",
      "template" if any("$FUNC" in r["extra"]["message"] for r in rep) else "no-template")
EOF
) || held="error"
# without PyYAML report.py cannot read the rule files: no message for this result, still no code
want="raw clean template"; python3 -c 'import yaml' 2>/dev/null || want="raw clean no-template"
if [ "$held" = "$want" ]; then echo "ok   new shell=True call: matched code in the raw message, none in the report ($held)"
else echo "FAIL new shell=True call: $held (want: $want)"; fail=1; fi

# 4. an old SQL injection moved down its file by unrelated lines: passes
repo; sqli old_one SELECT >> app/db.py; base_commit
{ head -4 app/db.py; printf '\n\ndef health():\n    return "ok"\n'; tail -n +5 app/db.py; } > app/db.py.new && mv app/db.py.new app/db.py
pr_commit
run "moved old sqli" opengrep 0
# not vacuous: the head has the finding, the baseline is what drops it
if grep -qE 'Current version has [1-9]' "$work/log" "$work/out/opengrep.stdout"; then echo "ok   moved old sqli: found at head, dropped by the baseline"; else echo "FAIL moved old sqli: no finding at head, the case proves nothing"; fail=1; fi

# 5. a dependency bump into a vulnerable version (PyYAML 5.3: CVE-2020-14343) fails trivy
repo; base_commit
echo 'PyYAML==5.3' > requirements.txt
pr_commit
run "bump into a vulnerable version" trivy 1

# 6. an unrelated PR on a base with an old secret, sqli and CVE: every tool passes
repo; printf 'TOKEN = "%s"\n' "$(dummy_token)" > app/settings.py; sqli old_one SELECT >> app/db.py
echo 'PyYAML==5.3' > requirements.txt; base_commit
echo change >> README.md
pr_commit
run "unrelated PR" gitleaks 0
run "unrelated PR" opengrep 0
run "unrelated PR" trivy 0

# 7. a PR that only deletes a file (with an old sqli in it): opengrep has nothing to scan
repo; sqli old_one SELECT >> app/db.py; base_commit
git rm -q app/db.py
pr_commit
run "deletion-only PR" opengrep 0
if grep -q "nothing to scan" "$work/log"; then echo "ok   deletion-only PR: opengrep skipped"; else echo "FAIL deletion-only PR: opengrep not skipped"; fail=1; fi

# 8. not a merge checkout: broken, never green
repo; git add -A && git commit -qm only
run "no parent commit" gitleaks 2

# 9. a Dockerfile opengrep cannot fully parse (a bare `,rw` mount option; 1.33.1 skips the lines
# after it, so the base has no match for the baseline to drop): an old CMD without USER under an
# edited RUN passes (py-reports#37 failed on it, run 44814697416); the same CMD repeated in a new
# stage fails (the base copy has that text once)
dockerfile() { # <the RUN line above the last CMD> [extra lines]
	printf '%s\n' 'FROM python:3.12-slim AS base' 'WORKDIR /opt' \
		"RUN --mount=type=bind,from=busybox,source=/bin,target=/b \\" \
		"    --mount=type=bind,from=busybox,source=/x,target=/x,rw \\" '    echo hi' '' \
		'WORKDIR /opt/src' '' "$1" '' 'CMD ["python3", "-m", "pytest"]' "${@:2}" > Dockerfile
}
repo; dockerfile 'RUN pipconflictchecker'; base_commit
dockerfile 'RUN python3 -m pip check'
pr_commit
run "old CMD in an unparsed Dockerfile" opengrep 0
if grep -q 'not fully parsed at the base' "$work/log"; then echo "ok   old CMD in an unparsed Dockerfile: found at head, the base copy's text drops it"; else echo "FAIL old CMD in an unparsed Dockerfile: the base was not compared, the case proves nothing"; fail=1; fi
repo; dockerfile 'RUN pipconflictchecker'; base_commit
dockerfile 'RUN python3 -m pip check' '' 'FROM base AS worker' 'CMD ["python3", "-m", "pytest"]'
pr_commit
run "old CMD repeated in a new stage of an unparsed Dockerfile" opengrep 1

# 10. a rule whose id other rules share (ssrf: 4 files in csharp/lang/security/ssrf) runs under
# its own id (rules-bundle.py): its new finding fails; its old finding, moved by an unrelated
# edit, passes (base and head are scanned with the same rules)
ssrf() { # <method name>
	printf '    public class %s\n    {\n        public void Get(string host)\n        {\n            HttpClient client = new HttpClient();\n            HttpResponseMessage response = client.GetAsync(host).Result;\n        }\n    }\n' "$1"
}
cs() { printf 'using System.Net.Http;\n\nnamespace App\n{\n%s\n}\n' "$1" > app/Fetch.cs; }
repo; cs ""; base_commit
cs "$(ssrf NewOne)"
pr_commit
run "new ssrf (a shared rule id)" opengrep 1
if jq -e '.results[] | select(.check_id == "csharp.lang.security.ssrf.http-client.ssrf")' "$work/out/opengrep.json" > /dev/null 2>&1
then echo "ok   new ssrf: reported as csharp.lang.security.ssrf.http-client.ssrf"; else echo "FAIL new ssrf: no csharp.lang.security.ssrf.http-client.ssrf result"; fail=1; fi
repo; cs "$(ssrf OldOne)"; base_commit
cs "$(printf '    public class Health\n    {\n    }\n\n%s' "$(ssrf OldOne)")"
pr_commit
run "moved old ssrf (a shared rule id)" opengrep 0
if grep -qE 'Current version has [1-9]' "$work/log" "$work/out/opengrep.stdout"; then echo "ok   moved old ssrf: found at head, dropped by the baseline"; else echo "FAIL moved old ssrf: no finding at head, the case proves nothing"; fail=1; fi

# 11. the full mode's report job downloads the scan jobs' parts and uploads them again with the
# manifest: merging right after uploading the manifest in the same job missed it (the artifact list
# lags; react-native-sdk run 47718283818, "Found 3 artifact(s)")
rj=$(sed -n '/^  report:/,$p' "$root/.github/workflows/security-scan.yml")
dl=$(grep -n 'actions/download-artifact@' <<< "$rj" | head -1 | cut -d: -f1 || true)
up=$(grep -n 'name: security-scan-report' <<< "$rj" | head -1 | cut -d: -f1 || true)
if ! grep -q 'upload-artifact/merge@' <<< "$rj" && [ -n "$dl" ] && [ -n "$up" ] && [ "$dl" -lt "$up" ] \
	&& grep -q 'pattern: security-scan-part-\*' <<< "$rj"
then echo "ok   report job: parts downloaded, one upload with the manifest, no same-job merge"
else echo "FAIL report job: still merges in the job that uploads the manifest"; fail=1; fi

[ "$fail" = 0 ] && echo "all security-scan PR mode cases passed"
exit "$fail"
