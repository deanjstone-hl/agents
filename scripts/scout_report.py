#!/usr/bin/env python3
"""The parts of one Architecture scout run that need parsing (agents#20, agents#61).

scripts/arch-scout-run.sh does the processes: it fetches the rolling issue and the target repo's
issues, renders the brief, runs `claude -p` under its hard stops, files one ticket per finding
and posts the comment. This file does the reading and writing around them, so each can be
tested without a model:

  agent --file F --field name|tools|disallowed|model|agents-json
        read a generated agent file (generated/agents/<id>.md); `agents-json` is the value of
        `claude --agents`, built from the profile so its tool list is the profile's own
  view --view F --week W --prior-out F --issue-out F
        read `gh issue view --json body,comments`: print `runs N` and `week_done 0|1` from the
        run markers in earlier comments, write the earlier comments to --prior-out and the
        issue body to --issue-out
  usage --transcript F
        read a session transcript: print {"requests": N, "output_tokens": N}. A request is one
        assistant message id; the transcript repeats it once per content block, so the largest
        count per id is kept and the ids are summed
  repo-slug --url U
        print owner/repo from a GitHub remote URL, or nothing
  plan ...
        read one run's reply and transcript, check each finding, drop the ones already tracked
        (an open or closed issue in the target repo, or a finding an earlier comment reported)
        and write plan.json. It writes the ticket title and body template of each new finding
        and prints `status`, `exit`, `filing` (ok or blocked) and one `new <n>` line per ticket
        to file.
  render --plan F [--tickets F] [--refused] --out F
        build the run's comment from plan.json and the tickets filed so far (a TSV of
        `<n> filed <url>` or `<n> failed <reason>`)

Statuses: ok, over-token (posted and flagged, exit 0), then max-turns, timeout, error, bad-shape,
no-transcript and scan-refused (posted, exit 3). The owner's caps (agents#19): `--max-turns` and
the timeout are hard stops; the output-token figure is a target that is read back and reported,
never a stop. A finding is valid when it has all six fields of the profile's report format.
Python 3 standard library only.
"""

import argparse
import json
import re
import sys

MARKER = re.compile(r"<!-- arch-scout-run: (\{.*?\}) -->")
FINDING_MARKER = re.compile(r"<!-- arch-scout-finding: (.+?) -->")
FINDING_HEADING = re.compile(r"^### F\d+:\s*(.+?)\s*$", re.MULTILINE)
FIELD_LINE = re.compile(r"^- \*\*(Where|Evidence|Why it matters|Goal|Measured by|Must not change):\*\*\s*(\S.*?)\s*$")
FIELD_KEYS = {
    "Where": "where",
    "Evidence": "evidence",
    "Why it matters": "why",
    "Goal": "goal",
    "Measured by": "measure",
    "Must not change": "keep",
}
GITHUB_URL = re.compile(r"github\.com[:/]([A-Za-z0-9._-]+/[A-Za-z0-9._-]+?)(?:\.git)?/?$")
NO_FINDINGS = "No findings this week."
MAX_FINDINGS = 5
PRIOR_COMMENTS = 6
PRIOR_CHARS = 20000
ISSUE_LIST_LIMIT = 1000
RUN_LINK = "@@RUN_LINK@@"
REFUSED_TEXT = (
    "**Nothing was filed.** The public-text scan refused a ticket body, so this run's findings are not "
    "posted here and no ticket was created. The run's stats are below."
)


def read_json(path):
    with open(path, encoding="utf-8") as handle:
        return json.load(handle)


def read_optional_json(path):
    try:
        return read_json(path)
    except (OSError, ValueError):
        return None


def read_text(path):
    try:
        with open(path, encoding="utf-8") as handle:
            return handle.read()
    except OSError:
        return ""


def scalar_value(raw):
    """A front matter scalar: JSON-quoted by the renderer when it needs quotes, bare otherwise."""
    try:
        return json.loads(raw)
    except ValueError:
        return raw


