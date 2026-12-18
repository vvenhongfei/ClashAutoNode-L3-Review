# Clash 节点测速 / 自动切换工具 v2（preview）

## 1. 项目定位

v2 是从稳定版（`原始版本迭代时使用\ClashSpeedTest.ps1`，EXE 在上级目录）升级而来的**预览版**。目标是提供**可解释、可限流、有保护**的节点健康监测与自动切换。

设计要点：

- **安全默认**：守护默认关闭、仅观察模式默认开启；只有用户在界面上明确勾选"启用守护"并取消"仅观察模式"后，才允许向 Controller 发起 PUT 切换。
- **分级测速**：L0 探活 / L1 微测 / L2 候选确认 / L3 手动深测，各级有独立流量预算。
- **多重保护**：延迟硬门槛、警告区滞留、连续失败确认、低速两次确认、候选上限、冷却与限次、失败拉黑回滚、手动换线让路、Pin 保护、空闲闸门、预算闸门。
- **可追溯**：每一次判定写入决策日志，含触发、证据、测速级别、候选池、用字节、切换、结果、回滚八个字段。
- **隔离升级**：所有新产物只放在 `v2-preview` 目录，不覆盖旧版 EXE、`config.json` 与备份。

适用环境：Windows + PowerShell 5.1（WinForms 桌面应用）。

## 2. 目录结构

```text
v2-preview/
├── ClashSpeedTest-v2.ps1          # 主程序：WinForms 四页签 UI
├── build.ps1                      # 构建脚本：PS2EXE 打包 + SHA-256 校验
├── lib/
│   ├── Core.psm1                  # 纯判定逻辑（可离线单测）
│   ├── ClashApi.psm1              # Clash Controller REST 客户端
│   ├── SpeedMeter.ps1             # C# 测速核心（共享字节上限 / 预热计量 / 可取消）
│   ├── Config.psm1                # 配置迁移 / DPAPI（开发中，以实际交付清单为准）
│   └── Guard.psm1                 # 守护引擎（开发中，以实际交付清单为准）
├── tests/
│   ├── Run-OfflineTests.ps1       # T01–T20 离线验收
│   └── Mock-Controller.psm1       # 本地 Mock Controller（127.0.0.1 随机端口）
└── bridge/
    └── tests/
        ├── bridge-fix-offline-test.mjs  # 桥接修复离线验收（T1–T9）
        ├── cred-writer.mjs              # 并发凭据写入辅助
        ├── race-writer.mjs              # 并发读写辅助
        └── patch_tests.py               # 离线测试脚本补丁记录
```

> `Config.psm1`、`Guard.psm1` 仍在并行开发中，当前工作目录可能尚未包含；构建产物 `dist/`、`SHA256SUMS.txt`、`tool.ico` 等以实际交付清单为准。

## 3. 模块职责

| 文件 | 职责 |
|------|------|
| `ClashSpeedTest-v2.ps1` | 四个页签（测速 / 守护 / 节点档案 / 日志）、托盘菜单、后台 Runspace 调度、UI 线程队列消费；启动时强制 `Guard.Enabled=false`、默认 `ObserveOnly=true`，不打印 Secret |
| `lib/Core.psm1` | 纯判定：延迟分级、L0 采样状态、失败/低速/下载失败确认、基线、标签过滤、Pin 冲突、候选池、预算与各类闸门、验收/回滚计划、健康状态机、决策日志、DPAPI、原子持久化、日志轮转 |
| `lib/ClashApi.psm1` | 统一返回 `@{ Ok; Data; Error }`；GET 可重试、`PUT` 不重试以避免重复切换；提供版本探测、组/节点读取、当前节点、设置节点、延迟探测、连接字节统计；401/403 单独归类 |
| `lib/SpeedMeter.ps1` | C# 测速核心：多线程下载、全局 byte cap、预热段不计入速率、CancellationToken 可取消、结果含平均/峰值速率与停止原因 |
| `lib/Config.psm1`（开发中） | 配置迁移与持久化：旧 `config.json` 备份、DPAPI 加密保存 Secret、失败时保留原配置；以实际交付清单为准 |
| `lib/Guard.psm1`（开发中） | 守护循环：分级测速调度、状态机、闸门判定、切换与回滚执行、决策记录与预算事件；以实际交付清单为准 |
| `tests/Mock-Controller.psm1` | 纯本地 HTTP Mock：随机端口 20000–60000，仅监听 `127.0.0.1`，可切换 ok/unauth、注入延迟/连接字节、记录 PUT 切换 |
| `tests/Run-OfflineTests.ps1` | T01–T20 离线验收：延迟边界、滞留、低速、下载失败、标签/Pin、候选池、预算、byte cap、取消、空闲/冷却/限次、验收回滚、控制面故障、手动覆盖、Mock 隔离、REST 契约、DPAPI、日志字段 |
| `bridge/tests/*` | 桥接修复离线验收：锁原子性、只读取证、死 worker 检测、并发写、动态端口、四态区分、supervisor 自动重启、数据目录一致 |

