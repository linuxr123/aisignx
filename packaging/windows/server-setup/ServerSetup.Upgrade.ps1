# Upgrade, rollback and conversion helpers for the AiSignX server setup scripts (dot-sourced after
# ServerSetup.Common.ps1; Windows PowerShell 5.1). Pure functions first (tested by
# tools\windows-build\Test-UpgradeHelpers.ps1 without administrator rights), then the ones that change the system.
# No Python runs here: the database copy is a file copy made while the service is stopped, and the service migrates
# the database itself when it starts (docs/server-installer-design.md, "Upgrades and rollback").

# What scripts\install-server.ps1 (the old, deprecated installer) makes. Read only to detect and convert it.
$LegacyTaskName = 'AiSignX Server'
$LegacyNginxTasks = @('AiSignX nginx', 'AiSignX nginx reload', 'AiSignX nginx update')
$LegacyRuleNames = @('AiSignX server', 'AiSignX nginx HTTPS', 'AiSignX nginx HTTP')
$LegacyProgramItems = @('app', 'app.prev', 'app.new', 'venv', 'run-server.ps1', 'setup-link.ps1', 'tools')
$LegacyListenSsl = '^\s*listen\s+(?:\[::\]:)?(\d{1,5})\s+ssl\b'
# The folder keys the old installer wrote, and where the new layout keeps them (relative to the data folder).
$LegacyDirKeys = [ordered]@{
    AISIGNX_INSTANCE_DIR = 'instance'; AISIGNX_UPLOAD_DIR = 'uploads'; AISIGNX_BACKUP_DIR = 'backups'
    AISIGNX_LOG_DIR = 'logs'; AISIGNX_TLS_DIR = 'tls'; AISIGNX_PLUGIN_CACHE_DIR = 'plugin-cache'
}
$KeepVersions = 2        # the version just installed and the one before it
$KeepSnapshots = 3       # pre-upgrade / pre-convert copies in <data>\setup-backups
# Setup's own data copies: only Administrators and SYSTEM (the service may change <data>\backups, so not there).
$SnapshotDirName = 'setup-backups'
$SnapshotHashFile = 'hashes.txt'

# ---------- versions ----------

function ConvertTo-VersionKey([string]$Version) {
    # A PEP 440 subset (what server\aisignx\__init__.py uses): 3.0.0, 3.0.1rc1, 3.0.0.dev0, 3.0.0.post1, 3.0.0b2.dev1.
    # Order: 1.0.dev0 < 1.0a1.dev0 < 1.0a1 < 1.0b1 < 1.0rc1 < 1.0 < 1.0.post1.dev0 < 1.0.post1.
    $re = '^v?(\d+(?:\.\d+)*)(?:[-_.]?(a|b|rc)(\d*))?(?:[-_.]?post(\d*))?(?:[-_.]?dev(\d*))?(?:\+[0-9a-z.]+)?$'
    $m = [regex]::Match(([string]$Version).Trim().ToLowerInvariant(), $re)
    if (-not $m.Success) { throw "'$Version' is not a version number setup understands." }
    $release = @($m.Groups[1].Value -split '\.' | ForEach-Object { [int64]$_ })
    $num = { param($g) if ($g.Value) { [int64]$g.Value } else { [int64]0 } }
    $hasPre = $m.Groups[2].Success; $hasPost = $m.Groups[4].Success; $hasDev = $m.Groups[5].Success
    if ($hasPre) { $pre = @(@{ a = 0; b = 1; rc = 2 }[$m.Groups[2].Value], (& $num $m.Groups[3])) }
    elseif ($hasDev -and -not $hasPost) { $pre = @(-1, 0) }      # 1.0.dev0 comes before 1.0a1
    else { $pre = @(3, 0) }                                       # a final release
    $post = if ($hasPost) { & $num $m.Groups[4] } else { [int64]-1 }
    $dev = if ($hasDev) { & $num $m.Groups[5] } else { [int64]::MaxValue }
    return [pscustomobject]@{ Release = $release; Tail = @($pre[0], $pre[1], $post, $dev) }
}

