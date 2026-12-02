<#
.SYNOPSIS
    Azure Automation runbook: sync Freshservice tickets, conversations, time
    entries and reference data into SQL Server tables (dbo.Ticket,
    dbo.Conversation, dbo.TimeEntry, dbo.Agent, dbo.Requester, dbo.[Group],
    dbo.Department, dbo.SyncRun).

.DESCRIPTION
      - Tickets modified in the last $LookbackHours hours are upserted (MERGE).
        Every run re-pulls that whole window, so a failed or skipped run is
        covered by the next one as long as the gap stays under $LookbackHours.
      - Each of those tickets has its conversations and time entries upserted.
      - Agents, requesters, groups and departments are upserted, and the
        load is refused if Freshservice returns zero rows.
      - Nothing is ever deleted from SQL. Rows removed in Freshservice stay;
        agents/requesters no longer returned are marked Active = 0, and
        deleted or spam tickets are marked IsDeleted = 1.
      - One dbo.SyncRun row per run, for the audit trail.

    Must run on a Hybrid Runbook Worker that can reach the SQL Server and has
    the SqlServer module (v22+) installed. Azure's cloud sandbox cannot reach
    an on-prem server.

    Requires SQL Server 2016+ with database compatibility level 130+ (OPENJSON).
    The target tables must already exist with the column names used below.

.PARAMETER TestMode
    $true (default): pulls only $TestTicketCount tickets, writes them for
    real, and records the run as Status 'test'. Set $false for real runs.

.PARAMETER Since
    Optional ISO timestamp (e.g. 2026-01-01T00:00:00Z) to re-pull a longer
    window by hand, e.g. the initial backfill. Replaces the lookback window.
#>
param(
    [bool]$TestMode = $true,
    [string]$Since = ''
)

$ErrorActionPreference = 'Stop'
Import-Module SqlServer
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

#region Settings
$SqlInstance       = '<SQL-SERVER>\<INSTANCE>'
$Database          = '<DATABASE>'
$FreshserviceHost  = '<yourcompany>.freshservice.com'
$LookbackHours     = 48                         # pull tickets modified in this many hours before the run
$PerPage           = 100                        # API max
$RequestsPerMinute = 100                        # Freshservice limit is 120 (/tickets) and 140 (sub-resources)
$TestTicketCount   = 5

# JSON paths for the ticket classification fields, relative to each ticket.
# Built-in fields are top-level ($.category); custom fields live under $.custom_fields.<name>.
# A field may hold a single value or a list; lists are stored as "a, b".
$FieldPaths = @{
    CATEGORY    = '$.category'
    SUBCATEGORY = '$.sub_category'
    ITEM        = '$.item_category'
    EXTRA       = '$.custom_fields.<your_custom_field>'   # stored in dbo.Ticket.ExtraField
}

$fsCred  = Get-AutomationPSCredential -Name '<FRESHSERVICE-CREDENTIAL>'
$sqlCred = Get-AutomationPSCredential -Name '<SQL-CREDENTIAL>'
$auth = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("$($fsCred.GetNetworkCredential().Password):X"))
$FsHeaders = @{ Authorization = "Basic $auth" }
$script:LastCall = [datetime]::MinValue
#endregion

