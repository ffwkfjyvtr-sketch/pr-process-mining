"""Generates the n8n workflow JSON files in workflows/ from readable Python + JS sources.

Run: python scripts/build_workflows.py
"""
import json
import pathlib
import uuid

ROOT = pathlib.Path(__file__).resolve().parent.parent
SRC = ROOT / "workflows" / "src"
OUT = ROOT / "workflows"

REPO = "eclipse-basyx/basyx-go-components"
PG = {"postgres": {"id": "pgProcMining0001", "name": "Postgres – process mining"}}
GH_HEADERS = {"parameters": [
    {"name": "Accept", "value": "application/vnd.github+json"},
    {"name": "X-GitHub-Api-Version", "value": "2022-11-28"},
]}


def nid(seed):
    return str(uuid.uuid5(uuid.NAMESPACE_URL, "pr-mining/" + seed))


def node(name, type_, version, pos, params, **extra):
    n = {"parameters": params, "id": nid(name), "name": name, "type": type_,
         "typeVersion": version, "position": list(pos)}
    n.update(extra)
    return n


def pg(name, pos, query, params_expr=None, once=False, always=False, batching=None):
    options = {}
    if params_expr:
        options["queryReplacement"] = params_expr
    if batching:
        options["queryBatching"] = batching
    extra = {"credentials": PG}
    if once:
        extra["executeOnce"] = True
    if always:
        extra["alwaysOutputData"] = True
    return node(name, "n8n-nodes-base.postgres", 2.9, pos,
                {"operation": "executeQuery", "query": query, "options": options}, **extra)


def sticky(name, pos, content, width=340, height=200, color=7):
    return node(name, "n8n-nodes-base.stickyNote", 1, pos,
                {"content": content, "width": width, "height": height, "color": color})


def code(name, pos, file):
    return node(name, "n8n-nodes-base.code", 2, pos,
                {"mode": "runOnceForAllItems", "language": "javaScript",
                 "jsCode": (SRC / file).read_text(encoding="utf-8")})


def link(*names):
    """Chain nodes main-output -> main-input."""
    c = {}
    for a, b in zip(names, names[1:]):
        c.setdefault(a, {"main": [[]]})["main"][0].append({"node": b, "type": "main", "index": 0})
    return c


def merge(*conns):
    out = {}
    for c in conns:
        for k, v in c.items():
            if k in out:
                for i, port in enumerate(v["main"]):
                    while len(out[k]["main"]) <= i:
                        out[k]["main"].append([])
                    out[k]["main"][i].extend(port)
            else:
                out[k] = json.loads(json.dumps(v))
    return out


def workflow(wid, name, nodes, connections, quiet=True):
    settings = {"executionOrder": "v1", "timezone": "Europe/Berlin", "saveManualExecutions": True}
    if quiet:  # don't store every successful run (they carry a lot of data); errors are kept
        settings["saveDataSuccessExecution"] = "none"
    return {"id": wid, "name": name, "active": False, "nodes": nodes,
            "connections": connections, "settings": settings, "pinData": {}}


