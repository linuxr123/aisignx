# Folder checks for the AiSignX server setup scripts (dot-sourced after ServerSetup.Common.ps1; Windows PowerShell
# 5.1): which install and data folders setup accepts, the data marker, the permissions of the folders above them,
# and the owner walk. Everything here only reads, except Lock-DataRoot, Write-DataMarker and Set-TreeOwner.
# tools\windows-build\Test-UpgradeHelpers.ps1 tests it without administrator rights against temp folders.

$SidTrustedInstaller = 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'
$SidLocalService = 'S-1-5-19'
$SidOwnerRights = 'S-1-3-4'
# Nobody but administrators, SYSTEM and the service may have any right on the data folder: none of these (the same
# list as BROAD_SIDS in server\aisignx\https\acl.py, plus CREATOR OWNER).
$BroadSids = [ordered]@{
    'S-1-5-32-545' = 'Users'; 'S-1-5-11' = 'Authenticated Users'; 'S-1-1-0' = 'Everyone'; 'S-1-3-0' = 'CREATOR OWNER'
    'S-1-2-0' = 'LOCAL'; 'S-1-5-4' = 'INTERACTIVE'; 'S-1-5-7' = 'ANONYMOUS LOGON'; 'S-1-5-14' = 'Remote Interactive Logon'
    'S-1-5-32-546' = 'Guests'; 'S-1-5-32-547' = 'Power Users'; 'S-1-15-2-1' = 'ALL APPLICATION PACKAGES'
    'S-1-15-2-2' = 'ALL RESTRICTED APPLICATION PACKAGES'
}
# Written by setup into the data folder (config\ is read-only to the service); the same GUID is in the registry.
$DataMarkerFile = 'config\.aisignx-data'
$GuidPattern = '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
# What the Windows player's set-up script leaves in ProgramData\AiSignX.
$PlayerFiles = @('setup.json')
# Access-mask bits. Write: write data, append (add folder), delete child, delete, change permissions, take ownership,
# generic write, generic all. Replace: the subset that lets someone swap an existing folder for another one.
$MaskWrite = 0x2 -bor 0x4 -bor 0x40 -bor 0x10000 -bor 0x40000 -bor 0x80000 -bor 0x10000000 -bor 0x40000000
$MaskReplace = 0x40 -bor 0x10000 -bor 0x40000 -bor 0x80000 -bor 0x10000000

function Get-SidName([string]$Sid) {
    try { return (New-Object Security.Principal.SecurityIdentifier $Sid).Translate([Security.Principal.NTAccount]).Value } catch { return $Sid }
}

function Get-AceProblem([string]$Path, [int]$Mask, [string]$Kind, [string[]]$Trusted) {
    # The first allow rule on $Path that gives someone not in $Trusted one of the $Mask rights, as text ('' if none).
    # Kind 'Self': rules that apply to $Path itself. 'Inherit': rules new items made inside $Path would get (CREATOR
    # OWNER does not count there: what setup makes inside is owned by Administrators).
    $acl = Get-Acl -LiteralPath $Path
    foreach ($r in $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
        if ($r.AccessControlType -ne 'Allow') { continue }
        $sid = $r.IdentityReference.Value
        if ($Trusted -contains $sid) { continue }
        $inheritOnly = [bool]($r.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly)
        $inherits = $r.InheritanceFlags -ne [Security.AccessControl.InheritanceFlags]::None
        if ($Kind -eq 'Self' -and $inheritOnly) { continue }
        if ($Kind -eq 'Inherit' -and (-not $inherits -or $sid -in 'S-1-3-0', 'S-1-3-1')) { continue }
        if (([int]$r.FileSystemRights) -band $Mask) { return "$(Get-SidName $sid) may change $Path" }
    }
    return ''
}

