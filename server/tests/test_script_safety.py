"""Static safety checks on the server scripts (install-server.ps1, setup-nginx.ps1; the setup link, pip and ffmpeg
steps of install-server.sh, install.ps1 and install.sh too).

The server runs as LOCAL SERVICE. Nothing that runs as SYSTEM or as an administrator may run a file that account can
change, take Python start-up settings from a file it can change, or follow a link it planted. These tests read the
scripts as text; they do not run them (that needs administrator rights and changes the system).
"""
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
SCRIPTS = ROOT / "scripts"
INSTALL = (SCRIPTS / "install-server.ps1").read_text(encoding="utf-8")
NGINX = (SCRIPTS / "setup-nginx.ps1").read_text(encoding="utf-8")
BOTH = {"install-server.ps1": INSTALL, "setup-nginx.ps1": NGINX}
INSTALL_SH = (SCRIPTS / "install-server.sh").read_text(encoding="utf-8")
FINISH = ("Finish setup in a browser on this PC at http://localhost:$Port/setup/, or from another PC with one of the "
          "setup links above (valid for 24 hours).")


def _code(text: str) -> list[str]:
    """The script's lines without comment lines and the help block."""
    text = re.sub(r"<#.*?#>", "", text, flags=re.S)
    return [l for l in text.splitlines() if not l.lstrip().startswith("#")]


def _between(text: str, start: str, end: str) -> str:
    i = text.index(start)
    return text[i:text.index(end, i)]


def test_no_scheduled_task_runs_as_system_or_elevated():
    for path in sorted(SCRIPTS.glob("*.ps1")):
        for line in _code(path.read_text(encoding="utf-8")):
            if "New-ScheduledTaskPrincipal" in line:
                assert "LOCAL SERVICE" in line, (path.name, line)
                assert not re.search(r"SYSTEM|S-1-5-18|Highest", line, re.I), (path.name, line)


def test_the_old_weekly_system_task_is_gone_and_removed_on_every_run():
    code = "\n".join(_code(NGINX))
    assert "[switch]$AutoUpdate" in NGINX                      # old command lines still work
    assert "-AutoUpdate is no longer offered" in NGINX
    assert not re.search(r"Register-ScheduledTask\s+-TaskName\s+\$UpdateTask", code)
    # Not only in -Uninstall: a plain re-run (or -Update) repairs an existing install.
    after_uninstall = "\n".join(_code(NGINX[NGINX.index("# --- Check the server is there"):]))
    assert "Unregister-ScheduledTask -TaskName $UpdateTask" in after_uninstall
    assert "Unregister-ScheduledTask -TaskName $NginxUpdateTask" in INSTALL


def test_env_loaders_only_take_aisignx_keys():
    pattern = r"^\s*(AISIGNX_[A-Z0-9_]+)\s*=\s*(.*?)\s*$"
    loaders = {name: [l for l in text.splitlines() if "SetEnvironmentVariable(" in l and "Matches[1]" in l and "Matches[2]" in l]
               for name, text in BOTH.items()}
    assert len(loaders["setup-nginx.ps1"]) == 1
    assert len(loaders["install-server.ps1"]) == 3               # Invoke-Flask, the generated run-server.ps1 and setup-link.ps1
    for name, text in BOTH.items():
        assert "[A-Za-z_][A-Za-z0-9_]*" not in text, name     # the old "any variable" loader
        lines = text.splitlines()
        for i, line in enumerate(lines):
            if line in loaders[name]:
                guard = "\n".join(lines[max(0, i - 3):i])
                # -cmatch: PowerShell's -match ignores case, so 'aisignx_x' or 'Aisignx_' would pass it.
                assert "-cmatch '" + pattern + "'" in guard, (name, line)
    rx = re.compile(pattern)
    assert rx.match("AISIGNX_LOG_DIR=C:\\x").groups() == ("AISIGNX_LOG_DIR", "C:\\x")
    for bad in ("PYTHONPATH=C:\\evil", "PYTHONSTARTUP=x.py", "aisignx_x=1", "# AISIGNX_PORT=1", "PATH=C:\\x", "AISIGNX-X=1"):
        assert not rx.match(bad), bad


