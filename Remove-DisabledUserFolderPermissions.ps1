<#
.SYNOPSIS
    Azure Automation runbook that removes mailbox folder permissions held by disabled
    users (on-prem AD and Entra ID) and by orphaned/deleted accounts (shown as NT:S-1-5-...).

.DESCRIPTION
    1. Downloads a CSV of disabled on-prem AD users (DisplayName column) from an Azure Files share.
       Produce it on-prem, e.g.:
         Get-ADUser -Filter 'Enabled -eq $false' -Properties DisplayName |
             Select-Object DisplayName | Export-Csv DisabledADUsers.csv -NoTypeInformation
    2. Gets disabled Entra ID users from Microsoft Graph.
    3. Drops any display name that is also used by an ENABLED user, so an active person who
       shares a name with a disabled one never loses access.
    4. For each selected mailbox, removes folder permissions held by the remaining names or
       by orphaned SIDs.

.NOTES
    - Uses the Automation account's system-assigned managed identity for Exchange Online,
      Azure and Microsoft Graph (User.Read.All, plus GroupMember.Read.All for option 3).
    - Start with $ReallyRemove = $false to see what would be removed.
    - Replace every <PLACEHOLDER> value before use.
#>

#==============================================================
# CONFIGURATION
#==============================================================
$ReallyRemove = $false   # $false = report only; $true = remove permissions

$tenantDomain        = "<tenant>.onmicrosoft.com"
$subscription        = "<SUBSCRIPTION-NAME-OR-ID>"
$storageAccountName  = "<STORAGE-ACCOUNT-NAME>"
$keyVaultName        = "<KEY-VAULT-NAME>"
$keySecretName       = "<STORAGE-KEY-SECRET-NAME>"
$fileShareName       = "<FILE-SHARE-NAME>"
$destinationFilePath = "<path/within/share>/DisabledADUsers.csv"

# To re-run after a script timeout, resume after this UPN (enter the last user in the logs).
# Comment it out again once the run finishes.
#$startAfter = 'user@contoso.com'

#==============================================================
# CONNECT
#==============================================================
Import-Module Microsoft.Graph.Authentication -Force
Import-Module Microsoft.Graph.Users -Force
Import-Module Microsoft.Graph.Groups -Force

Connect-ExchangeOnline -ManagedIdentity -Organization $tenantDomain -ShowBanner:$false
Connect-AzAccount -Identity | Out-Null
Set-AzContext -Subscription $subscription | Out-Null
Connect-MgGraph -Identity -NoWelcome

try {
    $storageAccountKey = Get-AzKeyVaultSecret -VaultName $keyVaultName -Name $keySecretName -AsPlainText -ErrorAction Stop
    $context = New-AzStorageContext -StorageAccountName $storageAccountName -StorageAccountKey $storageAccountKey -ErrorAction Stop
    Write-Output "Storage account connected."
}
catch {
    throw "Failed to connect to the storage account. Details: $_"
}

#==============================================================
# BUILD THE LIST OF DISABLED USERS
#==============================================================
# Disabled on-prem AD users (from CSV)
$localPath = Join-Path $env:TEMP "DisabledADUsers.csv"
try {
    Get-AzStorageFileContent -ShareName $fileShareName -Path $destinationFilePath -Destination $localPath -Context $context -Force -ErrorAction Stop
}
catch {
    throw "Could not download the disabled AD users CSV. Details: $_"
}

$disabledADNames = @(Import-Csv $localPath |
    Where-Object { $_.DisplayName } |
    ForEach-Object { $_.DisplayName.Trim().ToLower() })
Write-Output "Loaded $($disabledADNames.Count) disabled AD users"

# Disabled and enabled Entra users
$entraUsers = Get-MgUser -All -Property DisplayName, AccountEnabled |
    Where-Object { $_.DisplayName -and $_.DisplayName -notlike "*microsoft*" }

$disabledEntraNames = @($entraUsers | Where-Object { -not $_.AccountEnabled } |
    ForEach-Object { ($_.DisplayName -replace "@.*", "").Trim().ToLower() })
$enabledEntraNames  = @($entraUsers | Where-Object { $_.AccountEnabled } |
    ForEach-Object { ($_.DisplayName -replace "@.*", "").Trim().ToLower() })
Write-Output "Loaded $($disabledEntraNames.Count) disabled Entra users"

# Combine, then remove any name an enabled account also uses
$candidateNames = @($disabledEntraNames + $disabledADNames | Sort-Object -Unique)
$sharedNames    = @($candidateNames | Where-Object { $_ -in $enabledEntraNames })
$disabledUsers  = @($candidateNames | Where-Object { $_ -notin $enabledEntraNames })

if ($sharedNames.Count -gt 0) {
    Write-Warning "Skipping $($sharedNames.Count) name(s) also used by an enabled account: $($sharedNames -join ', ')"
}

Write-Output "------------------------"
Write-Output "Disabled Entra & AD Users ($($disabledUsers.Count))"
Write-Output "------------------------"
$disabledUsers