function Compare-AppVersion([string]$A, [string]$B) {
    # -1 when A is older than B, 0 when they are the same version, 1 when A is newer.
    $ka = ConvertTo-VersionKey $A; $kb = ConvertTo-VersionKey $B
    $n = [Math]::Max($ka.Release.Count, $kb.Release.Count)
    for ($i = 0; $i -lt $n; $i++) {
        $x = if ($i -lt $ka.Release.Count) { $ka.Release[$i] } else { 0 }
        $y = if ($i -lt $kb.Release.Count) { $kb.Release[$i] } else { 0 }
        if ($x -ne $y) { return $(if ($x -lt $y) { -1 } else { 1 }) }
    }
    for ($i = 0; $i -lt 4; $i++) {
        if ($ka.Tail[$i] -ne $kb.Tail[$i]) { return $(if ($ka.Tail[$i] -lt $kb.Tail[$i]) { -1 } else { 1 }) }
    }
    return 0
}

function Get-VersionsToRemove([string[]]$Names, [string]$Current, [string]$Previous, [int]$Keep = $KeepVersions) {
    # The version folders to delete after a good upgrade: keep the current one, the one it replaced, and (after a
    # repair, when both are the same) the newest other one, up to $Keep. Names that are not versions are left alone.
    $keepSet = New-Object System.Collections.Generic.List[string]
    foreach ($v in @($Current, $Previous)) {
        if ($v -and $keepSet.Count -lt $Keep -and -not ($keepSet -contains $v) -and ($Names -contains $v)) { $keepSet.Add($v) }
    }
    $others = @($Names | Where-Object { -not ($keepSet -contains $_) } | Where-Object { try { [void](ConvertTo-VersionKey $_); $true } catch { $false } })
    # Newest first (a simple insertion sort with Compare-AppVersion; there are only a few).
    $sorted = New-Object System.Collections.Generic.List[string]
    foreach ($o in $others) {
        $i = 0
        while ($i -lt $sorted.Count -and (Compare-AppVersion $sorted[$i] $o) -ge 0) { $i++ }
        $sorted.Insert($i, $o)
    }
    $remove = @()
    foreach ($o in $sorted) { if ($keepSet.Count -lt $Keep) { $keepSet.Add($o) } else { $remove += $o } }
    return $remove
}

# ---------- settings files ----------

function Read-EnvValues([string]$Path) {
    # The AISIGNX_* keys of a .env file, as the old installer and python-dotenv read them (quotes trimmed). Other keys
    # are ignored: scripts that run as administrator take only AiSignX settings.
    $values = [ordered]@{}
    if (-not (Test-Path -LiteralPath $Path)) { return $values }
    foreach ($l in [IO.File]::ReadAllLines($Path)) {
        if ($l -cmatch '^\s*(?:export\s+)?(AISIGNX_[A-Z0-9_]+)\s*=\s*(.*?)\s*$') {
            $v = $Matches[2]
            if ($v.Length -ge 2 -and (($v[0] -eq '"' -and $v[-1] -eq '"') -or ($v[0] -eq "'" -and $v[-1] -eq "'"))) { $v = $v.Substring(1, $v.Length - 2) }
            $values[$Matches[1]] = $v
        }
    }
    return $values
}

function Test-ExternalDatabase([System.Collections.IDictionary]$Values) {
    # True when AISIGNX_DATABASE_URL names a database other than SQLite (setup cannot copy and restore it).
    $url = [string]$Values['AISIGNX_DATABASE_URL']
    return [bool]($url -and -not $url.Trim().ToLowerInvariant().StartsWith('sqlite:'))
}

# ---------- the old install-server.ps1 install ----------

