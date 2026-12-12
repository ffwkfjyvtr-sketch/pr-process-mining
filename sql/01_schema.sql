-- Pull-request process mining: raw layer (GitHub data as extracted) and loader functions.
-- Both the one-time backfill and the hourly n8n sync go through the same functions,
-- so the event log is built by exactly one piece of logic.

CREATE TABLE IF NOT EXISTS gh_pr (
  repo               text        NOT NULL,
  number             int         NOT NULL,
  title              text,
  author             text,
  state              text,
  draft              boolean     NOT NULL DEFAULT false,
  created_at         timestamptz NOT NULL,
  updated_at         timestamptz NOT NULL,
  closed_at          timestamptz,
  merged_at          timestamptz,
  labels             text[],
  html_url           text,
  loaded_at          timestamptz NOT NULL DEFAULT now(),
  timeline_synced_at timestamptz,
  PRIMARY KEY (repo, number)
);

-- One row per relevant timeline event. Only the fields the event log needs are kept.
CREATE TABLE IF NOT EXISTS gh_event (
  repo               text        NOT NULL,
  number             int         NOT NULL,
  event_key          text        NOT NULL,   -- GitHub event id, or commit sha
  event              text        NOT NULL,
  ts                 timestamptz NOT NULL,
  actor              text,
  state              text,                   -- review state for "reviewed" events
  requested_reviewer text,
  loaded_at          timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (repo, number, event_key),
  FOREIGN KEY (repo, number) REFERENCES gh_pr (repo, number)
);
CREATE INDEX IF NOT EXISTS gh_event_ts ON gh_event (repo, number, ts);

CREATE TABLE IF NOT EXISTS sync_run (
  id           bigserial PRIMARY KEY,
  source       text        NOT NULL,          -- 'backfill' or 'n8n'
  finished_at  timestamptz NOT NULL DEFAULT now(),
  prs_synced   int
);

CREATE TABLE IF NOT EXISTS stalled_alert (
  id           bigserial PRIMARY KEY,
  repo         text        NOT NULL,
  number       int         NOT NULL,
  reason       text        NOT NULL,
  flagged_at   timestamptz NOT NULL DEFAULT now(),
  resolved_at  timestamptz
);
CREATE UNIQUE INDEX IF NOT EXISTS stalled_alert_open
  ON stalled_alert (repo, number, reason) WHERE resolved_at IS NULL;

-- Bots follow a different process (automated dependency updates), so they are a separate variant.
CREATE OR REPLACE FUNCTION is_bot(login text) RETURNS boolean
LANGUAGE sql IMMUTABLE AS $$
  SELECT login ILIKE '%[bot]' OR login IN ('Copilot', 'dependabot', 'renovate', 'github-actions')
$$;

-- Upsert one pull request from the GitHub "list pulls" JSON.
CREATE OR REPLACE FUNCTION upsert_pr(p_repo text, p jsonb) RETURNS int
LANGUAGE sql AS $$
  INSERT INTO gh_pr (repo, number, title, author, state, draft, created_at, updated_at,
                     closed_at, merged_at, labels, html_url)
  VALUES (p_repo,
          (p->>'number')::int,
          p->>'title',
          p->'user'->>'login',
          p->>'state',
          coalesce((p->>'draft')::boolean, false),
          (p->>'created_at')::timestamptz,
          (p->>'updated_at')::timestamptz,
          (p->>'closed_at')::timestamptz,
          (p->>'merged_at')::timestamptz,
          ARRAY(SELECT l->>'name' FROM jsonb_array_elements(coalesce(p->'labels', '[]'::jsonb)) l),
          p->>'html_url')
  ON CONFLICT (repo, number) DO UPDATE SET
    title = EXCLUDED.title, state = EXCLUDED.state, draft = EXCLUDED.draft,
    updated_at = EXCLUDED.updated_at, closed_at = EXCLUDED.closed_at,
    merged_at = EXCLUDED.merged_at, labels = EXCLUDED.labels, loaded_at = now()
  RETURNING number
$$;

-- Insert one event from the GitHub issue-timeline JSON. Irrelevant event types are ignored.
CREATE OR REPLACE FUNCTION add_timeline_event(p_repo text, p_number int, ev jsonb) RETURNS int
LANGUAGE sql AS $$
  INSERT INTO gh_event (repo, number, event_key, event, ts, actor, state, requested_reviewer)
  SELECT p_repo, p_number, k, ev->>'event', t::timestamptz,
         coalesce(ev->'actor'->>'login', ev->'user'->>'login', ev->'author'->>'name'),
         ev->>'state',
         ev->'requested_reviewer'->>'login'
  FROM (SELECT coalesce(ev->>'id', ev->>'sha') AS k,
               coalesce(ev->>'submitted_at', ev->>'created_at', ev->'committer'->>'date') AS t) x
  WHERE ev->>'event' IN ('committed', 'head_ref_force_pushed', 'review_requested', 'reviewed',
                         'commented', 'ready_for_review', 'convert_to_draft', 'reopened',
                         'merged', 'closed')
    AND k IS NOT NULL AND t IS NOT NULL
  ON CONFLICT DO NOTHING
  RETURNING 1
$$;

CREATE OR REPLACE FUNCTION mark_timeline_synced(p_repo text, p_number int) RETURNS int
LANGUAGE sql AS $$
  UPDATE gh_pr SET timeline_synced_at = updated_at
  WHERE repo = p_repo AND number = p_number
  RETURNING number
$$;