def test_settings_file_is_read_only_to_the_server():
    for name, text in BOTH.items():
        assert "$EnvFile /inheritance:r /grant:r '*S-1-5-32-544:F' '*S-1-5-18:F' '*S-1-5-19:R'" in text, name
    # Before the first step that reads it as administrator (the backup before an upgrade).
    assert INSTALL.index("if (-not $NoService) { Protect-DataDir }") < INSTALL.index("Invoke-Flask @('backup', 'create')")


def test_local_service_never_gets_modify_on_a_folder_itself():
    # (OI)(CI)M on a folder lets LOCAL SERVICE rename or delete the folder itself and swap it for a link or a copy.
    for name, text in BOTH.items():
        assert "'*S-1-5-19:(OI)(CI)M'" not in text, name
    assert "$NginxRoot /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-19:(OI)(CI)RX'" in NGINX


def test_icacls_never_recurses_into_folders_the_server_can_write():
    # icacls /T follows junctions: a link planted in the data folder would carry the change anywhere on the disk.
    for name, text in BOTH.items():
        for line in _code(text):
            if re.search(r"(icacls|Set-Permissions)\b", line) and re.search(r"\s/T\b", line):
                assert name == "setup-nginx.ps1" and re.match(r"\s*Set-Permissions \$target ", line), (name, line)


def test_recursive_deletes_do_not_follow_links():
    # Remove-Item -Recurse in Windows PowerShell 5.1 can follow junctions; Remove-Tree uses cmd's rmdir.
    for name, text in BOTH.items():
        assert "rmdir /s /q" in text, name
        for line in _code(text):
            if "Remove-Item" in line and "-Recurse" in line:
                assert re.search(r"Remove-Item \$tmp |Remove-Item \"\$App\.prev\"|Remove-Item \$new ", line), (name, line)


def test_uninstall_keeps_the_agent_folder():
    block = _between(INSTALL, "if ($Uninstall) {", "# --- Source")
    assert not re.search(r"Remove-(Item|Tree)\s+(-LiteralPath\s+)?\$InstallDir\s+-Recurse", block)
    assert "Remove-Tree $InstallDir" not in block
    assert "$ours = @($App, \"$App.prev\", \"$App.new\", $Venv, $Runner, $SetupLink, $ToolsDir)" in block
    assert "Agent" in block
    # The program folder itself only goes when nothing else is left in it.
    assert "-not (Get-ChildItem -LiteralPath $InstallDir -Force)" in block


def test_a_failed_backup_stops_the_upgrade():
    assert "[switch]$SkipBackup" in INSTALL
    block = _between(INSTALL, "Step 'Backing up the database before upgrading'", "Do-It \"copy the server to $App\"")
    assert "throw \"The backup before the upgrade failed" in block
    assert "-SkipBackup" in block
    assert "continuing" not in block


def test_ffmpeg_is_not_copied_from_other_users_profiles():
    assert "$env:SystemDrive\\Users\\*\\AppData" not in INSTALL
    assert "$env:LOCALAPPDATA\\Microsoft\\WinGet\\Packages\\Gyan.FFmpeg*" in INSTALL


# --- The setup link at the end of an install (item 1) and the script for a new one (item 2) ----------------------------

def test_windows_install_ends_with_a_setup_link_from_the_installed_instance():
    show = _between(INSTALL, "function Show-SetupLink {", "\nif ($NoService) {")
    # Through Invoke-Flask, which loads only AISIGNX_ keys from aisignx.env, so the link is for the installed instance.
    assert "$linkArgs = @('setup', 'url', '--if-needed') + @(Get-SetupLinkArgs)" in show
    assert "Invoke-Flask $linkArgs" in show
    assert FINISH in show
    args = _between(INSTALL, "function Get-SetupLinkArgs {", "function Show-SetupLink {")
    assert "$NginxConf" in args and "'--https', '--port'" in args and "@('--port', \"$Port\")" in args
    assert "$NginxConf = Join-Path $DataDir 'nginx\\app\\conf\\nginx.conf'" in INSTALL
    # After the nginx step, so the links are https when nginx is in front; also with -NoService.
    assert INSTALL.index("& (Join-Path $PSScriptRoot 'setup-nginx.ps1')") < INSTALL.rindex("\nShow-SetupLink")
    assert "    Show-SetupLink\n    return" in INSTALL
    assert "to finish setup (create the admin account)" not in INSTALL


