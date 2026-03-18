-- View active processes
-- [dbo].[sp_processes] @showplan = 1
CREATE OR ALTER PROCEDURE [dbo].[sp_processes]
  @showplan bit = 0
---
WITH EXECUTE AS OWNER
---
AS
  SET NOCOUNT ON

  DECLARE
    @session_id smallint,
    @request_id int,
    @time_const numeric(18, 2) = 86400000.00 -- To convert milliseconds to time

  SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED

  SELECT DISTINCT
    S.[session_id],
    S.[host_name],
    S.[program_name],
    S.[nt_domain],
    S.[nt_user_name],
    S.[original_login_name],
    S.[status],
    S.[context_info],
    S.[database_id],
    [activated_procedure_name] = CAST(NULL AS varchar(200)),
    R.[blocking_session_id],
    R.[scheduler_id]
  INTO #dm_exec_sessions
  FROM [sys].[dm_exec_sessions] S
  LEFT JOIN [sys].[dm_exec_requests] R ON R.[session_id] = S.[session_id] AND R.[sql_handle] IS NOT NULL
  WHERE ISNULL(R.[wait_type], '') != 'BROKER_RECEIVE_WAITFOR'

  CREATE INDEX [IX_#dm_exec_sessions__blocking_session_id] ON #dm_exec_sessions ([blocking_session_id])

  INSERT INTO #dm_exec_sessions([session_id], [Database_id], [activated_procedure_name], [original_login_name],
    [status], [host_name]
  )
  SELECT [spid], [database_id], [procedure_name], [execute_as] = 'ServiceBroker',
    [status] = 'running', @@SERVERNAME
  FROM [sys].[dm_broker_activated_tasks]

--#region #tempdb_allocations
  SELECT
    t_info.[session_id],
    [tempdb_allocations_mb] = SUM(t_info.[tempdb_allocations]) * 8 / 1024,
    [tempdb_current_mb]     = SUM(t_info.[tempdb_current]) * 8 / 1024
  INTO #tempdb_allocations
  FROM
  (
    SELECT
      tsu.[session_id],
      tsu.[request_id],
      [tempdb_allocations] = tsu.[user_objects_alloc_page_count] + tsu.[internal_objects_alloc_page_count],
      [tempdb_current]     = tsu.[user_objects_alloc_page_count] + tsu.[internal_objects_alloc_page_count] - tsu.[user_objects_dealloc_page_count] - tsu.[internal_objects_dealloc_page_count]
    FROM sys.dm_db_task_space_usage AS tsu

    UNION ALL

    SELECT
      ssu.[session_id],
      NULL AS [request_id],
      [tempdb_allocations] = ssu.[user_objects_alloc_page_count] + ssu.[internal_objects_alloc_page_count],
      [tempdb_current]     = ssu.[user_objects_alloc_page_count] + ssu.[internal_objects_alloc_page_count] - ssu.[user_objects_dealloc_page_count] - ssu.[internal_objects_dealloc_page_count]
    FROM sys.dm_db_session_space_usage AS ssu

  ) AS t_info
  GROUP BY
    t_info.[session_id]
  HAVING SUM(t_info.[tempdb_allocations]) <> 0 OR SUM(t_info.[tempdb_current]) <> 0
