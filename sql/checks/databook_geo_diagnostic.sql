/* =====================================================================
   Databook geography diagnostic - FY2026
   Current logic (as stored in the LOCKED table) vs proposed logic:
     state  = Admin state if a valid 2-letter code, else state of the ZIP (Ref_Zip)
     county = primary county of the ZIP (Ref_Zip / HUD), NM only
   Aggregate output only.
   ===================================================================== */
USE MosaiqAdmin;
SET NOCOUNT ON;

IF OBJECT_ID('tempdb..#p') IS NOT NULL DROP TABLE #p;
SELECT DISTINCT d.pat_id1, d.in_state AS cur_in_state, d.in_Bernalillo AS cur_in_bern, d.pat_county AS cur_county
INTO #p
FROM dbo.Visits_Databook_dtls_2026_LOCKED d
WHERE d.FY = '2026';

IF OBJECT_ID('tempdb..#new') IS NOT NULL DROP TABLE #new;
SELECT p.*,
       UPPER(LTRIM(RTRIM(a.pat_state)))                                   AS admin_state,
       CASE WHEN LEFT(LTRIM(a.pat_postal), 5) LIKE '[0-9][0-9][0-9][0-9][0-9]'
            THEN LEFT(LTRIM(a.pat_postal), 5) END                         AS zip5,
       z.state AS zip_state, z.county_name AS zip_county
INTO #new
FROM #p p
LEFT JOIN MosaiqAdmin.mqc.Admin a ON a.pat_id1 = p.pat_id1
LEFT JOIN dbo.Ref_Zip z ON z.zip = CASE WHEN LEFT(LTRIM(a.pat_postal), 5) LIKE '[0-9][0-9][0-9][0-9][0-9]'
                                        THEN LEFT(LTRIM(a.pat_postal), 5) END;

IF OBJECT_ID('tempdb..#cmp') IS NOT NULL DROP TABLE #cmp;
SELECT n.*,
       CASE WHEN n.admin_state LIKE '[A-Z][A-Z]' AND n.admin_state <> 'UN' THEN n.admin_state
            ELSE n.zip_state END                                          AS new_state
INTO #cmp
FROM #new n;

-- 1) Why patients have the geography they have (current logic)
SELECT CASE WHEN admin_state IS NULL OR admin_state = '' THEN 'Admin state blank'
            WHEN admin_state NOT LIKE '[A-Z][A-Z]'        THEN 'Admin state not a 2-letter code'
            ELSE 'Admin state OK' END                     AS state_source,
       CASE WHEN zip5 IS NULL THEN 'ZIP missing/invalid'
            WHEN zip_state IS NULL THEN 'ZIP not in Ref_Zip'
            ELSE 'ZIP OK' END                             AS zip_source,
       cur_in_state, COUNT(*) AS patients
FROM #cmp
GROUP BY CASE WHEN admin_state IS NULL OR admin_state = '' THEN 'Admin state blank'
              WHEN admin_state NOT LIKE '[A-Z][A-Z]'        THEN 'Admin state not a 2-letter code'
              ELSE 'Admin state OK' END,
         CASE WHEN zip5 IS NULL THEN 'ZIP missing/invalid'
              WHEN zip_state IS NULL THEN 'ZIP not in Ref_Zip'
              ELSE 'ZIP OK' END,
         cur_in_state
ORDER BY patients DESC;

-- 2) Current vs proposed residence group
SELECT CASE WHEN cur_in_state = 'Y' AND cur_in_bern = 'Y' THEN 'Bernco'
            WHEN cur_in_state = 'Y' THEN 'NM outside Bernco' ELSE 'Out of state / unknown' END AS current_group,
       CASE WHEN new_state = 'NM' AND zip_county = 'Bernalillo' THEN 'Bernco'
            WHEN new_state = 'NM' THEN 'NM outside Bernco'
            WHEN new_state IS NULL THEN 'Unknown (no state, no ZIP)'
            ELSE 'Out of state' END                                                          AS proposed_group,
       COUNT(*) AS patients
FROM #cmp
GROUP BY CASE WHEN cur_in_state = 'Y' AND cur_in_bern = 'Y' THEN 'Bernco'
              WHEN cur_in_state = 'Y' THEN 'NM outside Bernco' ELSE 'Out of state / unknown' END,
         CASE WHEN new_state = 'NM' AND zip_county = 'Bernalillo' THEN 'Bernco'
              WHEN new_state = 'NM' THEN 'NM outside Bernco'
              WHEN new_state IS NULL THEN 'Unknown (no state, no ZIP)'
              ELSE 'Out of state' END
ORDER BY 1, 2;

-- 3) NM patients whose county was 'unknown' / '?' under current logic, and what Ref_Zip says
SELECT cur_county, ISNULL(zip_county, '(no county for ZIP)') AS ref_zip_county, COUNT(*) AS patients
FROM #cmp
WHERE cur_in_state = 'Y' AND (cur_county IN ('unknown', '?', 'OUT OF STATE') OR cur_county IS NULL)
GROUP BY cur_county, ISNULL(zip_county, '(no county for ZIP)')
ORDER BY patients DESC;

-- 4) Admin state vs ZIP state disagreements (data-entry check)
SELECT admin_state, zip_state, COUNT(*) AS patients
FROM #cmp
WHERE admin_state LIKE '[A-Z][A-Z]' AND zip_state IS NOT NULL AND admin_state <> zip_state
GROUP BY admin_state, zip_state
ORDER BY patients DESC;
