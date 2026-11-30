<#
.SYNOPSIS
    Remove the AiSignX service, its firewall rules and what setup added to the program folder. Run as
    administrator; the uninstaller runs it before it deletes the program files.

.DESCRIPTION
    Stops and removes the AiSignX service, removes the "AiSignX Server" firewall rules, the junction
    <install>\current, the whole versions\ folder (with ffmpeg and aisignx-env-file.txt, which setup added), the
    old install-server.ps1 program files a conversion moved to <install>\legacy, and
    the files beside the wrapper (service\AiSignX.xml and WinSW's own files). The uninstaller then deletes the
    rest of the program files it installed (scripts\, the wrapper). The data folder is kept unless -PurgeData is
    given (the uninstaller asks; silent: /PURGE), and even then only when its marker config\.aisignx-data holds
    -DataId (the GUID setup stored in HKLM\SOFTWARE\AiSignX\Server); otherwise it is kept and the exit code is 3.
    Nothing outside <install> and the data folder is touched (the parent AiSignX folder may hold the Windows agent).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$InstallDir,
    [string]$DataDir = '',
    [string]$DataId = '',
    [switch]$PurgeData
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ServerSetup.Common.ps1')
. (Join-Path $PSScriptRoot 'ServerSetup.Folders.ps1')
Assert-SafePath $InstallDir 'The program folder'

$svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
if ($svc) {
    Write-Step 'Stopping and removing the AiSignX service'
    if ($svc.Status -ne 'Stopped') { Stop-Service -Name $ServiceName -Force -ErrorAction SilentlyContinue }
    $svc.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(60))
    Invoke-Checked 'sc.exe' @('delete', $ServiceName) 'sc delete'
}
# Any Python of this install still running (the wrapper normally ends it with the service).
Get-Process -Name python -ErrorAction SilentlyContinue | Where-Object { try { $_.Path -and (Test-Inside $_.Path $InstallDir) } catch { $false } } |
    Stop-Process -Force -ErrorAction SilentlyContinue

& (Join-Path $PSScriptRoot 'Set-ServerFirewall.ps1') -Remove

$current = Join-Path $InstallDir 'current'
if (Test-Link $current) { & cmd.exe /d /c rmdir "$current" }
$service = Join-Path $InstallDir 'service'
if (Test-Path -LiteralPath $service) {
    Get-ChildItem -LiteralPath $service -Force | Where-Object { $_.Name -ne 'AiSignX.exe' } | ForEach-Object { Remove-Tree $_.FullName }
}
# versions\ holds only program files (the installed ones, ffmpeg, aisignx-env-file.txt, any __pycache__ an admin's
# flask command made): remove it whole. rmdir never follows a junction or link it meets.
Remove-Tree (Join-Path $InstallDir 'versions')
# The old install-server.ps1 program files a conversion moved here (kept for one release; no data in them).
Remove-Tree (Join-Path $InstallDir 'legacy')
Write-Step 'Removed the service, the firewall rules and the files setup added.'

if ($PurgeData -and $DataDir) {
    Assert-SafePath $DataDir 'The data folder'
    if (Test-Path -LiteralPath $DataDir) {
        if (Test-Link $DataDir) { Write-Warning "$DataDir is a link; not deleting it."; exit 3 }
        # Only the folder this install made: its marker holds the GUID in the registry.
        $marker = Read-DataMarker $DataDir
        if (-not $DataId -or -not $marker -or $marker -ne $DataId.Trim().ToLowerInvariant()) {
            Write-Warning "$DataDir has no $DataMarkerFile matching this install, so it may not be its data folder; not deleting it."
            exit 3
        }
        Remove-Tree $DataDir
        Write-Step "Deleted the data folder $DataDir."
    }
} elseif ($DataDir) {
    Write-Step "Kept the data folder $DataDir (database, media, certificates, backups, logs)."
}
