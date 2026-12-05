# 执行进展与证据

2026-12-02：ChatGPT 初始化部署需求、存储规范、实施计划、执行入口及状态文件。READY / NOT_STARTED。尚未调用 Colab、申请 G4、挂载 Drive、下载模型或执行推理。

2026-12-02（P00 部分完成 -> BLOCKED）：
- 核实工作区 `d:\Workspace\AI-Video-Colab`，WSL2 为 Ubuntu 24.04 LTS（Python 3.12.3、uv、ssh、rsync 已就绪）。
- 核实 `colab` CLI 版本为 `0.8.0`（`/root/.local/bin/colab`），支持 `new --gpu G4 --high-mem`、`drivemount`、`ssh --proxy-mode`、`exec`、`url`、`usage`、`sessions`。
- 执行 `colab usage` 与 `colab sessions` 发现当前未登录 OAuth，且 WSL 下 `keyring.get_keyring()` 返回 `keyring.backends.fail.Keyring`（无法持久保存 OAuth 令牌），`~/.ssh/` 暂无公钥/私钥。标 `P00` 为 `BLOCKED`（待用户终端完成登录及密钥环持久化）。

2026-12-02（P01 VERIFIED）：
- 完成官方文档、许可协议、地域/合规边界、软件版本与参考费用核验，证据见 `reports/P01_OFFICIAL_VERIFICATION.md`。
- 确认 `ComfyUI v0.47.0` 已原生内置 MiniMax H3 节点（`comfy_extras/nodes_minimax_h3.py`）与 `--enable-manager`（`comfyui_manager==4.5`）及简体中文语言包。
- 确认 `MiniMaxAI/MiniMax-H3` 社区协议（2026-08-02）排除美国、欧盟、英国、韩国地域，年营收超 2000 万美元需单独书面授权。

2026-12-02（P02 VERIFIED）：
- 创建 `configs/{versions.json,extra_model_paths.yaml,comfy.settings.json,project.json}`、`scripts/{colab-common.sh,init-drive-studio.sh,install-comfyui.sh,install-custom-nodes.sh,download-h3-models.sh,restore-config.sh,start-comfyui.sh,verify-environment.py,common.ps1}` 以及 10 个 Windows PowerShell 管理脚本（`deploy.ps1`、`start.ps1`、`stop.ps1`、`status.ps1`、`update.ps1`、`backup.ps1`、`new-project.ps1`、`select-project.ps1`、`open-output.ps1`、`download-output.ps1`）。
- 全部 `.sh`/`.py` 已规范化为 LF 行尾并通过 `bash -n`、`python3 -m py_compile`、`json.load` 与 PowerShell `Parser::ParseFile` 静态语法检查。
- 依据费用保护与授权边界规则，离线阶段结束，暂停于 `P03` 前等待用户完成 `P00` OAuth 授权并确认 G4 计费及 H3 地域合规策略。

2026-12-02（P00 VERIFIED）：
- 用户已在 WSL 完成 `colab` OAuth 登录与密钥环持久化，实测非交互命令通过：`Current balance: 950.77 compute units`、`Usage rate: 0.00/hr`、`Active assignments: 0`。
- 已生成 WSL SSH 密钥 `~/.ssh/id_ed25519`。
- `P00`、`P01`、`P02` 均已 `VERIFIED`，进入 `P03` 前请用户确认 G4 计费授权及 H3 区域/许可策略。

2026-12-02（P03 BLOCKED）：
- 用户已授权启动 `h3-g4`（G4 计费）及个人学习用途下载验证 H3。
- 核实 `ccu-info` 返回账号具备 `G4` 资格（`eligibleGpus: ["H100", "G4", "A100", "L4", "T4"]`），余额 `950.77 CU`。
- 尝试 1：`colab new -s h3-g4 --gpu G4 --high-mem` -> HTTP `400 Bad Request`（`shape=hm` 不被 G4 接受）；已同步修正 `deploy.ps1` 与 `configs/versions.json` 移除 `--high-mem`。
- 尝试 2：`colab new -s h3-g4 --gpu G4` -> `POST /tun/m/assign` 返回 HTTP `503 Service Unavailable`（CLI 内置重试后失败）。
- 尝试 3：`colab new -s h3-g4 --gpu G4` -> 再次返回 HTTP `503 Service Unavailable`（CLI 内置重试后失败）。
- 检测到外部未知会话 `[?] gpu-t4-s-usw4a0-418mvysumm5x`（T4，`1.24/hr`），严格隔离未触碰。`P03` 标为 `BLOCKED`，证据见 `reports/P03_G4_ALLOCATION_BLOCKER.md`。

