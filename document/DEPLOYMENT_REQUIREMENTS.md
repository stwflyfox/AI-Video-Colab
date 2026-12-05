# Google Colab G4 + MiniMax H3 + ComfyUI 自动部署需求

## 1. 目标与已知条件
用户已安装 Windows Antigravity、WSL2 和 Colab CLI，拥有 Google Drive 20TB。不要重复安装正常组件。目标 G4（预期 RTX PRO 6000 Blackwell 96GB，实际以 nvidia-smi 为准），High RAM，ComfyUI 官方兼容稳定版、原生简体中文、Manager、常用插件、H3 FL2VA/Ref2VA，Windows 浏览器可访问，所有素材及成果持久化 Drive。实现一键部署、启动、停止、状态、更新和恢复。工作区只允许 D:\Workspace\MES\ai-video。
当前未实测账号、GPU、软件兼容性或许可，以下为实施要求而非部署结果。

## 2. 执行前官方核验
- Colab CLI：https://github.com/googlecolab/google-colab-cli （阅读当前 README、Agent skill、SSH、命令帮助及费用说明）
- Colab FAQ：https://research.google.com/colaboratory/faq.html
- ComfyUI：https://github.com/Comfy-Org/ComfyUI
- Manager：https://github.com/Comfy-Org/ComfyUI-Manager
- ComfyUI 文档：https://docs.comfy.org/
- H3：https://github.com/MiniMax-AI/MiniMax-H3
- H3 部署：https://design.minimax.io/h3
- H3 权重：https://huggingface.co/Comfy-Org/MiniMax-H3
- H3 许可：https://huggingface.co/MiniMaxAI/MiniMax-H3/blob/main/LICENSE
- 集成：https://github.com/MiniMax-AI/awesome-minimax-h3-integration
核实链接及最新官方文档，记录版本、来源和日期；若链接失效，从官方组织找到正确页面，不假定候选文件、节点或参数存在。核实 H3 权重地域限制、实际云端区域及商业用途授权；无法确认则不下载/运行 H3，继续通用环境，不绕过许可。核实 Colab 付费资源对 SSH、远程 Web UI 的规则。

## 3. 本地检查及 G4
PowerShell 使用 wsl -l -v、wsl bash -lc "colab --version" 等检查实际发行版、命令路径、登录状态、sessions、usage、skill、new/ssh/exec/drivemount 帮助；以安装版本支持命令为准。交互登录和 Drive 授权由用户在终端完成，Agent 不保存凭据。
先编写并静态验证部署脚本，再申请 GPU。会话名 h3-g4，先确认没有其他任务占用，同名有效实例可复用。候选命令 colab new -s h3-g4 --gpu G4 --high-mem（以 --help 核实）。显示 CU 余额、预估消耗及用户授权边界；无费用授权不启动计费资源。禁止购买 CU、升级、自动换 GPU、重复创建。
运行 nvidia-smi、free -h、df -h 等；记录 GPU/显存/驱动/CUDA/CPU/系统内存/磁盘，验证 torch.cuda 及实际 Blackwell 算子。使用符合当前驱动、Python、ComfyUI 和 H3 要求的 PyTorch/CUDA，不盲目降级。

## 4. 安装 ComfyUI
程序默认 /content/ComfyUI；虚拟环境、运行程序、临时文件放 Colab 本地高速盘。安装官方兼容稳定版本及 torch、torchvision、torchaudio、FFmpeg、safetensors、huggingface_hub 等必要依赖，固定实际通过测试版本。Manager 优先当前官方内置/推荐方案（如 manager_requirements.txt、--enable-manager，先核实），不重复安装旧版。原生简体中文，持久化用户设置；不要旧式覆盖 web 文件的汉化包。按 STORAGE_REQUIREMENTS.md 配置模型、输入、输出、用户目录。先验证基础 ComfyUI 启动和节点发现。

