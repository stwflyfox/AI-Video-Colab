# AI-Video-Colab 部署与验收报告

- **任务状态**：`PENDING_REVIEW`（等待用户验收；`h3-a100` 实例保持运行中，按 `13.10 CU/hr` 计费，使用完毕请执行 `.\stop.ps1` 安全释放）
- **报告日期**：2026-12-05
- **工作区路径**：`D:\workspace\AI-Video-Colab`（物理路径 `D:\Workspace\MES\ai-video`）
- **Google Drive 根目录**：`/content/drive/MyDrive/AI-Studio/`

---

## 1. 阶段验收总览（严格区分实测状态）

| 阶段 | 状态 | 实测结论摘要 |
|---|---|---|
| P00 WSL2 / CLI / 账号 | `VERIFIED` | WSL2 `Ubuntu-24.04`（`ouyang`）、`uv 0.13.13`、`google-colab-cli 0.8.1`、`keyrings-alt 5.0.2`（`PlaintextKeyring`）、`SSL_CERT_FILE`、Ed25519 SSH 密钥全部就绪 |
| P01 官方文档与合规核验 | `VERIFIED` | 详见 [P01_OFFICIAL_VERIFICATION.md](file:///d:/workspace/AI-Video-Colab/reports/P01_OFFICIAL_VERIFICATION.md)；确认 `ComfyUI v0.47.0` 原生支持 MiniMax H3 与 `--enable-manager` |
| P02 本地幂等脚本与清单 | `VERIFIED` | 全部 `.ps1`/`.sh`/`.py`/`.json`/`.yaml` 创建并修复 CRLF、PowerShell StrictMode 转义、Base64 WSL 传参问题，静态解析全通过 |
| P03 GPU 实例接入与算子 | `VERIFIED`（改用现有 A100） | 按用户指令接入现有 Colab 会话 `h3-a100`（`gpu-a100-hm-ass1c0-38s53xbdzz1ke`）；`NVIDIA A100-SXM4-80GB`、167 GiB RAM、12 vCPU、`bf16`/`fp16`/`fp32`/`_int_mm` 验证通过；VM 地区实测为 `SG`（非排除地域） |
| P04 Drive 挂载与初始化 | `VERIFIED` | `/content/drive` 已挂载（`fuse.drive`），`init-drive-studio.sh` 已建立 `AI-Studio` 标准目录并验证读写 |
| P05 ComfyUI 与基础依赖 | `VERIFIED` | `/content/ComfyUI`（`v0.47.0`）、`Python 3.13.16`、`PyTorch 2.15.0+cu132`、`ffmpeg 6.1.1-3ubuntu5`、`comfy-kitchen 0.2.42`、`comfy-aimdo 0.6.0` 验证通过 |
| P06 简体中文与 Manager | `VERIFIED` | `--enable-manager`（`/v2/manager/version` 返回 `200 V4.5`）；`AI-Studio/ComfyUI/user/default/comfy.settings.json` 持久化 `"Comfy.Locale": "zh"`，`/api/settings` 实测生效 |
| P07 H3 权重下载与校验 | `VERIFIED` | 从 `Comfy-Org/MiniMax-H3` 下载并校验 5 个核心必需权重（`61,044,221,775` 字节 ≈ `56.85 GiB`）至 `AI-Studio/models/`，ComfyUI `/models/*` 已全部识别 |
| P08 基础推理与音视频校验 | `VERIFIED` | FL2VA 文生视频（`97.16s`）与图生视频（`12.16s`）均在 Drive 生成有效 MP4，`ffprobe` 验证含 `h264` 24fps 视频流与 `aac 32000Hz` 立体声音轨 |
| P09 核心与扩展插件 | `VERIFIED` | 5 个核心插件 + 7 个扩展插件全量安装成功，核心包未被降级，ComfyUI 启动无 `IMPORT FAILED`，总节点数 `2084` |
| P10 工作流模板与 Ref2VA | `VERIFIED`（部分模板未单独跑） | Ref2VA 参考生成实测通过（`60.52s`，`ffprobe` 音视频有效）；10 套中文命名工作流已保存至 `AI-Studio/workflows/MiniMax-H3/` 与用户目录 `workflows/MiniMax-H3/`（详见第 5 节区分） |
| P11 Windows 浏览器本地访问 | `VERIFIED` | 实测 `.\start.ps1` SSH 端口转发绑定 `127.0.0.1:8188`，Windows 主机 HTTP 访问 `/`、`/system_stats`、`/v2/manager/version`、`/api/settings`、`/api/v2/userdata`、`/view` 均返回 `200` |
| P12 项目隔离与持久化 | `VERIFIED` | 实测 `.\new-project.ps1`、`.\select-project.ps1`、`.\start.ps1 -NoTunnel`、`.\open-output.ps1` 切换项目输入输出目录及切回 `default`（已清理临时测试空目录 `smoke_proj_01`） |
| P13 768p 性能与 CU 评估 | `VERIFIED` | 实测 `1344x768`、124 帧（`5.17s` @ 24fps）、20 步耗时 `305.57s`，输出 `8,265,456` 字节 MP4；原生 PyTorch Flash SDPA 与 DynamicVRAM 生效 |
| P14 管理脚本与备份 | `VERIFIED`（`stop`/`update` 未实测） | `status.ps1`、`start.ps1`、`backup.ps1`（备份 `20261205-141139`）、`new-project.ps1`、`select-project.ps1`、`open-output.ps1` 实测通过；`stop.ps1`、`update.ps1`、`download-output.ps1`、`deploy.ps1` 已静态校验（未执行停止/重装以免销毁当前计费会话） |
| P15 重复启动与重建恢复 | `PARTIAL`（重复启动已测，整机重建 `NOT_RUN`） | 多次重启 ComfyUI 及配置/目录恢复实测通过；停机释放后再新申请 VM 的整机重建测试涉及销毁现有会话与新增计费分配，当前标 `NOT_RUN`（需用户授权后可执行） |

---

## 2. 硬件、系统与合规核实记录

- **Colab 会话**：`h3-a100`（endpoint：`gpu-a100-hm-ass1c0-38s53xbdzz1ke`，形状：`High-RAM`）
- **GPU**：`NVIDIA A100-SXM4-80GB`，总显存 `81,920 MiB`（PyTorch 报告 `85,094,825,984` 字节），驱动 `580.82.07`，CUDA `13.0`（环境内 PyTorch 使用 `cu132`）
- **主机资源**：`12` vCPU，系统内存 `167 GiB`（`179,370,455,040` 字节），`/content` 本地容器盘 `236 GiB`
- **地域与许可**：VM 出口国家实测为 `SG`（新加坡，`asia-southeast1`），不在 `MiniMax H3 COMMUNITY LICENSE AGREEMENT (2026-08-02)` 排除地域（US/EU/UK/KR）范围内；本部署按用户个人学习/测试用途执行
- **G4 原目标说明**：2026-12-02 至 2026-12-03 G4 池持续返回 `HTTP 503 Service Unavailable`（见 [P03_G4_ALLOCATION_BLOCKER.md](file:///d:/workspace/AI-Video-Colab/reports/P03_G4_ALLOCATION_BLOCKER.md)），本次按用户 2026-12-05 指令接入已有 A100 High-RAM 会话完成部署与验收

---

## 3. 已安装软件、模型与插件清单

### 3.1 核心软件版本
- `ComfyUI`：`v0.47.0`（commit `4ff9e8438fef74e5953a852e9ce22b738f0c837a`）
- `Python`：`3.13.16`
- `PyTorch`：`2.15.0+cu132`（`torchvision==0.29.2`，`torchaudio==2.11.0+cu130`）
- `ComfyUI 内置组件`：`comfyui_manager==4.5`、`comfyui-frontend-package==1.59.15`、`comfyui-workflow-templates==0.11.123`、`comfyui-embedded-docs==0.5.18`、`comfy-aimdo==0.6.0`、`comfy-kitchen==0.2.42`
- `关键依赖`：`transformers==5.26.0`、`safetensors==0.8.0`、`huggingface-hub==2.6.0`、`hf-xet==1.8.0`、`av==19.0.2`、`ffmpeg 6.1.1-3ubuntu5`
- 依赖快照已持久化：`AI-Studio/deployment/requirements/requirements-lock.txt`

### 3.2 MiniMax H3 模型清单（`Comfy-Org/MiniMax-H3`，保存于 `AI-Studio/models/`）
| 用途 | 文件名 | 大小（字节） | 状态 |
|---|---|---|---|
| FL2VA 扩散模型（文生/图生/首尾帧） | `diffusion_models/minimax_h3_fl2va_pruned_int8_convrot.safetensors` | `20,970,379,616` | `VERIFIED_DOWNLOADED` |
| Ref2VA 扩散模型（参考图/音视频） | `diffusion_models/minimax_h3_ref2va_pruned_int8_convrot.safetensors` | `20,970,379,616` | `VERIFIED_DOWNLOADED` |
| 文本/多模态编码器 | `text_encoders/qwen3vl_32b_minimax_h3_nvfp4_awq.safetensors` | `15,687,142,551` | `VERIFIED_DOWNLOADED` |
| 视频 VAE | `vae/minimax_h3_video_vae_int8_convrot.safetensors` | `2,811,065,184` | `VERIFIED_DOWNLOADED` |
| 音频 VAE | `vae/minimax_h3_audio_vae_fp32.safetensors` | `605,254,808` | `VERIFIED_DOWNLOADED` |
| 可选扩展（Turbo LoRA 4/8-step、Fun ControlNet Union） | `loras/*.safetensors`、`model_patches/*.safetensors` | 约 7.60 GiB | `DEFERRED`（未下载，需要时可通过 `INCLUDE_OPTIONAL=true` 下载） |

### 3.3 自定义插件（12 个全部 `INSTALLED` 且加载正常，共 2084 个节点）
- **核心组（5 个）**：`ComfyUI-VideoHelperSuite`（`775ae691`）、`ComfyUI-KJNodes`（`e44b59ea`）、`rgthree-comfy`（`bc48c6aa`）、`ComfyUI_essentials`（`9d9f4bed`）、`ComfyUI-Easy-Use`（`f141539d`）
- **扩展组（7 个）**：`ComfyUI-Impact-Pack`（`7185cc86`）、`ComfyUI-Impact-Subpack`（`b4bf952c`）、`ComfyUI-Advanced-ControlNet`（`27a67fee`）、`comfyui_controlnet_aux`（`c2655d29`）、`ComfyUI-Frame-Interpolation`（`26545cc2`）、`ComfyUI-GGUF`（`6ea2651e`）、`ComfyUI-Custom-Scripts`（`609f3afa`）
- 安装清单已持久化：`AI-Studio/ComfyUI/manifests/custom-nodes-manifest.json`

---

## 4. 推理实测与 CU 消耗统计

| 测试项 | 模型与参数 | 耗时 | 峰值显存 | Drive 输出路径与 `ffprobe` 结果 |
|---|---|---|---|---|
| P08 文生视频（T2V） | `fl2va_int8_convrot`、`608x352`、39 帧 @ 24fps、15 步 | `97.16s`（含冷加载） | `37,328 MiB` | `AI-Studio/output/p08_t2v_smoke_00001_.mp4`（`189,595` 字节，`h264 608x352 24fps` + `aac 32000Hz 2ch`，`1.625s`） |
| P08 图生视频（I2V） | `fl2va_int8_convrot`、`608x352`、39 帧 @ 24fps、15 步、输入 `assets/images/p08_test_input.png` | `12.16s`（热加载） | `39,618 MiB` | `AI-Studio/output/p08_i2v_smoke_00001_.mp4`（`87,401` 字节，`h264 608x352 24fps` + `aac 32000Hz 2ch`，`1.625s`） |
| P10 参考生视频（Ref2VA） | `ref2va_int8_convrot`、`608x352`、39 帧 @ 24fps、15 步、`ref_images.ref_image_0` | `60.52s` | `39,172 MiB` | `AI-Studio/output/p10_r2v_smoke_00001_.mp4`（`479,963` 字节，`h264 608x352 24fps` + `aac 32000Hz 2ch`，`1.625s`） |
| P13 768p 5秒基准 | `fl2va_int8_convrot`、`1344x768`、124 帧 @ 24fps、20 步 | `305.57s`（约 5.09 分） | 显存足够（80GB 内稳定完成，采样过程未触发 OOM） | `AI-Studio/output/p13_768p_5s_bench_00001_.mp4`（`8,265,456` 字节，`h264 1344x768 24fps` + `aac 32000Hz 2ch`，`5.167s`） |

- **CU 消耗实测**：
  - 接入 A100 会话初期（11:08）：`911.06 CU`（消耗速率 `13.10 CU/hr`）
  - 完成全部安装、56.85 GiB 模型下载、4 次推理、项目隔离测试与隧道验证后（14:14）：`870.65 CU`（约 3.1 小时累计消耗 `40.41 CU`）
  - 按 `13.10 CU/hr` 折算，单次 `1344x768` 5 秒（20 步）视频生成约消耗 `1.11 CU`
- **注意力与加速方案验证**：
  - 已激活：`comfy_kitchen` CUDA 后端（`int8_linear`、`dequantize_int8_convrot_weight`、`dequantize_nvfp4`、`gemv_awq_w4a16`）、`comfy-aimdo 0.6.0` DynamicVRAM（异步双流 offload）、PyTorch 原生 Flash SDPA（`flash_sdp_enabled: True`）。
  - 未安装（`DEFERRED`）：`flash_attn`、`sageattention`、`xformers`（主线已稳定运行，未额外编译以免破坏 `torch 2.15.0+cu132` 依赖锁）。

---

## 5. 工作流清单（`AI-Studio/workflows/MiniMax-H3/`）

已基于 `ComfyUI v0.47.0` 内置官方 `comfyui-workflow-templates` 与实测已加载节点生成 10 套中文命名工作流，并同步至 `AI-Studio/ComfyUI/user/default/workflows/MiniMax-H3/`：

1. `01-H3-文生视频.json` — 对应官方 `video_minimax_h3_t2v.json`（API 推理已实测）
2. `02-H3-图生视频.json` — 对应官方 `video_minimax_h3_i2v.json`（API 推理已实测）
3. `03-H3-首尾帧.json` — 基于 `video_minimax_h3_i2v.json` 与 `MiniMaxH3ImageToVideo.first_frame/last_frame` 说明（节点已验证，首尾帧组合未单独执行出片）
4. `04-H3-多图参考.json` — 对应官方 `video_minimax_h3_r2v.json`（单图参考 API 推理已实测，多图格式按官方模板配置）
5. `05-H3-人物与服装一致性.json` — 基于 `video_minimax_h3_r2v.json` 人物/服装参考提示词模板（未单独跑人物样本）
6. `06-H3-视频音频参考.json` — 基于 `video_minimax_h3_r2v.json` 与 `VHS_LoadVideo` / `LoadAudio` 接口说明（节点已验证，未单独跑参考视频样本）
7. `07-H3-多关键帧.json` — 对应官方 `video_minimax_h3_multiframe_reference.json`（`MiniMaxH3AddGuide` 节点已验证，未单独执行）
8. `08-H3-ControlNet.json` — 对应官方 `video_minimax_h3_fun_controlnet_union.json`（需可选权重 `controlnet_union`，当前未下载、`DEFERRED`）
9. `09-H3-Turbo.json` — 对应官方 `video_minimax_h3_t2v.json` Turbo LoRA 分支（需可选权重 Turbo LoRA，当前未下载、`DEFERRED`）
10. `10-H3-视频补帧与导出.json` — 基于已加载的 `VHS_LoadVideo` → `RIFE VFI` → `VHS_VideoCombine`（节点已验证，首次运行需自动下载 `rife49.pth`，未单独执行）

---

## 6. 日常使用操作手册（Windows PowerShell）

1. **查看状态与 CU 余额**：`.\status.ps1`
2. **启动 ComfyUI 并在 Windows 浏览器访问**（严格绑定 `127.0.0.1:8188`，Ctrl+C 仅关闭本地隧道，不会释放 Colab VM）：
   ```powershell
   .\start.ps1
   ```
   浏览器打开：`http://127.0.0.1:8188`（原生简体中文界面、右上角/菜单可打开 Manager，左侧工作流面板可直接加载 `workflows/MiniMax-H3/`）。
3. **项目隔离管理**（所有输入与成片均保存在 Google Drive）：
   - 新建项目：`.\new-project.ps1 -Name MyFilm01`
   - 切换项目并重启 ComfyUI：`.\select-project.ps1 -Name MyFilm01` 后再运行 `.\start.ps1`
   - 切回全局默认目录：`.\select-project.ps1 -Name default`
   - 查看 Drive 输出列表：`.\open-output.ps1`
   - 按需下载单个成片到 Windows：`.\download-output.ps1 -RemoteRelativePath "output/p08_t2v_smoke_00001_.mp4"`
4. **备份配置与工作流到 Drive**：`.\backup.ps1`
5. **安全释放 Colab GPU 实例**（确认队列无任务、无 `.part` 临时文件后释放 `h3-a100`）：`.\stop.ps1`
6. **后续重建恢复**：
   - 如未来在新实例恢复（或如后续 G4 算力恢复时切换），Drive 上 `AI-Studio/models/`（56.85 GiB）、`workflows/`、`ComfyUI/user/` 与 `deployment/` 均永久保留；`download-h3-models.sh` 会校验并跳过已存在的完整权重，不重复下载。