def test_windows_setup_link_script_is_admin_only_and_loads_only_aisignx_keys():
    gen = _between(INSTALL, 'Do-It "write $SetupLink', '"@ | Set-Content -Path $SetupLink')
    assert "#Requires -RunAsAdministrator" in gen
    assert "-cmatch '^\\s*(AISIGNX_[A-Z0-9_]+)\\s*=\\s*(.*?)\\s*$'" in gen
    assert "setup url @linkArgs @args" in gen
    assert "'$NginxConf'" in gen and "'$ListenSsl'" in gen
    assert "$SetupLink = Join-Path $InstallDir 'setup-link.ps1'" in INSTALL   # the program folder: RX for LOCAL SERVICE
    # Paths go into '...' strings in the generated scripts.
    assert "Contains(\"'\")" in INSTALL


def test_linux_install_ends_with_a_setup_link_run_as_the_service_user():
    code = INSTALL_SH
    assert 'SETUP_LINK="$PREFIX/setup-link.sh"' in code
    body = _between(code, "cat <<'EOF'\nset -euo pipefail", "\nEOF\n")
    assert "AISIGNX_[A-Z0-9_]+" in body
    assert '. "$ENV_FILE"' not in body and "source " not in body       # never sourced: only AISIGNX_ lines are read
    assert 'runuser -u "$SERVICE_USER" --' in body and "env -i" in body
    assert "--https --port" in body and "$NGINX_CONF" in body
    assert 'chown root "$SETUP_LINK.new"; chmod 0755 "$SETUP_LINK.new"' in code
    finish = _between(code, 'step "Finish setup"', "\nexit 0")
    assert '"$SETUP_LINK" --if-needed' in finish
    assert FINISH.replace("$Port", "$PORT") in finish
    # The HTTPS step used to sit after an `exit 0` and never ran.
    assert code.index('"$(dirname "$0")/setup-nginx.sh"') < code.index('step "Finish setup"') < code.rindex("\nexit 0")
    assert "to finish setup (create the admin account)" not in code
    assert 'rm -f "$SETUP_LINK"' in _between(code, "if [[ $UNINSTALL -eq 1 ]]; then", "# --- Source")


# --- pip (item 3) --------------------------------------------------------------------------------------------------------

@pytest.mark.parametrize("name", ["install-server.ps1", "install-server.sh", "install.ps1", "install.sh"])
def test_pip_installs_only_from_a_hashed_lock(name):
    lines = [l for l in _code((SCRIPTS / name).read_text(encoding="utf-8")) if re.search(r"\bpip install\b", l)]
    assert lines, name
    for line in lines:
        assert "--upgrade pip" not in line, (name, line)              # unhashed: pip itself from PyPI
        assert "--require-hashes" in line, (name, line)
    lock = "requirements-dev.txt" if name.startswith("install.") else "requirements.txt"
    assert all(lock in l for l in lines), (name, lines)


# --- ffmpeg (item 5) -----------------------------------------------------------------------------------------------------

def test_ffmpeg_copies_go_to_the_admin_only_program_folder():
    assert "$ToolsDir = Join-Path $InstallDir 'tools'" in INSTALL
    assert "$OldToolsDir = Join-Path $DataDir 'tools'" in INSTALL
    block = _between(INSTALL, 'Do-It "point the server at ffmpeg and ffprobe', "\nif (-not $NoService) {")
    code = "\n".join(_code(block))
    # Nothing is created or copied in the data folder, which LOCAL SERVICE can change.
    assert "Join-Path $DataDir 'tools'" not in code and "$tools" not in code
    assert "New-Item -ItemType Directory -Force -Path $ToolsDir" in code
    assert "$dest = Join-Path $ToolsDir \"$n.exe\"" in code
    # Never through a link: the folder, the program folder and each file are checked before the copy.
    assert code.index("foreach ($p in @($InstallDir, $ToolsDir)) { if (Test-Link $p)") < code.index("New-Item -ItemType Directory")
    assert code.index("if (Test-Link $dest) { throw") < code.index("Copy-Item")
    # An old line that points at DataDir\tools is moved; a path the user set is kept.
    assert "$cur -ieq (Join-Path $OldToolsDir \"$n.exe\")" in code
    assert "Kept your own $key=$cur" in code
    assert "Set-EnvLine \"AISIGNX_$($n.ToUpper())\" $dest" in code
    assert "Add-Content -Path $EnvFile" not in code
    # The old copies are deleted with Remove-Tree (never follows a link), and only when nothing points at them.
    assert "-not (Test-Link $OldToolsDir)" in code and "Remove-Tree $OldToolsDir" in code


