<#
.SYNOPSIS
    Sign ONE file with signtool for the server setup build, and check the result. Inno Setup's compiler calls it
    (the "aisignx" sign tool that Build-ServerSetup.ps1 defines) for the setup exe, the uninstaller and the WinSW
    wrapper. Not meant to be run by hand.

.DESCRIPTION
    Settings come from the environment that Build-ServerSetup.ps1 sets, never from the command line Inno passes:
      AISIGNX_SIGN_THUMBPRINT   40 hex: the code-signing certificate in Cert:\CurrentUser\My
      AISIGNX_SIGNTOOL          full path of signtool.exe
      AISIGNX_SIGN_TIMESTAMP    RFC 3161 timestamp server; empty = no timestamp (only with -NoTimestamp)
      AISIGNX_SIGN_RECORD       folder: a copy of every signed file goes there, so the build can check the
                                uninstaller too (it only exists inside the compiled setup)
    After signing, the file is read back: the signer's thumbprint must be the one asked for and, with a timestamp
    server, the signature must carry a timestamp. (A self-signed certificate reads back as UnknownError until it
    is trusted on this PC; that is expected.) Inno retries a failed call (SignToolRetryCount).
#>
param([Parameter(Mandatory = $true)][string]$Path)
$ErrorActionPreference = 'Stop'
try {
    $thumb = [string]$env:AISIGNX_SIGN_THUMBPRINT
    $signtool = [string]$env:AISIGNX_SIGNTOOL
    $ts = [string]$env:AISIGNX_SIGN_TIMESTAMP
    $record = [string]$env:AISIGNX_SIGN_RECORD
    if ($thumb -notmatch '^[0-9A-Fa-f]{40}$') { throw 'AISIGNX_SIGN_THUMBPRINT is not 40 hex characters.' }
    $thumb = $thumb.ToUpperInvariant()
    if (-not $signtool -or -not (Test-Path -LiteralPath $signtool -PathType Leaf)) { throw "signtool not found: '$signtool'" }
    if ($ts -and $ts -notmatch '^https?://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._~/-]*)?$') { throw "Bad timestamp URL: $ts" }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "File not found: $Path" }

    $a = @('sign', '/sha1', $thumb, '/s', 'My', '/fd', 'SHA256', '/d', 'AiSignX Server')
    if ($ts) { $a += @('/tr', $ts, '/td', 'SHA256') }
    $a += $Path
    $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $out = & $signtool @a 2>&1; $code = $LASTEXITCODE } finally { $ErrorActionPreference = $old }
    $out | ForEach-Object { Write-Host "    $_" }
    if ($code -ne 0) { throw "signtool failed (exit code $code)" }

    $sig = Get-AuthenticodeSignature -LiteralPath $Path
    if ($sig.Status -in @('NotSigned', 'HashMismatch', 'NotSupportedFileFormat', 'Incompatible')) { throw "Read-back failed: $($sig.Status)" }
    if (-not $sig.SignerCertificate -or $sig.SignerCertificate.Thumbprint -ne $thumb) { throw 'The file is signed by another certificate than asked for.' }
    if ($ts -and -not $sig.TimeStamperCertificate) { throw 'The signature has no timestamp.' }
    if ($record) {
        if (-not (Test-Path -LiteralPath $record)) { New-Item -ItemType Directory -Path $record | Out-Null }
        $n = '{0:yyyyMMddHHmmssfff}-{1}' -f (Get-Date), (Split-Path -Leaf $Path)
        Copy-Item -LiteralPath $Path -Destination (Join-Path $record $n)
    }
    Write-Host "Signed $(Split-Path -Leaf $Path) ($($sig.Status), $(if ($ts) { 'timestamped' } else { 'no timestamp' }))"
    exit 0
} catch {
    Write-Host "Sign-SetupFile: $($_.Exception.Message)"
    exit 1
}
