<#
.SYNOPSIS
    Finish an AiSignX server install, upgrade or conversion after the setup program copied the files. Run as
    administrator.

.DESCRIPTION
    The setup program has put the bundle in <install>\versions\<version>, the setup scripts in <install>\scripts
    (for the uninstaller) and the signed WinSW wrapper as <install>\service\AiSignX.exe, and runs this script from
    its own temp folder. The mode follows from what is there:
      fresh    no current junction (or no service): a new install;
      upgrade  current points at an older version and the service exists;
      repair   current points at this same version;
      convert  -Convert: an install made by scripts\install-server.ps1 (scheduled task, venv) becomes this one.
    In this order:
      0. checks the install folder (the folders above it give no one else write rights, everything in it is owned
         by Administrators, SYSTEM or TrustedInstaller) and that an existing AiSignX service runs from it; a
         refusal here starts the old server again (Preflight stopped it); convert: the old install must be what
         an administrator made (Get-LegacyProblem: its run-server.ps1, program folder and data folder);
      1. checks the data folder (ServerSetup.Folders.ps1: new, empty, or marked by setup; not a link; owned by
         Administrators or SYSTEM; no rights for Users or Everyone; no player files), makes it if needed and locks
         it before anything is made in it, refuses any item in it owned by another account (convert: takes over
         LOCAL SERVICE's), makes its folders and writes the marker config\.aisignx-data (its GUID also goes to
         HKLM\SOFTWARE\AiSignX\Server DataId); refuses a downgrade, and (upgrade, convert) a database server that
         is not SQLite unless -DbBackupDone;
      2. upgrade, repair, convert: stops the old server and copies instance\ (database, secret key) and the settings
         file (convert: also tls\) into <data>\setup-backups\pre-upgrade-<from>-<to>-<time> or
         pre-convert-<to>-<time> (Administrators and SYSTEM only, with the SHA-256 of each file); a failed copy
         stops here, with nothing changed;
      3. writes config\aisignx.env (convert: made from the old aisignx.env) and aisignx-env-file.txt;
      4. ffmpeg: unpacks the downloaded zip (-FfmpegZip), or keeps the previous version's copy when it is the same
         pinned build; a failure is a warning;
      5. points the junction <install>\current at versions\<version>;
      6. writes service\AiSignX.xml and installs (or refreshes) the AiSignX service under NT SERVICE\AiSignX;
      7. sets the folder permissions and the firewall rules;
      8. starts the service, which migrates the database itself, and waits for /healthz over plain HTTP and over
         HTTPS on the configured ports (120 seconds, 180 for an upgrade or a conversion);
      9. upgrade: deletes all but the last two versions; convert: removes the old scheduled tasks and firewall rules
         and moves the old program files to <install>\legacy. The newest three data copies are kept.
    If anything after step 2 fails during an upgrade, repair or conversion, it rolls back: stops the new service,
    puts the data copy back once its SHA-256 sums still match (the new version may have migrated the database),
    switches the junction back (convert:
    removes the new service and enables and starts the old scheduled tasks again) and starts the old server.
    No Python runs here. The result (key=value lines: status, mode, previous, link, warning, error) goes to
    -ResultFile, and a transcript to <data>\logs\setup\. status is ok, nohealth (fresh install only), error,
    rolledback or rollbackfailed.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$InstallDir,
    [Parameter(Mandatory = $true)][string]$Version,
    [Parameter(Mandatory = $true)][string]$DataDir,
    [int]$HttpsPort = 8443,
    [int]$HttpPort = 5000,
    [switch]$Firewall,
    [ValidateSet('', 'restricted', 'full')][string]$LanHttp = '',
    [string]$FfmpegZip = '',
    [switch]$Convert,
    [switch]$DbBackupDone,
    [Parameter(Mandatory = $true)][string]$ResultFile
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ServerSetup.Common.ps1')
. (Join-Path $PSScriptRoot 'ServerSetup.Upgrade.ps1')
. (Join-Path $PSScriptRoot 'ServerSetup.Folders.ps1')

