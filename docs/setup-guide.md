# Setup guide

This guide builds the lab from an empty subscription, explains every configuration that makes the private path
work, and maps each lab component to its counterpart in a production environment with ExpressRoute.

## Prerequisites

| Item | Detail |
|---|---|
| Azure permissions | Contributor on the subscription (the scripts create one resource group, `<prefix>-rg`) |
| Resource providers | `Microsoft.Network`, `Microsoft.Compute`, `Microsoft.HybridCompute`, `Microsoft.GuestConfiguration`, `Microsoft.AzureArcData`, `Microsoft.OperationalInsights` registered |
| Workstation | PowerShell 7, Azure CLI 2.60 or later, signed in with `az login` to the target subscription |
| Azure CLI extensions | `virtual-wan`, `azure-firewall`, `ip-group`, `dns-resolver`, `connectedmachine`. `New-LabInfrastructure.ps1` installs any that are missing; dynamic install on first use doesn't work in a non-interactive shell |
| VM capacity | One VM with nested virtualization support, 8 vCPU and 32 GB or more. The script tries `Standard_D8s_v5`, `Standard_D8as_v5`, `Standard_D8s_v6` and `Standard_E8s_v5` in this order |
| Optional | Python 3 and Inkscape to regenerate the diagrams (`python docs/img/build_diagrams.py`) |

The lab doesn't need any public IP address assigned by the user. Azure Firewall in a Virtual WAN hub allocates its
own public address for egress, managed by the platform.

## Address plan

| Network | Prefix | Content |
|---|---|---|
| Hub `arcpx-hub` | 10.100.0.0/23 | Azure Firewall, private IP 10.100.0.132 in the lab deployment |
| Services spoke `arcpx-svc-vnet` | 10.101.0.0/24 | Subnet `private-endpoints` 10.101.0.0/27 (Arc private endpoint), subnet `dns-inbound` 10.101.0.32/28 (resolver inbound endpoint 10.101.0.36) |
| Edge spoke `arcpx-edge-vnet` | 10.102.0.0/24 | Subnet `edge` 10.102.0.0/27, Hyper-V host 10.102.0.4 |
| On-premises (simulated) | 172.16.10.0/24 | Gateway 172.16.10.1 (host), `DNS01` 172.16.10.10, `SQL01` 172.16.10.20 |

The on-premises servers have routes only to 10.100.0.0/23 and 10.101.0.0/24. A production site uses the prefixes
of its own hub and spokes.

## Step 1: Azure resources

```powershell
.\scripts\New-LabInfrastructure.ps1 -Location swedencentral
```

The script is idempotent and runs nine steps:

| Step | Resources |
|---|---|
| 1 | Resource group `arcpx-rg`, Log Analytics workspace `arcpx-law` |
| 2 | Services spoke and edge spoke, NSG `arcpx-edge-nsg` on the edge subnet |
| 3 | Private DNS zones `privatelink.his.arc.azure.com` and `privatelink.guestconfiguration.azure.com` linked to the services spoke; DNS Private Resolver `arcpx-dnsresolver` with inbound endpoint 10.101.0.36 |
| 4 | Azure Arc private link scope `arcpx-pls` (public network access **Disabled**); private endpoint `arcpx-arc-pe` (group `hybridcompute`) with a DNS zone group for both zones |
| 5 | Hyper-V host `arcpx-host`: Windows Server 2022, Trusted Launch, IP forwarding enabled on the NIC, 256 GB data disk |
| 6 | Virtual WAN `arcpx-vwan` (Standard) and hub `arcpx-hub` |
| 7 | IP group `arcpx-onprem-servers` (172.16.10.0/24); firewall policy `arcpx-fwpolicy` (Standard) with explicit proxy on port 8443, application and network rules |
| 8 | Azure Firewall `arcpx-fw` (SKU `AZFW_Hub`, tier Standard) in the hub; diagnostic setting `to-law` to the workspace in resource-specific tables |
| 9 | Hub connections `svc` and `edge`; static route `onprem` 172.16.10.0/24 → 10.102.0.4 on the `edge` connection; routing intent with a private traffic policy |

