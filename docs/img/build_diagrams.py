"""Generates the documentation diagrams as SVG files editable in Inkscape.

Icons are copied inline from the official icon sets (Azure, Microsoft Entra, Fluent UI System), with
their IDs prefixed so that several icons can live in one file. Lab values (IP addresses, region) are
read from private/<prefix>/deployment.json when it exists.

Usage: python docs/img/build_diagrams.py [--icons <icon root>]
"""
import argparse
import json
import pathlib
import re
from xml.sax.saxutils import escape

HERE = pathlib.Path(__file__).resolve().parent
REPO = HERE.parent.parent

AZ = 'Azure/Azure-Public-Service-Icons/'
FL = 'Fluent-System/fluentui-system-icons-main/assets/'
ICONS = {
    'arc': AZ + 'management-governance/Azure-Azure-Arc.svg',
    'arcmachine': AZ + 'management-governance/Azure-Machines-Azure-Arc.svg',
    'arcsql': AZ + 'other/Azure-Arc-SQL-Server.svg',
    'arcdata': AZ + 'other/Azure-Arc-Data-services.svg',
    'firewall': AZ + 'networking/Azure-Firewalls.svg',
    'fwpolicy': AZ + 'networking/Azure-Azure-Firewall-Policy.svg',
    'ipgroup': AZ + 'networking/Azure-IP-Groups.svg',
    'hub': AZ + 'networking/Azure-Virtual-WAN-Hub.svg',
    'pe': AZ + 'other/Azure-Private-Endpoints.svg',
    'privatelink': AZ + 'networking/Azure-Private-Link.svg',
    'resolver': AZ + 'networking/Azure-DNS-Private-Resolver.svg',
    'dnszone': AZ + 'networking/Azure-DNS-Zones.svg',
    'er': AZ + 'networking/Azure-Express-Route-Circuits.svg',
    'vnet': AZ + 'networking/Azure-Virtual-Networks.svg',
    'nsg': AZ + 'networking/Azure-Network-Security-Groups.svg',
    'vm': AZ + 'compute/Azure-Virtual-Machine.svg',
    'law': AZ + 'analytics/Azure-Log-Analytics-Workspaces.svg',
    'arm': AZ + 'general/Azure-Resource-Groups.svg',
    'servicebus': AZ + 'integration/Azure-Azure-Service-Bus.svg',
    'entra': 'Entra/Microsoft-Entra-architecture-icons-Oct-2023/Microsoft-Entra-color-icons-SVG/'
             'Entra-Microsoft-Entra-ID-color-icon.svg',
    'winserver': 'Drawio-Active-Directory/active-directory/Drawio-Active-Directory-windows-server.svg',
    'building': FL + 'Building/Fluent-System-building-32-color.svg',
    'globe': FL + 'Globe/Fluent-System-globe-24-color.svg',
    'noglobe': FL + 'Globe-Prohibited/Fluent-System-globe-prohibited-24-regular.svg',
}

FONT = "'Segoe UI', Arial, sans-serif"
INK = '#1b1b1b'
MUTED = '#505050'
GREEN = '#107c10'
BLUE = '#0063b1'
ORANGE = '#ca5010'
RED = '#c50f1f'
GRAY = '#7a7a7a'
COLORS = {'green': GREEN, 'blue': BLUE, 'orange': ORANGE, 'red': RED, 'gray': GRAY}


