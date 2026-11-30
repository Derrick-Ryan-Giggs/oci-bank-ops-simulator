-- =====================================================================
-- 06_analytics.sql
-- Phase 6: the analytics layer. Materialized views for fast reporting, plus
-- regular views and queries that use window functions.
-- Run as BANKAPP in Database Actions > SQL with "Run Script" (F5).
-- Run the numbered blocks one at a time.
--
-- Simplification to remember: each transaction row is one account's own view of
-- an event. A SEND from account A to B has no matching RECEIVE row for B, so
-- system-wide totals do not reconcile across accounts, and running balances are
-- illustrative (the generator did not model balances, so they can go negative).
-- =====================================================================

-- ---------- 1. Materialized views (complete refresh, on demand) ----------

-- Daily volume by transaction type (about 4,000 rows)
CREATE MATERIALIZED VIEW mv_daily_volume
BUILD IMMEDIATE REFRESH COMPLETE ON DEMAND
AS
SELECT TRUNC(t.txn_ts)                                        AS txn_date,
       t.txn_type,
       COUNT(*)                                               AS txn_count,
       SUM(t.amount)                                          AS total_amount,
       SUM(t.fee)                                             AS total_fees,
       SUM(CASE WHEN t.status <> 'SUCCESS' THEN 1 ELSE 0 END) AS failed_or_reversed_count
FROM   transactions t
GROUP  BY TRUNC(t.txn_ts), t.txn_type;

-- Successful activity by county and month (about 1,000 rows)
CREATE MATERIALIZED VIEW mv_county_monthly
BUILD IMMEDIATE REFRESH COMPLETE ON DEMAND
AS
SELECT TRUNC(t.txn_ts, 'MM')        AS txn_month,
       c.county,
       COUNT(*)                     AS txn_count,
       SUM(t.amount)                AS total_amount,
       COUNT(DISTINCT t.account_id) AS active_accounts
FROM   transactions t
JOIN   accounts  a ON a.account_id  = t.account_id
JOIN   customers c ON c.customer_id = a.customer_id
WHERE  t.status = 'SUCCESS'
GROUP  BY TRUNC(t.txn_ts, 'MM'), c.county;

-- Agent cash activity by month
CREATE MATERIALIZED VIEW mv_agent_monthly
BUILD IMMEDIATE REFRESH COMPLETE ON DEMAND
AS
SELECT t.agent_id,
       TRUNC(t.txn_ts, 'MM') AS txn_month,
       COUNT(*)              AS cash_txn_count,
       SUM(t.amount)         AS cash_volume
FROM   transactions t
WHERE  t.agent_id IS NOT NULL
AND    t.status = 'SUCCESS'
GROUP  BY t.agent_id, TRUNC(t.txn_ts, 'MM');

-- Loans by month of disbursement (a "vintage" view)
CREATE MATERIALIZED VIEW mv_loan_vintage
BUILD IMMEDIATE REFRESH COMPLETE ON DEMAND
AS
SELECT TRUNC(l.disbursed_date, 'MM')                                          AS vintage_month,
       COUNT(*)                                                               AS loans,
       SUM(l.principal)                                                       AS principal,
       SUM(CASE WHEN l.status IN ('DEFAULTED', 'WRITTEN_OFF') THEN l.principal ELSE 0 END) AS bad_principal,
       SUM(CASE WHEN l.status = 'CLEARED' THEN 1 ELSE 0 END)                  AS cleared_loans
FROM   loans l
GROUP  BY TRUNC(l.disbursed_date, 'MM');

-- Fraud by month and pattern
CREATE MATERIALIZED VIEW mv_fraud_monthly
BUILD IMMEDIATE REFRESH COMPLETE ON DEMAND
AS
SELECT TRUNC(t.txn_ts, 'MM') AS txn_month,
       f.fraud_pattern,
       COUNT(*)              AS fraud_txns,
       SUM(t.amount)         AS fraud_amount
FROM   fraud_labels f
JOIN   transactions t ON t.txn_id = f.txn_id
GROUP  BY TRUNC(t.txn_ts, 'MM'), f.fraud_pattern;

-- ---------- 2. Views with window functions (built on the materialized views) ----------

-- Daily trend with a 7-day moving average
CREATE OR REPLACE VIEW v_daily_trend AS
SELECT txn_date, txns, volume,
       ROUND(AVG(txns) OVER (ORDER BY txn_date ROWS BETWEEN 6 PRECEDING AND CURRENT ROW)) AS txns_7d_avg
