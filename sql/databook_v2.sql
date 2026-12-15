/* =====================================================================
   DATABOOK v2  -  one detail table, one published table, no renaming
   ---------------------------------------------------------------------
   Replaces the run-by-hand sp_Visits_Databook / sp_Visits_Databook_Totals.
   Nothing old is renamed or changed: the per-year Visits_Databook_dtls_*_LOCKED
   tables and Visits_Databook_Published_Metrics_2014_2026_LOCKED stay as the
   record of what was published.

   Use:
     EXEC dbo.sp_Databook_Build   @fy = 2027, @version = 'PRELIM', @cutoff = '2027-04-30';
     EXEC dbo.sp_Databook_Build   @fy = 2027, @version = 'LOCKED';
     EXEC dbo.sp_Databook_Publish @fy = 2027, @version = 'LOCKED';
     SELECT * FROM dbo.vw_Databook_Published_Current WHERE fy = 2027;

   Logic changes vs the old procedures (see the review notes):
     - state: Admin state (MosaiqAdmin.mqc.Admin) if a valid 2-letter code; else the ZIP's state (Ref_Zip);
              if both exist and disagree, the ZIP wins. Blank never means out of state:
              patients with neither are 'Unknown residence', reported separately.
     - county: primary county of the ZIP from Ref_Zip (HUD), no linked server,
              no hard-coded ZIPs.
     - visits: one row per patient / day / bucket / Seq_Group (same intent as
              Seq = 1, but robust to vib numbering slips); categories counted
              with COUNT(*), so they always add up to the total.
     - patients: COUNT(DISTINCT) directly - no UNION of sums.
     - new: is_cancer_patient flag; Out-of-State and Unknown residence published.
     - every build is kept (build log); a LOCKED fiscal year cannot be overwritten
       by accident; publishing is tied to a specific build.
   ===================================================================== */
USE MosaiqAdmin;
GO

/* ---------------------------------------------------------------------
   1. Tables
   --------------------------------------------------------------------- */
IF OBJECT_ID('dbo.Databook_Builds') IS NULL
CREATE TABLE dbo.Databook_Builds (
    build_id        int IDENTITY(1,1) PRIMARY KEY,
    fy              smallint     NOT NULL,
    version         varchar(10)  NOT NULL CHECK (version IN ('PRELIM', 'LOCKED', 'LEGACY')),
    cutoff_date     date         NULL,          -- PRELIM: last appointment date included
    built_on        datetime     NOT NULL DEFAULT (GETDATE()),
    built_by        sysname      NOT NULL DEFAULT (SUSER_SNAME()),
    superseded      bit          NOT NULL DEFAULT (0),   -- a later LOCKED build replaced it
    source_rows     int          NULL,
    counted_visits  int          NULL,
    patients        int          NULL,
    note            varchar(400) NULL
);

IF OBJECT_ID('dbo.Databook_Visits_Dtl') IS NULL
CREATE TABLE dbo.Databook_Visits_Dtl (
    row_id                          bigint IDENTITY(1,1) PRIMARY KEY,
    build_id                        int          NOT NULL REFERENCES dbo.Databook_Builds(build_id),
    fy                              smallint     NOT NULL,
    version                         varchar(10)  NOT NULL,
    databook_category               varchar(40)  NOT NULL,
    visit_bucket                    varchar(40)  NOT NULL,
    is_billable_professional_visit  char(1)      NULL,
    is_TeleMed                      char(1)      NULL,
    is_NewPatient                   char(1)      NULL,
    appt_dt                         char(8)      NULL,      -- yyyymmdd, as in vib
    appt_date                       date         NULL,
    pat_id1                         int          NULL,
    pat_mrn                         varchar(20)  NULL,
    prov_key_MQ                     int          NULL,
    prov_NPI_IDX                    varchar(20)  NULL,
    sch_id                          int          NULL,
    sch_set_id                      int          NULL,
    seq_group                       varchar(60)  NULL,
    pat_state                       char(2)      NULL,
    in_state                        char(1)      NULL,      -- Y = NM, N = other state, U = unknown
    in_Bernalillo                   char(1)      NULL,
    pat_city                        varchar(80)  NULL,
    pat_county                      varchar(50)  NULL,      -- NM county (upper case); NULL outside NM
    pat_postal                      varchar(10)  NULL,
    geo_source                      varchar(40)  NULL,
    is_cancer_patient               bit          NULL
);
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_Databook_Visits_Dtl_build')
    CREATE INDEX IX_Databook_Visits_Dtl_build ON dbo.Databook_Visits_Dtl (build_id) INCLUDE (pat_id1, databook_category);

