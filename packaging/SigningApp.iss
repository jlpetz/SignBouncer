#ifndef AppVersion
  #error Supply AppVersion
#endif
#ifndef Stage
  #error Supply Stage
#endif
#ifndef UninstallerTemplates
  #error Supply the directory for the externally signed x64 uninstaller
#endif
#define WithoutMetadata Copy(AppVersion, 1, Pos("+", AppVersion + "+") - 1)
#define NumericVersion Copy(WithoutMetadata, 1, Pos("-", WithoutMetadata + "-") - 1)
[Setup]
AppId={{C18567D9-5EA0-43BE-9FC1-8B2BD8F1F4F7}
AppName=SigningApp
AppVersion={#AppVersion}
DefaultDirName={autopf}\SigningApp
PrivilegesRequired=lowest
DisableProgramGroupPage=yes
SetupArchitecture=x64
MinVersion=10.0.22000
OutputBaseFilename=setup
SignedUninstaller=yes
SignedUninstallerDir={#UninstallerTemplates}
UninstallDisplayIcon={app}\signingapp.exe
VersionInfoVersion={#NumericVersion}
VersionInfoProductName=SigningApp
VersionInfoDescription=SigningApp installer
WizardStyle=modern
Compression=lzma2/max
SolidCompression=yes

[Files]
Source: "{#Stage}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs

[Icons]
Name: "{autoprograms}\SigningApp"; Filename: "{app}\signingapp.exe"; WorkingDir: "{app}"

[Messages]
FinishedLabel=SigningApp is installed. The desktop app requires the x64 Windows App Runtime 2, version 2.6.4 or later in the 2.x series. Open the setup guide in the installation folder to connect a worker.
