-- =====================================================================
-- 07_security.sql
-- Phase 7: roles, least-privilege access, PII masking (Data Redaction) and auditing.
--
-- WHO RUNS WHAT (sign out and back in between parts, Run Script / F5):
--   Part A   ADMIN                    roles, two test users, grants
--   Part B   BANKAPP                  restricted view, grants to roles, redaction policies
--   Part C   ADMIN                    audit policies
--   Part D1  ANALYST_USER             tests: sees masked data, cannot change anything
--   Part D2  COMPLIANCE_USER          tests: sees real data
--   Part E   ADMIN                    read the audit trail
--
-- Replace the two <password> placeholders in Part A with strong passwords
-- (12 to 30 characters, upper case, lower case and a number). Keep them in your
-- password manager.
-- =====================================================================


-- =====================================================================
-- PART A: run as ADMIN
-- =====================================================================

CREATE ROLE bank_analyst;
CREATE ROLE bank_compliance;

GRANT CREATE SESSION TO bank_analyst;
GRANT CREATE SESSION TO bank_compliance;

CREATE USER analyst_user    IDENTIFIED BY "<password>";
CREATE USER compliance_user IDENTIFIED BY "<password>";

GRANT bank_analyst    TO analyst_user;
GRANT bank_compliance TO compliance_user;

-- Lets BANKAPP create redaction policies on its own tables
GRANT EXECUTE ON DBMS_REDACT TO bankapp;
-- Newer Oracle versions also require this privilege
GRANT ADMINISTER REDACTION POLICY ON SCHEMA bankapp TO bankapp;

-- Lets the two users sign in to Database Actions
BEGIN
  ORDS.ENABLE_SCHEMA(p_enabled => TRUE, p_schema => 'ANALYST_USER',
                     p_url_mapping_pattern => 'analyst', p_auto_rest_auth => TRUE);
  ORDS.ENABLE_SCHEMA(p_enabled => TRUE, p_schema => 'COMPLIANCE_USER',
                     p_url_mapping_pattern => 'compliance', p_auto_rest_auth => TRUE);
  COMMIT;
END;
/


-- =====================================================================
-- PART B: run as BANKAPP
-- =====================================================================

-- Analysts get risk data without the ID numbers: a restricted view
CREATE OR REPLACE VIEW v_kyc_risk AS
SELECT kyc_id, customer_id, id_type, verification_status, risk_tier, verified_date
FROM   kyc_records;

-- Read-only access for analysts and compliance (no INSERT, UPDATE or DELETE for anyone)
GRANT SELECT ON branches            TO bank_analyst, bank_compliance;
GRANT SELECT ON agents              TO bank_analyst, bank_compliance;
GRANT SELECT ON customers           TO bank_analyst, bank_compliance;
GRANT SELECT ON accounts            TO bank_analyst, bank_compliance;
GRANT SELECT ON transactions        TO bank_analyst, bank_compliance;
GRANT SELECT ON loans               TO bank_analyst, bank_compliance;
GRANT SELECT ON loan_repayments     TO bank_analyst, bank_compliance;
GRANT SELECT ON fraud_labels        TO bank_analyst, bank_compliance;
GRANT SELECT ON v_kyc_risk          TO bank_analyst, bank_compliance;
GRANT SELECT ON v_daily_trend       TO bank_analyst, bank_compliance;
GRANT SELECT ON v_monthly_summary   TO bank_analyst, bank_compliance;
GRANT SELECT ON v_agent_leaderboard TO bank_analyst, bank_compliance;
GRANT SELECT ON v_loan_vintage      TO bank_analyst, bank_compliance;
GRANT SELECT ON mv_daily_volume     TO bank_analyst, bank_compliance;
GRANT SELECT ON mv_county_monthly   TO bank_analyst, bank_compliance;
GRANT SELECT ON mv_agent_monthly    TO bank_analyst, bank_compliance;
GRANT SELECT ON mv_loan_vintage     TO bank_analyst, bank_compliance;
GRANT SELECT ON mv_fraud_monthly    TO bank_analyst, bank_compliance;

