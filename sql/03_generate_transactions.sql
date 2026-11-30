-- =====================================================================
-- 03_generate_transactions.sql
-- Generate about 792,000 realistic transactions inside the database.
-- Run as BANKAPP in Database Actions > SQL with "Run Script" (F5).
-- Run the numbered blocks one at a time.
--
-- Date range: 2025-01-01 to 2026-11-24, one batch per month, commit per month.
-- Safe to re-run: months that already have rows are skipped.
--
-- Known effects in the daily counts:
--   * November 2026 ends on the 24th, so its "month-end" spike falls on 22 to 24.
--   * 20 November is higher than usual: make_dimensions.py caps savings opening
--     dates at that day, and earlier picks of those accounts are moved up to it.
-- Fraud rows (about 1 percent more) are injected later in 05_fraud_labels.sql.
--
-- If block 2 fails with PLS-00201 about DBMS_RANDOM, sign in as ADMIN, run
--   GRANT EXECUTE ON DBMS_RANDOM TO bankapp;
-- then sign back in as BANKAPP and retry.
-- =====================================================================

SET SERVEROUTPUT ON

-- ---------- 1. Helper tables (run once) ----------
-- Active accounts ranked oldest first. Skewing picks toward low ranks makes
-- older accounts the heavy users, as in a real book.
CREATE TABLE gen_accounts AS
SELECT ROW_NUMBER() OVER (ORDER BY opened_date, account_id) AS rn,
       account_id,
       opened_date
FROM   accounts
WHERE  status = 'ACTIVE';

ALTER TABLE gen_accounts ADD CONSTRAINT pk_gen_accounts PRIMARY KEY (rn);

CREATE TABLE gen_agents AS
SELECT ROW_NUMBER() OVER (ORDER BY agent_id) AS rn,
       agent_id
FROM   agents
WHERE  status = 'ACTIVE';

ALTER TABLE gen_agents ADD CONSTRAINT pk_gen_agents PRIMARY KEY (rn);

SELECT (SELECT COUNT(*) FROM gen_accounts) AS active_accounts,
       (SELECT COUNT(*) FROM gen_agents)   AS active_agents
FROM   dual;

-- ---------- 1b. Reset (ONLY to regenerate; skip on a first run) ----------
-- ALTER TABLE fraud_labels DISABLE CONSTRAINT fk_fraud_txn;
-- TRUNCATE TABLE transactions;
-- ALTER TABLE fraud_labels ENABLE CONSTRAINT fk_fraud_txn;
-- Then run block 2 again. Do not re-run block 1, the helper tables already exist.

-- ---------- 2. Generate (monthly batches) ----------
DECLARE
  c_target  CONSTANT NUMBER      := 792000;
  c_first   CONSTANT DATE        := DATE '2025-01-01';
  c_last    CONSTANT DATE        := DATE '2026-11-24';
  c_months  CONSTANT PLS_INTEGER := 23;
  v_total_w  NUMBER := 0;
  v_start    DATE;
  v_end      DATE;
  v_days     NUMBER;
  v_rows     NUMBER;
  v_max      NUMBER;
  v_agents   NUMBER;
  v_existing NUMBER;
