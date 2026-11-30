<#
.SYNOPSIS
    Checks the server setup scripts (packaging\windows\server-setup) without administrator rights and without
    changing anything outside a temp folder: every script parses, the service SID equals "sc showsid AiSignX",
    the WinSW XML fills in and parses, unsafe paths are refused, the settings file keeps other lines, the setup
    links are read from a service log, ffmpeg unpacks from the cached zip (when Get-Sources.ps1 -Ffmpeg fetched it),
    Set-ServerAccess.ps1 -DryRun prints the icacls commands it should (data folder locked, never reset; OWNER
    RIGHTS; owners in instance, tls, config), Preflight.ps1 checks the ports 8443 and 5000 and refuses an install
    folder that is not empty, and the setup program (aisignx-server.iss) runs Install-Server.ps1 from {tmp} with
    everything it needs, defaults to ProgramData\AiSignXServer and never logs the setup link.
    It does not install anything: the real install needs administrator rights (docs/server-setup.md).
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File tools\windows-build\Test-SetupScripts.ps1
#>
param([string]$Repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path,
      [string]$Work = (Join-Path ([IO.Path]::GetTempPath()) 'aisignx-setup-scripts-test'))
$ErrorActionPreference = 'Stop'
$dir = Join-Path $Repo 'packaging\windows\server-setup'
. (Join-Path $dir 'ServerSetup.Common.ps1')
if (Test-Path $Work) { cmd /c rmdir /s /q "$Work" }
New-Item -ItemType Directory $Work | Out-Null

# Parse every script.
foreach ($f in Get-ChildItem $dir -Filter *.ps1) {
    $errs = $null; [void][Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$errs)
    if ($errs) { throw "$($f.Name): $($errs -join '; ')" }
}
'parse: ok'

# Service SID matches sc showsid.
$mine = Get-ServiceSid 'AiSignX'
$sc = (& sc.exe showsid AiSignX) -join ' '
if ($sc -notmatch [regex]::Escape($mine)) { throw "SID mismatch: $mine vs $sc" }
"sid: ok $mine"

# Service XML.
$xml = New-ServiceXml (Join-Path $dir 'AiSignX.xml.template') 'C:\Program Files\AiSignX\Server' 'C:\ProgramData\AiSignXServer' 8443 5000 $true
$x = [xml]$xml
if ($x.service.id -ne 'AiSignX' -or $x.service.executable -ne 'C:\Program Files\AiSignX\Server\current\python\python.exe') { throw 'xml values' }
if (@($x.service.env).Count -ne 5) { throw "env count $(@($x.service.env).Count)" }
"xml: ok"

# Path checks.
foreach ($bad in 'C:\', 'relative', 'C:\a%b', 'C:\a\..\b', 'C:\a\', '\\server\share', 'C:\a;b') {
    $threw = $false; try { Assert-SafePath $bad 'x' } catch { $threw = $true }
    if (-not $threw) { throw "accepted $bad" }
}
Assert-SafePath 'C:\Program Files\AiSignX\Server' 'x'
'paths: ok'

# Env file keeps other lines and replaces keys.
$env1 = Join-Path $Work 'a.env'
[IO.File]::WriteAllText($env1, "# mine`r`nAISIGNX_HTTP_PORT=1`r`nOTHER=2`r`n")
Write-EnvFile $env1 ([ordered]@{ AISIGNX_HTTP_PORT = '5000'; AISIGNX_INSTANCE_DIR = 'C:\ProgramData\AiSignXServer\instance' })
$t = Get-Content $env1
if ($t -notcontains "AISIGNX_HTTP_PORT='5000'" -or $t -notcontains 'OTHER=2' -or $t -notcontains "AISIGNX_INSTANCE_DIR='C:\ProgramData\AiSignXServer\instance'") { throw "env: $t" }
'env: ok'

# Setup links from a service log.
$log = Join-Path $Work 'AiSignX.out.log'
@('old', 'Finish setup in a browser with this link (valid for 24 hours, until setup is done):',
  '  https://192.168.1.5:8443/setup/?token=abc_DEF-1', '  https://localhost:8443/setup/?token=abc_DEF-1', 'Making a new link cancels this one.') | Set-Content $log
$l = @(Get-SetupLinks $log)
if ($l.Count -ne 2 -or $l[1] -ne 'https://localhost:8443/setup/?token=abc_DEF-1') { throw "links: $l" }
'links: ok'

