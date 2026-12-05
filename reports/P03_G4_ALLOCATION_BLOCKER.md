# P03 G4 实例申请阻塞证据报告

时间：2026-12-02 13:41–13:49 (+08:00)  
会话目标：`h3-g4`（目标 GPU：`G4`）  
结论：**BLOCKED**（已达单故障最大尝试次数 3 次，未擅自切换其他 GPU，未触碰非本任务会话）

## 1. 账号资格与配额（脱敏）
- `GET /tun/m/ccu-info` 返回：`currentBalance: 950.77`、`eligibleGpus: ["H100", "G4", "A100", "L4", "T4"]`、`eligibleTpus: ["V6E1", "V5E1"]`。
- 账号具备 `G4` 资格，且 CU 余额充足（`950.77 CU`）。

## 2. 三次申请实测记录
1. **尝试 1**：`colab new -s h3-g4 --gpu G4 --high-mem`
   - 请求：`GET /tun/m/assign?...&variant=GPU&accelerator=G4&shape=hm`
   - 结果：HTTP `400 Bad Request`，CLI 提示 `Backend rejected accelerator 'G4'`。
   - 处置：确认 `G4` 不接受 `shape=hm`（`--high-mem`），已修正 [deploy.ps1](file:///d:/Workspace/AI-Video-Colab/deploy.ps1) 与 [versions.json](file:///d:/Workspace/AI-Video-Colab/configs/versions.json)。
2. **尝试 2**：`colab new -s h3-g4 --gpu G4`
   - 请求：`POST /tun/m/assign?...&variant=GPU&accelerator=G4`
   - 结果：Colab 后端持续返回 HTTP `503 Service Unavailable`，CLI 内置退避重试（20s/40s 等）全部失败后退出码 1。
3. **尝试 3**：`colab new -s h3-g4 --gpu G4`
   - 请求：`POST /tun/m/assign?...&variant=GPU&accelerator=G4`
   - 结果：Colab 后端再次持续返回 HTTP `503 Service Unavailable`，CLI 内置重试全部失败后退出码 1。

## 3. 并发会话隔离说明
- `colab sessions` 检测到非本任务创建的其他会话：`[?] gpu-t4-s-usw4a0-418mvysumm5x | Hardware: T4 | Shape: Standard | Variant: GPU`（`Usage rate: 1.24/hr`）。
- 严格遵循 `AGENTS.md` 第 9 条，未复用也未停止该外部会话；本任务 `h3-g4` 未创建成功，未消耗任何 CU。

## 4. 恢复条件
- **条件 A（保持 G4）**：等待 Google Colab G4 算力池恢复可用（或您在 Colab Web 端手动确认 G4 可分配后），回复继续即可从 `P03` 恢复。
- **条件 B（明确授权改用其他 GPU）**：如您明确授权改用 `eligibleGpus` 中的 `H100`（80GB）或 `A100` 等型号，可更新配置后从 `P03` 继续。