BEGIN
  SELECT COUNT(*) INTO v_agents FROM gen_agents;

  -- Monthly weight = days in window, with gentle growth over time
  FOR m IN 0 .. c_months - 1 LOOP
    v_start   := ADD_MONTHS(c_first, m);
    v_end     := LEAST(LAST_DAY(v_start), c_last);
    v_total_w := v_total_w + (v_end - v_start + 1) / 30 * (1 + 0.02 * m);
  END LOOP;

  FOR m IN 0 .. c_months - 1 LOOP
    v_start := ADD_MONTHS(c_first, m);
    v_end   := LEAST(LAST_DAY(v_start), c_last);
    v_days  := v_end - v_start + 1;

    SELECT COUNT(*) INTO v_existing
    FROM   transactions
    WHERE  txn_ts >= v_start AND txn_ts < v_end + 1;

    IF v_existing > 0 THEN
      DBMS_OUTPUT.PUT_LINE(TO_CHAR(v_start, 'YYYY-MM') || ' skipped (already has ' || v_existing || ' rows)');
      CONTINUE;
    END IF;

    v_rows := ROUND(c_target * (v_days / 30 * (1 + 0.02 * m)) / v_total_w);

    -- Accounts that already exist by the end of this window
    SELECT COUNT(*) INTO v_max FROM gen_accounts WHERE opened_date <= v_end;

    INSERT INTO transactions
      (txn_ts, account_id, counterparty_account_id, agent_id,
       txn_type, amount, fee, channel, status)
    WITH gen AS (
      SELECT /*+ MATERIALIZE */
             DBMS_RANDOM.VALUE  AS r_acct,
             DBMS_RANDOM.VALUE  AS r_cp,
             DBMS_RANDOM.VALUE  AS r_type,
             DBMS_RANDOM.VALUE  AS r_spike,
             DBMS_RANDOM.VALUE  AS r_day,
             DBMS_RANDOM.VALUE  AS r_hour,
             DBMS_RANDOM.VALUE  AS r_hh,
             DBMS_RANDOM.VALUE  AS r_hsub,
             DBMS_RANDOM.VALUE  AS r_sec,
             DBMS_RANDOM.NORMAL AS z_amt,
             DBMS_RANDOM.VALUE  AS r_status,
             DBMS_RANDOM.VALUE  AS r_agent,
             DBMS_RANDOM.VALUE  AS r_chan
      FROM   dual
      CONNECT BY LEVEL <= v_rows
    ),
    p1 AS (
      SELECT g.*,
             -- skewed pick: a few heavy accounts, many light ones
             1 + FLOOR(v_max * POWER(g.r_acct, 2.5)) AS rn,
             CASE WHEN g.r_type < 0.28 THEN 'SEND'
                  WHEN g.r_type < 0.50 THEN 'RECEIVE'
                  WHEN g.r_type < 0.65 THEN 'CASH_OUT'
                  WHEN g.r_type < 0.77 THEN 'CASH_IN'
                  WHEN g.r_type < 0.90 THEN 'BILL_PAY'
                  ELSE 'AIRTIME' END AS txn_type
      FROM   gen g
    ),
    p2 AS (
      SELECT p1.*,
             -- counterparty rank, guaranteed different from rn
             1 + MOD(p1.rn + FLOOR(p1.r_cp * (v_max - 1)), v_max) AS cp_rn,
             -- long-tailed amounts per type, 10 to 250,000 KES
             GREATEST(10, LEAST(250000, ROUND(EXP(
               CASE p1.txn_type
                 WHEN 'SEND' THEN 6.3 WHEN 'RECEIVE' THEN 6.3
                 WHEN 'CASH_OUT' THEN 7.0 WHEN 'CASH_IN' THEN 7.0
                 WHEN 'BILL_PAY' THEN 6.8 ELSE 4.6 END
               + CASE p1.txn_type
                 WHEN 'SEND' THEN 1.1 WHEN 'RECEIVE' THEN 1.1
                 WHEN 'CASH_OUT' THEN 1.0 WHEN 'CASH_IN' THEN 1.0
                 WHEN 'BILL_PAY' THEN 0.9 ELSE 0.6 END * p1.z_amt)))) AS amt
      FROM   p1
    )
    SELECT
      -- date: 18 percent of rows land on the last 3 days of the window
      -- (salary and month-end spike); time of day peaks at lunch and evening.
      -- Never earlier than either account's opening date.
      GREATEST(
        v_start
          + CASE WHEN p.r_spike < 0.18
                 THEN v_days - 1 - FLOOR(p.r_day * 3)
                 ELSE FLOOR(p.r_day * v_days) END
          -- hour weights out of 125: night hours 1 each, then a morning ramp,
          -- a lunch peak (12 to 13), and an evening peak (19 to 20)
          + ( CASE WHEN p.r_hour * 125 < 6   THEN FLOOR(p.r_hour * 125)
                   WHEN p.r_hour * 125 < 9   THEN 6
                   WHEN p.r_hour * 125 < 14  THEN 7
                   WHEN p.r_hour * 125 < 20  THEN 8
                   WHEN p.r_hour * 125 < 26  THEN 9
                   WHEN p.r_hour * 125 < 32  THEN 10
                   WHEN p.r_hour * 125 < 39  THEN 11
                   WHEN p.r_hour * 125 < 48  THEN 12
                   WHEN p.r_hour * 125 < 57  THEN 13
                   WHEN p.r_hour * 125 < 64  THEN 14
                   WHEN p.r_hour * 125 < 70  THEN 15
                   WHEN p.r_hour * 125 < 76  THEN 16
                   WHEN p.r_hour * 125 < 83  THEN 17
                   WHEN p.r_hour * 125 < 91  THEN 18
                   WHEN p.r_hour * 125 < 101 THEN 19
                   WHEN p.r_hour * 125 < 111 THEN 20
                   WHEN p.r_hour * 125 < 119 THEN 21
                   WHEN p.r_hour * 125 < 123 THEN 22
                   ELSE 23 END
              + p.r_hsub ) / 24,
        a.opened_date + p.r_sec,
        CASE WHEN p.txn_type IN ('SEND', 'RECEIVE')
             THEN c.opened_date ELSE a.opened_date END + p.r_sec
      )                                                         AS txn_ts,
      a.account_id,
      CASE WHEN p.txn_type IN ('SEND', 'RECEIVE') THEN c.account_id END,
      ag.agent_id,
      p.txn_type,
      p.amt,
      CASE p.txn_type
        WHEN 'SEND' THEN CASE WHEN p.amt <= 100   THEN 0
                              WHEN p.amt <= 1000  THEN 10
                              WHEN p.amt <= 10000 THEN 30
                              ELSE 100 END
        WHEN 'CASH_OUT' THEN ROUND(p.amt * 0.01)
        ELSE 0 END                                              AS fee,
      CASE WHEN ag.agent_id IS NOT NULL THEN 'AGENT'
           WHEN p.r_chan < 0.55 THEN 'USSD'
           WHEN p.r_chan < 0.90 THEN 'APP'
           ELSE 'WEB' END                                       AS channel,
      CASE WHEN p.r_status < 0.96 THEN 'SUCCESS'
           WHEN p.r_status < 0.99 THEN 'FAILED'
           ELSE 'REVERSED' END                                  AS status
    FROM   p2 p
    JOIN   gen_accounts a ON a.rn = p.rn
    JOIN   gen_accounts c ON c.rn = p.cp_rn
    LEFT JOIN gen_agents ag
           ON  ag.rn = 1 + FLOOR(v_agents * POWER(p.r_agent, 2))
           AND p.txn_type IN ('CASH_IN', 'CASH_OUT');

    DBMS_OUTPUT.PUT_LINE(TO_CHAR(v_start, 'YYYY-MM') || ' inserted ' || SQL%ROWCOUNT || ' rows');
    COMMIT;
  END LOOP;
