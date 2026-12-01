[CmdletBinding()]
param(
    [ValidatePattern('^[a-z][a-z0-9]{2,9}$')][string]$Prefix = 'arcpx',
    [Parameter(Mandatory)][ValidateSet('Stop', 'Start')][string]$State
)

# Stops or starts the billable compute of the lab: the Hyper-V host VM (deallocated) and the Azure Firewall in the
# hub (deallocated by detaching it from the hub, then reattached on start). The hub, the DNS Private Resolver, the
# private endpoint and the Log Analytics workspace keep running and keep billing until the resource group is deleted.
$ErrorActionPreference = 'Stop'
$config = Get-Content -Raw (Join-Path (Split-Path $PSScriptRoot) "private\$Prefix\deployment.json") | ConvertFrom-Json
$rg = @('-g', $config.resourceGroup, '--subscription', $config.subscription)
$fwUri = "https://management.azure.com$($config.firewallId)?api-version=2024-05-01"
$hubId = "/subscriptions/$($config.subscription)/resourceGroups/$($config.resourceGroup)/providers/Microsoft.Network/virtualHubs/$Prefix-hub"

function Set-HubFirewall([string]$VirtualHubId) {
    # REST equivalent of the Az.Network Deallocate()/Allocate() methods for a hub firewall (SKU AZFW_Hub).
    $fw = az rest --method get --url $fwUri | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0) { throw 'Could not read the firewall.' }
    $current = if ($fw.properties.virtualHub) { $fw.properties.virtualHub.id } else { '' }
    if ($current -eq $VirtualHubId) { return 'unchanged' }
    $fw.properties.virtualHub = if ($VirtualHubId) { @{ id = $VirtualHubId } } else { $null }
    $body = Join-Path ([IO.Path]::GetTempPath()) "$Prefix-fw.json"
    $fw | ConvertTo-Json -Depth 20 | Set-Content $body -Encoding utf8
    try {
        az rest --method put --url $fwUri --body "@$body" -o none --only-show-errors
        if ($LASTEXITCODE -ne 0) { throw 'Firewall update failed.' }
    } finally { Remove-Item $body -ErrorAction SilentlyContinue }
    do {
        Start-Sleep -Seconds 30
        $p = az rest --method get --url $fwUri --query properties.provisioningState -o tsv
    } while ($p -notin 'Succeeded', 'Failed')
    $p
}

if ($State -eq 'Stop') {
    az vm deallocate @rg -n $config.host -o none --only-show-errors
    if ($LASTEXITCODE -ne 0) { throw 'VM deallocation failed.' }
    Write-Host "Host VM $($config.host) deallocated."
    Write-Host "Firewall detached from the hub: $(Set-HubFirewall '')"
} else {
    Write-Host "Firewall attached to the hub: $(Set-HubFirewall $hubId)"
    # The routing intent stays in place while the firewall is detached. Reapplying it after the attach makes the
    # hub program the firewall again with the hub routes, including the static route to the on-premises prefix.
    $intentUri = "https://management.azure.com$hubId/routingIntent/default?api-version=2024-05-01"
    $intent = az rest --method get --url $intentUri | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0) { throw 'Could not read the routing intent.' }
    $body = Join-Path ([IO.Path]::GetTempPath()) "$Prefix-intent.json"
    @{ properties = @{ routingPolicies = $intent.properties.routingPolicies } } | ConvertTo-Json -Depth 6 | Set-Content $body -Encoding ascii
    try {
        az rest --method put --url $intentUri --body "@$body" -o none --only-show-errors
        if ($LASTEXITCODE -ne 0) { throw 'Routing intent update failed.' }
    } finally { Remove-Item $body -ErrorAction SilentlyContinue }
    do {
        Start-Sleep -Seconds 30
        $p = az rest --method get --url $intentUri --query properties.provisioningState -o tsv
    } while ($p -notin 'Succeeded', 'Failed')
    Write-Host "Routing intent reapplied: $p"
    az vm start @rg -n $config.host -o none --only-show-errors
    if ($LASTEXITCODE -ne 0) { throw 'VM start failed.' }
    $ip = az rest --method get --url $fwUri --query properties.hubIPAddresses.privateIPAddress -o tsv
    Write-Host "Host VM $($config.host) running. Firewall private IP $ip (proxy port $($config.proxyPort))."
    if ($ip -and $ip -ne $config.firewallIp) { Write-Warning "The firewall private IP changed from $($config.firewallIp): update proxy.url on SQL01." }
}
az vm show @rg -n $config.host -d --query powerState -o tsv
az rest --method get --url $fwUri --query "properties.[provisioningState, virtualHub.id]" -o tsv
