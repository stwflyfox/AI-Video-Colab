# Google Drive 20TB 持久化存储规范

本文件优先于旧存储规划。用户已明确：所有素材和视频都在 Google Drive；20TB 为用户提供的容量信息，实际余额需检查。Drive 是永久权威资源库，Windows 仅管理，Colab 仅计算及可删除缓存。禁止默认下载成片到 Windows，禁止整库同步。

## 1. 统一根目录
MyDrive/AI-Studio/（预计挂载 /content/drive/MyDrive/AI-Studio/，实际验证）。
目录：
- models/{diffusion_models,checkpoints,text_encoders,vae,loras,controlnet,clip_vision,upscale_models,embeddings,audio_models}：共享模型，按真实 ComfyUI 分类补充。
- assets/{images,videos,audio,music,characters,costumes,backgrounds,reference}：公共素材。
- projects/{ProjectName}/：独立制作项目，含 script、storyboard、characters、costumes、reference、input/{images,videos,audio}、output/{images,videos,audio}、workflows、editing、final。
- output/{images,videos,audio,preview}：默认输出。
- workflows/{MiniMax-H3,Wan,LTX,FLUX,图像处理,视频后期}：模板；未来模型仅规划，不自动下载。
- ComfyUI/{user,custom_nodes_backup,configs,manifests}：用户配置、插件必要备份及版本。
- deployment/{scripts,requirements,reports,backups}：可重建资源、报告及历史版本。
公共素材和模型不因项目切换复制；不创建未经用户指定的实际创作项目。

## 2. 挂载与路径
采用官方 Drive 挂载方式，核实 colab drivemount 等命令和交互授权。实际检查挂载、权限、剩余容量，创建仅 AI-Studio 下的目录。禁止访问/枚举无关私人数据。使用 extra_model_paths.yaml 配置共享模型，核实 ComfyUI 支持的启动参数，默认 input=AI-Studio/assets、output=AI-Studio/output、user=AI-Studio/ComfyUI/user。项目切换时配置对应 input/output，并保留公共素材的可访问方式。用户上传的素材须写入当前项目或公共素材库，禁止写到临时盘作为唯一副本。
ComfyUI/Python/虚拟环境运行于本地高速盘；不要直接在 Drive 上运行大量小文件。临时解码、编码、合成可在本地，但需要保留的中间结果、预览、图片、视频、音频和最终成片须写入 Drive。

## 3. 模型缓存
永久权重仅以 Drive 副本为准。/content/model-cache/ 可按需缓存，依据磁盘容量和读取速度决定直读或缓存；不得复制整个模型库。检查模型文件版本、大小/校验值，断点续传，完成后才登记有效。缓存删除不影响永久资源。更新模型默认保留原版本，不覆盖无关文件。

## 4. 写入与恢复
素材、结果、项目、工作流、简体中文设置、插件版本/必要配置、Python 依赖锁定清单、模型清单、安装和恢复脚本、测试报告永久保存 Drive。使用临时文件和完整性核验防止半成品被认为有效；大文件处理完成后同步并验证可读、大小/校验，必要时验证媒体可解码。挂载断开或写入失败：保留临时文件、记录未同步清单、暂停释放实例，禁止声称持久化成功。停止前确认无生成任务、无未同步重要数据。
新实例恢复：核实实际挂载及现有权重，恢复程序/依赖/插件版本与设置，只下载缺失或损坏的必要权重。Drive 容量不等于独立备份，对重要成果提供非破坏性备份建议，不擅自删除已有资源。

## 5. 管理脚本
deploy/start/status/stop/backup 须执行上述约束。new-project 创建安全合法项目名与标准目录（不覆盖）；select-project 切换输入输出，避免混入别的项目；open-output 提供 Drive 访问；download-output 仅用户明确要求时下载。禁止目录穿越、整库同步、误删及未授权覆盖。

## 6. 验收
实际验证挂载、共享模型读取、图片/视频/音频输入、生成结果写入、中文设置和工作流持久化、插件版本恢复、项目隔离、实例释放后数据仍存在、新实例恢复无需重新下载有效权重。重建验证若需新增计费资源须授权；未测写 NOT_RUN。容量规划不设置强制目录配额。
