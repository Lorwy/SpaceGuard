## 关联任务与身份信息

- **关联关闭 Issue**：Closes #<!-- 填写 Issue 编号，如 1 -->
- **作者 Agent**：填写逻辑 Agent 名（如 antigravity）；换设备也不能改名互审。
- **当前返工设备**：填写 `hostname -s` 的实际结果。起始为提交设备，只有明确交接才更新。

<!-- spaceguard-agent: REPLACE-ME -->
<!-- spaceguard-fix-device: REPLACE-ME -->
<!-- 上面两行为自动巡检读取字段，请用真实值替换，不要删除或填写第二份。 -->
- **公共接口调整说明**：`无` <!-- 若补充了 SpaceGuardCore 共享定义，请标注【涉及公共接口调整】并说明原因 -->

---

## 变更内容摘要

- 
- 

---

## 验收标准逐项核对

> 请将对应 Issue 中的“硬性验收标准”复制到下方，逐项勾选并注明对应的测试函数名或验证证据：

- [ ] 
- [ ] 

---

## 交付质量门禁自检（DoD）

- [ ] Git Commit 的 Author `name` 已设为当前 Agent 名字、`email` 已设为所在主机名邮箱（如 `lorwy-AIR@mac.com`），且 Commit 信息、本 MR 标题与正文、新增源码注释均严格使用中文
- [ ] `swift build` 在 Swift 6 严格并发模式下零警告通过
- [ ] `swift test` 全部通过（本次新增单元/集成测试用例数：____）
- [ ] `scripts/check_duplication.sh` 通过（重复率：____%，未上调 `.jscpd.json` 阈值、未扩大 `ignore`）
- [ ] 生产代码（`Sources/**`）零 `!` / `try!` / `as!` / `fatalError()`，严格遵守 R0–R4、Denylist 与相关安全红线
- [ ] 未引入任何 `GPL` 源码，文件改动严格收敛在当前 Issue 的 `Owned Paths` 内

---

## 请对方 Agent 重点审查的风险点

- 