## 4. 快速开始

### 4.1 运行源码

在 PowerShell 5.1 中：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\ClashSpeedTest-v2.ps1"
```

启动后先在"测速"页签点击**连接 / 读取节点**读取代理组，再点**手动测速**或**手动切换**。守护默认不启动，详见 `使用说明-v2.md`。

### 4.2 运行 EXE

若交付清单中包含 `ClashSpeedTest-v2.1.0.0.exe`，双击运行即可。**EXE 是否存在以实际交付清单为准**；构建脚本本身不会启动 EXE。

### 4.3 构建

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\build.ps1"
```

- 检测到可脚本调用的 PS2EXE 时：生成 `ClashSpeedTest-v2.1.0.0.exe`，并写入 `SHA256SUMS.txt`。
- 未检测到 PS2EXE 时：不伪造成功，退出码 0，在 `dist\ClashSpeedTest-v2-src-1.0.0` 写入源码副本和 `BUILD.txt`，其中包含准确的安装与打包命令：

```powershell
Install-Module -Name ps2exe -Scope CurrentUser -Force
Import-Module ps2exe
Invoke-PS2EXE -inputFile "ClashSpeedTest-v2.ps1" -outputFile "ClashSpeedTest-v2.1.0.0.exe" -version "1.0.0.0" -noConsole
Get-FileHash -Algorithm SHA256 -Path "ClashSpeedTest-v2.1.0.0.exe"
```

## 5. 配置迁移说明

- v2 使用**独立的新配置**，不覆盖稳定版 EXE、`config.json` 与备份。
- 迁移前先备份旧 `config.json`（由 `Config.psm1` 负责，开发中；以实际交付清单为准）。
- Secret 使用 **Windows 当前用户 DPAPI** 加密保存，解密失败时保留原配置；界面中密钥框以 `*` 掩码显示，**不打印、不回显、不写入明文日志**。只有勾选"记住配置"才保存 Secret。
- 出于安全默认，即使旧配置曾启用守护，启动时也会强制 `Guard.Enabled=false`，`ObserveOnly` 默认 `true`。
- 主要默认值（`New-ConfigV2`）：

| 分组 | 默认值 |
|------|--------|
| 连接 | Controller `http://127.0.0.1:9090`，代理 `http://127.0.0.1:7897`，`SaveConfig=false` |
| 测速 | 时长 4 秒、并发 2 流、L0 探测 `https://www.gstatic.com/generate_204`、单节点上限 1 MB |
| 延迟 | 硬上限 600 ms，警告区起点 300 ms，警告区滞留 300 秒且 ≥5 个连续样本 |
| 失败 / 低速 | 连续失败 3 次；低速 = max(8 Mbps, 基线中位数 × 40%)，连续 2 次确认；最小载荷 256 KB |
| 触发 | L0 间隔 30 秒，候选最多 3 个，节点缓存 15 分钟 |
| 预算 | 每日 100 MB，单次 20 MB，L1 1 MB / L2 10 MB / L3 30 MB |
| 切换 | 冷却 10 分钟、30 分钟最多 2 次、失败拉黑 30 分钟、手动换线让路 10 分钟 |
| 空闲 | 10 秒窗口内下行 ≤50 KB/s 视为空闲，≥200 KB/s 视为用户流量恢复 |
| 标签 | 默认排除 `🚫排除`；Only 为空表示不限制 |