--#endregion #tempdb_allocations

  CREATE TABLE #Jobs ([job_id] varchar(36) PRIMARY KEY CLUSTERED, [name] sysname)

  INSERT INTO #Jobs
  SELECT DISTINCT
    [job_id] = RIGHT(REPLACE(CONVERT(varchar(36), J.[job_id]), '-', ''), 16),
    [name]
  FROM [msdb].[dbo].[sysjobs] J
  WHERE J.[enabled] = 1

  SELECT
    wt.[session_id],
    [threads]              = COUNT(*),
    [resource_description] = MAX([resource_description])
  INTO #waits
  FROM [sys].[dm_os_waiting_tasks] wt
  INNER JOIN [sys].[dm_os_tasks] ot ON ot.[task_address] = wt.[waiting_task_address]
  INNER JOIN [sys].[dm_exec_sessions] es ON es.[session_id] = wt.[session_id]
  WHERE es.[is_user_process] = 1
    AND wt.[wait_type] != 'BROKER_RECEIVE_WAITFOR'
  GROUP BY wt.[session_id]

  SELECT
    [spid]        = S.[session_id],
    [request_id]  = R.[request_id],
    [Id]          = IDENTITY(int, 1, 1), -- for building the blocking tree
    [ParentId]    = CAST(NULL AS int),

    [status]      = R.[status],
    [TotalTime]   = CASE
                      WHEN FLOOR(R.[total_elapsed_time] / @time_const) > 0 THEN CAST(FLOOR(R.[total_elapsed_time] / @time_const) AS VarChar(20))+ 'day '
                      ELSE ''
                    END
                    + CONVERT(VarChar(20), CAST(R.[total_elapsed_time] / @time_const AS DateTime), 108),
    [Login]       = S.[original_login_name],
    [HostName]    = S.[host_name],
    [ProgramName] = CASE
                      WHEN S.[activated_procedure_name] IS NOT NULL THEN 'Service Broker Activation'
                      WHEN LEFT(S.[program_name], 31) = 'SQLAgent - TSQL JobStep (Job 0x' THEN J.[name]
                      ELSE S.[program_name]
                    END,
    [DBName]      = DB_NAME(R.[database_id]),
    [BlkBy]       = CASE
                      WHEN R.[blocking_session_id] = 0 THEN ''
                      ELSE CAST(R.[blocking_session_id] AS varchar(20))
                            + ' (' + CONVERT(VarChar(20), CAST(R.[wait_time] / @time_const AS DateTime), 108) + ')'
                            + ' - ' + R.[wait_resource]
                    END,
    [OpenTran]    = R.[open_transaction_count],
    [Threads]     = R.[dop],
    [Object]      = CASE
                      WHEN [activated_procedure_name] IS NOT NULL THEN [activated_procedure_name]
                      WHEN T.[objectid] IS NULL AND R.[executing_managed_code] = 1 THEN 'CLR: ' + DM.[appdomain_name]
                      WHEN T.[objectid] IS NULL THEN NULL
                      ELSE ISNULL('[' + T.[schema_name] + '].[' + T.[object_name] + ']' + CASE WHEN T.[number] IN (0, 1) THEN '' ELSE ';' + CAST(T.[number] AS varchar(20)) END, '???')
                    END,
    [Params]      = CASE WHEN R.[percent_complete] > 0 THEN CAST(CAST(R.[percent_complete] AS numeric(18,2)) AS varchar(10)) + '% complete' END,
    [Cmd]         = R.[command],
    [SQLText]     = CASE
--#region
                      WHEN R.[executing_managed_code] = 1 THEN 'CLR: ' + DM.[appdomain_name]
                      WHEN T.[encrypted] = 1 THEN '<< encrypted >>'
                      WHEN R.[statement_start_offset] < 0 OR R.[statement_end_offset] < 0 OR R.[statement_end_offset] < R.[statement_start_offset]
                          THEN T.[text]
                      WHEN T.[object_name] IS NOT NULL
                        THEN SUBSTRING(
                                  [text],
                                  [statement_start_offset] / 2,
                                  (CASE
                                      WHEN [statement_end_offset] = -1 THEN LEN(CONVERT(nvarchar(MAX), [text])) * 2
                                      ELSE [statement_end_offset]
                                    END - [statement_start_offset]
                                    ) / 2 + 2
                                  )
                      ELSE T.[text]
                    END,
