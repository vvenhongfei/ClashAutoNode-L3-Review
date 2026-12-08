# L3 资产保护报告（ASSET PROTECTION）

- 生成时间：2026-12-08 11:38（UTC+8）
- 比对方法：对生产目录按 `相对路径 / 大小 / 最后写入时间 / SHA-256` 建立基线（2026-12-08 09:30:30），在配置启动前与正式运行后各比对一次；哈希统一小写比较（修正了首次比对的大小写与列名问题，误报版已保留但不作结论）。

## 1. 生产用户数据与 runtime（核心资产）

| 目录 | 基线文件数 | 运行前(pre) | 运行后(post) | 结论 |
|---|---:|---|---|---|
| `C:\Users\Administrator\AppData\Local\ClashAutoNode`（data，含 runtime） | 139 | IDENTICAL 139/139，changed/removed/added=0 | **IDENTICAL 139/139，changed/removed/added=0** | 未被写入/删除/新增 |
| `...\ClashAutoNode\runtime` | 130 | IDENTICAL 130/130 | **IDENTICAL 130/130** | 未被解包/覆盖/删除/清理 |

- 生产 `config.v2.json` 基线 SHA-256 `7cc8c22fd6e91b4da4e923c8bff7ad3deae3d52605d8f2e66be1692b58f7032b`（2575 B，2026-12-02 18:17:09），pre/post 均未变化。
- A3 在测试用户上下文对生产 data/runtime 的写探测结果为 `ACCESS_DENIED`（`prodDataWriteAccess` / `prodRuntimeWriteAccess`）。
- 证据：`L3_RUN_LOGS\prod_compare_data_pre_*.json`、`prod_compare_runtime_pre_*.json`、`prod_compare_data_post_20261208-113241.json`、`prod_compare_runtime_post_20261208-113241.json`（及同名 CSV）。

## 2. 桌面旧 EXE 与冻结构建输入

| 文件 | 大小 | SHA-256 | 结论 |
|---|---:|---|---|
| 桌面旧 EXE `Desktop\clash测速软件\ClashAutoNode-v2.6.11.0.exe` | 442,368 | `6fe617613f672e3ea75d4c2c085f0ca85ab97720e5965a4a0da21b2d6c5c5e34` | 未改动 |
| 冻结源 `15_exe_build\build_root\ClashAutoNode-v2.6.11.0.exe` | 505,856 | `292e42f058f0c3717d626ef2a898bd98861249caa2234e1f4a3e27a12608d219` | 未改动，与测试副本一致 |

本轮未重建、未替换、未覆盖任何 EXE，未运行 ps2exe/构建脚本。

## 3. L1/L2 历史归档与证据

| 归档 | SHA-256（本轮计算） | 与历史记录 |
|---|---|---|
| `15_exe_build\rev_round12_verify_archive.zip` | `d3589065725a6a68a313e3b02a83d65634f06d8b084d6094a40afee3ea484f37` | 一致 |

- `15_exe_build\rev_round12_verify\` 目录内最新文件写入时间为 **2026-12-07 17:59**，本轮（12-08）无任何写入；L1/L2 结论与归档保持独立、未被改写。
- 其他构建压缩包（`15_exe_build.zip`、`freeze_round12\15_exe_build.zip`、`ClashAutoNode-build-execution-review-R1R6.zip`）本轮仅读取哈希，未修改。

## 4. 测试侧隔离资产（应变化的部分）

- 测试数据：`C:\Users\ClashAutoNodeL3\AppData\Local\ClashAutoNode-L3\data`，正式运行退出时 `config.v2.json` 与 `.bak` 因 SaveConfig 正常保存而更新（哈希变化、大小 2334 B），`generation.json` 不变；无新增/删除文件。
- 测试 runtime：`C:\Users\ClashAutoNodeL3\AppData\Local\ClashAutoNode\runtime\2.6.11.0-f04-5ae59e87\`（13 文件），仅在测试用户自己的 profile 下；`runtime_files.json` 记录了全部文件大小与哈希。
- 上述变化均发生在隔离用户目录，不触及生产资产。

## 5. 误建残留（保留，未删除）

- 早期在 Administrator 会话误跑 A3 时生成的空模板：`C:\Users\Administrator\AppData\Local\ClashAutoNode-L3\data\config.v2.json`（1026 B）。
- 该路径是 `-L3` 独立数据目录，**不是**生产目录 `C:\Users\Administrator\AppData\Local\ClashAutoNode`；按"保留失败现场、不删除"要求未清理，仅在此说明。是否删除由所有者另行决定（本轮未获删除授权）。

## 6. Clash Verge / Mihomo 与系统配置

- 控制器 `127.0.0.1:9090`（mihomo，PID 31080）全程在线，监听地址、端口、Secret、代理组、节点、订阅、规则均未被本轮修改（应用仅经 9091 网关发起 GET；无任何写请求到达 9090）。
- 未改防火墙、未开放局域网监听、未加服务/计划任务/开机启动/自动登录、未装运行库、未启用沙箱、未重启系统。
- 测试用户未被提升为管理员；未删除测试账户或 profile。

## 7. 结论

生产用户 data/runtime、桌面旧 EXE、冻结构建输入、L1/L2 归档与历史证据在本轮前后均未被修改；所有写入都限定在隔离测试用户自己的 data/runtime 与 `C:\ProgramData\ClashAutoNode-L3\evidence`。
