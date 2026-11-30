<#
.SYNOPSIS
    Checks the upgrade, rollback and conversion helpers of the server setup (packaging\windows\server-setup\
    ServerSetup.Upgrade.ps1, Get-InstallState.ps1) without administrator rights and without changing anything
    outside a temp folder. Plain PowerShell (no Pester): each check throws on a failure.

    Covers: version order and the downgrade check, which version folders are deleted, reading an old
    install-server.ps1 install (run-server.ps1 as that script writes it, nginx's HTTPS port), turning its
    aisignx.env into the new settings, the data copy and putting it back (never through a junction), the
    loopback health probe, and Get-InstallState.ps1 on this PC and on a fake old install.
    It does not install, upgrade or convert anything: that needs administrator rights (docs/server-setup.md).
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File tools\windows-build\Test-UpgradeHelpers.ps1
#>
param([string]$Repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path,
      [string]$Work = (Join-Path ([IO.Path]::GetTempPath()) 'aisignx-upgrade-helpers-test'))
$ErrorActionPreference = 'Stop'
$dir = Join-Path $Repo 'packaging\windows\server-setup'
. (Join-Path $dir 'ServerSetup.Common.ps1')
. (Join-Path $dir 'ServerSetup.Upgrade.ps1')
if (Test-Path $Work) { cmd /c rmdir /s /q "$Work" }
New-Item -ItemType Directory $Work | Out-Null
function Assert-Equal($Actual, $Expected, [string]$What) {
    if ("$Actual" -cne "$Expected") { throw "${What}: got '$Actual', expected '$Expected'" }
}
function Assert-Throws([scriptblock]$Block, [string]$Like, [string]$What) {
    $msg = $null
    try { & $Block } catch { $msg = $_.Exception.Message }
    if ($null -eq $msg) { throw "${What}: did not throw" }
    if ($Like -and $msg -notlike $Like) { throw "${What}: threw '$msg', expected like '$Like'" }
}

# ---- Versions.
$ordered = @('2.9', '3.0.0.dev0', '3.0.0a1.dev0', '3.0.0a1', '3.0.0b2', '3.0.0rc1', '3.0.0', '3.0.0.post1.dev0', '3.0.0.post1', '3.0.1.dev3', '3.0.1', '3.0.10', '3.1')
for ($i = 0; $i -lt $ordered.Count; $i++) {
    for ($j = 0; $j -lt $ordered.Count; $j++) {
        $want = [Math]::Sign($i - $j)
        Assert-Equal (Compare-AppVersion $ordered[$i] $ordered[$j]) $want "compare $($ordered[$i]) $($ordered[$j])"
    }
}
Assert-Equal (Compare-AppVersion '3.0' '3.0.0') 0 'trailing zero'
Assert-Equal (Compare-AppVersion '3.0.0' '3.0.0+local.1') 0 'local part ignored'
Assert-Throws { ConvertTo-VersionKey 'latest' } "*not a version*" 'bad version'
Assert-Throws { ConvertTo-VersionKey '3.0.0;calc' } "*not a version*" 'version with junk'
'versions: ok'

# ---- Which version folders go.
Assert-Equal ((Get-VersionsToRemove @('3.0.0', '3.0.1', '3.0.2', '3.1.0') '3.1.0' '3.0.2') -join ',') '3.0.1,3.0.0' 'keep two'
Assert-Equal ((Get-VersionsToRemove @('3.0.0', '3.0.1') '3.0.1' '3.0.0') -join ',') '' 'nothing to remove'
Assert-Equal ((Get-VersionsToRemove @('3.0.0', '3.0.1', '3.0.2') '3.0.2' '3.0.2') -join ',') '3.0.0' 'repair keeps the newest other'
Assert-Equal ((Get-VersionsToRemove @('3.0.2') '3.0.2' '') -join ',') '' 'fresh install'
Assert-Equal ((Get-VersionsToRemove @('3.0.0', 'notes', '3.0.1', '3.0.2') '3.0.2' '3.0.1') -join ',') '3.0.0' 'non-version folder left alone'
Assert-Equal ((Get-VersionsToRemove @('3.0.0', '3.0.1.dev0', '3.0.1') '3.0.1' '') -join ',') '3.0.0' 'previous unknown: newest other kept'
'versions to remove: ok'

# ---- An old install-server.ps1 install. The runner below is what install-server.ps1 writes; check that the
#      script still writes the lines Read-LegacyRunner parses, so a change there shows up here.
$installer = [IO.File]::ReadAllText((Join-Path $Repo 'scripts\install-server.ps1'))
foreach ($must in "Get-Content '`$EnvFile' |", "Set-Location '`$App'", "& '`$Venv\Scripts\flask.exe' --app wsgi serve --host 0.0.0.0 --port `$Port", "`$Runner = Join-Path `$InstallDir 'run-server.ps1'", "`$EnvFile = Join-Path `$DataDir 'aisignx.env'") {
    if (-not $installer.Contains($must)) { throw "install-server.ps1 no longer contains: $must (update Read-LegacyRunner)" }
}
$legacyDir = Join-Path $Work 'Program Files\AiSignX'
$legacyData = Join-Path $Work 'ProgramData\AiSignX'
New-Item -ItemType Directory -Force (Join-Path $legacyDir 'app'), (Join-Path $legacyDir 'venv\Scripts'), (Join-Path $legacyData 'instance'), (Join-Path $legacyData 'tls') | Out-Null
$runner = Join-Path $legacyDir 'run-server.ps1'
@"
# Started by the Scheduled Task 'AiSignX Server' at boot. Loads the settings, migrates the database, runs the server.
`$ErrorActionPreference = 'Stop'
Get-Content '$legacyData\aisignx.env' | ForEach-Object {
    if (`$_ -cmatch '^\s*(AISIGNX_[A-Z0-9_]+)\s*=\s*(.*?)\s*$') {
        [Environment]::SetEnvironmentVariable(`$Matches[1], `$Matches[2].Trim('"'), 'Process')
    }
}
`$env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine')
Set-Location '$legacyDir\app'
& '$legacyDir\venv\Scripts\flask.exe' --app wsgi db upgrade *>> '$legacyData\logs\service.log'
& '$legacyDir\venv\Scripts\flask.exe' --app wsgi serve --host 0.0.0.0 --port 5080 *>> '$legacyData\logs\service.log'
exit `$LASTEXITCODE
"@ | Set-Content -Path $runner -Encoding UTF8
$li = Read-LegacyRunner $runner
Assert-Equal $li.InstallDir $legacyDir 'legacy install dir'
Assert-Equal $li.DataDir $legacyData 'legacy data dir'
Assert-Equal $li.EnvFile "$legacyData\aisignx.env" 'legacy env file'
Assert-Equal $li.Venv "$legacyDir\venv" 'legacy venv'
Assert-Equal $li.App "$legacyDir\app" 'legacy app'
Assert-Equal $li.Port 5080 'legacy port'
Assert-Equal $li.NginxPort 0 'no nginx'
New-Item -ItemType Directory -Force (Join-Path $legacyData 'nginx\app\conf') | Out-Null
"server {`r`n    listen 80;`r`n    listen 9443 ssl;`r`n    listen [::]:9443 ssl;`r`n}" | Set-Content (Join-Path $legacyData 'nginx\app\conf\nginx.conf')
Assert-Equal (Read-LegacyRunner $runner).NginxPort 9443 'nginx port'
Assert-Equal (Find-LegacyInstall @((Join-Path $Work 'none.ps1'), $runner)).Port 5080 'find'
Assert-Equal ($null -eq (Find-LegacyInstall @((Join-Path $Work 'none.ps1')))) $true 'find none'
$bogus = Join-Path $Work 'bogus.ps1'; 'Write-Host hi' | Set-Content $bogus
Assert-Equal ($null -eq (Read-LegacyRunner $bogus)) $true 'not a runner'
'legacy runner: ok'

