<#
.SYNOPSIS
    Build the signed AiSignX server setup program: dist-server\AiSignX-Server-Setup-<version>.exe (ignored by git).

.DESCRIPTION
    1. The bundle: -BundleDir, or else Build-ServerBundle.ps1 builds it (dist-server\AiSignX-Server-<version>).
       It is refused unless SHA256SUMS matches (bundle_meta.py --verify with the bundled Python), it has none of
       the files setup adds later (tools\, aisignx-env-file.txt), and components.json is not a dev build
       (-AllowDirty allows one; never ship it).
    2. The setup scripts and aisignx-server.iss come from packaging\windows; the build stops when that folder or
       tools\windows-build has uncommitted changes (also -AllowDirty).
    3. The WinSW wrapper is copied from the bundle to dist-server\setup-staging\AiSignX.exe and signed there (the
       bundle's own copy stays as SHA256SUMS lists it).
    4. The ffmpeg pin (URL, file, size, SHA-256) is read from the bundle's ffmpeg-source.json and compiled in.
    5. Inno Setup 6 (ISCC.exe, its Authenticode signature must be valid) compiles packaging\windows\aisignx-server.iss.
       Any compiler warning fails the build.
    6. Signing: Inno calls Sign-SetupFile.ps1 (signtool, SHA-256, RFC 3161 timestamp) for the setup exe, the
       uninstaller and the WinSW copy, and retries a failed call 3 times. The build then checks all three: the
       signer's thumbprint, and a timestamp unless -NoTimestamp. A failed timestamp fails the build.

    The certificate: -SignThumbprint, else AISIGNX_SIGN_THUMBPRINT (process, then user environment), the same
    variable the Windows player build uses. With neither, a self-signed code-signing certificate "CN=AiSignX" is
    used from Cert:\CurrentUser\My, or made there once (5 years, private key not exportable), and its thumbprint
    is stored in the user variable AISIGNX_SIGN_THUMBPRINT. If this PC already has another code-signing
    certificate whose subject starts with "CN=AiSignX" (for example the one the player is signed with), the build
    stops instead and asks for -SignThumbprint: the owner decided that the server setup uses the player's
    certificate, and installed agents pin the certificate that signed them. No certificate is ever deleted or
    exported.

.PARAMETER CompileCheck
    Only check that the script compiles (ISCC /O-): no output, no signing, no certificate needed.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File tools\windows-build\Build-ServerSetup.ps1 -SignThumbprint <40 hex>
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File tools\windows-build\Build-ServerSetup.ps1 -BundleDir dist-server\AiSignX-Server-3.0.0 -CompileCheck
#>
[CmdletBinding()]
param(
    [string]$BundleDir = '',
    [string]$SignThumbprint = '',
    [string]$TimestampUrl = 'http://timestamp.digicert.com',
    [switch]$NoTimestamp,
    [switch]$CompileCheck,
    [switch]$AllowDirty,
    [string]$IsccPath = '',
    [string]$OutDir = ''
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$here = $PSScriptRoot
$repo = (Resolve-Path (Join-Path $here '..\..')).Path
if (-not $OutDir) { $OutDir = Join-Path $repo 'dist-server' }
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$OutDir = (Resolve-Path -LiteralPath $OutDir).Path
$iss = Join-Path $repo 'packaging\windows\aisignx-server.iss'

function Step([string]$Text) { Write-Host "`n==> $Text" -ForegroundColor Cyan }

function Invoke-Native([string]$Exe, [string[]]$Arguments, [string]$What) {
    $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $out = @(& $Exe @Arguments 2>&1 | ForEach-Object { "$_" }); $code = $LASTEXITCODE } finally { $ErrorActionPreference = $old }
    $out | ForEach-Object { Write-Host "    $_" }
    if ($code -ne 0) { throw "$What failed (exit code $code)." }
    return $out
}

function Get-CodeSigningCerts {
    @(Get-ChildItem Cert:\CurrentUser\My | Where-Object {
        $_.HasPrivateKey -and (@($_.EnhancedKeyUsageList | ForEach-Object { $_.ObjectId }) -contains '1.3.6.1.5.5.7.3.3')
    })
}

function Resolve-Thumbprint {
    $t = $SignThumbprint
    if (-not $t) { $t = [string]$env:AISIGNX_SIGN_THUMBPRINT }
    if (-not $t) { $t = [string][Environment]::GetEnvironmentVariable('AISIGNX_SIGN_THUMBPRINT', 'User') }
    if (-not $t) {
        $now = Get-Date
        $all = Get-CodeSigningCerts
        $mine = @($all | Where-Object { $_.Subject -eq 'CN=AiSignX' -and $_.NotAfter -gt $now } | Sort-Object NotAfter -Descending)
        if ($mine.Count) {
            $t = $mine[0].Thumbprint
            Write-Host "Using the code-signing certificate CN=AiSignX ($t) from Cert:\CurrentUser\My."
        } else {
            $others = @($all | Where-Object { $_.Subject -like 'CN=AiSignX*' })
            if ($others.Count) {
                $list = ($others | ForEach-Object { "  $($_.Subject)  $($_.Thumbprint)  (until $($_.NotAfter.ToString('yyyy-MM-dd')))" }) -join "`n"
                throw ("No -SignThumbprint given and AISIGNX_SIGN_THUMBPRINT is not set, but this PC already has AiSignX code-signing " +
                    "certificates:`n$list`nThe server setup should be signed with the same certificate as the Windows player (installed " +
                    "agents pin it). Pass -SignThumbprint <thumbprint> or set AISIGNX_SIGN_THUMBPRINT; nothing was created.")
            }
            Step 'Making a self-signed code-signing certificate CN=AiSignX (once)'
            $cert = New-SelfSignedCertificate -Type CodeSigningCert -Subject 'CN=AiSignX' -CertStoreLocation 'Cert:\CurrentUser\My' `
                -KeyExportPolicy NonExportable -KeyAlgorithm RSA -KeyLength 3072 -HashAlgorithm SHA256 -NotAfter $now.AddYears(5)
            $t = $cert.Thumbprint
            Write-Host "Made CN=AiSignX, thumbprint $t (Cert:\CurrentUser\My, private key not exportable, until $($cert.NotAfter.ToString('yyyy-MM-dd')))."
        }
        [Environment]::SetEnvironmentVariable('AISIGNX_SIGN_THUMBPRINT', $t, 'User')
        Write-Host "Stored the thumbprint in the user environment variable AISIGNX_SIGN_THUMBPRINT (the Windows player build reads it too)."
    }
    if ($t -notmatch '^[0-9A-Fa-f]{40}$') { throw "The thumbprint must be 40 hex characters, not '$t'." }
    $t = $t.ToUpperInvariant()
    $c = Get-Item -LiteralPath "Cert:\CurrentUser\My\$t" -ErrorAction SilentlyContinue
    if (-not $c) { throw "No certificate $t in Cert:\CurrentUser\My on this PC." }
    if (-not $c.HasPrivateKey) { throw "The certificate $t has no private key here." }
    if (@($c.EnhancedKeyUsageList | ForEach-Object { $_.ObjectId }) -notcontains '1.3.6.1.5.5.7.3.3') { throw "The certificate $t is not a code-signing certificate." }
    if ($c.NotAfter -le (Get-Date)) { throw "The certificate $t expired on $($c.NotAfter)." }
    if ($c.NotAfter -le (Get-Date).AddDays(90)) { Write-Warning "The certificate $t expires on $($c.NotAfter.ToString('yyyy-MM-dd'))." }
    return $c
}

function Find-SignTool {
    if ($env:AISIGNX_SIGNTOOL -and (Test-Path -LiteralPath $env:AISIGNX_SIGNTOOL -PathType Leaf)) { return $env:AISIGNX_SIGNTOOL }
    $roots = @("${env:ProgramFiles(x86)}\Windows Kits\10\bin", "$env:ProgramFiles\Windows Kits\10\bin")
    foreach ($r in $roots) {
        if (-not (Test-Path -LiteralPath $r)) { continue }
        $found = @(Get-ChildItem -LiteralPath $r -Directory | Where-Object { $_.Name -match '^\d+\.\d+\.\d+\.\d+$' } |
            Sort-Object { [version]$_.Name } -Descending | ForEach-Object { Join-Path $_.FullName 'x64\signtool.exe' } |
            Where-Object { Test-Path -LiteralPath $_ })
        if ($found.Count) { return $found[0] }
    }
    throw ('signtool.exe was not found. Install the Windows SDK signing tools: run the Windows SDK installer ' +
        '(https://developer.microsoft.com/windows/downloads/windows-sdk/) and select only "Windows SDK Signing Tools for ' +
        'Desktop Apps" (needs administrator rights), or set AISIGNX_SIGNTOOL to the full path of signtool.exe.')
}

function Find-Iscc {
    $cands = @()
    if ($IsccPath) { $cands += $IsccPath }
    $cands += @("$env:LOCALAPPDATA\Programs\Inno Setup 6\ISCC.exe", "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe", "$env:ProgramFiles\Inno Setup 6\ISCC.exe")
    foreach ($c in $cands) {
        if (-not (Test-Path -LiteralPath $c -PathType Leaf)) { continue }
        $sig = Get-AuthenticodeSignature -LiteralPath $c
        if ($sig.Status -ne 'Valid') { throw "$c has no valid Authenticode signature ($($sig.Status)); reinstall Inno Setup from jrsoftware.org." }
        Write-Host "Inno Setup: $c (signed by $($sig.SignerCertificate.Subject))"
        return $c
    }
    throw ('Inno Setup 6 was not found. Install it for this user, without administrator rights: ' +
        'winget install --id JRSoftware.InnoSetup --scope user --silent --accept-package-agreements --accept-source-agreements')
}

# ---- 1. The bundle.
if (-not $AllowDirty) {
    $dirty = @(& git.exe -C $repo status --porcelain -- packaging/windows tools/windows-build)
    if ($dirty.Count) { throw "packaging\windows or tools\windows-build has uncommitted changes (commit them, or -AllowDirty for a dev build):`n$($dirty -join "`n")" }
}
if (-not $BundleDir) {
    Step 'Building the bundle (Build-ServerBundle.ps1)'
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $here 'Build-ServerBundle.ps1'), '-OutDir', $OutDir)
    if ($AllowDirty) { $a += '-AllowDirty' }
    & powershell.exe @a
    if ($LASTEXITCODE -ne 0) { throw "Build-ServerBundle.ps1 failed (exit code $LASTEXITCODE)." }
    $m = @(& git.exe -C $repo show 'HEAD:server/aisignx/__init__.py') | Select-String -Pattern '^__version__\s*=\s*"([^"]+)"'
    if (-not $m) { throw 'No __version__ in server\aisignx\__init__.py.' }
    $BundleDir = Join-Path $OutDir ('AiSignX-Server-' + @($m)[0].Matches[0].Groups[1].Value)
}
$BundleDir = (Resolve-Path -LiteralPath $BundleDir).Path
Step "Checking the bundle $BundleDir"
foreach ($must in 'python\python.exe', 'app\aisignx\service_entry.py', 'winsw\WinSW-x64.exe', 'components.json', 'ffmpeg-source.json', 'SHA256SUMS') {
    if (-not (Test-Path -LiteralPath (Join-Path $BundleDir $must))) { throw "The bundle has no $must." }
}
foreach ($later in 'tools', 'aisignx-env-file.txt', 'data') {
    if (Test-Path -LiteralPath (Join-Path $BundleDir $later)) { throw "The bundle holds $later, which only an install or a portable run adds. Use a fresh bundle." }
}
Invoke-Native (Join-Path $BundleDir 'python\python.exe') @('-I', (Join-Path $here 'bundle_meta.py'), '--verify', $BundleDir) 'SHA256SUMS check' | Out-Null
$components = Get-Content -LiteralPath (Join-Path $BundleDir 'components.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$version = [string]$components.aisignx
if ($version -notmatch '^[0-9A-Za-z.+-]+$') { throw "Bad version in components.json: '$version'" }
if ($components.dev_build -and -not $AllowDirty) { throw 'The bundle is a dev build (built from a dirty tree). Rebuild it from a clean tree, or pass -AllowDirty (never ship that).' }
$vm = [regex]::Match($version, '^(\d+)(?:\.(\d+))?(?:\.(\d+))?')
if (-not $vm.Success) { throw "The version $version does not start with a number." }
$numeric = '{0}.{1}.{2}.0' -f $vm.Groups[1].Value, $(if ($vm.Groups[2].Success) { $vm.Groups[2].Value } else { '0' }), $(if ($vm.Groups[3].Success) { $vm.Groups[3].Value } else { '0' })
Write-Host "AiSignX $version (file version $numeric), commit $($components.git_commit)$(if ($components.dev_build) { ' DEV BUILD' })"

# ---- 3. The WinSW copy that becomes <install>\service\AiSignX.exe.
$staging = Join-Path $OutDir 'setup-staging'
if (Test-Path -LiteralPath $staging) { & cmd.exe /d /c rmdir /s /q "$staging" }
New-Item -ItemType Directory -Path $staging | Out-Null
$winsw = Join-Path $staging 'AiSignX.exe'
Copy-Item -LiteralPath (Join-Path $BundleDir 'winsw\WinSW-x64.exe') -Destination $winsw

# ---- 4. The ffmpeg pin.
$ff = Get-Content -LiteralPath (Join-Path $BundleDir 'ffmpeg-source.json') -Raw -Encoding UTF8 | ConvertFrom-Json
if ([string]$ff.url -notmatch '^https://[A-Za-z0-9./_-]+$') { throw "Bad ffmpeg url: $($ff.url)" }
if ([string]$ff.file -notmatch '^[A-Za-z0-9._-]+\.zip$') { throw "Bad ffmpeg file: $($ff.file)" }
if ([string]$ff.sha256 -notmatch '^[0-9a-f]{64}$') { throw "Bad ffmpeg sha256: $($ff.sha256)" }
if ([int64]$ff.size -le 0) { throw "Bad ffmpeg size: $($ff.size)" }
if ([string]$ff.version -notmatch '^[0-9A-Za-z.+-]*$') { throw "Bad ffmpeg version: $($ff.version)" }
$ffMB = [math]::Round([int64]$ff.size / 1MB)

# ---- 5./6. Compile and sign.
$iscc = Find-Iscc
$defines = @(
    "/DAppVersion=$version", "/DAppVersionNumeric=$numeric", "/DBundleDir=$BundleDir", "/DWinswExe=$winsw", "/DOutDir=$OutDir",
    "/DFfmpegUrl=$($ff.url)", "/DFfmpegFile=$($ff.file)", "/DFfmpegSha256=$($ff.sha256)", "/DFfmpegMB=$ffMB", "/DFfmpegVersion=$($ff.version)"
)
$record = Join-Path $staging 'signed'
$cert = $null
if ($CompileCheck) {
    Step 'Compile check (ISCC /O-: no output, not signed)'
    $isccArgs = @('/O-') + $defines + @($iss)
} else {
    $cert = Resolve-Thumbprint
    $signtool = Find-SignTool
    Write-Host "Signing with $($cert.Subject) ($($cert.Thumbprint)), signtool $signtool"
    $env:AISIGNX_SIGN_THUMBPRINT = $cert.Thumbprint
    $env:AISIGNX_SIGNTOOL = $signtool
    $env:AISIGNX_SIGN_TIMESTAMP = $(if ($NoTimestamp) { '' } else { $TimestampUrl })
    $env:AISIGNX_SIGN_RECORD = $record
    if ($NoTimestamp) { Write-Warning 'No timestamp: the signature stops being valid when the certificate expires. Do not ship this.' }
    $signer = Join-Path $here 'Sign-SetupFile.ps1'
    $tool = '/Saisignx=powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $q' + $signer + '$q -Path $f'
    Step "Compiling AiSignX-Server-Setup-$version.exe"
    $isccArgs = @('/DUseSignTool', $tool) + $defines + @($iss)
}
$log = Invoke-Native $iscc $isccArgs 'Inno Setup compile'
$warnings = @($log | Where-Object { $_ -match '^\s*Warning\b' -or $_ -match '\bWarning:' })
if ($warnings.Count) { throw "The compiler gave warnings (fix them; none are ignored):`n$($warnings -join "`n")" }
if ($CompileCheck) { Write-Host "`nCompile check passed (no warnings)."; return }

# ---- Check the signatures.
Step 'Checking the signatures'
$exe = Join-Path $OutDir "AiSignX-Server-Setup-$version.exe"
if (-not (Test-Path -LiteralPath $exe)) { throw "$exe was not made." }
function Assert-Signed([string]$Path, [string]$What) {
    $s = Get-AuthenticodeSignature -LiteralPath $Path
    if ($s.Status -in @('NotSigned', 'HashMismatch', 'NotSupportedFileFormat', 'Incompatible')) { throw "$What is not signed ($($s.Status))." }
    if (-not $s.SignerCertificate -or $s.SignerCertificate.Thumbprint -ne $cert.Thumbprint) { throw "$What is signed by another certificate." }
    if (-not $NoTimestamp -and -not $s.TimeStamperCertificate) { throw "$What has no timestamp." }
    $tsText = if ($s.TimeStamperCertificate) { "timestamp by $($s.TimeStamperCertificate.Subject)" } else { 'no timestamp' }
    Write-Host "    $What : $($s.Status), signer $($s.SignerCertificate.Subject), $tsText"
}
Assert-Signed $exe 'setup exe'
Assert-Signed $winsw 'WinSW wrapper (service\AiSignX.exe)'
# The uninstaller exists only inside the setup exe; Sign-SetupFile.ps1 kept a copy of each file it signed.
$uninst = @(Get-ChildItem -LiteralPath $record -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match 'unin' })
if (-not $uninst.Count) { throw "No signed uninstaller was recorded in $record (was SignedUninstaller on?)." }
foreach ($u in $uninst) {
    $copy = Join-Path $staging ("check-" + $u.BaseName + '.exe')
    Copy-Item -LiteralPath $u.FullName -Destination $copy
    Assert-Signed $copy "uninstaller ($($u.Name))"
}

$hash = (Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash.ToLowerInvariant()
[IO.File]::WriteAllText("$exe.sha256", "$hash  $(Split-Path -Leaf $exe)`n", (New-Object Text.ASCIIEncoding))
$size = (Get-Item -LiteralPath $exe).Length
Write-Host ("`nBuilt {0}`n  size   {1:N0} bytes`n  sha256 {2}`n  signer {3} ({4})`n  commit {5}{6}" -f $exe, $size, $hash, $cert.Subject,
    $cert.Thumbprint, $components.git_commit, $(if ($components.dev_build) { ' DEV BUILD: do not ship' } else { '' }))
Write-Host 'Not tested by this script: an actual install (needs administrator rights). See docs/server-setup.md.'
