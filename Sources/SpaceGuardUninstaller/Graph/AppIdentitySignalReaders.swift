import Foundation
import SpaceGuardCore
import SpaceGuardStorage

// MARK: - 信号读取器注入协议（真实磁盘与签名读取须通过 VerifiedSignalRoot 锚定边界访问）

/// 信号 1 读取器协议：解析 `.app/Contents/Info.plist`。
public protocol BundleInfoReading: Sendable {
    /// 读取指定 `.app` 路径下的 `Info.plist` 元数据。
    func readBundleInfo(atAppURL appURL: URL) throws -> AppBundleInfoSignal
}

/// 信号 2 读取器协议：查询 `.app` 静态代码签名与 Entitlements。
public protocol CodeSignatureReading: Sendable {
    /// 只读查询指定 `.app` 的静态代码签名信息（绝不执行应用）。
    func readCodeSignature(atAppURL appURL: URL) -> AppCodeSignatureSignal
}

/// 信号 3 读取器协议：解析沙盒容器 `.com.apple.containermanagerd.metadata.plist`。
public protocol SandboxContainerReading: Sendable {
    /// 读取指定容器目录下的 `.com.apple.containermanagerd.metadata.plist`。
    func readContainerMetadata(atContainerURL containerURL: URL) throws -> SandboxContainerSignal
}

/// 信号 4 读取结果：保留成功解析的收据与部分读取失败记录（绝不默默忽略失败）。
public struct PackageReceiptBatchResult: Sendable, Equatable {
    /// 成功解析的收据信号
    public let receipts: [PackageReceiptSignal]
    /// 解析过程中发生的部分读取失败记录
    public let readFailures: [SignalReadFailure]

    /// 创建收据批量读取结果。
    public init(receipts: [PackageReceiptSignal], readFailures: [SignalReadFailure] = []) {
        self.receipts = receipts
        self.readFailures = readFailures
    }
}

/// 信号 4 读取器协议：解析安装包收据 `.plist`。
public protocol PackageReceiptReading: Sendable {
    /// 读取单个收据 `.plist` 文件。
    func readReceipt(atURL receiptURL: URL) throws -> PackageReceiptSignal

    /// 读取指定收据目录下全部 `.plist` 收据文件，并显式返回所有部分读取失败记录。
    func readReceipts(fromDirectoryURL directoryURL: URL) throws -> PackageReceiptBatchResult
}

/// 单个应用副本多信号采集结果：保留已采集记录与部分信号读取失败/未验证根证据。
public struct AppRecordCollectionResult: Sendable, Equatable {
    /// 采集到的独立应用安装副本记录
    public let record: InstalledAppRecord
    /// 采集关联容器或收据期间发生的部分读取失败
    public let readFailures: [SignalReadFailure]
    /// 未能通过校验或读取失败的容器/目录路径列表
    public let unverifiedRoots: [String]

    /// 创建应用副本采集结果。
    public init(
        record: InstalledAppRecord,
        readFailures: [SignalReadFailure] = [],
        unverifiedRoots: [String] = []
    ) {
        self.record = record
        self.readFailures = readFailures
        self.unverifiedRoots = unverifiedRoots
    }
}

// MARK: - 纯注入信号采集器

/// 基于注入读取协议的多信号应用身份采集器（所有本地磁盘读取均通过 `VerifiedSignalRoot` 锚定或测试注入完成）。
public struct AppIdentitySignalCollector: Sendable {
    private let bundleInfoReader: any BundleInfoReading
    private let codeSignatureReader: any CodeSignatureReading
    private let containerReader: any SandboxContainerReading
    private let receiptReader: any PackageReceiptReading

    /// 使用注入的 4 类信号读取器创建多信号应用身份采集器。
    public init(
        bundleInfoReader: any BundleInfoReading,
        codeSignatureReader: any CodeSignatureReading,
        containerReader: any SandboxContainerReading,
        receiptReader: any PackageReceiptReading
    ) {
        self.bundleInfoReader = bundleInfoReader
        self.codeSignatureReader = codeSignatureReader
        self.containerReader = containerReader
        self.receiptReader = receiptReader
    }

