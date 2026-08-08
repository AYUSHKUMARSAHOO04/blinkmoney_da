-- =====================================================================
-- BlinkMoney - Save Journey Funnel & Diagnostic SQL (Part D)
-- Target: PostgreSQL
-- Schema (as given): events(event_id text, user_id text, event_name text, event_ts timestamp, properties jsonb)
-- =====================================================================


-- =====================================================================
-- 0. Canonical stage order
-- =====================================================================
-- ASSUMPTION:
-- The assignment did not tell us the exact order of the events in the database.
-- So, I assumed the funnel order based on the order given in the assignment
-- (App Open → Mobile Verified → PAN Verified → ... → SIP Created → First Unit Credited).
-- I created this table to store that order in one place.
-- All the SQL queries use this table instead of writing the stage order again and again.

-- is_external_confirmation:
-- This column tells us whether an event is confirmed by an external system
-- (like the bank, NPCI, or AMC) instead of the user performing an action in the app.
-- External events can take a few minutes, hours, or even days to complete.
-- So, if a user is waiting at these stages, it does not always mean they have dropped off.
-- That's why these stages are handled differently in the analysis.
-- ---------------------------------------------------------------------

DROP TABLE IF EXISTS funnel_stage_order;
CREATE TEMP TABLE funnel_stage_order (
    stage_order              int PRIMARY KEY,
    event_name                text NOT NULL UNIQUE,
    is_external_confirmation  boolean NOT NULL DEFAULT false
);

INSERT INTO funnel_stage_order (stage_order, event_name, is_external_confirmation) VALUES
    (1,  'app_open',                     false),
    (2,  'mobile_verified',              false),
    (3,  'pan_verified',                 true),  
    (4,  'sip_amount_selected',          false),
    (5,  'bank_verified',                true),  
    (6,  'mandate_completed',            true),  
    (7,  'additional_details_saved',     false),
    (8,  'investment_consent_verified',  false),
    (9,  'sip_created',                  false),
    (10, 'first_unit_credited',          true);


-- =====================================================================
-- 1. FIRST-TOUCH per user per stage
-- =====================================================================
-- ASSUMPTION:
-- A user is considered to have reached a stage the first time they perform that event.
-- Some events happen many times for the same user.
-- For example, a user may change the SIP amount several times before continuing.
-- We should count that user only once in the funnel.
-- So, for each user and each event, we keep only the earliest timestamp using MIN(event_ts).
-- ---------------------------------------------------------------------

DROP TABLE IF EXISTS first_touch;
CREATE TEMP TABLE first_touch AS
SELECT e.user_id, e.event_name, MIN(e.event_ts) AS first_ts
FROM events e
JOIN funnel_stage_order f
    ON f.event_name = e.event_name
WHERE e.user_id IS NOT NULL 
GROUP BY e.user_id, e.event_name;

CREATE INDEX IF NOT EXISTS idx_first_touch_user ON first_touch (user_id);
CREATE INDEX IF NOT EXISTS idx_first_touch_event ON first_touch (event_name);


-- =====================================================================
-- 2. STAGE FUNNEL
-- =====================================================================
-- Creates the funnel summary.It counts how many unique users reached each stage.
-- ---------------------------------------------------------------------

DROP VIEW IF EXISTS stage_funnel;
CREATE VIEW stage_funnel AS
SELECT f.stage_order, f.event_name, f.is_external_confirmation,
    COUNT(DISTINCT ft.user_id) AS users_reached
FROM funnel_stage_order f
LEFT JOIN first_touch ft
    ON ft.event_name = f.event_name
GROUP BY f.stage_order, f.event_name, f.is_external_confirmation;

SELECT * FROM stage_funnel ORDER BY stage_order;


-- =====================================================================
-- 3. STEP CONVERSION
-- =====================================================================
-- Show step-by-step funnel with users per stage and step-over-step conversion.
-- ---------------------------------------------------------------------

DROP VIEW IF EXISTS step_conversion;
CREATE VIEW step_conversion AS
SELECT stage_order, event_name, is_external_confirmation, users_reached,
    LAG(users_reached) OVER (ORDER BY stage_order) AS users_prev_stage,
    users_reached - LAG(users_reached) OVER (ORDER BY stage_order) AS users_lost_vs_prev,
    ROUND(users_reached*100.0 / NULLIF(LAG(users_reached) OVER (ORDER BY stage_order), 0),2) 
    AS step_conversion_percentage
FROM stage_funnel;

SELECT * FROM step_conversion ORDER BY stage_order;


-- =====================================================================
-- 4. OVERALL CONVERSION
-- =====================================================================
-- Out of all users who opened the app, what percentage reached each stage.
-- ---------------------------------------------------------------------

