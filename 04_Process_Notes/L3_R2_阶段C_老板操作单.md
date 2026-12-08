# ROUND12 L3 R2 · 阶段 C 唯一一次受控运行 · 老板操作单

> 目标：在隔离标准用户 `ClashAutoNodeL3` 下，把冻结 EXE **正式运行一次**，只读观察、不切换、不测速、不超 10 分钟 / 20MB，然后正常退出。
> G1–G7 已全部 PASS（见 `C:\ProgramData\ClashAutoNode-L3\evidence\L3_PRE_GATE_RESULT.md`）。

---

## 0. 启动前最后确认（重要口径）

- 10:30–10:32 那次启动是**仅录入 Secret 的配置性启动**（为满足"Secret 必须由隔离用户 DPAPI 建立"，必须开一次界面）。它全程只有 GET、无切换、无写请求，流量约 2.2MB（主要是 /rules），已正常退出。
- 本次阶段 C 才是**唯一一次计入 10min/20MB 预算的正式受控运行**。
- 若你不认可"配置启动与正式运行分离为两次进程启动"这个口径，**先不要跑**，直接告诉我，按工单停在启动前。

## 1. 不要做的事

- 不要点：**切换 / 应用节点 / 自动选择 / 立即执行 / 恢复代理 / 测速 / 带宽测试 / 速度测试**。
- 不要改 Clash Verge 的端口、监听、Secret、节点、订阅、规则。
- 不要在 Administrator 桌面直接双击 EXE（必须用下面的 runas 入口，以 `ClashAutoNodeL3` 身份运行）。
- 不要关闭后台 GET-only 网关（它是一个 Administrator 的 PowerShell 进程，监听 127.0.0.1:9091；重启电脑才会停）。

## 2. 启动步骤

1. 在 Administrator 桌面打开资源管理器，进入：
   `C:\ProgramData\ClashAutoNode-L3\scripts\`
2. 双击 **`run_l3_run_as_admin.cmd`**。
3. 弹出密码框时，输入 `ClashAutoNodeL3` 的强密码（输入时不显示，正常现象），回车。
4. 会出现一个黑色窗口（标题含 `L3 ONE-SHOT RUN`），先看它打印的 preflight：
   - 全部是 `PASS` / `Preflight PASS` 后，EXE 才会启动；
   - 若出现 `PREFLIGHT FAILED - EXE NOT STARTED`，**不要重试、不要自己改东西**，把窗口内容截图或复制发我。

## 3. 运行期间

1. EXE 界面出现后，**什么按钮都不要点**，让它自然运行。
2. 运行器会在启动约 25 秒后，经只读网关自动做**一次**延迟采样（`GET /proxies/{当前节点}/delay`，只探测、不切换、流量极小），黑窗口会打印 `delay sample: ... code=200 delayMs=...`。
3. 建议观察 **2～5 分钟**即可（最长 10 分钟）。期间可以看界面上的节点列表、当前节点、延迟显示，但不要操作切换。
4. 若黑窗口出现 `WARN ... 16 MB`：说明到预警线，准备退出即可（运行器不会自动杀，除非到 20MB 或 10 分钟）。
5. 到时间或超量时，运行器会先请求程序正常关闭；若 30 秒仍不退出，才会强制结束（工单允许的应急手段），并在证据里如实记录 `forcedKill=true`。

## 4. 正常退出

1. 观察结束后，点 EXE 窗口右上角关闭（X），若弹出退出确认，选择 **Exit / 退出**（配置为关闭即退出，不最小化到托盘）。
2. 黑窗口会自动采集证据，最后打印类似：
   `DONE duration=...s ioMB=... netPhysMB=... gwGet=... gwBytes=... nonGetForward=0 residual=0`
   以及 `Evidence: C:\ProgramData\ClashAutoNode-L3\evidence\l3user\run_<时间戳>`。
3. 把这一行 `DONE ...` 和 `run_<时间戳>` 路径发我（或截图）。**不要发任何 Secret / 密码。**

## 5. 跑完之后（我来做，你不用操作）

- 生产 data / runtime 二次哈希比对（确认零改动）。
- 采集 `run_<时间戳>` 内的网关增量、流量、延迟样本、data 目录变化、runtime 清单、退出码。
- 生成工单第 12 节的 8 份交付物与证据清单。
- 不删除测试账户、profile、证据目录；是否注销/禁用账户由你决定。

## 6. 异常处置（若出现）

- EXE 闪退、报错、要求管理员权限、或提示无法连接控制器：**不要重跑**，保留现场，把黑窗口和报错截图发我。
- 任何真实节点切换、代理组变化、或网关日志出现非 GET 转发：立即停止并告诉我，按工单判 ABORTED / NOT_PASS，不重跑。
