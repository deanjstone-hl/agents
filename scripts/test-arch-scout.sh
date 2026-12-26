#!/usr/bin/env bash
# Tests for the Architecture scout (agents#20, agents#61). The scout is one read-only agent,
# `scout-architecture`, run once a week against one repo. A run posts one comment on the rolling
# issue and files one ticket per new finding in the target repo. Three pieces carry it:
#
#   profiles/scout-architecture.md      the role: Read, Grep and Glob only, at most 5 findings, six fields each
#   scripts/arch-scout-run.sh           one run: brief, `claude -p` with the hard stops, the duplicate check,
#                                       the scan gate, the comment and the tickets
#   scripts/scout_report.py             the parsing: findings, the duplicate check, the ticket bodies, the comment
#   scripts/owner-steps/20.sh           the one command that arms the weekly timer (a live step)
#
# The decisions pinned here are the owner's of 17 Nov 2026 06:33 AEDT (agents#19): hard stops of
# `--max-turns 60` and a 30 minute timeout, 60k output tokens a target read back from the
# transcript (not a stop), weekly. Of 26 Dec 2026 (agents#61): no run cap, one ticket per finding.
# The runs use fake `claude`, `gh`, `gh-safe-post` and `systemctl` on PATH, a fake HOME and a
# throwaway git target, so no model is called and nothing live is touched. Run by check.sh.
# Needs bash, python3 and git.
set -euo pipefail

builtin cd "$(dirname "${BASH_SOURCE[0]}")/.."
repo=$PWD
run="$repo/scripts/arch-scout-run.sh"
arm="$repo/scripts/owner-steps/20.sh"

scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

cases=0
failed=0
rc=0
out=""

fail() {
  echo "test-arch-scout: FAIL: $1" >&2
  failed=$((failed + 1))
}

expect() {
  cases=$((cases + 1))
  if ! "$@"; then fail "$* (case $cases)"; fi
}

# --- the profile --------------------------------------------------------------------------
profile=profiles/scout-architecture.md
expect test -s "$profile"
expect test -s generated/agents/scout-architecture.md
expect test -s generated/briefs/scout-architecture.md
expect grep -qx 'rank: scout' "$profile"
expect grep -qx 'lane: read-only' "$profile"
expect grep -qx 'section: S2' "$profile"
expect grep -qx 'reports_to: owner' "$profile"
expect grep -qx 'escalates_to: owner' "$profile"
expect grep -qx 'model: sonnet' "$profile"
expect grep -qx 'inputs: \[target_repo, prior_findings\]' "$profile"
expect grep -qx 'outputs: \[findings\]' "$profile"
expect grep -qx '  allow: \[Read, Grep, Glob\]' "$profile"
expect grep -qx '  deny: \[Bash, WebFetch, Edit, Write\]' "$profile"
# the report shape the run script parses: the heading and the six fields of each finding
expect grep -qF -- 'at most five findings' "$profile"
expect grep -qF -- '### F1:' "$profile"
expect grep -qF -- '- **Goal:**' "$profile"
expect grep -qF -- '- **Measured by:**' "$profile"
expect grep -qF -- '- **Must not change:**' "$profile"
expect grep -qF -- 'No findings this week.' "$profile"
expect grep -qF -- '60 turns' "$profile"
expect grep -qF -- 'never close' "$profile"
expect bash -c "! grep -qF -- 'Yes or no:' '$profile'"

# --- fixtures for a run -------------------------------------------------------------------
fake_bin="$scratch/bin"
mkdir -p "$fake_bin"

cat >"$fake_bin/claude" <<'FAKE'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$@" >"$FAKE_LOG/claude.argv"
pwd >"$FAKE_LOG/claude.cwd"
cat >"$FAKE_LOG/claude.stdin"
sid=""
prev=""
for arg in "$@"; do
  [ "$prev" = "--session-id" ] && sid=$arg
  prev=$arg
