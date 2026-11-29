# 这两个工作流还没推上去（临时放这里）

原因：`gh` 的 OAuth token 只有 `gist / read:org / repo` 三个 scope，**缺 `workflow`**，
GitHub 会拒绝任何包含 `.github/workflows/*.yml` 的推送。

补推方式（任选其一）：

1. 你在终端跑一次 `gh auth refresh -s workflow`（会开浏览器，点一下授权），之后把本目录两个文件
   移回 `.github/workflows/` 提交推送即可；
2. 或者在 GitHub 网页里直接新建这两个文件（内容与这里一致）。

两个文件的用途：
- `ci.yml`      push/PR 时跑测试 + 用假载荷编译安装包（验证 .iss 的 Pascal 代码）
- `release.yml` 手动触发：下载最新 Edge 载荷 → 构建 → 发 Release（含 latest.json / SHA256SUMS）
