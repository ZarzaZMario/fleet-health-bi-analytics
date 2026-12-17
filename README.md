# Fleet Health & Collections BI – Mobility Leasing Analytics

**An end-to-end BI case study: turning four messy operational extracts into one governed data layer and a three-page Power BI dashboard for fleet, operations and collections teams.**

> **About this repository.** This is an anonymized portfolio version of a case study I completed for a Senior BI Engineer process. The company name, internal terms and source data have been removed or renamed. All figures shown are aggregated results from the analysis. The original raw data and the Power BI file are not published because they belong to the company.

**Author:** Mario Zarza · **Tools:** SQL (PostgreSQL, DuckDB), Power BI, DAX, data modeling (star schema), data governance

---

## Executive overview

A mobility-leasing company rents vehicles to gig-economy drivers. Fleet, Operations, Collections and Finance each tracked the fleet through a different log, and the same words ("unproductive", "ready", "default") meant different things to each team. Leadership depended on manual reports that would not scale as the fleet grows.

The goal was one governed layer that answers, every morning:

- **Which vehicles are not earning**, and for how long?
- **Which vehicles are slow to reach a driver**, and where are they stuck?
- **Which contracts are going bad**, and who should act first?

The solution profiles and cleans the four source files in SQL, builds a star schema that Power BI consumes, defines every KPI with its owner and caveats, and presents the results in a dashboard designed around decisions rather than charts.

## Data sources

| File | Rows | Grain |
|---|---:|---|
| `stock_vehicles.csv` | 7,554 | Vehicle master, 1 row per vehicle (55 columns) |
| `vehicle_status_histories.csv` | 9,880 | One status/category change per row |
| `stock_update_history.csv` | 187,982 | Audit-log event per row |
| `collections_daily.csv` | 656,581 | Daily collections snapshot per vehicle (104 days, 2026-05-01 to 2026-08-12) |

The key `stock_vehicles_id` matches 100% across all four sources, with 0 orphans. IDs, VINs and contract numbers in the source were already hashed.

**The raw data is not included in this repository.** To reproduce the pipeline, place the four CSV files in `data/raw/`.

## Architecture

```
 data/raw/*.csv                 Layer 1 · RAW
 (loaded as-is, all TEXT)  ──►  schema fleet: 4 raw tables            sql/01_load_raw.sql
                                        │
                                        ▼
                               Layer 2 · TYPED CLEAN VIEWS
                               fleet.v_stock_vehicles, fleet.v_vehicle_status_histories,
                               fleet.v_stock_update_history, fleet.v_collections_daily
                               TRIM/NULLIF, type casts, UTC → Mexico City time,
                               impossible dates → NULL, typo fixes        sql/02_typed_views.sql
                                        │
                                        ▼
                               Data quality audit                       sql/03_data_quality_audit.sql
                                        │
                                        ▼
                               Layer 3 · STAR SCHEMA (DuckDB)
                               dims: dim_vehicle, dim_date, dim_city, dim_category_map
                               facts: fact_vehicle_events, fact_status_history,
                                      fact_collections_daily, fact_collections_latest
                               aggregates: kpi_monthly, early_warning
                               + 23 data-quality flags (dq_*)           sql/04_build_model.sql
                                        │
                                        ▼  CSV export → data/model/
                               Power BI semantic layer
                               relationships on stock_vehicles_id and date,
                               dedicated _Medidas table with DAX measures
```

**Design principles**

- The original files are never modified. Every cleaning step lives in SQL, so it is traceable and repeatable.
- Each data-quality issue goes into one of three boxes: **fix in code**, **exclude from the KPI and flag it** (`dq_*`), or **document it as an assumption** and an open question for the business owner.
- Heavy logic (cleaning, workshop episodes, category mapping, early-warning list) lives in SQL. Power BI keeps a `_Medidas` table with DAX measures for KPIs that must react to slicers (percentages with `DIVIDE`, filtered counts and balances with `CALCULATE`, medians with `MEDIAN`).

