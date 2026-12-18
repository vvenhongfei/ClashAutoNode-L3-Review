# 阶段 B：切前 3 秒实测 + 锁内九项准入 — 交付说明

生成时间：2026-12-03
版本号：仍为 2.6.11.0（**未重建 EXE、未改版本号**，本阶段只交付源码与测试）
开发副本：`C:\Users\Administrator\Desktop\clash测速软件\v2-preview-stageB`
原始基线：`C:\Users\Administrator\Desktop\clash测速软件\v2-preview`（只读，未改动）

---

## 一、这一版做了什么

阶段 A 的切换是"测完 → 算分 → 直接写"。阶段 B 在"算分"和"写"之间插了一道**切前 3 秒实测**，并且把"到底能不能写"这件事从决策时的判断，改成**在写锁里重新成立一次**。

一次自动切换现在走这条链：

1. 决策层给出候选 X（原有逻辑，评分/门禁/冷却/限频全部不变）
2. `Invoke-PreSwitchProbe` 登记所有权 → park 到 X（走唯一写入入口，`-Kind measure`）→ 沉降 500ms → 单窗口 3 秒实测 → 三分类判定 → 写 `probe-<轮次>` 证据
3. 通过：**保持 park、保留所有权**，把"候选 + 样本 + 基准 ManualSeq + ownerToken"交给下一步
4. `Get-PreSwitchAuthorization` 生成一个 `-Preflight` 闭包；`Invoke-SwitchStep` 在**已持有写锁之后**调用它，把九项全部按现场值重算
5. 九项全过才写 INTENT、才发 PUT；任一不过返回 `PREFLIGHT_REJECTED`，代理组一个字节都不动
6. 写入成功清所有权；失败按语义恢复原节点（`Invoke-MeasureRestore`），UNKNOWN_OUTCOME 保留 `keep_retest` 不重放

三个自动写入点（`cycle` / `archive_eval` / `fast_swap`）走的是**同一套** 探测 + 授权函数，没有各自复制一份实现。

## 二、实际改动的文件（全量对照原始基线）

| 文件 | 大小 | SHA-256（新） | 原始 SHA-256（前 12 位） |
|---|---|---|---|
| `ClashSpeedTest-v2.ps1` | 315,470 | `d8e9d625d63067f9a18845558315df718978e03971f860b8debe39a9a2273ee3` | `192678d02ae8` |
| `lib\Selector.psm1` | 67,851 | `d055680dff81d9a40ee52a5a60d14dee6cd4b731bb9aa59653132e961cfdaf0d` | `32e9c8feff99` |
| `lib\Lock.psm1` | 5,610 | `755384a3c832c951f318f0360373e46040b5e2cc0c1d9c2df17d9ca03023d2c1` | `a1fe5d2d246c` |
| `tests\Run-ExecutorTests.ps1` | 19,468 | `f82065962488b55d098c2bb5de306881a1fccb7dcdeb887a037c233ad026d469` | `7a0b18dc6526` |
| `tests\Run-PreSwitchTests.ps1` | 10,716 | `2f92a169e723d0e52f0a598a7614e6dd7351b008b3cd235299c8a7e802893941` | 新增 |

**总计改动 3 个源文件 + 2 个测试文件**，其余 118 个文件逐字节未变。

关键的一条：`lib\Executor.psm1` **零修改**，哈希仍是 `516dd8683c0ac549a37670031a9d33d0cc23527aa2aa2fa572af88039d1edd53`。切前实测没有在 Executor 里开任何后门，唯一写入入口的前提没有被破坏。

### 逐处改动

**`lib\Selector.psm1`（末尾，导出表之前新增三个纯函数）**

