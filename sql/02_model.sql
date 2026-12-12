-- Pull-request process mining: data model (transform layer).
-- Raw GitHub data -> event log (case / activity / timestamp) -> case table -> KPIs.
-- Views hold no data, so the model is simply rebuilt on every deploy.

DROP VIEW IF EXISTS v_dfg, v_monthly, v_stalled, v_pr_case, v_event_log CASCADE;

-- ---------------------------------------------------------------------------
-- Event log: one row per activity. Case = pull request.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE VIEW v_event_log AS
WITH pr AS (
  SELECT *, is_bot(author) AS bot_pr FROM gh_pr
), ev AS (
  SELECT repo, number, 'Open pull request' AS activity, created_at AS ts, author AS actor, 1 AS ord
  FROM pr
  UNION ALL
  SELECT e.repo, e.number,
         CASE e.event
           WHEN 'committed'             THEN 'Push commit'
           WHEN 'head_ref_force_pushed' THEN 'Force-push branch'
           WHEN 'review_requested' THEN CASE WHEN is_bot(e.requested_reviewer) THEN 'Request AI review'
                                             ELSE 'Request review' END
           WHEN 'reviewed' THEN CASE
                                  WHEN is_bot(e.actor)                 THEN 'AI review'
                                  WHEN e.state = 'approved'            THEN 'Approve'
                                  WHEN e.state = 'changes_requested'   THEN 'Request changes'
                                  WHEN e.state = 'commented'           THEN 'Review comment'
                                END
           WHEN 'commented' THEN CASE WHEN is_bot(e.actor) THEN 'Bot comment' ELSE 'Comment' END
           WHEN 'ready_for_review'      THEN 'Mark ready for review'
           WHEN 'convert_to_draft'      THEN 'Convert to draft'
           WHEN 'reopened'              THEN 'Reopen'
           WHEN 'merged'                THEN 'Merge'
           WHEN 'closed' THEN CASE WHEN pr.merged_at IS NULL THEN 'Close without merge' END
         END,
         e.ts, e.actor,
         CASE WHEN e.event IN ('merged', 'closed') THEN 9 ELSE 5 END
  FROM gh_event e
  JOIN pr USING (repo, number)
  -- Commits made before the PR was opened are preparation, not part of the review process.
  WHERE NOT (e.event = 'committed' AND e.ts <= pr.created_at)
)
SELECT ev.repo,
       split_part(ev.repo, '/', 2) || '#' || ev.number AS case_id,
       ev.number                                        AS pr_number,
       ev.activity,
       ev.ts                                            AS event_time,
       ev.ord,
       ev.actor,
       CASE
         WHEN is_bot(ev.actor)                    THEN 'Bot'
         WHEN ev.activity = 'Push commit'         THEN 'Author'   -- commits carry a git name, not a login
         WHEN ev.actor = pr.author                THEN 'Author'
         ELSE 'Maintainer / reviewer'
       END                                              AS actor_role,
       CASE WHEN pr.bot_pr THEN 'Bot PR' ELSE 'Human PR' END AS pr_type,
       pr.author                                        AS pr_author,
       pr.title                                         AS pr_title,
       CASE WHEN pr.merged_at IS NOT NULL THEN 'Merged'
            WHEN pr.closed_at IS NOT NULL THEN 'Closed without merge'
            ELSE 'Open' END                             AS pr_outcome
FROM ev
JOIN pr USING (repo, number)
WHERE ev.activity IS NOT NULL;

