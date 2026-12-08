# ROUND12 L3 R2 · 阶段 A 老板操作交接单（建用户 / 登录 / 录 Secret）

- 生成时间：2026-12-08
- 当前状态：**L3 = NOT_STARTED**，G1–G7 尚未开始；**在 G1–G7 全部 PASS 前不会启动 EXE。**
- 本轮已完成：冻结 EXE 只读副本与哈希核对、生产数据/runtime 基线、GET-only 网关一次性自检（exit 0）、建用户与隔离用户初始化脚本。
- 你需要亲自做的只有 3 件事：**输密码、登录一次、在界面里录 Secret**。我不会索取或代填密码/Secret。

---

## 0. 先看两个需要你知悉/拍板的口径

### 口径①：为了建立 DPAPI Secret，需要一次"仅配置启动"（不是正式运行）

工单 G7 要求：隔离用户的 Secret 必须在**启动正式运行前**由该用户自己的 DPAPI 建立。但 Secret 只能通过应用界面录入（DPAPI 绑定 Windows 用户，我无法在 Administrator 会话替 `ClashAutoNodeL3` 加密，也禁止复制生产密文）。

因此阶段 A 会有一次**配置性启动**：

- 只做：打开程序 → 确认控制器是 `127.0.0.1:9091`、`AutoRun` 未勾选、Guard 关闭 → 粘贴 Secret → 关闭窗口选"退出"保存。
- **不做**：L0 探测、延迟采样、带宽测速、任何切换；不产生观测流量。
- 它**不计入** 10 分钟 / 20MB 的正式观测预算，也不是工单第 9 节"唯一一次受控 L3 运行"。

阶段 C 的正式运行才是那"一次"受控观测。

> 如果你坚持"进程从头到尾只能启动一次"，那么 G7 在逻辑上无法在启动前满足，我会按工单停在启动前、把 L3 保持 NOT_STARTED，不会硬闯。**请在回复里确认是否接受"配置性启动 + 正式运行"两次进程启动。**

### 口径②：流量计量的可信度边界（G5）

- 应用只连本机网关 9091，**控制器 API 字节由网关逐条精确统计**（响应字节，含失败重试，日志不记 Secret）。
- 外网只有 L0 探测（`generate_204`，每次约几百字节，30 秒一次）；C3 带宽测速关闭，不会有大文件下载。外网字节按"请求次数 × 响应上界"估算。
- Windows 没有按进程分离"网络字节"的轻量计数器；进程 IO 计数器含磁盘写入，**不能等同于网络流量**，报告中会明确标注局限，不伪称精确进程流量。
- 若你认为该口径不足以构成"可信外部计量"，G5 判 FAIL、不启动；如需进程级精确网络字节，要改用 ETW/netsh trace（更重，且需管理员抓包），这属于新增手段，需你另行确认。

---

## 1. 第一步：管理员窗口创建标准用户（约 1 分钟）

1. 开始菜单搜索 `PowerShell` → 右键 **Windows PowerShell** → **以管理员身份运行**。
2. 复制下面整段粘贴回车（路径含空格已加引号）：

```powershell
& "C:\Users\Administrator\Desktop\ClashAutoNode-Work\16_l3_validation\scripts\stageA2_create_user.ps1"
```

3. 按提示输入两遍强密码（输入时不显示，属正常）。脚本会：
   - 创建标准用户 `ClashAutoNodeL3`（**不加入 Administrators**）；
   - 建 `C:\ProgramData\ClashAutoNode-L3\evidence\l3user` 并只给该用户"修改"权限；
   - 把隔离用户脚本部署到 `C:\ProgramData\ClashAutoNode-L3\scripts`；
   - 生成不含密码的 `evidence\setup_user_<时间>.json`。
4. 看到 `PASS ... NOT in Administrators` 即成功。若提示密码复杂度不足，换更强密码重跑（已存在用户时加 `-ResetPassword`）。

> 密码只存在于 Windows 账户系统和你的输入过程中，脚本不写文件、不写日志、不进聊天。

## 2. 第二步：登录一次隔离用户，生成真实配置文件

