param (
    [Parameter(Mandatory=$false)]
    [object] $WebhookData
)

<#
.SYNOPSIS
    Azure Automation runbook (Hybrid Worker) triggered by a Freshservice webhook.
    For each matter number in the webhook body it:
      1. Looks up the matter's display name and department (practice group) in the
         Elite 3E SQL database (read-only).
      2. Creates "<number> - <name>" under that group's folder on a file share.
      3. Copies the ACL from that group's template folder onto the new folder.
      4. Creates a matching Freshservice custom object record.
    Existing folders are skipped so their permissions are never overwritten.

.NOTES
    - Requires the SqlServer module on the Hybrid Worker (Install-Module SqlServer).
    - Store the SQL read-only login and the Freshservice API key as Automation credentials.
    - Replace every <PLACEHOLDER> value and fill in $GroupMap with your own groups.
#>

Import-Module SqlServer

if ($WebhookData) {
    if (-not $WebhookData.RequestBody) {
        throw "Webhook was called with an empty body."
    }
    try {
        Write-Output "=== RAW REQUEST BODY ==="
        Write-Output $WebhookData.RequestBody

        $payload = ConvertFrom-Json -InputObject $WebhookData.RequestBody

        Write-Output "=== PAYLOAD TYPE ==="
        Write-Output $payload.GetType().Name

        Write-Output "=== PAYLOAD OUTPUT PROPERTY ==="
        Write-Output $payload.output

        Write-Output "=== PAYLOAD OUTPUT TYPE ==="
        if ($null -ne $payload.output) {
            Write-Output $payload.output.GetType().Name
        } else {
            Write-Output "output is NULL"
        }
    } catch {
        throw "Webhook body is not valid JSON: $($WebhookData.RequestBody)"
    }
    Write-Output "Started by webhook '$($WebhookData.WebhookName)'"
}

#==============================================================
# CONFIGURATION
#==============================================================
$ShareRoot    = "\\<FILE-SERVER>\<SHARE>"                          # where group folders live
$TemplateRoot = "\\<FILE-SERVER>\<SECURE-SHARE>\ACL-Templates"     # where ACL template folders live

# One entry per department/practice group, keyed by the department description in 3E.
# Acl    = template folder whose permissions are copied onto each new matter folder
# Folder = parent folder the new matter folder is created in
# Add an extra key to map another department code to the same group (see 'FIRM' below).
$GroupMap = @{
    'Group A' = @{ Acl = "$TemplateRoot\Group-A-Subfolder-Template";  Folder = "$ShareRoot\Group A" }
    'Group B' = @{ Acl = "$TemplateRoot\Group-B-Subfolder-Template";  Folder = "$ShareRoot\Group B" }
    'Firm'    = @{ Acl = "$TemplateRoot\Firm-Subfolder-Template";     Folder = "$ShareRoot\Firm" }
}
$GroupMap['FIRM'] = $GroupMap['Firm']   # example alias for a second department code

# SQL (read-only) connection to the 3E database
$cred     = Get-AutomationPSCredential -Name '<SQL-READONLY-CREDENTIAL>'
$Username = $cred.UserName
$Password = $cred.GetNetworkCredential().Password

$SqlServer     = '<SQL-SERVER>'
$SqlPort       = '<PORT>'
$SqlDatabase   = '<3E-DATABASE>'
$SqlConnString = "Data Source=$SqlServer,$SqlPort;Initial Catalog=$SqlDatabase;User ID=$Username;Password=$Password;ApplicationIntent=ReadOnly"

# Freshservice custom object
$fsCred = Get-AutomationPSCredential -Name '<FRESHSERVICE-CREDENTIAL>'
$FreshserviceAPIKey = $fsCred.GetNetworkCredential().Password
$FreshserviceHost   = "<yourcompany>.freshservice.com"
$CustomObjectID     = "<CUSTOM-OBJECT-ID>"
$NameField          = "folder_name"    # field holding the folder name
$PathField          = "folder_path"    # field holding the full UNC path

$BaseURI    = "https://$FreshserviceHost/api/v2/objects/$CustomObjectID/records"
$base64Auth = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("$($FreshserviceAPIKey):X"))
$Headers    = @{ Authorization = "Basic $base64Auth" }

