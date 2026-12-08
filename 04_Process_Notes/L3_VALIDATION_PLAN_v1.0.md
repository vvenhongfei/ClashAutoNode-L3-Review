# L3 独立验证方案 v1.0（正式版草案）

- 阶段：ROUND12 · L3 生产运行验证（方案审查阶段）
- 状态：**待老板书面授权；L3 仍为 NOT_STARTED，未启动 EXE、未做切换、未部署。**
- 日期：2026-12-08（Asia/Shanghai）
- 上一版：`L3_VALIDATION_PLAN_DRAFT.md`（保留为历史，本版取代其冲突表述）

---

## 0. 相对草案的修订记录

| 编号 | 老板审查意见 | 本版处理 |
|---|---|---|
| R1 | Runtime 是最大阻断项：`CLASHAUTONODE_DATA` 不能隔离 runtime，启动会删除重建 `runtime\2.6.11.0`，与"禁止改写生产 runtime"冲突 | 新增第 3 节专项评估；在 runtime 隔离方案选定前，L3-Pre 不通过、不提交运行授权 |
| R2 | D3 判据有歧义 | 改写为：必须设置 `CLASHAUTONODE_DATA`；可隔离数据全部落指定目录；生产数据目录关键文件哈希+时间戳前后一致；runtime 单独记录，不混入数据隔离 PASS（见 5.3） |
| R3 | 网络预算需硬约束，不能只靠程序内部配置 | 新增第 6 节：外部计量总流量 ≤20 MB、总观察 ≤10 分钟、C3 带宽采样默认关闭、超限立即停止、失败重试流量计入 |
| R4 | 四项决策基准 | 采纳：①优先独立隔离环境；②本轮禁止一切切换/自动切换/改组/非只读控制器操作；③20MB/10min、C3 关；④不接受重建现有 runtime，先解决隔离 |
| R5 | 增加 L3-Pre 前置门槛 | 新增第 7 节，六项全部 PASS 才允许提交正式运行授权 |

---

## 1. 阶段定性与被测对象

- L1 产物完整性 **PASS**、L2 嵌入资源完整性 **PASS**（结论不变，证据见 `rev_round12_verify_archive.zip`，SHA-256 `d3589065725a6a68a313e3b02a83d65634f06d8b084d6094a40afee3ea484f37`）。
- L3 生产运行验证 **NOT_STARTED**。L1/L2 通过不推导 L3 通过，更不构成部署许可。
- 被测 EXE：`15_exe_build\build_root\ClashAutoNode-v2.6.11.0.exe`，505,856 B，SHA-256 `292e42f058f0c3717d626ef2a898bd98861249caa2234e1f4a3e27a12608d219`。
- 本轮不重新构建、不改冻结/产品源码、不覆盖桌面旧 EXE、不联网下载依赖、不部署。

---

## 2. 冻结源码复核结论（只读静态审查）

### 2.1 启动与模块加载

- 入口 `ClashSpeedTest-v2.ps1`：先加载 WinForms/Drawing，再按顺序导入 10 个模块与 `SpeedMeter.ps1`；任一失败弹框并 `exit 1`。
- 单实例全局互斥锁 `ClashAutoNode-v2`：已有实例时新进程弹提示并 `exit 0`，不会双实例抢切换。
- 启动时强制 `$script:Cfg.Guard.Enabled = $false`（主脚本 256 行），Guard 仅在用户手动勾选"启用守护"时才 `Start-GuardJob`（5438-5448 行）。**默认不会自动启动 Guard 切换循环。**

### 2.2 数据目录（可隔离）