def agent_file(args):
    text = open(args.file, encoding="utf-8").read()
    lines = text.split("\n")
    if lines[0] != "---":
        sys.exit(f"{args.file}: no front matter")
    end = lines.index("---", 1)
    values = {}
    key = None
    for line in lines[1:end]:
        item = re.match(r"^\s+-\s+(.*)$", line)
        scalar = re.match(r"^([A-Za-z]+):\s*(.*)$", line)
        if item and key:
            values[key].append(json.loads(item.group(1)))
        elif scalar:
            key = scalar.group(1)
            values[key] = scalar_value(scalar.group(2)) if scalar.group(2) else []
    prompt = "\n".join(lines[end + 1 :]).strip() + "\n"
    name = values["name"]
    if args.field == "name":
        print(name)
    elif args.field == "tools":
        print(",".join(values["tools"]))
    elif args.field == "disallowed":
        print(",".join(values.get("disallowedTools", [])))
    elif args.field == "model":
        print(values.get("model", ""))
    else:
        definition = {"description": values["description"], "prompt": prompt, "tools": values["tools"]}
        if values.get("model"):
            definition["model"] = values["model"]
        print(json.dumps({name: definition}))


def comment_markers(comment):
    markers = []
    for raw in MARKER.findall(comment.get("body") or ""):
        try:
            markers.append(json.loads(raw))
        except ValueError:
            continue
    return markers


def view(args):
    doc = read_json(args.view)
    comments = doc.get("comments") or []
    runs = 0
    week_done = 0
    for comment in comments:
        for marker in comment_markers(comment):
            runs += 1
            if marker.get("week") == args.week:
                week_done = 1
    chunks = []
    for comment in comments[-PRIOR_COMMENTS:]:
        author = (comment.get("author") or {}).get("login", "unknown")
        chunks.append(
            f"#### Comment by {author} on {comment.get('createdAt', '?')} ([comment]({comment.get('url', '')}))\n\n"
            + (comment.get("body") or "").strip()
        )
    prior = "\n\n".join(chunks) if chunks else "No earlier runs."
    if len(prior) > PRIOR_CHARS:
        prior = "[earlier comments cut]\n\n" + prior[-PRIOR_CHARS:]
    with open(args.prior_out, "w", encoding="utf-8") as handle:
        handle.write(prior + "\n")
    with open(args.issue_out, "w", encoding="utf-8") as handle:
        handle.write((doc.get("body") or "").strip() + "\n")
    print(f"runs {runs}")
    print(f"week_done {week_done}")


def transcript_usage(path):
    best = {}
    with open(path, encoding="utf-8") as handle:
        for line in handle:
            try:
                row = json.loads(line)
            except ValueError:
                continue
            message = row.get("message") if row.get("type") == "assistant" else None
            if not isinstance(message, dict) or not message.get("id"):
                continue
            tokens = (message.get("usage") or {}).get("output_tokens")
            if isinstance(tokens, int):
                best[message["id"]] = max(best.get(message["id"], 0), tokens)
    return {"requests": len(best), "output_tokens": sum(best.values())}


def usage(args):
    print(json.dumps(transcript_usage(args.transcript)))


def repo_slug(args):
    match = GITHUB_URL.search((args.url or "").strip())
    print(match.group(1) if match else "")


def slugify(text):
    """The key a finding is matched on: its title, lower case, letters and digits only."""
    return " ".join(re.sub(r"[^a-z0-9]+", " ", text.lower()).split())


def split_findings(reply):
    """Each `### F<n>:` block of the reply as its title and its six profile fields.

    Only the profile's field lines are kept, so any other text a model wrote after a finding
    (a stats line, a sign-off) never reaches a ticket or the comment.
    """
    matches = list(FINDING_HEADING.finditer(reply))
    findings = []
    for index, match in enumerate(matches):
        stop = matches[index + 1].start() if index + 1 < len(matches) else len(reply)
        fields = {}
        for line in reply[match.end() : stop].splitlines():
            field = FIELD_LINE.match(line.strip())
            if field:
                fields.setdefault(FIELD_KEYS[field.group(1)], field.group(2))
        findings.append({"title": match.group(1), "fields": fields})
    return findings


def valid_findings(findings):
    valid = []
    dropped = 0
    for finding in findings:
        complete = bool(finding["title"].strip()) and all(finding["fields"].get(key) for key in FIELD_KEYS.values())
        if complete:
            valid.append(finding)
        else:
            dropped += 1
    return valid, dropped


