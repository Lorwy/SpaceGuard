import Darwin
import Foundation
import SpaceGuardCore
import SpaceGuardDeletion

/// 仅用于解释当前一次失败。既不申请权限、探测额外路径，也不参与卸载判定。
/// 只保留类型，不把路径、系统错误原文或底层日志带入界面。
enum UninstallAccessDiagnosis: Equatable, Sendable {
    enum ReadScope: Sendable { case applications, cache }
    enum Settings: Equatable, Sendable { case privacyAndSecurity, appManagement }

    case readDenied(ReadScope)
    case readUnverified(ReadScope)
    case installationChanged
    case parentNotWritable
    case readOnlyVolume
    case preflightUnverified
    case trashAccessDenied
    case trashUnconfirmed

    /// 仅在目录枚举或指定缓存读取本身失败时使用。未能确认的路径不推断为权限问题。
    static func readFailure(_ scope: ReadScope, error: any Error) -> Self {
        let ns = error as NSError
        if isAccessDenied(error) || (ns.domain == NSCocoaErrorDomain && ns.code == NSFileReadNoPermissionError) {
            return .readDenied(scope)
        }
        return .readUnverified(scope)
    }

    /// 只使用原始父目录写入与遍历检查返回的 errno，不能传入汇总的 inspect 错误。
    static func parentAccessFailure(errnoCode: Int32) -> Self {
        switch errnoCode {
        case EROFS: .readOnlyVolume
        case EACCES, EPERM: .parentNotWritable
        default: .preflightUnverified
        }
    }

    /// 现有适配器会合并路径、所有者、文件标志等多种拒绝理由，EPERM 本身没有诊断特异性。
    static func preflightFailure(_ error: any Error) -> Self {
        if let error = error as? SpaceGuardError,
           case let .systemCallFailed(operation, _, code) = error, operation == SingleAppTrashAdapter.parentOperation {
            return parentAccessFailure(errnoCode: code)
        }
        if let error = error as? SpaceGuardError, case .toctouMismatch = error { return .installationChanged }
        return .preflightUnverified
    }

    /// 仅使用实际系统废纸篓调用抛出的错误；移动结果仍未知，不自动重试。
    static func trashFailure(_ error: any Error) -> Self {
        let ns = error as NSError
        if isAccessDenied(error) || (ns.domain == NSCocoaErrorDomain && ns.code == NSFileWriteNoPermissionError) {
            return .trashAccessDenied
        }
        return .trashUnconfirmed
    }

    private static func isAccessDenied(_ error: any Error) -> Bool {
        if let error = error as? SpaceGuardError {
            switch error {
            case .permissionDenied(_, let code), .systemCallFailed(_, _, let code):
                return code == EACCES || code == EPERM
            default: return false
            }
        }
        let ns = error as NSError
        return ns.domain == NSPOSIXErrorDomain && (ns.code == Int(EACCES) || ns.code == Int(EPERM))
    }

    /// 设置入口只提供检查方向，不能据此宣称某项系统授权缺失，更不能自动触发授权。
    var settings: Settings? {
        switch self {
        case .readDenied: .privacyAndSecurity
        case .trashAccessDenied: .appManagement
        default: nil
        }
    }

    func message(isEnglish: Bool) -> String {
        switch self {
        case .readDenied(.applications):
            isEnglish
                ? "Access to an applications folder was denied. The list may be incomplete. Check Privacy & Security, then return to refresh the list."
                : "应用目录读取受限，列表可能不完整。请检查「隐私与安全性」，返回后将重新检查列表。"
        case .readDenied(.cache):
            isEnglish
                ? "Cache access was denied. Check Privacy & Security, then return for a read-only check. Reading a cache does not authorize its removal."
                : "缓存目录读取受限。请检查「隐私与安全性」，返回后仅重新读取。允许读取不等于允许清理。"
        case .readUnverified(.applications):
            isEnglish
                ? "Could not verify the applications folder. Some apps may be missing from the list."
                : "无法核实应用目录，列表可能缺少部分应用。"
        case .readUnverified(.cache):
            isEnglish
                ? "Could not verify the cache location. Its presence is unknown."
                : "无法核实缓存位置，是否存在未知。"
        case .installationChanged:
            isEnglish
                ? "The app or its location changed. Refresh the list and select the app again."
                : "应用或其所在位置已变化。请刷新列表并重新选择。"
        case .parentNotWritable:
            isEnglish
                ? "The containing folder does not allow the required write or traversal access. Check its permissions."
                : "所在目录不允许写入或进入。请检查该目录的访问权限。"
        case .readOnlyVolume:
            isEnglish ? "The app is on a read-only volume." : "应用所在卷为只读。"
        case .preflightUnverified:
            isEnglish
                ? "The app did not pass the uninstall checks. Refresh the list and verify the selected copy."
                : "应用未通过卸载检查。请刷新列表并核对所选副本。"
        case .trashAccessDenied:
            isEnglish
                ? "The system denied access during the move. Check the original location and Trash first, then review Privacy & Security → App Management. The move will not be retried automatically."
                : "移入废纸篓时系统拒绝访问。请先核对原位置和废纸篓，再检查「隐私与安全性 → App 管理」。不会自动重试。"
        case .trashUnconfirmed:
            isEnglish
                ? "The move could not be confirmed. Check the original location and Trash. The move will not be retried automatically."
                : "无法确认移动结果，请核对原位置和废纸篓。不会自动重试。"
        }
    }
}
