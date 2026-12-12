// Builds the value dashboard (one HTML page) from the query results of the previous nodes.
const A = $('Read assumptions').first().json;
const v = $('Value case').first().json.v || {};
const rowsOf = (node, key) => $(node).all().map((i) => i.json).filter((r) => r[key] !== undefined && r[key] !== null);
const monthly = rowsOf('Monthly trend', 'month');
const dfg = rowsOf('Process map', 'source');
const stalled = rowsOf('Stalled PRs', 'case_id');
const meta = $('Data freshness').first().json;

// ---------- formatting helpers ----------
const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const num = (x) => (x === null || x === undefined || x === '' ? null : Number(x));
const thousands = (x) => String(Math.round(x)).replace(/\B(?=(\d{3})+(?!\d))/g, ',');
const days = (d) => {          // durations given in days -> "3.4 h" or "2.1 d"
  d = num(d);
  if (d === null || Number.isNaN(d)) return '–';
  const h = d * 24;
  if (h < 48) return (h < 10 ? h.toFixed(1) : Math.round(h)) + ' h';
  return d.toFixed(1) + ' d';
};
const hours = (h) => { h = num(h); return h === null ? '–' : h < 48 ? h.toFixed(1) + ' h' : (h / 24).toFixed(1) + ' d'; };
const pct = (x) => (num(x) === null ? '–' : num(x).toFixed(0) + '%');
const eur = (x) => '€' + thousands(num(x) || 0);
const when = (t) => (t ? new Date(t).toISOString().replace('T', ' ').slice(0, 16) + ' UTC' : '–');

// ---------- value levers ----------
const merged = num(v.human_merged) || 0;
const reworkShare = num(v.rework_share_pct) || 0;
const reworkedPrs = merged * reworkShare / 100;
const roundsPerReworkedPr = reworkedPrs ? (num(v.rework_rounds_total) || 0) / reworkedPrs : 0;
const ftrGainPts = 10;                                        // scenario: first-time-right +10 points
const avoidedRounds = merged * ftrGainPts / 100 * roundsPerReworkedPr;
const avoidedHours = avoidedRounds * A.rework_h;
const leadRatio = num(v.median_lead_days_ftr) ? num(v.median_lead_days_rework) / num(v.median_lead_days_ftr) : null;

// ---------- process map (Mermaid) ----------
const acts = [...new Set(dfg.flatMap((e) => [e.source, e.target]))];
const nodeId = (a) => 'n' + acts.indexOf(a);
const maxCases = Math.max(1, ...dfg.map((e) => num(e.cases)));
let mermaid = 'flowchart TD\n';
for (const a of acts) mermaid += `  ${nodeId(a)}["${a.replace(/"/g, "'")}"]\n`;
dfg.forEach((e) => { mermaid += `  ${nodeId(e.source)} -->|"${e.cases} PRs · ${hours(e.median_hours)}"| ${nodeId(e.target)}\n`; });
dfg.forEach((e, i) => { mermaid += `  linkStyle ${i} stroke-width:${(1 + 5 * num(e.cases) / maxCases).toFixed(1)}px\n`; });
mermaid += '  classDef ai fill:#ede9fe,stroke:#7c3aed,color:#3b0764\n';
mermaid += '  classDef rework fill:#fee2e2,stroke:#dc2626,color:#7f1d1d\n';
mermaid += '  classDef endpoint fill:#dcfce7,stroke:#16a34a,color:#14532d\n';
const cls = (name, list) => { const ids = acts.filter((a) => list.includes(a)).map(nodeId); if (ids.length) mermaid += `  class ${ids.join(',')} ${name}\n`; };
cls('ai', ['Request AI review', 'AI review']);
cls('rework', ['Request changes', 'Force-push branch']);
cls('endpoint', ['Open pull request', 'Merge', 'Close without merge']);

// ---------- chart data ----------
const chart = {
  labels: monthly.map((m) => m.month),
  human: monthly.map((m) => num(m.human_merged)),
  bot: monthly.map((m) => num(m.bot_merged)),
  lead: monthly.map((m) => (num(m.median_lead_days) === null ? null : +(num(m.median_lead_days) * 24).toFixed(1))),
  rework: monthly.map((m) => num(m.rework_share_pct)),
};

// ---------- stalled PRs ----------
const stalledRows = stalled.length
  ? stalled.map((s) => `<tr><td><a href="${esc(s.html_url)}" target="_blank">${esc(s.case_id)}</a></td><td>${esc(s.title)}</td><td>${esc(s.reason)}</td><td>${esc(s.last_activity)}</td><td class="r">${esc(s.idle_days)} d</td><td>${s.flagged_at ? when(s.flagged_at).slice(0, 10) : 'next run'}</td></tr>`).join('')
  : `<tr><td colspan="6" class="muted">No stalled pull requests right now. ${esc(meta.open_prs)} open PR(s) are all moving or still in draft.</td></tr>`;

const tile = (label, value, sub) => `<div class="tile"><div class="tl">${label}</div><div class="tv">${value}</div><div class="ts">${sub}</div></div>`;

