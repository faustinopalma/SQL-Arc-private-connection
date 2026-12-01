[CmdletBinding()]
param(
    [ValidatePattern('^[a-z][a-z0-9]{2,9}$')][string]$Prefix = 'arcpx',
    [string]$Location = 'swedencentral',
    # Candidate sizes, tried in order until one has capacity. All support nested virtualization.
    [string[]]$VmSize = @('Standard_D8s_v5', 'Standard_D8as_v5', 'Standard_D8s_v6', 'Standard_E8s_v5'),
    [ValidateRange(128,1024)][int]$DataDiskGb = 256
)

# Builds the Azure side of the lab: a Virtual WAN hub with Azure Firewall (explicit proxy), a services
# spoke with the Azure Arc private endpoint and the DNS Private Resolver, and an edge spoke with the
# Hyper-V host that simulates the on-premises site and its private link to Azure.
$ErrorActionPreference = 'Stop'
function Invoke-AzCli {
    $out = & az @args --only-show-errors
    if ($LASTEXITCODE -ne 0) { throw "Azure CLI failed: az $($args[0..3] -join ' ')" }
    $out
}
function Test-AzResource([string]$Id) { [bool](az resource show --ids $Id --query id -o tsv 2>$null) }

$repo = Split-Path $PSScriptRoot
$private = Join-Path $repo "private\$Prefix"
[void](New-Item -ItemType Directory -Force $private)
$tmp = Join-Path $private 'tmp'
[void](New-Item -ItemType Directory -Force $tmp)

$installed = @(az extension list --query '[].name' -o tsv)
foreach ($ext in 'virtual-wan', 'azure-firewall', 'ip-group', 'dns-resolver', 'connectedmachine') {
    if ($installed -notcontains $ext) { Invoke-AzCli extension add --name $ext -o none }
}

$subscription = Invoke-AzCli account show --query id -o tsv
$tenant = Invoke-AzCli account show --query tenantId -o tsv
$group = "$Prefix-rg"
$rg = @('-g', $group, '--subscription', $subscription)
$rgId = "/subscriptions/$subscription/resourceGroups/$group"

# Address plan
$net = [ordered]@{
    hub = '10.100.0.0/23'
    svc = '10.101.0.0/24'; svcPe = '10.101.0.0/27'; svcDns = '10.101.0.32/28'; resolverIp = '10.101.0.36'
    edge = '10.102.0.0/24'; edgeSubnet = '10.102.0.0/27'; hostIp = '10.102.0.4'
    onprem = '172.16.10.0/24'; onpremGateway = '172.16.10.1'; dnsServer = '172.16.10.10'; sqlServer = '172.16.10.20'
}
$proxyPort = 8443

$credentialFile = Join-Path $private 'host-admin.clixml'
if (!(Test-Path $credentialFile)) {
    $pw = ConvertTo-SecureString ('Hx7-' + [guid]::NewGuid().ToString('N')) -AsPlainText -Force
    [pscredential]::new('labadmin', $pw) | Export-Clixml $credentialFile
}
$hostCredential = Import-Clixml $credentialFile

Write-Host '1/9 Resource group and Log Analytics workspace'
Invoke-AzCli group create -n $group -l $Location --subscription $subscription --tags purpose=arc-private-path-lab -o none
$lawId = "$rgId/providers/Microsoft.OperationalInsights/workspaces/$Prefix-law"
if (!(Test-AzResource $lawId)) {
    Invoke-AzCli monitor log-analytics workspace create @rg -n "$Prefix-law" -l $Location --retention-time 30 -o none
}

Write-Host '2/9 Spoke virtual networks'
$svcVnetId = "$rgId/providers/Microsoft.Network/virtualNetworks/$Prefix-svc-vnet"
$edgeVnetId = "$rgId/providers/Microsoft.Network/virtualNetworks/$Prefix-edge-vnet"
if (!(Test-AzResource $svcVnetId)) {
    Invoke-AzCli network vnet create @rg -n "$Prefix-svc-vnet" -l $Location --address-prefixes $net.svc `
        --subnet-name private-endpoints --subnet-prefixes $net.svcPe -o none
}
Invoke-AzCli network vnet subnet update @rg --vnet-name "$Prefix-svc-vnet" -n private-endpoints --default-outbound-access false -o none
if (!(az network vnet subnet show @rg --vnet-name "$Prefix-svc-vnet" -n dns-inbound --query id -o tsv 2>$null)) {
    Invoke-AzCli network vnet subnet create @rg --vnet-name "$Prefix-svc-vnet" -n dns-inbound --address-prefixes $net.svcDns `
        --delegations Microsoft.Network/dnsResolvers --default-outbound-access false -o none
}
if (!(Test-AzResource "$rgId/providers/Microsoft.Network/networkSecurityGroups/$Prefix-edge-nsg")) {
    Invoke-AzCli network nsg create @rg -n "$Prefix-edge-nsg" -l $Location -o none
}
# The on-premises prefix isn't part of the VirtualNetwork service tag, so the routed flows need explicit rules.
Invoke-AzCli network nsg rule create @rg --nsg-name "$Prefix-edge-nsg" -n allow-onprem-to-azure --priority 100 --direction Outbound `
    --access Allow --protocol '*' --source-address-prefixes $net.onprem --destination-address-prefixes $net.hub $net.svc --destination-port-ranges '*' -o none
Invoke-AzCli network nsg rule create @rg --nsg-name "$Prefix-edge-nsg" -n allow-azure-to-onprem --priority 100 --direction Inbound `
    --access Allow --protocol '*' --source-address-prefixes $net.hub $net.svc --destination-address-prefixes $net.onprem --destination-port-ranges '*' -o none