-- ---------------------------------------------------------------------------
-- Case table: one row per pull request with throughput and rework measures.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE VIEW v_pr_case AS
WITH el AS (SELECT * FROM v_event_log),
resp AS (   -- first reaction by someone other than the author (comment, review, merge or close)
  SELECT repo, pr_number, min(event_time) AS first_response_at
  FROM el
  WHERE actor_role = 'Maintainer / reviewer'
    AND activity IN ('Comment', 'Review comment', 'Approve', 'Request changes', 'Merge', 'Close without merge')
  GROUP BY 1, 2
),
ai AS (     -- first automated (AI) review
  SELECT repo, pr_number, min(event_time) AS first_ai_review_at
  FROM el WHERE activity = 'AI review'
  GROUP BY 1, 2
),
last_ev AS (
  SELECT DISTINCT ON (repo, pr_number) repo, pr_number, activity AS last_activity, event_time AS last_activity_at
  FROM el ORDER BY repo, pr_number, event_time DESC, ord DESC
),
agg AS (
  SELECT el.repo, el.pr_number, r.first_response_at, ai.first_ai_review_at,
         -- fixes pushed after the AI review, before any human reviewer reacted
         count(*) FILTER (WHERE el.activity IN ('Push commit', 'Force-push branch')
                          AND el.event_time > ai.first_ai_review_at
                          AND (r.first_response_at IS NULL OR el.event_time < r.first_response_at)) AS pushes_after_ai_review_n,
         max(el.event_time) FILTER (WHERE el.activity = 'Mark ready for review'
                                    AND (r.first_response_at IS NULL OR el.event_time <= r.first_response_at)) AS ready_at,
         count(*) FILTER (WHERE el.activity = 'Request changes')                       AS changes_requested_n,
         count(*) FILTER (WHERE el.activity = 'Approve')                               AS approvals_n,
         count(*) FILTER (WHERE el.activity IN ('Comment', 'Review comment'))          AS comments_n,
         count(*) FILTER (WHERE el.activity IN ('Push commit', 'Force-push branch')
                          AND el.event_time > r.first_response_at)                     AS pushes_after_response_n,
         count(*) FILTER (WHERE el.actor_role = 'Maintainer / reviewer'
                          AND el.activity IN ('Comment', 'Review comment', 'Approve', 'Request changes')) AS reviewer_touches_n
  FROM el
  LEFT JOIN resp r USING (repo, pr_number)
  LEFT JOIN ai     USING (repo, pr_number)
  GROUP BY el.repo, el.pr_number, r.first_response_at, ai.first_ai_review_at
)
SELECT split_part(p.repo, '/', 2) || '#' || p.number AS case_id,
       p.repo, p.number, p.title, p.author, p.html_url, p.draft,
       CASE WHEN is_bot(p.author) THEN 'Bot PR' ELSE 'Human PR' END AS pr_type,
       CASE WHEN p.merged_at IS NOT NULL THEN 'Merged'
            WHEN p.closed_at IS NOT NULL THEN 'Closed without merge'
            ELSE 'Open' END AS outcome,
       p.created_at AS opened_at,
       greatest(p.created_at, coalesce(a.ready_at, p.created_at)) AS wait_start_at,
       a.first_response_at,
       coalesce(p.merged_at, p.closed_at) AS ended_at,
       extract(epoch FROM coalesce(p.merged_at, p.closed_at, now()) - p.created_at) / 3600 AS lead_time_h,
       extract(epoch FROM a.first_response_at
                          - greatest(p.created_at, coalesce(a.ready_at, p.created_at))) / 3600 AS time_to_first_response_h,
       a.changes_requested_n, a.approvals_n, a.comments_n, a.pushes_after_response_n,
       greatest(a.changes_requested_n, CASE WHEN a.pushes_after_response_n > 0 THEN 1 ELSE 0 END) AS rework_rounds,
       (a.reviewer_touches_n > 0) AS reviewed_by_other,
       a.first_ai_review_at,
       (a.first_ai_review_at IS NOT NULL) AS ai_reviewed,
       a.pushes_after_ai_review_n,
       l.last_activity, l.last_activity_at
FROM gh_pr p
JOIN agg a     ON a.repo = p.repo AND a.pr_number = p.number
JOIN last_ev l ON l.repo = p.repo AND l.pr_number = p.number;

-- ---------------------------------------------------------------------------
-- Stalled pull requests (the "action" rules). Open, not draft, opened by a human.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE VIEW v_stalled AS
SELECT c.*,
       CASE
         WHEN c.first_response_at IS NULL AND now() - c.wait_start_at > interval '3 days'
           THEN 'Waiting for first response > 3 days'
         WHEN c.last_activity = 'Request changes' AND now() - c.last_activity_at > interval '7 days'
           THEN 'Waiting for author after change request > 7 days'
         WHEN now() - c.last_activity_at > interval '14 days'
           THEN 'No activity for 14+ days'
       END AS reason
FROM v_pr_case c
WHERE c.outcome = 'Open' AND NOT c.draft AND c.pr_type = 'Human PR';