#==============================================================
# HELPERS
#==============================================================
function Invoke-FS {
    param($Uri, $Method, $Body)
    for ($try = 1; $try -le 4; $try++) {
        try {
            if ($null -ne $Body) {
                $bytes = [Text.Encoding]::UTF8.GetBytes(($Body | ConvertTo-Json -Depth 5 -Compress))
                return Invoke-RestMethod -Uri $Uri -Method $Method -Headers $Headers -Body $bytes -ContentType 'application/json; charset=utf-8'
            }
            return Invoke-RestMethod -Uri $Uri -Method $Method -Headers $Headers
        }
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

function Test-RecordExists($name, $path) {
    if ($name -match "'") { Write-Warning "Name contains an apostrophe - cannot look up record: $name"; return $null }
    $q = [uri]::EscapeDataString("$NameField : '$name'")   # spaces around the colon are required
    $r = Invoke-FS -Uri "$BaseURI`?query=$q" -Method GET
    foreach ($p in $r.PSObject.Properties) {
        foreach ($rec in @($p.Value)) { if ($rec.data -and $rec.data.$PathField -ieq $path) { return $true } }
    }
    return $false
}

function New-FSRecord($name, $path) {
    try {
        Invoke-FS -Uri $BaseURI -Method POST -Body @{ data = @{ $NameField = $name; $PathField = $path } } | Out-Null
        Write-Output "Freshservice record created for $path"
    }
    catch {
        Write-Error "Failed to create Freshservice record for ${path}: $($_.Exception.Message) $(Get-ErrorBody $_)"
    }
}

#==============================================================
# READ MATTER NUMBERS FROM THE WEBHOOK
#==============================================================
$matterNumbers = @()

# Loop through the inner array (index [0] holds the list of matter strings)
foreach ($item in $payload[0]) {
    if ($item -match '^\w{4,6}\b') {
        $matterNumber = $Matches[0]
        $matterNumbers += $matterNumber
        Write-Output $matterNumber
    } else {
        Write-Warning "Invalid matter number: '$item'"
    }
}

if ([string]::IsNullOrEmpty($SqlConnString)) {
    throw "SQL connection string is empty. Check the credential asset."
}

#==============================================================
# CREATE EACH MATTER FOLDER
#==============================================================
# For each matter: pull its name and group from SQL, pick the template ACL and parent folder,
# create the folder, copy the ACL, then create the Freshservice record.
foreach ($matter in $matterNumbers) {

$queryPG = @"
SELECT
    REPLACE(
        REPLACE(m.DisplayName, N'—', N'-'),
        N'–', N'-'
    ) AS DisplayName,
    d.Description
FROM Matter m
CROSS APPLY (
    SELECT TOP 1 *
    FROM MattDate md
    WHERE md.MatterLkUp = m.MattIndex
    ORDER BY md.EffStart DESC
) md
INNER JOIN Department d
    ON md.Department = d.Code
WHERE m.Number = '$matter';
"@
    # Never log the connection string - it contains the SQL password.
    Write-Output "Query: $queryPG"

    $result = Invoke-Sqlcmd -Query $queryPG -ConnectionString $SqlConnString

    $DisplayName = $result.DisplayName
    $PGName      = $result.Description

    # Pick the template ACL and parent folder for this group
    $group = $null
    if ($PGName) { $group = $GroupMap[$PGName] }
    if (-not $group -or -not $group.Acl -or -not $group.Folder) {
        Write-Warning "Unknown group '$PGName'. No directory exists yet or ACL template is missing for matter $matter."
        continue
    }
    $templateACL   = $group.Acl
    $newFolderPath = $group.Folder

    # Build the folder name and strip characters NTFS does not allow
    $matterFolderName = ("$matter - $DisplayName" -replace '[\\/:*?"<>|]', '').TrimEnd('.', ' ')
    if (-not $matterFolderName) {
        Write-Error "Matter folder name was not built correctly, skipping $matter"
        continue
    }

    $newACL = Join-Path -Path $newFolderPath -ChildPath $matterFolderName

    # Skip if the folder already exists (prevents overwriting its ACL), but make sure it has a record
    if (Test-Path -LiteralPath $newACL) {
        Write-Warning "Folder already exists, skipping ACL apply on: $newACL"
        try {
            $exists = Test-RecordExists $matterFolderName $newACL
            if ($exists -eq $false) { New-FSRecord $matterFolderName $newACL }
            elseif ($null -eq $exists) { Write-Warning "Could not verify Freshservice record for $newACL - check it manually." }
        }
        catch {
            Write-Error "Freshservice record lookup failed for ${newACL}: $($_.Exception.Message) $(Get-ErrorBody $_)"
        }
        continue
    }

    # Create the new directory and copy the template ACL onto it
    New-Item -Path $newFolderPath -Name $matterFolderName -ItemType "Directory"
    Get-Acl $templateACL | Set-Acl $newACL

    Write-Output "Group: $PGName  Template-ACL: $templateACL  New folder: $newACL"

    if (Test-Path -LiteralPath $newACL) {
        New-FSRecord $matterFolderName $newACL
    }
}
