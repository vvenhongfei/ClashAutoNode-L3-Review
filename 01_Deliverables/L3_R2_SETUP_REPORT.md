# L3 R2 阶段 A 系统准备报告（SETUP）

- 生成时间：2026-12-08 11:35（UTC+8）
- 任务书：`ROUND12_L3_R2_ONE_SHOT_WORK_ORDER.md`（R2 隔离本地标准用户）
- 结论：**阶段 A 准备完成，G1–G7 全部 PASS（见 `L3_PRE_GATE_RESULT.md`）**

> 本报告只记录系统准备事实。密码、Secret 明文、Authorization 头均未写入任何文件；Secret 仅记录 `dpapi:` 前缀、密文长度与解密布尔值。

## 1. 机器与执行环境

| 项 | 值 |
|---|---|
| 计算机 | VVENHONGFEI2 |
| 操作系统 | Windows 10 专业工作站版 19045（AMD64） |
| PowerShell | 5.1.19041.7291（CLR 4.0.30319.42000）；构建/复核均用 `%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe` |
| 生产用户 | Administrator（SID 尾号 …1001，管理员） |
| 测试用户 | ClashAutoNodeL3（见下） |

## 2. 隔离标准用户

| 项 | 值 / 证据 |
|---|---|
| 用户名 | `VVENHONGFEI2\ClashAutoNodeL3` |
| SID | `S-1-5-21-3415356490-1637949066-1524939409-1008` |
| 账户启用 | true（`setup_user_20261208-101703.json`） |
| 是否管理员 | **false**；显式排除 Administrators 组（`isAdminMember=false`） |
| 密码 | 由设备所有者在本机 `Read-Host -AsSecureString` 两次输入；**未写入脚本/日志/JSON/聊天**（`passwordStored=false`） |
| 密码策略 | PasswordNeverExpires；未启用自动登录 |
| 真实 profile | `C:\Users\ClashAutoNodeL3`（首次交互/runas 登录后生成） |
| 登录方式 | 所有者以 `runas /user:ClashAutoNodeL3` 令牌会话运行（等效隔离：真实 profile、真实 LocalAppData、CurrentUser DPAPI）。**如实说明：这是 runas 令牌会话，不是完整的"切换用户"交互登录桌面**；进程内未伪造 `LOCALAPPDATA`。 |

建户过程的一次失败已保留：首次运行因 `New-LocalUser -Description` 超过 48 字符校验（账户当时未创建），将描述缩短为 `L3 R2 isolated standard test user`（33 字符）后成功。

## 3. 程序目录与 ACL

