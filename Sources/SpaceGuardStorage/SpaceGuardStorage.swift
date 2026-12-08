import SpaceGuardCore

/// SpaceGuard 本地持久化模块：基于 SQLite WAL 模式存储全盘事实节点、快照与事务日志。
public enum SpaceGuardStorageModule {
    /// 模块基线版本号
    public static let version = "0.1.0"
}
