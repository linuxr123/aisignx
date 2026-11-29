<#
.SYNOPSIS
    Checks for the setup program before it copies anything (run as administrator from {tmp}).
    Exit 0: fine. Exit 3: a port is in use by another program. Exit 4: the service would not stop. Exit 1: other.
    The reason goes to -ResultFile as one line.

.DESCRIPTION
    -Stop stops a running AiSignX service first (an upgrade or repair replaces its files). Ports that this
    install's own Python listens on count as free.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Ports,      # "8443,5000" (powershell -File passes one string)
    [string]$InstallDir = '',
    [switch]$Stop,
    [Parameter(Mandatory = $true)][string]$ResultFile
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ServerSetup.Common.ps1')
function Done([int]$Code, [string]$Text) { [IO.File]::WriteAllText($ResultFile, $Text, (New-Object Text.ASCIIEncoding)); exit $Code }
try {
    if ($Stop) {
        $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status -ne 'Stopped') {
            Stop-Service -Name $ServiceName -Force -ErrorAction SilentlyContinue
            try { $svc.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(60)) } catch { Done 4 'The AiSignX service did not stop within 60 seconds.' }
        }
    }
    foreach ($p in @($Ports -split '[,\s]+' | Where-Object { $_ } | ForEach-Object { [int]$_ })) {
        $users = @(Get-PortUsers $p $InstallDir)
        if ($users.Count) { Done 3 "Port $p is in use by $($users -join ', '). Choose another port or stop that program." }
    }
    Done 0 'ok'
} catch {
    Done 1 ($_.Exception.Message -replace '[\r\n]+', ' ')
}
