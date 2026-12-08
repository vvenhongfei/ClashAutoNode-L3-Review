# REVISION NOTE — ROUND12 校验器最小口径修正（方案 1）

- 归档时间：2026-12-07（Asia/Shanghai）
- 授权依据：老板裁决方案 1 —— 批准两份校验脚本的最小口径修正 + 对现有 EXE 的只读 L2 复核；**不重新构建、不修改产品源码、不部署**。
- 适用产物：`15_exe_build\build_root\ClashAutoNode-v2.6.11.0.exe`（哈希复核前后不变）
- 本次未调用 ps2exe、未启动新 EXE、未触碰桌面旧 EXE 与生产 runtime。

## 一、修正定位

L2 校验器把两类不同性质的资源混进了同一个严格集合：

- **Bundle 主体**：`ClashSpeedTest-v2.ps1`，作为 ps2exe 打包主体存在于 EXE 主体资源文本中，**不在内嵌 payload ZIP**；由 Bundle 校验单独覆盖（逐行一致性 / 版本戳 / F-04 特征）。
- **Payload ZIP**：11 个 lib 模块 + `tool.ico`，严格集合应为 **12 项**。

打包侧无遗漏；缺陷在校验脚本的期望集合口径。原始 `build.ps1` 与 F-04 戳记副本打包口径一致（均为 12 项 payload + 主体）。

## 二、修正前后脚本哈希

| 脚本 | 基线大小 | 基线 SHA-256 | 修订大小 | 修订 SHA-256 |
|---|---:|---|---:|---|
| BUILD_EXECUTE.ps1 | 52,916 B | `d45a525c0137ee6ebaf0f1482b6f4186816e5393e40ab7bce76945f236fa2b40` | 57,002 B | `8c604b76d5606b7e7248645c023a8cdcd026fc2f717ec7b4d60ab56cc9003a20` |
| BUILD_VERIFY.ps1 | 23,640 B | `4b73ec19f32edd148377c292a814db45ec085d78bf427d8aeb7db068d0b8bbf4` | 27,648 B | `5d0a7f4e38857facbdefcf991c9123c759c719f0096ffbf5c1688cd5a730ecc9` |

- 基线原件只读保存在 `baseline\`，未覆盖、未替换冻结 ZIP 与冻结快照文件。
- 修订副本在 `patched\`；原始第十二轮冻结材料保持原样。

## 三、逐项差异清单（两份脚本同源改动）

1. **资源集合拆分**：在 13 项 `$baseline` 基础上派生
   - `$bodyBaseline`：主脚本 `ClashSpeedTest-v2.ps1`（1 项）；
   - `$payloadBaseline`：其余 12 项（11 lib 模块 + tool.ico）。
   - 新增 `$bodySourcePath` 指向冻结主脚本基准（只读引用）。
2. **`Test-PayloadSet` 口径修正**：严格期望集合与数量基准由 13 项改为 12 项 `$payloadBaseline`。
   - 严格检查**全部保留、未放宽**：重复条目、目录条目、越界路径、未知条目、缺失条目均继续判不合格。
3. **新增 `Test-BundleBody` 函数**：读取冻结主脚本基准 → 复核字节数与 SHA-256 → 剔除 `EmbeddedLibVersion`、`EmbeddedLibPayload` 两处注入行后逐行比对 → 返回主体一致性结果。
4. **内嵌逐项哈希比对**：遍历集合由 `$baseline` 改为 `$payloadBaseline`；通过口径文案由 13/13 改为 12/12。
5. **禁止 token 扫描**：遍历集合改 `$payloadBaseline`；**新增 bundle 主体文本扫描**；命中记录结构由纯列表改为 `{ bodyHits, payload }`。
6. **新增 Bundle 主体一致性检查段**（`bundleBody` / `verify.bundleBody`）：主体不一致判 FAIL，基准不可读判 NOT_VERIFIED。

### EXECUTE 脚本特有保留项

- 三方对照 `snapshotMatch` 仍以 13 项 `$baseline` 校验输入快照完整性；`embeddedMatch` 由 payload 逐项比对结果决定；identity 文案改为「snapshot 13/13 agree; embedded payload 12/12 agree」。

### 未改动项

- 产品运行源码、冻结 ZIP、冻结快照文件、原始 `build.ps1`；
- 打包逻辑、ps2exe 调用方式、公开版本号 `2.6.11.0`、内嵌构建戳 `2.6.11.0-f04-5ae59e87`；
- 未通过忽略 missing、放宽数量或关闭严格检查来消除 FAIL。

## 四、只读复核结果（对现有 EXE，未重建）

复核对象哈希：`292e42f058f0c3717d626ef2a898bd98861249caa2234e1f4a3e27a12608d219`，505,856 B（复核前后一致）。

| 检查项 | 结果 | 明细 |
|---|---|---|
| artifact.exists | PASS | 505,856 B |
| artifact.sha256 | PASS | `292e42f0…608d219` |
| publicVersion | PASS | file=2.6.11.0 product=2.6.11.0 |
| bundle.resource | PASS | `ClashSpeedTest-v2.bundle.ps1`（唯一候选） |
| embeddedStamp | PASS | `2.6.11.0-f04-5ae59e87` |
| bundleBody | PASS | 与冻结主体逐行一致；5,835 行；源 325,874 B / `bd9eb665…7d0632` |
| payloadEntries | PASS | 12/12 payload 条目匹配基准；集合精确 |
| f04Features | PASS | `New-RemedialDecisionId`=3、`$lastSwitchDecisionId`=7、`RelationKind`=1、`RMY-`=5 |
| forbiddenTokens | PASS | bundle 主体 + 12 项解码 payload 全部 0 命中 |

- payload 集合：fileCount=12，expectedCount=12，duplicates=0，dirEntries=0，badPath=0，unknown=[]，missing=[]，strictOk=true。
- 分层结果：**L1=PASS，L2=PASS，L3=NOT_STARTED**；verdict=PASS，退出码 0。

## 五、行数统计口径说明（消除 5834 / 5835 差异）

- **比较对象**：冻结主脚本基准文件 `14_exe_build_review\stage\release\src\ClashSpeedTest-v2.ps1` 与 EXE 内嵌 `ClashSpeedTest-v2.bundle.ps1` 主体资源文本。
- **剔除规则**：逐行剔除 `$script:EmbeddedLibVersion`（版本戳注入行）与 `$script:EmbeddedLibPayload`（内嵌包注入行）两处注入行，其余文本必须逐行一致。
- **拆分规则**：按 `\r?\n` 拆分后逐行 Ordinal（大小写敏感）比较。
- **复算结果**：两种拆分规则（`` `n `` 与 `` `r?`n ``）结果一致 —— 总行数 5837，剥离注入行后 5835 行，**逐行差异 0、长度差 0**。
- 早期独立报告记录的 5836 / 5834 行，来自当时另一临时诊断脚本的 `ReadAllLines` 与末尾空行处理口径；本次以修正后验证器 `Test-BundleBody` 的口径为准，一致性结论不变：**Bundle 主体与冻结主脚本逐行一致**。

