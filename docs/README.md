# SpaceGuard 设计与工程规范文档中心 (`docs/`)

本目录集中存放 **SpaceGuard** 的产品立项、技术架构、模块契约与 GitHub 拆卡规范（Single Source of Truth）：

| 阅读顺序 | 文档名称 | 核心内容 |
| :---: | :--- | :--- |
| **01** | **[01-SpaceGuard-立项方案.md](./01-SpaceGuard-立项方案.md)** | 立项背景、AI Agent 与 Rust 编译产物痛点、竞品取舍、双端产品规格、七大核心算法、PhotoHarbor 联动契约、OTA 热更与 AI Protocol v1。 |
| **02** | **[02-architecture-and-contracts.md](./02-architecture-and-contracts.md)** | Swift 6.0 Monorepo 分层架构、严格并发与零强解包安全规范、核心数据契约、JSON 规则库与 Ed25519 OTA 契约、AI Protocol v1 `Codable` 契约、`.xcstrings` 多语言规范。 |
| **03** | **[03-implementation-plan-and-issues.md](./03-implementation-plan-and-issues.md)** | 面向多 Agent（`antigravity`、`chatgpt-dot`、`qoder`、`dsh` 等）并行开发的 **18 张原子化 GitHub Issue 任务卡**、依赖 DAG、`Owned Paths` 边界与硬性验收标准。 |

**补充入口**：
- **高保真交互原型**：[prototype/index.html](../prototype/index.html)（零后端、`file://` 直开，支持简体中文 / English、Light/Dark 与 OTA 热更演示）
- **研发协作规范**：[AGENTS.md](../AGENTS.md) ｜ [CONTRIBUTING.md](../CONTRIBUTING.md)
