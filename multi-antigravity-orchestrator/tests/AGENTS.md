# tests 测试约束

## 测试结构

- `run_worker_tests.ps1` 只测试单 Worker 进程、阻塞等待、超时、心跳、日志隔离和 handoff。
- `run_multi_tests.ps1` 只测试计划校验、DAG、并发、依赖跳过、范围审计、唯一 run 和聚合结果。
- `fake_agy.ps1` 只模拟 CLI 行为，不读取真实认证或权限配置。

## 规则

- 不按 schema 历史版本或单次线上故障继续新增测试脚本。
- 回归测试应验证稳定行为，不复刻客户端内部实现。
- 自动测试不得调用付费真实 Worker。
- 每次测试使用系统临时目录，结束后验证无残留 Fake Worker 进程。
- PowerShell 语法、Skill 快速校验和禁用机制扫描属于发布验收，不重复散落到每个测试文件。

## 必测场景

- 两个无依赖、写入范围不重叠的 Implementer 能重叠运行。
- Acceptor 只在依赖全部成功后运行。
- 失败、超时和协议错误会跳过依赖 Worker。
- 旧 handoff 不会被新 run 读取。
- 计划、Worker 契约和项目清单在运行中不可变。
- 越界改动、缺失/超限 handoff 和未报告改动会阻塞聚合成功。
- 默认 Worker 启动参数包含 `--sandbox`。
- 显式 Windows Host 模式省略 `--sandbox`，保留其他参数，并在聚合终态报告执行模式。
- Host 模式接受 Windows PowerShell 形式的精确命令规则。
- Host 模式遇到 `command(*)`、等效 `command(.*)`、沙箱外、管理员升级、`always-proceed` 或无窄命令 allow 规则时，在创建 run 前失败。
- 合同命令未授权、正反斜杠不一致或仅部分授权时，在创建 run 前失败且 Fake Worker 启动数为 0。
- 合同必须只有一个固定 Verification PowerShell block；不安全的命令格式在计划校验阶段失败。
- 结构化 `checks` 必须完整覆盖成功 Worker 的合同命令；缺字段、合同外命令、重复命令、非零退出码或覆盖不全必须失败。
- 变更清单必须准确记录 added/modified/deleted、前后哈希、Worker 归属和未报告违规，并由聚合终态引用。
- 初始化器生成的默认 `allowed_roots` 必须严格等于 `src/`、`tests/`、`docs/`。
- `constraint_updates` 使用错误键名或与当前 run 实际约束变化不一致时，Worker 必须失败并跳过依赖项。
