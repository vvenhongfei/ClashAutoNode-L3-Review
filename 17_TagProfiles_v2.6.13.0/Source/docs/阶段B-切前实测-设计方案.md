# 阶段 B 设计方案 v3：切换前 3 秒真实吞吐实测

> 状态：**设计待复审**。本文件提交时不改任何源码。
> v2 针对首轮评审修订：补齐写锁内授权复核、明确 park 后重新决策的基准状态、补上同节点手动标记、明确 3 秒与 50 MB 的测量语义、扩充 Preflight 级测试。
> v3 针对二轮评审修订：决策重算单列为第九项授权条件；明确 T1/T3/T8 三类数据的授权地位；手动标记改为"请求被接受即登记"且必须原子递增；`capped` 样本补足有效性前置条件。
> 范围仍是五项：切前实测 / 手动优先 / 8 Mbps 统一门槛 / 切前重跑全部门禁 / 唯一 Executor 写入入口。
> **不做**：不改评分权重、不改测速参数、不改冷却与限频数值、不加第二个写入入口、不重构阶段 A 所有权机制、不改 `Executor.psm1`、不重建 EXE、不改版本号。

---

## 0. 修订记录（对应评审五点）

| 评审意见 | v1 的问题 | v2 的处理 |
|---|---|---|
| 七道门禁没有全部进入写锁复核 | §5 只列了 owner/Guard/当前节点/手标/探测/候选资格 | §5 改为**八项全部在锁内重算**，含冷却、限频、手动暂停窗口、决策重算；并区分"锁内可重算"与"必须证明受保护" |
| park 后重新决策语义错误 | 未说明基准节点，按当前节点重算会排除候选 | §6 明确：**基准固定为原节点 A**，并给出代码依据（`Selector.psm1:651` 会把当前节点从候选池剔除）；同时处理 `Challengers` 被就地自增的副作用（`:723`） |
| 同节点手动点击算接管，但要有可靠标记 | 只说"当前节点 ≠ X" | §6.3：新增 `ManualSwitchSeq/ManualSwitchAt` 标记，由手动切换写者成功时自增；锁内比较序号而非节点名。并说明现有外部检测在探测期间会失效（`:1789` 的 `ownChange`） |
| 3 秒与 50 MB 的语义 | 只说"沿用 ByteCap" | §7：3 秒是**上限窗口**；`byte_cap` 提前触顶单列 `SampleKind='capped'`，不标称"完整 3 秒" |
| park 阶段也要验 owner | 未提 | §4 T4 改为 `Invoke-MeasurePark(..., -Preflight)`，锁内确认 owner 仍是本轮 Token |
| 测试不能只测纯函数 | 12 例纯函数 | §9 增加 6 例 Executor 级"PUT=0"用例，覆盖你点名的六种失效 |

### 0.2 二轮评审（v3）

| 评审意见 | v3 的处理 |
|---|---|
| 决策重算必须单列 | §3 由八项改为**九项**，第 7 项独立为 `decision_changed`，不再藏在"候选仍合格"里 |
| T3 快照的授权地位要说清 | §5.2 新增三类数据地位表：T1 只提供目标与基准、T3 的 ownerToken/ManualSeq0 是不可变授权基准、T8 只进日志 |
| 手动标记应"请求即登记" | §6.2 改为手动请求被接受后、执行切换前登记；并明确失败也保留标记 |
| 序号必须原子递增 | §6.2 用 `$Arbiter.SyncRoot` + `Monitor` 做读改写，禁止 `Get-Arb` 后 `Set-Arb` 两步 |
| capped 不能凭停止原因直接通过 | §7 增加四项前置条件（Success / 字节下限 / 可算出 Mbps / ≥ 8 Mbps） |
| 两处接口改动 | 均按批准纳入 §10 改动清单 |

---

## 1. 时序（v3）

