-- =============================================================================
-- Top 20 most expensive query jobs (on-demand and BigQuery Editions)
-- =============================================================================
-- PURPOSE
--   Ranks every query job in one region over the analysis window by cost and returns
--   the 20 most expensive, with the user, project, runtime and the first 300
--   characters of the SQL. Use it to find the individual jobs driving your bill.
--
-- OUTPUT (20 rows)
--   job_id, project_id     - the job and the project it ran in.
--   user_email             - who ran it. A service account usually means a scheduled
--                            job, pipeline or BI tool; a person usually means ad hoc.
--   creation_time          - when the job was created.
--   billing_model          - ON_DEMAND when reservation_id is NULL, otherwise EDITIONS.
--   reservation_id         - the reservation the job ran on; NULL means on-demand.
--   failed                 - TRUE if the job errored (see HOW IT WORKS).
--   runtime_s              - wall-clock runtime in seconds.
--   est_cost_usd           - cost under the job's own billing model: on_demand_usd
--                            for ON_DEMAND jobs, est_slot_usd for EDITIONS jobs.
--   tib_billed             - TiB billed (what on-demand charges for).
--   on_demand_usd          - tib_billed * tib_rate.
--   slot_hours             - slot-hours the job used.
--   est_slot_usd           - slot_hours * slot_hour_rate.
--   query_preview          - first 300 characters of the SQL.
--
-- HOW TO USE
--   1. Run in the BigQuery console, or:
--        bq query --use_legacy_sql=false --project_id=MY_PROJECT < this_file.sql
--      Needs bigquery.jobs.listAll on the project (roles/bigquery.resourceViewer).
--      Without it you only see your own jobs and the results will be too low.
--
--   2. RATES: set the two price DECLAREs at the top to your actual prices.
--        tib_rate       - on-demand price per TiB. The default 6.25 is for US/EU
--                         regions, list price as of December 2026.
--        slot_hour_rate - price per slot-hour for your edition and region. The
--                         default 0.04 is Standard pay-as-you-go in US/EU
--                         regions. CHANGE IT if you run Enterprise or Enterprise
--                         Plus, or have discounted rates (CUDs, slot commitments).
--      Prices vary by edition and region; confirm against current pricing.
--
--   3. RANKING: the default 'BILLED' ranks each job by est_cost_usd, the cost under
--      its own billing model. Set rank_by to 'ON_DEMAND' (bytes billed) or 'SLOTS'
--      (slot-hours) to rank every job one way, for example to compare models.
--
--   4. REGION: replace `region-us` in the FROM clause with the region your jobs run
--      in (region-eu, region-us-central1, region-europe-west1, ...). INFORMATION_SCHEMA
--      only returns jobs from that one region. For several regions, run once per region.
--
--   5. PROJECT: by default the project the query runs in is analyzed. To analyze
--      another project, prefix the view, for example:
--        `my-project`.`region-us`.INFORMATION_SCHEMA.JOBS_BY_PROJECT
--
--   6. WINDOW: change lookback_days (up to 180 days of history). Longer windows scan
--      more of the view; check the dry-run estimate first.
--
-- HOW IT WORKS
--   Reads JOBS_BY_PROJECT for completed QUERY jobs in the window. tib_billed comes
--   from total_bytes_billed and slot_hours from total_slot_ms. SCRIPT parent jobs are
--   excluded so child jobs are not double counted. The COALESCE in that filter keeps
--   jobs with a NULL statement_type (typically queries that failed before BigQuery
--   classified them) on purpose. All statement types (SELECT, MERGE,
--   INSERT, CREATE TABLE AS SELECT, ...) are included. Failed jobs are kept on purpose:
--   they bill nothing on-demand but still use slots under Editions.
--
-- LIMITATIONS
--   billing_model assumes a NULL reservation_id means on-demand. When the list mixes
--   ON_DEMAND and EDITIONS jobs, est_cost_usd compares list-price estimates, not
--   invoice amounts.
--   est_slot_usd is a floor, not the bill: it uses the slots a job used, while the
--   autoscaler bills allocated slots in 50-slot steps with a 60 second minimum (unless
--   fluid scaling is enabled), and idle baseline or committed slots are not included.
--   on_demand_usd ignores the free 1 TiB per month and negotiated discounts. Storage,
--   BI Engine, streaming and Storage Read API costs are not included. These are
--   estimates for ranking where spend goes, not an invoice reconciliation.
-- =============================================================================

DECLARE lookback_days INT64 DEFAULT 30;
DECLARE tib_rate FLOAT64 DEFAULT 6.25;          -- on-demand price per TiB
DECLARE slot_hour_rate FLOAT64 DEFAULT 0.04;    -- Standard edition PAYG: change for your edition
DECLARE rank_by STRING DEFAULT 'BILLED';        -- or 'ON_DEMAND', 'SLOTS'

WITH jobs AS (
  SELECT
    job_id,
    project_id,
    user_email,
    creation_time,
    reservation_id,
    IF(reservation_id IS NULL, 'ON_DEMAND', 'EDITIONS') AS billing_model,
    IF(reservation_id IS NULL,
       IFNULL(total_bytes_billed, 0) / POW(1024, 4) * tib_rate,
       IFNULL(total_slot_ms, 0) / (1000 * 60 * 60) * slot_hour_rate) AS cost_usd,
    error_result IS NOT NULL AS failed,
    TIMESTAMP_DIFF(end_time, start_time, SECOND) AS runtime_s,
    IFNULL(total_bytes_billed, 0) / POW(1024, 4) AS tib_billed,
    IFNULL(total_slot_ms, 0) / (1000 * 60 * 60) AS slot_hours,
    LEFT(query, 300) AS query_preview
  FROM `region-us`.INFORMATION_SCHEMA.JOBS_BY_PROJECT
  WHERE creation_time >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL lookback_days DAY)
    AND job_type = 'QUERY'
    AND state = 'DONE'
    -- Parent rows of multi-statement scripts repeat their children's totals
    AND COALESCE(statement_type, '') != 'SCRIPT'  -- COALESCE keeps NULL statement types
)

SELECT
  job_id,
  project_id,
  user_email,
  creation_time,
  reservation_id,
  billing_model,
  failed,
  runtime_s,
  ROUND(cost_usd, 2) AS est_cost_usd,
  ROUND(tib_billed, 3) AS tib_billed,
  ROUND(tib_billed * tib_rate, 2) AS on_demand_usd,
  ROUND(slot_hours, 2) AS slot_hours,
  ROUND(slot_hours * slot_hour_rate, 2) AS est_slot_usd,
  query_preview
FROM jobs
ORDER BY CASE rank_by
    WHEN 'ON_DEMAND' THEN tib_billed
    WHEN 'SLOTS' THEN slot_hours
    ELSE cost_usd  -- 'BILLED': each job's own billing model
  END DESC
-- LIMIT only trims output; scan size is set by lookback_days and the columns read
LIMIT 20;