# ---- Old settings -> new settings.
$envPath = Join-Path $legacyData 'aisignx.env'
@"
# AiSignX server settings
AISIGNX_INSTANCE_DIR=$legacyData\instance
AISIGNX_UPLOAD_DIR=$legacyData\uploads
AISIGNX_BACKUP_DIR=$legacyData\backups\
AISIGNX_LOG_DIR=$legacyData\logs
AISIGNX_FFMPEG=C:\Program Files\AiSignX\tools\ffmpeg.exe
AISIGNX_SECRET_KEY="abc123"
AISIGNX_SMTP_PASSWORD='p w'
AISIGNX_PROXY_HOPS=1
PYTHONPATH=C:\evil
"@ | Set-Content $envPath -Encoding ASCII
$vals = Read-EnvValues $envPath
Assert-Equal $vals['AISIGNX_SECRET_KEY'] 'abc123' 'double quotes trimmed'
Assert-Equal $vals['AISIGNX_SMTP_PASSWORD'] 'p w' 'single quotes trimmed'
Assert-Equal $vals.Contains('PYTHONPATH') $false 'only AISIGNX_ keys'
# Plain HTTP only (no built-in HTTPS, no nginx): screens stay on plain HTTP.
$c = ConvertFrom-LegacySettings $vals $legacyData 8443 5080 0
$s = $c.Settings
Assert-Equal $s['AISIGNX_LAN_HTTP'] 'full' 'plain install -> full'
Assert-Equal $s['AISIGNX_HTTP_PORT'] '5080' 'http port'
Assert-Equal $s['AISIGNX_HTTPS_PORT'] '8443' 'https port'
Assert-Equal $s['AISIGNX_INSTANCE_DIR'] "$legacyData\instance" 'instance'
Assert-Equal $s['AISIGNX_SECRET_KEY'] 'abc123' 'secret key kept'
Assert-Equal $s['AISIGNX_PROXY_HOPS'] '1' 'proxy hops kept without nginx'
foreach ($gone in 'AISIGNX_UPLOAD_DIR', 'AISIGNX_BACKUP_DIR', 'AISIGNX_LOG_DIR', 'AISIGNX_FFMPEG') { Assert-Equal $s.Contains($gone) $false "$gone dropped" }
# With nginx in front.
$c = ConvertFrom-LegacySettings $vals $legacyData 9443 5080 9443
Assert-Equal $c.Settings['AISIGNX_LAN_HTTP'] 'restricted' 'nginx -> restricted'
Assert-Equal $c.Settings.Contains('AISIGNX_PROXY_HOPS') $false 'nginx -> proxy hops dropped'
# With built-in HTTPS, and with a LAN_HTTP of its own.
$v2 = [ordered]@{ AISIGNX_HTTPS_PORT = '8443' }
Assert-Equal (ConvertFrom-LegacySettings $v2 $legacyData 8443 5000 0).Settings['AISIGNX_LAN_HTTP'] 'restricted' 'built-in https -> restricted'
$v2['AISIGNX_LAN_HTTP'] = 'FULL'
Assert-Equal (ConvertFrom-LegacySettings $v2 $legacyData 8443 5000 0).Settings['AISIGNX_LAN_HTTP'] 'full' 'own LAN_HTTP kept'
# A folder outside the data folder is refused; a database server is noticed.
Assert-Throws { ConvertFrom-LegacySettings ([ordered]@{ AISIGNX_UPLOAD_DIR = 'D:\media' }) $legacyData 8443 5000 0 } '*outside*' 'upload dir elsewhere'
Assert-Equal (Test-ExternalDatabase ([ordered]@{ AISIGNX_DATABASE_URL = 'postgresql://x/y' })) $true 'postgres'
Assert-Equal (Test-ExternalDatabase ([ordered]@{ AISIGNX_DATABASE_URL = 'sqlite:///C:/x.db' })) $false 'sqlite url'
Assert-Equal (Test-ExternalDatabase ([ordered]@{})) $false 'no url'
# The result goes through Write-EnvFile (its own checks) into a fresh file.
$newEnv = Join-Path $Work 'new.env'
Write-EnvFile $newEnv (ConvertFrom-LegacySettings $vals $legacyData 8443 5080 0).Settings
$back = Read-EnvValues $newEnv
Assert-Equal $back['AISIGNX_SMTP_PASSWORD'] 'p w' 'round trip'
Assert-Equal $back['AISIGNX_LAN_HTTP'] 'full' 'round trip lan'
'legacy settings: ok'