# ---------------------------------------------------------------------------
# 1 · Sync GitHub -> Postgres (hourly)
# ---------------------------------------------------------------------------
sync_nodes = [
    sticky("Note: what this does", (-80, -300),
           "## PR Mining 1 · Extract\nEvery hour: fetch the 100 most recently updated pull requests, "
           "upsert them, then load the timeline of each changed PR into the raw tables.\n\n"
           "The SQL model (`v_event_log`, `v_pr_case`) turns the raw data into an event log. "
           "Max 25 PRs per run keeps it under GitHub's 60 requests/hour without a token.",
           width=520, height=200, color=4),
    node("Every hour", "n8n-nodes-base.scheduleTrigger", 1.2, (0, 0),
         {"rule": {"interval": [{"field": "hours", "hoursInterval": 1, "triggerAtMinute": 17}]}}),
    node("Run on demand", "n8n-nodes-base.executeWorkflowTrigger", 1.1, (0, 180), {"inputSource": "passthrough"}),
    node("Config", "n8n-nodes-base.set", 3.4, (220, 0),
         {"assignments": {"assignments": [
             {"id": nid("cfg-repo"), "name": "repo", "value": REPO, "type": "string"},
             {"id": nid("cfg-max"), "name": "max_prs_per_run", "value": 25, "type": "number"},
         ]}, "options": {}}),
    node("GitHub: recently updated PRs", "n8n-nodes-base.httpRequest", 4.2, (440, 0),
         {"url": "={{ 'https://api.github.com/repos/' + $json.repo + '/pulls' }}",
          "sendQuery": True,
          "queryParameters": {"parameters": [
              {"name": "state", "value": "all"}, {"name": "sort", "value": "updated"},
              {"name": "direction", "value": "desc"}, {"name": "per_page", "value": "100"}]},
          "sendHeaders": True, "headerParameters": GH_HEADERS, "options": {}}),
    pg("Upsert PRs", (660, 0), "SELECT upsert_pr($1, $2::jsonb) AS number;",
       "={{ [ $('Config').first().json.repo, JSON.stringify($json) ] }}", batching="transaction"),
    pg("PRs needing timeline sync", (880, 0),
       "SELECT number FROM gh_pr\nWHERE repo = $1\n  AND (timeline_synced_at IS NULL OR timeline_synced_at < updated_at)\n"
       "ORDER BY updated_at DESC\nLIMIT $2;",
       "={{ [ $('Config').first().json.repo, $('Config').first().json.max_prs_per_run ] }}", once=True),
    node("Loop over PRs", "n8n-nodes-base.splitInBatches", 3, (1100, 0), {"batchSize": 1, "options": {}}),
    node("GitHub: PR timeline", "n8n-nodes-base.httpRequest", 4.2, (1340, 120),
         {"url": "={{ 'https://api.github.com/repos/' + $('Config').first().json.repo + '/issues/' + $json.number + '/timeline' }}",
          "sendQuery": True, "queryParameters": {"parameters": [{"name": "per_page", "value": "100"}]},
          "sendHeaders": True, "headerParameters": GH_HEADERS,
          "options": {"pagination": {"pagination": {
              "paginationMode": "updateAParameterInEachRequest",
              "parameters": {"parameters": [{"type": "qs", "name": "page", "value": "={{ $pageCount + 1 }}"}]},
              "paginationCompleteWhen": "other",
              "completeExpression": "={{ $response.body.length < 100 }}",
              "limitPagesFetched": True, "maxRequests": 10}}}},
         alwaysOutputData=True),
    pg("Store timeline events", (1560, 120), "SELECT add_timeline_event($1, $2, $3::jsonb) AS added;",
       "={{ [ $('Config').first().json.repo, $('Loop over PRs').first().json.number, JSON.stringify($json) ] }}",
       batching="transaction"),
    pg("Mark PR synced", (1780, 120), "SELECT mark_timeline_synced($1, $2) AS number;",
       "={{ [ $('Config').first().json.repo, $('Loop over PRs').first().json.number ] }}", once=True),
    pg("Log sync run", (1340, -140),
       "INSERT INTO sync_run (source, prs_synced) VALUES ('n8n', $1) RETURNING id, prs_synced;",
       "={{ [ $('PRs needing timeline sync').all().length ] }}", once=True),
]
sync_conn = merge(
    link("Every hour", "Config", "GitHub: recently updated PRs", "Upsert PRs", "PRs needing timeline sync", "Loop over PRs"),
    link("Run on demand", "Config"),
    {"Loop over PRs": {"main": [[{"node": "Log sync run", "type": "main", "index": 0}],
                                [{"node": "GitHub: PR timeline", "type": "main", "index": 0}]]}},
    link("GitHub: PR timeline", "Store timeline events", "Mark PR synced", "Loop over PRs"),
)

