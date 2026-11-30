-- =====================================================================
-- 05_fraud_labels.sql
-- Inject about 1 percent fraud into the transactions and label it.
-- Run as BANKAPP in Database Actions > SQL with "Run Script" (F5).
-- Run the numbered blocks one at a time, each ONCE (reset notes at the end).
--
-- Four fraud patterns, 7,700 new transaction rows in total:
--   RAPID_SENDS          400 scenarios x 6 transfers within a few minutes (account takeover)
--   NEW_ACCOUNT_CASHOUT  500 scenarios x 2 (large deposit, then large cash-out within hours,
--                        on an account opened a few days earlier)
--   ODD_HOUR_BURST       500 scenarios x 5 mixed transactions between 01:00 and 04:30
--   FAN_OUT_SMALL        150 scenarios x 12 small sends from 12 different accounts to one recipient
-- Fraud rows are added to the existing transactions, and every one is listed in fraud_labels.
-- Fraud is spread from 2025-01-15 to 2026-11-21 and only uses accounts that already exist.
-- =====================================================================

SET SERVEROUTPUT ON

-- ---------- 1. Staging tables (run once) ----------
CREATE TABLE gen_fraud (
  fid                     NUMBER GENERATED ALWAYS AS IDENTITY,
  fraud_pattern           VARCHAR2(25),
  txn_ts                  DATE,
  account_id              NUMBER(10),
  counterparty_account_id NUMBER(10),
  agent_id                NUMBER(8),
  txn_type                VARCHAR2(10),
  amount                  NUMBER(12,2),
  fee                     NUMBER(8,2),
  channel                 VARCHAR2(6),
  status                  VARCHAR2(8)
);

-- The highest existing txn_id, captured once so the labels line up exactly
CREATE TABLE gen_fraud_base AS
SELECT NVL(MAX(txn_id), 0) AS base FROM transactions;

SELECT base AS highest_txn_id_before_fraud FROM gen_fraud_base;

-- ---------- 2. Build the fraud scenarios ----------
DECLARE
  v_pool   NUMBER;  -- accounts opened on or before 2025-01-01 (exist for the whole fraud window)
  v_new    NUMBER;  -- accounts opened 2025-01-02 to 2026-11-10 (used for the new-account pattern)
  v_agents NUMBER;
