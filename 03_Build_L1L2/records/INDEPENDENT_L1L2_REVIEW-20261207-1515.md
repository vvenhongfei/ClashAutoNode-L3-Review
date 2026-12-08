# INDEPENDENT L1/L2 REVIEW — ROUND12 受控构建

- 归档时间：2026-12-07 15:15（Asia/Shanghai）
- 授权范围：一次性、限定范围、非生产部署；仅受控构建 + 只读 L1/L2 验收
- 授权机器：VVENHONGFEI2（Windows 10.0.19045 22H2 AMD64）
- 执行环境：Windows PowerShell 5.1.19041.7291 Desktop（CLR 4.0.30319.42000，64 位）
- 构建输入：`15_exe_build\freeze_round12`（冻结快照，唯一构建输入）
- BuilderScript：`build_f04_stamped.ps1`（SHA-256 `d2032bd606b3e19f80df05d0ddca6528d8e196b6eec6ad097e289567a453168a`）
- ps2exe：隔离版 1.0.18
- 产物：`15_exe_build\build_root\ClashAutoNode-v2.6.11.0.exe`

> 边界声明：本报告只覆盖 L1 构建产物完整性与 L2 嵌入资源完整性；**L3 生产运行验证不在本次授权范围**。
> L1 PASS + L2 PASS ≠ L3 PASS。本次未启动新 EXE、未做代理切换测试、未部署或覆盖任何现有产品。

---

## 一、L1 构建产物完整性（独立复核：PASS）

| 项目 | 独立结果 | 判定 |
|---|---|---|
| 产物存在 | 存在，非零字节 | PASS |
| 文件大小 | 505,856 B | PASS |
| SHA-256 | `292e42f058f0c3717d626ef2a898bd98861249caa2234e1f4a3e27a12608d219` | PASS |
| FileVersion | 2.6.11.0 | PASS |
| ProductVersion | 2.6.11.0 | PASS |
| 内嵌构建戳 | `2.6.11.0-f04-5ae59e87` | PASS |
| SHA256SUMS.txt | 与产物哈希一致 | PASS |

L1 结论：**PASS**。产物真实生成、大小/哈希/版本戳完整可复核。

## 二、L2 嵌入资源完整性（独立提取：实质通过；内置校验脚本因口径缺陷判 FAIL）

### 2.1 bundle 主体一致性（独立逐行比对）

bundle 主体资源：`ClashSpeedTest-v2.bundle.ps1`（唯一候选资源）。

- 冻结主脚本 `ClashSpeedTest-v2.ps1`：5,836 行 / 325,874 B / SHA-256 `bd9eb66597e091ce50f58e1b645549b3422fe8912f0982706e229f6eb57d0632`
- 剔除注入的 `$script:EmbeddedLibVersion`、`$script:EmbeddedLibPayload` 两行后：源 5,834 行 / bundle 5,834 行，**逐行 0 差异**。
- 即 bundle 主体与冻结主脚本一致，未夹带其它主体文本。

### 2.2 payload ZIP 逐项核验（独立解包，12 项）

打包设计：内嵌 payload ZIP = 11 个 lib 模块 + `tool.ico`（原始 `build.ps1` 与 `build_f04_stamped.ps1` 口径一致，均不含主脚本）。

| # | payload 条目 | 字节 | SHA-256 | 基准匹配 |
|---|---|---:|---|---|
| 1 | lib/Core.psm1 | 38,841 | `c42eb9d3cd194fd14e0830f3d63fb7d8202ef0a34c0c3263dd8e3a44878f3a1e` | MATCH |
| 2 | lib/ClashApi.psm1 | 9,398 | `653654d6dcbc78f7ebdcd8d8ab1ba0cd50870939893bd4f0e36133195e265d8e` | MATCH |
| 3 | lib/Config.psm1 | 23,076 | `c82f3024ad2409eb06e70b6f0d73b9bbc1ef25c0b1fef19ba68829bfc6ba9ae9` | MATCH |
| 4 | lib/Guard.psm1 | 30,529 | `41037a58bf253ccdcc527a328df85cbef88dcaf15b866e7f3929d95196ac6e6b` | MATCH |
| 5 | lib/Selector.psm1 | 72,489 | `a1e7422a22d3d2be148c973eb68770d994f26b49f715addc6d95bfe4031b0542` | MATCH |
| 6 | lib/Spec.psm1 | 23,133 | `207448a185d3b2810af3bfaa6906bee3e08e68cecca84b864187778be146a6f8` | MATCH |
| 7 | lib/Lock.psm1 | 6,828 | `fe8ba75ed5320b556913953c3e92a6e6b35d20046a1d1b233293023388d21201` | MATCH |
| 8 | lib/Journal.psm1 | 9,012 | `de583bf595f53cbc9cf269f96f03fd2ce934af3e65f50327e12599609db43d62` | MATCH |
| 9 | lib/Executor.psm1 | 16,103 | `d6b87ad649c247b9ddbf3d5464fa47d996ac7b351c6ac9c2886811554948121c` | MATCH |
| 10 | lib/Recovery.psm1 | 15,927 | `ae1e8f24efc6f0cf4c403bda7542c911e2e39981423daf2f0b175e8c077de952` | MATCH |
| 11 | lib/SpeedMeter.ps1 | 11,598 | `caa163ce2386b81b7cd5f3d719df9b644b351df0662ea7d9d2e516c79ff12baf` | MATCH |
| 12 | tool.ico | 41,086 | `d4515e4e93bc1791d982e164378544cbb03769b15be2ffdeccdd30acd8231cf9` | MATCH |

