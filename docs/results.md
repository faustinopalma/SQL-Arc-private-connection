# Results

Test run: 2026-12-01, region Sweden Central, Connected Machine agent 1.70.03595.3521, SQL Server 2022 Developer
(16.0.1000.6) on Windows Server 2022. Raw output: `private/arcpx/runs/test-<timestamp>.json`, produced by
[Test-Lab.ps1](../scripts/Test-Lab.ps1).

## Summary

| Requirement | Result |
|---|---|
| The server has no default route | **Met.** `SQL01` routes only 10.100.0.0/23 and 10.101.0.0/24 through 172.16.10.1; no 0.0.0.0/0 route |
| The server can't reach the internet directly | **Met.** A TCP connection to a public address fails immediately with *unreachable network*; public names don't resolve |
| Arc endpoints with Private Link use the private endpoint | **Met.** `*.his.arc.azure.com` and `*.guestconfiguration.azure.com` resolve to 10.101.0.x and bypass the proxy; the private link scope has public access disabled |
| Endpoints without Private Link use Azure Firewall as a proxy | **Met.** Entra ID, Resource Manager, the notification service and the SQL data service are reached through `http://10.100.0.132:8443` and logged as allowed |
| Only allowed endpoints are reachable | **Met.** A request to a non-listed FQDN through the proxy is refused (HTTP 470) |
| The server is onboarded to Azure Arc | **Met.** `SQL01` is *Connected* and associated with `arcpx-pls` |
| SQL Server is managed through Azure Arc | **Met.** The Azure extension for SQL Server is *Succeeded*, the instance `SQL01/MSSQLSERVER` is registered and uploads inventory |

![Traffic flows](img/traffic-flows.svg)

## Network position of the server

Routing table of the `onprem` interface on `SQL01`:

```text
10.100.0.0/23     -> 172.16.10.1
10.101.0.0/24     -> 172.16.10.1
172.16.10.0/24    -> on-link
172.16.10.20/32   -> on-link
172.16.10.255/32  -> on-link
default route: none
```

Name resolution through `DNS01`:

| Name | Answer |
|---|---|
| `gbl.his.arc.azure.com` | 10.101.0.4 |
| `agentserviceapi.guestconfiguration.azure.com` | 10.101.0.7 |
| `swedencentral-gas.guestconfiguration.azure.com` | 10.101.0.8 |
| `management.azure.com` | DNS server failure |
| `login.microsoftonline.com` | DNS server failure |
| `www.bing.com` | DNS server failure |

Direct connection to a public Resource Manager address (4.150.240.10:443): *A socket operation was attempted to an
unreachable network*. Windows rejects the connection before sending a packet, because no route covers the address.

## Requests through the explicit proxy

From `SQL01`, with `Invoke-WebRequest -Proxy http://10.100.0.132:8443`:

| URL | HTTP status | Meaning |
|---|---|---|
| `https://management.azure.com/metadata/endpoints?api-version=2022-09-01` | 200 | Allowed by rule `resource-manager` |
| `https://login.microsoftonline.com/common/discovery/keys` | 200 | Allowed by rule `entra-id` |
| `https://www.bing.com/` | 470 | Refused by the firewall: no rule matches |

## Agent connectivity check

`azcmagent check --location swedencentral --enable-pls-check --extensions sql` on `SQL01`:

| Endpoint | Reachable | Private | Proxy |
|---|---|---|---|
| `gbl.his.arc.azure.com` | true | true | bypassed |
| `sec.his.arc.azure.com` | true | true | bypassed |
| `agentserviceapi.guestconfiguration.azure.com` | true | true | bypassed |
| `swedencentral-gas.guestconfiguration.azure.com` | true | true | bypassed |
| `login.microsoftonline.com` | true | unknown | set |
| `management.azure.com` | true | unknown | set |
| `pas.windows.net` | true | unknown | set |
| `dataprocessingservice.swedencentral.arcdataservices.com` | true | unknown | set |
| `telemetry.swedencentral.arcdataservices.com` | true | unknown | set |
| `san-af-swedencentral-prod.azurewebsites.net` (legacy) | false | unknown | set |

The tool marks a proxied endpoint as *Private: unknown* because it can't see where the proxy connects. The legacy
`san-af-*` endpoint isn't in the allow list on purpose: the current version of the SQL extension uses
`*.arcdataservices.com`, and the extension worked without it.

## Azure resources

