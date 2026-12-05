# 异常与阻塞记录

当前按阶段记录实际遇到的问题与阻塞项（已脱敏）：

1. **2026-12-02 | P00 | Colab CLI 未登录且 WSL 缺少可用 keyring 后端**
   - 原文摘要：`Warning: Could not read the OAuth token from the OS keyring (No recommended backend was available...)`；`colab usage` 与 `colab sessions` 均要求交互输入浏览器授权码。
   - 原因：WSL2 Ubuntu 24.04 无桌面 SecretService 守护进程，`keyring.get_keyring()` 返回 `keyring.backends.fail.Keyring`，直接登录会导致无法持久化或每次命令重复询问授权码。
   - 影响与恢复条件：`P00` 无法自动读取现有会话列表与 CU 余额，进而阻塞 `P03`（申请或复用 `h3-g4`）。需用户在 WSL 终端配置持久化密钥环（例如 `uv tool install --with keyrings.alt google-colab-cli` 或 `--auth=adc`）并完成一次交互 OAuth 授权后继续。

2. **2026-12-02 | P01 / P07 | MiniMax H3 社区许可存在排除地域与云端区域风险**
   - 原文摘要：`MiniMax H3 COMMUNITY LICENSE AGREEMENT`（2026-08-02）第 I.5 与 V.4 条将美国、欧盟、英国、韩国列为 Excluded Territories，禁止在这些地域使用、运行或分发 H3 及其输出。
   - 原因：Google Colab 运行时常分配于美国数据中心，需在 `P03` 启动后核实实例实际所在地区/IP，并由用户确认业务用途与许可合规性；若实例处于排除地域或未获授权，按 `DEPLOYMENT_REQUIREMENTS.md` 与 `AGENTS.md` 不得下载或运行 H3。

3. **2026-12-02 | P03 | G4 实例申请连续失败（400 / 503）**
   - 尝试 1：`colab new -s h3-g4 --gpu G4 --high-mem` -> `400 Bad Request`（`shape=hm` 参数不被 G4 支持）。
   - 尝试 2 & 3：`colab new -s h3-g4 --gpu G4` -> `POST /tun/m/assign` 持续返回 `503 Service Unavailable`（Colab 后端 G4 算力池当前无可用资源）。
   - 原因：G4 算力池当前临时不可用；`--high-mem` 对 G4 属于非法参数（已从 `deploy.ps1` 与 `versions.json` 修正）。
   - 影响与恢复条件：`P03` 标为 `BLOCKED`，后续 `P04–P15` 依赖云端 GPU 实例故暂停。待 Colab G4 算力恢复，或由用户明确授权切换至 `H100`/`A100` 后从 `P03` 恢复。

4. **2026-12-02 – 2026-12-03 | P03 | G4 与 A100 跨日多轮申请持续返回 503 Service Unavailable**
   - 详情：按用户授权执行 G4 与 A100 5 分钟间隔轮询及 3+3 循环尝试，均在 CLI 内置重试后以 `503 Service Unavailable` 结束；期间 12-02 17:47 出现过一次 OAuth 刷新 `SSLEOFError` 瞬断并已自动恢复。
   - 处置：2026-12-03 10:04 按用户指令停止任务，已取消挂起定时器，确认服务端无活跃会话与计费消耗。恢复时从 `P03` 继续即可（可考虑在 Colab 网页端或尝试 `H100`/`L4` 等其他 `eligibleGpus`）。