- `Get-PreSwitchBaseline`：封住 `BaselineNode / DecisionId / OwnerToken / ManualSeq0 / Challengers / StartedAt`，Challengers 做深拷贝。原因很实在：`Get-SwitchDecision` 会**就地自增**传入的 `$Challengers`（722-726 行），拿原对象重算一次就把 ConfirmCycles 污染一次。
- `Test-PreSwitchAcceptance`：三分类。`full3s` = 正常跑完且窗口 ≥2.5s、字节 ≥64KB；`capped` = 撞 50MB 上限但字节 ≥1MB、窗口 ≥0.5s；`invalid` = 其余。再叠加过期（>90s → `probe_stale`）与地板（<8 Mbps → `probe_slow`）。**capped 不是"通过"，只是"没跑满但够长"**，判据独立于停止原因。
- `Test-PreSwitchReverify`：九项固定顺序 `owner → guard → current → manual_hold → manual_takeover → candidate → decision → cooldown/rate → probe`，返回 `Allowed / Reason / Gate / Results[9]`。第 6 项（候选是否仍合格）与第 7 项（决策是否仍指向它）分开算——这是评审要求单列的那一项，测试里也钉住了两者互不代偿。

**`lib\Lock.psm1`（新增 `Add-ArbCounter` 并导出）**

`Monitor.Enter($Arbiter.SyncRoot)` 里读-加-写，原子递增；Arbiter 为空返回 0 而不是抛。给 `ManualSwitchSeq` 用。

**`ClashSpeedTest-v2.ps1`（主体）**

- `Invoke-MeasurePark` 增加可选 `-Token` 与 `-Preflight`：在写锁内确认 `MeasureOwner` 仍是本轮、且 `GuardOwnsSwitch=false`，失败返回 `owner_lost:<reason>`，不写 INTENT 不发 PUT。不带这两个参数时行为与阶段 A 完全一致（Parked / Unknown 语义不变）。
- 新增 `Invoke-PreSwitchProbe`、`Get-PreSwitchAuthorization`，以及三个共享读取器 `Get-CombinedLastManualAt`（本地 + Arb 的 `ManualSwitchAt/ExternalSwitchAt`）、`Get-CombinedLastSwitchAt`、`Get-RecentSwitchHistory`（本地 switchHistory ∪ journal 近 60 分钟，按 SequenceId 去重）、`Test-FastLaneStillPicks`（快速通道谓词）。
- 三个入口按同一模板接入：探测 → 授权闭包 → 原 `Invoke-SwitchStep` 加 `-Preflight` → 成功清所有权 / 失败恢复或 `keep_retest`。
- `workerSwitch`：Ctx 必需键与值都加 `Arbiter`，导入 `Lock.psm1`，在 `New-SwitchSequence` 之前执行 `Add-ArbCounter -Key 'ManualSwitchSeq'` 并写 `ManualSwitchAt`。宿主侧 ctx 构造同步更新（Ctx 契约测试 6/6 通过，workerSwitch 读到 9 键、必需 9 键）。

**手动接管标记的时机**：放在"请求被接受、尚未发 PUT"的位置，而不是"切换成功之后"。语义是"用户要接管"，不是"用户切成功"——后面失败也保留标记，自动侧看到序号变了就放弃本轮。这正是评审要求的语义。

## 三、测试结果

全部用 Windows PowerShell 5.1（`C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe`）跑，pwsh 7 跑 worker 会挂在 `ServicePointManager`，属于既有已知环境限制。

### 21 套测试，0 失败

| 套件 | 结果 |
|---|---|
| Run-AutoPlanTests | 22 PASS / 0 FAIL |
| Run-BandwidthPrefilterTests | fail=0 |
| Run-CtxContractTests | 6 PASS / 0 FAIL |
| Run-ExecutorTests | **20 PASS / 0 FAIL**（原 13 + 新增 7） |
| Run-ExitGroupTests | fail=0 |
| Run-GenerationTests | 6 PASS / 0 FAIL |
| Run-GroupGateTests | 6 PASS / 0 FAIL |
| Run-GuardTests | 11 PASS / 0 FAIL |
| Run-IdleGuardTests | fail=0 |
| Run-JournalTests | 6 PASS / 0 FAIL |
| Run-LockTests | 5 PASS / 0 FAIL |
| Run-NotifyTests | 9 PASS / 0 FAIL |
| Run-OfflineTests | 18 PASS / 0 FAIL / 4 SKIP |
| Run-PreSwitchTests（新） | **29 例 fail=0** |
| Run-RecoveryTests | 15 PASS / 0 FAIL |
| Run-RetestStampTests | fail=0 |
| Run-RollingRetestTests | fail=0 |
| Run-SelectorTests | 28 PASS / 0 FAIL |
| Run-SpecTests | 19 PASS / 0 FAIL |
| Run-SwitchStateTests | fail=0 |
| Run-UsageV268Tests | fail=0 |