| Resource | State |
|---|---|
| `Microsoft.HybridCompute/machines/SQL01` | Status *Connected*, private link scope `arcpx-pls` |
| Private link scope `arcpx-pls` | Public network access *Disabled*, private endpoint connection *Approved* |
| Extension `WindowsAgent.SqlServer` | 1.1.3609.491, *Succeeded* |
| Extension `MicrosoftDefenderForSQL` | 2.0.3612.408, *Succeeded* |
| Extension `MDE.Windows` | 1.0.21.0, *Creating* |
| `Microsoft.AzureArcData/sqlServerInstances/SQL01` | Instance `MSSQLSERVER`, SQL Server 2022 Developer, status *Connected*, inventory uploaded |

The services `himds`, `GCArcService`, `ExtensionService` and `SqlServerExtension` run on `SQL01`.

## Firewall logs

Application rule log (`AZFWApplicationRule`), traffic from 172.16.10.20 during onboarding and tests:

| FQDN | Rule | Action | Requests |
|---|---|---|---|
| `telemetry.swedencentral.arcdataservices.com` | `arc-sql-data` | Allow | 11 |
| `swedencentral.login.microsoft.com` | `entra-id` | Allow | 7 |
| `management.azure.com` | `resource-manager` | Allow | 7 |
| `login.microsoftonline.com` | `entra-id` | Allow | 2 |
| `defender-for-databases.swedencentral.arcdataservices.com` | `arc-sql-data` | Allow | 1 |
| `dataprocessingservice.swedencentral.arcdataservices.com` | `arc-sql-data` | Allow | 1 |
| `pas.windows.net` | `entra-id` | Allow | 1 |
| `guestnotificationservice.azure.com` | `arc-notification` | Allow | 1 |
| `azgn-swedencentral-public-1p-neudb-vazr0004.servicebus.windows.net` | `arc-notification` | Allow | 1 |

No request from `SQL01` was denied by an application rule. The only denied request in the log came from the
Hyper-V host (10.102.0.4, outside the IP group) to `management.azure.com`, which confirms that the source filter
applies.

The network rule log (`AZFWNetworkRule`) shows DNS from `DNS01` and `SQL01` to 10.101.0.36:53 and HTTPS from
`SQL01` to the private endpoint addresses 10.101.0.4, .5, .7 and .8. Arc traffic to the private endpoint crosses
the firewall as private traffic, without the proxy.

## Findings

1. **Routing intent is required for the hub firewall to serve clients behind a spoke route.** With only a static
   route on the hub connection, the hub effective routes contained 172.16.10.0/24, yet the firewall dropped its
   return traffic to the on-premises clients and every proxy connection timed out. A route-table static route
   towards the edge connection didn't help. Enabling routing intent with a private traffic policy fixed it. In
   production the on-premises prefixes come from the ExpressRoute gateway through BGP, and routing intent is the
   supported way to inspect that traffic.
2. **Routing intent sends private traffic through the firewall.** DNS queries to the resolver and HTTPS to the
   private endpoint needed explicit network rules (`onprem-private`). Without them the agent can't reach the Arc
   private endpoint.
3. **No default route is advertised.** Routing intent without an internet traffic policy keeps 0.0.0.0/0 out of
   the hub routes; the firewall still reaches public endpoints for the explicit proxy through its own egress.
4. **The servers don't need public DNS.** The firewall resolves the names sent in the `CONNECT` requests, so the
   on-premises DNS can stay limited to conditional forwarders for the Private Link zones.
5. **Minimum allow list for Arc-enabled SQL Server with Private Link**: Entra ID (`login.microsoftonline.com`,
   `*.login.microsoft.com`, `login.windows.net`, `pas.windows.net`), `management.azure.com`, the notification
   service (`*.guestnotificationservice.azure.com`, `*.servicebus.windows.net`), and
   `*.<region>.arcdataservices.com`. The SQL Server and Defender for SQL extensions installed with no other
   endpoint allowed: their packages arrived through the Arc private endpoint.
6. **Subscription policies deploy additional extensions.** Microsoft Defender for Cloud plans on the subscription
   installed `MicrosoftDefenderForSQL` and `MDE.Windows` automatically. Their service endpoints (for example
   Microsoft Defender for Endpoint and Azure Monitor) aren't in the lab allow list, so they don't complete their
   cloud communication. A production deployment adds those endpoints or excludes the scope from the plans.
7. **Public IP restrictions.** Policies that deny public IP addresses still allow Azure Firewall in a Virtual WAN
   hub, whose egress address is managed by the platform. A firewall in a hub virtual network needs a public IP
   resource and can be blocked by the same policies.
8. **Capacity.** `Standard_D8s_v5` VMs were unavailable in some European regions for the subscription used;
   `New-LabInfrastructure.ps1` accepts a list of sizes and a `-Location` parameter for this reason.
