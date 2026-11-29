<#
.SYNOPSIS
    Add (or with -Remove, delete) the Windows Firewall rules of the AiSignX server. Run as administrator.

.DESCRIPTION
    Two inbound TCP rules in the group "AiSignX Server", for the HTTPS port and the restricted HTTP port:
      "AiSignX Server (Private)"  Private networks, only from the local subnet
      "AiSignX Server (Domain)"   Domain networks, from anywhere
    Public networks never get a rule: on a Public network make the network Private (Settings > Network) first.
    The rules are bound to the ports, not to the program or the service: the service runs python.exe through
    the WinSW wrapper and a junction, and a rule bound to either has not been tested (docs/server-setup.md).
    Existing rules of the group are removed first, so running this again with other ports replaces them.
#>
[CmdletBinding()]
param(
    [int]$HttpsPort = 8443,
    [int]$HttpPort = 5000,
    [switch]$Remove
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ServerSetup.Common.ps1')

Get-NetFirewallRule -Group $FirewallGroup -ErrorAction SilentlyContinue | Remove-NetFirewallRule
if ($Remove) { Write-Step 'Removed the AiSignX Server firewall rules.'; return }

$ports = @($HttpsPort, $HttpPort | Where-Object { $_ -gt 0 } | Sort-Object -Unique)
foreach ($p in $ports) { if ($p -lt 1 -or $p -gt 65535) { throw "Bad port $p" } }
if (-not $ports) { throw 'No port to open.' }
$common = @{ Group = $FirewallGroup; Direction = 'Inbound'; Protocol = 'TCP'; LocalPort = ($ports | ForEach-Object { "$_" }); Action = 'Allow' }
New-NetFirewallRule @common -DisplayName "$FirewallGroup (Private)" -Profile Private -RemoteAddress LocalSubnet `
    -Description 'AiSignX server: screens and admin browsers on this private network (local subnet only).' | Out-Null
New-NetFirewallRule @common -DisplayName "$FirewallGroup (Domain)" -Profile Domain `
    -Description 'AiSignX server: screens and admin browsers on the domain network.' | Out-Null
Write-Step "Firewall: TCP $($ports -join ', ') open on Private (local subnet) and Domain networks."
