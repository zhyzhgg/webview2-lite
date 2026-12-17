# webview2-lite

把 **Edge 官方载荷**里的 28 个文件取出来，做成系统级 WebView2 运行时的中文安装包 —— 版本自己跟，不必等第三方精简包更新。

产出的运行时与官方二进制**逐字节一致**（只是裁掉了不用的部分），并可与便携 Edge 做**硬链接去重**：同一版本下 509.8 MiB 的运行时目录实际只占约 5.5 MiB。

## 能做什么

| 动作 | 说明 |
|---|---|
| 出安装包 | 从 Edge 便携 zip（或已解开的版本目录）取 28 文件 → 编译成单个 `WebView2Lite-Setup-<ver>-x64.exe`（约 187 MB，中文向导） |
| 安装/更新 | 铺到 `%ProgramFiles(x86)%\Microsoft\EdgeWebView\Application\<ver>`，写 `EdgeUpdate\Clients\{F3017226}`，注册「程序和功能」卸载项 |
| 联动去重 | `-Action Link`：把 28 个文件做成指向便携 Edge 同版本的硬链接（同卷前提），空间从 509.8 MiB 降到约 5.5 MiB |
| 更新封堵 | 服务/计划任务/策略/目录 ACL 四层（+EdgeCore），让更新器没法把运行时装回完整版 |
| 维护 | `-Action Clean`（清旧版本目录）、`-Action Tidy`（清别人的死卸载项与孤儿卸载器文件）、`-Action Purge`（清机器上的官方运行时）、`-Action CleanCaches`（只清各宿主的 WebView2 可再生缓存，不动登录态） |
| 卸载 | 卸载页三选项：关闭占用程序 / 保留封堵（卸了不让 Edge 装回）/ 清各应用缓存（默认不勾）；**卸载失败会明确报错并中止**，不再假报完成 |

完整开关、退出码、结果 JSON 见 [`docs/集成契约.md`](docs/集成契约.md)。

## 快速开始

```powershell
# 1) 只出载荷目录 + 构建报告（不打包、不装）
.\build\build.ps1 -Action BuildOnly -SourcePath <edge-portable.zip> -WithHash

# 2) 校验与已安装版本是否逐字节一致
.\build\build.ps1 -Action Verify -Version <ver> -CompareWith "<已安装版本目录>"

# 3) 编译安装包（需要 ISCC.exe，可用 -IsccPath 指定）
.\build\build.ps1 -Action Build -SourcePath <zip> -WithHash

# 4) 运行时操作（需要管理员的步骤会提示）
.\tools\wv2lite.ps1 -Action Status
.\tools\wv2lite.ps1 -Action Install -StageDir <载荷目录> -Version <ver> -Optimize delete -Harden -BlockEdge
.\tools\wv2lite.ps1 -Action Link  -Version <ver> -EdgeRoot <便携包根> -FallbackDir <载荷目录> -Close -ForceClose
.\tools\wv2lite.ps1 -Action Clean -KeepOld 1
.\tools\wv2lite.ps1 -Action Tidy
.\tools\wv2lite.ps1 -Action Uninstall -Close
```

安装包本身：

```
WebView2Lite-Setup-<ver>-x64.exe                              交互式向导（运行检测 + 优化选项）
WebView2Lite-Setup-<ver>-x64.exe /VERYSILENT /RESULT=<json>   静默，结果写 JSON
```

## 已装过之后，Edge 更新了怎么落地

面板（或手工）把便携 Edge 更新到新版本后，WebView2 还指着旧版本。**一条命令**就能跟上，不需要下载我们这个仓库的安装包：

```powershell
.\tools\wv2lite.ps1 -Action Link -Version <新版本号> `
  -EdgeRoot "<便携包根>" `
  -PayloadZip "<这次的 Edge zip>" `
  -Close -ForceClose
