-- =============================================================================
-- Top 20 most expensive query patterns (on-demand and BigQuery Editions)
-- =============================================================================
-- PURPOSE
--   Groups query jobs by BigQuery's normalized query hash and ranks the groups by
--   total cost. The hash ignores comments, literals and parameter values, so a
--   dashboard or scheduled query that runs thousands of times with different dates
--   rolls up into one row. Use it to find queries that are cheap per run but
--   expensive in total.
--
-- OUTPUT (20 rows)
--   query_hash             - BigQuery's precomputed normalized hash, or 'raw:' plus an
--                            MD5 of the SQL text when that hash is missing.
--   runs                   - number of jobs with this hash in the window.
--   failed_runs            - how many of those runs failed. They bill nothing
--                            on-demand but still use slots under Editions.
--   distinct_users         - number of users or service accounts that ran it.
--   last_run               - most recent creation_time.
--   billing_model          - ON_DEMAND, EDITIONS, or MIXED if runs used both.
--   est_cost_usd           - total cost, each run priced under its own billing model.
--   on_demand_usd          - total TiB billed * tib_rate.
--   on_demand_usd_per_run  - average on-demand cost of one run.
--   est_slot_usd           - total slot-hours * slot_hour_rate.
--   sample_query           - first 300 characters of one run's SQL.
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
--   3. RANKING: the default 'BILLED' ranks by est_cost_usd. Set rank_by to
--      'ON_DEMAND' or 'SLOTS' to rank every pattern one way.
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
--   Reads JOBS_BY_PROJECT for completed QUERY jobs in the window (state = 'DONE',
--   which includes failed and cancelled jobs), excluding SCRIPT parent jobs so child
--   jobs are not double counted, while the COALESCE in that filter keeps jobs with a
--   NULL statement_type (typically queries that failed before BigQuery classified
--   them) on purpose. Jobs are grouped by the hash BigQuery precomputes in
--   query_info.query_hashes.normalized_literals, which ignores literals and parameter
--   values, so runs that differ only in a date stay together. That hash is only set
--   for successful GoogleSQL queries that were not cache hits, so every other job
--   falls back to 'raw:' plus an MD5 of its SQL text instead of being dropped.
--
-- LIMITATIONS
--   Rows with a 'raw:' hash group by exact SQL text, so the same failing query with
--   different dates can appear as several rows. Cache hits also appear under 'raw:'
--   hashes, but they cost nothing and sort to the bottom. The normalized hash changes
--   when an underlying view changes, or when SELECT * picks up a new column, so one
--   logical query can appear as two rows after a schema change. Cost columns have the
--   same limits as top_expensive_jobs.sql: estimates at list price, and est_slot_usd is
--   a floor rather than the bill.
-- =============================================================================

DECLARE lookback_days INT64 DEFAULT 30;
DECLARE tib_rate FLOAT64 DEFAULT 6.25;
DECLARE slot_hour_rate FLOAT64 DEFAULT 0.04;    -- Standard edition PAYG: change for your edition
DECLARE rank_by STRING DEFAULT 'BILLED';        -- or 'ON_DEMAND', 'SLOTS'

WITH jobs AS (
  SELECT
    COALESCE(
      query_info.query_hashes.normalized_literals,
      CONCAT('raw:', TO_HEX(MD5(query)))
    ) AS query_hash,
    IF(reservation_id IS NULL, 'ON_DEMAND', 'EDITIONS') AS billing_model,
    IF(reservation_id IS NULL,
       IFNULL(total_bytes_billed, 0) / POW(1024, 4) * tib_rate,
       IFNULL(total_slot_ms, 0) / (1000 * 60 * 60) * slot_hour_rate) AS cost_usd,
    error_result IS NOT NULL AS failed,
    user_email,
    creation_time,
    IFNULL(total_bytes_billed, 0) / POW(1024, 4) AS tib_billed,
    IFNULL(total_slot_ms, 0) / (1000 * 60 * 60) AS slot_hours,
    query
  FROM `region-us`.INFORMATION_SCHEMA.JOBS_BY_PROJECT
  WHERE creation_time >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL lookback_days DAY)
    AND job_type = 'QUERY'
    AND state = 'DONE'
    AND COALESCE(statement_type, '') != 'SCRIPT'  -- COALESCE keeps NULL statement types
    -- No hash filter: failed, cached and legacy SQL jobs use the raw: fallback
)

SELECT
  query_hash,
  COUNT(*) AS runs,
  COUNTIF(failed) AS failed_runs,
  COUNT(DISTINCT user_email) AS distinct_users,
  MAX(creation_time) AS last_run,
  IF(COUNT(DISTINCT billing_model) > 1, 'MIXED', ANY_VALUE(billing_model)) AS billing_model,
  ROUND(SUM(cost_usd), 2) AS est_cost_usd,
  ROUND(SUM(tib_billed) * tib_rate, 2) AS on_demand_usd,
  ROUND(SUM(tib_billed) * tib_rate / COUNT(*), 4) AS on_demand_usd_per_run,
  ROUND(SUM(slot_hours) * slot_hour_rate, 2) AS est_slot_usd,
  LEFT(ANY_VALUE(query), 300) AS sample_query
FROM jobs
GROUP BY query_hash
ORDER BY CASE rank_by
    WHEN 'ON_DEMAND' THEN SUM(tib_billed)
    WHEN 'SLOTS' THEN SUM(slot_hours)
    ELSE SUM(cost_usd)  -- 'BILLED': each job's own billing model
  END DESC
-- LIMIT only trims output; scan size is set by lookback_days and the columns read
LIMIT 20;