## Key findings

Snapshot as of **2026-08-12**, from an anonymized mobility-leasing case study.

| KPI | Result | How to read it |
|---|---|---|
| Fleet size | **7,554 vehicles** | Vehicle master |
| % Unproductive fleet | **5.82%** (440 / 7,554) | Idle 344 + Workshop 93 + Withdrawn 3. Assumes empty category = active (to be confirmed by Fleet). |
| Days to ready | **Median 18 days** (mean 31.0, p90 68) | Reception → first driver assignment, 7,375 vehicles. The mean is pulled up by a long tail of slow vehicles. |
| GPS compliance | **93.1%** (6,191 / 6,649) | GPS installed at or before driver assignment. **211** active vehicles have a driver and GPS off. |
| 7-day default risk | **32.29%** (2,234 / 6,918) | No payment in more than 7 days on the latest day. |
| Overdue balance | **MXN 195.4M**, of which **89% (MXN 174.9M) is 90+ dpd** | Most of the money at risk is already a recovery problem. |

**What the analysis adds**

- **Risk is concentrated in vehicles already in Legal** (99.1% past 7 dpd, MXN 145.7M of the MXN 195.4M due). Productive vehicles are only 9.7% past 7 dpd, so the preventive lever is the **60 active vehicles already more than 30 days past due**.
- **The idle pool is old:** 236 of 344 idle vehicles have been idle more than 45 days (median 78.5 days). The Top 50 list works as a daily work queue.
- **Workshop bottlenecks differ by model:** some models take a median of 27 or 18 days in workshop versus 9–11 days for others.
- **Mexicali** stands out with 16.67% unproductive fleet, almost three times the overall rate (only cities with 100+ vehicles compared).
- **The definition matters more than the dashboard:** counting any non-empty category as unproductive would give 31.02% instead of 5.82%. Agreeing on definitions is the first governance task.

**Limits stated openly:** no historical last-payment date (the default trend uses dpd > 7 as a proxy), no hub/yard field (city is used as a proxy), and audit-log coverage drops in Jul–Aug 2026 (flagged LOW reliability).

## Dashboard

Three pages, each tied to a decision:

1. **Fleet Health – Leadership:** fleet composition, monthly unproductive trend, days to ready, inventory turnover, Top 50 vehicles idle more than 45 days.
2. **Operational Deep Dive – Fleet & Ops:** inventory and % unproductive by city, workshop time by brand/model, GPS compliance and the list of assigned vehicles without GPS.
3. **Risk & Recovery – Collections:** overdue balance by dpd bucket, risk by fleet status, daily delinquency trend, status transitions vs. risk, early-warning list by severity and reason.

## Dashboard Preview

Vehicle IDs in the tables are replaced with anonymized IDs (`VEH-001`, `VEH-002`, …).

**1. Fleet Health – Leadership.** Executive view: % unproductive fleet (5.82%), median days to ready (18), 7-day default risk (32.29%), fleet size (7,554), composition, monthly trend, inventory turnover and the Top 50 vehicles idle more than 45 days.

![Fleet Health – Leadership](images/01_fleet_health_leadership.png)

**2. Operational Deep Dive – Fleet & Ops.** Inventory by city (city used as a proxy for hub/yard), % unproductive by city, workshop turnaround by brand/model, GPS installation vs. driver assignment gap, GPS compliance (93.1%) and the 211 assigned vehicles without GPS.

![Operational Deep Dive – Fleet & Ops](images/02_operational_deep_dive.png)

**3. Risk & Recovery – Collections.** Overdue balance (MXN 195.4M) and the 90+ dpd share (MXN 174.9M, 89%), default risk distribution, risk by fleet status, delinquency proxy trend, status transitions vs. risk, and the early-warning list.