def issue_index(issues):
    """Existing issues by finding key: the title without its `type:` prefix, or the marker a ticket carries."""
    index = {}
    for issue in issues:
        title = re.sub(r"^[a-z]+:\s*", "", issue.get("title") or "")
        index.setdefault(slugify(title), issue)
        marker = FINDING_MARKER.search(issue.get("body") or "")
        if marker:
            index.setdefault(marker.group(1), issue)
    return index


def ticket_title(finding):
    return f"refactor: {finding['title']}"


def ticket_body(finding):
    fields = finding["fields"]
    return "\n".join(
        [
            "## Goal",
            "",
            fields["goal"],
            "",
            "## How it is measured",
            "",
            fields["measure"],
            "",
            "## What must not change",
            "",
            fields["keep"],
            "",
            "## Evidence",
            "",
            f"- **Where:** {fields['where']}",
            f"- **Evidence:** {fields['evidence']}",
            f"- **Why it matters:** {fields['why']}",
            "",
            f"Filed by the Architecture scout from [its run comment]({RUN_LINK}). The scout is read-only: the owner schedules this ticket or closes it as not planned.",
            "",
            f"<!-- arch-scout-finding: {finding['slug']} -->",
            "",
        ]
    )


def stop_text(args, status):
    if status == "timeout":
        return f"**Stopped at the time cap ({cap_label(args.timeout)}).** No findings were taken from this run."
    if status == "error":
        return "**The run failed.** `claude` printed no readable result. No findings were taken from this run."
    if status == "max-turns":
        return f"**Stopped at the turn cap ({args.max_turns} turns).** No findings were taken from this run."
    return ""


def plural(count, word):
    return f"{count} {word}" if count == 1 else f"{count} {word}s"


def clock(seconds):
    return f"{seconds // 60}m {seconds % 60:02d}s"


def cap_label(seconds):
    return f"{seconds // 60} min" if seconds >= 60 and seconds % 60 == 0 else f"{seconds} s"


def plan(args):
    result = read_optional_json(args.result) if args.result else None
    token_info = None
    if args.transcript:
        try:
            token_info = transcript_usage(args.transcript)
        except OSError:
            token_info = None
    tokens = token_info["output_tokens"] if token_info else None
    turns = None
    if result and isinstance(result.get("num_turns"), int):
        turns = result["num_turns"]
    elif token_info:
        turns = token_info["requests"]

    reply = ""
    if result and result.get("subtype") == "success" and not result.get("is_error"):
        reply = (result.get("result") or "").strip()

    issues = read_optional_json(args.issues) if args.issues else None
    listed = []
    dropped_invalid = 0
    dropped_over_cap = 0
    no_findings = False
    if args.hint == "timeout":
        status = "timeout"
    elif result is None:
        status = "error"
    elif result.get("subtype") == "error_max_turns":
        status = "max-turns"
    elif result.get("subtype") != "success" or result.get("is_error"):
        status = "error"
    else:
        valid, dropped_invalid = valid_findings(split_findings(reply))
        index = issue_index(issues or [])
        settled = {slugify(title) for title in FINDING_HEADING.findall(read_text(args.prior))}
        seen = set()
        for finding in valid:
            slug = slugify(finding["title"])
            if slug in seen:
                continue
            seen.add(slug)
            finding["slug"] = slug
            if slug in index:
                finding["state"] = "tracked"
                finding["issue"] = index[slug]
            elif slug in settled:
                finding["state"] = "settled"
            else:
                finding["state"] = "new"
            listed.append(finding)
        if not listed and NO_FINDINGS in reply:
            no_findings = True
        kept = listed[:MAX_FINDINGS]
        dropped_over_cap = len(listed) - len(kept)
        listed = kept
        if listed or no_findings:
            if tokens is None:
                status = "no-transcript"
            elif tokens > args.token_target:
                status = "over-token"
            else:
                status = "ok"
        else:
            status = "bad-shape"

    filing_note = ""
    needs_filing = any(finding["state"] == "new" for finding in listed)
    if needs_filing and status == "no-transcript":
        filing_note = "the run's caps are not confirmed, so its findings are not filed"
    elif needs_filing and issues is None:
        filing_note = "the target repo's issue list could not be read, so the duplicate check did not run"
    elif needs_filing and len(issues) >= ISSUE_LIST_LIMIT:
        filing_note = f"the target repo has {ISSUE_LIST_LIMIT} or more issues, the read limit, so the duplicate check cannot be complete"
    filing = "blocked" if filing_note else "ok"

    for number, finding in enumerate(listed, 1):
        finding["n"] = number
        finding["number"] = finding["issue"]["number"] if finding["state"] == "tracked" else None
        finding["url"] = finding["issue"]["url"] if finding["state"] == "tracked" else None
        if finding["state"] == "new" and filing == "ok":
            with open(f"{args.tickets_dir}/{number}.title", "w", encoding="utf-8") as handle:
                handle.write(ticket_title(finding))
            with open(f"{args.tickets_dir}/{number}.tpl", "w", encoding="utf-8") as handle:
                handle.write(ticket_body(finding))

    plan_doc = {
        "status": status,
        "stopped": stop_text(args, status),
        "turns": turns,
        "tokens": tokens,
        "seconds": args.seconds,
        "max_turns": args.max_turns,
        "timeout": args.timeout,
        "token_target": args.token_target,
        "week": args.week,
        "run": args.run,
        "when": args.when,
        "target_name": args.target_name,
        "repo": args.file_repo.rsplit("/", 1)[-1],
        "findings": [
            {
                "n": finding["n"],
                "title": finding["title"],
                "fields": finding["fields"],
                "state": finding["state"],
                "number": finding["number"],
                "url": finding["url"],
            }
            for finding in listed
        ],
        "dropped_invalid": dropped_invalid,
        "dropped_over_cap": dropped_over_cap,
        "filing": filing,
        "filing_note": filing_note,
    }
    with open(args.out, "w", encoding="utf-8") as handle:
        json.dump(plan_doc, handle, indent=2)
        handle.write("\n")
    exit_code = 0 if status in ("ok", "over-token") else 3
    print(f"status {status}")
    print(f"exit {exit_code}")
    print(f"filing {filing}")
    for finding in plan_doc["findings"]:
        if finding["state"] == "new" and filing == "ok":
            print(f"new {finding['n']}")