```
[T1] 决策产出 SwitchTo=X（cycle / 档案评估 / 快速通道）
      │   同时记下决策基准：BaselineNode = 原节点 A，BaselineDecisionId = 本轮 id
      ▼
[T2] 锁外预检：Guard 未掌权、不在手动暂停期、冷却/限频按当前状态允许
      │   不过 → 不探测（与现在一致）
      ▼
[T3] New-MeasureOwnership(origin=A, round='preswitch-<ts>')  → ownerToken, ManualSeq0 快照
      ▼
[T4] Invoke-MeasurePark(X, -Preflight: owner 仍为本轮)     ← 锁内二次确认
      ▼
[T5] 3 秒实测（单窗口，Streams/PerCap 沿用现有参数）
      ▼
[T6] 写证据：Update-NodeSpeedStat(round='probe-…')
      ▼
[T7] 判定 ≥ Guard.Speed.MinMbps（当前 8）
      │   否/无样本 → 恢复 A（受所有权约束），结束
      ▼
[T8] 锁外全量重跑（九项，便于日志先给出失败码）
      ▼
[T9] Invoke-SwitchStep(-Kind 'auto', -Preflight)  → 写锁内**九项全部重算**
      │   任一不过 → PREFLIGHT_REJECTED，不写 INTENT、不发 PUT
      ▼
[T10] 成功：清所有权，沿用现有 LastSwitchNode/LastSwitchAt/冷却/限频写入
```

T8 只是"提前给日志一个原因"，**不作为授权依据**；授权只认 T9。
并行的手动路径：用户点击 → `ManualSwitchSeq` 原子自增（§6.2）→ 执行原有手动切换；自动侧第 5 项只要看到序号变化即拒绝。

---

## 2. 覆盖范围（不变）

| # | 位置 | Trigger |
|---|---|---|
| 1 | 主脚本约 1626 行 | `AUTO_SWITCH` |
| 2 | 约 1954 行（档案评估） | `archive_eval` |
| 3 | 约 2055 行（快速通道） | `fast_swap` |

不纳入：手动切换、带宽任务、Guard 应急切换、恢复对账。

---

## 3. 写锁内授权复核：九项（v3）

`Executor.psm1:150-158` 的 `-Preflight` 在 `ClashAutoNode-write` 锁内、`Request-WriteAuthorization` 之后、写 INTENT 之前执行；拒绝即 `PREFLIGHT_REJECTED`，不碰代理组。阶段 B 把下面九项**全部放进这个闭包**，每项都读"此刻"的状态，只允许使用 §5.2 定义的不可变基准。

| # | 检查 | 锁内数据来源 | 失败码 |
|---|---|---|---|
| 1 | owner 仍属本轮 | `Get-Arb 'MeasureOwner'` == 本轮 token | `owner_changed` |
| 2 | Guard 未接管 | `Get-Arb 'GuardOwnsSwitch'` == false | `guard_owns` |
| 3 | 当前仍在 X | `Get-CurrentNode`（锁内实时 HTTP） | `current_moved` |
| 4 | 手动暂停窗口未生效 | `Test-ManualHoldActive`，输入取 `max(本地 lastManualAt, Arb ManualSwitchAt, Arb ExternalSwitchAt)` | `manual_hold` |
| 5 | 无更新的手动接管标记 | `Get-Arb 'ManualSwitchSeq'` == T3 快照值 | `manual_takeover` |
| 6 | 候选仍合格 | `Test-NodeEligible` + 档案池同参数（锁内重读 stat） | `candidate_invalid` |
| 7 | **决策仍指向 X** | 锁内以基准 A + 探测后新快照 + 实时冷却/限频重算 `Get-SwitchDecision`；须 `SwitchTo == X` 且 `Action in ('switch','emergency')` | `decision_changed` |
| 8 | 冷却与限频仍允许 | 冷却：`max(本地 lastSwitchAt, Arb LastSwitchAt, Arb ExternalSwitchAt, Arb ManualSwitchAt)`；限频：本地 `switchHistory` ∪ 近 60 分钟 journal 内 `AUTO_SWITCH/MANUAL_SELECT` 序列（按 SequenceId 去重） | `cooldown` / `rate_limit` |
| 9 | 探测仍有效且 ≥ 8 Mbps | 本轮探测结果对象（mbps/完成时刻/SampleKind） | `probe_stale` / `probe_slow` |

