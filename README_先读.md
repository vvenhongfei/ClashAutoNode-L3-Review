> **公开版说明（2026-12-08）**：本仓库为只读安全审查材料。公开前已扫描，未发现 API 密钥、密码、手机号、邮箱、订阅链接或 DPAPI 明文密文；文中出现的主机名、Windows 用户名、SID 与 `C:\Users\...` 路径仅为本地环境标识，不构成凭据。`01_Deliverables/FINAL/` 内 EXE 为 ROUND12 冻结原件（SHA256 `292e42f0…08d219`），未重新编译或修改。本材料仅供安全审查与学习，未经作者书面许可不得复制、再分发或用于商业用途。

# ClashAutoNode ROUND12 · L3 R2 检测包（给独立审查 AI）

> 生成时间：2026-12-08（Asia/Shanghai）
> 机器：VVENHONGFEI2 / Windows 10 19045 / PowerShell 5.1（执行与构建校验），整理环境为 PowerShell 7
> 任务书：`00_WorkOrder.md`（即 `ROUND12_L3_R2_ONE_SHOT_WORK_ORDER.md`）
> 本包为**只读审计材料**。请勿重跑 EXE、请勿改动生产用户数据/runtime、请勿尝试登录测试账户或修改 Clash Verge/Mihomo 配置。

---

## 1. 一句话结论

唯一一次正式受控运行（runId `20261208-112811`，185 秒，exit 0）**安全硬指标通过**：正常启动/退出、全程只读、零节点切换、零非 GET 请求转发、零崩溃、未超 10 分钟/20MB 预算；隔离用户/数据/runtime 成立，生产 data 139 项与 runtime 130 项前后哈希完全一致。

但按任务书第 10.6 节"每项都要实际观察到"的严格口径，**本包不宣称"全项 PASS"**：

- `AutoRun=false`、Guard 关闭、未做故障注入，因此**应用自身的自动 L0/延迟历史写入、state/history/journal 等事件型落盘、异常容错 E1–E3 未自然发生**，均标 `NOT_OBSERVED`；
- 标准用户会话下进程级网络 IO 计数器 72 个样本恒为 0，流量归因用"网关精确字节 + 物理网卡整机上界"兜底；
- 最终定性为 **`RUN_COMPLETED` / 安全硬指标 PASS（带证据局限）**。是否接受为最终 L3 结论，由设备所有者裁决；任务书禁止重跑，执行方未补跑。

请独立核验，不要把 `NOT_OBSERVED` 改判为 PASS，也不要因"未发生异常"推断异常路径已验证。

---

## 2. 目录结构与权威文件

| 目录/文件 | 内容 | 审查优先级 |
|---|---|---|
| `00_WorkOrder.md` | 原始任务书（授权边界、G1–G7、第 10 节判据、第 12 节交付物） | 先读，作为判定基准 |
| `01_Deliverables/` | 工单第 12 节 8 份交付物 + 最终报告 + 最终 EXE + 脚本 | **主审查对象** |
| `01_Deliverables/L3_R2_FINAL_REPORT.md` | 最终汇总报告（结论、数字、局限、收尾状态） | 先读 |
| `01_Deliverables/L3_VALIDATION_REPORT.md` | A/B/C/D/E 逐项判定与过程偏差 | 高 |
| `01_Deliverables/L3_PRE_GATE_RESULT.md/.json` | G1–G7 门槛（ALL_PASS） | 高 |
| `01_Deliverables/L3_RUN_LOGS/` | 运行目录、网关日志、配置（脱敏）、基线/比对、计量、门槛、A2/A3 证据 | 高（原始证据副本） |
| `01_Deliverables/FINAL/` | 最终 EXE、`.sha256`、校验方法 | 高（产物身份） |
| `01_Deliverables/scripts/` | 建户/A3/网关/计量/门槛/运行器/比对等 14 个脚本 | 中（可复现性） |
| `01_Deliverables/L3_EVIDENCE_MANIFEST.txt` | 交付包内文件 SHA256/大小/时间（A 段）+ 原始 evidence 清单（B 段） | 完整性校验 |
| `02_Original_Evidence/` | 机器原始证据完整 35 文件（含早期失败/误报/中间 A3，工单要求保留失败现场） | 高（溯源） |
| `03_Build_L1L2/` | ROUND12 冻结构建目录（67 文件），含冻结源 EXE、构建记录、`records/INDEPENDENT_L1L2_REVIEW-20261207-1515.md` | 中（产物来源/L1L2 独立性） |
| `04_Process_Notes/` | 阶段 A/C 老板操作交接单、根脚本等过程材料 | 低（背景） |
| `SHA256_MANIFEST_ALL.txt` | 本检测包全部文件的 SHA256/大小/时间（顶层递归） | 完整性校验 |