- `Initialize-V2Paths`（Config.psm1 7-66 行）：环境变量 `CLASHAUTONODE_DATA` 非空时，`config.v2.json / state.json / tags.json / history.csv / guard.log / crash.log / backup\` 全部写入该目录；并做一次性"复制（非移动）"旧 portable 数据迁移。
- 未设置时默认 `%LOCALAPPDATA%\ClashAutoNode`。

### 2.3 Runtime 解包目录（不可用环境变量隔离）——阻断项

- `Get-RuntimeBaseDir`（主脚本 47-52 行）固定取 `[Environment]::GetFolderPath(LocalApplicationData)\ClashAutoNode\runtime`，**无环境变量开关**；全仓仅一处定义、一处解包调用、一处错误提示引用。
- `Expand-EmbeddedRuntime`（54-88 行）：目标版本目录存在但 `.stamp` 不匹配或 `lib\Core.psm1` 缺失时，会先 `Remove-Item -Recurse -Force` 删除该版本目录再重建；stamp 与 Core 均匹配时直接复用、不删除。
- **实测（PS 5.1.19041.7291，只读探针，未启动 EXE）**：进程内修改 `$env:LOCALAPPDATA` 后，`[Environment]::GetFolderPath(LocalApplicationData)` 仍返回真实 `C:\Users\Administrator\AppData\Local`。即进程级环境变量重定向对该 API 无效，runtime 仍落真实生产目录。
- 结论：`CLASHAUTONODE_DATA` 只能隔离数据，**不能隔离 runtime**；在"不改源码、不重建、不删改生产 runtime"约束下，无法仅靠环境变量让 runtime 完全不触碰生产目录。

### 2.4 网络请求范围（只读 / 写操作边界）

- 控制器基址 `http://127.0.0.1:9090`，当前仅监听 `127.0.0.1:9090`（mihomo，PID 31080，只读查询）。
- `ClashApi.psm1` 中只读方法：`GET /version`、`GET /proxies`、`GET /rules`、`GET /proxies/{name}`、`GET /proxies/{name}/delay`、`GET /connections`。
- 唯一写方法：`Set-Node` → `PUT /proxies/{group}`（117-142 行），带组类型闸门（仅 Selector/URLTest）、5s 超时、不自动重试。
- `PUT` 的调用面：自动优选 Job（主脚本 1967/2271/2350/2480 等）、Guard 循环（Guard.psm1 294/326/343/361）、手动切换（2553）、测速临时切换/还原（929/955/974、1189/1230）、崩溃恢复（Recovery.psm1 245）。
- 外部轮询定时器 `extTimer`（5788-5829 行）每 3 秒 `GET /proxies/{group}` 检测外部切换，仅在检测到变化时向隔离数据目录追加 `journal\external.jsonl`，**不发 PUT**。
- 注意：`GET /proxies/{node}/delay` 会让内核发起一次到该节点的探测流量，但**不改变代理组选择**，属只读探测；带宽采样（C3）在程序内可能伴随临时切换（measure/restore），本轮默认关闭 C3 以彻底规避。

### 2.5 自动切换的默认行为（必须显式关闭）

- 默认配置 `AutoRun=$true`（Core.psm1 14 行）、`Guard.Enabled=$false`、`ObserveOnly=$true`。
- UI 定时器在 `AutoRun -and AutoSwitchDesired` 且满足节拍时，会自动勾选自动切换并 `Start-AutoJob`（主脚本 5761-5772 行）；AutoJob 决策通过 preflight 后可发起 PUT（1967 行等）。
- 因此"零切换"不能只依赖决策门禁，必须在隔离配置中**显式 `AutoRun=$false`**，且测试期间不点击任何"开始测速/自动优选/切换"按钮。Guard 因默认关闭且启动强制关闭，不会自启。

### 2.6 退出与残留

- 关窗弹出"托盘/退出/取消"三选一（5587-5639 行）：选"托盘"会最小化并继续后台运行；选"退出"才停止 AutoJob/GuardJob/Job、保存配置、释放托盘。
- 测试结束必须显式选择"退出"，并复核无残留本工具进程；不得用强杀作为常规退出方式（强杀可能跳过最终状态保存，仅在进程无响应时作为兜底并记录）。

---

## 3. Runtime 隔离方案评估（阻断项，需老板决策）

在"不改产品源码、不重新构建、不删除/改写生产 runtime、不擅自启用系统功能"的前提下，候选路径如下。

