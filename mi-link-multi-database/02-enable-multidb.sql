-- 02-enable-multidb.sql
-- Run on SQLLAB-SQL5 and on SQLLAB-SQL6, connecting to each instance directly. The setting is
-- instance-specific, and multiple-database link mode must be enabled on every replica.
-- The mode is disabled by default. The setting survives restarts.
-- Requires SQL Server 2022 CU28 (16.0.4325.4) or later, Enterprise or Developer edition.
-- Remove any existing links before enabling or disabling the mode.
-- Re-runnable: enabling an already enabled replica leaves it enabled.
-- Roll back with 07-teardown.sql part E, which runs EXEC sys.sp_multidb_milink 0; on each replica after the link is gone.

SET NOCOUNT ON;
SET XACT_ABORT ON;
USE master;

DECLARE @msg nvarchar(400);

-- Build check: 16.0.4325.4 or later
DECLARE @ver varchar(20) = CAST(SERVERPROPERTY('ProductVersion') AS varchar(20));
IF CAST(PARSENAME(@ver, 4) AS int) <> 16
   OR CAST(PARSENAME(@ver, 2) AS int) < 4325
   OR (CAST(PARSENAME(@ver, 2) AS int) = 4325 AND CAST(PARSENAME(@ver, 1) AS int) < 4)
BEGIN
    SET @msg = N'This instance is on ' + @ver + N'. Multiple-database link mode needs SQL Server 2022 CU28 (16.0.4325.4) or later.';
    THROW 50010, @msg, 1;
END;

IF CAST(SERVERPROPERTY('Edition') AS nvarchar(128)) NOT LIKE N'%Enterprise%'
   AND CAST(SERVERPROPERTY('Edition') AS nvarchar(128)) NOT LIKE N'%Developer%'
    THROW 50011, 'Multiple-database link mode needs Enterprise or Developer edition.', 1;

IF OBJECT_ID(N'sys.sp_multidb_milink') IS NULL
    THROW 50012, 'sys.sp_multidb_milink is not available. Check the installed cumulative update.', 1;

-- Single-database links and multiple-database links cannot coexist on one instance.
IF EXISTS (SELECT 1 FROM sys.availability_groups WHERE is_distributed = 1)
BEGIN
    SELECT name AS distributed_ag FROM sys.availability_groups WHERE is_distributed = 1;
    THROW 50013, 'A distributed AG is present. Remove existing links or distributed AGs before changing the mode.', 1;
END;

-- Before
CREATE TABLE #mode (multidb_milink int);
INSERT INTO #mode EXEC sys.sp_multidb_milink;
SELECT @@SERVERNAME AS server_name, @ver AS product_version, multidb_milink AS mode_before FROM #mode;
DELETE FROM #mode;

EXEC sys.sp_multidb_milink 1;

-- After: expect 1
INSERT INTO #mode EXEC sys.sp_multidb_milink;
SELECT @@SERVERNAME AS server_name, multidb_milink AS mode_after FROM #mode;

IF EXISTS (SELECT 1 FROM #mode WHERE multidb_milink <> 1)
    THROW 50014, 'Multiple-database link mode is not enabled after the call.', 1;
