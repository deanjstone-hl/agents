#!/usr/bin/env bash
# One run of the weekly Architecture scout (agents#20, agents#61). The scout is read-only: it has
# Read, Grep and Glob and posts nothing itself. This script posts its findings as one comment on
# the rolling issue, then files one ticket per new finding in the target repo.
#
#   bash scripts/arch-scout-run.sh --issue <owner/repo#N> --target <dir> [--file-repo <owner/repo>] [--dry-run] [--force]
#
# What it does, in order:
#   1. reads the rolling issue (its body is the brief's issue text, its comments the earlier
#      runs) and stops if this week already has a run, unless --force. There is no run cap:
#      the weekly run goes on until the timer is disarmed;
#   2. renders the brief of profiles/scout-architecture.md (scripts/render.sh --brief);
#   3. runs `claude -p` in <dir> as that profile's own agent file, tools limited to the profile's
#      list, under the owner's hard stops: --max-turns 60 and a 30 minute timeout (agents#19);
#   4. reads the output tokens back from the session transcript (agents#19: a target of about
#      60k, never a stop);
#   5. checks the findings and drops any that the target repo already tracks, open or closed,
#      or an earlier comment reported (scout_report.py plan);
#   6. scans every new ticket body with the public-text scan before anything is filed. A refusal
#      files nothing, and the comment says so;
#   7. posts the run's comment (findings, stats, marker), files each new ticket with mode:afk,
#      wave:later and type:refactor, posts the wave reason as its first comment, and edits the
#      run's comment to list each ticket's link. A ticket that fails is named in the comment,
#      and the script exits 6.
#
# Every post goes through argus-config's gh-safe-post.sh, which runs the public-text scan on the
# body file before it calls gh.
#
# Environment (the unit written by scripts/owner-steps/20.sh sets the first four):
#   SCOUT_MAX_TURNS   turn cap, default 60. Lower it when a run goes over the token target
#   SCOUT_TIMEOUT     wall-clock cap in seconds, default 1800
#   SCOUT_TOKEN_TARGET  output-token target to report against, default 60000
#   SCOUT_STATE_DIR   per-run files (brief, reply, comment), default ~/.local/state/agents/arch-scout
#   SCOUT_WEEK, SCOUT_WHEN  override the ISO week and the AEDT stamp (tests)
#   CLAUDE_BIN        the claude binary, default `claude` on PATH, then ~/.local/bin/claude
#   GH_SAFE_POST      the posting wrapper, default ~/repos/argus-config/scripts/gh-safe-post.sh
#
# Exit: 0 posted and within the hard stops (an over-target run is posted and flagged, still 0),
# 2 bad arguments, 3 posted but the run failed a hard stop, came back unusable or was refused by
# the scan, 4 the comment could not be posted or edited (it is kept in $SCOUT_STATE_DIR/last-comment.md),
# 5 no claude binary, 6 posted and at least one ticket was not filed (named in the comment).
# Needs bash, python3, gh, claude and argus-config's gh-safe-post.sh.
set -euo pipefail

root=$(builtin cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
report="$root/scripts/scout_report.py"
profile_id=scout-architecture
agent_file="$root/generated/agents/$profile_id.md"
safe_post=${GH_SAFE_POST:-$HOME/repos/argus-config/scripts/gh-safe-post.sh}

issue_ref=""
target=""
file_repo=""
dry_run=0
force=0
while [ $# -gt 0 ]; do
  case "$1" in
    --issue) issue_ref="${2:-}"; shift 2 ;;
    --target) target="${2:-}"; shift 2 ;;
    --file-repo) file_repo="${2:-}"; shift 2 ;;
    --dry-run) dry_run=1; shift ;;
    --force) force=1; shift ;;
    *) echo "arch-scout-run: unknown argument $1" >&2; exit 2 ;;
  esac
