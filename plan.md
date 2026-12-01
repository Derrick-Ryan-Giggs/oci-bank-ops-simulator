# OCI Enterprise Project: Mobile Money and Retail Banking Platform

A synthetic, bank-and-telco-style platform on Oracle Cloud (OCI), built to practice enterprise Oracle skills while staying inside the Always Free tier.

- **Region:** US West (Phoenix), home region
- **Compartment:** `enterprise-platform`
- **Budget:** 1 EUR per month on the whole tenancy, alerts on forecasted and actual spend at 100%
- **Data size target:** about 1 million rows, a few hundred MB in the database
- **Follow-on projects:** (2) E-commerce on MySQL HeatWave, (3) streaming events and application hosting

---

## 1. Goals

1. Model a realistic Kenyan retail bank and mobile money system with proper keys, constraints, and partitioning.
2. Practice the Oracle features enterprises rely on: partitioning, materialized views, data redaction, auditing, role separation.
3. Load data both ways: from Object Storage (`DBMS_CLOUD`) and generated in-database (SQL and PL/SQL).
4. Deliver an operations dashboard and one ML feature (fraud or anomaly flag, optional loan default score).
5. Keep every resource Always Free eligible so the project survives after credits expire.

## 2. Guardrails (cost and data safety)

- Create only Always Free eligible resources. Label each resource as Always Free or not before creating it.
- Do not create a lifecycle rule that deletes objects, except scoped to a `tmp/` prefix only.
- Keep the generator script in GitHub with a fixed seed so everything is re-creatable. Generated CSVs stay out of GitHub.
- No downloads over a few MB. State the size before any download. The only expected download is the ADB wallet (a few KB), and only if a local client is needed.
- Always Free Autonomous Database may be stopped after a period of inactivity and reclaimed if left stopped long enough. Check the current Always Free docs for exact limits, and plan a small recurring query or manual restart after credits end.
- Never use the ADMIN user for the app or dashboard. Use a dedicated schema user.
- Never put passwords or tokens in scripts or in GitHub. The schema user's password is held in OCI Vault.

## 3. Architecture

```
Python + Faker (local)
   |  gzipped CSVs (a few MB)
   v
Object Storage bucket (raw/, curated/, tmp/)
   |  DBMS_CLOUD.COPY_DATA
   v
Autonomous Database (Always Free)
   |-- staging tables
   |-- core schema (branches, agents, customers, kyc, accounts)
   |-- in-database generation (transactions, loans, repayments, fraud labels)
   |-- materialized views (daily and monthly reporting)
   |-- redaction policies + roles (analyst vs compliance)
   |-- OML model (fraud / anomaly)
   v
APEX dashboard (operations view for branch managers)

OCI Vault secret  -->  bankapp sign-in (read by the database through a resource principal)
```

## 4. Data model

| Table | Approx rows | Source | Notes |
|---|---|---|---|
| branches | 150 | Faker + Kenyan lists | County, town, branch code |
| agents | 2,000 | Faker + Kenyan lists | Linked to branch, agent code, float limit |
| customers | 50,000 | Faker + Kenyan lists | Name, `+254` phone, DOB, county |
| kyc_records | 50,000 | Faker | ID number (masked later), verification status, risk tier |
| accounts | 70,000 | Faker | Wallet and savings types, open date, status |
| transactions | 800,000 | In-database SQL | Partitioned by month; types: send, receive, cash-in, cash-out, bill pay, airtime |
| loans | 20,000 | In-database SQL | Amount, rate, term, status |
| loan_repayments | 74,979 | In-database SQL | Due date, paid date, amount, arrears flag |
| fraud_labels | about 1% of transactions | In-database SQL | Separate table, ground truth for ML |
| audit_log | as generated | Oracle auditing | Who accessed what |

Constraints: primary keys on all tables, foreign keys from transactions to accounts, accounts to customers, agents to branches, loans to customers, repayments to loans. Check constraints on status and type columns.

## 5. Realism rules for generated data

- **Skewed activity:** a few heavy users, many light users. Amounts follow a long-tailed distribution.
- **Time patterns:** lunchtime and evening peaks, month-end and salary-day spikes, weekends lower for business accounts.
- **Geography:** counties and towns drawn from a Kenyan list, with Nairobi, Mombasa, Kisumu, Nakuru weighted higher.
- **Injected fraud patterns:** rapid repeated sends, large cash-outs from new accounts, odd-hour bursts, many small sends to one recipient. Each labeled in `fraud_labels`.
- **Referential integrity:** every transaction references a real account created by the Faker load.

## 6. Phases

Each phase has a "done when" check. Tick the box in section 10 as we go.

### Phase 1: Safe foundation (console)
- Create compartment `enterprise-platform` (Identity and Security, Compartments).
- Create a 1 EUR budget on the tenancy with forecasted and actual spend alerts at 100%, emailed to you.
- **Done when:** the compartment exists and the budget shows active with its alert rules.

### Phase 2: Landing zone and database (console)
- Create an Object Storage bucket in `enterprise-platform` with `raw/` and `curated/` prefixes. No delete lifecycle rule.
- Provision an Always Free Autonomous Database (confirm the Always Free toggle is on) in the same compartment.
- Open Database Actions and create a non-admin schema user `bankapp` with a quota on the data tablespace.
- **Done when:** you can log in to Database Actions as `bankapp` and run `SELECT 1 FROM dual`.