class Diagram:
    def __init__(self, width, height, icon_root):
        self.w, self.h = width, height
        self.icon_root = icon_root
        self.parts = []
        self.count = 0

    # --- primitives -------------------------------------------------------------------------
    def add(self, s):
        self.parts.append(s)

    def text(self, x, y, s, size=13, weight='normal', fill=INK, anchor='start', italic=False):
        style = ' font-style="italic"' if italic else ''
        self.add(f'<text x="{x}" y="{y}" font-family="{FONT}" font-size="{size}" font-weight="{weight}" '
                 f'fill="{fill}" text-anchor="{anchor}"{style}>{escape(s)}</text>')

    def lines(self, x, y, items, size=12, fill=MUTED, gap=None, anchor='start', weight='normal'):
        gap = gap or size + 4
        for i, s in enumerate(items):
            self.text(x, y + i * gap, s, size=size, fill=fill, anchor=anchor, weight=weight)

    def rect(self, x, y, w, h, fill='#ffffff', stroke='#c8c8c8', dash=None, rx=8, width=1.2):
        d = f' stroke-dasharray="{dash}"' if dash else ''
        self.add(f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="{rx}" fill="{fill}" stroke="{stroke}" '
                 f'stroke-width="{width}"{d}/>')

    def icon(self, key, x, y, size):
        self.count += 1
        prefix = f'{key}{self.count}_'
        raw = (self.icon_root / ICONS[key]).read_text(encoding='utf-8')
        raw = re.sub(r'<\?xml[^>]*\?>|<!--.*?-->', '', raw, flags=re.S)
        attrs, inner = re.search(r'<svg\b([^>]*)>(.*)</svg>', raw, re.S).groups()
        vb = re.search(r'viewBox="([^"]+)"', attrs)
        if vb:
            x0, y0, w, h = (float(v) for v in vb.group(1).replace(',', ' ').split())
        else:
            x0 = y0 = 0.0
            w = float(re.search(r'\bwidth="([\d.]+)', attrs).group(1))
            h = float(re.search(r'\bheight="([\d.]+)', attrs).group(1))
        inner = re.sub(r'<title>.*?</title>', '', inner, flags=re.S)
        for i in sorted(set(re.findall(r'\bid="([^"]+)"', inner)), key=len, reverse=True):
            inner = (inner.replace(f'id="{i}"', f'id="{prefix}{i}"').replace(f'#{i})', f'#{prefix}{i})')
                     .replace(f'"#{i}"', f'"#{prefix}{i}"'))
        styles = ' '.join(re.findall(r'<style[^>]*>(.*?)</style>', inner, re.S))
        for c in sorted(set(re.findall(r'\.([A-Za-z][\w-]*)', styles)), key=len, reverse=True):
            inner = re.sub(rf'\.{re.escape(c)}(?=[\s,{{.:])', f'.{prefix}{c}', inner)
            inner = re.sub(rf'(class="[^"]*)\b{re.escape(c)}\b', rf'\g<1>{prefix}{c}', inner)
        root_fill = re.search(r'\bfill="([^"]+)"', attrs)
        fill = f' fill="{root_fill.group(1)}"' if root_fill else ''
        s = size / max(w, h)
        ox = x + (size - w * s) / 2
        oy = y + (size - h * s) / 2
        self.add(f'<g id="icon-{prefix[:-1]}" transform="translate({ox:.2f},{oy:.2f}) scale({s:.4f})"{fill}>'
                 f'<g transform="translate({-x0},{-y0})">{inner}</g></g>')

    def arrow(self, points, color='blue', label=None, label_at=None, dash=None, width=2.2, both=False,
              label_anchor='middle', label_size=11.5):
        c = COLORS[color]
        d = 'M ' + ' L '.join(f'{px},{py}' for px, py in points)
        dash_attr = f' stroke-dasharray="{dash}"' if dash else ''
        start = f' marker-start="url(#start-{color})"' if both else ''
        self.add(f'<path d="{d}" fill="none" stroke="{c}" stroke-width="{width}"{dash_attr} '
                 f'stroke-linejoin="round" marker-end="url(#end-{color})"{start}/>')
        if label:
            lx, ly = label_at
            for i, s in enumerate(label if isinstance(label, list) else [label]):
                self.label(lx, ly + i * 15, s, c, anchor=label_anchor, size=label_size)

    def label(self, x, y, s, color, anchor='middle', size=11.5):
        w = len(s) * size * 0.56 + 10
        rx = {'middle': x - w / 2, 'start': x - 5, 'end': x - w + 5}[anchor]
        self.add(f'<rect x="{rx:.1f}" y="{y - size - 1}" width="{w:.1f}" height="{size + 6}" rx="3" '
                 f'fill="#ffffff" fill-opacity="0.92"/>')
        self.text(x, y, s, size=size, fill=color, anchor=anchor, weight='600')

    # --- composites -------------------------------------------------------------------------
    def container(self, x, y, w, h, title, icon=None, subtitle=None, fill='#f7f7f7', stroke='#b4b4b4',
                  dash=None, title_color=INK):
        self.rect(x, y, w, h, fill=fill, stroke=stroke, dash=dash, rx=10, width=1.4)
        tx = x + 14
        if icon:
            self.icon(icon, x + 12, y + 10, 30)
            tx = x + 50
        self.text(tx, y + 25, title, size=15, weight='600', fill=title_color)
        if subtitle:
            self.text(tx, y + 42, subtitle, size=12, fill=MUTED)

    def card(self, x, y, w, h, icon, title, lines=(), accent=None, icon_size=40, title_size=13.5):
        self.rect(x, y, w, h, stroke=accent or '#c8c8c8', width=1.6 if accent else 1.2)
        self.icon(icon, x + 10, y + (h - icon_size) / 2 if h < 90 else y + 12, icon_size)
        tx = x + icon_size + 20
        self.text(tx, y + 22, title, size=title_size, weight='600')
        self.lines(tx, y + 40, lines, size=11.5)

    def badge(self, x, y, n, color):
        self.add(f'<circle cx="{x}" cy="{y}" r="13" fill="{color}"/>')
        self.text(x, y + 5, str(n), size=14, weight='700', fill='#ffffff', anchor='middle')

    def title(self, title, subtitle):
        self.text(30, 42, title, size=24, weight='600')
        self.text(30, 68, subtitle, size=14, fill=MUTED)

    def legend(self, x, y, items):
        lx = x
        for color, dash, s in items:
            d = f' stroke-dasharray="{dash}"' if dash else ''
            self.add(f'<line x1="{lx}" y1="{y}" x2="{lx + 40}" y2="{y}" stroke="{COLORS[color]}" stroke-width="2.4"{d} '
                     f'marker-end="url(#end-{color})"/>')
            self.text(lx + 52, y + 4, s, size=12.5, fill=INK)
            lx += 52 + len(s) * 12.5 * 0.53 + 40

    def save(self, name, title):
        defs = []
        for k, c in COLORS.items():
            defs.append(f'<marker id="end-{k}" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="7" markerHeight="7" '
                        f'orient="auto"><path d="M0,0 L10,5 L0,10 z" fill="{c}"/></marker>')
            defs.append(f'<marker id="start-{k}" viewBox="0 0 10 10" refX="1" refY="5" markerWidth="7" markerHeight="7" '
                        f'orient="auto"><path d="M10,0 L0,5 L10,10 z" fill="{c}"/></marker>')
        svg = (f'<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" '
               f'width="{self.w}" height="{self.h}" viewBox="0 0 {self.w} {self.h}">\n'
               f'<title>{escape(title)}</title>\n<defs>{"".join(defs)}</defs>\n'
               f'<rect width="{self.w}" height="{self.h}" fill="#ffffff"/>\n' + '\n'.join(self.parts) + '\n</svg>\n')
        (HERE / name).write_text(svg, encoding='utf-8')
        print(f'wrote {HERE / name}')


