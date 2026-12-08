# ClashAutoNode ROUND12 · L3 R2 受控运行最终报告

- 任务书：`ROUND12_L3_R2_ONE_SHOT_WORK_ORDER.md`（R2 隔离本地用户路径，一次性只读运行）
- 机器：`VVENHONGFEI2`（Windows 10 19045，AMD64，PowerShell 5.1）
- 正式运行：`run_20261208-112811`，2026-12-08 11:28:12–11:31:17，历时 **185 秒**
- 被测对象：`ClashAutoNode-v2.6.11.0.exe`（505,856 B，SHA-256 `292E42F058F0C3717D626EF2A898BD98861249CAA2234E1F4A3E27A12608D219`）
- 隔离身份：`VVENHONGFEI2\ClashAutoNodeL3`（标准用户，非管理员，SID `S-1-5-21-3415356490-1637949066-1524939409-1008`）
- 报告性质：执行方基于本机原始证据的独立归档；Secret、Authorization、密码均未写入任何文件。

---

## 0. 一页结论（先看这里）

**最终定性：`RUN_COMPLETED` —— 安全硬指标通过（带证据局限）。**

唯一一次正式受控运行**正常启动、正常退出（exit 0）、无残留进程、全程只读、零节点切换、零写请求到达 Mihomo、零崩溃、未触及 10 分钟 / 20MB 预算；隔离用户、隔离数据、隔离 runtime、生产资产零改动全部成立。**

但按工单第 10.6 节"每一项都要实际观察到"的严格字面，本次**不能盖"全项 PASS"**，原因有二：

1. `AutoRun=false`、Guard 自动执行关闭、未做故障注入，因此**应用自身的自动 L0/延迟历史写入、`state/history/journal` 等事件型落盘、异常容错 E1–E3 没有自然发生**，这些项如实标记为 `NOT_OBSERVED`，没有虚报为 PASS。
2. 标准用户会话下进程级网络字节计数器 72 个样本恒为 0，无法把流量精确归因到本进程；已用"网关精确字节 + 物理网卡整机上界"双重口径兜底，**"未超 20MB"在最保守口径下仍成立**，但归因精度有限。

**是否接受"带局限通过"作为 L3 最终结论，由设备所有者裁决。** 工单禁止重跑，执行方未擅自补跑、未做故障注入、未改任何配置；若要补齐 D1/E 等未观察项，需要所有者另行书面授权（属于新一轮，不是本次"仅一次"的延续）。

### 最终交付 EXE

