#!/bin/bash
# Runs the repository's checks on this machine and, when they pass, writes
# .ci/local-check.json: the source digest of HEAD, the command, the result and
# the platform. Commit the record with the change; CI then verifies it with
# workflow-verify-local-check.yml instead of running the checks itself.
#
# Usage: local-check.sh [command ...]   (default: make check)
# HEAD must hold the whole change: the working tree must be clean apart from
# the record, so the digest names exactly what was checked.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
cd "$(git rev-parse --show-toplevel)"
record=".ci/local-check.json"
# The log stays out of the working tree: in the git directory of this checkout.
log="${LOCAL_CHECK_LOG:-$(git rev-parse --absolute-git-dir)/local-check.log}"
if [ "$#" -eq 0 ]; then set -- make check; fi

dirty=$(git status --porcelain --untracked-files=normal | grep -v " ${record}\$" || true)
if [ -n "$dirty" ]; then
  echo "local-check: commit or stash these first; the record must describe a commit:" >&2
  printf '%s\n' "$dirty" >&2
  exit 2
fi

digest=$("$here/source-digest.sh" HEAD)
head=$(git rev-parse HEAD)
started=$(date -u +%s)

echo "local-check: '$*' for $(git rev-parse --short HEAD) ($digest)"
if ! "$@" >"$log" 2>&1; then
  tail -n 30 "$log" >&2
  echo "local-check: '$*' failed; no record written. Full log: $log" >&2
  exit 1
fi
finished=$(date -u +%s)

if command -v sw_vers >/dev/null 2>&1; then
  os="macOS $(sw_vers -productVersion)"
else
  os="$(uname -sr)"
fi
if command -v sha256sum >/dev/null 2>&1; then
  log_sha=$(sha256sum "$log" | cut -d' ' -f1)
else
  log_sha=$(shasum -a 256 "$log" | cut -d' ' -f1)
fi

mkdir -p "$(dirname "$record")"
RECORD="$record" DIGEST="$digest" HEAD_SHA="$head" COMMAND="$*" OS="$os" ARCH="$(uname -m)" \
CHECKED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)" DURATION="$((finished - started))" LOG_SHA="$log_sha" \
python3 - <<'PY'
import json, os
record = {
    "schema": 1,
    "result": "pass",
    "command": os.environ["COMMAND"],
    "source_digest": os.environ["DIGEST"],
    "tested_commit": os.environ["HEAD_SHA"],
    "checked_at": os.environ["CHECKED_AT"],
    "duration_seconds": int(os.environ["DURATION"]),
    "os": os.environ["OS"],
    "arch": os.environ["ARCH"],
    "log_sha256": os.environ["LOG_SHA"],
}
with open(os.environ["RECORD"], "w", encoding="utf-8") as f:
    json.dump(record, f, indent=2)
    f.write("\n")
PY

echo "local-check: passed in $((finished - started)) s; wrote $record"
echo "Commit it with the change, for example:"
echo "  git add $record && git commit -m \"Local check $(git rev-parse --short HEAD)\""