BEGIN
  SELECT COUNT(*) INTO v_pool   FROM gen_accounts WHERE opened_date <= DATE '2025-01-01';
  SELECT COUNT(*) INTO v_new    FROM gen_accounts
   WHERE opened_date > DATE '2025-01-01' AND opened_date <= DATE '2026-11-10';
  SELECT COUNT(*) INTO v_agents FROM gen_agents;
  DBMS_OUTPUT.PUT_LINE('pool=' || v_pool || ' new=' || v_new || ' agents=' || v_agents);

  -- ===== Pattern 1: RAPID_SENDS =====
  INSERT INTO gen_fraud
    (fraud_pattern, txn_ts, account_id, counterparty_account_id, agent_id,
     txn_type, amount, fee, channel, status)
  WITH sc AS (
    SELECT /*+ MATERIALIZE */ LEVEL AS sid,
           DBMS_RANDOM.VALUE AS r_acct, DBMS_RANDOM.VALUE AS r_day, DBMS_RANDOM.VALUE AS r_hour,
           DBMS_RANDOM.VALUE AS r_gap,  DBMS_RANDOM.VALUE AS r_chan, DBMS_RANDOM.NORMAL AS z_base
    FROM dual CONNECT BY LEVEL <= 400
  ),
  ev AS (
    SELECT /*+ MATERIALIZE */ sc.*, n.k,
           DBMS_RANDOM.VALUE AS r_cp, DBMS_RANDOM.NORMAL AS z_amt, DBMS_RANDOM.VALUE AS r_st
    FROM sc CROSS JOIN (SELECT LEVEL AS k FROM dual CONNECT BY LEVEL <= 6) n
  ),
  calc AS (
    SELECT ev.*,
           1 + FLOOR(ev.r_acct * v_pool) AS rn,
           GREATEST(500, LEAST(70000, ROUND(EXP(8.8 + 0.5 * ev.z_base + 0.2 * ev.z_amt), -2))) AS amt
    FROM ev
  )
  SELECT 'RAPID_SENDS',
         DATE '2025-01-15' + FLOOR(c.r_day * (DATE '2026-11-20' - DATE '2025-01-15' + 1)) + c.r_hour
           + (c.k - 1) * (1 + FLOOR(c.r_gap * 2)) / 1440,
         a.account_id,
         cp.account_id,
         NULL,
         'SEND',
         c.amt,
         CASE WHEN c.amt <= 100 THEN 0 WHEN c.amt <= 1000 THEN 10 WHEN c.amt <= 10000 THEN 30 ELSE 100 END,
         CASE WHEN c.r_chan < 0.5 THEN 'USSD' WHEN c.r_chan < 0.9 THEN 'APP' ELSE 'WEB' END,
         CASE WHEN c.r_st < 0.90 THEN 'SUCCESS' WHEN c.r_st < 0.97 THEN 'REVERSED' ELSE 'FAILED' END
  FROM   calc c
  JOIN   gen_accounts a  ON a.rn  = c.rn
  JOIN   gen_accounts cp ON cp.rn = 1 + MOD(c.rn + FLOOR(c.r_cp * (v_pool - 1)), v_pool);
  DBMS_OUTPUT.PUT_LINE('RAPID_SENDS rows: ' || SQL%ROWCOUNT);

  -- ===== Pattern 2: NEW_ACCOUNT_CASHOUT =====
  INSERT INTO gen_fraud
    (fraud_pattern, txn_ts, account_id, counterparty_account_id, agent_id,
     txn_type, amount, fee, channel, status)
  WITH sc AS (
    SELECT /*+ MATERIALIZE */ LEVEL AS sid,
           DBMS_RANDOM.VALUE AS r_acct, DBMS_RANDOM.VALUE AS r_day, DBMS_RANDOM.VALUE AS r_hour,
           DBMS_RANDOM.VALUE AS r_gap,  DBMS_RANDOM.VALUE AS r_agent, DBMS_RANDOM.VALUE AS r_chan,
           DBMS_RANDOM.VALUE AS r_cut,  DBMS_RANDOM.NORMAL AS z_amt
    FROM dual CONNECT BY LEVEL <= 500
  ),
  ev AS (
    SELECT /*+ MATERIALIZE */ sc.*, n.k,
           DBMS_RANDOM.VALUE AS r_cp, DBMS_RANDOM.VALUE AS r_st
    FROM sc CROSS JOIN (SELECT LEVEL AS k FROM dual CONNECT BY LEVEL <= 2) n
  ),
  calc1 AS (
    SELECT ev.*,
           v_pool + 1 + FLOOR(ev.r_acct * v_new) AS rn,
           GREATEST(30000, LEAST(250000, ROUND(EXP(11.2 + 0.4 * ev.z_amt), -3))) AS recv_amt
    FROM ev
  ),
  calc2 AS (
    SELECT c1.*,
           CASE WHEN c1.k = 1 THEN c1.recv_amt
                ELSE ROUND(c1.recv_amt * (0.85 + 0.1 * c1.r_cut), -2) END AS amt
    FROM calc1 c1
  )
  SELECT 'NEW_ACCOUNT_CASHOUT',
         a.opened_date + 1 + FLOOR(c.r_day * 5) + c.r_hour * 0.8
           + (c.k - 1) * (1 + FLOOR(c.r_gap * 3)) / 24,
         a.account_id,
         CASE WHEN c.k = 1 THEN cp.account_id END,
         CASE WHEN c.k = 2 THEN ag.agent_id END,
         CASE WHEN c.k = 1 THEN 'RECEIVE' ELSE 'CASH_OUT' END,
         c.amt,
         CASE WHEN c.k = 2 THEN ROUND(c.amt * 0.01) ELSE 0 END,
         CASE WHEN c.k = 2 THEN 'AGENT' WHEN c.r_chan < 0.6 THEN 'USSD' ELSE 'APP' END,
         CASE WHEN c.r_st < 0.90 THEN 'SUCCESS' WHEN c.r_st < 0.97 THEN 'REVERSED' ELSE 'FAILED' END
  FROM   calc2 c
  JOIN   gen_accounts a  ON a.rn  = c.rn
  JOIN   gen_accounts cp ON cp.rn = 1 + FLOOR(c.r_cp * v_pool)
  LEFT JOIN gen_agents ag ON ag.rn = 1 + FLOOR(v_agents * c.r_agent) AND c.k = 2;
  DBMS_OUTPUT.PUT_LINE('NEW_ACCOUNT_CASHOUT rows: ' || SQL%ROWCOUNT);

  -- ===== Pattern 3: ODD_HOUR_BURST =====
  INSERT INTO gen_fraud
    (fraud_pattern, txn_ts, account_id, counterparty_account_id, agent_id,
     txn_type, amount, fee, channel, status)
  WITH sc AS (
    SELECT /*+ MATERIALIZE */ LEVEL AS sid,
           DBMS_RANDOM.VALUE AS r_acct, DBMS_RANDOM.VALUE AS r_day, DBMS_RANDOM.VALUE AS r_hour,
           DBMS_RANDOM.VALUE AS r_gap
    FROM dual CONNECT BY LEVEL <= 500
  ),
  ev AS (
    SELECT /*+ MATERIALIZE */ sc.*, n.k,
           DBMS_RANDOM.VALUE AS r_t, DBMS_RANDOM.VALUE AS r_cp, DBMS_RANDOM.VALUE AS r_agent,
           DBMS_RANDOM.VALUE AS r_chan, DBMS_RANDOM.NORMAL AS z_amt, DBMS_RANDOM.VALUE AS r_st
    FROM sc CROSS JOIN (SELECT LEVEL AS k FROM dual CONNECT BY LEVEL <= 5) n
  ),
  calc AS (
    SELECT ev.*,
           1 + FLOOR(ev.r_acct * v_pool) AS rn,
           CASE WHEN ev.r_t < 0.5 THEN 'SEND' WHEN ev.r_t < 0.8 THEN 'CASH_OUT' ELSE 'BILL_PAY' END AS txn_type,
           GREATEST(500, LEAST(60000, ROUND(EXP(8.2 + 0.6 * ev.z_amt), -2))) AS amt
    FROM ev
  )
  SELECT 'ODD_HOUR_BURST',
         DATE '2025-01-15' + FLOOR(c.r_day * (DATE '2026-11-20' - DATE '2025-01-15' + 1))
           + (1 + c.r_hour * 2.5 + (c.k - 1) * (5 + FLOOR(c.r_gap * 8)) / 60) / 24,
         a.account_id,
         CASE WHEN c.txn_type = 'SEND' THEN cp.account_id END,
         CASE WHEN c.txn_type = 'CASH_OUT' THEN ag.agent_id END,
         c.txn_type,
         c.amt,
         CASE c.txn_type
           WHEN 'SEND' THEN CASE WHEN c.amt <= 100 THEN 0 WHEN c.amt <= 1000 THEN 10
                                 WHEN c.amt <= 10000 THEN 30 ELSE 100 END
           WHEN 'CASH_OUT' THEN ROUND(c.amt * 0.01)
           ELSE 0 END,
         CASE WHEN c.txn_type = 'CASH_OUT' THEN 'AGENT'
              WHEN c.r_chan < 0.5 THEN 'USSD' WHEN c.r_chan < 0.9 THEN 'APP' ELSE 'WEB' END,
         CASE WHEN c.r_st < 0.90 THEN 'SUCCESS' WHEN c.r_st < 0.97 THEN 'REVERSED' ELSE 'FAILED' END
  FROM   calc c
  JOIN   gen_accounts a  ON a.rn  = c.rn
  JOIN   gen_accounts cp ON cp.rn = 1 + MOD(c.rn + FLOOR(c.r_cp * (v_pool - 1)), v_pool)
  LEFT JOIN gen_agents ag ON ag.rn = 1 + FLOOR(v_agents * c.r_agent) AND c.txn_type = 'CASH_OUT';
  DBMS_OUTPUT.PUT_LINE('ODD_HOUR_BURST rows: ' || SQL%ROWCOUNT);

  -- ===== Pattern 4: FAN_OUT_SMALL =====
  INSERT INTO gen_fraud
    (fraud_pattern, txn_ts, account_id, counterparty_account_id, agent_id,
     txn_type, amount, fee, channel, status)
  WITH sc AS (
    SELECT /*+ MATERIALIZE */ LEVEL AS sid,
           DBMS_RANDOM.VALUE AS r_acct, DBMS_RANDOM.VALUE AS r_day, DBMS_RANDOM.VALUE AS r_hour,
           DBMS_RANDOM.VALUE AS r_stride, DBMS_RANDOM.VALUE AS r_gap
    FROM dual CONNECT BY LEVEL <= 150
  ),
  ev AS (
    SELECT /*+ MATERIALIZE */ sc.*, n.k,
           DBMS_RANDOM.VALUE AS r_amt, DBMS_RANDOM.VALUE AS r_chan, DBMS_RANDOM.VALUE AS r_st
    FROM sc CROSS JOIN (SELECT LEVEL AS k FROM dual CONNECT BY LEVEL <= 12) n
  ),
  calc AS (
    SELECT ev.*,
           1 + FLOOR(ev.r_acct * v_pool)                       AS rn_recipient,
           1 + FLOOR(ev.r_stride * v_pool / 13)                 AS stride,
           ROUND(200 + ev.r_amt * 700, -1)                      AS amt
    FROM ev
  )
  SELECT 'FAN_OUT_SMALL',
         DATE '2025-01-15' + FLOOR(c.r_day * (DATE '2026-11-20' - DATE '2025-01-15' + 1)) + c.r_hour * 0.7
           + c.k * (5 + FLOOR(c.r_gap * 20)) / 1440,
         s.account_id,                -- the sender
         r.account_id,                -- the single recipient
         NULL,
         'SEND',
         c.amt,
         10,
         CASE WHEN c.r_chan < 0.7 THEN 'USSD' ELSE 'APP' END,
         CASE WHEN c.r_st < 0.90 THEN 'SUCCESS' WHEN c.r_st < 0.97 THEN 'REVERSED' ELSE 'FAILED' END
  FROM   calc c
  JOIN   gen_accounts r ON r.rn = c.rn_recipient
  JOIN   gen_accounts s ON s.rn = 1 + MOD(c.rn_recipient - 1 + c.k * c.stride, v_pool);
  DBMS_OUTPUT.PUT_LINE('FAN_OUT_SMALL rows: ' || SQL%ROWCOUNT);

  COMMIT;
