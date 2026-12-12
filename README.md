# Pull-Request Process Mining & Value Case

Process mining on the pull-request process of an open-source project, from raw GitHub data to an
event log, KPIs, a quantified value case and automated action on stalled work.
It runs end to end on a self-hosted **n8n** + **PostgreSQL** stack.

Analysed project: [`eclipse-basyx/basyx-go-components`](https://github.com/eclipse-basyx/basyx-go-components)
(Eclipse BaSyx, Asset Administration Shell components in Go; I contribute to it).
Data: 778 pull requests and 5,200+ process events since September 2025.

## What it shows

| Step | Celonis concept | Here |
|---|---|---|
| Extract | Data extraction | n8n pulls PRs and their timelines from the GitHub REST API every hour |
| Transform | Data model / event log | SQL views turn raw events into an event log: **case** = PR, **activity**, **timestamp**, actor, attributes |
| Analyse | Process Explorer, KPIs | Throughput time, time to first response, rework, first-time-right, process map |
| Value | Value case | Where the time goes, and what the levers are worth, with assumptions you can adjust |
| Act | Action Flows | Daily workflow flags stalled PRs and records alerts (notification channel ready to plug in) |

## Key findings (last 12 months, human PRs, as of 12 Dec 2026)

- **Rework is the main driver of lead time.** PRs that need rework take a median of **26 h** to merge,
  against **1.7 h** for first-time-right PRs, about 15× longer. 29% of PRs need rework (104 rework rounds,
  about €9.4k of developer time at €60/h and 1.5 h per round).
- **Waiting is not the bottleneck.** 91% of PRs get a first response within 24 h. Capping every wait at 24 h
  would not change the median lead time (3.4 h). Outliers are handled by the stalled-PR alert.
- **AI review shifts quality left.** 39% of PRs get an automated (Copilot) review, and in 61% of those the
  author pushes fixes *before any human reacts*. AI-reviewed PRs show longer lead times, but that is a
  selection effect (AI review is requested for larger changes), not evidence that AI review slows work down.
- **Governance.** 43% of human PRs were merged without a recorded review or comment by another person,
  mostly small maintainer changes. That's worth an explicit policy decision rather than a default.

## Architecture

```mermaid
flowchart LR
  GH[GitHub REST API] -->|hourly, n8n| RAW[(PostgreSQL<br/>raw: gh_pr, gh_event)]
  BF[backfill.sh<br/>gh CLI, one-time] --> RAW
  RAW --> EL[v_event_log<br/>case · activity · timestamp]
  EL --> CASE[v_pr_case<br/>per-PR measures]
  CASE --> KPI[value_case, v_monthly, v_dfg]
  CASE --> ST[v_stalled]
  ST -->|daily, n8n| AL[stalled_alert<br/>+ notification]
  KPI -->|n8n webhook| DASH[Value dashboard]
  EL -->|n8n webhook| CSV[Event log CSV<br/>for Celonis / PM4Py]
```

- **One transformation path.** The backfill and the hourly sync both load through the same SQL functions
  (`upsert_pr`, `add_timeline_event`), so the event log is built by one piece of logic. Loads are idempotent,
  so re-syncing a PR never creates duplicates.
- **Raw vs. model layer.** Raw tables keep GitHub's data. All process logic (activity mapping, bot detection,
  rework, first response) lives in SQL views and can be changed without re-extracting.
- **Within API limits.** The sync takes at most 25 changed PRs per run, staying under GitHub's 60
  requests/hour without a token.

## Event log

| Column | Meaning |
|---|---|
| `case_id` | Pull request, e.g. `basyx-go-components#990` |
| `activity` | Open pull request, Push commit, Request review, Request AI review, AI review, Review comment, Request changes, Approve, Mark ready for review, Convert to draft, Force-push branch, Comment, Bot comment, Reopen, Merge, Close without merge |
| `timestamp` | UTC |
| `actor`, `actor_role` | Author / Maintainer or reviewer / Bot |
| `pr_type` | Human PR or Bot PR (dependency updates follow a separate process variant) |
| `pr_outcome` | Merged / Closed without merge / Open |

## KPI definitions

- **Lead time:** opened → merged (or closed).
- **Time to first response:** from opening (or "ready for review" for drafts) to the first comment, review,
  merge or close by someone other than the author, with bots excluded.
- **Rework round:** a change request, or new commits after the first human response.
  **First-time-right** = merged with no rework round.
- **Stalled PR:** open, not draft, human. No first response after 3 days, waiting for the author 7 days after
  a change request, or no activity for 14 days.

## Repository layout

```
sql/01_schema.sql          raw tables + idempotent loader functions
sql/02_model.sql           event log, case table, KPIs, value case, process map, stall rules
workflows/*.json           the three n8n workflows (generated)
workflows/src/*.js         code of the n8n Code nodes
scripts/build_workflows.py generates the workflow JSON
scripts/backfill.sh        one-time history load via GitHub CLI
scripts/deploy.sh          applies SQL and imports + publishes the workflows
```

## Running it

Requirements: an n8n instance with a PostgreSQL database reachable from it (the Compose service `postgres`),
an n8n Postgres credential with id `pgProcMining0001`, and the GitHub CLI for the backfill.

```bash
scripts/deploy.sh   <user>@<server>   # SQL model + workflows
scripts/backfill.sh eclipse-basyx/basyx-go-components <user>@<server>
```

Then open `https://<n8n-host>/webhook/pr-mining`. Adjust the value assumptions in the page or with URL
parameters such as `?rate=75&rework_h=2&sla_h=24&months=12`.

## Limitations

- "Rework" is inferred from events (change requests, pushes after review), not from code changes.
- PR size isn't modelled yet. It is the obvious next control variable, especially for the AI-review comparison.
- Commits carry a git name rather than a GitHub login, so they are attributed to the PR author.
