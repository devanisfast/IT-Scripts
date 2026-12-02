<#
.SYNOPSIS
    Azure Automation runbook that audits Exchange Online mailbox folder permissions.
    For each selected mailbox it lists every folder (including subfolders) and any
    permission other than None/AvailabilityOnly, exports the results to a CSV, and
    uploads the CSV to an Azure Files share.

.NOTES
    - Uses the Automation account's system-assigned managed identity for both
      Exchange Online and Azure. The identity needs the Exchange Online app role and
      an Exchange role that allows reading folder permissions, plus read access to
      the Key Vault secret.
    - The storage account key is read from Key Vault at run time.
    - Replace every <PLACEHOLDER> value before use.
#>

# Connect to Exchange Online and Azure using the system-assigned managed identity
Connect-ExchangeOnline -ManagedIdentity -Organization <tenant>.onmicrosoft.com
Connect-AzAccount -Identity
Set-AzContext -Subscription "<SUBSCRIPTION-NAME-OR-ID>"

# To re-run after a script timeout, resume after this UPN (enter the last user in the logs).
# Comment the variable out again once the run finishes so the next run starts at the top.
#$startAfter = 'user@contoso.com'

#==============================================================
# OPTION 1: all user mailboxes (excluding any you list)
#==============================================================
# $mailboxes = Get-ExoMailbox -ResultSize Unlimited -RecipientTypeDetails UserMailbox |
#     Select-Object -ExpandProperty UserPrincipalName |
#     Where-Object { $_ -ne "excluded.mailbox@<tenant>.onmicrosoft.com" } |
#     Sort-Object |
#     Where-Object { [string]::IsNullOrEmpty($startAfter) -or $_ -gt $startAfter }

#==============================================================
# OPTION 2: only specific mailboxes
#==============================================================
$allowed = @("user1@contoso.com")

$mailboxes = Get-ExoMailbox -ResultSize Unlimited -RecipientTypeDetails UserMailbox |
    Select-Object -ExpandProperty UserPrincipalName |
    Where-Object { $_ -in $allowed } |
    Sort-Object |
    Where-Object { [string]::IsNullOrEmpty($startAfter) -or $_ -gt $startAfter }

# Collect results
$allFolderPermissions = @()

# Retrieve all folders (including subfolders) and their permissions for one mailbox
function Get-FolderPermissions {
    param (
        [string]$Mailbox
    )

    $folderList = @()

    try {
        # Get all folders including subfolders
        $folders = Get-EXOMailboxFolderStatistics -Identity $Mailbox | `
            Where-Object { $_.FolderPath -like "*" } | `
            Select-Object FolderPath, FolderId

        foreach ($folder in $folders) {
            try {
                # Replace / with \ in the folder path
                $normalizedFolderPath = $folder.FolderPath -replace '/', '\'

                # Combine mailbox and folder path for identity
                $identity = "$Mailbox`:$normalizedFolderPath"

                # Retrieve folder permissions
                $permissions = Get-MailboxFolderPermission -Identity $identity -ErrorAction SilentlyContinue
                foreach ($perm in $permissions) {
                    if ($perm.AccessRights -notin @("None", "AvailabilityOnly")) {
                        $folderList += [pscustomobject]@{
                            Mailbox       = $Mailbox
                            FolderPath    = $normalizedFolderPath
                            User          = $perm.User
                            AccessRights  = $perm.AccessRights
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
# CONNECT TO THE STORAGE ACCOUNT
#==============================================================
$storageAccountName = "<STORAGE-ACCOUNT-NAME>"
$keyVaultName       = "<KEY-VAULT-NAME>"
$keySecretName      = "<STORAGE-KEY-SECRET-NAME>"

# Retrieve the storage account key from Key Vault
try {
    $storageAccountKey = Get-AzKeyVaultSecret -VaultName $keyVaultName -Name $keySecretName -AsPlainText
    Write-Output "Storage Account Key Retrieved"
}
catch {
    Write-Error "Failed to retrieve secret from Key Vault. Details: $_"
}

try {
    $context = New-AzStorageContext -StorageAccountName $storageAccountName -StorageAccountKey $storageAccountKey
    Write-Output "Storage account connected."
}
catch {
    Write-Error "Failed to connect storage. Details: $_"
}

#==============================================================
# EXPORT AND UPLOAD ONE CSV PER MAILBOX
#==============================================================
$fileShareName       = "<FILE-SHARE-NAME>"
$destinationFilePath = "<path/within/share>/"   # Path within the file share

foreach ($mbx in $mailboxes) {
    $allFolderPermissions = Get-FolderPermissions -Mailbox $mbx

    # Skip if no results (prevents empty CSVs)
    if (@($allFolderPermissions).Count -eq 0) {
        Write-Output "$mbx no folder permissions found. Skipping CSV/upload."
        continue
    }

    # Get a timestamp
    $timestamp = Get-Date -Format "yyyyMMdd-HHmmss"

    # Define temporary CSV path
    $tempCsvPath = Join-Path $env:TEMP "Audit-Mailbox-$mbx-Log-$timestamp.csv"

    # Export data to CSV
    $allFolderPermissions | Export-Csv -Path $tempCsvPath -NoTypeInformation

    # Log output
    Write-Output "$mbx mailbox output complete"
    try {
        Set-AzStorageFileContent -ShareName $fileShareName -Source $tempCsvPath -Path $destinationFilePath -Context $context
        Write-Output "$tempCsvPath successfully saved to $destinationFilePath."
    }
    catch {
        Write-Error "No CSV Output: $_"
    }
}