-- Only compliance can read the raw KYC table (with real ID numbers)
GRANT SELECT ON kyc_records TO bank_compliance;

-- Data Redaction: mask PII for everyone except the owner (BANKAPP, for loads and
-- maintenance) and anyone holding the BANK_COMPLIANCE role.
--   phone          +254*****5678
--   email          *****@example.com
--   date_of_birth  replaced by a fixed placeholder date
--   id_number      every letter or digit replaced by *
BEGIN
  DBMS_REDACT.ADD_POLICY(
    object_schema          => 'BANKAPP',
    object_name            => 'CUSTOMERS',
    policy_name            => 'REDACT_CUSTOMER_PII',
    column_name            => 'PHONE',
    function_type          => DBMS_REDACT.REGEXP,
    expression             => 'SYS_CONTEXT(''USERENV'',''SESSION_USER'') <> ''BANKAPP'' '
                           || 'AND SYS_CONTEXT(''SYS_SESSION_ROLES'',''BANK_COMPLIANCE'') = ''FALSE''',
    regexp_pattern         => '(\+254)([0-9]{5})([0-9]{4})',
    regexp_replace_string  => '\1*****\3',
    regexp_position        => DBMS_REDACT.RE_BEGINNING,
    regexp_occurrence      => DBMS_REDACT.RE_FIRST,
    regexp_match_parameter => DBMS_REDACT.RE_CASE_SENSITIVE);

  DBMS_REDACT.ALTER_POLICY(
    object_schema          => 'BANKAPP',
    object_name            => 'CUSTOMERS',
    policy_name            => 'REDACT_CUSTOMER_PII',
    action                 => DBMS_REDACT.ADD_COLUMN,
    column_name            => 'EMAIL',
    function_type          => DBMS_REDACT.REGEXP,
    regexp_pattern         => '^[^@]+',
    regexp_replace_string  => '*****',
    regexp_position        => DBMS_REDACT.RE_BEGINNING,
    regexp_occurrence      => DBMS_REDACT.RE_FIRST,
    regexp_match_parameter => DBMS_REDACT.RE_CASE_SENSITIVE);

  DBMS_REDACT.ALTER_POLICY(
    object_schema          => 'BANKAPP',
    object_name            => 'CUSTOMERS',
    policy_name            => 'REDACT_CUSTOMER_PII',
    action                 => DBMS_REDACT.ADD_COLUMN,
    column_name            => 'DATE_OF_BIRTH',
    function_type          => DBMS_REDACT.FULL);

  DBMS_REDACT.ADD_POLICY(
    object_schema          => 'BANKAPP',
    object_name            => 'KYC_RECORDS',
    policy_name            => 'REDACT_KYC_ID',
    column_name            => 'ID_NUMBER',
    function_type          => DBMS_REDACT.REGEXP,
    expression             => 'SYS_CONTEXT(''USERENV'',''SESSION_USER'') <> ''BANKAPP'' '
                           || 'AND SYS_CONTEXT(''SYS_SESSION_ROLES'',''BANK_COMPLIANCE'') = ''FALSE''',
    regexp_pattern         => '[0-9A-Za-z]',
    regexp_replace_string  => '*',
    regexp_position        => DBMS_REDACT.RE_BEGINNING,
    regexp_occurrence      => DBMS_REDACT.RE_ALL,
    regexp_match_parameter => DBMS_REDACT.RE_CASE_SENSITIVE);
END;
/

-- Sanity check: as BANKAPP you should still see real values (the owner is excluded)
SELECT customer_id, phone, email, date_of_birth FROM customers FETCH FIRST 3 ROWS ONLY;


-- =====================================================================
-- PART C: run as ADMIN
-- =====================================================================

-- Who reads personal data: every SELECT on customers or kyc_records by the two test users
CREATE AUDIT POLICY pol_bank_pii_access
  ACTIONS SELECT ON bankapp.customers, SELECT ON bankapp.kyc_records;
