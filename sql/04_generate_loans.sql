-- =====================================================================
-- 04_generate_loans.sql
-- Generate loans and their repayment schedules, entirely inside the database.
-- Run as BANKAPP in Database Actions > SQL with "Run Script" (F5).
-- Run the numbered blocks one at a time, each ONCE (see the reset notes at the end).
--
-- "Today" in this dataset is 2026-11-24, the last day of the transactions.
-- Interest is a flat annual rate on the principal, split evenly across the term.
-- =====================================================================

SET SERVEROUTPUT ON

-- ---------- 1. Loans: 20,000 loans for eligible customers ----------
-- Eligible = active customer, verified KYC, active wallet account opened by Aug 2026.
-- One loan per customer, disbursed to the wallet, between 2025-01-01 and 2026-10-31
-- and never earlier than 30 days after the account opened.
INSERT INTO loans (customer_id, account_id, principal, interest_rate, term_months, disbursed_date, status)
WITH elig AS (
  SELECT c.customer_id, a.account_id, a.opened_date, k.risk_tier
  FROM   customers c
  JOIN   kyc_records k ON k.customer_id = c.customer_id
                      AND k.verification_status = 'VERIFIED'
  JOIN   accounts a    ON a.customer_id = c.customer_id
                      AND a.account_type = 'WALLET'
                      AND a.status = 'ACTIVE'
  WHERE  c.status = 'ACTIVE'
  AND    a.opened_date <= DATE '2026-08-31'
),
picked AS (
  SELECT /*+ MATERIALIZE */
         e.*,
         DBMS_RANDOM.VALUE  AS r_pick,
         DBMS_RANDOM.VALUE  AS r_term,
         DBMS_RANDOM.VALUE  AS r_rate,
         DBMS_RANDOM.VALUE  AS r_date,
         DBMS_RANDOM.NORMAL AS z_prin
  FROM   elig e
),
ranked AS (
  SELECT p.*, ROW_NUMBER() OVER (ORDER BY p.r_pick) AS rn
  FROM   picked p
)
SELECT r.customer_id,
       r.account_id,
       -- long-tailed principal, rounded to the nearest 100, 1,000 to 500,000 KES
       GREATEST(1000, LEAST(500000, ROUND(EXP(9.6 + 0.8 * r.z_prin), -2))),
       -- annual flat rate: higher risk tier pays more
       CASE r.risk_tier WHEN 'LOW' THEN 14 WHEN 'MEDIUM' THEN 18 ELSE 24 END
         + CASE WHEN r.r_rate < 0.3 THEN 0 WHEN r.r_rate < 0.7 THEN 2 ELSE 4 END,
       -- mostly short digital-style loans
       CASE WHEN r.r_term < 0.30 THEN 1
            WHEN r.r_term < 0.45 THEN 2
            WHEN r.r_term < 0.70 THEN 3
            WHEN r.r_term < 0.90 THEN 6
            ELSE 12 END,
       GREATEST(DATE '2025-01-01', r.opened_date + 30)
         + FLOOR(r.r_date * (DATE '2026-10-31' - GREATEST(DATE '2025-01-01', r.opened_date + 30) + 1)),
       'ACTIVE'
FROM   ranked r
WHERE  r.rn <= 20000;

COMMIT;

SELECT COUNT(*) AS loans_created, MIN(disbursed_date) AS first_disbursed, MAX(disbursed_date) AS last_disbursed
FROM   loans;