function Read-LegacyRunner([string]$Runner) {
    # Reads run-server.ps1 as scripts\install-server.ps1 writes it, or returns $null when the file is not one.
    if (-not $Runner -or -not (Test-Path -LiteralPath $Runner -PathType Leaf)) { return $null }
    $text = [IO.File]::ReadAllText($Runner)
    $envM = [regex]::Match($text, "Get-Content\s+'([^']+\\aisignx\.env)'")
    $app = [regex]::Match($text, "Set-Location\s+'([^']+)'")
    $venv = [regex]::Match($text, "&\s+'([^']+)\\Scripts\\flask\.exe'\s+--app\s+wsgi\s+serve\b")
    $port = [regex]::Match($text, 'serve\s+--host\s+\S+\s+--port\s+(\d{1,5})')
    if (-not ($envM.Success -and $app.Success -and $venv.Success -and $port.Success)) { return $null }
    $installDir = Split-Path -Parent $Runner
    $dataDir = Split-Path -Parent $envM.Groups[1].Value
    $info = [ordered]@{
        Runner = $Runner; InstallDir = $installDir; App = $app.Groups[1].Value; Venv = $venv.Groups[1].Value
        EnvFile = $envM.Groups[1].Value; DataDir = $dataDir; Port = [int]$port.Groups[1].Value
        NginxConf = (Join-Path $dataDir 'nginx\app\conf\nginx.conf'); NginxPort = 0
    }
    if (Test-Path -LiteralPath $info.NginxConf) {
        foreach ($l in [IO.File]::ReadAllLines($info.NginxConf)) { if ($l -match $LegacyListenSsl) { $info.NginxPort = [int]$Matches[1]; break } }
    }
    return [pscustomobject]$info
}

function Test-LegacyTaskPrincipal([string]$UserId) {
    # True when a scheduled task runs as LOCAL SERVICE, as install-server.ps1 registers it. Only an administrator can
    # register such a task; anybody can register a task of their own named 'AiSignX Server'.
    if ($UserId -eq 'S-1-5-19') { return $true }
    try { return (New-Object Security.Principal.NTAccount $UserId).Translate([Security.Principal.SecurityIdentifier]).Value -eq 'S-1-5-19' } catch { return $false }
}

function Find-LegacyInstall([string[]]$Candidates = @()) {
    # The old install, if this PC has one: run-server.ps1 in Program Files\AiSignX, or wherever the scheduled task
    # 'AiSignX Server' points when that task runs as LOCAL SERVICE. Returns $null when there is none. A conversion
    # also checks Get-LegacyProblem (ServerSetup.Folders.ps1) before it changes anything.
    $paths = @($Candidates)
    if (-not $paths) {
        $paths = @(Join-Path $env:ProgramFiles 'AiSignX\run-server.ps1')
        try {
            $t = Get-ScheduledTask -TaskName $LegacyTaskName -ErrorAction Stop
            if (Test-LegacyTaskPrincipal ([string]$t.Principal.UserId)) {
                foreach ($a in @($t.Actions)) { if ([string]$a.Arguments -match '-File\s+"([^"]+\.ps1)"') { $paths += $Matches[1] } }
            }
        } catch { }
    }
    foreach ($p in $paths | Select-Object -Unique) {
        $info = Read-LegacyRunner $p
        if ($info) { return $info }
    }
    return $null
}

