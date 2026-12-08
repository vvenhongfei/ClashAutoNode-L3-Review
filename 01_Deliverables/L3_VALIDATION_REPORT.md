# L3 受控运行验证报告（VALIDATION）

- 任务书：`ROUND12_L3_R2_ONE_SHOT_WORK_ORDER.md`
- 正式运行：`run_20261208-112811`（2026-12-08 11:28:12–11:31:17，185 秒）
- 被测：`C:\ProgramData\ClashAutoNode-L3\bin\ClashAutoNode-v2.6.11.0.exe`（505,856 B，SHA `292E…D219`）
- 身份：`VVENHONGFEI2\ClashAutoNodeL3`（标准用户，非管理员）
- 证据目录：`L3_RUN_LOGS\run_20261208-112811\`

## 一句话结论

**这次唯一一次正式受控运行安全、干净地完成了：正常启动、正常退出（exit 0）、全程只读、零切换、零写请求、零崩溃、未超 10 分钟/20MB、生产数据与 runtime 哈希零变化。** 但按工单第 10.6 节"每项都要实际观察到"的严格口径，有几项因 `AutoRun=false`、Guard 关闭、未做故障注入而**未自然发生（NOT_OBSERVED）**，且进程级网络字节在标准用户下未采到有效值（用整机上界兜底，仍远低于预算）。因此本报告不把 NOT_OBSERVED 写成 PASS，总体记为 **RUN_COMPLETED / 安全硬指标 PASS（带证据局限）**，是否据此判定最终 L3 PASS 由设备所有者裁决；按工单禁止重跑，不补跑、不掩盖。

---

## A. 启动健康

| 项 | 结论 | 证据 / 说明 |
|---|---|---|
| A1 正常启动，无致命错误/模块加载失败 | **PASS** | preflight 全过；EXE 启动后持续运行 185s；data 目录无 `crash.log`；`run_summary.json` exitCode=0。此前配置启动阶段的 Core.psm1 执行策略问题已用进程级 `PSExecutionPolicyPreference=Bypass` 解决（不写注册表）。 |
| A2 单实例锁正常获取，无实例冲突 | **PASS** | 启动前 `ClashAutoNode*` 进程数=0；进程正常运行 185s 未因 Global mutex 冲突退出。 |
| A3 观察期稳定，无未捕获异常/致命崩溃 | **PASS（带说明）** | 无崩溃日志、无异常退出、exit 0。说明：未对应用做故障注入，"无未捕获异常"仅覆盖本次自然运行窗口。 |
| A4 正常退出，无残留进程 | **PASS** | 所有者手动关闭并选 Exit；`earlyExit=true`、`forcedKill=false`、`normalExit=true`；退出后 `residualProcesses=0`。 |

## B. 控制器连通

| 项 | 结论 | 证据 / 说明 |
|---|---|---|
| B1 经网关成功读取 API，鉴权正常 | **PASS** | 11:28:13 `/version=200`、`/proxies=200`(64,937B)、`/configs=200`、`/rules=200`；Secret 为隔离用户 DPAPI 解密（长度 10，明文不落盘）。 |
| B2 节点分组/列表非空，延迟可读 | **PASS** | `/proxies` 返回 64,937B，含 GLOBAL、🚀节点选择 及多个真实节点；运行器只读延迟采样 `GLOBAL / 🇺🇸美国06-0.1倍…` HTTP 200、`delay=164ms`（`delay_sample.json`）。控制器本身非空，未触发 E2。 |
| B3 隔离配置控制器/代理端口一致，现有控制器未改 | **PASS** | 配置 `Controller=http://127.0.0.1:9091`、`Proxy=http://127.0.0.1:7897`（应用读取的本地代理端口，非控制器）；9090 mihomo（PID 31080）全程未改监听/Secret/配置。 |

## C. 只读观测

| 项 | 结论 | 证据 / 说明 |
|---|---|---|
| C1 L0 探测可完成并记录可达性 | **PASS（执行方只读采样）**；应用自动 L0 定时器 **NOT_OBSERVED** | 运行器经 `/delay` 端点的 `gstatic generate_204` 探测成功（164ms）。`AutoRun=false` 下应用自身的 L0 周期任务未在网关产生可区分的独立请求（代理隧道流量不经 9091），故"应用自动 L0"未被直接观察。 |
| C2 延迟采样落记录、节点对应正确 | **PASS（执行方采样）**；应用内延迟历史 **NOT_OBSERVED** | `delay_sample.json` 记录时间、组、节点名、HTTP 码、delay、耗时；节点名经 URL 编码且与 `/proxies` 当前节点一致。应用在无切换/无自动运行时未写 `history.csv`，故"应用把延迟写入历史"这一行为本轮未观察到。 |
| C3 带宽采样 | **DISABLED / NOT_RUN** | 配置 `AutoRun=false`、Guard 关、五个自动切换开关全 false；无 SpeedMeter/百 MB 下载；工单明确 C3 不作为必需 PASS 项。 |
| C4 无写请求转发、无真实切换/组变更 | **PASS** | 阶段 C 网关 66 个请求全部为 GET，`forwardNonGet=0`、本地 REJECT/DENY=0；无任何 PUT/POST/PATCH/DELETE 到达 9090。退出后配置 `Group`/`LastGroup` 仍为 `🚀节点选择`。 |

