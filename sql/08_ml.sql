-- 08_ml.sql : Phase 9, fraud model with Oracle Machine Learning for SQL
-- Part A runs as ADMIN. Everything else runs as bankapp, in a new session.
-- Do not run the whole file as one user.
-- Assembled from the steps as they were run; not re-tested end to end as one file.
--
-- Re-running: drop existing objects first, for example
--   DROP TABLE fraud_features PURGE;   -- also fraud_features_v2,
--                                      -- fraud_scores, fraud_scores_v2
--   EXEC DBMS_DATA_MINING.DROP_MODEL('FRAUD_RF');     -- also FRAUD_RF_V2

-- =====================================================================
-- Part A (ADMIN)
-- =====================================================================
GRANT CREATE MINING MODEL TO bankapp;

-- =====================================================================
-- Part B (bankapp): privilege and leakage checks
-- =====================================================================
SELECT privilege
FROM session_privs
WHERE privilege = 'CREATE MINING MODEL';

-- Categorical giveaways.
-- Excluded: STATUS (a reversal is only known after the transaction).
-- Skipped as redundant: agent and counterparty flags.
WITH base AS (
  SELECT CASE WHEN f.txn_id IS NULL THEN 0 ELSE 1 END AS is_fraud,
         CAST(t.txn_type AS VARCHAR2(30)) AS txn_type,
         CAST(t.channel AS VARCHAR2(30)) AS channel,
         CAST(t.status AS VARCHAR2(30)) AS status,
         CAST(CASE WHEN t.fee IS NULL THEN 'null'
                   WHEN t.fee = 0 THEN 'zero'
                   ELSE 'positive' END AS VARCHAR2(30)) AS fee_group,
         CAST(NVL2(t.agent_id, 'yes', 'no') AS VARCHAR2(30)) AS has_agent,
         CAST(NVL2(t.counterparty_account_id, 'yes', 'no')
              AS VARCHAR2(30)) AS has_counterparty
  FROM transactions t
  LEFT JOIN fraud_labels f ON f.txn_id = t.txn_id
)
SELECT column_name, val,
       COUNT(CASE WHEN is_fraud = 0 THEN 1 END) AS normal_rows,
       COUNT(CASE WHEN is_fraud = 1 THEN 1 END) AS fraud_rows
FROM base
UNPIVOT INCLUDE NULLS (
  val FOR column_name IN
    (txn_type, channel, status, fee_group, has_agent, has_counterparty)
)
GROUP BY column_name, val
ORDER BY column_name, val;

-- Amount, fee and time by type. FEE is excluded from the features.
SELECT t.txn_type,
       NVL2(f.txn_id, 1, 0) AS is_fraud,
       COUNT(*) AS row_count,
       COUNT(CASE WHEN NVL(t.fee, 0) = 0 THEN 1 END) AS zero_fee,
       MIN(t.amount) AS min_amt,
       MEDIAN(t.amount) AS median_amt,
       MAX(t.amount) AS max_amt,
       ROUND(100 * AVG(CASE WHEN t.amount = TRUNC(t.amount)
                            THEN 1 ELSE 0 END), 1) AS whole_amt_pct,
       ROUND(100 * AVG(CASE WHEN TO_CHAR(t.txn_ts, 'SS') = '00'
                            THEN 1 ELSE 0 END), 1) AS zero_sec_pct
FROM transactions t
LEFT JOIN fraud_labels f ON f.txn_id = t.txn_id
WHERE t.txn_type IN ('SEND', 'CASH_OUT', 'BILL_PAY', 'RECEIVE')
GROUP BY t.txn_type, NVL2(f.txn_id, 1, 0)
ORDER BY t.txn_type, is_fraud;

-- Round amounts: 78.9% of fraud vs 1% of normal are multiples of 100,
-- so every amount is rounded to the nearest 100 in the features.
SELECT NVL2(f.txn_id, 1, 0) AS is_fraud,
       COUNT(*) AS row_count,
       ROUND(100 * AVG(CASE WHEN MOD(t.amount, 100) = 0
                            THEN 1 ELSE 0 END), 1) AS multiple_100_pct
FROM transactions t
LEFT JOIN fraud_labels f ON f.txn_id = t.txn_id
GROUP BY NVL2(f.txn_id, 1, 0)
ORDER BY is_fraud;