- 路径：`L3_R2_DELIVERABLES\FINAL\ClashAutoNode-v2.6.11.0.exe`
- SHA-256：`292e42f058f0c3717d626ef2a898bd98861249caa2234e1f4a3e27a12608d219`
- 这是 ROUND12 **冻结产物的只读副本，未重新编译、未修改**；L3 运行的就是同一文件（与 `C:\ProgramData\ClashAutoNode-L3\bin\` 及 `15_exe_build\build_root\` 冻结源三方哈希一致）。
- 校验：`Get-FileHash .\ClashAutoNode-v2.6.11.0.exe -Algorithm SHA256`，或 `certutil -hashfile ClashAutoNode-v2.6.11.0.exe SHA256`。

---

## 1. 执行范围与未做事项

### 1.1 已在授权内完成

1. 创建标准本地用户 `ClashAutoNodeL3`，独立 profile / LocalAppData / DPAPI。
2. 建立 `C:\ProgramData\ClashAutoNode-L3\` 专用目录与最小 ACL；EXE 只读复制并核对哈希。
3. 隔离数据目录 `C:\Users\ClashAutoNodeL3\AppData\Local\ClashAutoNode-L3\data`（`CLASHAUTONODE_DATA`）。
4. 隔离 runtime 解包到该用户自己的 `...\ClashAutoNode\runtime\2.6.11.0-f04-5ae59e87\`。
5. 建立仅 loopback 的 GET-only 网关 `127.0.0.1:9091 → 127.0.0.1:9090`，一次性验收通过。
6. 隔离用户经应用正常 UI 录入控制器 Secret（DPAPI 归属该用户，明文不落盘）。
7. G1–G7 前置门槛全部 PASS 后，启动 EXE **一次**，只读采样并正常退出。
8. 采集网关、流量、进程、数据/runtime 差异、生产基线比对等证据，产出工单第 12 节 8 份交付物。

### 1.2 明确未做（工单禁止或需另行授权）

- 未修改冻结源码、未重建 EXE、未替换/覆盖任何旧 EXE、未安装或部署产品。
- 未改动 Mihomo/Clash Verge 的监听地址、端口、Secret、订阅、规则、代理组或生产配置。
- 未做任何真实节点切换、组选择变更、自动切换、带宽测速（C3 关闭）。
- 未对生产用户 data/runtime 做删除、覆盖、重命名、解包或清理。
- 未删除/禁用测试账户、未删除 profile 或证据目录（禁用账户需所有者另行决定）。
- 未为覆盖 E1–E3 而断控制器、改节点、制造故障或重跑。
- 未创建服务、计划任务、开机启动项、自动登录，未开放防火墙/远程访问，未给测试用户提权。

---

## 2. 产物身份一致性（G1）

| 位置 | 大小 | SHA-256（小写） | 时间 |
|---|---:|---|---|
| 冻结源 `15_exe_build\build_root\ClashAutoNode-v2.6.11.0.exe` | 505,856 | `292e42f0…08d219` | 2026-12-07 15:10:03 |
| 运行副本 `C:\ProgramData\ClashAutoNode-L3\bin\…exe` | 505,856 | `292e42f0…08d219` | 2026-12-07 15:10:03 |
| 最终交付 `L3_R2_DELIVERABLES\FINAL\…exe` | 505,856 | `292e42f0…08d219` | 2026-12-07 15:10:03 |

公开版本 `2.6.11.0`，内嵌构建戳 `2.6.11.0-f04-5ae59e87`。桌面旧 EXE（442,368 B，`6FE61761…C5E34`）与本次冻结产物不同，**未被触碰**。

---

## 3. 唯一一次正式运行的权威数值

来源：`L3_RUN_LOGS\run_20261208-112811\run_summary.json`。

| 维度 | 数值 / 事实 |
|---|---|
| 运行窗口 | 11:28:12.319 – 11:31:17.343，**185 秒**（上限 600 秒） |
| 进程 PID | 6096；退出码 **0**；`normalExit=true`、`forcedKill=false`、`earlyExit=true` |
| 退出后残留 | `residualProcesses=0`；收尾复核 `Get-Process ClashAutoNode*` 为 NONE |
| 网关请求 | 66 个 GET，转发字节 2,500,370 B（**2.3845 MB**）；非 GET 转发 **0**；本地 REJECT/DENY 0 |
| 物理网卡整机增量 | 8,772,262 B（**8.366 MB**，含其他程序；已排除虚拟网卡重复计数） |
| 进程级 IO | 72 个采样全部为 0（标准用户下 `Win32_PerfFormattedData` 未取到有效累计值），仅作局限说明 |
| 16MB 预警 / 20MB 硬上限 | 均未触发；未发生工单第 11 节任一停止条件 |
| 只读延迟样本 | 组 `GLOBAL`，节点 `🇺🇸美国06-0.1倍 | 电信联通移动推荐`，HTTP 200，delay **164 ms**，耗时 862 ms |
| 隔离数据目录变化 | 仅 `config.v2.json`、`config.v2.json.bak` 因退出时保存而哈希变化（同目录内、合法 JSON）；**无新增、无删除**；`generation.json` 存在 |
| 隔离 runtime | 13 个文件，位于 `C:\Users\ClashAutoNodeL3\AppData\Local\ClashAutoNode\runtime\2.6.11.0-f04-5ae59e87\`，与生产 runtime 分离 |
| 崩溃/异常 | 无 `crash.log`、无未捕获异常、无异常退出 |

> 说明：11:28 之前另有一次 10:30–10:32 的**配置性启动**（用于在隔离用户下录入 DPAPI Secret，只读、约 2.2MB、已正常退出），不属于"正式运行"；该分离已在阶段 C 操作单与 VALIDATION 报告 H 节透明记录。

---

## 4. 隔离与生产资产保护

### 4.1 隔离成立

- 运行身份 `VVENHONGFEI2\ClashAutoNodeL3`，`isAdmin=false`；管理员组复核仅 `Administrator`。
- `USERPROFILE=C:\Users\ClashAutoNodeL3`，`LOCALAPPDATA=C:\Users\ClashAutoNodeL3\AppData\Local`，与生产 `C:\Users\Administrator` 不同。
- `CLASHAUTONODE_DATA` 指向隔离数据目录；A3 对生产数据/runtime 写探测均为 `ACCESS_DENIED`。
- Secret 由隔离用户在 UI 录入，DPAPI 解密成功（长度 10，明文不落盘、不进报告）；未复制生产 DPAPI 密文。

### 4.2 生产零改动（pre/post 双比对）

- 生产根 `C:\Users\Administrator\AppData\Local\ClashAutoNode\`（数据文件直接在根下，`runtime\` 为子目录）：**139/139 文件 IDENTICAL**（`changed=0 removed=0 added=0`）。
- 生产 runtime：**130/130 IDENTICAL**。
- 收尾复核生产 `config.v2.json`：2575 B，SHA `7CC8C22F…F7032B`，最后写入时间仍为 **2026-12-02 18:17:09**，与基线一致。
- 桌面旧 EXE、冻结源、L1/L2 归档 `rev_round12_verify_archive.zip`（`d3589065…`）均未改动；verify 目录最新写入停在 2026-12-07 17:59。

---

## 5. 工单第 10 节判定汇总

详细证据与逐项说明见 `L3_VALIDATION_REPORT.md`。

| 项 | 结论 | 要点 |
|---|---|---|
| A1 正常启动、无致命错误 | **PASS** | preflight 全过，运行 185s，无 crash.log；早期 Core.psm1 执行策略问题以进程级 Bypass 解决（不改注册表） |
| A2 单实例锁 | **PASS** | 启动前无既有实例，运行中无 mutex 冲突退出 |
| A3 观察期稳定 | **PASS（限定窗口）** | 无异常/崩溃；未做故障注入，不覆盖窗口外情形 |
| A4 正常退出、无残留 | **PASS** | exit 0、非强杀、残留 0 |
| B1 网关读取 + 鉴权 | **PASS** | `/version`、`/proxies`、`/configs`、`/rules` 均 200；DPAPI 正常 |
| B2 分组/节点非空、延迟可读 | **PASS** | `/proxies` 64,937 B；延迟样本 164ms |
| B3 配置地址/端口一致、控制器未改 | **PASS** | 控制器指向 9091，本地代理 7897；9090 mihomo 未改 |
| C1 L0 探测 | **外部采样 PASS；应用自动 L0 = NOT_OBSERVED** | 运行器经只读 delay 端点探测成功；AutoRun=false 下应用自身周期任务未产生可区分请求 |
| C2 延迟落记录、对应正确 | **外部采样 PASS；应用内历史 = NOT_OBSERVED** | `delay_sample.json` 字段完整；无切换/自动运行时未写 history.csv |
| C3 带宽采样 | **DISABLED / NOT_RUN** | 工单明确不作为必需 PASS；未启动 SpeedMeter |
| C4 零写转发、零切换 | **PASS** | 66 请求全 GET，非 GET 转发 0；退出后 Group/LastGroup 仍为 `🚀节点选择` |
| D1 预期文件落盘 | **部分 PASS + NOT_OBSERVED** | config/.bak/generation 正常；state/history/journal/guard.log/backup 因无对应事件未生成，其写入路径未被实际验证 |
| D2 无半截文件/写异常 | **PASS** | config 与 .bak 均为完整合法 JSON |
| D3 生产与测试隔离 | **PASS** | 生产 139/139、runtime 130/130 IDENTICAL；测试数据/runtime 均在隔离用户下 |
| E1 控制器不可达容错 | **NOT_OBSERVED** | 全程 200；工单禁止主动断控制器 |
| E2 空列表容错 | **NOT_OBSERVED** | `/proxies` 非空 |
| E3 单点超时/失败容错 | **NOT_OBSERVED** | 唯一延迟样本成功，无失败样本 |

**总体判定**：安全硬指标（A/B/C4/D2/D3、预算、生产保护、零写零切换）全部满足；但 C1/C2 的"应用自动行为"、D1 的事件型落盘、E1–E3 为 `NOT_OBSERVED`，故**不构成工单 10.6 字面的"全项 PASS"**。

---

## 6. 计量口径与局限（如实说明）

- **网关精确口径**：仅统计经 9091 转发的 GET，2.3845 MB；这是本程序 API 流量的精确下界。
- **整机上界口径**：物理网卡 8.366 MB，包含同机其他程序，且可能含代理隧道流量，是保守上界。
- **进程级口径缺失**：标准用户会话下 `Win32_PerfFormattedData` 的 IO 字节采样恒为 0（原因未深究，未为此改动系统或提权）。因此无法把整机流量精确归因到 `ClashAutoNode` 进程；但无论哪种口径都远低于 20MB，结论"未超限"稳健。
- 计量方案在启动前确定（`measure_network.ps1`），运行中未更换口径；16MB 预警未触发。

---

## 7. 过程偏差（透明记录，详见 VALIDATION 报告 H 节）

1. 10:30–10:32 为录入 Secret 的配置性启动，与 11:28 的唯一正式运行分离。
2. Administrator 误跑 A3 两次，被身份前置拦截、未启动 EXE；其误建空模板保留在 `C:\Users\Administrator\AppData\Local\ClashAutoNode-L3\data\`（非生产目录，1026 B）。
3. 正式运行前 10:48:13 有一次未完成的 `/version=401`，无 EXE 进程、无数据写入、无写请求。
4. 隔离以 `runas` 令牌会话执行（非完整"切换用户"交互登录），但真实 profile/LocalAppData/DPAPI 均归属隔离用户，等效满足 R2 隔离原理。
5. 建户 Description 超长、生产比对脚本大小写与 CSV 列名、执行策略、标准用户访问生产 profile 被拒等早期问题均已修复，原始报错与误报证据保留，未删除失败现场。

---

## 8. 交付物清单（工单第 12 节）

目录：`C:\Users\Administrator\Desktop\ClashAutoNode-Work\16_l3_validation\L3_R2_DELIVERABLES\`

| # | 文件 | 内容 |
|---|---|---|
| 1 | `L3_R2_SETUP_REPORT.md` | 账户、隔离路径、ACL、EXE 副本、runtime/data 路径 |
| 2 | `L3_PRE_GATE_RESULT.md` / `.json` | G1–G7 一次性门槛结果（ALL_PASS）与证据位置 |
| 3 | `L3_READONLY_GATEWAY_REPORT.md` | 监听/上游/GET 白名单/非 GET 拒绝/无 Secret 日志摘要 |
| 4 | `L3_RUN_LOGS/` 与 `L3_RUN_LOGS.zip` | 运行、网关、配置（脱敏）、基线/比对、门槛、计量等 27 个文件 |
| 5 | `L3_NETWORK_BUDGET_REPORT.md` | 计量口径、前后读数、耗时、预警与上限结论 |
| 6 | `L3_ASSET_PROTECTION_REPORT.md` | 生产 data/runtime、旧 EXE、冻结源、历史归档未改 |
| 7 | `L3_VALIDATION_REPORT.md` | A/B/C/D/E 逐项结论、总体限定、偏差与局限 |
| 8 | `L3_EVIDENCE_MANIFEST.txt` | 全部证据相对路径、大小、SHA-256、时间（无 Secret） |
| 新增 | `FINAL\ClashAutoNode-v2.6.11.0.exe` | 最终冻结 EXE 交付副本 |
| 新增 | `FINAL\ClashAutoNode-v2.6.11.0.exe.sha256`、`校验方法.txt` | 完整性校验值与操作说明 |
| 新增 | `L3_R2_FINAL_REPORT.md` | 本最终报告 |
| 新增 | `scripts\`（14 个 ps1/cmd） | 建户、A3、网关、计量、门槛、运行器、比对等可复现脚本 |

---

## 9. 收尾状态（本次归档时已执行）

- `ClashAutoNode` 进程：**无残留**。
- 隔离用户交互会话：无（`query user` 仅 Administrator 控制台会话；runas 令牌已随进程结束），无需强制注销。
- 临时只读网关（原 PID 33812，9091）：**已停止**，9091 不再监听；停止前网关日志与归档副本 SHA-256 一致（`231F324B…6096AF`，11,980 B）。
- 测试账户 `ClashAutoNodeL3`：**保留、启用**（未删除、未禁用）；profile、数据、runtime、`C:\ProgramData\ClashAutoNode-L3` 证据全部保留。
- Clash Verge / Mihomo：未做任何改动；测试前后代理组状态由"零写请求 + 无切换操作 + 配置 Group/LastGroup 未变"共同证明未被 API 改变。
- 未执行安装、发布、替换、部署或生产启用。

---

## 10. 需设备所有者决定的事项

1. **最终结论接受度**：是否接受"安全硬指标通过、但 D1/E 等为 NOT_OBSERVED"作为 L3 最终归档结论；若要求工单 10.6 字面全项 PASS，需要另开授权，在新一轮中通过受控触发（如允许一次切换/测速以产生 history/state/journal，或在隔离环境做不影响生产的故障注入）补齐观察——这超出本次"仅一次、零切换、零故障注入"的授权，执行方不会自行重跑。
2. **测试账户处置**：是否禁用或删除 `ClashAutoNodeL3` 及其 profile（工单要求由所有者决定，执行方未擅自处理）。
3. **控制器 Secret 轮换**：所有者曾在截图中明文露出控制器密钥，建议事后在 Clash Verge 中轮换；本报告与全部证据仅含 `dpapi:` 前缀、长度与解密布尔，无明文。
4. **证据保留期限**：`C:\ProgramData\ClashAutoNode-L3` 与本交付目录默认保留，待所有者确认后再清理。

---

## 11. 证据可复现性

- 运行数值以 `L3_RUN_LOGS\run_20261208-112811\run_summary.json` 与 `gateway.log` 为准。
- 生产比对以 `prod_compare_data/runtime_*_post_20261208-113241.json`（均 `IDENTICAL`）为准。
- 全部文件哈希、大小、时间见 `L3_EVIDENCE_MANIFEST.txt`。
- 复现校验：对 `FINAL\ClashAutoNode-v2.6.11.0.exe` 执行 `Get-FileHash`，应得到 `292e42f058f0c3717d626ef2a898bd98861249caa2234e1f4a3e27a12608d219`。