# ---------------------------------------------------------------------------
# 2 · Flag stalled PRs (daily)
# ---------------------------------------------------------------------------
stall_nodes = [
    sticky("Note: what this does", (-80, -280),
           "## PR Mining 2 · Act\nEvery morning: apply the stall rules from `v_stalled` and record new alerts "
           "(and resolve old ones) in `stalled_alert`.\n\nRules: no first response after 3 days · waiting for the "
           "author 7 days after a change request · no activity for 14 days. Open, non-draft, human PRs only.",
           width=520, height=190, color=4),
    node("Every day 08:05", "n8n-nodes-base.scheduleTrigger", 1.2, (0, 0),
         {"rule": {"interval": [{"field": "days", "triggerAtHour": 8, "triggerAtMinute": 5}]}}),
    node("Run on demand", "n8n-nodes-base.executeWorkflowTrigger", 1.1, (0, 180), {"inputSource": "passthrough"}),
    pg("Flag stalled PRs", (240, 0), "SELECT * FROM flag_stalled_prs();", once=True, always=True),
    node("Any newly stalled?", "n8n-nodes-base.if", 2.2, (480, 0),
         {"conditions": {"options": {"caseSensitive": True, "leftValue": "", "typeValidation": "loose", "version": 2},
                         "conditions": [{"id": nid("if-stalled"), "leftValue": "={{ $json.case_id }}", "rightValue": "",
                                         "operator": {"type": "string", "operation": "exists", "singleValue": True}}],
                         "combinator": "and"},
          "options": {}}),
    node("Notify (add Email / Telegram here)", "n8n-nodes-base.noOp", 1, (740, -100), {}),
    node("Nothing new", "n8n-nodes-base.noOp", 1, (740, 100), {}),
    sticky("Note: notification", (660, -300),
           "### Plug in a channel\nReplace the *Notify* node with an Email, Telegram or Slack node. "
           "Each item has `case_id`, `title`, `reason`, `html_url` and `days_since_activity`.",
           width=320, height=170, color=5),
]
stall_conn = merge(
    link("Every day 08:05", "Flag stalled PRs", "Any newly stalled?"),
    link("Run on demand", "Flag stalled PRs"),
    {"Any newly stalled?": {"main": [[{"node": "Notify (add Email / Telegram here)", "type": "main", "index": 0}],
                                     [{"node": "Nothing new", "type": "main", "index": 0}]]}},
)

# ---------------------------------------------------------------------------
# 3 · Value dashboard + event-log export (webhooks)
# ---------------------------------------------------------------------------
html_headers = {"responseHeaders": {"entries": [{"name": "Content-Type", "value": "text/html; charset=utf-8"},
                                                {"name": "Cache-Control", "value": "no-store"}]}}
csv_headers = {"responseHeaders": {"entries": [
    {"name": "Content-Type", "value": "text/csv; charset=utf-8"},
    {"name": "Content-Disposition", "value": "attachment; filename=\"pr_event_log.csv\""}]}}

