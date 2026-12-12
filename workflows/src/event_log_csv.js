// Turns the event log into a CSV file (case ID, activity, timestamp + attributes),
// ready to upload to Celonis or to load with PM4Py.
const cols = ['case_id', 'activity', 'timestamp', 'actor', 'actor_role',
              'pr_type', 'pr_author', 'pr_title', 'pr_outcome'];
const cell = (v) => {
  const s = String(v ?? '');
  return /[",\n\r]/.test(s) ? '"' + s.replace(/"/g, '""') + '"' : s;
};
const rows = $input.all().map((i) => i.json).filter((r) => r.case_id);
const csv = [cols.join(','), ...rows.map((r) => cols.map((c) => cell(r[c])).join(','))].join('\n');
return [{ json: { csv, rows: rows.length } }];
