# SpaseGuard：macOS 全磁盘洞察与可解释清理产品方案

> 日期：2026-12-08  
> 目标：个人使用的 macOS 清理工具。先完整回答“空间在哪里、文件属于谁、为什么出现、能不能删、删了怎么恢复”，再提供清理动作。  
> 研究方式：云端静态逆向、安装包资源分析、腾讯柠檬源码审计、官方功能资料核对、GitHub 开源实现调研。  
> 边界：未运行第三方应用，未绕过许可证、App Store DRM、SIP、TCC 或其他安全机制；本文只提炼产品机制与公开技术，不复制专有代码。

## 0. 先给结论

建议把 SpaseGuard 做成 **“全磁盘文件账本 + 可解释清理建议 + 事务式删除”**，而不是另一个只有“一键释放 XX GB”的清理器。

核心产品闭环：

1. **完整盘点**：扫描用户目录、应用目录和授权卷，展示逻辑大小、实际分配大小、时间、类型、所有者、权限缺口。
2. **理解归属**：通过 Bundle ID、代码签名 Team ID、容器元数据、PKG 收据、启动项引用和规则库建立“应用—文件”关系。
3. **解释建议**：每一项都显示“为什么属于这个应用”“为什么建议清理”“删除可能影响什么”“预计可释放多少”。
4. **安全执行**：默认移入废纸篓，先生成操作清单，执行前重新核验文件身份，支持撤销和导出记录。
5. **持续更新**：用 FSEvents 做增量变更，用周期性重扫纠偏；Spotlight 只做补充，不作为完整性的唯一依据。

最重要的安全原则：

- **归属置信度不等于可删除性。** 确认某个文件属于微信，并不代表可以删除其数据库。
- **很久没访问不等于没用。** `atime` 可能缺失、被关闭或被其他工具改变。
- **同名、同大小不等于重复。** 精确重复必须经过完整内容哈希；硬链接要先去重。
- **不存在对应 `.app` 不等于一定是残留。** 还要排除共享组件、仍在运行的进程、启动项和其他应用的引用。
- **文件大小之和不等于真实释放空间。** APFS 克隆、硬链接、稀疏文件、云占位文件、本地快照和可清除空间都会让结果不同。

---

## 1. 样本、版本与证据等级

### 1.1 名称校正

你提供的链接实际下载的是 **Nektony MacCleaner Pro 4**，不是 MacPaw CleanMyMac。两者是不同厂商的产品。本报告对前者做了安装包和二进制静态分析；对 MacPaw CleanMyMac 只引用官方功能页作为补充，不把两者的实现混为一谈。

### 1.2 实际分析的样本

| 对象 | 获取方式与版本 | 样本校验 | 分析深度 |
|---|---|---|---|
| Nektony MacCleaner Pro | 用户给定官方链接；主程序 4.2 | DMG 155,119,735 字节；SHA-256 `606bca28e9625a4a204940fe429c84b4adad3e62af4e284e843245b19e492eef75` | DMG/HFS+ 解包，共恢复 3,457 个文件；Info.plist、资源、字符串、符号、导入表、Radare2 函数分析与关键函数反汇编 |
| 腾讯柠檬清理 | 官方更新接口；5.3.10 | DMG 69,048,048 字节；SHA-256 `633a803244a08f88166f001e815fd123cb287e8776f820088c28a5a77f365b1837` | DMG/HFS+ 解包，共恢复 2,243 个文件；Mach-O/Objective-C 元数据、卸载框架反汇编、规则资源、开源代码审计 |
| CleanDiskGo | 官方网站与 App Store 页面 | 官方页面当前展示 1.9；未获得独立 DMG | 只核验官方功能说明，**未声称完成二进制逆向** |
| MacPaw CleanMyMac | 官方网站 | 未分析其安装包 | 只用于官方功能对照 |

腾讯柠檬源码分析基于 GitHub 提交 `2ed3d0444719c974ed9599dc78de095322cb60a8`（2026-11-19）。开源仓库当前代码与 5.3.10 二进制不保证逐行一致，因此报告分别标注“二进制证据”和“源码证据”。

### 1.3 证据等级

- **A — 二进制/源码实证**：从 Mach-O、Objective-C 元数据、反汇编、资源规则或源码中直接观察到。
- **B — 界面资源证据**：从本地化和资源文件确认功能入口，但未证明其具体算法。
- **C — 官方功能说明**：厂商公开资料，可确认产品能力，不能据此推断内部实现。
- **D — 本方案设计建议**：不是任何竞品已有实现的事实。

### 1.4 云端分析流程

1. `curl` 获取官方 DMG，记录大小和 SHA-256。
2. `dmg2img` 转换 UDIF 映像，Sleuth Kit 以只读方式恢复 HFS+ 文件。
3. `plistlib` 读取版本、Bundle ID、最低系统版本和权限说明。
4. Universal Mach-O 先拆出 ARM64 薄片，再使用 Radare2 6.2.6 的 `rabin2 -I/-s/-i/-zz`、`r2 -A` 和定点反汇编。
5. 对腾讯柠檬同时阅读开源实现，重点检查卸载、缓存、空间扫描、大文件、重复文件和废纸篓监听。
6. 对 CleanDiskGo 和 CleanMyMac 仅使用官方公开资料补足产品能力对照。

---

## 2. 竞品与开源实现分析

## 2.1 Nektony MacCleaner Pro 4：套件化与完整应用管理

### 套件结构（A）

DMG 不是单一清理器，而是一套协同工具：