done
if [ -f "$FAKE_DIR/transcript.jsonl" ]; then
  mkdir -p "$HOME/.claude/projects/-fake-target"
  cp "$FAKE_DIR/transcript.jsonl" "$HOME/.claude/projects/-fake-target/$sid.jsonl"
fi
[ -f "$FAKE_DIR/sleep" ] && sleep "$(cat "$FAKE_DIR/sleep")"
cat "$FAKE_DIR/result.json"
FAKE

# gh: records every call; comments get ids from 9001 up, created issues from 88 up; the
# rolling issue (77) and the arm step (88 in its own case) read from the fixtures.
cat >"$fake_bin/gh" <<'FAKE'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$FAKE_LOG/gh.calls"
bump() {
  local file="$FAKE_LOG/count-$1" count=0
  [ -f "$file" ] && count=$(cat "$file")
  count=$((count + 1))
  echo "$count" >"$file"
  echo "$count"
}
case "$1" in
  api)
    for arg in "$@"; do
      case "$arg" in body=@*) cp "${arg#body=@}" "$FAKE_LOG/edited.md" ;; esac
    done
    echo '{}'
    ;;
  *)
    case "$1 $2" in
      "issue view") cat "$FAKE_DIR/view.json" ;;
      "issue list") cat "$FAKE_DIR/list.json" ;;
      "issue comment")
        n=$(bump comments)
        prev=""
        for arg in "$@"; do
          [ "$prev" = "--body-file" ] && cp "$arg" "$FAKE_LOG/comment-$3.md"
          prev=$arg
        done
        echo "https://github.com/deanjstone/agents/issues/$3#issuecomment-$((9000 + n))"
        ;;
      "issue create")
        for arg in "$@"; do
          case "$arg" in *FAILCREATE*) echo "fake gh: refused" >&2; exit 1 ;; esac
        done
        n=$(bump created)
        number=$((87 + n))
        prev=""
        for arg in "$@"; do
          if [ "$prev" = "--body-file" ]; then
            cp "$arg" "$FAKE_LOG/created-body.md"
            cp "$arg" "$FAKE_LOG/created-$number.md"
          fi
          prev=$arg
        done
        echo "https://github.com/deanjstone/argus/issues/$number"
        ;;
      *) echo "fake gh: unexpected $*" >&2; exit 9 ;;
    esac
    ;;
esac
FAKE

# gh-safe-post: the scan gate. A body with LEAKME in it is refused, as the real scan would
# refuse a finding. Otherwise it runs gh (GH_BIN, so a scan-only call uses `true`).
cat >"$fake_bin/gh-safe-post" <<'FAKE'
#!/usr/bin/env bash
set -euo pipefail
prev=""
for arg in "$@"; do
  if [ "$prev" = "--body-file" ] && grep -q LEAKME "$arg"; then
    echo "gh-safe-post: refused (finding)" >&2
    exit 1
  fi
  prev=$arg
done
exec "${GH_BIN:-gh}" "$@"
FAKE

cat >"$fake_bin/systemctl" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FAKE_LOG/systemctl.calls"
FAKE
chmod +x "$fake_bin/claude" "$fake_bin/gh" "$fake_bin/gh-safe-post" "$fake_bin/systemctl"
export PATH="$fake_bin:$PATH"

# new_case: a fresh HOME, state directory and fake log; a throwaway git repo as the target,
# whose origin is the GitHub repo the tickets go to.
new_case() {
  cases=$((cases + 1))
  case_dir="$scratch/case$cases"
  mkdir -p "$case_dir/home" "$case_dir/state" "$case_dir/log" "$case_dir/fake" "$case_dir/target"
  git -C "$case_dir/target" init -q
  git -C "$case_dir/target" remote add origin https://github.com/deanjstone/argus.git
  export HOME="$case_dir/home"
  export FAKE_LOG="$case_dir/log"
  export FAKE_DIR="$case_dir/fake"
  export SCOUT_STATE_DIR="$case_dir/state"
  export SCOUT_WEEK="2026-W47"
  export SCOUT_WHEN="22 Nov 2026 07:00 AEDT"
  export GH_SAFE_POST="$fake_bin/gh-safe-post"
  unset SCOUT_MAX_TURNS SCOUT_TIMEOUT SCOUT_TOKEN_TARGET SCOUT_MAX_RUNS
  printf '{"body":"Standing mission: scout argus.","comments":[]}\n' >"$FAKE_DIR/view.json"
  echo '[]' >"$FAKE_DIR/list.json"
}

