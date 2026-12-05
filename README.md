# AI-Video-Colab

独立部署项目：Colab G4 + MiniMax H3 + ComfyUI 简体中文版及常用插件，Google Drive 20TB 永久资源库。

当前状态：READY / NOT_STARTED（仅文档已初始化，未部署）。

## 如何启动
在 Antigravity 中打开 D:\Workspace\MES\ai-video（不要打开整个 MES 作为部署工作区）。将 START_PROMPT.md 的正文交给 Agent。若当前版本确实支持 /run-workflow，可用官方方式调用；否则直接在 Planning Mode 执行。无需手工重复粘贴需求。
中断后使用同一入口，Agent 按 .agent-state/state.json 核对实际环境并续跑。

## 文件
- AGENTS.md：执行、边界、授权和恢复规范。
- document/DEPLOYMENT_REQUIREMENTS.md：完整部署需求及官方参考。
- document/STORAGE_REQUIREMENTS.md：20TB Drive 存储最高规范。
- document/IMPLEMENTATION_PLAN.md：P00–P15 串行阶段及验收。
- .agent-state/：状态、进展、异常。
- START_PROMPT.md：一次性启动及恢复提示词。
- scripts/、configs/、workflows/、reports/：执行阶段按需建立，并非当前已实现。

模型授权、Colab 账号/GPU、CLI 参数和软件版本须由实际执行者核实。所有素材及生成视频留在 Drive，下载到 Windows 仅作为可选功能。