def load_values():
    v = {'location': 'swedencentral', 'firewallIp': '<firewall IP>', 'proxyPort': 8443, 'peIps': '10.101.0.4-10.101.0.x',
         'resolverIp': '10.101.0.36', 'hostIp': '10.102.0.4', 'prefix': 'arcpx'}
    f = REPO / 'private' / 'arcpx' / 'deployment.json'
    if f.exists():
        v.update(json.loads(f.read_text(encoding='utf-8-sig')))
    extra = HERE / 'lab-values.json'
    if extra.exists():
        v.update(json.loads(extra.read_text(encoding='utf-8')))
    return v


def architecture(icons, v):
    fw = f"{v['firewallIp']}:{v['proxyPort']}"
    d = Diagram(1500, 870, icons)
    d.title('Azure Arc onboarding over private paths only',
            'On-premises servers have no default route and no internet DNS. Arc traffic uses Private Link; '
            'the remaining Azure endpoints are reached through Azure Firewall as an explicit proxy.')

    # On-premises
    d.container(30, 100, 330, 640, 'On-premises datacenter', icon='building', subtitle='172.16.10.0/24')
    d.card(48, 160, 294, 175, 'arcsql', 'SQL01', [
        'Windows Server 2022, SQL Server 2022',
        'Azure Connected Machine agent',
        f'proxy.url  http://{fw}',
        'proxy.bypass  Arc (private endpoint)',
        'Azure extension for SQL Server',
        'Default gateway: none',
    ], icon_size=44)
    d.card(48, 355, 294, 120, 'winserver', 'DNS01', [
        'No root hints, no forwarders',
        'Conditional forwarders for the Arc',
        'zones to the DNS Private Resolver',
    ], icon_size=40)
    d.rect(48, 495, 294, 225, fill='#fff8f0', stroke='#e3b27c')
    d.icon('noglobe', 60, 507, 30)
    d.text(100, 527, 'Server route table', size=13.5, weight='600')
    d.lines(62, 556, ['10.100.0.0/23  via private connection', '10.101.0.0/24  via private connection',
                      '172.16.10.0/24  on-link'], size=12, fill=INK, gap=19)
    d.lines(62, 625, ['No 0.0.0.0/0 route', 'No direct path to internet addresses',
                      'Public names do not resolve locally'], size=12, fill=RED, gap=19, weight='600')

    # Private connectivity
    d.rect(388, 100, 150, 640, fill='#f3f8fd', stroke='#9cc3e6', dash='6 4', rx=10)
    d.icon('er', 433, 112, 60)
    d.lines(463, 196, ['Private connection', '(ExpressRoute', 'private peering)'], size=12.5, fill=INK, anchor='middle')
    d.lines(463, 700, ['Only Azure private', 'prefixes are routed'], size=11.5, fill=MUTED, anchor='middle')

    # Azure region
    d.container(566, 100, 560, 640, 'Azure region', subtitle='Customer subscription', fill='#f5f9fc', stroke='#8fb8de')
    d.container(584, 150, 340, 210, 'Virtual WAN hub', icon='hub', subtitle='10.100.0.0/23', fill='#ffffff')
    d.card(600, 205, 308, 70, 'firewall', 'Azure Firewall (Standard)', [f'Explicit proxy on {fw}',
                                                                        'Routing intent: private traffic'], accent=BLUE)
    d.card(600, 285, 308, 66, 'fwpolicy', 'Firewall policy', ['Proxy: FQDN allow list', 'Network rules: DNS, private endpoint'],
           icon_size=34)
    d.card(942, 285, 168, 62, 'law', 'Log Analytics', ['Firewall logs'], icon_size=34, title_size=12.5)

    d.container(584, 390, 526, 330, 'Services spoke', icon='vnet', subtitle='10.101.0.0/24', fill='#ffffff')
    d.card(600, 450, 240, 72, 'pe', 'Private endpoint', ['Azure Arc private link scope', 'public network access off'],
           accent=GREEN, icon_size=36)
    d.card(600, 545, 240, 72, 'resolver', 'DNS Private Resolver', [f"Inbound endpoint {v['resolverIp']}"],
           accent=ORANGE, icon_size=36)
    d.card(862, 545, 232, 110, 'dnszone', 'Private DNS zones', [
        'privatelink.his.arc.azure.com', 'privatelink.guestconfiguration', '.azure.com',
        'A records = private endpoint IPs'], icon_size=34)

    # Microsoft endpoints
    d.container(1154, 100, 316, 640, 'Microsoft endpoints', icon='globe', subtitle='Reached over the Microsoft network',
                fill='#f7f7f7')
    ep = [
        ('entra', 'Microsoft Entra ID', ['login.microsoftonline.com', 'login.windows.net, pas.windows.net']),
        ('arm', 'Azure Resource Manager', ['management.azure.com']),
        ('servicebus', 'Arc notification service', ['guestnotificationservice.azure.com', '*.servicebus.windows.net']),
        ('arcdata', 'Arc data services (SQL)', [f"*.{v['location']}.arcdataservices.com"]),
    ]
    for i, (ic, t, ls) in enumerate(ep):
        d.card(1172, 160 + i * 88, 284, 74, ic, t, ls, icon_size=34)
    d.card(1172, 560, 284, 96, 'arc', 'Azure Arc services', ['*.his.arc.azure.com', '*.guestconfiguration.azure.com',
                                                            'Private Link only'], accent=GREEN, icon_size=38)

    # Flows
    d.arrow([(342, 240), (600, 240)], 'blue', ['HTTP CONNECT', f'port {v["proxyPort"]}'], (463, 262))
    d.arrow([(908, 240), (1140, 240)], 'blue')
    d.add(f'<path d="M1140,197 L1140,461" stroke="{BLUE}" stroke-width="2.2" fill="none"/>')
    for i in range(4):
        y = 197 + i * 88
        d.arrow([(1140, y), (1170, y)], 'blue')
    d.label(1030, 232, 'allowed FQDNs', BLUE)
    d.arrow([(342, 300), (500, 300), (500, 486), (598, 486)], 'green', ['HTTPS 443', 'private IP'], (562, 470 - 15))
    d.arrow([(840, 486), (1128, 486), (1128, 608), (1170, 608)], 'green', 'Private Link', (1000, 480))
    d.arrow([(342, 430), (440, 430), (440, 581), (598, 581)], 'orange', ['DNS 53', 'Arc zones'], (520, 565 - 15))
    d.arrow([(840, 581), (860, 581)], 'orange')
    d.arrow([(908, 228), (925, 228), (925, 316), (940, 316)], 'gray', dash='4 3', width=1.6)

    d.legend(40, 790, [('green', None, 'Arc endpoints through the private endpoint'),
                       ('blue', None, 'Other endpoints through the explicit proxy'),
                       ('orange', None, 'Name resolution for the Arc zones'),
                       ('gray', '4 3', 'Firewall logs')])
    d.text(40, 822, 'Traffic between Azure Firewall and the Microsoft endpoints stays on the Microsoft global network. '
                    'The servers never see a route to the internet.', size=12.5, fill=MUTED)
    d.text(40, 843, 'Routing intent sends private traffic from on-premises to the services spoke through Azure Firewall, '
                    'where network rules allow DNS to the resolver and HTTPS to the private endpoint.', size=12.5, fill=MUTED)
    d.save('architecture.svg', 'Azure Arc onboarding over private paths only')