第 6 与第 7 项并列，不能合并：候选合格只说明"X 本身没坏"，不说明"在当前决策语境下仍应切到 X"（可能 A 已被别的轮次刷新、可能 B 节点后来居上、可能 delta 跌破阈值）。

**关于评审提到的"另一个自动切换任务"**：写者实际只有本程序的 auto worker 与 guard worker。冷却/限频以前只读 worker 局部 `$switchHistory`（`:1312`、`:1648`），Guard 与手动切换不进这个数组——所以 v1 在锁内**根本无法**判断它们是否改了状态。v2 起改为：以 Arbiter 时间戳 + journal 序列记录为准，这是只读操作，不新增写入口，也不改冷却/限频的数值与判定公式。

**关于第 7 项的依赖是否可变**：它的输入是 `CurrentNode`、`CurrentQuality`、`Candidates`（stat 快照）、`Policy`（配置）、`Now`、`LastSwitchAt`、`SwitchHistory`、`Challengers`。其中 `Policy` 运行期不变；`Now` 取锁内时刻；`LastSwitchAt`/`SwitchHistory` 取第 8 项同一份实时值；`CurrentNode` 固定为基准 A；其余全部用锁内新快照。因此**必须在锁内重算，不能在 T8 复用**。代价是一次纯函数调用加若干次内存/文件读，不产生额外网络请求（`Get-CurrentNode` 那一次本来就属于第 3 项）。

---

## 4. park 临界区也要验 owner

`New-MeasureOwnership`（登记）与 `Invoke-MeasurePark`（临时切换）是两个独立写锁临界区。A 登记后、B 接管，A 再 park 就会出现"用别人的所有权切节点"。

处理：`Invoke-MeasurePark` 增加 `-Preflight` 参数（沿用同一个锁内机制，不新增路径），锁内确认 `MeasureOwner == 本轮 token` 且 `GuardOwnsSwitch=false`，否则返回 `OWNER_LOST`，本轮放弃、不重试。

`Invoke-MeasurePark` 属阶段 A 代码，这一处接口改动**已获批准**：只增加可选参数与一处调用，不改锁顺序、不改登记方式、不改恢复逻辑。拒绝时不写 INTENT、不发 PUT，返回 `OWNER_LOST`。

---

## 5. park 之后重新决策的基准状态（v2 新增，v3 补充授权基准）

### 5.1 重算参数

评审的担心在代码里是确凿的：`Selector.psm1:651`

```powershell
if ([string]$c.Node -eq $CurrentNode) { continue }   # 候选池排除当前节点
```

park 到 X 之后若以"当前节点 = X"重算，X 会被排除，`Action` 必然不是 switch，`SwitchTo` 也不会是 X——**按 v1 的写法，每次都会自我否决**。

v2 的规则：

| 项 | 取值 | 理由 |
|---|---|---|
| `-CurrentNode` | **原节点 A**（决策基准，T1 冻结） | 重算的问题仍是"要不要离开 A"，不是"要不要离开 X"；X 只是被临时占用做测量 |
| `-CurrentQuality` | A 的当前档案质量（按最新 stat 重算） | A 的 stat 不受 park 影响，语义一致 |
| `-Candidates` | 探测后的新快照（含 X 的探测证据） | 让"X 刚测出 40 Mbps"进入比较 |
| `-Now` / `-LastSwitchAt` / `-SwitchHistory` | 锁内实时值（§3 第 8 项） | 冷却/限频必须是最新的 |
| `-Challengers` | **传入副本**，不写回 | `:723-726` 会就地 `++`，重算一次等于多累计一轮确认，会污染 `ConfirmCycles` |
| `-DecisionId` | 沿用本轮 id | 日志与 journal 可对齐，便于"同一决策两次评估"的取证 |
| 通过条件 | `SwitchTo == X` 且 `Action in ('switch','emergency')` | 紧急通道同样意味着"该离开 A" |

补充：`$archChallengers`（`:1940`）与 `$challengers`（`:1608`）是两份独立对象，重算时一律传副本，**不写回任何一份**。

