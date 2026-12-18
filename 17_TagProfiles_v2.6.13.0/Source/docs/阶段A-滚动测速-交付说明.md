# 阶段 A 交付说明：滚动测速（v2.6.12.0 开发中）

> 按"先 A、再 B、最后 C，每阶段先审查"的节奏，这是 **阶段 A** 的提交。
> 本阶段只做一件事：**让速度证据不再依赖 168 小时一次的全量回测**。不碰评分、不碰 8 Mbps、不碰 0.5 Mbps、不碰冷却/限频/手动优先。

---

## 1. 为什么必须做（问题定性）

| 事实 | 位置 | 值 |
|---|---|---|
| 全量回测排期 | 主程序 worker：`$nextFull = now + FullRetestHours` | 168 小时 |
| 速度证据有效期 | `Get-ArchivePool -MaxAgeHours` | 6 小时 |
| 每轮测量量 | `CandidateCount` | 5 个（按分数取前 5） |

三者相乘的结果：**第 6 小时后候选池空 → 全量 cycle、档案评估、缓存补救、快速通道四个入口一起失效 → 空窗 162 小时（96.4% 的时间）**。

不是"切换变慢"，是"自动优选整体不工作"。上一版评审指出的就是这个，我核实后确认成立，而且比评审估计的更严重（评审以为是"档案评估失效"，实际是四个入口全废）。

---

## 2. 改了什么（逐文件）

### 2.1 `lib\Selector.psm1` — 新增纯函数 `Select-RollingRetestNodes`

放在 `Get-ArchivePool` 之后，签名：

```powershell
Select-RollingRetestNodes -Nodes <组内成员名> -Stats <档案哈希表> -Policy <策略>
                          -CurrentNode <当前节点> -MaxNodes 2 -Now <时间>
  → @( @{ Node; Reason='stale'|'explore'; AgeHours; SpeedSamples } )
```

规则：
- 排除当前节点、已锁定、失败连击超限（`FailStreak ≥ MaxFailStreak`）、延迟超上限（`Srtt > MaxDelayMs`）——这些节点切也切不过去，测了是纯浪费流量。
- 名额 1 = `LastSpeedAt` 最早者（stale）。
- 名额 2 = `SpeedSamples = 0` 的节点（explore，含"组里有、档案里没有"的新节点）；没有探索对象时补"次陈旧"。
- 名额 > 2 时按陈旧序继续补满（配置允许 1–5）。
- 同分同时长按名字定序，保证可复现。

纯函数：无 I/O、无请求、不看系统时间（`-Now` 传入），所以可以直接单测。

### 2.2 `lib\Core.psm1` — 默认值

`New-ConfigV2().Guard.AutoSwitch` 新增 `RollingRetestHours = 6`、`RollingRetestNodes = 2`。

### 2.3 `lib\Config.psm1` — 归一化 + 迁移 + 不变量

- 缺键自动补齐（6 / 2），旧配置升级不改行为。
- `RollingRetestNodes` 夹到 **1–5**。
- `RollingRetestHours` 夹到 **1–6**，**上限就是 6 = 速度证据有效期**。这是刻意的：刷新节拍一旦超过证据有效期，证据必然空窗（P0-2 的成因），所以不允许从配置层把 bug 改回来。
- `ConfigSchemaVersion` 4 → **5**。

### 2.4 `ClashSpeedTest-v2.ps1`（worker 部分）

| 改动 | 说明 |
|---|---|
| 抽出 `Get-GroupNodeList` | 原来"组内节点名单"的 18 行内联逻辑只在全量 cycle 里；滚动测速要同一份名单（否则新节点永远进不了测量队列），所以抽成函数，两处共用，**同时删掉了原内联块**（没有留死代码） |
| 新增 `$nextRolling` 调度变量 | 起点 = "最新一条速度证据时间 + 周期"；档案新鲜就等，已过期就 5 分钟后补；若全量当下就要跑，滚动顺延一个周期（避免启动时连测两轮） |
| 新增滚动执行块 | 6 小时到点 → 有真实流量则推迟 5 分钟（提示一次）→ 取名单选 2 个 → `Executor` 临时切到目标（`Kind='measure'`）→ 2×3 秒窗口取中位数 → 收尾按所有权判定恢复 → 报告当轮 MB |
| 崩溃兜底 | `New-MeasureOwnership` 写 `RetestOriginal`：进程被杀，宿主启动时补写回原节点 |
| 失败语义 | 测速失败只发 `Ok=false` 的样本，**不写 0 Mbps、不判节点失效、不拉黑**，下次仍可能被选中 |
| 全量 cycle 结束后 | `$nextRolling` 顺延一个周期（避免"刚测完 5 个又补 2 个"） |