def test_uninstall_removes_the_tools_and_link_script_but_not_the_data_copy():
    block = _between(INSTALL, "if ($Uninstall) {", "# --- Source")
    assert "$ToolsDir" in block and "$SetupLink" in block
    assert "$OldToolsDir" not in block                                # data stays unless -Purge


WINDOWS_SCRIPTS = [SCRIPTS / "install-server.ps1", SCRIPTS / "setup-nginx.ps1", SCRIPTS / "install.ps1",
                   ROOT / "tools" / "lock-deps.ps1"]


@pytest.mark.skipif(sys.platform != "win32" or not shutil.which("powershell"), reason="needs Windows PowerShell")
@pytest.mark.parametrize("path", WINDOWS_SCRIPTS, ids=lambda p: p.name)
def test_scripts_parse_without_errors(path):
    cmd = ("$e = $null; [System.Management.Automation.Language.Parser]::ParseFile('%s', [ref]$null, [ref]$e) | Out-Null; "
           "$e | ForEach-Object { $_.Message }; exit $e.Count") % path
    r = subprocess.run(["powershell", "-NoProfile", "-NonInteractive", "-Command", cmd],
                       capture_output=True, text=True, timeout=60)
    assert r.returncode == 0, (path.name, r.stdout, r.stderr)


# --- Built-in HTTPS by default for new installs (owner's decision) -------------------------------------------------------

def test_windows_new_installs_serve_https_on_8443_and_upgrades_keep_their_settings():
    assert "[int]$HttpsPort = 8443" in INSTALL
    assert "if ($Https) { $HttpsPort = 0 }" in INSTALL               # -Https: nginx serves HTTPS, not a second listener
    write = _between(INSTALL, "Do-It 'write the settings file if it does not exist' {", '"@ | Set-Content -Path $EnvFile')
    assert "if (-not (Test-Path $EnvFile)) {" in write                 # only a new settings file gets the port
    assert "AISIGNX_HTTPS_PORT=$HttpsPort" in write and "$httpsLines" in write
    assert "Set-EnvLine 'AISIGNX_HTTPS_PORT'" not in INSTALL and 'Set-EnvLine "AISIGNX_HTTPS_PORT"' not in INSTALL
    # The server takes the port from the settings file (serve reads AISIGNX_HTTPS_PORT), so an upgrade keeps its own.
    assert "--app wsgi serve --host 0.0.0.0 --port $Port *>>" in INSTALL
    assert "$TlsDir = Join-Path $DataDir 'tls'" in INSTALL


def test_windows_firewall_and_final_message_cover_the_https_port():
    assert "$builtinHttps = Get-BuiltinHttpsPort" in INSTALL
    assert "$fwPorts = @($Port) + @($builtinHttps | Where-Object { $_ })" in INSTALL
    assert "-LocalPort ($fwPorts | ForEach-Object { \"$_\" })" in INSTALL
    show = _between(INSTALL, "function Show-HttpsAddress", "function Show-SetupLink {")
    assert 'Ok "Open https://$(Get-MainIPv4)$suffix/' in show
    assert "GetCertHashString('SHA256')" in show and "CA SHA-256 fingerprint" in show
    assert "if ($builtinHttps -and -not $Https) { Show-HttpsAddress $builtinHttps }" in INSTALL


def test_windows_setup_links_use_the_https_port_when_plain_http_is_restricted():
    args = _between(INSTALL, "function Get-SetupLinkArgs {", "function Get-MainIPv4 {")
    assert "$hp = Get-BuiltinHttpsPort" in args
    assert "if ($hp -and (Get-EnvValue 'AISIGNX_LAN_HTTP') -ne 'full') { return @('--https', '--port', \"$hp\") }" in args
    assert args.index("$NginxConf") < args.index("Get-BuiltinHttpsPort")   # nginx in front wins
    gen = _between(INSTALL, 'Do-It "write $SetupLink', '"@ | Set-Content -Path $SetupLink')
    assert "`$env:AISIGNX_HTTPS_PORT -match '^\\d{1,5}$'" in gen and "`$env:AISIGNX_LAN_HTTP -ne 'full'" in gen
    assert gen.index("AISIGNX_HTTPS_PORT") < gen.index("Test-Path -LiteralPath '$NginxConf'")