END;
/

-- Expect 7,700 rows split 2,400 / 1,000 / 2,500 / 1,800:
SELECT fraud_pattern, COUNT(*) AS n FROM gen_fraud GROUP BY fraud_pattern ORDER BY fraud_pattern;

-- ---------- 3. Add the fraud rows to transactions ----------
-- Explicit txn_ids continue after the highest existing id.
INSERT INTO transactions
  (txn_id, txn_ts, account_id, counterparty_account_id, agent_id,
   txn_type, amount, fee, channel, status)
SELECT b.base + g.fid, g.txn_ts, g.account_id, g.counterparty_account_id, g.agent_id,
       g.txn_type, g.amount, g.fee, g.channel, g.status
FROM   gen_fraud g CROSS JOIN gen_fraud_base b;

COMMIT;

-- Because ids were supplied by hand, move the identity counter past them so future
-- inserts without an id never collide:
ALTER TABLE transactions MODIFY (txn_id GENERATED BY DEFAULT AS IDENTITY (START WITH LIMIT VALUE));

-- ---------- 4. Label them ----------
INSERT INTO fraud_labels (txn_id, fraud_pattern, label_source)
SELECT b.base + g.fid, g.fraud_pattern, 'INJECTED'
FROM   gen_fraud g CROSS JOIN gen_fraud_base b;