#region Helpers
function Invoke-Db {
    param([string]$Query)
    # -DisableVariables: ticket text containing "$(something)" would otherwise be treated as a sqlcmd variable
    Invoke-Sqlcmd -ServerInstance $SqlInstance -Database $Database -Query $Query `
        -Credential $sqlCred -QueryTimeout 600 -TrustServerCertificate -DisableVariables -ErrorAction Stop
}

function ConvertTo-SqlLiteral([string]$s) {
    if ($null -eq $s) { return 'NULL' }
    "N'" + $s.Replace("'", "''") + "'"
}

function Format-SqlDate([datetime]$d) { "'" + $d.ToString('yyyy-MM-ddTHH:mm:ss') + "'" }

function Invoke-Fs {
    param([string]$Uri)
    for ($try = 1; $try -le 6; $try++) {
        $minGap  = 60000 / $RequestsPerMinute
        $elapsed = ([datetime]::UtcNow - $script:LastCall).TotalMilliseconds
        if ($elapsed -lt $minGap) { Start-Sleep -Milliseconds ([int]($minGap - $elapsed)) }
        $script:LastCall = [datetime]::UtcNow

        try {
            return Invoke-WebRequest -Uri $Uri -Headers $FsHeaders -Method Get -UseBasicParsing
        }
        catch {
            $resp = $_.Exception.Response
            $code = if ($resp) { [int]$resp.StatusCode } else { 0 }
            if ($code -eq 404) { return $null }              # e.g. deleted ticket
            if ($code -eq 429) {
                $wait = 60
                try {
                    $v = $resp.Headers.GetValues('Retry-After') | Select-Object -First 1
                    if ($v) { $wait = [int]$v + 1 }
                } catch {}
                Write-Warning "429 rate limited - sleeping $wait s"
                Start-Sleep -Seconds $wait
                continue
            }
            if ($code -ge 500 -or $code -eq 0) { Start-Sleep -Seconds (5 * $try); continue }
            throw
        }
    }
    throw "Gave up after retries: $Uri"
}

# Fetches every page of $Path. Returns the record count and the raw page
# bodies joined into one JSON array ("[page1,page2,...]"), which the SQL
# below unpacks with OPENJSON(@j) -> OPENJSON(page, '$.<key>').
# Several paths can be passed (e.g. active and deactivated agents); their pages
# are combined, so the SQL must tolerate the same id appearing twice.
function Get-AllPages {
    param([string[]]$Path, [string]$Key)
    $pages = New-Object System.Collections.Generic.List[string]
    $count = 0
    foreach ($p in $Path) {
        $sep = if ($p.Contains('?')) { '&' } else { '?' }
        $page = 1
        while ($true) {
            $r = Invoke-Fs "https://$FreshserviceHost$p${sep}per_page=$PerPage&page=$page"
            if (-not $r) { break }
            $n = @(($r.Content | ConvertFrom-Json).$Key | Where-Object { $_ }).Count
            $pages.Add($r.Content); $count += $n
            if ($n -lt $PerPage) { break }
            $page++
        }
    }
    [pscustomobject]@{ Count = $count; Json = '[' + ($pages -join ',') + ']' }
}

# T-SQL expression for a JSON value that may be a scalar or a list: scalars
# pass through, lists become "a, b".
function Join-JsonList([string]$Scalar, [string]$Json) {
    "COALESCE($Scalar, STUFF((SELECT N', ' + value FROM OPENJSON($Json) FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), 1, 2, N''))"
}

# Freshservice timestamps are ISO 8601 UTC; store as naive UTC datetime2(0).
function Utc([string]$col) { "CAST(SWITCHOFFSET($col, 0) AS datetime2(0))" }
#endregion

#region SQL
# Expects @j (one /tickets page body) declared in front of it.
$TicketMergeSql = @'
WITH src AS (
    SELECT t.id AS TicketId, LEFT(t.subject, 1000) AS Subject, t.description_text AS DescriptionText,
           LEFT(t.[type], 50) AS TicketType, t.[status] AS StatusCode, t.[source] AS SourceCode,
           t.requester_id AS RequesterId, t.requested_for_id AS RequestedForId, t.responder_id AS ResponderId,
           t.group_id AS GroupId, t.department_id AS DepartmentId, t.workspace_id AS WorkspaceId,
           LEFT({CATEGORY}, 1000) AS Category, LEFT({SUBCATEGORY}, 1000) AS SubCategory,
           LEFT({ITEM}, 1000) AS Item, LEFT({EXTRA}, 1000) AS ExtraField,
           -- spam counts as deleted so it drops out of reports like trashed tickets
           CAST(CASE WHEN t.deleted = 1 OR t.spam = 1 THEN 1 ELSE 0 END AS bit) AS IsDeleted,
           {created_at} AS CreatedAt, {updated_at} AS UpdatedAt,
           {first_responded_at} AS FirstRespondedAt, {agent_responded_at} AS AgentRespondedAt,
           {requester_responded_at} AS RequesterRespondedAt, {resolved_at} AS ResolvedAt,
           {closed_at} AS ClosedAt, {first_assigned_at} AS FirstAssignedAt, {assigned_at} AS AssignedAt,
           {status_updated_at} AS StatusUpdatedAt, {pending_since} AS PendingSince, {reopened_at} AS ReopenedAt,
           t.inbound_count AS InboundCount, t.outbound_count AS OutboundCount,
           t.first_resp_time_in_secs AS FirstRespTimeSecs, t.resolution_time_in_secs AS ResolutionTimeSecs,
           t.group_escalated AS GroupEscalated, a.value AS RawJson
    FROM OPENJSON(@j, '$.tickets') a
    CROSS APPLY OPENJSON(a.value) WITH (
        id bigint, subject nvarchar(max), description_text nvarchar(max), [type] nvarchar(max),
        [status] int, [source] int,
        requester_id bigint, requested_for_id bigint, responder_id bigint,
        group_id bigint, department_id bigint, workspace_id bigint,
        cat nvarchar(max) '{PATH_CATEGORY}',     cat_j nvarchar(max) '{PATH_CATEGORY}' AS JSON,
        sub nvarchar(max) '{PATH_SUBCATEGORY}',  sub_j nvarchar(max) '{PATH_SUBCATEGORY}' AS JSON,
        itm nvarchar(max) '{PATH_ITEM}',         itm_j nvarchar(max) '{PATH_ITEM}' AS JSON,
        ext nvarchar(max) '{PATH_EXTRA}',        ext_j nvarchar(max) '{PATH_EXTRA}' AS JSON,
        deleted bit, spam bit,
        created_at datetimeoffset, updated_at datetimeoffset,
        first_responded_at datetimeoffset '$.stats.first_responded_at',
        agent_responded_at datetimeoffset '$.stats.agent_responded_at',
        requester_responded_at datetimeoffset '$.stats.requester_responded_at',
        resolved_at datetimeoffset '$.stats.resolved_at',
        closed_at datetimeoffset '$.stats.closed_at',
        first_assigned_at datetimeoffset '$.stats.first_assigned_at',
        assigned_at datetimeoffset '$.stats.assigned_at',
        status_updated_at datetimeoffset '$.stats.status_updated_at',
        pending_since datetimeoffset '$.stats.pending_since',
        reopened_at datetimeoffset '$.stats.reopened_at',
        inbound_count int '$.stats.inbound_count', outbound_count int '$.stats.outbound_count',
        first_resp_time_in_secs int '$.stats.first_resp_time_in_secs',
        resolution_time_in_secs int '$.stats.resolution_time_in_secs',
        group_escalated bit '$.stats.group_escalated'
    ) t
)
MERGE dbo.Ticket AS d USING src AS s ON d.TicketId = s.TicketId
WHEN MATCHED THEN UPDATE SET
    Subject = s.Subject, DescriptionText = s.DescriptionText, TicketType = s.TicketType,
    StatusCode = s.StatusCode, SourceCode = s.SourceCode, RequesterId = s.RequesterId,
    RequestedForId = s.RequestedForId, ResponderId = s.ResponderId, GroupId = s.GroupId,
    DepartmentId = s.DepartmentId, WorkspaceId = s.WorkspaceId, Category = s.Category,
    SubCategory = s.SubCategory, Item = s.Item, ExtraField = s.ExtraField, IsDeleted = s.IsDeleted,
    CreatedAt = s.CreatedAt, UpdatedAt = s.UpdatedAt, FirstRespondedAt = s.FirstRespondedAt,
    AgentRespondedAt = s.AgentRespondedAt, RequesterRespondedAt = s.RequesterRespondedAt,
    ResolvedAt = s.ResolvedAt, ClosedAt = s.ClosedAt, FirstAssignedAt = s.FirstAssignedAt,
    AssignedAt = s.AssignedAt, StatusUpdatedAt = s.StatusUpdatedAt, PendingSince = s.PendingSince,
    ReopenedAt = s.ReopenedAt, InboundCount = s.InboundCount, OutboundCount = s.OutboundCount,
    FirstRespTimeSecs = s.FirstRespTimeSecs, ResolutionTimeSecs = s.ResolutionTimeSecs,
    GroupEscalated = s.GroupEscalated, RawJson = s.RawJson, SyncedAt = SYSUTCDATETIME()
WHEN NOT MATCHED THEN INSERT (
    TicketId, Subject, DescriptionText, TicketType, StatusCode, SourceCode, RequesterId,
    RequestedForId, ResponderId, GroupId, DepartmentId, WorkspaceId, Category, SubCategory, Item,
    ExtraField, IsDeleted, CreatedAt, UpdatedAt, FirstRespondedAt, AgentRespondedAt,
    RequesterRespondedAt, ResolvedAt, ClosedAt, FirstAssignedAt, AssignedAt, StatusUpdatedAt,
    PendingSince, ReopenedAt, InboundCount, OutboundCount, FirstRespTimeSecs, ResolutionTimeSecs,
    GroupEscalated, RawJson, SyncedAt)
VALUES (
    s.TicketId, s.Subject, s.DescriptionText, s.TicketType, s.StatusCode, s.SourceCode, s.RequesterId,
    s.RequestedForId, s.ResponderId, s.GroupId, s.DepartmentId, s.WorkspaceId, s.Category, s.SubCategory, s.Item,
    s.ExtraField, s.IsDeleted, s.CreatedAt, s.UpdatedAt, s.FirstRespondedAt, s.AgentRespondedAt,
    s.RequesterRespondedAt, s.ResolvedAt, s.ClosedAt, s.FirstAssignedAt, s.AssignedAt, s.StatusUpdatedAt,
    s.PendingSince, s.ReopenedAt, s.InboundCount, s.OutboundCount, s.FirstRespTimeSecs, s.ResolutionTimeSecs,
    s.GroupEscalated, s.RawJson, SYSUTCDATETIME());
'@.Replace('{CATEGORY}', (Join-JsonList 't.cat' 't.cat_j')).
   Replace('{SUBCATEGORY}', (Join-JsonList 't.sub' 't.sub_j')).
   Replace('{ITEM}', (Join-JsonList 't.itm' 't.itm_j')).
   Replace('{EXTRA}', (Join-JsonList 't.ext' 't.ext_j'))
foreach ($k in $FieldPaths.Keys) {
    if ($FieldPaths[$k] -match "'") { throw "Field path for $k must not contain a single quote" }
    $TicketMergeSql = $TicketMergeSql.Replace("{PATH_$k}", $FieldPaths[$k])
}
foreach ($c in 'created_at','updated_at','first_responded_at','agent_responded_at','requester_responded_at',
               'resolved_at','closed_at','first_assigned_at','assigned_at','status_updated_at',
               'pending_since','reopened_at') {
    $TicketMergeSql = $TicketMergeSql.Replace("{$c}", (Utc "t.$c"))
}

# Upsert one ticket's children. Nothing is deleted: a conversation/time entry
# removed in Freshservice stays in SQL. Matching on the child id also moves a
# row Freshservice moved here from another ticket (ticket merge).
# Expects @tid, @c (conversation pages) and @e (time entry pages) declared in front of it.
$ChildrenSql = @'
BEGIN TRAN;

MERGE dbo.Conversation AS d
USING (
    SELECT c.id AS ConversationId, c.user_id AS UserId, ISNULL(c.incoming, 0) AS Incoming,
           ISNULL(c.[private], 0) AS IsPrivate, c.[source] AS SourceCode, LEFT(c.category, 200) AS Category,
           LEFT(c.from_email, 1000) AS FromEmail, c.body_text AS BodyText,
           {c.created_at} AS CreatedAt, {c.updated_at} AS UpdatedAt
    FROM OPENJSON(@c) p
    CROSS APPLY OPENJSON(p.value, '$.conversations') WITH (
        id bigint, user_id bigint, incoming bit, [private] bit, [source] int, category nvarchar(max),
        from_email nvarchar(max), body_text nvarchar(max), created_at datetimeoffset, updated_at datetimeoffset
    ) c
) AS s ON d.ConversationId = s.ConversationId
WHEN MATCHED THEN UPDATE SET
    TicketId = @tid, UserId = s.UserId, Incoming = s.Incoming, IsPrivate = s.IsPrivate,
    SourceCode = s.SourceCode, Category = s.Category, FromEmail = s.FromEmail, BodyText = s.BodyText,
    CreatedAt = s.CreatedAt, UpdatedAt = s.UpdatedAt, SyncedAt = SYSUTCDATETIME()
WHEN NOT MATCHED THEN INSERT (ConversationId, TicketId, UserId, Incoming, IsPrivate, SourceCode, Category,
                              FromEmail, BodyText, CreatedAt, UpdatedAt, SyncedAt)
VALUES (s.ConversationId, @tid, s.UserId, s.Incoming, s.IsPrivate, s.SourceCode, s.Category,
        s.FromEmail, s.BodyText, s.CreatedAt, s.UpdatedAt, SYSUTCDATETIME());

MERGE dbo.TimeEntry AS d
USING (
    SELECT e.id AS TimeEntryId, e.agent_id AS AgentId,
           -- time_spent is "hh:mm"; hours can exceed 24
           CASE WHEN CHARINDEX(':', e.time_spent) > 0
                THEN ISNULL(TRY_CAST(LEFT(e.time_spent, CHARINDEX(':', e.time_spent) - 1) AS int) * 60
                          + TRY_CAST(SUBSTRING(e.time_spent, CHARINDEX(':', e.time_spent) + 1, 10) AS int), 0)
                ELSE 0 END AS TimeSpentMinutes,
           ISNULL(e.billable, 0) AS Billable, e.note AS Note, e.task_id AS TaskId,
           {e.start_time} AS StartTime, {e.executed_at} AS ExecutedAt, ISNULL(e.timer_running, 0) AS TimerRunning,
           {e.created_at} AS CreatedAt, {e.updated_at} AS UpdatedAt
    FROM OPENJSON(@e) p
    CROSS APPLY OPENJSON(p.value, '$.time_entries') WITH (
        id bigint, agent_id bigint, time_spent nvarchar(20), billable bit, note nvarchar(max), task_id bigint,
        start_time datetimeoffset, executed_at datetimeoffset, timer_running bit,
        created_at datetimeoffset, updated_at datetimeoffset
    ) e
) AS s ON d.TimeEntryId = s.TimeEntryId
WHEN MATCHED THEN UPDATE SET
    TicketId = @tid, AgentId = s.AgentId, TimeSpentMinutes = s.TimeSpentMinutes, Billable = s.Billable,
    Note = s.Note, TaskId = s.TaskId, StartTime = s.StartTime, ExecutedAt = s.ExecutedAt,
    TimerRunning = s.TimerRunning, CreatedAt = s.CreatedAt, UpdatedAt = s.UpdatedAt, SyncedAt = SYSUTCDATETIME()
WHEN NOT MATCHED THEN INSERT (TimeEntryId, TicketId, AgentId, TimeSpentMinutes, Billable, Note, TaskId,
                              StartTime, ExecutedAt, TimerRunning, CreatedAt, UpdatedAt, SyncedAt)
VALUES (s.TimeEntryId, @tid, s.AgentId, s.TimeSpentMinutes, s.Billable, s.Note, s.TaskId,
        s.StartTime, s.ExecutedAt, s.TimerRunning, s.CreatedAt, s.UpdatedAt, SYSUTCDATETIME());

COMMIT;
'@
foreach ($c in 'c.created_at','c.updated_at','e.start_time','e.executed_at','e.created_at','e.updated_at') {
    $ChildrenSql = $ChildrenSql.Replace("{$c}", (Utc $c))
}

# Upsert each reference table, one transaction each. Rows are never deleted,
# so old tickets keep their agent/requester/group/department names in views.
# An agent or requester Freshservice no longer returns (deleted, or filtered
# out after deactivation) is kept and marked Active = 0; SyncedAt then shows
# when it was last seen.
$ReferenceSql = @{
    Agent = @'
MERGE dbo.Agent AS d
USING (
    SELECT * FROM (
    SELECT a.id AS AgentId, LEFT(a.first_name, 500) AS FirstName, LEFT(a.last_name, 500) AS LastName,
           LEFT(a.email, 1000) AS Email, ISNULL(a.active, 0) AS Active, LEFT(a.job_title, 1000) AS JobTitle,
           LEFT({DEPTIDS}, 1000) AS DepartmentIds,
           ROW_NUMBER() OVER (PARTITION BY a.id ORDER BY a.active DESC) AS rn
    FROM OPENJSON(@j) p CROSS APPLY OPENJSON(p.value, '$.agents') WITH (
        id bigint, first_name nvarchar(max), last_name nvarchar(max), email nvarchar(max), active bit,
        job_title nvarchar(max), department_ids nvarchar(max) AS JSON) a
    ) x WHERE rn = 1
) AS s ON d.AgentId = s.AgentId
WHEN MATCHED THEN UPDATE SET
    FirstName = s.FirstName, LastName = s.LastName, Email = s.Email, Active = s.Active,
    JobTitle = s.JobTitle, DepartmentIds = s.DepartmentIds, SyncedAt = SYSUTCDATETIME()
WHEN NOT MATCHED BY TARGET THEN INSERT (AgentId, FirstName, LastName, Email, Active, JobTitle, DepartmentIds, SyncedAt)
VALUES (s.AgentId, s.FirstName, s.LastName, s.Email, s.Active, s.JobTitle, s.DepartmentIds, SYSUTCDATETIME())
WHEN NOT MATCHED BY SOURCE AND d.Active = 1 THEN UPDATE SET Active = 0;
'@.Replace('{DEPTIDS}', (Join-JsonList 'NULL' 'a.department_ids'))
    Requester = @'
MERGE dbo.Requester AS d
USING (
    SELECT * FROM (
    SELECT r.id AS RequesterId, LEFT(r.first_name, 500) AS FirstName, LEFT(r.last_name, 500) AS LastName,
           LEFT(r.primary_email, 1000) AS PrimaryEmail, LEFT(r.job_title, 1000) AS JobTitle,
           LEFT({DEPTNAMES}, 2000) AS DepartmentNames, LEFT(r.location_name, 500) AS LocationName,
           ISNULL(r.vip_user, 0) AS VipUser, ISNULL(r.active, 0) AS Active,
           ROW_NUMBER() OVER (PARTITION BY r.id ORDER BY r.active DESC) AS rn
    FROM OPENJSON(@j) p CROSS APPLY OPENJSON(p.value, '$.requesters') WITH (
        id bigint, first_name nvarchar(max), last_name nvarchar(max), primary_email nvarchar(max),
        job_title nvarchar(max), department_names nvarchar(max) AS JSON, location_name nvarchar(max),
        vip_user bit, active bit) r
    ) x WHERE rn = 1
) AS s ON d.RequesterId = s.RequesterId
WHEN MATCHED THEN UPDATE SET
    FirstName = s.FirstName, LastName = s.LastName, PrimaryEmail = s.PrimaryEmail, JobTitle = s.JobTitle,
    DepartmentNames = s.DepartmentNames, LocationName = s.LocationName, VipUser = s.VipUser,
    Active = s.Active, SyncedAt = SYSUTCDATETIME()
WHEN NOT MATCHED BY TARGET THEN INSERT (RequesterId, FirstName, LastName, PrimaryEmail, JobTitle, DepartmentNames,
                                        LocationName, VipUser, Active, SyncedAt)
VALUES (s.RequesterId, s.FirstName, s.LastName, s.PrimaryEmail, s.JobTitle, s.DepartmentNames,
        s.LocationName, s.VipUser, s.Active, SYSUTCDATETIME())
WHEN NOT MATCHED BY SOURCE AND d.Active = 1 THEN UPDATE SET Active = 0;
'@.Replace('{DEPTNAMES}', (Join-JsonList 'NULL' 'r.department_names'))
    Group = @'
MERGE dbo.[Group] AS d
USING (
    SELECT g.id AS GroupId, LEFT(g.name, 500) AS Name, g.description AS Description
    FROM OPENJSON(@j) p CROSS APPLY OPENJSON(p.value, '$.groups') WITH (
        id bigint, name nvarchar(max), description nvarchar(max)) g
) AS s ON d.GroupId = s.GroupId
WHEN MATCHED THEN UPDATE SET Name = s.Name, Description = s.Description, SyncedAt = SYSUTCDATETIME()
WHEN NOT MATCHED THEN INSERT (GroupId, Name, Description, SyncedAt)
VALUES (s.GroupId, s.Name, s.Description, SYSUTCDATETIME());
'@
    Department = @'
MERGE dbo.Department AS d
USING (
    SELECT dp.id AS DepartmentId, LEFT(dp.name, 500) AS Name
    FROM OPENJSON(@j) p CROSS APPLY OPENJSON(p.value, '$.departments') WITH (
        id bigint, name nvarchar(max)) dp
) AS s ON d.DepartmentId = s.DepartmentId
WHEN MATCHED THEN UPDATE SET Name = s.Name, SyncedAt = SYSUTCDATETIME()
WHEN NOT MATCHED THEN INSERT (DepartmentId, Name, SyncedAt)
VALUES (s.DepartmentId, s.Name, SYSUTCDATETIME());
'@
}
#endregion

#region Main
Invoke-Db "SELECT SUSER_SNAME() AS LoginName, DB_NAME() AS DbName;" | Out-String | Write-Output

$startedAt = [datetime]::UtcNow
$startedAt = $startedAt.AddTicks(-($startedAt.Ticks % [TimeSpan]::TicksPerSecond))

if ($Since) {
    $sinceDt = [datetime]::Parse($Since, [Globalization.CultureInfo]::InvariantCulture,
                                 [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal)
} else {
    $sinceDt = $startedAt.AddHours(-$LookbackHours)
}
$sinceApi = $sinceDt.ToString('yyyy-MM-ddTHH:mm:ssZ')
Write-Output "Tickets updated since $sinceApi (TestMode=$TestMode)"

$RunId = (Invoke-Db "INSERT dbo.SyncRun (StartedAt, Status, WatermarkFrom) OUTPUT INSERTED.RunId VALUES ($(Format-SqlDate $startedAt), 'running', $(Format-SqlDate $sinceDt));").RunId
$nTickets = 0; $nEntries = 0; $nConvs = 0
$failed = New-Object System.Collections.Generic.List[string]

try {
    # 1. Reference data (all-or-nothing per table; an empty response would mark every agent/requester inactive)
    foreach ($e in @(
        # Deactivated lists too, so leavers keep up-to-date rows instead of only being marked Active = 0
        @{ Entity = 'Agent';      Path = '/api/v2/agents', '/api/v2/agents?active=false';         Key = 'agents' },
        # include_agents: agents who raise tickets are the ticket's requester
        @{ Entity = 'Requester';  Path = '/api/v2/requesters?include_agents=true', '/api/v2/requesters?active=false&include_agents=true'; Key = 'requesters' },
        @{ Entity = 'Group';      Path = '/api/v2/groups';      Key = 'groups' },
        @{ Entity = 'Department'; Path = '/api/v2/departments'; Key = 'departments' })) {
        $res = Get-AllPages $e.Path $e.Key
        if ($res.Count -eq 0) { throw "$($e.Entity): refusing to reload with zero rows" }
        Invoke-Db ("SET XACT_ABORT ON;`nDECLARE @j nvarchar(max) = $(ConvertTo-SqlLiteral $res.Json);`nBEGIN TRAN;`n" +
                   $ReferenceSql[$e.Entity] + "`nCOMMIT;") | Out-Null
        Write-Output "$($e.Entity): $($res.Count)"
    }

    # 2. Tickets, oldest change first, one MERGE per page; then each live ticket's children.
    #    The default list hides deleted and spam tickets, so they are pulled separately
    #    to set IsDeleted = 1 (a restored ticket comes back in the default list as IsDeleted = 0).
    $ticketPerPage = if ($TestMode) { $TestTicketCount } else { $PerPage }
    foreach ($filter in '', 'deleted', 'spam') {
        $page = 1
        while ($true) {
            $f = if ($filter) { "&filter=$filter" } else { '' }
            $r = Invoke-Fs ("https://$FreshserviceHost/api/v2/tickets?per_page=$ticketPerPage&page=$page" +
                            "&updated_since=$sinceApi&order_by=updated_at&order_type=asc&include=stats$f")
            if (-not $r) { break }
            $ids = @(($r.Content | ConvertFrom-Json).tickets | ForEach-Object { $_.id })
            if ($ids.Count -eq 0) { break }

            Invoke-Db ("SET XACT_ABORT ON;`nDECLARE @j nvarchar(max) = $(ConvertTo-SqlLiteral $r.Content);`n" + $TicketMergeSql) | Out-Null
            $nTickets += $ids.Count

            # Children of deleted/spam tickets are kept as last synced
            foreach ($id in $(if ($filter) { @() } else { $ids })) {
                try {
                    $convs = Get-AllPages "/api/v2/tickets/$id/conversations" 'conversations'
                    $times = Get-AllPages "/api/v2/tickets/$id/time_entries"  'time_entries'
                    Invoke-Db ("SET XACT_ABORT ON;`nDECLARE @tid bigint = $([int64]$id);`n" +
                               "DECLARE @c nvarchar(max) = $(ConvertTo-SqlLiteral $convs.Json);`n" +
                               "DECLARE @e nvarchar(max) = $(ConvertTo-SqlLiteral $times.Json);`n" + $ChildrenSql) | Out-Null
                    $nConvs += $convs.Count; $nEntries += $times.Count
                }
                catch {
                    Write-Warning "Ticket $id failed and will be retried on the next run: $($_.Exception.Message)"
                    $failed.Add([string]$id)
                }
            }
            Write-Output "... $nTickets tickets processed $(if ($filter) { "($filter)" })"

            if ($TestMode -or $ids.Count -lt $ticketPerPage) { break }
            $page++
        }
    }

    if ($failed.Count -gt 0) {
        $shown = ($failed | Select-Object -First 20) -join ', '
        throw "$($failed.Count) ticket(s) failed to write: $shown"
    }

    $status = if ($TestMode) { 'test' } else { 'success' }
    $wm     = if ($TestMode) { 'NULL' } else { Format-SqlDate $startedAt }
    Invoke-Db "UPDATE dbo.SyncRun SET FinishedAt = SYSUTCDATETIME(), Status = '$status', WatermarkTo = $wm, TicketsFetched = $nTickets, TimeEntriesWritten = $nEntries, ConversationsWritten = $nConvs WHERE RunId = $RunId;" | Out-Null
    Write-Output "Sync finished ($status): $nTickets tickets, $nEntries time entries, $nConvs conversations"
}
catch {
    $msg = $_.Exception.Message
    try {
        Invoke-Db "UPDATE dbo.SyncRun SET FinishedAt = SYSUTCDATETIME(), Status = 'failed', TicketsFetched = $nTickets, TimeEntriesWritten = $nEntries, ConversationsWritten = $nConvs, ErrorMessage = $(ConvertTo-SqlLiteral $msg) WHERE RunId = $RunId;" | Out-Null
    } catch {
        Write-Warning "Could not record the failure on SyncRun $RunId; it will be left 'running': $($_.Exception.Message)"
    }
    throw
}
#endregion
