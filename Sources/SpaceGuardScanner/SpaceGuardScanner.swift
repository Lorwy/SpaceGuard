import SpaceGuardCore
import SpaceGuardStorage

/// SpaceGuard 全盘只读扫盘模块：负责 APFS 物理块统计、硬链接去重与 TN3150 云文件防实体化。
public enum SpaceGuardScannerModule {
    /// 模块基线版本号
    public static let version = "0.1.0"
}
