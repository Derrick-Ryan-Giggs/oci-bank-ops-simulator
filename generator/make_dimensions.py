# /// script
# requires-python = ">=3.10"
# dependencies = ["faker"]
# ///
"""
Generate the Kenyan dimension data for the OCI banking platform.

Run with:  uv run make_dimensions.py
Output:    out/branches.csv.gz, agents.csv.gz, customers.csv.gz,
           kyc_records.csv.gz, accounts.csv.gz

All people, phone numbers and ID numbers are synthetic. Random numbers can
coincide with real ones by chance, so keep the CSVs out of GitHub and commit
only this script (the fixed seed makes the output reproducible).
"""
import argparse
import csv
import gzip
import random
from datetime import date, timedelta
from pathlib import Path

from faker import Faker

# County -> towns (first town is the county HQ). Weight controls how often a
# county is picked; counties not listed in WEIGHTS get 1.
COUNTIES = {
    "Mombasa": ["Mombasa", "Nyali", "Likoni"],
    "Kwale": ["Kwale", "Ukunda"],
    "Kilifi": ["Kilifi", "Malindi", "Mtwapa"],
    "Tana River": ["Hola"],
    "Lamu": ["Lamu"],
    "Taita-Taveta": ["Voi", "Wundanyi"],
    "Garissa": ["Garissa"],
    "Wajir": ["Wajir"],
    "Mandera": ["Mandera"],
    "Marsabit": ["Marsabit"],
    "Isiolo": ["Isiolo"],
    "Meru": ["Meru", "Maua"],
    "Tharaka-Nithi": ["Chuka"],
    "Embu": ["Embu", "Runyenjes"],
    "Kitui": ["Kitui", "Mwingi"],
    "Machakos": ["Machakos", "Athi River", "Kangundo"],
    "Makueni": ["Wote", "Emali"],
    "Nyandarua": ["Ol Kalou", "Engineer"],
    "Nyeri": ["Nyeri", "Karatina"],
    "Kirinyaga": ["Kerugoya", "Wanguru"],
    "Murang'a": ["Murang'a", "Kenol"],
    "Kiambu": ["Kiambu", "Thika", "Ruiru", "Limuru"],
    "Turkana": ["Lodwar", "Kakuma"],
    "West Pokot": ["Kapenguria"],
    "Samburu": ["Maralal"],
    "Trans-Nzoia": ["Kitale"],
    "Uasin Gishu": ["Eldoret", "Burnt Forest"],
    "Elgeyo-Marakwet": ["Iten"],
    "Nandi": ["Kapsabet", "Nandi Hills"],
    "Baringo": ["Kabarnet", "Marigat"],
    "Laikipia": ["Rumuruti", "Nanyuki"],
    "Nakuru": ["Nakuru", "Naivasha", "Gilgil"],
    "Narok": ["Narok"],
    "Kajiado": ["Kajiado", "Ngong", "Kitengela"],
    "Kericho": ["Kericho"],
    "Bomet": ["Bomet"],
    "Kakamega": ["Kakamega", "Mumias", "Malava"],
    "Vihiga": ["Mbale", "Luanda"],
    "Bungoma": ["Bungoma", "Webuye"],
    "Busia": ["Busia", "Malaba"],
    "Siaya": ["Siaya", "Bondo"],
    "Kisumu": ["Kisumu", "Ahero"],
    "Homa Bay": ["Homa Bay", "Mbita"],
    "Migori": ["Migori", "Rongo"],
    "Kisii": ["Kisii", "Ogembo"],
    "Nyamira": ["Nyamira"],
    "Nairobi": ["Nairobi CBD", "Westlands", "Kasarani", "Embakasi", "Karen", "Kibera"],
}
WEIGHTS = {
    "Nairobi": 14, "Mombasa": 6, "Kiambu": 6, "Nakuru": 5, "Kisumu": 4,
    "Uasin Gishu": 4, "Machakos": 4, "Kakamega": 3, "Meru": 3, "Kajiado": 3,
    "Nyeri": 2, "Kilifi": 2, "Bungoma": 2, "Kisii": 2, "Kericho": 2,
}

