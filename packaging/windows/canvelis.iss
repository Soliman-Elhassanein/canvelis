; Windows installer. Built by the release workflow:
; iscc /DAppVersion=<version> /DSourceDir=<release-dir> /DOutputDir=<out-dir> packaging\windows\canvelis.iss
#define AppName "Canvelis"

[Setup]
AppId={{8E4F7C2A-5B1D-4C3E-9A6F-2D7B1E0C9F43}
AppName={#AppName}
AppVersion={#AppVersion}
AppPublisher=Canvelis
AppPublisherURL=https://github.com/Soliman-Elhassanein/canvelis
DefaultDirName={autopf}\{#AppName}
DefaultGroupName={#AppName}
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
OutputDir={#OutputDir}
OutputBaseFilename=canvelis-{#AppVersion}-windows-x64-setup
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
SetupIconFile=..\..\app\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\canvelis.exe

[Files]
Source: "{#SourceDir}\*"; DestDir: "{app}"; Flags: recursesubdirs ignoreversion

[Icons]
Name: "{group}\{#AppName}"; Filename: "{app}\canvelis.exe"
Name: "{autodesktop}\{#AppName}"; Filename: "{app}\canvelis.exe"; Tasks: desktopicon

[Tasks]
Name: "desktopicon"; Description: "Create a desktop shortcut"; Flags: unchecked

[Run]
Filename: "{app}\canvelis.exe"; Description: "Open Canvelis"; Flags: nowait postinstall skipifsilent
Filename: "{app}\canvelis.exe"; Flags: nowait; Check: StartedWithRelaunch

[Code]
// The app's updater starts this installer silently as Canvelis closes. Wait until no copy of the
// app still holds its mutex, so files are never replaced under a running copy.
function InitializeSetup(): Boolean;
var
  Waited: Integer;
begin
  Waited := 0;
  while CheckForMutexes('CanvelisAppMutex') and (Waited < 30000) do
  begin
    Sleep(250);
    Waited := Waited + 250;
  end;
  Result := True;
end;

// /RELAUNCH reopens Canvelis after a silent install the updater started on its own (an update that
// was ready when the app last stopped, or a rollback).
function StartedWithRelaunch(): Boolean;
var
  I: Integer;
begin
  Result := False;
  for I := 1 to ParamCount do
    if CompareText(ParamStr(I), '/RELAUNCH') = 0 then Result := True;
end;
