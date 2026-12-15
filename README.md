# Cancer Center Data Book — v2

Rebuild of the annual Data Book process: unique patients and clinic visits by
fiscal year, as published to leadership. December 2026.

**Status:** v2 code written and reviewed against FY2026 data; first v2 build of
FY2026 pending. Legacy tables and procedures are unchanged.

---

## 1. Scope

The Data Book reports, for each fiscal year (July–June):

- **Visits** by Data Book category (Physicians & PFSS billable / non-billable,
  Infusion, RO Machine, Shot Clinic, Clinic Procedures, Medical Support) and in total.
- **Unique patients** in total and by residence: Bernalillo County, rest of
  New Mexico, out of state, plus a patient count per NM county (county map).

**Why it was reviewed:**

1. While preparing data for the ACS Patient Transportation & Lodging grant
   application, the **published FY2026 geography did not match the locked
   FY2026 detail data** (about 2,000 patients missing from New Mexico).
2. Production tables were copied into the local `mqc` schema ahead of the data
   server migration, so the procedures had to stop using linked servers anyway.

**In scope:**

| Object | Role |
|---|---|
| `sp_Visits_Databook` | Builds `Visits_Databook_dtls_<FY>_LOCKED` (detail) |
| `sp_Visits_Databook_Totals` | Computes and inserts the published metrics |
| `sp_from_Prod_Visits_Databook` | Variant used for the FY2026 preliminary build (April 2026) |
| `sp_DAH_DOCS_Databook` | Definitions of buckets and counting rules (documentation only) |
| `Visits_Databook_Published_Metrics_2014_2026_LOCKED` | Published metrics, all years |

**Out of scope for now:** the internals of `Visits_in_Buckets` (vib), which
turns raw appointments into countable encounters. It is treated as an input:
its output is tested by contract checks (section 4), and a separate review is
planned.

---

## 2. Findings

### 2.1 What went wrong with the published FY2026 numbers

| Unique patients, FY2026 | Published (run 2026-07-29) | Locked detail (2026-09-24) |
|---|---:|---:|
| All | 14,177 | 14,178 |
| New Mexico | 11,993 | 13,938 |
| Bernalillo County | 6,758 | 7,746 |
| NM outside Bernalillo | 5,235 | 6,192 |
| Out of state (All − NM) | 2,184 (15.4%) | 240 (1.7%) |

FY2025 (published) had 1.7% out of state, the same as the locked FY2026 data.

**Root cause:** the published FY2026 metrics were produced on 2026-07-29 from the
April preliminary build, which read production `Admin` while many patients'
state fields were blank. The legacy logic counts a blank state as out of state
(finding G1). The totals procedure was not rerun after the September lock, so
the published table still holds the preliminary geography.

### 2.2 Geography logic

| # | Finding | Effect |
|---|---|---|
| G1 | `CASE WHEN adm.pat_state <> 'NM' … ELSE adm.pat_state` returns NULL when the state is blank or the patient has no Admin row; NULL becomes `'unknown'`, then `in_state = 'N'`. Values such as "New Mexico" also fail the `= 'NM'` test. | **Patients with no state are counted as out of state.** Caused the FY2026 published error. |
| G2 | County comes from the external DSS `zip_dim` (linked server), with three ZIPs hard-coded. An NM ZIP missing from `zip_dim` gets county `'unknown'`, so `in_Bernalillo = 'N'`. | Unmatched Albuquerque ZIPs are counted outside Bernalillo. |
| G3 | Address is the current one at run time (not at visit time), and preliminary and final runs read different sources (production `Admin` vs staging). | Two runs of the same year can disagree for reasons unrelated to visits. |

With today's data, the v2 geography rules agree with the locked FY2026 data for
14,156 of 14,178 patients. The other 22 (0.16%): 17 move between Bernalillo
and another NM county because `zip_dim` and HUD assign their ZIP to different
counties, and 5 change state because the recorded state conflicts with the ZIP.

### 2.3 Totals logic

| # | Finding | Effect |
|---|---|---|
| T1 | "All patients" = `SUM(NM counties) UNION SUM(out of state)`. `UNION` removes duplicates. | If the two sums were ever equal, one would be dropped and the total would be wrong. |
| T2 | Categories counted with `count(sch_set_id)`, the total with `count(*)`. | Rows with a blank `sch_set_id` count in the total but in no category. |
| T3 | Each run appends rows with a new `run_date`. | Several versions per year in the published table; readers must pick the latest. Nothing records whether a version was preliminary or final. |
| T4 | The out-of-state category is spelled `'Out-of_State'` and is filtered out of the insert. | The out-of-state count is never published; it must be derived as All − NM. |