# result_json <subtype> <num_turns> <result text>: what `claude -p --output-format json` prints.
result_json() {
  python3 -I - "$FAKE_DIR/result.json" "$1" "$2" "$3" <<'PY'
import json, sys
path, subtype, turns, text = sys.argv[1:5]
doc = {"type": "result", "subtype": subtype, "is_error": subtype != "success", "num_turns": int(turns), "duration_ms": 1000}
if subtype == "success":
    doc["result"] = text
json.dump(doc, open(path, "w"))
PY
}

# transcript <total output tokens>: three requests; the first is written twice as streaming
# does (one entry per content block, a partial count first), so a naive sum overcounts.
transcript() {
  python3 -I - "$FAKE_DIR/transcript.jsonl" "$1" <<'PY'
import json, sys
path, total = sys.argv[1], int(sys.argv[2])
first, second = total // 4, total // 4
third = total - first - second
def entry(msg_id, tokens):
    return {"type": "assistant", "message": {"id": msg_id, "usage": {"output_tokens": tokens, "input_tokens": 9, "cache_read_input_tokens": 99999}}}
rows = [{"type": "user"}, entry("msg_a", 3), entry("msg_a", first), entry("msg_b", second), entry("msg_c", third)]
open(path, "w").write("".join(json.dumps(row) + "\n" for row in rows))
PY
}

# finding_block <title> <n>: one finding in the profile's report format, all six fields.
finding_block() {
  printf '### F%s: %s\n- **Where:** `src/a.ts:%s`\n- **Evidence:** it does a thing.\n- **Why it matters:** it drifts.\n- **Goal:** one module does one job.\n- **Measured by:** the import graph has no cycle.\n- **Must not change:** the public API.\n\n' "$2" "$1" "$2"
}

# findings <count>: a scout reply with that many findings, titled "Finding number <n>".
findings() {
  local count=$1 n
  for n in $(seq 1 "$count"); do
    finding_block "Finding number $n" "$n"
  done
}

