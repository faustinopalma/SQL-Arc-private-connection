[CmdletBinding()]
param(
    [ValidatePattern('^[a-z][a-z0-9]{2,9}$')][string]$Prefix = 'arcpx',
    [Parameter(Mandatory)]
    [ValidateSet('HyperV', 'Network', 'Media', 'BaseImage', 'Guests', 'Dns', 'Sql', 'Arc', 'Test', 'Status', 'Exec')]
    [string]$Phase,
    # Extra non-secret values for the phase, merged into the configuration object.
    [hashtable]$Data = @{},
    [ValidateRange(5, 180)][int]$TimeoutMinutes = 90
)

# Runs one phase of HostPhases.ps1 on the Hyper-V host through a managed Run Command (as SYSTEM).
# The host drives the guests with PowerShell Direct, so the workstation that runs this script needs
# only Azure Resource Manager access.
$ErrorActionPreference = 'Stop'
$private = Join-Path (Split-Path $PSScriptRoot) "private\$Prefix"
$config = Get-Content -Raw (Join-Path $private 'deployment.json') | ConvertFrom-Json
$credentialFile = Join-Path $private 'guest-admin.clixml'
if (!(Test-Path $credentialFile)) {
    $pw = ConvertTo-SecureString ('Gx5-' + [guid]::NewGuid().ToString('N')) -AsPlainText -Force
    [pscredential]::new('Administrator', $pw) | Export-Clixml $credentialFile
}
$secrets = @{ admin = (Import-Clixml $credentialFile).GetNetworkCredential().Password }
if ($Phase -eq 'Arc') {
    # Short-lived Resource Manager token used once by azcmagent connect.
    $secrets.armToken = az account get-access-token --subscription $config.subscription --query accessToken -o tsv
    if ($LASTEXITCODE -ne 0 -or !$secrets.armToken) { throw 'Could not obtain a Resource Manager token.' }
}
foreach ($k in $Data.Keys) { $config | Add-Member -NotePropertyName $k -NotePropertyValue $Data[$k] -Force }

function ConvertTo-Base64([string]$Text) { [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Text)) }
$configText = ConvertTo-Base64 ($config | ConvertTo-Json -Depth 6 -Compress)
$code = ConvertTo-Base64 (Get-Content -Raw (Join-Path $PSScriptRoot 'HostPhases.ps1'))
$payload = @"
param([string]`$Secrets)
`$ErrorActionPreference = 'Stop'
`$ProgressPreference = 'SilentlyContinue'
try {
    `$cfg = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$configText')) | ConvertFrom-Json
    `$sec = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(`$Secrets)) | ConvertFrom-Json
    & ([scriptblock]::Create([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$code')))) '$Phase' `$cfg `$sec 2>&1 | Out-String -Width 220
    'LAB_PHASE_OK'
} catch {
    'LAB_PHASE_ERROR: ' + `$_.Exception.GetBaseException().Message + ' @ ' + `$_.InvocationInfo.PositionMessage
    exit 1
}
"@

function Get-ArmHeaders {
    $token = az account get-access-token --subscription $config.subscription --query accessToken -o tsv
    if ($LASTEXITCODE -ne 0 -or !$token) { throw 'Could not obtain a Resource Manager token.' }
    @{ Authorization = "Bearer $token" }
}
$headers = Get-ArmHeaders
$tokenClock = [Diagnostics.Stopwatch]::StartNew()
$uri = "https://management.azure.com/subscriptions/$($config.subscription)/resourceGroups/$($config.resourceGroup)/providers/Microsoft.Compute/virtualMachines/$($config.host)/runCommands/lab$Phase`?api-version=2024-07-01"
# A managed Run Command is a Resource Manager resource: the nonce forces a new execution of an identical body.
$requestedUtc = [DateTime]::UtcNow
$body = @{
    location   = $config.location
    properties = @{
        source              = @{ script = "# run $([guid]::NewGuid())`n$payload" }
        protectedParameters = @(@{ name = 'Secrets'; value = (ConvertTo-Base64 ($secrets | ConvertTo-Json -Compress)) })
        asyncExecution      = $true
        timeoutInSeconds    = $TimeoutMinutes * 60
    }
} | ConvertTo-Json -Depth 6
$null = Invoke-RestMethod $uri -Method Put -Headers $headers -ContentType 'application/json' -Body $body
$deadline = [DateTime]::UtcNow.AddMinutes($TimeoutMinutes + 3)
do {
    Start-Sleep -Seconds 10
    if ($tokenClock.Elapsed.TotalMinutes -gt 5) { $headers = Get-ArmHeaders; $tokenClock.Restart() }
    $result = try { Invoke-RestMethod "$uri&`$expand=instanceView" -Headers $headers } catch {
        # The resource can be briefly invisible right after the PUT.
        if ($_.Exception.Response.StatusCode.value__ -eq 404) { continue } else { throw }
    }
    $view = $result.properties.instanceView
    if ($view.executionState -in 'Succeeded', 'Failed', 'Canceled', 'TimedOut') { break }
    if ($result.properties.provisioningState -eq 'Failed' -and !$view) { throw "Run Command could not provision phase $Phase." }
} while ([DateTime]::UtcNow -lt $deadline)
$logs = Join-Path $private 'runs'
[void](New-Item -ItemType Directory -Force $logs)
$view | ConvertTo-Json -Depth 8 | Set-Content (Join-Path $logs "$Phase-$([DateTime]::UtcNow.ToString('yyyyMMddHHmmss')).json")
if (!$view.startTime -or ([DateTime]$view.startTime).ToUniversalTime() -lt $requestedUtc.AddMinutes(-2)) {
    throw "Phase $Phase returned a previous execution (started $($view.startTime))."
}
$output = ($view.output -replace 'LAB_PHASE_OK', '').Trim()
if ($view.executionState -ne 'Succeeded' -or $view.output -notmatch 'LAB_PHASE_OK') {
    $output
    if ($view.error) { $view.error }
    throw "Phase $Phase failed ($($view.executionState))."
}
$output