### 2.4 Process

| # | Finding |
|---|---|
| P1 | The procedures are run-books executed by highlighting chunks; they cannot be run as procedures. |
| P2 | Four separate fiscal-year variables (`@fiscal_year`, `@fisc_year`, `@fyr`, `@fy`) and placeholder table names to rename by hand. One mismatch silently produces the wrong year. |
| P3 | Preliminary runs are switched on by uncommenting a date filter in three places. |
| P4 | Publishing is not tied to a specific detail build (root cause of 2.1). |
| P5 | Linked servers: `[hsc-cc-mqdb28].Mosaiq.dbo.Admin`, `[uh-datawarehouse]…zip_dim`, `[mgbbrpsqldbs1\unmmgsqldwprod]…zip_dim`. |

### 2.5 Definitions

| # | Finding | Status |
|---|---|---|
| D1 | "Unique patients" includes everyone with a visit in the seven buckets, including non-cancer patients (benign hematology, shot clinic). In FY2026, 5,211 patients (37%) had no cancer diagnosis on record. | By design; v2 adds an `is_cancer_patient` flag so both counts can be reported. |
| D2 | New patients = activity `'New Patient'` exactly. | Checked: the only other similar name is 4 `'Gamma-Knife Consult'` rows (excluded bucket). No change needed. |
| D3 | Documentation says telephone visits were "excluded in error". | **Open:** confirm whether this is still true. |

### 2.6 Visits_in_Buckets (input), contract checks

`sql/checks/vib_contract_checks.sql`, FY2025–FY2026:

- **Pass:** no missing patient, date, `sch_set_id` or bucket; FY always matches
  the appointment date; no repeated `sch_id`; different clinic procedures on the
  same day are kept as separate visits; every physician/PFSS row is billable Y or N.
- **Minor:** 19 FY2026 patient-day-groups break the "one counted row" rule
  (5 with none, 14 with several), under 0.02% of visits. v2 counts each
  patient / day / bucket / group once, which removes the effect.
- **Minor:** 11 `'Unclassified'` rows are dropped silently.
- **Reproduces published figures:** vib month totals match FY2025 published
  RO Machine (13,574) and Clinic Procedures (652) exactly.
- **vib changes after the books close:** FY2026 has drifted since the
  September lock (infusion −57, shot clinic −14, physician/PFSS −86), which is
  normal late correction. Locked builds must be kept as snapshots.

---

## 3. Solution (v2)

`sql/databook_v2.sql` creates everything below. **No existing table is renamed
or modified.**

### 3.1 Objects

| Object | Type | Purpose |
|---|---|---|
| `Databook_Builds` | table | One row per build: FY, version (PRELIM / LOCKED), cutoff, who, when, counts, `superseded` flag |
| `Databook_Visits_Dtl` | table | Counted visits for every FY and version, tagged by `build_id` |
| `Databook_Published_Metrics` | table | Published metrics, one row per build / metric / category |
| `vw_Databook_Source` | view | The only place the Data Book reads `Visits_in_Buckets` |
| `sp_Databook_Build` | procedure | Builds a PRELIM or LOCKED version of a fiscal year |
| `sp_Databook_Publish` | procedure | Computes the metrics of a build; rerunning replaces them |
| `vw_Databook_Builds_Current`, `vw_Databook_Visits_Current`, `vw_Databook_Published_Current` | views | Latest build per FY and version; what reports should read |

### 3.2 Running it

```sql
-- Preliminary, through a cutoff date
EXEC dbo.sp_Databook_Build   @fy = 2027, @version = 'PRELIM', @cutoff = '2027-04-30';
EXEC dbo.sp_Databook_Publish @fy = 2027, @version = 'PRELIM';

-- Final
EXEC dbo.sp_Databook_Build   @fy = 2027, @version = 'LOCKED';
EXEC dbo.sp_Databook_Publish @fy = 2027, @version = 'LOCKED';

SELECT * FROM dbo.vw_Databook_Published_Current WHERE fy = 2027;
```

One fiscal-year parameter, no renaming, no commented-out code to toggle.

### 3.3 Rules

**Versions and locking**
- Every build is kept. A LOCKED year cannot be rebuilt unless `@allow_relock = 1`
  is passed on purpose; the previous LOCKED build is kept and marked `superseded`.
