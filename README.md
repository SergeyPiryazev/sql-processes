# sp_processes

Stored procedure for monitoring active processes on MS SQL Server.

## Comparison with sp_WhoIsActive

[sp_WhoIsActive](http://whoisactive.com/) by Adam Machanic is the most popular alternative. Key differences:

### Present here, absent in sp_WhoIsActive

| Feature | Description |
|---------|-------------|
| **Actual execution plan** | `ActualQueryPlanText` via `sys.dm_exec_query_statistics_xml` — shows a live plan with real row counts while the query is still running, without waiting for it to finish |
| **SQL Agent Job names** | Automatically resolves the hex job_id from `program_name` into a human-readable job name from `msdb` |
| **Service Broker tasks** | Includes activated procedures from `sys.dm_broker_activated_tasks` |
| **Ready-to-run plan eviction** | The `RemovePlanHandleFromCache` column contains a ready-to-run `DBCC FREEPROCCACHE(...)` for the specific plan |
| **Blocking tree** | `Id` / `ParentId` columns for building a hierarchical blocking tree on the client side |
| **Scheduler load** | `runnable_tasks_count` — number of tasks queued on the scheduler, useful for diagnosing CPU pressure |

### Present in sp_WhoIsActive, absent here

| Feature | Description |
|---------|-------------|
| **Delta mode** | Shows the delta of CPU/reads/writes between two calls |
| **Flexible filtering** | 40+ parameters: filter by database, login, host, wait type, etc. |
| **Output control** | Column selection, sort order |
| **Block leader detection** | `@find_block_leaders` |
| **Output to table** | Built-in `@destination_table` with auto schema creation |

## Usage

```sql
EXEC [dbo].[sp_processes]
EXEC [dbo].[sp_processes] @showplan = 1
```

## Parameters

| Parameter | Type | Default | Description |
|-----------|------|---------|-------------|
| `@showplan` | bit | 0 | Retrieve the estimated and actual execution plan for each query |

## Output

Returns a result set sorted by `ElapsedTime_sec` DESC.

| Column | Description |
|--------|-------------|
| `spid` | Session ID |
| `status` | Request status |
| `TotalTime` | Total elapsed time (dd HH:mm:ss) |
| `Login` | User login |
| `HostName` | Host name |
| `ProgramName` | Application name or SQL Agent Job name |
| `DBName` | Database name |
| `BlkBy` | Blocking session and wait resource |
| `OpenTran` | Number of open transactions |
| `Threads` | Degree of parallelism (DOP) |
| `Object` | Executing object (procedure, function) |
| `Params` | Percent complete for long-running operations |
| `Cmd` | Command type |
| `SQLText` | Text of the currently executing statement |
| `InputBuffers` | Last query sent by the session |
| `ElapsedTime_sec` | Elapsed time, seconds |
| `CPUTime_sec` | CPU time consumed, seconds |
| `Mem_pages` / `Mem_kb` | Granted query memory |
| `Reads_oper` / `Writes_oper` | Logical reads/writes |
| `blocking_session_id` | Blocking session ID |
| `wait_resource` | Wait type and resource |
| `tempdb_allocations_mb` | Total tempdb allocations, MB |
| `tempdb_current_mb` | Current tempdb usage, MB |
| `requested_memory_kb` | Requested query memory, KB |
| `QueryPlanText` | Estimated execution plan (when `@showplan = 1`) |
| `ActualQueryPlanText` | Actual execution plan (when `@showplan = 1`) |
| `RemovePlanHandleFromCache` | Ready-to-run `DBCC FREEPROCCACHE` command for the specific plan |

### Summary

`sp_processes` is a simpler, more focused tool: single parameter, minimal noise in output, optimized for quick diagnostics. Its key unique advantage is the **actual execution plan** retrieved while the query is still running.

## Project structure

```
src/
  sql_processes.sql   -- stored procedure source
```

## Requirements

- MS SQL Server 2012+
- Permission to read system DMVs (`VIEW SERVER STATE`)
- Access to `msdb.dbo.sysjobs` to resolve SQL Agent Job names