done
if ! [[ "$issue_ref" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+#[0-9]+$ ]]; then
  echo "arch-scout-run: --issue <owner/repo#N> is required" >&2
  exit 2
fi
if [ ! -d "$target" ]; then
  echo "arch-scout-run: --target '$target' is not a directory" >&2
  exit 2
fi
target=$(builtin cd "$target" && pwd)
target_name=$(basename "$target")
issue_repo=${issue_ref%#*}
issue_number=${issue_ref##*#}
if [ -z "$file_repo" ]; then
  origin_url=$(git -C "$target" remote get-url origin 2>/dev/null || true)
  file_repo=$(python3 -I "$report" repo-slug --url "$origin_url")
fi
if ! [[ "$file_repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
  echo "arch-scout-run: no GitHub origin in $target; pass --file-repo <owner/repo>" >&2
  exit 2
fi

max_turns=${SCOUT_MAX_TURNS:-60}
timeout_s=${SCOUT_TIMEOUT:-1800}
token_target=${SCOUT_TOKEN_TARGET:-60000}
state_root=${SCOUT_STATE_DIR:-$HOME/.local/state/agents/arch-scout}
week=${SCOUT_WEEK:-$(date +%G-W%V)}
when=${SCOUT_WHEN:-$(TZ=Australia/Sydney date '+%-d %b %Y %H:%M %Z')}

tools=$(python3 -I "$report" agent --file "$agent_file" --field tools)
deny=$(python3 -I "$report" agent --file "$agent_file" --field disallowed)
model=$(python3 -I "$report" agent --file "$agent_file" --field model)
agents_json=$(python3 -I "$report" agent --file "$agent_file" --field agents-json)

claude_bin=${CLAUDE_BIN:-$(command -v claude || true)}
[ -n "$claude_bin" ] || claude_bin="$HOME/.local/bin/claude"

session_id=$(python3 -I -c 'import uuid; print(uuid.uuid4())')
command_line=(timeout "$timeout_s" "$claude_bin" -p --agents "$agents_json" --agent "$profile_id")
[ -z "$model" ] || command_line+=(--model "$model")
command_line+=(--tools "$tools" --disallowed-tools "$deny" --strict-mcp-config --setting-sources ""
  --max-turns "$max_turns" --session-id "$session_id" --output-format json)

if [ "$dry_run" -eq 1 ]; then
  echo "arch-scout-run: dry run, nothing is called"
  echo "cwd $target"
  echo "timeout $timeout_s $claude_bin -p --agent $profile_id --model ${model:-auto} --tools $tools --disallowed-tools $deny --strict-mcp-config --setting-sources '' --max-turns $max_turns --session-id <uuid> --output-format json (--agents <$profile_id from $agent_file>, brief on stdin)"
  echo "token target $token_target, issue $issue_ref, tickets in $file_repo"
  exit 0
fi

if [ ! -x "$claude_bin" ] && ! command -v "$claude_bin" >/dev/null 2>&1; then
  echo "arch-scout-run: no claude binary ($claude_bin)" >&2
  exit 5
fi

# --- the rolling issue: state, then the brief inputs ---------------------------------------
mkdir -p "$state_root"
run_dir=$(mktemp -d "$state_root/run.XXXXXX")
gh issue view "$issue_number" -R "$issue_repo" --json body,comments >"$run_dir/view.json"
runs=0
week_done=0
while read -r key value; do
  case "$key" in
    runs) runs=$value ;;
    week_done) week_done=$value ;;
  esac
done < <(python3 -I "$report" view --view "$run_dir/view.json" --week "$week" \
  --prior-out "$run_dir/prior-findings.md" --issue-out "$run_dir/issue.md")

if [ "$force" -eq 0 ] && [ "$week_done" -eq 1 ]; then
  echo "arch-scout-run: already ran in $week, nothing to do (--force runs again)"
  exit 0
fi
run_number=$((runs + 1))

printf 'name: %s\npath: %s\n' "$target_name" "$target" >"$run_dir/target-repo.txt"
bash "$root/scripts/render.sh" --brief "$profile_id" --issue-file "$run_dir/issue.md" \
  --input "target_repo=$run_dir/target-repo.txt" --input "prior_findings=$run_dir/prior-findings.md" \
  >"$run_dir/brief.md"

# --- the run, under the hard stops ----------------------------------------------------------
started=$SECONDS
rc=0
(builtin cd "$target" && "${command_line[@]}" <"$run_dir/brief.md" >"$run_dir/result.json" 2>"$run_dir/claude.err") || rc=$?
seconds=$((SECONDS - started))

hint=""
[ "$rc" -ne 124 ] || hint=timeout
transcript=$(find "$HOME/.claude/projects" -maxdepth 2 -name "$session_id.jsonl" -print -quit 2>/dev/null || true)

# --- the target repo's issues, for the duplicate check --------------------------------------
issues_arg=""
if gh issue list -R "$file_repo" --state all --limit 1000 --json number,title,body,url >"$run_dir/issues.json" 2>"$run_dir/issues.err"; then
  issues_arg="$run_dir/issues.json"
else
  echo "arch-scout-run: could not read the issues of $file_repo; no ticket will be filed this run" >&2
fi

# --- the plan: the findings, what is already tracked, the ticket bodies ---------------------
tickets_dir="$run_dir/tickets"
mkdir -p "$tickets_dir"
status=""
exit_code=0
filing=ok
new_numbers=()
while read -r key value; do
  case "$key" in
    status) status=$value ;;
    exit) exit_code=$value ;;
    filing) filing=$value ;;
    new) new_numbers+=("$value") ;;
  esac
done < <(python3 -I "$report" plan --result "$run_dir/result.json" --transcript "$transcript" \
  --hint "$hint" --prior "$run_dir/prior-findings.md" --issues "$issues_arg" \
  --seconds "$seconds" --max-turns "$max_turns" --timeout "$timeout_s" --token-target "$token_target" \
  --week "$week" --run "$run_number" --when "$when" --target-name "$target_name" --file-repo "$file_repo" \
  --tickets-dir "$tickets_dir" --out "$run_dir/plan.json")