## 6. 测试命令

### 6.1 主程序离线验收（PowerShell 5.1）

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\tests\Run-OfflineTests.ps1"
```

- 执行 T01–T20，输出逐条 `PASS` / `FAIL` 与 `SUMMARY: n PASS, m FAIL`；有 FAIL 时退出码为 1。
- 全程使用本地 Mock Controller（127.0.0.1 随机端口），**不连接真实 Clash、不连接真实代理、不执行真实换线**。
- 按当前开发记录，该套件已验证为 20 PASS / 0 FAIL；以实际运行输出为准。

### 6.2 桥接修复离线验收（Node.js）

```powershell
node ".\bridge\tests\bridge-fix-offline-test.mjs"
```

- T1–T9：锁与心跳原子性、连续只读握手、死 worker 检测与重启、并发写、防半截 JSON、动态端口刷新、四态区分、supervisor 自动重启、两端数据目录一致。
- 使用本地 Mock 网关，`status` 只读握手；不调用 `submit`、不创建真实任务、不投递测试消息。

## 7. 安全与隐私

| 项 | 说明 |
|----|------|
| Secret | 当前用户 DPAPI 加密（`DataProtectionScope.CurrentUser`），仅本机当前用户可解密；界面掩码显示，永不打印明文 |
| 升级隔离 | 所有新产物仅在 `v2-preview` 内，不覆盖旧 EXE / config / 备份；迁移前先备份旧配置 |
| 默认最小权限 | 守护默认关闭、仅观察默认开启；自动 PUT 需用户显式启用守护并关闭仅观察 |
| 切换保护 | 仅 Selector 组可切换；非 Selector（URLTest/Fallback/LoadBalance/Relay）只读 |
| 写入可靠性 | 配置原子写入（临时文件 + 替换 + 重试）；守护日志超过 2 MB 自动轮转 |
| 测试隔离 | 所有测试走本地 Mock：随机端口、127.0.0.1、不触碰用户真实 Clash 配置与活动节点 |
| 可追溯 | 决策日志逐条记录触发原因与证据，不含 Secret |

## 8. 已知限制与未完成项

- `Config.psm1`、`Guard.psm1` 尚在开发中，当前目录可能缺少这两个文件；主程序依赖它们才能完整运行，**以实际交付清单为准**。
- 最终 EXE 及 `SHA256SUMS.txt` 取决于构建环境是否具备 PS2EXE；未生成时交付源码包与 `BUILD.txt`，**不假装打包成功，SHA-256 以生成后的文件为准**。
- 非 Selector 代理组不能自动/手动切换（URLTest、Fallback、LoadBalance、Relay 等）。
- 手动测速针对当前代理端口的流量；要测某个具体节点，需先手动切换到该节点。
- 延迟来自 Controller 的 `/proxies/{name}/delay` 对 L0 探测地址的探测，需该地址可达；相对低速阈值需要至少 3 个成功样本才启用基线。
- 内存数据有上限：样本最多保留 2000 条、决策最近 10 条、日志面板显示最近 400 行。
- 日志轮转阈值 2 MB，保留 2 个历史文件。
- 托盘图标优先使用 `tool.ico`，缺失时回退到进程图标或系统默认图标。
- 仅支持 Windows PowerShell 5.1 + WinForms；C# 测速核心依赖 .NET Framework 编译器。

## 9. 版本信息

| 项 | 值 |
|----|----|
| 产品 | Clash 节点测速 / 自动切换工具 v2（preview） |
| 版本 | 1.0.0.0 |
| 主程序 | `ClashSpeedTest-v2.ps1` |
| 目标 EXE | `ClashSpeedTest-v2.1.0.0.exe`（以实际交付清单为准） |
| 校验文件 | `SHA256SUMS.txt`（构建生成后写入，不预置） |
| 最低环境 | Windows + PowerShell 5.1 |
| 离线验收 | 主程序 T01–T20；桥接 T1–T9 |

详细操作见同目录 `使用说明-v2.md`。