| 组件 | 样本版本 | 可确认职责 |
|---|---:|---|
| MacCleaner Pro 4 | 4.2 | 总览和模块入口 |
| App Cleaner 10 | 10.0 | 应用卸载、服务文件、残留、启动项、扩展和默认应用 |
| Disk Expert 6 | 6.3 | 磁盘空间扫描、可视化、大文件和文件类别 |
| Duplicate File Finder 9 | 9.7.2 | 精确重复文件与相似照片 |
| Funter 7 | 7.0 | 隐藏文件显示和查找 |
| Memory Cleaner 5 | 5.2.1 | 内存管理，与磁盘清理主线关系较弱 |

**值得借鉴：** 把“卸载”“磁盘分析”“重复文件”做成共享索引上的多个模块，而不是把全部逻辑堆进一个扫描器。  
**不必照搬：** 内存清理、通用“加速”等模块会扩大范围，第一版不做。

### App Cleaner 10 的关联文件范围（A/B）

二进制字符串和 Objective-C 方法元数据直接出现以下位置或概念：

- `~/Library/Caches`、`/Library/Caches`
- `~/Library/Application Support`、`/Library/Application Support`
- `~/Library/Preferences` 与 ByHost 偏好
- `~/Library/Containers`、`~/Library/Group Containers`
- `~/Library/Saved Application State`
- `~/Library/Logs`、`/Library/Logs`
- `~/Library/LaunchAgents`、`/Library/LaunchAgents`、`/Library/LaunchDaemons`
- `~/Library/Internet Plug-Ins`、`/Library/Internet Plug-Ins`
- CrashReporter、Audio/Video 组件、Application Scripts、Sync Services、com.apple.mail 等
- `/var/db/receipts`、`pkgutil`、`LSRegisterURL`
- Finder 最近项目、废纸篓操作、只读文件系统检查和卸载完成事件

函数元数据还出现了 `scanRemainsOfRemovedApplications`、`removeWithLaunchDaemons`、`isItemOnReadOnlyFileSystem`、`uninstallationDidComplete` 等入口。界面资源确认了 Remains、Login Items、System Extensions、Installation Files、Default Apps 等模块。

**结论：** 它的卸载不是“删 `.app` 再按名称搜一次”，而是多位置服务文件扫描、后台项处理、残留检测和只读/系统保护的组合。具体匹配评分和误删保护规则未能仅从静态符号完全证明，不能臆测。

### Disk Expert 6 的空间理解方式（A/B）

资源和字符串显示：

- 最大文件、最大文件夹、磁盘/卷扫描、文件树和 Sunburst 图。
- 按 Applications、Archives、Documents、Movies、Music、Pictures、System、Purgeable Space、Other Volumes 分类。
- 区分 physical size、logical size，并处理 Full Disk Access 授权。
- 支持扫描包内容、显示隐藏文件、扫描后重新计算和清理结果刷新。

**值得借鉴：** 同时提供“目录树”和“可视化面积图”，并明确权限和空间口径。  
**需要补强：** 可视化只回答“空间在哪里”，不能单独回答“能否删除”。

### Duplicate File Finder 9（B）

资源确认包含精确重复、相似照片、媒体库/图片库处理和删除后空目录清理等入口。本次未深入证明其相似图片模型，因此不推断它使用了哪一种哈希或神经网络。

---

## 2.2 CleanDiskGo：覆盖全面，但本次只确认官方能力

以下均为 **C 级证据**，不是二进制结论：

- 应用缓存清理，包含系统和第三方应用缓存说明。
- 应用卸载与 Leftover Files。
- 大文件、旧文件、Downloads 和安装包清理。
- 重复文件、相似文件/媒体相关功能。
- 空目录、开发垃圾、启动项管理等。
- 官方卸载流程强调退出应用、移动应用和相关文件到废纸篓。
- 官方支持页说明部分目录需要授权，部分应用有自己的内置卸载流程。

**值得借鉴：** 功能分类清晰，用户不必理解 macOS 目录结构。  
**自己的产品需要做得更透明：** 不只显示“可清理”，还要显示归属证据、风险、是否可再生、是否正在使用和恢复方式。

---

## 2.3 腾讯柠檬：规则引擎和多信号归属最值得参考

### 卸载身份识别（A，二进制与源码相互印证）

柠檬卸载模块包含以下机制：

1. 从应用 Bundle 读取显示名、Bundle ID、可执行文件名和版本。
2. 使用应用名、Bundle ID、开发者名和预定义规则生成搜索词。
3. 使用 `SecStaticCodeCopySelf` 等 Security API 获取代码签名中的 Team ID。
4. 从沙盒容器和 Group Container 的元数据读取 `MCMMetadataIdentifier`、身份和子路径。
5. 从 `/var/db/receipts`、安装包 BOM 和 pkgutil 信息补充归属。
6. 对废纸篓中的应用导入 LaunchServices 身份，读取 `.com.apple.containermanagerd.metadata.plist` 等元数据。
7. 判断同 Bundle ID 的应用是否仍安装在其他位置，避免把仍在使用的数据当成残留。
8. 对 LaunchDaemons 使用运行中进程、可执行路径、Team ID 和应用路径做额外确认。

覆盖位置包括 Caches、Application Support、Preferences、Logs、LaunchAgents/Daemons、Containers、Group Containers、WebKit、HTTPStorages、Cookies、Saved Application State 等。

**最重要的参考点：** 先建立应用身份，再建立文件关系；代码签名和容器元数据比模糊名称可靠得多。

### 规则驱动清理（A）

柠檬清理器把扫描和动作抽象成规则项，资源定义包括：

- 路径、文件名、Bundle ID、应用版本、构建版本和搜索词。
- 推荐状态、默认勾选、是否显示、风险提示。
- 删除、移入废纸篓、截断文件、清理数据库记录等不同动作。
- 通用缓存/日志、应用残留、安装包、语言包、二进制架构、开发者文件。
- Xcode DerivedData、Archives，微信图片/视频/文件等专项扫描。

扫描调度使用最多 8 个并发操作，并有串行队列整理结果、自动释放池和带读写锁的文件大小缓存。