| 方案 | 做法 | 隔离程度 | 代价 / 风险 | 结论 |
|---|---|---|---|---|
| R1 Windows 沙箱 | 启用 `Containers-DisposableClientVM`，在一次性沙箱内运行 | 最高，宿主 runtime/profile 完全不碰 | 功能当前 **Disabled**，启用属系统变更且可能需重启；沙箱默认独立网络，访问宿主 `127.0.0.1:9090` 需改 Clash 监听或端口转发（会改动生产代理配置）；DPAPI Secret 需在沙箱内重配 | 可行但成本高，需单独授权启用与网络改造 |
| R2 隔离本地用户 | 新建专用本地用户，以该用户运行；其 `LocalAppData` 独立，runtime 解包到该用户目录 | 高，不碰 Administrator 生产 runtime | 需授权创建本地用户；EXE 需复制到该用户可读位置（如 `C:\Users\Public`，只读复制、哈希不变）；控制器 Secret 为 Administrator DPAPI 加密，隔离用户无法解密，需在隔离用户下重配（同机 loopback 可达 9090，无需改 Clash 监听） | **推荐**，系统变更最小、网络无需改造 |
| R3 源码加 runtime 覆盖开关 | `Get-RuntimeBaseDir` 增加 `CLASHAUTONODE_RUNTIME` 等覆盖 | 最干净、可长期复用 | 属产品源码变更，须重新走 RC 审查、重新构建并重做 L1/L2，产物哈希会变；超出本轮 L3 授权 | 长期正解，本轮不做 |
| R4 只读复用现有 runtime | 依赖 stamp 匹配直接复用 `runtime\2.6.11.0`，不删除、不写入 | 低：不删除/不重建，但测试进程仍加载生产 runtime 目录 | 与"不修改生产 runtime"的字面口径需澄清；存在被程序写入 `.stamp`/日志等边界可能 | 不推荐；仅在老板书面接受"只读加载、零写入"并经实测确认后可作备选 |
| R5 junction 重定向 / 进程级 LOCALAPPDATA | 移动真实 runtime 建联接，或改环境变量 | — | 移动/改名生产目录违反禁止项；env 重定向已实测无效 | 排除 |

**当前建议**：优先 **R2 隔离本地用户**；若老板更看重一次性销毁与最高隔离，可选 R1（需另行授权启用功能与网络改造）。在 R1/R2/R3/R4 任一被书面选定并验证前，L3-Pre 第 3 项"Runtime 不覆盖现有生产目录"保持 FAIL，**不提交正式运行授权、不启动 EXE**。

---

## 4. 隔离数据目录与生产数据保护（修正 D3）

### 4.1 必须设置数据隔离

- 启动前必须设置 `CLASHAUTONODE_DATA=<隔离数据目录>`（建议 `16_l3_validation\iso_data\`），并在启动后核对：`config.v2.json / state.json / tags.json / history.csv / guard.log / crash.log / backup\ / journal\` 等均落在该目录。
- 隔离目录内放置**测试专用配置**（执行前生成并记录哈希）：至少 `AutoRun=false`、`Guard.Enabled=false`、`Guard.ObserveOnly=true`；控制器地址 `http://127.0.0.1:9090`；不启用带宽采样。该配置仅用于测试，不回写生产配置。

### 4.2 生产数据前后对照（D3 修正版）

