/* =====================================================================
   build_Ref_Zip.sql  -  one clean ZIP reference for all projects
   ---------------------------------------------------------------------
   Sources (staging, loaded 12/2026):
     dbo.[zip_RUCA-codes-2020-zipcode]          USDA ERS 2020 RUCA, ZIP file (June 2024 ZIPs)
     dbo.[zip_rural-zip-code-approximations]    HRSA FORHP rural ZIP approximation
     dbo.[ZIP-COUNTY_062026]                    HUD-USPS ZIP-COUNTY crosswalk, 2026 Q2
     dbo.zip_census_gov_state_county_codes_2022_to_2026       Census county names (non-NM states)
   Builds:
     dbo.Ref_Zip          one row per ZIP (PK), whole country
     dbo.Ref_Zip_County   every ZIP-county pair with address shares
   Run Part A (build) and Part B (checks) first. Review the checks.
   Part C (retire old tables, add views with the old names) is separate.
   ===================================================================== */
USE MosaiqAdmin;
SET NOCOUNT ON;

DECLARE @ruca_source  varchar(60) = 'USDA ERS RUCA 2020 (June 2024 ZIP areas)';
DECLARE @forhp_source varchar(60) = 'HRSA FORHP ZIP approximation, downloaded 2026-12';   -- edit date
DECLARE @hud_quarter  varchar(10) = '2026Q2';

/* =====================================================================
   PART A - BUILD
   ===================================================================== */

-- A1. Clean each source (trim, pad to 5 digits, convert numbers)
IF OBJECT_ID('tempdb..#ruca') IS NOT NULL DROP TABLE #ruca;
SELECT RIGHT('00000' + LTRIM(RTRIM(ZIPCode)), 5)          AS zip,
       LTRIM(RTRIM(State))                                AS state,
       LTRIM(RTRIM(ZIPCodeType))                          AS zip_type,
       LTRIM(RTRIM(POName))                               AS po_name,
       TRY_CAST(TRY_CAST(PrimaryRUCA AS decimal(5,1)) AS tinyint) AS ruca_primary,
       TRY_CAST(SecondaryRUCA AS decimal(5,1))            AS ruca_secondary
INTO #ruca
FROM dbo.[zip_RUCA-codes-2020-zipcode]
WHERE LTRIM(RTRIM(ZIPCode)) LIKE '%[0-9]%';

IF OBJECT_ID('tempdb..#forhp') IS NOT NULL DROP TABLE #forhp;
SELECT RIGHT('00000' + LTRIM(RTRIM(ZIP_CODE)), 5) AS zip,
       MAX(CASE WHEN LTRIM(RTRIM(FORHP_Rural_approximation)) IN ('Yes', 'Y', '1') THEN 1 ELSE 0 END) AS forhp_rural
INTO #forhp
FROM dbo.[zip_rural-zip-code-approximations]
WHERE LTRIM(RTRIM(ZIP_CODE)) LIKE '%[0-9]%'
GROUP BY RIGHT('00000' + LTRIM(RTRIM(ZIP_CODE)), 5);

IF OBJECT_ID('tempdb..#hud') IS NOT NULL DROP TABLE #hud;
SELECT RIGHT('00000' + LTRIM(RTRIM(zip)), 5)    AS zip,
       RIGHT('00000' + LTRIM(RTRIM(geoid)), 5)  AS county_fips,
       LTRIM(RTRIM(city))                       AS usps_city,
       LTRIM(RTRIM(state))                      AS state,
       TRY_CAST(res_ratio AS float)             AS res_ratio,
       TRY_CAST(bus_ratio AS float)             AS bus_ratio,
       TRY_CAST(oth_ratio AS float)             AS oth_ratio,
       TRY_CAST(tot_ratio AS float)             AS tot_ratio
INTO #hud
FROM dbo.[ZIP-COUNTY_062026]
WHERE LTRIM(RTRIM(zip)) LIKE '%[0-9]%';

-- A2. County names: New Mexico built in (33 counties, ASCII spelling),
--     all other states from dbo.zip_census_gov_state_county_codes_2022_to_2026 (Census).
IF OBJECT_ID('tempdb..#county') IS NOT NULL DROP TABLE #county;
CREATE TABLE #county (county_fips char(5) PRIMARY KEY, county_name varchar(60));
INSERT #county VALUES
('35001','Bernalillo'),('35003','Catron'),('35005','Chaves'),('35006','Cibola'),('35007','Colfax'),
('35009','Curry'),('35011','De Baca'),('35013','Dona Ana'),('35015','Eddy'),('35017','Grant'),
('35019','Guadalupe'),('35021','Harding'),('35023','Hidalgo'),('35025','Lea'),('35027','Lincoln'),
('35028','Los Alamos'),('35029','Luna'),('35031','McKinley'),('35033','Mora'),('35035','Otero'),
('35037','Quay'),('35039','Rio Arriba'),('35041','Roosevelt'),('35043','Sandoval'),('35045','San Juan'),
('35047','San Miguel'),('35049','Santa Fe'),('35051','Sierra'),('35053','Socorro'),('35055','Taos'),
('35057','Torrance'),('35059','Union'),('35061','Valencia');