SELECT stage_order, event_name, users_reached,
    ROUND(users_reached*100.0 / NULLIF(FIRST_VALUE(users_reached) OVER (ORDER BY stage_order), 0),2) 
    AS overall_conversion_percentage
FROM stage_funnel
ORDER BY stage_order;


-- =====================================================================
-- 5. MEDIAN COMPLETION TIME
-- =====================================================================
-- I consider a user as "completed" only if they reached the 'first_unit_credited' stage.
-- Completion time is the time between: App Open and First Unit Credited.
-- If a user did not reach the final stage,I don't include them in this calculation.
-- ---------------------------------------------------------------------

DROP TABLE IF EXISTS completed_user_span;
CREATE TEMP TABLE completed_user_span AS
SELECT ft_start.user_id, ft_start.first_ts AS start_ts, ft_end.first_ts AS end_ts,
    ft_end.first_ts - ft_start.first_ts AS completion_interval
FROM first_touch ft_start
JOIN first_touch ft_end
    ON ft_end.user_id = ft_start.user_id
WHERE ft_start.event_name = 'app_open'
  AND ft_end.event_name = 'first_unit_credited'
  AND ft_end.first_ts >= ft_start.first_ts;

SELECT COUNT(*) AS completed_users,
    PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY completion_interval) AS median_completion_time,
    PERCENTILE_CONT(0.9) WITHIN GROUP (ORDER BY completion_interval) AS p90_completion_time,
    MIN(completion_interval) AS fastest_completion,
    MAX(completion_interval) AS slowest_completion
FROM completed_user_span;


-- =====================================================================
-- 6. LARGEST DROP-OFF
-- =====================================================================
-- This query finds the funnel stage where the highest number of users dropped compared to the previous stage.
-- ---------------------------------------------------------------------

SELECT event_name AS drop_off_stage, users_prev_stage, users_reached AS users_remaining,
     users_lost_vs_prev * -1 AS users_lost, (100 - step_conversion_percentage) AS drop_off_percentage
FROM step_conversion
WHERE users_prev_stage IS NOT NULL
ORDER BY users_lost_vs_prev ASC
LIMIT 1;


-- =====================================================================
-- 7. USERS STUCK IN A STAGE
-- =================================================================
-- This query finds users who reached one stage but never reached the next stage.
-- For external stages like bank verification or mandate approval,
-- I do not immediately call the user "stuck" because those confirmations may take some time.
-- So I only report the counts and time spent,instead of assuming there is a problem.
-- ---------------------------------------------------------------------

DROP TABLE IF EXISTS dataset_now;
CREATE TEMP TABLE dataset_now AS
SELECT MAX(event_ts) AS now_ts FROM events;

WITH ranked_stages AS (
    SELECT f.stage_order, f.event_name, f.is_external_confirmation,
    LEAD(f.event_name) OVER (ORDER BY f.stage_order) AS next_event_name
    FROM funnel_stage_order f
),
stuck_users AS (
    SELECT rs.stage_order, rs.event_name AS reached_stage, rs.next_event_name AS did_not_reach_stage,
        rs.is_external_confirmation, ft.user_id, ft.first_ts AS reached_at,
        EXTRACT(EPOCH FROM ((SELECT now_ts FROM dataset_now)-ft.first_ts))/3600.0 AS hours_since_reached
    FROM ranked_stages rs
    JOIN first_touch ft
        ON ft.event_name = rs.event_name
    WHERE rs.next_event_name IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM first_touch ft2 WHERE ft2.user_id = ft.user_id
            AND ft2.event_name = rs.next_event_name)
)
SELECT stage_order, reached_stage, did_not_reach_stage, is_external_confirmation,
    COUNT(*) AS users_stuck, ROUND(AVG(hours_since_reached), 1) AS avg_hours_stuck,
    ROUND(PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY hours_since_reached), 1) AS median_hours_stuck
FROM stuck_users
GROUP BY stage_order, reached_stage, did_not_reach_stage, is_external_confirmation
ORDER BY stage_order;


-- =====================================================================
-- 8. EXTERNAL CONFIRMATION STAGES
-- =====================================================================
-- This query lists all funnel stages that are confirmed by external systems instead of direct user actions.
-- These stages may take time because another system (Bank, NPCI, AMC, etc.) sends the confirmation.
-- Therefore, delays at these stages should not always be treated as user drop-offs.
-- ---------------------------------------------------------------------

SELECT stage_order, event_name, is_external_confirmation
FROM funnel_stage_order
WHERE is_external_confirmation = true
ORDER BY stage_order;


