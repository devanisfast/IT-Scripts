#Requires -Version 5.1
#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Makes sure the Hybrid Runbook Worker custom run-as account has the folder and
    registry permissions it needs. Safe to run repeatedly on a schedule.

.NOTES
    Run with Windows PowerShell 5.1 (powershell.exe) as SYSTEM.
    Rights are granted to the user's SID directly, never through a group.
    Use -WhatIf to see what would change without changing anything.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$Account = 'CONTOSO\svc-hrw-runas',
    [switch]$CreateMissingKeys,
    [string]$LogPath = 'C:\ProgramData\Org-Automation\Logs\HRW-Permissions.log'
)

$ErrorActionPreference = 'Stop'
$script:ErrorCount  = 0
$script:ChangeCount = 0

#region ---------- Logging ----------
function Write-Log {
    param(
        [string]$Message,
        [ValidateSet('INFO','WARN','ERROR','CHANGE')][string]$Level = 'INFO'
    )
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    try {
        $dir = Split-Path -Path $LogPath -Parent
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        Add-Content -LiteralPath $LogPath -Value $line
    } catch { }
    Write-Host $line
    if ($Level -eq 'ERROR') { $script:ErrorCount++ }
}
#endregion

#region ---------- Required permissions ----------
$FolderPermissions = @(
    @{ Path = 'C:\ProgramData\AzureConnectedMachineAgent\Tokens';                               Rights = 'Read' }
    @{ Path = 'C:\Packages\Plugins\Microsoft.Azure.Automation.HybridWorker.HybridWorkerForWindows'; Rights = 'ReadAndExecute' }
)

