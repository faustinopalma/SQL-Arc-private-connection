param([string]$Phase, $Cfg, $Sec)

# Host-side phases of the simulated on-premises site. Runs as SYSTEM on the Azure VM that hosts Hyper-V and
# drives the guests with PowerShell Direct, so no guest needs network access to be managed.
# The host routes between the internal switch "onprem" and the Azure virtual network (no NAT): it plays the
# role of the ExpressRoute edge. The guests have no default gateway and reach only the Azure prefixes.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$root = 'F:\Lab'
$mediaDir = "$root\Media"
$vmDir = "$root\VMs"
$baseVhd = "$vmDir\base-ws2022.vhdx"
$switchName = 'onprem'
$prefixLength = [int]($Cfg.onprem -split '/')[1]
$azurePrefixes = @($Cfg.hub, $Cfg.svc)
$proxy = "http://$($Cfg.firewallIp):$($Cfg.proxyPort)"
$guests = @(
    [pscustomobject]@{ Name = 'DNS01'; Ip = $Cfg.dnsServer; Cpu = 2; MemGb = 4; Dvd = $false }
    [pscustomobject]@{ Name = 'SQL01'; Ip = $Cfg.sqlServer; Cpu = 4; MemGb = 8; Dvd = $true }
)
$admin = [pscredential]::new('Administrator', (ConvertTo-SecureString $Sec.admin -AsPlainText -Force))
function Write-Step([string]$m) { "[$([DateTime]::UtcNow.ToString('HH:mm:ss'))] $m" }
function Get-GuestCredential([string]$Vm) { [pscredential]::new("$Vm\Administrator", $admin.Password) }
function Wait-Guest([string]$Vm, [int]$Minutes = 20) {
    $deadline = [DateTime]::UtcNow.AddMinutes($Minutes)
    while ($true) {
        try {
            if (Invoke-Command -VMName $Vm -Credential (Get-GuestCredential $Vm) -ScriptBlock { $env:COMPUTERNAME } -ErrorAction Stop) { return }
        } catch { if ([DateTime]::UtcNow -gt $deadline) { throw "Guest $Vm not reachable: $($_.Exception.Message)" } }
        Start-Sleep -Seconds 10
    }
}
function Invoke-Guest([string]$Vm, [scriptblock]$Script, [object[]]$Arguments = @()) {
    Invoke-Command -VMName $Vm -Credential (Get-GuestCredential $Vm) -ScriptBlock $Script -ArgumentList $Arguments -ErrorAction Stop
}
# Runs a script in the guest as a scheduled task under the local Administrator. SQL Server Setup needs a
# regular logon session, which a PowerShell Direct session doesn't provide.
function Invoke-GuestTask([string]$Vm, [string]$ScriptText, $Data, [int]$Minutes = 60) {
    $text = Invoke-Guest $Vm {
        param($ScriptText, $Json, $Password, $Minutes)
        $dir = 'C:\Lab\Task'
        [void](New-Item $dir -ItemType Directory -Force)
        $null = icacls $dir /inheritance:r /grant:r 'SYSTEM:(OI)(CI)F' 'BUILTIN\Administrators:(OI)(CI)F'
        $out = "$dir\task.out"
        Remove-Item $out -ErrorAction SilentlyContinue
        Set-Content "$dir\task.json" $Json -Encoding UTF8
        Set-Content "$dir\body.ps1" $ScriptText -Encoding UTF8
        Set-Content "$dir\wrapper.ps1" -Encoding UTF8 -Value @'
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$Data = Get-Content -Raw 'C:\Lab\Task\task.json' | ConvertFrom-Json
Remove-Item 'C:\Lab\Task\task.json' -Force
$text = try { (& ([scriptblock]::Create((Get-Content -Raw 'C:\Lab\Task\body.ps1'))) $Data 2>&1 | Out-String -Width 220) + 'TASK_OK' } catch { 'TASK_ERROR: ' + $_.Exception.GetBaseException().Message }
Set-Content -Path 'C:\Lab\Task\task.out' -Value $text -Encoding UTF8
'@
        $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument '-NoProfile -ExecutionPolicy Bypass -File C:\Lab\Task\wrapper.ps1'
        $null = Register-ScheduledTask -TaskName LabTask -Action $action -User "$env:COMPUTERNAME\Administrator" -Password $Password -RunLevel Highest -Force
        Start-ScheduledTask -TaskName LabTask
        $deadline = [DateTime]::UtcNow.AddMinutes($Minutes)
        do { Start-Sleep -Seconds 5 } while (((Get-ScheduledTask -TaskName LabTask).State -eq 'Running' -or !(Test-Path $out)) -and [DateTime]::UtcNow -lt $deadline)
        $result = if (Test-Path $out) { Get-Content $out -Raw } else { "TASK_ERROR: no output (last result $((Get-ScheduledTaskInfo -TaskName LabTask).LastTaskResult))" }
        Unregister-ScheduledTask -TaskName LabTask -Confirm:$false -ErrorAction SilentlyContinue
        Remove-Item "$dir\body.ps1", "$dir\wrapper.ps1", "$dir\task.json", $out -Force -ErrorAction SilentlyContinue
        $result
    } -Arguments @($ScriptText, ($Data | ConvertTo-Json -Depth 5 -Compress), $Sec.admin, $Minutes)
    if ($text -notmatch 'TASK_OK') { throw "Task on $Vm failed: $($text.Trim())" }
    ($text -replace 'TASK_OK', '').Trim()
}