## 5. H3 模型
优先使用当前官方 ComfyUI 原生支持和模板；若实际无原生支持，记录并评估官方兼容集成，不编造节点。安装 FL2VA（文生视频/图生视频/首尾帧，以实际支持为准）、Ref2VA（参考视频），及匹配 text encoder、video/audio VAE 等官方模板要求的配套权重。
候选精度 int8_convrot、fp8_scaled、BF16、NVFP4：先核实硬件和框架支持，选择一套可运行组合；不默认下载所有精度。Turbo LoRA、H3 Fun ControlNet Union、FastH3 等是候选扩展，须核实存在、来源、许可、兼容性，不将其作为已确认能力。下载前检查 Drive 可用容量、模型清单、大小和已存在文件，断点续传，校验完整性；不得重新下载有效权重。
先运行短时低分辨率基础推理，然后再评估 768p、5–8 秒、24fps 等目标（以模型实际支持为准）。验证音频输出、参考视频、人物服装一致性工作流，不保证生成结果绝对一致。
基础成功后按需单项验证 SDPA、SageAttention、FlashAttention、Blackwell 低精度、CPU offload、VAE 分块及加速方案；保留稳定配置，非必要实验失败不阻断主线。

## 6. 常用插件
核心：ComfyUI-Manager（避免重复）、ComfyUI-VideoHelperSuite、ComfyUI-KJNodes、rgthree-comfy、ComfyUI_essentials、ComfyUI-Easy-Use。
扩展：ComfyUI-Impact-Pack、ComfyUI-Impact-Subpack、ComfyUI-Advanced-ControlNet、comfyui_controlnet_aux、ComfyUI-Frame-Interpolation、ComfyUI-GGUF、ComfyUI-Custom-Scripts。
逐个核实官方仓库、维护状态、版本兼容、额外模型许可及依赖；按批安装验证节点和 pip 依赖，不让插件擅自降级核心依赖。记录 Git commit/版本及失败原因；过时或非兼容插件可替代或延期，不阻塞核心。禁止自动下载无关大型模型。

## 7. 工作流
以真实官方模板及已加载节点为准，中文命名和说明模型、提示词、参考输入、分辨率、时长、采样、输出。目标：01-H3-文生视频、02-H3-图生视频、03-H3-首尾帧、04-H3-多图参考、05-H3-人物与服装一致性、06-H3-视频音频参考、07-H3-多关键帧、08-H3-ControlNet、09-H3-Turbo、10-H3-视频补帧与导出。保存 JSON 至 Drive workflows/MiniMax-H3/；不支持的明确 NOT_APPLICABLE 或 BLOCKED，禁止伪造工作流。

## 8. 浏览器访问
仅在 Colab 服务规则允许时，使用官方 SSH 或官方兼容访问方式；优先本地端口转发 127.0.0.1:8188，检查 Windows/WSL localhost 和端口占用。不得开启无认证公网隧道，不得保活或绕过限制。实际验证中文界面、Manager、素材选择及输出。

## 9. 脚本交付
在本工作区按需创建 deploy.ps1、start.ps1、stop.ps1、status.ps1、update.ps1、backup.ps1、new-project.ps1、select-project.ps1、open-output.ps1、download-output.ps1（可选）；scripts/install-comfyui.sh、install-custom-nodes.sh、download-h3-models.sh、restore-config.sh、start-comfyui.sh、verify-environment.py。按当前 CLI 实际参数实现，不硬编码凭据。
deploy：初始化完整环境；start：检查会话/授权、恢复配置及缓存、启动服务及合法连接；stop：确认任务结束及数据持久化后释放指定实例；status：GPU/CU/Drive/磁盘/服务；update：兼容验证、版本锁定及回退；backup：配置工作流及版本；项目脚本按存储规范执行。
幂等、异常可恢复、可读日志、限制写范围。模型/脚本/配置清单及报告同步 Drive。

## 10. 验收
实际验证 G4、CUDA、中文 UI、Manager、核心插件、FL2VA 文生/图生视频、Ref2VA 参考生成、音视频可播放、Drive 输入/输出及持久化、Windows 浏览器访问、重复启动和重建恢复（需要额外 GPU 消耗须获授权）。记录模型/插件版本、GPU、峰值显存、内存、分辨率、时长、耗时、CU 实测、输出路径和原始证据；先小规模测试，不将安装成功视为推理成功。
报告 reports/DEPLOYMENT_REPORT.md，区分已验证、已安装未测、未完成、失败、延期及待授权；最终 PENDING_REVIEW，交用户验收。