worker 上下文新增两个必需键：`RollingRetestHours`、`RollingRetestNodes`（Required 列表、解构行、host `New-WorkerCtx` 的 Values 三处同步）。

### 2.6 所有权修正（评审"有条件通过"的唯一前置项）

问题：原来两个测量入口（全量 cycle、滚动测速）的 `finally` 都是**无条件**切回原节点。原节点 A、临时切到 B、用户在这期间手动切到 C → 收尾把 C 覆盖回 A，违反"用户手动优先"。

修正（不重构 Executor，只给测速加所有权边界）：

| 组件 | 位置 | 作用 |
|---|---|---|
| `Test-MeasureRestoreAllowed` | `lib\Selector.psm1`（纯函数） | 判定顺序：`aborted_by_change` → `guard_owns` → `no_token` → `owner_changed` → `unknown_state` → `current_unknown` → `node_changed` → `owned`。任一不满足就**不许恢复** |
| `New-MeasureOwnership` | worker | 生成 GUID token，写 `MeasureOwner` + `RetestOriginal`（后者保留崩溃补恢复能力） |
| `Invoke-MeasureRestore` | worker | 读 `MeasureOwner` / `GuardOwnsSwitch` / 当前节点 → 调纯函数 → 允许才 `Kind='restore'`；不允许则**只清掉自己的标记**（仅当 owner 仍是自己）并发 alert"已放弃恢复，保留当前节点"；恢复失败保留 `RetestOriginal` 并报警，绝不静默 |
| 全量 cycle | worker | 测前取 token；每测完一个节点 `Get-CurrentNode` 核对，出口变了立即置 `aborted` 并 break；`finally` 走统一恢复，恢复/放弃后重读当前节点回写 `$original`，后续判定以真实出口为准 |
| 滚动测速 | worker | 与全量 cycle **同一套** `New-MeasureOwnership` / `Invoke-MeasureRestore`（评审要求：两个入口不能两套恢复逻辑）；每节点同样核对，日志里打印 `恢复=owned/node_changed/...` |

语义小结：**测速只能撤销自己做的临时切换**。用户动了、守护接手了、出口被人改了、读不到状态——一律不碰，宁可停在用户选的节点上。

**并发窗口（评审指出的第二处）：判定通过 → PUT 之间**。只靠"事后核对"确实不够：检查读到 B 合格、用户紧接着切到 C、恢复 PUT 仍然把 A 写下去。修法不是加事件队列，而是把判定搬进写锁：

- `Executor.Invoke-SwitchStep` 新增 `-Preflight <scriptblock>`：在拿到 `ClashAutoNode-write` 全局互斥锁、通过代次授权、读完组类型之后，**写 INTENT 之前**执行。返回 `Ok=false` 时直接 `PREFLIGHT_REJECTED`，不写 INTENT、不发 PUT、不改任何状态。
- `Invoke-MeasureRestore` 把 `Test-MeasureRestoreAllowed` 作为 Preflight 传进去，锁内重新读 `MeasureOwner` / `GuardOwnsSwitch` / 当前节点。锁外那次判定保留，用于快速失败和给出准确原因；真正生效的是锁内这次。
- 手动切换（`Kind='manual'`）本来就走同一把锁。于是两种顺序都正确：用户先写 → 锁内复核读到 C → 拒绝恢复；恢复先写 → 用户的 C 后落 → 用户赢。**不再存在"检查通过后被插队"的窗口。**
- 回归用例 `Run-ExecutorTests` 新增 **S35**：Preflight 拒绝时 `PREFLIGHT_REJECTED`、PUT 次数为 0、当前节点不变（实测 `cur=Node-C puts=0`）。