$result = New-Object System.Collections.Generic.List[string]
function Save-Result { [IO.File]::WriteAllLines($ResultFile, $result.ToArray(), (New-Object Text.ASCIIEncoding)) }
function Add-Warning([string]$Text) { Write-Warning $Text; $result.Add('warning=' + ($Text -replace '[\r\n]+', ' ')) }
function Test-Ffmpeg([string]$Dir) { (Test-Path -LiteralPath (Join-Path $Dir 'ffmpeg.exe')) -and (Test-Path -LiteralPath (Join-Path $Dir 'ffprobe.exe')) }
function Write-ServiceXml([string]$VersionDir) {
    $xml = New-ServiceXml (Join-Path $PSScriptRoot 'AiSignX.xml.template') $InstallDir $DataDir $HttpsPort $HttpPort (Test-Ffmpeg (Join-Path $VersionDir 'tools\ffmpeg'))
    [IO.File]::WriteAllText((Join-Path $InstallDir 'service\AiSignX.xml'), $xml, (New-Object Text.UTF8Encoding $false))
}

$transcript = $false
$mode = 'fresh'; $prevTarget = ''; $prevVersion = ''; $legacy = $null; $snapshot = ''; $hasService = $false
$stoppedOld = $false; $wroteSettings = $false; $switched = $false; $serviceCreated = $false; $startedNew = $false
$lockedData = $false; $restartService = $false; $hadLocalService = $false

function Invoke-Rollback {
    # Undo steps 3 to 8 (see the description). Returns '' when the old server answers again, else what went wrong.
    $problems = New-Object System.Collections.Generic.List[string]
    Write-Step "Rolling back ($mode)"
    try { Stop-ServerService $InstallDir } catch { $problems.Add("stopping the new service: $($_.Exception.Message)") }
    if ($mode -eq 'convert' -and $serviceCreated) {
        try { Invoke-Checked 'sc.exe' @('delete', $ServiceName) 'sc delete' } catch { $problems.Add("removing the new service: $($_.Exception.Message)") }
        try { & (Join-Path $PSScriptRoot 'Set-ServerFirewall.ps1') -Remove } catch { }
    }
    if ($snapshot -and ($wroteSettings -or $startedNew)) {
        try { Restore-DataSnapshot $snapshot $DataDir; Write-Step "Put back the data copy $snapshot" }
        catch { $problems.Add("putting back the data copy $snapshot ($($_.Exception.Message)); copy it back by hand before starting the server") }
    }
    if ($mode -eq 'convert') {
        try { if ($hadLocalService) { Restore-LegacyAccess $DataDir } } catch { $problems.Add("restoring the old data folder permissions: $($_.Exception.Message)") }
        try { Start-LegacyServer $legacy } catch { $problems.Add("starting the old server: $($_.Exception.Message)") }
        Initialize-HealthProbe
        $ok = $false
        for ($i = 0; $i -lt 45 -and -not $ok; $i++) {
            $ok = [AiSignXSetup.HealthProbe]::Get("http://127.0.0.1:$($legacy.Port)/login", 5000) -eq 200
            if (-not $ok) { Start-Sleep -Seconds 2 }
        }
        if (-not $ok) { $problems.Add("the old server did not answer on http://127.0.0.1:$($legacy.Port)/ (start the scheduled task '$LegacyTaskName')") }
    } else {
        if ($switched -and $prevTarget) {
            try { Set-Junction (Join-Path $InstallDir 'current') $prevTarget; Write-ServiceXml $prevTarget }
            catch { $problems.Add("switching back to $prevTarget ($($_.Exception.Message))") }
        }
        $old = Read-EnvValues (Join-Path $DataDir 'config\aisignx.env')
        $oh = if ([string]$old['AISIGNX_HTTP_PORT'] -match '^\d+$') { [int]$old['AISIGNX_HTTP_PORT'] } else { $HttpPort }
        $os = if ([string]$old['AISIGNX_HTTPS_PORT'] -match '^\d+$') { [int]$old['AISIGNX_HTTPS_PORT'] } else { 0 }
        if ($Firewall -and ($oh -ne $HttpPort -or $os -ne $HttpsPort)) {
            try { & (Join-Path $PSScriptRoot 'Set-ServerFirewall.ps1') -HttpsPort $os -HttpPort $oh } catch { $problems.Add("firewall rules: $($_.Exception.Message)") }
        }
        try {
            Start-Service -Name $ServiceName
            if (-not (Wait-ServerHealth $oh $os 120)) { $problems.Add("the previous version did not answer on port $oh within 120 seconds") }
        } catch { $problems.Add("starting the previous version: $($_.Exception.Message)") }
    }
    return ($problems -join '; ')
}

