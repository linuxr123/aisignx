<#
.SYNOPSIS
    Checks the server setup scripts (packaging\windows\server-setup) without administrator rights and without
    changing anything outside a temp folder: every script parses, the service SID equals "sc showsid AiSignX",
    the WinSW XML fills in and parses, unsafe paths are refused, the settings file keeps other lines, the setup
    links are read from a service log, ffmpeg unpacks from the cached zip (when Get-Sources.ps1 -Ffmpeg fetched it),
    Set-ServerAccess.ps1 -DryRun prints its icacls commands, and Preflight.ps1 checks the ports 8443 and 5000.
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
$xml = New-ServiceXml (Join-Path $dir 'AiSignX.xml.template') 'C:\Program Files\AiSignX\Server' 'C:\ProgramData\AiSignX' 8443 5000 $true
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
Write-EnvFile $env1 ([ordered]@{ AISIGNX_HTTP_PORT = '5000'; AISIGNX_INSTANCE_DIR = 'C:\ProgramData\AiSignX\instance' })
$t = Get-Content $env1
if ($t -notcontains "AISIGNX_HTTP_PORT='5000'" -or $t -notcontains 'OTHER=2' -or $t -notcontains "AISIGNX_INSTANCE_DIR='C:\ProgramData\AiSignX\instance'") { throw "env: $t" }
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

# Access script, dry run.
& (Join-Path $dir 'Set-ServerAccess.ps1') -InstallDir 'C:\Program Files\AiSignX\Server' -DataDir 'C:\ProgramData\AiSignX' -DryRun
# Port check (no admin needed for Get-NetTCPConnection).
$r = Join-Path $Work 'pre.txt'
& powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $dir 'Preflight.ps1') -Ports '8443,5000' -ResultFile $r
if ($LASTEXITCODE -notin 0, 3) { throw "Preflight exit $LASTEXITCODE" }
"preflight: exit $LASTEXITCODE ($(Get-Content $r))"
cmd /c rmdir /s /q "$Work"
# Upgrade, rollback and conversion helpers.
& (Join-Path $PSScriptRoot 'Test-UpgradeHelpers.ps1') -Repo $Repo
'All setup script checks passed.'