if (!(Test-AzResource $edgeVnetId)) {
    Invoke-AzCli network vnet create @rg -n "$Prefix-edge-vnet" -l $Location --address-prefixes $net.edge `
        --subnet-name edge --subnet-prefixes $net.edgeSubnet -o none
}
# The host downloads installation media during the build; Set-EdgeIsolation.ps1 removes internet access afterwards.
Invoke-AzCli network vnet subnet update @rg --vnet-name "$Prefix-edge-vnet" -n edge --default-outbound-access true `
    --network-security-group "$Prefix-edge-nsg" -o none

Write-Host '3/9 Private DNS zones and DNS Private Resolver'
$zones = 'privatelink.his.arc.azure.com', 'privatelink.guestconfiguration.azure.com'
foreach ($z in $zones) {
    if (!(Test-AzResource "$rgId/providers/Microsoft.Network/privateDnsZones/$z")) {
        Invoke-AzCli network private-dns zone create @rg -n $z -o none
    }
    if (!(az network private-dns link vnet show @rg --zone-name $z -n svc-link --query id -o tsv 2>$null)) {
        Invoke-AzCli network private-dns link vnet create @rg --zone-name $z -n svc-link --virtual-network $svcVnetId --registration-enabled false -o none
    }
}
if (!(az dns-resolver show @rg -n "$Prefix-dnsresolver" --query id -o tsv 2>$null)) {
    Invoke-AzCli dns-resolver create @rg -n "$Prefix-dnsresolver" -l $Location --id $svcVnetId -o none
}
if (!(az dns-resolver inbound-endpoint show @rg --dns-resolver-name "$Prefix-dnsresolver" -n inbound --query id -o tsv 2>$null)) {
    $ipc = Join-Path $tmp 'inbound.json'
    ConvertTo-Json -Compress @(@{ 'private-ip-address' = $net.resolverIp; 'private-ip-allocation-method' = 'Static'; id = "$svcVnetId/subnets/dns-inbound" }) |
        Set-Content $ipc -Encoding ascii
    Invoke-AzCli dns-resolver inbound-endpoint create @rg --dns-resolver-name "$Prefix-dnsresolver" -n inbound -l $Location --ip-configurations "@$ipc" -o none
}

Write-Host '4/9 Azure Arc private link scope and private endpoint'
$plsId = "$rgId/providers/Microsoft.HybridCompute/privateLinkScopes/$Prefix-pls"
if (!(Test-AzResource $plsId)) {
    Invoke-AzCli connectedmachine private-link-scope create @rg --location $Location --scope-name "$Prefix-pls" --public-network-access Disabled -o none
}
if (!(az network private-endpoint show @rg -n "$Prefix-arc-pe" --query id -o tsv 2>$null)) {
    Invoke-AzCli network private-endpoint create @rg -n "$Prefix-arc-pe" -l $Location --vnet-name "$Prefix-svc-vnet" --subnet private-endpoints `
        --private-connection-resource-id $plsId --group-id hybridcompute --connection-name "$Prefix-arc-pe-conn" -o none
    $first = $true
    foreach ($z in $zones) {
        $verb = if ($first) { 'create' } else { 'add' }
        Invoke-AzCli network private-endpoint dns-zone-group $verb @rg --endpoint-name "$Prefix-arc-pe" -n arc-zones `
            --zone-name ($z -replace '\.', '-') --private-dns-zone "$rgId/providers/Microsoft.Network/privateDnsZones/$z" -o none
        $first = $false
    }
}

