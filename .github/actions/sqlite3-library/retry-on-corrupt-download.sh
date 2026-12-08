#!/usr/bin/env bash
# Runs a command and runs it again, up to SQLITE3_DOWNLOAD_ATTEMPTS times in
# all (3 by default), only when it failed because package:sqlite3's build
# hook rejected the library it downloaded:
#
#   Bad state: Hash of downloaded file libsqlite3.x64.linux.so is <hash>,
#   expected <hash>.
#
# The hook does not check the HTTP status, so an error page or a cut-off
# download reaches its hash check and fails there. The check itself is left
# alone: a retry downloads the file again and the hook checks it again. Any
# other failure exits at once with the command's own status.
#
# Usage: retry-on-corrupt-download.sh <command> [<argument>...]
set -uo pipefail

if [ "$#" -eq 0 ]; then
  echo "usage: $0 <command> [<argument>...]" >&2
  exit 64
fi

attempts=${SQLITE3_DOWNLOAD_ATTEMPTS:-3}
delay=${SQLITE3_DOWNLOAD_RETRY_DELAY:-10}
pattern='Hash of downloaded file [^ ]*sqlite3[^ ]* is [0-9a-f]+, expected [0-9a-f]+'
log="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/sqlite3-download-attempt.log"

attempt=1
while :; do
  "$@" 2>&1 | tee "$log"
  status=${PIPESTATUS[0]}
  if [ "$status" -eq 0 ]; then
    exit 0
  fi
  if ! grep -Eq "$pattern" "$log"; then
    exit "$status"
  fi
  if [ "$attempt" -ge "$attempts" ]; then
    echo "::error::The sqlite3 library download failed its hash check $attempt times in a row."
    exit "$status"
  fi
  wait=$((delay * attempt))
  echo "::warning::The sqlite3 library download failed its hash check (attempt $attempt of $attempts); retrying in ${wait}s."
  sleep "$wait"
  attempt=$((attempt + 1))
done
