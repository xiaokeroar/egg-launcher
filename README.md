# egg-launcher · 蛋仔派对 PC 客户端启动器

《蛋仔派对》PC 客户端（`party_pc`）的一键启动 / 停止 / 状态查询脚本。
解决两个实际问题：

1. **从自动化终端（DSH、各种 CLI、脚本）里启动游戏时，子进程会被父进程回收** —— 终端一结束，游戏进程跟着消失；
2. **计划任务里直接把 `client.exe` 当 Action 时，游戏会卡在初始化、永远不出窗口**（CPU≈0、主窗口句柄=0、`log.txt` 不写）。

做法：用一个**临时计划任务**承载 `cmd.exe /c cd /d <游戏根> && bin\client.exe`（工作目录 = 游戏根），
触发后轮询游戏窗口，窗口一出现就删除计划任务；之后游戏完全独立于终端运行。

> 仅操作本机已安装的游戏客户端进程，不修改任何游戏文件，不涉及网络。

## 快速开始

```bat
rem 双击即启动（会等窗口出现，最长 60 秒）
launch_party_pc.cmd

rem 查询状态 / 停止 / 重启
launch_party_pc.cmd -Action status
launch_party_pc.cmd -Action stop
launch_party_pc.cmd -Action restart
```

或者直接用 PowerShell：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\launch_party_pc.ps1              # start
powershell -NoProfile -ExecutionPolicy Bypass -File .\launch_party_pc.ps1 -Action status
powershell -NoProfile -ExecutionPolicy Bypass -File .\launch_party_pc.ps1 -Action stop
powershell -NoProfile -ExecutionPolicy Bypass -File .\launch_party_pc.ps1 -Action restart
```

## 参数

| 参数 | 默认 | 说明 |
| --- | --- | --- |
| `-Action` | `start` | `start` / `stop` / `status` / `restart` |
| `-GameRoot` | 自动探测 | 游戏根目录，依次尝试 `D:\FeverApps\party_pc`、`F:\party_pc`、`F:\FeverApps\party_pc` |
| `-Exe` | `<GameRoot>\bin\client.exe` | 客户端可执行文件 |
| `-ClientArgs` | 空 | 传给 `client.exe` 的额外参数（原样拼接） |
| `-Foreground` | 关 | 前台直接启动，调试用；终端关掉游戏就没了 |
| `-Wait` | 关 | 启动成功后阻塞到游戏退出 |
| `-WaitSeconds` | `60` | 等待窗口出现的秒数（实测 13–20 秒出窗口） |
| `-AllowMultiple` | 关 | 已在运行时仍然再起一个（默认检测到已运行直接返回） |
| `-LogPath` | `<GameRoot>\logs\launcher.log` | 脚本运行日志（UTF-8） |
| `-TaskName` | `PartyPcClient-Launcher` | 临时计划任务名 |

退出码：`0` = 成功；`1` = 失败（找不到游戏/启动超时/停止失败等）。

## 四个动作

- **start**：检测是否已运行 → 清理死进程留下的单实例锁 → 建临时计划任务并触发 → 轮询窗口（`蛋仔派对` / `Eggy Party`）与 `log.txt` 增长 → 检测到即删除任务。
- **stop**：按「可执行文件路径与游戏一致」筛出 `client.exe` 进程 → `taskkill /T /F` → 最多 3 轮 × 10 秒轮询确认退出；顺带清理死进程的锁目录。
- **status**：进程（内存 / 线程 / 主窗口句柄）、窗口可见性、`log.txt` 大小与最后两行、计划任务残留。
- **restart**：= stop + start。

## 工作原理

1. 生成临时任务 XML（`%TEMP%\PartyPcClientTask_<pid>.xml`），Action 为
   `cmd.exe /c cd /d "<GameRoot>" && "<Exe>"`，`WorkingDirectory=<GameRoot>`，
   登录方式 `InteractiveToken`（当前用户桌面会话），`ExecutionTimeLimit=PT0S`，并写一个 2099 年的禁用触发器；
2. `schtasks /Create /XML /F` 建任务 → `schtasks /Run` 触发 → 立刻删掉 XML 文件；
3. 轮询：窗口（user32 `EnumWindows`，校验窗口 PID 属于该路径的 `client.exe`，避免误认同名窗口）或
   `log.txt` 增长（共享读，游戏独占写也不影响）→ 出窗口后 `schtasks /Delete /F` 删任务；
4. 兜底：若计划任务不可用（权限/策略），依次尝试 `.lnk + explorer`、直接 `Start-Process`。

初始窗口状态需要说明：游戏先创建标题为「蛋仔派对」的窗口（此时 `IsWindowVisible=False`、`MainWindowHandle=0`），
约 20–30 秒后才真正可见；启动器以「窗口出现」为准，不依赖可见性。

## 环境要求

- Windows 10/11；
- Windows PowerShell 5.1+（`launch_party_pc.cmd` 优先调用 `pwsh`，没有则回退 `powershell.exe`，均带 `-ExecutionPolicy Bypass`）；
- 本机已安装《蛋仔派对》PC 客户端（默认探测路径见上表，可用 `-GameRoot` 覆盖）。

## 文件

| 文件 | 说明 |
| --- | --- |
| `launch_party_pc.ps1` | 主脚本，v2.1.0，UTF-8 带 BOM（PS 5.1 中文必需） |
| `launch_party_pc.cmd` | 双击包装，转发所有参数给 ps1 |

## 常见问题

- **游戏已经在跑，又点了启动？** 默认会检测并直接返回；要强制多开用 `-AllowMultiple`。
- **窗口一直不出现？** 脚本 25 秒内没看到进程就判失败；先 `-Action status` 看进程是否存在，再检查游戏是否被安全软件拦截。
- **计划任务删不掉 / 残留？** `-Action status` 最后一行会显示残留；手动执行 `schtasks /Delete /TN "PartyPcClient-Launcher" /F`。
- **游戏更新后路径变了？** 用 `-GameRoot` 指定，或改脚本 `GameRoot` 候选列表。

## 版本

- **v2.1.0**（2026-12-13）：start / stop / status / restart 四动作实测通过；窗口扫描 + 共享读日志 + 单实例锁清理；首次发布到 GitHub Release。