function Get-AncestorProblem([string]$Path, [switch]$Strict) {
    # Why a folder that is (or will be) $Path could be changed or swapped by someone who is not an administrator,
    # or ''. Each existing folder above it must be a real folder owned by Administrators, SYSTEM or TrustedInstaller
    # that gives nobody else the right to delete or rename what is in it, or to change its permissions.
    # -Strict (the install folder): nobody else may add files or folders to them either (the drive root excepted:
    # users may make folders there), and what setup makes in $Path (or in the nearest existing folder, when $Path
    # does not exist yet) must not inherit a write right for anybody else.
    $trusted = @($SidAdmins, $SidSystem, $SidTrustedInstaller) + (Get-TestSids)
    $nearest = ''
    $p = Split-Path -Parent $Path
    while ($p) {
        if (Test-Path -LiteralPath $p -PathType Container) {
            if (-not $nearest) { $nearest = $p }
            if (Test-Link $p) { return "$p is a link (junction or symbolic link)." }
            $owner = (Get-Acl -LiteralPath $p).GetOwner([Security.Principal.SecurityIdentifier]).Value
            if ($trusted -notcontains $owner) { return "$p is owned by $(Get-SidName $owner), not by Administrators, SYSTEM or TrustedInstaller." }
            $isRoot = $p.Length -le 3
            $mask = if ($Strict -and -not $isRoot) { $MaskWrite } else { $MaskReplace }
            $why = Get-AceProblem $p $mask 'Self' $trusted
            if ($why) { return "$why." }
        }
        $p = Split-Path -Parent $p
    }
    if ($Strict) {
        $exists = Test-Path -LiteralPath $Path -PathType Container
        $why = if ($exists) { Get-AceProblem $Path $MaskWrite 'Self' $trusted } else { '' }
        $base = if ($exists) { $Path } else { $nearest }
        if (-not $why -and $base) { $why = Get-AceProblem $base $MaskWrite 'Inherit' $trusted }
        if ($why) { return "$why (and so the files setup puts in $Path)." }
    }
    return ''
}