-- Flags newly stalled PRs and resolves alerts that no longer apply. Returns the new ones.
CREATE OR REPLACE FUNCTION flag_stalled_prs()
RETURNS TABLE (case_id text, title text, reason text, html_url text, days_since_activity numeric)
LANGUAGE plpgsql AS $$
BEGIN
  UPDATE stalled_alert a SET resolved_at = now()
  WHERE a.resolved_at IS NULL
    AND NOT EXISTS (SELECT 1 FROM v_stalled s
                    WHERE s.repo = a.repo AND s.number = a.number AND s.reason = a.reason);

  RETURN QUERY
  WITH ins AS (
    INSERT INTO stalled_alert (repo, number, reason)
    SELECT s.repo, s.number, s.reason FROM v_stalled s
    WHERE s.reason IS NOT NULL
    ON CONFLICT DO NOTHING
    RETURNING stalled_alert.repo, stalled_alert.number, stalled_alert.reason
  )
  SELECT s.case_id, s.title, i.reason, s.html_url,
         round((extract(epoch FROM now() - s.last_activity_at) / 86400)::numeric, 1)
  FROM ins i JOIN v_stalled s ON s.repo = i.repo AND s.number = i.number AND s.reason = i.reason;
END $$;

-- ---------------------------------------------------------------------------
-- Value case: where the time goes, and what the two biggest levers are worth.
-- Assumptions are parameters so they can be challenged in a value conversation.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION value_case(p_rate_eur numeric DEFAULT 60,
                                      p_rework_hours numeric DEFAULT 1.5,
                                      p_sla_hours numeric DEFAULT 24,
                                      p_months int DEFAULT 12)
RETURNS jsonb LANGUAGE sql STABLE AS $$
WITH h AS (
  SELECT *, coalesce(time_to_first_response_h, 0) AS ttfr
  FROM v_pr_case
  WHERE outcome = 'Merged' AND pr_type = 'Human PR'
    AND ended_at >= now() - make_interval(months => p_months)
), b AS (
  SELECT * FROM v_pr_case
  WHERE outcome = 'Merged' AND pr_type = 'Bot PR'
    AND ended_at >= now() - make_interval(months => p_months)
)
SELECT jsonb_build_object(
  'assumptions', jsonb_build_object('rate_eur', p_rate_eur, 'rework_hours', p_rework_hours,
                                    'sla_hours', p_sla_hours, 'months', p_months),
  'human_merged',            (SELECT count(*) FROM h),
  'bot_merged',              (SELECT count(*) FROM b),
  'median_lead_days',        (SELECT round((percentile_cont(0.5) WITHIN GROUP (ORDER BY lead_time_h) / 24)::numeric, 2) FROM h),
  'median_lead_days_bot',    (SELECT round((percentile_cont(0.5) WITHIN GROUP (ORDER BY lead_time_h) / 24)::numeric, 2) FROM b),
  'median_ttfr_days',        (SELECT round((percentile_cont(0.5) WITHIN GROUP (ORDER BY time_to_first_response_h) / 24)::numeric, 2)
                              FROM h WHERE time_to_first_response_h IS NOT NULL),
  'wait_share_pct',          (SELECT round((100 * sum(ttfr) / nullif(sum(lead_time_h), 0))::numeric, 1) FROM h),
  'pct_meeting_sla',         (SELECT round((100.0 * count(*) FILTER (WHERE ttfr <= p_sla_hours) / nullif(count(*), 0))::numeric, 1) FROM h),
  'excess_wait_days_total',  (SELECT round((sum(greatest(ttfr - p_sla_hours, 0)) / 24)::numeric, 0) FROM h),
  'median_lead_days_if_sla', (SELECT round((percentile_cont(0.5) WITHIN GROUP (ORDER BY lead_time_h - greatest(ttfr - p_sla_hours, 0)) / 24)::numeric, 2) FROM h),
  'rework_share_pct',        (SELECT round((100.0 * count(*) FILTER (WHERE rework_rounds > 0) / nullif(count(*), 0))::numeric, 1) FROM h),
  'first_time_right_pct',    (SELECT round((100.0 * count(*) FILTER (WHERE rework_rounds = 0) / nullif(count(*), 0))::numeric, 1) FROM h),
  'rework_rounds_total',     (SELECT sum(rework_rounds) FROM h),
  'rework_cost_eur',         (SELECT round(sum(rework_rounds) * p_rework_hours * p_rate_eur, 0) FROM h),
  'median_lead_days_rework', (SELECT round((percentile_cont(0.5) WITHIN GROUP (ORDER BY lead_time_h) / 24)::numeric, 2) FROM h WHERE rework_rounds > 0),
  'median_lead_days_ftr',    (SELECT round((percentile_cont(0.5) WITHIN GROUP (ORDER BY lead_time_h) / 24)::numeric, 2) FROM h WHERE rework_rounds = 0),
  'merged_without_other_review_pct',
                             (SELECT round((100.0 * count(*) FILTER (WHERE NOT reviewed_by_other) / nullif(count(*), 0))::numeric, 1) FROM h),
  -- AI review: compared only within the period since AI reviews started, so trends don't distort it
  'ai_review_since',         (SELECT min(first_ai_review_at)::date FROM v_pr_case),
  'ai_reviewed_pct',         (SELECT round((100.0 * count(*) FILTER (WHERE ai_reviewed) / nullif(count(*), 0))::numeric, 1)
                              FROM h WHERE opened_at >= (SELECT min(first_ai_review_at) FROM v_pr_case)),
  'ai_review_fix_pct',       (SELECT round((100.0 * count(*) FILTER (WHERE pushes_after_ai_review_n > 0) / nullif(count(*), 0))::numeric, 1)
                              FROM h WHERE ai_reviewed),
  'median_lead_days_ai',     (SELECT round((percentile_cont(0.5) WITHIN GROUP (ORDER BY lead_time_h) / 24)::numeric, 2)
                              FROM h WHERE ai_reviewed),
  'median_lead_days_no_ai',  (SELECT round((percentile_cont(0.5) WITHIN GROUP (ORDER BY lead_time_h) / 24)::numeric, 2)
                              FROM h WHERE NOT ai_reviewed AND opened_at >= (SELECT min(first_ai_review_at) FROM v_pr_case)),
  'human_rework_share_ai_pct',
                             (SELECT round((100.0 * count(*) FILTER (WHERE rework_rounds > 0) / nullif(count(*), 0))::numeric, 1)
                              FROM h WHERE ai_reviewed),
  'human_rework_share_no_ai_pct',
                             (SELECT round((100.0 * count(*) FILTER (WHERE rework_rounds > 0) / nullif(count(*), 0))::numeric, 1)
                              FROM h WHERE NOT ai_reviewed AND opened_at >= (SELECT min(first_ai_review_at) FROM v_pr_case))
)
$$;

