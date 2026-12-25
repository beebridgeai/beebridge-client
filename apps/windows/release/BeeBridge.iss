#if Channel == "preview"
  #define ProductName "蜂桥（预览版）"
  #define InstallDirectory "BeeBridge-Preview"
  #define OpenScheme "beebridge-preview"
#elif Channel == "release"
  #define ProductName "蜂桥"
  #define InstallDirectory "BeeBridge"
  #define OpenScheme "beebridge"
#else
  #error Unknown BeeBridge channel
#endif

#if Architecture == "arm64"
  #define AllowedArchitecture "arm64"
  #define MinimumWindowsVersion "10.0.22000"
#elif Architecture == "x64"
  #define AllowedArchitecture "x64os"
  #define MinimumWindowsVersion "10.0.19043"
#else
  #error Unsupported BeeBridge architecture
#endif

[Setup]
AppId=BeeBridge.Windows.{#Channel}
AppName={#ProductName}
DefaultGroupName={#ProductName}
AppVersion={#AppVersion}
AppPublisher=BeeBridge
AppPublisherURL=https://beeaicloud.com
VersionInfoVersion={#AppVersion}
SetupIconFile={#PayloadDirectory}\App\Assets\BeeBridge.ico
DefaultDirName={localappdata}\Programs\{#InstallDirectory}
UsePreviousAppDir=no
DisableDirPage=yes
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
ChangesAssociations=yes
SetupArchitecture=x64
ArchitecturesAllowed={#AllowedArchitecture}
ArchitecturesInstallIn64BitMode={#AllowedArchitecture}
MinVersion={#MinimumWindowsVersion}
CloseApplications=no
RestartApplications=no
UninstallDisplayIcon={app}\BeeBridge.exe
OutputDir={#OutputDirectory}
OutputBaseFilename={#SetupName}
Compression=lzma2/fast
SolidCompression=yes
WizardStyle=modern
#if Channel == "release"
SignTool=beebridge
SignedUninstaller=yes
SignedUninstallerDir={#OutputDirectory}
#endif

[Languages]
Name: "zhHans"; MessagesFile: "compiler:Languages\ChineseSimplified.isl"

[Files]
Source: "{#PayloadDirectory}\App\*"; DestDir: "{app}"; Excludes: "*.pdb,\BeeBridge.exe,\BeeBridge.dll"; Flags: ignoreversion recursesubdirs createallsubdirs
; Keep the old helper at its public path until the new one has been copied and checked.
Source: "{#PayloadDirectory}\App\BeeBridge.exe"; DestDir: "{app}"; Flags: ignoreversion; Check: not UseWin10Compat
Source: "{#PayloadDirectory}\App\BeeBridge.dll"; DestDir: "{app}"; Flags: ignoreversion; Check: not UseWin10Compat
Source: "{#PayloadDirectory}\Helper\BeeBridgeCredential.exe"; DestDir: "{app}\Helpers"; DestName: "BeeBridgeCredential.exe.installing"; Flags: ignoreversion deleteafterinstall; Check: not UseWin10Compat; AfterInstall: InstallHelper('{#HelperHash}')
#if Architecture == "x64"
Source: "{#PayloadDirectory}\Win10\App\BeeBridge.exe"; DestDir: "{app}"; Flags: ignoreversion; Check: UseWin10Compat
Source: "{#PayloadDirectory}\Win10\App\BeeBridge.dll"; DestDir: "{app}"; Flags: ignoreversion; Check: UseWin10Compat
Source: "{#PayloadDirectory}\Win10\Helper\BeeBridgeCredential.exe"; DestDir: "{app}\Helpers"; DestName: "BeeBridgeCredential.exe.installing"; Flags: ignoreversion deleteafterinstall; Check: UseWin10Compat; AfterInstall: InstallHelper('{#CompatHelperHash}')
#endif

[Registry]
Root: HKCU; Subkey: "Software\Classes\{#OpenScheme}"; ValueType: string; ValueName: ""; ValueData: "URL:{#ProductName}"
Root: HKCU; Subkey: "Software\Classes\{#OpenScheme}"; ValueType: string; ValueName: "URL Protocol"; ValueData: ""
Root: HKCU; Subkey: "Software\Classes\{#OpenScheme}\DefaultIcon"; ValueType: string; ValueName: ""; ValueData: """{app}\BeeBridge.exe"",0"
Root: HKCU; Subkey: "Software\Classes\{#OpenScheme}\shell\open\command"; ValueType: string; ValueName: ""; ValueData: """{app}\BeeBridge.exe"" --open-url ""%1"""

[Icons]
Name: "{userprograms}\{#ProductName}"; Filename: "{app}\BeeBridge.exe"; WorkingDir: "{app}"

[UninstallDelete]
Type: files; Name: "{app}\Helpers\BeeBridgeCredential.exe"
Type: dirifempty; Name: "{app}\Helpers"

[Code]
const
  AppMutexName = 'Local\BeeBridge.App.{#Channel}';
  MaintenanceMutexName = 'Local\BeeBridge.Setup.{#Channel}';
  InstallFolder = '{localappdata}\Programs\{#InstallDirectory}';
  InvalidFileAttributes = $FFFFFFFF;
  FileAttributeReparsePoint = $400;
  MoveReplaceAndWriteThrough = $9;
  ErrorAlreadyExists = 183;

function CreateNamedMutex(Security: NativeUInt; InitialOwner: LongBool; Name: String): NativeUInt;
  external 'CreateMutexW@kernel32.dll stdcall';
function CloseMutex(Handle: NativeUInt): LongBool;
  external 'CloseHandle@kernel32.dll stdcall';
function ReadFileAttributes(FileName: String): Cardinal;
  external 'GetFileAttributesW@kernel32.dll stdcall';
function ReplaceFileByRename(ExistingFile, Destination: String; Flags: Cardinal): LongBool;
  external 'MoveFileExW@kernel32.dll stdcall';
function SetProcessEnvironment(Name, Value: String): LongBool;
  external 'SetEnvironmentVariableW@kernel32.dll stdcall';

#if Architecture == "x64"
function GetModuleHandle(Name: String): NativeUInt;
  external 'GetModuleHandleW@kernel32.dll stdcall';
function GetProcAddress(Module: NativeUInt; Name: AnsiString): NativeUInt;
  external 'GetProcAddress@kernel32.dll stdcall';
#endif

function UseWin10Compat: Boolean;
#if Architecture == "x64"
var
  Version: TWindowsVersion;
begin
  // CoreCLR requires QueueUserAPC2 when the host opts into hardware shadow stacks.
  GetWindowsVersionEx(Version);
  Result := (Version.Build < 22000) and (GetProcAddress(GetModuleHandle('kernel32.dll'), 'QueueUserAPC2') = 0);
#else
begin
  Result := False;
#endif
end;

function AcquireExclusiveMutex(Name: String): Boolean;
var
  Handle: NativeUInt;
  LastError: Integer;
begin
  Handle := CreateNamedMutex(0, False, Name);
  LastError := DLLGetLastError;
  Result := Handle <> 0;
  if Result and (LastError = ErrorAlreadyExists) then begin
    CloseMutex(Handle);
    Result := False;
  end;
  // Keep a successful handle alive until this installer process exits.
end;

function IsReparsePoint(Path: String): Boolean;
var
  Attributes: Cardinal;
begin
  Attributes := ReadFileAttributes(Path);
  Result := (Attributes <> InvalidFileAttributes) and ((Attributes and FileAttributeReparsePoint) <> 0);
end;

function UnsafeInstallPaths(Directory: String): Boolean;
begin
  Result := IsReparsePoint(ExpandConstant('{localappdata}\Programs')) or
    IsReparsePoint(Directory) or IsReparsePoint(Directory + '\Helpers') or
    IsReparsePoint(Directory + '\BeeBridge.exe') or IsReparsePoint(Directory + '\BeeBridge.dll') or
    IsReparsePoint(Directory + '\Helpers\BeeBridgeCredential.exe') or
    IsReparsePoint(Directory + '\Helpers\BeeBridgeCredential.exe.installing');
end;

function InitializeSetup: Boolean;
begin
  Result := AcquireExclusiveMutex(MaintenanceMutexName);
  if not Result and not WizardSilent then
    MsgBox('另一个蜂桥安装或卸载正在运行，请稍后重试。', mbError, MB_OK);
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  Directory, ExistingApp, RegisteredVersion: String;
  ExistingVersion, NewVersion: Int64;
begin
  Result := '';
  Directory := ExpandConstant(InstallFolder);
  if (CompareText(WizardDirValue, Directory) <> 0) or UnsafeInstallPaths(Directory) then begin
    Result := '蜂桥需要安装到当前用户、当前渠道的固定目录。请检查安装路径。';
    Exit;
  end;
  if not StrToVersion('{#AppVersion}', NewVersion) then begin
    Result := '安装包版本信息无效。';
    Exit;
  end;
  if RegQueryStringValue(HKCU, 'Software\Microsoft\Windows\CurrentVersion\Uninstall\BeeBridge.Windows.{#Channel}_is1',
    'DisplayVersion', RegisteredVersion) then begin
    if not StrToVersion(RegisteredVersion, ExistingVersion) then begin
      Result := '无法核对已安装的蜂桥版本，安装已停止。';
      Exit;
    end;
    if ComparePackedVersion(ExistingVersion, NewVersion) > 0 then begin
      Result := '已安装的蜂桥版本更新。请使用相同或更新的安装包。';
      Exit;
    end;
  end;
  ExistingApp := Directory + '\BeeBridge.exe';
  if GetPackedVersion(ExistingApp, ExistingVersion) and (ComparePackedVersion(ExistingVersion, NewVersion) > 0) then
    Result := '已安装的蜂桥版本更新。请使用相同或更新的安装包。';
end;

procedure CurStepChanged(CurStep: TSetupStep);
begin
  if (CurStep = ssInstall) and not AcquireExclusiveMutex(AppMutexName) then begin
    if not WizardSilent then
      MsgBox('请先从托盘退出蜂桥，再运行安装程序。', mbError, MB_OK);
    Abort;
  end;
end;

procedure InstallHelper(ExpectedHash: String);
var
  Destination, Staged: String;
begin
  Destination := ExpandConstant('{app}\Helpers\BeeBridgeCredential.exe');
  Staged := Destination + '.installing';
  if CompareText(GetSHA256OfFile(Staged), ExpectedHash) <> 0 then
    RaiseException('凭据助手校验失败，安装已停止。');
  if not ReplaceFileByRename(Staged, Destination, MoveReplaceAndWriteThrough) then
    RaiseException('无法替换凭据助手。请退出正在使用助手的工具，再重试安装。');
end;

function InitializeUninstall: Boolean;
begin
  Result := AcquireExclusiveMutex(MaintenanceMutexName);
  if not Result and not UninstallSilent then
    MsgBox('另一个蜂桥安装或卸载正在运行，请稍后重试。', mbError, MB_OK);
end;

function MatchesInstalledBuild(Directory: String): Boolean;
var
  ExeHash, DllHash: String;
begin
  // Windows may have been updated since installation. Validate the actual pair on disk.
  ExeHash := GetSHA256OfFile(Directory + '\BeeBridge.exe');
  DllHash := GetSHA256OfFile(Directory + '\BeeBridge.dll');
  Result := (CompareText(ExeHash, '{#AppExeHash}') = 0) and (CompareText(DllHash, '{#AppDllHash}') = 0);
#if Architecture == "x64"
  Result := Result or ((CompareText(ExeHash, '{#CompatAppExeHash}') = 0) and
    (CompareText(DllHash, '{#CompatAppDllHash}') = 0));
#endif
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  Directory, AppExe, RegisteredCommand: String;
  ExitCode: Integer;
  SilentFlag: String;
begin
  if CurUninstallStep <> usUninstall then Exit;

  // At this point Inno has asked for confirmation but has not removed any files.
  Directory := ExpandConstant('{app}');
  AppExe := Directory + '\BeeBridge.exe';
  if (CompareText(Directory, ExpandConstant(InstallFolder)) <> 0) or UnsafeInstallPaths(Directory) or
     not FileExists(AppExe) or not FileExists(Directory + '\BeeBridge.dll') or
     not MatchesInstalledBuild(Directory) then begin
    if not UninstallSilent then
      MsgBox('无法核对卸载所需的蜂桥文件。请重新安装同一版本，再从安装目录卸载。', mbError, MB_OK);
    Abort;
  end;

  SilentFlag := '0';
  if UninstallSilent then SilentFlag := '1';
  if not SetProcessEnvironment('BEEBRIDGE_UNINSTALL_SILENT', SilentFlag) then Abort;
  if not Exec(AppExe, '--prepare-uninstall', Directory, SW_SHOW, ewWaitUntilTerminated, ExitCode) or
     (ExitCode <> 0) then begin
    Log('BeeBridge uninstall preparation did not succeed.');
    if not UninstallSilent then
      MsgBox('蜂桥尚未解除工具依赖。请在连接中心检查并恢复配置，然后重试卸载。', mbError, MB_OK);
    Abort;
  end;
  if not AcquireExclusiveMutex(AppMutexName) then begin
    if not UninstallSilent then
      MsgBox('蜂桥已重新打开。请退出后重试卸载。', mbError, MB_OK);
    Abort;
  end;
  if RegQueryStringValue(HKCU, 'Software\Classes\{#OpenScheme}\shell\open\command', '', RegisteredCommand) and
     (CompareText(RegisteredCommand, '"' + AppExe + '" --open-url "%1"') = 0) then
    RegDeleteKeyIncludingSubkeys(HKCU, 'Software\Classes\{#OpenScheme}');
end;