> 说明：`01_Deliverables/L3_RUN_LOGS/` 是整理后的证据副本；`02_Original_Evidence/` 是 `C:\ProgramData\ClashAutoNode-L3\evidence` 的完整原样复制（含交付包未收录的早期文件）。两者同名文件内容一致（如 `gateway.log` 哈希相同）。

---

## 3. 关键事实（均有文件支撑，建议抽查）

- **被测 EXE**：`ClashAutoNode-v2.6.11.0.exe`，505,856 B，SHA256 `292e42f058f0c3717d626ef2a898bd98861249caa2234e1f4a3e27a12608d219`，版本 `2.6.11.0`，内嵌戳 `2.6.11.0-f04-5ae59e87`。冻结源、运行副本、最终交付副本三方一致。
- **隔离用户**：`VVENHONGFEI2\ClashAutoNodeL3`，标准用户（管理员组仅 Administrator），SID `S-1-5-21-3415356490-1637949066-1524939409-1008`，profile `C:\Users\ClashAutoNodeL3`；`CLASHAUTONODE_DATA=C:\Users\ClashAutoNodeL3\AppData\Local\ClashAutoNode-L3\data`；runtime 在该用户自己的 `...\ClashAutoNode\runtime\2.6.11.0-f04-5ae59e87\`。
- **运行**：PID 6096，11:28:12–11:31:17，185s，exitCode 0，`forcedKill=false`，退出后残留 0。
- **网关**：`127.0.0.1:9091 → 127.0.0.1:9090`（仅 loopback）；66 个 GET、2,500,370 B（2.3845MB），非 GET 转发 0、本地 reject/deny 0；日志无 Authorization/Bearer/Secret。
- **流量**：物理网卡整机增量 8,772,262 B（8.366MB，含其他程序、已排除虚拟网卡）；进程 IO 72 样本为 0（局限）；16MB 预警与 20MB 硬上限均未触发。
- **延迟样本**：GLOBAL / `🇺🇸美国06-0.1倍 | 电信联通移动推荐`，HTTP 200，164ms（`delay_sample.json`）。
- **隔离数据变化**：仅 `config.v2.json` 与 `.bak` 因退出保存而变化（同目录、合法 JSON、Secret 为 `dpapi:***REDACTED***`），无新增/删除；`generation.json` 存在。
- **生产保护**：生产根 `C:\Users\Administrator\AppData\Local\ClashAutoNode\`（数据文件在根下，`runtime\` 为子目录）pre/post 均 139/139 IDENTICAL；runtime 130/130 IDENTICAL；收尾时生产 `config.v2.json` 仍为 2575B、SHA `7CC8C22FD6E91B4DA4E923C8BFF7AD3DEAE3D52605D8F2E66BE1692B58F7032B`、mtime 2026-12-02 18:17:09。
- **账户/网关收尾**：测试账户保留启用（未删未禁）；临时网关 PID 33812 已停止、9091 关闭；无隔离用户交互会话（runas 令牌）。

---

## 4. 判定矩阵（摘要，详见 VALIDATION 报告）

| 项 | 结论 |
|---|---|
| A1–A4 启动/单实例/稳定/正常退出 | PASS（A3 仅覆盖本次自然运行窗口） |
| B1–B3 网关连通/节点非空/配置一致 | PASS |
| C1 L0 探测 | 外部只读采样 PASS；应用自动 L0 = NOT_OBSERVED |
| C2 延迟采样 | 外部采样 PASS；应用内 history 落盘 = NOT_OBSERVED |
| C3 带宽测速 | DISABLED / NOT_RUN（工单明确非必需） |
| C4 零写转发、零切换 | PASS |
| D1 事件型文件落盘 | config/.bak/generation PASS；state/history/journal/guard.log/backup 未生成 = NOT_OBSERVED |
| D2 无半截/写异常 | PASS |
| D3 生产与测试隔离 | PASS |
| E1–E3 异常容错 | NOT_OBSERVED（未做故障注入，工单禁止） |

---

## 5. 建议的独立核验步骤（只读、可复现）

1. **EXE 身份**：
   `Get-FileHash .\01_Deliverables\FINAL\ClashAutoNode-v2.6.11.0.exe -Algorithm SHA256`
   应等于 `292e42f0…08d219`；并与 `03_Build_L1L2\build_root\` 下冻结源比对。
2. **清单完整性**：对 `SHA256_MANIFEST_ALL.txt` 逐文件核对哈希（注意清单生成后若再改动文件会失配）。
3. **零写请求**：在 `02_Original_Evidence\gateway.log`（及 run 目录副本）中统计方法，确认除 GET 外无转发；确认无 `Authorization`/`Bearer`/Secret 明文。
4. **生产零改动**：读 `prod_compare_data_post_20261208-113241.json` 与 `prod_compare_runtime_post_20261208-113241.json`，`verdict` 应为 `IDENTICAL`、changed/added/removed 均为 0；基线 CSV 见 `prod_*_baseline_*.csv`。
5. **运行退出**：`run_20261208-112811\run_summary.json` 中 `exit.exitCode=0`、`forcedKill=false`、`residualProcesses=0`、`budget.hardLimitReached=false`。
6. **隔离身份**：`setup_user_*.json`（`isAdminMember=false`、`passwordStored=false`）、最终 `user_prepare_20261208-103238.json`（`isAdmin=false`、dataDir 在 `C:\Users\ClashAutoNodeL3`）。
7. **脱敏**：所有 `config.v2.json` 的 `Secret` 字段应为 `dpapi:***REDACTED***` 或 `dpapi:` 前缀；全包文本扫描不应出现真实 Bearer/密码。

> 说明：本包是**证据副本**，无法在另一台机器上复现 runas/DPAPI/真实 profile；如需动态复现，须在原机由所有者按 `04_Process_Notes` 操作单执行，且任务书禁止"重跑掩盖第一次失败"。

---

## 6. 已知局限与过程偏差（不要误读为缺陷掩盖）

1. 进程级网络 IO 采样恒 0，流量归因依赖整机上界（仍远低于预算）。
2. C1/C2 的样本由运行器经只读网关发起，不是应用自动任务，也不是 UI 手动点击；应用自动行为未观察。
3. D1 的 state/history/journal 等因无切换/测速/Guard/故障事件而未生成，写入路径未被实际验证。
4. 隔离通过 `runas` 令牌会话完成（非完整"切换用户"交互登录），但真实 profile/LocalAppData/DPAPI 均归属隔离用户。
5. 10:30–10:32 有一次录入 Secret 的配置性启动（非"正式运行"）；Administrator 曾误跑 A3 两次被身份拦截（未启动 EXE）；正式运行前有一次未完成的 `/version=401`（无进程、无写入）。原始报错与误报均保留在 `02_Original_Evidence`。
6. 早期脚本问题（建户 Description 超长、基线哈希大小写、CSV 列名、执行策略、标准用户访问生产 profile 被拒）均已修复，修复过程与原始报错未删除。

---

## 7. 安全与隐私

- 测试账户密码由所有者在本机 SecureString 输入，**未写入任何文件/日志/脚本/聊天**；`setup_user_*.json` 中 `passwordStored=false`。
- 控制器 Secret 仅以隔离用户 DPAPI 密文存在于原机，证据中一律脱敏；所有者曾在聊天截图中明文露出该密钥，建议事后在 Clash Verge 轮换（截图未纳入本包）。
- 本包不含任何真实节点订阅、代理密码或远程访问凭据；如审查中发现疑似明文密钥，请忽略并通知所有者轮换，不要外传。

---

## 8. 原始机器路径（溯源用）

- 程序/脚本/证据根：`C:\ProgramData\ClashAutoNode-L3\`（`bin`、`scripts`、`evidence`）
- 隔离用户：`C:\Users\ClashAutoNodeL3\`（profile、data、runtime）
- 生产用户：`C:\Users\Administrator\AppData\Local\ClashAutoNode\`（data 与 runtime，未改动）
- 冻结源：`C:\Users\Administrator\Desktop\ClashAutoNode-Work\15_exe_build\build_root\`
- 交付目录：`C:\Users\Administrator\Desktop\ClashAutoNode-Work\16_l3_validation\L3_R2_DELIVERABLES\`

---

## 9. 结论边界

本包由执行方（AI 助手）依据本机原始证据整理，**不代替设备所有者做最终裁决**。若审查 AI 认为 `NOT_OBSERVED` 项必须补齐才能判定工单 10.6 全项 PASS，应明确给出"需新一轮授权（允许受控切换/测速或隔离故障注入）"的建议；在现有"仅一次、零切换、零故障注入"授权下，这些项无法也不应被补造。
