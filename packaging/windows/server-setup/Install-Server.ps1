<#
.SYNOPSIS
    Finish an AiSignX server install after the setup program copied the files. Run as administrator.

.DESCRIPTION
    The setup program has put the bundle in <install>\versions\<version>, this script folder in <install>\scripts
    and the signed WinSW wrapper as <install>\service\AiSignX.exe. In this order:
      1. checks the data folder (not a link, owned by Administrators or SYSTEM when it exists) and makes its folders;
      2. writes config\aisignx.env (instance folder, ports and, with -LanHttp, AISIGNX_LAN_HTTP; other lines
         are kept) and, beside the launchers,
         aisignx-env-file.txt, which names that file;
      3. unpacks ffmpeg from the downloaded zip (-FfmpegZip) into versions\<version>\tools\ffmpeg; a failure is a
         warning, not an error: the server runs without ffmpeg;
      4. points the junction <install>\current at versions\<version>;
      5. writes service\AiSignX.xml and installs (or refreshes) the AiSignX service under NT SERVICE\AiSignX;
      6. sets the folder permissions (Set-ServerAccess.ps1) and the firewall rules (Set-ServerFirewall.ps1);
      7. starts the service, waits up to 120 seconds for /healthz on the HTTP port, and reads the one-time setup
         link from the service log.
    No Python runs here: the service migrates the database, makes its CA and certificate and prints the setup link
    itself, under its own account. The result (key=value lines: status, link, warning, error) goes to -ResultFile,
    and a transcript to <data>\logs\setup\.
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
    [Parameter(Mandatory = $true)][string]$ResultFile
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ServerSetup.Common.ps1')

$result = New-Object System.Collections.Generic.List[string]
function Save-Result { [IO.File]::WriteAllLines($ResultFile, $result.ToArray(), (New-Object Text.ASCIIEncoding)) }
function Add-Warning([string]$Text) { Write-Warning $Text; $result.Add('warning=' + ($Text -replace '[\r\n]+', ' ')) }

