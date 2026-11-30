<#
.SYNOPSIS
    Checks the upgrade, rollback and conversion helpers of the server setup (packaging\windows\server-setup\
    ServerSetup.Upgrade.ps1, Get-InstallState.ps1) without administrator rights and without changing anything
    outside a temp folder. Plain PowerShell (no Pester): each check throws on a failure.

    Covers: version order and the downgrade check, which version folders are deleted, reading an old
    install-server.ps1 install (run-server.ps1 as that script writes it, nginx's HTTPS port), turning its
    aisignx.env into the new settings, the data copy (in setup-backups, locked, with SHA-256 sums) and putting it
    back (never through a junction, never when a file changed), the loopback health probe, Get-InstallState.ps1
    on this PC and on a fake old install, and the folder checks of ServerSetup.Folders.ps1 (well-known folders,
    the data marker, new/empty/marked data folders, player files, rights for Users, unsafe folders above the
    install folder, the owner walk that does not follow links, the service path, Set-TreeOwner and Lock-DataRoot
    as a dry run).
    Temp folders belong to the user running this, so that user counts as a trusted owner here
    ($script:SetupTestSid); the default folders are checked without it.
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
. (Join-Path $dir 'ServerSetup.Folders.ps1')
$me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$script:SetupTestSid = $me
if (Test-Path $Work) { cmd /c rmdir /s /q "$Work" }
New-Item -ItemType Directory $Work | Out-Null
function Assert-Equal($Actual, $Expected, [string]$What) {
    if ("$Actual" -cne "$Expected") { throw "${What}: got '$Actual', expected '$Expected'" }
}
function Assert-Like($Actual, [string]$Like, [string]$What) {
    if ("$Actual" -notlike $Like) { throw "${What}: got '$Actual', expected like '$Like'" }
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

# ---- Is the old install what an administrator made (Get-LegacyProblem)? Here this user counts as trusted.
foreach ($u in 'NT AUTHORITY\LOCAL SERVICE', 'LOCAL SERVICE', 'S-1-5-19') { Assert-Equal (Test-LegacyTaskPrincipal $u) $true "task as $u" }
foreach ($u in 'SYSTEM', "$env:USERDOMAIN\$env:USERNAME", '', 'nobody-here-x') { Assert-Equal (Test-LegacyTaskPrincipal $u) $false "task as '$u'" }
$li = Read-LegacyRunner $runner
Assert-Like (Get-LegacyProblem $li) '*does not have the rules install-server.ps1 set*' 'legacy data folder without LOCAL SERVICE rules'
Assert-Equal (Test-LegacyAccess $legacyData) $false 'no legacy access yet'
& icacls.exe $legacyData /grant '*S-1-5-19:(OI)(CI)(IO)M' '*S-1-5-19:(RX,W)' /Q | Out-Null
Assert-Equal (Test-LegacyAccess $legacyData) $true 'legacy access'
Assert-Equal (Get-LegacyProblem $li) '' 'legacy install accepted'
$fake = [pscustomobject]@{} ; foreach ($p in $li.PSObject.Properties) { $fake | Add-Member $p.Name $p.Value }
$fake.Venv = Join-Path $Work 'elsewhere\venv'
Assert-Like (Get-LegacyProblem $fake) '*runs*elsewhere\venv*not in*' 'venv outside the old program folder'
$fake.Venv = $li.Venv; $fake.EnvFile = Join-Path $legacyData 'missing.env'
Assert-Like (Get-LegacyProblem $fake) '*missing.env is missing*' 'no aisignx.env'
$fake.EnvFile = $li.EnvFile; $fake.Runner = Join-Path $legacyDir 'none.ps1'
Assert-Like (Get-LegacyProblem $fake) '*not a plain file*' 'no runner'
& icacls.exe $runner /grant '*S-1-5-32-545:(W)' /Q | Out-Null
Assert-Like (Get-LegacyProblem $li) '*Users may change*run-server.ps1*' 'runner writable by Users'
& icacls.exe $runner /remove '*S-1-5-32-545' /Q | Out-Null
& icacls.exe $legacyDir /grant '*S-1-5-32-545:(AD)' /Q | Out-Null
Assert-Like (Get-LegacyProblem $li) '*old program folder is not safe*Users may change*' 'old program folder writable by Users'
& icacls.exe $legacyDir /remove '*S-1-5-32-545' /Q | Out-Null
$script:SetupTestSid = ''
Assert-Like (Get-LegacyProblem $li) '*not owned by Administrators or SYSTEM*' 'runner owned by a user'
$script:SetupTestSid = $me
Assert-Equal (Get-LegacyProblem $li) '' 'legacy install accepted again'
'legacy trust: ok'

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
Assert-Equal (Split-Path -Parent $snap) (Join-Path $data 'setup-backups') 'copy in setup-backups'
Assert-Equal ((Get-Content (Join-Path $snap 'snapshot.txt')) -join ',') 'dir instance,file config\aisignx.env' 'manifest (tls absent)'
Assert-Equal (Test-Path (Join-Path $snap 'instance\link')) $false 'junction not copied'
Assert-Equal ([IO.File]::ReadAllText((Join-Path $snap 'instance\aisignx.db'))) 'v1 database' 'db copied'
# setup-backups: no inherited rules; only Administrators, SYSTEM (and here the test user, who cannot set the owner).
$sbAcl = Get-Acl (Join-Path $data 'setup-backups')
Assert-Equal $sbAcl.AreAccessRulesProtected $true 'setup-backups inheritance removed'
$sbSids = @($sbAcl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) | ForEach-Object { $_.IdentityReference.Value } | Sort-Object -Unique)
Assert-Equal ($sbSids -join ',') ((@($SidAdmins, $SidSystem, $me) | Sort-Object) -join ',') 'setup-backups rules'
# SHA-256 of each copied file, checked before putting the copy back.
$hashes = @(Get-Content (Join-Path $snap 'hashes.txt'))
Assert-Equal (($hashes | ForEach-Object { ($_ -split ' ', 2)[1] } | Sort-Object) -join ',') 'config\aisignx.env,instance\aisignx.db,instance\secret_key,instance\sub\x.txt' 'hashed files'
Assert-Equal (($hashes | Where-Object { $_ -like '* instance\aisignx.db' }) -split ' ')[0] (Get-FileHash (Join-Path $snap 'instance\aisignx.db') -Algorithm SHA256).Hash.ToLowerInvariant() 'db hash'
# What a migration and a new settings file do.
[IO.File]::WriteAllText((Join-Path $data 'instance\aisignx.db'), 'v2 migrated')
[IO.File]::WriteAllText((Join-Path $data 'instance\aisignx.db-wal'), 'wal')
[IO.File]::WriteAllText((Join-Path $data 'config\aisignx.env'), "AISIGNX_HTTP_PORT='6000'")
# A changed or added file in the copy: nothing is put back.
[IO.File]::WriteAllText((Join-Path $snap 'instance\secret_key'), 'planted')
Assert-Throws { Restore-DataSnapshot $snap $data } '*changed after setup made it (instance\secret_key)*' 'changed copy refused'
Assert-Equal ([IO.File]::ReadAllText((Join-Path $data 'instance\aisignx.db'))) 'v2 migrated' 'nothing restored from a changed copy'
[IO.File]::WriteAllText((Join-Path $snap 'instance\secret_key'), 'key1')
[IO.File]::WriteAllText((Join-Path $snap 'instance\extra.py'), 'x')
Assert-Throws { Restore-DataSnapshot $snap $data } '*instance\extra.py*' 'added file refused'
Remove-Item (Join-Path $snap 'instance\extra.py')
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
Assert-Equal @(Get-ChildItem (Join-Path $data 'setup-backups') -Filter 'pre-upgrade-a-b-*').Count 0 'no half copy left'
cmd /c rmdir (Join-Path $data 'tls')
# A linked setup-backups folder is refused.
$data2 = Join-Path $Work 'data2'
New-Item -ItemType Directory (Join-Path $data2 'instance') -Force | Out-Null
New-Item -ItemType Junction -Path (Join-Path $data2 'setup-backups') -Target $outside | Out-Null
Assert-Throws { New-DataSnapshot $data2 'pre-upgrade-a-b' @('instance') } '*link*' 'linked setup-backups'
cmd /c rmdir (Join-Path $data2 'setup-backups')
# An existing setup-backups with a rule for LOCAL SERVICE (made before a conversion): the rule goes; an item in it
# with such a rule is refused.
$sb = Join-Path $data2 'setup-backups'
New-Item -ItemType Directory $sb | Out-Null
& icacls.exe $sb /grant '*S-1-5-19:(OI)(CI)M' /Q | Out-Null
[void](Protect-SetupBackups $data2)
$sbSids = @((Get-Acl $sb).GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) | ForEach-Object { $_.IdentityReference.Value } | Sort-Object -Unique)
Assert-Equal ($sbSids -join ',') ((@($SidAdmins, $SidSystem, $me) | Sort-Object) -join ',') 'other rules removed from setup-backups'
New-Item -ItemType Directory (Join-Path $sb 'pre-convert-x-20260101-000000') | Out-Null
& icacls.exe (Join-Path $sb 'pre-convert-x-20260101-000000') /grant '*S-1-5-19:(OI)(CI)M' /Q | Out-Null
Assert-Throws { Protect-SetupBackups $data2 } '*give other accounts rights*pre-convert-x-20260101-000000 (*LOCAL SERVICE)*' 'item with a LOCAL SERVICE rule refused'
Assert-Throws { New-DataSnapshot $data2 'pre-upgrade-a-b' @('instance') } '*give other accounts rights*' 'no copy into an open setup-backups'
cmd /c rmdir /s /q "$sb"
# Pruning keeps the newest three.
foreach ($n in 1..4) { $d = Join-Path $data "setup-backups\pre-upgrade-x-y-2026010$n-000000"; New-Item -ItemType Directory $d | Out-Null; '' | Set-Content (Join-Path $d 'snapshot.txt') }
New-Item -ItemType Directory (Join-Path $data 'setup-backups\pre-upgrade-not-a-snapshot') | Out-Null
$gone = @(Remove-OldSnapshots $data)
Assert-Equal ($gone -join ',') 'pre-upgrade-x-y-20260102-000000,pre-upgrade-x-y-20260101-000000' 'prune snapshots'
Assert-Equal (Test-Path (Join-Path $data 'setup-backups\pre-upgrade-not-a-snapshot')) $true 'non-snapshot kept'
Assert-Equal (Test-Path $snap) $true 'newest kept'
'data copy: ok'