function Get-WellKnownFolder([string]$Path) {
    # A name for $Path when it is a folder Windows or other programs use (setup would rewrite its permissions or
    # could delete it), else ''.
    $users = if ($env:PUBLIC) { Split-Path -Parent $env:PUBLIC } else { Join-Path $env:SystemDrive 'Users' }
    $named = @(
        @('the ProgramData folder', $env:ProgramData), @('the Program Files folder', $env:ProgramFiles),
        @('the Program Files folder', $env:ProgramW6432), @('the Program Files (x86) folder', ${env:ProgramFiles(x86)}),
        @('the Users folder', $users), @('the Public folder', $env:PUBLIC), @('a user profile', $env:USERPROFILE),
        @('the Windows folder', $env:SystemRoot)
    )
    foreach ($n in $named) { if ($n[1] -and $Path.TrimEnd('\') -ieq ([string]$n[1]).TrimEnd('\')) { return $n[0] } }
    if ($env:SystemRoot -and (Test-Inside $Path $env:SystemRoot)) { return 'a folder inside Windows' }
    if ((Split-Path -Parent $Path) -ieq $users.TrimEnd('\')) { return 'a user profile' }
    return ''
}

function Get-UntrustedItems([string]$Root, [string[]]$Owners, [int]$Max = 10) {
    # $Root and the items in it whose owner is not one of $Owners (at most $Max), as objects with Path and Owner.
    # Links are neither followed nor checked (the folders holding them are). Only the owner is read, so this is
    # quick enough for a media folder.
    $ok = @($Owners) + (Get-TestSids)
    $found = New-Object System.Collections.Generic.List[object]
    $section = [Security.AccessControl.AccessControlSections]::Owner
    $stack = New-Object System.Collections.Generic.Stack[IO.FileSystemInfo]
    $stack.Push((New-Object IO.DirectoryInfo $Root))
    while ($stack.Count -and $found.Count -lt $Max) {
        $i = $stack.Pop()
        if ($i.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
        $o = $i.GetAccessControl($section).GetOwner([Security.Principal.SecurityIdentifier]).Value
        if ($ok -notcontains $o) { $found.Add([pscustomobject]@{ Path = $i.FullName; Owner = $o }) }
        if ($i -is [IO.DirectoryInfo]) { foreach ($c in $i.GetFileSystemInfos()) { $stack.Push($c) } }
    }
    return $found.ToArray()
}

function Get-ForeignRules([string]$Root, [string[]]$Trusted, [int]$Max = 5) {
    # The items inside $Root (not $Root itself; links neither followed nor checked) that have an explicit allow rule
    # for an account not in $Trusted, at most $Max paths. Inherited rules do not count: they come from $Root.
    $ok = @($Trusted) + (Get-TestSids)
    $found = New-Object System.Collections.Generic.List[string]
    $stack = New-Object System.Collections.Generic.Stack[string]; $stack.Push($Root)
    while ($stack.Count -and $found.Count -lt $Max) {
        foreach ($i in @(Get-ChildItem -LiteralPath $stack.Pop() -Force)) {
            if ($i.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
            $rules = @((Get-Acl -LiteralPath $i.FullName).GetAccessRules($true, $false, [Security.Principal.SecurityIdentifier]) |
                Where-Object { $_.AccessControlType -eq 'Allow' -and $ok -notcontains $_.IdentityReference.Value })
            if ($rules.Count -and $found.Count -lt $Max) { $found.Add("$($i.FullName) ($(Get-SidName $rules[0].IdentityReference.Value))") }
            if ($i.PSIsContainer) { $stack.Push($i.FullName) }
        }
    }
    return $found.ToArray()
}

function Format-UntrustedItems($Items) {
    return (@($Items) | ForEach-Object { "$($_.Path) (owner $(Get-SidName $_.Owner))" }) -join ', '
}

function Get-BroadAccess([string]$Path) {
    # The names of Users, Authenticated Users, Everyone and CREATOR OWNER when $Path's rules give them any right.
    $names = @()
    foreach ($r in (Get-Acl -LiteralPath $Path).GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
        $sid = $r.IdentityReference.Value
        if ($r.AccessControlType -eq 'Allow' -and $BroadSids.Contains($sid) -and $names -notcontains $BroadSids[$sid]) { $names += $BroadSids[$sid] }
    }
    return ($names -join ', ')
}

function Read-DataMarker([string]$DataDir) {
    # The GUID in <data>\config\.aisignx-data, or '' when there is no valid marker (missing, a link, not owned by
    # Administrators or SYSTEM, or not a GUID).
    $cfg = Join-Path $DataDir 'config'
    $f = Join-Path $DataDir $DataMarkerFile
    if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { return '' }
    if ((Test-Link $cfg) -or (Test-Link $f) -or -not (Test-TrustedOwner $cfg) -or -not (Test-TrustedOwner $f)) { return '' }
    $t = ([IO.File]::ReadAllText($f)).Trim().ToLowerInvariant()
    if ($t -match $GuidPattern) { return $t }
    return ''
}

function Write-DataMarker([string]$DataDir, [string]$Id) {
    if ($Id -notmatch $GuidPattern) { throw "Bad data folder id $Id" }
    $cfg = Join-Path $DataDir 'config'
    Assert-NotLink $cfg
    $f = Join-Path $DataDir $DataMarkerFile
    Assert-NotLink $f
    if ($script:SetupDryRun) { $script:SetupDryRunLog.Add("write $f"); return }
    [IO.File]::WriteAllText($f, "$Id`r`n", (New-Object Text.ASCIIEncoding))
}

function Get-DataDirProblem([string]$DataDir, [string]$Mode, [string]$RegisteredId = '', [string]$RegisteredDataDir = '') {
    # Why setup must not use $DataDir as the data folder, or ''. Mode: fresh (no install yet), existing (an upgrade
    # or repair of the install the registry names) or convert (the old install-server.ps1 data folder, used in place).
    # The folder must be new, empty, or carry the marker setup writes (matching the registry's DataId when there is
    # one); an install from before the marker (3.0.0b1) is known by its registry DataDir and config\aisignx.env.
    try { Assert-SafePath $DataDir 'The data folder' } catch { return $_.Exception.Message }
    $wk = Get-WellKnownFolder $DataDir
    if ($wk) { return "The data folder cannot be $wk ($DataDir). Choose a folder of its own, such as $DefaultDataDir." }
    $anc = Get-AncestorProblem $DataDir
    if ($anc) { return "The data folder $DataDir is not safe: $anc" }
    if (-not (Test-Path -LiteralPath $DataDir)) { return '' }
    if (Test-Link $DataDir) { return "$DataDir is a link (junction or symbolic link), not a real folder." }
    if (-not (Test-Path -LiteralPath $DataDir -PathType Container)) { return "$DataDir is a file, not a folder." }
    if (-not (Test-TrustedOwner $DataDir)) {
        return "$DataDir is not owned by Administrators or SYSTEM, so it may not be what setup made. Choose a new folder (setup makes it), or check it and take it over (icacls `"$DataDir`" /setowner *$SidAdmins)."
    }
    foreach ($f in $PlayerFiles) {
        if (Test-Path -LiteralPath (Join-Path $DataDir $f)) { return "$DataDir holds $f from the Windows player set-up script, which lets Users change that folder. Use another data folder, such as $DefaultDataDir." }
    }
    $broad = Get-BroadAccess $DataDir
    if ($broad) { return "$DataDir gives $broad access to it, so other accounts may have put files there. Use a new folder (setup makes it), such as $DefaultDataDir." }
    if (-not @(Get-ChildItem -LiteralPath $DataDir -Force).Count) { return '' }
    $marker = Read-DataMarker $DataDir
    if ($marker) {
        if ($RegisteredId -and $marker -ne $RegisteredId.ToLowerInvariant()) { return "$DataDir is the data folder of another AiSignX install (its $DataMarkerFile does not match this install)." }
        return ''
    }
    if ($Mode -eq 'convert') { return '' }
    if ($Mode -eq 'existing' -and -not $RegisteredId -and $RegisteredDataDir -and $DataDir -ieq $RegisteredDataDir.TrimEnd('\') -and
        (Test-Path -LiteralPath (Join-Path $DataDir 'config\aisignx.env') -PathType Leaf)) { return '' }
    return "$DataDir is not empty and is not an AiSignX data folder (it has no $DataMarkerFile). Choose a new or empty folder."
}

function Get-InstallDirProblem([string]$InstallDir, [string]$RegisteredInstallDir = '', [switch]$AfterCopy) {
    # Why setup must not install into $InstallDir, or ''. Before copying it must be new, empty or the folder the
    # registry names; -AfterCopy (Install-Server.ps1) it holds the new files. Always: not a well-known folder, the
    # folders above it are safe (Get-AncestorProblem -Strict), and everything in it is owned by Administrators,
    # SYSTEM or TrustedInstaller.
    try { Assert-SafePath $InstallDir 'The install folder' } catch { return $_.Exception.Message }
    $wk = Get-WellKnownFolder $InstallDir
    if ($wk) { return "The install folder cannot be $wk ($InstallDir). Choose a folder of its own, such as $env:ProgramFiles\AiSignX\Server." }
    $anc = Get-AncestorProblem $InstallDir -Strict
    if ($anc) { return "The install folder $InstallDir is not safe: $anc" }
    if (-not (Test-Path -LiteralPath $InstallDir)) { return '' }
    if (Test-Link $InstallDir) { return "$InstallDir is a link (junction or symbolic link), not a real folder." }
    if (-not (Test-Path -LiteralPath $InstallDir -PathType Container)) { return "$InstallDir is a file, not a folder." }
    $registered = $RegisteredInstallDir -and ($InstallDir -ieq $RegisteredInstallDir.TrimEnd('\'))
    if (-not $AfterCopy -and -not $registered -and @(Get-ChildItem -LiteralPath $InstallDir -Force).Count) {
        return "$InstallDir is not empty and is not where AiSignX Server is installed. Choose a new or empty folder."
    }
    $bad = @(Get-UntrustedItems $InstallDir @($SidAdmins, $SidSystem, $SidTrustedInstaller) 5)
    if ($bad.Count) { return "Items in the install folder are not owned by Administrators, SYSTEM or TrustedInstaller: $(Format-UntrustedItems $bad). Check them." }
    return ''
}

function Lock-DataRoot([string]$DataDir) {
    # The data folder itself, before anything is made in it: owned by Administrators, no inherited rules (ProgramData
    # lets Users add files and folders to a new folder), Administrators and SYSTEM full control, the service read
    # only. Any other rule on it (an older install's, or LOCAL SERVICE from install-server.ps1) is removed. The
    # per-folder rules come later (Set-ServerAccess.ps1).
    Assert-NotLink $DataDir
    $svc = Get-ServiceSid $ServiceName
    Set-Permissions $DataDir /setowner "*$SidAdmins"
    Set-Permissions $DataDir /inheritance:r /grant:r "*${SidAdmins}:(OI)(CI)F" "*${SidSystem}:(OI)(CI)F" "*${svc}:(OI)(CI)RX"
    Remove-OtherRules $DataDir @($SidAdmins, $SidSystem, $svc)
}

function Set-TreeOwner([string]$Root, [switch]$Reset) {
    # Owner Administrators for $Root and every item in it: one icacls per folder ("<folder>\*" /setowner /L acts on
    # each item itself, a link included, never on a link's target; never /T). Links are not walked into.
    # -Reset: also "<folder>\*" /reset for every folder, so each item inside $Root ($Root itself keeps its rules) has
    # only the rules it inherits; explicit rules an earlier owner added (LOCAL SERVICE on a converted install) go.
    if (-not (Test-Path -LiteralPath $Root)) { return }
    Assert-NotLink $Root
    Set-Permissions $Root /setowner "*$SidAdmins"
    $stack = New-Object System.Collections.Generic.Stack[string]
    $stack.Push($Root)
    while ($stack.Count) {
        $d = $stack.Pop()
        $kids = @(Get-ChildItem -LiteralPath $d -Force)
        if (-not $kids.Count) { continue }
        Set-Permissions (Join-Path $d '*') /setowner "*$SidAdmins"
        if ($Reset) { Set-Permissions (Join-Path $d '*') /reset }
        foreach ($k in $kids) { if ($k.PSIsContainer -and -not ($k.Attributes -band [IO.FileAttributes]::ReparsePoint)) { $stack.Push($k.FullName) } }
    }
}

function Test-LegacyAccess([string]$DataDir) {
    # True when the data folder has the explicit LOCAL SERVICE rules install-server.ps1's Protect-DataDir set.
    if (-not (Test-Path -LiteralPath $DataDir -PathType Container)) { return $false }
    return [bool](@((Get-Acl -LiteralPath $DataDir).GetAccessRules($true, $false, [Security.Principal.SecurityIdentifier]) |
        Where-Object { $_.AccessControlType -eq 'Allow' -and $_.IdentityReference.Value -eq $SidLocalService }).Count)
}

function Get-LegacyProblem($Legacy) {
    # Why the install-server.ps1 install Find-LegacyInstall found must not be converted, or ''. A conversion takes
    # over its data folder and moves its program files, so both must be what an administrator made:
    #  - run-server.ps1 is a plain file owned by Administrators or SYSTEM that nobody else may change, and its folder
    #    and the folders above it pass Get-AncestorProblem -Strict; app\ and venv\ are inside that folder;
    #  - the data folder is a real folder with the rules install-server.ps1 set (explicit LOCAL SERVICE rules), an
    #    aisignx.env owned by Administrators or SYSTEM and an instance\ folder.
    $trusted = @($SidAdmins, $SidSystem) + (Get-TestSids)
    $runner = [string]$Legacy.Runner
    if ((Test-Link $runner) -or -not (Test-Path -LiteralPath $runner -PathType Leaf)) { return "$runner is not a plain file." }
    if (-not (Test-TrustedOwner $runner)) { return "$runner is not owned by Administrators or SYSTEM, so install-server.ps1 did not write it." }
    $why = Get-AceProblem $runner $MaskWrite 'Self' ($trusted + $SidTrustedInstaller)
    if ($why) { return "$why." }
    $why = Get-AncestorProblem $runner -Strict
    if ($why) { return "The old program folder is not safe: $why" }
    foreach ($p in $Legacy.App, $Legacy.Venv) {
        if (-not (Test-Inside $p $Legacy.InstallDir) -or [string]$p -ieq [string]$Legacy.InstallDir) { return "$runner runs $p, which is not in $($Legacy.InstallDir)." }
    }
    $data = [string]$Legacy.DataDir
    if ((Test-Link $data) -or -not (Test-Path -LiteralPath $data -PathType Container)) { return "The old data folder $data is missing or a link." }
    if (-not (Test-LegacyAccess $data)) { return "$data does not have the rules install-server.ps1 set (LOCAL SERVICE), so it may not be its data folder." }
    $envFile = [string]$Legacy.EnvFile
    if ((Test-Link $envFile) -or -not (Test-Path -LiteralPath $envFile -PathType Leaf) -or -not (Test-TrustedOwner $envFile)) { return "$envFile is missing, a link, or not owned by Administrators or SYSTEM." }
    $inst = Join-Path $data 'instance'
    if ((Test-Link $inst) -or -not (Test-Path -LiteralPath $inst -PathType Container)) { return "$inst is missing or a link." }
    return ''
}

function Assert-DataOwners([string]$DataDir, [switch]$AllowLocalService) {
    # Refuses a data folder with an item whose owner is not Administrators, SYSTEM or the service (-AllowLocalService:
    # also LOCAL SERVICE, which ran install-server.ps1's server; a conversion then takes those items over).
    $ok = @($SidAdmins, $SidSystem, (Get-ServiceSid $ServiceName))
    if ($AllowLocalService) { $ok += $SidLocalService }
    $bad = @(Get-UntrustedItems $DataDir $ok)
    if ($bad.Count) {
        throw "Items in the data folder are owned by another account, so they may not be what AiSignX made: $(Format-UntrustedItems $bad). Check them; delete them, or take them over (icacls `"<item>`" /setowner *$SidAdmins /L), and run setup again."
    }
}
