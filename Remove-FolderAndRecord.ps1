param([object]$WebhookData)

<#
.SYNOPSIS
    Azure Automation runbook (Hybrid Worker) triggered by a Freshservice webhook.
    For each folder name in the webhook body it:
      1. Finds the folder exactly two levels below a root share (Root\<area>\<name>) and deletes it.
      2. Finds the matching Freshservice custom object record and deletes it.

.NOTES
    - Run on a Hybrid Runbook Worker that can reach the file share.
    - Store the Freshservice API key in an Automation credential (password field).
    - Start with $ReallyDelete = $false to run in report-only mode and check the output first.
    - Replace every <PLACEHOLDER> value in the CONFIGURATION section.
#>

#==============================================================
# CONFIGURATION
#==============================================================
$RootFolder   = "\\<FILE-SERVER>\<SHARE>"
$MaxFolders   = 5
$ReallyDelete = $false    # $false = report only (read-only lookups still run); $true = delete folder AND record

$cred = Get-AutomationPSCredential -Name '<AUTOMATION-CREDENTIAL-NAME>'
$FreshserviceAPIKey = $cred.GetNetworkCredential().Password
$FreshserviceHost   = "<yourcompany>.freshservice.com"
$CustomObjectID     = "<CUSTOM-OBJECT-ID>"

# Custom object field names (use the field names from your own custom object)
$NameField = "folder_name"    # field holding the folder name
$PathField = "folder_path"    # optional field holding the full UNC path

$BaseURI    = "https://$FreshserviceHost/api/v2/objects/$CustomObjectID/records"
$base64Auth = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("$($FreshserviceAPIKey):X"))
$Headers    = @{ Authorization = "Basic $base64Auth" }

#==============================================================
# HELPERS
#==============================================================
function Invoke-FS {
    param($Uri, $Method)
    for ($try = 1; $try -le 4; $try++) {
        try { return Invoke-RestMethod -Uri $Uri -Method $Method -Headers $Headers }
        catch {
            $code = 0
            if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode }
            if ($code -eq 429 -and $try -lt 4) { Start-Sleep -Seconds (30 * $try); continue }
            throw
        }
    }
}
function Get-ErrorBody($err) {
    try { $sr = New-Object System.IO.StreamReader($err.Exception.Response.GetResponseStream()); return $sr.ReadToEnd() }
    catch { return '' }
}

