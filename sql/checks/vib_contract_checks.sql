/* =====================================================================
   Visits_in_Buckets (vib) - checks on its output, from the outside
   ---------------------------------------------------------------------
   Tests what the databook ASSUMES about vib, without opening vib itself.
   Uses only columns the databook procedures already read. Aggregate only.
   Each block returns rows ONLY when something looks wrong (except 6-7,
   which are trend tables to eyeball).
   ===================================================================== */
USE MosaiqAdmin;
SET NOCOUNT ON;
DECLARE @fy smallint = 2026;

IF OBJECT_ID('tempdb..#v') IS NOT NULL DROP TABLE #v;
SELECT FY, visit_bucket, is_billable_professional_visit, is_TeleMed, actv_code_desc,
       appt_dt, pat_id1, prov_key_MQ, sch_id, sch_set_id, Seq_Group, Seq_Pat_Appts_Per_Day_by_Group
INTO #v
FROM dbo.Visits_in_Buckets
WHERE FY IN (@fy - 1, @fy);

/* A1. Required fields present (databook drops nothing explicitly, so blanks leak into counts) */
SELECT FY, 'missing ' + col AS problem, n
FROM (SELECT FY,
             SUM(CASE WHEN pat_id1 IS NULL THEN 1 ELSE 0 END)       AS pat_id1,
             SUM(CASE WHEN appt_dt IS NULL THEN 1 ELSE 0 END)       AS appt_dt,
             SUM(CASE WHEN sch_set_id IS NULL THEN 1 ELSE 0 END)    AS sch_set_id,
             SUM(CASE WHEN visit_bucket IS NULL THEN 1 ELSE 0 END)  AS visit_bucket,
             SUM(CASE WHEN Seq_Pat_Appts_Per_Day_by_Group IS NULL THEN 1 ELSE 0 END) AS seq
      FROM #v GROUP BY FY) s
UNPIVOT (n FOR col IN (pat_id1, appt_dt, sch_set_id, visit_bucket, seq)) u
WHERE n > 0;

/* A2. FY agrees with the appointment date (UNM FY = July-June) */
SELECT FY, COUNT(*) AS rows_with_fy_not_matching_appt_dt
FROM #v
WHERE TRY_CONVERT(date, appt_dt, 112) IS NOT NULL
  AND FY <> YEAR(DATEADD(month, 6, TRY_CONVERT(date, appt_dt, 112)))
GROUP BY FY;

/* A3. Unreadable appointment dates */
SELECT FY, COUNT(*) AS unreadable_appt_dt
FROM #v WHERE TRY_CONVERT(date, appt_dt, 112) IS NULL
GROUP BY FY HAVING COUNT(*) > 0;

/* B1. Same appointment (sch_id) appearing more than once */
SELECT FY, COUNT(*) AS sch_ids_repeated, SUM(n - 1) AS extra_rows
FROM (SELECT FY, sch_id, COUNT(*) AS n FROM #v WHERE sch_id IS NOT NULL GROUP BY FY, sch_id HAVING COUNT(*) > 1) d
GROUP BY FY;

/* B2. The 'one counted row per patient / day / group' rule:
       exactly one row with Seq = 1 for every patient-day-group */
SELECT FY, visit_bucket,
       SUM(CASE WHEN n_seq1 = 0 THEN 1 ELSE 0 END) AS groups_with_no_seq1,
       SUM(CASE WHEN n_seq1 > 1 THEN 1 ELSE 0 END) AS groups_with_several_seq1
FROM (SELECT FY, visit_bucket, pat_id1, appt_dt, Seq_Group,
             SUM(CASE WHEN Seq_Pat_Appts_Per_Day_by_Group = 1 THEN 1 ELSE 0 END) AS n_seq1
      FROM #v GROUP BY FY, visit_bucket, pat_id1, appt_dt, Seq_Group) g
GROUP BY FY, visit_bucket
HAVING SUM(CASE WHEN n_seq1 = 0 THEN 1 ELSE 0 END) > 0 OR SUM(CASE WHEN n_seq1 > 1 THEN 1 ELSE 0 END) > 0;

/* B3. Clinic procedures: documented as counted per ACTIVITY. If two different
       procedures on one day share a Seq_Group, only one is counted. */
SELECT FY, COUNT(*) AS patient_days_with_several_procedures_in_one_group
FROM (SELECT FY, pat_id1, appt_dt, Seq_Group
      FROM #v WHERE visit_bucket = 'Clinic Procedure'
      GROUP BY FY, pat_id1, appt_dt, Seq_Group
      HAVING COUNT(DISTINCT actv_code_desc) > 1) x
GROUP BY FY;

/* C1. Domain values: anything unexpected in the flag / bucket columns */
SELECT 'visit_bucket' AS col, visit_bucket AS value, COUNT(*) AS n FROM #v GROUP BY visit_bucket
UNION ALL SELECT 'is_billable_professional_visit', ISNULL(is_billable_professional_visit, '(null)'), COUNT(*) FROM #v GROUP BY is_billable_professional_visit
UNION ALL SELECT 'is_TeleMed', ISNULL(is_TeleMed, '(null)'), COUNT(*) FROM #v GROUP BY is_TeleMed
ORDER BY col, n DESC;

/* C2. Physician/APP and PFSS rows with no billable flag fall out of BOTH
       'Billable' and 'Non-Billable' categories in the databook */
SELECT FY, COUNT(*) AS prof_rows_without_billable_flag
FROM #v
WHERE visit_bucket IN ('Physician/APP', 'PFSS')
  AND Seq_Pat_Appts_Per_Day_by_Group = 1
  AND ISNULL(is_billable_professional_visit, '') NOT IN ('Y', 'N')
GROUP BY FY;

/* C3. 'New patient' activity names (only the exact 'New Patient' is counted today) */
SELECT actv_code_desc, COUNT(*) AS n
FROM #v
WHERE actv_code_desc LIKE '%new%' OR actv_code_desc LIKE '%NP%' OR actv_code_desc LIKE '%consult%'
GROUP BY actv_code_desc
ORDER BY n DESC;

/* D1. Monthly counted visits by bucket, this FY vs last - look for gaps or jumps */
SELECT LEFT(appt_dt, 6) AS yyyymm, visit_bucket, COUNT(*) AS counted_visits
FROM #v WHERE Seq_Pat_Appts_Per_Day_by_Group = 1
GROUP BY LEFT(appt_dt, 6), visit_bucket
ORDER BY visit_bucket, yyyymm;

/* D2. Telehealth share and new-patient share by month (sudden shifts = upstream change) */
SELECT LEFT(appt_dt, 6) AS yyyymm,
       COUNT(*) AS counted_visits,
       CAST(100.0 * SUM(CASE WHEN is_TeleMed = 'Y' THEN 1 ELSE 0 END) / COUNT(*) AS decimal(5,1)) AS pct_telemed,
       CAST(100.0 * SUM(CASE WHEN actv_code_desc = 'New Patient' THEN 1 ELSE 0 END) / COUNT(*) AS decimal(5,1)) AS pct_new_patient
FROM #v WHERE Seq_Pat_Appts_Per_Day_by_Group = 1
GROUP BY LEFT(appt_dt, 6)
ORDER BY yyyymm;