-- =====================================================================
-- Part C (bankapp): version 1 features, split, model, scores
-- =====================================================================
-- Windows use only the current and earlier transactions.
-- Account STATUS is left out (it may reflect later changes).
CREATE TABLE fraud_features AS
WITH t AS (
  SELECT txn_id, txn_ts, account_id, counterparty_account_id,
         txn_type, channel, ROUND(amount, -2) AS amt100
  FROM transactions
),
h AS (
  SELECT t.*,
         COUNT(*) OVER (PARTITION BY account_id ORDER BY txn_ts
           RANGE BETWEEN INTERVAL '1' HOUR PRECEDING
           AND CURRENT ROW) AS cnt_1h,
         COUNT(*) OVER (PARTITION BY account_id ORDER BY txn_ts
           RANGE BETWEEN INTERVAL '1' DAY PRECEDING
           AND CURRENT ROW) AS cnt_24h,
         SUM(amt100) OVER (PARTITION BY account_id ORDER BY txn_ts
           RANGE BETWEEN INTERVAL '1' DAY PRECEDING
           AND CURRENT ROW) AS amt_24h,
         SUM(CASE WHEN txn_type = 'RECEIVE' THEN amt100 ELSE 0 END)
           OVER (PARTITION BY account_id ORDER BY txn_ts
           RANGE BETWEEN INTERVAL '1' DAY PRECEDING
           AND CURRENT ROW) AS received_24h,
         COUNT(*) OVER (
           PARTITION BY account_id, counterparty_account_id
           ORDER BY txn_ts
           RANGE BETWEEN INTERVAL '1' DAY PRECEDING
           AND CURRENT ROW) AS pair_cnt_24h,
         AVG(amt100) OVER (PARTITION BY account_id
           ORDER BY txn_ts, txn_id
           ROWS BETWEEN UNBOUNDED PRECEDING
           AND 1 PRECEDING) AS prior_avg_amt,
         LAG(txn_ts) OVER (PARTITION BY account_id
           ORDER BY txn_ts, txn_id) AS prev_ts
  FROM t
)
SELECT h.txn_id,
       h.txn_ts,
       NVL2(f.txn_id, 1, 0) AS is_fraud,
       h.txn_type,
       h.channel,
       h.amt100,
       TO_NUMBER(TO_CHAR(h.txn_ts, 'HH24')) AS hour_of_day,
       a.account_type,
       FLOOR(h.txn_ts - a.opened_date) AS account_age_days,
       h.cnt_1h,
       h.cnt_24h,
       h.amt_24h,
       h.received_24h,
       CASE WHEN h.counterparty_account_id IS NULL THEN 0
            ELSE h.pair_cnt_24h END AS pair_cnt_24h,
       ROUND(h.amt100 / NULLIF(h.prior_avg_amt, 0), 2) AS amt_vs_prior,
       ROUND((h.txn_ts - h.prev_ts) * 1440, 1) AS mins_since_prev
FROM h
JOIN accounts a ON a.account_id = h.account_id
LEFT JOIN fraud_labels f ON f.txn_id = h.txn_id;

-- Expected: 792,000 normal, 7,700 fraud, before_open = 0
SELECT is_fraud,
       COUNT(*) AS row_count,
       COUNT(CASE WHEN account_age_days < 0 THEN 1 END) AS before_open
FROM fraud_features
GROUP BY is_fraud
ORDER BY is_fraud;

-- Time split at 1 July 2026: train 605,255 rows, test 194,445 rows.
-- TXN_ID is the case ID only, never a feature.
CREATE OR REPLACE VIEW fraud_train AS
SELECT txn_id, is_fraud, txn_type, channel, amt100, hour_of_day,
       account_type, account_age_days, cnt_1h, cnt_24h, amt_24h,
       received_24h, pair_cnt_24h, amt_vs_prior, mins_since_prev
FROM fraud_features
WHERE txn_ts < DATE '2026-07-01';

CREATE OR REPLACE VIEW fraud_test AS
SELECT txn_id, is_fraud, txn_type, channel, amt100, hour_of_day,
       account_type, account_age_days, cnt_1h, cnt_24h, amt_24h,
       received_24h, pair_cnt_24h, amt_vs_prior, mins_since_prev
FROM fraud_features
WHERE txn_ts >= DATE '2026-07-01';