dash_nodes = [
    sticky("Note: what this does", (-80, -300),
           "## PR Mining 3 · Analyse\n`GET /webhook/pr-mining` builds the value dashboard from the SQL model: "
           "KPIs, value levers (assumptions adjustable in the page), process map, trend and stalled PRs.\n\n"
           "`GET /webhook/pr-mining-event-log` downloads the event log as CSV for Celonis or PM4Py.",
           width=560, height=190, color=4),
    node("GET /pr-mining", "n8n-nodes-base.webhook", 2, (0, 0),
         {"httpMethod": "GET", "path": "pr-mining", "responseMode": "responseNode", "options": {}},
         webhookId=nid("wh-dashboard")),
    code("Read assumptions", (220, 0), "read_assumptions.js"),
    pg("Value case", (440, 0), "SELECT value_case($1::numeric, $2::numeric, $3::numeric, $4::int) AS v;",
       "={{ [ $json.rate, $json.rework_h, $json.sla_h, $json.months ] }}", once=True),
    pg("Monthly trend", (660, 0),
       "SELECT to_char(month, 'YYYY-MM') AS month, human_merged, bot_merged,\n       median_lead_days, median_ttfr_days, rework_share_pct\n"
       "FROM v_monthly\nWHERE month >= (date_trunc('month', now()) - interval '17 months')::date\nORDER BY month;",
       once=True, always=True),
    pg("Process map", (880, 0),
       "SELECT source, target, transitions, cases, median_hours\nFROM v_dfg\nORDER BY cases DESC\nLIMIT 22;",
       once=True, always=True),
    pg("Stalled PRs", (1100, 0),
       "SELECT s.case_id, s.title, s.html_url, s.reason, s.last_activity,\n"
       "       round((extract(epoch FROM now() - s.last_activity_at) / 86400)::numeric, 1) AS idle_days,\n"
       "       a.flagged_at\nFROM v_stalled s\nLEFT JOIN stalled_alert a\n"
       "  ON a.repo = s.repo AND a.number = s.number AND a.reason = s.reason AND a.resolved_at IS NULL\n"
       "WHERE s.reason IS NOT NULL\nORDER BY idle_days DESC;",
       once=True, always=True),
    pg("Data freshness", (1320, 0),
       "SELECT (SELECT count(*) FROM gh_pr) AS prs,\n       (SELECT count(*) FROM v_event_log) AS events,\n"
       "       (SELECT max(loaded_at) FROM gh_pr) AS last_sync,\n       (SELECT min(created_at)::date FROM gh_pr) AS since,\n"
       "       (SELECT count(*) FROM v_pr_case WHERE outcome = 'Open') AS open_prs,\n"
       "       (SELECT count(*) FROM stalled_alert) AS alerts_total,\n"
       "       (SELECT string_agg(DISTINCT repo, ', ') FROM gh_pr) AS repos;",
       once=True),
    code("Build dashboard page", (1540, 0), "build_dashboard.js"),
    node("Respond with page", "n8n-nodes-base.respondToWebhook", 1.1, (1760, 0),
         {"respondWith": "text", "responseBody": "={{ $json.html }}", "options": html_headers}),

    node("GET /pr-mining-event-log", "n8n-nodes-base.webhook", 2, (0, 260),
         {"httpMethod": "GET", "path": "pr-mining-event-log", "responseMode": "responseNode", "options": {}},
         webhookId=nid("wh-eventlog")),
    pg("Event log", (240, 260),
       "SELECT case_id, activity,\n       to_char(event_time AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"') AS timestamp,\n"
       "       actor, actor_role, pr_type, pr_author, pr_title, pr_outcome\n"
       "FROM v_event_log\nORDER BY pr_number, event_time, ord;", once=True),
    code("Convert to CSV", (480, 260), "event_log_csv.js"),
    node("Respond with CSV", "n8n-nodes-base.respondToWebhook", 1.1, (720, 260),
         {"respondWith": "text", "responseBody": "={{ $json.csv }}", "options": csv_headers}),
]
dash_conn = merge(
    link("GET /pr-mining", "Read assumptions", "Value case", "Monthly trend", "Process map", "Stalled PRs",
         "Data freshness", "Build dashboard page", "Respond with page"),
    link("GET /pr-mining-event-log", "Event log", "Convert to CSV", "Respond with CSV"),
)

WORKFLOWS = {
    "1_sync_github_to_postgres.json": workflow("prMiningSync0001", "PR Mining 1 – Sync GitHub → Postgres (hourly)", sync_nodes, sync_conn),
    "2_flag_stalled_prs.json": workflow("prMiningStall001", "PR Mining 2 – Flag stalled PRs (daily)", stall_nodes, stall_conn, quiet=False),
    "3_value_dashboard.json": workflow("prMiningDash0001", "PR Mining 3 – Value dashboard & event-log export", dash_nodes, dash_conn),
}

if __name__ == "__main__":
    for fname, wf in WORKFLOWS.items():
        (OUT / fname).write_text(json.dumps(wf, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        print("wrote", fname, len(wf["nodes"]), "nodes")
