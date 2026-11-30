; AiSignX Server setup program (Inno Setup 6.3 or later). Build it with tools\windows-build\Build-ServerSetup.ps1,
; which passes the defines below, defines the "aisignx" sign tool and checks the result. See docs/server-setup.md.
;
; What it does (as administrator, 64-bit Windows 10 1809 / Server 2019 or later):
;   pages: install folder (not shown for an upgrade: it stays where it is), data folder (default
;          {commonappdata}\AiSignXServer, not ProgramData\AiSignX, which the Windows player's set-up script uses),
;          ports (checked to be free), firewall and ffmpeg options; Preflight.ps1 checks both folders (new, empty or
;          this install's; safe folders above them) before anything is copied;
;   ffmpeg: downloaded from its publisher (pinned URL and SHA-256 from the bundle's ffmpeg-source.json); a failed
;           download only warns, the server then runs without video conversion;
;   files:  the bundle to {app}\versions\<version>, the setup scripts to {app}\scripts (for the uninstaller), the
;           signed WinSW wrapper to {app}\service\AiSignX.exe;
;   then:   Install-Server.ps1, run from {tmp} (not from {app}, whose permissions it has not set yet): settings,
;           current junction, service, permissions, firewall, start;
;           the service itself migrates the database, makes its CA and certificate and prints the one-time setup
;           link, under its own account (no Python runs as administrator);
;   finish: the setup link, and a button to open the setup page on this PC.
; Upgrade: a newer setup over an install stops the service, copies the database (instance\) and settings, switches
; the junction, starts the new version (which migrates the database) and waits for /healthz over HTTP and HTTPS; on
; any failure it puts the copy back, switches back and starts the old version (exit 12; 13 if that failed too).
; The last two versions are kept. An older setup over a newer install is refused.
; Convert: an install made by scripts\install-server.ps1 (deprecated) is found when setup starts and, if the user
; agrees (silent: /CONVERT), becomes this one: same data folder and ports, the old task and files retired only after
; the new service answers, rolled back like an upgrade otherwise. Its data is never deleted.
; Uninstall: removes the service, the firewall rules and the program files, and asks whether to keep the data
; folder (default: keep; silent: kept unless /PURGE). It is deleted only when its marker (config\.aisignx-data)
; matches the DataId in the registry.
;
; Silent: /VERYSILENT [/DIR=] [/DATADIR=] [/HTTPSPORT=] [/HTTPPORT=] [/LANHTTP=restricted|full] [/NOFFMPEG]
;         [/NOFIREWALL] [/CONVERT] [/DBBACKUPDONE]. Exit code 10: the files are installed but configuring the
;         service failed; 11: the service did not answer its health check; 12: an upgrade or conversion failed and
;         was rolled back; 13: rolling back failed too (see <data>\logs\setup). /DIR= cannot move an existing install.

#ifndef AppVersion
  #error Build with tools\windows-build\Build-ServerSetup.ps1 (AppVersion is not defined)
#endif
#ifndef AppVersionNumeric
  #define AppVersionNumeric "0.0.0.0"
#endif
#ifndef BundleDir
  #error BundleDir is not defined
#endif
#ifndef WinswExe
  #error WinswExe is not defined
#endif
#ifndef OutDir
  #define OutDir "..\..\dist-server"
#endif
#ifndef FfmpegUrl
  #error FfmpegUrl is not defined (from the bundle's ffmpeg-source.json)
#endif
#ifndef FfmpegFile
  #error FfmpegFile is not defined
#endif
#ifndef FfmpegSha256
  #error FfmpegSha256 is not defined
#endif
#ifndef FfmpegMB
  #define FfmpegMB "120"
#endif
#ifndef FfmpegVersion
  #define FfmpegVersion ""
#endif
#define SetupScripts "server-setup"

[Setup]
; Never change the AppId: Windows and later setups find the installed server by it.
AppId={{7E7068F6-E2FF-405F-B900-4C78F6198C70}
AppName=AiSignX Server
AppVersion={#AppVersion}
AppVerName=AiSignX Server {#AppVersion}
AppPublisher=AiSignX
AppPublisherURL=https://github.com/linuxr123/aisignx
AppSupportURL=https://github.com/linuxr123/aisignx
VersionInfoVersion={#AppVersionNumeric}
VersionInfoProductName=AiSignX Server
VersionInfoDescription=AiSignX Server setup
DefaultDirName={autopf}\AiSignX\Server
UsePreviousAppDir=yes
DirExistsWarning=no
DisableProgramGroupPage=yes
AllowNetworkDrive=no
AllowUNCPath=no
PrivilegesRequired=admin
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0.17763
OutputDir={#OutDir}
OutputBaseFilename=AiSignX-Server-Setup-{#AppVersion}
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
SetupLogging=yes
CloseApplications=no
RestartApplications=no
UninstallDisplayName=AiSignX Server
UninstallFilesDir={app}\uninstall
#ifdef UseSignTool
SignTool=aisignx
SignedUninstaller=yes
SignToolRetryCount=3
SignToolRetryDelay=5000
#endif

[Languages]
Name: "en"; MessagesFile: "compiler:Default.isl"

[Messages]
HelpTextNote=AiSignX options:%n/DATADIR="C:\ProgramData\AiSignXServer"  data folder (new installs)%n/HTTPSPORT=8443  /HTTPPORT=5000%n/LANHTTP=restricted|full%n/NOFFMPEG  do not download ffmpeg%n/NOFIREWALL  add no firewall rules%n/CONVERT  convert an install-server.ps1 install%n/DBBACKUPDONE  upgrade a server that uses a database server%nUninstall: /PURGE also deletes the data folder.

[Files]
Source: "{#BundleDir}\*"; DestDir: "{app}\versions\{#AppVersion}"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "{#SetupScripts}\*.ps1"; DestDir: "{app}\scripts"; Flags: ignoreversion
Source: "{#SetupScripts}\AiSignX.xml.template"; DestDir: "{app}\scripts"; Flags: ignoreversion
#ifdef UseSignTool
Source: "{#WinswExe}"; DestDir: "{app}\service"; DestName: "AiSignX.exe"; Flags: ignoreversion sign
#else
Source: "{#WinswExe}"; DestDir: "{app}\service"; DestName: "AiSignX.exe"; Flags: ignoreversion
#endif
; Extracted to {tmp} only: the checks before anything is copied, and Install-Server.ps1 with what it runs (setup runs
; them from {tmp}, never from {app}\scripts, whose permissions are set only by Install-Server.ps1).
Source: "{#SetupScripts}\Preflight.ps1"; Flags: dontcopy
Source: "{#SetupScripts}\Get-InstallState.ps1"; Flags: dontcopy
Source: "{#SetupScripts}\ServerSetup.Common.ps1"; Flags: dontcopy
Source: "{#SetupScripts}\ServerSetup.Upgrade.ps1"; Flags: dontcopy
Source: "{#SetupScripts}\ServerSetup.Folders.ps1"; Flags: dontcopy
Source: "{#SetupScripts}\Install-Server.ps1"; Flags: dontcopy
Source: "{#SetupScripts}\Set-ServerAccess.ps1"; Flags: dontcopy
Source: "{#SetupScripts}\Set-ServerFirewall.ps1"; Flags: dontcopy
Source: "{#SetupScripts}\AiSignX.xml.template"; Flags: dontcopy

[Registry]
; Read by later setups (upgrade, repair) and by the uninstaller. Nothing else lives under Software\AiSignX\Server.
Root: HKLM; Subkey: "Software\AiSignX"; Flags: uninsdeletekeyifempty
Root: HKLM; Subkey: "Software\AiSignX\Server"; Flags: uninsdeletekey
Root: HKLM; Subkey: "Software\AiSignX\Server"; ValueType: string; ValueName: "InstallDir"; ValueData: "{app}"
Root: HKLM; Subkey: "Software\AiSignX\Server"; ValueType: string; ValueName: "Version"; ValueData: "{#AppVersion}"
Root: HKLM; Subkey: "Software\AiSignX\Server"; ValueType: string; ValueName: "DataDir"; ValueData: "{code:GetDataDir}"
Root: HKLM; Subkey: "Software\AiSignX\Server"; ValueType: string; ValueName: "HttpsPort"; ValueData: "{code:GetHttpsPort}"
Root: HKLM; Subkey: "Software\AiSignX\Server"; ValueType: string; ValueName: "HttpPort"; ValueData: "{code:GetHttpPort}"

[Run]
Filename: "{code:GetOpenUrl}"; Description: "Open the AiSignX setup page in the browser"; Flags: postinstall shellexec runasoriginaluser nowait skipifsilent; Check: ServerAnswers

[Code]
const
  RegKey = 'Software\AiSignX\Server';
  UninstallKey = 'Software\Microsoft\Windows\CurrentVersion\Uninstall\{7E7068F6-E2FF-405F-B900-4C78F6198C70}_is1';
  BadPathChars = '"%&|<>^''#!;=`$*?';

var
  DataDirPage: TInputDirWizardPage;
  PortsPage: TInputQueryWizardPage;
  OptionsPage: TInputOptionWizardPage;
  DownloadPage: TDownloadWizardPage;
  ResultMemo: TNewMemo;
  PrevDataDir, PrevInstallDir, FfmpegZip, FfmpegWarning, InstallStatus, InstallError, LanHttp: String;
  SetupLinks, InstallWarnings: TStringList;
  UninstallDataDir, UninstallDataId: String;
  { What Get-InstallState.ps1 found when setup started. }
  StateInstalled, StateCompare, StateLegacyDir, StateLegacyData, StateDatabase, PrevVersion, InstallMode: String;
  StateLegacyHttp, StateLegacyHttps, StateLegacyNginx: Integer;
  Converting, PreflightStopped, InstallScriptRan: Boolean;

{ ---------- helpers ---------- }

function HasSwitch(const Name: String): Boolean;
var
  I: Integer;
begin
  Result := False;
  for I := 1 to ParamCount do
    if CompareText(ParamStr(I), Name) = 0 then begin
      Result := True;
      Exit;
    end;
end;

function RegValue(const Name, Default: String): String;
begin
  if not RegQueryStringValue(HKLM, RegKey, Name, Result) or (Result = '') then
    Result := Default;
end;

function PowerShellExe: String;
begin
  Result := ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe');
end;

function IsLetter(C: Char): Boolean;
begin
  Result := ((C >= 'A') and (C <= 'Z')) or ((C >= 'a') and (C <= 'z'));
end;

{ The same rules as Assert-SafePath in ServerSetup.Common.ps1 (which checks again). }
function PathError(const Path, What: String): String;
var
  I: Integer;
begin
  Result := '';
  if (Length(Path) < 4) or not IsLetter(Path[1]) or (Path[2] <> ':') or (Path[3] <> '\') or (Path[4] = '\') then
    Result := What + ' must be a full local path such as C:\ProgramData\AiSignXServer (not a drive root).'
  else if (Pos('..', Path) > 0) or (Pos('\\', Path) > 0) or (Path[Length(Path)] = '\') then
    Result := What + ' must not contain .. or \\ or end with \.'
  else
    for I := 1 to Length(Path) do
      if Pos(Path[I], BadPathChars) > 0 then begin
        Result := What + ' contains a character setup does not accept: ' + Path[I];
        Exit;
      end;
end;

function IsInside(const Child, Parent: String): Boolean;
begin
  Result := Pos(Lowercase(AddBackslash(Parent)), Lowercase(AddBackslash(Child))) = 1;
end;

function PortValue(const S: String): Integer;
begin
  Result := StrToIntDef(Trim(S), -1);
  if (Result < 1) or (Result > 65535) then
    Result := -1;
end;

function GetDataDir(Param: String): String;
begin
  Result := RemoveBackslashUnlessRoot(Trim(DataDirPage.Values[0]));
end;

function GetHttpsPort(Param: String): String;
begin
  Result := Trim(PortsPage.Values[0]);
end;

function GetHttpPort(Param: String): String;
begin
  Result := Trim(PortsPage.Values[1]);
end;

function WantFirewall: Boolean;
begin
  Result := OptionsPage.Values[0];
end;

function WantFfmpeg: Boolean;
begin
  Result := OptionsPage.Values[1];
end;

function ServerAnswers: Boolean;
begin
  Result := InstallStatus = 'ok';
end;

function IsUpgrade: Boolean;
begin
  Result := (StateCompare = 'newer') or (StateCompare = 'same');
end;

{ The HTTPS port a conversion starts from: the old built-in HTTPS port, else nginx's, else the default. }
function LegacyHttpsDefault: String;
begin
  if StateLegacyHttps > 0 then Result := IntToStr(StateLegacyHttps)
  else if StateLegacyNginx > 0 then Result := IntToStr(StateLegacyNginx)
  else Result := '8443';
end;

{ The ffmpeg this install has already is the pinned build (Install-Server.ps1 then keeps it): no download. }
function ExistingFfmpegMatches: Boolean;
var
  Dir: String;
  S: AnsiString;
begin
  Dir := AddBackslash(RemoveBackslashUnlessRoot(WizardDirValue)) + 'current\tools\ffmpeg\';
  Result := FileExists(Dir + 'ffmpeg.exe') and FileExists(Dir + 'ffprobe.exe') and
    LoadStringFromFile(Dir + 'SOURCE.txt', S) and (Pos('{#FfmpegSha256}', String(S)) > 0);
end;

{ Get-InstallState.ps1: what is installed (version, an old install-server.ps1 install, the database kind). }
function ReadInstallState(var Msg: String): Boolean;
var
  Params, ResultFile, Line, Key, Value: String;
  Code, I, P: Integer;
  Lines: TArrayOfString;
begin
  Result := False;
  ExtractTemporaryFile('Get-InstallState.ps1');
  ExtractTemporaryFile('ServerSetup.Common.ps1');
  ExtractTemporaryFile('ServerSetup.Upgrade.ps1');
  ResultFile := ExpandConstant('{tmp}\install-state.txt');
  DeleteFile(ResultFile);
  Params := '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + ExpandConstant('{tmp}\Get-InstallState.ps1') + '"' +
    ' -NewVersion "{#AppVersion}" -ResultFile "' + ResultFile + '"';
  if not Exec(PowerShellExe, Params, ExpandConstant('{tmp}'), SW_HIDE, ewWaitUntilTerminated, Code) then begin
    Msg := 'Could not run Windows PowerShell: ' + SysErrorMessage(Code);
    Exit;
  end;
  if not LoadStringsFromFile(ResultFile, Lines) then begin
    Msg := 'Get-InstallState.ps1 wrote no result (exit code ' + IntToStr(Code) + ').';
    Exit;
  end;
  Msg := '';
  for I := 0 to GetArrayLength(Lines) - 1 do begin
    Line := Lines[I];
    P := Pos('=', Line);
    if (P = 0) or (Copy(Line, 1, 1) = '#') then Continue;
    Key := Copy(Line, 1, P - 1);
    Value := Copy(Line, P + 1, Length(Line));
    Log('Install state: ' + Line);
    if Key = 'installed' then StateInstalled := Value
    else if Key = 'compare' then StateCompare := Value
    else if Key = 'legacy' then Converting := Value = '1'
    else if Key = 'legacy_dir' then StateLegacyDir := Value
    else if Key = 'legacy_data' then StateLegacyData := Value
    else if Key = 'legacy_http_port' then StateLegacyHttp := StrToIntDef(Value, 0)
    else if Key = 'legacy_https_port' then StateLegacyHttps := StrToIntDef(Value, 0)
    else if Key = 'legacy_nginx_port' then StateLegacyNginx := StrToIntDef(Value, 0)
    else if Key = 'database' then StateDatabase := Value
    else if Key = 'error' then Msg := Value;
  end;
  Result := (Msg = '') and (StateCompare <> '');
  if not Result and (Msg = '') then Msg := 'Get-InstallState.ps1 gave no answer.';
end;

function InitializeSetup: Boolean;
var
  Msg: String;
begin
  Result := False;
  if not ReadInstallState(Msg) then begin
    SuppressibleMsgBox('Setup could not check what is installed on this PC:' + #13#10#13#10 + Msg, mbCriticalError, MB_OK, IDOK);
    Exit;
  end;
  if StateCompare = 'older' then begin
    SuppressibleMsgBox('AiSignX Server ' + StateInstalled + ' is installed, which is newer than this setup ({#AppVersion}).' + #13#10#13#10 +
      'Going back to an older version is not supported: its database may not understand the newer one. Nothing was changed.',
      mbCriticalError, MB_OK, IDOK);
    Exit;
  end;
  if Converting then begin
    Msg := 'This PC has an AiSignX server that was installed with install-server.ps1 (program in ' + StateLegacyDir +
      ', data in ' + StateLegacyData + ').';
    if WizardSilent and not HasSwitch('/CONVERT') then begin
      Log(Msg + ' Silent setup needs /CONVERT to convert it.');
      SuppressibleMsgBox(Msg + #13#10#13#10 + 'Run setup with /CONVERT to convert it. Nothing was changed.', mbCriticalError, MB_OK, IDOK);
      Exit;
    end;
    if not WizardSilent and (MsgBox(Msg + #13#10#13#10 +
        'Convert it to this setup program''s Windows service?' + #13#10#13#10 +
        '- The data folder (database, media, certificates, settings) stays where it is and is not deleted; a copy ' +
        'is made first.' + #13#10 +
        '- The ports stay the same, so paired screens keep working.' + #13#10 +
        '- The old scheduled task is removed only after the new service answers; if it does not, setup puts the ' +
        'old server back.' + #13#10#13#10 +
        'No: setup stops and nothing is changed.', mbConfirmation, MB_YESNO) <> IDYES) then
      Exit;
  end;
  if (StateDatabase = 'external') and (IsUpgrade or Converting) and not HasSwitch('/DBBACKUPDONE') then begin
    SuppressibleMsgBox('This AiSignX server uses a database server (AISIGNX_DATABASE_URL). Setup can copy and roll back ' +
      'only the built-in SQLite database.' + #13#10#13#10 + 'Back up the database yourself, then run setup again with ' +
      '/DBBACKUPDONE. Nothing was changed.', mbCriticalError, MB_OK, IDOK);
    Exit;
  end;
  Result := True;
end;

{ The setup page on this PC: plain HTTP to loopback needs no link and no certificate. }
function GetOpenUrl(Param: String): String;
begin
  if SetupLinks.Count > 0 then
    Result := 'http://localhost:' + GetHttpPort('') + '/setup/'
  else
    Result := 'http://localhost:' + GetHttpPort('') + '/';
end;

function Fail(const Msg: String): Boolean;
begin
  Log('Error: ' + Msg);
  SuppressibleMsgBox(Msg, mbError, MB_OK, IDOK);
  Result := False;
end;

{ Every check of the choices; also run before installing, so a silent install is checked the same way. }
function ChoicesError: String;
var
  App, Data: String;
  Https, Http: Integer;
begin
  App := RemoveBackslashUnlessRoot(WizardDirValue);
  Data := GetDataDir('');
  Result := PathError(App, 'The install folder');
  if Result = '' then Result := PathError(Data, 'The data folder');
  if (Result = '') and (IsInside(Data, App) or IsInside(App, Data)) then
    Result := 'The data folder and the install folder must be separate folders.';
  { An installed server is upgraded where it is: Install-Server.ps1 finds the version, the data copy and the
    rollback in that folder, so another folder would look like a new install. }
  if (Result = '') and (PrevInstallDir <> '') and not Converting and (CompareText(App, PrevInstallDir) <> 0) then
    Result := 'AiSignX Server is installed in ' + PrevInstallDir + '. Setup upgrades it there and cannot move it ' +
      '(/DIR= is for new installs; to move it, back up, uninstall and install again).';
  { The Windows player's set-up script keeps setup.json in its folder and lets Users change it (Preflight.ps1 checks
    the folder fully). }
  if (Result = '') and FileExists(AddBackslash(Data) + 'setup.json') then
    Result := Data + ' holds setup.json from the Windows player set-up script, which lets Users change that folder. ' +
      'Use another data folder, such as ' + ExpandConstant('{commonappdata}\AiSignXServer') + '.';
  { An upgrade or a conversion keeps its data folder: the copy and the rollback are of that folder. }
  if (Result = '') and (IsUpgrade or Converting) and (PrevDataDir <> '') and (CompareText(Data, PrevDataDir) <> 0) then
    Result := 'This server keeps its data in ' + PrevDataDir + '. Setup cannot move it during an upgrade or a ' +
      'conversion (/DATADIR= is for new installs).'
  else if (Result = '') and (PrevDataDir <> '') and (CompareText(Data, PrevDataDir) <> 0) then
    Log('Note: the data folder changes from ' + PrevDataDir + ' to ' + Data + '; the old one is left as it is.');
  Https := PortValue(GetHttpsPort(''));
  Http := PortValue(GetHttpPort(''));
  if (Result = '') and ((Https < 0) or (Http < 0)) then
    Result := 'Ports are numbers from 1 to 65535.';
  if (Result = '') and (Https = Http) then
    Result := 'The HTTPS port and the HTTP port must differ.';
  if (Result = '') and (LanHttp <> '') and (LanHttp <> 'restricted') and (LanHttp <> 'full') then
    Result := '/LANHTTP= must be restricted or full.';
end;

{ Preflight.ps1: ports free (this install's own server counts as free); with Stop, stop the service first. }
function RunPreflight(Stop: Boolean; var Msg: String): Boolean;
var
  Params, ResultFile: String;
  Code: Integer;
  Lines: TArrayOfString;
begin
  ExtractTemporaryFile('Preflight.ps1');
  ExtractTemporaryFile('ServerSetup.Common.ps1');
  ExtractTemporaryFile('ServerSetup.Upgrade.ps1');
  ExtractTemporaryFile('ServerSetup.Folders.ps1');
  ResultFile := ExpandConstant('{tmp}\preflight.txt');
  DeleteFile(ResultFile);
  Params := '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + ExpandConstant('{tmp}\Preflight.ps1') + '"' +
    ' -Ports "' + GetHttpsPort('') + ',' + GetHttpPort('') + '"' +
    ' -InstallDir "' + RemoveBackslashUnlessRoot(WizardDirValue) + '"' +
    ' -DataDir "' + GetDataDir('') + '"' +
    ' -ResultFile "' + ResultFile + '"';
  if Stop then
    Params := Params + ' -Stop';
  { The old server's ports are free once it is stopped (-Stop -Convert stops it). }
  if Converting then
    Params := Params + ' -Convert -FreePorts "' + IntToStr(StateLegacyHttp) + ',' + IntToStr(StateLegacyHttps) + ',' +
      IntToStr(StateLegacyNginx) + '"';
  Msg := '';
  if not Exec(PowerShellExe, Params, ExpandConstant('{tmp}'), SW_HIDE, ewWaitUntilTerminated, Code) then begin
    Msg := 'Could not run Windows PowerShell: ' + SysErrorMessage(Code);
    Result := False;
    Exit;
  end;
  if LoadStringsFromFile(ResultFile, Lines) and (GetArrayLength(Lines) > 0) then
    Msg := Lines[0];
  Result := Code = 0;
  if Stop then
    PreflightStopped := True;   { even on a failure: it may have stopped something }
  if not Result and (Msg = '') then
    Msg := 'The checks before installing failed (exit code ' + IntToStr(Code) + ').';
  Log('Preflight (stop=' + IntToStr(Ord(Stop)) + '): exit ' + IntToStr(Code) + ', ' + Msg);
end;

{ ---------- wizard ---------- }

procedure InitializeWizard;
begin
  SetupLinks := TStringList.Create;
  InstallWarnings := TStringList.Create;
  PrevDataDir := RegValue('DataDir', '');
  if Converting then PrevDataDir := StateLegacyData;
  PrevInstallDir := RemoveBackslashUnlessRoot(RegValue('InstallDir', ''));
  if (PrevInstallDir <> '') and not DirExists(PrevInstallDir) then PrevInstallDir := '';
  LanHttp := Lowercase(Trim(ExpandConstant('{param:LANHTTP|}')));

  DataDirPage := CreateInputDirPage(wpSelectDir, 'Data folder', 'Where should AiSignX keep its data?',
    'The database, uploaded media, certificates, backups and logs go here. Only administrators and the AiSignX ' +
    'service can open this folder.' + #13#10#13#10 +
    'Uninstalling asks whether to keep it, so a later install can use your data again.', False, '');
  DataDirPage.Add('');
  if Converting then
    DataDirPage.Values[0] := ExpandConstant('{param:DATADIR|' + StateLegacyData + '}')
  else
    DataDirPage.Values[0] := ExpandConstant('{param:DATADIR|' + RegValue('DataDir', ExpandConstant('{commonappdata}\AiSignXServer')) + '}');

  if Converting then
    PortsPage := CreateInputQueryPage(DataDirPage.ID, 'Ports', 'Which ports should the server use?',
      'These are the ports of the old server, so paired screens keep working. Change them only if you will ' +
      'pair the screens again.' + #13#10 +
      'Screens paired over plain HTTP keep using it (it stays fully open); new screens should use HTTPS.')
  else
    PortsPage := CreateInputQueryPage(DataDirPage.ID, 'Ports', 'Which ports should the server use?',
      'Screens and browsers connect over HTTPS. The plain HTTP port serves only what must stay plain (the tablet ' +
      'set-up QR code, checksum-checked downloads, the health check) and everything to this PC itself.' + #13#10 +
      'Setup checks that both ports are free.');
  PortsPage.Add('&HTTPS port:', False);
  PortsPage.Add('&Plain HTTP port:', False);
  if Converting then begin
    PortsPage.Values[0] := ExpandConstant('{param:HTTPSPORT|' + LegacyHttpsDefault + '}');
    PortsPage.Values[1] := ExpandConstant('{param:HTTPPORT|' + IntToStr(StateLegacyHttp) + '}');
  end else begin
    PortsPage.Values[0] := ExpandConstant('{param:HTTPSPORT|' + RegValue('HttpsPort', '8443') + '}');
    PortsPage.Values[1] := ExpandConstant('{param:HTTPPORT|' + RegValue('HttpPort', '5000') + '}');
  end;

  OptionsPage := CreateInputOptionPage(PortsPage.ID, 'Options', 'Firewall and video tools',
    'ffmpeg {#FfmpegVersion} is downloaded from its publisher (gyan.dev, about {#FfmpegMB} MB) and checked against ' +
    'a pinned SHA-256. It is not part of AiSignX and is licensed under the GNU GPL. Without it the server still ' +
    'runs, but videos get no duration, thumbnail or TV-friendly copy.', False, False);
  OptionsPage.Add('Open both ports in Windows &Firewall (Private networks from the local subnet, and Domain networks; never Public)');
  OptionsPage.Add('&Download ffmpeg for video durations, thumbnails and TV-friendly copies');
  OptionsPage.Values[0] := not HasSwitch('/NOFIREWALL');
  OptionsPage.Values[1] := not HasSwitch('/NOFFMPEG');

  DownloadPage := CreateDownloadPage(SetupMessage(msgWizardPreparing), SetupMessage(msgPreparingDesc), nil);
  DownloadPage.ShowBaseNameInsteadOfUrl := True;

  { The finish page: a read-only box with the result and the links, so they can be copied. }
  ResultMemo := TNewMemo.Create(WizardForm);
  ResultMemo.Parent := WizardForm.FinishedPage;
  ResultMemo.ReadOnly := True;
  ResultMemo.ScrollBars := ssVertical;
  ResultMemo.WordWrap := True;
  ResultMemo.Visible := False;
end;

function ShouldSkipPage(PageID: Integer): Boolean;
begin
  { An existing install keeps its install folder and its data folder (an upgrade or a conversion cannot move them). }
  Result := ((PageID = wpSelectDir) and (PrevInstallDir <> '') and not Converting) or
    ((PageID = DataDirPage.ID) and (PrevDataDir <> '') and (ExpandConstant('{param:DATADIR|}') = ''));
end;

function NextButtonClick(CurPageID: Integer): Boolean;
var
  Err, Msg: String;
begin
  Result := True;
  if CurPageID = wpSelectDir then begin
    Err := PathError(RemoveBackslashUnlessRoot(WizardDirValue), 'The install folder');
    if Err <> '' then Result := Fail(Err);
  end else if CurPageID = DataDirPage.ID then begin
    Err := PathError(GetDataDir(''), 'The data folder');
    if (Err = '') and (IsInside(GetDataDir(''), WizardDirValue) or IsInside(WizardDirValue, GetDataDir(''))) then
      Err := 'The data folder and the install folder must be separate folders.';
    if Err <> '' then Result := Fail(Err);
  end else if CurPageID = PortsPage.ID then begin
    Err := ChoicesError;
    if Err <> '' then
      Result := Fail(Err)
    else if not RunPreflight(False, Msg) then
      Result := Fail(Msg);
  end else if CurPageID = wpReady then begin
    FfmpegZip := '';
    FfmpegWarning := '';
    if WantFfmpeg and ExistingFfmpegMatches then
      Log('ffmpeg: this install already has the pinned build; no download.')
    else if WantFfmpeg then begin
      DownloadPage.Clear;
      { Inno checks the SHA-256 while downloading; Install-Server.ps1 checks size and SHA-256 again. }
      DownloadPage.Add('{#FfmpegUrl}', '{#FfmpegFile}', '{#FfmpegSha256}');
      DownloadPage.Show;
      try
        try
          DownloadPage.Download;
          FfmpegZip := ExpandConstant('{tmp}\{#FfmpegFile}');
        except
          if DownloadPage.AbortedByUser then
            FfmpegWarning := 'The ffmpeg download was cancelled.'
          else
            FfmpegWarning := 'ffmpeg could not be downloaded (' + GetExceptionMessage + ').';
          FfmpegWarning := FfmpegWarning + ' Setup continues without it: video conversion is off until ffmpeg is added (run setup again to retry).';
          Log(FfmpegWarning);
          SuppressibleMsgBox(FfmpegWarning, mbInformation, MB_OK, IDOK);
        end;
      finally
        DownloadPage.Hide;
      end;
    end;
  end;
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  Msg: String;
begin
  Result := ChoicesError;
  if Result <> '' then Exit;
  { Stops a running AiSignX service (its files are about to be replaced) and checks the ports again. }
  if not RunPreflight(True, Msg) then
    Result := Msg;
end;

procedure RunInstallScript;
var
  Params, ResultFile, Line, Key, Value: String;
  Code, I, P: Integer;
  Lines: TArrayOfString;
begin
  (* From setup's own temp folder (this administrator's), not from the scripts folder of the install: nothing in the
     install folder runs as administrator before Install-Server.ps1 has checked it. *)
  ExtractTemporaryFile('Install-Server.ps1');
  ExtractTemporaryFile('ServerSetup.Common.ps1');
  ExtractTemporaryFile('ServerSetup.Upgrade.ps1');
  ExtractTemporaryFile('ServerSetup.Folders.ps1');
  ExtractTemporaryFile('Set-ServerAccess.ps1');
  ExtractTemporaryFile('Set-ServerFirewall.ps1');
  ExtractTemporaryFile('AiSignX.xml.template');
  ResultFile := ExpandConstant('{tmp}\install-result.txt');
  DeleteFile(ResultFile);
  Params := '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + ExpandConstant('{tmp}\Install-Server.ps1') + '"' +
    ' -InstallDir "' + RemoveBackslashUnlessRoot(ExpandConstant('{app}')) + '"' +
    ' -Version "{#AppVersion}"' +
    ' -DataDir "' + GetDataDir('') + '"' +
    ' -HttpsPort ' + GetHttpsPort('') + ' -HttpPort ' + GetHttpPort('') +
    ' -ResultFile "' + ResultFile + '"';
  if WantFirewall then Params := Params + ' -Firewall';
  if LanHttp <> '' then Params := Params + ' -LanHttp ' + LanHttp;
  if FfmpegZip <> '' then Params := Params + ' -FfmpegZip "' + FfmpegZip + '"';
  if Converting then Params := Params + ' -Convert';
  if HasSwitch('/DBBACKUPDONE') then Params := Params + ' -DbBackupDone';
  Log('Running Install-Server.ps1 ' + Params);
  if Converting then
    WizardForm.StatusLabel.Caption := 'Converting the old server and starting the AiSignX service (this can take a few minutes)...'
  else if IsUpgrade then
    WizardForm.StatusLabel.Caption := 'Copying the database, then starting the new version (this can take a few minutes)...'
  else
    WizardForm.StatusLabel.Caption := 'Setting up and starting the AiSignX service (this can take a minute)...';
  InstallScriptRan := True;
  InstallStatus := 'error';
  InstallError := '';
  if not Exec(PowerShellExe, Params, ExpandConstant('{tmp}'), SW_HIDE, ewWaitUntilTerminated, Code) then begin
    InstallError := 'Could not run Windows PowerShell: ' + SysErrorMessage(Code);
  end else begin
    if LoadStringsFromFile(ResultFile, Lines) then
      for I := 0 to GetArrayLength(Lines) - 1 do begin
        Line := Lines[I];
        P := Pos('=', Line);
        if P = 0 then Continue;
        Key := Copy(Line, 1, P - 1);
        Value := Copy(Line, P + 1, Length(Line));
        if Key = 'status' then InstallStatus := Value
        else if Key = 'error' then InstallError := Value
        else if Key = 'warning' then InstallWarnings.Add(Value)
        else if Key = 'link' then SetupLinks.Add(Value)
        else if Key = 'previous' then PrevVersion := Value
        else if Key = 'mode' then InstallMode := Value;
        { The one-time setup link carries its token: never in the setup log (SetupLogging). }
        if Key = 'link' then
          Log('Install-Server.ps1: link=<hidden>')
        else
          Log('Install-Server.ps1: ' + Line);
      end;
    if (Code <> 0) and (InstallError = '') then
      InstallError := 'Install-Server.ps1 failed with exit code ' + IntToStr(Code) + '.';
  end;
  if FfmpegWarning <> '' then InstallWarnings.Insert(0, FfmpegWarning);
  if (InstallStatus = 'rolledback') or (InstallStatus = 'rollbackfailed') then begin
    { The registry and the Apps list name the version that runs again (Inno wrote the new one). }
    if PrevVersion <> '' then begin
      RegWriteStringValue(HKLM, RegKey, 'Version', PrevVersion);
      RegWriteStringValue(HKLM, UninstallKey, 'DisplayVersion', PrevVersion);
      RegWriteStringValue(HKLM, UninstallKey, 'DisplayName', 'AiSignX Server');
    end;
    if InstallStatus = 'rolledback' then
      SuppressibleMsgBox('The ' + InstallMode + ' did not work, so setup undid it:' + #13#10#13#10 + InstallError + #13#10#13#10 +
        'The log is in ' + GetDataDir('') + '\logs\setup.', mbError, MB_OK, IDOK)
    else
      SuppressibleMsgBox('The ' + InstallMode + ' did not work, and undoing it did not fully work either:' + #13#10#13#10 +
        InstallError + #13#10#13#10 + 'The data copy is in ' + GetDataDir('') + '\setup-backups (pre-upgrade-... or pre-convert-...). ' +
        'The log is in ' + GetDataDir('') + '\logs\setup.', mbCriticalError, MB_OK, IDOK);
  end else if InstallError <> '' then begin
    InstallStatus := 'error';
    SuppressibleMsgBox('The files are installed, but setting up the AiSignX service failed:' + #13#10#13#10 +
      InstallError + #13#10#13#10 + 'The log is in ' + GetDataDir('') + '\logs\setup. Fix the cause and run setup again.', mbCriticalError, MB_OK, IDOK);
  end;
end;

procedure CurStepChanged(CurStep: TSetupStep);
begin
  if CurStep = ssPostInstall then
    RunInstallScript;
end;

function GetCustomSetupExitCode: Integer;
begin
  Result := 0;
  if InstallStatus = 'error' then Result := 10
  else if InstallStatus = 'nohealth' then Result := 11
  else if InstallStatus = 'rolledback' then Result := 12
  else if InstallStatus = 'rollbackfailed' then Result := 13;
end;

procedure CurPageChanged(CurPageID: Integer);
var
  S: String;
  I: Integer;
begin
  if CurPageID <> wpFinished then Exit;
  if (InstallStatus = 'ok') and (InstallMode = 'convert') then
    S := 'The old AiSignX server is converted: AiSignX Server {#AppVersion} runs as a Windows service with the same ' +
      'data and ports. The old program files are in ' + RemoveBackslashUnlessRoot(WizardDirValue) + '\legacy (delete them ' +
      'when you are happy).'
  else if (InstallStatus = 'ok') and (InstallMode = 'upgrade') then
    S := 'AiSignX Server is upgraded from ' + PrevVersion + ' to {#AppVersion} and running.'
  else if InstallStatus = 'ok' then
    S := 'AiSignX Server is installed and running.'
  else if InstallStatus = 'rolledback' then
    S := 'The ' + InstallMode + ' did not work and was undone; the previous server runs again. ' + InstallError
  else if InstallStatus = 'rollbackfailed' then
    S := 'The ' + InstallMode + ' did not work, and undoing it did not fully work either: ' + InstallError
  else if InstallStatus = 'nohealth' then
    S := 'AiSignX Server is installed, but it did not answer yet. Look in ' + GetDataDir('') + '\logs.'
  else
    S := 'AiSignX Server is installed, but the service is not set up: ' + InstallError;
  S := S + #13#10#13#10;
  if SetupLinks.Count > 0 then begin
    S := S + 'Create the admin account: on this PC, open http://localhost:' + GetHttpPort('') + '/setup/' + #13#10 +
      'From another PC, use this one-time link (valid 24 hours, until setup is done):' + #13#10;
    for I := 0 to SetupLinks.Count - 1 do
      if Pos('://localhost', SetupLinks[I]) = 0 then
        S := S + '  ' + SetupLinks[I] + #13#10;
  end else if InstallStatus = 'ok' then
    S := S + 'Sign in at https://' + GetComputerNameString + ':' + GetHttpsPort('') + '/' + #13#10;
  for I := 0 to InstallWarnings.Count - 1 do
    S := S + #13#10 + 'Note: ' + InstallWarnings[I] + #13#10;
  S := S + #13#10 + 'Data, settings and logs: ' + GetDataDir('');
  WizardForm.FinishedLabel.Caption := 'Setup has finished installing AiSignX Server.';
  WizardForm.FinishedLabel.Height := ScaleY(20);
  ResultMemo.Left := WizardForm.FinishedLabel.Left;
  ResultMemo.Top := WizardForm.FinishedLabel.Top + WizardForm.FinishedLabel.Height + ScaleY(4);
  ResultMemo.Width := WizardForm.FinishedLabel.Width;
  ResultMemo.Height := ScaleY(150);
  ResultMemo.Text := S;
  ResultMemo.Visible := True;
  WizardForm.RunList.Top := ResultMemo.Top + ResultMemo.Height + ScaleY(8);
end;

procedure DeinitializeSetup;
var
  Params: String;
  Code: Integer;
begin
  { Setup stopped the old server (PrepareToInstall) but ended before Install-Server.ps1 ran (cancelled, or the copy
    failed): start the old server again. }
  if PreflightStopped and not InstallScriptRan then begin
    Params := '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + ExpandConstant('{tmp}\Preflight.ps1') + '"' +
      ' -Restart -ResultFile "' + ExpandConstant('{tmp}\restart.txt') + '"';
    if Converting then Params := Params + ' -Convert';
    Log('Starting the old server again: Preflight.ps1 ' + Params);
    Exec(PowerShellExe, Params, ExpandConstant('{tmp}'), SW_HIDE, ewWaitUntilTerminated, Code);
  end;
  if SetupLinks <> nil then SetupLinks.Free;
  if InstallWarnings <> nil then InstallWarnings.Free;
end;

{ ---------- uninstall ---------- }

function InitializeUninstall: Boolean;
begin
  Result := True;
  UninstallDataDir := RegValue('DataDir', '');
  UninstallDataId := RegValue('DataId', '');
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  Purge: Boolean;
  Params: String;
  Code: Integer;
begin
  if CurUninstallStep <> usUninstall then Exit;
  Purge := HasSwitch('/PURGE');
  if not Purge and (UninstallDataDir <> '') and DirExists(UninstallDataDir) and not UninstallSilent then
    Purge := MsgBox('Keep the AiSignX data folder?' + #13#10#13#10 + UninstallDataDir + #13#10 +
      'holds the database, uploaded media, the certificates screens trust, backups and logs.' + #13#10#13#10 +
      'Yes: keep it (a later install uses it again).' + #13#10 + 'No: delete it for good.',
      mbConfirmation, MB_YESNO or MB_DEFBUTTON1) = IDNO;
  Params := '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + ExpandConstant('{app}\scripts\Uninstall-Server.ps1') + '"' +
    ' -InstallDir "' + RemoveBackslashUnlessRoot(ExpandConstant('{app}')) + '"';
  if UninstallDataDir <> '' then Params := Params + ' -DataDir "' + UninstallDataDir + '"';
  if UninstallDataId <> '' then Params := Params + ' -DataId "' + UninstallDataId + '"';
  if Purge then Params := Params + ' -PurgeData';
  Log('Running Uninstall-Server.ps1 ' + Params);
  if not Exec(PowerShellExe, Params, ExpandConstant('{sys}'), SW_HIDE, ewWaitUntilTerminated, Code) then
    Code := -1;
  if Code = 3 then
    SuppressibleMsgBox('The data folder was kept: ' + UninstallDataDir + ' has no AiSignX data marker matching this ' +
      'install (config\.aisignx-data), so it may not be this server''s folder. Delete it by hand if you are sure.',
      mbInformation, MB_OK, IDOK)
  else if Code <> 0 then
    SuppressibleMsgBox('Removing the AiSignX service or its firewall rules did not fully work (exit code ' + IntToStr(Code) +
      '). Check with "sc.exe query AiSignX" and Windows Firewall after the uninstall.', mbError, MB_OK, IDOK);
end;