switch ($Phase) {
    HyperV {
        $f = Install-WindowsFeature Hyper-V, Hyper-V-PowerShell, RSAT-DNS-Server -IncludeManagementTools
        Write-Step "Hyper-V install: $($f.ExitCode); restart needed: $($f.RestartNeeded)"
        if ($f.RestartNeeded -eq 'Yes') { shutdown.exe /r /t 30 /f | Out-Null; Write-Step 'Restart scheduled in 30 s.' }
    }
    Network {
        if (!(Get-Volume -DriveLetter F -ErrorAction SilentlyContinue)) {
            $disk = Get-Disk | Where-Object PartitionStyle -eq 'RAW' | Sort-Object Size -Descending | Select-Object -First 1
            if (!$disk) { throw 'No raw data disk found.' }
            $disk | Initialize-Disk -PartitionStyle GPT -PassThru | New-Partition -UseMaximumSize -DriveLetter F |
                Format-Volume -FileSystem NTFS -NewFileSystemLabel Lab -AllocationUnitSize 65536 -Confirm:$false | Out-Null
        }
        foreach ($d in $root, $mediaDir, $vmDir) { [void](New-Item -ItemType Directory -Force $d) }
        Set-VMHost -VirtualHardDiskPath $vmDir -VirtualMachinePath $vmDir
        if (!(Get-VMSwitch $switchName -ErrorAction SilentlyContinue)) { $null = New-VMSwitch -Name $switchName -SwitchType Internal }
        $alias = "vEthernet ($switchName)"
        if (!(Get-NetIPAddress -InterfaceAlias $alias -IPAddress $Cfg.onpremGateway -ErrorAction SilentlyContinue)) {
            $null = New-NetIPAddress -InterfaceAlias $alias -IPAddress $Cfg.onpremGateway -PrefixLength $prefixLength
        }
        # Plain IP routing between the on-premises segment and the Azure NIC; Azure routes the return traffic
        # to this host through the static route on the hub connection.
        $azureNic = Get-NetAdapter | Where-Object { $_.Name -notlike 'vEthernet*' -and $_.Status -eq 'Up' } | Select-Object -First 1
        Set-NetIPInterface -InterfaceAlias $alias -AddressFamily IPv4 -Forwarding Enabled
        Set-NetIPInterface -InterfaceAlias $azureNic.Name -AddressFamily IPv4 -Forwarding Enabled
        Set-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters' -Name IPEnableRouter -Value 1
        Get-NetIPInterface -AddressFamily IPv4 | Where-Object { $_.InterfaceAlias -in $alias, $azureNic.Name } |
            Select-Object InterfaceAlias, Forwarding | Format-Table -AutoSize
        Get-NetNat -ErrorAction SilentlyContinue | Select-Object Name | Format-Table -AutoSize
        Get-Volume -DriveLetter F | Select-Object DriveLetter, FileSystemLabel, @{n='SizeGb';e={[int]($_.Size/1GB)}} | Format-Table -AutoSize
    }
    Media {
        function Get-File([string]$Url, [string]$Path) {
            if (Test-Path $Path) { return }
            & curl.exe -sSL --retry 3 -o "$Path.part" $Url
            if ($LASTEXITCODE -ne 0) { throw "Download failed: $Url" }
            Move-Item "$Path.part" $Path -Force
        }
        Get-File 'https://go.microsoft.com/fwlink/p/?LinkID=2195280&clcid=0x409&culture=en-us&country=US' "$mediaDir\WS2022.iso"
        Get-File 'https://download.microsoft.com/download/3/8/d/38de7036-2433-4207-8eae-06e247e17b25/SQLServer2022-x64-ENU-Dev.iso' "$mediaDir\SQL2022-Dev.iso"
        Get-File 'https://aka.ms/AzureConnectedMachineAgent' "$mediaDir\AzureConnectedMachineAgent.msi"
        Get-ChildItem $mediaDir -File | Select-Object Name, @{n='MB';e={[int]($_.Length/1MB)}} | Format-Table -AutoSize
    }
    BaseImage {
        if (Test-Path $baseVhd) { Write-Step 'Base image exists.'; break }
        $iso = Mount-DiskImage -ImagePath "$mediaDir\WS2022.iso" -PassThru
        try {
            $wim = "$(($iso | Get-Volume).DriveLetter):\sources\install.wim"
            $image = Get-WindowsImage -ImagePath $wim | Where-Object ImageName -like '*Datacenter*Desktop*' | Select-Object -First 1
            if (!$image) { throw 'Datacenter (Desktop Experience) image not found in install.wim.' }
            Write-Step "Applying $($image.ImageName) (index $($image.ImageIndex))."
            $tmp = "$vmDir\base-build.vhdx"
            Remove-Item $tmp -ErrorAction SilentlyContinue
            $null = New-VHD -Path $tmp -SizeBytes 127GB -Dynamic
            $disk = Mount-VHD $tmp -PassThru | Get-Disk
            try {
                Initialize-Disk -Number $disk.Number -PartitionStyle GPT
                Get-Partition -DiskNumber $disk.Number -ErrorAction SilentlyContinue | Remove-Partition -Confirm:$false
                $esp = New-Partition -DiskNumber $disk.Number -Size 260MB -GptType '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'
                $null = Format-Volume -Partition $esp -FileSystem FAT32 -NewFileSystemLabel System -Confirm:$false
                $null = New-Partition -DiskNumber $disk.Number -Size 16MB -GptType '{e3c9e316-0b5c-4db8-817d-f92df00215ae}'
                $os = New-Partition -DiskNumber $disk.Number -UseMaximumSize -AssignDriveLetter
                $null = Format-Volume -Partition $os -FileSystem NTFS -NewFileSystemLabel Windows -Confirm:$false
                $esp | Add-PartitionAccessPath -AssignDriveLetter
                $s = (Get-Partition -DiskNumber $disk.Number -PartitionNumber $esp.PartitionNumber).DriveLetter
                $w = (Get-Partition -DiskNumber $disk.Number -PartitionNumber $os.PartitionNumber).DriveLetter
                $null = Expand-WindowsImage -ImagePath $wim -Index $image.ImageIndex -ApplyPath "${w}:\"
                # bcdboot from the applied image: it matches the boot files shipped with Windows Server 2022.
                $o = cmd /c "${w}:\Windows\System32\bcdboot.exe ${w}:\Windows /s ${s}: /f UEFI 2>&1"
                if ($LASTEXITCODE -ne 0) { throw "bcdboot failed: $o" }
                Get-Partition -DiskNumber $disk.Number -PartitionNumber $esp.PartitionNumber | Remove-PartitionAccessPath -AccessPath "${s}:\"
            } finally { Dismount-VHD $tmp }
            Move-Item $tmp $baseVhd
            Set-ItemProperty $baseVhd -Name IsReadOnly -Value $true
        } finally { Dismount-DiskImage -ImagePath "$mediaDir\WS2022.iso" | Out-Null }
        Get-Item $baseVhd | Select-Object FullName, @{n='MB';e={[int]($_.Length/1MB)}} | Format-Table -AutoSize
    }
    Guests {
        foreach ($g in $guests) {
            if (Get-VM $g.Name -ErrorAction SilentlyContinue) { continue }
            $dir = "$vmDir\$($g.Name)"
            [void](New-Item -ItemType Directory -Force $dir)
            $os = "$dir\$($g.Name)-os.vhdx"
            $null = New-VHD -Path $os -ParentPath $baseVhd -Differencing
            $unattend = @"
<?xml version="1.0" encoding="utf-8"?>
<unattend xmlns="urn:schemas-microsoft-com:unattend" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
  <settings pass="specialize">
    <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <ComputerName>$($g.Name)</ComputerName>
      <TimeZone>UTC</TimeZone>
    </component>
  </settings>
  <settings pass="oobeSystem">
    <component name="Microsoft-Windows-International-Core" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <InputLocale>en-US</InputLocale><SystemLocale>en-US</SystemLocale><UILanguage>en-US</UILanguage><UserLocale>en-US</UserLocale>
    </component>
    <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <UserAccounts><AdministratorPassword><Value>$($Sec.admin)</Value><PlainText>true</PlainText></AdministratorPassword></UserAccounts>
      <OOBE><HideEULAPage>true</HideEULAPage><SkipMachineOOBE>true</SkipMachineOOBE><SkipUserOOBE>true</SkipUserOOBE><ProtectYourPC>3</ProtectYourPC></OOBE>
    </component>
  </settings>
</unattend>
"@
            $part = Mount-VHD $os -Passthru | Get-Disk | Get-Partition | Where-Object Type -eq 'Basic'
            try {
                $letter = $part.DriveLetter | Where-Object { $_ } | Select-Object -First 1
                if (!$letter) { $part | Add-PartitionAccessPath -AssignDriveLetter; $letter = (Get-Partition -DiskNumber $part.DiskNumber -PartitionNumber $part.PartitionNumber).DriveLetter }
                [void](New-Item -ItemType Directory -Force "${letter}:\Windows\Panther")
                Set-Content "${letter}:\Windows\Panther\unattend.xml" $unattend -Encoding UTF8
            } finally { Dismount-VHD $os }
            $vm = New-VM -Name $g.Name -Generation 2 -MemoryStartupBytes ($g.MemGb * 1GB) -VHDPath $os -SwitchName $switchName -Path $vmDir
            Set-VMMemory $vm -DynamicMemoryEnabled $false
            Set-VMProcessor $vm -Count $g.Cpu
            Set-VM $vm -AutomaticStartAction Start -AutomaticStopAction ShutDown -AutomaticCheckpointsEnabled $false -CheckpointType Disabled
            Enable-VMIntegrationService -VMName $g.Name -Name 'Guest Service Interface'
            if ($g.Dvd) { Add-VMDvdDrive -VMName $g.Name }
            Start-VM $vm
            Write-Step "Started $($g.Name)."
        }
        foreach ($g in $guests) {
            Wait-Guest $g.Name 30
            $mac = (Get-VMNetworkAdapter -VMName $g.Name | Select-Object -First 1).MacAddress -replace '(..)(?!$)', '$1-'
            Invoke-Guest $g.Name {
                param($Mac, $Ip, $PrefixLength, $Gateway, $Routes, $Dns)
                $nic = Get-NetAdapter | Where-Object MacAddress -eq $Mac
                if ($nic.Name -ne 'onprem') { Rename-NetAdapter -InputObject $nic -NewName onprem }
                if (!(Get-NetIPAddress -InterfaceAlias onprem -IPAddress $Ip -ErrorAction SilentlyContinue)) {
                    Set-NetIPInterface -InterfaceAlias onprem -Dhcp Disabled
                    Get-NetIPAddress -InterfaceAlias onprem -AddressFamily IPv4 -ErrorAction SilentlyContinue | Remove-NetIPAddress -Confirm:$false
                    # No default gateway: the server only knows the routes to the Azure prefixes.
                    $null = New-NetIPAddress -InterfaceAlias onprem -IPAddress $Ip -PrefixLength $PrefixLength
                }
                foreach ($r in $Routes) {
                    if (!(Get-NetRoute -DestinationPrefix $r -ErrorAction SilentlyContinue)) {
                        $null = New-NetRoute -DestinationPrefix $r -InterfaceAlias onprem -NextHop $Gateway
                    }
                }
                Set-DnsClientServerAddress -InterfaceAlias onprem -ServerAddresses $Dns
                Disable-NetAdapterBinding -Name onprem -ComponentID ms_tcpip6
                Enable-NetFirewallRule -Name FPS-ICMP4-ERQ-In -ErrorAction SilentlyContinue
                Set-ItemProperty 'HKLM:\SOFTWARE\Microsoft\ServerManager' -Name DoNotOpenServerManagerAtLogon -Value 1
                "$env:COMPUTERNAME " + (Get-NetIPAddress -InterfaceAlias onprem -AddressFamily IPv4).IPAddress
            } -Arguments @($mac, $g.Ip, $prefixLength, $Cfg.onpremGateway, $azurePrefixes, $Cfg.dnsServer)
        }
        Get-VM | Select-Object Name, State, @{n='MemGb';e={$_.MemoryAssigned/1GB}} | Format-Table -AutoSize
    }
    Dns {
        # On-premises DNS: authoritative for nothing public. The Azure Arc zones that have a private endpoint are
        # forwarded to the DNS Private Resolver; every other name fails, because there are no forwarders or root hints.
        Invoke-Guest DNS01 {
            param($Resolver)
            if (!(Get-WindowsFeature DNS).Installed) { $null = Install-WindowsFeature DNS -IncludeManagementTools }
            Get-DnsServerRootHint | Remove-DnsServerRootHint -Force -ErrorAction SilentlyContinue
            $fwd = Get-DnsServerForwarder
            if ($fwd.IPAddress) { Remove-DnsServerForwarder -IPAddress $fwd.IPAddress -Force }
            Set-DnsServerForwarder -UseRootHint $false
            foreach ($z in 'his.arc.azure.com', 'guestconfiguration.azure.com', 'privatelink.his.arc.azure.com', 'privatelink.guestconfiguration.azure.com') {
                if (!(Get-DnsServerZone -Name $z -ErrorAction SilentlyContinue)) {
                    Add-DnsServerConditionalForwarderZone -Name $z -MasterServers $Resolver
                }
            }
            Clear-DnsServerCache -Force
            Get-DnsServerZone | Where-Object ZoneType -eq Forwarder | Select-Object ZoneName, @{n='MasterServers';e={$_.MasterServers.IPAddressToString -join ','}} | Format-Table -AutoSize | Out-String
            "Root hints: $(@(Get-DnsServerRootHint).Count); forwarders: $(@((Get-DnsServerForwarder).IPAddress | Where-Object { $_ }).Count)"
        } -Arguments @($Cfg.resolverIp)
    }
    Sql {
        Set-VMDvdDrive -VMName SQL01 -Path "$mediaDir\SQL2022-Dev.iso"
        $installed = Invoke-Guest SQL01 { [bool](Get-Service MSSQLSERVER -ErrorAction SilentlyContinue) }
        if (!$installed) {
            $body = @'
param($Data)
$setup = Get-Volume | Where-Object { $_.DriveType -eq 'CD-ROM' -and $_.DriveLetter } | ForEach-Object { "$($_.DriveLetter):\setup.exe" } | Where-Object { Test-Path $_ } | Select-Object -First 1
if (!$setup) { throw 'SQL Server setup media not mounted.' }
$p = Start-Process -FilePath $setup -ArgumentList $Data.arguments -Wait -PassThru -NoNewWindow
if ($p.ExitCode -notin 0, 3010) {
    $summary = 'C:\Program Files\Microsoft SQL Server\160\Setup Bootstrap\Log\Summary.txt'
    $lines = if (Test-Path $summary) { (Get-Content $summary | Where-Object { $_ -match 'Exit code|Exit message|Failure' } | Select-Object -First 10) -join ' | ' }
    throw "SQL Server Setup exit $($p.ExitCode): $lines"
}
"SQL Server Setup exit $($p.ExitCode)"
'@
            $arguments = '/Q /ACTION=Install /IACCEPTSQLSERVERLICENSETERMS /UpdateEnabled=False /FEATURES=SQLENGINE /INSTANCENAME=MSSQLSERVER ' +
                '/SQLSYSADMINACCOUNTS="BUILTIN\Administrators" /TCPENABLED=1 /SQLSVCINSTANTFILEINIT=True'
            Invoke-GuestTask SQL01 $body @{ arguments = $arguments } 60
        }
        Set-VMDvdDrive -VMName SQL01 -Path $null
        Invoke-Guest SQL01 {
            $v = & sqlcmd.exe -S localhost -E -h -1 -W -Q "SET NOCOUNT ON; SELECT CAST(SERVERPROPERTY('ProductVersion') AS nvarchar(30)) + ' ' + CAST(SERVERPROPERTY('Edition') AS nvarchar(60))"
            "SQL01 MSSQLSERVER: $($v -join ' ')"
        }
    }
    Arc {
        Copy-VMFile -Name SQL01 -SourcePath "$mediaDir\AzureConnectedMachineAgent.msi" -DestinationPath 'C:\Lab\Media\AzureConnectedMachineAgent.msi' -CreateFullPath -FileSource Host -Force
        Invoke-Guest SQL01 {
            param($Token, $Cfg, $Proxy)
            $agent = "$env:ProgramFiles\AzureConnectedMachineAgent\azcmagent.exe"
            if (!(Test-Path $agent)) {
                $p = Start-Process msiexec.exe -ArgumentList '/i C:\Lab\Media\AzureConnectedMachineAgent.msi /qn /l*v C:\Lab\arc-install.log' -Wait -PassThru
                if ($p.ExitCode -notin 0, 3010) { throw "Arc agent install exit $($p.ExitCode)." }
            }
            # Public endpoints go to the Azure Firewall explicit proxy; Arc endpoints bypass it and use the private endpoint.
            $null = & $agent config set proxy.url $Proxy
            $null = & $agent config set proxy.bypass Arc
            $show = & $agent show --json | ConvertFrom-Json
            if ($show.status -ne 'Connected') {
                $out = & $agent connect --access-token $Token --subscription-id $Cfg.subscription --resource-group $Cfg.resourceGroup `
                    --tenant-id $Cfg.tenant --location $Cfg.location --cloud AzureCloud --private-link-scope $Cfg.privateLinkScopeId `
                    --resource-name $env:COMPUTERNAME --tags 'lab=arc-private-path' 2>&1 | Out-String
                if ($LASTEXITCODE -ne 0) { throw "azcmagent connect failed: $($out.Substring([Math]::Max(0, $out.Length - 2000)))" }
                $show = & $agent show --json | ConvertFrom-Json
            }
            (& $agent config list 2>&1 | Out-String).Trim()
            "SQL01 arc=$($show.status) agent=$($show.agentVersion) resource=$($show.resourceName)"
        } -Arguments @($Sec.armToken, $Cfg, $proxy)
    }
    Test {
        # Simple functional checks, run inside SQL01 (the Arc-enabled server).
        $results = Invoke-Guest SQL01 {
            param($Proxy, $Location, $PublicIp)
            $r = [ordered]@{}
            $r.routes = Get-NetRoute -AddressFamily IPv4 -InterfaceAlias onprem | Where-Object { $_.DestinationPrefix -notlike '224.*' -and $_.DestinationPrefix -notlike '255.*' } |
                Sort-Object DestinationPrefix | ForEach-Object { "$($_.DestinationPrefix) -> $($_.NextHop)" }
            $r.defaultRoute = [bool](Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue)
            $r.dns = foreach ($n in 'gbl.his.arc.azure.com', 'agentserviceapi.guestconfiguration.azure.com', "$Location-gas.guestconfiguration.azure.com", 'management.azure.com', 'login.microsoftonline.com', 'www.bing.com') {
                $a = try { (Resolve-DnsName $n -Type A -DnsOnly -ErrorAction Stop | Where-Object Type -eq A).IPAddress -join ',' } catch { 'NO ANSWER: ' + $_.Exception.Message.Split([Environment]::NewLine)[0] }
                "$n = $a"
            }
            $c = [Net.Sockets.TcpClient]::new()
            $r.directToPublicIp = try { if ($c.ConnectAsync($PublicIp, 443).Wait(5000)) { "$PublicIp`:443 CONNECTED" } else { "$PublicIp`:443 timeout" } } catch { "$PublicIp`:443 " + $_.Exception.GetBaseException().Message } finally { $c.Dispose() }
            $r.proxy = foreach ($u in 'https://management.azure.com/metadata/endpoints?api-version=2022-09-01', 'https://login.microsoftonline.com/common/discovery/keys', 'https://www.bing.com/') {
                $code = try { (Invoke-WebRequest $u -Proxy $Proxy -UseBasicParsing -TimeoutSec 20).StatusCode } catch {
                    if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { $_.Exception.GetBaseException().Message } }
                "$u via proxy = $code"
            }
            $agent = "$env:ProgramFiles\AzureConnectedMachineAgent\azcmagent.exe"
            $show = & $agent show --json | ConvertFrom-Json
            $r.arcStatus = "status=$($show.status) agent=$($show.agentVersion) lastHeartbeat=$($show.lastHeartbeat)"
            $check = & $agent check --location $Location --enable-pls-check --extensions sql 2>&1 | ForEach-Object { "$_" } | Where-Object { $_ -match '^\w+\s*\|https' }
            # Keep the output short: Run Command returns only the last 4 KB.
            $r.arcCheck = @($check | ForEach-Object {
                $c = $_ -split '\|' | ForEach-Object { $_.Trim() }
                "$($c[1] -replace '^https://') reachable=$($c[2]) private=$($c[3]) proxy=$($c[5])"
            })
            $r.services = (Get-Service | Where-Object { $_.Name -match 'SqlServerExtension|himds|GCArcService|ExtensionService' } |
                ForEach-Object { "$($_.Name)=$($_.Status)" }) -join ', '
            [pscustomobject]$r
        } -Arguments @($proxy, $Cfg.location, $Cfg.publicIp)
        $results | Select-Object * -ExcludeProperty PSComputerName, RunspaceId, PSShowComputerName | ConvertTo-Json -Depth 4 -Compress
    }
    Status {
        Get-VM | Select-Object Name, State, Uptime | Format-Table -AutoSize
        Get-NetIPInterface -AddressFamily IPv4 | Where-Object Forwarding -eq Enabled | Select-Object InterfaceAlias, Forwarding | Format-Table -AutoSize
    }
    Exec {
        # Ad hoc diagnostics: runs the script block passed in $Cfg.exec on the host.
        & ([scriptblock]::Create($Cfg.exec)) | Out-String -Width 220
    }
    default { throw "Unknown phase $Phase." }
}