## 六、记录与报告索引

### 本次修订产出（`rev_round12_verify\`）

- `baseline\BUILD_EXECUTE.orig.ps1` / `baseline\BUILD_VERIFY.orig.ps1`：只读基线原件。
- `patched\BUILD_EXECUTE.ps1` / `patched\BUILD_VERIFY.ps1`：修订副本。
- `records\VERIFY_REPORT-20261207-152848-14c3b5fd.json`：第一轮 PASS 复核报告（历史保留）。
- `records\VERIFY_REPORT-20261207-152828-48fb9df4.json`：中间现场记录（路径推导修正前的 NOT_VERIFIED 判定，保留备查）。
- `records\VERIFY_REPORT-20261207-175708-1ae2fd4d.json`：**第二轮补强后正式 PASS 复核报告**（13,220 B / `03ba3ea22408456282a085c3813606f2afca0507e1358edaadf7ced34ff97f89`，`patched\records\` 有字节一致副本）。

### 历史记录（保持原样，未改写）

- `records\BUILD_RECORD-20261207-151004-77f6b45b.json`：首次构建编排记录，exitCode 3 / FAIL（L1 PASS、L2 payloadSet FAIL）。
- `records\BUILD_RECORD-20261207-150650-d14868ad.json`：首次失败记录，exitCode 1（PS 5.1 重定向环境 `Get-FileHash` 不可用）。
- `records\VERIFY_REPORT-20261207-151337-a5c21831.json`：原始内置验证器复核，L2 FAIL、token NOT_VERIFIED。
- `records\INDEPENDENT_L1L2_REVIEW-20261207-1515.md`：独立提取核验报告。

## 八、第二轮补强：Bundle 注入行识别严格性（方案 1 追加授权）

### 8.1 退回问题

第一轮 `Test-BundleBody` 用 `$line.TrimStart().StartsWith('$script:EmbeddedLibVersion' / '$script:EmbeddedLibPayload')` 按**前缀**剔除行，会跳过所有同名前缀行，而不只剔除预期的两处注入行：

- Bundle 中若额外出现一条同名前缀赋值语句，会被静默跳过、不参与主体逐行比较；
- 后续正则取首次匹配，重复赋值时校验结果可能与脚本实际执行的变量最终值不一致。

这是校验器未覆盖的异常通道，非当前产物已证明存在恶意内容。

### 8.2 最小修正（仅限 `Test-BundleBody` 识别逻辑，两份脚本同源）

1. **精确整行赋值正则**：`^\$script:EmbeddedLibVersion = '[^']*'` / `^\$script:EmbeddedLibPayload = '[^']*'`；注释行、调用形式（如 `$script:EmbeddedLibVersion.ToString()`）等非赋值前缀**不命中**。
2. **计数强制**：版本注入行恰好 1 条、payload 注入行恰好 1 条；计数 ≠ 1 直接判 FAIL，不进入主体比对。
3. **戳值一致性**：提取内嵌版本戳并与冻结 `$script:EmbeddedStamp = 2.6.11.0-f04-5ae59e87` 比对，不一致判 FAIL。
4. **精确剥离**：仅剥离经精确格式确认的两条注入行；其余所有行必须参与逐行比较。
5. **正则字符串**：识别正则由双引号改为单引号，规避 Windows PowerShell 5.1 双引号内变量展开吞空导致正则失效的隐患。

未放宽任何集合检查；未通过忽略缺失、放宽数量或关闭严格检查消除 FAIL。

### 8.3 第二轮脚本哈希（第一轮 round1 → 第二轮 current）

| 脚本 | 第一轮大小 | 第一轮 SHA-256 | 第二轮大小 | 第二轮 SHA-256 |
|---|---:|---|---:|---|
| BUILD_EXECUTE.ps1 | 57,002 B | `8c604b76d5606b7e7248645c023a8cdcd026fc2f717ec7b4d60ab56cc9003a20` | 58,228 B | `c23ddd2a850d8cd506bd85865e98fec7f95a8c0a0a3eb95bc8b523c6d5271304` |
| BUILD_VERIFY.ps1 | 27,648 B | `5d0a7f4e38857facbdefcf991c9123c759c719f0096ffbf5c1688cd5a730ecc9` | 28,851 B | `8f8dff3d478279fd7fc4add5d5868b3269713947e1c3a93658798815301de508` |

- 第一轮补丁留存于 `prev_round1\`，基线原件留存于 `baseline\`，均未覆盖。
- 两补丁经 PS 5.1 解析校验 0 错误、UTF-8 BOM、CRLF、无孤立 LF。

### 8.4 注入行负向自测（`tests\SELFTEST_INJECTION.ps1`，PS 5.1 退出码 0）

- 自测脚本：4,145 B / `0f27ec033f61d03fbf9f87a9f1c13697852d395df6a0275a84bfdc03290a48c2`（UTF-8 BOM + CRLF）。

| 用例 | 预期 | 实际 | 结果 |
|---|---|---|---|
| A 正常主体 | PASS | vCount=1、pCount=1、主体逐行一致 | PASS |
| B 重复版本戳注入行 | FAIL | vCount=2 被计数捕获 | PASS（负向命中） |
| C 额外同名前缀 payload 赋值行 | FAIL | pCount=2 被计数捕获 | PASS（负向命中） |
| D 注释 / 调用形式同名前缀行 | 不误剥 | 两条均不命中注入正则 | PASS |

### 8.5 第二轮只读复核结果（对现有 EXE，未重建）

复核对象哈希：`292e42f058f0c3717d626ef2a898bd98861249caa2234e1f4a3e27a12608d219`，505,856 B（复核前后一致，未调用 ps2exe）。

- `bundleBody`：`injectionVersionCount=1`、`injectionPayloadCount=1`、`stampMatch=true`、`identical=true`、`match=true`；sourceLines/bundleLines=5837，strippedLines=5835，逐行差异 0。
- `payloadSet`：fileCount=12 / expectedCount=12，duplicates=0、dirEntries=0、badPath=0，unknown=[]、missing=[]，strictOk=true；entries 12/12 match=true。
- `features`：`New-RemedialDecisionId`=3、`$lastSwitchDecisionId`=7、`RelationKind`=1、`RMY-`=5。
- `forbiddenTokens`：5 项 token 的 bodyHits=0、payload=[]。
- 分层：**L1=PASS，L2=PASS，L3=NOT_STARTED**；verdict=PASS，退出码 0。

### 8.6 第二轮归档包

- 归档：`15_exe_build\rev_round12_verify_archive.zip`，14 条目（不含 `.probe` 探针临时副本）。
- 打包后 ZIP 大小与 SHA-256 以打包命令实际输出为准（定稿见交付清单）。

## 七、边界声明

- 本次仅完成校验口径修正与现有 EXE 的只读 L2 复核；**未重新构建、未启动 EXE、未做真实代理切换测试、未部署或覆盖任何现有产品**。
- 复核后边界复核：桌面旧 EXE（442,368 B）未动；生产 runtime 仍为旧 10 个版本目录，无 `2.6.11.0-f04-5ae59e87` 新戳目录；无 ClashAutoNode 进程运行。
- **L1 PASS + L2 PASS 不代表 L3 生产功能通过**；L3 生产运行验证未授权、未开始，更不构成部署许可。
