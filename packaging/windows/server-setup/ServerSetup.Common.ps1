# Shared helpers for the AiSignX server setup scripts (dot-sourced; Windows PowerShell 5.1).
# The setup program runs these scripts as administrator from its own temp folder ({tmp}, which only that
# administrator, Administrators and SYSTEM may change); the uninstaller runs Uninstall-Server.ps1 from
# <install>\scripts, which setup has locked by then. Nothing here runs Python: the service migrates the database and
# makes its certificate itself, under its own account (docs/server-installer-design.md).
Set-StrictMode -Version Latest

$ServiceName = 'AiSignX'
$FirewallGroup = 'AiSignX Server'
$SidAdmins = 'S-1-5-32-544'
$SidSystem = 'S-1-5-18'
$SidUsers = 'S-1-5-32-545'
# Where the setup program keeps what later setups need (InstallDir, DataDir, DataId, ...).
$SetupRegistryKey = 'HKLM:\SOFTWARE\AiSignX\Server'
# The default data folder. Not ProgramData\AiSignX: the Windows player's set-up script uses that one and lets Users
# change it.
$DefaultDataDir = Join-Path $env:ProgramData 'AiSignXServer'
# The folders in the data folder that the service may change. config\ (aisignx.env) stays read-only to it.
$WritableDataDirs = @('instance', 'uploads', 'downloads', 'backups', 'logs', 'plugin-cache', 'tls')
$script:SetupDryRun = $false
$script:SetupDryRunLog = New-Object System.Collections.Generic.List[string]
# Tests only (tools\windows-build): a SID that counts as a trusted owner, because temp folders belong to the user
# running the tests. The setup scripts never set it.
$script:SetupTestSid = ''

function Write-Step([string]$Text) { Write-Host "==> $Text" }