IF OBJECT_ID('dbo.Databook_Published_Metrics') IS NULL
CREATE TABLE dbo.Databook_Published_Metrics (
    build_id      int           NOT NULL REFERENCES dbo.Databook_Builds(build_id),
    fy            smallint      NOT NULL,
    fy_label      varchar(4)    NOT NULL,       -- 'FY27', as in the old published table
    version       varchar(10)   NOT NULL,
    metric        varchar(40)   NOT NULL,
    category      varchar(60)   NOT NULL,
    value         int           NOT NULL,
    published_on  datetime      NOT NULL DEFAULT (GETDATE()),
    PRIMARY KEY (build_id, metric, category)
);
GO

/* ---------------------------------------------------------------------
   2. The one place the databook touches Visits_in_Buckets
   --------------------------------------------------------------------- */
CREATE OR ALTER VIEW dbo.vw_Databook_Source AS
SELECT FY, visit_bucket, is_billable_professional_visit, is_TeleMed, actv_code_desc,
       appt_dt, pat_id1, pat_mrn, prov_key_MQ, prov_NPI_IDX, sch_id, sch_set_id,
       Seq_Group, Seq_Pat_Appts_Per_Day_by_Group
FROM dbo.Visits_in_Buckets
WHERE visit_bucket IN ('Clinic Procedure', 'Infusion', 'Machine Only Procedure', 'Medical Support',
                       'Physician/APP', 'PFSS', 'Shot Clinic');
-- Assumptions about vib (checked by vib_contract_checks.sql):
--   no-shows / cancels / bumps already removed; FY = July-June of appt_dt;
--   Seq_Group defines what counts as one visit per patient per day.
GO

