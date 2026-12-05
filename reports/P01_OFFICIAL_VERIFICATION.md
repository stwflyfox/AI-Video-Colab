# P01 官方文档、许可、规则、版本与费用核验报告

核验日期：2026-12-02

## 1. Colab CLI 与计费 / 合规规则

- **工具版本**：`google-colab-cli` `0.8.0`（安装路径 `/root/.local/bin/colab`，运行于 WSL2 Ubuntu 24.04 LTS）
- **核实支持命令与参数**（`colab --help`、`colab new --help`、`colab ssh --help`、`colab drivemount --help`、`colab exec --help`、`colab url --help`）：
  - `colab new -s h3-g4 --gpu G4 --high-mem`
  - `colab drivemount -s h3-g4 /content/drive`（交互式挂载）
  - `colab ssh -s h3-g4 --proxy-mode`（OpenSSH `ProxyCommand` 桥梁，配合 `ssh -N -L 127.0.0.1:8188:127.0.0.1:8188` 实现合法本地端口转发）
  - `colab url -s h3-g4`（打印附着官方 Web UI URL）
  - `colab usage` / `colab sessions` / `colab status -s h3-g4` / `colab stop -s h3-g4`
- **WSL2 密钥环问题（已实测发现）**：
  - WSL 默认 `keyring.get_keyring()` 返回 `keyring.backends.fail.Keyring`，导致 `colab` 在首次 OAuth 授权时无法保存令牌。
  - 解决建议：在 WSL 为 `google-colab-cli` 安装 `keyrings.alt` 或配置解锁密钥环，或配置 `gcloud` ADC（`--auth=adc`）。
- **Colab ToS / FAQ 合规边界**：
  - 免费版运行时禁止 SSH 壳及绕过 Notebook UI 的远程 Web UI；
  - 付费计算单元（Compute Units / Colab Pro / Pro+，G4 仅在付费层级可用）允许通过官方 `colab ssh --proxy-mode` 连接；禁止无认证公网隧道、保活或规避限制。
- **G4 预期规格与参考消耗**：
  - 目标 GPU：`NVIDIA RTX PRO 6000 Blackwell`（96 GB VRAM，约 48 CPU cores，约 176 GiB RAM，实际以 `nvidia-smi` 与 `free -h` 为准）。
  - 参考费率：约 `10.05 CU/hr`（实际以登录后 `colab usage` 输出为准）。

## 2. ComfyUI、Manager 与简体中文方案

- **最新稳定发布**：`Comfy-Org/ComfyUI` `v0.47.0`（发布时间 `2026-12-02T04:46:26Z`）。
- **内置 Manager（官方推荐）**：
  - `manager_requirements.txt`：`comfyui_manager==4.5`
  - 启动参数：`--enable-manager`（无需再手动克隆旧版 `ComfyUI-Manager` 到 `custom_nodes`）。
- **原生长路径与存储参数**（核自 `comfy/cli_args.py` v0.47.0）：
  - `--listen 127.0.0.1 --port 8188`
  - `--input-directory /content/drive/MyDrive/AI-Studio/assets`（或项目 `input/`）
  - `--output-directory /content/drive/MyDrive/AI-Studio/output`（或项目 `output/`）
  - `--user-directory /content/drive/MyDrive/AI-Studio/ComfyUI/user`
  - `--extra-model-paths-config /content/ComfyUI/extra_model_paths.yaml`
- **原生简体中文**：`comfyui-frontend-package==1.59.15`（最新前端 `v1.61.11` 含 `src/locales/zh/main.json` 171 项翻译），通过 `user/default/comfy.settings.json` 持久化设置（`"Comfy.Locale": "zh"`）。

## 3. MiniMax H3 许可、地域限制与原生支持

