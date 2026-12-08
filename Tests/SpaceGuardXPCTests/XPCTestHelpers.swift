import Foundation
@testable import SpaceGuardXPC

/// 仅供单元测试注入的只读数据源替身（不访问真实系统服务、tmutil 或真实目录）。
struct StubReadOnlyXPCDataSource: ReadOnlyXPCDataSource {
    let statusSummary: HelperStatusSummary
    let snapshots: [LocalAPFSSnapshotSummary]

    init(
        statusSummary: HelperStatusSummary = HelperStatusSummary(
            installationState: .installedEnabled,
            helperVersion: "1.0.0"
        ),
        snapshots: [LocalAPFSSnapshotSummary] = [
            LocalAPFSSnapshotSummary(
                snapshotName: "com.apple.TimeMachine.2026-12-08-000100.local",
                volumeName: "Macintosh HD",
                createdAt: Date(timeIntervalSince1970: 1_765_152_060),
                isPurgeable: true
            )
        ]
    ) {
        self.statusSummary = statusSummary
        self.snapshots = snapshots
    }

    func fetchHelperStatus() async -> HelperStatusSummary {
        statusSummary
    }

    func fetchLocalAPFSSnapshots() async -> [LocalAPFSSnapshotSummary] {
        snapshots
    }
}

/// 测试用合法签名身份与客户端构造辅助集合。
enum XPCTestFixtures {
    static let validIdentity = XPCClientIdentity(
        teamID: "AB12CD34EF",
        bundleID: "com.lorwy.SpaceGuard",
        designatedRequirementDigest: "9f86d081884c7d659a2feaa0c55ad015"
    )

    static let untrustedIdentity = XPCClientIdentity(
        teamID: "ZZ99YY88XX",
        bundleID: "com.untrusted.ThirdParty",
        designatedRequirementDigest: "e3b0c44298fc1c149afbf4c8996fb924"
    )

    static func makeEnabledConfiguration(
        installationState: XPCInstallationState = .installedEnabled,
        timeoutSeconds: TimeInterval = 2.0,
        maxResponseCount: Int = 256
    ) -> XPCFeatureConfiguration {
        XPCFeatureConfiguration(
            isEnabled: true,
            installationState: installationState,
            requestTimeoutSeconds: timeoutSeconds,
            maxResponseCount: maxResponseCount
        )
    }

    static func makeLoopbackClient(
        configuration: XPCFeatureConfiguration = makeEnabledConfiguration(),
        clientIdentity: XPCClientIdentity = validIdentity,
        trustedIdentities: Set<XPCClientIdentity> = [validIdentity],
        permissionState: XPCPermissionState = .granted,
        dataSource: any ReadOnlyXPCDataSource = StubReadOnlyXPCDataSource(),
        simulatedDelayNanoseconds: UInt64 = 0,
        simulatedTransportFailure: ReadOnlyXPCError? = nil,
        serverMaxResponseCount: Int = 256
    ) -> ReadOnlyXPCClient {
        let validator = ReadOnlyXPCServerValidator(
            trustedIdentities: trustedIdentities,
            maxResponseCount: serverMaxResponseCount
        )
        let service = ReadOnlyXPCService(validator: validator, dataSource: dataSource)
        let transport = InMemoryLoopbackXPCTransport(
            service: service,
            simulatedDelayNanoseconds: simulatedDelayNanoseconds,
            simulatedTransportFailure: simulatedTransportFailure
        )
        let store = InMemoryXPCPermissionStore(initialState: permissionState)
        return ReadOnlyXPCClient(
            configuration: configuration,
            clientIdentity: clientIdentity,
            permissionStore: store,
            transport: transport
        )
    }
}