### 5.2 三类数据的授权地位（v3 新增）

"禁止引用局部变量"这条规则需要边界，否则 T9 无法比较 T3 的快照。明确如下：

| 阶段 | 数据 | 地位 | 能否用于 T9 授权 |
|---|---|---|---|
| T1 | 决策结果（`DecisionId`、`SwitchTo=X`）、`BaselineNode=A` | 本轮**目标与基准的来源** | 只用于确定"要切到谁、以谁为基准"，**不作为授权**：T1 的 `Action`/`GateResults` 一律不读 |
| T3 | `ownerToken`、`ManualSeq0`、`ProbeSeq` | 本轮**不可变授权基准** | 可以，且必须：九项的第 1、5 项就是与它们比较 |
| T8 | 九项锁外重跑结果 | **仅用于日志与失败码** | 不能。T9 必须重新读、重新算，不复用 T8 的任何布尔值 |
| T9 | 除上述基准外的全部状态（当前节点、stat 快照、冷却、限频、探测结果时间差） | 必须现场读取 | 是 |

一句话：**能带入锁内的只有"我是谁、我要切到谁、我什么时候开始"，其余全部现场取。**

---

## 6. 手动接管标记（v2 新增）

### 6.1 现有机制为什么不够

主循环的外部切换检测在 `:1786-1799`：

```powershell
$ownChange = (Get-Arb 'TestRunning' $false) -or (RetestOriginal 非空) -or (LastSwitchNode 非空)
if (-not $ownChange) { ... ExternalSwitchAt = now; lastManualAt = now }
```

探测期间 `RetestOriginal` 必然非空（阶段 A 的 park），所以**用户在探测期间切走会被判成"自己干的"，不会产生手动标记**。加上主循环每 5 秒一轮、探测会让它错过窗口，跨节点的情况只能靠锁内回读兜住，而同节点（用户点了 X，节点名没变）**完全无法识别**。

### 6.2 新增标记：请求即登记，且原子递增（v3 修订）

- 登记时机改为**手动请求被接受后、执行切换前**（`workerSwitch` 开头，`New-SwitchSequence` 之前），不是 `Ok && Verified` 之后。理由：手动切换已 PUT、写锁已释放、自动 worker 抢进 Preflight 读旧序号，再自增就晚了。
- 表示的是"用户表达了接管意图"，**不是"切换成功"**：即使后面 PUT 失败、Verify 不通过，也保留这次标记。
- 递增必须原子读改写，不能 `Get-Arb` 后再 `Set-Arb`（两步之间会被另一写者插入）：

```powershell
# 新增小函数 Add-ArbCounter([string]$Key)：在 $Arbiter.SyncRoot 上加监视器锁做读改写
[System.Threading.Monitor]::Enter($Arbiter.SyncRoot)
try { $v = if ($Arbiter.ContainsKey($Key)) { [long]$Arbiter[$Key] } else { 0L }
      $Arbiter[$Key] = $v + 1 }
finally { [System.Threading.Monitor]::Exit($Arbiter.SyncRoot) }
```

- 同一次登记里 `ManualSwitchAt = Get-Date`（时间仅用于暂停窗口与日志，判定以序号为准）。
- 这是**元数据标记**，不是代理组写入；代理组写入仍只有 `Invoke-SwitchStep` 一处。
- T3 记录 `ManualSeq0`；T9 第 5 项要求 `ManualSwitchSeq == ManualSeq0`。序号比时间戳可靠：同秒多次点击、时钟回拨都能区分。

### 6.3 顺序边界（不夸大保证）

- 若自动 worker **已通过锁内九项授权并完成 PUT**，手动请求随后才到达：手动操作按其自身流程执行，自动那次不会被"撤销"。这是先后顺序问题，本设计不声称手动请求能回滚已授权的写入。
- 反过来的顺序由第 5 项兜住：手动先登记序号，自动的 Preflight 必然读到新序号并拒绝。

### 6.4 需要动的一处契约

