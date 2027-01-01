-- 21-seeding-logbackup-job.sql
-- Run directly on SQLLAB-SQL6. Runs only on that instance because SQL Agent jobs are instance-specific.
-- Select and run one part at a time, from its BEGIN PART marker through its END PART marker.
--
-- Disable: before creating the MI side of the link.
-- Enable: after seeding of all databases has finished, or at teardown (07-teardown.sql part G).
--
-- The original enabled value is returned before the job is disabled and is saved as the extended
-- property MILink_DAG_TLogBackup_OriginalEnabled in msdb. Record it for teardown. A repeated Disable
-- keeps the first recorded value. Enable removes the saved value.

-- ===== BEGIN PART Disable =====
-------------------------------------------------------------------------------
-- Disable. Record the current state, then disable the log backup job.
-------------------------------------------------------------------------------
SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @job sysname = N'DAG-TLogBackup-DAGTEST-PERFILE';
DECLARE @property sysname = N'MILink_DAG_TLogBackup_OriginalEnabled';
DECLARE @enabled int, @original int, @rc int, @job_id uniqueidentifier;

IF @@SERVERNAME <> N'SQLLAB-SQL6'
    THROW 50110, 'Run this script directly on SQLLAB-SQL6.', 1;

SELECT @job_id = job_id, @enabled = enabled
FROM msdb.dbo.sysjobs
WHERE name = @job;

IF @job_id IS NULL
    THROW 50111, 'SQL Agent job DAG-TLogBackup-DAGTEST-PERFILE was not found on SQLLAB-SQL6.', 1;

SELECT @original = CONVERT(int, value)
FROM msdb.sys.extended_properties
WHERE class = 0 AND name = @property;

IF @original IS NULL
BEGIN
    SET @original = @enabled;
    EXEC msdb.sys.sp_addextendedproperty @name = @property, @value = @original;
END;

SELECT @@SERVERNAME AS server_name, @job AS job_name,
       @enabled AS enabled_before_this_run, @original AS original_enabled;
PRINT N'SQL Agent job ' + @job + N': original enabled value ' + CONVERT(nvarchar(10), @original) + N'. Record this value.';

EXEC @rc = msdb.dbo.sp_update_job @job_name = @job, @enabled = 0;
IF @rc <> 0
    THROW 50113, 'Could not disable the log backup job.', 1;

-- Disabling the job prevents future runs but does not stop a run already in progress.
SELECT @@SERVERNAME AS server_name, j.name AS job_name, j.enabled,
       CASE WHEN EXISTS
       (
           SELECT 1
           FROM msdb.dbo.sysjobactivity AS a
           WHERE a.job_id = j.job_id
             AND a.session_id = (SELECT MAX(session_id) FROM msdb.dbo.syssessions)
             AND a.start_execution_date IS NOT NULL
             AND a.stop_execution_date IS NULL
       ) THEN 1 ELSE 0 END AS currently_running
FROM msdb.dbo.sysjobs AS j
WHERE j.job_id = @job_id;
GO
-- ===== END PART Disable =====

-- ===== BEGIN PART Enable =====
-------------------------------------------------------------------------------
-- Enable. Set the log backup job to enabled.
-------------------------------------------------------------------------------
SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @job sysname = N'DAG-TLogBackup-DAGTEST-PERFILE';
DECLARE @rc int;

IF @@SERVERNAME <> N'SQLLAB-SQL6'
    THROW 50110, 'Run this script directly on SQLLAB-SQL6.', 1;

IF NOT EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = @job)
    PRINT N'SQL Agent job ' + @job + N' does not exist. No change.';
ELSE
BEGIN
    EXEC @rc = msdb.dbo.sp_update_job @job_name = @job, @enabled = 1;
    IF @rc <> 0
        THROW 50112, 'Could not enable the log backup job.', 1;
    IF EXISTS (SELECT 1 FROM msdb.sys.extended_properties
               WHERE class = 0 AND name = N'MILink_DAG_TLogBackup_OriginalEnabled')
        EXEC msdb.sys.sp_dropextendedproperty @name = N'MILink_DAG_TLogBackup_OriginalEnabled';

    SELECT @@SERVERNAME AS server_name, name AS job_name, enabled
    FROM msdb.dbo.sysjobs
    WHERE name = @job;
END;
GO
-- Remove any saved state left if the job was deleted.
IF @@SERVERNAME = N'SQLLAB-SQL6'
   AND EXISTS (SELECT 1 FROM msdb.sys.extended_properties
               WHERE class = 0 AND name = N'MILink_DAG_TLogBackup_OriginalEnabled')
   AND NOT EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = N'DAG-TLogBackup-DAGTEST-PERFILE')
    EXEC msdb.sys.sp_dropextendedproperty @name = N'MILink_DAG_TLogBackup_OriginalEnabled';
GO
-- ===== END PART Enable =====