# ---- Folder checks (ServerSetup.Folders.ps1).
$fd = Join-Path $Work 'folders'
New-Item -ItemType Directory $fd | Out-Null
function New-TestDir([string]$Name) { $p = Join-Path $fd $Name; New-Item -ItemType Directory $p -Force | Out-Null; return $p }
function Grant-Test([string]$Path, [string]$Rule) { & icacls.exe $Path /grant $Rule /Q | Out-Null; if ($LASTEXITCODE) { throw "icacls $Path $Rule" } }
# Well-known folders.
$usersDir = Split-Path -Parent $env:PUBLIC
Assert-Equal (Get-WellKnownFolder $env:ProgramData) 'the ProgramData folder' 'ProgramData'
Assert-Equal (Get-WellKnownFolder "$env:ProgramFiles") 'the Program Files folder' 'Program Files'
Assert-Equal (Get-WellKnownFolder $env:SystemRoot) 'the Windows folder' 'Windows'
Assert-Equal (Get-WellKnownFolder "$env:SystemRoot\Temp\AiSignX") 'a folder inside Windows' 'inside Windows'
Assert-Equal (Get-WellKnownFolder $usersDir) 'the Users folder' 'Users'
Assert-Equal (Get-WellKnownFolder $env:PUBLIC) 'the Public folder' 'Public'
Assert-Equal (Get-WellKnownFolder (Join-Path $usersDir 'someone')) 'a user profile' 'a profile'
Assert-Equal (Get-WellKnownFolder $DefaultDataDir) '' 'default data folder'
Assert-Equal (Get-WellKnownFolder "$env:ProgramFiles\AiSignX\Server") '' 'default install folder'
Assert-Like (Get-DataDirProblem $env:ProgramData 'fresh') '*cannot be the ProgramData folder*' 'ProgramData as data'
Assert-Like (Get-InstallDirProblem $env:ProgramFiles) '*cannot be the Program Files folder*' 'Program Files as install'
Assert-Like (Get-DataDirProblem 'C:\a%b' 'fresh') '*character*' 'unsafe path'
Assert-Equal $DefaultDataDir (Join-Path $env:ProgramData 'AiSignXServer') 'default is not ProgramData\AiSignX'
# The defaults pass on this PC, with only Administrators, SYSTEM and TrustedInstaller trusted.
$script:SetupTestSid = ''
Assert-Equal (Get-AncestorProblem "$env:ProgramFiles\AiSignX\Server" -Strict) '' 'above the default install folder'
if (-not (Test-Path "$env:ProgramFiles\AiSignX\Server")) { Assert-Equal (Get-InstallDirProblem "$env:ProgramFiles\AiSignX\Server") '' 'default install folder' }
if (-not (Test-Path $DefaultDataDir)) { Assert-Equal (Get-DataDirProblem $DefaultDataDir 'fresh') '' 'default data folder' }
# A new folder directly in C:\ would inherit Authenticated Users' Modify from the drive root.
if (-not (Test-Path 'C:\AiSignX-test-none')) { Assert-Like (Get-AncestorProblem 'C:\AiSignX-test-none\Server' -Strict) '*may change C:\*' 'new folder in C:\' }
# Temp folders belong to this user: not trusted without the test SID.
$safe = New-TestDir 'safe'
Assert-Like (Get-AncestorProblem (Join-Path $safe 'Server')) "*is owned by*" 'user-owned parent'
$script:SetupTestSid = $me
Assert-Equal (Get-AncestorProblem (Join-Path $safe 'Server') -Strict) '' 'safe parent'
# Above the install folder: Users may write (strict) / may delete (both).
$appendOnly = New-TestDir 'append'; Grant-Test $appendOnly '*S-1-5-32-545:(AD)'
Assert-Like (Get-AncestorProblem (Join-Path $appendOnly 'Server') -Strict) '*Users may change*' 'append right (strict)'
Assert-Equal (Get-AncestorProblem (Join-Path $appendOnly 'Data')) '' 'append right (data: cannot swap a folder)'
$modify = New-TestDir 'modify'; Grant-Test $modify '*S-1-5-32-545:(OI)(CI)M'
Assert-Like (Get-AncestorProblem (Join-Path $modify 'Data')) '*Users may change*' 'modify right (data)'
$inherit = New-TestDir 'inherit'; Grant-Test $inherit '*S-1-5-32-545:(OI)(CI)(IO)(WD,AD)'
Assert-Like (Get-AncestorProblem (Join-Path $inherit 'a\Server') -Strict) '*Users may change*files setup puts*' 'inherited write right'
Assert-Equal (Get-AncestorProblem (Join-Path $inherit 'Data')) '' 'inherited right, not strict'
$co = New-TestDir 'creator'; Grant-Test $co '*S-1-3-0:(OI)(CI)(IO)F'
Assert-Equal (Get-AncestorProblem (Join-Path $co 'Server') -Strict) '' 'CREATOR OWNER (inherit only) is fine'
$linked = Join-Path $fd 'linked'; New-Item -ItemType Junction -Path $linked -Target $safe | Out-Null
Assert-Like (Get-AncestorProblem (Join-Path $linked 'Server') -Strict) '*is a link*' 'linked parent'
# Install folder: new, empty, or the registered one; everything in it owned by trusted accounts.
Assert-Equal (Get-InstallDirProblem (Join-Path $safe 'new')) '' 'new install folder'
$inst = New-TestDir 'safe\inst'
Assert-Equal (Get-InstallDirProblem $inst) '' 'empty install folder'
New-Item -ItemType Directory (Join-Path $inst 'versions\3.0.0') -Force | Out-Null
'x' | Set-Content (Join-Path $inst 'versions\3.0.0\a.txt')
Assert-Like (Get-InstallDirProblem $inst) '*not empty*' 'unregistered install folder with files'
Assert-Equal (Get-InstallDirProblem $inst "$inst\") '' 'registered install folder'
Assert-Equal (Get-InstallDirProblem $inst -AfterCopy) '' 'after the copy'
Assert-Like (Get-InstallDirProblem $linked) '*link*' 'linked install folder'
# The owner walk: never through a link.
$outsideFiles = New-TestDir 'outside-files'; 'o' | Set-Content (Join-Path $outsideFiles 'o.txt')
New-Item -ItemType Junction -Path (Join-Path $inst 'versions\lnk') -Target $outsideFiles | Out-Null
$script:SetupTestSid = ''
$items = @(Get-UntrustedItems $inst @($SidSystem) 100 | ForEach-Object { $_.Path.Substring($inst.Length) } | Sort-Object)
Assert-Equal ($items -join ',') ',\versions,\versions\3.0.0,\versions\3.0.0\a.txt' 'walk: everything but the link'
Assert-Equal @(Get-UntrustedItems $inst @($SidSystem) 2).Count 2 'walk: at most Max'
Assert-Equal @(Get-UntrustedItems $inst @($me)).Count 0 'walk: all trusted'
$script:SetupTestSid = $me
# The service path.
Assert-Equal (Test-ServiceInFolder '"C:\Program Files\AiSignX\Server\service\AiSignX.exe"' 'C:\Program Files\AiSignX\Server') $true 'service in folder'
Assert-Equal (Test-ServiceInFolder '"C:\Program Files\AiSignX\Server\service\AiSignX.exe"' 'C:\Program Files\AiSignX\Serv') $false 'service: prefix is not inside'
Assert-Equal (Test-ServiceInFolder '"D:\Old\service\AiSignX.exe"' 'C:\Program Files\AiSignX\Server') $false 'service elsewhere'
Assert-Equal (Test-ServiceInFolder 'C:\AiSignX\service\AiSignX.exe' 'C:\AiSignX') $true 'unquoted'
Assert-Equal (Test-ServiceInFolder '' 'C:\AiSignX') $false 'no service'
# Data folder: new, empty, marked; never with player files or rights for Users / Everyone.
Assert-Equal (Get-DataDirProblem (Join-Path $safe 'data-new') 'fresh') '' 'new data folder'
$dEmpty = New-TestDir 'safe\data-empty'
Assert-Equal (Get-DataDirProblem $dEmpty 'fresh') '' 'empty data folder'
$dm = New-TestDir 'safe\data-marked'
New-Item -ItemType Directory (Join-Path $dm 'instance'), (Join-Path $dm 'config') | Out-Null
Assert-Like (Get-DataDirProblem $dm 'fresh') '*not empty*no config\.aisignx-data*' 'files, no marker'
Assert-Equal (Read-DataMarker $dm) '' 'no marker'
$id = [guid]::NewGuid().ToString()
Write-DataMarker $dm $id
Assert-Equal (Read-DataMarker $dm) $id 'marker read back'
Assert-Equal (Get-DataDirProblem $dm 'fresh') '' 'marked (no id registered: a kept data folder)'
Assert-Equal (Get-DataDirProblem $dm 'existing' $id.ToUpperInvariant()) '' 'marker matches the registry'
Assert-Like (Get-DataDirProblem $dm 'existing' ([guid]::NewGuid().ToString())) '*another AiSignX install*' 'marker of another install'
Assert-Throws { Write-DataMarker $dm 'not-a-guid' } '*Bad data folder id*' 'bad id'
[IO.File]::WriteAllText((Join-Path $dm 'config\.aisignx-data'), 'garbage')
Assert-Equal (Read-DataMarker $dm) '' 'garbage marker'
Write-DataMarker $dm $id
$script:SetupTestSid = ''
Assert-Like (Get-DataDirProblem $dm 'fresh') '*owned by*' 'user-owned folders refused'
Assert-Equal (Read-DataMarker $dm) '' 'marker owned by a user does not count'
$script:SetupTestSid = $me
# Converting: the old folder has no marker; before the marker (3.0.0b1): the registered folder with config\aisignx.env.
$dl = New-TestDir 'safe\data-legacy'; 'x' | Set-Content (Join-Path $dl 'aisignx.env')
Assert-Equal (Get-DataDirProblem $dl 'convert') '' 'legacy data folder converts in place'
Assert-Like (Get-DataDirProblem $dl 'fresh') '*not empty*' 'legacy data folder is not a fresh one'
$db1 = New-TestDir 'safe\data-b1'; New-Item -ItemType Directory (Join-Path $db1 'config') | Out-Null; 'x' | Set-Content (Join-Path $db1 'config\aisignx.env')
Assert-Equal (Get-DataDirProblem $db1 'existing' '' $db1) '' '3.0.0b1 data folder'
Assert-Like (Get-DataDirProblem $db1 'existing' '' (Join-Path $safe 'other')) '*not empty*' 'b1 folder that is not the registered one'
Assert-Like (Get-DataDirProblem $db1 'existing' $id $db1) '*not empty*' 'b1 folder when an id is registered'
# Player files and broad rights.
$dp = New-TestDir 'safe\data-player'; '{}' | Set-Content (Join-Path $dp 'setup.json')
Assert-Like (Get-DataDirProblem $dp 'fresh') '*setup.json*Windows player*' 'player setup.json'
Assert-Like (Get-DataDirProblem $dp 'convert') '*setup.json*' 'player setup.json (convert)'
foreach ($g in @(@('*S-1-5-32-545:(RX)', 'Users'), @('*S-1-1-0:(OI)(CI)(IO)R', 'Everyone'), @('*S-1-5-11:(R)', 'Authenticated Users'), @('*S-1-3-0:(OI)(CI)(IO)F', 'CREATOR OWNER'))) {
    $dg = New-TestDir ('safe\data-' + ($g[1] -replace ' ', ''))
    Grant-Test $dg $g[0]
    Assert-Like (Get-DataDirProblem $dg 'convert') "*gives $($g[1]) access*" "data folder open to $($g[1])"
}
Assert-Like (Get-DataDirProblem $linked 'fresh') '*link*' 'linked data folder'
'x' | Set-Content (Join-Path $safe 'afile')
Assert-Like (Get-DataDirProblem (Join-Path $safe 'afile') 'fresh') '*is a file*' 'file as data folder'
# Owners in the data folder (Assert-DataOwners trusts Administrators, SYSTEM and the service; here also this user).
Assert-DataOwners $dm
$script:SetupTestSid = ''
Assert-Throws { Assert-DataOwners $dm } '*owned by another account*' 'user-owned items refused'
$script:SetupTestSid = $me
# Set-TreeOwner and Lock-DataRoot as a dry run: one icacls per folder, never into a link.
$tree = New-TestDir 'tree'
New-Item -ItemType Directory (Join-Path $tree 'a\b'), (Join-Path $tree 'empty') -Force | Out-Null
'x' | Set-Content (Join-Path $tree 'a\b\f.txt')
New-Item -ItemType Junction -Path (Join-Path $tree 'lnk') -Target $outsideFiles | Out-Null
$script:SetupDryRun = $true; $script:SetupDryRunLog.Clear()
Set-TreeOwner $tree
Lock-DataRoot $tree
$script:SetupDryRun = $false
$log = @($script:SetupDryRunLog)
$want = @(
    "icacls.exe $tree /setowner *$SidAdmins /L /Q", "icacls.exe $tree\* /setowner *$SidAdmins /L /Q",
    "icacls.exe $tree\a\* /setowner *$SidAdmins /L /Q", "icacls.exe $tree\a\b\* /setowner *$SidAdmins /L /Q",
    "icacls.exe $tree /setowner *$SidAdmins /L /Q",
    "icacls.exe $tree /inheritance:r /grant:r *${SidAdmins}:(OI)(CI)F *${SidSystem}:(OI)(CI)F *$(Get-ServiceSid 'AiSignX'):(OI)(CI)RX /L /Q")
Assert-Equal ($log -join ' | ') ($want -join ' | ') 'tree owner and lock commands'
$script:SetupDryRun = $true; $script:SetupDryRunLog.Clear()
Set-TreeOwner $tree -Reset
$script:SetupDryRun = $false
$want = @(
    "icacls.exe $tree /setowner *$SidAdmins /L /Q", "icacls.exe $tree\* /setowner *$SidAdmins /L /Q", "icacls.exe $tree\* /reset /L /Q",
    "icacls.exe $tree\a\* /setowner *$SidAdmins /L /Q", "icacls.exe $tree\a\* /reset /L /Q",
    "icacls.exe $tree\a\b\* /setowner *$SidAdmins /L /Q", "icacls.exe $tree\a\b\* /reset /L /Q")
Assert-Equal (@($script:SetupDryRunLog) -join ' | ') ($want -join ' | ') 'tree owner with reset'
'folder checks: ok'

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