def lab(icons, v):
    fw = f"{v['firewallIp']}:{v['proxyPort']}"
    p = v['prefix']
    d = Diagram(1500, 900, icons)
    d.title(f"Lab implementation ({v['location']}, resource group {p}-rg)",
            'A Hyper-V host in an edge spoke simulates the on-premises site and plays the role of the private connection edge.')

    d.container(30, 100, 560, 640, f'Edge spoke {p}-edge-vnet', icon='vnet', subtitle='10.102.0.0/24, subnet edge 10.102.0.0/27')
    d.card(48, 160, 524, 100, 'vm', f"Hyper-V host {p}-host  ({v['hostIp']})", [
        'Windows Server 2022 with Hyper-V, NIC IP forwarding enabled',
        'Routes between 172.16.10.0/24 and the Azure prefixes without NAT',
        'Downloads media during the build only; no role in the tested flows'], icon_size=44)
    d.container(48, 280, 524, 300, "Internal switch 'onprem'", icon='building',
                subtitle='Simulated on-premises network 172.16.10.0/24', fill='#fff8f0', stroke='#e3b27c')
    d.card(64, 340, 492, 52, 'vm', 'vEthernet (onprem)  172.16.10.1', ['Next hop for the Azure prefixes'], icon_size=30)
    d.card(64, 404, 492, 70, 'winserver', 'DNS01  172.16.10.10', [
        'DNS role, root hints and forwarders removed',
        f"Conditional forwarders for the Arc zones to {v['resolverIp']}"], icon_size=34)
    d.card(64, 486, 492, 82, 'arcsql', 'SQL01  172.16.10.20', [
        'SQL Server 2022 Developer, Connected Machine agent',
        'No gateway. Routes: 10.100.0.0/23 and 10.101.0.0/24 via 172.16.10.1',
        'DNS 172.16.10.10'], icon_size=38)
    d.card(48, 600, 524, 122, 'nsg', f'{p}-edge-nsg on subnet edge', [
        'allow-onprem-to-azure   172.16.10.0/24 to 10.100.0.0/23, 10.101.0.0/24',
        'allow-azure-to-onprem   10.100.0.0/23, 10.101.0.0/24 to 172.16.10.0/24',
        'deny-internet-outbound   priority 4000, destination Internet',
        '(added by Set-EdgeIsolation.ps1 before the tests)'], icon_size=36)

    d.container(730, 100, 340, 300, f'Virtual WAN hub {p}-hub', icon='hub', subtitle='10.100.0.0/23, Virtual WAN Standard')
    d.card(746, 160, 308, 78, 'firewall', f'Azure Firewall {p}-fw', ['AZFW_Hub, Standard tier', f'Explicit proxy {fw}'],
           accent=BLUE)
    d.card(746, 250, 308, 64, 'hub', 'Routing intent', ['Private traffic next hop: the firewall',
                                                        '172.16.10.0/24 from connection edge'], icon_size=34)
    d.card(746, 326, 308, 60, 'law', f'{p}-law', ['Firewall resource-specific logs'], icon_size=32)

    d.container(1110, 100, 360, 300, f'Services spoke {p}-svc-vnet', icon='vnet', subtitle='10.101.0.0/24')
    d.card(1126, 160, 328, 78, 'pe', f'{p}-arc-pe  (subnet 10.101.0.0/27)', [f"Private IPs {v['peIps']}",
                                                                          f'Target: {p}-pls (public access off)'],
           accent=GREEN, icon_size=36)
    d.card(1126, 250, 328, 64, 'resolver', f'{p}-dnsresolver', [f"Inbound {v['resolverIp']} (subnet 10.101.0.32/28)"],
           accent=ORANGE, icon_size=34)
    d.card(1126, 326, 328, 60, 'dnszone', 'Private DNS zones (linked)', ['privatelink.his.arc / .guestconfiguration'],
           icon_size=32)

    d.arrow([(590, 220), (730, 220)], 'gray', both=True, width=3)
    d.lines(660, 250, ["Hub connection 'edge'", 'static route', '172.16.10.0/24', f"next hop {v['hostIp']}"], size=12,
            fill=INK, anchor='middle')
    d.arrow([(1070, 220), (1110, 220)], 'gray', both=True, width=3)
    d.lines(1090, 420, ["Hub connection 'svc' (between hub and services spoke)"], size=12, fill=INK, anchor='middle')

    d.container(610, 480, 860, 330, f'Firewall policy {p}-fwpolicy', icon='fwpolicy',
                subtitle='Explicit proxy enabled on HTTP port 8443. All rules use the source IP group below; '
                         'unmatched requests are denied and logged.')
    d.card(626, 540, 250, 90, 'ipgroup', 'Source IP group', [f'{p}-onprem-servers', '172.16.10.0/24'], icon_size=34)
    d.lines(626, 656, ['Application rules', '  group arc-onboarding', '  collection allow-arc-public', '  HTTPS 443, Allow',
                       'Network rules', '  group onprem-private', '  collection allow-onprem-private'], size=12)
    rows = [('entra-id', 'login.microsoftonline.com, *.login.microsoft.com,', BLUE),
            ('', 'login.windows.net, pas.windows.net', BLUE),
            ('resource-manager', 'management.azure.com', BLUE),
            ('arc-notification', 'guestnotificationservice.azure.com, *.guestnotificationservice', BLUE),
            ('', '.azure.com, *.servicebus.windows.net', BLUE),
            ('arc-sql-data', f"*.{v['location']}.arcdataservices.com", BLUE),
            ('dns-resolver', f"{v['resolverIp']}  UDP/TCP 53", ORANGE),
            ('arc-private-endpoint', '10.101.0.0/27  TCP 443', GREEN)]
    d.text(900, 548, 'Rule', size=12.5, weight='600')
    d.text(1060, 548, 'Destination', size=12.5, weight='600')
    d.add('<path d="M900,556 L1454,556" stroke="#c8c8c8"/>')
    for i, (r, f, c) in enumerate(rows):
        d.text(900, 576 + i * 22, r, size=12, fill=c, weight='600')
        d.text(1060, 576 + i * 22, f, size=12, fill=INK)

    d.text(40, 850, 'Automation reaches the host through Run Command, which uses the Azure platform channel '
                    '(168.63.129.16) and does not depend on the NSG rules above.', size=12.5, fill=MUTED)
    d.text(40, 872, 'The guests are managed from the host with PowerShell Direct; they have no network path to the internet '
                    'at any time.', size=12.5, fill=MUTED)
    d.save('lab-implementation.svg', 'Lab implementation')


