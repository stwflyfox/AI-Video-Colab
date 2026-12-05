# AI-Video-Colab Agent 执行规范

本目录是用户指定的独立 AI 视频部署项目，物理路径 D:\Workspace\MES\ai-video，不属于 MES/APS 业务开发 Stage。遵守上级仓库的数据保护、共享文件隔离和 Git 约束，不修改上级规范、MES/Portal 源码、数据库、.ai-bridge 或其他任务。打开本目录作为 Antigravity 独立 Workspace。

## 权威文件及执行顺序
1. 读取本文件、document/DEPLOYMENT_REQUIREMENTS.md、document/STORAGE_REQUIREMENTS.md、document/IMPLEMENTATION_PLAN.md 和 .agent-state/ 下状态。
2. 存储约束以 STORAGE_REQUIREMENTS.md 为准；执行计划不得降低需求、扩权或把候选技术当成事实。
3. 优先按 Antigravity 当前版本支持的 Dynamic Workflows 自动串行推进；如不支持，采用 Planning Mode + 持久化状态 + 幂等脚本。不要仅输出教程或计划。
4. 启动前检查实际 workspace、已有 G4 会话和当前阶段；同一任务仅一个执行者。每阶段验证、记录证据、更新状态，然后自动推进。普通安装、配置、窄修复不逐项询问；同一故障最多尝试三次，记录每次实际结果。
5. 阶段可标 NOT_STARTED / IN_PROGRESS / VERIFIED / BLOCKED / DEFERRED / NOT_APPLICABLE；整个任务最终只能由执行者提交 PENDING_REVIEW，用户验收后才 COMPLETED。不能将安装成功冒充推理成功。
6. .agent-state/state.json 为执行状态权威；progress.md 和 errors.md 分别记录证据与故障。证据报告保存在本目录 reports/，重要记录同步 Drive；禁止记录凭证、令牌、私有 URL 或敏感内容。
7. 恢复时核对实际实例、文件完整性及版本、已通过验证的阶段是否仍有效；临时环境消失只重建失效部分，不重复下载有效永久权重。
8. 明确阻塞：登录/OAuth/Drive交互授权、付费资源授权不足、购买 CU、升级订阅、许可或云端区域无法确认、G4无法分配、不可恢复数据操作及必需组件连续失败。非依赖阶段可继续；无法安全继续时保存证据、明确恢复条件，并在确认数据已保存且无在途任务后释放本任务闲置实例。
9. 不擅自购买 CU、切换 GPU、开放无认证公网服务、使用保活或绕过服务条款。不复用其他任务的运行实例，不停止别人的实例。终端审批按平台要求执行。
10. Google Drive 是永久权威资源库，不允许未经批准删除或覆盖已有资源；本地缓存和程序可以重建。写入前确认挂载真实且可写，禁止把未挂载路径当成 Drive。
11. 本目录内生成脚本与配置须可审计、可重复执行、固定兼容版本、保存回退信息；不使用未经验证的命令或模型节点。不得操作 MES Git 暂存区，不提交或推送，除非用户另行授权。
12. 仅用户明确启动 Antigravity 后实施；文档初始化不代表部署开始。