# ---- Data copy and putting it back, never through a junction.
$data = Join-Path $Work 'data'
$outside = Join-Path $Work 'outside'
New-Item -ItemType Directory -Force (Join-Path $data 'instance\sub'), (Join-Path $data 'config'), (Join-Path $data 'backups'), $outside | Out-Null
[IO.File]::WriteAllText((Join-Path $data 'instance\aisignx.db'), 'v1 database')
[IO.File]::WriteAllText((Join-Path $data 'instance\secret_key'), 'key1')
[IO.File]::WriteAllText((Join-Path $data 'instance\sub\x.txt'), 'x')
[IO.File]::WriteAllText((Join-Path $data 'config\aisignx.env'), "AISIGNX_HTTP_PORT='5000'")
[IO.File]::WriteAllText((Join-Path $outside 'precious.txt'), 'must survive')
New-Item -ItemType Junction -Path (Join-Path $data 'instance\link') -Target $outside | Out-Null
Assert-Equal (Get-JunctionTarget (Join-Path $data 'instance\link')) $outside 'junction target'
Assert-Equal (Get-JunctionTarget (Join-Path $data 'instance')) '' 'not a junction'
Assert-Equal ((Get-FolderBytes (Join-Path $data 'instance')) -gt 0) $true 'folder bytes'
$snap = New-DataSnapshot $data 'pre-upgrade-3.0.0-3.0.1' @('instance', 'config\aisignx.env', 'tls')
Assert-Equal ((Get-Content (Join-Path $snap 'snapshot.txt')) -join ',') 'dir instance,file config\aisignx.env' 'manifest (tls absent)'
Assert-Equal (Test-Path (Join-Path $snap 'instance\link')) $false 'junction not copied'
Assert-Equal ([IO.File]::ReadAllText((Join-Path $snap 'instance\aisignx.db'))) 'v1 database' 'db copied'
# What a migration and a new settings file do.
[IO.File]::WriteAllText((Join-Path $data 'instance\aisignx.db'), 'v2 migrated')
[IO.File]::WriteAllText((Join-Path $data 'instance\aisignx.db-wal'), 'wal')
[IO.File]::WriteAllText((Join-Path $data 'config\aisignx.env'), "AISIGNX_HTTP_PORT='6000'")
Restore-DataSnapshot $snap $data
Assert-Equal ([IO.File]::ReadAllText((Join-Path $data 'instance\aisignx.db'))) 'v1 database' 'db restored'
Assert-Equal (Test-Path (Join-Path $data 'instance\aisignx.db-wal')) $false 'new file removed'
Assert-Equal (Test-Path (Join-Path $data 'instance\link')) $false 'junction removed'
Assert-Equal ([IO.File]::ReadAllText((Join-Path $outside 'precious.txt'))) 'must survive' 'junction target untouched'
Assert-Equal ([IO.File]::ReadAllText((Join-Path $data 'config\aisignx.env'))) "AISIGNX_HTTP_PORT='5000'" 'env restored'
Assert-Equal ([IO.File]::ReadAllText((Join-Path $data 'instance\sub\x.txt'))) 'x' 'subfolder restored'
Assert-Throws { New-DataSnapshot $data 'bad label!' @('instance') } '*label*' 'bad label'
Assert-Throws { New-DataSnapshot $data 'x' @('..\outside') } '*item*' 'item outside'
# Linked items are refused.
New-Item -ItemType Junction -Path (Join-Path $data 'tls') -Target $outside | Out-Null
Assert-Throws { New-DataSnapshot $data 'pre-upgrade-a-b' @('tls') } '*link*' 'linked folder'
Assert-Equal @(Get-ChildItem (Join-Path $data 'backups') -Filter 'pre-upgrade-a-b-*').Count 0 'no half copy left'
cmd /c rmdir (Join-Path $data 'tls')
# Pruning keeps the newest three.
foreach ($n in 1..4) { $d = Join-Path $data "backups\pre-upgrade-x-y-2026010$n-000000"; New-Item -ItemType Directory $d | Out-Null; '' | Set-Content (Join-Path $d 'snapshot.txt') }
New-Item -ItemType Directory (Join-Path $data 'backups\pre-upgrade-not-a-snapshot') | Out-Null
$gone = @(Remove-OldSnapshots $data)
Assert-Equal ($gone -join ',') 'pre-upgrade-x-y-20260102-000000,pre-upgrade-x-y-20260101-000000' 'prune snapshots'
Assert-Equal (Test-Path (Join-Path $data 'backups\pre-upgrade-not-a-snapshot')) $true 'non-snapshot kept'
Assert-Equal (Test-Path $snap) $true 'newest kept'
'data copy: ok'