### 2.6.1 最终修正：清理的原子性、真实 park 标记、UNKNOWN 语义

评审最后一轮提的三条，逐条落地：

| 问题 | 修法 | 证据 |
|---|---|---|
| 清理可能清掉别的轮次的 owner / RetestOriginal | 新增 `Invoke-ArbAtomic`（独立命名锁 `ClashAutoNode-arb`，不与写锁混用）+ `Update-MeasureOwnership`：锁内比较"owner 是否仍是我"，是才清，不是就返回 `skipped_owner_changed` 一个字节都不动。**"原子"仅指锁参与者之间的互斥更新**：无锁读取 Arbiter 的代码不参与这个事务，看到的是某一时刻的值，不保证快照一致 | 纯函数 `Test-MeasureCleanupAllowed`；R23–R26 |
| 没真正切走也发恢复 PUT | 两个入口都改成 `$parked=$false` 起步、`$lastParked=''` 起步，只有 `Invoke-MeasurePark` 返回 `Parked=true` 才置位；收尾由 `Test-MeasureRestoreNeeded -Observing -Parked` 决定是否恢复。observing、首次 park 前取消、全部 park 失败 → **零恢复 PUT**，只做清理 | R27–R29 |
| `Applied=true / UnknownOutcome=true / Ok=false` 被当普通失败 | 新增 `Resolve-MeasureParkStep`：UNKNOWN 一律回读当前节点，等于目标节点 → 视为已 park 并进入所有权判定；不等于或读不到 → 不恢复、不重放、保留 `RetestOriginal` 并告警 | R30–R34；`Run-ExecutorTests` S36/S36b/S37（用既有 `CLASHAUTONODE_FAULT` 注入，真实走 Executor 与 Mock 控制器） |

**接管与恢复 PUT 的并发边界（第二次修正）**：上一版只把"清理"原子化，`New-MeasureOwnership` 仍在写锁外登记，于是理论上存在"A 在锁内复核通过 → B 登记接管 → A 的 PUT 仍然落下去"。现在登记也进写锁（锁顺序固定 写锁 → arb 锁），而恢复的"复核 + PUT"整段持有写锁，所以接管不可能插进复核与 PUT 之间。

这条约束在正常生命周期里本来就不该被触发，依据是两层单例：

| 层 | 机制 | 位置 |
|---|---|---|
| 跨进程 | 启动即取 `Global\ClashAutoNode-v2` 单实例锁，占不到直接退出 | 主脚本 127–137 行 |
| 进程内 | `Start-AutoJob` 发现 `$script:AutoJob` 非空直接返回；`Stop-AutoJob` → `Stop-BackgroundJob` 先等 3 秒、再强制 `Stop()` 并释放 runspace 后才置空 | 主脚本 3177、3263–3267、697–714 行 |

**唯一例外**：单实例锁创建失败时程序不阻断启动（`LockMode='Failed'`，只在界面留痕），这时才可能出现两个实例。写锁登记让这种情况下的接管也排在写锁队列里。

**但这条保证有明确的命名空间边界，不能扩大**：`Enter-NamedLock` 在 Global 命名空间遇到 `UnauthorizedAccessException` 时会回退到 Local，并返回 `Degraded=true`；`New-MeasureOwnership`、`Invoke-ArbAtomic`、`Invoke-SwitchStep` 目前都接受成功获取的降级锁。所以准确的表述是：

> **所有参与者成功取得同一命名空间的 write 锁时，owner 登记与恢复 PUT 才是串行化的。** 锁降级为 Local 时，互斥只在这一 Local 命名空间内的参与者之间成立，不承诺跨登录会话、跨权限上下文或不同命名空间之间的互斥。

工程含义：一台机器上出现"一个进程拿到 Global、另一个因权限回退到 Local"时，两者不是同一把 Mutex，串行化不成立。此时仍有保护的是：恢复前的节点回读、恢复后的回读校验、UNKNOWN 不重放、清理只动自己的 owner。**不承诺的是**"绝不会覆盖"。