### Phase 3: Schema design (SQL)
- Write DDL for all tables with keys, foreign keys, and check constraints.
- Partition `transactions` by month using interval partitioning.
- Create indexes for the main access paths (account and date, customer lookups).
- **Done when:** the DDL runs cleanly and a query against the data dictionary lists all tables and partitions.

### Phase 4: Dimension data via Object Storage (Python + SQL)
- Faker script builds the Kenyan dimension CSVs (branches, agents, customers, kyc, accounts) with fixed random seed.
- Gzip and upload to `raw/`.
- Create a `DBMS_CLOUD` credential and load with `DBMS_CLOUD.COPY_DATA` into staging, then insert into core tables.
- **Done when:** row counts in the database match the CSV line counts.

### Phase 5: In-database generation (SQL and PL/SQL)
- Generate transactions in monthly batches using a row generator and `DBMS_RANDOM`, joining to real accounts.
- Generate loans and repayments from eligible customers.
- Inject fraud patterns and write `fraud_labels`.
- Commit per batch so a timeout loses little work.
- **Done when:** about 800k transactions exist, zero foreign key violations, fraud rate is near 1%.

### Phase 6: Analytics layer (SQL)
- Build materialized views: daily volume by type and county, monthly loan book and arrears, top agents by volume.
- Add a few analytical queries using window functions (running balances, rank by agent).
- **Done when:** reporting queries return fast from the materialized views and match the base table totals.

### Phase 7: Security and governance
- Create roles: `analyst_role` (masked PII) and `compliance_role` (full access).
- Apply `DBMS_REDACT` policies on phone number and ID number for analysts.
- Enable unified auditing on sensitive tables.
- Move the schema password into OCI Vault if the free tier allows, or document the plan (done on 1 December 2026).
- **Done when:** an analyst login sees masked phone and ID values and a compliance login sees the real ones, and audit records show the access.

### Phase 8: Dashboard (APEX)
- Build an operations app reading only the curated views: volume trends, county map or chart, loan arrears, flagged transactions.
- **Done when:** the app loads with the app schema (not ADMIN) and the charts match the SQL results.

### Phase 9: ML feature (OML)
- Train a fraud or anomaly model using `fraud_labels` as ground truth, hold out a test set.
- Write predictions back to a table and show them in the dashboard.
- Optional: loan default scoring.
- **Done when:** predictions are stored and the dashboard shows flagged transactions with a score.

### Phase 10: Wrap-up
- Document the project in a GitHub README with architecture diagram, scripts, and lessons learned.
- Add a keep-alive plan for the post-credit Always Free period.
- Review costs and confirm only Always Free resources remain.
- **Done when:** the repo is public-ready and the cost review shows no paid resources.

## 7. Repository layout

```
oci-bank-ops-simulator/
  README.md
  plan.md
  .gitignore
  generator/
    make_dimensions.py
  sql/
    01_schema.sql
    02_load_dimensions.sql
    03_generate_transactions.sql
    04_generate_loans.sql
    05_fraud_labels.sql
    06_analytics.sql
    07_security.sql
    08_ml.sql
  docs/
    architecture.md
```

## 8. Risks and open questions

- Faker has no Kenyan locale as far as we know, so we supply our own name, county, and phone lists.
- Free-tier compute is small, so bulk inserts run in batches and may take a minute or two each.
- APEX and OML availability on the Always Free ADB should be confirmed when we reach those phases.
- Credits may hide spend from the budget. The real protection is creating only Always Free resources.

## 9. After this project

- **Project 2:** E-commerce application on MySQL HeatWave, with images in Object Storage and a backend behind API Gateway. Reuse the compartment, bucket, and security practices from here.
- **Project 3:** Streaming events (OCI Streaming), Functions, Notifications, and Monitoring to add a live transaction feed and alerting around this platform.

## 10. Progress tracker

- [x] Phase 1: compartment and 1 EUR budget
- [x] Phase 2: bucket, Always Free ADB, schema user
- [x] Phase 3: schema DDL and partitioning
- [x] Phase 4: Faker dimensions loaded from Object Storage
- [x] Phase 5: in-database transactions, loans, repayments, fraud labels
- [x] Phase 6: materialized views and analytics queries
- [x] Phase 7: roles, redaction, auditing, schema password moved to OCI Vault
- [x] Phase 8: APEX dashboard
- [x] Phase 9: OML fraud model
- [ ] Phase 10: documentation and cost review

## 11. Decisions log

- Region: Phoenix (home region, required for Always Free).
- Domain: mobile money and retail banking, synthetic data.
- Data split: Faker for dimensions (about 120k rows), in-database SQL for bulk tables (about 880k rows).
- Budget: 1 EUR per month with forecasted and actual alerts.
- Fresh project: the earlier sovereign debt and climate ideas were dropped.
- Repository: no `data/` folder or `kenya_lists.py`; the name lists are inside `make_dimensions.py`. The analytics script is `06_analytics.sql`.
- Vault: `bankapp` uses secret-based password authentication with a software-protected key. No virtual private vault (billable). The policy allows reading one secret only.