# ---- Health probe: loopback only; a closed port is 0; a 200 from a tiny listener.
Initialize-HealthProbe
Assert-Throws { [AiSignXSetup.HealthProbe]::Get('http://example.com/healthz', 1000) } '*loopback*' 'non-loopback refused'
$l = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Loopback, 0); $l.Start()
$port = $l.LocalEndpoint.Port
$l.Stop()
Assert-Equal ([AiSignXSetup.HealthProbe]::Get("http://127.0.0.1:$port/healthz", 2000)) 0 'closed port'
# A 200 from a tiny listener in a job.
$job = Start-Job -ScriptBlock {
    $l = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Loopback, 0); $l.Start()
    $l.LocalEndpoint.Port
    $c = $l.AcceptTcpClient(); $s = $c.GetStream()
    $b = New-Object byte[] 4096; [void]$s.Read($b, 0, $b.Length)
    $r = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 200 OK`r`nContent-Length: 2`r`nConnection: close`r`n`r`nok")
    $s.Write($r, 0, $r.Length); $c.Close(); $l.Stop()
}
$port = $null
for ($i = 0; $i -lt 100 -and -not $port; $i++) { Start-Sleep -Milliseconds 100; $port = @(Receive-Job $job) | Select-Object -First 1 }
if (-not $port) { throw 'the test listener did not start' }
Assert-Equal ([AiSignXSetup.HealthProbe]::Get("http://127.0.0.1:$port/healthz", 5000)) 200 'probe gets 200'
Wait-Job $job -Timeout 10 | Out-Null; Remove-Job $job -Force
Assert-Equal (Test-ServerHealth $port 0) $false 'port closed again'
'health probe: ok'

