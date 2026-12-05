# Antigravity 一次性启动 / 中断恢复提示词

在 D:\Workspace\MES\ai-video 独立工作区内，执行 AI-Video-Colab 全自动部署与验收任务。

先读取 AGENTS.md、document/DEPLOYMENT_REQUIREMENTS.md、document/STORAGE_REQUIREMENTS.md、document/IMPLEMENTATION_PLAN.md、.agent-state/state.json、progress.md、errors.md。存储文件覆盖旧存储要求。严格遵守上级仓库隔离和数据保护规则，不操作任何 MES/Portal 业务文件、数据库或其他 Agent 任务。

目标：Google Colab G4（High RAM）、MiniMax H3 FL2VA/Ref2VA、ComfyUI 原生简体中文、Manager 和常用插件、真实工作流、Windows 浏览器合法访问及一键管理脚本。Google Drive 20TB 是永久资源库，所有素材及生成图片、视频、音频必须保存 Drive；本地仅计算、缓存或管理。

优先采用当前 Antigravity 支持的 Dynamic Workflows（如官方 /run-workflow 可用），否则使用 Planning Mode + 状态文件 + 幂等脚本。核对真实工作区、实例和已有阶段，依照 P00–P15 自动串行实施，不只返回计划。每步自检并保存真实证据、更新状态、自动推进；同一问题最多尝试三次，非必要插件不阻断主线。无需逐项确认普通安装及窄修复，但计费 GPU 启动、额外购买 CU、登录/OAuth、Drive 授权、模型许可或不可逆数据操作等按 AGENTS.md 停止条件处理。不得擅自换 GPU、重复创建、公开无认证服务、保活或规避平台限制。若 H3 授权未能确认，继续独立通用步骤，不下载或推理 H3。

中断恢复：先读取状态和证据，再检查真实 Colab 实例、Drive 挂载、权重完整性和服务状态，从最早失效/未完成且可执行阶段继续；不重复有效步骤或下载。不擅自停止其他任务的实例。

最后生成 reports/DEPLOYMENT_REPORT.md，区分 VERIFIED、未验证、阻塞、延期，提交 PENDING_REVIEW 供用户验收；不得声称未实测的功能通过。现在开始实际执行，正常阶段自动继续。
