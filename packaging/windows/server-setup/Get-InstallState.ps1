<#
.SYNOPSIS
    Tells the setup program what is installed already (run from {tmp} when setup starts; read-only).

.DESCRIPTION
    Writes key=value lines to -ResultFile:
      installed=<version>       the AiSignX Server version installed by the setup program ('' when none)
      compare=none|newer|same|older   this setup's -NewVersion against it (older = a downgrade: refused)
      service=0|1               the AiSignX service exists
      legacy=0|1                an install made by scripts\install-server.ps1 is there (and no AiSignX service)
      legacy_dir, legacy_data, legacy_http_port, legacy_https_port, legacy_nginx_port   its details
      data=<folder>             the data folder in use (setup's, or the old install's)
      database=sqlite|external  AISIGNX_DATABASE_URL in that data folder's settings
      error=<text>              when something could not be read (setup then stops)
    Changes nothing. Needs no administrator rights except to read a service-owned settings file (setup runs it
    as administrator).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$NewVersion,
    [Parameter(Mandatory = $true)][string]$ResultFile,
    [string]$RegistryKey = 'HKLM:\SOFTWARE\AiSignX\Server',
    [string[]]$LegacyRunner = @()      # for tests: where to look for run-server.ps1
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ServerSetup.Common.ps1')
. (Join-Path $PSScriptRoot 'ServerSetup.Upgrade.ps1')
$out = New-Object System.Collections.Generic.List[string]
function Add-Line([string]$Key, $Value) { $out.Add("$Key=" + (([string]$Value) -replace '[\r\n]+', ' ')) }
try {
    [void](ConvertTo-VersionKey $NewVersion)
    $reg = Get-ItemProperty -LiteralPath $RegistryKey -ErrorAction SilentlyContinue
    $installed = if ($reg -and $reg.PSObject.Properties['Version']) { [string]$reg.Version } else { '' }
    $dataDir = if ($reg -and $reg.PSObject.Properties['DataDir']) { [string]$reg.DataDir } else { '' }
    $hasService = [bool](Get-Service -Name $ServiceName -ErrorAction SilentlyContinue)
    Add-Line 'installed' $installed
    Add-Line 'compare' $(if (-not $installed) { 'none' } else { @{ -1 = 'older'; 0 = 'same'; 1 = 'newer' }[(Compare-AppVersion $NewVersion $installed)] })
    Add-Line 'service' ([int]$hasService)
    # The old install counts only while it is not converted: a conversion removes run-server.ps1 from its place
    # and makes the AiSignX service.
    $legacy = if ($hasService) { $null } else { Find-LegacyInstall $LegacyRunner }
    Add-Line 'legacy' ([int][bool]$legacy)
    $envFile = ''
    if ($legacy) {
        Add-Line 'legacy_dir' $legacy.InstallDir
        Add-Line 'legacy_data' $legacy.DataDir
        Add-Line 'legacy_http_port' $legacy.Port
        $old = Read-EnvValues $legacy.EnvFile
        $hp = [string]$old['AISIGNX_HTTPS_PORT']
        Add-Line 'legacy_https_port' $(if ($hp -match '^\d{1,5}$') { [int]$hp } else { 0 })
        Add-Line 'legacy_nginx_port' $legacy.NginxPort
        $dataDir = $legacy.DataDir
        $envFile = $legacy.EnvFile
    } elseif ($dataDir) {
        $envFile = Join-Path $dataDir 'config\aisignx.env'
    }
    Add-Line 'data' $dataDir
    Add-Line 'database' $(if ($envFile -and (Test-ExternalDatabase (Read-EnvValues $envFile))) { 'external' } else { 'sqlite' })
} catch {
    Add-Line 'error' $_.Exception.Message
}
# UTF-8 with a BOM (folder names may not be ASCII); the first line is a comment, so a BOM never ends up in a key.
$out.Insert(0, '# AiSignX install state')
[IO.File]::WriteAllLines($ResultFile, $out.ToArray(), (New-Object Text.UTF8Encoding $true))
exit 0