# ffmpeg unpack from the cached zip, against the bundle's ffmpeg-source.json.
$bundle = Get-ChildItem (Join-Path $Repo 'dist-server') -Directory | Where-Object { $_.Name -notlike '*-test' } | Select-Object -First 1
$src = if ($bundle) { Join-Path $bundle.FullName 'ffmpeg-source.json' } else { '' }
$zip = if ($src -and (Test-Path $src)) { Join-Path $Repo ('tools\windows-build\cache\' + (Get-Content $src -Raw | ConvertFrom-Json).file) } else { '' }
if ($zip -and (Test-Path $zip)) {
    $dest = Join-Path $Work 'tools\ffmpeg'
    New-Item -ItemType Directory (Join-Path $Work 'tools') | Out-Null
    Expand-Ffmpeg $zip $src $dest
    $names = (Get-ChildItem $dest).Name -join ','
    if ($names -ne 'ffmpeg.exe,ffprobe.exe,LICENSE,README.txt,SOURCE.txt') { throw "ffmpeg files: $names" }
    'ffmpeg: ok'
} else { 'ffmpeg: skipped (no built bundle in dist-server, or the zip is not cached)' }

# Access script, dry run (a data folder that does not exist here, so nothing in it is walked).
$dd = 'C:\ProgramData\AiSignXServer-dry-run'
$out = @(& (Join-Path $dir 'Set-ServerAccess.ps1') -InstallDir 'C:\Program Files\AiSignX\Server' -DataDir $dd -DryRun 6>&1 | ForEach-Object { "$_" })
$svcSid = Get-ServiceSid 'AiSignX'
foreach ($must in "icacls.exe $dd /setowner *$SidAdmins /L /Q",
                  "icacls.exe $dd /inheritance:r /grant:r *${SidAdmins}:(OI)(CI)F *${SidSystem}:(OI)(CI)F *${svcSid}:(OI)(CI)RX /L /Q",
                  "icacls.exe $dd\uploads /grant *${svcSid}:(RX,W) *${svcSid}:(OI)(CI)(IO)M *S-1-3-4:(OI)(CI)(IO)RX /L /Q") {
    if (-not ($out | Where-Object { $_.EndsWith("[dry run] $must") })) { throw "Set-ServerAccess dry run lacks: $must`n$($out -join "`n")" }
}
if ($out | Where-Object { $_.Contains("icacls.exe $dd /reset") }) { throw 'Set-ServerAccess resets the data folder itself (it would inherit ProgramData''s rules for a moment).' }
# A data folder with files: everything in instance, tls and config gets owner Administrators and only inherited rules.
$dd = Join-Path $Work 'data-dry'
foreach ($d in @('config') + $WritableDataDirs) { New-Item -ItemType Directory (Join-Path $dd $d) -Force | Out-Null }
foreach ($f in 'instance\aisignx.db', 'tls\server.key', 'config\aisignx.env', 'uploads\a.png') { 'x' | Set-Content (Join-Path $dd $f) }
$out = @(& (Join-Path $dir 'Set-ServerAccess.ps1') -InstallDir 'C:\Program Files\AiSignX\Server' -DataDir $dd -DryRun 6>&1 | ForEach-Object { "$_" })
foreach ($d in 'instance', 'tls', 'config') {
    foreach ($must in "icacls.exe $dd\$d\* /setowner *$SidAdmins /L /Q", "icacls.exe $dd\$d\* /reset /L /Q") {
        if (-not ($out | Where-Object { $_.EndsWith("[dry run] $must") })) { throw "Set-ServerAccess dry run lacks: $must`n$($out -join "`n")" }
    }
}
if ($out | Where-Object { $_.Contains("$dd\uploads\* /reset") }) { throw 'Set-ServerAccess resets every media file.' }
'access dry run: ok'
# Port check (no admin needed for Get-NetTCPConnection).
$r = Join-Path $Work 'pre.txt'
& powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $dir 'Preflight.ps1') -Ports '8443,5000' -ResultFile $r
if ($LASTEXITCODE -notin 0, 3) { throw "Preflight exit $LASTEXITCODE" }
"preflight: exit $LASTEXITCODE ($(Get-Content $r))"
# Folder check before anything is copied: a folder with files that is not the installed one is refused (exit 5).
# Common Files: not empty, owned by TrustedInstaller under Program Files, so only the not-empty check can refuse it
# (a temp folder would be refused first for its owner, this user).
$notEmpty = $env:CommonProgramFiles
& powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $dir 'Preflight.ps1') -Ports '8443,5000' -InstallDir $notEmpty -DataDir (Join-Path $Work 'data') -RegistryKey 'HKCU:\Software\AiSignX-test-none' -ResultFile $r
$msg = "$(Get-Content $r)"
if ($LASTEXITCODE -ne 5 -or $msg -notlike '*is not empty and is not where AiSignX Server is installed*') { throw "Preflight did not refuse $notEmpty as not empty (exit ${LASTEXITCODE}: $msg)" }
"preflight folders: refused ($msg)"
# Converting when this PC has no install-server.ps1 install (or one that fails Get-LegacyProblem): refused.
. (Join-Path $dir 'ServerSetup.Upgrade.ps1')
if (-not (Find-LegacyInstall)) {
    & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $dir 'Preflight.ps1') -Ports '8443,5000' -InstallDir "$env:ProgramFiles\AiSignX-test-none\Server" -DataDir (Join-Path $Work 'data') -RegistryKey 'HKCU:\Software\AiSignX-test-none' -Convert -ResultFile $r
    $msg = "$(Get-Content $r)"
    if ($LASTEXITCODE -ne 5 -or $msg -notlike '*nothing to convert*') { throw "Preflight -Convert without an old install: exit ${LASTEXITCODE}: $msg" }
    "preflight convert: refused ($msg)"
} else { 'preflight convert: skipped (this PC has an install-server.ps1 install)' }
# Install-Server.ps1 starts the old server again when step 0 refuses (the mode is decided only after it).
$isText = [IO.File]::ReadAllText((Join-Path $dir 'Install-Server.ps1'))
$iRestart = $isText.IndexOf('if ($hasService -or $Convert) { $restartService = $true }')
$iStep0 = $isText.IndexOf('Get-InstallDirProblem $InstallDir -AfterCopy')
if ($iRestart -lt 0 -or $iRestart -gt $iStep0 -or -not $isText.Contains('if ($Convert) {') -or -not $isText.Contains('if (-not $legacy) { $legacy = Find-LegacyInstall }')) { throw 'Install-Server.ps1 does not restart the old server when step 0 refuses.' }
'install step 0 restart: ok'