更严格的方案（本阶段未做，记入阶段 B 待定项）：在测速所有权登记（`New-MeasureOwnership`）处直接拒绝 `Degraded=true` —— 只让这一轮补测跳过并告警，不阻断整个程序启动。这样"降级下依然可能覆盖"就变成"降级下不补测"，代价是降级环境中滚动测速停摆。

恢复 PUT 自己也可能 UNKNOWN：此时不重放，`Update-MeasureOwnership -Action 'keep_retest'` 保留 `RetestOriginal` 交宿主对账，并在日志里明确写"结果未知"。

清理失败（`ClashAutoNode-arb` 拿不到锁）时的取向：**宁可留一个本轮的 owner 不擦，也不冒擦掉别人的风险**。残留的 owner 会在下一轮 `New-MeasureOwnership` 时被覆盖，不会永久卡住。

### 2.7 测试

- 新增 `tests\Run-RollingRetestTests.ps1`，**34 例**：
  - 选点：R01 最陈旧优先 / R02 无探索对象补次陈旧 / R03 探索名额 / R04 新节点（档案没有）/ R05 排除当前节点 / R06 不可测节点不花流量 / R07 名额=1 / R08 名额=3 补满 / R09 空名单 / R10 定序稳定 / R11 AgeHours 如实
  - 配置：R12 默认 6/2 / R13 旧配置补齐 + schema 5 / R14 越界夹取 / **R15 刷新周期 >6 小时被夹回 6（不变量）**
  - 所有权：**R16 归属本轮且出口未变 → 放行 / R17 用户手动切到 C → 拒绝（不覆盖用户）/ R18 被别的轮次接管 → 拒绝 / R19 守护接手 → 拒绝 / R20 已判中止 → 拒绝 / R21 无 token → 拒绝 / R22 读不到当前节点 → 拒绝**
  - 清理准入：**R23 仍是本轮才许清 / R24 owner 被 B 接管 → A 不清理（不清 B 的 owner 与 RetestOriginal）/ R25 owner 已空不重复清 / R26 无 token 一律不许清**
  - 恢复必要性：**R27 observing 不恢复 / R28 未成功 park（含首次 park 前取消、全部 park 失败）不恢复 / R29 确实 park 才恢复**
  - park 语义：**R30 成功=applied / R31 明确失败不视为未知 / R32 UNKNOWN+回读=目标 → 视为已 park / R33 UNKNOWN+回读≠目标 → 不恢复、留依据 / R34 UNKNOWN+读不到 → 不恢复、留依据**
- 修改 `tests\Run-ExecutorTests.ps1`：新增 **S35**（锁内复核拒绝 → PUT=0）、**S36/S36b**（真实注入 `RESULT` 故障造出 `Applied=true/UnknownOutcome=true`，回读 Node-B 判 `unknown_confirmed`；回读不一致/读不到分别判 `unknown_diverged` / `unknown_no_readback`）、**S37**（`INTENT` 故障 → 未写、非未知），共 13 例。

**测试性质必须说准（不要过度解释）**：

- R23–R26 是**纯函数判定**，证明的是"给定 owner=B 时 A 的清理准入为 false"，**不是**两个 worker 真抢 `ClashAutoNode-arb` 的并发实测。
- S36/S36b 是**真实 Executor + Mock 控制器 + 故障注入**，证明 Executor 真会返回 `Applied=true/UnknownOutcome=true`，以及解析函数对三种回读结果的分支；**不是**跑完整 `Invoke-MeasurePark` → worker → `finally` 的端到端测试。
- worker 调度、测量与收尾的执行验证仍留在阶段 D，本阶段只有静态审查与 Parser 通过。
- 修改 `tests\Run-SwitchStateTests.ps1` 的 T12：schema 期望值 4 → 5（schema 升版的连带修改，不是放宽断言）。

---

## 3. 验证等级（按你要求的四档标注，不混用）