def read_tickets(path):
    tickets = {}
    if not path:
        return tickets
    for line in read_text(path).splitlines():
        parts = line.split("\t", 2)
        if len(parts) == 3:
            tickets[int(parts[0])] = (parts[1], parts[2])
    return tickets


def ticket_text(finding, plan_doc, tickets):
    if finding["state"] == "tracked":
        return f"- **Ticket:** already tracked as [{plan_doc['repo']}#{finding['number']}]({finding['url']})"
    if finding["state"] == "settled":
        return "- **Ticket:** not filed: an earlier run reported it"
    if plan_doc["filing"] == "blocked":
        return f"- **Ticket:** not filed: {plan_doc['filing_note']}"
    ticket = tickets.get(finding["n"])
    if ticket is None:
        return "- **Ticket:** filing"
    state, value = ticket
    if state == "filed":
        number = value.rstrip("/").rsplit("/", 1)[1]
        return f"- **Ticket:** filed as [{plan_doc['repo']}#{number}]({value})"
    return f"- **Ticket:** not filed: {value}"


def finding_lines(finding, plan_doc, tickets):
    fields = finding["fields"]
    return [
        f"### F{finding['n']}: {finding['title']}",
        f"- **Where:** {fields['where']}",
        f"- **Evidence:** {fields['evidence']}",
        f"- **Why it matters:** {fields['why']}",
        f"- **Goal:** {fields['goal']}",
        f"- **Measured by:** {fields['measure']}",
        f"- **Must not change:** {fields['keep']}",
        ticket_text(finding, plan_doc, tickets),
    ]