另有全仓语法检查：`.ps1/.psm1` 共 0 个解析错误（主脚本、11 个 lib、21 套测试、build.ps1 全覆盖）。

主脚本里 6 个 worker 的脚本体是**字符串**，`ParseFile` 查不到里面的错，所以额外按 `$script:workerX = @'…'@` 抽出 6 段正文分别 `ParseInput`：全部 0 错误（workerAutoLoop 1410 行、workerBandwidth 142 行、workerTestController 86 行、workerSwitch 39 行、workerLatency 32 行、workerGuard 7 行）。这一条很关键——阶段 B 新增的 helper 全在 workerAutoLoop 的字符串体里。

### 新增覆盖点（挑重点）

- 样本三分类边界：capped 但字节不足 1MB → invalid；capped 但窗口 <0.5s → invalid；无 Mbps → invalid；超 90s → `probe_stale`。
- 九项逐项失败码各一例；全过时 `Results` 恰好 9 条；**第 6/7 项独立性**：候选本身合格、但决策已改指 Y → `decision_changed`，不会被候选合格掩盖。
- 基准深拷贝：传原 Challengers 会被自增（测试直接验证这一点），用基准副本重算不污染 ConfirmCycles。
- **200 次并发原子递增无丢失**（4 线程 × 50 次），空 Arbiter 返回 0 不抛。
- Executor 侧 7 个 `PUT=0` 用例（S38–S44）：`owner_changed / manual_hold / cooldown / rate_limit / manual_takeover / decision_changed / probe_stale`。每个都断言四件事同时成立：`PREFLIGHT_REJECTED` + `PreflightReason` 正确、journal 里该 SequenceId 下**没有任何 INTENT 行**、代理组当前节点不变、mock 收到的 PUT 计数为 0。

### 验证等级（按评审要求分开写，不混）

| 类别 | 内容 |
|---|---|
| **单元测试通过** | Selector 三个纯函数、`Add-ArbCounter` 并发、九项重算逻辑、基准不被污染 |
| **模拟验证通过** | Executor 在 mock 控制器上的 `PUT=0` 七例、INTENT 缺失、UNKNOWN_OUTCOME 回读判定、组类型闸门 |
| **代码审查通过** | 三处入口的接入顺序、所有权清理/恢复分支、锁顺序（预检闭包内**不取任何命名锁**，只读状态 + 一次 GET）、无新增写点（静态扫描全仓 `Set-Node` 仅 Executor 一处） |
| **未验证（实机）** | 真实 mihomo/TUN 下的端到端：真节点 park → 3 秒实测 → 切换 → 15 秒验收全链路；真实控制器延迟对写锁占用的影响；真实网络下 capped 样本的实际分布 |

**不把"代码审查通过"当"功能验证通过"。** 上表最后一行就是本阶段交付的真实空缺。

## 四、已知限制与需要你知道的取舍