-- ---------- 2. Repayment schedules ----------
-- One row per instalment (including future ones). Each loan gets a behaviour
-- based on its customer's KYC risk tier:
--   GOOD  pays on time or early, occasionally a few days late
--   LATE  often pays 3 to 20 days late, sometimes only half of the instalment
--   BAD   pays some instalments, then stops
-- Payments that would fall after 2026-11-24 are shown as not yet paid.
INSERT INTO loan_repayments (loan_id, due_date, paid_date, amount_due, amount_paid, arrears_flag)
WITH lb AS (
  SELECT /*+ MATERIALIZE */
         l.loan_id, l.principal, l.interest_rate, l.term_months, l.disbursed_date,
         k.risk_tier,
         DBMS_RANDOM.VALUE AS r_beh,
         DBMS_RANDOM.VALUE AS r_stop
  FROM   loans l
  JOIN   kyc_records k ON k.customer_id = l.customer_id
),
lbeh AS (
  SELECT b.*,
         CASE WHEN b.r_beh < CASE b.risk_tier WHEN 'LOW' THEN 0.03 WHEN 'MEDIUM' THEN 0.10 ELSE 0.25 END
              THEN 'BAD'
              WHEN b.r_beh < CASE b.risk_tier WHEN 'LOW' THEN 0.15 WHEN 'MEDIUM' THEN 0.35 ELSE 0.55 END
              THEN 'LATE'
              ELSE 'GOOD' END                                   AS behavior,
         -- BAD loans pay this many instalments (0 to term-1) and then stop
         FLOOR(b.r_stop * b.term_months)                        AS paid_before_stop,
         ROUND((b.principal + b.principal * b.interest_rate / 100 * b.term_months / 12)
               / b.term_months, 2)                              AS installment
  FROM   lb b
),
inst AS (
  SELECT /*+ MATERIALIZE */
         x.*, n.k,
         DBMS_RANDOM.VALUE AS r_late,
         DBMS_RANDOM.VALUE AS r_days,
         DBMS_RANDOM.VALUE AS r_part
  FROM   lbeh x
  JOIN   (SELECT LEVEL AS k FROM dual CONNECT BY LEVEL <= 12) n
         ON n.k <= x.term_months
),
calc AS (
  SELECT i.loan_id,
         i.installment,
         ADD_MONTHS(i.disbursed_date, i.k) AS due_date,
         ADD_MONTHS(i.disbursed_date, i.k)
           + CASE i.behavior
               WHEN 'LATE' THEN CASE WHEN i.r_late < 0.5
                                     THEN 3 + FLOOR(i.r_days * 18)
                                     ELSE -FLOOR(i.r_days * 3) END
               WHEN 'GOOD' THEN CASE WHEN i.r_late < 0.05
                                     THEN 1 + FLOOR(i.r_days * 5)
                                     ELSE -FLOOR(i.r_days * 3) END
               ELSE -FLOOR(i.r_days * 3)
             END                                                AS pay_date,
         CASE WHEN i.behavior = 'BAD' AND i.k > i.paid_before_stop THEN 'NONE'
              WHEN i.behavior = 'LATE' AND i.r_part < 0.06       THEN 'PARTIAL'
              ELSE 'FULL' END                                    AS pay_kind
  FROM   inst i
)
SELECT c.loan_id,
       c.due_date,
       CASE WHEN c.pay_kind <> 'NONE' AND c.pay_date <= DATE '2026-11-24'
            THEN c.pay_date END                                  AS paid_date,
       c.installment                                             AS amount_due,
       CASE WHEN c.pay_kind = 'NONE' OR c.pay_date > DATE '2026-11-24' THEN 0
            WHEN c.pay_kind = 'PARTIAL' THEN ROUND(c.installment * 0.5, 2)
            ELSE c.installment END                               AS amount_paid,
       CASE WHEN (c.pay_kind IN ('NONE', 'PARTIAL') OR c.pay_date > DATE '2026-11-24')
             AND c.due_date <= DATE '2026-11-24'
            THEN 'Y' ELSE 'N' END                                AS arrears_flag
FROM   calc c;

COMMIT;

SELECT COUNT(*) AS repayment_rows FROM loan_repayments;

