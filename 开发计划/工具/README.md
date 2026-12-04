# 工具

## 游戏识别服务（start_mcp_server.cmd）

双击启动项目自带的 MCP 服务（`http://127.0.0.1:23001/mcp`）。它开着时，Claude 能自己截图、识字、看游戏状态。窗口别关，关掉就停了。

- 已登记到 Claude 的配置（`C:\Users\Administrator\.claude.json`，只对 `D:\ZZZ-OneDragon` 项目生效，名字 `zzz_od`）。
- **要先启动服务、再开 Claude 会话**，会话才连得上。
- 截图要游戏开着。游戏不是 1920×1080 时会自动缩放到 1920×1080。

## 安全自动更新（safe_update）

**用途**：代替集成启动器自带的自动更新。每次从桌面快捷方式启动一条龙时，先把官方的新代码安全地合并进来，再启动程序。这样兑换码、游戏版本更新后的识别修复都能收到，我们自己的提交（比如 `开发计划/`）也不会被冲掉。

> 为什么不用启动器自带的更新：它会把本地 main 直接改成官方版本，我们自己的提交就没了。所以在 `config/env.yml` 里关掉了它（`auto_update_code: false`）。

### 文件

| 文件 | 作用 |
|---|---|
| `safe_update.cmd` | 双击入口。桌面快捷方式指向它。只是包一层，避免 PowerShell 执行策略拦截 |
| `safe_update.ps1` | 真正干活的脚本 |
| `check_runtime_compat.py` | 精确兼容检查，借用官方 CI 的检查函数 |

### 每次启动做什么

1. **前置检查**，任一条不满足就跳过更新：
   - 当前在 `main` 分支（不会帮你切分支）
   - 没有做到一半的 git 操作（合并、变基等）
   - 被 git 跟踪的文件没有未提交的改动（绝不覆盖）。例外：`开发计划/` 下**没暂存**的文档改动不挡更新。官方代码从不碰这个目录，合并时 git 会原样保留它们，所以任务会话正在改任务卡、路线图时照样能更新。已经 `git add` 暂存的仍然挡，因为那种情况 git 会拒绝合并。
   - 一条龙没在运行
2. **获取官方代码**：`git fetch upstream`。只认远程名 `upstream`，它此刻指向 CNB 还是 GitHub 都行。
3. **兼容检查**：新代码比启动器打包时多出来的导入，现在的启动器能不能满足。
   - 先用简单规则：只多出已打包库里的名字（例如 PySide6 里的新类、随 PySide6 一起打包的 shiboken6）算兼容；出现启动器里没有的新库算不兼容。
   - 再做精确检查：用 `.venv` 里的 Python 3.11 加上启动器自带的运行库，把新增的导入实际导入一遍。方法和官方 CI 一样。精确检查做不了时（比如没有 `.venv`），就按简单规则判断。
4. **合并**：把 `upstream/main` 合并进本地 `main`。有冲突就撤销合并，代码保持原样。
5. **启动** `OneDragon-RuntimeLauncher.exe`。
6. **推送** `origin main` 到 GitHub 上的 Fork。放在启动之后，这样 GitHub 慢或连不上时不耽误启动。推送失败下次启动会再试。

**任何一步出问题**：不动代码，照常启动，最后弹窗说明原因（60 秒后自动关）。

### 日志

`.log\safe_update.log`（超过 1MB 自动转存为 `.old`）。弹窗里说「请让 Claude 处理」时，把这个文件给 Claude 看。

### 手动运行

在 PowerShell 里：

```powershell
& 'D:\ZZZ-OneDragon\开发计划\工具\safe_update.cmd'           # 正式：更新并启动
& 'D:\ZZZ-OneDragon\开发计划\工具\safe_update.cmd' -DryRun   # 演练：只检查，什么都不改，不启动
```

其他参数：

- **测试用**：
  - `-NoLaunch`：不启动。
  - `-RepoRoot`、`-RuntimeDir`：指定别的仓库和运行库目录。
  - `-LauncherPath <程序>`：换一个要启动的程序，用来验证启动参数有没有传到。
- **无人值守用**：
  - `-NoPopup`：不弹窗。
  - `-OneDragon`：启动时加 `--onedragon`，直接跑一条龙。
  - `-ShutdownSec 60`：启动时加 `--shutdown 60`，跑完 60 秒后关机。

### 每天的定时任务

Windows 计划任务 `ZZZ-OneDragon-Daily-0503` 每天北京时间 05:03 运行。电脑要靠 BIOS 在 05:00 定时开机，并自动登录桌面。

2026-12-04 起，它改成先走安全更新：

```
safe_update.cmd -NoPopup -OneDragon -ShutdownSec 60
```

以前它直接启动 `OneDragon-RuntimeLauncher.exe --onedragon --shutdown 60`，绕过了安全更新，不手动打开一条龙的日子就收不到官方更新。

- 原始设置备份在 `D:\ZZZ-OneDragon-备份\定时任务\`。
- 想改回原样：在 PowerShell 里运行 `Register-ScheduledTask -Xml (Get-Content '<备份文件>' -Raw) -TaskName ZZZ-OneDragon-Daily-0503 -Force`。
- 定时任务跑的结果看两个日志：安全更新看 `.log\safe_update.log`，一条龙本身看 `.log\log.txt`。

### 常见提示

| 提示 | 意思 | 怎么办 |
|---|---|---|
| 官方没有新代码 | 正常 | 不用管 |
| 新代码用到了启动器里没有的库 / 部分依赖导入失败 | 官方新代码需要新版集成启动器 | 到官方发布页下载新版集成启动器，核对后替换，再启动 |
| 有 N 个程序文件被改过但没提交 | 有人改了程序文件 | 让 Claude 看是谁改的，提交或还原 |
| 代码当前在 xxx 分支上 | 有人在主目录切了分支 | 让 Claude 切回 main。改官方代码的 PR 分支请用 `git worktree` 另开目录 |
| 合并时出现冲突 | 我们的提交和官方改了同一处 | 让 Claude 处理冲突 |
| 推送失败 / Fork 有本地没有的提交 | 只影响 GitHub 上的 Fork，不影响本地使用 | 网络问题会自动重试；分叉了让 Claude 处理 |