launch() {
  rc=0
  out=$(bash "$run" --issue deanjstone/agents#77 --target "$case_dir/target" "$@" 2>&1) || rc=$?
}

# posted: the run's final comment (edited with ticket links when tickets were filed), else the first post.
posted() {
  if [ -s "$FAKE_LOG/edited.md" ]; then
    cat "$FAKE_LOG/edited.md"
  else
    cat "$FAKE_LOG/comment-77.md"
  fi
}
created_count() { grep -c '^issue create ' "$FAKE_LOG/gh.calls" 2>/dev/null || true; }
has() { grep -qF -- "$1" <<<"$2"; }
lacks() { ! grep -qF -- "$1" <<<"$2"; }

# --- a clean run: stats, findings, the hard stops, one ticket each ---------------------------
new_case
result_json success 23 "$(findings 3)"
transcript 28000
launch
expect test "$rc" -eq 0
expect test -s "$FAKE_LOG/comment-77.md"
body=$(posted || true)
expect has '## Architecture scout, run 1 (week 2026-W47, 22 Nov 2026 07:00 AEDT)' "$body"
expect has '### F1: Finding number 1' "$body"
expect has '### F3: Finding number 3' "$body"
expect lacks '### F4' "$body"
expect has 'Run stats: turns 23 of 60' "$body"
expect has 'output tokens 28,000 (target 60,000)' "$body"
expect has 'within caps' "$body"
expect has '<!-- arch-scout-run: ' "$body"
expect has '"week": "2026-W47"' "$body"
expect has '"output_tokens": 28000' "$body"
expect lacks 'Answer each finding' "$body"
expect lacks 'yes or no' "$body"
expect has '**Ticket:** filed as [argus#88](https://github.com/deanjstone/argus/issues/88)' "$body"
expect has '**Ticket:** filed as [argus#90](https://github.com/deanjstone/argus/issues/90)' "$body"
# the run's comment went to the rolling issue, and the tickets to the target's origin repo
expect grep -qE 'issue comment 77 -R deanjstone/agents --body-file' "$FAKE_LOG/gh.calls"
expect grep -qE 'issue list -R deanjstone/argus --state all' "$FAKE_LOG/gh.calls"
expect test "$(created_count)" -eq 3
expect grep -qF -- 'issue create -R deanjstone/argus --title refactor: Finding number 1' "$FAKE_LOG/gh.calls"
expect grep -qF -- '--label mode:afk --label wave:later --label type:refactor' "$FAKE_LOG/gh.calls"
expect grep -qE 'issue comment 88 -R deanjstone/argus --body-file' "$FAKE_LOG/gh.calls"
expect test "$(cat "$FAKE_LOG/comment-88.md")" = "Filed at wave:later: the Architecture scout found this in run 1 (week 2026-W47). The owner sets its wave."
# the edit to the run's comment is a PATCH of that comment
expect grep -qE 'api --method PATCH repos/deanjstone/agents/issues/comments/9001' "$FAKE_LOG/gh.calls"
# each ticket carries the goal, the measure, what must not change, the marker and a link back to the run's comment
ticket=$(cat "$FAKE_LOG/created-88.md")
expect has '## Goal' "$ticket"
expect has '## How it is measured' "$ticket"
expect has '## What must not change' "$ticket"
expect has 'one module does one job.' "$ticket"
expect has '<!-- arch-scout-finding: finding number 1 -->' "$ticket"
expect has 'https://github.com/deanjstone/agents/issues/77#issuecomment-9001' "$ticket"
expect lacks '@@RUN_LINK@@' "$ticket"
# the hard stops and the envelope, from the profile
argv=$(cat "$FAKE_LOG/claude.argv")
expect grep -qx -- '--max-turns' "$FAKE_LOG/claude.argv"
expect grep -qx -- '60' "$FAKE_LOG/claude.argv"
expect grep -qx -- 'Read,Grep,Glob' "$FAKE_LOG/claude.argv"
expect grep -qx -- 'Bash,WebFetch,Edit,Write' "$FAKE_LOG/claude.argv"
expect grep -qx -- '--strict-mcp-config' "$FAKE_LOG/claude.argv"
expect grep -qx -- 'scout-architecture' "$FAKE_LOG/claude.argv"
expect grep -qx -- 'sonnet' "$FAKE_LOG/claude.argv"
expect lacks '--dangerously-skip-permissions' "$argv"
# it runs in the target repo, and the brief carries the issue text and the target
expect test "$(cat "$FAKE_LOG/claude.cwd")" = "$case_dir/target"
stdin=$(cat "$FAKE_LOG/claude.stdin")
expect has 'Standing mission: scout argus.' "$stdin"
expect has "$case_dir/target" "$stdin"

# --- the dry run prints the command and the caps and calls nothing -------------------------
new_case
launch --dry-run
expect test "$rc" -eq 0
expect has 'timeout 1800' "$out"
expect has '--max-turns 60' "$out"
expect has '--tools Read,Grep,Glob' "$out"
expect test ! -e "$FAKE_LOG/claude.argv"
expect test ! -e "$FAKE_LOG/comment-77.md"

# --- the caps come from the environment, so a run can be tightened ------------------------
new_case
SCOUT_MAX_TURNS=40 SCOUT_TIMEOUT=900 launch --dry-run
expect has 'timeout 900' "$out"
expect has '--max-turns 40' "$out"

# --- over the token target: posted, flagged, and the tickets are still filed ---------------
new_case
result_json success 41 "$(findings 2)"
transcript 71234
launch
expect test "$rc" -eq 0
body=$(posted || true)
expect has 'output tokens 71,234 (target 60,000)' "$body"
expect has 'OVER the token target' "$body"
expect lacks 'within caps' "$body"
expect has '"status": "over-token"' "$body"
expect test "$(created_count)" -eq 2

# --- more than five findings: the first five, the rest counted, five tickets ----------------
new_case
result_json success 30 "$(findings 7)"
transcript 20000
launch
expect test "$rc" -eq 0
body=$(posted || true)
expect has '### F5: Finding number 5' "$body"
expect lacks '### F6' "$body"
expect has '2 findings dropped: over the cap of 5' "$body"
expect test "$(created_count)" -eq 5

# --- a finding missing one of the six fields is dropped; the others are filed -----------------
new_case
partial=$(printf '### F1: Missing the goal\n- **Where:** `a.ts:1`\n- **Evidence:** e.\n- **Why it matters:** w.\n- **Measured by:** m.\n- **Must not change:** k.\n\n%s' "$(finding_block 'Has all six' 2)")
result_json success 12 "$partial"
transcript 9000
launch
expect test "$rc" -eq 0
body=$(posted || true)
expect has '### F1: Has all six' "$body"
expect lacks 'Missing the goal' "$body"
expect has '1 finding dropped: missing one of the six fields' "$body"
expect test "$(created_count)" -eq 1

# --- the model's own stats line never reaches the comment or a ticket ---------------------
new_case
noisy=$(printf '%s\nRun stats: turns 1 of 60 (model wrote this)\n' "$(finding_block 'Only one' 1)")
result_json success 12 "$noisy"
transcript 9000
launch
body=$(posted || true)
expect test "$(grep -c '^Run stats:' <<<"$body")" -eq 1
expect lacks 'model wrote this' "$body"
expect lacks 'model wrote this' "$(cat "$FAKE_LOG/created-88.md")"

# --- a finding the target already tracks, open or closed, is not filed again ---------------
new_case
echo '[{"number":5,"title":"refactor: Finding number 1","body":"","url":"https://github.com/deanjstone/argus/issues/5","state":"CLOSED"}]' >"$FAKE_DIR/list.json"
result_json success 12 "$(findings 2)"
transcript 9000
launch
expect test "$rc" -eq 0
body=$(posted || true)
expect has '**Ticket:** already tracked as [argus#5](https://github.com/deanjstone/argus/issues/5)' "$body"
expect test "$(created_count)" -eq 1
expect grep -qF -- 'issue create -R deanjstone/argus --title refactor: Finding number 2' "$FAKE_LOG/gh.calls"

# --- a finding matched by the marker on an existing ticket is tracked too -----------------
new_case
echo '[{"number":7,"title":"refactor: something else","body":"text\n<!-- arch-scout-finding: finding number 2 -->","url":"https://github.com/deanjstone/argus/issues/7","state":"OPEN"}]' >"$FAKE_DIR/list.json"
result_json success 12 "$(findings 2)"
transcript 9000
launch
body=$(posted || true)
expect has 'already tracked as [argus#7]' "$body"
expect test "$(created_count)" -eq 1

# --- a finding an earlier comment reported is not filed again -----------------------------
marker='<!-- arch-scout-run: {"week": "2026-W46", "run": 1, "status": "ok"} -->'
python3 -I - "$scratch/view-earlier.json" "$marker" <<'PY'
import json, sys
json.dump({"body": "Standing mission.", "comments": [{"author": {"login": "deanjstone"}, "createdAt": "2026-11-16T07:00:00+11:00", "url": "https://github.com/deanjstone/agents/issues/77#issuecomment-5", "body": "## Architecture scout, run 1\n### F1: Old finding\n- **Where:** `a.ts:1`\n" + sys.argv[2]}]}, open(sys.argv[1], "w"))
PY
new_case
cp "$scratch/view-earlier.json" "$FAKE_DIR/view.json"
result_json success 12 "$(finding_block 'Old finding' 1)"
transcript 9000
launch
body=$(posted || true)
expect has '**Ticket:** not filed: an earlier run reported it' "$body"
expect test "$(created_count)" -eq 0

# --- no findings is a valid run, with nothing to file --------------------------------------
new_case
result_json success 9 "No findings this week."
transcript 3000
launch
expect test "$rc" -eq 0
body=$(posted || true)
expect has 'No findings this week.' "$body"
expect has 'within caps' "$body"
expect has '"findings": 0' "$body"
expect test "$(created_count)" -eq 0

# --- a reply with neither findings nor the no-findings line is a failed run -----------------
new_case
result_json success 9 "I looked around and it seems fine."
transcript 3000
launch
expect test "$rc" -eq 3
body=$(posted || true)
expect has '"status": "bad-shape"' "$body"
expect lacks 'seems fine' "$body"
expect test "$(created_count)" -eq 0

# --- hit the turn cap: no findings, the stop is on the record -------------------------------
new_case
result_json error_max_turns 60 ""
transcript 52000
launch
expect test "$rc" -eq 3
body=$(posted || true)
expect has 'Stopped at the turn cap (60 turns)' "$body"
expect has '"status": "max-turns"' "$body"
expect has 'output tokens 52,000' "$body"
expect test "$(created_count)" -eq 0

# --- hit the timeout: the run is killed, the stop is on the record -------------------------
new_case
echo 5 >"$FAKE_DIR/sleep"
result_json success 3 "$(findings 1)"
transcript 1000
SCOUT_TIMEOUT=1 launch
expect test "$rc" -eq 3
body=$(posted || true)
expect has 'Stopped at the time cap (1 s)' "$body"
expect has '"status": "timeout"' "$body"
expect test "$(created_count)" -eq 0

# --- no transcript: the caps are not confirmed, so nothing is filed -----------------------
new_case
result_json success 11 "$(findings 1)"
launch
expect test "$rc" -eq 3
body=$(posted || true)
expect has 'output tokens unavailable (no transcript found)' "$body"
expect has '"status": "no-transcript"' "$body"
expect has "the run's caps are not confirmed" "$body"
expect test "$(created_count)" -eq 0

# --- the public-text scan refuses a finding: nothing filed, the comment says so -------------
new_case
leaky=$(finding_block 'Leaky finding' 1 | sed 's/it drifts./LEAKME here./')
result_json success 12 "$leaky"
transcript 9000
launch
expect test "$rc" -eq 3
body=$(posted || true)
expect has 'Nothing was filed' "$body"
expect lacks 'Leaky finding' "$body"
expect test "$(created_count)" -eq 0
expect test ! -e "$FAKE_LOG/edited.md"

# --- a ticket the target refuses: named in the comment, the others filed, exit 6 ------------
new_case
result_json success 12 "$( { finding_block 'Fine finding' 1; finding_block 'Breaks FAILCREATE' 2; } )"
transcript 9000
launch
expect test "$rc" -eq 6
body=$(posted || true)
expect has '**Ticket:** filed as [argus#88]' "$body"
expect has '**Ticket:** not filed: the target repo refused the ticket' "$body"
expect test "$(created_count)" -eq 2

# --- one run a week, and --force runs again -------------------------------------------------
marker='<!-- arch-scout-run: {"week": "2026-W47", "run": 1, "status": "ok"} -->'
python3 -I - "$scratch/view-week.json" "$marker" <<'PY'
import json, sys
json.dump({"body": "Standing mission.", "comments": [{"author": {"login": "deanjstone"}, "createdAt": "2026-11-22T07:00:00+11:00", "url": "https://github.com/deanjstone/agents/issues/77#issuecomment-5", "body": "## Architecture scout, run 1\n" + sys.argv[2]}]}, open(sys.argv[1], "w"))
PY

new_case
cp "$scratch/view-week.json" "$FAKE_DIR/view.json"
result_json success 5 "$(findings 1)"
transcript 1000
launch
expect test "$rc" -eq 0
expect has 'already ran in 2026-W47' "$out"
expect test ! -e "$FAKE_LOG/claude.argv"
expect test ! -e "$FAKE_LOG/comment-77.md"

new_case
cp "$scratch/view-week.json" "$FAKE_DIR/view.json"
result_json success 5 "$(findings 1)"
transcript 1000
launch --force
expect test "$rc" -eq 0
body=$(posted || true)
expect has 'run 2 (week 2026-W47' "$body"

# --- no run cap: SCOUT_MAX_RUNS no longer stops a new week --------------------------------
new_case
cp "$scratch/view-week.json" "$FAKE_DIR/view.json"
result_json success 5 "$(findings 1)"
transcript 1000
SCOUT_WEEK=2026-W48 SCOUT_MAX_RUNS=1 launch
expect test "$rc" -eq 0
expect has 'run 2 (week 2026-W48' "$(posted || true)"
expect test -e "$FAKE_LOG/claude.argv"

# --- a failed post keeps the comment and exits 4 ---------------------------------------------
new_case
result_json success 5 "$(findings 1)"
transcript 1000
cat >"$scratch/failbin-gh" <<'FAKE'
#!/usr/bin/env bash
case "$1 $2" in
  "issue view") cat "$FAKE_DIR/view.json"; exit 0 ;;
  "issue list") cat "$FAKE_DIR/list.json"; exit 0 ;;