FROM  (SELECT txn_date, SUM(txn_count) AS txns, SUM(total_amount) AS volume
       FROM   mv_daily_volume GROUP BY txn_date);

-- Monthly summary: volume, month-over-month growth, fraud share.
-- The last month is partial (to Nov 24), so its growth figure is not meaningful.
CREATE OR REPLACE VIEW v_monthly_summary AS
SELECT d.m                                                              AS txn_month,
       d.txns,
       d.volume,
       NVL(f.fraud_txns, 0)                                             AS fraud_txns,
       ROUND(100 * NVL(f.fraud_txns, 0) / d.txns, 2)                    AS fraud_pct,
       ROUND(100 * (d.volume - LAG(d.volume) OVER (ORDER BY d.m))
                 / LAG(d.volume) OVER (ORDER BY d.m), 1)                AS volume_growth_pct
FROM  (SELECT TRUNC(txn_date, 'MM') AS m, SUM(txn_count) AS txns, SUM(total_amount) AS volume
       FROM   mv_daily_volume GROUP BY TRUNC(txn_date, 'MM')) d
LEFT JOIN (SELECT txn_month AS m, SUM(fraud_txns) AS fraud_txns
           FROM   mv_fraud_monthly GROUP BY txn_month) f
       ON f.m = d.m;

-- Agent leaderboard, ranked within each county
CREATE OR REPLACE VIEW v_agent_leaderboard AS
SELECT ag.agent_id, ag.agent_code, ag.agent_name, ag.county,
       SUM(m.cash_volume)    AS cash_volume,
       SUM(m.cash_txn_count) AS cash_txns,
       RANK() OVER (PARTITION BY ag.county ORDER BY SUM(m.cash_volume) DESC) AS county_rank
FROM   mv_agent_monthly m
JOIN   agents ag ON ag.agent_id = m.agent_id
GROUP  BY ag.agent_id, ag.agent_code, ag.agent_name, ag.county;

-- Loan vintage quality: share of each month's lending that went bad
CREATE OR REPLACE VIEW v_loan_vintage AS
SELECT vintage_month, loans, principal, bad_principal,
       ROUND(100 * bad_principal / principal, 2) AS bad_pct,
       ROUND(100 * cleared_loans / loans, 1)     AS cleared_pct
FROM   mv_loan_vintage;

-- Portfolio at risk over 30 days. "Today" is 2026-11-24. Outstanding is an
-- estimate that assumes equal principal per instalment.
CREATE OR REPLACE VIEW v_par30 AS
WITH r AS (
  SELECT loan_id,
         COUNT(CASE WHEN NVL(amount_paid, 0) >= amount_due
                    THEN 1 END) AS paid_count,
         MAX(CASE WHEN NVL(amount_paid, 0) < amount_due
                   AND due_date < DATE '2026-11-24' - 30
                  THEN 1 ELSE 0 END) AS late30
  FROM loan_repayments
  GROUP BY loan_id
),
book AS (
  SELECT l.principal *
           GREATEST(1 - NVL(r.paid_count, 0) / l.term_months, 0) AS outstanding,
         NVL(r.late30, 0) AS late30
  FROM loans l
  LEFT JOIN r ON r.loan_id = l.loan_id
  WHERE l.status IN ('ACTIVE', 'DEFAULTED')
)
SELECT COUNT(*) AS open_loans,
       SUM(late30) AS late_loans,
       ROUND(SUM(outstanding)) AS outstanding,
       ROUND(SUM(outstanding * late30)) AS at_risk,
       ROUND(100 * SUM(outstanding * late30)
             / NULLIF(SUM(outstanding), 0), 1) AS par30_pct
FROM book;

-- ---------- 3. Try them ----------
SELECT * FROM v_monthly_summary ORDER BY txn_month;

SELECT * FROM v_daily_trend WHERE txn_date >= DATE '2026-11-01' ORDER BY txn_date;

SELECT * FROM v_agent_leaderboard
WHERE  county_rank <= 3 AND county IN ('Nairobi', 'Mombasa')
ORDER  BY county, county_rank;

SELECT * FROM v_loan_vintage ORDER BY vintage_month;

-- Expect 4,096 open loans, 406 late, PAR30 10.4 percent:
SELECT * FROM v_par30;

-- County league table for the latest full month (October 2026):
SELECT county, txn_count, total_amount, active_accounts,
       DENSE_RANK() OVER (ORDER BY total_amount DESC) AS volume_rank
FROM   mv_county_monthly
WHERE  txn_month = DATE '2026-10-01'
ORDER  BY volume_rank FETCH FIRST 10 ROWS ONLY;

