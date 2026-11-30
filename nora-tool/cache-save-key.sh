#!/usr/bin/env bash
# The key a cached archive is saved under, as key=<...> in $GITHUB_OUTPUT; nothing = no save.
# The cache bucket deletes an entry 10 days after it was written, used or not, so the key ends
# in a 5-day counter: the restore step matches the newest entry by the prefix KEY, and an entry
# restored under an older counter is saved again from the runner, without a fetch from nora.
# Env: KEY (the stable key, empty = no cache), MATCHED (the restored key, or empty), FETCHED
# (true when the install step fetched the archive: nothing was restored, or the restored archive
# failed its pin), DIR (what the save uploads).
set -euo pipefail
[ -n "${KEY:-}" ] || exit 0
[ -n "$(ls -A "${DIR:?}" 2>/dev/null)" ] || exit 0
key="$KEY-$(($(date +%s) / 432000))"
if [ "${FETCHED:-}" = true ]; then
  # after a rejected restore the entry under this counter may exist, and a key is immutable
  case "${MATCHED:-}" in "$key"*) key="$MATCHED-fixed" ;; esac
elif [[ "${MATCHED:-}" == "$key"* ]]; then
  exit 0
fi
echo "key=$key" >> "$GITHUB_OUTPUT"
