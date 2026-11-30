-- =====================================================================
-- 02_load_dimensions.sql
-- Load the Faker dimension CSVs from Object Storage into BANKAPP tables.
-- Run as BANKAPP in Database Actions > SQL. Run the blocks one at a time.
--
-- Replace the placeholders before running:
--   <oci-username>   your OCI sign-in username (see the note in step 1)
--   <auth-token>     an OCI Auth Token (Profile > My profile > Auth tokens)
--   <namespace>      the Object Storage namespace shown on the bucket details page
-- Never paste the token anywhere except this worksheet, and do not save the
-- edited file to GitHub.
-- =====================================================================

-- ---------- 1. Credential (run once) ----------
-- If you sign in through an identity domain or federated login, the username
-- may need a prefix such as  oracleidentitycloudservice/you@example.com
-- (check the username shown on your profile page).
BEGIN
  DBMS_CLOUD.CREATE_CREDENTIAL(
    credential_name => 'OBJ_STORE_CRED',
    username        => '<oci-username>',
    password        => '<auth-token>'
  );
END;
/

-- ---------- 2. Quick access test (should list 5 files) ----------
SELECT object_name, bytes
FROM   DBMS_CLOUD.LIST_OBJECTS(
         'OBJ_STORE_CRED',
         'https://objectstorage.us-phoenix-1.oraclecloud.com/n/<namespace>/b/bank-platform-data/o/raw/');

-- ---------- 3. Load in foreign-key order ----------
-- Each CSV has a header row and its columns are in the same order as the table.
BEGIN
  DBMS_CLOUD.COPY_DATA(
    table_name      => 'BRANCHES',
    credential_name => 'OBJ_STORE_CRED',
    file_uri_list   => 'https://objectstorage.us-phoenix-1.oraclecloud.com/n/<namespace>/b/bank-platform-data/o/raw/branches.csv.gz',
    format          => JSON_OBJECT('type' VALUE 'csv', 'skipheaders' VALUE '1',
                                   'dateformat' VALUE 'YYYY-MM-DD',
                                   'compression' VALUE 'gzip', 'rejectlimit' VALUE '0'));
END;
/

BEGIN
  DBMS_CLOUD.COPY_DATA(
    table_name      => 'AGENTS',
    credential_name => 'OBJ_STORE_CRED',
    file_uri_list   => 'https://objectstorage.us-phoenix-1.oraclecloud.com/n/<namespace>/b/bank-platform-data/o/raw/agents.csv.gz',
    format          => JSON_OBJECT('type' VALUE 'csv', 'skipheaders' VALUE '1',
                                   'dateformat' VALUE 'YYYY-MM-DD',
                                   'compression' VALUE 'gzip', 'rejectlimit' VALUE '0'));
END;
/

BEGIN
  DBMS_CLOUD.COPY_DATA(
    table_name      => 'CUSTOMERS',
    credential_name => 'OBJ_STORE_CRED',
    file_uri_list   => 'https://objectstorage.us-phoenix-1.oraclecloud.com/n/<namespace>/b/bank-platform-data/o/raw/customers.csv.gz',
    format          => JSON_OBJECT('type' VALUE 'csv', 'skipheaders' VALUE '1',
                                   'dateformat' VALUE 'YYYY-MM-DD',
                                   'compression' VALUE 'gzip', 'rejectlimit' VALUE '0'));
END;
/

-- verified_date (the last column) is empty for unverified customers, which
-- fails with ORA-20003 / KUP-04023 unless ignoremissingcolumns is set.
BEGIN
  DBMS_CLOUD.COPY_DATA(
    table_name      => 'KYC_RECORDS',
    credential_name => 'OBJ_STORE_CRED',
    file_uri_list   => 'https://objectstorage.us-phoenix-1.oraclecloud.com/n/<namespace>/b/bank-platform-data/o/raw/kyc_records.csv.gz',
    format          => JSON_OBJECT('type' VALUE 'csv', 'skipheaders' VALUE '1',
                                   'dateformat' VALUE 'YYYY-MM-DD',
                                   'compression' VALUE 'gzip', 'rejectlimit' VALUE '0',
                                   'ignoremissingcolumns' VALUE 'true'));
END;
/

BEGIN
  DBMS_CLOUD.COPY_DATA(
    table_name      => 'ACCOUNTS',
    credential_name => 'OBJ_STORE_CRED',
    file_uri_list   => 'https://objectstorage.us-phoenix-1.oraclecloud.com/n/<namespace>/b/bank-platform-data/o/raw/accounts.csv.gz',
    format          => JSON_OBJECT('type' VALUE 'csv', 'skipheaders' VALUE '1',
                                   'dateformat' VALUE 'YYYY-MM-DD',
                                   'compression' VALUE 'gzip', 'rejectlimit' VALUE '0'));
END;
/

-- ---------- 4. Verify ----------
-- Expected: branches 150, agents 2000, customers 50000, kyc_records 50000, accounts 70000
SELECT 'BRANCHES' AS tbl, COUNT(*) AS n FROM branches
UNION ALL SELECT 'AGENTS',      COUNT(*) FROM agents
UNION ALL SELECT 'CUSTOMERS',   COUNT(*) FROM customers
UNION ALL SELECT 'KYC_RECORDS', COUNT(*) FROM kyc_records
UNION ALL SELECT 'ACCOUNTS',    COUNT(*) FROM accounts;

-- Every foreign key was enforced during the load. A quick sanity check on the mix:
SELECT account_type, status, COUNT(*) AS n FROM accounts GROUP BY account_type, status ORDER BY 1, 2;

-- If a load fails midway, see what went wrong (latest operations first):
-- SELECT table_name, status, rows_loaded, logfile_table, badfile_table
-- FROM user_load_operations ORDER BY id DESC;
-- Then clear the partly loaded table and re-run that block, e.g.:
-- DELETE FROM accounts; COMMIT;