根目录：`C:\ProgramData\ClashAutoNode-L3\`

| 子目录 | 权限（最小化） |
|---|---|
| `bin\` | Administrators/SYSTEM 完全控制；`ClashAutoNodeL3` 只读+执行（RX） |
| `scripts\` | 同上，测试用户 RX |
| `evidence\` | Users 读取执行（RX）；`evidence\l3user\` 对 `ClashAutoNodeL3` 授予修改（M），用于写入运行证据 |

ACL 由 `stageA2_create_user.ps1` 配置，证据见 `setup_user_20261208-101703.json` 与 `icacls` 输出（本报告生成时复核）。

## 4. 被测 EXE 只读副本

| 项 | 值 |
|---|---|
| 副本路径 | `C:\ProgramData\ClashAutoNode-L3\bin\ClashAutoNode-v2.6.11.0.exe` |
| 大小 | 505,856 B |
| SHA-256 | `292E42F058F0C3717D626EF2A898BD98861249CAA2234E1F4A3E27A12608D219` |
| 公开版本 / 内嵌戳 | 2.6.11.0 / `2.6.11.0-f04-5ae59e87` |
| 冻结源（未改动） | `C:\Users\Administrator\Desktop\ClashAutoNode-Work\15_exe_build\build_root\ClashAutoNode-v2.6.11.0.exe`，哈希一致 |
| 桌面旧 EXE（未改动） | `C:\Users\Administrator\Desktop\clash测速软件\ClashAutoNode-v2.6.11.0.exe`，442,368 B，`6FE617613F672E3EA75D4C2C085F0CA85AB97720E5965A4A0DA21B2D6C5C5E34` |

复制后仅做一次身份一致性核对（哈希相等），未重新构建、未替换、未覆盖任何旧文件。

## 5. 数据目录隔离（CLASHAUTONODE_DATA）

- 测试数据目录：`C:\Users\ClashAutoNodeL3\AppData\Local\ClashAutoNode-L3\data`
- 进程级环境变量：`CLASHAUTONODE_DATA=%LOCALAPPDATA%\ClashAutoNode-L3\data`（由启动 cmd 在目标用户会话内 `set`，不写系统/用户注册表）。
- 该目录对测试用户可写（写探针通过）；正式运行退出后含：
  - `config.v2.json`（2334 B，退出时保存，Secret 为 `dpapi:` 前缀）
  - `config.v2.json.bak`（2334 B）
  - `generation.json`（55 B）
- 生产数据根：`C:\Users\Administrator\AppData\Local\ClashAutoNode`（基线 139 个文件，含 runtime 130 个）。测试用户对其 `Test-Path`/写入均返回 `ACCESS_DENIED`（A3 证据）。

## 6. Runtime 隔离（真实 LocalAppData）

- 测试 runtime：`C:\Users\ClashAutoNodeL3\AppData\Local\ClashAutoNode\runtime\2.6.11.0-f04-5ae59e87\`（13 个文件，含 `lib\Core.psm1` 等），由程序在测试用户自己的 LocalAppData 解包。
- 生产 runtime：`C:\Users\Administrator\AppData\Local\ClashAutoNode\runtime`（130 个文件），本轮 pre/post 哈希比对均 IDENTICAL，未被删除/覆盖/解包/清理。
- 说明：A3 早期输出的 `runtimeExistsBefore=false` 是路径名口径问题——脚本写死的是不带构建戳的 `runtime\2.6.11.0`，实际目录带戳 `2.6.11.0-f04-5ae59e87`；G3 以实际带戳目录为准。

## 7. Secret / DPAPI

- 未复制生产用户的 DPAPI 密文。
- 在 `ClashAutoNodeL3` 会话中通过应用正常配置入口录入控制器 Secret；A3 验证：`secretState=DPAPI_OK`、`secretDpapiDecryptOk=true`、明文长度 10（**不记录明文**）。
- 落盘配置中 Secret 为 `dpapi:` 前缀（密文长度 314），DPAPI 作用域为 CurrentUser。
- 所有者曾在聊天截图中短暂露出过控制器密钥明文；该明文未进入任何证据文件。建议测试结束后由所有者自行轮换该控制器 Secret（本报告不记录、不代操作）。

## 8. 执行策略与启动方式

- 测试用户默认执行策略为 Restricted，导致首次配置启动报 `Required module failed to load: Core.psm1`。
- 处置：仅在启动 cmd 内设置进程级 `PSExecutionPolicyPreference=Bypass`（不写注册表、不扩大权限、不影响生产用户）。PS5.1 实测该进程变量可让 `Import-Module` 成功。
- 启动入口（均在目标用户会话内 set 环境变量）：
  - `scripts\l3_config_launch_and_verify.cmd`（配置性启动，仅录入 Secret）
  - `scripts\l3_run_once.cmd`（阶段 C 唯一正式运行）
  - Administrator 侧 `run_l3_run_as_admin.cmd` / `run_l3_config_as_admin.cmd` / `run_l3_prepare_as_admin.cmd`（runas 提令牌）

## 9. 过程中的误操作与保留现场（不掩盖）

1. 建户首次因 Description 超长失败，账户未建成；修正后成功。
2. 所有者曾两次在 **Administrator** 会话误跑 A3：身份前置检查拦截（`user_prepare_BLOCKED_20261208-102009.json`），未启动 EXE；其中一次在错误 profile 生成空模板 `C:\Users\Administrator\AppData\Local\ClashAutoNode-L3\data\config.v2.json`（1026 B）。该目录**不是**生产目录 `ClashAutoNode`，按"保留失败现场"要求未删除，仅在此记录。
3. 为满足"Secret 必须在启动前由隔离用户 DPAPI 建立"，在正式运行前进行过一次**仅配置、不观测/不切换**的启动（10:30–10:32，详见网关报告）。该次不计入 10 分钟/20MB 正式预算；阶段 C（11:28–11:31）才是唯一一次正式受控运行。两次进程启动的口径已在阶段 C 操作单中向所有者明示。

## 10. 阶段 A 交付证据索引

- `L3_RUN_LOGS\setup_user_20261208-101703.json`
- `L3_RUN_LOGS\user_prepare_20261208-103238.json`（最终 A3，无 blocker）
- `L3_RUN_LOGS\user_prepare_BLOCKED_20261208-102009.json`（误跑拦截）
- `L3_RUN_LOGS\prod_data_baseline_*.csv` / `prod_runtime_baseline_*.csv`
- `L3_RUN_LOGS\prod_compare_*_pre_*.json`（运行前比对）
- `L3_PRE_GATE_RESULT.md` / `.json`
- `scripts\`（A1/A2/A3、网关、计量、门槛、运行器等全部脚本）