**值得借鉴：** 规则与扫描器分离，每条规则带风险提示、默认状态和动作。  
**需要改进：** 不应默认相信远程规则；应做签名、版本、测试和回滚。

### 空间分析与专项扫描（A）

- 空间模块有统一文件扫描任务、目录聚合、卷信息和结果展示。
- 对 `.DocumentRevisions-V100`、`.Spotlight-V100`、部分模拟器和设备目录存在专门判断。
- Xcode 模块用 Spotlight/`mdfind` 加速发现 DerivedData 和 Archives，再限制到预期目录。
- 开发者清理覆盖 Android、Xcode 等专用位置，而不是只扫 `~/Library/Caches`。

### 不能照搬的地方（A）

1. **大/旧文件实现中的时间口径不严谨。** 当前源码虽然出现“最近访问”命名，但核心计算实际使用 `st_mtimespec`；它应被解释为修改时间，不能宣称是访问时间。
2. **重复文件索引不足以作为内容相同证明。** 扫描管理器用路径、大小、时间戳等建立索引；真正删除前必须有完整内容哈希和保留项策略。
3. **按名称和开发者匹配有误判面。** 应加入共享文件检测、强证据阈值、默认不勾选和共享组件阻断。
4. **路径拼接与规则清理要防竞态。** 执行时文件可能已被替换，不能仅依赖扫描时的路径。

---

## 2.4 MacPaw CleanMyMac：只作产品对照

官方功能页可确认 Cleanup、Space Lens、Large & Old Files、Uninstaller、Leftover Files 等能力，属于 C 级证据。它与本次实际解包的 Nektony 样本不是同一产品。

可借鉴的是“空间可视化 + 应用卸载 + 残留 + 大文件”的统一体验；本次没有足够证据讨论其内部扫描算法。

---

## 2.5 能力合并后的取舍

| 能力 | 借鉴来源 | SpaseGuard 决策 |
|---|---|---|
| 全盘目录树和面积图 | Disk Expert、CleanMyMac Space Lens、GrandPerspective | 必做，作为所有清理模块的事实底座 |
| 应用完整卸载 | App Cleaner、柠檬、CleanDiskGo | 必做，但采用强证据和分阶段确认 |
| 应用残留 | App Cleaner、柠檬、CleanDiskGo | 必做，低置信度只展示不推荐 |
| 缓存/日志/开发垃圾 | 柠檬、CleanDiskGo | 必做，白名单规则，默认不全选 |
| 大文件/旧文件 | Disk Expert、柠檬、CleanDiskGo | 必做，修改/访问/新增时间分开显示 |
| 近期新增文件 | 本次需求驱动 | 必做，用基线快照 + FSEvents，而非只看创建时间 |
| 精确重复文件 | Duplicate File Finder、Czkawka | 第二阶段，完整哈希、硬链接过滤、保留项 |
| 相似照片 | Duplicate File Finder、Czkawka | 后置，绝不和精确重复混为一类 |
| 隐藏文件 | Funter、Disk Expert | 作为显示选项，不单独做“隐藏=垃圾” |
| 启动项/扩展 | App Cleaner、柠檬 | 卸载流程内处理；独立管理后置 |
| 内存清理/通用加速 | MacCleaner Pro | 不做，偏离磁盘问题且收益难验证 |
| AI 自动判断删除 | 无 | 不让模型直接决定；AI 只做本地自然语言查询和解释 |

---

## 3. SpaseGuard 产品定义

### 3.1 产品北极星

**让每 1 GB 都能回答：在哪里、是什么、属于谁、何时出现、是否仍被使用、为什么建议删、实际释放多少、如何恢复。**

### 3.2 首页不要先放“一键清理”

首页建议展示：

- 卷总容量、原始可用空间、重要用途可用空间、可清除空间的口径说明。
- 本次扫描覆盖范围、文件数、无法访问目录数、最后完整扫描时间。
- 最大目录、最大文件、近期增长最多的目录、近期新增空间。
- 按“缓存、应用数据、用户文档、媒体、开发文件、安装包、系统与快照、其他”分布。
- 推荐操作按“预计释放空间 × 证据强度 × 低风险”排序，但不默认勾选。

### 3.3 核心视图

1. **空间地图**：目录树 + Treemap/Sunburst；点击任何区域能看到文件清单和证据。
2. **全部文件**：可筛选路径、类型、大小、修改时间、创建时间、首次发现时间、所属应用、风险、权限状态。
3. **近期新增**：按天/周展示新增文件和净增长，区分新建、复制、移动、修改。
4. **应用卸载**：应用、相关进程、后台项、关联文件、共享冲突、厂商卸载器、删除预览。
5. **残留扫描**：已消失应用、残留位置、最后证据、仍安装的同身份应用、共享风险。
6. **缓存与开发文件**：按应用/工具聚合，显示是否可再生、重新生成成本和前置条件。
7. **重复文件**：按组预览，指定保留目录/保留文件，只处理完整哈希一致的文件。
8. **操作中心**：废纸篓任务、失败原因、实际释放空间、撤销、清单导出。

---

## 4. 功能设计：扫描什么，如何判断能否删

## 4.1 全磁盘事实清单

### 扫描范围

- 默认：当前用户 Home、`/Applications`、`/Applications/Utilities`、`~/Applications`。
- 授权后：用户选择的整个启动卷和外接卷。
- 单独展示：`/System`、SIP 保护位置、APFS 本地快照、其他用户目录和不可访问位置。
- 不把“没有权限读取”静默当作空目录。

### 每个节点保存的事实