![Risk & Recovery – Collections](images/03_risk_and_recovery.png)

## Repository structure

```
fleet-health-bi-analytics/
├── README.md
├── .gitignore
├── sql/
│   ├── 01_load_raw.sql              # PostgreSQL: schema fleet + 4 raw tables loaded as TEXT
│   ├── 02_typed_views.sql           # PostgreSQL: 4 typed, cleaned views (fleet.v_*)
│   ├── 03_data_quality_audit.sql    # Profiling and data-quality checks
│   └── 04_build_model.sql           # DuckDB: star schema + CSV export to data/model/
├── docs/
│   ├── 01_Executive_Summary.docx
│   ├── 02_KPI_Data_Dictionary.xlsx  # KPI definitions, DAX formulas, data dictionary, cleaning rules, category mapping, open questions
│   ├── 03_Implementation_Plan.docx  # 30/60/90-day plan, KPI ownership (RACI), governance
│   └── 04_SQL_Cleaning_and_Profiling_Annex.docx  # Spanish technical annex: profiling, cleaning rules, SQL cookbook
├── images/
│   ├── 01_fleet_health_leadership.png
│   ├── 02_operational_deep_dive.png
│   └── 03_risk_and_recovery.png
└── data/
    ├── raw/                         # Place the 4 source CSVs here (not published)
    └── model/                       # Output CSVs from 04_build_model.sql (not published)
```

## How to run

### 1. Load and clean in PostgreSQL

```bash
# from the repository root, with the 4 CSVs in data/raw/
psql -U postgres -d fleet_health -f sql/01_load_raw.sql
psql -U postgres -d fleet_health -f sql/02_typed_views.sql
psql -U postgres -d fleet_health -f sql/03_data_quality_audit.sql
```

`01_load_raw.sql` creates the schema `fleet` and loads each CSV as TEXT with `\copy`. The control query at the end compares loaded rows with the expected counts (7,554 · 9,880 · 187,982 · 656,581). If your files are somewhere else, edit the `data/raw/` paths in that script.

### 2. Build the star schema in DuckDB

`04_build_model.sql` reads the four raw tables (`stock_vehicles`, `vehicle_status_histories`, `stock_update_history`, `collections_daily`) from a DuckDB database. Load them first, for example:

```sql
-- duckdb data/fleet.duckdb
CREATE TABLE stock_vehicles            AS SELECT * FROM read_csv('data/raw/stock_vehicles.csv', all_varchar = true, nullstr = 'null');
CREATE TABLE vehicle_status_histories  AS SELECT * FROM read_csv('data/raw/vehicle_status_histories.csv', all_varchar = true, nullstr = 'null');
CREATE TABLE stock_update_history      AS SELECT * FROM read_csv('data/raw/stock_update_history.csv', all_varchar = true, nullstr = 'null');
CREATE TABLE collections_daily         AS SELECT * FROM read_csv('data/raw/collections_daily.csv', all_varchar = true, nullstr = 'null');
```

Then run the model from the repository root:

```bash
duckdb data/fleet.duckdb < sql/04_build_model.sql
```

The script creates the schema `model` and exports the ten model tables to `data/model/`. Connect Power BI to those CSVs, or to the DuckDB file.

## Documentation

- [Executive Summary](docs/01_Executive_Summary.docx) – problem, approach, findings, limits and decisions requested.
- [KPI & Data Dictionary](docs/02_KPI_Data_Dictionary.xlsx) – every KPI with formula, DAX measure, owner, refresh and caveats.
- [Implementation Plan](docs/03_Implementation_Plan.docx) – 30/60/90-day rollout, ownership and governance.
- [SQL Cleaning & Profiling Annex](docs/04_SQL_Cleaning_and_Profiling_Annex.docx) – technical backup (in Spanish) of every figure, with the SQL cookbook.

## Contact

Mario Zarza · [GitHub](https://github.com/ZarzaZMario)