$transcript = $false
try {
    Assert-SafePath $InstallDir 'The program folder'
    Assert-SafePath $DataDir 'The data folder'
    if ((Test-Inside $DataDir $InstallDir) -or (Test-Inside $InstallDir $DataDir)) { throw 'The data folder and the program folder must be separate.' }
    if ($Version -notmatch '^[0-9A-Za-z.+-]+$') { throw "Bad version $Version" }
    foreach ($p in $HttpsPort, $HttpPort) { if ($p -lt 1 -or $p -gt 65535) { throw "Bad port $p" } }
    if ($HttpsPort -eq $HttpPort) { throw 'The HTTPS and HTTP ports must differ.' }
    $versionDir = Join-Path $InstallDir "versions\$Version"
    $wrapper = Join-Path $InstallDir 'service\AiSignX.exe'
    foreach ($must in (Join-Path $versionDir 'python\python.exe'), (Join-Path $versionDir 'app\aisignx\service_entry.py'), $wrapper) {
        if (-not (Test-Path -LiteralPath $must)) { throw "$must is missing: the setup program did not copy the files." }
    }

    # 1. Data folder.
    if (Test-Path -LiteralPath $DataDir) {
        Assert-NotLink $DataDir
        if (-not (Test-TrustedOwner $DataDir)) {
            throw "$DataDir exists and is not owned by Administrators or SYSTEM, so it may not be what setup made. Check it, then take it over (icacls `"$DataDir`" /setowner *$SidAdmins) and run setup again."
        }
    }
    foreach ($d in @('') + @('config') + $WritableDataDirs) {
        $full = if ($d) { Join-Path $DataDir $d } else { $DataDir }
        if (Test-Path -LiteralPath $full) { Assert-NotLink $full } else { New-Item -ItemType Directory -Path $full | Out-Null }
    }
    $setupLogs = Join-Path $DataDir 'logs\setup'
    foreach ($d in $setupLogs, (Join-Path $DataDir 'logs\service')) {
        if (Test-Path -LiteralPath $d) { Assert-NotLink $d } else { New-Item -ItemType Directory -Path $d | Out-Null }
    }
    Start-Transcript -Path (Join-Path $setupLogs ("install-{0:yyyyMMdd-HHmmss}.log" -f (Get-Date))) | Out-Null
    $transcript = $true
    Write-Step "AiSignX $Version into $InstallDir, data in $DataDir, HTTPS $HttpsPort, HTTP $HttpPort"

    # The service must be stopped before its files or the junction change (the setup program stopped it already).
    $svcObj = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    if ($svcObj -and $svcObj.Status -ne 'Stopped') { Write-Step 'Stopping the AiSignX service'; Stop-Service -Name $ServiceName -Force }

    # 2. Settings.
    $envFile = Join-Path $DataDir 'config\aisignx.env'
    Assert-NotLink $envFile
    $settings = [ordered]@{
        AISIGNX_INSTANCE_DIR = (Join-Path $DataDir 'instance')
        AISIGNX_HTTPS_PORT   = "$HttpsPort"
        AISIGNX_HTTP_PORT    = "$HttpPort"
    }
    if ($LanHttp) { $settings['AISIGNX_LAN_HTTP'] = $LanHttp }   # else an earlier choice in the file stays
    Write-EnvFile $envFile $settings
    [IO.File]::WriteAllText((Join-Path $versionDir 'aisignx-env-file.txt'), "$envFile`r`n", (New-Object Text.ASCIIEncoding))
    Write-Step "Settings: $envFile"

    # 3. ffmpeg (optional).
    $ffDir = Join-Path $versionDir 'tools\ffmpeg'
    if ($FfmpegZip) {
        try {
            if (-not (Test-Path -LiteralPath $FfmpegZip)) { throw "the download $FfmpegZip is missing" }
            $tools = Join-Path $versionDir 'tools'
            if (-not (Test-Path -LiteralPath $tools)) { New-Item -ItemType Directory -Path $tools | Out-Null }
            Expand-Ffmpeg $FfmpegZip (Join-Path $versionDir 'ffmpeg-source.json') $ffDir
            Write-Step "ffmpeg: $ffDir"
        } catch {
            Add-Warning "ffmpeg was not installed ($($_.Exception.Message)). Videos get no duration, thumbnail or TV-friendly copy until ffmpeg is added; run setup again to retry."
        }
    }
    $haveFfmpeg = (Test-Path -LiteralPath (Join-Path $ffDir 'ffmpeg.exe')) -and (Test-Path -LiteralPath (Join-Path $ffDir 'ffprobe.exe'))
    if (-not $haveFfmpeg -and -not $FfmpegZip) { Add-Warning 'ffmpeg is not installed: video conversion is off until it is added (run setup again with the ffmpeg download).' }

    # 4. current -> versions\<version>.
    Set-Junction (Join-Path $InstallDir 'current') $versionDir
    Write-Step "current -> $versionDir"

    # 5. Service.
    $xml = New-ServiceXml (Join-Path $PSScriptRoot 'AiSignX.xml.template') $InstallDir $DataDir $HttpsPort $HttpPort $haveFfmpeg
    [IO.File]::WriteAllText((Join-Path $InstallDir 'service\AiSignX.xml'), $xml, (New-Object Text.UTF8Encoding $false))
    if (Get-Service -Name $ServiceName -ErrorAction SilentlyContinue) {
        Invoke-Checked $wrapper @('refresh') 'WinSW refresh'
    } else {
        Invoke-Checked $wrapper @('install') 'WinSW install'
    }
    # Make sure of what matters, whatever WinSW did: the virtual account, delayed start, its own unrestricted service
    # SID, only the privileges it needs, and restart (failure actions) also when the process exits with an error.
    Invoke-Checked 'sc.exe' @('config', $ServiceName, 'obj=', "NT SERVICE\$ServiceName", 'start=', 'delayed-auto') 'sc config'
    Invoke-Checked 'sc.exe' @('sidtype', $ServiceName, 'unrestricted') 'sc sidtype'
    Invoke-Checked 'sc.exe' @('privs', $ServiceName, 'SeChangeNotifyPrivilege/SeCreateGlobalPrivilege') 'sc privs'
    Invoke-Checked 'sc.exe' @('failureflag', $ServiceName, '1') 'sc failureflag'
    $info = Get-CimInstance Win32_Service -Filter "Name='$ServiceName'"
    if ($info.StartName -ne "NT SERVICE\$ServiceName") { throw "The service runs as '$($info.StartName)', not NT SERVICE\$ServiceName." }
    if ($info.PathName -notlike "*$wrapper*") { throw "The service starts '$($info.PathName)', not $wrapper." }
    Write-Step "Service $ServiceName installed (NT SERVICE\$ServiceName)"

    # 6. Permissions and firewall.
    & (Join-Path $PSScriptRoot 'Set-ServerAccess.ps1') -InstallDir $InstallDir -DataDir $DataDir
    if ($Firewall) {
        & (Join-Path $PSScriptRoot 'Set-ServerFirewall.ps1') -HttpsPort $HttpsPort -HttpPort $HttpPort
        # The rules never cover Public networks.
        $public = @(Get-NetConnectionProfile -ErrorAction SilentlyContinue | Where-Object { $_.NetworkCategory -eq 'Public' } | ForEach-Object { $_.Name })
        if ($public.Count) { Add-Warning "This PC is on a Public network ($($public -join ', ')): the firewall rules do not apply there, so screens cannot connect. Make the network Private in Settings > Network & internet." }
    }
    else { & (Join-Path $PSScriptRoot 'Set-ServerFirewall.ps1') -Remove; Add-Warning 'No firewall rules were added: other devices cannot reach the server until the ports are opened (docs/server-setup.md).' }

    # 7. Start and wait for the health check. The first start makes the CA and certificate, which takes a moment.
    Write-Step 'Starting the AiSignX service'
    Start-Service -Name $ServiceName
    $healthy = $false
    $deadline = (Get-Date).AddSeconds(120)
    while ((Get-Date) -lt $deadline) {
        try {
            $r = Invoke-WebRequest -UseBasicParsing -Uri "http://127.0.0.1:$HttpPort/healthz" -TimeoutSec 5
            if ($r.StatusCode -eq 200) { $healthy = $true; break }
        } catch { }
        if ((Get-Service -Name $ServiceName).Status -eq 'Stopped') { break }
        Start-Sleep -Seconds 2
    }
    $serviceLog = Join-Path $DataDir "logs\service\$ServiceName.out.log"
    if ($healthy) { $result.Add('status=ok'); Write-Step 'The server answers.' }
    else {
        $result.Add('status=nohealth')
        Add-Warning "The server did not answer on http://127.0.0.1:$HttpPort/healthz within 120 seconds. See $DataDir\logs\service and $DataDir\logs\aisignx.log."
    }
    foreach ($l in Get-SetupLinks $serviceLog) { $result.Add("link=$l") }
    $result.Add("log=$serviceLog")
} catch {
    $result.Add('status=error')
    $result.Add('error=' + ($_.Exception.Message -replace '[\r\n]+', ' '))
    Write-Host "ERROR: $($_.Exception.Message)"
    Save-Result
    if ($transcript) { Stop-Transcript | Out-Null }
    exit 1
}
Save-Result
if ($transcript) { Stop-Transcript | Out-Null }
exit 0