2026-12-02 15:45 – 2026-12-03 10:04（P03 轮询重试与停止）：
- 按用户指示执行 5 分钟间隔的 G4 / A100（含 `--high-mem` 与一次不带 `--high-mem` 测试）轮询申请（2026-12-02 与 2026-12-03 多轮 `3x G4 -> 3x A100` 循环），Colab `/tun/m/assign` 均返回 `503 Service Unavailable`。
- 2026-12-02 17:47 期间出现一次 `oauth2.googleapis.com` TLS 刷新瞬断（`SSLEOFError`），已加 `</dev/null` 并验证刷新恢复。
- 2026-12-03 10:04 用户指令“停止任务”，已取消后台定时器并核实 `colab usage`：`Current balance: 944.76 compute units`、`Usage rate: 0.00/hr`、`Active assignments: 0`、`No active sessions found on server.`。任务安全暂停于 `P03`。

2026-12-05（P00 重建 + P03 / P05 / P09 VERIFIED，阻塞于 P04 Drive 交互授权）：
- 在 WSL2 `Ubuntu-24.04`（用户 `ouyang`）通过 `uv 0.13.13` 安装 `google-colab-cli 0.8.1` 与 `keyrings.alt 5.0.2`，配置 `SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt` 解决 `uv` 独立 Python WebSocket 证书校验问题并生成 `~/.ssh/id_ed25519`。
- 按用户指令读取并登记 Colab 上现有 A100 High-RAM 会话 `gpu-a100-hm-ass1c0-38s53xbdzz1ke` 为 `h3-a100`。`colab usage` 实测：`Current balance: 895.79 compute units`、`Usage rate: 13.10/hr`、`Active assignments: 1`。
- P03 实测验证：`NVIDIA A100-SXM4-80GB`（81920 MiB VRAM，Driver `580.82.07`，CUDA `13.0`）、167 GiB RAM、12 vCPU、`/content` 236G 可用；`torch 2.14.1+cu130` `bf16`/`fp16`/`fp32` 矩阵乘及 `_int_mm` 正常；VM 所在地区实测为 `SG`（新加坡 `asia-southeast1`，不在 MiniMax H3 排除地域 US/EU/UK/KR 内）。
- 修复 `scripts/common.ps1`（Base64 传参避免 PowerShell/WSL 引号剥离、`SessionName="h3-a100"`）、规范化 `scripts/*.sh`/`*.py` 为 LF 行尾并运行 `.\status.ps1` 验证通过。
- P05 实测验证：`/content/ComfyUI`（`v0.47.0`）与 `uv venv --system-site-packages` 安装完成（`PyTorch 2.15.0+cu132`、`comfyui-manager==4.5`、`comfyui-frontend-package==1.59.15`、`comfy-kitchen==0.2.42`、`comfy-aimdo==0.6.0`），本地冒烟启动返回 `/v2/manager/version` `200 V4.5` 与 1097 个节点（含原生 MiniMax H3 节点）。
- P09 实测验证：加锁核心依赖版本后分批安装全部 5 个核心插件与 7 个扩展插件，ComfyUI 启动无 `IMPORT FAILED`，总节点数 `2084`；清单暂存 `/content/logs/custom-nodes-manifest.json`，待 P04 挂载 Drive 后同步持久化。

