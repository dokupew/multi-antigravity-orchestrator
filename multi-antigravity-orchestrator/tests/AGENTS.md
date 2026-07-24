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

