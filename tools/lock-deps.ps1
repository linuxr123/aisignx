<#
.SYNOPSIS
    Re-compile the hashed dependency locks: server\requirements.txt and server\requirements-dev.txt.

.DESCRIPTION
    The version ranges live in server\requirements.in (runtime) and server\requirements-dev.in (tests, pip-audit).
    This script compiles them with uv into exact pins with --hash lines. The locks are "universal": one file works on
    Windows and Linux and on Python 3.10 to 3.14 (environment markers pick the right line).

    uv keeps the versions already in the lock unless a range forbids them, so a plain run changes nothing
    but the lines for packages you added or removed.

    How to bump a package:
      * Inside its range:  powershell -File tools\lock-deps.ps1 -Upgrade cryptography
      * Several at once:   -Upgrade pillow,waitress   or   -Upgrade pillow waitress
        (PowerShell does not allow -Upgrade twice on one command line.)
      * Past its range:    edit the range in server\requirements.in first, then run the line above.
      * Everything:        powershell -File tools\lock-deps.ps1 -UpgradeAll
    Then install the new lock into the venv, run the tests, and commit the .in and .txt files together:
      server\.venv\Scripts\python -m pip install --require-hashes -r server\requirements-dev.txt

    uv is taken from server\.venv (install it there with: server\.venv\Scripts\python -m pip install uv)
    or from PATH. If pip-audit is installed in the venv, the script runs it on both locks at the end.

.EXAMPLE
    powershell -File tools\lock-deps.ps1
.EXAMPLE
    powershell -File tools\lock-deps.ps1 -Upgrade pillow,waitress
.EXAMPLE
    powershell -File tools\lock-deps.ps1 -Upgrade pillow waitress
#>
[CmdletBinding()]
param(
    # Package names: an array, one string with commas ("pillow,waitress": powershell -File passes it that way),
    # or several names after -Upgrade.
    [string[]]$Upgrade = @(),
    [switch]$UpgradeAll,
    [switch]$NoAudit,
    # The names after the first one in "-Upgrade pillow waitress".
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$MorePackages = @()
)

$ErrorActionPreference = 'Stop'
$Upgrade = @(@($Upgrade) + @($MorePackages) | ForEach-Object { "$_" -split '[,\s]+' } | Where-Object { $_ })
foreach ($name in $Upgrade) {
    # A package name (PEP 508); anything else, such as a stray option, stops here instead of reaching uv.
    if ($name -notmatch '^[A-Za-z0-9]([A-Za-z0-9._-]*[A-Za-z0-9])?$') { throw "'$name' is not a package name (use -Upgrade name1,name2)." }
}
$server = Join-Path (Split-Path -Parent $PSScriptRoot) 'server'
$venvScripts = Join-Path $server '.venv\Scripts'

$uv = Join-Path $venvScripts 'uv.exe'
if (-not (Test-Path $uv)) {
    $cmd = Get-Command uv -ErrorAction SilentlyContinue
    if ($null -eq $cmd) {
        throw "uv not found. Install it with: server\.venv\Scripts\python -m pip install uv"
    }
    $uv = $cmd.Source
}

$common = @('--universal', '--generate-hashes', '--python-version', '3.10', '--quiet',
            '--custom-compile-command', 'powershell -File tools\lock-deps.ps1')
if ($UpgradeAll) { $common += '--upgrade' }
foreach ($name in $Upgrade) { $common += @('--upgrade-package', $name) }

Push-Location $server
try {
    # Runtime first: the dev lock is constrained to the runtime pins (-c requirements.txt).
    foreach ($pair in @(@('requirements.in', 'requirements.txt'), @('requirements-dev.in', 'requirements-dev.txt'))) {
        Write-Host "Compiling $($pair[1]) from $($pair[0])"
        & $uv pip compile $pair[0] -o $pair[1] @common
        if ($LASTEXITCODE -ne 0) { throw "uv pip compile failed for $($pair[0])" }
    }

    $audit = Join-Path $venvScripts 'pip-audit.exe'
    if (-not $NoAudit -and (Test-Path $audit)) {
        foreach ($lock in @('requirements.txt', 'requirements-dev.txt')) {
            Write-Host "pip-audit $lock"
            & $audit -r $lock --disable-pip --require-hashes
            if ($LASTEXITCODE -ne 0) { Write-Warning "pip-audit reported findings in $lock (see above)." }
        }
    }
} finally {
    Pop-Location
}
Write-Host 'Done. Review the diff, install the dev lock into the venv, run pytest, and commit the .in and .txt files.'
