#!/bin/bash
# Prints the source digest of a commit: "sha256:" and a SHA-256 over every file
# entry ("<mode> <type> <id>\t<path>\n") of the commit's tree in git order,
# leaving out the local check record. Adding .ci/local-check.json to a commit
# does not change the digest it records.
#
# The same digest is computed in .github/workflows/workflow-verify-local-check.yml;
# change both together. Runs with macOS /bin/bash 3.2 and on Linux.
set -euo pipefail

record=".ci/local-check.json"
rev="${1:-HEAD}"

sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | cut -d' ' -f1
  else
    shasum -a 256 | cut -d' ' -f1
  fi
}

git rev-parse --verify --quiet "${rev}^{commit}" >/dev/null || {
  echo "source-digest: not a commit: $rev" >&2
  exit 2
}

digest=$(git ls-tree -r -z --full-tree "$rev" | while IFS= read -r -d '' entry; do
  path="${entry#*$'\t'}"
  [ "$path" = "$record" ] && continue
  printf '%s\n' "$entry"
done | sha256)

echo "sha256:$digest"