# Hive: HKLM or HKCU (HKCU = the run-as user's own hive, not the hive of whoever runs this script)
$RegistryPermissions = @(
    @{ Hive = 'HKLM'; SubKey = 'SYSTEM\CurrentControlSet\Services\EventLog';                     Rights = 'ReadKey' }
    @{ Hive = 'HKLM'; SubKey = 'SYSTEM\CurrentControlSet\Services\WinSock2\Parameters';          Rights = 'FullControl' }
    @{ Hive = 'HKLM'; SubKey = 'SOFTWARE\Microsoft\Wbem\CIMOM';                                  Rights = 'FullControl' }
    @{ Hive = 'HKLM'; SubKey = 'SOFTWARE\Policies\Microsoft\SystemCertificates\Root';            Rights = 'FullControl' }
    @{ Hive = 'HKLM'; SubKey = 'SOFTWARE\Microsoft\SystemCertificates';                          Rights = 'FullControl' }
    @{ Hive = 'HKLM'; SubKey = 'SOFTWARE\Microsoft\EnterpriseCertificates';                      Rights = 'FullControl' }
    @{ Hive = 'HKLM'; SubKey = 'SOFTWARE\Microsoft\HybridRunbookWorker';                         Rights = 'FullControl' }
    @{ Hive = 'HKLM'; SubKey = 'SOFTWARE\Microsoft\HybridRunbookWorkerV2';                       Rights = 'FullControl' }
    @{ Hive = 'HKLM'; SubKey = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Setup\PnpLockdownFiles'; Rights = 'FullControl' }
    @{ Hive = 'HKCU'; SubKey = 'SOFTWARE\Policies\Microsoft\SystemCertificates\Disallowed';      Rights = 'FullControl' }
)
#endregion

#region ---------- Helpers ----------
function Test-HasAllowAce {
    # True if an explicit Allow ACE for $Sid already grants at least $Rights with the expected inheritance
    param($Acl, [System.Security.Principal.SecurityIdentifier]$Sid, [int]$Rights, $InheritanceFlags, [string]$RightsProperty)
    foreach ($ace in $Acl.GetAccessRules($true, $false, [System.Security.Principal.SecurityIdentifier])) {
        if ($ace.IdentityReference -eq $Sid -and
            $ace.AccessControlType -eq 'Allow' -and
            $ace.PropagationFlags -eq 'None' -and
            (($ace.InheritanceFlags -band $InheritanceFlags) -eq $InheritanceFlags) -and
            (([int]$ace.$RightsProperty -band $Rights) -eq $Rights)) {
            return $true
        }
    }
    return $false
}

function Set-FolderPermission {
    [CmdletBinding(SupportsShouldProcess)]
    param([string]$Path, [System.Security.AccessControl.FileSystemRights]$Rights, [System.Security.Principal.SecurityIdentifier]$Sid)

    $inherit = [System.Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
    try {
        $dir = Get-Item -LiteralPath $Path -Force
        # Ask for the Access section only so Set doesn't try to rewrite the owner
        $acl = $dir.GetAccessControl([System.Security.AccessControl.AccessControlSections]::Access)

        if (Test-HasAllowAce -Acl $acl -Sid $Sid -Rights ([int]$Rights) -InheritanceFlags $inherit -RightsProperty 'FileSystemRights') {
            Write-Log "OK      $Path ($Rights)"
            return
        }
        if ($PSCmdlet.ShouldProcess($Path, "Grant $Account $Rights")) {
            $rule = New-Object System.Security.AccessControl.FileSystemAccessRule($Sid, $Rights, $inherit, 'None', 'Allow')
            $acl.AddAccessRule($rule)
            $dir.SetAccessControl($acl)
            $script:ChangeCount++
            Write-Log "GRANTED $Path ($Rights)" 'CHANGE'
        }
    } catch {
        Write-Log "Failed on folder $Path : $($_.Exception.Message)" 'ERROR'
    }
}

function Set-RegistryPermission {
    [CmdletBinding(SupportsShouldProcess)]
    param([Microsoft.Win32.RegistryKey]$BaseKey, [string]$SubKey, [System.Security.AccessControl.RegistryRights]$Rights,
          [System.Security.Principal.SecurityIdentifier]$Sid, [string]$DisplayPath)

    $inherit = [System.Security.AccessControl.InheritanceFlags]::ContainerInherit
    $key = $null
    try {
        $key = $BaseKey.OpenSubKey($SubKey,
            [Microsoft.Win32.RegistryKeyPermissionCheck]::ReadWriteSubTree,
            [System.Security.AccessControl.RegistryRights]'ReadKey, ReadPermissions, ChangePermissions')

        if (-not $key) {
            if ($CreateMissingKeys) {
                if ($PSCmdlet.ShouldProcess($DisplayPath, 'Create missing key')) {
                    $BaseKey.CreateSubKey($SubKey).Close()
                    Write-Log "CREATED $DisplayPath" 'CHANGE'
                    $key = $BaseKey.OpenSubKey($SubKey,
                        [Microsoft.Win32.RegistryKeyPermissionCheck]::ReadWriteSubTree,
                        [System.Security.AccessControl.RegistryRights]'ReadKey, ReadPermissions, ChangePermissions')
                } else { return }
            } else {
                Write-Log "Key not found (skipped, use -CreateMissingKeys to create): $DisplayPath" 'WARN'
                return
            }
        }

        $acl = $key.GetAccessControl([System.Security.AccessControl.AccessControlSections]::Access)
        if (Test-HasAllowAce -Acl $acl -Sid $Sid -Rights ([int]$Rights) -InheritanceFlags $inherit -RightsProperty 'RegistryRights') {
            Write-Log "OK      $DisplayPath ($Rights)"
            return
        }
        if ($PSCmdlet.ShouldProcess($DisplayPath, "Grant $Account $Rights")) {
            $rule = New-Object System.Security.AccessControl.RegistryAccessRule($Sid, $Rights, $inherit, 'None', 'Allow')
            $acl.AddAccessRule($rule)
            $key.SetAccessControl($acl)
            $script:ChangeCount++
            Write-Log "GRANTED $DisplayPath ($Rights)" 'CHANGE'
        }
    } catch {
        Write-Log "Failed on registry key $DisplayPath : $($_.Exception.Message)" 'ERROR'
    } finally {
        if ($key) { $key.Close() }
    }
}
#endregion

#region ---------- Main ----------
Write-Log "===== Start: enforcing Hybrid Worker permissions for $Account on $env:COMPUTERNAME ====="

# 1. Resolve account -> SID (direct user grant, no groups)
try {
    $Sid = ([System.Security.Principal.NTAccount]$Account).Translate([System.Security.Principal.SecurityIdentifier])
    Write-Log "Resolved $Account -> $($Sid.Value)"
} catch {
    Write-Log "Cannot resolve $Account (domain controller reachable?): $($_.Exception.Message)" 'ERROR'
    exit 1
}

# 2. Folders
foreach ($f in $FolderPermissions) {
    if (-not (Test-Path -LiteralPath $f.Path -PathType Container)) {
        Write-Log "Folder not found (skipped): $($f.Path)" 'WARN'
        continue
    }
    Set-FolderPermission -Path $f.Path -Rights $f.Rights -Sid $Sid

    # Extension upgrades can create version subfolders with inheritance turned off.
    # Grant directly on any subfolder that doesn't inherit from its parent.
    Get-ChildItem -LiteralPath $f.Path -Directory -Recurse -Force -ErrorAction SilentlyContinue | ForEach-Object {
        try {
            if ($_.GetAccessControl('Access').AreAccessRulesProtected) {
                Set-FolderPermission -Path $_.FullName -Rights $f.Rights -Sid $Sid
            }
        } catch {
            Write-Log "Could not read ACL on $($_.FullName): $($_.Exception.Message)" 'WARN'
        }
    }
}

# 3. HKLM keys (always the 64-bit view, even if started from 32-bit PowerShell)
$hklm = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
foreach ($r in $RegistryPermissions | Where-Object Hive -eq 'HKLM') {
    Set-RegistryPermission -BaseKey $hklm -SubKey $r.SubKey -Rights $r.Rights -Sid $Sid -DisplayPath "HKLM\$($r.SubKey)"
}
$hklm.Close()

# 4. HKCU keys = the run-as user's hive (HKEY_USERS\<SID>), loading NTUSER.DAT if needed
$hkuEntries = @($RegistryPermissions | Where-Object Hive -eq 'HKCU')
if ($hkuEntries.Count -gt 0) {
    $hku          = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::Users, [Microsoft.Win32.RegistryView]::Registry64)
    $hiveRoot     = $null
    $loadedByUs   = $false
    $tempHiveName = "HRW_Temp_$($Sid.Value)"

    if ($hku.GetSubKeyNames() -contains $Sid.Value) {
        $hiveRoot = $Sid.Value   # hive is already loaded (user logged on, or a job is running)
    } else {
        $profilePath = (Get-ItemProperty -LiteralPath "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$($Sid.Value)" -ErrorAction SilentlyContinue).ProfileImagePath
        $ntuser = if ($profilePath) { Join-Path $profilePath 'NTUSER.DAT' }
        if ($ntuser -and (Test-Path -LiteralPath $ntuser)) {
            & reg.exe load "HKU\$tempHiveName" "$ntuser" 2>&1 | Out-Null
            if ($LASTEXITCODE -eq 0) {
                $hiveRoot   = $tempHiveName
                $loadedByUs = $true
                Write-Log "Loaded user hive $ntuser"
            } else {
                Write-Log "Could not load user hive $ntuser (exit $LASTEXITCODE)" 'ERROR'
            }
        } else {
            Write-Log "No local profile for $Account yet. The HKCU key will be handled on a later run, after the account's first job creates the profile." 'WARN'
        }
    }

    if ($hiveRoot) {
        foreach ($r in $hkuEntries) {
            Set-RegistryPermission -BaseKey $hku -SubKey "$hiveRoot\$($r.SubKey)" -Rights $r.Rights -Sid $Sid -DisplayPath "HKCU($Account)\$($r.SubKey)"
        }
    }
    $hku.Close()

    if ($loadedByUs) {
        [GC]::Collect(); [GC]::WaitForPendingFinalizers()
        for ($i = 1; $i -le 5; $i++) {
            & reg.exe unload "HKU\$tempHiveName" 2>&1 | Out-Null
            if ($LASTEXITCODE -eq 0) { Write-Log "Unloaded user hive"; break }
            Start-Sleep -Seconds 2
        }
        if ($LASTEXITCODE -ne 0) { Write-Log "Failed to unload HKU\$tempHiveName" 'ERROR' }
    }
}

Write-Log "===== Done: $script:ChangeCount change(s), $script:ErrorCount error(s) ====="
if ($script:ErrorCount -gt 0) { exit 1 } else { exit 0 }
#endregion