Write-Host '5/9 Hyper-V host'
$hostName = "$Prefix-host"
if (!(az vm show @rg -n $hostName --query id -o tsv 2>$null)) {
    if (!(az network nic show @rg -n "$hostName-nic" --query id -o tsv 2>$null)) {
        Invoke-AzCli network nic create @rg -n "$hostName-nic" -l $Location --vnet-name "$Prefix-edge-vnet" --subnet edge `
            --private-ip-address $net.hostIp --ip-forwarding true -o none
    }
    $created = $false
    foreach ($size in $VmSize) {
        az vm create @rg -n $hostName -l $Location --size $size `
            --image MicrosoftWindowsServer:WindowsServer:2022-datacenter-g2:latest --nics "$hostName-nic" `
            --os-disk-size-gb 256 --storage-sku Premium_LRS --security-type TrustedLaunch `
            --data-disk-sizes-gb $DataDiskGb --data-disk-caching ReadOnly `
            --admin-username $hostCredential.UserName --admin-password $hostCredential.GetNetworkCredential().Password -o none --only-show-errors 2>$null
        if ($LASTEXITCODE -eq 0) { $created = $true; Write-Host "  host size: $size"; break }
        Write-Host "  $size not available, trying the next size"
    }
    if (!$created) { throw "None of the sizes $($VmSize -join ', ') could be deployed in $Location." }
}

Write-Host '6/9 Virtual WAN and hub'
if (!(Test-AzResource "$rgId/providers/Microsoft.Network/virtualWans/$Prefix-vwan")) {
    Invoke-AzCli network vwan create @rg -n "$Prefix-vwan" -l $Location --type Standard -o none
}
if (!(Test-AzResource "$rgId/providers/Microsoft.Network/virtualHubs/$Prefix-hub")) {
    Invoke-AzCli network vhub create @rg -n "$Prefix-hub" -l $Location --vwan "$Prefix-vwan" --address-prefix $net.hub --sku Standard -o none
}
do {
    $state = Invoke-AzCli network vhub show @rg -n "$Prefix-hub" --query routingState -o tsv
    if ($state -ne 'Provisioned') { Write-Host "  hub routing state: $state"; Start-Sleep 60 }
} while ($state -ne 'Provisioned')

Write-Host '7/9 Firewall policy: explicit proxy and application rules'
$ipGroup = "$rgId/providers/Microsoft.Network/ipGroups/$Prefix-onprem-servers"
if (!(Test-AzResource $ipGroup)) {
    Invoke-AzCli network ip-group create @rg -n "$Prefix-onprem-servers" -l $Location --ip-addresses $net.onprem -o none
}
if (!(Test-AzResource "$rgId/providers/Microsoft.Network/firewallPolicies/$Prefix-fwpolicy")) {
    Invoke-AzCli network firewall policy create @rg -n "$Prefix-fwpolicy" -l $Location --sku Standard `
        --explicit-proxy enable-explicit-proxy=true http-port=$proxyPort -o none
}
$rcg = 'arc-onboarding'
if (!(az network firewall policy rule-collection-group show @rg --policy-name "$Prefix-fwpolicy" -n $rcg --query id -o tsv 2>$null)) {
    Invoke-AzCli network firewall policy rule-collection-group create @rg --policy-name "$Prefix-fwpolicy" -n $rcg --priority 200 -o none
}
# Public endpoints that have no private endpoint: Entra ID, Resource Manager, the Arc notification service
# and the data service of the Azure extension for SQL Server. Arc endpoints with a private endpoint aren't listed.
$rules = [ordered]@{
    'entra-id'          = @('login.microsoftonline.com', '*.login.microsoft.com', 'login.windows.net', 'pas.windows.net')
    'resource-manager'  = @('management.azure.com')
    'arc-notification'  = @('guestnotificationservice.azure.com', '*.guestnotificationservice.azure.com', '*.servicebus.windows.net')
    'arc-sql-data'      = @("*.$Location.arcdataservices.com")
}
$existing = @(az network firewall policy rule-collection-group show @rg --policy-name "$Prefix-fwpolicy" -n $rcg `
    --query "ruleCollections[?name=='allow-arc-public'].rules[].name" -o tsv 2>$null)
$first = $true
foreach ($r in $rules.Keys) {
    if ($existing -contains $r) { $first = $false; continue }
    if ($first -and !$existing) {
        Invoke-AzCli network firewall policy rule-collection-group collection add-filter-collection @rg --policy-name "$Prefix-fwpolicy" `
            --rcg-name $rcg -n allow-arc-public --collection-priority 100 --action Allow --rule-type ApplicationRule `
            --rule-name $r --source-ip-groups $ipGroup --target-fqdns $rules[$r] --protocols Https=443 -o none
    } else {
        Invoke-AzCli network firewall policy rule-collection-group collection rule add @rg --policy-name "$Prefix-fwpolicy" `
            --rcg-name $rcg --collection-name allow-arc-public --name $r --rule-type ApplicationRule `
            --source-ip-groups $ipGroup --target-fqdns $rules[$r] --protocols Https=443 -o none
    }
    $first = $false
}
# With routing intent, private traffic between the on-premises prefix and the services spoke crosses the firewall:
# DNS queries to the resolver inbound endpoint and HTTPS to the Azure Arc private endpoint.
$rcgNet = 'onprem-private'
if (!(az network firewall policy rule-collection-group show @rg --policy-name "$Prefix-fwpolicy" -n $rcgNet --query id -o tsv 2>$null)) {
    Invoke-AzCli network firewall policy rule-collection-group create @rg --policy-name "$Prefix-fwpolicy" -n $rcgNet --priority 300 -o none
    Invoke-AzCli network firewall policy rule-collection-group collection add-filter-collection @rg --policy-name "$Prefix-fwpolicy" `
        --rcg-name $rcgNet -n allow-onprem-private --collection-priority 100 --action Allow --rule-type NetworkRule `
        --rule-name dns-resolver --source-ip-groups $ipGroup --destination-addresses $net.resolverIp --destination-ports 53 --ip-protocols UDP TCP -o none
    Invoke-AzCli network firewall policy rule-collection-group collection rule add @rg --policy-name "$Prefix-fwpolicy" `
        --rcg-name $rcgNet --collection-name allow-onprem-private --name arc-private-endpoint --rule-type NetworkRule `
        --source-ip-groups $ipGroup --destination-addresses $net.svcPe --destination-ports 443 --ip-protocols TCP -o none
}

Write-Host '8/9 Azure Firewall in the hub'
$fwId = "$rgId/providers/Microsoft.Network/azureFirewalls/$Prefix-fw"
if (!(Test-AzResource $fwId)) {
    Invoke-AzCli network firewall create @rg -n "$Prefix-fw" -l $Location --sku AZFW_Hub --tier Standard `
        --vhub "$Prefix-hub" --public-ip-count 1 --firewall-policy "$Prefix-fwpolicy" -o none
}
$firewallIp = Invoke-AzCli network firewall show @rg -n "$Prefix-fw" --query hubIPAddresses.privateIPAddress -o tsv
$logs = Join-Path $tmp 'fw-logs.json'
'[{"categoryGroup":"allLogs","enabled":true}]' | Set-Content $logs -Encoding ascii
Invoke-AzCli monitor diagnostic-settings create --resource $fwId -n to-law --workspace $lawId `
    --export-to-resource-specific true --logs "@$logs" -o none

Write-Host '9/9 Hub connections, on-premises route and routing intent'
if (!(az network vhub connection show @rg --vhub-name "$Prefix-hub" -n svc --query id -o tsv 2>$null)) {
    Invoke-AzCli network vhub connection create @rg --vhub-name "$Prefix-hub" -n svc --remote-vnet $svcVnetId -o none
}
# The on-premises prefix is reachable through the Hyper-V host, which plays the ExpressRoute edge.
if (!(az network vhub connection show @rg --vhub-name "$Prefix-hub" -n edge --query id -o tsv 2>$null)) {
    Invoke-AzCli network vhub connection create @rg --vhub-name "$Prefix-hub" -n edge --remote-vnet $edgeVnetId `
        --route-name onprem --address-prefixes $net.onprem --next-hop $net.hostIp -o none
}
# Routing intent for private traffic programs the firewall with every hub route, including the propagated static
# route to the on-premises prefix. Without it the firewall can't answer clients behind the edge.
# No internet traffic policy is set, so no 0.0.0.0/0 route is advertised to the spokes.
$intentUri = "https://management.azure.com$rgId/providers/Microsoft.Network/virtualHubs/$Prefix-hub/routingIntent/default?api-version=2024-05-01"
$intent = Join-Path $tmp 'intent.json'
@{ properties = @{ routingPolicies = @(@{ name = 'PrivateTraffic'; destinations = @('PrivateTraffic'); nextHop = $fwId }) } } |
    ConvertTo-Json -Depth 5 | Set-Content $intent -Encoding ascii
Invoke-AzCli rest --method put --url $intentUri --body "@$intent" -o none
do {
    Start-Sleep 30
    $state = Invoke-AzCli rest --method get --url $intentUri --query properties.provisioningState -o tsv
} while ($state -notin 'Succeeded', 'Failed')
if ($state -ne 'Succeeded') { throw 'Routing intent provisioning failed.' }

$config = [ordered]@{
    subscription = $subscription; tenant = $tenant; location = $Location; resourceGroup = $group; prefix = $Prefix
    host = $hostName; hostUser = $hostCredential.UserName; firewallIp = $firewallIp; proxyPort = $proxyPort
    privateLinkScopeId = $plsId; workspaceId = $lawId; firewallId = $fwId
}
foreach ($k in $net.Keys) { $config[$k] = $net[$k] }
$config | ConvertTo-Json | Set-Content (Join-Path $private 'deployment.json')
Remove-Item $tmp -Recurse -Force
Write-Host "Done. Firewall private IP $firewallIp, proxy http://${firewallIp}:$proxyPort"
