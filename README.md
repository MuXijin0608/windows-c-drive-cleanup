# Windows C 盘清理与搬迁 Skill（win-c-drive-cleanup）

一个给 AI Agent（Claude Code、Codex、WorkBuddy 等支持 `SKILL.md` 的工具）用的 **Windows C 盘排查、清理、软件数据搬迁**技能，也可以不装 Agent 直接跑里面的 PowerShell 脚本。

不只教你"删缓存"——它解决的是 **C 盘清了没几天又满** 的根因：把占大头的软件数据搬到 D/E 盘，原地留一个 junction（目录软链接），软件完全无感。

## 为什么和普通的"C 盘清理清单"不一样

1. **先测速再动手**：如果电脑装着带内核过滤驱动的杀毒软件，复制/删除可能被逐文件拦截慢 100 倍。先花 10 秒测一下，省得搬 10 万个文件卡 4 个小时。
2. **扫描不会虚报体积**：跳过 junction / 符号链接、用栈式遍历绕过坏快捷方式（普通 `Get-ChildItem -Recurse` 遇到坏链接会把整个目录算成 0 字节）。
3. **搬运先校验再删源**：文件数和字节数都对得上才删源目录；有文件被进程占用时停在半路、不建链接，不会留下"一半在 C 盘一半在 E 盘"的烂摊子。
4. **专治"整目录改名被拒绝"**：某个后台守护进程握着目录里一个 db 文件，整目录改不了名？逐层把能改名的子目录先搬进同盘 Temp，最后查句柄收尾。
5. **识别 AI 环境的"假删除"**：有些 AI 代理的"安全删除"会把文件送进回收站——脚本日志说删了 5 GB，磁盘只涨 0.2 GB。内置了按时间戳精确清空本轮回收站条目的办法（不误删你以前删的文件）。
6. **所有脚本纯 ASCII、兼容 PowerShell 5.1**：不会因为中文编码让脚本静默不执行。

## 真实效果（作者本机脱敏案例，99 GB 小 C 盘）

| 动作 | 释放 / 效果 |
|---|---|
| 清理 `SoftwareDistribution\Download` 更新下载缓存（9.45 GB / 52 万文件） | 可用空间 **5.32 GB → 17.65 GB**（净释放 12.33 GB） |
| 7 个软件目录搬到其他盘并建 junction（11.77 GB / 14.5 万文件） | 可用空间 **14.88 GB → 24.56 GB**（+9.68 GB） |
| 搬剪映 + CapCut | **+2.74 GB**（卡住只因守护进程占文件，查句柄后秒过） |
| 定位并卸载按路径拦截文件的杀软驱动 | 新建文件速度从 **~14 个/秒 → ~3,000 个/秒（约 200 倍）** |

更多细节与踩坑记录在 [`references/playbook.md`](references/playbook.md)。

## 目录结构

```
win-c-drive-cleanup/
├── SKILL.md                     # 给 AI 读的操作规范（判断表、命令、铁律、坑）
├── scripts/
│   ├── cscan.ps1                # 只读扫描 C 盘占用与可清理候选（不改任何文件）
│   ├── cmigrate.ps1             # 搬运目录到别的盘 + 校验 + 清源 + 建 junction
│   └── handle-finder.ps1        # 查哪个进程占着文件（Restart Manager）
└── references/
    └── playbook.md              # 更详细的人读版手册 + 案例
```

## 安装给 AI 使用

把 `windows-c-drive-cleanup` 整个文件夹放进你的 Agent 技能目录，重启会话即可：

| Agent 工具 | 个人技能目录 |
|---|---|
| WorkBuddy | `~/.workbuddy/skills/windows-c-drive-cleanup/` |
| Claude Code | `~/.claude/skills/windows-c-drive-cleanup/` |
| 其它支持 `SKILL.md` 的工具 | 按其技能目录放置（文件夹名随意，SKILL.md 的 `name` 是 `win-c-drive-cleanup`） |

然后直接对 AI 说：
> "C 盘快满了，先只读扫描看看谁在占空间，别删东西。"
> "把剪映的数据搬到 D 盘，别动我 C 盘里的个人文件。"

## 不装 AI，直接用脚本

脚本都在 `scripts/`，右键或 PowerShell 里运行。

### 1. 只读扫描（安全，先看这个）

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\cscan.ps1 -TopN 15 -OutFile "$env:USERPROFILE\Desktop\cscan.txt"
```
打开桌面的 `cscan.txt` 看第 9 段候选体积和第 1 段余量。

### 2. 把一个软件数据目录搬到别的盘

**先关掉对应软件（包括托盘图标）**，然后：

```powershell
# 先空跑：只复制+校验，不删源
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\cmigrate.ps1 `
  -Path "$env:USERPROFILE\AppData\Local\JianyingPro" -TargetRoot "D:\AppData" -DryRun

# 没问题再去掉 -DryRun 正式执行
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\cmigrate.ps1 `
  -Path "$env:USERPROFILE\AppData\Local\JianyingPro" -TargetRoot "D:\AppData"
```
不传 `-TargetRoot` 会自动选剩余空间最大的非系统盘（落到 `<盘>:\AppData`）。

日志写在 `scripts\migrate_<目录名>.log`（可用 `-LogFile` 指定路径）。退出码：`0` 成功，`2` 有文件被占用未清源（数据已在目标盘，不会丢，按提示处理句柄后重跑即可），`1/3` 前置检查或复验未通过。

### 3. 查文件被谁占用

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\handle-finder.ps1 `
  -Path "$env:USERPROFILE\AppData\Local\JianyingPro"
```

## 安全边界（请认真看）

- **junction 只能用 `cmd /c rmdir <路径>` 删除**，绝不能用 `Remove-Item -Recurse`（PowerShell 5.1 会顺着链接把目标盘的真实数据一起删掉）。
- 清 `SoftwareDistribution\Download` 需要管理员权限；普通用户清理 Temp / 缓存 / 搬迁目录不需要。
- 这个技能遵循的原则是：**个人文件（文档、照片、游戏录像）永远不自动删；用户说要留的软件绝不清；批量不可逆删除前必须列出清单并获得确认。**
- 任何清理都有风险，重要数据请先备份。MIT 协议提供，作者不对误删承担责任（详见 LICENSE）。

## English (brief)

`win-c-drive-cleanup` is an Agent Skill (`SKILL.md` + three PowerShell 5.1-compatible scripts) that diagnoses and frees space on a full Windows C: drive:

- **`scripts/cscan.ps1`**: read-only scanner that skips junctions/reparse points (no double counting) and uses iterative traversal (survives broken shortcuts). Flags cleanup candidates with sizes and Windows Update reboot-pending state.
- **`scripts/cmigrate.ps1`**: relocates an app-data folder to another drive behind an NTFS junction — robocopy copy, file-count & byte-count verification against the real target path, whole-folder rename into same-volume Temp for fast deletion (with level-by-level subtree harvesting when a process holds a file open), then junction creation and read-back verification. Aborts safely before touching the source if verification fails or files stay locked. Never moves onto the same drive.
- **`scripts/handle-finder.ps1`**: uses the Windows Restart Manager API to find processes holding open handles under a folder.

Also documents hard-won lessons: AV filter-driver speed throttling (~14 files/s vs 3,000 files/s), TrustedInstaller-owned update caches via `robocopy /MIR /B`, and AI-agent sandboxes that route deletes into the Recycle Bin (verify `AvailableFreeSpace`, not just that paths vanished).

MIT License.