```

- `-EdgeRoot`：便携包根，例如 `C:\App\Edge_Portable`
- `-PayloadZip`：手边有 Edge zip 就给，会自动抽出必须实拷的那 2 个文件

它做四件事：建 26 条硬链接 → 从 zip 抽出 2 个实拷文件 → 把 `Clients pv` 翻到新版本 → 清掉旧版本目录。

**装的时候也会自动做**：安装包探测到「同版本便携 Edge」时会多出一个勾选项「检测到同版本便携 Edge 时改用硬链接（省约 504 MiB）」，默认勾上；静默安装用 `/LINK=off` 关掉（默认 auto）。联动失败不阻断安装，自动保持完整副本。

## 在 GitHub 上构建（日常就这么点事）

前置（只需一次）：仓库 **Settings → Actions → General → Workflow permissions** 选 **Read and write**，否则最后一步 `gh release create` 会 403。

1. 打开仓库 **Actions** 页 → 左侧选 **release** → 右侧 **Run workflow**；
2. 下拉里三个可选项：
   - `version` 留空 = 自动取最新的 Edge Stable；
   - `zip_url` 留空 = 按版本去目录里拿载荷；想重建某个旧版本时，把对应的 zip 直链粘进来，并在 `version` 里写清版本号；
   - `force` 勾上 = 即使同版本 Release 已存在也重建；
3. 点绿色的 **Run workflow**，等 5～8 分钟（要下 ~460 MB 载荷、编译 ~2 分钟）；
4. 跑完在 **Releases** 页拿到 `WebView2Lite-Setup-<ver>-x64.exe` + `latest.json` + `SHA256SUMS.txt`。

进度和失败原因都在该次运行的日志里；失败不会发布任何产物。

> 想恢复"每天自动跟版"，把 `.github/workflows/release.yml` 里 `schedule:` 那两行的注释去掉即可。

## inbox 版本巡检（纯云端，双源，只通知不构建）

`.github/workflows/inbox-watch.yml` 由外部 GAS 每周六 08:0x（CST）调 `workflow_dispatch` 一次，
但 GAS 的 handler 只在每月 **19 号及之后**的周六才真的 dispatch（`if (d < 19) return;`）——
补丁星期二（每月第二个周二）在北京时间 +10 天正好落在 19–25 号的那个周六，
与本机 `DeferQualityUpdatesPeriodInDays=10` 的推迟对齐（2026-12-17 由 4 改 10）。
用**两个源**拿 OS inbox 组件（`C:\Windows\System32\Microsoft-Edge-WebView`）的 Edge 版本：

| 源 | 从哪拿 | 时效 |
|---|---|---|
| **A · Winbindex**（主） | `msedgewebview2.exe.json.gz` 里只认带 `KB*` 的条目，取最大版本 | 补丁日后 **1 天内** |
| **B · runner 镜像**（兜底） | `windows-2025` runner 自带的 `*.manifest` | 镜像每周发版但 OS 层每月才刷新，滞后补丁日 **1~2 周** |

取两者的 **max** 与上次记录的值（仓库根 `inbox-last.txt`）比较：

- **不同** → 开一条 `inbox-update` Issue（标题带版本号、指派给你），并把新值提交回 `inbox-last.txt`，**不自动构建**；
- 一致 → 什么都不做（**不会每周发信**，只有真变化才通知）；
- 已存在同版本的未关闭 Issue → 跳过，不重复打扰。

> **`inbox-last.txt` 记的是什么**（2026-12-09 起）：**双源取大的那个版本**，不再是"runner 镜像看到的值"。
> 因为源 A 更早，记录值通常就等于"本月补丁带的 inbox 版本"。
>
> **为什么双源而不是换成单源 A**：源 A 依赖个人项目 `m417z.com`，挂了整条巡检就哑了；保留源 B 后，
> A 失败仍能工作，且两个值都打进日志，便于判断是"上游还没发"还是"镜像还没刷"。
>
> **为什么源 A 用 `msedgewebview2.exe` 而不是 `msedge.dll`**：后者与 Edge 浏览器同名，索引里混着 ISO 里的
> Edge 安装（最高只到 140），会污染"最大版本"；`msedgewebview2.exe` 是 WebView2 独有宿主，CU 条目序列完整。
>
> **为什么源 A 按"带 `KB*` 条目取最大版本"而不是按 build 号筛**：数据里的键是营销版本
> （`11-24H2` / `11-25H2` / `11-26H1`），**没有 26H2、也没有任何 build 号**；更新条目也没有日期字段。

> 基准为什么是「上次记录」而不是「我们的发布版」：发布版跟 Edge Stable（158.x）、inbox 跟 Windows LCU（154.x），
> 前者永远更大，拿它做基准会恒判「镜像滞后」，巡检等于空转（2026-12-05 实测踩到后改的）。

收邮件**只靠一条通道**：仓库页 **Watch → Custom → 勾选 `Issues`**（一封完整邮件，主题带版本号）。
2026-12-09 起去掉了 `--assignee`（它额外发一封只有 `Assigned #N to @owner` 的短邮件），正文也不裸 `@`（会再发一封 mentioned）。
⚠️ **所以 `Issues` 那个勾必须保持勾选**，否则一条通知都收不到。想立刻验证链路：`gh workflow run inbox-watch.yml -f force=true`。

