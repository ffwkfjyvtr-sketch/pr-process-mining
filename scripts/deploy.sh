#!/usr/bin/env bash
# Deploys the SQL model and the n8n workflows to the server.
# Usage: scripts/deploy.sh <ssh-target>      e.g. scripts/deploy.sh root@my-server
set -euo pipefail
SSH_TARGET="${1:?usage: scripts/deploy.sh <ssh-target>}"
HERE="$(cd "$(dirname "$0")/.." && pwd)"
ssh_() { ssh -o BatchMode=yes "$SSH_TARGET" "$@"; }

echo "1/3 Build workflow JSON"
python "$HERE/scripts/build_workflows.py"

echo "2/3 Apply SQL (schema is idempotent, views are rebuilt)"
cat "$HERE/sql/01_schema.sql" "$HERE/sql/02_model.sql" \
  | ssh_ 'cd /opt/n8n && docker compose exec -T postgres psql -U procmining -d procmining -v ON_ERROR_STOP=1 -q' \
  && echo "SQL ok"

echo "3/3 Import and publish workflows"
ssh_ 'rm -rf /tmp/pr-mining && mkdir -p /tmp/pr-mining'
for f in "$HERE"/workflows/*.json; do
  ssh_ "cat > /tmp/pr-mining/$(basename "$f")" < "$f"
done
ssh_ 'bash -s' <<'REMOTE'
set -e
docker exec -u 0 n8n-n8n-1 rm -rf /tmp/pr-mining
docker cp /tmp/pr-mining n8n-n8n-1:/tmp/pr-mining
docker exec -u 0 n8n-n8n-1 chown -R node /tmp/pr-mining
docker exec n8n-n8n-1 n8n import:workflow --separate --input=/tmp/pr-mining 2>&1 | grep -v "license SDK"
for id in prMiningSync0001 prMiningStall001 prMiningDash0001; do
  docker exec n8n-n8n-1 n8n publish:workflow --id=$id 2>&1 | grep -v "license SDK" | head -1
done
docker exec -u 0 n8n-n8n-1 rm -rf /tmp/pr-mining
rm -rf /tmp/pr-mining
REMOTE
echo "Deployed."