-- Other states from the Census county file. Staging columns:
--   column1 = state FIPS, column2 = county FIPS, column3 = state name, column4 = county name
-- NM keeps the ASCII names above.
INSERT #county (county_fips, county_name)
SELECT x.county_fips, MAX(x.county_name)
FROM (SELECT RIGHT('00'  + LTRIM(RTRIM(CAST(c.column1 AS varchar(10)))), 2)
           + RIGHT('000' + LTRIM(RTRIM(CAST(c.column2 AS varchar(10)))), 3) AS county_fips,
             LTRIM(RTRIM(CAST(c.column4 AS nvarchar(100))))                  AS county_name
      FROM dbo.zip_census_gov_state_county_codes_2022_to_2026 c
      WHERE LTRIM(RTRIM(CAST(c.column1 AS varchar(10)))) NOT LIKE '%[^0-9]%'
        AND LTRIM(RTRIM(CAST(c.column2 AS varchar(10)))) NOT LIKE '%[^0-9]%'
        AND LTRIM(RTRIM(CAST(c.column2 AS varchar(10)))) <> '') x
WHERE NOT EXISTS (SELECT 1 FROM #county k WHERE k.county_fips = x.county_fips)
GROUP BY x.county_fips;

-- A3. Ref_Zip_County: every ZIP-county pair; primary = largest residential share
IF OBJECT_ID('dbo.Ref_Zip_County') IS NOT NULL DROP TABLE dbo.Ref_Zip_County;
SELECT h.zip, h.county_fips, c.county_name, h.state, h.usps_city,
       h.res_ratio, h.bus_ratio, h.oth_ratio, h.tot_ratio,
       CASE WHEN ROW_NUMBER() OVER (PARTITION BY h.zip ORDER BY h.res_ratio DESC, h.tot_ratio DESC, h.county_fips) = 1
            THEN 1 ELSE 0 END AS is_primary,
       @hud_quarter AS hud_quarter
INTO dbo.Ref_Zip_County
FROM #hud h
LEFT JOIN #county c ON c.county_fips = h.county_fips;
ALTER TABLE dbo.Ref_Zip_County ALTER COLUMN zip char(5) NOT NULL;
ALTER TABLE dbo.Ref_Zip_County ALTER COLUMN county_fips char(5) NOT NULL;
ALTER TABLE dbo.Ref_Zip_County ADD CONSTRAINT PK_Ref_Zip_County PRIMARY KEY (zip, county_fips);

-- A4. Ref_Zip: one row per ZIP from any of the three sources
IF OBJECT_ID('dbo.Ref_Zip') IS NOT NULL DROP TABLE dbo.Ref_Zip;
CREATE TABLE dbo.Ref_Zip (
    zip               char(5)       NOT NULL PRIMARY KEY,
    state             char(2)       NULL,
    zip_type          varchar(60)   NULL,      -- ERS: 'ZIP Code Area' / post office / large-volume customer
    po_name           varchar(100)  NULL,
    usps_city         varchar(100)  NULL,
    ruca_primary      tinyint       NULL,      -- 1-10 (99 = not coded)
    ruca_secondary    decimal(5,1)  NULL,
    rural_urban       varchar(10)   NULL,      -- Urban = RUCA 1-3, Rural = 4-10
    ruca_label        varchar(100)  NULL,
    forhp_rural       bit           NULL,      -- HRSA FORHP definition (separate from RUCA)
    county_fips       char(5)       NULL,      -- primary county (largest residential share)
    county_name       varchar(60)   NULL,
    county_res_share  decimal(7,4)  NULL,
    multi_county      bit           NULL,
    in_ruca           bit NOT NULL, in_forhp bit NOT NULL, in_hud bit NOT NULL,
    ruca_source       varchar(60)   NULL,
    forhp_source      varchar(60)   NULL,
    hud_quarter       varchar(10)   NULL,
    loaded_on         date          NOT NULL DEFAULT (CAST(GETDATE() AS date))
);

IF OBJECT_ID('tempdb..#zips') IS NOT NULL DROP TABLE #zips;
SELECT zip INTO #zips FROM #ruca UNION SELECT zip FROM #forhp UNION SELECT zip FROM #hud;

IF OBJECT_ID('tempdb..#pc') IS NOT NULL DROP TABLE #pc;
SELECT * INTO #pc FROM dbo.Ref_Zip_County WHERE is_primary = 1;

IF OBJECT_ID('tempdb..#nc') IS NOT NULL DROP TABLE #nc;
SELECT zip, COUNT(*) AS n_counties INTO #nc FROM dbo.Ref_Zip_County GROUP BY zip;

INSERT dbo.Ref_Zip (zip, state, zip_type, po_name, usps_city, ruca_primary, ruca_secondary, rural_urban, ruca_label,
                    forhp_rural, county_fips, county_name, county_res_share, multi_county,
                    in_ruca, in_forhp, in_hud, ruca_source, forhp_source, hud_quarter)
SELECT z.zip,
       COALESCE(r.state, pc.state),
       r.zip_type, r.po_name, pc.usps_city,
       r.ruca_primary, r.ruca_secondary,
       CASE WHEN r.ruca_primary BETWEEN 1 AND 3 THEN 'Urban'
            WHEN r.ruca_primary BETWEEN 4 AND 10 THEN 'Rural' END,
       CASE r.ruca_primary
            WHEN 1  THEN 'Metropolitan area core (primary flow within urbanized area)'
            WHEN 2  THEN 'Metropolitan area - high commuting to urban core'
            WHEN 3  THEN 'Metropolitan area - low commuting to urban core'
            WHEN 4  THEN 'Micropolitan area core'
            WHEN 5  THEN 'Micropolitan area - high commuting to micro core'
            WHEN 6  THEN 'Micropolitan area - low commuting to micro core'
            WHEN 7  THEN 'Small town core'
            WHEN 8  THEN 'Small town - high commuting to small town'
            WHEN 9  THEN 'Small town - low commuting to small town'
            WHEN 10 THEN 'Isolated small rural area'
            WHEN 99 THEN 'Not coded (no population / water)' END,
       f.forhp_rural,
       pc.county_fips, pc.county_name, CAST(pc.res_ratio AS decimal(7,4)),
       CASE WHEN nc.n_counties > 1 THEN 1 ELSE 0 END,
       CASE WHEN r.zip IS NULL THEN 0 ELSE 1 END,
       CASE WHEN f.zip IS NULL THEN 0 ELSE 1 END,
       CASE WHEN pc.zip IS NULL THEN 0 ELSE 1 END,
       CASE WHEN r.zip IS NOT NULL THEN @ruca_source END,
       CASE WHEN f.zip IS NOT NULL THEN @forhp_source END,
       CASE WHEN pc.zip IS NOT NULL THEN @hud_quarter END
FROM #zips z
LEFT JOIN (SELECT *, ROW_NUMBER() OVER (PARTITION BY zip ORDER BY ruca_primary) AS rn FROM #ruca) r
       ON r.zip = z.zip AND r.rn = 1
LEFT JOIN #forhp f ON f.zip = z.zip
LEFT JOIN #pc pc ON pc.zip = z.zip
LEFT JOIN #nc nc ON nc.zip = z.zip;

/* =====================================================================
   PART B - CHECKS (aggregate only)
   ===================================================================== */

-- B1. Source sizes and duplicates (RUCA should have no duplicate ZIPs)
SELECT 'RUCA rows' AS check_, COUNT(*) AS n FROM #ruca
UNION ALL SELECT 'RUCA duplicate ZIPs', COUNT(*) - COUNT(DISTINCT zip) FROM #ruca
UNION ALL SELECT 'RUCA unreadable code', SUM(CASE WHEN ruca_primary IS NULL THEN 1 ELSE 0 END) FROM #ruca
UNION ALL SELECT 'FORHP ZIPs', COUNT(*) FROM #forhp
UNION ALL SELECT 'FORHP rural = yes', SUM(forhp_rural) FROM #forhp
UNION ALL SELECT 'HUD ZIP-county rows', COUNT(*) FROM #hud
UNION ALL SELECT 'HUD distinct ZIPs', COUNT(DISTINCT zip) FROM #hud
UNION ALL SELECT 'Ref_Zip rows', COUNT(*) FROM dbo.Ref_Zip
UNION ALL SELECT 'Ref_Zip in all 3 sources', SUM(CASE WHEN in_ruca = 1 AND in_forhp = 1 AND in_hud = 1 THEN 1 ELSE 0 END) FROM dbo.Ref_Zip;

-- B2. New Mexico coverage
SELECT 'NM ZIPs' AS check_, COUNT(*) AS n FROM dbo.Ref_Zip WHERE state = 'NM'
UNION ALL SELECT 'NM ZIPs without RUCA', SUM(CASE WHEN ruca_primary IS NULL THEN 1 ELSE 0 END) FROM dbo.Ref_Zip WHERE state = 'NM'
UNION ALL SELECT 'NM ZIPs without county', SUM(CASE WHEN county_fips IS NULL THEN 1 ELSE 0 END) FROM dbo.Ref_Zip WHERE state = 'NM'
UNION ALL SELECT 'NM ZIPs spanning >1 county', SUM(CAST(multi_county AS int)) FROM dbo.Ref_Zip WHERE state = 'NM'
UNION ALL SELECT 'NM counties present in HUD (expect 33)', COUNT(DISTINCT county_fips) FROM dbo.Ref_Zip_County WHERE county_fips LIKE '35%'
UNION ALL SELECT 'NM county codes with no name (expect 0)', COUNT(*) FROM dbo.Ref_Zip_County WHERE county_fips LIKE '35%' AND county_name IS NULL
UNION ALL SELECT 'All ZIP-county rows with no county name', COUNT(*) FROM dbo.Ref_Zip_County WHERE county_name IS NULL;

-- B3. NM rural/urban by RUCA vs HRSA FORHP (they are different definitions)
SELECT ISNULL(rural_urban, '(no RUCA)') AS ruca_rural_urban,
       CASE forhp_rural WHEN 1 THEN 'FORHP rural' WHEN 0 THEN 'FORHP not rural' ELSE '(not in FORHP file)' END AS forhp,
       COUNT(*) AS nm_zips
FROM dbo.Ref_Zip WHERE state = 'NM'
GROUP BY ISNULL(rural_urban, '(no RUCA)'),
         CASE forhp_rural WHEN 1 THEN 'FORHP rural' WHEN 0 THEN 'FORHP not rural' ELSE '(not in FORHP file)' END
ORDER BY 1, 2;

-- B4. What changes for NM ZIPs vs the OLD Status_Zip_Codes (original table, parked by Part C;
--     before Part C has run, change the name below to dbo.Status_Zip_Codes)
IF OBJECT_ID('tempdb..#old') IS NOT NULL DROP TABLE #old;
SELECT zip, MIN(TRY_CAST(primaryRUCA AS int)) AS old_ruca, COUNT(DISTINCT primaryRUCA) AS n_codes
INTO #old
FROM dbo.zz_deprecated_Status_Zip_Codes GROUP BY zip;

SELECT CASE WHEN o.zip IS NULL THEN 'new ZIP (not in old table)'
            WHEN o.n_codes > 1 THEN 'old had conflicting codes'
            WHEN o.old_ruca = n.ruca_primary THEN 'same RUCA'
            WHEN (o.old_ruca BETWEEN 1 AND 3 AND n.ruca_primary BETWEEN 1 AND 3)
              OR (o.old_ruca BETWEEN 4 AND 10 AND n.ruca_primary BETWEEN 4 AND 10) THEN 'RUCA changed, same rural/urban'
            WHEN o.old_ruca IS NULL OR n.ruca_primary IS NULL THEN 'code missing in old or new'
            ELSE 'rural/urban CHANGED' END AS comparison,
       COUNT(*) AS nm_zips
FROM dbo.Ref_Zip n
LEFT JOIN #old o ON o.zip = n.zip
WHERE n.state = 'NM'
GROUP BY CASE WHEN o.zip IS NULL THEN 'new ZIP (not in old table)'
              WHEN o.n_codes > 1 THEN 'old had conflicting codes'
              WHEN o.old_ruca = n.ruca_primary THEN 'same RUCA'
              WHEN (o.old_ruca BETWEEN 1 AND 3 AND n.ruca_primary BETWEEN 1 AND 3)
              OR (o.old_ruca BETWEEN 4 AND 10 AND n.ruca_primary BETWEEN 4 AND 10) THEN 'RUCA changed, same rural/urban'
            WHEN o.old_ruca IS NULL OR n.ruca_primary IS NULL THEN 'code missing in old or new'
              ELSE 'rural/urban CHANGED' END;

-- B5. Effect on FY2026 patients (rural share old vs new) - aggregate
IF OBJECT_ID('tempdb..#pz') IS NOT NULL DROP TABLE #pz;
SELECT pat_id1, LEFT(LTRIM(pat_postal), 5) AS zip5,
       ROW_NUMBER() OVER (PARTITION BY pat_id1 ORDER BY appt_dt DESC) AS rn
INTO #pz
FROM dbo.Visits_Databook_dtls_2026_LOCKED WHERE FY = 2026;

IF OBJECT_ID('tempdb..#old1') IS NOT NULL DROP TABLE #old1;
SELECT zip, primaryRUCA,
       ROW_NUMBER() OVER (PARTITION BY zip ORDER BY CASE WHEN ISNULL(primaryRUCA,'') = '' THEN 1 ELSE 0 END) AS rn
INTO #old1
FROM dbo.zz_deprecated_Status_Zip_Codes;            -- original table (see B4 note)

SELECT COUNT(*) AS patients,
       SUM(CASE WHEN TRY_CAST(o.primaryRUCA AS int) BETWEEN 4 AND 10 THEN 1 ELSE 0 END) AS rural_old,
       SUM(CASE WHEN n.rural_urban = 'Rural' THEN 1 ELSE 0 END)                       AS rural_new_ruca2020,
       SUM(CASE WHEN n.forhp_rural = 1 THEN 1 ELSE 0 END)                             AS rural_forhp,
       SUM(CASE WHEN n.zip IS NULL THEN 1 ELSE 0 END)                                 AS zip_not_found_new
FROM #pz pz
LEFT JOIN #old1 o ON o.zip = pz.zip5 AND o.rn = 1
LEFT JOIN dbo.Ref_Zip n ON n.zip = pz.zip5
WHERE pz.rn = 1;
GO

/* =====================================================================
   PART C - RETIRE OLD TABLES, KEEP THEIR NAMES AS VIEWS
   Run only after reviewing Part B. Each old table is renamed (zz_deprecated_)
   so it can be restored in seconds:  EXEC sp_rename 'dbo.zz_deprecated_X', 'X';
   ===================================================================== */
/*  -- remove this line to run Part C

IF OBJECT_ID('dbo.fed_rural_zips_2020', 'U') IS NOT NULL EXEC sp_rename 'dbo.fed_rural_zips_2020', 'zz_deprecated_fed_rural_zips_2020';
IF OBJECT_ID('dbo.Status_Zip_Codes',   'U') IS NOT NULL EXEC sp_rename 'dbo.Status_Zip_Codes',   'zz_deprecated_Status_Zip_Codes';
IF OBJECT_ID('dbo.ruralZips',          'U') IS NOT NULL EXEC sp_rename 'dbo.ruralZips',          'zz_deprecated_ruralZips';
IF OBJECT_ID('dbo.zip_city_county_nm', 'U') IS NOT NULL EXEC sp_rename 'dbo.zip_city_county_nm', 'zz_deprecated_zip_city_county_nm';
GO

-- Same column names and types as the old table; one row per ZIP; whole country.
CREATE OR ALTER VIEW dbo.Status_Zip_Codes AS
SELECT CAST(zip AS varchar(5))                          AS zip,
       CAST(state AS varchar(2))                        AS state,
       CAST(ruca_primary AS varchar(5))                 AS primaryRUCA,
       CAST(CASE WHEN rural_urban IS NOT NULL THEN rural_urban
                 ELSE 'No ZCTA match' END AS varchar(25)) AS ruralUrbanStatus,
       CAST(COALESCE(ruca_label, zip_type) AS varchar(75)) AS classification,
       CAST('ERS2020' AS varchar(10))                   AS source
FROM dbo.Ref_Zip;
GO

CREATE OR ALTER VIEW dbo.ruralZips AS                  -- old table: rural (RUCA 4-10) plus uncoded ZIPs
SELECT CAST(zip AS numeric(20,0))                       AS zip,
       CAST(state AS varchar(2))                        AS state,
       CAST(ruca_primary AS varchar(10))                AS primaryRuca,
       CAST(COALESCE(ruca_label, zip_type) AS varchar(100)) AS classification,
       CAST('ERS2020' AS varchar(10))                   AS source
FROM dbo.Ref_Zip
WHERE ruca_primary BETWEEN 4 AND 10 OR ruca_primary IS NULL;
GO

CREATE OR ALTER VIEW dbo.zip_city_county_nm AS         -- now covers every NM ZIP (old table had 115)
SELECT CAST(zip AS varchar(5))                          AS zip,
       CAST(COALESCE(usps_city, po_name) AS varchar(30)) AS city,
       CAST(county_name AS varchar(30))                 AS county
FROM dbo.Ref_Zip
WHERE state = 'NM' AND county_name IS NOT NULL;
GO

*/