| 字段 | 含义 |
|---|---|
| `volumeID + fileID` | 跨重命名识别文件的主要身份；路径只是当前位置 |
| `path / parentID / name` | 当前路径和树结构 |
| `logicalSize` | 文件逻辑长度 |
| `allocatedSize` | 文件系统实际分配大小 |
| `sharedOrCloneHint` | 硬链接、克隆、稀疏等提示；无法精确时明确标“未知” |
| `createdAt / modifiedAt / accessedAt` | 三种时间分别保存，不混用 |
| `firstSeenAt / lastSeenAt` | 本产品首次和最近一次观测时间 |
| `kind / UTI / extension / isPackage` | 类型和包属性 |
| `isSymlink / isAlias / isHidden / isDataless` | 链接、隐藏和云占位状态 |
| `ownerApp / ownershipScore` | 归属应用和置信度 |
| `riskLevel / reasons` | 删除风险及人类可读理由 |
| `permissionState` | 可读、拒绝、TCC 限制、卷已卸载等 |
| `evidence[]` | Bundle ID、Team ID、容器元数据、PKG、规则、进程引用等证据 |

### 空间口径

同时显示三种数字：

- **项目逻辑大小**：用户看到的文件长度之和。
- **分配大小**：更接近当前占用，但仍需处理硬链接和共享块。
- **预计可释放空间**：保守估计，不把共享块重复计算；删除后用卷的前后差值报告“实际释放”。

对 APFS 克隆和本地快照，如果不能从公开 API 得到准确共享块信息，就明确显示“无法精确估算”，不要伪造精确值。

## 4.2 大文件与旧文件

- 大文件：按逻辑大小和分配大小分别排序，支持目录聚合。
- 旧文件：分别提供“最早修改”“最早访问”“最早创建”视图。
- “长期未使用”只能作为弱提示；不能直接升级为可删除结论。
- 对 `.photoslibrary`、`.musiclibrary`、虚拟机磁盘、Xcode Archive、项目目录等包/库，默认作为一个整体展示并标记高风险。
- 用户文档、视频、代码、设计源文件只做事实展示，永不自动勾选。

## 4.3 近期新增文件

不能只依赖 `birthtime`，因为复制、解压、同步和某些工具会保留或重写时间。

建议组合：

1. 首次全量扫描建立基线，记录 `volumeID + fileID`。
2. 后续扫描中，新出现的身份记为“首次发现”。
3. 使用 `birthtime` 表示文件系统创建时间，使用目录加入时间/Spotlight Date Added 作为辅助。
4. FSEvents 监听变化后重新 `stat`，结合前后快照区分新增、删除、修改和移动。
5. 对重命名，优先按文件身份合并历史；对复制产生的新文件身份，记为新增。
6. FSEvents 丢事件、历史 ID 过期或卷重新挂载时，触发局部/全量重扫。

界面同时提供“今天新增”“近 7 天新增”“近 7 天净增长最多的目录”和“首次发现但创建时间较早”。

## 4.4 缓存、日志与开发文件

采用 **显式规则白名单**，而不是“所有名为 Cache 的目录都可删”。

每条规则至少包含：

```json
{
  "id": "dev.xcode.derived-data",
  "title": "Xcode DerivedData",
  "match": {"path": "~/Library/Developer/Xcode/DerivedData/*"},
  "owner": "com.apple.dt.Xcode",
  "regenerable": true,
  "risk": "R1",
  "preconditions": ["Xcode is not running", "target is not dataless"],
  "action": "trash",
  "defaultSelected": false,
  "evidence": ["signed rule", "known developer path"],
  "notes": "重新打开项目后可能重建索引并占用 CPU"
}
```

建议优先覆盖：

- `~/Library/Caches` 中可确认 Bundle ID 的缓存。
- 明确可再生的日志、临时下载和崩溃报告；保留最新日志作为可选策略。
- Xcode DerivedData、旧模拟器运行时缓存、部分 DeviceSupport。
- npm/pnpm/yarn/bun、pip、Homebrew、Gradle、Maven、CocoaPods 等开发缓存。
- 微信等大体量应用只拆分“缓存/缩略图/下载文件/聊天数据库”，不要一刀切。

特殊处理：

- **Xcode Archives 不是普通缓存**：可能影响版本归档、符号和重新分发，标 R3。
- **模拟器设备目录不是普通缓存**：可能包含应用数据和快照，标 R3。
- **Docker/虚拟机磁盘不是缓存**：只展示或使用官方工具，不直接当垃圾删。
- **Homebrew 等包管理器优先调用官方清理命令**，并显示将执行的命令；首版可只做分析。
- Cookies、Keychain、登录会话和聊天数据库默认禁止清理。

## 4.5 软件卸载：完整流程

### 第一步：发现与识别

- 扫描常见 Applications 目录和用户选择的位置。
- 读取 `Info.plist`：Bundle ID、显示名、可执行文件、版本、SMPrivilegedExecutables 等。
- 读取代码签名：Team ID、签名标识、entitlements、application-groups。
- 检查沙盒容器元数据、应用组、关联后台项和 PKG 收据。
- 若存在厂商签名卸载器，优先展示“使用官方卸载器”；执行前再次验证签名并由用户确认。

### 第二步：使用状态与依赖

- 检查正在运行的应用、Agent、Daemon 和扩展。
- 检查 LaunchAgents/LaunchDaemons 中的 Program/ProgramArguments 引用。
- 用同 Bundle ID、Team ID、application-group、共享路径和其他已安装应用做冲突检测。
- 发现共享组件、多个应用共用目录或仍在被引用时，阻止自动选择。

### 第三步：生成候选关系图

候选范围：

- `.app` 本体及明确的辅助应用。
- Containers、Group Containers、Application Scripts。
- Caches、Application Support、Logs、Saved Application State。
- Preferences、ByHost、HTTPStorages、WebKit。
- LaunchAgents、LaunchDaemons、PrivilegedHelperTools。
- 崩溃报告、安装包收据和 BOM 中可确认的文件。