try {
    Assert-SafePath $InstallDir 'The program folder'
    Assert-SafePath $DataDir 'The data folder'
    if ((Test-Inside $DataDir $InstallDir) -or (Test-Inside $InstallDir $DataDir)) { throw 'The data folder and the program folder must be separate.' }
    if ($Version -notmatch '^[0-9A-Za-z.+-]+$') { throw "Bad version $Version" }
    [void](ConvertTo-VersionKey $Version)
    foreach ($p in $HttpsPort, $HttpPort) { if ($p -lt 1 -or $p -gt 65535) { throw "Bad port $p" } }
    if ($HttpsPort -eq $HttpPort) { throw 'The HTTPS and HTTP ports must differ.' }
    $versionsDir = Join-Path $InstallDir 'versions'
    $versionDir = Join-Path $versionsDir $Version
    $current = Join-Path $InstallDir 'current'
    $wrapper = Join-Path $InstallDir 'service\AiSignX.exe'
    foreach ($must in (Join-Path $versionDir 'python\python.exe'), (Join-Path $versionDir 'app\aisignx\service_entry.py'), $wrapper) {
        if (-not (Test-Path -LiteralPath $must)) { throw "$must is missing: the setup program did not copy the files." }
    }

    # 0. The install folder, before anything in it runs as administrator (the WinSW wrapper, step 6).
    $hasService = [bool](Get-Service -Name $ServiceName -ErrorAction SilentlyContinue)
    # Preflight -Stop stopped the old server already: a refusal from here on (the mode is not known yet) starts it again.
    if ($hasService -or $Convert) { $restartService = $true }
    $servicePath = if ($hasService) { Get-ServicePathName } else { '' }
    if ($servicePath -and -not (Test-ServiceInFolder $servicePath $InstallDir)) {
        throw "The AiSignX service runs $servicePath, which is not in $InstallDir. Setup upgrades an install only in its own folder: run setup again without /DIR=, or uninstall that server first."
    }
    $problem = Get-InstallDirProblem $InstallDir -AfterCopy
    if ($problem) { throw $problem }

    # What is there already.
    $prevTarget = Get-JunctionTarget $current
    if ($prevTarget) {
        if (-not (Test-Inside $prevTarget $versionsDir)) { throw "$current points at $prevTarget, outside $versionsDir. Remove the junction and run setup again." }
        $prevVersion = Split-Path -Leaf $prevTarget
        if (-not (Test-Path -LiteralPath (Join-Path $prevTarget 'python\python.exe'))) { $prevTarget = ''; $prevVersion = '' }
    }
    if ($Convert) {
        $mode = 'convert'
        $legacy = Find-LegacyInstall
        if (-not $legacy) { throw 'No install made by install-server.ps1 was found, so there is nothing to convert.' }
        $problem = Get-LegacyProblem $legacy
        if ($problem) { throw "Setup does not convert this install: $problem" }
        if ($hasService) { throw "The $ServiceName service exists already, so this PC is not an install-server.ps1 install any more." }
        if ($legacy.DataDir -ine $DataDir) { throw "The old install keeps its data in $($legacy.DataDir); a conversion keeps that folder (setup was given $DataDir)." }
        if ($InstallDir -ieq $legacy.InstallDir -or (Test-Inside $legacy.App $InstallDir) -or (Test-Inside $legacy.Venv $InstallDir)) { throw "Install into a folder of its own (such as $($legacy.InstallDir)\Server), not over the old install." }
        $prevTarget = ''; $prevVersion = ''
    } elseif ($prevVersion -and $hasService) {
        $mode = if ((Compare-AppVersion $Version $prevVersion) -eq 0) { 'repair' } else { 'upgrade' }
    }
    if ($prevVersion -and (Compare-AppVersion $Version $prevVersion) -lt 0) {
        throw "AiSignX Server $prevVersion is installed, which is newer than $Version. Downgrading is not supported: restore a backup on a fresh install instead."
    }
    $result.Add("mode=$mode"); $result.Add("previous=$prevVersion")

    # 1. Data folder: checked, then locked before anything is made in it, then its owners checked.
    $reg = Get-ItemProperty -LiteralPath $SetupRegistryKey -ErrorAction SilentlyContinue
    $regId = if ($reg -and $reg.PSObject.Properties['DataId']) { [string]$reg.DataId } else { '' }
    $dataMode = if ($mode -eq 'convert') { 'convert' } elseif ($mode -eq 'fresh') { 'fresh' } else { 'existing' }
    $problem = Get-DataDirProblem $DataDir $dataMode $regId $DataDir
    if ($problem) { throw $problem }
    if (Test-Path -LiteralPath $DataDir) {
        # Before setup changes its rules (convert: LOCAL SERVICE's items are taken over below).
        Assert-DataOwners $DataDir -AllowLocalService:($mode -eq 'convert')
        $hadLocalService = Test-LegacyAccess $DataDir
    } else { New-Item -ItemType Directory -Path $DataDir | Out-Null }
    Lock-DataRoot $DataDir
    $lockedData = $true
    if ($mode -eq 'convert') {
        # install-server.ps1's server ran as LOCAL SERVICE, which owns what it made: Administrators take it over.
        Assert-DataOwners $DataDir -AllowLocalService
        Set-TreeOwner $DataDir
    }
    Assert-DataOwners $DataDir
    foreach ($d in @('config') + $WritableDataDirs) {
        $full = Join-Path $DataDir $d
        if (Test-Path -LiteralPath $full) { Assert-NotLink $full } else { New-Item -ItemType Directory -Path $full | Out-Null }
    }
    $dataId = Read-DataMarker $DataDir
    if (-not $dataId) { $dataId = [guid]::NewGuid().ToString(); Write-DataMarker $DataDir $dataId }
    if (-not (Test-Path -LiteralPath $SetupRegistryKey)) { New-Item -Path $SetupRegistryKey -Force | Out-Null }
    New-ItemProperty -Path $SetupRegistryKey -Name 'DataId' -Value $dataId -PropertyType String -Force | Out-Null
    $setupLogs = Join-Path $DataDir 'logs\setup'
    foreach ($d in $setupLogs, (Join-Path $DataDir 'logs\service')) {
        if (Test-Path -LiteralPath $d) { Assert-NotLink $d } else { New-Item -ItemType Directory -Path $d | Out-Null }
    }
    Start-Transcript -Path (Join-Path $setupLogs ("install-{0:yyyyMMdd-HHmmss}.log" -f (Get-Date))) | Out-Null
    $transcript = $true
    Write-Step "AiSignX $Version ($mode$(if ($prevVersion) { " from $prevVersion" })) into $InstallDir, data in $DataDir, HTTPS $HttpsPort, HTTP $HttpPort"
    $envFile = Join-Path $DataDir 'config\aisignx.env'
    Assert-NotLink $envFile
    $oldEnvFile = if ($legacy) { $legacy.EnvFile } else { $envFile }
    if ($mode -ne 'fresh' -and (Test-ExternalDatabase (Read-EnvValues $oldEnvFile)) -and -not $DbBackupDone) {
        throw 'This server uses a database server (AISIGNX_DATABASE_URL), which setup cannot copy or roll back. Back it up yourself, then run setup again with /DBBACKUPDONE.'
    }

    # 2. Stop the old server and copy its data.
    if ($mode -eq 'convert') { Write-Step 'Stopping the old install-server.ps1 server'; Stop-LegacyServer $legacy; $stoppedOld = $true }
    elseif ($hasService) { Write-Step 'Stopping the AiSignX service'; Stop-ServerService $InstallDir; $stoppedOld = ($mode -ne 'fresh') }
    if ($mode -ne 'fresh') {
        $items = @('instance', 'config\aisignx.env')
        $label = "pre-upgrade-$prevVersion-$Version"
        if ($mode -eq 'convert') {
            $items = @('instance', 'tls', (Split-Path -Leaf $legacy.EnvFile))
            $label = "pre-convert-$Version"
        }
        Assert-FreeSpace $DataDir ((Get-FolderBytes (Join-Path $DataDir 'instance')) + (Get-FolderBytes (Join-Path $DataDir 'tls')) + 64MB)
        try { $snapshot = New-DataSnapshot $DataDir $label $items }
        catch { throw "Copying the data before the $mode failed, so nothing was changed: $($_.Exception.Message)" }
        Write-Step "Data copy: $snapshot"
    }

    # 3. Settings.
    if ($mode -eq 'convert') {
        $conv = ConvertFrom-LegacySettings (Read-EnvValues $legacy.EnvFile) $DataDir $HttpsPort $HttpPort $legacy.NginxPort
        if ($LanHttp) { $conv.Settings['AISIGNX_LAN_HTTP'] = $LanHttp }
        if (Test-Path -LiteralPath $envFile) { Remove-Item -LiteralPath $envFile -Force }   # made from the old file each time
        Write-EnvFile $envFile $conv.Settings
        foreach ($n in $conv.Notes) { Add-Warning $n }
        if ($legacy.NginxPort) { Add-Warning "nginx is no longer used: the server serves HTTPS itself on port $HttpsPort with the same certificate (tls\server.crt). Its files stay in $DataDir\nginx; nginx's plain HTTP redirect is gone." }
    } else {
        $settings = [ordered]@{
            AISIGNX_INSTANCE_DIR = (Join-Path $DataDir 'instance')
            AISIGNX_HTTPS_PORT   = "$HttpsPort"
            AISIGNX_HTTP_PORT    = "$HttpPort"
        }
        if ($LanHttp) { $settings['AISIGNX_LAN_HTTP'] = $LanHttp }   # else an earlier choice in the file stays
        Write-EnvFile $envFile $settings
    }
    $wroteSettings = $true
    [IO.File]::WriteAllText((Join-Path $versionDir 'aisignx-env-file.txt'), "$envFile`r`n", (New-Object Text.ASCIIEncoding))
    Write-Step "Settings: $envFile"

    # 4. ffmpeg (optional).
    $ffDir = Join-Path $versionDir 'tools\ffmpeg'
    $tools = Join-Path $versionDir 'tools'
    if ($FfmpegZip) {
        try {
            if (-not (Test-Path -LiteralPath $FfmpegZip)) { throw "the download $FfmpegZip is missing" }
            if (-not (Test-Path -LiteralPath $tools)) { New-Item -ItemType Directory -Path $tools | Out-Null }
            Expand-Ffmpeg $FfmpegZip (Join-Path $versionDir 'ffmpeg-source.json') $ffDir
            Write-Step "ffmpeg: $ffDir"
        } catch {
            Add-Warning "ffmpeg was not installed ($($_.Exception.Message)). Videos get no duration, thumbnail or TV-friendly copy until ffmpeg is added; run setup again to retry."
        }
    } elseif ($prevTarget -and $prevTarget -ine $versionDir -and -not (Test-Ffmpeg $ffDir)) {
        # The same pinned build in the version before: keep it (setup skips the download then).
        $oldFf = Join-Path $prevTarget 'tools\ffmpeg'
        $pin = (Get-Content -LiteralPath (Join-Path $versionDir 'ffmpeg-source.json') -Raw | ConvertFrom-Json).sha256
        $src = Join-Path $oldFf 'SOURCE.txt'
        if ((Test-Ffmpeg $oldFf) -and (Test-Path -LiteralPath $src) -and ([IO.File]::ReadAllText($src)).Contains([string]$pin)) {
            if (-not (Test-Path -LiteralPath $tools)) { New-Item -ItemType Directory -Path $tools | Out-Null }
            Assert-NotLink $oldFf
            Copy-FolderContents $oldFf $ffDir
            Write-Step "ffmpeg: kept the copy from $prevVersion"
        }
    }
    $haveFfmpeg = Test-Ffmpeg $ffDir
    if (-not $haveFfmpeg -and -not $FfmpegZip) { Add-Warning 'ffmpeg is not installed: video conversion is off until it is added (run setup again with the ffmpeg download).' }

    # 5. current -> versions\<version>.
    Set-Junction $current $versionDir
    $switched = $true
    Write-Step "current -> $versionDir"

    # 6. Service.
    Write-ServiceXml $versionDir
    if (Get-Service -Name $ServiceName -ErrorAction SilentlyContinue) {
        Invoke-Checked $wrapper @('refresh') 'WinSW refresh'
    } else {
        Invoke-Checked $wrapper @('install') 'WinSW install'
        $serviceCreated = $true
    }
    # Make sure of what matters, whatever WinSW did: the virtual account, delayed start, its own unrestricted service
    # SID, only the privileges it needs, and restart (failure actions) also when the process exits with an error.
    Invoke-Checked 'sc.exe' @('config', $ServiceName, 'obj=', "NT SERVICE\$ServiceName", 'start=', 'delayed-auto') 'sc config'
    Invoke-Checked 'sc.exe' @('sidtype', $ServiceName, 'unrestricted') 'sc sidtype'
    Invoke-Checked 'sc.exe' @('privs', $ServiceName, 'SeChangeNotifyPrivilege/SeCreateGlobalPrivilege') 'sc privs'
    Invoke-Checked 'sc.exe' @('failureflag', $ServiceName, '1') 'sc failureflag'
    $info = Get-CimInstance Win32_Service -Filter "Name='$ServiceName'"
    if ($info.StartName -ne "NT SERVICE\$ServiceName") { throw "The service runs as '$($info.StartName)', not NT SERVICE\$ServiceName." }
    if ($info.PathName -notlike "*$wrapper*" -or -not (Test-ServiceInFolder $info.PathName $InstallDir)) { throw "The service starts '$($info.PathName)', not $wrapper." }
    Write-Step "Service $ServiceName installed (NT SERVICE\$ServiceName)"

    # 7. Permissions and firewall.
    & (Join-Path $PSScriptRoot 'Set-ServerAccess.ps1') -InstallDir $InstallDir -DataDir $DataDir
    if ($Firewall) {
        & (Join-Path $PSScriptRoot 'Set-ServerFirewall.ps1') -HttpsPort $HttpsPort -HttpPort $HttpPort
        # The rules never cover Public networks.
        $public = @(Get-NetConnectionProfile -ErrorAction SilentlyContinue | Where-Object { $_.NetworkCategory -eq 'Public' } | ForEach-Object { $_.Name })
        if ($public.Count) { Add-Warning "This PC is on a Public network ($($public -join ', ')): the firewall rules do not apply there, so screens cannot connect. Make the network Private in Settings > Network & internet." }
    }
    else { & (Join-Path $PSScriptRoot 'Set-ServerFirewall.ps1') -Remove; Add-Warning 'No firewall rules were added: other devices cannot reach the server until the ports are opened (docs/server-setup.md).' }

    # 8. Start and wait for the health check, plain HTTP and HTTPS. The service migrates the database first, and a
    #    first start makes the CA and certificate.
    Write-Step 'Starting the AiSignX service'
    $startedNew = $true
    Start-Service -Name $ServiceName
    $wait = if ($mode -eq 'fresh') { 120 } else { 180 }
    $healthy = Wait-ServerHealth $HttpPort $HttpsPort $wait
    $serviceLog = Join-Path $DataDir "logs\service\$ServiceName.out.log"
    if (-not $healthy -and $mode -ne 'fresh') {
        throw "AiSignX $Version did not answer on http://127.0.0.1:$HttpPort/healthz and https://127.0.0.1:$HttpsPort/healthz within $wait seconds (see $DataDir\logs\service and $DataDir\logs\aisignx.log)."
    }
    if ($healthy) { $result.Add('status=ok'); Write-Step 'The server answers (HTTP and HTTPS).' }
    else {
        $result.Add('status=nohealth')
        Add-Warning "The server did not answer on http://127.0.0.1:$HttpPort/healthz and https://127.0.0.1:$HttpsPort/healthz within $wait seconds. See $DataDir\logs\service and $DataDir\logs\aisignx.log."
    }

    # 9. Tidy up after a good start.
    if ($healthy -and $mode -eq 'convert') {
        foreach ($w in Remove-LegacyServer $legacy $InstallDir) { Add-Warning $w }
        Write-Step "Converted: the old scheduled tasks are removed and the old program files are in $InstallDir\legacy"
    }
    if ($healthy) {
        $names = @(Get-ChildItem -LiteralPath $versionsDir -Directory -Force | Where-Object { -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) } | ForEach-Object { $_.Name })
        foreach ($v in Get-VersionsToRemove $names $Version $prevVersion) {
            try { Remove-Tree (Join-Path $versionsDir $v); Write-Step "Deleted the old version $v" } catch { Add-Warning "Could not delete the old version $v ($($_.Exception.Message))." }
        }
        try { foreach ($g in Remove-OldSnapshots $DataDir) { Write-Step "Deleted the old data copy $g" } } catch { Add-Warning "Could not delete old data copies: $($_.Exception.Message)" }
        if ($snapshot) { $result.Add("snapshot=$snapshot") }
    }
    foreach ($l in Get-SetupLinks $serviceLog) { $result.Add("link=$l") }
    $result.Add("log=$serviceLog")
} catch {
    $msg = $_.Exception.Message -replace '[\r\n]+', ' '
    Write-Host "ERROR: $msg"
    if ($stoppedOld) {
        $problem = Invoke-Rollback
        if ($problem) {
            $result.Add('status=rollbackfailed')
            $msg = "$msg Rolling back also failed: $problem."
        } else {
            $result.Add('status=rolledback')
            $msg = "$msg Setup rolled back: the previous server runs again with its data$(if ($snapshot) { " (copy kept in $snapshot)" })."
        }
    } else {
        $result.Add('status=error')
        # Refused before anything changed (a downgrade, an external database...): the setup program's preflight
        # stopped the old server, so start it again.
        if (($mode -ne 'fresh' -or $restartService) -and -not $switched) {
            try {
                if ($Convert) {
                    # Step 1 may have locked the data folder: give the old server (LOCAL SERVICE) back the access it had.
                    if ($lockedData -and $hadLocalService) { Restore-LegacyAccess $DataDir }
                    if (-not $legacy) { $legacy = Find-LegacyInstall }   # refused at step 0, before the mode was set
                    if ($legacy) { Start-LegacyServer $legacy }
                }
                elseif ($hasService) { Start-Service -Name $ServiceName -ErrorAction Stop }
            } catch { $msg = "$msg (Starting the old server again failed too: $($_.Exception.Message))" }
        }
    }
    $result.Add('error=' + $msg)
    Write-Host $msg
    Save-Result
    if ($transcript) { Stop-Transcript | Out-Null }
    exit 1
}
Save-Result
if ($transcript) { Stop-Transcript | Out-Null }
exit 0