# Pull folder names out of ANY json shape: string, array, nested arrays, or an object
# with one of the keys below. Full UNC paths are reduced to the folder name.
function Get-FolderNames($node) {
    if ($null -eq $node) { return }
    if ($node -is [string]) {
        $s = $node.Trim()
        if ($s.StartsWith('\\')) { $s = ($s.TrimEnd('\') -split '\\')[-1] }
        if ($s) { $s }
        return
    }
    if ($node -is [System.Collections.IEnumerable]) { foreach ($n in $node) { Get-FolderNames $n }; return }
    foreach ($key in 'items', 'folders', $NameField, "$($NameField)s", $PathField) {
        $p = $node.PSObject.Properties[$key]
        if ($p) { Get-FolderNames $p.Value }
    }
}

# Exactly-two-levels lookup: Root\<area>\<name>. No wildcards.
function Find-TargetFolder($name) {
    foreach ($area in Get-ChildItem -LiteralPath $RootFolder -Directory -ErrorAction Stop) {
        $p = Join-Path $area.FullName $name
        if (Test-Path -LiteralPath $p -PathType Container) { $p }
    }
}

# Find the Freshservice record ID by name. Requires exactly ONE exact match.
function Find-RecordId($name, $path) {
    if ($name -match "'") { Write-Warning "Name contains an apostrophe - skipping lookup: $name"; return $null }
    $q = [uri]::EscapeDataString("$NameField : '$name'")   # spaces around the colon are required
    $r = Invoke-FS -Uri "$BaseURI`?query=$q" -Method GET
    $hits = @()
    foreach ($p in $r.PSObject.Properties) {
        foreach ($rec in @($p.Value)) {
            if ($rec.data -and $rec.data.$NameField -ieq $name) {
                if (-not $path -or $rec.data.$PathField -ieq $path) { $hits += $rec }
            }
        }
    }
    if ($hits.Count -eq 1) { return [string]$hits[0].data.bo_display_id }
    $json = $r | ConvertTo-Json -Depth 6 -Compress
    Write-Warning "Lookup found $($hits.Count) exact matches for '$name'. Raw: $($json.Substring(0, [Math]::Min(500, $json.Length)))"
    return $null
}

Write-Output "RUNNING ON: $env:COMPUTERNAME as $env:USERNAME   ReallyDelete=$ReallyDelete"

#==============================================================
# PART 1: READ THE WEBHOOK
#==============================================================
if (-not $WebhookData) { throw "No WebhookData - this runbook must be started by webhook." }

$wd = $WebhookData
if ($wd -is [string]) { try { $wd = ConvertFrom-Json -InputObject $wd -ErrorAction Stop } catch { } }

if     ($wd -is [string])             { $rawBody = $wd }
elseif ($wd.RequestBody -is [string]) { $rawBody = $wd.RequestBody }
else                                  { $rawBody = ConvertTo-Json -InputObject $wd.RequestBody -Depth 10 -Compress }

Write-Output "RAW BODY: $rawBody"

try { $payload = ConvertFrom-Json -InputObject $rawBody -ErrorAction Stop }
catch { throw "Body is not valid JSON: $($_.Exception.Message)" }

$ticketId = ''; $requester = ''
if ($payload -is [System.Management.Automation.PSCustomObject]) {
    if ($payload.PSObject.Properties['ticket_id'])  { $ticketId  = [string]$payload.ticket_id }
    if ($payload.PSObject.Properties['requester'])  { $requester = [string]$payload.requester }
}

$names = @(Get-FolderNames $payload | Sort-Object -Unique)
Write-Output "Ticket: $ticketId   Requester: $requester   Folders received: $($names.Count)"
foreach ($n in $names) { Write-Output "  folder: $n" }
if ($names.Count -eq 0)           { throw "No folder names found in webhook body." }
if ($names.Count -gt $MaxFolders) { throw "Request lists $($names.Count) folders (max $MaxFolders) - refusing." }

#==============================================================
# PART 2: DELETE EACH FOLDER, THEN ITS RECORD
#==============================================================
if (-not (Test-Path -LiteralPath $RootFolder)) { throw "Root folder not reachable: $RootFolder" }
$results = @()

foreach ($name in $names) {
    $res = [PSCustomObject]@{ Name = $name; Path = ''; FolderResult = ''; RecordResult = ''; Detail = '' }
    $folderOk = $false
    $full = $null

    # ---------- STEP 1: find + delete the folder ----------
    try {
        if ($name -match '[\\/:\*\?"<>|]' -or $name -in '.','..') { throw "Illegal characters in folder name" }

        $hits = @(Find-TargetFolder $name)
        if ($hits.Count -gt 1) { throw "Found in $($hits.Count) areas - refusing: $($hits -join ' ; ')" }

        if ($hits.Count -eq 0) {
            $res.FolderResult = 'NotFound'          # already gone; still remove the record
        }
        else {
            $full = $hits[0]
            $res.Path = $full
            $item = Get-Item -LiteralPath $full -Force
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Folder is a junction/symlink - refusing" }

            if ($ReallyDelete) {
                Remove-Item -LiteralPath $full -Recurse -Force -ErrorAction Stop
                if (Test-Path -LiteralPath $full) { throw "Folder still exists after delete (locked files?)" }
                $res.FolderResult = 'Deleted'
            }
            else { $res.FolderResult = 'WOULD-DELETE' }
        }
        $folderOk = $true
    }
    catch {
        $res.FolderResult = 'FAILED'
        $res.Detail      += " | $($_.Exception.Message)"
    }

    # ---------- STEP 2: remove the record (only if step 1 succeeded) ----------
    if ($folderOk) {
        try {
            $recId = Find-RecordId $name $full
            if ($recId -notmatch '^\d+$') {
                $res.RecordResult = 'NoRecordId'
                Write-Warning "No valid record ID for '$name' - remove its record manually."
            }
            elseif (-not $ReallyDelete) { $res.RecordResult = "WOULD-DELETE-record-$recId" }
            else {
                try {
                    Invoke-FS -Uri "$BaseURI/$recId" -Method DELETE | Out-Null
                    $res.RecordResult = "RecordDeleted-$recId"
                }
                catch {
                    $status = 0
                    if ($_.Exception.Response) { $status = [int]$_.Exception.Response.StatusCode }
                    if ($status -eq 404) {
                        $res.RecordResult = "RecordNotFound-$recId"
                        Write-Warning "Record $recId returned 404 (already deleted, or wrong ID) for '$name'"
                    }
                    else {
                        $res.RecordResult = 'RecordDeleteFAILED'
                        $res.Detail += " | $($_.Exception.Message) $(Get-ErrorBody $_)"
                    }
                }
            }
        }
        catch {
            $res.RecordResult = 'RecordDeleteFAILED'
            $res.Detail += " | $($_.Exception.Message)"
        }
    }
    $results += $res
}

#==============================================================
# PART 3: REPORT
#==============================================================
$results | Format-Table Name, Path, FolderResult, RecordResult, Detail -AutoSize -Wrap | Out-String | Write-Output

$bad = @($results | Where-Object { $_.FolderResult -eq 'FAILED' -or $_.RecordResult -in 'RecordDeleteFAILED','NoRecordId' })
if ($bad.Count -gt 0) { throw "$($bad.Count) of $($results.Count) folder(s) need attention - see output above." }
Write-Output "Done: $($results.Count) folder(s) processed."
