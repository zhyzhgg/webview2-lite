; ============================================================================
;  webview2-lite · 安装器脚本（Inno Setup 6）
;  由 build.ps1 调用：
;    ISCC.exe /DMyVersion=158.0.4370.45 /DPayloadDir=... /DRepoRoot=... /DOutDir=...
;  向导只负责"选选项 + 铺文件"；注册表/优化/结果落盘交给 {app}\litesetup\wv2lite.ps1
;  （与面板、测试共用同一套逻辑，避免两处实现漂移）。
; ============================================================================

#ifndef MyVersion
  #error 需要 /DMyVersion=<版本号>
#endif
#ifndef PayloadDir
  #error 需要 /DPayloadDir=<载荷目录>
#endif
#ifndef RepoRoot
  #error 需要 /DRepoRoot=<仓库根>
#endif
#ifndef PayloadMB
  #define PayloadMB "509.8"
#endif
#ifndef PayloadCount
  #define PayloadCount "28"
#endif
#ifndef OutDir
  #define OutDir "..\..\artifacts\installer"
#endif

[Setup]
AppId={{A1C7F3B2-5E4D-4A8B-9C1E-0F2D3B4A5C6D}
AppName=WebView2 Lite Runtime
AppVerName=WebView2 Lite Runtime {#MyVersion}
AppVersion={#MyVersion}
AppPublisher=webview2-lite (unofficial)
DefaultDirName={commonpf32}\Microsoft\EdgeWebView
DefaultGroupName=WebView2 Lite
DisableDirPage=yes
DisableProgramGroupPage=yes
DisableWelcomePage=no
PrivilegesRequired=admin
ArchitecturesAllowed=x64compatible
Compression=lzma2/ultra64
SolidCompression=yes
LZMAUseSeparateProcess=yes
WizardStyle=modern
OutputDir={#OutDir}
OutputBaseFilename=WebView2Lite-Setup-{#MyVersion}-x64
UninstallDisplayName=WebView2 Lite Runtime {#MyVersion}
UninstallDisplayIcon={app}\Application\{#MyVersion}\msedgewebview2.exe
CloseApplications=no
RestartApplications=no
SetupLogging=yes
AllowNoIcons=yes
UsedUserAreasWarning=no

[Languages]
; 中文界面。译文取自 Inno Setup 官方仓库的社区版本（键数 296/296 与 Default.isl 完全一致，不会回落英文）。
; 想改回英文：把它换成 "compiler:Default.isl" 即可。
Name: "cn"; MessagesFile: "{#RepoRoot}\build\installer\lang\ChineseSimplified.isl"

[Files]
; 临时抽取的脚本必须排在**最前面**（官方文档原话）：
;   "When solid compression is enabled, be sure to list your temporary files at (or near) the top
;    of the [Files] section. In order to extract an arbitrary file in a solid-compressed
;    installation, Setup must first decompress all prior files ... substantial delay."
; 之前把它们排在 187 MB 载荷之后，向导点"下一步"要等十几秒就是这么来的。
; 现在既排在最前，又各自 solidbreak，双保险。
; 向导页阶段就要探测，但那时 {app} 还没铺下来 → 临时释放
Source: "{#RepoRoot}\tools\wv2probe.ps1"; DestDir: "{tmp}"; Flags: dontcopy solidbreak
; ssInstall 阶段要先"清掉官方运行时"，那时 {app} 也还没铺下来 → 同样临时释放
Source: "{#RepoRoot}\tools\wv2lite.ps1"; DestDir: "{tmp}"; Flags: dontcopy solidbreak
Source: "{#RepoRoot}\build\lib\*.ps1"; DestDir: "{tmp}\lib"; Flags: dontcopy
Source: "{#RepoRoot}\build\profiles\lite.json"; DestDir: "{tmp}\profiles"; Flags: dontcopy
; ---- 下面是真正落盘的文件 ----
Source: "{#PayloadDir}\*"; DestDir: "{app}\Application\{#MyVersion}"; Flags: ignoreversion recursesubdirs createallsubdirs; Check: NeedPayload
Source: "{#RepoRoot}\tools\wv2lite.ps1"; DestDir: "{app}\litesetup"; Flags: ignoreversion
Source: "{#RepoRoot}\tools\wv2probe.ps1"; DestDir: "{app}\litesetup"; Flags: ignoreversion
Source: "{#RepoRoot}\build\lib\*.ps1"; DestDir: "{app}\litesetup\lib"; Flags: ignoreversion
Source: "{#RepoRoot}\build\profiles\lite.json"; DestDir: "{app}\litesetup\profiles"; Flags: ignoreversion

; 卸载**不用** [UninstallRun]：Inno 无法检查它的退出码，会出现"有程序占用、文件没删净，
; 但界面照样报卸载完成"的假成功。改为在 InitializeUninstall 里自己 Exec 并读退出码，
; 失败时返回 False 中止卸载（文件与卸载项都保留，关掉宿主程序后可重试）。

[Code]
const
  MyVer = '{#MyVersion}';

var
  OptPage: TWizardPage;
  LblSummary, LblRunning, LblSvcHint, LblEdgeCoreHint, LblBlockHint, LblHardenHint: TNewStaticText;
  ChkClose, ChkEdgeCore, ChkBlockEdge, ChkHarden, ChkLink: TNewCheckBox;
  RdoDelete, RdoDisable, RdoKeep: TNewRadioButton;
  DetRunning, DetTasks, DetEdgeCore, DetHardened: Integer;
  DetEdge, DetLastHarden, DetLastEdgeCore, DetLastBlockEdge: Integer;
  DetHosts, DetServices, DetRegistered, DetInstalled, DetEdgeVer, DetLastMode, DetLastVersion,
  DetPortableRoot, DetPortableVer: String;
  RepairMode: Boolean;
  ProbeStarted, ProbeDone, PurgeRan, OptSynced, UpToDateOnly: Boolean;

{ ---------------- 小工具（必须定义在使用之前） ---------------- }
function Pick(const Cond: Boolean; const A, B: String): String;
begin
  if Cond then Result := A else Result := B;
end;

function Param(const Name, Def: String): String;
begin
  Result := ExpandConstant('{param:' + Name + '|' + Def + '}');
end;

function ParamBool(const Name: String; Def: Boolean): Boolean;
var
  S: String;
begin
  S := Lowercase(Param(Name, ''));
  if S = '' then Result := Def
  else Result := (S = '1') or (S = 'yes') or (S = 'true');
end;

function IntOr(const S: String; Def: Integer): Integer;
begin
  Result := Def;
  try
    if Trim(S) <> '' then Result := StrToInt(Trim(S));
  except
  end;
end;

function ParamFirst(const A, B, Def: String): String;
begin
  if Trim(A) <> '' then Result := A
  else if Trim(B) <> '' then Result := B
  else Result := Def;
end;

function NormalizeUpdate(const S, Def: String): String;
var
  L: String;
begin
  L := Lowercase(Trim(S));
  if (L = 'delete') or (L = 'disable') or (L = 'keep') or (L = 'none') then Result := L
  else Result := Def;
end;

{ 更新服务处理方式：/UPDATE= > /OPTIMIZE= > 上次选择 > 默认（有原版 Edge 用 disable，否则 delete） }
function EffectiveOptMode: String;
var
  raw, def: String;
begin
  if DetEdge = 1 then def := 'disable' else def := 'delete';
  raw := ParamFirst(Param('UPDATE', ''), Param('OPTIMIZE', ''), DetLastMode);
  if Trim(raw) = '' then raw := def;
  Result := NormalizeUpdate(raw, def);
end;

{ 目录 ACL 硬化：显式开关 > 上次选择 > 默认（没有原版 Edge 才硬化） }
function EffectiveHarden: Boolean;
var
  raw: String;
begin
  raw := Trim(Param('HARDEN', ''));
  if raw <> '' then Result := ParamBool('HARDEN', True)
  else if DetLastHarden >= 0 then Result := (DetLastHarden = 1)
  else Result := (DetEdge = 0);
end;

{ EdgeCore：/EDGECORE=1|0|auto|skip > 上次选择 > auto；原版 Edge 还在时一律保留 }
function EffectiveEdgeCore: String;
var
  raw: String;
begin
  raw := Lowercase(Trim(Param('EDGECORE', '')));
  if (raw = '1') or (raw = 'auto') then Result := 'auto'
  else if (raw = '0') or (raw = 'skip') then Result := 'skip'
  else if DetLastEdgeCore >= 0 then
  begin
    if DetLastEdgeCore = 1 then Result := 'auto' else Result := 'skip';
  end
  else Result := 'auto';
  if DetEdge = 1 then Result := 'skip';
end;

{ 探测/结果侧信道统一用 INI：Inno 自带 GetIniString，无需自己解析行 }
{ 已经装好（关键文件齐）就不再用载荷覆盖：覆盖会把硬链接冲成副本，
  还会逼出一次"删目录重建"，正在用运行时的程序会被打断。
  注意这里不认 .linked 标记：文件缺了就要重铺，这样损坏的安装能自愈 }
function NeedPayload: Boolean;
var
  Base: String;
begin
  { /FORCE 就是"我要重铺一遍"，别拦它 }
  if ParamBool('FORCE', False) then begin Result := True; Exit; end;
  Base := ExpandConstant('{app}\Application\{#MyVersion}');
  Result := not (
    FileExists(Base + '\msedge.dll') and
    FileExists(Base + '\msedgewebview2.exe') and
    FileExists(Base + '\resources.pak') and
    FileExists(Base + '\' + '{#MyVersion}' + '.manifest') and
    FileExists(Base + '\EBWebView\x64\EmbeddedBrowserWebView.dll') and
    FileExists(Base + '\Locales\zh-TW.pak')
  );
end;

function ProbeVal(const Key, Def: String): String;
begin
  Result := GetIniString('probe', Key, Def, ExpandConstant('{tmp}\wv2probe.ini'));
end;

function ResultVal(const Key, Def: String): String;
begin
  Result := GetIniString('result', Key, Def, ExpandConstant('{tmp}\wv2install.ini'));
end;
{ Wizard timing log: %ProgramData%\webview2-lite\logs\wizard-timing.log
  Messages are ASCII on purpose: SaveStringToFile writes ANSI(GBK), ASCII keeps it encoding-free. }
procedure TimingLog(const Msg: String);
var
  Path: String;
begin
  Path := ExpandFileName(ExpandConstant('{commonappdata}')) + '\webview2-lite\logs\wizard-timing.log';
  ForceDirectories(ExtractFileDir(Path));
  SaveStringToFile(Path, GetDateTimeString('hh:nn:ss', '-', ':') + '  ' + Msg + #13#10, True);
end;

{ 装文件之前先把机器上"官方"的 WebView2 清掉：
  官方卸载器会删共享的 Application 目录，跑在我们铺文件之后会把刚铺的东西一起带走 }
procedure RunPurgeOfficial;
var
  Tmp, Params, OutIni: String;
  Code, I: Integer;
  Libs: TArrayOfString;
begin
  if PurgeRan then Exit;
  PurgeRan := True;
  if not ParamBool('PURGE', True) then
  begin
    TimingLog('purge: skipped (/PURGE=0)');
    Exit;
  end;

  Tmp := ExpandConstant('{tmp}');
  OutIni := Tmp + '\wv2purge.ini';
  DeleteFile(OutIni);
  try
    ExtractTemporaryFile('wv2lite.ps1');
    Libs := ['Common.ps1', 'Payload.ps1', 'Guard.ps1', 'Optimize.ps1', 'Install.ps1', 'Link.ps1'];
    for I := 0 to GetArrayLength(Libs) - 1 do ExtractTemporaryFile(Libs[I]);
    ExtractTemporaryFile('lite.json');
  except
    TimingLog('purge: staging failed, skipped');
    Exit;
  end;

  Params := '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + Tmp + '\wv2lite.ps1"' +
            ' -Action Purge -LibDir "' + Tmp + '" -SimpleOut "' + OutIni + '" -Quiet';
  if Exec('powershell.exe', Params, '', SW_HIDE, ewWaitUntilTerminated, Code) then
    TimingLog('purge: exit=' + IntToStr(Code) + ' result=' +
              GetIniString('result', 'purged', '?', OutIni) + ' method=' +
              GetIniString('result', 'method', '?', OutIni))
  else
    TimingLog('purge: failed to launch powershell');
end;


{ ---------------- 向导页阶段探测 ---------------- }
{ 后台启动探测：不在界面线程里等 PowerShell 跑完 }
procedure StartProbe;
var
  TmpPs, TmpOut, Params: String;
  Code: Integer;
begin
  if ProbeStarted then Exit;
  ProbeStarted := True;
  TimingLog('probe: extract begin');
  try
    ExtractTemporaryFile('wv2probe.ps1');
  except
    TimingLog('probe: extract FAILED');
    Exit;
  end;
  TimingLog('probe: extract done, launching powershell');
  TmpPs := ExpandConstant('{tmp}\wv2probe.ps1');
  TmpOut := ExpandConstant('{tmp}\wv2probe.ini');
  DeleteFile(TmpOut);
  Params := '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + TmpPs + '" -Out "' + TmpOut + '"';
  Exec('powershell.exe', Params, '', SW_HIDE, ewNoWait, Code);
end;

function ProbeFileReady: Boolean;
var
  F: String;
begin
  F := ExpandConstant('{tmp}\wv2probe.ini');
  { Inno 没有 FileSize；用"能不能读到 running 键"判断探测是否已落盘 }
  Result := FileExists(F) and (GetIniString('probe', 'running', '', F) <> '');
end;

{ 解析探测结果（原 RunProbe 的后半段） }
procedure LoadProbeResult;
begin
  if ProbeDone then Exit;
  ProbeDone := True;
  DetRunning := IntOr(ProbeVal('running', '0'), 0);
  DetHosts := ProbeVal('hosts', '');
  DetServices := ProbeVal('services', '');
  DetTasks := IntOr(ProbeVal('tasks', '0'), 0);
  DetEdgeCore := IntOr(ProbeVal('edgecore', '0'), 0);
  DetHardened := IntOr(ProbeVal('hardened', '0'), 0);
  DetRegistered := ProbeVal('registered', '');
  DetInstalled := ProbeVal('installed', '');
  DetEdge := IntOr(ProbeVal('edge', '0'), 0);
  DetEdgeVer := ProbeVal('edgever', '');
  DetLastMode := ProbeVal('lastmode', '');
  DetLastVersion := ProbeVal('lastversion', '');
  DetPortableRoot := ProbeVal('portableroot', '');
  DetPortableVer := ProbeVal('portablever', '');
  DetLastHarden := IntOr(ProbeVal('lastharden', '-1'), -1);
  DetLastEdgeCore := IntOr(ProbeVal('lastedgecore', '-1'), -1);
  DetLastBlockEdge := IntOr(ProbeVal('lastblockedge', '-1'), -1);
end;

{ ---------------- 结果落盘（/RESULT= 指定） ---------------- }
{ JSON 字符串转义：契约要求 /RESULT= 也是 JSON，不能直接拼键值对 }
function JsonEsc(const S: String): String;
var
  I: Integer;
  C: Char;
begin
  Result := '';
  for I := 1 to Length(S) do
  begin
    C := S[I];
    if (C = '"') or (C = '\') then Result := Result + '\' + C
    else if C = #13 then Result := Result + '\r'
    else if C = #10 then Result := Result + '\n'
    else if C = #9 then Result := Result + '\t'
    else if Ord(C) < 32 then Result := Result + ' '
    { SaveStringToFile 按系统 ANSI(GBK) 落盘（本机实测：中文写成 d6d0cec4），
      所以非 ASCII 一律转成 \uXXXX：既保证 JSON 合法，也不依赖文件编码 }
    else if Ord(C) > 126 then Result := Result + '\u' + Format('%.4x', [Ord(C)])
    else Result := Result + C;
  end;
end;

procedure WriteResultKV(const Status, Reason: String);
var
  Path: String;
  Json: String;
begin
  Path := Param('RESULT', '');
  if Path = '' then Exit;
  Json := '{"schemaVersion":1' +
          ',"tool":"webview2-lite"' +
          ',"action":"install"' +
          ',"status":"' + JsonEsc(Status) + '"' +
          ',"reason":"' + JsonEsc(Reason) + '"' +
          ',"version":"' + JsonEsc(MyVer) + '"' +
          ',"previousVersion":"' + JsonEsc(DetInstalled) + '"' +
          ',"finishedAt":"' + GetDateTimeString('yyyy-mm-dd hh:nn:ss', '-', ':') + '"}' + #13#10;
  ForceDirectories(ExtractFileDir(Path));
  SaveStringToFile(Path, Json, False);
end;

{ ---------------- 优化选项页 ---------------- }
procedure CreateOptPage;
var
  Y, LH, HH: Integer;
begin
  LH := ScaleY(19);   { 一行控件高 }
  HH := ScaleY(17);   { 一行提示文字高 }
  OptPage := CreateCustomPage(wpSelectDir, '优化选项', '按需勾选；改动都会写入撤销记录，日后可还原');

  Y := 0;
  LblSummary := TNewStaticText.Create(OptPage);
  with LblSummary do
  begin
    Parent := OptPage.Surface;
    Left := 0; Top := Y; Width := OptPage.SurfaceWidth; AutoSize := False; Height := ScaleY(32);
    Caption := '将安装 WebView2 ' + MyVer + '（{#PayloadCount} 个文件 / {#PayloadMB} MiB）；当前已装：' +
               Pick(DetInstalled = '', '无', DetInstalled) +
               Pick(DetEdge = 1, '；检测到原版 Edge，默认改为"只禁用"并保留 EdgeCore', '') +
               Pick(RepairMode, '；上次安装未完整收尾，本次将补做封堵与旧版本清理', '');
    WordWrap := True;
  end;
  Y := Y + ScaleY(34);

  LblRunning := TNewStaticText.Create(OptPage);
  with LblRunning do
  begin
    Parent := OptPage.Surface;
    Left := 0; Top := Y; Width := OptPage.SurfaceWidth; AutoSize := False; Height := ScaleY(28);
    if DetRunning > 0 then
      Caption := '正在使用 WebView2 的程序：' + DetHosts + '（' + IntToStr(DetRunning) + ' 个进程）'
    else
      Caption := '未检测到正在使用 WebView2 的程序';
    WordWrap := True;
  end;
  Y := Y + ScaleY(32);

  ChkClose := TNewCheckBox.Create(OptPage);
  with ChkClose do
  begin
    Parent := OptPage.Surface;
    Left := 0; Top := Y; Width := OptPage.SurfaceWidth; Height := LH;
    Caption := '安装前自动关闭这些程序（窗口会消失）';
    Checked := DetRunning > 0;
    Visible := DetRunning > 0;
  end;
  if DetRunning > 0 then Y := Y + ScaleY(22);

  LblSvcHint := TNewStaticText.Create(OptPage);
  with LblSvcHint do
  begin
    Parent := OptPage.Surface;
    Left := 0; Top := Y; Width := OptPage.SurfaceWidth; Height := LH;
    Caption := 'Edge 更新服务和计划任务（删除＝连 EdgeUpdate 目录一起清掉）';
    Font.Style := [fsBold];
  end;
  Y := Y + ScaleY(22);

  RdoDelete := TNewRadioButton.Create(OptPage);
  with RdoDelete do
  begin
    Parent := OptPage.Surface;
    Left := ScaleX(14); Top := Y; Width := ScaleX(120); Height := LH; Caption := '删除（推荐）';
  end;
  RdoDisable := TNewRadioButton.Create(OptPage);
  with RdoDisable do
  begin
    Parent := OptPage.Surface;
    Left := ScaleX(150); Top := Y; Width := ScaleX(96); Height := LH; Caption := '只禁用';
  end;
  RdoKeep := TNewRadioButton.Create(OptPage);
  with RdoKeep do
  begin
    Parent := OptPage.Surface;
    Left := ScaleX(262); Top := Y; Width := ScaleX(80); Height := LH; Caption := '不动';
  end;
  Y := Y + ScaleY(21);


  ChkEdgeCore := TNewCheckBox.Create(OptPage);
  with ChkEdgeCore do
  begin
    Parent := OptPage.Surface;
    Left := 0; Top := Y; Width := OptPage.SurfaceWidth; Height := LH;
    Caption := '删除 EdgeCore 文件夹';
    Checked := (EffectiveEdgeCore = 'auto') and (DetEdgeCore = 1);
    Enabled := (DetEdgeCore = 1) and (DetEdge = 0);
  end;
  Y := Y + ScaleY(19);

  LblEdgeCoreHint := TNewStaticText.Create(OptPage);
  with LblEdgeCoreHint do
  begin
    Parent := OptPage.Surface;
    Left := ScaleX(14); Top := Y; Width := OptPage.SurfaceWidth - ScaleX(14); Height := HH;
    if DetEdge = 1 then Caption := '检测到原版 Edge（' + DetEdgeVer + '），EdgeCore 保留不动'
    else if DetEdgeCore = 1 then Caption := '删除系统 Edge 遗留的 EdgeCore 目录'
    else Caption := '这台电脑上没有 EdgeCore 文件夹，不用删';
    Font.Color := clGray;
  end;
  Y := Y + ScaleY(21);

  ChkBlockEdge := TNewCheckBox.Create(OptPage);
  with ChkBlockEdge do
  begin
    Parent := OptPage.Surface;
    Left := 0; Top := Y; Width := OptPage.SurfaceWidth; Height := LH;
    Caption := '阻止 Edge 被重新安装（推荐）';
    Checked := ParamBool('BLOCKEDGE', DetLastBlockEdge <> 0);
  end;
  Y := Y + ScaleY(19);

  LblBlockHint := TNewStaticText.Create(OptPage);
  with LblBlockHint do
  begin
    Parent := OptPage.Surface;
    Left := ScaleX(14); Top := Y; Width := OptPage.SurfaceWidth - ScaleX(14); Height := HH;
    Caption := '防止系统更新把 Microsoft Edge 装回来';
    Font.Color := clGray;
  end;
  Y := Y + ScaleY(21);

  ChkHarden := TNewCheckBox.Create(OptPage);
  with ChkHarden do
  begin
    Parent := OptPage.Surface;
    Left := 0; Top := Y; Width := OptPage.SurfaceWidth; Height := LH;
    Caption := '目录 ACL 硬化（强力封堵，推荐）';
    Checked := ParamBool('HARDEN', EffectiveHarden);
  end;
  Y := Y + ScaleY(19);

  LblHardenHint := TNewStaticText.Create(OptPage);
  with LblHardenHint do
  begin
    Parent := OptPage.Surface;
    Left := ScaleX(14); Top := Y; Width := OptPage.SurfaceWidth - ScaleX(14); Height := ScaleY(28);
    Caption := '清空 EdgeUpdate 目录并禁止 Everyone 写入/执行，阻止更新器重新落地';
    Font.Color := clGray;
    WordWrap := True;
  end;

  Y := Y + ScaleY(23);
  ChkLink := TNewCheckBox.Create(OptPage);
  with ChkLink do
  begin
    Parent := OptPage.Surface;
    Left := 0; Top := Y; Width := OptPage.SurfaceWidth; Height := LH;
    Caption := '检测到同版本便携 Edge 时改用硬链接（省约 504 MiB）';
    Checked := True;
    Enabled := (DetPortableVer = MyVer);
    Visible := (DetPortableVer = MyVer);
  end;

  case EffectiveOptMode of
    'disable': RdoDisable.Checked := True;
    'keep', 'none': RdoKeep.Checked := True;
  else
    RdoDelete.Checked := True;
  end;
end;

procedure EnsureProbe;
var
  I: Integer;
begin
  if ProbeDone then Exit;
  StartProbe;
  { 欢迎页已经在后台跑探测，这里通常立刻就有结果；真的没跑完最多等 3 秒
    （Inno 脚本没有消息泵，等太久界面会短暂无响应，所以上限压到 3 秒） }
  for I := 1 to 30 do
  begin
    if ProbeFileReady then Break;
    Sleep(100);
  end;
  if ProbeFileReady then
  begin
    LoadProbeResult;
    TimingLog('probe: ready after ' + IntToStr(I) + ' x100ms, probe self-reported ' + ProbeVal('elapsedMs', '?') + ' ms');
  end
  else
  begin
    ProbeDone := True;   { 探测失败也要能装：走默认值 }
    TimingLog('probe: TIMEOUT (>3s), continue with defaults');
  end;
end;

{ 探测完成后填页面文案与勾选状态：窗口先用中性文案显示，避免启动时干等探测 }
procedure RefreshOptPage;
begin
  LblSummary.Caption := '将安装 WebView2 ' + MyVer + '（{#PayloadCount} 个文件 / {#PayloadMB} MiB）；当前已装：' +
    Pick(DetInstalled = '', '无', DetInstalled) +
    Pick(DetEdge = 1, '；检测到原版 Edge，默认改为"只禁用"并保留 EdgeCore', '') +
    Pick(RepairMode, '；上次安装未完整收尾，本次将补做封堵与旧版本清理', '');
  if DetRunning > 0 then
    LblRunning.Caption := '正在使用 WebView2 的程序：' + DetHosts + '（' + IntToStr(DetRunning) + ' 个进程）'
  else
    LblRunning.Caption := '未检测到正在使用 WebView2 的程序';
  ChkClose.Visible := DetRunning > 0;
  ChkEdgeCore.Enabled := (DetEdgeCore = 1) and (DetEdge = 0);
  if DetEdge = 1 then
    LblEdgeCoreHint.Caption := '检测到原版 Edge（' + DetEdgeVer + '），EdgeCore 保留不动'
  else if DetEdgeCore = 1 then
    LblEdgeCoreHint.Caption := '删除系统 Edge 遗留的 EdgeCore 目录'
  else
    LblEdgeCoreHint.Caption := '这台电脑上没有 EdgeCore 文件夹，不用删';
  { 只有探测到"同版本便携 Edge"时才提供联动选项 }
  ChkLink.Visible := (DetPortableVer = MyVer);
  ChkLink.Enabled := (DetPortableVer = MyVer);

  { 控件的"选中状态"只在首次刷新（探测结果刚出来）时初始化一次：
    之后用户可能手动改过，点"上一步→下一步"回来不能再覆盖回去 }
  if not OptSynced then
  begin
    OptSynced := True;
    ChkClose.Checked := DetRunning > 0;
    ChkEdgeCore.Checked := (EffectiveEdgeCore = 'auto') and (DetEdgeCore = 1);
    ChkBlockEdge.Checked := ParamBool('BLOCKEDGE', DetLastBlockEdge <> 0);
    ChkHarden.Checked := ParamBool('HARDEN', EffectiveHarden);
    ChkLink.Checked := (DetPortableVer = MyVer);
    case EffectiveOptMode of
      'disable': RdoDisable.Checked := True;
      'keep', 'none': RdoKeep.Checked := True;
    else
      RdoDelete.Checked := True;
    end;
  end;
end;

procedure InitializeWizard;
begin
  CreateOptPage;
end;

procedure CurPageChanged(CurPageID: Integer);
begin
  { 一到欢迎页就在后台起探测（用户读说明的这几秒足够跑完），点"下一步"时基本不再等 }
  if CurPageID = wpWelcome then StartProbe;
  if (OptPage <> nil) and (CurPageID = OptPage.ID) then
  begin
    EnsureProbe;
    { 只有"同版本 且 上次完整收尾"才算已是最新；上次半途失败就走维护流程 }
    UpToDateOnly := (DetInstalled = MyVer) and (DetLastVersion = MyVer) and (not ParamBool('FORCE', False));
    RepairMode := (DetInstalled = MyVer) and (DetLastVersion <> MyVer);
    RefreshOptPage;
  end;
end;

function NextButtonClick(CurPageID: Integer): Boolean;
begin
  Result := True;
  if CurPageID = wpWelcome then
  begin
    EnsureProbe;
    UpToDateOnly := (DetInstalled = MyVer) and (DetLastVersion = MyVer) and (not ParamBool('FORCE', False));
    RepairMode := (DetInstalled = MyVer) and (DetLastVersion <> MyVer);
    if UpToDateOnly then
    begin
      if WizardSilent then
      begin
        WriteResultKV('up-to-date', 'same-version');
        Abort;
      end;
      MsgBox('已经安装 WebView2 ' + MyVer + '（与本次相同），无需重复安装。' + #13#10#13#10 +
             '如需覆盖安装，请以 /FORCE 启动安装程序。', mbInformation, MB_OK);
      Result := False;
      Exit;
    end;
    if RepairMode then
      MsgBox('检测到上次安装未完整收尾（封堵或旧版本清理没做完），本次将补做。', mbInformation, MB_OK);
  end;
  if (OptPage <> nil) and (CurPageID = OptPage.ID) then
  begin
    if (DetRunning > 0) and (not ChkClose.Checked) and (not ParamBool('ALLOWRUNNING', False)) then
    begin
      MsgBox('还有 ' + IntToStr(DetRunning) + ' 个 WebView2 进程在运行：' + DetHosts + #13#10#13#10 +
             '请先关闭这些程序，或勾选「安装前自动关闭这些程序」。', mbError, MB_OK);
      Result := False;
      Exit;
    end;
  end;
end;

function SelectedOptMode: String;
begin
  if (RdoDisable <> nil) and RdoDisable.Checked then Result := 'disable'
  else if (RdoKeep <> nil) and RdoKeep.Checked then Result := 'keep'
  else Result := 'delete';
end;

function BuildInstallParams: String;
var
  OptMode, EdgeCoreMode: String;
begin
  OptMode := EffectiveOptMode;
  { 静默模式没有页面交互：控件默认值是"探测前"算出来的，直接看开关才正确 }
  if (not WizardSilent) and (RdoDelete <> nil) then OptMode := SelectedOptMode;

  { 显式 /OPTIMIZE=none（或 /UPDATE=none）不能被单选框吞成 keep }
  if (Lowercase(Trim(Param('OPTIMIZE', ''))) = 'none') or (Lowercase(Trim(Param('UPDATE', ''))) = 'none') then
    OptMode := 'none';

  EdgeCoreMode := EffectiveEdgeCore;
  { 静默模式没有页面交互：控件在 CreateOptPage 时用的是"探测前"的默认值，
    这里必须按开关与实测定，否则 /EDGECORE=1 会被静默忽略。 }
  if (not WizardSilent) and (ChkEdgeCore <> nil) then
  begin
    if ChkEdgeCore.Checked then EdgeCoreMode := 'auto' else EdgeCoreMode := 'skip';
  end;

  Result := '-NoProfile -ExecutionPolicy Bypass -File "' + ExpandConstant('{app}\litesetup\wv2lite.ps1') + '"'
    + ' -Action Install -AlreadyPlaced -Version "' + MyVer + '"'
    + ' -Optimize ' + OptMode
    + ' -EdgeCore ' + EdgeCoreMode
    + ' -KeepOld ' + Param('KEEPOLD', '1')
    + ' -Result "' + ExpandConstant('{tmp}\wv2install-result.json') + '"'
    + ' -SimpleOut "' + ExpandConstant('{tmp}\wv2install.ini') + '"'
    + ' -Quiet';

  if WizardSilent then
  begin
    if ParamBool('BLOCKEDGE', DetLastBlockEdge <> 0) then Result := Result + ' -BlockEdge';
    if ParamBool('HARDEN', EffectiveHarden) then Result := Result + ' -Harden';
  end
  else
  begin
    if (ChkBlockEdge <> nil) and ChkBlockEdge.Checked then Result := Result + ' -BlockEdge';
    if (ChkHarden <> nil) and ChkHarden.Checked then Result := Result + ' -Harden';
  end;

  if ParamBool('NOPROGRAMDATA', False) then
    Result := Result + ' -NoProgramData';

  { 显式传入的 /CLOSE、/FORCECLOSE 不受探测时机影响（铺文件期间可能才刚启动程序） }
  if ParamBool('FORCECLOSE', False) then
    Result := Result + ' -Close -ForceClose'
  else if ParamBool('CLOSE', False) then
    Result := Result + ' -Close'
  else if (DetRunning > 0) and (ChkClose <> nil) and ChkClose.Checked then
    Result := Result + ' -Close -ForceClose';

  { 联动：非静默看勾选，静默看 /LINK=off }
  if WizardSilent then
  begin
    if Lowercase(Trim(Param('LINK', 'auto'))) = 'off' then Result := Result + ' -Link off'
    else Result := Result + ' -Link auto';
  end
  else
  begin
    if (ChkLink <> nil) and ChkLink.Visible and ChkLink.Checked then Result := Result + ' -Link auto'
    else Result := Result + ' -Link off';
  end;

  if ParamBool('ALLOWRUNNING', False) then Result := Result + ' -AllowRunning';
  if ParamBool('FORCE', False) then Result := Result + ' -Force';
end;

procedure CurStepChanged(CurStep: TSetupStep);
var
  Code: Integer;
  Params, Status, Reason, ResultPath: String;
begin
  { 静默模式不会走 NextButtonClick，这里补一次探测与"已是最新"判断（在复制文件之前） }
  if CurStep = ssInstall then
  begin
    { 必须先清官方、再铺文件（顺序反了会被官方卸载器连坐） }
    RunPurgeOfficial;
    EnsureProbe;
    if WizardSilent then
    begin
      UpToDateOnly := (DetInstalled = MyVer) and (DetLastVersion = MyVer) and (not ParamBool('FORCE', False));
      RepairMode := (DetInstalled = MyVer) and (DetLastVersion <> MyVer);
      if UpToDateOnly then
      begin
        WriteResultKV('up-to-date', 'same-version');
        Abort;
      end;
    end;
  end;

  if CurStep <> ssPostInstall then Exit;

  Params := BuildInstallParams;
  Log('运行安装步骤：' + Params);
  Exec('powershell.exe', Params, '', SW_HIDE, ewWaitUntilTerminated, Code);
  Log('安装步骤返回码：' + IntToStr(Code));

  Status := ResultVal('status', '');
  Reason := ResultVal('reason', '');

  ResultPath := Param('RESULT', '');
  if ResultPath <> '' then
  begin
    { 父目录不存在时 CopyFile 会静默失败，结果 JSON 就没了 }
    ForceDirectories(ExtractFileDir(ResultPath));
    if FileExists(ExpandConstant('{tmp}\wv2install-result.json')) then
      CopyFile(ExpandConstant('{tmp}\wv2install-result.json'), ResultPath, False)
    else
      WriteResultKV(Pick(Status = '', 'failed', Status), Pick(Reason = '', 'no-output', Reason));
  end;

  { 空状态 = 脚本根本没跑起来（典型：Windows PowerShell 5.1 解析失败）——必须报错，
    以前这里只判 "非空且不是 ok"，结果脚本崩了安装器还当成功。 }
  if (Status <> 'ok') and (Status <> 'up-to-date') then
  begin
    if not WizardSilent then
      MsgBox('运行时文件已复制，但注册/优化步骤未成功。' + #13#10#13#10 +
             'status=' + Pick(Status = '', '<脚本未返回状态>', Status) + #13#10 +
             'exit=' + IntToStr(Code) + '  reason=' + Pick(Reason = '', '-', Reason) + #13#10#13#10 +
             '常见原因：脚本解析失败（UTF-8 BOM）、权限不足，或仍有程序占用 WebView2。' + #13#10 +
             '可用 litesetup\wv2lite.ps1 -Action Status 查看详情，日志在 %ProgramData%\webview2-lite\logs。',
             mbError, MB_OK);
    RaiseException('webview2-lite 安装步骤失败：status=' + Status + ' exit=' + IntToStr(Code));
  end;
end;

{ ================= 卸载：选项 + 退出码校验 ================= }
{ 卸载选项：默认"关闭占用程序"；另两项默认不勾（涉及保留封堵与删缓存，都要用户明确同意）。 }
var
  UnOptsClose, UnOptsKeepBlocking, UnOptsCache: Boolean;
  UnOptsAsked: Boolean;

function AskUninstallOptions: Boolean;
var
  F: TForm;
  L1, L2: TNewStaticText;
  C1, C2, C3: TNewCheckBox;
  B1, B2: TNewButton;
begin
  UnOptsAsked := True;
  F := TForm.Create(nil);
  try
    F.Caption := '卸载选项';
    F.BorderStyle := bsDialog;
    F.Position := poScreenCenter;
    F.ClientWidth := ScaleX(430);
    F.ClientHeight := ScaleY(206);

    L1 := TNewStaticText.Create(F);
    L1.Parent := F;
    L1.Left := ScaleX(14); L1.Top := ScaleY(12); L1.Width := ScaleX(400); L1.Height := ScaleY(34);
    L1.AutoSize := False; L1.WordWrap := True;
    L1.Caption := '将删除 WebView2 Lite 的运行时文件与注册项。以下选项可选：';

    C1 := TNewCheckBox.Create(F);
    C1.Parent := F;
    C1.Left := ScaleX(14); C1.Top := ScaleY(52); C1.Width := ScaleX(400); C1.Height := ScaleY(20);
    C1.Caption := '卸载前关闭正在使用 WebView2 的程序（窗口会消失）';
    C1.Checked := True;

    C2 := TNewCheckBox.Create(F);
    C2.Parent := F;
    C2.Left := ScaleX(14); C2.Top := ScaleY(84); C2.Width := ScaleX(400); C2.Height := ScaleY(20);
    C2.Caption := '保留封堵设置（卸载后不让 Edge / WebView2 自动装回来）';

    C3 := TNewCheckBox.Create(F);
    C3.Parent := F;
    C3.Left := ScaleX(14); C3.Top := ScaleY(116); C3.Width := ScaleX(400); C3.Height := ScaleY(20);
    C3.Caption := '同时清理各应用的 WebView2 缓存';

    L2 := TNewStaticText.Create(F);
    L2.Parent := F;
    L2.Left := ScaleX(32); L2.Top := ScaleY(138); L2.Width := ScaleX(382); L2.Height := ScaleY(32);
    L2.AutoSize := False; L2.WordWrap := True;
    L2.Font.Color := clGray;
    L2.Caption := '只删 Cache / Code Cache / GPUCache / ShaderCache 等可再生缓存；' +
                  '登录态、Cookie、本地数据库（Local Storage、IndexedDB、Network）一律不动。';

    B1 := TNewButton.Create(F);
    B1.Parent := F;
    B1.Caption := '开始卸载';
    B1.ModalResult := mrOk;
    B1.Width := ScaleX(100); B1.Height := ScaleY(26);
    B1.Left := F.ClientWidth - ScaleX(220); B1.Top := F.ClientHeight - ScaleY(40);

    B2 := TNewButton.Create(F);
    B2.Parent := F;
    B2.Caption := '取消';
    B2.ModalResult := mrCancel;
    B2.Width := ScaleX(100); B2.Height := ScaleY(26);
    B2.Left := F.ClientWidth - ScaleX(112); B2.Top := F.ClientHeight - ScaleY(40);

    Result := (F.ShowModal = mrOk);
    if Result then
    begin
      UnOptsClose := C1.Checked;
      UnOptsKeepBlocking := C2.Checked;
      UnOptsCache := C3.Checked;
    end;
  finally
    F.Free;
  end;
end;

function InitializeUninstall(): Boolean;
var
  Cmd, Ps1, OutIni, ResJson, Target, Msg: String;
  Code: Integer;
begin
  Result := True;

  Ps1 := ExpandConstant('{app}\litesetup\wv2lite.ps1');
  if not FileExists(Ps1) then
  begin
    { 老版本装的可能没有脚本：退回交给 Inno 自己删文件，不要挡住卸载 }
    Log('卸载：找不到 wv2lite.ps1，按默认方式卸载');
    Exit;
  end;

  { 默认值：关闭占用=是；保留封堵=否；清缓存=否。静默卸载只认开关。 }
  UnOptsClose := ParamBool('CLOSE', True);
  UnOptsKeepBlocking := ParamBool('KEEPBLOCKING', False);
  UnOptsCache := ParamBool('CLEANHOSTCACHE', False);
  UnOptsAsked := False;

  if not UninstallSilent then
  begin
    if not AskUninstallOptions then
    begin
      Result := False;   { 取消：整个卸载不执行 }
      Exit;
    end;
  end
  else
    UnOptsAsked := True;

  OutIni := ExpandConstant('{tmp}\wv2uninstall.ini');
  ResJson := ExpandConstant('{tmp}\wv2uninstall-result.json');
  DeleteFile(OutIni);
  DeleteFile(ResJson);

  Cmd := '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + Ps1 + '"' +
         ' -Action Uninstall -Result "' + ResJson + '" -SimpleOut "' + OutIni + '" -Quiet';
  if UnOptsClose then Cmd := Cmd + ' -Close -ForceClose';
  if UnOptsKeepBlocking then Cmd := Cmd + ' -KeepBlocking';
  if UnOptsCache then Cmd := Cmd + ' -CleanHostCache';

  Log('卸载命令：' + Cmd);
  if not Exec('powershell.exe', Cmd, '', SW_HIDE, ewWaitUntilTerminated, Code) then
  begin
    MsgBox('无法启动卸载脚本，卸载已取消。' + #13#10#13#10 +
           '可手工执行：' + Ps1 + ' -Action Uninstall', mbError, MB_OK);
    Result := False;
    Exit;
  end;
  Log('卸载脚本退出码：' + IntToStr(Code));

  { 把结果 JSON 复制到 /RESULT= 指定的位置（与安装侧契约一致） }
  Target := Param('RESULT', '');
  if (Target <> '') and FileExists(ResJson) then
  begin
    ForceDirectories(ExtractFileDir(Target));
    CopyFile(ResJson, Target, False);
  end;

  if Code <> 0 then
  begin
    if Code = 42 then
      Msg := '卸载没有完成：部分文件仍被占用，未能删除。'
    else if Code = 41 then
      Msg := '卸载没有完成：仍有程序在使用 WebView2。'
    else if Code = 40 then
      Msg := '卸载没有完成：需要管理员权限。'
    else
      Msg := '卸载没有完成（脚本退出码 ' + IntToStr(Code) + '）。';
    Msg := Msg + #13#10#13#10 +
           '已中止卸载：卸载项保留，关掉相关程序后可重新卸载。' + #13#10 +
           '日志：%ProgramData%\webview2-lite\logs';
    MsgBox(Msg, mbError, MB_OK);
    Result := False;   { Inno 文档：InitializeUninstall 返回 False 即中止卸载 }
  end;
end;
