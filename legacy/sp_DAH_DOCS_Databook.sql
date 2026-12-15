USE [MosaiqAdmin]
GO

/****** Object:  StoredProcedure [dbo].[sp_DAH_DOCS_Databook]    Script Date: 12/14/2026 10:29:11 PM ******/
SET ANSI_NULLS ON
GO

SET QUOTED_IDENTIFIER ON
GO


-- =============================================
-- Author:		<Author,,Name>
-- Create date: <Create Date,,>
-- Description:	<Description,,>
-- =============================================
CREATE PROCEDURE [dbo].[sp_DAH_DOCS_Databook] 

AS


/* Data book 2020 Included buckets and examples:
	Clinic Procedures:				EKGs, Biopsies, X-Rays
	RO Machine:						Procedures occuring on a Rad-Onc machine
	Shot Clinic:					Injections, Port Draws, etc.
	Infusion:						Chemo, Hydration, Transfusions, Phlebotomies ...
	Physician/App:					MDs, APPs (aka Midlevels: Nurse Practitioners, Physician Assistants...), Fellows  
	PFSS:							Genetic Counselors, Psychologists  
	Non-billable Support Services:	Protocol Nurse Visits, Nutrition Consults, Nurse Visits...
	
	How to count visits for a patient in a day:
	Clinic Procedures	counted by Distinct Distinct Patient, Appt Date and Activity (ie. if patient has and EKG appt and a biopsy appt in 1 day, that is counted as 2 visits)
	
	RO Machine			counted by Distinct Patient, Appt Date (ie. if a patient has 2 appts on RO Machines in 1 day, that is counted as 1 visit)
	Shot Clinic			counted by Distinct Patient, Appt Date (ie. if a patient has a port draw appt and an injection appt in 1 day, that is counted as 1 visit)
	Infusion			counted by Distinct Patient, Appt Date (ie. if a patient has a hydration appt and an infusion appt in 1 day, that is counted as 1 visit)
	
	Physician/App		counted by Distinct Patient, Appt Date, provider (ie. if a patient sees the same doctor twice in one day, that is counted as 1 visit)
	PFSS				counted by Distinct Patient, Appt Date, provider (ie. if a patient sees the same PFSS provider twice in one day, that is counted as 1 visit)
	Non-billable Suppt	counted by Distinct Patient, Appt Date, provider (ie. if a patient sees the same nurse twice in one day, that is counted as 1 visit) 

** Excluded from Data book 2020:
	Administrative Appts such as appts with Medical Records staff or with Financial Counselors
	Gamma-Knife Procedures performed at Lovelace Hospital
	Notes 
	No-Bills (6/9/21:  Discovered that patients are actually seen at these appts, but the activity is not identified since David Hopper wants to track that patient is not to be billed for activity.
					These have never been counted and so won't be in the future).
	Excluded in error:  Telephone Visits

** Mapping from 2020 to 2021 buckets:



*/


GO