-- =====================================================================
-- 9. DATA QUALITY CHECKS
-- =====================================================================

-- 9a. DUPLICATE event_id: Checks whether any event has been recorded more than once. 
-- Can lead to incorrect analysis and double counting.
-- ---------------------------------------------------------------------

SELECT event_id, COUNT(*) AS occurrences
FROM events
GROUP BY event_id
HAVING COUNT(*) > 1;

-- 9b. NULL user_id: Checks for events without a valid user ID. 
-- Such events cannot be linked to a user journey and should be excluded from funnel analysis.
-- ---------------------------------------------------------------------

SELECT COUNT(*) AS null_user_id_rows
FROM events
WHERE user_id IS NULL OR btrim(user_id) = '';

-- 9c. UNKNOWN event_name: Finds events that are not part of the defined funnel. 
-- This helps identify unrelated events, new events, or event naming issues.
-- ---------------------------------------------------------------------

SELECT event_name, COUNT(*) AS row_count, COUNT(DISTINCT user_id) AS user_count
FROM events e
WHERE NOT EXISTS (SELECT 1 FROM funnel_stage_order f WHERE f.event_name = e.event_name)
GROUP BY event_name
ORDER BY row_count DESC;

-- 9d. FUTURE-DATED EVENTS: Find events whose timestamp is in the future.
-- ---------------------------------------------------------------------

SELECT COUNT(*) AS future_dated_rows
FROM events, dataset_now
WHERE event_ts > dataset_now.now_ts;

-- 9e. OUT-OF-ORDER JOURNEY: Check whether users completed the funnel in the correct order.
-- ---------------------------------------------------------------------

SELECT ft_sip.user_id, ft_sip.first_ts AS sip_created_ts, ft_mandate.first_ts AS mandate_completed_ts
FROM first_touch ft_sip
JOIN first_touch ft_mandate
    ON ft_mandate.user_id = ft_sip.user_id
   AND ft_mandate.event_name = 'mandate_completed'
WHERE ft_sip.event_name = 'sip_created'
  AND ft_sip.first_ts < ft_mandate.first_ts;

-- 9f. HIGH REPEAT EVENT RATIO: Identifies events that occur many times for the same user. 
-- This helps distinguish normal repeated actions from possible duplicate event logging.
-- ---------------------------------------------------------------------

SELECT event_name, COUNT(*) AS total_rows, COUNT(DISTINCT user_id) AS distinct_users,
    ROUND(COUNT(*)::numeric / NULLIF(COUNT(DISTINCT user_id), 0), 2) AS rows_per_user
FROM events
GROUP BY event_name
ORDER BY rows_per_user DESC;

-- 9g. INVALID JSON PROPERTIES: Checks whether the properties column contains valid JSON objects. 
-- Invalid or missing JSON can affect downstream analytics.
-- ---------------------------------------------------------------------

SELECT event_name, COUNT(*) AS non_object_or_null_properties
FROM events
WHERE properties IS NULL OR jsonb_typeof(properties) <> 'object'
GROUP BY event_name;


-- =====================================================================
-- 10. VALIDATION QUERIES
-- =====================================================================

-- 10a. Validate EVENT COUNTS: 
-- Checks whether the event counts and distinct user counts match the profiling data provided 
-- in the assignment, ensuring the funnel mapping is correct.
-- ---------------------------------------------------------------------

SELECT event_name, COUNT(*) AS rows, COUNT(DISTINCT user_id) AS distinct_users
FROM events
GROUP BY event_name
ORDER BY distinct_users DESC;

-- 10b. Validate FUNNEL MONOTONICITY:
-- Checks that the number of users decreases or remains the same at each funnel stage, 
-- confirming the funnel follows the expected sequence.
-- ---------------------------------------------------------------------

SELECT stage_order, event_name, users_reached,
    LAG(users_reached) OVER (ORDER BY stage_order) AS prev_users_reached,
    users_reached <= LAG(users_reached) OVER (ORDER BY stage_order) AS is_monotonic
FROM stage_funnel
ORDER BY stage_order;

-- 10c. Validate COMPLETED USER COUNT:
-- Verifies that the number of completed users matches the number of users who reached the final funnel stage, 
-- ensuring the analysis is internally consistent.
-- ---------------------------------------------------------------------

SELECT
    (SELECT COUNT(*) FROM completed_user_span) AS completed_users_via_span,
    (SELECT users_reached FROM stage_funnel WHERE event_name = 'first_unit_credited') AS first_unit_credited_users,
    (SELECT COUNT(*) FROM completed_user_span)
      = (SELECT users_reached FROM stage_funnel WHERE event_name = 'first_unit_credited') AS counts_match;
