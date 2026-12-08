# BUILD_EXECUTION_REVIEW.md — 构建执行材料审查包说明

阶段：构建前审查 · 第十二轮（双脚本状态函数分别覆盖 + 清单标准格式版；材料**待实际源码核验，尚未冻结**）
日期：2026-12-07
授权状态：**D1、D2 及三项配置决策已批准；实际生成 EXE 仍未授权。** 本轮只修复脚本与机制，未调用 ps2exe、未生成 EXE、未写入生产 runtime。

---

## 1. 材料清单

| 文件 | 角色 | 字节数 | 说明 |
|---|---|---|---|
| `BUILD_EXECUTE.ps1` | 受控构建执行脚本 | 52916 | 环境/路径守卫 → 工具身份固定 → 输入一致性与快照 → 环境隔离 → 准备 WorkRoot → 调用构建 → 产物完整性 → 内联校验 → 落记录 |
| `BUILD_VERIFY.ps1` | 独立产物验证脚本 | 23640 | 不读执行脚本结论、不共享运行状态；内联同一套冻结基准，只读提取内嵌 bundle 并逐项核对 |
| `BUILD_ROLLBACK.md` | 失败清理与回滚说明 | 8529 | 界定可清理范围、不得触碰对象、分场景动作与安全清理命令（含内部链接树守卫） |
| `BUILD_RECORD.schema.json` | 记录结构定义 | 9567 | 定义 BUILD_RECORD 字段、类型与必填项；不预写成功值 |
| `BUILD_SELFTEST.ps1` | 离线自测脚本 | 9366 | 提取两份主脚本真实状态函数与目录集合纯函数注入作用域后跑转换矩阵、一致性与目录集合断言；不调用 ps2exe、不生成 EXE |
| `BUILD_EXECUTION_REVIEW.md` | 本说明 | 以打包清单为准 | 轮次口径、审查落点、分层状态与边界重申 |
| `BUILD_EXECUTION_SHA256SUMS.txt` | 哈希清单 | 以打包清单为准 | 标准 GNU `sha256sum` 格式（`<SHA-256>  <文件名>`），可直接 `sha256sum -c` 复核 |

