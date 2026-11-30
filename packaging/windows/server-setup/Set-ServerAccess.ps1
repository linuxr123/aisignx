<#
.SYNOPSIS
    Set the folder permissions of an AiSignX server install (run as administrator; the setup program runs it).

.DESCRIPTION
    Program folder (<install>, e.g. C:\Program Files\AiSignX\Server; never its parent, which also holds the
    Windows agent): Administrators and SYSTEM full control; NT SERVICE\AiSignX and Users read and execute.
    Nothing there is writable by the service.

    Data folder (e.g. C:\ProgramData\AiSignXServer), owned by Administrators, no access for Users:
      the folder itself and config\ (aisignx.env): Administrators and SYSTEM full control, the service read only.
      instance, uploads, downloads, backups, logs, plugin-cache, tls: the service may create, change and delete
      files and folders inside them, but not rename or delete the folders themselves (it cannot swap one for a link).
      tls\ca.key and tls\server.key (made by the service on its first start) inherit that: readable only by the
      service, Administrators and SYSTEM. An OWNER RIGHTS rule there takes away the owner's implicit right to
      change permissions, so files the service makes (and owns) stay under these rules.
      Everything in instance\, tls\ and config\ is owned by Administrators and has only the rules its folder
      hands down (per item, links not followed), so a converted install's files no longer belong to LOCAL
      SERVICE and keep no rule it added. In the other folders only the owner of a converted install's items
      changes (Install-Server.ps1).
      setup-backups\ (setup's own data copies) keeps its own rules: Administrators and SYSTEM only.

    The data folder itself is locked first (Lock-DataRoot: never reset, so it never inherits ProgramData's rules
    for a moment); every other folder's rules are rebuilt from scratch (/reset, then only the rules above), so
    rules from an older install do not stay. Folders and files that are links, or a data folder that Administrators
    or SYSTEM do not own, are refused. icacls runs with /L and never with /T (see ServerSetup.Common.ps1).
    The service's SID is computed from its name, so this works before the service exists.

.PARAMETER DryRun
    Print the icacls commands instead of running them (needs no administrator rights).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$InstallDir,
    [Parameter(Mandatory = $true)][string]$DataDir,
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ServerSetup.Common.ps1')
. (Join-Path $PSScriptRoot 'ServerSetup.Folders.ps1')
$script:SetupDryRun = [bool]$DryRun

Assert-SafePath $InstallDir 'The program folder'
Assert-SafePath $DataDir 'The data folder'
if ((Test-Inside $DataDir $InstallDir) -or (Test-Inside $InstallDir $DataDir)) { throw 'The data folder and the program folder must be separate.' }
$svc = Get-ServiceSid $ServiceName

# Program folder.
Write-Step "Permissions: $InstallDir (read-only to the service)"
Assert-NotLink $InstallDir
Set-Permissions $InstallDir /setowner "*$SidAdmins"
Set-Permissions $InstallDir /reset
Set-Permissions $InstallDir /inheritance:r /grant:r "*${SidAdmins}:(OI)(CI)F" "*${SidSystem}:(OI)(CI)F" "*${svc}:(OI)(CI)RX" "*${SidUsers}:(OI)(CI)RX"

# Data folder.
Write-Step "Permissions: $DataDir (the service writes only in its own folders)"
foreach ($p in @($DataDir) + @('config') + $WritableDataDirs) {
    $full = if ($p -eq $DataDir) { $DataDir } else { Join-Path $DataDir $p }
    if (-not (Test-Path -LiteralPath $full)) { if ($DryRun) { continue } throw "$full is missing (setup makes it first)." }
    Assert-NotLink $full
    if (-not (Get-Item -LiteralPath $full -Force).PSIsContainer) { throw "$full is a file, not a folder." }
}
if (-not $DryRun -and -not (Test-TrustedOwner $DataDir)) {
    throw "$DataDir is not owned by Administrators or SYSTEM, so it may not be what setup made. Check it, then take it over (icacls `"$DataDir`" /setowner *$SidAdmins) and run setup again."
}
Lock-DataRoot $DataDir

$config = Join-Path $DataDir 'config'
Set-Permissions $config /setowner "*$SidAdmins"
Set-Permissions $config /reset      # inherits: Administrators, SYSTEM full; the service read only
$envFile = Join-Path $config 'aisignx.env'
if (Test-Path -LiteralPath $envFile) { Assert-NotLink $envFile }
Set-TreeOwner $config -Reset   # aisignx.env and the marker: only the rules config\ hands down

foreach ($d in $WritableDataDirs) {
    $full = Join-Path $DataDir $d
    Set-Permissions $full /setowner "*$SidAdmins"
    Set-Permissions $full /reset
    # (RX,W) on the folder itself: list, add files and folders, but not delete or rename it. M on everything inside.
    # OWNER RIGHTS: an item's owner (the service, for what it makes) gets only RX from owning it, not WRITE_DAC.
    Set-Permissions $full /grant "*${svc}:(RX,W)" "*${svc}:(OI)(CI)(IO)M" "*${SidOwnerRights}:(OI)(CI)(IO)RX"
}
# Key files must be plain files.
foreach ($k in 'ca.key', 'server.key') {
    $kf = Join-Path (Join-Path $DataDir 'tls') $k
    if (-not (Test-Path -LiteralPath $kf)) { continue }
    if ((Test-Link $kf) -or (Get-Item -LiteralPath $kf -Force).PSIsContainer) { throw "$kf is not a plain file. Check the tls folder." }
}
# The database, secret keys and certificate keys: owned by Administrators, not by whoever made them, and only the
# rules their folder hands down (explicit rules an earlier owner added, such as LOCAL SERVICE on a converted
# install, go; the key files then inherit tls\'s private rules).
foreach ($d in 'instance', 'tls') { Set-TreeOwner (Join-Path $DataDir $d) -Reset }

if ($DryRun) { $script:SetupDryRunLog | ForEach-Object { Write-Host "  [dry run] $_" } }
Write-Host "    Service account NT SERVICE\$ServiceName ($svc): read-only program folder, writes only in its data folders."
