#!/bin/bash
# Tests the local check record without touching the working tree: synthetic
# commits are built in a temporary index and verified with the real scripts.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
record=".ci/local-check.json"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export GIT_INDEX_FILE="$tmp/index"
pass=0

fail() { echo "FAIL: $1" >&2; exit 1; }
ok() { echo "PASS: $1"; pass=$((pass + 1)); }

# A commit from HEAD's tree with the record replaced by the given JSON.
commit_with_record() {
  git read-tree HEAD
  git rm -q --cached --ignore-unmatch "$record"
  if [ -n "$1" ]; then
    blob=$(printf '%s\n' "$1" | git hash-object -w --stdin)
    git update-index --add --cacheinfo "100644,$blob,$record"
  fi
  printf 'synthetic\n' | git commit-tree "$(git write-tree)"
}

digest=$(scripts/source-digest.sh HEAD)
case "$digest" in sha256:????????????????????????????????????????????????????????????????) ;; *) fail "digest format: $digest" ;; esac
ok "the digest is sha256 hex"

good="{\"schema\": 1, \"result\": \"pass\", \"source_digest\": \"$digest\", \"command\": \"make check\"}"
with_record=$(commit_with_record "$good")
test "$(scripts/source-digest.sh "$with_record")" = "$digest" || fail "adding the record changed the digest"
ok "adding the record does not change the digest"

scripts/verify-local-check.sh "$with_record" >/dev/null || fail "a matching record was refused"
ok "a matching record passes"

no_record=$(commit_with_record "")
if scripts/verify-local-check.sh "$no_record" >/dev/null 2>&1; then fail "a commit without a record passed"; fi
ok "a commit without a record fails"

failed="{\"schema\": 1, \"result\": \"fail\", \"source_digest\": \"$digest\"}"
if scripts/verify-local-check.sh "$(commit_with_record "$failed")" >/dev/null 2>&1; then fail "a failed record passed"; fi
ok "a record that says fail is refused"

git read-tree "$with_record"
blob=$(printf 'changed after the check\n' | git hash-object -w --stdin)
git update-index --add --cacheinfo "100644,$blob,README.md"
changed=$(printf 'synthetic\n' | git commit-tree "$(git write-tree)")
if scripts/verify-local-check.sh "$changed" >/dev/null 2>&1; then fail "a changed source passed with an old record"; fi
ok "a source changed after the check is refused"

echo "local-check-test: $pass checks passed"
