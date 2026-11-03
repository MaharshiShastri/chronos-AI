
# Run PowerShell as Administrator

# ==============================
# CONFIGURATION
# ==============================

$InterfaceAlias = "Ethernet"
$IPAddress      = "192.168.1.50"
$PrefixLength   = 24
$Gateway        = "192.168.1.1"
$DNS            = @("1.1.1.1", "8.8.8.8")
$LANSubnet      = "192.168.1.0/24"

# ==============================
# ADMIN CHECK
# ==============================

$principal = New-Object Security.Principal.WindowsPrincipal(
    [Security.Principal.WindowsIdentity]::GetCurrent()
)

if (-not $principal.IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
)) {
    throw "Run this script as Administrator."
}

# ==============================
# NETWORK CONFIGURATION
# ==============================

$adapter = Get-NetAdapter -Name $InterfaceAlias -ErrorAction Stop

# Configure static IP
New-NetIPAddress `
    -InterfaceAlias $InterfaceAlias `
    -IPAddress $IPAddress `
    -PrefixLength $PrefixLength `
    -DefaultGateway $Gateway

# Configure DNS
Set-DnsClientServerAddress `
    -InterfaceAlias $InterfaceAlias `
    -ServerAddresses $DNS

# ==============================
# FIREWALL CONFIGURATION
# ==============================

Set-NetFirewallProfile `
    -Profile Domain,Private,Public `
    -DefaultInboundAction Block

# Remove previous custom SMB rules
Get-NetFirewallRule -DisplayName "LAN Only SMB" `
    -ErrorAction SilentlyContinue |
    Remove-NetFirewallRule

# Allow SMB only from the configured LAN
New-NetFirewallRule `
    -DisplayName "LAN Only SMB" `
    -Direction Inbound `
    -Protocol TCP `
    -LocalPort 445 `
    -RemoteAddress $LANSubnet `
    -Action Allow `
    -Profile Domain,Private

# Block SMB from all other sources
New-NetFirewallRule `
    -DisplayName "Block External SMB" `
    -Direction Inbound `
    -Protocol TCP `
    -LocalPort 445 `
    -Action Block `
    -Profile Any

Write-Host "Network and SMB firewall configuration completed."