/* ---------------------------------------------------------------------
   3. Build
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dbo.sp_Databook_Build
    @fy            smallint,
    @version       varchar(10) = 'PRELIM',      -- PRELIM or LOCKED
    @cutoff        date        = NULL,          -- PRELIM only: last appointment date to include
    @allow_relock  bit         = 0,             -- LOCKED again for the same FY (old one kept, marked superseded)
    @note          varchar(400) = NULL
AS
BEGIN
    SET NOCOUNT ON; SET XACT_ABORT ON;

    IF @version NOT IN ('PRELIM', 'LOCKED')
        THROW 50001, '@version must be PRELIM or LOCKED.', 1;
    IF @version = 'LOCKED' AND @cutoff IS NOT NULL
        THROW 50002, 'A LOCKED build covers the whole fiscal year: leave @cutoff empty.', 1;
    IF @version = 'LOCKED' AND @allow_relock = 0
       AND EXISTS (SELECT 1 FROM dbo.Databook_Builds WHERE fy = @fy AND version = 'LOCKED' AND superseded = 0)
        THROW 50003, 'This fiscal year is already LOCKED. To rebuild it on purpose, add @allow_relock = 1 (the existing build is kept and marked superseded).', 1;

    DECLARE @fy_start date = DATEFROMPARTS(@fy - 1, 7, 1),
            @fy_end   date = DATEFROMPARTS(@fy, 6, 30);
    DECLARE @last_dt  char(8) = CONVERT(char(8), COALESCE(@cutoff, @fy_end), 112);

    /* 3a. Counted visits: one per patient / day / bucket / Seq_Group */
    IF OBJECT_ID('tempdb..#src') IS NOT NULL DROP TABLE #src;
    SELECT s.*, ROW_NUMBER() OVER (PARTITION BY s.visit_bucket, s.pat_id1, s.appt_dt, s.Seq_Group
                                   ORDER BY s.Seq_Pat_Appts_Per_Day_by_Group, s.sch_set_id) AS rn
    INTO #src
    FROM dbo.vw_Databook_Source s
    WHERE s.FY = @fy AND s.appt_dt <= @last_dt;

    DECLARE @source_rows int = (SELECT COUNT(*) FROM #src);

    /* 3b. Geography, one row per patient */
    IF OBJECT_ID('tempdb..#geo') IS NOT NULL DROP TABLE #geo;
    SELECT x.pat_id1, x.zip5,
           x.final_state AS pat_state,
           CASE WHEN x.final_state = 'NM' THEN 'Y' WHEN x.final_state IS NULL THEN 'U' ELSE 'N' END AS in_state,
           CASE WHEN x.final_state = 'NM' THEN COALESCE(UPPER(x.zip_county), 'UNKNOWN NM COUNTY') END AS pat_county,
           CASE WHEN x.final_state = 'NM' THEN x.admin_city END AS pat_city,
           x.geo_source
    INTO #geo
    FROM (
        SELECT p.pat_id1, g.zip5, g.zip_state, g.zip_county, g.admin_city,
               CASE WHEN g.admin_ok = 1 AND g.zip_state IS NOT NULL AND g.admin_state <> g.zip_state THEN g.zip_state
                    WHEN g.admin_ok = 1 THEN g.admin_state
                    ELSE g.zip_state END AS final_state,
               CASE WHEN g.admin_ok = 1 AND g.zip_state IS NOT NULL AND g.admin_state <> g.zip_state THEN 'ZIP (Admin state disagreed)'
                    WHEN g.admin_ok = 1 THEN 'Admin state'
                    WHEN g.zip_state IS NOT NULL THEN 'ZIP (Admin state blank/invalid)'
                    ELSE 'none' END AS geo_source
        FROM (SELECT DISTINCT pat_id1 FROM #src WHERE rn = 1) p
        OUTER APPLY (
            SELECT TOP 1
                   UPPER(LTRIM(RTRIM(a.pat_state))) AS admin_state,
                   CASE WHEN UPPER(LTRIM(RTRIM(a.pat_state))) LIKE '[A-Z][A-Z]' THEN 1 ELSE 0 END AS admin_ok,
                   a.pat_city AS admin_city,
                   z.zip AS zip5, z.state AS zip_state, z.county_name AS zip_county
            FROM MosaiqAdmin.mqc.Admin a
            LEFT JOIN dbo.Ref_Zip z
                   ON z.zip = CASE WHEN LEFT(LTRIM(a.pat_postal), 5) LIKE '[0-9][0-9][0-9][0-9][0-9]'
                                   THEN LEFT(LTRIM(a.pat_postal), 5) END
            WHERE a.pat_id1 = p.pat_id1
        ) g
    ) x;

    /* 3c. Cancer patient: malignant diagnosis on record by the end of the FY */
    IF OBJECT_ID('tempdb..#ca') IS NOT NULL DROP TABLE #ca;
    SELECT DISTINCT x.pat_id1
    INTO #ca
    FROM MosaiqAdmin.dbo.Diagnosis_Pat_Dtls_MQ x
    WHERE x.pat_id1 IN (SELECT pat_id1 FROM #geo)
      AND x.appt_date <= @fy_end
      AND x.coding_system = 'ICD-10'
      AND (   (x.dx_cd LIKE 'C%' AND x.dx_cd NOT LIKE 'C7[789]%')
           OR x.dx_cd LIKE 'D45%' OR x.dx_cd LIKE 'D46%' OR x.dx_cd LIKE 'D47.1%' OR x.dx_cd LIKE 'D47.3%');

    /* 3d. Write the build */
    DECLARE @build_id int;
    BEGIN TRAN;
        IF @version = 'LOCKED'
            UPDATE dbo.Databook_Builds SET superseded = 1
            WHERE fy = @fy AND version = 'LOCKED' AND superseded = 0;

        INSERT dbo.Databook_Builds (fy, version, cutoff_date, source_rows, note)
        VALUES (@fy, @version, @cutoff, @source_rows, @note);
        SET @build_id = SCOPE_IDENTITY();

        INSERT dbo.Databook_Visits_Dtl (build_id, fy, version, databook_category, visit_bucket,
               is_billable_professional_visit, is_TeleMed, is_NewPatient, appt_dt, appt_date,
               pat_id1, pat_mrn, prov_key_MQ, prov_NPI_IDX, sch_id, sch_set_id, seq_group,
               pat_state, in_state, in_Bernalillo, pat_city, pat_county, pat_postal, geo_source, is_cancer_patient)
        SELECT @build_id, @fy, @version,
               CASE WHEN s.visit_bucket IN ('Physician/APP', 'PFSS') AND s.is_billable_professional_visit = 'Y' THEN 'Physicians & PFSS - Billable'
                    WHEN s.visit_bucket IN ('Physician/APP', 'PFSS') THEN 'Physicians & PFSS - Non-Billable'
                    WHEN s.visit_bucket = 'Machine Only Procedure' THEN 'RO Machine'
                    WHEN s.visit_bucket = 'Clinic Procedure' THEN 'Clinic Procedures'
                    ELSE s.visit_bucket END,
               s.visit_bucket, s.is_billable_professional_visit, s.is_TeleMed,
               CASE WHEN s.actv_code_desc = 'New Patient' THEN 'Y' ELSE 'N' END,
               s.appt_dt, TRY_CONVERT(date, s.appt_dt, 112),
               s.pat_id1, s.pat_mrn, s.prov_key_MQ, s.prov_NPI_IDX, s.sch_id, s.sch_set_id, s.Seq_Group,
               g.pat_state, g.in_state,
               CASE WHEN g.pat_county = 'BERNALILLO' THEN 'Y' ELSE 'N' END,
               g.pat_city, g.pat_county, g.zip5, g.geo_source,
               CASE WHEN c.pat_id1 IS NOT NULL THEN 1 ELSE 0 END
        FROM #src s
        LEFT JOIN #geo g ON g.pat_id1 = s.pat_id1
        LEFT JOIN #ca  c ON c.pat_id1 = s.pat_id1
        WHERE s.rn = 1;

        UPDATE dbo.Databook_Builds
        SET counted_visits = (SELECT COUNT(*) FROM dbo.Databook_Visits_Dtl WHERE build_id = @build_id),
            patients       = (SELECT COUNT(DISTINCT pat_id1) FROM dbo.Databook_Visits_Dtl WHERE build_id = @build_id)
        WHERE build_id = @build_id;
    COMMIT;

    /* 3e. Checks (returned as result sets) */
    SELECT b.build_id, b.fy, b.version, b.cutoff_date, b.source_rows, b.counted_visits, b.patients,
           b.source_rows - b.counted_visits AS same_day_rows_collapsed
    FROM dbo.Databook_Builds b WHERE b.build_id = @build_id;

    SELECT CASE in_state WHEN 'Y' THEN 'New Mexico' WHEN 'N' THEN 'Out of state' ELSE 'UNKNOWN residence' END AS residence,
           geo_source, COUNT(DISTINCT pat_id1) AS patients
    FROM dbo.Databook_Visits_Dtl WHERE build_id = @build_id
    GROUP BY in_state, geo_source ORDER BY residence, patients DESC;

    SELECT 'NM patients with no county (expect 0)' AS check_, COUNT(DISTINCT pat_id1) AS n
    FROM dbo.Databook_Visits_Dtl WHERE build_id = @build_id AND pat_county = 'UNKNOWN NM COUNTY'
    UNION ALL
    SELECT 'Rows with no patient (expect 0)', COUNT(*) FROM dbo.Databook_Visits_Dtl WHERE build_id = @build_id AND pat_id1 IS NULL;

    -- Difference by category vs the previous build of the same FY (any version)
    DECLARE @prev int = (SELECT MAX(build_id) FROM dbo.Databook_Builds WHERE fy = @fy AND build_id < @build_id);
    IF @prev IS NOT NULL
        SELECT COALESCE(n.databook_category, o.databook_category) AS databook_category,
               o.visits AS previous_build, n.visits AS this_build, ISNULL(n.visits, 0) - ISNULL(o.visits, 0) AS diff
        FROM (SELECT databook_category, COUNT(*) AS visits FROM dbo.Databook_Visits_Dtl WHERE build_id = @build_id GROUP BY databook_category) n
        FULL JOIN (SELECT databook_category, COUNT(*) AS visits FROM dbo.Databook_Visits_Dtl WHERE build_id = @prev GROUP BY databook_category) o
          ON o.databook_category = n.databook_category
        ORDER BY 1;
END;
GO

/* ---------------------------------------------------------------------
   4. Publish (re-running replaces the metrics of that build)
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dbo.sp_Databook_Publish
    @fy        smallint,
    @version   varchar(10) = 'LOCKED',
    @build_id  int         = NULL            -- default: current build of that FY / version
AS
BEGIN
    SET NOCOUNT ON; SET XACT_ABORT ON;
    IF @build_id IS NULL
        SELECT TOP 1 @build_id = build_id FROM dbo.Databook_Builds
        WHERE fy = @fy AND version = @version AND superseded = 0
        ORDER BY built_on DESC;
    IF @build_id IS NULL
        THROW 50010, 'No build found for that fiscal year and version. Run sp_Databook_Build first.', 1;

    DECLARE @label varchar(4) = 'FY' + RIGHT(CAST(@fy AS varchar(4)), 2);

    IF OBJECT_ID('tempdb..#d') IS NOT NULL DROP TABLE #d;
    SELECT * INTO #d FROM dbo.Databook_Visits_Dtl WHERE build_id = @build_id;

    IF OBJECT_ID('tempdb..#m') IS NOT NULL DROP TABLE #m;
    CREATE TABLE #m (metric varchar(40), category varchar(60), value int);

    -- Visits
    INSERT #m SELECT 'Visits', 'Total Clinic Encounters', COUNT(*) FROM #d;
    INSERT #m SELECT 'Visits', databook_category, COUNT(*) FROM #d GROUP BY databook_category;
    INSERT #m SELECT 'Visits', 'All Other Categories', COUNT(*) FROM #d
              WHERE databook_category IN ('Physicians & PFSS - Billable', 'Physicians & PFSS - Non-Billable', 'Shot Clinic', 'Medical Support');
    INSERT #m SELECT 'Visits', 'Telehealth', COUNT(*) FROM #d WHERE is_TeleMed = 'Y';

    -- Unique patients (each patient has one residence, so these add up)
    INSERT #m SELECT 'Unique Patients', 'All',                COUNT(DISTINCT pat_id1) FROM #d;
    INSERT #m SELECT 'Unique Patients', 'NM',                 COUNT(DISTINCT pat_id1) FROM #d WHERE in_state = 'Y';
    INSERT #m SELECT 'Unique Patients', 'Bernco',             COUNT(DISTINCT pat_id1) FROM #d WHERE in_state = 'Y' AND in_Bernalillo = 'Y';
    INSERT #m SELECT 'Unique Patients', 'NM Outside Bernco',  COUNT(DISTINCT pat_id1) FROM #d WHERE in_state = 'Y' AND in_Bernalillo = 'N';
    INSERT #m SELECT 'Unique Patients', 'Out-of-State',       COUNT(DISTINCT pat_id1) FROM #d WHERE in_state = 'N';
    INSERT #m SELECT 'Unique Patients', 'Unknown residence',  COUNT(DISTINCT pat_id1) FROM #d WHERE in_state = 'U';
    INSERT #m SELECT 'Unique Patients', 'New patients',       COUNT(DISTINCT pat_id1) FROM #d WHERE is_NewPatient = 'Y';
    INSERT #m SELECT 'Unique Patients', 'Cancer patients',    COUNT(DISTINCT pat_id1) FROM #d WHERE is_cancer_patient = 1;

    -- County map
    INSERT #m SELECT 'Unique Patients by NM County', pat_county, COUNT(DISTINCT pat_id1)
              FROM #d WHERE in_state = 'Y' GROUP BY pat_county;

    BEGIN TRAN;
        DELETE dbo.Databook_Published_Metrics WHERE build_id = @build_id;
        INSERT dbo.Databook_Published_Metrics (build_id, fy, fy_label, version, metric, category, value)
        SELECT @build_id, @fy, @label, @version, metric, category, value FROM #m;
    COMMIT;

    -- Checks: totals must tie
    SELECT 'NM + Out-of-State + Unknown = All' AS check_,
           SUM(CASE WHEN category IN ('NM', 'Out-of-State', 'Unknown residence') THEN value END) AS parts,
           MAX(CASE WHEN category = 'All' THEN value END) AS total
    FROM #m WHERE metric = 'Unique Patients'
    UNION ALL
    SELECT 'Bernco + NM Outside Bernco = NM',
           SUM(CASE WHEN category IN ('Bernco', 'NM Outside Bernco') THEN value END),
           MAX(CASE WHEN category = 'NM' THEN value END)
    FROM #m WHERE metric = 'Unique Patients'
    UNION ALL
    SELECT 'Visit categories = Total',
           SUM(CASE WHEN category NOT IN ('Total Clinic Encounters', 'All Other Categories', 'Telehealth') THEN value END),
           MAX(CASE WHEN category = 'Total Clinic Encounters' THEN value END)
    FROM #m WHERE metric = 'Visits'
    UNION ALL
    SELECT 'County map = NM',
           (SELECT SUM(value) FROM #m WHERE metric = 'Unique Patients by NM County'),
           (SELECT value FROM #m WHERE metric = 'Unique Patients' AND category = 'NM');

    SELECT metric, category, value FROM #m ORDER BY metric, value DESC;
END;
GO

/* ---------------------------------------------------------------------
   5. Current views (what Tableau should read going forward)
   --------------------------------------------------------------------- */
CREATE OR ALTER VIEW dbo.vw_Databook_Builds_Current AS
SELECT build_id, fy, version, cutoff_date, built_on, built_by, source_rows, counted_visits, patients, note
FROM (SELECT b.*, ROW_NUMBER() OVER (PARTITION BY fy, version ORDER BY built_on DESC) AS rn
      FROM dbo.Databook_Builds b WHERE superseded = 0) x
WHERE rn = 1;
GO
CREATE OR ALTER VIEW dbo.vw_Databook_Visits_Current AS
SELECT d.* FROM dbo.Databook_Visits_Dtl d
JOIN dbo.vw_Databook_Builds_Current c ON c.build_id = d.build_id;
GO
CREATE OR ALTER VIEW dbo.vw_Databook_Published_Current AS
SELECT m.fy, m.fy_label, m.version, m.metric, m.category, m.value, m.published_on, m.build_id
FROM dbo.Databook_Published_Metrics m
JOIN dbo.vw_Databook_Builds_Current c ON c.build_id = m.build_id;
GO

/* ---------------------------------------------------------------------
   6. First run, FY2026 - compare with what was published
   ---------------------------------------------------------------------
   EXEC dbo.sp_Databook_Build   @fy = 2026, @version = 'LOCKED', @note = 'v2 logic; first build';
   EXEC dbo.sp_Databook_Publish @fy = 2026, @version = 'LOCKED';

   SELECT n.category, n.value AS v2, o.Value AS published_jul29
   FROM dbo.vw_Databook_Published_Current n
   LEFT JOIN (SELECT category, Value,
                     ROW_NUMBER() OVER (PARTITION BY category ORDER BY run_date DESC) AS rn
              FROM dbo.Visits_Databook_Published_Metrics_2014_2026_LOCKED WHERE fy = 'FY26') o
          ON o.category = n.category AND o.rn = 1
   WHERE n.fy = 2026 AND n.metric IN ('Unique Patients', 'Visits')
   ORDER BY n.metric, n.category;
   --------------------------------------------------------------------- */