function ConvertFrom-LegacySettings([System.Collections.IDictionary]$Values, [string]$DataDir, [int]$HttpsPort, [int]$HttpPort, [int]$NginxPort) {
    # The settings for <data>\config\aisignx.env from the old aisignx.env. Returns @{ Settings; Notes }.
    #  - folder keys must point at the usual folder in the data folder (setup sets permissions only there) and are
    #    dropped (the new defaults are the same folders);
    #  - AISIGNX_FFMPEG / AISIGNX_FFPROBE are dropped: setup brings its own ffmpeg;
    #  - with nginx in front (setup-nginx.ps1), the proxy keys are dropped (the server now serves HTTPS itself, with
    #    the certificate nginx used: tls\server.crt), and plain HTTP stays restricted (screens used HTTPS);
    #  - without nginx and without built-in HTTPS, screens were paired over plain HTTP, so AISIGNX_LAN_HTTP=full;
    #  - an AISIGNX_LAN_HTTP the old file had is kept;
    #  - every other AISIGNX_* key (the secret key, SMTP, limits...) is kept as it is.
    $settings = [ordered]@{}
    $notes = New-Object System.Collections.Generic.List[string]
    foreach ($k in $Values.Keys) {
        $v = [string]$Values[$k]
        if ($LegacyDirKeys.Contains($k)) {
            $want = Join-Path $DataDir $LegacyDirKeys[$k]
            if ($v.TrimEnd('\', '/').Replace('/', '\') -ine $want) {
                throw "The old settings put $k at '$v', outside $want. Setup only manages the folders in the data folder: move that data to $want, remove the line from the old aisignx.env and run setup again."
            }
            continue
        }
        if ($k -in 'AISIGNX_FFMPEG', 'AISIGNX_FFPROBE') { $notes.Add("$k is no longer set: setup installs its own ffmpeg."); continue }
        if (($k -in 'AISIGNX_PROXY_HOPS', 'AISIGNX_TRUSTED_PROXIES') -and $NginxPort) { $notes.Add("$k dropped: nginx is no longer in front; the server serves HTTPS itself on port $HttpsPort."); continue }
        if ($k -in 'AISIGNX_HTTP_PORT', 'AISIGNX_HTTPS_PORT', 'AISIGNX_LAN_HTTP') { continue }
        $settings[$k] = $v
    }
    $settings['AISIGNX_INSTANCE_DIR'] = Join-Path $DataDir 'instance'
    $settings['AISIGNX_HTTPS_PORT'] = "$HttpsPort"
    $settings['AISIGNX_HTTP_PORT'] = "$HttpPort"
    $oldLan = ([string]$Values['AISIGNX_LAN_HTTP']).Trim().ToLowerInvariant()
    $oldHttps = [string]$Values['AISIGNX_HTTPS_PORT']
    if ($oldLan -in 'restricted', 'full') { $settings['AISIGNX_LAN_HTTP'] = $oldLan }
    elseif ($NginxPort -or ($oldHttps -match '^\d+$' -and [int]$oldHttps -gt 0)) { $settings['AISIGNX_LAN_HTTP'] = 'restricted' }
    else {
        $settings['AISIGNX_LAN_HTTP'] = 'full'
        $notes.Add("Screens were paired over plain HTTP on port ${HttpPort}: it stays fully open (AISIGNX_LAN_HTTP=full). Move screens to HTTPS on port $HttpsPort, then set it to restricted.")
    }
    return @{ Settings = $settings; Notes = $notes.ToArray() }
}

# ---------- data copies (pre-upgrade / pre-convert) ----------

function Get-JunctionTarget([string]$Link) {
    # Where a junction points, or '' when $Link is not a link.
    if (-not (Test-Link $Link)) { return '' }
    $t = @((Get-Item -LiteralPath $Link -Force).Target)
    if (-not $t.Count -or -not $t[0]) { return '' }
    return ([string]$t[0]) -replace '^\\\\\?\\', ''
}

function Get-FolderBytes([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return [int64]0 }
    $sum = [int64]0
    # -Force without -Attributes !ReparsePoint would walk into links; skip them.
    $stack = New-Object System.Collections.Generic.Stack[string]; $stack.Push($Path)
    while ($stack.Count) {
        foreach ($i in Get-ChildItem -LiteralPath $stack.Pop() -Force -ErrorAction SilentlyContinue) {
            if ($i.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
            if ($i.PSIsContainer) { $stack.Push($i.FullName) } else { $sum += $i.Length }
        }
    }
    return $sum
}

function Assert-FreeSpace([string]$DataDir, [int64]$Needed) {
    $root = [IO.Path]::GetPathRoot($DataDir)
    $free = (New-Object IO.DriveInfo $root).AvailableFreeSpace
    if ($free -lt $Needed) { throw ("Not enough free space on {0} for the copy of the database before upgrading: {1:N0} MB free, {2:N0} MB needed." -f $root, ($free / 1MB), ($Needed / 1MB)) }
}

function Copy-FolderContents([string]$From, [string]$To) {
    # robocopy, never through a link (/XJ), data and timestamps only (the target folder's permissions apply).
    if (-not (Test-Path -LiteralPath $To)) { New-Item -ItemType Directory -Path $To | Out-Null }
    $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $out = & robocopy.exe $From $To /E /XJ /COPY:DAT /DCOPY:T /R:2 /W:1 /NFL /NDL /NJH /NJS /NP 2>&1; $code = $LASTEXITCODE } finally { $ErrorActionPreference = $old }
    $global:LASTEXITCODE = 0
    if ($code -ge 8) { throw "Copying $From to $To failed (robocopy exit code $code): $($out -join ' ')" }
}

function Clear-FolderContents([string]$Path) {
    # Deletes what is inside $Path, never following a link (a link is removed itself); $Path stays with its permissions.
    foreach ($i in @(Get-ChildItem -LiteralPath $Path -Force)) {
        if ($i.FullName.Contains('"') -or $i.FullName.Contains('%')) { throw "Refusing to delete '$($i.FullName)': unexpected characters." }
        if ($i.PSIsContainer) { & cmd.exe /d /c rmdir /s /q "$($i.FullName)" } else { Remove-Item -LiteralPath $i.FullName -Force }
        if (Test-Path -LiteralPath $i.FullName) { throw "Could not delete $($i.FullName) (is a program still using it?)." }
    }
}

function Test-RelativeItem([string]$Rel) {
    # A plain relative path inside the data folder: names of letters, digits, . _ -, never . or .. alone.
    if ($Rel -notmatch '^[A-Za-z0-9._-]+(\\[A-Za-z0-9._-]+)*$') { return $false }
    return -not ($Rel -split '\\' | Where-Object { $_ -match '^\.+$' })
}

function Protect-SetupBackups([string]$DataDir) {
    # <data>\setup-backups: made if missing, owned by Administrators, no inherited rules, only Administrators and
    # SYSTEM (any other explicit rule is removed). An existing folder is refused when an item in it is owned by
    # another account or has an explicit rule for one (LOCAL SERVICE could have made it before a conversion).
    # Tests (no administrator rights) cannot set the owner and also grant $script:SetupTestSid.
    # Needs ServerSetup.Folders.ps1 (Get-UntrustedItems, Get-ForeignRules).
    $dir = Join-Path $DataDir $SnapshotDirName
    $trusted = @($SidAdmins, $SidSystem)
    if (Test-Path -LiteralPath $dir) {
        Assert-NotLink $dir
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) { throw "$dir is a file, not a folder." }
        if (-not (Test-TrustedOwner $dir)) { throw "$dir is not owned by Administrators or SYSTEM. Check it, then delete it and run setup again." }
    } else { New-Item -ItemType Directory -Path $dir | Out-Null }
    $grants = @("*${SidAdmins}:(OI)(CI)F", "*${SidSystem}:(OI)(CI)F")
    if ($script:SetupTestSid) { $grants += "*$($script:SetupTestSid):(OI)(CI)F" } else { Set-Permissions $dir /setowner "*$SidAdmins" }
    Set-Permissions $dir /inheritance:r /grant:r @grants
    Remove-OtherRules $dir ($trusted + (Get-TestSids))
    $bad = @(Get-UntrustedItems $dir $trusted 5)
    if ($bad.Count) { throw "Items in $dir are owned by another account: $(Format-UntrustedItems $bad). Check them, delete $dir and run setup again." }
    $open = @(Get-ForeignRules $dir $trusted)
    if ($open.Count) { throw "Items in $dir give other accounts rights: $($open -join ', '). Check them, delete $dir and run setup again." }
    return $dir
}