COMMIT;

-- ---------- 5. Verify ----------
-- Expect 7,700 labels, transactions now 799,700, fraud share about 0.96 percent:
SELECT (SELECT COUNT(*) FROM fraud_labels)  AS fraud_rows,
       (SELECT COUNT(*) FROM transactions)  AS total_txns,
       ROUND(100 * (SELECT COUNT(*) FROM fraud_labels) / (SELECT COUNT(*) FROM transactions), 2) AS fraud_pct
FROM   dual;

-- Per pattern: rows, distinct accounts, average amount, and how the status splits:
SELECT f.fraud_pattern,
       COUNT(*)                         AS n,
       COUNT(DISTINCT t.account_id)     AS accounts,
       ROUND(AVG(t.amount))             AS avg_amount,
       SUM(CASE WHEN t.status = 'SUCCESS'  THEN 1 ELSE 0 END) AS success,
       SUM(CASE WHEN t.status = 'REVERSED' THEN 1 ELSE 0 END) AS reversed,
       SUM(CASE WHEN t.status = 'FAILED'   THEN 1 ELSE 0 END) AS failed
FROM   fraud_labels f JOIN transactions t ON t.txn_id = f.txn_id
GROUP  BY f.fraud_pattern ORDER BY f.fraud_pattern;

-- Integrity, all should return 0:
SELECT COUNT(*) AS fraud_before_account_opened
FROM   fraud_labels f
JOIN   transactions t ON t.txn_id = f.txn_id
JOIN   accounts a     ON a.account_id = t.account_id
WHERE  t.txn_ts < a.opened_date;

