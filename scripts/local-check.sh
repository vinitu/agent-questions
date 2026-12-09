#!/bin/bash
# Runs `make check` on this Mac and, when it passes, writes .ci/local-check.json:
# the source digest of HEAD, the result and the tool versions. Commit that file
# with the change; CI checks the record instead of building on a macOS runner.
#
# HEAD must hold the whole change: the working tree must be clean apart from the
# record, so the digest names exactly what was tested.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
record=".ci/local-check.json"
log=".build/local-check.log"

if [ "$(uname -s)" != "Darwin" ]; then
  echo "local-check: run this on a Mac; make check builds a macOS app." >&2
  exit 2
fi

dirty=$(git status --porcelain --untracked-files=normal | grep -v " ${record}\$" || true)
if [ -n "$dirty" ]; then
  echo "local-check: commit or stash these first; the record must describe a commit:" >&2
  printf '%s\n' "$dirty" >&2
  exit 2
fi

digest=$(scripts/source-digest.sh HEAD)
head=$(git rev-parse HEAD)
mkdir -p .build .ci
started=$(date -u +%s)

echo "local-check: make check for $(git rev-parse --short HEAD) ($digest)"
if ! make check >"$log" 2>&1; then
  tail -n 30 "$log" >&2
  echo "local-check: make check failed; no record written. Full log: $log" >&2
  exit 1
fi

finished=$(date -u +%s)
swift_version=$(swift --version 2>/dev/null | head -n 1 | sed 's/ *(.*//; s/^.*Swift version //')
log_sha=$(shasum -a 256 "$log" | cut -d' ' -f1)

python3 - "$record" <<PY
import json, sys
record = {
    "schema": 1,
    "result": "pass",
    "command": "make check",
    "source_digest": "$digest",
    "tested_commit": "$head",
    "checked_at": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
    "duration_seconds": $((finished - started)),
    "macos": "$(sw_vers -productVersion)",
    "arch": "$(uname -m)",
    "swift": "$swift_version",
    "log_sha256": "$log_sha",
}
with open(sys.argv[1], "w", encoding="utf-8") as f:
    json.dump(record, f, indent=2)
    f.write("\n")
PY

echo "local-check: passed in $((finished - started)) s; wrote $record"
echo "Commit it with the change, for example:"
echo "  git add $record && git commit -m \"Local check $(git rev-parse --short HEAD)\""