-- ---------------------------------------------------------------------------
-- Monthly trend (by month the PR ended).
-- ---------------------------------------------------------------------------
CREATE OR REPLACE VIEW v_monthly AS
SELECT date_trunc('month', ended_at AT TIME ZONE 'Europe/Berlin')::date AS month,
       count(*) FILTER (WHERE pr_type = 'Human PR')                    AS human_merged,
       count(*) FILTER (WHERE pr_type = 'Bot PR')                      AS bot_merged,
       round((percentile_cont(0.5) WITHIN GROUP (ORDER BY lead_time_h)
              FILTER (WHERE pr_type = 'Human PR') / 24)::numeric, 2)  AS median_lead_days,
       round((percentile_cont(0.5) WITHIN GROUP (ORDER BY time_to_first_response_h)
              FILTER (WHERE pr_type = 'Human PR') / 24)::numeric, 2)  AS median_ttfr_days,
       round((100.0 * count(*) FILTER (WHERE pr_type = 'Human PR' AND rework_rounds > 0)
              / nullif(count(*) FILTER (WHERE pr_type = 'Human PR'), 0))::numeric, 1) AS rework_share_pct
FROM v_pr_case
WHERE outcome = 'Merged'
GROUP BY 1;

-- ---------------------------------------------------------------------------
-- Directly-follows graph (process map) for human PRs. Repeated activities are collapsed.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE VIEW v_dfg AS
WITH el AS (
  SELECT case_id, activity, event_time, ord,
         lag(activity) OVER (PARTITION BY case_id ORDER BY event_time, ord) AS prev
  FROM v_event_log WHERE pr_type = 'Human PR'
), collapsed AS (
  SELECT case_id, activity, event_time,
         lead(activity)   OVER w AS next_activity,
         lead(event_time) OVER w AS next_time
  FROM el WHERE prev IS DISTINCT FROM activity
  WINDOW w AS (PARTITION BY case_id ORDER BY event_time)
)
SELECT activity AS source, next_activity AS target,
       count(*) AS transitions,
       count(DISTINCT case_id) AS cases,
       round((percentile_cont(0.5) WITHIN GROUP (ORDER BY extract(epoch FROM next_time - event_time)) / 3600)::numeric, 1) AS median_hours
FROM collapsed
WHERE next_activity IS NOT NULL
GROUP BY 1, 2;