| 项 | 单元测试 | 模拟验证 | 实机验证 | 代码审查 |
|---|---|---|---|---|
| `Select-RollingRetestNodes` 选点规则 | **有**（R01–R11） | 无 | 无 | 有 |
| 配置默认 / 迁移 / 夹取 | **有**（R12–R15） | 无 | 无 | 有 |
| `Test-MeasureRestoreAllowed` 所有权判定 | **有**（R16–R22，含"用户切到 C 不得覆盖"） | 无 | 无 | 有 |
| 锁内复核（判定→PUT 无插队窗口） | **有**（Executor S35：拒绝时 PUT=0、节点不变） | 有（Mock 控制器） | 无 | 有 |
| 清理准入（不误清别人的 owner/RetestOriginal） | **有**（R23–R26，纯函数判定） | 无（非并发实测） | 无 | 有 |
| 恢复必要性（observing/取消/全失败不恢复） | **有**（R27–R29） | 无 | 无 | 有 |
| UNKNOWN_OUTCOME 识别与处置 | **有**（R30–R34） | **有**（S36/S36b/S37：Executor+Mock 故障注入，非端到端） | 无 | 有 |
| `Get-GroupNodeList` 名单口径 | 间接（周期回归覆盖调用方） | 无 | 无 | 有 |
| worker 滚动调度（到点、推迟、恢复） | 无 | **无** | **无** | 有（含 worker 脚本体 Parser 通过，976 行） |
| 测速所有权在真实竞态下的行为（用户恰好在测速中切走） | 纯函数有 | **无** | **无** | 有（三处判定点已就位） |

**必须说清楚**：滚动调度与测量这一段，目前只有"代码审查 + 语法解析"，**没有任何执行验证**。它的执行验证排在阶段 D（模拟控制器 8 场景 + 30 天刷新模拟）。在 D 跑完之前，这一阶段不能算"功能验证通过"。

### 本轮回归数字（实跑，非估算）

- 20 个测试脚本，全部 0 FAIL（`Run-RollingRetestTests` 34 例 0 FAIL、`Run-SelectorTests` 28 例、`Run-SwitchStateTests` 16 例、`Run-CtxContractTests` 6 例、`Run-SpecTests` 19 例、`Run-ExecutorTests` 13 例含 S35/S36/S36b/S37）。
- 参数契约：`workerAutoLoop` 读取 36 键 / 必需 36 键，无缺失（`MeasureOwner` 走 Arbiter，不进 ctx）。
- worker 五个脚本体（AutoLoop 1099 行 / Latency 32 / Bandwidth 142 / Switch 32 / Guard 7）Parser 全部 0 错误；主脚本整文件 Parser 0 错误。
- 观察到一个**既有偶发**：`Run-GroupGateTests` 在一次批跑里出现 4 PASS / 2 FAIL，单独复跑与第二次批跑都是 6 PASS / 0 FAIL。与本次改动无关（未触碰组类型闸门），但已记录，阶段 D 一起查。

---

## 4. 已知限制（不粉饰）