    /// 通过注入读取器收集单个应用的完整身份记录，保留部分容器读取失败与未验证根信息。
    /// - Parameters:
    ///   - installation: 已由上游可信扫描器观测到的底层 `(volumeID, fileID)`（拒绝零身份）。
    ///   - appURL: 应用捆绑包路径。
    ///   - candidateContainerURLs: 候选容器目录 URL 列表。
    ///   - receipts: 已加载的收据信号列表。
    ///   - observedAt: 观测时间戳。
    public func collectAppRecord(
        installation: FileIdentity,
        atAppURL appURL: URL,
        candidateContainerURLs: [URL] = [],
        receipts: [PackageReceiptSignal] = [],
        observedAt: Date = Date()
    ) throws -> AppRecordCollectionResult {
        let normalizedAppPath = InstalledAppRecord.normalizeLexicalAbsolutePath(appURL.path) ?? appURL.path
        let bundleInfo = try bundleInfoReader.readBundleInfo(atAppURL: appURL)
        let codeSignature = codeSignatureReader.readCodeSignature(atAppURL: appURL)

        var matchedContainers: [SandboxContainerSignal] = []
        var readFailures: [SignalReadFailure] = []
        var unverifiedRoots: [String] = []

        for containerURL in candidateContainerURLs {
            do {
                let container = try containerReader.readContainerMetadata(atContainerURL: containerURL)
                if container.metadataIdentifier == bundleInfo.bundleID
                    || codeSignature.applicationGroups.contains(container.metadataIdentifier) {
                    matchedContainers.append(container)
                }
            } catch {
                readFailures.append(
                    SignalReadFailure(
                        path: containerURL.path,
                        kind: .sandboxContainer,
                        reason: error.localizedDescription
                    )
                )
                unverifiedRoots.append(containerURL.path)
            }
        }

        let matchedReceipts = receipts.filter { receipt in
            receipt.packageID == bundleInfo.bundleID
                || receipt.ownedPaths.contains(where: { $0 == normalizedAppPath || $0.hasPrefix(normalizedAppPath + "/") })
        }

        let record = try InstalledAppRecord(
            installation: installation,
            bundlePath: normalizedAppPath,
            bundleInfo: bundleInfo,
            codeSignature: codeSignature,
            containers: matchedContainers,
            packageReceipts: matchedReceipts,
            observedAt: observedAt
        )
        return AppRecordCollectionResult(
            record: record,
            readFailures: readFailures,
            unverifiedRoots: unverifiedRoots
        )
    }

    /// 通过注入的收据读取器加载收据列表及部分读取失败记录。
    public func loadReceipts(fromDirectoryURL directoryURL: URL) throws -> PackageReceiptBatchResult {
        try receiptReader.readReceipts(fromDirectoryURL: directoryURL)
    }

    /// 在受 `VerifiedSignalRoot` 锚定的扫描根内，自动采集 `.app` 的真实 `(volumeID, fileID)` 身份并融合多信号记录。
    public func collectScopedAppRecord(
        in root: VerifiedSignalRoot,
        atAppURL appURL: URL,
        candidateContainerURLs: [URL] = [],
        receipts: [PackageReceiptSignal] = [],
        observedAt: Date = Date()
    ) throws -> AppRecordCollectionResult {
        let installation = try root.inspectDirectoryIdentity(at: appURL)
        let canonicalAppPath = try root.resolveRelativeComponents(for: appURL).canonicalTargetPath
        return try collectAppRecord(
            installation: installation,
            atAppURL: URL(fileURLWithPath: canonicalAppPath, isDirectory: true),
            candidateContainerURLs: candidateContainerURLs,
            receipts: receipts,
            observedAt: observedAt
        )
    }
}