--#endregion

    [InputBuffers]            = RIGHT([InputBuffers], LEN([InputBuffers]) - PATINDEX('%[^' + CHAR(13) + CHAR(10) + ']%', [InputBuffers]) + 1),
    [ElapsedTime_sec]         = CAST(R.[total_elapsed_time] / 1000.0 AS decimal(18, 4)),
    [CPUTime_sec]             = CAST(R.[cpu_time] / 1000.0 AS decimal(18, 4)),
    [Mem_pages]               = R.[granted_query_memory],
    [Mem_kb]                  = R.[granted_query_memory] * 8,
    [Reads_oper]              = R.[reads],
    [Writes_oper]             = R.[writes],
    [blocking_session_id]     = NULLIF(R.[blocking_session_id], 0),
    [ContextInfo]             = CONVERT(varchar(128), R.[context_info]),
    [plan_handle]             = R.[plan_handle],
    [statement_start_offset]  = R.[statement_start_offset],
    [statement_end_offset]    = R.[statement_end_offset],
    [QueryPlanText]           = CAST(NULL AS varchar(MAX)),
    [ActualQueryPlanText]     = CAST(NULL AS varchar(MAX)),
    [requested_memory_kb]     = MG.[requested_memory_kb],
    [wait_resource]           = CAST(ISNULL('(' + REPLACE(PARSENAME(CONVERT(varchar(30), CAST(R.[wait_time] AS money), 1), 2), ',', ' ') + N' ms) ' + R.[wait_type], '') + ISNULL(', ' + [resource_description], '') AS varchar(1000)),
    [tempdb_allocations_mb]   = tmp.[tempdb_allocations_mb],
    [tempdb_current_mb]       = tmp.[tempdb_current_mb],
    [scheduler_id]            = R.[scheduler_id],
    [runnable_tasks_count]    = SCH.[runnable_tasks_count]
  INTO #sessions
  FROM #dm_exec_sessions S
  LEFT JOIN sys.dm_exec_requests R ON R.[session_id] = S.[session_id] AND R.[sql_handle] IS NOT NULL
  LEFT JOIN sys.dm_clr_tasks TS ON TS.[sos_task_address] = R.[task_address]
  LEFT JOIN sys.dm_clr_appdomains DM ON DM.[appdomain_address] = TS.[appdomain_address]
  LEFT JOIN sys.dm_os_schedulers SCH ON SCH.[scheduler_id] = R.[scheduler_id]
  OUTER APPLY (
    SELECT TOP 1
      [InputBuffers] = CAST(
                         REPLACE(
                           IIF(
                             CHARINDEX(')EXEC', IB.[event_info]) > 0,
                             SUBSTRING(IB.[event_info], CHARINDEX(')EXEC', IB.[event_info]) + 1, 8000),
                             IB.[event_info]
                           ),
                           'BackOffice.BackOffice.',
                           'BackOffice.'
                         ) AS varchar(8000))
    FROM [sys].[dm_exec_input_buffer](R.[session_id], R.[request_id]) IB
  ) IB
  OUTER APPLY (
    SELECT [requested_memory_kb] = SUM([requested_memory_kb])
    FROM sys.dm_exec_query_memory_grants MG
    WHERE MG.[session_id] = S.[session_id] AND (MG.[request_id] = 0 OR MG.[request_id] = R.[request_id])
  ) MG
  LEFT JOIN #tempdb_allocations tmp ON tmp.[session_id] = S.[session_id]
  LEFT JOIN #waits SP ON SP.[session_id] = R.[session_id]
  OUTER APPLY
  (
    SELECT TOP 1
      [objectid]    = T.[objectid],
      [schema_name] = OBJECT_SCHEMA_NAME(T.[objectid], T.[dbid]),
      [object_name] = OBJECT_NAME(T.[objectid], T.[dbid]),
      [number]      = T.[number],
      [encrypted]   = T.[encrypted],
      [text]        = T.[text]
    FROM [sys].[dm_exec_sql_text](R.[sql_handle]) T
  ) T
  LEFT JOIN #Jobs J ON J.[job_id] = SUBSTRING(S.[program_name], 48, 16)
  WHERE S.[session_id] <> @@SPID
    --AND S.[is_user_process] = 1
    AND ((S.[status] NOT IN ('sleeping') AND R.[session_id] IS NOT NULL) OR EXISTS(SELECT * FROM #dm_exec_sessions DD WHERE DD.[blocking_session_id] = S.[session_id])) -- include sleeping sessions that are blocking others
    AND ISNULL(T.[text], '') <> 'sp_server_diagnostics'
    AND (T.[text] IS NULL OR T.[text] NOT LIKE 'WAITFOR (RECEIVE%') /* Exclude Service Broker processes */
  --ORDER BY [SPID]
  OPTION (RECOMPILE)

  UPDATE S SET
    [ParentId] = (SELECT TOP 1 [Id]
                  FROM #sessions
                  WHERE [spid] = S.[blocking_session_id]
    )
  FROM #sessions S
  WHERE [blocking_session_id] IS NOT NULL

  IF @showplan = 1 BEGIN
--#region PLAN
    DECLARE plan_cursor
    CURSOR LOCAL FAST_FORWARD FOR
    SELECT
      [spid],
      [request_id]
    FROM #sessions S
    WHERE S.[plan_handle] IS NOT NULL
    OPTION (KEEPFIXED PLAN);

    OPEN plan_cursor;

    FETCH NEXT FROM plan_cursor
    INTO
      @session_id,
      @request_id

    SET LOCK_TIMEOUT 50

    WHILE @@FETCH_STATUS = 0
    BEGIN
      BEGIN TRY
        UPDATE S SET
          [QueryPlanText]       = CAST(PL.[query_plan] AS nvarchar(max)),
          [ActualQueryPlanText] = CAST(Q.[query_plan] AS nvarchar(max))
        FROM #sessions S
        OUTER APPLY sys.dm_exec_text_query_plan(S.[plan_handle], S.[statement_start_offset], S.[statement_end_offset]) PL
        OUTER APPLY sys.dm_exec_query_statistics_xml(S.[spid]) Q
        WHERE S.[spid] = @session_id
          AND S.[request_id] = @request_id
        OPTION (KEEPFIXED PLAN)

      END TRY
      BEGIN CATCH

      END CATCH;

      FETCH NEXT FROM plan_cursor
      INTO @session_id, @request_id

    END;

    --Return this to the default
    SET LOCK_TIMEOUT -1;

    CLOSE plan_cursor;
    DEALLOCATE plan_cursor;
--#endregion PLAN
  END

  SELECT
    *,
    [RemovePlanHandleFromCache] =
    CASE
      WHEN [plan_handle] IS NOT NULL THEN 'DBCC FREEPROCCACHE (' + CONVERT(VARCHAR(128), [plan_handle], 1) + ')'
      ELSE 'N/A'
    END
  FROM #sessions
  ORDER BY [ElapsedTime_sec] DESC
