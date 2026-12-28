#!/usr/bin/env bash
# Tests for the specialist-hygiene-apply profile (agents#68, child 1 of config#1617). They read the
# real profiles/ and generated/ of this repo and pin what the profile must say: it applies only the
# lines the owner approved, reads each change back from GitHub, posts a `Pass N applied` table,
# ends on `Ready to settle:` and never closes the pass issue. Run by check.sh. Needs only bash and python3.
set -euo pipefail

builtin cd "$(dirname "${BASH_SOURCE[0]}")/.."

failed=0
cases=0
id=specialist-hygiene-apply
profile="profiles/$id.md"

fail() {
  echo "test-hygiene-apply: FAIL: $1" >&2
  failed=$((failed + 1))
}

# field <key>: the value of a top-level front matter key of the profile.
field() {
  python3 -I - "$profile" "$1" <<'PY'
import re, sys
lines = open(sys.argv[1], encoding="utf-8").read().split("\n")
end = lines.index("---", 1)
for line in lines[1:end]:
    m = re.match(r"^([A-Za-z0-9_-]+):\s*(.*)$", line)
    if m and m.group(1) == sys.argv[2]:
        print(m.group(2).strip().strip('"'))
        break
PY
}

expect_field() {
  cases=$((cases + 1))
  local got
  got=$(field "$1")
  [ "$got" = "$2" ] || fail "$id: $1 is '$got', expected '$2'"
}

expect_body() {
  cases=$((cases + 1))
  grep -qF -- "$1" "$profile" || fail "$id: body does not say '$1'"
}

expect_in() {
  cases=$((cases + 1))
  grep -qF -- "$2" "$1" || fail "$1 does not say '$2'"
}

expect_file() {
  cases=$((cases + 1))
  [ -s "$1" ] || fail "missing or empty $1"
}

# --- the profile and its generated charter and brief exist --------------------------------
expect_file "$profile"
expect_file "generated/agents/$id.md"
expect_file "generated/briefs/$id.md"
expect_field id "$id"

# --- rank, section, lane, model -----------------------------------------------------------
expect_field rank specialist
expect_field section S1
expect_field lane write
expect_field model sonnet
expect_field reports_to staff-xo
expect_field escalates_to staff-xo

# --- the rules the owner set for the apply step -------------------------------------------
expect_body 'Apply only the approved lines'
expect_body 'read each change back from GitHub'
expect_body 'Pass N applied'
expect_body 'Ready to settle:'
expect_body 'Never close the pass'
expect_body 'Never close the issue'
expect_body 'Refs #'
expect_body 'Leave an unanswered line alone'

# --- the generated charter and brief carry the same rules ---------------------------------
for file in "generated/agents/$id.md" "generated/briefs/$id.md"; do
  expect_in "$file" 'Apply only the approved lines'
  expect_in "$file" 'Pass N applied'
  expect_in "$file" 'Never close the pass'
  expect_in "$file" 'Ready to settle:'
done

if [ "$failed" -ne 0 ]; then
  echo "test-hygiene-apply: $failed of $cases checks failed" >&2
  exit 1
fi
echo "test-hygiene-apply: $cases checks ok" >&2