MALE_FIRST = [
    "Brian", "Kevin", "Dennis", "Peter", "John", "James", "Samuel", "David",
    "Daniel", "Joseph", "Erick", "Collins", "Victor", "Felix", "Martin",
    "Moses", "Patrick", "Stephen", "Hassan", "Abdi", "Kipchoge", "Kiprono",
    "Otieno", "Omondi", "Mutua", "Kioko", "Wafula", "Simiyu", "Mwangi",
    "Kamau", "Njoroge", "Maina", "Ibrahim", "Ali", "Juma", "Said", "Barasa",
    "Kibet", "Kiplagat", "Nyongesa",
]
FEMALE_FIRST = [
    "Faith", "Mercy", "Grace", "Joyce", "Mary", "Esther", "Lilian", "Purity",
    "Winnie", "Brenda", "Caroline", "Janet", "Beatrice", "Agnes", "Naomi",
    "Sharon", "Cynthia", "Mwanaisha", "Fatuma", "Amina", "Achieng", "Wanjiru",
    "Wambui", "Akinyi", "Chebet", "Nyambura", "Njeri", "Atieno", "Nekesa",
    "Wanjiku", "Zainab", "Halima", "Susan", "Ruth", "Eunice", "Damaris",
    "Jackline", "Rose", "Lucy", "Mumbi",
]
SURNAMES = [
    "Mwangi", "Kamau", "Otieno", "Odhiambo", "Ochieng", "Wanjiku", "Njoroge",
    "Kiprop", "Kipchumba", "Mutua", "Musyoka", "Wekesa", "Wafula", "Barasa",
    "Omondi", "Owino", "Onyango", "Kariuki", "Gitau", "Ndung'u", "Macharia",
    "Kimani", "Karanja", "Waweru", "Chebet", "Cheruiyot", "Koech", "Rotich",
    "Langat", "Kirui", "Mohamed", "Hussein", "Abdi", "Ali", "Salim", "Mwakio",
    "Mwinyi", "Nyaga", "Mugo", "Muriuki", "Ouma", "Okoth", "Anyango", "Auma",
    "Nyakundi", "Ombati", "Mogaka", "Wambua", "Kilonzo", "Kyalo", "Simiyu",
    "Masinde", "Wangila", "Ruto", "Tanui", "Mburu", "Njuguna", "Githinji",
    "Ndegwa", "Kiarie",
]
SHOP_SUFFIX = ["Mobile Money", "Cash Point", "Enterprises", "General Shop", "Agency"]
BRANCH_SUFFIX = ["Main", "Plaza", "Centre", "Market", "Stage"]

DATA_START_ACCOUNTS_CAP = date(2026, 11, 20)


def weighted(rng, pairs):
    items, weights = zip(*pairs)
    return rng.choices(items, weights)[0]


def county_picker(rng):
    names = list(COUNTIES)
    weights = [WEIGHTS.get(c, 1) for c in names]
    return lambda: rng.choices(names, weights)[0]


def make_phone(rng, used):
    while True:
        lead = "7" if rng.random() < 0.9 else "1"
        phone = "+254" + lead + "".join(str(rng.randint(0, 9)) for _ in range(8))
        if phone not in used:
            used.add(phone)
            return phone