-- ---------- 3. Set each loan's status from its repayment history ----------
--   CLEARED      every instalment fully paid
--   WRITTEN_OFF  oldest overdue instalment more than 180 days late
--   DEFAULTED    3 or more instalments in arrears, or oldest overdue more than 90 days late
--   ACTIVE       everything else
MERGE INTO loans l
USING (
  SELECT loan_id,
         CASE WHEN unpaid_cnt = 0 THEN 'CLEARED'
              WHEN oldest_overdue IS NOT NULL
               AND DATE '2026-11-24' - oldest_overdue > 180 THEN 'WRITTEN_OFF'
              WHEN arrears_cnt >= 3
                OR (oldest_overdue IS NOT NULL
                    AND DATE '2026-11-24' - oldest_overdue > 90) THEN 'DEFAULTED'
              ELSE 'ACTIVE' END AS new_status
  FROM (
    SELECT loan_id,
           COUNT(CASE WHEN amount_paid < amount_due THEN 1 END)  AS unpaid_cnt,
           COUNT(CASE WHEN arrears_flag = 'Y' THEN 1 END)        AS arrears_cnt,
           MIN(CASE WHEN arrears_flag = 'Y' THEN due_date END)   AS oldest_overdue
    FROM   loan_repayments
    GROUP  BY loan_id
  )
) s
ON (l.loan_id = s.loan_id)
WHEN MATCHED THEN UPDATE SET l.status = s.new_status;

COMMIT;

-- ---------- 4. Verify ----------
-- Expect 20,000 loans and roughly 70,000 to 80,000 repayment rows:
SELECT (SELECT COUNT(*) FROM loans)           AS loans,
       (SELECT COUNT(*) FROM loan_repayments) AS repayments
FROM   dual;

-- Term mix (expect about 30% / 15% / 25% / 20% / 10% for 1 / 2 / 3 / 6 / 12 months):
SELECT term_months, COUNT(*) AS n, ROUND(AVG(principal)) AS avg_principal
FROM   loans GROUP BY term_months ORDER BY term_months;

-- Status mix. Expect mostly CLEARED and ACTIVE; DEFAULTED plus WRITTEN_OFF
-- somewhere around 5 to 15 percent of loans:
SELECT status, COUNT(*) AS n, ROUND(100 * RATIO_TO_REPORT(COUNT(*)) OVER (), 1) AS pct,
       ROUND(SUM(principal)) AS total_principal
FROM   loans GROUP BY status ORDER BY n DESC;

-- Average rate by risk tier (expect LOW about 16, MEDIUM about 20, HIGH about 26):
SELECT k.risk_tier, COUNT(*) AS n, ROUND(AVG(l.interest_rate), 1) AS avg_rate
FROM   loans l JOIN kyc_records k ON k.customer_id = l.customer_id
GROUP  BY k.risk_tier ORDER BY 1;

-- Integrity checks, all should return 0:
SELECT COUNT(*) AS wrong_instalment_count
FROM   loans l
WHERE  l.term_months <> (SELECT COUNT(*) FROM loan_repayments r WHERE r.loan_id = l.loan_id);

SELECT COUNT(*) AS paid_in_the_future
FROM   loan_repayments WHERE paid_date > DATE '2026-11-24';

SELECT COUNT(*) AS inconsistent_payment_rows
FROM   loan_repayments
WHERE  (paid_date IS NULL AND amount_paid > 0)
   OR  (paid_date IS NOT NULL AND amount_paid = 0)
   OR  amount_paid > amount_due;

SELECT COUNT(*) AS disbursed_before_account_opened
FROM   loans l JOIN accounts a ON a.account_id = l.account_id
WHERE  l.disbursed_date < a.opened_date;

-- Portfolio at risk: share of outstanding principal sitting in loans with any arrears
-- (a number your dashboard can show later):
SELECT ROUND(100 * SUM(CASE WHEN l.loan_id IN (SELECT loan_id FROM loan_repayments WHERE arrears_flag = 'Y')
                            THEN l.principal ELSE 0 END) / SUM(l.principal), 1) AS pct_principal_with_arrears
FROM   loans l
WHERE  l.status IN ('ACTIVE', 'DEFAULTED', 'WRITTEN_OFF');

-- ---------- Reset (ONLY if you need to regenerate; blocks 1 to 3 are not re-run safe) ----------
-- DELETE FROM loan_repayments;
-- DELETE FROM loans;
-- COMMIT;
