[CmdletBinding()]
param(
    [ValidatePattern('^[a-z][a-z0-9]{2,9}$')][string]$Prefix = 'arcpx',
    # Look-back window for the firewall log query.
    [ValidateRange(1, 48)][int]$Hours = 6
)

# Runs the lab tests: the checks inside SQL01 (through the host), the Azure-side state of the Arc resources and a
# summary of the Azure Firewall application rule log for the on-premises prefix. Results go to private\<prefix>\runs.
$ErrorActionPreference = 'Stop'
$private = Join-Path (Split-Path $PSScriptRoot) "private\$Prefix"
$config = Get-Content -Raw (Join-Path $private 'deployment.json') | ConvertFrom-Json
$rg = @('-g', $config.resourceGroup, '--subscription', $config.subscription)
$report = [ordered]@{ timeUtc = [DateTime]::UtcNow.ToString('s') + 'Z' }

# A public address of Resource Manager, used to prove SQL01 has no direct path to it.
$publicIp = (Resolve-DnsName management.azure.com -Type A | Where-Object Type -eq A | Select-Object -First 1).IPAddress
$guest = & (Join-Path $PSScriptRoot 'Invoke-HostPhase.ps1') -Prefix $Prefix -Phase Test -Data @{ publicIp = $publicIp } -TimeoutMinutes 15
$report.sql01 = ($guest | Out-String) | ConvertFrom-Json

$machine = az connectedmachine show @rg -n SQL01 -o json --only-show-errors | ConvertFrom-Json
$report.arcMachine = [ordered]@{
    status = $machine.status; agentVersion = $machine.agentVersion; lastStatusChange = $machine.lastStatusChange
    privateLinkScope = $machine.privateLinkScopeResourceId; osName = $machine.osName
}
$report.arcExtensions = @(az connectedmachine extension list @rg --machine-name SQL01 -o json --only-show-errors | ConvertFrom-Json |
    ForEach-Object { $p = if ($_.properties) { $_.properties } else { $_ }
        [ordered]@{ name = $_.name; state = $p.provisioningState; version = $p.typeHandlerVersion } })
$report.sqlInstances = @(az resource list @rg --resource-type Microsoft.AzureArcData/sqlServerInstances --query '[].id' -o tsv --only-show-errors |
    ForEach-Object { az resource show --ids $_ -o json --only-show-errors | ConvertFrom-Json } | ForEach-Object {
        [ordered]@{ name = $_.name; instance = $_.properties.instanceName; version = $_.properties.version; edition = $_.properties.edition
            status = $_.properties.status; lastInventoryUpload = $_.properties.lastInventoryUploadTime } })
$pls = az resource show --ids $config.privateLinkScopeId -o json --only-show-errors | ConvertFrom-Json
$report.privateLinkScope = [ordered]@{
    publicNetworkAccess = $pls.properties.publicNetworkAccess
    connections = @($pls.properties.privateEndpointConnections | ForEach-Object { $_.properties.privateLinkServiceConnectionState.status })
}
$peNic = az network private-endpoint show @rg -n "$Prefix-arc-pe" --query 'networkInterfaces[0].id' -o tsv --only-show-errors
$report.privateEndpointIps = @(az network nic show --ids $peNic --query 'ipConfigurations[].[privateLinkConnectionProperties.fqdns[0], privateIPAddress]' -o tsv --only-show-errors |
    ForEach-Object { $_ -replace '\t', ' = ' })

$customerId = az monitor log-analytics workspace show --ids $config.workspaceId --query customerId -o tsv --only-show-errors
$kql = @"
AZFWApplicationRule
| where TimeGenerated > ago(${Hours}h) and SourceIp startswith '172.16.10.'
| summarize Requests = count(), Last = max(TimeGenerated) by Fqdn, Action, Rule = coalesce(Rule, '-')
| order by Action asc, Requests desc
"@
$body = Join-Path ([IO.Path]::GetTempPath()) "$Prefix-kql.json"
@{ query = $kql } | ConvertTo-Json | Set-Content $body -Encoding utf8
try {
    $res = az rest --method post --url "https://api.loganalytics.io/v1/workspaces/$customerId/query" --resource https://api.loganalytics.io `
        --body "@$body" -o json --only-show-errors | ConvertFrom-Json
} finally { Remove-Item $body -ErrorAction SilentlyContinue }
$cols = $res.tables[0].columns.name
$report.firewallLog = @(foreach ($row in $res.tables[0].rows) {
    $o = [ordered]@{}; for ($i = 0; $i -lt $cols.Count; $i++) { $o[$cols[$i]] = $row[$i] }; [pscustomobject]$o
})

$runs = Join-Path $private 'runs'
[void](New-Item -ItemType Directory -Force $runs)
$file = Join-Path $runs "test-$([DateTime]::UtcNow.ToString('yyyyMMddHHmmss')).json"
$report | ConvertTo-Json -Depth 8 | Set-Content $file -Encoding utf8
Write-Host "Results: $file"
$report | ConvertTo-Json -Depth 8
