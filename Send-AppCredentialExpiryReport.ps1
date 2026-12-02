<#
.SYNOPSIS
    Azure Automation runbook that reports Entra ID app registration client secrets,
    certificates, and service principal (SAML) certificates expiring within a set
    number of days (including any already expired), and emails the list to a
    support mailbox.

.NOTES
    - Connects to Azure with the Automation account's managed identity and uses that
      token for Microsoft Graph. The identity needs Application.Read.All.
    - Email is sent through Microsoft 365 SMTP using an Automation credential
      (a mailbox with SMTP AUTH enabled).
    - Replace every <PLACEHOLDER> value before use.
#>

# Stop the execution in case of an error
$ErrorActionPreference = "Stop"

#==============================================================
# CONFIGURATION
#==============================================================
$DaysAhead      = 30
$SmtpCredential = '<SMTP-CREDENTIAL-NAME>'
$MailFrom       = 'no-reply@contoso.com'
$MailTo         = 'support@contoso.com'

#==============================================================
# CONNECT
#==============================================================
Import-Module Microsoft.Graph.Authentication

# Connect to Azure with the managed identity, then reuse the token for Microsoft Graph
Connect-AzAccount -Identity | Out-Null

$token = Get-AzAccessToken -ResourceUrl "https://graph.microsoft.com"
$accessToken = $token.Token | ConvertTo-SecureString -AsPlainText -Force
Connect-MgGraph -AccessToken $accessToken -NoWelcome

#==============================================================
# HELPERS
#==============================================================
$today = (Get-Date).Date

# Get every page of a Graph collection
function Get-GraphAll($uri) {
    $items = @()
    do {
        $response = Invoke-MgGraphRequest -Method GET -Uri $uri
        $items += $response.value
        $uri = $response.'@odata.nextLink'
    } while ($uri)
    return $items
}

# Check each credential on an object individually and return one entry per credential
# that expires within $DaysAhead (or has already expired).
function Get-ExpiringCredentials($object, $credentials, [switch]$NamedOnly) {
    foreach ($cred in @($credentials)) {
        if ($null -eq $cred -or -not $cred.endDateTime) { continue }
        if ($NamedOnly -and -not $cred.displayName)     { continue }

        $expiry = ([DateTime]$cred.endDateTime).Date
        $days   = ($expiry - $script:today).Days
        if ($days -le $DaysAhead) {
            [PSCustomObject]@{
                AppName = $object.displayName
                AppId   = $object.appId
                Expiry  = $expiry
                Days    = $days
            }
        }
    }
}

# Build one HTML section of the email
function Format-Section($title, $entries) {
    $html = "<b>$title</b><br>"
    if (-not $entries) { return $html + "None<br><br>" }
    $n = 1
    foreach ($e in ($entries | Sort-Object Days, AppName)) {
        $name   = [System.Net.WebUtility]::HtmlEncode($e.AppName)
        $status = if ($e.Days -lt 0) { "EXPIRED $(-$e.Days) days ago" } else { "Days Until Expiry: $($e.Days)" }
        $link   = "https://portal.azure.com/#view/Microsoft_AAD_RegisteredApps/ApplicationMenuBlade/~/Overview/appId/$($e.AppId)"
        $html  += "$n. Application Name: $name &nbsp; Expiry Date: $($e.Expiry.ToString('yyyy-MM-dd')) &nbsp; $status<br><a href=""$link"">$link</a><br>"
        $n++
    }
    return $html + "<br>"
}

#==============================================================
# APP REGISTRATIONS: CLIENT SECRETS AND CERTIFICATES
#==============================================================
$applications = Get-GraphAll 'https://graph.microsoft.com/v1.0/applications?$select=id,keyCredentials,passwordCredentials,appId,displayName'

$expiringSecrets      = @()
$expiringCertificates = @()

foreach ($app in $applications) {
    try {
        $expiringSecrets      += @(Get-ExpiringCredentials $app $app.passwordCredentials)
        $expiringCertificates += @(Get-ExpiringCredentials $app $app.keyCredentials)
    }
    catch {
        Write-Output "Error processing application '$($app.displayName)': $_. Skipping application."
    }
}

#==============================================================
# SERVICE PRINCIPALS: SAML CERTIFICATES
#==============================================================
# SAML signing certificates appear as named passwordCredentials on the service principal.
$servicePrincipals = Get-GraphAll 'https://graph.microsoft.com/v1.0/servicePrincipals?$select=id,passwordCredentials,appId,displayName'

$expiringSaml = @()

foreach ($sp in $servicePrincipals) {
    try {
        $expiringSaml += @(Get-ExpiringCredentials $sp $sp.passwordCredentials -NamedOnly)
    }
    catch {
        Write-Output "Error processing service principal '$($sp.displayName)': $_. Skipping."
    }
}

Disconnect-MgGraph | Out-Null

#==============================================================
# SEND THE REPORT
#==============================================================
$total = $expiringSecrets.Count + $expiringCertificates.Count + $expiringSaml.Count
Write-Output "Expiring within $DaysAhead days: $($expiringSecrets.Count) secrets, $($expiringCertificates.Count) certificates, $($expiringSaml.Count) SAML certs."

if ($total -eq 0) {
    Write-Output "Nothing expiring. No email sent."
    return
}

$body  = "The following app registration client secrets, certificates, and SAML certs expire in the next $DaysAhead days or have already expired.<br><br>"
$body += Format-Section "Expiring Client Secrets" $expiringSecrets
$body += Format-Section "Expiring Certificates"   $expiringCertificates
$body += Format-Section "Expiring SAML Certs"     $expiringSaml

$smtpCred = Get-AutomationPSCredential -Name $SmtpCredential

$Message = @{
    SmtpServer = 'smtp.office365.com'
    Port       = 587
    From       = $MailFrom
    To         = $MailTo
    Subject    = 'Client Secret & Certificate Expiry Notification'
    Body       = $body
    BodyAsHtml = $true
    Credential = $smtpCred
    UseSsl     = $true
}
Send-MailMessage @Message
Write-Output "Report emailed to $MailTo."