render_comment() { # render_comment <out> [--tickets <tsv>] [--refused]
  local out=$1
  shift
  python3 -I "$report" render --plan "$run_dir/plan.json" --out "$out" "$@"
}

post_comment() { # post_comment <file>: sets comment_url, or exits 4 with the comment kept
  cp "$1" "$state_root/last-comment.md"
  if ! comment_url=$(bash "$safe_post" issue comment "$issue_number" -R "$issue_repo" --body-file "$1" 2>"$run_dir/post.err"); then
    echo "arch-scout-run: could not post the comment on $issue_ref; it is kept in $state_root/last-comment.md" >&2
    exit 4
  fi
}

# --- the scan gate: every new ticket body is scanned before anything is filed ----------------
scan_ticket() { # scan_ticket <n>: the body template and the title, scanned without posting
  local number=$1
  if ! GH_BIN=true bash "$safe_post" issue create -R "$file_repo" --title "$(cat "$tickets_dir/$number.title")" \
    --body-file "$tickets_dir/$number.tpl" >/dev/null 2>"$run_dir/scan-$number.err"; then
    echo "arch-scout-run: the public-text scan refused the ticket for F$number; nothing is filed" >&2
    return 1
  fi
}

refused=0
for number in "${new_numbers[@]}"; do
  scan_ticket "$number" || refused=1
done

if [ "$refused" -eq 1 ]; then
  render_comment "$run_dir/comment.md" --refused
  post_comment "$run_dir/comment.md"
  echo "arch-scout-run: run $run_number ($week) refused by the scan, nothing filed, posted on $issue_ref"
  exit 3
fi

if [ "${#new_numbers[@]}" -eq 0 ]; then
  render_comment "$run_dir/comment.md"
  post_comment "$run_dir/comment.md"
  echo "arch-scout-run: run $run_number ($week) $status in ${seconds}s, posted on $issue_ref"
  exit "$exit_code"
fi

# --- post the findings first, so each ticket can link back to this comment -----------------
render_comment "$run_dir/comment-pending.md"
post_comment "$run_dir/comment-pending.md"
tickets_tsv="$run_dir/tickets.tsv"
: >"$tickets_tsv"
ticket_failures=0
for number in "${new_numbers[@]}"; do
  body="$tickets_dir/$number.md"
  template=$(cat "$tickets_dir/$number.tpl")
  printf '%s\n' "${template//@@RUN_LINK@@/$comment_url}" >"$body"
  if ! issue_url=$(bash "$safe_post" issue create -R "$file_repo" --title "$(cat "$tickets_dir/$number.title")" \
    --body-file "$body" --label mode:afk --label wave:later --label type:refactor 2>"$run_dir/create-$number.err"); then
    printf '%s\tfailed\t%s\n' "$number" "the target repo refused the ticket (see the run log)" >>"$tickets_tsv"
    echo "arch-scout-run: could not file the ticket for F$number" >&2
    ticket_failures=$((ticket_failures + 1))
    continue
  fi
  printf '%s\tfiled\t%s\n' "$number" "$issue_url" >>"$tickets_tsv"
  reason="$run_dir/wave-$number.md"
  printf '%s\n' "Filed at wave:later: the Architecture scout found this in run $run_number (week $week). The owner sets its wave." >"$reason"
  if ! bash "$safe_post" issue comment "${issue_url##*/}" -R "$file_repo" --body-file "$reason" >/dev/null 2>"$run_dir/wave-$number.err"; then
    echo "arch-scout-run: filed $issue_url but could not post its wave reason" >&2
    ticket_failures=$((ticket_failures + 1))
  fi
done

# --- edit the run's comment so each finding names its ticket -------------------------------
render_comment "$run_dir/comment.md" --tickets "$tickets_tsv"
cp "$run_dir/comment.md" "$state_root/last-comment.md"
comment_id=${comment_url##*#issuecomment-}
if ! GH_BIN=true bash "$safe_post" issue comment "$issue_number" -R "$issue_repo" --body-file "$run_dir/comment.md" >/dev/null 2>"$run_dir/edit-scan.err" ||
  ! gh api --method PATCH "repos/$issue_repo/issues/comments/$comment_id" -F "body=@$run_dir/comment.md" >/dev/null 2>"$run_dir/edit.err"; then
  echo "arch-scout-run: the tickets are filed but the run's comment could not be edited with their links; it is kept in $state_root/last-comment.md" >&2
  exit 4
fi

if [ "$ticket_failures" -gt 0 ]; then
  echo "arch-scout-run: run $run_number ($week) $status, $ticket_failures ticket problem(s), see the comment on $issue_ref" >&2
  exit 6
fi
echo "arch-scout-run: run $run_number ($week) $status in ${seconds}s, ${#new_numbers[@]} ticket(s) filed in $file_repo, posted on $issue_ref"
exit "$exit_code"
