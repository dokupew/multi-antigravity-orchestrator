# 项目治理

## 1. 约束链

维护型项目必须包含：

```text
<project>/AGENTS.md
<project>/<module>/AGENTS.md
<project>/.codex/orchestration/PROJECT.json
```

读取顺序为根约束到模块约束。模块约束只能细化，不能削弱根约束。

根 `AGENTS.md` 记录：项目目标、禁止修改项、跨模块接口、文件布局和最终质量门。

模块 `AGENTS.md` 记录：模块职责、写入根、公开接口、命名约定、测试入口、长期不变量和已知兼容要求。

## 2. PROJECT.json

```json
{
  "schema_version": 1,
  "allowed_roots": ["src/", "tests/", "docs/"],
  "project_constraints": ["AGENTS.md"],
  "modules": [
    {
      "id": "backend",
      "write_roots": ["src/backend/", "tests/backend/"],
      "constraints": ["src/backend/AGENTS.md"]
    }
  ]
}
```

- 初始化器默认 `allowed_roots` 严格为 `src/`、`tests/`、`docs/`。它只包含长期产品和文档目录，不包含项目根、`.codex/`、`specs/`、`.orchestrator/` 或默认生成物目录；确属产品交付物的额外根由项目维护者显式加入。
- 模块写入根互不重叠；每个模块约束位于自己的写入根内。
- 普通 Worker 不得修改 `PROJECT.json` 和根 `AGENTS.md`。
- Worker 可修改自己的模块约束，但约束文件必须位于其 `write_scope`，并同时出现在 `changed_files` 与 `constraint_updates`。

## 3. 迭代顺序

后续维护必须：读取旧约束 → 先更新模块约束 → 修改模块代码 → 运行模块测试 → 报告约束变化。新增模块先由 Codex 更新 `PROJECT.json`，再分配给 Worker。

## 4. 文件组织

- 源码、测试和文档进入登记的模块根。
- 计划与 Worker 契约进入 `.codex/orchestration/<task>/`。
- 每次运行只写 `.codex/orchestration/<task>/runs/<run-id>/`。
- 每个 run 的完整文件级审计写入 `change-manifest.json`；聚合终态只引用它，不复制完整差异。
- 不在项目根散落报告、临时日志和生成脚本。