# ---- Get-InstallState.ps1: on this PC (nothing installed is expected on the build PC) and on the fake old install.
$state = Join-Path $Work 'state.txt'
& powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $dir 'Get-InstallState.ps1') -NewVersion '3.0.1' -ResultFile $state -RegistryKey 'HKCU:\Software\AiSignX-test-none' -LegacyRunner (Join-Path $Work 'none.ps1')
$t = @(Get-Content $state -Encoding UTF8)
foreach ($want in 'installed=', 'compare=none', 'legacy=0', 'database=sqlite') { if ($t -notcontains $want) { throw "state (none): no '$want' in $($t -join ' | ')" } }
if ($t -match '^error=') { throw "state error: $t" }
# A fake installed version in a HKCU test key (removed below), plus the old install.
$key = 'HKCU:\Software\AiSignX-upgrade-test'
New-Item -Path $key -Force | Out-Null
try {
    New-ItemProperty -Path $key -Name Version -Value '3.0.2' -Force | Out-Null
    & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $dir 'Get-InstallState.ps1') -NewVersion '3.0.1' -ResultFile $state -RegistryKey $key -LegacyRunner $runner
    $t = @(Get-Content $state -Encoding UTF8)
    foreach ($want in 'installed=3.0.2', 'compare=older', 'legacy=1', "legacy_data=$legacyData", 'legacy_http_port=5080', 'legacy_nginx_port=9443', 'legacy_https_port=0') {
        if ($t -notcontains $want) { throw "state (old install): no '$want' in $($t -join ' | ')" }
    }
    Add-Content $envPath 'AISIGNX_DATABASE_URL=postgresql://db/aisignx'
    & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $dir 'Get-InstallState.ps1') -NewVersion '3.0.3' -ResultFile $state -RegistryKey $key -LegacyRunner $runner
    $t = @(Get-Content $state -Encoding UTF8)
    foreach ($want in 'compare=newer', 'database=external') { if ($t -notcontains $want) { throw "state (newer): no '$want' in $($t -join ' | ')" } }
    & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $dir 'Get-InstallState.ps1') -NewVersion 'nonsense!' -ResultFile $state -RegistryKey $key -LegacyRunner $runner
    if (-not (@(Get-Content $state) -match '^error=')) { throw 'state: a bad version gave no error' }
} finally { Remove-Item -Path $key -Recurse -Force }
'install state: ok'

cmd /c rmdir /s /q "$Work"
'All upgrade helper checks passed.'