esac
exit 1
FAKE
mkdir -p "$scratch/failbin"
cp "$fake_bin/claude" "$scratch/failbin/claude"
cp "$scratch/failbin-gh" "$scratch/failbin/gh"
chmod +x "$scratch/failbin/gh" "$scratch/failbin/claude"
rc=0
out=$(PATH="$scratch/failbin:$PATH" bash "$run" --issue deanjstone/agents#77 --target "$case_dir/target" 2>&1) || rc=$?
expect test "$rc" -eq 4
expect has 'could not post' "$out"
expect test -s "$SCOUT_STATE_DIR/last-comment.md"

# --- a target with no GitHub origin is refused before the run ---------------------------------
new_case
rm -rf "$case_dir/target/.git"
rc=0
out=$(bash "$run" --issue deanjstone/agents#77 --target "$case_dir/target" 2>&1) || rc=$?
expect test "$rc" -eq 2
expect has 'no GitHub origin' "$out"
expect test ! -e "$FAKE_LOG/claude.argv"

# --- argument errors ----------------------------------------------------------------------------
new_case
rc=0
out=$(bash "$run" --target "$case_dir/target" 2>&1) || rc=$?
expect test "$rc" -eq 2
expect has '--issue' "$out"
rc=0
out=$(bash "$run" --issue deanjstone/agents#77 --target "$case_dir/nowhere" 2>&1) || rc=$?
expect test "$rc" -eq 2
expect has 'not a directory' "$out"

# --- the arming step: units, the issue, the logged commands -----------------------------------
arm_env() {
  AGENTS_CHECKOUT="$repo" SCOUT_TARGET="$case_dir/target" bash "$arm" "$@"
}

new_case
rc=0
out=$(arm_env print 2>&1) || rc=$?
expect test "$rc" -eq 0
expect has 'OnCalendar=Mon *-*-* 07:00:00 Australia/Sydney' "$out"
expect has 'Persistent=true' "$out"
expect has 'Environment=SCOUT_MAX_TURNS=60' "$out"
expect has 'Environment=SCOUT_TIMEOUT=1800' "$out"
expect lacks 'SCOUT_MAX_RUNS' "$out"
expect has "arch-scout-run.sh --issue deanjstone-hl/agents#" "$out"
expect has "--target $case_dir/target" "$out"
expect has "Environment=PATH=/usr/local/bin:/usr/bin:/bin:$HOME/.local/bin" "$out"
expect has 'TimeoutStartSec=2100' "$out"
expect test ! -e "$FAKE_LOG/systemctl.calls"
expect test ! -e "$HOME/.config/systemd/user/arch-scout.timer"

# a new rolling issue is created from docs/arch-scout-issue.md, with owner-only labels
new_case
rc=0
out=$(arm_env 2>&1) || rc=$?
expect test "$rc" -eq 0
expect test -s "$HOME/.config/systemd/user/arch-scout.service"
expect test -s "$HOME/.config/systemd/user/arch-scout.timer"
expect grep -qF -- 'arch-scout-run.sh --issue deanjstone-hl/agents#88' "$HOME/.config/systemd/user/arch-scout.service"
expect grep -qE 'issue create .*-R deanjstone-hl/agents' "$FAKE_LOG/gh.calls"
expect grep -qF -- '--label mode:hitl' "$FAKE_LOG/gh.calls"
expect grep -qF -- '--label wave:later' "$FAKE_LOG/gh.calls"
expect grep -qF -- '--label type:chore' "$FAKE_LOG/gh.calls"
expect test -s "$FAKE_LOG/created-body.md"
expect test "$(grep -c -E '^(Mode|Wave):' "$FAKE_LOG/created-body.md")" -eq 0
expect grep -qF -- 'issue comment 88' "$FAKE_LOG/gh.calls"
expect grep -qF -- 'wave:later' "$FAKE_LOG/comment-88.md"
expect grep -qxF -- '--user daemon-reload' "$FAKE_LOG/systemctl.calls"
expect grep -qxF -- '--user enable --now arch-scout.timer' "$FAKE_LOG/systemctl.calls"
expect has 'arch-scout.timer' "$out"

# an open rolling issue is reused, never duplicated
new_case
echo '[{"number":55,"title":"Architecture scout: weekly findings (pilot)"}]' >"$FAKE_DIR/list.json"
rc=0
out=$(arm_env 2>&1) || rc=$?
expect test "$rc" -eq 0
expect grep -qF -- 'arch-scout-run.sh --issue deanjstone-hl/agents#55' "$HOME/.config/systemd/user/arch-scout.service"
expect test ! -e "$FAKE_LOG/created-body.md"
# issue search does not follow a repo rename, so the lookup must use the current owner
expect grep -qE -- 'issue list -R deanjstone-hl/agents ' "$FAKE_LOG/gh.calls"

# disarm removes the units and stops the timer
rc=0
out=$(arm_env disarm 2>&1) || rc=$?
expect test "$rc" -eq 0
expect test ! -e "$HOME/.config/systemd/user/arch-scout.timer"
expect test ! -e "$HOME/.config/systemd/user/arch-scout.service"
expect grep -qxF -- '--user disable --now arch-scout.timer' "$FAKE_LOG/systemctl.calls"

# the step refuses a checkout without the run script, and an unknown subcommand
new_case
rc=0
out=$(AGENTS_CHECKOUT="$case_dir/nowhere" SCOUT_TARGET="$case_dir/target" bash "$arm" 2>&1) || rc=$?
expect test "$rc" -eq 2
expect has 'arch-scout-run.sh' "$out"
rc=0
out=$(arm_env frobnicate 2>&1) || rc=$?
expect test "$rc" -eq 2

if [ "$failed" -ne 0 ]; then
  echo "test-arch-scout: $failed of $cases checks failed" >&2
  exit 1
fi
echo "test-arch-scout: $cases checks passed" >&2