2026-12-05（P04 / P06 / P07 / P08 VERIFIED，P10 Ref2VA & P13 768p 5s 验证通过，因重启后 SecretService 锁定暂停等待 OAuth 刷新）：
- P04 VERIFIED：核实首次授权已成功将 Google Drive 挂载至 `/content/drive`（`fuse.drive`，下载前可用 `216G`）；执行 `init-drive-studio.sh` 初始化 `MyDrive/AI-Studio` 目录并验证写入正常。
- P06 VERIFIED：以 Drive 目录（`user`、`assets`、`output`、`extra_model_paths.yaml`）启动 `ComfyUI v0.47.0`，验证 `/v2/manager/version` 返回 `200 V4.5`，`/api/settings` 返回 `200 {"Comfy.Locale": "zh", "Comfy.UseNewMenu": "Top", "Comfy.TutorialCompleted": true}`，插件清单与 `requirements-lock.txt` 已同步至 Drive。
- P07 VERIFIED：从 `Comfy-Org/MiniMax-H3` 下载并校验全部 5 个核心必需权重（约 `56.85 GiB` / `61,044,221,775` 字节）至 `AI-Studio/models/`，写入 `AI-Studio/ComfyUI/manifests/h3-models-manifest.json`，ComfyUI `/models/*` 已识别全部 5 个文件。
- P08 VERIFIED：
  - FL2VA 文生视频（`608x352`，39 帧 @ 24fps，15 步）：耗时 `97.16s`（含冷加载），峰值显存 `37,328 MiB`，输出 `AI-Studio/output/p08_t2v_smoke_00001_.mp4`（`189,595` 字节，`h264 608x352 24fps` + `aac 32000Hz stereo`）。
  - FL2VA 图生视频（`608x352`，39 帧 @ 24fps，15 步，Drive 输入 `assets/images/p08_test_input.png`）：耗时 `12.16s`，峰值显存 `39,618 MiB`，输出 `AI-Studio/output/p08_i2v_smoke_00001_.mp4`（`87,401` 字节，`h264 + aac 32000Hz stereo`）。
- P10 部分验证：Ref2VA 参考生视频（`608x352`，39 帧 @ 24fps，15 步，Drive 输入 `assets/images/p08_test_input.png`）耗时 `60.52s`，峰值显存 `39,172 MiB`，输出 `AI-Studio/output/p10_r2v_smoke_00001_.mp4`（`479,963` 字节，`h264 + aac 32000Hz stereo`）。
- P13 部分验证：768p 5 秒基准（`1344x768`，124 帧 / `5.17s` @ 24fps，20 步）生成成功，输出 `AI-Studio/output/p13_768p_5s_bench_00001_.mp4`（`8,265,456` 字节，`h264 1344x768 24fps` + `aac 32000Hz stereo`）。
- 阻塞点：本地服务重启后 WSL `gnome-keyring`（`Default.keyring`）进入锁定状态，无法读取原 OAuth 令牌。已在 WSL 固定 `keyrings.alt.file.PlaintextKeyring` 并更新脚本，需用户在终端运行一次 `colab usage` 重新写入令牌后继续完成 P10–P15。

2026-12-05（P10–P15 收尾与验收提交 PENDING_REVIEW）：
- 用户已完成 `PlaintextKeyring` OAuth 刷新；`.\status.ps1` 实测恢复正常（`871.74 CU`、`13.10/hr`）。
- P10 VERIFIED：保存 10 套中文工作流 JSON 至 `AI-Studio/workflows/MiniMax-H3/` 与 `AI-Studio/ComfyUI/user/default/workflows/MiniMax-H3/`（`08-H3-ControlNet` 与 `09-H3-Turbo` 的可选权重按规则标记 `DEFERRED`）。
- P11 VERIFIED：修复 `start.ps1` Base64 隧道命令并实测 `.\start.ps1` 建立 `127.0.0.1:8188` 本地转发；Windows 主机 `Invoke-WebRequest` 验证 `/`、`system_stats`、`/v2/manager/version`（`V4.5`）、`/api/settings`（`"Comfy.Locale": "zh"`）、`/api/v2/userdata?dir=workflows/MiniMax-H3` 与 `/view` 输出视频均返回 `200`。
- P12 VERIFIED：修复 `new-project.ps1`、`backup.ps1`、`update.ps1` StrictMode 变量转义；实测 `smoke_proj_01` 创建、切换、ComfyUI 目录隔离重启与 `open-output.ps1`，随后切回 `default` 并清理临时空目录。
- P13 VERIFIED：提取 768p 5 秒（`1344x768`、124 帧、20 步）精确耗时 `305.57s`（约 `1.11 CU`/次）；确认 `comfy_kitchen` CUDA 后端、`comfy-aimdo` DynamicVRAM 与 PyTorch Flash SDPA 启用。
- P14 / P15：运行 `verify-environment.py` 与 `.\backup.ps1`（`20261205-141139`）；生成 `reports/DEPLOYMENT_REPORT.md` 并同步至 Drive `deployment/reports/`。整机停机重建未执行（保留当前运行实例供用户验收），状态提交 `PENDING_REVIEW`。
