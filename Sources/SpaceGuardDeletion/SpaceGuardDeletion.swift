import SpaceGuardCore
import SpaceGuardStorage

/// SpaceGuard 事务式安全删除模块：R0–R4 门禁、lstat TOCTOU 复核、废纸篓移入与冲突安全撤销。
public enum SpaceGuardDeletionModule {
    /// 模块基线版本号
    public static let version = "0.1.0"
}