1. **写锁里有一次 GET `/proxies`**。九项里的"当前节点"必须现场读，读到才可信。代价是控制器无响应时写锁最多被占 6 秒（`TimeoutSec 6`），此时手动点击可能拿到 `WRITE_LOCK_TIMEOUT`。这是"宁可手动失败一次，也不拿旧值放行自动切换"的取舍，符合 fail-closed。
2. **探测本身要花流量与时间**。每次自动切换前多一个 park + 3 秒满速窗口，最坏 50MB（实际 3 秒通常远低于上限）。快速通道现在也要花这 3 秒，"快"指的是不跑全量回测，不再是"零成本"。
3. **手动切换失败也会留下接管标记**。标记打在"请求被接受"时，所以用户点了但最终失败，自动侧仍会放弃这一轮。这是故意的：分不清"用户没切成功"和"用户正在折腾"时，让用户赢。
4. **capped 样本可能高估吞吐**。撞上限说明 3 秒内跑满了 50MB，短窗口均速偏乐观。判据已要求 ≥1MB 且 ≥0.5s，但它终究不是满窗口样本，只作为"够用即可"的准入，不写回评分体系做长期证据（写回的是实测 Mbps，轮次前缀 `probe-`，与全量轮次可区分）。
5. **`workerSwitch` 的 Ctx 契约变了**（新增必需键 `Arbiter`）。程序内部调用点已同步，Ctx 契约测试覆盖；但如果有外部脚本自行构造这个 ctx，会直接 throw。属有意的显式失败，不是静默错位。
6. **`Add-ArbCounter` 放在了 `lib\Lock.psm1`，不是设计文档 §10 写的主脚本**。放在模块里才能被 21 套测试直接调用；主脚本内定义的函数测试套件拿不到。功能等价，位置偏差如实记录。
7. **EXE 不含本阶段代码**。`ClashAutoNode-v2.6.11.0.exe`（442,368 B / `6fe61761…5e34`）保持原样，版本号未动。要用阶段 B，跑源码 `ClashSpeedTest-v2.ps1`；重建 EXE 是后续单独一步。
8. **本次没有基于你上传的 ZIP**。任务书里说"上传后开始阶段 0"，实际推进用的是本机 `v2-preview`（阶段 A 定稿源码）作为基线。哈希与文件数都在上面，可逐字节核对。

## 五、部署与回滚

**部署（源码方式）**

1. 备份现有 `ClashSpeedTest-v2.ps1` 与 `lib\`。
2. 用本包覆盖：主脚本、`lib\Selector.psm1`、`lib\Lock.psm1`。其余 lib 未变，可不动。
3. 数据目录无需迁移。新增内容只有：`probe-*` 轮次名的证据行、`journal\transaction.jsonl` 里多出的序列记录、Arbiter 里多出的 `ManualSwitchSeq` 键。旧版本读这些数据不会报错（不认识的轮次前缀只是轮次名）。
4. 首次启动后看三处即可确认生效：切一次节点时出现 `[切前实测] … Mbps（full3s/capped, ok）`；被拒时 decision 事件里 `BlockedGate=preflight` 或 `pre_switch_probe`；手动点击后自动侧出现 `manual_takeover`。

**回滚**

```
# 回到阶段 A 定稿（逐字节）
Copy-Item 'C:\Users\Administrator\Desktop\clash测速软件\v2-preview\ClashSpeedTest-v2.ps1' 'C:\Users\Administrator\Desktop\clash测速软件\v2-preview-stageB\ClashSpeedTest-v2.ps1' -Force
Copy-Item 'C:\Users\Administrator\Desktop\clash测速软件\v2-preview\lib\Selector.psm1' '...\v2-preview-stageB\lib\' -Force
Copy-Item 'C:\Users\Administrator\Desktop\clash测速软件\v2-preview\lib\Lock.psm1' '...\v2-preview-stageB\lib\' -Force
```

或直接删掉工作副本、用 `v2-preview` 继续跑。原始基线从头到尾没有被写过，`Executor.psm1` 哈希可作证。

## 六、下一步（未做，明确未做）

- 阶段 C：统一准入 `Test-NodeSwitchEligible`，消掉"快速通道 30 Mbps / 候选池 8 Mbps"两套门槛。
- 阶段 D：8 场景模拟 + 30 天刷新模拟 + 切前测速与手动切换的竞争压测。
- 重建 EXE 并升版本号（需要你点头）。
- 待定项仍未拍板：降级锁时在 `New-MeasureOwnership` 拒绝登记（只跳过该轮补测、不阻断启动）；`CLASHAUTONODE_FAULT` 这个仅测试用的故障注入开关去留。