> 触发不靠 GitHub 的 cron：2026-12-04 实测同一个外部闹钟（GAS）在另一个仓库上跑 cron 只 25% 命中、
> 且有整天 0 触发；改为**外部调 `workflow_dispatch`**（dispatch → runner 开跑实测 0.1 分钟）。
> 顺带的好处：GitHub 那条「**仓库连续 60 天没有提交，定时 workflow 自动停用**」的规则只管 `schedule`，
> 本仓库封箱后不会再提交，所以 `schedule` 已删除、只留 `workflow_dispatch`，永远不会被自动停用。
## 三合一模式（与系统自带组件共享文件，省 504 MiB）

系统里有 `C:\Windows\System32\Microsoft-Edge-WebView`（257 文件 / 669 MiB，随 Windows 更新）。
它和同版本 Edge 构建**逐字节相同**，所以运行时可以直接链过去，**0 新增占用**：

```powershell
.\tools\wv2lite.ps1 -Action Inbox                  # 只读报告：版本 / 组件目录 / 完整性 / 能否建链接
.\tools\wv2lite.ps1 -Action Link -Link inbox       # 建立（管理员；版本自动取自系统组件）
```

**用符号链接，不是硬链接** —— hardlink 要求对目标文件有写属性权限，而那份数据只有 `TrustedInstaller` 能写（管理员提权也报拒绝访问，实测）。

**代价（务必看）**：

- 版本跟着系统组件走，比 Edge stable 落后约 1~2 个月；
- 每次 Windows 更新换了组件、或你跑 `dism /cleanup-image` 清掉旧 WinSxS 之后，链接失效 → **浏览器会直接打不开**，需要重新对齐一次；
- 建链接要管理员权限。

沙箱兼容性已实测：`RendererAppContainer=true` 下 renderer 正常，`NtCreateSection` 白名单按解析后的 WinSxS 路径放行。详见 [设计说明 §5.7](docs/设计说明.md)。

## 目录结构

```
build/build.ps1              构建入口：BuildOnly / Build / Verify / Clean
build/lib/                   Payload(取文件) Guard(进程) Install(注册) Link(去重) Optimize(封堵)
build/profiles/lite.json     28 条保留清单（含每个文件"为什么留"、linkMode）
build/installer/             Inno 脚本 + 中文语言文件
tools/wv2lite.ps1            运行时命令行（安装器、脚本、将来的面板共用）
tools/wv2probe.ps1           安装器向导阶段的轻量探测
tests/                       A 静态 / B 构造级 / C 真实比对
docs/设计说明.md              28 文件的由来、体积账、封堵四层（+兼容键）与边界、联动原理
docs/集成契约.md              CLI 开关、退出码、结果 JSON、状态读取
docs/作者包变动记录.md        第三方包每次改裁剪范围的结论与"跟不跟"的决定
```

## 许可与声明

代码 MIT。运行时文件来自微软的 Edge/WebView2 载荷（未做任何修改），版权归 Microsoft；本项目只负责把它们组织成 WebView2 的目录形态并做精简。请自行评估二次分发风险，仅供自用。