- 重复条目：0；目录条目：0；越界路径：0；未知条目：0。
- 12/12 项字节数与 SHA-256 全部匹配冻结基准。

### 2.3 F-04 特征（bundle 主体文本计数，要求每项 ≥1）

| 特征 token | 命中次数 | 判定 |
|---|---:|---|
| `New-RemedialDecisionId` | 3 | PASS |
| `$lastSwitchDecisionId` | 7 | PASS |
| `RelationKind` | 1 | PASS |
| `RMY-` | 5 | PASS |

### 2.4 禁止 token 扫描（独立补扫）

扫描范围：bundle 主体文本 + 解码后的 12 项 payload 文件。

| 禁止 token | bundle 主体命中 | payload 文件命中 | 判定 |
|---|---:|---:|---|
| `CLASHAUTONODE_FAULT` | 0 | 0 | PASS |
| `CLASHAUTONODE_DEBUG` | 0 | 0 | PASS |
| `FAULT_INJECT` | 0 | 0 | PASS |
| `Mock-Controller` | 0 | 0 | PASS |
| `Set-MockMode` | 0 | 0 | PASS |

> 说明：内置 `BUILD_VERIFY.ps1` 因前置 `payloadSet` 判定失败，跳过了 token 扫描（报告记 NOT_VERIFIED）；上表为独立探针在解码 payload 上的补扫结果，0 命中。

### 2.5 内置校验脚本的原始判定（现场保留，未改写）

- `BUILD_EXECUTE.ps1` 内联 L2：`verify.payloadSet FAIL`，`duplicates=0 dirEntries=0 badPath=0 unknown= missing=ClashSpeedTest-v2.ps1`；整体退出码 3，verdict FAIL。
- `BUILD_VERIFY.ps1` 独立复核：L1=PASS，L2=FAIL，`forbiddenTokens=NOT_VERIFIED`；verdict FAIL，退出码 1。

## 三、阻断根因定位（校验材料集合口径缺陷，非产物打包缺陷）

- 打包侧设计既定：payload ZIP 仅含 11 模块 + `tool.ico`（12 项）；主脚本 `ClashSpeedTest-v2.ps1` 是 ps2exe 打包主体，作为 bundle 资源文本存在，**本就不在内嵌 ZIP 内**。该口径在原始 `build.ps1` 与 F-04 戳记副本中一致。
- 校验侧偏离：`BUILD_EXECUTE.ps1` 与 `BUILD_VERIFY.ps1` 的 `Test-PayloadSet` 把 13 项基准（含主脚本）整体作为 payload ZIP 严格期望集合，导致主脚本被误报为 `missing`。
- 独立提取证明：12 项实际打包条目与基准逐项匹配，bundle 主体与冻结主脚本一致。**产物不存在打包遗漏。**
- 缺陷归属：构建编排/校验材料的集合口径；未触及产品运行源码、未触及打包逻辑、未改变产物。

## 四、隔离边界确认（未触碰生产资产）

| 边界项 | 现场结果 | 判定 |
|---|---|---|
| 桌面旧 EXE | 仍存在，442,368 B / SHA-256 `6fe617613f672e3ea75d4c2c085f0ca85ab97720e5965a4a0da21b2d6c5c5e34`，未被替换 | 合规 |
| 生产 runtime | 仍为旧 10 个版本目录，无 `2.6.11.0-f04-5ae59e87` 新戳目录 | 合规 |
| 新 EXE 进程 | 无 `ClashAutoNode*` 进程在运行，未启动 | 合规 |
| 联网下载依赖 | 未发生（隔离目录加载 ps2exe） | 合规 |
| 冻结材料/产品源码 | 未修改 | 合规 |

## 五、现场记录索引

- `records\BUILD_RECORD-20261207-151004-77f6b45b.json`：编排脚本主记录，exitCode 3 / FAIL；L1 PASS、L2 payloadSet FAIL。
- `records\BUILD_RECORD-20261207-150650-d14868ad.json`：首次失败记录，exitCode 1（PS 5.1 标准输出重定向环境下 `Get-FileHash` 不可用；后改为直接 `-File` 调用规避）。
- `records\VERIFY_REPORT-20261207-151337-a5c21831.json`：独立只读复核报告，L1 PASS、L2 FAIL、token NOT_VERIFIED。
- `build_root\builder.stdout.log` / `builder.stderr.log`：BuilderScript 子进程日志；stderr 为空。
- `build_root\.build\ClashSpeedTest-v2.bundle.ps1`：打包前 bundle 主体（430,649 B）。

## 六、待裁决事项（未擅自修改冻结材料）

按授权边界，未对两份冻结校验脚本做任何改动。需裁决：

1. 是否授权对 `BUILD_EXECUTE.ps1` / `BUILD_VERIFY.ps1` 的 payload 集合口径做最小修正：payload 严格比对集合排除 bundle 主体主脚本（12 项），主脚本主体改由 bundle 文本/逐行一致性与版本戳、F-04 特征单独校验。修正后再跑只读 L2 复核。
2. 或：接受本报告独立提取结论作为 L2 嵌入完整性证据，校验脚本口径缺陷另行立项修补，不回溯改写本次产物定性。

## 七、当前定性

- L1：**PASS**（独立复核）。
- L2：独立提取实质通过；内置脚本判定 FAIL，唯一原因为校验集合口径缺陷（见第三节）。**尚不能据此宣布 L2 正式 PASS**，待上述裁决。
- L3：未开始，不在本次授权范围。
- 产物未启动、未部署、未替换任何现有产品。
