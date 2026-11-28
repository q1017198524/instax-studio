#ifndef AppVersion
  #define AppVersion "2.8.18"
#endif
#ifndef SourceDir
  #define SourceDir "..\..\runtime_project\build\windows\x64\runner\Release"
#endif
#ifndef OutputDir
  #define OutputDir "dist"
#endif

[Setup]
AppId={{A12F4AF4-E9D5-4A2E-91C6-14A8E145B88B}
AppName=Instax Studio
AppVersion={#AppVersion}
AppPublisher=Instax Studio
DefaultDirName={localappdata}\Programs\Instax Studio
DefaultGroupName=Instax Studio
OutputDir={#OutputDir}
OutputBaseFilename=InstaxStudio_Setup_{#AppVersion}
ArchitecturesAllowed=x64
ArchitecturesInstallIn64BitMode=x64
PrivilegesRequired=lowest
DisableProgramGroupPage=yes
UninstallDisplayIcon={app}\instax_studio.exe
Compression=lzma2
SolidCompression=yes
WizardStyle=modern

[Tasks]
Name: "desktopicon"; Description: "创建桌面快捷方式"; GroupDescription: "附加任务："; Flags: unchecked

[Files]
Source: "{#SourceDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\Instax Studio"; Filename: "{app}\instax_studio.exe"
Name: "{autodesktop}\Instax Studio"; Filename: "{app}\instax_studio.exe"; Tasks: desktopicon

[Run]
Filename: "{app}\instax_studio.exe"; Description: "启动 Instax Studio"; Flags: postinstall nowait skipifsilent
