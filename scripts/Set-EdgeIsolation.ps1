[CmdletBinding()]
param(
    [ValidatePattern('^[a-z][a-z0-9]{2,9}$')][string]$Prefix = 'arcpx',
    # On: the edge subnet loses internet access (test state). Off: outbound internet is allowed again (media downloads).
    [Parameter(Mandatory)][ValidateSet('On', 'Off')][string]$State
)

# Controls internet access of the Hyper-V host (the simulated ExpressRoute edge). With isolation on, nothing in the
# lab can reach the internet directly: the only egress towards public endpoints is the Azure Firewall explicit proxy.
$ErrorActionPreference = 'Stop'
$config = Get-Content -Raw (Join-Path (Split-Path $PSScriptRoot) "private\$Prefix\deployment.json") | ConvertFrom-Json
$rg = @('-g', $config.resourceGroup, '--subscription', $config.subscription)
$nsg = "$Prefix-edge-nsg"
if ($State -eq 'On') {
    az network nsg rule create @rg --nsg-name $nsg -n deny-internet-outbound --priority 4000 --direction Outbound --access Deny `
        --protocol '*' --source-address-prefixes '*' --destination-address-prefixes Internet --destination-port-ranges '*' -o none --only-show-errors
} else {
    az network nsg rule delete @rg --nsg-name $nsg -n deny-internet-outbound -o none --only-show-errors
}
if ($LASTEXITCODE -ne 0) { throw 'Azure CLI failed.' }
az network nsg rule list @rg --nsg-name $nsg --query "[].[name,direction,priority,access,destinationAddressPrefix]" -o table