The script writes `private/arcpx/deployment.json` (configuration used by the other scripts) and
`private/arcpx/host-admin.clixml` (host credential, readable only by the current Windows user). Hub and firewall
provisioning take 30 to 45 minutes.

## Step 2: simulated on-premises site

Each phase runs on the Hyper-V host through a managed Run Command, so the workstation needs only Azure Resource
Manager access. The host manages the guests with PowerShell Direct, which works without any guest network.

```powershell
.\scripts\Invoke-HostPhase.ps1 -Phase HyperV     # installs Hyper-V; the host restarts
Start-Sleep 120
'Network','Media','BaseImage','Guests','Dns','Sql' | ForEach-Object { .\scripts\Invoke-HostPhase.ps1 -Phase $_ }
```

| Phase | Result |
|---|---|
| `HyperV` | Hyper-V role and management tools on the host |
| `Network` | Data disk F:, internal switch `onprem` with 172.16.10.1/24 on the host, IPv4 forwarding between the switch and the Azure NIC. No NAT: the on-premises addresses reach Azure unchanged |
| `Media` | Windows Server 2022 evaluation ISO, SQL Server 2022 Developer ISO, Connected Machine agent MSI, downloaded on the host |
| `BaseImage` | Base VHDX applied from the Windows Server 2022 Datacenter (Desktop Experience) image; the guests finish setup from an unattend file |
| `Guests` | `DNS01` and `SQL01` as differencing disks. Each guest gets a static IP, **no default gateway**, routes to 10.100.0.0/23 and 10.101.0.0/24 through 172.16.10.1, and DNS server 172.16.10.10 |
| `Dns` | DNS role on `DNS01`, root hints and forwarders removed, conditional forwarders to the resolver (see [On-premises DNS](#on-premises-dns)) |
| `Sql` | SQL Server 2022 Developer, default instance `MSSQLSERVER`, on `SQL01` |

The guest administrator password is generated on first use and stored in `private/arcpx/guest-admin.clixml`.

## Step 3: isolate the edge

```powershell
.\scripts\Set-EdgeIsolation.ps1 -State On
```

This adds the rule `deny-internet-outbound` (priority 4000, destination service tag `Internet`) to
`arcpx-edge-nsg`. From this point nothing in the simulated site can reach a public address: the guests have no
route to it, and the host that routes for them is blocked by the NSG. `-State Off` removes the rule, for example
to download new media.

## Step 4: onboard SQL01 to Azure Arc

```powershell
.\scripts\Invoke-HostPhase.ps1 -Phase Arc
```

The phase installs the Connected Machine agent on `SQL01` and runs, inside the guest:

```powershell
azcmagent config set proxy.url http://10.100.0.132:8443
azcmagent config set proxy.bypass Arc
azcmagent connect --access-token <token> --subscription-id <subscription> --resource-group arcpx-rg `
    --tenant-id <tenant> --location swedencentral --cloud AzureCloud `
    --private-link-scope /subscriptions/<subscription>/resourceGroups/arcpx-rg/providers/Microsoft.HybridCompute/privateLinkScopes/arcpx-pls `
    --resource-name SQL01
```

- `proxy.url` sends the agent and its extensions to the firewall explicit proxy.
- `proxy.bypass Arc` sends the Azure Arc service endpoints (`*.his.arc.azure.com`, `*.guestconfiguration.azure.com`)
  directly to their private endpoint addresses, resolved by the on-premises DNS.
- `--private-link-scope` associates the machine with `arcpx-pls`. With public network access disabled on the scope,
  the Arc services accept this machine's traffic only through the private endpoint.
- The lab authenticates with a short-lived Resource Manager token of the signed-in user. In production, use a
  service principal with the *Azure Connected Machine Onboarding* role, or the onboarding script generated by the
  portal with the same proxy and private link scope settings.

After the agent connects, Azure deploys the Azure extension for SQL Server (`WindowsAgent.SqlServer`) automatically
and creates the resource `Microsoft.AzureArcData/sqlServerInstances/SQL01`. Allow 10 to 15 minutes.

## Step 5: test

```powershell
.\scripts\Test-Lab.ps1
```

The script runs the checks inside `SQL01`, reads the Azure resources, queries the firewall logs, prints a report,
and saves it to `private/arcpx/runs/test-<timestamp>.json`. The checks and the lab results are in
[results.md](results.md).

## Step 6: stop, start, delete

```powershell
.\scripts\Set-LabPower.ps1 -State Stop    # deallocates arcpx-host, detaches arcpx-fw from the hub
.\scripts\Set-LabPower.ps1 -State Start   # reattaches the firewall, starts the host (the guests start automatically)
az group delete -n arcpx-rg --yes --no-wait
```

Stopping detaches the firewall from the hub (REST `PUT` of `arcpx-fw` with `properties.virtualHub` set to `null`);
the hub firewall stops billing for deployment hours. The routing intent stays in place and keeps `arcpx-fw` as next
hop; the detach succeeds with it. Starting reattaches the firewall, then reapplies the same routing intent so that
the hub programs the firewall again with its routes. If the firewall private IP changes after a start, the script
prints a warning: update `proxy.url` on `SQL01` with `azcmagent config set proxy.url`.

## Configuration reference

### Azure Firewall policy `arcpx-fwpolicy`

Explicit proxy (firewall policy → **Explicit proxy**, JSON property `properties.explicitProxy`):

| Setting | Value |
|---|---|
| `enableExplicitProxy` | `true` |
| `httpPort` | `8443`. A single HTTP proxy port serves both HTTP and HTTPS destinations (HTTPS through `CONNECT`) |
| PAC file | Not used; the agent proxy is configured explicitly |

Rule collection group `arc-onboarding` (priority 200), application rule collection `allow-arc-public`
(priority 100, Allow). Source for every rule: IP group `arcpx-onprem-servers`. Protocol: HTTPS 443.

| Rule | Target FQDNs | Used by |
|---|---|---|
| `entra-id` | `login.microsoftonline.com`, `*.login.microsoft.com`, `login.windows.net`, `pas.windows.net` | Agent and extension authentication |
| `resource-manager` | `management.azure.com` | Onboarding (resource creation), extension operations |
| `arc-notification` | `guestnotificationservice.azure.com`, `*.guestnotificationservice.azure.com`, `*.servicebus.windows.net` | Notification channel for extension and Run Command requests |
| `arc-sql-data` | `*.swedencentral.arcdataservices.com` | Azure extension for SQL Server: inventory upload, telemetry |

Replace `swedencentral` with the region of the Arc resource. The Arc endpoints covered by the private endpoint
aren't in the list, so a client that tried to reach them through the proxy would be denied.

Rule collection group `onprem-private` (priority 300), network rule collection `allow-onprem-private` (priority
100, Allow). Required because routing intent sends private traffic between the on-premises prefix and the
services spoke through the firewall.

| Rule | Source | Destination | Port |
|---|---|---|---|
| `dns-resolver` | `arcpx-onprem-servers` | 10.101.0.36 | UDP/TCP 53 |
| `arc-private-endpoint` | `arcpx-onprem-servers` | 10.101.0.0/27 | TCP 443 |

### Virtual WAN routing

| Object | Setting |
|---|---|
| Hub connection `edge` (hub → **Virtual network connections** → `edge` → routing configuration) | Static route `onprem`: 172.16.10.0/24, next hop 10.102.0.4. Propagate static routes: enabled (default) |
| Hub `arcpx-hub` → **Routing intent and routing policies** | Private traffic: next hop `arcpx-fw`. Internet traffic: **not set** |

Routing intent is mandatory in this design. Without it, the hub firewall doesn't learn the static route of the edge
connection: the hub effective routes show 172.16.10.0/24, yet the firewall can't send return traffic to the
on-premises clients and the proxy connections time out. A route-table static route that points 172.16.10.0/24 to the
`edge` connection doesn't fix it. With the private traffic policy the firewall receives every hub route, including
the static route to the edge.

Leaving the internet traffic policy unset keeps 0.0.0.0/0 out of the hub routes. The spokes and the on-premises
site never receive a default route from Azure.

### Private endpoint and DNS

The private endpoint `arcpx-arc-pe` publishes these records in the private DNS zones (lab values):

| FQDN | Private IP | Zone |
|---|---|---|
| `gbl.his.arc.azure.com` | 10.101.0.4 | `privatelink.his.arc.azure.com` |
| `sec.his.arc.azure.com` | 10.101.0.5 | `privatelink.his.arc.azure.com` |
| `sweden-ats.his.arc.azure.com` | 10.101.0.6 | `privatelink.his.arc.azure.com` |
| `agentserviceapi.guestconfiguration.azure.com` | 10.101.0.7 | `privatelink.guestconfiguration.azure.com` |
| `swedencentral-gas.guestconfiguration.azure.com` | 10.101.0.8 | `privatelink.guestconfiguration.azure.com` |
| `swedencentral.dp.kubernetesconfiguration.azure.com` | 10.101.0.9 | Used by Arc-enabled Kubernetes only; no zone created |

### On-premises DNS

`DNS01` (Windows DNS Server, **DNS Manager → Conditional Forwarders**):

| Conditional forwarder zone | Master server |
|---|---|
| `his.arc.azure.com` | 10.101.0.36 |
| `guestconfiguration.azure.com` | 10.101.0.36 |
| `privatelink.his.arc.azure.com` | 10.101.0.36 |
| `privatelink.guestconfiguration.azure.com` | 10.101.0.36 |

Root hints and server-level forwarders are removed, so `DNS01` answers no other public name. The servers don't
need to resolve the public endpoints: with an explicit proxy, the client sends the host name in the `CONNECT`
request and the firewall resolves it with Azure DNS.

### Edge NSG `arcpx-edge-nsg`

| Rule | Direction | Priority | Effect |
|---|---|---|---|
| `allow-onprem-to-azure` | Outbound | 100 | 172.16.10.0/24 → 10.100.0.0/23, 10.101.0.0/24 |
| `allow-azure-to-onprem` | Inbound | 100 | 10.100.0.0/23, 10.101.0.0/24 → 172.16.10.0/24 |
| `deny-internet-outbound` | Outbound | 4000 | Any → `Internet` (added by `Set-EdgeIsolation.ps1 -State On`) |

## Mapping to production

| Lab | Production |
|---|---|
| Hyper-V host, static route on the `edge` connection | ExpressRoute circuit and gateway in the hub. The on-premises prefixes arrive through BGP; with routing intent they're programmed on the firewall in the same way |
| `Set-EdgeIsolation.ps1` | The site has no internet breakout and receives no 0.0.0.0/0 from Azure (routing intent without an internet traffic policy) |
| `DNS01` conditional forwarders | Conditional forwarders on the corporate DNS servers to the DNS Private Resolver inbound endpoint |
| IP group 172.16.10.0/24 | IP groups with the actual subnets of the Arc-enabled servers |
| `proxy.url` and `proxy.bypass Arc` on each server | Same settings, through the onboarding script, Group Policy, or `azcmagent config set` |
| Allow list in `arc-onboarding` | Same list, plus the endpoints of any other feature in use (for example Azure Monitor Agent, Microsoft Defender for Endpoint, Windows Update, Azure Update Manager), each with its private endpoint where one exists |

Other private endpoints, for example Azure Monitor Private Link Scope for the Azure Monitor Agent, follow the same
pattern: private DNS zone, conditional forwarder on-premises, network rule on the firewall, and the corresponding
host names excluded from the proxy.