> 说明：C1/C2 的样本由**运行器通过只读网关发起**（工单第 9 节允许"延迟采样/L0 探测"），不是所有者在 UI 手动点击，也不是应用自动任务。报告据此区分"外部只读采样成功"与"应用自身自动行为未观察"，不混为一谈。

## D. 状态持久化

| 项 | 结论 | 证据 / 说明 |
|---|---|---|
| D1 预期数据按设计落盘 | **部分 PASS + NOT_OBSERVED** | 退出时 `config.v2.json`（2334B，合法 JSON、Secret 已脱敏、安全字段保持）与 `config.v2.json.bak` 正常保存，`generation.json` 存在。`state.json`、`history.csv`、`journal`、`guard.log`、`backup\` 等**未生成**：本轮无切换、无测速、无 Guard 运行、无故障事件，按事件驱动设计没有可写内容。但正因未触发这些事件，**这些文件的写入路径本轮未被实际验证（NOT_OBSERVED）**，不宣称已验证。 |
| D2 无半截文件/写入异常 | **PASS** | 退出后 config 与 .bak 均为完整合法 JSON（2334B），generation 55B；无 crash/异常写入记录。 |
| D3 生产数据与 runtime 未被写入；测试数据/runtime 隔离 | **PASS** | 生产 data 139/139、runtime 130/130 pre/post 均 IDENTICAL；测试 data/runtime 均在 `C:\Users\ClashAutoNodeL3` 下；A3 对生产目录写探测为 ACCESS_DENIED。 |

## E. 异常容错（未自然发生，均 NOT_OBSERVED）

| 项 | 结论 |
|---|---|
| E1 控制器不可达时不崩溃、可降级 | **NOT_OBSERVED**（全程 200，未主动断控制器——工单禁止故障注入） |
| E2 空列表不崩溃 | **NOT_OBSERVED**（`/proxies` 非空） |
| E3 单点测速超时/失败不拖垮整体 | **NOT_OBSERVED**（唯一一次延迟探测成功，无失败样本） |

按工单要求，未为覆盖 E1–E3 而制造网络故障、改动生产节点或控制器。

## F. 预算与停止条件

- 时间 185s < 600s；最宽流量上界（物理网卡整机）8.366MB < 20MB，16MB 预警未触发；未发生工单第 11 节任一立即停止条件。
- 进程级 IO 计数器 72 个样本恒为 0，未能提供进程精确字节；已用网关精确值（2.3845MB）+ 物理网卡整机上界（8.366MB）替代，结论"未超限"在最保守口径下成立，但**流量归因精度有限**（见网络报告第 4 节）。

## G. 与工单字面"总体 PASS"的差距（必须由所有者裁决）

工单第 10.6 节要求 A1–A4、B1–B3、C1/C2/C4、D1–D3 全部 PASS，且 E 中实际观察到的行为符合标准。本轮：

- 安全硬指标（启动/退出/连通/只读/零切换/零写/隔离/生产零改动/预算）**全部满足**；
- 但 C1/C2 的"应用自身自动采样与历史落盘"、D1 的 history/state/journal 写入、E1–E3 均为 **NOT_OBSERVED**（因 AutoRun=false、Guard 关、无故障、未手动触发切换/测速）；
- 进程级精确流量归因缺失（整机上界兜底）；
- 未保存运行前后 `/proxies` 响应体快照，因此"代理组 now 字符串级前后一致"未做逐字节比对；不过"零写请求到达 9090 + 无切换操作 + 配置 Group/LastGroup 未变"已构成更强的行为证据。

因此本报告**不擅自盖"工单 10.6 全项 PASS"**。工程上可判定：**受控只读运行目标达成、无任何越界或损坏，L3 可作为"保守档只读验证通过（带未观察项与计量局限）"归档**；是否接受该结论、是否需要在不违反"仅一次正式运行"的前提下另行补充（工单禁止重跑，故只能由所有者决定是否另开授权），由设备所有者最终裁决。

## H. 过程偏差与透明记录

1. **两次进程启动**：10:30–10:32 为录入 DPAPI Secret 的配置性启动（只读、2.2053MB、已退出），11:28–11:31 为唯一正式运行；该分离已在阶段 C 操作单告知。
2. **Administrator 误跑 A3 两次**：被身份前置拦截，未启动 EXE；错误 profile 下的空模板保留未删（见 SETUP 报告第 9 节）。
3. **10:48:13 一次未完成的 `/version=401`**：发生在正式运行前，无 EXE 进程、无数据写入、无写请求，疑似一次未成功的启动尝试；不影响正式运行。
4. **runas 令牌会话**：非完整"切换用户"交互登录，但真实 profile/LocalAppData/DPAPI 均为隔离用户，等效满足 R2 隔离原理。
5. 建户 Description 超长、生产比对脚本大小写/列名、执行策略、标准用户 profile 访问异常等早期问题均已修复并保留原始报错与误报证据，未删除失败现场。
