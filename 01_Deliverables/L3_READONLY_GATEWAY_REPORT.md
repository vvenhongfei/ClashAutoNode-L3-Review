# L3 只读网关报告（READ-ONLY GATEWAY）

- 生成时间：2026-12-08 11:36（UTC+8）
- 网关脚本：`scripts\gateway_getonly.ps1`（PS5.1，HTTP.sys / HttpListener，仅 loopback）
- 全量日志：`L3_RUN_LOGS\gateway_full.log`（无 Authorization/Secret 记录）

## 1. 监听与上游

| 项 | 值 |
|---|---|
| 监听 | `http://127.0.0.1:9091/`（仅本机回环，未开放局域网/防火墙） |
| 固定上游 | `http://127.0.0.1:9090`（Mihomo 控制器，地址写死，不做任意目标转发） |
| 网关进程 | Administrator 后台 PowerShell PID 33812（9091 由 HTTP.sys 持有，显示 PID 4） |
| 鉴权透传 | 仅转发必要的 `Authorization` 头与查询参数；**不记录** Authorization/Secret；查询串中 token/key/auth/password 类参数脱敏为 `[redacted-query]` |

## 2. GET 白名单（路径不含 query）

`/version`、`/configs`、`/proxies`、`/rules`、`/group(/.*)?`、`/proxies/{name}/delay`、`/proxies/{name}`、`/connections`、`/memory`、`/providers/...`、`/traffic`、`/logs` 等只读路径（以脚本 `$Allowed` 为准）。

- 非 GET 方法（POST/PUT/PATCH/DELETE 等）：**在网关本地直接返回 405，绝不转发到 9090**。
- 不在白名单的 GET：本地返回 404（DENY），不转发。
- 网关不是通用代理：上游固定、路径白名单、无通配写路径。

## 3. 一次性网关自检（2026-12-08 09:36）

| 用例 | 结果 | 含义 |
|---|---|---|
| `GET /version`（不带 token） | 401，27 B | 请求到达上游 9090，且上游鉴权生效（未带密钥被拒） |
| `POST /proxies/test-group` | 405，未转发 | 非 GET 在网关本地拒绝；日志为 `REJECT ... ->405 (not forwarded)` |
| `GET /not-a-real-path` | 404，未转发 | 未知 GET 被白名单拒绝（DENY） |

自检通过后网关正式运行。自检未向 9090 发送任何真实 PUT/POST（POST 仅打到网关自身，被本地拦截）。

## 4. 配置性启动期间（10:30–10:32，不计入正式预算）

- 10:30:58 `/version=401`（保存 Secret 前）；10:31:26 起 `/version=200`（Secret 生效）。
- 随后读取 `/proxies`(64,937 B)、`/configs`(1,509 B)、`/rules`(2,165,745 B)，并约每 3 秒一次 `GET /proxies/🚀节点选择`(3,339 B)。
- 计量：30 个 FORWARD GET，响应字节合计约 2.2053 MB；**非 GET 转发 0**；另有自检遗留 REJECT 1、DENY 1（均为本地拒绝）。
- 该次为录入 Secret 的配置性启动，已在 SETUP 报告与操作单中披露。

## 5. 正式运行期间（11:28:13–11:31:13，阶段 C）

| 指标 | 值 |
|---|---:|
| FORWARD GET | 66 |
| 响应字节合计 | 2,500,370 B（2.3845 MB） |
| 非 GET 转发 | **0** |
| 本地 REJECT / DENY（本增量） | 0 / 0 |
| 主要请求 | `/version`、`/proxies`、`/configs`、`/rules`（2,168,598 B）、约每 3s 的 `/proxies/🚀节点选择`(3,339 B)、1 次 `/proxies/{节点}/delay`(14 B 响应) |

阶段 C 应用本身未发出任何写方法请求（无 REJECT 是因为根本没有非 GET 到达网关）。运行器在 11:28:38 额外发起一次只读 `/proxies` 枚举，并在 11:28:39 发起一次 `/proxies/{当前节点}/delay` 采样（详见网络报告与验证报告 C2）。

## 6. 日志脱敏核对

- 全量 `gateway_full.log` 中检索 `Authorization`/`Bearer`：**无命中**。
- 日志只含时间戳、事件类型、方法、路径、查询（敏感参数已脱敏）、状态码、字节数；不含 Secret 明文。

## 7. 结论

网关满足工单第 5 节：固定上游、仅 loopback、GET 白名单、非 GET 本地 405 且不转发、日志不记凭据。正式运行期间**没有任何写请求到达 Mihomo 控制器**。