- **许可协议**：`MiniMax H3 COMMUNITY LICENSE AGREEMENT`（发布日期 2026-08-02），来源 `https://huggingface.co/MiniMaxAI/MiniMax-H3/raw/main/LICENSE`。
- **关键合规阻塞条款（必须核实）**：
  1. **排除地域（Excluded Territories）**：**美国（USA）、欧盟（EU）、英国（UK）、韩国（Republic of Korea）**。协议第 II、V.4 条及 Exhibit A 第 1 条明确规定，**禁止在适用地域之外运行、复制、修改、分发或展示 MiniMax H3 Works 或其输出**。
  2. **云端区域风险**：Google Colab 分配的 G4 VM 极可能位于美国数据中心。按照 `DEPLOYMENT_REQUIREMENTS.md` 第 2 节及 `AGENTS.md` 第 8 条：**若实际云端区域属于排除地域或无法确认许可合规授权，不得下载或运行 H3 权重，应继续通用环境并在报告中标明 BLOCKED**。
  3. **商业门槛**：年营收超过 **2000 万美元** 的商业产品/服务需事先联系 `api@minimax.io` 获取书面授权，且商业 UI 须显著展示 `"MiniMax H3"`。
  4. **Encoder 许可**：`Qwen3-VL-32B` 采用 Apache 2.0 协议。
- **ComfyUI 原生支持（已核实 `ComfyUI v0.47.0`）**：
  - `comfy_extras/nodes_minimax_h3.py` 提供原生节点：`EmptyMiniMaxH3LatentAV`、`MiniMaxH3ImageToVideo`（支持 T2VA 与 FL2VA）、`MiniMaxH3AddGuide`、`MiniMaxH3ReferenceToVideo`（Ref2VA）、`MiniMaxH3FunControlNetApply`、`MiniMaxH3LatentUpscaleWithModel` 等；支持 24fps、32kHz 立体声原生音频。
  - 官方模板（`Comfy-Org/workflow_templates`）：`video_minimax_h3_t2v.json`、`video_minimax_h3_i2v.json`、`video_minimax_h3_r2v.json`、`video_minimax_h3_multiframe_reference.json`、`video_minimax_h3_fun_controlnet_union.json` 等。
- **推荐权重组合（`Comfy-Org/MiniMax-H3`，`gated: False`）**：
  - 官方说明：`cu130` 环境下优先 `int8_convrot`，`fp8_scaled` 仅作回退；`qwen3vl_32b_minimax_h3_nvfp4_awq.safetensors` 无需 Blackwell 也可运行。
  - 核心必选（约 56.85 GiB）：
    - `diffusion_models/minimax_h3_fl2va_pruned_int8_convrot.safetensors`（19.53 GiB）
    - `diffusion_models/minimax_h3_ref2va_pruned_int8_convrot.safetensors`（19.53 GiB）
    - `text_encoders/qwen3vl_32b_minimax_h3_nvfp4_awq.safetensors`（14.61 GiB）
    - `vae/minimax_h3_video_vae_int8_convrot.safetensors`（2.62 GiB）
    - `vae/minimax_h3_audio_vae_fp32.safetensors`（0.56 GiB）
  - 可选扩展（约 7.60 GiB）：Turbo 4/8-step LoRA（各 1.82 GiB）、`minimax_h3_fun_controlnet_union_pruned_int8_convrot.safetensors`（2.14 GiB）。

## 4. 常用插件核验（12 个仓库均未归档）

- **核心组**：
  - `Kosinkadink/ComfyUI-VideoHelperSuite`（`main`，活跃至 2026-11-24）
  - `kijai/ComfyUI-KJNodes`（`main`，活跃至 2026-12-01）
  - `rgthree/rgthree-comfy`（`main`，活跃至 2026-10-30）
  - `cubiq/ComfyUI_essentials`（`main`，最近提交 2025-04-14，安装时验证兼容性）
  - `yolain/ComfyUI-Easy-Use`（`main`，活跃至 2026-11-20）
- **扩展组**：
  - `ltdrdata/ComfyUI-Impact-Pack`（注意默认分支为 `Main`）
  - `ltdrdata/ComfyUI-Impact-Subpack`（`main`）
  - `Kosinkadink/ComfyUI-Advanced-ControlNet`（`main`）
  - `Fannovel16/comfyui_controlnet_aux`（`main`）
  - `Fannovel16/ComfyUI-Frame-Interpolation`（`main`）
  - `city96/ComfyUI-GGUF`（`main`）
  - `pythongosssss/ComfyUI-Custom-Scripts`（`main`）