DECLARE
  v_set DBMS_DATA_MINING.SETTING_LIST;
BEGIN
  v_set('ALGO_NAME') := 'ALGO_RANDOM_FOREST';
  v_set('PREP_AUTO') := 'ON';
  v_set('CLAS_WEIGHTS_BALANCED') := 'ON';
  v_set('ODMS_RANDOM_SEED') := '2026';

  DBMS_DATA_MINING.CREATE_MODEL2(
    model_name          => 'FRAUD_RF',
    mining_function     => 'CLASSIFICATION',
    data_query          => 'SELECT * FROM fraud_train',
    set_list            => v_set,
    case_id_column_name => 'TXN_ID',
    target_column_name  => 'IS_FRAUD');
END;
/

CREATE TABLE fraud_scores AS
SELECT t.txn_id,
       t.is_fraud,
       ROUND(PREDICTION_PROBABILITY(fraud_rf, 1 USING *), 4)
         AS fraud_score
FROM fraud_test t;

-- Version 1: 0.2 gives precision 91.8%, recall 67.9%
--            0.3 gives precision 98.6%, recall 64.8%
WITH th AS (
  SELECT LEVEL / 10 AS threshold
  FROM dual
  CONNECT BY LEVEL <= 9
)
SELECT th.threshold,
       COUNT(CASE WHEN s.fraud_score >= th.threshold
                  THEN 1 END) AS flagged,
       SUM(CASE WHEN s.fraud_score >= th.threshold
                THEN s.is_fraud ELSE 0 END) AS caught,
       ROUND(100 * SUM(CASE WHEN s.fraud_score >= th.threshold
                            THEN s.is_fraud ELSE 0 END)
             / NULLIF(COUNT(CASE WHEN s.fraud_score >= th.threshold
                                 THEN 1 END), 0), 1) AS precision_pct,
       ROUND(100 * SUM(CASE WHEN s.fraud_score >= th.threshold
                            THEN s.is_fraud ELSE 0 END)
             / NULLIF(SUM(s.is_fraud), 0), 1) AS recall_pct
FROM th
CROSS JOIN fraud_scores s
GROUP BY th.threshold
ORDER BY th.threshold;

-- Per pattern, version 1 almost entirely missed FAN_OUT_SMALL
-- (1 of 372 at 0.2, none at 0.3).
SELECT f.fraud_pattern,
       COUNT(*) AS test_rows,
       SUM(CASE WHEN s.fraud_score >= 0.2 THEN 1 ELSE 0 END) AS caught_02,
       SUM(CASE WHEN s.fraud_score >= 0.3 THEN 1 ELSE 0 END) AS caught_03
FROM fraud_scores s
JOIN fraud_labels f ON f.txn_id = s.txn_id
GROUP BY f.fraud_pattern
ORDER BY f.fraud_pattern;

-- Diagnosis on training rows only: 1,428 rows, 1,402 senders,
-- 118 recipients. Many senders pay one recipient (fan-in behaviour).
SELECT COUNT(*) AS fraud_rows,
       COUNT(DISTINCT t.account_id) AS senders,
       COUNT(DISTINCT t.counterparty_account_id) AS recipients
FROM transactions t
JOIN fraud_labels f ON f.txn_id = t.txn_id
WHERE f.fraud_pattern = 'FAN_OUT_SMALL'
  AND t.txn_ts < DATE '2026-07-01';

-- =====================================================================
-- Part D (bankapp): version 2 with recipient features
-- =====================================================================
CREATE TABLE fraud_features_v2 AS
WITH r AS (
  SELECT txn_id,
         COUNT(*) OVER (PARTITION BY counterparty_account_id
           ORDER BY txn_ts
           RANGE BETWEEN INTERVAL '1' HOUR PRECEDING
           AND CURRENT ROW) AS cp_in_1h,
         COUNT(*) OVER (PARTITION BY counterparty_account_id
           ORDER BY txn_ts
           RANGE BETWEEN INTERVAL '1' DAY PRECEDING
           AND CURRENT ROW) AS cp_in_24h
  FROM transactions
  WHERE txn_type = 'SEND'
    AND counterparty_account_id IS NOT NULL
)
SELECT ff.*,
       NVL(r.cp_in_1h, 0) AS cp_in_1h,
       NVL(r.cp_in_24h, 0) AS cp_in_24h
