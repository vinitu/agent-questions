#!/bin/bash
# Checks that a commit carries a passing local check record for its own
# sources: .ci/local-check.json exists, says "pass", and its source digest
# equals the digest of the commit's tree. The same check runs in CI as
# workflow-verify-local-check.yml.
#
# Usage: verify-local-check.sh [rev]   (default: HEAD)
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
cd "$(git rev-parse --show-toplevel)"
record=".ci/local-check.json"
rev="${1:-HEAD}"
hint="Run 'make local-check' on the final commit and commit $record."

if ! json=$(git show "${rev}:${record}" 2>/dev/null); then
  echo "verify-local-check: $rev has no $record. $hint" >&2
  exit 1
fi

expected=$("$here/source-digest.sh" "$rev")

RECORD_JSON="$json" EXPECTED="$expected" HINT="$hint" python3 - <<'PY'
import json, os, sys

hint = os.environ["HINT"]
try:
    record = json.loads(os.environ["RECORD_JSON"])
except ValueError as error:
    sys.exit(f"verify-local-check: the record is not JSON ({error}). {hint}")

problems = []
if record.get("schema") != 1:
    problems.append(f"schema is {record.get('schema')!r}, expected 1")
if record.get("result") != "pass":
    problems.append(f"result is {record.get('result')!r}, expected 'pass'")
if record.get("source_digest") != os.environ["EXPECTED"]:
    problems.append("the sources changed after the check: record "
                    f"{record.get('source_digest')}, commit {os.environ['EXPECTED']}")
if problems:
    sys.exit("verify-local-check: " + "; ".join(problems) + f". {hint}")

print("verify-local-check: OK - '{command}' passed on {os} ({arch}) at {checked_at}, "
      "tested at {commit}.".format(commit=str(record.get("tested_commit", "?"))[:7],
      **{k: record.get(k, "?") for k in ("command", "os", "arch", "checked_at")}))
PY