-- Running balance for the busiest account (illustrative, see the note at the top):
WITH busy AS (
  SELECT account_id FROM (SELECT account_id, COUNT(*) AS c FROM transactions
                          GROUP BY account_id ORDER BY c DESC)
  WHERE  ROWNUM = 1
)
SELECT t.txn_ts, t.txn_type, t.status, t.amount,
       a.opening_balance
         + SUM(CASE WHEN t.status <> 'SUCCESS' THEN 0
                    WHEN t.txn_type IN ('RECEIVE', 'CASH_IN') THEN t.amount
                    ELSE -(t.amount + t.fee) END)
           OVER (ORDER BY t.txn_ts, t.txn_id) AS running_balance
FROM   transactions t
JOIN   busy b     ON b.account_id = t.account_id
JOIN   accounts a ON a.account_id = t.account_id
ORDER  BY t.txn_ts, t.txn_id
FETCH FIRST 15 ROWS ONLY;

-- ---------- 4. Why materialize? Same answer two ways, compare "Elapsed" ----------
-- From the 800,000-row base table:
SELECT TRUNC(txn_ts) AS d, txn_type, COUNT(*) AS n, SUM(amount) AS amt
FROM   transactions
WHERE  txn_ts >= DATE '2026-03-01' AND txn_ts < DATE '2026-04-01'
GROUP  BY TRUNC(txn_ts), txn_type ORDER BY d, txn_type;

-- From the materialized view:
SELECT txn_date AS d, txn_type, txn_count AS n, total_amount AS amt
FROM   mv_daily_volume
WHERE  txn_date >= DATE '2026-03-01' AND txn_date < DATE '2026-04-01'
ORDER  BY txn_date, txn_type;

-- ---------- 5. Row counts and sanity checks ----------
SELECT 'MV_DAILY_VOLUME' AS mv, COUNT(*) AS n FROM mv_daily_volume
UNION ALL SELECT 'MV_COUNTY_MONTHLY', COUNT(*) FROM mv_county_monthly
UNION ALL SELECT 'MV_AGENT_MONTHLY',  COUNT(*) FROM mv_agent_monthly
UNION ALL SELECT 'MV_LOAN_VINTAGE',   COUNT(*) FROM mv_loan_vintage
UNION ALL SELECT 'MV_FRAUD_MONTHLY',  COUNT(*) FROM mv_fraud_monthly;

-- The daily view must add up to the base table (both should be 799,700):
SELECT (SELECT SUM(txn_count) FROM mv_daily_volume) AS from_mv,
       (SELECT COUNT(*) FROM transactions)          AS from_base
FROM   dual;

-- Loan vintages must add up to 20,000 loans, and fraud months to 7,700 rows:
SELECT (SELECT SUM(loans) FROM mv_loan_vintage)       AS loans_in_mv,
       (SELECT SUM(fraud_txns) FROM mv_fraud_monthly) AS fraud_in_mv
FROM   dual;

-- ---------- 6. Keeping them fresh (optional) ----------
-- Refresh by hand after new data arrives:
-- BEGIN
--   DBMS_MVIEW.REFRESH('MV_DAILY_VOLUME',   'C');
--   DBMS_MVIEW.REFRESH('MV_COUNTY_MONTHLY', 'C');
--   DBMS_MVIEW.REFRESH('MV_AGENT_MONTHLY',  'C');
--   DBMS_MVIEW.REFRESH('MV_LOAN_VINTAGE',   'C');
--   DBMS_MVIEW.REFRESH('MV_FRAUD_MONTHLY',  'C');
-- END;
-- /
--
-- Or schedule it nightly inside the database:
-- BEGIN
--   DBMS_SCHEDULER.CREATE_JOB(
--     job_name        => 'REFRESH_MARTS_NIGHTLY',
--     job_type        => 'PLSQL_BLOCK',
--     job_action      => 'BEGIN
--                           DBMS_MVIEW.REFRESH(''MV_DAILY_VOLUME'', ''C'');
--                           DBMS_MVIEW.REFRESH(''MV_COUNTY_MONTHLY'', ''C'');
--                           DBMS_MVIEW.REFRESH(''MV_AGENT_MONTHLY'', ''C'');
--                           DBMS_MVIEW.REFRESH(''MV_LOAN_VINTAGE'', ''C'');
--                           DBMS_MVIEW.REFRESH(''MV_FRAUD_MONTHLY'', ''C'');
--                         END;',
--     repeat_interval => 'FREQ=DAILY;BYHOUR=2;BYMINUTE=0',
--     enabled         => TRUE);
-- END;
-- /