记录文件在运行时生成于已验证安全目录 `records\`：
- `BUILD_RECORD-<时间戳>-<guid>.json` — 构建执行记录（含失败阶段与错误）
- `VERIFY_REPORT-<时间戳>-<guid>.json` — 独立验证报告

---

## 2. R1–R6 六项审查落点（第八轮实现口径）

| 编号 | 检查项 | 代码落点 | 处置口径 |
|---|---|---|---|
| **R1** | 冻结基线 / 快照 / WorkRoot 三者一致 | 首检对冻结基准逐项比对；二次读取建快照后**再次对基准复核**；`preCopy` 复核 SourceRoot；`postCopy` 复核 WorkRoot 副本；`preInvoke` 复核**实际交给构建的 WorkRoot 副本**（非 SourceRoot）；副本置只读 | 任一缺失/字节/哈希不符 → 对应检查点 FAIL，退出码 1，不进入构建 |
| **R2** | 产物身份：EXE 确实含本次冻结 13 项 | `Read-ExeBundle` 只认 `*.bundle.ps1`；统计候选数量，记录全部资源名、候选数、最终选择；提取后读 `EmbeddedLibVersion`，`Parse-PayloadEntries` 回解 ZIP 逐项哈希；冻结基线 ↔ 快照 ↔ 内嵌条目三方对照 | 0 候选 / 多候选歧义 / 流不可读 / 读取异常 → `NOT_VERIFIED`；可提取但哈希/戳/特征/token 不符 → `FAIL`；不可提取不判完整通过，退出码 3 |
| **R3** | 版本信息三查：FileVersion / ProductVersion / 内嵌戳 | 读 `VersionInfo.FileVersion`、`ProductVersion`（来自真实产物）均须等于 2.6.11.0；核对内嵌 `EmbeddedLibVersion=2.6.11.0-f04-5ae59e87`；三者并入 `versionInfo` | 任一不符 → FAIL，退出码 3；`BUILD_VERIFY.ps1` 独立复核同三项 |
| **R4** | 记录/报告落盘失败必须明确非零退出 | `Save-Record` / `Save-VerifyReport` 包 try/catch；记录未成功落盘时，即使原计划码为 0 也以退出码 **4** 退出；文件名带 guid 后缀避免同秒覆盖 | 记录写盘失败不得返回成功；原始失败阶段码（1/2/3）保留 |
| **R5** | 独立验证：VERIFY 重读文件、重算哈希，不复用执行阶段数据 | `BUILD_VERIFY.ps1` 内联同一套冻结基准；不 import / 不读取 BUILD_EXECUTE 模块、函数、`BUILD_RECORD`；EXE 复制到 TEMP 探针后现场重算 SHA-256 与条目哈希 | 执行记录只作旁证，不作通过依据；VERIFY 报告自采现场值 |
| **R6** | 目录安全：生产目录 / 链接 / 前缀边界 / 父目录闭环 | `Assert-SafePath` 规范化路径；禁止位置按**目录分隔符边界**比较（防 `ClashAutoNode` 误纳 `ClashAutoNode_backup`）；**逐级检查父目录** ReparsePoint；拒绝最终点链接；`WorkRoot` 目录名精确等于 `build_root`；`BUILD_VERIFY.ps1` 同时保护 `ExePath` 与 `ReportDir` | 命中禁止位置 / 祖先或目标链接 / 同名兄弟目录 → 抛错退出 1；不顺着链接操作外部位置 |

---

## 3. 各轮收紧的修复点（含第八轮阻断项修订）

### 3.1 记录与报告目录安全回退（R1 阻断项）

- 记录/报告目录**先行解析并落定**：先验证脚本内安全默认目录 `records\`；用户传入目录被路径守卫拒绝时，**回退到该安全默认目录**，绝不再向被拒绝的路径写入。
- 安全默认目录也不可用时，不尝试任何未验证路径，直接以记录/报告落盘失败结束（退出码 4）。
- `Save-Record` / `Save-VerifyReport` 只写已验证的 `recordDir` / `reportDir`，不引用原始未验证入参。

### 3.2 WorkRoot 内部链接树防护（R2 阻断项）

- 已存在 WorkRoot 时枚举**全部子目录与文件**（不只文件），内部任何 ReparsePoint 一律拒绝。
- 复制目标子目录逐级祖先链接守卫；复制后复查目标目录与副本文件本身是否为链接点。
- 回滚脚本清理前同样递归枚举 `build_root` 内部全部链接点，命中即中止删除。

### 3.3 冻结版本常量不可覆盖（R3 阻断项）

- 公开版本 `2.6.11.0`、内嵌戳 `2.6.11.0-f04-5ae59e87`、ps2exe `1.0.18` 为脚本内**不可变常量**；EXECUTE / VERIFY 均移除对应可覆盖参数，调用方无法用外部入参替换验证基准。

### 3.4 工具命令来源强制验证（R4 补强）

- 命令来源以命令绑定的 **Module 对象**为准：校验 `cmd.Module.Name` 与隔离模块名一致、`cmd.Module.ModuleBase` 位于隔离目录边界内；**不把 `cmd.Source` 当作文件路径**（其可能只是模块名标识）。
- 检查同名命令冲突：除当前隔离模块提供的命令外，其他来源同名命令一律拒绝。
- **子进程调用前再次复核**工具四文件与 BuilderScript 冻结哈希，封堵首次校验到子进程加载之间的时间窗口替换。

### 3.5 L1 / L2 状态一致性（R5 阻断项）

- L1：存在/大小/哈希通过后仍为 `PENDING`，**FileVersion/ProductVersion 全部通过后才置 PASS**；任一不符置 FAIL。
- L2：戳、payload 严格集合、三方对照、F-04 特征、禁止 token 全部完成后才置 PASS；中途失败先置 FAIL。
- 落盘前 `PENDING` 归一为 `NOT_VERIFIED`，不留过期 PASS/PENDING；提前退出分支也把当前分层状态写入记录。
- 整体 verdict 汇总：**FAIL 优先**，其次 NOT_VERIFIED，最后 PASS；VERIFY 中 L1 已 FAIL 时不被 NOT_VERIFIED 覆盖。

### 3.6 ZIP payload 严格集合校验（R6 补强）

- 明确要求：文件条目数 = 13；实际文件名集合 = 冻结 Rel 集合；重复条目 = 0；未知条目 = 0；缺失条目 = 0；异常路径（`..`、绝对路径、盘符）= 0；目录条目 = 0。
- 解析异常被收口为 NOT_VERIFIED/FAIL，不直接崩溃；`Parse-PayloadEntries` 返回解析状态、错误与条目统计。
- 禁止 token 在解码后的 13 个实际文件内容上扫描；额外文件不存在于合法集合内。

### 3.7 同快照探针（产物哈希与内嵌身份同源）

- 统一流程：原始 EXE → 复制到唯一受控探针 → 对**探针**计算 SHA-256/大小 → 从**同一探针**提取程序集资源、读版本信息与 payload。
- 哈希记录与资源提取来自同一份字节快照，避免两次操作之间文件被替换导致记录哈希与提取对象不一致。

### 3.8 路径规范化：绝对 / 相对分支（第八轮阻断项）

- `Assert-SafePath` 先判断 `IsPathRooted`：盘符 / UNC 绝对路径直接 `GetFullPath`；仅相对路径才拼到当前工作目录。避免 5.1 的 `Join-Path` 把绝对子路径错误拼成 `当前目录\C:\...`。
- EXECUTE 与 VERIFY 共用同一规范化规则；覆盖盘符绝对路径、UNC 路径与相对路径。

### 3.9 探针受控目录（第八轮补强）

- 探针不再使用可能被劫持的 `%TEMP%`：EXECUTE 用脚本目录下已通过 R6 守卫的 `probe_tmp\`；VERIFY 用已验证报告目录下的 `.probe\` 子目录。
- 探针目录同样检查禁止位置、祖先与目标链接点；各退出路径（含资源不可提取、探针异常、零字节）都清理探针临时副本。

### 3.10 ZIP 条目大小写敏感集合（第八轮补强）

- 条目映射与冻结期望集合均使用 `StringComparer.Ordinal`（大小写敏感）；`lib/Core.psm1` 与 `LIB/CORE.PSM1` 不会被视为同名。
- 重复、未知、缺失、异常路径、目录条目均计入严格集合校验。

### 3.11 目录树枚举异常不忽略（第八轮补强）

- WorkRoot 与回滚目录树枚举改为 `ErrorAction Stop`；任一位置无法读取即记 `TREE_SCAN_INCOMPLETE` 并停止，不把"没扫到链接点"当作"整棵树确认无链接"。

### 3.12 构建调用记录如实反映退出码（第八轮补强）

- 子进程退出码为 0 才记 `build.invoke = PASS`；非 0 记 FAIL 并写入 failures，不因为最终文件存在就把失败调用记成成功；产物有无仍由第 7 节完整性检查判定。

### 3.13 verdict 汇总覆盖全部提前退出分支（第八轮阻断项）

- EXECUTE 的 verdict 汇总收进 `Exit-WithCode`：任一 L1/L2 FAIL → FAIL；无 FAIL 但有 NOT_VERIFIED/PENDING → NOT_VERIFIED；全 PASS 且无前置/构建失败 → PASS；**PENDING 绝不产生 PASS**。
- `artifact.identity.status` 与最终 verdict 保持一致，不出现"L2=FAIL、verdict=NOT_VERIFIED"这类自相矛盾记录。
- VERIFY 所有 L2 检查完成后才置 L2=PASS；汇总时 L1/L2 任一 PENDING 或 NOT_VERIFIED 都不得判整体 PASS；payload 不可用未扫描 token 记 NOT_VERIFIED，不用 0 次扫描等同 0 次命中。

### 3.14 构建子进程失败绝不判 PASS（第九轮阻断项）

- 新增独立 `buildInvocationFailed` 标志：子进程退出码非 0 即置位。
- 标志置位后，即使产物存在且 L1/L2 通过，最终整体 verdict 仍为 FAIL、退出码非零（退出码 2）；产物检查继续执行以保留诊断信息，但不能改变失败结论。

### 3.15 preInvoke 最后一道目录安全闸门（第九轮阻断项）

- 调用构建前同时执行：全目录树 ReparsePoint 检查（枚举异常记 `TREE_SCAN_INCOMPLETE`）、13 个预期文件逐项哈希复核、文件本身与父目录链接检查、文件清单与冻结结构精确核对（Ordinal 集合；不允许未登记的额外文件/目录，也不允许缺失条目）。
- 不只证明 13 个文件哈希正确，还证明实际构建目录符合冻结结构；外部进程在后段插入的 junction / 被替换成外部符号链接的副本都会被拦下。

### 3.16 分层状态 FAIL 优先合并，禁止降级（第九轮阻断项）

- 两脚本统一 `Set-LayerStatus`：状态优先级 **FAIL > NOT_VERIFIED > PASS > PENDING**（权重 FAIL=3 > NOT_VERIFIED=2 > PASS=1 > PENDING=0）；后续检查只取更确定/更严重状态，与检查顺序无关。
- 已确认 FAIL 的层级不会被后续 NOT_VERIFIED 检查覆盖（如 payload 集合 FAIL 后 token 未扫描，L2 仍保留 FAIL）。

### 3.17 L1 已知失败记 FAIL；探针残留与异常收口（第九轮补强）

- EXE 缺失、零字节、staging 残留、VersionInfo 读取异常等已知 L1 失败一律记 L1=FAIL，不再归一为 NOT_VERIFIED。
- 零字节 / staging 残留等提前退出分支也清理已创建的探针临时副本；VERIFY 的 VersionInfo 读取纳入统一 try/catch 失败收口。

### 3.18 命令模块身份与记录路径精确化（第九轮补强）

- 命令绑定模块的 `ModuleBase` 必须与本次 `Import-Module` 得到的模块**完全相等**，不接受仅同名或仅路径前缀落在隔离目录内的其它模块。
- `BUILD_RECORD` 记录规范化完成后的实际绝对路径（SourceRoot / WorkRoot / BuilderScript），而非入参原值；VERIFY 控制台输出前先同步分层，避免显示 PENDING 而 JSON 已是 PASS。

### 3.19 状态转换函数修正与目录集合闭环（第十轮阻断项）

- **状态权重修正**：原实现把 PENDING 排在 PASS 之上，导致合格 EXE 的 L1/L2 停在 PENDING、整体误判 NOT_VERIFIED。第十轮权重改为 **FAIL=3 > NOT_VERIFIED=2 > PASS=1 > PENDING=0**；新状态权重不低于当前才采纳，转换矩阵：PENDING→PASS/NOT_VERIFIED/FAIL 允许，PASS→NOT_VERIFIED/FAIL 允许，NOT_VERIFIED→FAIL 允许，FAIL→任何其它状态禁止。
- **两脚本统一状态通道**：EXECUTE 与 VERIFY 的所有检查点状态更新一律经过 `Set-LayerStatus`，不再存在部分分支直接修改变量、部分分支走函数的两套机制；仅初始 PENDING 声明与函数体内赋值例外。
- **目录集合精确核验**：`Confirm-WorkRootStructure` 分别维护预期/实际文件集合与目录集合（均 Ordinal 大小写敏感）；额外空目录、缺失预期目录、大小写不同目录（`LIB/` 与 `lib/`）一律拒绝。
- **离线自测**：`BUILD_SELFTEST.ps1` 覆盖 10 组单步转换、4 组顺序组合、4 类目录集合场景，共 18 条断言全部通过（PASS=18 FAIL=0，退出码 0）；自测不调用 ps2exe、不生成 EXE、不触碰 runtime。（此为第十轮当时口径；第十二轮双脚本覆盖后的当前口径见 3.21，PASS=42。）

### 3.20 材料一致性与自测独立性（第十一轮补强）

- **口径统一**：清除材料中残留的旧状态权重表述（`FAIL > NOT_VERIFIED > PENDING > PASS`），全部统一为第十轮规则 **FAIL > NOT_VERIFIED > PASS > PENDING**（FAIL=3 > NOT_VERIFIED=2 > PASS=1 > PENDING=0）；`BUILD_ROLLBACK.md` 复核无同类旧口径。
- **自测直接调用主脚本真实函数**：目录集合比对抽为无文件系统依赖的纯函数 `Test-WorkRootDirSets`，由 `Confirm-WorkRootStructure` 内部调用；自测运行时从主脚本源码提取 `Set-LayerStatus`、`Test-WorkRootDirSets` 的实际函数体注入作用域后调用，不再内联复制第二份权重表或比对逻辑，避免测试实现与生产脚本出现两套并行规则。

### 3.21 双脚本状态函数分别覆盖与清单标准格式（第十二轮补强）

- **EXECUTE / VERIFY 分别验证，不互相替代**：第十一轮自测仅提取并调用了 `BUILD_EXECUTE.ps1` 的 `Set-LayerStatus`；本轮改为分别从 `BUILD_EXECUTE.ps1`、`BUILD_VERIFY.ps1` 提取各自真实的 `Set-LayerStatus` 函数体（分别重命名注入以避免同名冲突），各自初始化对应状态变量（EXECUTE 用 `l1Status/l2Status`，VERIFY 用 `l1/l2`），用同一套转换矩阵分别执行。两份函数各覆盖 10 组单步转换与 4 组顺序组合，另加 10 项两份函数行为一致性断言；目录集合 4 类场景保持不变。共 **42 条断言全部通过（PASS=42 FAIL=0，退出码 0）**。
- **一致性护栏**：同一组初始态/新态序列下，两份 `Set-LayerStatus` 的最终状态必须一致；若后续任一脚本的状态函数被改动而另一份未同步，自测会直接在一致性断言上失败，不能再用一份脚本的测试结果替代另一份。
- **清单标准格式**：`BUILD_EXECUTION_SHA256SUMS.txt` 改为标准 GNU `sha256sum` 可读格式（`<SHA-256>  <文件名>`，两个空格分隔），不再在行内写文件大小；各文件字节数在本节材料清单表中单独记录，确保 Windows / Linux 标准校验工具可直接 `sha256sum -c` 复核。
- 本轮只补强测试覆盖与清单格式，未修改生产 runtime，未调用 ps2exe，未生成或启动 EXE。

---

## 4. L1 / L2 / L3 分层（不得跨层宣称通过）

| 等级 | 条件 | 由谁判定 | 当前状态 |
|---|---|---|---|
| **L1** 构建成功 | EXE 真实存在、非零、记录 SHA-256、FileVersion/ProductVersion 正确 | `BUILD_EXECUTE.ps1` 第 7、8.1 节；`BUILD_VERIFY.ps1` 独立复核 | 未首次构建，**待评估** |
| **L2** 嵌入完整性 | bundle 可可靠解包、13 项字节/哈希一致、内嵌戳正确、F-04 特征在、禁止 token 0 命中（在解码 payload 内扫描） | `BUILD_EXECUTE.ps1` 第 8 节；`BUILD_VERIFY.ps1` 第 3–7 节独立复核；提取不可靠记 NOT_VERIFIED | 未首次构建，**待评估** |
| **L3** 运行验证 | 独立启动、真实加载 runtime 目录、核心功能实测通过 | 后续真实环境验证阶段单独审查，**本构建流程不覆盖** | **NOT_STARTED** |

**口径约束：**
- L1 ≠ L3：首次 EXE 即使生成并通过 L1/L2，也**不能**宣布生产七项（TUN、真实代理切换、真实吞吐、Guard 接管、长稳、30 天运行）通过。
- L1、L2 各自维护独立状态，整体 verdict 再由两层结果汇总，不使用单一全局计数器代替两套分层。
- R2 无法可靠提取内嵌资源时，L2 记 `NOT_VERIFIED`，整体不得判构建完整通过。

---

## 5. NOT_VERIFIED 与 FAIL 边界（已确认口径）

| 情况 | 状态 | 退出码 |
|---|---|---|
| 内嵌资源成功提取，13 项哈希全部一致 | PASS | 0 |
| 内嵌资源无法提取 | NOT_VERIFIED | 3 |
| 资源提取存在歧义或不可靠 | NOT_VERIFIED | 3 |
| 资源成功提取，但哈希不一致 | FAIL | 3 |
| 内嵌版本戳不一致 | FAIL | 3 |
| 特征或 token 校验不一致 | FAIL | 3 |

**坚持口径：** NOT_VERIFIED ≠ FAIL，也绝对 ≠ PASS。`BUILD_RECORD.verdict` 与 `VERIFY_REPORT.verdict` 分别保留实际状态；退出码 3 不被笼统写成"构建失败"，需结合 verdict 区分 FAIL 还是 NOT_VERIFIED。VERIFY 退出码：PASS=0、FAIL=1、NOT_VERIFIED=3、报告落盘失败=4。

---

## 6. 工具与构建脚本身份固定

- **ps2exe 1.0.18**：版本号、ModuleBase 隔离边界、命令来源模块与路径、psd1/psm1/ps1/nupkg 的 SHA-256 均须与 D1 冻结基准**逐项比对**；只记录哈希不算验证，不一致即中止。
- **BuilderScript**：`build_f04_stamped.ps1` 必须与已审查版本固定哈希比对，一致才允许调用；子进程调用前复核一次。
- 隔离根比较使用规范化路径 + 目录分隔符边界，不用裸 `StartsWith`。

---

## 7. WorkRoot 策略

- 不存在：创建。
- 已存在且为空：允许使用。
- 已存在且非空：**停止并报告**，脚本不自动递归删除任何历史内容；清理由单独的人工回滚流程处理。
- 内部目录树不得存在任何链接点；构建过程不启动生成的 EXE，不写入生产 runtime；旧 EXE 与 runtime 仅只读探针。

---

## 8. 回滚范围（摘要，详见 BUILD_ROLLBACK.md）

- **可清理**：`build_root\` 全部中间产物与残留；TEMP 探针副本。
- **保留**：`records\` 下的 BUILD_RECORD 与 VERIFY_REPORT（审计证据）。
- **不得触碰**：签署源码包、基准解压/发布源、原始 `build.ps1`、隔离 ps2exe、桌面旧 EXE、生产 runtime、历史快照。
- **不在本流程**：候选 EXE 进入发布目录后的替换/卸载/回滚，属后续生产发布审查。

---

## 9. 本轮静态自查结果

| 检查项 | 结果 |
|---|---|
| 两脚本语法解析 | 0 错误（5.1 Parser） |
| `BUILD_RECORD.schema.json` | JSON 可解析，结构有效 |
| 旧函数/旧删除分支残留 | 0 处 |
| 禁用下载/升级 cmdlet | 可执行代码内 0 处 |
| 生产/runtime 写入 | 无；写入仅指向 `build_root` 与已验证 `records\` |
| 基准表一致性 | 13/13 与 `stage\release\src` 字节数 + SHA-256 一致 |
| 编码 | 三份 ps1（EXECUTE / VERIFY / SELFTEST）UTF-8 BOM + CRLF，5.1 中文可读 |
| 离线自测 | PASS=42 FAIL=0，退出码 0（EXECUTE 14 + VERIFY 14 + 一致性 10 + 目录集合 4） |

---

## 10. 已知限制与待首次构建验证项

1. **脚本尚未在真实构建中跑过一次**（实际构建未授权）。以下需首次构建实测：ps2exe 打包后内嵌资源的确切名称；产物 VersionInfo 实际取值；EXE 体积与旧件差值是否与 bundle 增量同量级。
2. 探针临时文件在程序集加载后可能被锁，脚本尝试删除但不保证成功；不影响产物与源文件。
3. 本流程不覆盖真实环境验证（TUN、真实代理切换、吞吐、Guard 接管、长稳、30 天运行），属后续单独审查。

---

## 11. 边界重申

- 公开程序版本仍为 **2.6.11.0**；EXE 未重建；桌面现有件哈希仍为 `6fe61761…`。
- 生产七项仍 **NOT VERIFIED**；未批准正式发布、EXE 发布、安装包发布、生产部署、真实环境可用性声明。
- 在明确说出「授权实际构建」之前：不调用 ps2exe、不生成 EXE、不修改生产 runtime。
- 已签署源码包（`5ae59e87…`）与 RC 验收结论不受本轮材料影响。