建议的初始证据等级，后续用测试校准：

| 证据 | 处理建议 |
|---|---|
| 容器元数据精确标识 + Bundle ID 路径一致 | 强证据 |
| PKG BOM/收据明确记录且没有共享冲突 | 强证据 |
| Bundle ID 精确路径匹配 | 强证据 |
| Team ID + 开发者目录 + 应用名一致 | 中强证据 |
| 仅应用名精确匹配 | 中证据，人工确认 |
| 仅开发者名或模糊词匹配 | 弱证据，不推荐删除 |

这些等级用于解释和门槛，不把任意分数包装成“科学准确率”。

### 第四步：预览与执行

- 按“程序、缓存、设置、用户数据、后台项、安装记录”分组。
- 默认只选程序本体和高置信度、可再生的缓存；设置和用户数据默认不选。
- 显示每项证据、大小、最后修改、共享冲突和后果。
- 生成不可变操作清单，记录文件身份、大小、mtime、路径、动作和目的地。
- 执行前用 `lstat` 重新核验；身份改变则跳过该项。
- 普通项目调用 `FileManager.trashItem`；失败时停止或逐项报告，不回退为无提示的永久删除。
- 对后台项先展示，再由用户确认是否停用；特权操作通过最小化 XPC helper，不运行整个 App 为 root。
- 完成后重新扫描并显示实际释放空间、失败项和可撤销入口。

`pkgutil --forget` 只会忘记安装收据，不等于删除文件；首版不要把 BOM 中所有路径直接当成可安全删除清单。

## 4.6 软件残留扫描

### 候选发现

- 扫描 Caches、Application Support、Preferences、Containers、Group Containers、Logs、Saved Application State、LaunchAgents 等标准位置。
- 从历史扫描和卸载记录学习应用身份。
- 监听废纸篓中的应用删除事件，记录删除前的 Bundle ID、Team ID、应用名和路径。
- 检查 PKG 收据和容器元数据，而不是只搜名称。

### 残留的负向证据

至少需要综合考虑：

- 常见位置和 Spotlight 中没有同 Bundle ID 的已安装应用。
- 没有其他路径下的同名/同签名应用。
- 没有运行中的相关进程或仍引用目标的后台项。
- 没有被其他已安装应用共享。
- 路径位于受控的应用数据位置，不是 Documents、Desktop、项目目录或通用共享库。

### 输出分级

- **高置信残留**：强身份证据 + 无安装/运行/共享反证，可建议清理但仍经预览。
- **可能残留**：只有名称或路径证据，默认不选。
- **无法判断**：只展示事实，不进入“可释放空间”推荐总额。
- **受保护/共享**：禁止动作。

## 4.7 精确重复文件

采用分阶段流水线：

1. 排除目录、符号链接、云占位文件、零字节文件和受保护位置。
2. 按大小分组，去掉唯一大小。
3. 按 `volumeID + fileID` 去掉硬链接重复；硬链接不是可重复释放的两份内容。
4. 对同大小文件计算首尾/分块预哈希，淘汰唯一项。
5. 对剩余文件计算完整 BLAKE3 或 SHA-256。
6. 只有“大小 + 完整哈希”一致才进入精确重复组；对高风险场景可增加字节比较。
7. 每组必须指定保留项；支持“保留此目录中的版本”。
8. 删除其余项仍进入废纸篓，并在清单中保存组哈希和保留项。

首版不做“硬链接替换重复文件”和自动选择最佳照片，避免增加文件系统副作用。

## 4.8 相似照片与视频

后置实现，且与精确重复分开：

- 感知哈希/视觉特征只用于召回候选。
- 提供并排预览、分辨率、拍摄时间、文件大小和保留项。
- 不允许仅凭相似分数自动删除。
- iCloud/File Provider 的 dataless 文件必须先显示状态，扫描器不得为计算哈希而隐式触发大量下载。

---

## 5. 关键技术方案

## 5.1 技术栈

- **语言/UI**：Swift 6、SwiftUI；大量文件列表和 Finder 集成交给 AppKit `NSOutlineView`，预览使用 Quick Look。
- **系统接口**：Foundation FileManager/URLResourceValues、Security 代码签名、LaunchServices/NSWorkspace、CoreServices FSEvents、必要的 Darwin 文件 API。
- **本地索引**：SQLite WAL；扫描器、规则引擎和删除事务通过 actor/受控并发隔离。
- **分发**：个人使用优先 Developer ID/本地签名 + Hardened Runtime，按需申请 Full Disk Access；不要一开始就同时维护 App Store Sandbox 版本。
- **AI 层**：可选、本地、只读元数据查询。模型不直接获得永久删除工具，只生成筛选条件或解释证据。

推荐最低 macOS 14，减少旧系统分支；如果实际设备较旧再下调部署目标。

## 5.2 扫描引擎

### 第一版：正确性优先

使用 `FileManager.contentsOfDirectory(at:includingPropertiesForKeys:options:)` 或 URL 枚举器，并一次性预取资源键，避免对每个文件重复查询。

重点键包括：

- 文件/目录、包、符号链接、别名、隐藏状态。
- 文件 ID、卷 ID、逻辑大小、总分配大小。
- 创建、修改、访问时间。
- 卷总容量和不同口径的可用容量。

### 第二版：基准后优化

- 用 Instruments 和真实目录树对比 URL 枚举、`fts`、`getattrlistbulk`。
- `getattrlistbulk` 可批量返回目录项和元数据，但不能未经验证就承诺在所有卷上更快；APFS、SMB、外接盘表现可能不同。
- 有界并发：按存储设备限制任务数，避免“线程越多越快”的误判。
- 批量事务写入 SQLite，UI 只接收聚合批次，不逐文件刷新。
- 扫描全程可取消、暂停和恢复；自动释放临时对象，限制内存驻留。