const html = `<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>PR Process Mining – Value Dashboard</title>
<style>
  :root { --ink:#0f172a; --muted:#64748b; --line:#e2e8f0; --bg:#f8fafc; --card:#fff; --accent:#4f46e5; --good:#16a34a; --bad:#dc2626; }
  * { box-sizing:border-box } body { margin:0; font:15px/1.5 -apple-system,Segoe UI,Roboto,Helvetica,Arial,sans-serif; color:var(--ink); background:var(--bg) }
  header { background:#0f172a; color:#fff; padding:28px 32px } header h1 { margin:0 0 4px; font-size:24px } header p { margin:0; color:#cbd5e1 }
  main { max-width:1180px; margin:0 auto; padding:24px 20px 48px } h2 { font-size:18px; margin:32px 0 12px }
  .grid { display:grid; grid-template-columns:repeat(auto-fit,minmax(170px,1fr)); gap:12px }
  .tile, .card { background:var(--card); border:1px solid var(--line); border-radius:10px; padding:14px 16px }
  .tl { color:var(--muted); font-size:12px; text-transform:uppercase; letter-spacing:.04em } .tv { font-size:26px; font-weight:650; margin:2px 0 } .ts { color:var(--muted); font-size:13px }
  .levers { display:grid; grid-template-columns:repeat(auto-fit,minmax(330px,1fr)); gap:14px }
  .lever h3 { margin:0 0 6px; font-size:16px } .lever .big { font-size:22px; font-weight:650; color:var(--accent) } .lever p { margin:6px 0 } .tag { display:inline-block; font-size:11px; font-weight:600; padding:2px 8px; border-radius:99px; margin-bottom:6px }
  .hi { background:#fee2e2; color:#991b1b } .lo { background:#dcfce7; color:#166534 } .mid { background:#ede9fe; color:#5b21b6 } .gov { background:#fef3c7; color:#92400e }
  form { display:flex; flex-wrap:wrap; gap:12px; align-items:end; margin-top:8px } label { font-size:12px; color:var(--muted); display:flex; flex-direction:column }
  input { width:110px; padding:6px 8px; border:1px solid var(--line); border-radius:6px; font:inherit } button, .btn { background:var(--accent); color:#fff; border:0; border-radius:6px; padding:8px 14px; font:inherit; cursor:pointer; text-decoration:none }
  table { width:100%; border-collapse:collapse; background:#fff } th, td { text-align:left; padding:8px 10px; border-bottom:1px solid var(--line); vertical-align:top } th { font-size:12px; color:var(--muted); text-transform:uppercase } .r { text-align:right } .muted { color:var(--muted) }
  .map { overflow-x:auto; text-align:center } .note { font-size:13px; color:var(--muted) } a { color:var(--accent) }
</style></head><body>
<header>
  <h1>Pull-Request Process Mining &amp; Value Case</h1>
  <p>${esc(meta.repos)} · ${esc(meta.prs)} pull requests · ${thousands(num(meta.events))} events since ${esc(String(meta.since).slice(0, 10))} · last sync ${when(meta.last_sync)}</p>
</header>
<main>
  <h2>Process performance · human PRs merged in the last ${A.months} months</h2>
  <div class="grid">
    ${tile('PRs merged', thousands(merged), `+ ${esc(v.bot_merged)} bot PRs (dependencies)`)}
    ${tile('Median lead time', days(v.median_lead_days), `open → merge · bots: ${days(v.median_lead_days_bot)}`)}
    ${tile('Time to first response', days(v.median_ttfr_days), `median · ${pct(v.pct_meeting_sla)} within ${A.sla_h} h`)}
    ${tile('First-time-right', pct(v.first_time_right_pct), 'merged without rework')}
    ${tile('Rework rate', pct(v.rework_share_pct), `${esc(v.rework_rounds_total)} rework rounds`)}
    ${tile('AI-reviewed', pct(v.ai_reviewed_pct), `of PRs since ${esc(v.ai_review_since)}`)}
  </div>

  <h2>Value levers</h2>
  <div class="levers">
    <div class="card lever"><span class="tag hi">Biggest lever</span><h3>Rework drives lead time</h3>
      <div class="big">${leadRatio ? leadRatio.toFixed(0) + '× longer' : '–'}</div>
      <p>PRs that need rework take a median of <b>${days(v.median_lead_days_rework)}</b> to merge, against <b>${days(v.median_lead_days_ftr)}</b> for first-time-right PRs. ${pct(v.rework_share_pct)} of PRs go through at least one rework round.</p>
      <p>Rework effort: ${esc(v.rework_rounds_total)} rounds × ${A.rework_h} h × €${A.rate} = <b>${eur(v.rework_cost_eur)}</b> in ${A.months} months.
      Raising first-time-right by ${ftrGainPts} points would avoid about <b>${Math.round(avoidedRounds)} rework rounds</b> (≈ ${Math.round(avoidedHours)} developer hours, ${eur(avoidedHours * A.rate)}).</p>
      <p class="note">Typical levers: PR templates and checklists, running the CI checks and linters locally before opening the PR, smaller PRs.</p></div>
    <div class="card lever"><span class="tag lo">Not the bottleneck</span><h3>Waiting for a first response</h3>
      <div class="big">${pct(v.pct_meeting_sla)} within ${A.sla_h} h</div>
      <p>Waiting for the first reaction is <b>${pct(v.wait_share_pct)}</b> of total lead time. Even if every PR got its first response within ${A.sla_h} h, the median lead time would move from <b>${days(v.median_lead_days)}</b> to <b>${days(v.median_lead_days_if_sla)}</b>.</p>
      <p>Total waiting beyond ${A.sla_h} h: ${esc(v.excess_wait_days_total)} PR-days, concentrated in a few outliers, which the stalled-PR alert catches.</p></div>
    <div class="card lever"><span class="tag mid">Shift-left</span><h3>AI review catches issues before humans do</h3>
      <div class="big">${pct(v.ai_review_fix_pct)}</div>
      <p>of AI-reviewed PRs get fixes pushed <b>after the AI review and before any human reacts</b>, issues found earlier and cheaper.</p>
      <p class="note">AI-reviewed PRs show longer lead times (${days(v.median_lead_days_ai)} vs ${days(v.median_lead_days_no_ai)}) and more human rework (${pct(v.human_rework_share_ai_pct)} vs ${pct(v.human_rework_share_no_ai_pct)}). AI review is mostly requested for larger changes, so this is a selection effect, not evidence that AI review slows things down. A fair comparison needs PR size as a control.</p></div>
    <div class="card lever"><span class="tag gov">Governance</span><h3>Four-eyes principle</h3>
      <div class="big">${pct(v.merged_without_other_review_pct)}</div>
      <p>of human PRs were merged without a recorded comment or review by another person, mostly small maintainer changes. Worth an explicit policy decision rather than a default.</p></div>
  </div>
  <form method="get">
    <label>€ per dev hour<input name="rate" type="number" step="1" value="${A.rate}"></label>
    <label>Hours per rework round<input name="rework_h" type="number" step="0.5" value="${A.rework_h}"></label>
    <label>Response target (h)<input name="sla_h" type="number" step="1" value="${A.sla_h}"></label>
    <label>Period (months)<input name="months" type="number" step="1" value="${A.months}"></label>
    <button type="submit">Recalculate</button>
  </form>

  <h2>Process map · human PRs (top ${dfg.length} paths)</h2>
  <div class="card map"><pre class="mermaid">${esc(mermaid)}</pre>
  <p class="note">Edge labels: number of PRs taking that path · median time between the two steps. Purple = AI review, red = rework signals, green = start and end. Repeated steps are collapsed.</p></div>

  <h2>Trend · merged PRs per month</h2>
  <div class="card"><canvas id="trend" height="110"></canvas></div>

  <h2>Action · stalled pull requests</h2>
  <p class="note">Checked daily at 08:05 by the n8n workflow "PR Mining 2". Rules: no first response after 3 days, waiting for the author for 7 days after a change request, or no activity for 14 days. ${esc(meta.alerts_total)} alerts raised so far.</p>
  <table><thead><tr><th>PR</th><th>Title</th><th>Reason</th><th>Last step</th><th class="r">Idle</th><th>Flagged</th></tr></thead><tbody>${stalledRows}</tbody></table>

  <h2>Data</h2>
  <p><a class="btn" href="pr-mining-event-log">Download event log (CSV)</a></p>
  <p class="note">Event log: one row per activity with case ID (pull request), activity, timestamp, actor and attributes, ready for Celonis or PM4Py.
  Pipeline: GitHub REST API → n8n (hourly) → PostgreSQL (raw tables → SQL event log → KPI views) → this page, served by n8n.
  "First response" means the first comment, review, merge or close by someone other than the author (bots excluded). Lead time runs from opening to merge.</p>
</main>
<script src="https://cdn.jsdelivr.net/npm/chart.js@4.4.7/dist/chart.umd.min.js"></script>
<script>
  const d = ${JSON.stringify(chart)};
  new Chart(document.getElementById('trend'), {
    data: { labels: d.labels, datasets: [
      { type: 'bar', label: 'Human PRs merged', data: d.human, backgroundColor: '#4f46e5', stack: 's' },
      { type: 'bar', label: 'Bot PRs merged', data: d.bot, backgroundColor: '#c7d2fe', stack: 's' },
      { type: 'line', label: 'Median lead time, human (h)', data: d.lead, borderColor: '#dc2626', yAxisID: 'y2', tension: .3 },
    ] },
    options: { scales: { y: { stacked: true, title: { display: true, text: 'PRs' } }, x: { stacked: true },
      y2: { position: 'right', grid: { display: false }, title: { display: true, text: 'hours' } } } },
  });
</script>
<script type="module">
  import mermaid from 'https://cdn.jsdelivr.net/npm/mermaid@11/dist/mermaid.esm.min.mjs';
  mermaid.initialize({ startOnLoad: true, theme: 'neutral', flowchart: { curve: 'basis' } });
</script>
</body></html>`;

return [{ json: { html } }];