function Assert-SafePath([string]$Path, [string]$What) {
    # A local, absolute folder path without characters that would need quoting in cmd, icacls, WinSW (%VAR%
    # expansion) or a .env file. Not a drive root.
    if (-not $Path) { throw "$What is empty." }
    if ($Path -notmatch '^[A-Za-z]:\\[^\\]') { throw "$What must be a full local path such as C:\ProgramData\AiSignXServer, not '$Path'." }
    if ($Path -match '["%&|<>^''#!;=`$*?]' -or $Path.Contains('..') -or $Path.EndsWith('\') -or $Path.Contains('\\')) {
        throw "$What '$Path' contains a character setup does not accept (one of "" % & | < > ^ ' # ! ; = ` `$ * ?, or ..)."
    }
}

function Test-Inside([string]$Child, [string]$Parent) {
    $c = $Child.TrimEnd('\') + '\'
    $p = $Parent.TrimEnd('\') + '\'
    return $c.StartsWith($p, [StringComparison]::OrdinalIgnoreCase)
}

function Get-ServiceSid([string]$Name) {
    # The per-service SID Windows derives from the service name (NT SERVICE\<name>): S-1-5-80- and the SHA-1 of the
    # upper-case name in UTF-16LE as five 32-bit little-endian numbers. Same as "sc.exe showsid <name>".
    $sha = [Security.Cryptography.SHA1]::Create()
    try { $h = $sha.ComputeHash([Text.Encoding]::Unicode.GetBytes($Name.ToUpperInvariant())) } finally { $sha.Dispose() }
    $parts = foreach ($i in 0..4) { [BitConverter]::ToUInt32($h, $i * 4) }
    return 'S-1-5-80-' + ($parts -join '-')
}

function Invoke-Checked([string]$Exe, [string[]]$Arguments, [string]$What) {
    if ($script:SetupDryRun) { $script:SetupDryRunLog.Add("$Exe $($Arguments -join ' ')"); return }
    # Windows PowerShell turns each stderr line of a native program into an error record; with 'Stop' the first one
    # would throw before the exit code is known.
    $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $out = & $Exe @Arguments 2>&1; $code = $LASTEXITCODE } finally { $ErrorActionPreference = $old }
    $out | ForEach-Object { Write-Host "    $_" }
    if ($code -ne 0) { throw "$What failed (exit code $code): $($out -join ' ')" }
}

function Set-Permissions {
    # icacls, checked, always with /L (act on a link itself, never on its target) and never with /T: icacls /T follows
    # junctions, so a link planted in a folder the service can write would carry the change anywhere on the disk.
    # Inheritance carries the folder's rules to the files inside it instead.
    Invoke-Checked 'icacls.exe' (@($args) + @('/L', '/Q')) "icacls $($args -join ' ')"
}

function Remove-OtherRules([string]$Path, [string[]]$Keep) {
    # Removes every explicit rule on $Path for an account not in $Keep (icacls /remove: grant and deny rules).
    if ($script:SetupDryRun) { return }
    $others = @((Get-Acl -LiteralPath $Path).GetAccessRules($true, $false, [Security.Principal.SecurityIdentifier]) |
        ForEach-Object { $_.IdentityReference.Value } | Where-Object { $Keep -notcontains $_ } | Sort-Object -Unique)
    foreach ($s in $others) { Set-Permissions $Path /remove "*$s" }
}

function Test-Link([string]$Path) {
    (Test-Path -LiteralPath $Path) -and [bool]((Get-Item -LiteralPath $Path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)
}

function Get-TestSids { if ($script:SetupTestSid) { return @($script:SetupTestSid) } return @() }

function Test-TrustedOwner([string]$Path) {
    $owner = (Get-Acl -LiteralPath $Path).GetOwner([Security.Principal.SecurityIdentifier]).Value
    return (@($SidAdmins, $SidSystem) + (Get-TestSids)) -contains $owner
}

function Test-ServiceInFolder([string]$PathName, [string]$Folder) {
    # True when a service's PathName ("C:\...\AiSignX.exe" args, or unquoted) starts a program inside $Folder.
    $p = ([string]$PathName).Trim()
    if (-not $p) { return $false }
    if ($p -match '^"([^"]+)"') { return Test-Inside $Matches[1] $Folder }
    return $p.StartsWith($Folder.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)
}

function Get-ServicePathName {
    # The AiSignX service's command line, or '' when there is no such service.
    $i = Get-CimInstance Win32_Service -Filter "Name='$ServiceName'" -ErrorAction SilentlyContinue
    if ($i -and $i.PathName) { return [string]$i.PathName }
    return ''
}

function Assert-NotLink([string]$Path) {
    if (Test-Link $Path) { throw "$Path is a link (junction or symbolic link), not a real folder or file. Remove the link and run setup again." }
}

function Remove-Tree([string]$Path) {
    # cmd's rmdir removes a junction or link it meets, never what it points to; Remove-Item -Recurse in Windows
    # PowerShell 5.1 can follow them.
    if (-not (Test-Path -LiteralPath $Path)) { return }
    Assert-SafePath $Path 'The folder to delete'
    if ($script:SetupDryRun) { $script:SetupDryRunLog.Add("rmdir /s /q $Path"); return }
    if ((Get-Item -LiteralPath $Path -Force).PSIsContainer) { & cmd.exe /d /c rmdir /s /q "$Path" } else { Remove-Item -LiteralPath $Path -Force }
    if (Test-Path -LiteralPath $Path) { throw "Could not delete $Path (is a program still using it?)." }
}

function Set-Junction([string]$Link, [string]$Target) {
    # <install>\current -> versions\<version>. An existing junction is removed (rmdir removes only the link); a real
    # folder in its place is refused.
    if (-not (Test-Path -LiteralPath $Target -PathType Container)) { throw "$Target does not exist." }
    if (Test-Path -LiteralPath $Link) {
        if (-not (Test-Link $Link)) { throw "$Link is a real folder, not the junction setup makes. Move it away and run setup again." }
        if (-not $script:SetupDryRun) { & cmd.exe /d /c rmdir "$Link"; if (Test-Path -LiteralPath $Link) { throw "Could not remove the old junction $Link." } }
    }
    if ($script:SetupDryRun) { $script:SetupDryRunLog.Add("junction $Link -> $Target"); return }
    New-Item -ItemType Junction -Path $Link -Target $Target | Out-Null
    if (-not (Test-Link $Link)) { throw "Could not make the junction $Link." }
}

function Write-EnvFile([string]$Path, [System.Collections.IDictionary]$Values) {
    # Sets the given keys in a .env file and keeps every other line as it is. Values are single-quoted (python-dotenv
    # reads them literally: backslashes stay, nothing is expanded).
    $lines = New-Object System.Collections.Generic.List[string]
    if (Test-Path -LiteralPath $Path) { foreach ($l in [IO.File]::ReadAllLines($Path)) { $lines.Add($l) } }
    else {
        $lines.Add('# AiSignX server settings, written by the setup program. Only administrators may change this file;')
        $lines.Add('# the service reads it. Restart the AiSignX service after a change. All keys: server\aisignx\config.py.')
    }
    foreach ($key in $Values.Keys) {
        if ($key -notmatch '^AISIGNX_[A-Z0-9_]+$') { throw "Bad settings key $key" }
        $value = [string]$Values[$key]
        if ($value.Contains("'") -or $value.Contains("`n") -or $value.Contains("`r")) { throw "Bad value for $key" }
        $line = "$key='$value'"
        $pattern = '^\s*(export\s+)?' + [regex]::Escape($key) + '\s*='
        $found = $false
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match $pattern) { if (-not $found) { $lines[$i] = $line; $found = $true } else { $lines[$i] = '# (replaced by setup) ' + $lines[$i] } }
        }
        if (-not $found) { $lines.Add($line) }
    }
    if ($script:SetupDryRun) { $script:SetupDryRunLog.Add("write $Path"); return }
    [IO.File]::WriteAllText($Path, (($lines -join "`r`n") + "`r`n"), (New-Object Text.UTF8Encoding $false))
}

function ConvertTo-XmlText([string]$Text) { return [Security.SecurityElement]::Escape($Text) }

function New-ServiceXml([string]$Template, [string]$InstallDir, [string]$DataDir, [int]$HttpsPort, [int]$HttpPort, [bool]$Ffmpeg) {
    $ff = ''
    if ($Ffmpeg) {
        $ff = '  <env name="AISIGNX_FFMPEG" value="' + (ConvertTo-XmlText "$InstallDir\current\tools\ffmpeg\ffmpeg.exe") + "`"/>`r`n" +
              '  <env name="AISIGNX_FFPROBE" value="' + (ConvertTo-XmlText "$InstallDir\current\tools\ffmpeg\ffprobe.exe") + "`"/>`r`n"
    }
    $xml = [IO.File]::ReadAllText($Template)
    $xml = $xml.Replace('@INSTALL_DIR@', (ConvertTo-XmlText $InstallDir)).Replace('@DATA_DIR@', (ConvertTo-XmlText $DataDir))
    $xml = $xml.Replace('@HTTPS_PORT@', [string]$HttpsPort).Replace('@HTTP_PORT@', [string]$HttpPort).Replace('@FFMPEG_ENV@', $ff)
    if ($xml -match '@[A-Z_]+@') { throw "The service template still has a placeholder: $($Matches[0])" }
    [void]([xml]$xml)   # must parse
    return $xml
}

function Expand-Ffmpeg([string]$Zip, [string]$SourceJson, [string]$Dest) {
    # Unpacks the members ffmpeg-source.json names from the gyan.dev zip into $Dest, after checking size and
    # SHA-256 again (the setup program checked the hash while downloading). The zip has one top folder.
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $src = Get-Content -LiteralPath $SourceJson -Raw | ConvertFrom-Json
    $len = (Get-Item -LiteralPath $Zip).Length
    if ($len -ne [int64]$src.size) { throw "ffmpeg zip size is $len, expected $($src.size)." }
    $hash = (Get-FileHash -LiteralPath $Zip -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($hash -ne ([string]$src.sha256).ToLowerInvariant()) { throw "ffmpeg zip SHA-256 is $hash, expected $($src.sha256)." }
    $tmp = "$Dest.new"
    Remove-Tree $tmp
    New-Item -ItemType Directory -Path $tmp -Force | Out-Null
    $z = [IO.Compression.ZipFile]::OpenRead($Zip)
    try {
        $tops = @($z.Entries | ForEach-Object { ($_.FullName -split '/')[0] } | Sort-Object -Unique)
        if ($tops.Count -ne 1) { throw "ffmpeg zip has $($tops.Count) top folders, expected one." }
        foreach ($m in $src.extract.PSObject.Properties) {
            $name = [string]$m.Value
            if ($name -notmatch '^[A-Za-z0-9._-]+$') { throw "Bad file name in ffmpeg-source.json: $name" }
            $full = $tops[0] + '/' + [string]$m.Name
            $entry = @($z.Entries | Where-Object { $_.FullName -ceq $full })
            if ($entry.Count -ne 1) { throw "ffmpeg zip has no $full." }
            [IO.Compression.ZipFileExtensions]::ExtractToFile($entry[0], (Join-Path $tmp $name), $false)
        }
    } finally { $z.Dispose() }
    [IO.File]::WriteAllText((Join-Path $tmp 'SOURCE.txt'), ("Downloaded by the AiSignX setup program from`r`n  $($src.url)`r`n" +
        "SHA-256 $hash. ffmpeg is not part of AiSignX: it is licensed under its own terms (LICENSE, README.txt).`r`n"), (New-Object Text.UTF8Encoding $false))
    Remove-Tree $Dest
    Move-Item -LiteralPath $tmp -Destination $Dest
}

function Get-SetupLinks([string]$LogFile) {
    # The links from the last "Finish setup in a browser" block that service_entry printed into the service log.
    if (-not (Test-Path -LiteralPath $LogFile)) { return @() }
    $lines = @(Get-Content -LiteralPath $LogFile -Tail 400 -ErrorAction SilentlyContinue)
    $start = -1
    for ($i = $lines.Count - 1; $i -ge 0; $i--) { if ($lines[$i] -like 'Finish setup in a browser with this link*') { $start = $i; break } }
    if ($start -lt 0) { return @() }
    $links = @()
    for ($i = $start + 1; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^\s+(https?://\S+/setup/\?token=[A-Za-z0-9_-]+)\s*$') { $links += $Matches[1] } else { break }
    }
    return $links
}

function Get-PortUsers([int]$Port, [string]$InstallDir) {
    # Processes listening on the TCP port, other than this install's own Python (a reinstall over a running server).
    $busy = @()
    foreach ($c in @(Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue)) {
        $p = Get-Process -Id $c.OwningProcess -ErrorAction SilentlyContinue
        $path = if ($p) { try { $p.Path } catch { $null } } else { $null }
        if ($InstallDir -and $path -and (Test-Inside $path $InstallDir)) { continue }
        $busy += $(if ($p) { "$($p.ProcessName) (process $($c.OwningProcess))" } else { "process $($c.OwningProcess)" })
    }
    return @($busy | Sort-Object -Unique)
}
