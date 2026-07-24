# Skill 包约束

## 职责

本目录是可安装的 `multi-antigravity-orchestrator` Skill。它负责把 Codex 已完成的任务拆分交给多个真实 Antigravity CLI Worker，并返回一个聚合终态。

## 必须遵守

- 先读取仓库根 `HARNESS.md`，再修改本目录。
- `SKILL.md` 只保留核心工作流和引用导航，详细协议放入 `references/`。
- 新计划只支持 schema version 3；不得恢复 v1/v2/v4/v5 兼容矩阵。
- 保留 `PROJECT.json`、根/模块 `AGENTS.md` 约束链和整齐的模块写入根。
- 长任务只使用阻塞 Runner 和原始等待句柄。
- 禁止后台启动、Hook 注入、权限文件编辑、自动 Project 创建和权限绕过。
- Windows 默认保持终端沙箱；只有用户明确授权且默认沙箱已被 `escalate_admin()` 阻塞时，才允许显式 Host 模式。Host 模式必须拒绝通配命令、沙箱外命令、管理员升级和 `always-proceed`。
- Worker 合同命令只允许位于固定 `Verification` PowerShell 代码块；解析结果只用于 Host 权限预检和 handoff 审计，不得由 Supervisor 执行。
- 成功后的 Codex 复核以 handoff、变更清单和 diff 为界，只统一执行一次根质量门；不默认重读完整源码树。
- 面向用户与维护者的说明优先使用中文。

## 修改顺序

1. 更新根 `HARNESS.md`。
2. 更新本文件或更深层 `AGENTS.md`。
3. 更新引用文档。
4. 修改脚本和测试。
5. 验证后同步安装版。

## 目录边界

- `scripts/`：确定性运行时代码，遵循 `scripts/AGENTS.md`。
- `tests/`：Fake Worker 与协议测试，遵循 `tests/AGENTS.md`。
- `references/`：当前协议与项目治理说明，不保存迭代历史。
- `assets/`：初始化项目时复制的中文根/模块 `AGENTS.md` 模板，不作为运行日志或历史文档。
- `agents/openai.yaml`：必须与 `SKILL.md` 的名称、描述和默认提示一致。
