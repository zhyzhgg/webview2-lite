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

## 卸载

装完后和普通软件一样出现在**控制面板「程序和功能」**（Inno 默认注册：`AppId` + `UninstallDisplayName` + `UninstallDisplayIcon`，卸载入口就是 `C:\Program Files (x86)\Microsoft\EdgeWebView\unins000.exe`，与作者包的路径一致），双击即可卸载，也可以命令行：

```powershell
"C:\Program Files (x86)\Microsoft\EdgeWebView\unins000.exe" /VERYSILENT /NORESTART
```

卸载做三件事：删运行时版本目录、删 `Clients/ClientState\{F3017226}` 注册项、删 `litesetup` 脚本；**不动**你选的封堵设置（想还原封堵另外跑 `wv2lite.ps1 -Action Restore`）。正在被使用的文件交给 Inno 的重启后删除机制。

## 与原版包的参数兼容

作者的 CLI 是 `/UPDATE=DELETE|DISABLE|KEEP`、`/EDGECORE=1|0`、`/BLOCKEDGE=1|0`、`/FORCECLOSE`，本项目**两套都认**：

| 作者包 | 本项目 | 说明 |
|---|---|---|
| `/UPDATE=delete\|disable\|keep` | `/OPTIMIZE=delete\|disable\|keep\|none` | `/UPDATE=` 优先，等同 |
| `/EDGECORE=1\|0` | `/EDGECORE=auto\|skip` | `1`=`auto`、`0`=`skip` |
| `/BLOCKEDGE=1\|0` | 同名 | 默认都是 1 |
| `/FORCECLOSE` | 同名 | 强制结束占用 WebView2 的进程 |
| — | `/HARDEN=0\|1` | 本项目新增：目录 ACL 硬化 |

一处**有意的默认值差异**：**检测到原版 Edge 时**，本项目默认把"更新服务"从 `delete` 降为 `disable`、EdgeCore 强制保留、ACL 硬化默认关闭——因为删/hardening 会连带影响原版 Edge 自己的更新与修复。作者包也是这个思路（"检测到原版 Edge 时自动保留 Edge 需要的文件"）。

另外重装时会**沿用上次勾的选项**（存在 `%ProgramData%\webview2-lite\last-options.ini`），不用每次重选。


## 联动模式（与便携 Edge 去重，实验）

WebView2 的 29 个文件里有 27 个和便携 Edge 的同版本目录**是同一份数据**，所以可以把它们做成硬链接：
`wv2lite.ps1 -Action Link -Version <ver> -EdgeRoot <便携包根>`。空间 520.6 MiB → **5.5 MiB**（另 2 个文件实拷）。

- 前提：**Edge 与 EdgeWebView 同卷**（现在 Edge 在 D:、WebView2 在 C:，跨卷建不了）；
- 它不破坏可用性：Edge 目录被删/被移走时，硬链接仍持有数据，WebView2 照常跑（B5 用例固化了这条）；
- 顺序与验收见 [`docs/集成契约.md`](docs/集成契约.md) 第 7 节。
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

## 开发注意（踩过一次的坑）

**所有 `.ps1` 必须存成 UTF-8 带 BOM。** 安装器用 `powershell.exe`（Windows PowerShell 5.1）执行脚本，而 5.1 对**无 BOM** 的 UTF-8 按 ANSI 读——脚本里的中文会变成乱码字节，直接把语法撑坏（表现为安装器"跑完但什么都没做"）。
本仓库用两条测试守住这条：A9（用 5.1 解析每个装机脚本）、A10（断言每个 `.ps1` 以 `EF BB BF` 开头）。
## 界面语言

安装器与卸载器**默认中文**：界面文案来自 Inno Setup 官方仓库的社区译文
（`build/installer/lang/ChineseSimplified.isl`，键数与 `Default.isl` 一致，296/296，不会出现英文回落的条目）。
想换回英文：把 `.iss` 里 `[Languages]` 的 `MessagesFile` 改回 `compiler:Default.isl` 重新编译即可。

## 自动构建：什么时候构建、版本从哪来

**触发**：`release.yml` 现在**只保留手动**（`workflow_dispatch`）——日常跟版由 Edge 便携面板负责（它在更新 Edge 时顺手部署 WebView2），这里只在"要给别的机器一个离线安装包"时才跑。原先的每日 cron 留在注释里，取消注释即可恢复。
GitHub 收不到微软的推送，所以不存在"微软一发版就立刻构建"，只能是**轮询**。

**版本信息来源**（每天那一次轮询跑的链路）：

```
微软发布 Edge Stable
   └─ (第三方) bibicadotnet/edge-portable-chrome-next-mini 每小时 cron 把官方 Edge 打成便携 zip，
      并把版本号 + 直链写进 latest-versions.json
        └─ 我们的 cron 读这个 JSON 的 channels.stable.version / download_url（三个镜像回退）
             └─ 下载 zip → 取 29 个文件 → ISCC 编译 → gh release create v<ver>
```

要点：

- 判断"有没有新版本"靠 `v<ver>` Release 是否已存在；已存在就 6 秒内跳过，不会重复下载 460 MB。
- 端到端延迟通常是**几小时到 1 天**：微软发版 → bibica 约 1 小时打包 → 我们最迟 24 小时内跟上。
- **版本号 = Edge Stable 的版本**，不是微软 WebView2 运行时自己的版本号。两者同属一个 Chromium 版本，但补丁号可能差几个
  （本机就是 WebView2 `.33` / Edge `.45`）。因为我们是从 Edge 载荷里取文件，取到哪个版本就发哪个版本，不自造版本号。
- 想彻底摆脱第三方：把 `build.ps1` 的取文件源换成微软官方 Edge 安装包（MSI/离线 exe）解出来的 `Edge\<ver>\` 即可，
  构建逻辑不用动；换成 WebView2 官方 fixed-version cab 则要重新推导 29 文件清单（目前没做）。

**首次发布需要你做的三件事**：

1. `git remote add origin <你的仓库>` + `git push -u origin main`；
2. 仓库 Settings → Actions → General → Workflow permissions 选 **Read and write**（否则 `gh release create` 会 403）；
3. 手动跑一次 Actions → `release` → Run workflow（勾 `force` 可强制重建当前版本），确认能跑通再交给 cron。

## 手动构建 / 换源

也可以完全不管 CI，本地一条命令出包：`build.ps1 -Action Build -SourcePath <edge zip 或已解开的 <ver> 目录>`。
离线场景直接把 `Edge\<ver>\` 目录喂给 `-SourcePath` 就能构建（不需要网络）。

## 许可

代码 MIT。**发布物里的运行时文件是微软的**（与官方 Edge 载荷逐字节一致），本项目只是把它们重新组织成 WebView2 的目录形态。请自行评估二次分发风险。