### 云文件保护

Apple TN3150 指出，访问 dataless 文件可能触发 materialization。扫描线程应：

- 检查 `SF_DATALESS`。
- 必要时用 `setiopolicy_np` 和 `IOPOL_MATERIALIZE_DATALESS_FILES_OFF` 禁止隐式实体化，并处理 `EDEADLK`。
- 默认不读取文件内容、不生成缩略图、不计算哈希。
- 将“本地占用”和“云端逻辑大小”分开。

## 5.3 增量索引

- FSEvents 负责“哪些目录可能变了”，不直接把事件当成完整文件事实。
- 事件到达后对目录做轻量重读，并更新文件身份和时间。
- 保存最后一个 event ID；过期、溢出或根目录移动时重扫。
- Spotlight/`NSMetadataQuery` 用于补充应用发现和 Date Added，但受索引覆盖、隐私和延迟影响，不能代替全量扫描。
- 每次启动先检查卷 UUID、挂载状态和最后一次完整扫描，防止把卸载卷上的文件全标为已删除。

## 5.4 应用关系图

把应用与文件的关系存成图，而不是单次扫描的字符串数组：

- 节点：应用身份、文件/目录、签名身份、PKG、后台项、容器、共享组。
- 边：`installed-by`、`owned-by`、`references`、`shared-by`、`generated-by`、`observed-with`。
- 每条边保留证据来源、强度、首次/最后验证时间。
- 卸载时遍历关系图，但动作仍由规则和风险策略决定。

## 5.5 SQLite 建议模型

```text
Scan(id, root_path, volume_uuid, started_at, finished_at, status)
FileNode(id, scan_id, volume_id, file_id, parent_id, name, path,
         logical_size, allocated_size, created_at, modified_at, accessed_at,
         first_seen_at, last_seen_at, flags, permission_state)
AppIdentity(id, bundle_id, team_id, app_name, version, signature_state)
OwnershipEdge(file_node_id, app_identity_id, evidence_type,
              confidence, first_seen_at, last_verified_at)
CleanupRule(id, version, signature, definition_json, enabled)
Operation(id, created_at, type, status, actual_freed_bytes)
OperationItem(id, operation_id, file_id, original_path, trash_path,
              size, modified_at, status, error)
FileEvent(id, event_id, volume_id, path, observed_at, resolution_state)
```

首版可以只保存最近一次完整快照 + 上次基线，避免无限历史数据库本身成为磁盘负担。

## 5.6 安全删除事务

1. 用户勾选后生成操作清单并锁定。
2. 对路径做标准化和根目录约束，阻断 `/`、Home 根、卷根和显式 denylist。
3. 执行前 `lstat`，比较卷、文件 ID、类型、大小和 mtime；不一致则跳过。
4. 不跟随符号链接，不递归进入挂载点，除非该卷被单独授权。
5. 普通删除统一走废纸篓，记录原路径和返回的新 URL。
6. 恢复时处理原路径冲突，不覆盖现有文件。
7. 特权 helper 只接受结构化白名单动作，验证客户端签名，不提供“任意 root 路径删除”接口。
8. 操作日志只保存本地；用户可导出 JSON/CSV。
9. 删除完成后重新读取卷容量，报告实际释放，而不是只把文件大小相加。

## 5.7 风险分级

| 等级 | 示例 | 默认行为 |
|---|---|---|
| R0 只读事实 | 用户文档、应用、虚拟机、磁盘映像、任意大文件 | 仅展示，可 Finder/Quick Look |
| R1 明确可再生 | 已确认应用的普通缓存、DerivedData、明确临时文件 | 可建议移入废纸篓，但仍需满足前置条件 |
| R2 用户可判断 | 精确重复、旧安装包、旧日志、Downloads | 不默认选，必须预览 |
| R3 高影响数据 | 偏好、保存状态、账号数据、Xcode Archives、模拟器设备、后台项 | 强警告，默认不选，必要时交给官方工具 |
| R4 禁止/系统管理 | SIP、系统卷、Keychain、共享组件、正在被引用的文件、云占位内容 | 阻断清理动作 |

---

## 6. GitHub 与开源技术参考

