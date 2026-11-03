#Requires -RunAsAdministrator
<#
    Set-LAN-SMB.ps1
    Static 192.168.0.100/24, SMB enabled, reachable ONLY from 192.168.0.0/24
    on the chosen adapter. Reversible.
#>
[CmdletBinding()]
param(
    [string] $InterfaceAlias,
    [string] $Address      = '192.168.0.100',
    [int]    $PrefixLength = 24,
    [string] $Gateway      = '192.168.0.1',
    [string] $DnsServer    = '192.168.0.1',
    [string] $AllowedCidr  = '192.168.0.0/24',
    [switch] $NoGateway,
    [switch] $SkipConflictCheck,
    [switch] $EnableSMB1,
    [switch] $DisableIPv6
)

$ErrorActionPreference = 'Stop'
$StateDir = Join-Path $env:ProgramData 'SMB-LAN'
New-Item -ItemType Directory -Path $StateDir -Force | Out-Null
Start-Transcript -Path (Join-Path $StateDir 'setup.log') -Append | Out-Null

try {
    # ---- 0. Adapter -------------------------------------------------------
    if (-not $InterfaceAlias) {
        $InterfaceAlias = (Get-NetRoute -DestinationPrefix '0.0.0.0/0' |
            Sort-Object RouteMetric | Select-Object -First 1).InterfaceAlias
    }
    if (-not $InterfaceAlias) { throw 'No adapter detected. Pass -InterfaceAlias.' }
    Write-Host "[*] Target adapter: $InterfaceAlias"

    # ---- 1. Conflict check ------------------------------------------------
    if (-not $SkipConflictCheck) {
        Write-Host "[*] Probing $Address for an existing host..."
        if (Test-Connection -ComputerName $Address -Count 2 -Quiet -ErrorAction SilentlyContinue) {
            Write-Host "[!] $Address already answers ping. It may be a live host or in the DHCP pool." -ForegroundColor Yellow
            Write-Host "    Reserve it on the router, or re-run with -SkipConflictCheck."
            $answer = Read-Host '    Continue anyway? (y/N)'
            if ($answer -notmatch '^[Yy]') { throw 'Aborted by user.' }
        } else {
            Write-Host '[+] Address appears free.'
        }
    }

    # ---- 2. Backup --------------------------------------------------------
    [ordered]@{
        Timestamp      = (Get-Date).ToString('o')
        InterfaceAlias = $InterfaceAlias
        IPAddresses    = @(Get-NetIPAddress -InterfaceAlias $InterfaceAlias -AddressFamily IPv4 |
                            Select-Object IPAddress, PrefixLength)
        Routes         = @(Get-NetRoute -InterfaceAlias $InterfaceAlias -AddressFamily IPv4 |
                            Select-Object DestinationPrefix, NextHop, RouteMetric)
        DnsServers     = @((Get-DnsClientServerAddress -InterfaceAlias $InterfaceAlias -AddressFamily IPv4).ServerAddresses)
        DhcpEnabled    = (Get-NetIPInterface -InterfaceAlias $InterfaceAlias -AddressFamily IPv4).Dhcp
        NetCategory    = (Get-NetConnectionProfile -InterfaceAlias $InterfaceAlias -ErrorAction SilentlyContinue).NetworkCategory
        FwRules        = @(Get-NetFirewallRule -DisplayName 'SMB-LAN *' -ErrorAction SilentlyContinue |
                            Select-Object DisplayName, Enabled)
    } | ConvertTo-Json -Depth 6 | Set-Content (Join-Path $StateDir 'backup.json') -Encoding UTF8

    # ---- 3. Address -------------------------------------------------------
    Set-NetIPInterface -InterfaceAlias $InterfaceAlias -AddressFamily IPv4 -Dhcp Disabled
    Remove-NetIPAddress -InterfaceAlias $InterfaceAlias -AddressFamily IPv4 -Confirm:$false -ErrorAction SilentlyContinue
    Remove-NetRoute     -InterfaceAlias $InterfaceAlias -AddressFamily IPv4 -Confirm:$false -ErrorAction SilentlyContinue

    $ip = @{ InterfaceAlias = $InterfaceAlias; IPAddress = $Address; PrefixLength = $PrefixLength }
    if (-not $NoGateway) { $ip['DefaultGateway'] = $Gateway }
    New-NetIPAddress @ip | Out-Null

    if ($DnsServer -and -not $NoGateway) {
        Set-DnsClientServerAddress -InterfaceAlias $InterfaceAlias -ServerAddresses $DnsServer
    }

    # Private profile so inbound rules actually apply by default
    Get-NetConnectionProfile -InterfaceAlias $InterfaceAlias -ErrorAction SilentlyContinue |
        Set-NetConnectionProfile -NetworkCategory Private

    if ($DisableIPv6) {
        Disable-NetAdapterBinding -Name $InterfaceAlias -ComponentID ms_tcpip6
        Write-Host '[+] IPv6 disabled on adapter.'
    }

    # ---- 4. SMB service ---------------------------------------------------
    Set-Service -Name LanmanServer -StartupType Automatic
    Start-Service -Name LanmanServer -ErrorAction SilentlyContinue
    Set-SmbServerConfiguration -EnableSMB2Protocol $true -Force
    if ($EnableSMB1) {
        Set-SmbServerConfiguration -EnableSMB1Protocol $true -Force
        Write-Host '[+] SMB1 enabled.'
    }

    # ---- 5. Firewall: clear old blocks, scope allows to LAN only ----------
    Get-NetFirewallRule -DisplayName 'SMB-Isolation Block *' -ErrorAction SilentlyContinue |
        Remove-NetFirewallRule
    Get-NetFirewallRule -DisplayName 'SMB-LAN *' -ErrorAction SilentlyContinue |
        Remove-NetFirewallRule

    # Untick the broad built-in group so only our scoped rules remain
    Get-NetFirewallRule -DisplayGroup 'File and Printer Sharing' |
        Disable-NetFirewallRule

    $rules = @(
        @{ N = 'SMB-LAN Allow TCP 445'; P = 'TCP'; Port = 445 },
        @{ N = 'SMB-LAN Allow TCP 139'; P = 'TCP'; Port = 139 },
        @{ N = 'SMB-LAN Allow UDP 137'; P = 'UDP'; Port = 137 },
        @{ N = 'SMB-LAN Allow UDP 138'; P = 'UDP'; Port = 138 }
    )
    foreach ($r in $rules) {
        New-NetFirewallRule -DisplayName $r.N -Direction Inbound -Protocol $r.P `
            -LocalPort $r.Port -RemoteAddress $AllowedCidr -InterfaceAlias $InterfaceAlias `
            -Action Allow -Profile Any -Enabled True | Out-Null
    }
    Write-Host "[+] Inbound SMB allowed from $AllowedCidr on $InterfaceAlias only."
    Write-Host '    Default inbound policy blocks everything else.'

    # ---- 6. Verify --------------------------------------------------------
    Write-Host "`n=== Result ===" -ForegroundColor Cyan
    Get-NetIPAddress -InterfaceAlias $InterfaceAlias -AddressFamily IPv4 |
        Select-Object InterfaceAlias, IPAddress, PrefixLength, PrefixOrigin | Format-Table -AutoSize
    Get-NetRoute -InterfaceAlias $InterfaceAlias -AddressFamily IPv4 |
        Select-Object DestinationPrefix, NextHop | Format-Table -AutoSize
    Get-NetFirewallRule -DisplayName 'SMB-LAN *' |
        Select-Object DisplayName, Enabled, Action | Format-Table -AutoSize

    $listen = Get-NetTCPConnection -LocalPort 445 -State Listen -ErrorAction SilentlyContinue
    if ($listen) { Write-Host '[+] Port 445 listening.' -ForegroundColor Green }
    else         { Write-Host '[!] Port 445 not listening.' -ForegroundColor Yellow }

    if (Test-NetConnection -ComputerName 127.0.0.1 -Port 445 -InformationLevel Quiet -WarningAction SilentlyContinue) {
        Write-Host '[+] Loopback SMB OK.' -ForegroundColor Green
    }
    Write-Host "[*] Test from another LAN box: Test-NetConnection $Address -Port 445" -ForegroundColor Cyan
}
catch {
    Write-Host "`n[!] FAILED: $($_.Exception.Message)" -ForegroundColor Red
    throw
}
finally { Stop-Transcript | Out-Null }