`workerSwitch` 的 Ctx（`:2095-2099`）目前没有 `Arbiter`，**已获批准加进去**（`CtxContract` 测试同步）。只多一个共享对象引用，不改它的写入行为。

### 6.5 残留限制（写进文档，不假装解决）

- 用户在 Clash Verge 自己的界面里把节点切到 X（同名、非本程序）→ 无标记、无回读差异，**检测不到**。影响仅限于"少放弃一次"，不会覆盖用户选择（本来就在 X）。
- 在探测窗口内先切走再切回 X（外部操作）→ 回读与标记都可能无差异。窗口约 4–6 秒，概率低，如实记录。

---

## 7. 测量语义：3 秒与 50 MB（v2 明确，v3 收紧）

- `MeasureSeconds=3` 是**上限窗口**，不是"必须测满 3 秒"。
- `ByteCap` 沿用 `PerNodeCapMB`（现有 50 MB，不改）。`SpeedMeter.ps1:184` 已经区分 `StoppedReason = 'byte_cap' | 'completed'`，直接用它三分类：

| 类别 | 判定条件 | 证据标注 | 是否可作通过证据 |
|---|---|---|---|
| `full3s` | `Success=true`；`StoppedReason='completed'`；`WallSeconds ≥ 2.5`；`MeasuredBytes ≥ 64 KB`；`AverageMbps ≥ 8` | `SampleKind='full3s'`，记 `WallSeconds/MeasuredBytes` | 是 |
| `capped` | `Success=true`；`StoppedReason='byte_cap'`；`MeasuredBytes ≥ 1 MB`；`WallSeconds ≥ 0.5`；`AverageMbps` 可算出且 ≥ 8 | `SampleKind='capped'`，记实际时长与字节 | 是（**但不得称为"完整 3 秒样本"**） |
| `invalid` | 其余全部：`Success=false`、字节不足、时长为 0/异常、`AverageMbps` 算不出或 < 8 | `SampleKind='invalid'` + `SpeedMeter.ErrorMessage` | 否，fail closed 不切换 |

`capped` 的四项前置条件是本次收紧要害：**触顶只说明"跑满了 50 MB"，不说明"数据有效"**——连接中途复位、只收到极少字节就触顶的异常情形，必须由字节下限与 Mbps 计算共同挡掉。

- 三种 `SampleKind` 都写进 `Update-NodeSpeedStat` 的轮次备注，便于事后核对"这次证据到底测了多久、多少字节"。

---

## 8. 失败语义矩阵（修订）

| 情形 | 当前节点 | 动作 | 恢复依据 |
|---|---|---|---|
| 锁外预检不过 | A | 不探测 | 无 |
| 登记失败 / 拿不到写锁 | A | 放弃本轮 | 无 |
| park 前 owner 已易主（`OWNER_LOST`） | A | 放弃本轮 | 无 |
| park 明确失败 | A | 放弃，清所有权 | 清空 |
| park UNKNOWN 且回读≠X | 不确定 | 放弃，不恢复、不重放 | 保留 `RetestOriginal` |
| 实测 invalid / < 8 Mbps | X | 恢复 A | 成功则清 |
| T8 或 T9 门禁不过 | X | 恢复 A，日志写失败码 | 成功则清 |
| 探测期间用户切走 / 点了同名节点 | 用户节点 | 不恢复、不切换 | 清空 |
| Guard 接管 | 当时节点 | 不恢复、不切换 | 清空 |
| 最终 PUT `PREFLIGHT_REJECTED` | 不变 | 按失败码决定：`manual_*`/`current_moved`/`guard_owns` 不恢复，其余恢复 A | 视原因 |
| 最终 PUT `UNKNOWN_OUTCOME` | 不确定 | 不重放，告警 | 保留 |

---

## 9. 测试计划（v3）

### 9.1 纯函数（`Run-PreSwitchTests.ps1`，约 16 例）

