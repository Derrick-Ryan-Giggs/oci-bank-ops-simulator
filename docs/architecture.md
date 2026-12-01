# Architecture

All data is synthetic. Region: US West (Phoenix).

## Diagram

```mermaid
flowchart TD
    F["make_dimensions.py<br/>Python and Faker, fixed seed"] -->|gzipped CSVs| O["Object Storage<br/>bank-platform-data, raw/"]
    O -->|DBMS_CLOUD.COPY_DATA| D
    V["OCI Vault<br/>bankapp password secret"] -. "read at sign-in" ..-> ADB

    subgraph ADB["Autonomous Database bankdb (Always Free), schema bankapp"]
        D["Dimension tables<br/>branches, agents, customers,<br/>kyc_records, accounts"]
        G["In-database SQL generation<br/>transactions, loans,<br/>loan_repayments, fraud_labels"]
        A["Materialized views and views"]
        M["Feature tables and<br/>Random Forest models"]
        S["Data Redaction and<br/>unified auditing"]

        D --> G
        D --> A
        G --> A
        D --> M
        G --> M
    end

    S -. protects .-> D
    A --> X["APEX app: Bank Operations<br/>public home page"]
    M -->|v_flagged_txn| X
```

## Data flow

1. **Generate dimensions.** `make_dimensions.py` creates branches, agents, customers, KYC records and accounts as gzipped CSVs.
2. **Load.** The files go to Object Storage and are loaded with `DBMS_CLOUD.COPY_DATA`.
3. **Generate facts.** SQL inside the database creates transactions, loans, repayments and labeled fraud, referencing the loaded accounts and customers.
4. **Analyze.** Materialized views and views serve the reporting queries.
5. **Detect fraud.** Feature tables feed in-database Random Forest models. Test scores of 0.3 or higher from version 2 appear in `v_flagged_txn`.
6. **Present.** The APEX app shows operations metrics and flagged transactions.

## Sign-in flow for `bankapp`

The `bankapp` password is stored in an OCI Vault secret, not set directly on the database user. When `bankapp` signs in, the database reads the secret using its resource principal. A dynamic group containing only this database, and a policy limited to this one secret, grant that access.

## Components

| Component | Detail |
|---|---|
| Compartment | `enterprise-platform` |
| Object Storage | Bucket `bank-platform-data`, prefix `raw/`, no delete lifecycle rules |
| Database | Always Free Autonomous Database `bankdb`, Transaction Processing |
| Dashboard | Oracle APEX, workspace `BANKAPP`, app `Bank Operations` |
| Vault | `bank-platform-vault` (not a virtual private vault), software-protected key `bank-platform-key`, secret `bankapp-password` |
| Access control | Dynamic group `bankdb-dg`, policy `bankdb-secret-policy` |
| Database credential | `BANKAPP_VAULT_CRED`, owned by `ADMIN` |

## Database users

| User | Role in the project |
|---|---|
| `ADMIN` | One-off setup only |
| `bankapp` | Owns all project objects. Password held in OCI Vault |
| `analyst_user` | Demonstrates redacted access (kept locked) |
| `compliance_user` | Demonstrates full access (kept locked) |

## Design decisions

| Decision | Reason |
|---|---|
| Faker for dimensions, SQL for bulk tables | Only small files cross the network; large tables are built where they live |
| Monthly interval partitioning on `transactions` | New months get partitions automatically |
| Time-based train and test split (1 July 2026) | The model is tested on later transactions than it trained on |
| Fraud labels in a separate table | Keeps ground truth apart from transaction data |
| Amounts rounded to the nearest 100 for features | Stops the model relying on a round-number artifact in the injected fraud |
| `STATUS` and `FEE` excluded from features | Not used as model inputs |
| `bankapp` password in OCI Vault | Keeps the password in a managed secret that only this database is granted to read through the project policy |