- 测试前对 `%LOCALAPPDATA%\ClashAutoNode` 下既有文件（`config.v2.json`、`config.v2.json.bak`、`state.json`、`generation.json`、`history.csv`、`retest.json`、`journal\` 等）记录大小、修改时间、SHA-256。
- 测试后逐项复核：**哈希与时间戳必须与测试前完全一致**（只读复用、不被改写）。
- 若任一生产数据文件变化，判 D3 FAIL 并保留现场。
- **runtime 单独记录**：runtime 目录是否被读取/写入/重建，按第 3 节选定方案单独出结论；不得用"数据目录已隔离"代替"runtime 未被触碰"。

---

## 5. L3 验证项（保守只读档，C3 关闭）

> 本轮只做启动健康、控制器只读连通、只读延迟探测、状态持久化、异常兜底；不做任何节点切换、自动切换、改组、带宽采样。

| 组 | 编号 | 检查项 | 通过标准 |
|---|---|---|---|
| A 启动健康 | A1 | 进程拉起 | 正常启动，无模块加载失败/致命弹窗 |
| | A2 | 单实例锁 | 锁正常获取，无"已在运行"退出 |
| | A3 | 运行稳定 | 驻留期间无未捕获异常、无崩溃日志新增致命记录 |
| | A4 | 可控退出 | 经"退出"正常结束，无残留进程 |
| B 控制器只读连通 | B1 | API 可达 | `GET /version`、`GET /proxies` 成功，鉴权通过 |
| | B2 | 节点枚举 | 分组/节点列表非空、名称解析正常 |
| | B3 | 配置一致 | 控制器地址、代理端口与测试配置一致 |
| C 只读探测 | C1 | L0 探测 | 对候选节点完成 `GET /delay` 探测并记录可达性（不改变代理组） |
| | C2 | 延迟记录 | 延迟样本与节点对应正确、落隔离目录 |
| | C3 | 带宽采样 | **默认关闭，不执行**（避免 measure/restore 临时切换与大流量） |
| | C4 | 零切换 | 全程无 `PUT /proxies`、无代理组变化、无自动/手动切换动作（以控制器侧前后节点与请求日志双重确认） |
| D 持久化 | D1 | 隔离落盘 | state/history/journal 等按预期写入隔离目录，无半截文件 |
| | D2 | 一致性 | 内存观测与落盘一致，原子写正常 |
| | D3 | 生产未污染 | 生产数据文件哈希+时间戳前后一致；runtime 按选定方案单独结论 |
| E 异常兜底 | E1 | 控制器不可达 | 不崩溃、不反复弹窗，有可读错误与降级状态 |
| | E2 | 空节点列表 | 不异常退出，记录可追溯 |
| | E3 | 探测超时 | 单点失败计入统计，不拖垮整体 |

---

## 6. 网络与时间硬预算（外部计量，不依赖程序内部配置）

- **总下行流量 ≤ 20 MB**（含失败重试、探测、带宽采样等一切网络流量；C3 关闭后主要为节点列表与少量 delay 探测）。
- **总观察时长 ≤ 10 分钟**（从进程启动到退出）。
- 外部计量方式：优先用进程级网络统计（如 `Get-NetTCPConnection`/性能计数器或隔离环境流量计数），并以控制器/代理日志交叉核对；不得只依赖 config 内 `PerRunMB/L3MaxMB`。
- 任一阈值达到 80% 时预警；**达到上限立即停止测试并退出**，已产生的重试流量计入预算。
- 超时/失败重试不得无限进行；单次探测超时沿用程序默认（delay 6s 级），不额外放大。

---

## 7. L3-Pre 前置门槛（六项全部 PASS 才提交运行授权）

1. **产物身份**：EXE SHA-256 与冻结/L1/L2 记录一致（`292e42f0…608d219`），大小 505,856 B。
2. **数据目录隔离**：`CLASHAUTONODE_DATA` 指向独立目录，测试配置 `AutoRun=false / Guard.Enabled=false / ObserveOnly=true` 已生成并记录哈希；生产数据基线已采集。
3. **Runtime 不覆盖生产目录**：第 3 节方案（R1/R2/R3/R4）已由老板书面选定并验证可行；未选定前本项 FAIL。
4. **进程与锁基线**：启动前无本工具进程、无残留互斥锁；桌面旧 EXE（442,368 B / `6fe61761…5c5e34`）与生产 runtime 基线已记录。
5. **网络范围与预算**：确认仅 GET 只读端点、C3 关闭、20MB/10min 外部计量与超限停止条件就绪。
6. **零切换权限**：确认本轮无任何节点切换/自动切换/改组/非只读控制器操作的授权与触发路径（含 UI 误操作防护：测试期间不点击切换类按钮）。

> 任一项 FAIL 或无法验证，L3-Pre 不通过，不进入运行授权申请的执行阶段。

---

## 8. 通过 / 失败判据

- **L3 PASS（保守只读档）**：A 全过、B 全过、C1/C2 过且 C4 零切换、D 全过（含生产未污染）、E 容错符合预期；预算与时长未超限；退出干净。
- **L3 FAIL / 中止**：启动失败或崩溃；控制器/节点枚举失败且无法降级；发生任何非预期 PUT 或代理组变化；生产数据或 runtime 被改写；超预算/超时；残留进程。
- 失败现场（日志、状态、隔离目录、网络记录）保留，不得修改记录掩盖失败。L3 结论独立，不回改 L1/L2。

---

## 9. 待老板决策项（阻塞运行授权）

1. Runtime 隔离路径：**R2 隔离本地用户（推荐）/ R1 Windows 沙箱 / R3 源码改造（另走 RC）/ R4 只读复用（需书面接受）**。
2. 是否授权创建隔离本地用户（R2）或启用 Windows 沙箱功能（R1）等系统级变更。
3. 隔离用户下控制器 Secret 的处理方式（重新加密/提供 token）。
4. 确认 20MB/10min、C3 关闭、AutoRun=false 测试配置等保守口径。

---

## 10. 边界声明

- 本文件为方案草案，不代表已获运行授权；在书面授权与 L3-Pre 全 PASS 前，不启动 EXE。
- L1/L2 PASS 不变；L3 仍为 NOT_STARTED；L3 通过不构成部署许可。
- 历史构建失败记录、两轮补丁、基线与中间报告原样保留。