function Get-SnapshotHashes([string]$Dir) {
    # "<sha256> <relative path>" for every file in a data copy except snapshot.txt and hashes.txt, sorted. A link
    # in the copy (robocopy /XJ never makes one) shows up as "link <path>", so it never matches.
    $lines = New-Object System.Collections.Generic.List[string]
    $stack = New-Object System.Collections.Generic.Stack[string]; $stack.Push($Dir)
    while ($stack.Count) {
        foreach ($i in @(Get-ChildItem -LiteralPath $stack.Pop() -Force)) {
            $rel = $i.FullName.Substring($Dir.TrimEnd('\').Length + 1)
            if ($rel -in 'snapshot.txt', $SnapshotHashFile) { continue }
            if ($i.Attributes -band [IO.FileAttributes]::ReparsePoint) { $lines.Add("link $rel"); continue }
            if ($i.PSIsContainer) { $stack.Push($i.FullName); continue }
            $lines.Add(((Get-FileHash -LiteralPath $i.FullName -Algorithm SHA256).Hash.ToLowerInvariant()) + ' ' + $rel)
        }
    }
    return @($lines | Sort-Object)
}

function Assert-SnapshotIntact([string]$Snapshot) {
    # The files of a data copy are still the ones setup copied (SHA-256 in hashes.txt, written at copy time).
    $list = Join-Path $Snapshot $SnapshotHashFile
    if (-not (Test-Path -LiteralPath $list -PathType Leaf)) { throw "$Snapshot has no $SnapshotHashFile, so setup cannot check it; not putting it back." }
    $want = @([IO.File]::ReadAllLines($list) | Where-Object { $_ })
    $have = @(Get-SnapshotHashes $Snapshot)
    $diff = @(@($want | Where-Object { $have -cnotcontains $_ }) + @($have | Where-Object { $want -cnotcontains $_ }) |
        ForEach-Object { ($_ -split ' ', 2)[-1] } | Sort-Object -Unique)
    if ($diff.Count) { throw "The data copy $Snapshot changed after setup made it ($($diff -join ', ')); not putting it back." }
}

function New-DataSnapshot([string]$DataDir, [string]$Label, [string[]]$Items) {
    # Copies the given items of the data folder (folders or files, relative paths) into
    # <data>\setup-backups\<label>-<time>\ (Administrators and SYSTEM only), writes hashes.txt (SHA-256 of each
    # copied file) and snapshot.txt listing what was copied. The service must be stopped. A failed copy throws: the
    # upgrade must not go on without it.
    if ($Label -notmatch '^[0-9A-Za-z.+_-]+$') { throw "Bad snapshot label $Label" }
    foreach ($rel in $Items) { if (-not (Test-RelativeItem $rel)) { throw "Bad snapshot item $rel" } }
    $base = Protect-SetupBackups $DataDir
    $dir = Join-Path $base ('{0}-{1:yyyyMMdd-HHmmss}' -f $Label, (Get-Date))
    if (Test-Path -LiteralPath $dir) { throw "$dir exists already." }
    New-Item -ItemType Directory -Path $dir | Out-Null
    $manifest = New-Object System.Collections.Generic.List[string]
    try {
        foreach ($rel in $Items) {
            $src = Join-Path $DataDir $rel
            if (-not (Test-Path -LiteralPath $src)) { continue }
            Assert-NotLink $src
            $dst = Join-Path $dir $rel
            if ((Get-Item -LiteralPath $src -Force).PSIsContainer) { Copy-FolderContents $src $dst; $manifest.Add("dir $rel") }
            else {
                $parent = Split-Path -Parent $dst
                if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent | Out-Null }
                Copy-Item -LiteralPath $src -Destination $dst; $manifest.Add("file $rel")
            }
        }
        [IO.File]::WriteAllLines((Join-Path $dir $SnapshotHashFile), [string[]]@(Get-SnapshotHashes $dir), (New-Object Text.UTF8Encoding $false))
        [IO.File]::WriteAllLines((Join-Path $dir 'snapshot.txt'), $manifest.ToArray(), (New-Object Text.ASCIIEncoding))
    } catch {
        # No half copy left behind (it has no snapshot.txt, so nothing would ever restore or prune it).
        try { Remove-Tree $dir } catch { }
        throw
    }
    return $dir
}

function Restore-DataSnapshot([string]$Snapshot, [string]$DataDir) {
    # Puts back what New-DataSnapshot copied: each folder's contents are replaced (the folder itself and its
    # permissions stay), each file is overwritten. The service must be stopped. Nothing is put back unless every
    # file still has the SHA-256 recorded when it was copied.
    Assert-NotLink $Snapshot
    $manifest = Join-Path $Snapshot 'snapshot.txt'
    if (-not (Test-Path -LiteralPath $manifest)) { throw "$Snapshot has no snapshot.txt." }
    Assert-SnapshotIntact $Snapshot
    foreach ($line in [IO.File]::ReadAllLines($manifest)) {
        if ($line -notmatch '^(dir|file) (.+)$' -or -not (Test-RelativeItem $Matches[2])) { throw "Bad line in snapshot.txt: $line" }
        $kind = $Matches[1]; $rel = $Matches[2]
        $src = Join-Path $Snapshot $rel; $dst = Join-Path $DataDir $rel
        if (Test-Path -LiteralPath $dst) { Assert-NotLink $dst }
        if ($kind -eq 'dir') {
            if (Test-Path -LiteralPath $dst) { Clear-FolderContents $dst } else { New-Item -ItemType Directory -Path $dst | Out-Null }
            Copy-FolderContents $src $dst
        } else { Copy-Item -LiteralPath $src -Destination $dst -Force }
    }
}

function Remove-OldSnapshots([string]$DataDir, [int]$Keep = $KeepSnapshots) {
    $all = @(Get-ChildItem -LiteralPath (Join-Path $DataDir $SnapshotDirName) -Directory -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^pre-(upgrade|convert)-.*-\d{8}-\d{6}$' -and -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) -and (Test-Path -LiteralPath (Join-Path $_.FullName 'snapshot.txt')) } |
        Sort-Object { $_.Name.Substring($_.Name.Length - 15) } -Descending)   # newest first, by the time in the name
    $gone = @()
    foreach ($d in ($all | Select-Object -Skip $Keep)) { Remove-Tree $d.FullName; $gone += $d.Name }
    return $gone
}

# ---------- health ----------

function Initialize-HealthProbe {
    if ('AiSignXSetup.HealthProbe' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.Net;
namespace AiSignXSetup {
    public static class HealthProbe {
        // GET a loopback URL and return the HTTP status (0 = no answer). HTTPS: the server's own certificate is not
        // checked, which is fine for 127.0.0.1 only; other hosts are refused.
        public static int Get(string url, int timeoutMs) {
            Uri u = new Uri(url);
            if (!u.IsLoopback) throw new ArgumentException("only loopback URLs");
            HttpWebRequest r = (HttpWebRequest)WebRequest.Create(u);
            r.Timeout = timeoutMs; r.ReadWriteTimeout = timeoutMs; r.AllowAutoRedirect = false; r.Proxy = null;
            r.ServerCertificateValidationCallback = delegate { return true; };
            try { using (HttpWebResponse resp = (HttpWebResponse)r.GetResponse()) return (int)resp.StatusCode; }
            catch (WebException e) {
                HttpWebResponse h = e.Response as HttpWebResponse;
                return h == null ? 0 : (int)h.StatusCode;
            }
        }
    }
}
'@
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
}

function Test-ServerHealth([int]$HttpPort, [int]$HttpsPort) {
    # True when /healthz answers 200 on the plain HTTP port and, when set, over HTTPS on the HTTPS port.
    Initialize-HealthProbe
    if ($HttpPort -and [AiSignXSetup.HealthProbe]::Get("http://127.0.0.1:$HttpPort/healthz", 5000) -ne 200) { return $false }
    if ($HttpsPort -and [AiSignXSetup.HealthProbe]::Get("https://127.0.0.1:$HttpsPort/healthz", 5000) -ne 200) { return $false }
    return $true
}

function Wait-ServerHealth([int]$HttpPort, [int]$HttpsPort, [int]$Seconds, [string]$Service = $ServiceName) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    $stopped = 0
    while ((Get-Date) -lt $deadline) {
        if (Test-ServerHealth $HttpPort $HttpsPort) { return $true }
        if ($Service) {
            $s = Get-Service -Name $Service -ErrorAction SilentlyContinue
            # Stopped on eight checks in a row (longer than the wrapper's first 10-second restart delay): it failed.
            if (-not $s -or $s.Status -eq 'Stopped') { $stopped++ } else { $stopped = 0 }
            if ($stopped -ge 8) { return $false }
        }
        Start-Sleep -Seconds 2
    }
    return $false
}

# ---------- service and old install (change the system; administrator) ----------

function Stop-ServerService([string]$InstallDir) {
    $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    if ($svc -and $svc.Status -ne 'Stopped') {
        Stop-Service -Name $ServiceName -Force -ErrorAction SilentlyContinue
        $svc.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(60))
    }
    if ($InstallDir) {
        Get-Process -Name python -ErrorAction SilentlyContinue | Where-Object { try { $_.Path -and (Test-Inside $_.Path $InstallDir) } catch { $false } } |
            Stop-Process -Force -ErrorAction SilentlyContinue
    }
}