SELECT COUNT(*) AS fraud_before_counterparty_opened
FROM   fraud_labels f
JOIN   transactions t ON t.txn_id = f.txn_id
JOIN   accounts a     ON a.account_id = t.counterparty_account_id
WHERE  t.txn_ts < a.opened_date;

SELECT COUNT(*) AS fraud_self_transfers
FROM   transactions t JOIN fraud_labels f ON f.txn_id = t.txn_id
WHERE  t.account_id = t.counterparty_account_id;

-- Does a rapid-send scenario look right? One account, several transfers minutes apart:
SELECT t.account_id, TO_CHAR(t.txn_ts, 'YYYY-MM-DD HH24:MI') AS ts, t.txn_type, t.amount, t.counterparty_account_id
FROM   transactions t
WHERE  t.account_id = (SELECT MIN(t2.account_id)
                       FROM   transactions t2 JOIN fraud_labels f ON f.txn_id = t2.txn_id
                       WHERE  f.fraud_pattern = 'RAPID_SENDS')
AND    t.txn_id IN (SELECT txn_id FROM fraud_labels WHERE fraud_pattern = 'RAPID_SENDS')
ORDER  BY t.txn_ts;

-- Hour of day for everything, with the fraud rows counted separately.
-- This also shows the shape of the normal traffic (expect a lunch peak at 12 to 13 and an
-- evening peak at 19 to 20), and the fraud column should bulge at 01 to 04:
SELECT TO_CHAR(t.txn_ts, 'HH24') AS hr,
       COUNT(*)                  AS txns,
       COUNT(f.txn_id)           AS fraud
FROM   transactions t LEFT JOIN fraud_labels f ON f.txn_id = t.txn_id
GROUP  BY TO_CHAR(t.txn_ts, 'HH24') ORDER BY 1;

-- ---------- Reset (ONLY to regenerate; blocks 2 to 4 are not re-run safe) ----------
-- DELETE FROM fraud_labels;
-- DELETE FROM transactions WHERE txn_id IN (SELECT b.base + g.fid FROM gen_fraud g CROSS JOIN gen_fraud_base b);
-- DELETE FROM gen_fraud;
-- COMMIT;

-- ---------- Cleanup (later, once the whole project is verified) ----------
-- DROP TABLE gen_fraud PURGE;
-- DROP TABLE gen_fraud_base PURGE;
-- DROP TABLE gen_accounts PURGE;
-- DROP TABLE gen_agents PURGE;