AUDIT POLICY pol_bank_pii_access BY analyst_user, compliance_user;

-- Who changes the books: any UPDATE or DELETE on loans, accounts or transactions, by anyone
CREATE AUDIT POLICY pol_bank_data_changes
  ACTIONS UPDATE ON bankapp.loans,        DELETE ON bankapp.loans,
          UPDATE ON bankapp.accounts,     DELETE ON bankapp.accounts,
          UPDATE ON bankapp.transactions, DELETE ON bankapp.transactions;
AUDIT POLICY pol_bank_data_changes;

-- Confirm both are switched on, and the redaction policies exist:
SELECT policy_name, enabled_option, entity_name
FROM   audit_unified_enabled_policies
WHERE  policy_name LIKE 'POL_BANK%';

SELECT object_name, policy_name, enable FROM redaction_policies WHERE object_owner = 'BANKAPP';
SELECT object_name, column_name, function_type FROM redaction_columns WHERE object_owner = 'BANKAPP';


-- =====================================================================
-- PART D1: sign in as ANALYST_USER and run
-- Expect: masked phone, email and date of birth.
-- =====================================================================
SELECT customer_id, first_name, last_name, phone, email, date_of_birth
FROM   bankapp.customers FETCH FIRST 5 ROWS ONLY;

-- Works, and has no ID numbers in it:
SELECT * FROM bankapp.v_kyc_risk FETCH FIRST 5 ROWS ONLY;

-- Works (aggregated reporting is what analysts are for):
SELECT * FROM bankapp.v_monthly_summary ORDER BY txn_month;

-- Expect ORA-00942 (table or view does not exist): analysts cannot see raw KYC
SELECT id_number FROM bankapp.kyc_records FETCH FIRST 1 ROWS ONLY;

-- Expect ORA-01031 (insufficient privileges): nobody can change the books from here
DELETE FROM bankapp.loans WHERE 1 = 0;


-- =====================================================================
-- PART D2: sign in as COMPLIANCE_USER and run
-- Expect: real phone, email and date of birth, and real ID numbers.
-- =====================================================================
SELECT customer_id, first_name, last_name, phone, email, date_of_birth
FROM   bankapp.customers FETCH FIRST 5 ROWS ONLY;

SELECT kyc_id, id_type, id_number, verification_status, risk_tier
FROM   bankapp.kyc_records FETCH FIRST 5 ROWS ONLY;


-- =====================================================================
-- PART E: sign back in as ADMIN and read the audit trail
-- =====================================================================
BEGIN
  DBMS_AUDIT_MGMT.FLUSH_UNIFIED_AUDIT_TRAIL;
END;
/

-- Expect rows for the SELECTs by analyst_user and compliance_user, and the failed
-- DELETE by analyst_user (return code 1031):
SELECT event_timestamp, dbusername, action_name, object_name, return_code
FROM   unified_audit_trail
WHERE  unified_audit_policies LIKE '%POL_BANK%'
ORDER  BY event_timestamp DESC
FETCH  FIRST 20 ROWS ONLY;

-- =====================================================================
-- Notes
-- * Redaction masks what a query RETURNS. It is not the only line of defence: a
--   determined analyst could still probe with WHERE clauses, for example
--   WHERE phone LIKE '+25471%', so the really sensitive raw tables (kyc_records) are
--   also withheld from analysts entirely.
-- * After testing, and before exposing the database through a public app, lock
--   the two demo users (ADMIN). Undo with ACCOUNT UNLOCK.
--     ALTER USER analyst_user    ACCOUNT LOCK;
--     ALTER USER compliance_user ACCOUNT LOCK;
-- * To undo the redaction policies (BANKAPP):
--     EXEC DBMS_REDACT.DROP_POLICY('BANKAPP', 'CUSTOMERS',   'REDACT_CUSTOMER_PII');
--     EXEC DBMS_REDACT.DROP_POLICY('BANKAPP', 'KYC_RECORDS', 'REDACT_KYC_ID');
-- =====================================================================