function Stop-LegacyServer($Legacy) {
    # Disables (so nothing restarts them) and stops the old tasks, then ends the old server and nginx processes.
    foreach ($t in @($LegacyTaskName) + $LegacyNginxTasks) {
        if (Get-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue) {
            Disable-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue | Out-Null
            Stop-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue
        }
    }
    $nginx = Join-Path $Legacy.DataDir 'nginx'
    Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
        $exe = [string]$_.ExecutablePath; $cmd = [string]$_.CommandLine
        ($exe -and ((Test-Inside $exe $Legacy.Venv) -or (Test-Inside $exe $nginx))) -or
        ($cmd -and ($cmd.IndexOf($Legacy.Venv + '\', [StringComparison]::OrdinalIgnoreCase) -ge 0 -or $cmd.IndexOf($Legacy.Runner, [StringComparison]::OrdinalIgnoreCase) -ge 0))
    } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Seconds 2
}

function Start-LegacyServer($Legacy) {
    # Enables and starts the old tasks again (the update task, which ran as SYSTEM, stays off).
    foreach ($t in @($LegacyTaskName) + $LegacyNginxTasks) {
        if ($t -eq 'AiSignX nginx update') { continue }
        if (Get-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue) { Enable-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue | Out-Null }
    }
    foreach ($t in $LegacyTaskName, 'AiSignX nginx') {
        if (Get-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue) { Start-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue }
    }
}

function Restore-LegacyAccess([string]$DataDir) {
    # The data folder rules the old installer set (Protect-DataDir in install-server.ps1): LOCAL SERVICE, which runs
    # the old task, may change what is inside but not the folder itself.
    Set-Permissions $DataDir /grant "*${SidAdmins}:(OI)(CI)F" "*${SidSystem}:(OI)(CI)F" '*S-1-5-19:(OI)(CI)(IO)M'
    Set-Permissions $DataDir /grant '*S-1-5-19:(RX,W)'
}

function Remove-LegacyServer($Legacy, [string]$InstallDir) {
    # After the new service answers: removes the old tasks and firewall rules, moves the old program files to
    # <install>\legacy (kept for one release) and renames the old settings file. Never deletes data. Returns warnings.
    $warn = New-Object System.Collections.Generic.List[string]
    foreach ($t in @($LegacyTaskName) + $LegacyNginxTasks) {
        try { if (Get-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue) { Unregister-ScheduledTask -TaskName $t -Confirm:$false -ErrorAction Stop } }
        catch { $warn.Add("Could not remove the old scheduled task '$t' ($($_.Exception.Message)); it is disabled. Delete it in Task Scheduler.") }
    }
    foreach ($r in $LegacyRuleNames) { Get-NetFirewallRule -DisplayName $r -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue }
    $dest = Join-Path $InstallDir 'legacy'
    if (-not (Test-Path -LiteralPath $dest)) { New-Item -ItemType Directory -Path $dest | Out-Null }
    foreach ($item in $LegacyProgramItems) {
        $src = Join-Path $Legacy.InstallDir $item
        if (-not (Test-Path -LiteralPath $src)) { continue }
        $to = Join-Path $dest $item
        try {
            if (Test-Path -LiteralPath $to) { Remove-Tree $to }
            Move-Item -LiteralPath $src -Destination $to -ErrorAction Stop
        } catch { $warn.Add("Could not move the old $src to $dest ($($_.Exception.Message)); delete it by hand.") }
    }
    if (Test-Path -LiteralPath $Legacy.EnvFile) {
        try { Move-Item -LiteralPath $Legacy.EnvFile -Destination ('{0}.converted-{1:yyyyMMdd}' -f $Legacy.EnvFile, (Get-Date)) -ErrorAction Stop }
        catch { $warn.Add("Could not rename the old settings file $($Legacy.EnvFile): it is no longer used; the settings are in config\aisignx.env.") }
    }
    return $warn.ToArray()
}