def flows(icons, v):
    fw = f"{v['firewallIp']}:{v['proxyPort']}"
    d = Diagram(1500, 980, icons)
    d.title('Traffic flows tested in the lab',
            'Each lane shows one type of traffic from SQL01 and the component that decides where it goes.')
    lanes = [
        (GREEN, 'Arc endpoints use the private endpoint'),
        (BLUE, 'Other Azure endpoints use the explicit proxy'),
        (ORANGE, 'Arc names resolve to private IPs'),
        (RED, 'Everything else is blocked'),
    ]
    top, lh = 100, 205
    for i, (c, t) in enumerate(lanes):
        y = top + i * lh
        d.rect(30, y, 1440, lh - 18, fill='#fafafa', stroke='#d6d6d6')
        d.badge(56, y + 26, i + 1, c)
        d.text(80, y + 31, t, size=16, weight='600', fill=c)

    def node(x, y, ic, t, ls, w=210, h=96, accent=None):
        d.card(x, y, w, h, ic, t, ls, icon_size=36, accent=accent)

    # Lane 1: private endpoint
    y = top + 50
    node(60, y, 'arcsql', 'SQL01', ['Connected Machine agent', 'proxy.bypass = Arc'])
    node(400, y, 'er', 'Private connection', ['Route 10.101.0.0/24', 'Hub firewall network rule'])
    node(740, y, 'pe', 'Private endpoint', [f"{v['peIps']}", 'TLS to the Arc FQDN'], accent=GREEN)
    node(1080, y, 'arc', 'Azure Arc services', ['gbl / sec / sweden-ats.his.arc.azure.com', 'agentserviceapi / swedencentral-gas',
                                                '.guestconfiguration.azure.com'], w=370)
    d.arrow([(270, y + 48), (398, y + 48)], 'green', 'direct HTTPS 443', (334, y + 40))
    d.arrow([(610, y + 48), (738, y + 48)], 'green')
    d.arrow([(950, y + 48), (1078, y + 48)], 'green', 'Private Link', (1014, y + 40))
    d.text(60, y + 126, 'Heartbeat, extension management and guest configuration. Public network access on the private link '
                        'scope is disabled; this is the only working path for these endpoints.', size=12.5, fill=MUTED)

    # Lane 2: explicit proxy
    y = top + lh + 50
    node(60, y, 'arcsql', 'SQL01', ['Agent and SQL extension', f'Proxy {fw}'])
    node(400, y, 'er', 'Private connection', ['Route 10.100.0.0/23'])
    node(740, y, 'firewall', 'Azure Firewall', ['Explicit proxy', 'Application rules (FQDN)'], accent=BLUE)
    node(1080, y, 'entra', 'Entra ID, ARM, notification', ['login.microsoftonline.com', 'management.azure.com, ...'],
         w=370)
    d.arrow([(270, y + 48), (398, y + 48)], 'blue', f'CONNECT host:443', (334, y + 40))
    d.arrow([(610, y + 48), (738, y + 48)], 'blue', f':{v["proxyPort"]}', (674, y + 40))
    d.arrow([(950, y + 48), (1078, y + 48)], 'blue', 'allowed FQDN', (1014, y + 40))
    d.text(60, y + 126, 'The proxy resolves the public name and opens the TLS tunnel from its own address on the Microsoft '
                        'network. The server only knows the private IP of the firewall.', size=12.5, fill=MUTED)

    # Lane 3: DNS
    y = top + 2 * lh + 50
    node(60, y, 'arcsql', 'SQL01', ['DNS client 172.16.10.10'])
    node(330, y, 'winserver', 'DNS01', ['Conditional forwarders', 'his.arc / guestconfiguration'])
    node(600, y, 'resolver', 'DNS Private Resolver', [f"Inbound {v['resolverIp']}"], accent=ORANGE)
    node(870, y, 'dnszone', 'Private DNS zones', ['privatelink.his.arc.azure.com', 'privatelink.guestconfiguration'],
         w=250)
    d.arrow([(270, y + 48), (328, y + 48)], 'orange')
    d.arrow([(540, y + 48), (598, y + 48)], 'orange')
    d.arrow([(810, y + 48), (868, y + 48)], 'orange')
    d.rect(1150, y, 300, 96, fill='#fff8f0', stroke='#e3b27c')
    d.lines(1164, y + 24, ['Answer: private endpoint IP', 'Public names such as', 'management.azure.com: no answer',
                           '(resolved by the proxy instead)'], size=12, fill=INK)
    d.arrow([(1120, y + 48), (1148, y + 48)], 'orange')
    d.text(60, y + 126, 'DNS01 forwards only the Arc zones. The query crosses the hub firewall (network rule, UDP/TCP 53) '
                        'to the resolver inbound endpoint.', size=12.5, fill=MUTED)

    # Lane 4: blocked
    y = top + 3 * lh + 50
    node(60, y, 'arcsql', 'SQL01', ['Direct connection to a', 'public IP address'])
    node(400, y, 'noglobe', 'No route', ['No 0.0.0.0/0 on the server', 'Connection fails locally'], accent=RED, w=250)
    d.arrow([(270, y + 48), (398, y + 48)], 'red', 'TCP 443', (334, y + 40))
    node(760, y, 'arcsql', 'SQL01', ['Proxy request for a', 'non-allowed FQDN'])
    node(1080, y, 'firewall', 'Azure Firewall', ['No rule matched: denied', 'Logged in Log Analytics'], accent=RED, w=370)
    d.arrow([(970, y + 48), (1078, y + 48)], 'red', 'CONNECT', (1024, y + 40))
    d.text(60, y + 126, 'Without a default route and without public DNS, only the firewall can reach public addresses, '
                        'and it allows only the FQDNs listed in the policy.', size=12.5, fill=MUTED)
    d.save('traffic-flows.svg', 'Traffic flows tested in the lab')


if __name__ == '__main__':
    ap = argparse.ArgumentParser()
    ap.add_argument('--icons', default=r'C:\code presentazioni\icons', help='Root folder of the icon library')
    a = ap.parse_args()
    root = pathlib.Path(a.icons)
    values = load_values()
    architecture(root, values)
    lab(root, values)
    flows(root, values)