- `Test-PreSwitchAcceptance`：full3s 通过 / capped 通过且标注 / capped 但字节不足拒绝 / capped 但 Mbps 算不出拒绝 / 低于 8 拒绝 / 无样本拒绝 / 过期拒绝（7 例）
- `Test-PreSwitchReverify`：九项逐项失败码 + 全通过 + 失败码顺序稳定（11 例，其中第 6/第 7 项各一例以证明二者不可合并）
- 决策重算基准：以 A 为 `CurrentNode` 时 X 仍在候选池、以 X 为 `CurrentNode` 时 X 被排除（1 例，钉住 `:651` 的行为）
- `Add-ArbCounter`：200 次并发自增无丢失、无重复（1 例）

### 9.2 Executor 级"PUT=0"（`Run-ExecutorTests.ps1` 新增 7 例）

构造 Preflight 闭包在锁内拒绝，断言 `Reason='PREFLIGHT_REJECTED'`、`PreflightReason` 正确、**journal 无 INTENT、代理组节点未变、PUT 计数为 0**：

1. owner 被接管（`owner_changed`）
2. 手动暂停窗口在 T8 后生效（`manual_hold`）
3. 冷却在 T8 后失效（`cooldown`）
4. 限频在 T8 后失效（`rate_limit`，journal 里塞一条 10 分钟前的 AUTO_SWITCH）
5. 同节点手动操作（`manual_takeover`，`ManualSwitchSeq` 自增一次）
6. 候选仍合格但决策重算不再指向 X（`decision_changed`）
7. 探测结果被替换为过期样本（`probe_stale`）

### 9.3 保留到阶段 D

worker → finally 的端到端（探测→恢复/切换→所有权清理）与 8 场景模拟。

---

## 10. 改动清单（v3）

| 文件 | 改动 | 性质 |
|---|---|---|
| `lib\Selector.psm1` | 新增 `Test-PreSwitchAcceptance`、`Test-PreSwitchReverify`、`Get-PreSwitchBaseline`（把"基准 A + 副本 Challengers"封成一处，避免调用方各自拼参数） | 纯新增 |
| `ClashSpeedTest-v2.ps1` | 新增 `Invoke-PreSwitchProbe`、`Get-PreSwitchAuthorization`、`Add-ArbCounter`；三处写入点各加约 10 行 | 新增 |
| 同上 | `workerSwitch` Ctx 增 `Arbiter`；**请求被接受时**（`New-SwitchSequence` 之前）原子自增 `ManualSwitchSeq` 并写 `ManualSwitchAt`；锁外预检与锁内第 4/5 项改读这些标记 | 小改（已批准） |
| 同上 | `Invoke-MeasurePark` 加可选 `-Preflight`，调用处透传 | 小改（已批准） |
| `lib\Executor.psm1` | **零改动** | — |
| 测试 | 新增 `Run-PreSwitchTests.ps1`；`Run-ExecutorTests.ps1` +7；`Run-CtxContractTests.ps1` 补 `Arbiter` 键 | 新增 |
| 文档 | 白皮书 §5.12、阶段 B 交付说明、使用说明一句 | 文档 |

---

## 11. 决定状态（二轮评审批次已全部固化）

| 项 | 状态 |
|---|---|
| `Invoke-MeasurePark -Preflight` | 已批准，纳入 §4 / §10 |
| `workerSwitch` Ctx 增 `Arbiter` | 已批准，纳入 §6.4 / §10 |
| 手动标记时机 | 改为"请求被接受后、执行切换前"，失败也保留（§6.2） |
| 标记原子递增 | 必须，`Monitor` + `SyncRoot` 读改写（§6.2） |
| 决策重算单列 | 已单列为第 9 项中的第 7 项，独立失败码 `decision_changed`（§3） |
| `Challengers` 传副本不写回 | 保持（§5.1） |
| `Executor.psm1` | 保持零改动 |
| 阶段 A 其他代码 | 不扩大修改范围（仅上述两处接口） |
| 不增加 `FailStreak` / 同名点击算接管 / 探测证据入档 / 低速恢复原节点 / 三处全覆盖 | 保持 |

本版不再有待你拍板的设计项；批准后即按 §10 开始改源码，先改 `Selector.psm1` 纯函数与单测，再改 worker 与三处写入点。