def render(args):
    plan_doc = read_json(args.plan)
    tickets = read_tickets(args.tickets)
    status = "scan-refused" if args.refused else plan_doc["status"]
    lines = [f"## Architecture scout, run {plan_doc['run']} (week {plan_doc['week']}, {plan_doc['when']})", ""]
    lines.append(f"Target: `{plan_doc['target_name']}`")
    lines.append("")
    if args.refused:
        lines += [REFUSED_TEXT, ""]
    elif plan_doc["stopped"]:
        lines += [plan_doc["stopped"], ""]
    elif plan_doc["status"] == "bad-shape":
        lines += [
            "**The reply had no valid findings.** It had no finding with all six fields and not the line "
            f"`{NO_FINDINGS}`, so nothing was taken from it.",
            "",
        ]
    elif plan_doc["findings"]:
        blocks = ["\n".join(finding_lines(finding, plan_doc, tickets)) for finding in plan_doc["findings"]]
        lines += ["\n\n".join(blocks), ""]
    else:
        lines += [NO_FINDINGS, ""]

    notes = []
    if plan_doc["dropped_over_cap"]:
        notes.append(f"{plural(plan_doc['dropped_over_cap'], 'finding')} dropped: over the cap of {MAX_FINDINGS}.")
    if plan_doc["dropped_invalid"]:
        notes.append(f"{plural(plan_doc['dropped_invalid'], 'finding')} dropped: missing one of the six fields.")
    if notes and not args.refused:
        lines += ["  \n".join(notes), ""]

    tokens = plan_doc["tokens"]
    if tokens is None:
        token_text = "output tokens unavailable (no transcript found)"
    else:
        token_text = f"output tokens {tokens:,} (target {plan_doc['token_target']:,})"
    turns = plan_doc["turns"]
    turn_text = f"turns {turns if turns is not None else '?'} of {plan_doc['max_turns']}"
    time_text = f"time {clock(plan_doc['seconds'])} of {clock(plan_doc['timeout'])}"
    if status == "ok":
        verdict = "within caps"
    elif status == "over-token":
        verdict = "**OVER the token target**: tighten the cap (lower `SCOUT_MAX_TURNS`) before the next run"
    elif status == "no-transcript":
        verdict = "**caps not confirmed**"
    else:
        verdict = f"**{status}**"
    lines += ["---", f"Run stats: {turn_text} · {time_text} · {token_text} · {verdict}"]
    marker = {
        "week": plan_doc["week"],
        "run": plan_doc["run"],
        "status": status,
        "turns": turns,
        "output_tokens": tokens,
        "seconds": plan_doc["seconds"],
        "findings": 0 if args.refused else len(plan_doc["findings"]),
    }
    lines += ["", f"<!-- arch-scout-run: {json.dumps(marker)} -->", ""]
    with open(args.out, "w", encoding="utf-8") as handle:
        handle.write("\n".join(lines))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)

    agent = sub.add_parser("agent")
    agent.add_argument("--file", required=True)
    agent.add_argument("--field", required=True, choices=["name", "tools", "disallowed", "model", "agents-json"])
    agent.set_defaults(func=agent_file)

    view_parser = sub.add_parser("view")
    view_parser.add_argument("--view", required=True)
    view_parser.add_argument("--week", required=True)
    view_parser.add_argument("--prior-out", required=True)
    view_parser.add_argument("--issue-out", required=True)
    view_parser.set_defaults(func=view)

    usage_parser = sub.add_parser("usage")
    usage_parser.add_argument("--transcript", required=True)
    usage_parser.set_defaults(func=usage)

    slug_parser = sub.add_parser("repo-slug")
    slug_parser.add_argument("--url", default="")
    slug_parser.set_defaults(func=repo_slug)

    plan_parser = sub.add_parser("plan")
    plan_parser.add_argument("--result", default="")
    plan_parser.add_argument("--transcript", default="")
    plan_parser.add_argument("--hint", default="", choices=["", "timeout"])
    plan_parser.add_argument("--prior", default="")
    plan_parser.add_argument("--issues", default="", help="the target repo's issues as JSON; empty when unreadable")
    plan_parser.add_argument("--seconds", type=int, required=True)
    plan_parser.add_argument("--max-turns", type=int, required=True)
    plan_parser.add_argument("--timeout", type=int, required=True)
    plan_parser.add_argument("--token-target", type=int, required=True)
    plan_parser.add_argument("--week", required=True)
    plan_parser.add_argument("--run", type=int, required=True)
    plan_parser.add_argument("--when", required=True)
    plan_parser.add_argument("--target-name", required=True)
    plan_parser.add_argument("--file-repo", required=True)
    plan_parser.add_argument("--tickets-dir", required=True)
    plan_parser.add_argument("--out", required=True)
    plan_parser.set_defaults(func=plan)

    render_parser = sub.add_parser("render")
    render_parser.add_argument("--plan", required=True)
    render_parser.add_argument("--tickets", default="")
    render_parser.add_argument("--refused", action="store_true")
    render_parser.add_argument("--out", required=True)
    render_parser.set_defaults(func=render)

    args = parser.parse_args()
    args.func(args)


if __name__ == "__main__":
    main()