# The setup program: scripts from {tmp}, everything Install-Server.ps1 loads extracted there, the new default data
# folder, no setup link in the log.
$iss = [IO.File]::ReadAllText((Join-Path $Repo 'packaging\windows\aisignx-server.iss'))
if ($iss -notmatch [regex]::Escape("ExpandConstant('{tmp}\Install-Server.ps1')") -or $iss -match [regex]::Escape('{app}\scripts\Install-Server.ps1')) { throw 'aisignx-server.iss does not run Install-Server.ps1 from {tmp}.' }
$installer = [IO.File]::ReadAllText((Join-Path $dir 'Install-Server.ps1')) + [IO.File]::ReadAllText((Join-Path $dir 'Set-ServerAccess.ps1'))
$needed = @('Install-Server.ps1') + @([regex]::Matches($installer, "Join-Path \`$PSScriptRoot '([^']+)'") | ForEach-Object { $_.Groups[1].Value }) | Sort-Object -Unique
foreach ($n in $needed) {
    if ($iss -notmatch ('Source: "\{#SetupScripts\}\\' + [regex]::Escape($n) + '"; Flags: dontcopy')) { throw "aisignx-server.iss does not list $n for {tmp}." }
    if ($iss -notmatch ("ExtractTemporaryFile\('" + [regex]::Escape($n) + "'\)")) { throw "aisignx-server.iss does not extract $n." }
}
if ($iss -notmatch [regex]::Escape("{commonappdata}\AiSignXServer") -or $iss -match [regex]::Escape("{commonappdata}\AiSignX'")) { throw 'aisignx-server.iss: the default data folder is not ProgramData\AiSignXServer.' }
if ($iss -notmatch "if Key = 'link' then\s+Log\('Install-Server\.ps1: link=<hidden>'\)\s+else\s+Log\('Install-Server\.ps1: ' \+ Line\)") { throw 'aisignx-server.iss may log the setup link.' }
if (@([regex]::Matches($iss, "Log\('Install-Server\.ps1: '[^)]*\bLine\b")).Count -ne 1) { throw 'aisignx-server.iss logs Install-Server.ps1 result lines in more than one place.' }
if ($installer -match 'Write-(Host|Step|Output)[^\r\n]*\$l\b') { throw 'Install-Server.ps1 prints the setup link into its transcript.' }
'setup program: ok'
cmd /c rmdir /s /q "$Work"
# Upgrade, rollback and conversion helpers.
& (Join-Path $PSScriptRoot 'Test-UpgradeHelpers.ps1') -Repo $Repo
'All setup script checks passed.'
