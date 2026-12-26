Standing issue for the Architecture scout ([agents/20](https://github.com/deanjstone/agents/issues/20)). The scout runs once a week and changes nothing itself. Each run posts one comment here that lists its findings and the ticket each one became. Nobody closes this issue.

## What the scout does

Once a week a read-only agent (`scout-architecture`: `Read`, `Grep` and `Glob` only) reads one repo and looks for structural problems: a leaking boundary, a module with two jobs, a dependency pointing the wrong way, a duplicated mechanism, a doc that no longer matches the code. It reports at most five findings. Each cites code by `path:line` and states a goal, how it is measured and what must not change. Defects, style, performance and test gaps are out of scope.

## What a finding becomes

Each new finding is filed as its own issue in the repo it reads, titled `refactor: <finding title>`, labelled `mode:afk`, `wave:later` and `type:refactor`. The owner sets its wave and schedules it, or closes it as not planned. A finding the repo already tracks, open or closed, is not filed again, and neither is one an earlier run reported. A closed-as-not-planned ticket counts as a no.

## The caps

| Cap | Value | Kind |
| --- | ----- | ---- |
| Turns | 60 | hard stop |
| Wall clock | 30 minutes | hard stop |
| Output tokens | about 60,000 | target, read back from the transcript after each run |
| Findings | 5 | cap per run |

Every comment ends with a stats line: turns, time and output tokens against these caps. A run over the token target is flagged, and the cap is tightened before the next run.

## The schedule

Weekly, Mondays 07:00 Sydney time, with no run limit. The once-per-week guard stops a second run in the same week.
