#!/usr/bin/env bash
# One-time backfill of pull-request history, run from a machine with an authenticated GitHub CLI.
# The hourly n8n sync keeps the data current afterwards (unauthenticated, within 60 requests/hour).
#
# Usage: scripts/backfill.sh <owner/repo> <ssh-target>
set -euo pipefail

REPO="${1:?usage: scripts/backfill.sh <owner/repo> <ssh-target>}"
SSH_TARGET="${2:?usage: scripts/backfill.sh <owner/repo> <ssh-target>}"
HERE="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$HERE/data/$(echo "$REPO" | tr / _)"
mkdir -p "$OUT/timeline"
export REPO OUT

echo "1/3 Pull requests of $REPO"
gh api --paginate "repos/$REPO/pulls?state=all&per_page=100" --jq '.[] | tojson' > "$OUT/prs.jsonl"
wc -l < "$OUT/prs.jsonl"

# Keep only the event types and fields the event log uses (same paths as the GitHub API).
JQ='.[] | select(.event | IN("committed","head_ref_force_pushed","review_requested","reviewed","commented","ready_for_review","convert_to_draft","reopened","merged","closed"))
    | {number: ($n | tonumber), ev: {event, id, sha, created_at, submitted_at, state,
        actor: {login: .actor.login}, user: {login: .user.login}, author: {name: .author.name},
        committer: {date: .committer.date}, requested_reviewer: {login: .requested_reviewer.login}}}
    | tojson'
export JQ

fetch_timeline() {
  local n="$1" f="$OUT/timeline/$1.jsonl"
  [ -s "$f.done" ] && return 0
  for attempt in 1 2 3; do
    if gh api --paginate "repos/$REPO/issues/$n/timeline?per_page=100" --jq "${JQ//\$n/\"$n\"}" > "$f.tmp"; then
      mv "$f.tmp" "$f"; echo ok > "$f.done"; return 0
    fi
    sleep $((attempt * 5))
  done
  echo "timeline for #$n failed" >&2; return 1
}
export -f fetch_timeline

echo "2/3 Timelines"
python -c "import json,sys; [print(json.loads(l)['number']) for l in sys.stdin]" < "$OUT/prs.jsonl" \
  | xargs -P 8 -I{} bash -c 'fetch_timeline {}'
cat "$OUT"/timeline/*.jsonl > "$OUT/timeline.jsonl"
wc -l < "$OUT/timeline.jsonl"

echo "3/3 Load into Postgres on $SSH_TARGET"
ssh -o BatchMode=yes "$SSH_TARGET" 'cat > /tmp/prs.jsonl' < "$OUT/prs.jsonl"
ssh -o BatchMode=yes "$SSH_TARGET" 'cat > /tmp/timeline.jsonl' < "$OUT/timeline.jsonl"
ssh -o BatchMode=yes "$SSH_TARGET" "bash -s" <<REMOTE
set -e
cd /opt/n8n
docker compose cp /tmp/prs.jsonl postgres:/tmp/prs.jsonl
docker compose cp /tmp/timeline.jsonl postgres:/tmp/timeline.jsonl
docker compose exec -T postgres psql -U procmining -d procmining -v ON_ERROR_STOP=1 -v repo="$REPO" <<'SQL'
CREATE TEMP TABLE s_pr (line text);
COPY s_pr FROM '/tmp/prs.jsonl' WITH (FORMAT csv, QUOTE E'\x01', DELIMITER E'\x02');
SELECT count(upsert_pr(:'repo', line::jsonb)) AS prs_loaded FROM s_pr;
CREATE TEMP TABLE s_ev (line text);
COPY s_ev FROM '/tmp/timeline.jsonl' WITH (FORMAT csv, QUOTE E'\x01', DELIMITER E'\x02');
SELECT count(add_timeline_event(:'repo', (line::jsonb->>'number')::int, line::jsonb->'ev')) AS new_events FROM s_ev;
UPDATE gh_pr SET timeline_synced_at = updated_at
 WHERE repo = :'repo' AND number IN (SELECT (line::jsonb->>'number')::int FROM s_pr);
INSERT INTO sync_run (source, prs_synced) SELECT 'backfill', count(*) FROM s_pr;
SQL
docker compose exec -T postgres rm -f /tmp/prs.jsonl /tmp/timeline.jsonl
rm -f /tmp/prs.jsonl /tmp/timeline.jsonl
REMOTE
echo "Backfill finished."
