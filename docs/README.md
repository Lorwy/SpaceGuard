# SpaceGuard 文档中心 (`docs/`)

本目录存放 **SpaceGuard** 面向开源社区与贡献者的工程架构、安全契约、功能现状与构建发版文档，全部内容与当前 `main` 分支真实代码保持一致。

## 文档索引

| 文档 | 核心内容 |
| :--- | :--- |
| **[02-architecture-and-contracts.md](./02-architecture-and-contracts.md)** | Swift 6.0 4-Target 分层架构、零第三方依赖拓扑、严格并发与安全红线、`SafeTrashPathVerifier` 防逃逸与 TOCTOU 复核、TN3150 防云实体化、LZFSE 原子状态持久化与 `.xcstrings` 国际化契约。 |
| **[03-features-and-release-guide.md](./03-features-and-release-guide.md)** | 当前版本 6 大核心页面与状态栏哨兵功能现状、自动化测试矩阵、本地编译/验收打包与 GitHub Releases 发版流程说明。 |
| **[04-git-worktree-governance.md](./04-git-worktree-governance.md)** | Git Worktree 自动发现、空间去重口径、GitHub + GitLab（含自建）双通道 PR/MR 核验、智能推荐与三端定期守护方案。 |

## 静态资源目录

- [assets/SG_LOGO.jpeg](./assets/SG_LOGO.jpeg)：项目横幅 Logo。
- [assets/screenshots/en/](./assets/screenshots/en/) 与 [assets/screenshots/zh/](./assets/screenshots/zh/)：英文与简体中文界面预览图（6 个主功能页 + 状态栏哨兵弹窗）。

## 其他项目入口

- **项目首页**：[README.md](../README.md) ｜ [简体中文 README](../README.zh-CN.md)
- **版本变更记录**：[CHANGELOG.md](../CHANGELOG.md)
- **贡献与工程协作**：[CONTRIBUTING.md](../CONTRIBUTING.md) ｜ [AGENTS.md](../AGENTS.md)
