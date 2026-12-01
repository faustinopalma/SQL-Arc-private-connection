# Azure Arc–enabled SQL Server over private paths only

This lab shows that an on-premises Windows server running SQL Server can be onboarded to Azure Arc, and managed
through the Azure extension for SQL Server, when its network has **no default route (0.0.0.0/0) and no internet
DNS resolution**. Every flow leaves the site on a private connection and reaches Azure as follows:

- **Azure Arc endpoints that support Private Link** (`*.his.arc.azure.com`, `*.guestconfiguration.azure.com`) use a
  private endpoint of an Azure Arc private link scope. Public network access on the scope is disabled.
- **Endpoints without a private endpoint** (Microsoft Entra ID, Azure Resource Manager, the Arc notification
  service, the Arc data service used by the SQL extension) are reached through **Azure Firewall configured as an
  explicit proxy** on a private IP address. The firewall resolves the public names, connects to the Microsoft
  endpoints over the Microsoft network, and allows only the FQDNs in its policy.

![Target architecture](docs/img/architecture.svg)

## Result

The lab was deployed and tested in Sweden Central. SQL01, a server with no default gateway and no public DNS,
connected to Azure Arc through the private link scope; the Azure extension for SQL Server installed and registered
the SQL Server 2022 instance in Azure. Direct connections to public addresses fail on the server, and the firewall
denies every FQDN outside the allow list. Details and raw outputs are in [docs/results.md](docs/results.md).

## How the lab simulates the site

ExpressRoute isn't part of the lab. A Hyper-V host (an Azure VM with nested virtualization) in an edge spoke of a
Virtual WAN hub runs the on-premises servers on an internal switch and routes their prefix, without NAT, to the
Azure address space. The hub learns the on-premises prefix through a static route on the edge connection, as it
would learn it from an ExpressRoute gateway.

![Lab implementation](docs/img/lab-implementation.svg)

| Component | Lab resource | Role |
|---|---|---|
| On-premises servers | `DNS01` 172.16.10.10, `SQL01` 172.16.10.20 (Hyper-V guests) | DNS with conditional forwarders only; SQL Server 2022 with the Connected Machine agent |
| Private connection | Hyper-V host `arcpx-host` 10.102.0.4 + hub connection `edge` with static route 172.16.10.0/24 | Plays the ExpressRoute edge |
| Hub | Virtual WAN hub `arcpx-hub` 10.100.0.0/23, routing intent for private traffic | Routes the on-premises prefix through the firewall |
| Proxy | Azure Firewall `arcpx-fw` (Standard, hub SKU), policy `arcpx-fwpolicy`, explicit proxy on port 8443 | Egress to the public Microsoft endpoints |
| Private Link | Private link scope `arcpx-pls`, private endpoint `arcpx-arc-pe` in `arcpx-svc-vnet` | Arc service endpoints |
| DNS | DNS Private Resolver `arcpx-dnsresolver` (inbound 10.101.0.36), private DNS zones | Resolves the Arc names to the private endpoint |
| Monitoring | Log Analytics workspace `arcpx-law` | Firewall application and network rule logs |

![Traffic flows](docs/img/traffic-flows.svg)

## Repository layout

| Path | Content |
|---|---|
| [scripts/New-LabInfrastructure.ps1](scripts/New-LabInfrastructure.ps1) | Azure resources (idempotent, 9 steps) |
| [scripts/Invoke-HostPhase.ps1](scripts/Invoke-HostPhase.ps1) | Runs one phase of `HostPhases.ps1` on the Hyper-V host through a managed Run Command |
| [scripts/HostPhases.ps1](scripts/HostPhases.ps1) | Host and guest configuration: Hyper-V, routing, media, guests, DNS, SQL Server, Arc onboarding, tests |
| [scripts/Set-EdgeIsolation.ps1](scripts/Set-EdgeIsolation.ps1) | Removes (or restores) internet access of the edge subnet |
| [scripts/Test-Lab.ps1](scripts/Test-Lab.ps1) | Functional tests and firewall log summary |
| [scripts/Set-LabPower.ps1](scripts/Set-LabPower.ps1) | Stops or starts the host VM and the hub firewall |
| [docs/setup-guide.md](docs/setup-guide.md) | Step-by-step build, configuration reference, and mapping to a production environment |
| [docs/results.md](docs/results.md) | Test results, observed endpoints, and findings |
| [docs/img/](docs/img) | Diagrams (SVG, editable in Inkscape) and their generator `build_diagrams.py` |

Generated credentials, the deployment configuration, and run logs are written to `private/`, which git ignores.

## Quick start

Requirements: Azure CLI 2.60 or later, PowerShell 7, Contributor on a subscription, and capacity for one
`Standard_D8s_v5` (or similar) VM in the target region. The full procedure is in
[docs/setup-guide.md](docs/setup-guide.md).

```powershell
.\scripts\New-LabInfrastructure.ps1 -Location swedencentral
'HyperV','Network','Media','BaseImage','Guests','Dns','Sql' | ForEach-Object { .\scripts\Invoke-HostPhase.ps1 -Phase $_ }
.\scripts\Set-EdgeIsolation.ps1 -State On
.\scripts\Invoke-HostPhase.ps1 -Phase Arc
.\scripts\Test-Lab.ps1
.\scripts\Set-LabPower.ps1 -State Stop
```

After `HyperV`, wait about two minutes for the host to restart before running `Network`.

## Cost and cleanup

`Set-LabPower.ps1 -State Stop` deallocates the host VM and the firewall. The Virtual WAN hub, the DNS Private
Resolver, the private endpoint, and the Log Analytics workspace keep billing while they exist. To remove
everything:

```powershell
az group delete -n arcpx-rg --yes --no-wait
```