END;
/

-- ---------- 3. Verify ----------
-- Total rows and date range (expect about 792,000, 2025-01 to 2026-11):
SELECT COUNT(*) AS total_rows, MIN(txn_ts) AS first_txn, MAX(txn_ts) AS last_txn
FROM   transactions;

-- Rows per month (expect gentle growth, last month partial):
SELECT TO_CHAR(txn_ts, 'YYYY-MM') AS month, COUNT(*) AS n
FROM   transactions GROUP BY TO_CHAR(txn_ts, 'YYYY-MM') ORDER BY 1;

-- Type, channel and status mix:
SELECT txn_type, COUNT(*) AS n, ROUND(AVG(amount)) AS avg_amount,
       ROUND(MEDIAN(amount)) AS median_amount
FROM   transactions GROUP BY txn_type ORDER BY n DESC;

SELECT channel, status, COUNT(*) AS n
FROM   transactions GROUP BY channel, status ORDER BY 1, 2;

-- Hour-of-day shape (expect a lunch peak at 12 to 13 and an evening peak at 19 to 20,
-- a quiet night, and no flat blocks):
SELECT TO_CHAR(txn_ts, 'HH24') AS hr, COUNT(*) AS n
FROM   transactions GROUP BY TO_CHAR(txn_ts, 'HH24') ORDER BY 1;

-- Integrity checks, all three should return 0:
SELECT COUNT(*) AS before_account_opened
FROM   transactions t JOIN accounts a ON a.account_id = t.account_id
WHERE  t.txn_ts < a.opened_date;

SELECT COUNT(*) AS before_counterparty_opened
FROM   transactions t JOIN accounts a ON a.account_id = t.counterparty_account_id
WHERE  t.txn_ts < a.opened_date;

SELECT COUNT(*) AS self_transfers
FROM   transactions WHERE account_id = counterparty_account_id;

-- Skew: share of all transactions made by the busiest 1 percent of accounts
-- (expect roughly 12 to 20 percent):
WITH c AS (SELECT account_id, COUNT(*) AS cnt FROM transactions GROUP BY account_id),
     r AS (SELECT cnt, NTILE(100) OVER (ORDER BY cnt DESC) AS pct FROM c)
SELECT ROUND(100 * SUM(CASE WHEN pct = 1 THEN cnt END) / SUM(cnt), 1) AS top1pct_share
FROM   r;

-- Monthly partitions created automatically (expect P_INITIAL plus 23 system-named):
SELECT COUNT(*) AS partitions FROM user_tab_partitions WHERE table_name = 'TRANSACTIONS';
