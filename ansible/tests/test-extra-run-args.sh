#!/usr/bin/env bash
# Runs the extra-run-args block of the Execute Ansible step of ansible-run.yml (the
# block between its >>>/<<< markers, extracted, not copied) and checks it builds the
# same argv the old `COMMON+=(${{ inputs.extra_run_args }})` paste did, for every
# value a consumer passes today, and that it never runs or expands the text.
# Offline: talks to nothing.
set -uo pipefail

WF=".github/workflows/ansible-run.yml"
fail=0
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
sed -n '/# >>> extra-run-args/,/# <<< extra-run-args/p' "$WF" | sed 's/^          //' > "$T/block.sh"
[ -s "$T/block.sh" ] || { echo "FAIL block markers not found in $WF"; exit 1; }

new_argv() { # <value> -> one arg per line
  EXTRA_RUN_ARGS_INPUT="$1" bash -c 'set -uo pipefail; COMMON=(); . "$1"; printf "%s\n" "${COMMON[@]}"' _ "$T/block.sh"
}
old_argv() { # <value> pasted into the script text, as the template did
  printf 'set -uo pipefail; COMMON=(); COMMON+=(%s); printf "%%s\\n" "${COMMON[@]}"\n' "$1" > "$T/old.sh"
  bash "$T/old.sh"
}
same() { # <name> <value>
  if [ "$(new_argv "$2")" = "$(old_argv "$2")" ]; then printf '  ok   %s\n' "$1"
  else printf '  FAIL %s: new [%s] old [%s]\n' "$1" "$(new_argv "$2" | tr '\n' ' ')" "$(old_argv "$2" | tr '\n' ' ')"; fail=$((fail + 1)); fi
}

# Every value consumers pass (default branches, 04.12.2026).
same "empty" ""
same "haproxy ansible-pr" "-e ansible_become=false"
same "nat-gw/proxmox ansible-pr" "-e ansible_user=ansible-check -e ansible_become=false"
same "mssql/AD ansible-pr row" "-e ansible_user={{ansible_check_ssh_user}}"
same "breakglass rotate" "-e breakglass_console_rotate=true"
same "nat-gw both peers" "-e nat_serial=0"
same "k8s cnpg drill" "-e os_update_cnpg_drill=true"
same "haproxy health-gate self-test" "-e health_gate_min_requests=0 -e health_gate_max_upstream_error_ratio=-1"
same "mssql/AD accept list" "-e os_update_accept_list=KB5001,KB5002"
same "haproxy otel override" "-e haproxy_otel_release=haproxy-otel-3.4.3-awslc1 -e haproxy_otel_deb=haproxy-otel_3.4.3~rc1+b2_amd64.deb -e haproxy_otel_deb_sha256=0812e8d62d807b3573c26c415415c0733ecfcaf07f1e0d53a0f967ef9a6f1dab"
same "ansible-os-update plan (folded >-)" "-e os_update_mode=plan -e os_update_am_url=http://127.0.0.1:9093 -e os_update_allow_multi=true "
same "multi-line value" $'-e a=1\n-e b=2'

# Text that the paste would have run or expanded reaches ansible as data.
check_literal() { # <name> <value> <want, one arg per line>
  local got; got=$(new_argv "$2")
  if [ "$got" = "$3" ]; then printf '  ok   %s\n' "$1"; else printf '  FAIL %s: got [%s]\n' "$1" "$(tr '\n' ' ' <<< "$got")"; fail=$((fail + 1)); fi
}
check_literal "command substitution is not run" '-e x=$(touch '"$T"'/pwned)' $'-e\nx=$(touch\n'"$T"'/pwned)'
[ -e "$T/pwned" ] && { echo "  FAIL command substitution ran"; fail=$((fail + 1)); }
check_literal "variable is not expanded" '-e t=$HOME' $'-e\nt=$HOME'
check_literal "glob is not expanded" '-e g=/*' $'-e\ng=/*'
check_literal "semicolon is not a command separator" '-e a=1;id' $'-e\na=1;id'

[ "$fail" -eq 0 ] && echo "extra-run-args: all ok" || { echo "extra-run-args: $fail failed"; exit 1; }
