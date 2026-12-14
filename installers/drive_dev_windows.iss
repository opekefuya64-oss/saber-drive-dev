; Independent per-user package, never share upstream's AppId or file associations.
; Build with /DBundlePath=... /DArtifactPath=... /DMessagesZh=...
#define AppLabel "Saber Drive Dev"
#define Binary "SaberDriveDev.exe"
#define BinaryVersion GetFileVersion(BundlePath + "\" + Binary)
#define Identity "4FE4A091-A775-4D65-A9D3-20D88D4413F0"
#define UserModel "SaberNotes.DriveDev.Windows"

[Setup]
AppId={{{#Identity}}
AppName={#AppLabel}
AppVersion={#BinaryVersion}
VersionInfoVersion={#BinaryVersion}
VersionInfoProductName={#AppLabel}
VersionInfoDescription={#AppLabel} Windows x64
AppPublisher=Saber Drive Dev
DefaultDirName={localappdata}\Programs\{#AppLabel}
DefaultGroupName={#AppLabel}
UninstallDisplayName={#AppLabel}
UninstallDisplayIcon={app}\{#Binary}
SetupIconFile=..\windows\runner\resources\app_icon.ico
OutputDir={#ArtifactPath}
OutputBaseFilename=Saber-Drive-Dev-Windows-Setup
MinVersion=10.0
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
PrivilegesRequired=lowest
AppMutex=Local\SaberDriveDev-{#Identity}
CloseApplications=no
RestartApplications=no
ChangesAssociations=no
AllowNoIcons=yes
DisableProgramGroupPage=yes
DisableDirPage=no
WizardStyle=modern
Compression=lzma2/max
SolidCompression=yes
SetupLogging=no
ShowLanguageDialog=auto

[Languages]
Name: "zhcn"; MessagesFile: "{#MessagesZh}"
Name: "en"; MessagesFile: "compiler:Default.isl"

[CustomMessages]
zhcn.InUse=此目录已有其他文件，或与笔记目录重合。请选择空文件夹或原有的 Saber Drive Dev 安装目录。
en.InUse=Please select an empty folder or the existing Saber Drive Dev installation. Keep the notes folder separate.
zhcn.IsNewer=此电脑已安装更高版本。为保护本地数据，请使用相同或更新的版本。
en.IsNewer=A newer version is already installed. Use that version or a more recent installer.
zhcn.OpenApp=启动 Saber Drive Dev
en.OpenApp=Launch Saber Drive Dev

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[Files]
Source: "{#BundlePath}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{userprograms}\{#AppLabel}"; Filename: "{app}\{#Binary}"; WorkingDir: "{app}"; AppUserModelID: "{#UserModel}"; Check: not WizardNoIcons
Name: "{userdesktop}\{#AppLabel}"; Filename: "{app}\{#Binary}"; WorkingDir: "{app}"; AppUserModelID: "{#UserModel}"; Tasks: desktopicon; Check: not WizardNoIcons

[Run]
Filename: "{app}\{#Binary}"; Description: "{cm:OpenApp}"; Flags: nowait postinstall skipifsilent unchecked

[Code]
function SameOrBelow(const Child, Parent: String): Boolean;
begin
  Result := Pos(Lowercase(AddBackslash(ExpandFileName(Parent))),
    Lowercase(AddBackslash(ExpandFileName(Child)))) = 1;
end;

function EmptyDirectory(const Path: String): Boolean;
var
  Entry: TFindRec;
begin
  Result := False;
  if not FindFirst(AddBackslash(Path) + '*', Entry) then Exit;
  try
    repeat
      if (Entry.Name <> '.') and (Entry.Name <> '..') then Exit;
    until not FindNext(Entry);
    Result := True;
  finally
    FindClose(Entry);
  end;
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  Target, Previous, OldExe: String;
  Installed, Incoming: Int64;
begin
  Result := CustomMessage('InUse');
  Target := ExpandFileName(ExpandConstant('{app}'));
  if SameOrBelow(Target, ExpandConstant('{localappdata}\SaberDriveDev')) or
     SameOrBelow(Target, ExpandConstant('{userappdata}\SaberDriveDev')) or
     SameOrBelow(Target, ExpandConstant('{userdocs}\Saber')) or
     FileExists(AddBackslash(Target) + 'saber.exe') then Exit;
  if RegQueryStringValue(HKCU,
    'Software\Microsoft\Windows\CurrentVersion\Uninstall\{{#Identity}}_is1',
    'InstallLocation', Previous) and (Previous <> '') then
  begin
    OldExe := AddBackslash(Previous) + '{#Binary}';
    if FileExists(OldExe) then
    begin
      if not GetPackedVersion(OldExe, Installed) then Exit;
      if not StrToVersion('{#BinaryVersion}', Incoming) then Exit;
      if ComparePackedVersion(Installed, Incoming) > 0 then
      begin
        Result := CustomMessage('IsNewer');
        Exit;
      end;
      if CompareText(AddBackslash(ExpandFileName(Previous)), AddBackslash(Target)) = 0 then
        Result := '';
      Exit;
    end;
  end;
  if not DirExists(Target) or EmptyDirectory(Target) then Result := '';
end;
