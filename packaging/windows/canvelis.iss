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
PrivilegesRequiredOverridesAllowed=dialog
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
