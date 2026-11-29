# webview2-lite

把一个 **Edge 官方载荷**里的 29 个文件取出来，做成 **WebView2 精简运行时**的安装包 —— 也就是 pc528「WebView2 Lite」那套东西的自建版，版本自己跟，不用等作者。

实测依据：作者那份 WebView2 Lite（158.0.4370.33）的 29 个文件，与本仓库从 Edge 便携包取出的 29 个文件 **SHA256 逐一相等**（29/29）。所以这不是"仿制"，是同一份二进制的重新打包。

## 它做什么

- 从 Edge 便携 zip（或已解开的版本目录）里按 `build/profiles/lite.json` 挑出 29 个文件，铺成 `Application\<ver>\` 运行时目录；
- 编译成单个安装包 `WebView2Lite-Setup-<ver>-x64.exe`（Inno Setup，LZMA2，约 187 MB）；
- 安装时：检测正在使用 WebView2 的程序 → 让你决定关不关 → 可选"优化项"（更新服务/计划任务、EdgeCore、阻止 Edge 装回、目录 ACL 硬化）；
- 写入 Evergreen 检测所需的注册表（`EdgeUpdate\Clients\{F3017226-…}`），任何用 WebView2 的程序都能识别；
- 静默/带结果 JSON 运行，供 Edge 便携面板或脚本调用（见 [`docs/集成契约.md`](docs/集成契约.md)）。

## 它不做什么

- 不修改任何微软二进制（取出的文件与官方载荷逐字节一致）；
- 不打包安装器的向导图/许可页这类外壳；
- 不替微软发行 WebView2；这是自用复刻，公开使用风险自负。

## 用法

```powershell
# 1) 出载荷目录（不装任何东西）
.\build\build.ps1 -Action BuildOnly -SourcePath E:\IDM\edge-stable-portable-x64_158.0.4370.33_v1.0.8.zip -WithHash

# 2) 校验与已安装版本是否一致（29/29）
.\build\build.ps1 -Action Verify -Version 158.0.4370.33 -CompareWith "C:\Program Files (x86)\Microsoft\EdgeWebView\Application\158.0.4370.33"

# 3) 编译安装包（需要 ISCC.exe，可用 -IsccPath 指定）
.\build\build.ps1 -Action Build -SourcePath <zip> -WithHash

# 4) 本机状态 / 安装 / 卸载（需要管理员的那几步会提示）
.\tools\wv2lite.ps1 -Action Status
.\tools\wv2lite.ps1 -Action Install -StageDir artifacts\158.0.4370.33\WebView2Lite-158.0.4370.33-x64 -Version 158.0.4370.33 -Optimize delete -Harden -BlockEdge
.\tools\wv2lite.ps1 -Action Uninstall -Close
```

安装包本身：

```
WebView2Lite-Setup-<ver>-x64.exe                 # 双击 → 向导（运行检查 + 优化选项）
WebView2Lite-Setup-<ver>-x64.exe /VERYSILENT /RESULT=C:\tmp\r.json
```

## 优化项（对应 Lite 原版那页）

| 项 | 做法 |
|---|---|
| Edge 更新服务和计划任务：删除 / 只禁用 / 不动 | 停服务、`sc delete` 或改 Disabled；删 `MicrosoftEdgeUpdateTask*`；删 `Microsoft\EdgeUpdate` |
| 删除 EdgeCore 文件夹 | 存在才删；不存在时界面变灰并提示 |
| 阻止 Edge 被重新安装 | 32/64 两视图写 `Policies\Microsoft\EdgeUpdate`：`Install/Update{56EB18F8-…}=0`、`DoNotUpdateToEdgeWithChromium=1` |
| **目录 ACL 硬化**（本项目加的第四项） | 清空 `EdgeUpdate` 目录 → 禁继承 → `Administrators:F` → `Everyone deny (W,X)`，让更新器没法重新落地 |

比原版多做的一步是这个 ACL 硬化 —— 实测「删服务」挡不住重装（服务会被装回来），但**目录封死**后更新器写不进去。

已知上限（别当成"永久免疫"）：

1. `Update{F3017226}` 这类策略在**非域设备**可能不被读（本机实测 `is_managed=0`），真正起作用的是服务禁用 + 目录 ACL；
2. 带 `SeRestorePrivilege` 的官方安装器仍可能绕过 DACL；
3. Windows 功能更新可能重置策略。判据：重启后看 `edgeupdate` 的启动类型有没有变回去。

## 目录结构

```
build/build.ps1              构建入口（BuildOnly / Build / Verify / Clean）
build/lib/                   Payload（取文件） Guard（进程检测） Optimize（封堵） Install（注册）
build/profiles/lite.json     29 条保留清单（含每个文件"为什么留"）
build/installer/*.iss        安装器（向导页 + 静默开关 + 结果 JSON）
tools/wv2lite.ps1            运行时命令行（安装器、面板、手工共用）
tools/wv2probe.ps1           安装器向导页阶段的轻量探测
tests/run-tests.ps1          A 静态 / B 构造级 / C 真实比对
docs/                        复刻证据、集成契约、决策记录
```

## 版本来源

默认取 [bibicadotnet/edge-portable-chrome-next-mini](https://github.com/bibicadotnet/edge-portable-chrome-next-mini) 的 `latest-versions.json`（Edge Stable 便携包）。也可以直接喂官方 Edge 载荷解出来的 `Edge\<ver>\` 目录。

`.github/workflows/release.yml` 每天检查一次，有新版本就自动构建并发布 Release（含 `latest.json` 与 `SHA256SUMS.txt`）。

## 许可

代码 MIT。**发布物里的运行时文件是微软的**（与官方 Edge 载荷逐字节一致），本项目只是把它们重新组织成 WebView2 的目录形态。请自行评估二次分发风险。
