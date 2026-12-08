# BUILD_ROLLBACK.md — 构建失败清理与回滚说明

适用范围：`15_exe_build` 受控构建流程（`BUILD_EXECUTE.ps1` / `BUILD_VERIFY.ps1`）。
本文件是审查材料，不随构建产物分发；执行清理前先对照 `records\BUILD_RECORD-*.json` 确认失败阶段。

---

## 1. 范围划分

### 1.1 本流程可清理（仅限 `15_exe_build\` 内）

| 路径 | 内容 | 可否删除 |
|---|---|---|
| `15_exe_build\build_root\` | 13 个输入副本、`.build\bundle.ps1`、`builder.stdout.log` / `builder.stderr.log`、staging 残留、候选 EXE、`SHA256SUMS.txt`、可能的 `dist\` 源码副本 | 可整体清空或删除 |
| `15_exe_build\records\BUILD_RECORD-*.json` | 构建记录（含失败阶段与错误信息） | **默认保留**，作为审计证据；仅在复查完成后按归档要求处理 |
| `15_exe_build\records\VERIFY_REPORT-*.json` | 独立验证报告 | 同上，默认保留 |
| `15_exe_build\probe_tmp\probe-*.exe`（EXECUTE）、`15_exe_build\records\.probe\verify-*.exe`（VERIFY） | 只读探针临时副本，位于已通过 R6 守卫的受控目录；脚本已尝试自动删除；残留可手动清理，不影响产物 |

### 1.2 本流程不得触碰（回滚也不允许改）

| 对象 | 位置 | 约束 |
|---|---|---|
| 已签署源码包 | `13_rc_delivery\ClashAutoNode-…-src.zip`（`5ae59e87…`） | 只读，不删不改 |
| 签署包解压源 / 发布源 | `14_exe_build_review\stage\signed_src`、`stage\release\src` | 只读基准，不删不改 |
| 原始 `build.ps1` | 包内原件 `3cfc1776…` | 禁止修改；副本 `build_f04_stamped.ps1` 与原件分存 |
| 隔离 ps2exe | `14_exe_build_review\tools\ps2exe\` 及 `packages\*.nupkg` | 工具基准，不删不改 |
| 桌面现有 EXE | `桌面\clash测速软件\ClashAutoNode-v2.6.11.0.exe`（`6fe61761…`） | 全程只读探针，不覆盖、不删除、不替换 |
| 生产 runtime | `%LOCALAPPDATA%\ClashAutoNode\runtime\` 下各版本目录 | 构建过程不写入；失败清理也不删除 |
| 其它历史 EXE / 源码快照 | 桌面及历史交付目录 | 不在本流程范围 |

> 关键约束：新候选 EXE 与旧 EXE **同名同公开版本号**，只能靠目录隔离和 SHA-256 区分。构建产物在进入发布目录之前，不得与旧 EXE 同目录存放。

---

## 2. 失败场景与对应动作

### 场景 A：前置检查失败（退出码 1）
可能阶段：环境 / 工具一致性 / 输入一致性 / 环境隔离。

- 典型表现：脚本在准备 `build_root` 之前即中止；`build_root` 不存在，或其中无产物。
- 清理动作：
  1. 检查 `build_root` 是否存在；若存在且无候选 EXE，可直接删除整个 `build_root`。
  2. `records\BUILD_RECORD-*.json` 保留，定位 `failures[]` 与未通过的 `checks[]`。
- 不需要、也不允许：回滚桌面旧 EXE、删除 runtime、重新生成基线包。

### 场景 B：构建调用失败 / 产物未生成（退出码 2）
典型表现：`ps2exe` 调用异常、staging 未产生、staging 残留但未提升为正式 EXE。

- 清理动作：
  1. 停止任何重试，先读 `records\BUILD_RECORD-*.json` 的 `buildInvocation` 与 `artifact` 段。
  2. 删除整个 `build_root`（含 staging、`.build`、`dist` 源码副本、日志）。
  3. 保留 `BUILD_RECORD`。
- 注意：副本脚本在工具缺失时会退化为"拷源码 + `exit 0`"。本流程把"无 EXE 产物"判为失败（退出码 2）；`build_root\dist\` 下若出现源码副本，属于失败残留，随 `build_root` 一并清理，**不得**被当作产物交付。

### 场景 C：产物校验失败（退出码 3）
典型表现：EXE 已生成，但版本 / 内嵌戳 / payload 哈希 / F-04 特征 / 禁止 token 任一不符。

- 清理动作：
  1. 候选 EXE 留在 `build_root` 内待排查；**禁止**复制到发布目录或桌面。
  2. 需要重跑时，先删除整个 `build_root`，再重新执行前置检查与构建。
  3. 保留 `BUILD_RECORD` 与 `VERIFY_REPORT`，记录不符项。

### 场景 D：成功完成后的处置
- 候选 EXE 与 `BUILD_RECORD` / `VERIFY_REPORT` 一并归档。
- `build_root` 内的中间文件（`.build`、日志、staging）可在归档后清理；正式交付件只含：候选 EXE、记录、验证报告。
- 旧 EXE 仍保持原位；是否替换发布目录中的旧件，属于**后续单独的生产发布审查**，不在本流程自动执行。

---

## 3. 清理命令（手动执行前核对路径）

```powershell
# 安全守卫：只允许清理 15_exe_build\build_root；路径基于本文件所在目录计算，不硬编码用户路径。
$buildDir = $PSScriptRoot
$root = Join-Path $buildDir 'build_root'
if (-not (Test-Path -LiteralPath $root)) { Write-Output 'build_root 不存在，无需清理'; exit 0 }
$full = (Resolve-Path -LiteralPath $root).Path
$parentPrefix = $buildDir.TrimEnd('\') + [IO.Path]::DirectorySeparatorChar
# R6 前缀按目录分隔符边界比较，目录名必须精确等于 build_root；
# 拒绝 build_root_backup / build_root_xxx 等同前缀兄弟目录被误纳。
if (-not $full.StartsWith($parentPrefix, [StringComparison]::OrdinalIgnoreCase) -or
    [IO.Path]::GetFileName($full.TrimEnd('\')) -ne 'build_root') {
    throw '路径不在允许范围内，中止。'
}
# R6 链接点守卫：逐级检查父目录并拒绝顺着 junction / 符号链接删除外部目录
$dir = $full
while (-not [string]::IsNullOrEmpty($dir)) {
    $di = Get-Item -LiteralPath $dir -Force
    if (($di.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw ('发现 reparse point（链接），中止删除: ' + $dir) }
    $parent = Split-Path -Parent $dir
    if ($parent -eq $dir) { break }
    $dir = $parent
}

# R2 内部链接树守卫：递归枚举 build_root 内全部子目录与文件，任一链接点都中止删除，
# 防止内部 junction 把清理动作引到外部目录。枚举一旦不完整（无法读取）即 TREE_SCAN_INCOMPLETE，
# 不得把"没扫到链接点"当作"整棵树确认无链接"。
$innerLinks = @(); $treeIncomplete = $false
try {
    $innerItems = @(Get-ChildItem -LiteralPath $full -Recurse -Force -ErrorAction Stop)
    $innerLinks = @($innerItems | Where-Object { ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0 })
} catch {
    $treeIncomplete = $true
}
if ($treeIncomplete) { throw 'TREE_SCAN_INCOMPLETE: build_root 无法完整枚举，中止删除；人工排查目录权限/链接后再处理。' }
if ($innerLinks.Count -gt 0) {
    throw ('build_root 内部发现 reparse point（链接），中止删除: ' + ($innerLinks.FullName -join '; '))
}

# 先确认没有把旧 EXE 路径误指进来
Get-ChildItem -LiteralPath $full -Recurse -File -Filter '*.exe' |
    Select-Object FullName, Length, LastWriteTime

# 确认后整体删除
Remove-Item -LiteralPath $full -Recurse -Force
Write-Output 'build_root 已清理；records 下的记录保留。'
```

删除前必须确认：
- 没有任何文件被复制到 `桌面\clash测速软件\`；
- `%LOCALAPPDATA%\ClashAutoNode\runtime\` 未在本次构建中被写入（对照记录 `environment.runtimeDirs`）。

---

## 4. 不可回滚 / 不在本流程范围的事项

1. 一旦候选 EXE 被复制或安装到生产目录，其替换、卸载、回滚需按生产发布流程单独审查，本文件不提供自动回滚。
2. 真实环境运行产生的 runtime 解包目录、日志、状态文件，不在构建清理范围内。
3. 历史交付的旧版本 EXE、源码快照不在本流程回滚范围。
4. 本流程不修改已签署源码、`Executor.psm1`、Journal/WAL、唯一 PUT、评分/测速/冷却/限频、8 Mbps 门槛；任何此类改动都属于新的源码变更，需重新走 RC 审查。

---

## 5. 与 BUILD_RECORD 的对应关系

| RECORD 段 | 失败排查用途 |
|---|---|
| `checks[]` | 逐项 PASS/FAIL 与明细，定位最先失败的检查点 |
| `failures[]` | 失败阶段、异常消息、时间 |
| `tool` | 实际加载的 ps2exe 版本、路径、哈希 |
| `inputs[]` | 13 个输入的实际哈希与基准比对 |
| `buildInvocation` | 构建命令、子进程退出码、日志路径 |
| `artifact` | 产物字节、哈希、VersionInfo、内嵌条目与特征计数 |
| `artifact.identity` | L1/L2/L3 分层状态、三方对照（冻结基线/快照/内嵌条目）；`NOT_VERIFIED` 表示内嵌资源不可靠提取，不得判通过 |
| `environment` | 旧 EXE 探针哈希、runtime 目录清单（只读） |