def test_linux_new_installs_serve_https_on_8443_and_upgrades_keep_their_settings():
    code = INSTALL_SH
    assert "HTTPS_PORT=8443" in code and "--https-port) HTTPS_PORT=" in code
    assert "[[ $HTTPS -eq 1 ]] && HTTPS_PORT=0" in code
    write = _between(code, 'if [[ ! -f "$ENV_FILE" ]]; then', 'ok "Kept your existing settings"')
    assert '"AISIGNX_HTTPS_PORT=$HTTPS_PORT"' in write
    assert 'BUILTIN_HTTPS="$(env_value AISIGNX_HTTPS_PORT)"' in code    # the file decides, new or kept
    assert 'FW_PORTS=("$PORT"); (( BUILTIN_HTTPS > 0 )) && FW_PORTS+=("$BUILTIN_HTTPS")' in code
    assert 'ufw allow "$p/tcp"' in code and '--add-port="$p/tcp"' in code
    body = _between(code, "cat <<'EOF'\nset -euo pipefail", "\nEOF\n")
    assert 'AISIGNX_HTTPS_PORT=*) builtin="${v#*=}"' in body and 'link=(--https --port "$builtin")' in body
    assert body.index("AISIGNX_HTTPS_PORT") < body.index('if [[ -f "$NGINX_CONF" ]]')   # nginx in front wins
    done = _between(code, 'step "Done"', 'if [[ "$HTTPS" == 1 ]]; then')
    assert "Open https://" in done and "CA SHA-256 fingerprint" in done and "python\" -I -c" in done


def _bash() -> str | None:
    """A real bash: on PATH unless it is the WSL launcher, else Git for Windows' own."""
    found = shutil.which("bash")
    if found and "system32" not in found.lower():
        return found
    git = Path(os.environ.get("ProgramFiles", r"C:\Program Files")) / "Git" / "bin" / "bash.exe"
    return str(git) if git.is_file() else None


@pytest.mark.skipif(not _bash(), reason="needs bash (not the WSL launcher)")
@pytest.mark.parametrize("https_port, expect", [("8443", "AISIGNX_HTTPS_PORT=8443"), ("0", "# AISIGNX_SECURE_COOKIES=1")])
def test_linux_settings_file_for_a_new_install(tmp_path, https_port, expect):
    """Runs the settings-file step of install-server.sh on its own (no root, nothing installed)."""
    code = INSTALL_SH
    start = code.index('if [[ ! -f "$ENV_FILE" ]]; then')
    frag = code[start:code.index("\nfi\n", start) + 4]
    script = tmp_path / "frag.sh"
    script.write_bytes(('ok(){ :; }\nset -euo pipefail\n' + frag).encode())
    env_file = tmp_path / "aisignx.env"
    run = lambda: subprocess.run([_bash(), script.name], cwd=tmp_path, capture_output=True, timeout=60,
                                 env={"ENV_FILE": env_file.name, "DATA": "/var/lib/aisignx", "LOG_DIR": "/l",
                                      "LABEL": "x", "PORT": "5000", "HTTPS_PORT": https_port, "PATH": "/usr/bin:/bin"})
    assert run().returncode == 0
    text = env_file.read_text()
    assert expect in text and ("AISIGNX_HTTPS_PORT" in text) == (https_port != "0")
    env_file.write_text("AISIGNX_INSTANCE_DIR=/x\n")                 # an existing install: kept as it is
    assert run().returncode == 0 and env_file.read_text() == "AISIGNX_INSTANCE_DIR=/x\n"


def test_linux_install_script_parses():
    bash = _bash()
    if not bash:
        pytest.skip("needs bash (not the WSL launcher)")
    r = subprocess.run([bash, "-n", str(SCRIPTS / "install-server.sh")], capture_output=True, text=True, timeout=60)
    assert r.returncode == 0, r.stderr