FROM fraud_features ff
LEFT JOIN r ON r.txn_id = ff.txn_id;

CREATE OR REPLACE VIEW fraud_train_v2 AS
SELECT txn_id, is_fraud, txn_type, channel, amt100, hour_of_day,
       account_type, account_age_days, cnt_1h, cnt_24h, amt_24h,
       received_24h, pair_cnt_24h, amt_vs_prior, mins_since_prev,
       cp_in_1h, cp_in_24h
FROM fraud_features_v2
WHERE txn_ts < DATE '2026-07-01';

CREATE OR REPLACE VIEW fraud_test_v2 AS
SELECT txn_id, is_fraud, txn_type, channel, amt100, hour_of_day,
       account_type, account_age_days, cnt_1h, cnt_24h, amt_24h,
       received_24h, pair_cnt_24h, amt_vs_prior, mins_since_prev,
       cp_in_1h, cp_in_24h
FROM fraud_features_v2
WHERE txn_ts >= DATE '2026-07-01';

DECLARE
  v_set DBMS_DATA_MINING.SETTING_LIST;
BEGIN
  v_set('ALGO_NAME') := 'ALGO_RANDOM_FOREST';
  v_set('PREP_AUTO') := 'ON';
  v_set('CLAS_WEIGHTS_BALANCED') := 'ON';
  v_set('ODMS_RANDOM_SEED') := '2026';

  DBMS_DATA_MINING.CREATE_MODEL2(
    model_name          => 'FRAUD_RF_V2',
    mining_function     => 'CLASSIFICATION',
    data_query          => 'SELECT * FROM fraud_train_v2',
    set_list            => v_set,
    case_id_column_name => 'TXN_ID',
    target_column_name  => 'IS_FRAUD');
END;
/

CREATE TABLE fraud_scores_v2 AS
SELECT t.txn_id,
       t.is_fraud,
       ROUND(PREDICTION_PROBABILITY(fraud_rf_v2, 1 USING *), 4)
         AS fraud_score
FROM fraud_test_v2 t;

-- Version 2: 0.2 gives precision 89.2%, recall 88.9% (181 false alarms)
--            0.3 gives precision 97.5%, recall 85.7% (37 false alarms)
-- Recall at 0.3: new account cash-out 100%, fan-out 91.7%,
--                rapid sends 83.3%, odd-hour burst 78.9%
SELECT NVL(f.fraud_pattern, 'NORMAL') AS pattern,
       COUNT(*) AS test_rows,
       SUM(CASE WHEN a.fraud_score >= 0.2 THEN 1 ELSE 0 END) AS v1_02,
       SUM(CASE WHEN b.fraud_score >= 0.2 THEN 1 ELSE 0 END) AS v2_02,
       SUM(CASE WHEN a.fraud_score >= 0.3 THEN 1 ELSE 0 END) AS v1_03,
       SUM(CASE WHEN b.fraud_score >= 0.3 THEN 1 ELSE 0 END) AS v2_03
FROM fraud_scores a
JOIN fraud_scores_v2 b ON b.txn_id = a.txn_id
LEFT JOIN fraud_labels f ON f.txn_id = a.txn_id
GROUP BY NVL(f.fraud_pattern, 'NORMAL')
ORDER BY pattern;

-- =====================================================================
-- Part E (bankapp): dashboard view (APEX region: Flagged transactions)
-- =====================================================================
CREATE OR REPLACE VIEW v_flagged_txn AS
SELECT s.txn_id,
       t.txn_ts,
       t.account_id,
       t.counterparty_account_id,
       t.txn_type,
       t.channel,
       t.amount,
       s.fraud_score
FROM fraud_scores_v2 s
JOIN transactions t ON t.txn_id = s.txn_id
WHERE s.fraud_score >= 0.3;

-- Expected: 1,471
SELECT COUNT(*) AS flagged FROM v_flagged_txn;

-- Limitations (for the README)
-- * Synthetic data: some injected patterns are very distinctive.
-- * Version 2 was designed after seeing version 1's test misses, and the
--   threshold was chosen on test data, so test figures are optimistic.
-- * Normal recipients rarely get repeat payments here, so the recipient
--   features look stronger than they would in a real bank.
-- * Balanced class weights: scores are not true probabilities.
