// Reads the value-case assumptions from the URL (?rate=60&rework_h=1.5&sla_h=24&months=12)
// and clamps them to sensible ranges, so the page can't be broken with odd input.
const q = $input.first().json.query || {};
const num = (v, def, min, max) => {
  const n = Number(v);
  return v === undefined || v === '' || !Number.isFinite(n) ? def : Math.min(Math.max(n, min), max);
};
return [{
  json: {
    rate: num(q.rate, 60, 0, 1000),        // € per developer hour
    rework_h: num(q.rework_h, 1.5, 0, 40), // developer hours per rework round (author + reviewer)
    sla_h: num(q.sla_h, 24, 1, 720),       // target time to first response
    months: Math.round(num(q.months, 12, 1, 36)),
  },
}];