- Publishing always refers to a specific build, so a published number can be
  traced to the exact detail rows behind it.

**Geography** (fixes G1–G3, P5)
- State: `mqc.Admin` state if it is a valid 2-letter code; otherwise the state of
  the patient's ZIP (`Ref_Zip`); if both exist and disagree, the ZIP wins.
- A patient with neither is **"Unknown residence"**, reported separately, never
  counted as out of state.
- County: primary county of the ZIP from `Ref_Zip` (HUD crosswalk, largest
  residential share). No linked server, no hard-coded ZIPs.
- `geo_source` on every row records where the state came from.

**Counting** (fixes T1, T2)
- Visits: one per patient / day / bucket / `Seq_Group` (same intent as
  `Seq_Pat_Appts_Per_Day_by_Group = 1`, robust to numbering slips); categories
  use `COUNT(*)`, so they always add up to the total.
- Patients: `COUNT(DISTINCT pat_id1)` directly; each patient has one residence,
  so the parts add up to All.

**Published metrics** (fixes T3, T4, adds D1)
- Visits: total, each category, "All Other Categories", telehealth.
- Unique patients: All, NM, Bernco, NM Outside Bernco, **Out-of-State**,
  **Unknown residence**, **New patients**, **Cancer patients**.
- Unique patients by NM county (replaces the county-map spreadsheet step).

### 3.4 Built-in checks

`sp_Databook_Build` returns: build summary (source rows, counted visits,
patients); residence by `geo_source`; NM patients with no county and rows with
no patient (both expected 0); visits by category vs the previous build of the
same FY.

`sp_Databook_Publish` returns: NM + Out-of-State + Unknown = All;
Bernco + NM Outside Bernco = NM; visit categories = total; county map = NM.

### 3.5 Dependencies

| Object | Notes |
|---|---|
| `MosaiqAdmin.mqc.Admin` | Patient state, city, ZIP |
| `MosaiqAdmin.dbo.Visits_in_Buckets` | Counted encounters (read only through `vw_Databook_Source`) |
| `MosaiqAdmin.dbo.Ref_Zip` | ZIP → state, county, RUCA; built by `sql/dependencies/build_Ref_Zip.sql` from USDA ERS RUCA 2020, HRSA FORHP and HUD-USPS ZIP–County (2026 Q2) |
| `MosaiqAdmin.dbo.Diagnosis_Pat_Dtls_MQ` | Cancer-patient flag (C00–C76, C80–C96, D45, D46, D47.1, D47.3) |

No linked servers.

---

## 4. Validation and first run

1. `sql/checks/vib_contract_checks.sql`: run before each LOCKED build; investigate
   anything new.
2. `sql/checks/databook_geo_diagnostic.sql`: compares legacy vs v2 geography
   for FY2026 (results in 2.2).
3. First v2 build of FY2026 and comparison with the published numbers: see
   section 6 at the end of `sql/databook_v2.sql`. Expected: NM ≈ 13,938,
   out of state ≈ 240, visit categories within a few visits of the locked
   table (vib drift, 2.6).

---

## 5. Open decisions

| Decision | Owner |
|---|---|
| Whether to correct the published FY2026 geography | Data Book owner / leadership |
| Telephone visits: still excluded in error? (D3) | Data Book owner |
| Switch Tableau / reports to `vw_Databook_Published_Current` | Data Book owner |
| Confirm the cancer-patient code list (D1) | Cancer Center / registry |
| vib review: 19 counting exceptions, 11 Unclassified rows, post-lock drift | Planned |
| 326 cancer codes with no site name in `Diagnosis_Pat_Dtls_MQ` | Diagnosis datamart owner |

---

## 6. Repository layout

```
README.md                         this document
sql/
  databook_v2.sql                 tables, views, sp_Databook_Build, sp_Databook_Publish
  checks/
    vib_contract_checks.sql       tests what the Data Book assumes about Visits_in_Buckets
    databook_geo_diagnostic.sql   legacy vs v2 geography, FY2026
  dependencies/
    build_Ref_Zip.sql             builds Ref_Zip / Ref_Zip_County (ZIP reference)
legacy/                           original procedures, for reference only
  sp_Visits_Databook.sql
  sp_Visits_Databook_Totals.sql
  sp_from_Prod_Visits_Databook.sql
  sp_DAH_DOCS_Databook.sql
```

## 7. Change log

| Date | Change |
|---|---|
| 2026-12-15 | v2: review of legacy procedures, geography fix, build/publish procedures, contract checks, move to `mqc` schema |