1. **有流量就不测**：滚动测速检测到真实流量会一直推迟（每 5 分钟看一次）。如果某台机器整天挂着大流量下载，滚动测速可能整天不跑，证据照样会过期。此时档案评估本身也会因"有流量"跳过，所以行为是一致的（都不打断你），但"证据不断档"的保证就退化成"空闲时才成立"。
2. **测量会短暂切走流量**：虽然只在空闲时做，但切到目标节点的几秒内，你新发起的连接会走那个节点。这是"测带宽必须借道"的固有代价，全量回测一直如此。
3. **探索名额定义较窄**：只有 `SpeedSamples = 0` 才算探索。测过一次但很久没测的节点走"陈旧"名额，不会额外获得预算。
4. **统计口径依赖历史回放**：启动时从 `history.csv` 重建档案，若历史文件被清空，所有节点都变成"探索对象"，首次滚动会把 2 个名额都给新节点。
5. **UNKNOWN 场景未覆盖**：rolling 的 park/restore 走的是同一个 `Invoke-SwitchStep`，理论上继承 WAL/UNKNOWN_OUTCOME 保护，但没有针对"滚动测速中途 PUT 无响应"的专项测试（列进阶段 D）。
6. **所有权判定对"程序内手动切换"是完整闭环，对"直接在 Clash Verge 界面切换"仍有一个毫秒级窗口**：本程序发出的切换（含用户手动）都走 `ClashAutoNode-write` 锁，判定在锁内，不存在插队。但用户在外部 UI 里直接点切换，不经过我们的锁，锁内复核与它的 PUT 之间仍可能相差几毫秒。这段窗口无法用本程序消除（对方是外部写者），能做的已经做了：判定紧贴 PUT、成功后回读校验、失败不重试、不静默。真要做到零窗口，只能由 Verge 侧提供代次/事件，不在本阶段范围。
7. **park/restore 结果未知时会留一条 `RetestOriginal`**：这是刻意的——宁可让宿主启动时多一次"回到原节点"的对账，也不在结果未知时丢弃恢复依据。代价是：如果当时真实已经停在原节点，宿主这次对账是一次幂等写入（同节点 PUT），不产生额外跳变；如果用户随后又手动换走，宿主的对账会不会覆盖，取决于宿主的既有规则（本阶段未改宿主对账逻辑）。
8. **清理锁拿不到时会留一个陈旧 owner**：`ClashAutoNode-arb` 是独立命名锁，极端情况下 2 秒内拿不到就放弃清理。后果只是 `MeasureOwner` 残留一轮（下一轮登记时覆盖），不会卡死恢复流程，也不会清掉别人的记录。

---

## 5. 请你在这一阶段重点审的 5 个点

1. **6 小时 / 2 个节点**是否符合你的流量预算预期？（按 50 Mbps 粗算，单节点 2×3 秒约 37 MB，一轮约 75 MB，一天 4 轮约 300 MB）
2. **"有流量就无限推迟"**要不要加一个"最迟 2 小时强制跑一次"的上限？加了会打断正在用的连接，不加则长时间挂机时证据会过期。我倾向**不加**（不打断优先），但这属于你的偏好。
3. **探索名额只认"从没测过速度"**是否够？还是要把"超过 24 小时没测"也算探索（会多吃预算）。
4. **守护掌权（`GuardOwnsSwitch`）时滚动测速当前不跑**。要不要在守护掌权时也补证据？（我倾向不跑：守护有自己的节奏，两套测量同时切会打架）
5. **滚动测完是否立刻触发一次档案评估**？现在是等最多 5 分钟的固定节拍。立刻触发能让"刚补到的好节点"更快被用上，但会让节拍变得不固定。

---

## 6. 本阶段没做的事（按计划留给后面）

- **B 阶段**：切换前 3 秒真实吞吐验证（含"发现用户手动切换立即放弃"、"实测通过后重跑全部门禁"）。
- **C 阶段**：统一准入函数 `Test-NodeSwitchEligible`，消灭"快速通道 30 Mbps vs 决策池 8 Mbps"这个真实不一致。
- **D 阶段**：8 个模拟场景 + 30 天刷新模拟 + 切前测速与手动竞争。
- **未重新构建 exe**：按"不擅自修改现有 EXE"的要求，本轮只提交源码与测试；版本号仍是 2.6.11.0，构建与打包放在 C 阶段完成后一次性做（届时版本号改 2.6.12.0）。
---

## 7. 评审结论（2026-12-03）

阶段 A **通过**，批准进入阶段 B。评审基于新 ZIP（`18c0dad3…8b9d`）的逐文件哈希校验与源码静态审查，确认：清单无遗留、owner 原子条件清理、park 状态与恢复必要性、UNKNOWN_OUTCOME、write → arb 锁顺序、Preflight → PUT 临界区。

两条附带说明，均已在本文件相应位置写明，不再改动代码：

1. 锁互斥的保证范围按命名空间收窄（见 §2.6.1 "命名空间边界"）；降级环境下"拒绝登记"的更严格方案列为阶段 B 待定项。
2. 20 套脚本 rc=0 与 Parser 结果属于本机实跑报告；评审方未独立复跑（无 PowerShell 5.1 环境），本阶段不以"功能验证通过"表述。