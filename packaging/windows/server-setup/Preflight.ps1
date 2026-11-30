<#
.SYNOPSIS
    Checks for the setup program before it copies anything (run as administrator from {tmp}).
    Exit 0: fine. Exit 3: a port is in use by another program. Exit 4: the service would not stop. Exit 5: the
    install or data folder is refused. Exit 1: other. The reason goes to -ResultFile as one line.

.DESCRIPTION
    With -DataDir (and -InstallDir) it first checks the folders, before stopping anything (ServerSetup.Folders.ps1):
    the install folder must be new, empty or the one the registry names, with safe folders above it; an existing
    AiSignX service must run from it; the data folder must be new, empty, or marked by setup (convert: the old
    install's folder), and not shared with the Windows player. -Convert: the old install must pass
    Get-LegacyProblem (its run-server.ps1, program folder and data folder are what an administrator made).
    -Stop stops a running AiSignX service first (an upgrade or repair replaces its files); with -Convert it
    instead disables and stops the old install-server.ps1 server (its scheduled tasks, its Python and nginx).
    Ports that this install's own Python listens on count as free; so do -FreePorts (the old server's ports,
    before -Stop frees them).
    -Restart undoes -Stop when setup ends before Install-Server.ps1 ran (cancelled, or the copy failed): it
    starts the AiSignX service again, or with -Convert enables and starts the old server.
#>
[CmdletBinding()]
param(
    [string]$Ports = '',                               # "8443,5000" (powershell -File passes one string)
    [string]$InstallDir = '',
    [string]$DataDir = '',
    [string]$RegistryKey = 'HKLM:\SOFTWARE\AiSignX\Server',     # for tests
    [switch]$Stop,
    [switch]$Convert,
    [string]$FreePorts = '',
    [switch]$Restart,
    [Parameter(Mandatory = $true)][string]$ResultFile
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ServerSetup.Common.ps1')
. (Join-Path $PSScriptRoot 'ServerSetup.Upgrade.ps1')
. (Join-Path $PSScriptRoot 'ServerSetup.Folders.ps1')
function Done([int]$Code, [string]$Text) { [IO.File]::WriteAllText($ResultFile, $Text, (New-Object Text.ASCIIEncoding)); exit $Code }
function Get-PortList([string]$Text) { @($Text -split '[,\s]+' | Where-Object { $_ } | ForEach-Object { [int]$_ }) }
try {
    if ($Restart) {
        if ($Convert) {
            $legacy = Find-LegacyInstall
            if ($legacy -and -not (Get-Service -Name $ServiceName -ErrorAction SilentlyContinue)) { Start-LegacyServer $legacy; Done 0 'started the old server again' }
        } elseif (Get-Service -Name $ServiceName -ErrorAction SilentlyContinue) {
            Start-Service -Name $ServiceName -ErrorAction SilentlyContinue
            Done 0 'started the AiSignX service again'
        }
        Done 0 'nothing to restart'
    }
    if ($DataDir) {
        if (-not $InstallDir) { Done 1 '-DataDir needs -InstallDir.' }
        $reg = Get-ItemProperty -LiteralPath $RegistryKey -ErrorAction SilentlyContinue
        $value = { param($n) if ($reg -and $reg.PSObject.Properties[$n]) { [string]$reg.$n } else { '' } }
        $regInstall = & $value 'InstallDir'
        if ($regInstall -and -not (Test-Path -LiteralPath $regInstall -PathType Container)) { $regInstall = '' }
        if ($regInstall -and -not $Convert -and $InstallDir -ine $regInstall.TrimEnd('\')) {
            Done 5 "AiSignX Server is installed in $regInstall. Setup upgrades it there; it cannot move it to $InstallDir."
        }
        $problem = Get-InstallDirProblem $InstallDir $regInstall
        if ($problem) { Done 5 $problem }
        $servicePath = Get-ServicePathName
        if ($servicePath -and -not (Test-ServiceInFolder $servicePath $InstallDir)) {
            Done 5 "The AiSignX service runs $servicePath, which is not in $InstallDir. Setup upgrades an install only in its own folder."
        }
        if ($Convert) {
            $legacy = Find-LegacyInstall
            if (-not $legacy) { Done 5 'No install made by install-server.ps1 was found, so there is nothing to convert.' }
            $problem = Get-LegacyProblem $legacy
            if ($problem) { Done 5 "Setup does not convert this install: $problem" }
            if ($DataDir -ine $legacy.DataDir) { Done 5 "The old install keeps its data in $($legacy.DataDir); a conversion keeps that folder." }
        }
        $mode = if ($Convert) { 'convert' } elseif ($regInstall) { 'existing' } else { 'fresh' }
        $problem = Get-DataDirProblem $DataDir $mode (& $value 'DataId') (& $value 'DataDir')
        if ($problem) { Done 5 $problem }
    }
    if ($Stop) {
        if ($Convert) {
            $legacy = Find-LegacyInstall
            if ($legacy) { Stop-LegacyServer $legacy }
        }
        $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status -ne 'Stopped') {
            Stop-Service -Name $ServiceName -Force -ErrorAction SilentlyContinue
            try { $svc.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(60)) } catch { Done 4 'The AiSignX service did not stop within 60 seconds.' }
        }
    }
    $free = if ($Stop) { @() } else { Get-PortList $FreePorts }
    foreach ($p in Get-PortList $Ports) {
        if ($free -contains $p) { continue }
        $users = @(Get-PortUsers $p $InstallDir)
        # A server just stopped may hold its port for a moment.
        for ($i = 0; $Stop -and $users.Count -and $i -lt 15; $i++) { Start-Sleep -Seconds 1; $users = @(Get-PortUsers $p $InstallDir) }
        if ($users.Count) {
            $hint = if ($Stop -and $Convert) { ' (the old AiSignX server did not stop?)' } else { '' }
            Done 3 "Port $p is in use by $($users -join ', ')$hint. Choose another port or stop that program."
        }
    }
    Done 0 'ok'
} catch {
    Done 1 ($_.Exception.Message -replace '[\r\n]+', ' ')
}