#==============================================================
# CHOOSE MAILBOXES (use ONE option)
#==============================================================
# OPTION 1: all user mailboxes (excluding any you list)
<#
$mailboxes = Get-ExoMailbox -ResultSize Unlimited -RecipientTypeDetails UserMailbox |
    Select-Object -ExpandProperty UserPrincipalName |
    Where-Object { $_ -ne "excluded.mailbox@contoso.com" } |
    Where-Object { $_ -notmatch 'room' } |
    Sort-Object |
    Where-Object { [string]::IsNullOrEmpty($startAfter) -or $_ -gt $startAfter }
#>

# OPTION 2: only specific mailboxes
$allowed = @("user1@contoso.com", "user2@contoso.com")

$mailboxes = Get-ExoMailbox -ResultSize Unlimited -RecipientTypeDetails UserMailbox |
    Select-Object -ExpandProperty UserPrincipalName |
    Where-Object { $_ -in $allowed } |
    Sort-Object |
    Where-Object { [string]::IsNullOrEmpty($startAfter) -or $_ -gt $startAfter }

# OPTION 3: members of a pilot group
<#
$GroupId = Get-MgGroup -Filter "displayName eq '<PILOT-GROUP-NAME>'" | Select-Object -ExpandProperty Id
$mailboxes = Get-MgGroupMemberAsUser -GroupId $GroupId -All -Property UserPrincipalName |
    Select-Object -ExpandProperty UserPrincipalName | Sort-Object
#>

Write-Output "------------------------"
Write-Output "Mailboxes to process ($(@($mailboxes).Count))"
Write-Output "------------------------"
$mailboxes

#==============================================================
# HELPERS
#==============================================================
# Retrieve all folders (including subfolders) and their permissions for one mailbox
function Get-FolderPermissions {
    param ([string]$Mailbox)

    $folderList = @()
    try {
        $folders = Get-EXOMailboxFolderStatistics -Identity $Mailbox -ErrorAction Stop |
            Select-Object FolderPath, FolderId

        foreach ($folder in $folders) {
            try {
                $normalizedFolderPath = $folder.FolderPath -replace '/', '\'
                $identity = "$Mailbox`:$normalizedFolderPath"

                $permissions = Get-MailboxFolderPermission -Identity $identity -ErrorAction SilentlyContinue
                foreach ($perm in $permissions) {
                    if ($perm.AccessRights -notin @("None", "AvailabilityOnly")) {
                        $folderList += [pscustomobject]@{
                            Mailbox      = $Mailbox
                            FolderPath   = $normalizedFolderPath
                            User         = "$($perm.User)"     # display name, or NT:S-1-5-... for orphaned accounts
                            AccessRights = ($perm.AccessRights -join ',')
                        }
                    }
                }
            }
            catch {
                Write-Error "Failed to get permissions for folder: $($folder.FolderPath). Error: $_"
            }
        }
    }
    catch {
        Write-Error "Failed to get folder statistics for mailbox: $Mailbox. Error: $_"
    }
    return $folderList
}

#==============================================================
# REMOVE PERMISSIONS
#==============================================================
$results = @()

foreach ($mbx in $mailboxes) {
    Write-Output "Processing mailbox: $mbx"

    foreach ($folder in (Get-FolderPermissions -Mailbox $mbx)) {
        $userName   = $folder.User
        $isDisabled = $disabledUsers -contains $userName.Trim().ToLower()
        $isOrphaned = $userName -match '^(NT:)?S-1-5-'

        if (-not ($isDisabled -or $isOrphaned)) { continue }

        $folderId = "$mbx`:$($folder.FolderPath)"
        $reason   = if ($isOrphaned) { 'Orphaned' } else { 'Disabled' }
        $outcome  = 'WOULD-REMOVE'

        if ($ReallyRemove) {
            try {
                Remove-MailboxFolderPermission -Identity $folderId -User $userName -Confirm:$false -ErrorAction Stop
                $outcome = 'Removed'
            }
            catch {
                $outcome = "FAILED: $($_.Exception.Message)"
            }
        }

        Write-Output "$outcome [$reason] $userName ($($folder.AccessRights)) on $folderId"
        $results += [pscustomobject]@{
            Mailbox = $mbx; Folder = $folder.FolderPath; User = $userName
            AccessRights = $folder.AccessRights; Reason = $reason; Result = $outcome
        }
    }
}

#==============================================================
# SUMMARY
#==============================================================
$failed = @($results | Where-Object { $_.Result -like 'FAILED*' })
Write-Output "------------------------"
Write-Output "Done. $($results.Count) permission(s) matched, $($failed.Count) failed. ReallyRemove=$ReallyRemove"
if ($failed.Count -gt 0) {
    $failed | Format-Table Mailbox, Folder, User, Result -AutoSize -Wrap | Out-String | Write-Output
    throw "$($failed.Count) permission removal(s) failed - see output above."
}