| 项目 | 可借鉴内容 | 许可证与使用建议 |
|---|---|---|
| [Tencent/lemon-cleaner](https://github.com/Tencent/lemon-cleaner) | 规则引擎、应用身份、容器/PKG/签名归属、废纸篓监听、专项扫描、并发调度 | Cleaner/Monitor 主要为 GPL-3.0，Daemon 为 GPL-2.0；若不想开源衍生代码，只学习机制并独立实现，不复制代码 |
| [alienator88/Pearcleaner](https://github.com/alienator88/Pearcleaner) | 按位置生成候选、Bundle/Team/entitlements/BOM、共享反向索引、废纸篓 Sentinel、孤儿文件、撤销历史 | Apache-2.0；适合参考或在保留许可证与声明的前提下复用。分析提交 `7724df7111bff82ae243301cf701992ef05ecf19` |
| [qarmin/czkawka](https://github.com/qarmin/czkawka) | 大小 → 预哈希 → 完整 BLAKE3、硬链接过滤、参考目录、缓存、相似图片 | `czkawka_core` 为 MIT；仓库中不同 App/资源还有 GPL/CC 等许可证，必须按具体组件检查。分析提交 `9945e3521593e5c17247062942906aa0cc04b60e` |
| [GrandPerspective](https://grandperspectiv.sourceforge.net/) | Treemap、过滤、包、硬链接、云文件、扫描结果保存、前后重扫 | GPL；官方源码在 SourceForge，不是本次可用的 GitHub 仓库。建议学习交互和算法，独立实现 |
| [radareorg/radare2](https://github.com/radareorg/radare2) | 本次用于 Mach-O 符号、导入表、字符串、函数和定点反汇编 | 仅作为研究工具，不是 SpaseGuard 的运行时依赖 |

建议的复用策略：

- **原生自研主体**：Swift 扫描、索引、UI、删除事务。
- **算法参考**：柠檬/Pearcleaner 的身份关系，Czkawka 的重复流水线，GrandPerspective 的空间可视化。
- **避免首版引入大型异构运行时**：不必为了重复文件立刻嵌入整个 Rust 核心；先用 Swift + CryptoKit 完成正确版本，性能不足再考虑 Czkawka core/BLAKE3。
- **许可证隔离**：GPL 项目的代码不要直接复制进闭源主体；即使个人使用，也保留来源记录，便于以后公开或分发。

---

## 7. 分阶段实施路线

### P0：只读空间洞察（最先做）

交付：

- Home、`/Applications` 和用户选择卷的扫描。
- SQLite 文件索引、目录聚合、权限缺口报告。
- 目录树 + 可缩放 Treemap + 大文件列表。
- 创建/修改/访问/首次发现时间分列。
- 近期新增、近 7 天净增长、Finder 和 Quick Look。
- 扫描取消、暂停、重扫和结果导出。

完成标准：没有任何删除入口也能独立解决“硬盘空间到底在哪里”。

### P1：可撤销清理与缓存规则

交付：

- 操作清单、废纸篓、撤销、失败报告、实际释放空间。
- R0–R4 风险模型和 denylist。
- 用户缓存白名单、日志、安装包和开发缓存专项。
- 云文件、符号链接、硬链接、运行中应用和扫描后变更保护。

完成标准：任何动作都可追溯到清单，普通删除不绕过废纸篓。

### P2：应用卸载与残留

交付：

- 应用身份、代码签名、容器元数据、PKG/BOM、后台项关系图。
- 完整卸载预览、共享冲突、厂商卸载器入口。
- 废纸篓 Sentinel 和残留分级。
- 对高置信残留提供清理，对弱证据只展示。

完成标准：测试应用被移动到其他路径、仍安装多个副本或存在共享组件时，不误判。

### P3：重复文件与增量维护

交付：

- 大小 → 预哈希 → 完整哈希，硬链接过滤和保留目录。
- FSEvents 增量索引、事件过期重扫。
- 重复组操作清单和撤销。
- 可选的相似照片候选，默认不做自动选择。

### P4：系统域与高级功能

只有在前面稳定后再考虑：

- 最小权限 XPC helper。
- 系统域缓存和其他用户目录。
- APFS 本地快照说明与官方工具入口。
- 本地 AI 自然语言查询，例如“找出近 30 天新增且大于 1 GB 的文件”，最终仍由确定性 SQL/筛选器执行。

---

## 8. 必须通过的测试与验收

### 8.1 文件系统测试

- 符号链接指向扫描根外部：不得越界扫描或删除目标。
- 硬链接：大小不重复计算，重复文件扫描不误报两份可释放空间。
- APFS 克隆：无法精确计算共享块时显示未知，不虚报释放量。
- 稀疏文件：逻辑大小与分配大小不同。
- dataless/iCloud 文件：扫描不触发隐式下载，哈希前明确提示。
- 外接卷中途拔出：停止相关任务，不把全部项目标成已删除。
- Unicode、大小写、超长路径、包含换行的文件名。
- `.app`、`.photoslibrary`、`.xcarchive`、虚拟机包等 Package 的聚合与展开策略。

### 8.2 卸载与残留测试夹具

构造测试应用，分别包含：

- Bundle ID、Team ID、application group、容器元数据。
- Preferences、Caches、Application Support、Logs、Saved State。
- LaunchAgent、辅助进程和共享目录。
- PKG/BOM 收据。
- 同 Bundle ID 的第二份应用、不同 Team ID 的同名应用、共享框架。

验收重点：共享文件和仍安装的第二份应用必须阻止自动清理。

### 8.3 删除安全测试

- 扫描后、执行前替换文件或目录：必须跳过。
- 原路径被替换为符号链接：不得跟随。
- 废纸篓失败、磁盘满、权限拒绝、卷只读：明确报告，不静默永久删除。
- 撤销时原路径已有新文件：不得覆盖。
- 批量任务中单项失败：事务状态准确，可重试或跳过，不重复执行已成功项。

### 8.4 结果质量验收

- 权限拒绝目录必须出现在覆盖报告中。
- R2/R3 项默认不勾选，R4 无删除动作。
- 精确重复必须经完整内容哈希，且每组保留至少一项。
- 所有卸载候选都能展开查看证据。
- “预计释放”和“实际释放”分开，后者来自卷容量变化。
- 性能目标先在你的真实 Mac 上建立基线，再优化；不要在方案阶段编造“百万文件多少秒”的承诺。

---

## 9. 主要风险与应对

| 风险 | 应对 |
|---|---|
| 没有 Full Disk Access，所谓“全盘”并不完整 | 明确覆盖范围和权限缺口，不显示虚假的 100% |
| 误删共享组件或用户数据 | 关系图、共享阻断、默认不选、废纸篓、执行前复核 |
| APFS/快照导致释放空间不准 | 多口径展示，操作后实测，未知就标未知 |
| `atime` 不可靠 | 与 mtime/birthtime/firstSeen 分开，不把旧等同于垃圾 |
| 云文件被意外下载 | 检测 dataless，关闭隐式 materialization，内容操作另行确认 |
| 规则更新引入误删 | 规则签名、版本、测试夹具、默认不选、可回滚 |
| root helper 扩大攻击面 | 首版不做；以后只做结构化白名单 XPC 动作 |
| AI 幻觉造成删除 | AI 只读元数据和解释，不直接执行删除 |
| GPL/Apache/MIT 混用不合规 | 保存依赖清单与许可证，优先独立实现；分发前做许可证审查 |
| 索引自身越来越大 | 限制历史快照、压缩旧记录、提供数据库大小和清空历史入口 |

---

## 10. 推荐的最终 MVP 范围

为了尽快做出真正可用的个人版本，第一版只做以下组合：

1. **全量只读扫描**：Home + Applications + 选定卷，权限透明。
2. **空间地图**：目录树、Treemap、大文件、目录增长排行。
3. **近期新增**：基线快照、创建/修改/首次发现分列。
4. **缓存与开发文件**：少量经过测试的白名单规则。
5. **安全清理**：预览清单、废纸篓、撤销、实际释放统计。
6. **应用卸载基础版**：Bundle ID + Team ID + 容器元数据 + 标准目录，弱证据不推荐。
7. **残留基础版**：优先使用废纸篓删除事件和历史身份，不做激进的全盘模糊匹配。
8. **精确重复文件**：完整哈希、硬链接过滤、保留项。

暂缓：内存清理、相似照片、启动项独立管理、系统扩展、root 系统清理、云 AI 自动判断。

这条路线融合了 Nektony 的套件能力、CleanDiskGo 的分类体验、柠檬的归属和规则机制，同时把竞争产品通常不透明的“为什么能删”变成 SpaseGuard 的核心差异。

---

## 11. 资料与可复核来源

### 样本与官方资料

- Nektony 样本下载：<https://download.nektony.com/download/mac-cleaner-pro/dmg/mac-cleaner-pro.dmg?nk=F3.dir.en.1.af4a6180e1dd499b>
- CleanDiskGo 中文官网：<https://cleandiskgo.com/zh>
- CleanDiskGo 卸载器：<https://cleandiskgo.com/zh/features/mac-app-uninstaller>
- CleanDiskGo 缓存清理：<https://cleandiskgo.com/zh/features/mac-cache-cleaner>
- CleanDiskGo 大文件：<https://cleandiskgo.com/zh/features/mac-large-file-finder>
- CleanDiskGo 支持：<https://cleandiskgo.com/zh/support>
- 腾讯柠檬官方更新接口：<https://lemon.guanjia.qq.com/latest/package?version=newTag>
- MacPaw CleanMyMac 官方功能：<https://macpaw.com/cleanmymac>

### 开源代码

- 腾讯柠檬：<https://github.com/Tencent/lemon-cleaner>
- 柠檬分析提交：<https://github.com/Tencent/lemon-cleaner/commit/2ed3d0444719c974ed9599dc78de095322cb60a8>
- Pearcleaner：<https://github.com/alienator88/Pearcleaner>
- Pearcleaner 分析提交：<https://github.com/alienator88/Pearcleaner/commit/7724df7111bff82ae243301cf701992ef05ecf19>
- Czkawka：<https://github.com/qarmin/czkawka>
- Czkawka 分析提交：<https://github.com/qarmin/czkawka/commit/9945e3521593e5c17247062942906aa0cc04b60e>
- GrandPerspective 官方与源码入口：<https://grandperspectiv.sourceforge.net/>
- Radare2：<https://github.com/radareorg/radare2>

### Apple 技术资料

- URLResourceKey 与文件/卷元数据：<https://developer.apple.com/documentation/foundation/urlresourcekey>
- 重要用途可用容量：<https://developer.apple.com/documentation/foundation/urlresourcekey/volumeavailablecapacityforimportantusagekey>
- TN3150：dataless 文件与避免隐式 materialization：<https://developer.apple.com/documentation/technotes/tn3150-getting-ready-for-data-less-files.md>
- File System Events：<https://developer.apple.com/documentation/coreservices/file_system_events>

---

## 附录 A：首批建议手工验证的目录规则

| 类别 | 位置示例 | 默认风险 | 说明 |
|---|---|---|---|
| 普通应用缓存 | `~/Library/Caches/<明确 Bundle ID>` | R1 | 先确认应用已退出；不排除其中含会话数据的特殊情况 |
| 应用日志 | `~/Library/Logs/<明确应用>` | R1/R2 | 可保留最近若干天，便于排错 |
| 崩溃报告 | `~/Library/Logs/DiagnosticReports` | R2 | 对开发调试有价值，不默认全删 |
| Xcode DerivedData | `~/Library/Developer/Xcode/DerivedData` | R1 | 可再生，但重建耗时 |
| Xcode Archives | `~/Library/Developer/Xcode/Archives` | R3 | 发布和符号档案，不当缓存 |
| iOS DeviceSupport | `~/Library/Developer/Xcode/iOS DeviceSupport` | R2 | 可重新生成/下载，但耗时且可能用于调试 |
| 模拟器设备 | `~/Library/Developer/CoreSimulator/Devices` | R3 | 含应用数据，优先使用 simctl/官方管理 |
| 安装包 | `~/Downloads/*.dmg`、`*.pkg` | R2 | 只按用户判断，安装包本身不是垃圾 |
| 用户文档/代码/媒体 | 任意目录 | R0 | 只展示，不做自动清理推荐 |
| 聊天数据库/Cookies/Keychain | 应用数据目录 | R4 | 默认禁止 |
| 系统卷和 SIP 位置 | `/System` 等 | R4 | 只读说明，不提供删除 |

## 附录 B：建议的第一条用户故事

> 当我看到磁盘只剩 10 GB 时，我打开 SpaseGuard，不必先点“清理”。我能看到过去 7 天哪个目录增长最快、最大的 100 个文件是什么、哪些是缓存、哪些属于我的文档、哪些属于已经删除的应用。我点击任意项目都能看到证据和影响；确认后项目先进入废纸篓，操作失败会说明原因，完成后告诉我实际释放了多少空间，并能恢复。
