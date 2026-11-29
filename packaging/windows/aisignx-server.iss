; AiSignX Server setup program (Inno Setup 6.3 or later). Build it with tools\windows-build\Build-ServerSetup.ps1,
; which passes the defines below, defines the "aisignx" sign tool and checks the result. See docs/server-setup.md.
;
; What it does (as administrator, 64-bit Windows 10 1809 / Server 2019 or later):
;   pages: install folder, data folder, ports (checked to be free), firewall and ffmpeg options;
;   ffmpeg: downloaded from its publisher (pinned URL and SHA-256 from the bundle's ffmpeg-source.json); a failed
;           download only warns, the server then runs without video conversion;
;   files:  the bundle to {app}\versions\<version>, the setup scripts to {app}\scripts, the signed WinSW wrapper
;           to {app}\service\AiSignX.exe;
;   then:   scripts\Install-Server.ps1 (settings, current junction, service, permissions, firewall, start);
;           the service itself migrates the database, makes its CA and certificate and prints the one-time setup
;           link, under its own account (no Python runs as administrator);
;   finish: the setup link, and a button to open the setup page on this PC.
; Uninstall: removes the service, the firewall rules and the program files, and asks whether to keep the data
; folder (default: keep; silent: kept unless /PURGE).
;
; Silent: /VERYSILENT [/DIR=] [/DATADIR=] [/HTTPSPORT=] [/HTTPPORT=] [/LANHTTP=restricted|full] [/NOFFMPEG]
;         [/NOFIREWALL]. Exit code 10: the files are installed but configuring the service failed; 11: the
;         service did not answer its health check (see <data>\logs\setup).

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
HelpTextNote=AiSignX options:%n/DATADIR="C:\ProgramData\AiSignX"  data folder%n/HTTPSPORT=8443  /HTTPPORT=5000%n/LANHTTP=restricted|full%n/NOFFMPEG  do not download ffmpeg%n/NOFIREWALL  add no firewall rules%nUninstall: /PURGE also deletes the data folder.

[Files]
Source: "{#BundleDir}\*"; DestDir: "{app}\versions\{#AppVersion}"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "{#SetupScripts}\*.ps1"; DestDir: "{app}\scripts"; Flags: ignoreversion
Source: "{#SetupScripts}\AiSignX.xml.template"; DestDir: "{app}\scripts"; Flags: ignoreversion
#ifdef UseSignTool
Source: "{#WinswExe}"; DestDir: "{app}\service"; DestName: "AiSignX.exe"; Flags: ignoreversion sign
#else
Source: "{#WinswExe}"; DestDir: "{app}\service"; DestName: "AiSignX.exe"; Flags: ignoreversion
#endif
; For the checks before anything is copied (extracted to {tmp} only).
Source: "{#SetupScripts}\Preflight.ps1"; Flags: dontcopy
Source: "{#SetupScripts}\ServerSetup.Common.ps1"; Flags: dontcopy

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
  BadPathChars = '"%&|<>^''#!;=`$*?';

var
  DataDirPage: TInputDirWizardPage;
  PortsPage: TInputQueryWizardPage;
  OptionsPage: TInputOptionWizardPage;
  DownloadPage: TDownloadWizardPage;
  ResultMemo: TNewMemo;
  PrevDataDir, FfmpegZip, FfmpegWarning, InstallStatus, InstallError, LanHttp: String;
  SetupLinks, InstallWarnings: TStringList;
  UninstallDataDir: String;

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
    Result := What + ' must be a full local path such as C:\ProgramData\AiSignX (not a drive root).'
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
  if (Result = '') and (PrevDataDir <> '') and (CompareText(Data, PrevDataDir) <> 0) then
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
  ResultFile := ExpandConstant('{tmp}\preflight.txt');
  DeleteFile(ResultFile);
  Params := '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + ExpandConstant('{tmp}\Preflight.ps1') + '"' +
    ' -Ports "' + GetHttpsPort('') + ',' + GetHttpPort('') + '"' +
    ' -InstallDir "' + RemoveBackslashUnlessRoot(WizardDirValue) + '"' +
    ' -ResultFile "' + ResultFile + '"';
  if Stop then
    Params := Params + ' -Stop';
  Msg := '';
  if not Exec(PowerShellExe, Params, ExpandConstant('{tmp}'), SW_HIDE, ewWaitUntilTerminated, Code) then begin
    Msg := 'Could not run Windows PowerShell: ' + SysErrorMessage(Code);
    Result := False;
    Exit;
  end;
  if LoadStringsFromFile(ResultFile, Lines) and (GetArrayLength(Lines) > 0) then
    Msg := Lines[0];
  Result := Code = 0;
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
  LanHttp := Lowercase(Trim(ExpandConstant('{param:LANHTTP|}')));

  DataDirPage := CreateInputDirPage(wpSelectDir, 'Data folder', 'Where should AiSignX keep its data?',
    'The database, uploaded media, certificates, backups and logs go here. Only administrators and the AiSignX ' +
    'service can open this folder.' + #13#10#13#10 +
    'Uninstalling asks whether to keep it, so a later install can use your data again.', False, '');
  DataDirPage.Add('');
  DataDirPage.Values[0] := ExpandConstant('{param:DATADIR|' + RegValue('DataDir', ExpandConstant('{commonappdata}\AiSignX')) + '}');

  PortsPage := CreateInputQueryPage(DataDirPage.ID, 'Ports', 'Which ports should the server use?',
    'Screens and browsers connect over HTTPS. The plain HTTP port serves only what must stay plain (the tablet ' +
    'set-up QR code, checksum-checked downloads, the health check) and everything to this PC itself.' + #13#10 +
    'Setup checks that both ports are free.');
  PortsPage.Add('&HTTPS port:', False);
  PortsPage.Add('&Plain HTTP port (restricted):', False);
  PortsPage.Values[0] := ExpandConstant('{param:HTTPSPORT|' + RegValue('HttpsPort', '8443') + '}');
  PortsPage.Values[1] := ExpandConstant('{param:HTTPPORT|' + RegValue('HttpPort', '5000') + '}');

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
  { An existing install keeps its data folder (change it with /DATADIR=). }
  Result := (PageID = DataDirPage.ID) and (PrevDataDir <> '') and (ExpandConstant('{param:DATADIR|}') = '');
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
    if WantFfmpeg then begin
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
  ResultFile := ExpandConstant('{tmp}\install-result.txt');
  DeleteFile(ResultFile);
  Params := '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + ExpandConstant('{app}\scripts\Install-Server.ps1') + '"' +
    ' -InstallDir "' + RemoveBackslashUnlessRoot(ExpandConstant('{app}')) + '"' +
    ' -Version "{#AppVersion}"' +
    ' -DataDir "' + GetDataDir('') + '"' +
    ' -HttpsPort ' + GetHttpsPort('') + ' -HttpPort ' + GetHttpPort('') +
    ' -ResultFile "' + ResultFile + '"';
  if WantFirewall then Params := Params + ' -Firewall';
  if LanHttp <> '' then Params := Params + ' -LanHttp ' + LanHttp;
  if FfmpegZip <> '' then Params := Params + ' -FfmpegZip "' + FfmpegZip + '"';
  Log('Running Install-Server.ps1 ' + Params);
  WizardForm.StatusLabel.Caption := 'Setting up and starting the AiSignX service (this can take a minute)...';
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
        else if Key = 'link' then SetupLinks.Add(Value);
        Log('Install-Server.ps1: ' + Line);
      end;
    if (Code <> 0) and (InstallError = '') then
      InstallError := 'Install-Server.ps1 failed with exit code ' + IntToStr(Code) + '.';
  end;
  if FfmpegWarning <> '' then InstallWarnings.Insert(0, FfmpegWarning);
  if InstallError <> '' then begin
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
  else if InstallStatus = 'nohealth' then Result := 11;
end;

procedure CurPageChanged(CurPageID: Integer);
var
  S: String;
  I: Integer;
begin
  if CurPageID <> wpFinished then Exit;
  if InstallStatus = 'ok' then
    S := 'AiSignX Server is installed and running.'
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
begin
  if SetupLinks <> nil then SetupLinks.Free;
  if InstallWarnings <> nil then InstallWarnings.Free;
end;

{ ---------- uninstall ---------- }

function InitializeUninstall: Boolean;
begin
  Result := True;
  UninstallDataDir := RegValue('DataDir', '');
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
  if Purge then Params := Params + ' -PurgeData';
  Log('Running Uninstall-Server.ps1 ' + Params);
  if not Exec(PowerShellExe, Params, ExpandConstant('{sys}'), SW_HIDE, ewWaitUntilTerminated, Code) or (Code <> 0) then
    SuppressibleMsgBox('Removing the AiSignX service or its firewall rules did not fully work (exit code ' + IntToStr(Code) +
      '). Check with "sc.exe query AiSignX" and Windows Firewall after the uninstall.', mbError, MB_OK, IDOK);
end;