1. 开始菜单 → 点头像 → **切换用户**（不要注销 Administrator，方便我继续）。
2. 选 `ClashAutoNodeL3`，用刚才密码登录。首次登录会生成 `C:\Users\ClashAutoNodeL3\` 配置目录。
3. 登录后，打开文件资源管理器，进入：

```
C:\ProgramData\ClashAutoNode-L3\scripts
```

4. **双击 `run_user_prepare.cmd`**。它会：
   - 校验当前确实是标准用户 `ClashAutoNodeL3`；
   - 建隔离数据目录 `%LOCALAPPDATA%\ClashAutoNode-L3\data`；
   - 首次生成只读配置模板（`Controller=9091`、`AutoRun=false`、`SaveConfig=true`、`Guard.Enabled=false`、`ObserveOnly=true`、自动切换开关全关、预算收紧到 20MB）；
   - 只读核对 EXE 哈希、生产目录对该用户不可写、无残留进程；
   - 把结果写到 `C:\ProgramData\ClashAutoNode-L3\evidence\l3user\user_prepare_<时间>.json`。
5. 窗口末尾若有 `BLOCKERS`，先把整屏内容发我（**不要**发任何 Secret）。没有 BLOCKERS 再做第三步。

## 3. 第三步：在隔离用户界面录入控制器 Secret（关键，必须本人操作）

1. 在 `ClashAutoNodeL3` 桌面，从 `C:\ProgramData\ClashAutoNode-L3\bin\` 双击运行：

```
C:\ProgramData\ClashAutoNode-L3\bin\ClashAutoNode-v2.6.11.0.exe
```

2. 这是**配置性启动**。打开后只核对/设置：
   - 控制器地址：`http://127.0.0.1:9091`（**不能是 9090**）；
   - **取消勾选"自动运行 / AutoRun"**；
   - Guard/守护保持关闭、观察模式（ObserveOnly）保持开启；
   - 不要点"开始测速 / 切换节点 / 应用节点 / 立即执行 / 恢复代理"等任何按钮。
3. 在控制器 Secret 输入框粘贴**当前 mihomo 的 Secret**（就是生产配置里那串，由你本人从生产界面或密码管理器取；我不提供、不读取明文）。
4. 确认保存配置（若界面有"保存设置"按钮就点），然后关闭窗口，选择 **"退出"**（不要选"最小化到托盘"，避免后台残留）。
5. 重新双击 `run_user_prepare.cmd` 跑一次，确认：
   - `Secret=DPAPI_OK decryptOk=True length=...`（长度非 0，**不会显示明文**）；
   - `Controller=...9091`、`AutoRun=False`、`SaveConfig=True`、`GuardEnabled=False`、`ObserveOnly=True`；
   - 无 BLOCKERS。
6. 开始菜单 → 注销 `ClashAutoNodeL3`，切回 `Administrator`。

> 若界面无法把控制器改成 9091、或 Secret 无法保存/解密，**不要强行继续**，把现象发我；按工单这属于前置阻断，L3 保持 NOT_STARTED。

## 4. 切回 Administrator 后告诉我

回复一句"阶段 A 完成"即可。我会：

1. 读取 `evidence\setup_user_*.json` 与 `evidence\l3user\user_prepare_*.json`；
2. 编写并运行 **G1–G7 一次性门槛脚本**（含生产 runtime/数据哈希比对、9091 网关、计量就绪、单实例锁、配置字段、DPAPI 归属）；
3. 只有 G1–G7 全 PASS，才进入阶段 C 的**唯一一次**限时限流运行；任何一项 FAIL/UNKNOWN 都停在启动前并出阻断报告。

---

## 附：已完成的客观证据（Administrator 会话只读核查）

- 冻结 EXE：505,856 B，SHA-256 `292e42f0…608d219`，副本在 `C:\ProgramData\ClashAutoNode-L3\bin\`。
- 生产数据 139 文件、runtime 130 文件基线已存 `evidence\prod_*_baseline_20261208-093030.csv`。
- 网关自检：`GET /version → 401`（证明到达 9090 且鉴权生效，无 token 时 401 属预期）、`POST → 405` 本地拒绝未转发、未知 GET → 404；日志三类事件齐全，exit 0。
- 生产现状：`Controller=9090`、`AutoRun=True`、`SaveConfig=True`、`Guard.Enabled=False`、`ObserveOnly=True`、Secret 为 Administrator DPAPI（314 字符）、`CloseAction=ask`；当前无 ClashAutoNode 进程，9090 由 mihomo(PID 31080) 监听。
- 自检产生的临时网关进程已清理，9091 已释放。