def write_csv(path, header, rows):
    with gzip.open(path, "wt", newline="", encoding="utf-8") as f:
        w = csv.writer(f)
        w.writerow(header)
        n = 0
        for r in rows:
            w.writerow(r)
            n += 1
    return n


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--seed", type=int, default=2026)
    ap.add_argument("--out", default="out")
    ap.add_argument("--branches", type=int, default=150)
    ap.add_argument("--agents", type=int, default=2000)
    ap.add_argument("--customers", type=int, default=50000)
    ap.add_argument("--savings", type=int, default=20000)
    args = ap.parse_args()

    rng = random.Random(args.seed)
    fake = Faker()
    fake.seed_instance(args.seed)
    pick_county = county_picker(rng)
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    used_phones = set()

    # ---------- branches: one per county, the rest weighted ----------
    branches = []
    branch_ids_by_county = {c: [] for c in COUNTIES}
    counties_for_branches = list(COUNTIES) + [pick_county() for _ in range(args.branches - len(COUNTIES))]
    for i, county in enumerate(counties_for_branches, start=1):
        towns = COUNTIES[county]
        town = towns[0] if i <= len(COUNTIES) else rng.choice(towns)
        name = f"{town} {rng.choice(BRANCH_SUFFIX)} Branch"
        opened = fake.date_between(date(2005, 1, 1), date(2022, 12, 31))
        branches.append([i, f"BR{i:03d}", name, county, town, opened.isoformat()])
        branch_ids_by_county[county].append(i)

    # ---------- agents ----------
    agents = []
    for i in range(1, args.agents + 1):
        county = pick_county()
        town = rng.choice(COUNTIES[county])
        branch_id = rng.choice(branch_ids_by_county[county])
        name = f"{rng.choice(SURNAMES)} {rng.choice(SHOP_SUFFIX)}"
        float_limit = weighted(rng, [(50000, 40), (100000, 30), (200000, 20), (500000, 10)])
        status = weighted(rng, [("ACTIVE", 92), ("SUSPENDED", 6), ("CLOSED", 2)])
        onboarded = fake.date_between(date(2015, 1, 1), date(2025, 12, 31))
        agents.append([i, f"AG{i:06d}", branch_id, name, make_phone(rng, used_phones),
                       county, town, float_limit, status, onboarded.isoformat()])

    # ---------- customers, kyc, accounts ----------
    customers, kyc, accounts = [], [], []
    savings_idx = set(rng.sample(range(1, args.customers + 1), args.savings))
    next_savings_id = args.customers + 1
    for cid in range(1, args.customers + 1):
        gender = rng.choice(["M", "F"])
        first = rng.choice(MALE_FIRST if gender == "M" else FEMALE_FIRST)
        last = rng.choice(SURNAMES)
        county = pick_county()
        town = rng.choice(COUNTIES[county])
        dob = fake.date_between(date(1960, 1, 1), date(2006, 12, 31))
        if rng.random() < 0.70:
            registered = fake.date_between(date(2018, 1, 1), date(2024, 12, 31))
        else:
            registered = fake.date_between(date(2025, 1, 1), date(2026, 10, 31))
        status = weighted(rng, [("ACTIVE", 90), ("DORMANT", 7), ("SUSPENDED", 2), ("CLOSED", 1)])
        email = ""
        if rng.random() < 0.6:
            handle = f"{first}.{last}{rng.randint(1, 999)}".lower().replace("'", "")
            email = f"{handle}@example.com"
        customers.append([cid, first, last, gender, dob.isoformat(), make_phone(rng, used_phones),
                          email, county, town, rng.choice(branch_ids_by_county[county]),
                          registered.isoformat(), status])

        # KYC (one per customer, same id as customer)
        id_type = weighted(rng, [("NATIONAL_ID", 94), ("PASSPORT", 3), ("ALIEN_ID", 3)])
        if id_type == "NATIONAL_ID":
            id_number = str(rng.randint(10_000_000, 39_999_999))
        elif id_type == "PASSPORT":
            id_number = "A" + str(rng.randint(1_000_000, 9_999_999))
        else:
            id_number = str(rng.randint(100_000, 9_999_999))
        v_status = weighted(rng, [("VERIFIED", 90), ("PENDING", 7), ("REJECTED", 3)])
        risk = weighted(rng, [("LOW", 80), ("MEDIUM", 15), ("HIGH", 5)])
        verified = (registered + timedelta(days=rng.randint(0, 14))).isoformat() if v_status == "VERIFIED" else ""
        kyc.append([cid, cid, id_type, id_number, v_status, risk, verified])

        # Accounts: wallet id = customer id, savings ids follow after all wallets
        acct_status = {"ACTIVE": "ACTIVE", "DORMANT": "DORMANT",
                       "SUSPENDED": "FROZEN", "CLOSED": "CLOSED"}[status]
        wallet_bal = min(round(rng.lognormvariate(6.2, 1.3), 2), 5_000_000)
        accounts.append([cid, cid, "WALLET", "KES", registered.isoformat(), acct_status, wallet_bal])
        if cid in savings_idx:
            opened = min(registered + timedelta(days=rng.randint(0, 365)), DATA_START_ACCOUNTS_CAP)
            sav_bal = min(round(rng.lognormvariate(8.0, 1.4), 2), 5_000_000)
            accounts.append([next_savings_id, cid, "SAVINGS", "KES", opened.isoformat(), acct_status, sav_bal])
            next_savings_id += 1

    jobs = [
        ("branches", ["branch_id", "branch_code", "branch_name", "county", "town", "opened_date"], branches),
        ("agents", ["agent_id", "agent_code", "branch_id", "agent_name", "phone", "county", "town",
                    "float_limit", "status", "onboarded_date"], agents),
        ("customers", ["customer_id", "first_name", "last_name", "gender", "date_of_birth", "phone",
                       "email", "county", "town", "home_branch_id", "registered_date", "status"], customers),
        ("kyc_records", ["kyc_id", "customer_id", "id_type", "id_number", "verification_status",
                         "risk_tier", "verified_date"], kyc),
        ("accounts", ["account_id", "customer_id", "account_type", "currency", "opened_date",
                      "status", "opening_balance"], accounts),
    ]
    print(f"seed={args.seed}  output folder={out.resolve()}")
    total_bytes = 0
    for name, header, rows in jobs:
        path = out / f"{name}.csv.gz"
        n = write_csv(path, header, rows)
        size = path.stat().st_size
        total_bytes += size
        print(f"{name:12s} rows={n:>7,}  file={size / 1024:8.1f} KB")
    print(f"total upload size: {total_bytes / 1024 / 1024:.2f} MB")


if __name__ == "__main__":
    main()
