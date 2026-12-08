import XCTest
@testable import SpaceGuardXPC

/// 客户端与服务端双侧校验、故障映射与白名单只读查询端到端测试。
final class ReadOnlyXPCClientAndServiceTests: XCTestCase {
    func testServerValidatorRejectsUnknownOperationsAndUntrustedIdentities() async {
        let validator = ReadOnlyXPCServerValidator(trustedIdentities: [XPCTestFixtures.validIdentity])
        let service = ReadOnlyXPCService(validator: validator, dataSource: StubReadOnlyXPCDataSource())

        let forbiddenOperations = [
            "",
            "delete_file",
            "execute_shell",
            "rm -rf /",
            "../etc/passwd",
            "write_rule"
        ]

        for rawOp in forbiddenOperations {
            let invocation = RawXPCInvocation(
                rawOperationName: rawOp,
                clientIdentity: XPCTestFixtures.validIdentity
            )
            let result = await service.handle(invocation: invocation)
            XCTAssertEqual(result, .failure(.operationNotPermitted))
        }

        let untrustedInvocation = RawXPCInvocation(
            rawOperationName: ReadOnlyXPCOperation.queryHelperStatus.rawValue,
            clientIdentity: XPCTestFixtures.untrustedIdentity
        )
        let untrustedResult = await service.handle(invocation: untrustedInvocation)
        XCTAssertEqual(untrustedResult, .failure(.untrustedClientIdentity))

        let placeholderInvocation = RawXPCInvocation(
            rawOperationName: ReadOnlyXPCOperation.queryHelperStatus.rawValue,
            clientIdentity: XPCClientIdentity(
                teamID: "placeholder",
                bundleID: "com.lorwy.SpaceGuard",
                designatedRequirementDigest: "9f86d081884c7d65"
            )
        )
        let placeholderResult = await service.handle(invocation: placeholderInvocation)
        XCTAssertEqual(placeholderResult, .failure(.invalidClientIdentity))
    }

    func testTimeoutAndTransportFailureMapToFixedLocalizedMessages() async {
        // 模拟请求超时：客户端 0.1s 超时 vs 传输延迟 0.5s
        let timeoutClient = XPCTestFixtures.makeLoopbackClient(
            configuration: XPCTestFixtures.makeEnabledConfiguration(timeoutSeconds: 0.1),
            simulatedDelayNanoseconds: 500_000_000
        )
        let timeoutResult = await timeoutClient.queryHelperStatus()
        XCTAssertEqual(timeoutResult, .failure(.requestTimedOut))
        if case .failure(let error) = timeoutResult {
            XCTAssertEqual(error.localizedMessage, "只读辅助请求超时，已自动降级。")
        }

        // 模拟传输通道不可用
        let transportFailClient = XPCTestFixtures.makeLoopbackClient(
            simulatedTransportFailure: .transportUnavailable
        )
        let transportResult = await transportFailClient.listLocalAPFSSnapshots()
        XCTAssertEqual(transportResult, .failure(.transportUnavailable))
        if case .failure(let error) = transportResult {
            XCTAssertEqual(error.localizedMessage, "只读辅助通信通道不可用，已安全降级。")
        }
    }

    func testResponseLimitExceededIsBlockedOnServer() async {
        let oversizedSnapshots = (0..<5).map { index in
            LocalAPFSSnapshotSummary(
                snapshotName: "snapshot-\(index)",
                volumeName: "Macintosh HD",
                createdAt: Date(timeIntervalSince1970: 1_765_152_000 + TimeInterval(index)),
                isPurgeable: true
            )
        }
        let client = XPCTestFixtures.makeLoopbackClient(
            dataSource: StubReadOnlyXPCDataSource(snapshots: oversizedSnapshots),
            serverMaxResponseCount: 3
        )
        let result = await client.listLocalAPFSSnapshots()
        XCTAssertEqual(result, .failure(.responseLimitExceeded))
    }

    func testWhitelistedReadOnlyQueriesEndToEndSuccess() async {
        let client = XPCTestFixtures.makeLoopbackClient()

        let statusResult = await client.queryHelperStatus()
        switch statusResult {
        case .success(let summary):
            XCTAssertEqual(summary.installationState, .installedEnabled)
            XCTAssertEqual(summary.helperVersion, "1.0.0")
            XCTAssertTrue(summary.isReadOnlyMode)
            XCTAssertEqual(summary.supportedOperations, ReadOnlyXPCOperation.allCases)
        case .failure(let error):
            XCTFail("合法白名单状态查询不应失败：\(error)")
        }

        let snapshotsResult = await client.listLocalAPFSSnapshots()
        switch snapshotsResult {
        case .success(let snapshots):
            XCTAssertEqual(snapshots.count, 1)
            XCTAssertEqual(snapshots.first?.volumeName, "Macintosh HD")
            XCTAssertEqual(snapshots.first?.isPurgeable, true)
        case .failure(let error):
            XCTFail("合法白名单快照列表查询不应失败：\(error)")
        }
    }

    func testHelperUnavailabilityDoesNotBlockSimulatedReadOnlyScanFlow() async {
        let disabledClient = ReadOnlyXPCClient(clientIdentity: XPCTestFixtures.validIdentity)

        // 模拟主应用只读扫盘与本地过滤流程：即使助手不可用，主流程依然正常完成且不抛异常
        let localScannedItems = ["/Users/demo/Library/Caches/AppA", "/Users/demo/Documents/Work"]
        let filteredCacheItems = localScannedItems.filter { $0.contains("/Caches/") }
        let helperAvailability = await disabledClient.evaluateAvailability()

        XCTAssertEqual(filteredCacheItems, ["/Users/demo/Library/Caches/AppA"])
        XCTAssertFalse(helperAvailability.isAvailable)
    }

    func testConfigurationChangeDuringAsyncPermissionReadAbortsBeforeTransportSend() async {
        final class Box: @unchecked Sendable {
            weak var client: ReadOnlyXPCClient?
        }
        let box = Box()

        let service = ReadOnlyXPCService(
            validator: ReadOnlyXPCServerValidator(trustedIdentities: [XPCTestFixtures.validIdentity]),
            dataSource: StubReadOnlyXPCDataSource()
        )
        let transport = RecordingReadOnlyXPCTransport(
            inner: InMemoryLoopbackXPCTransport(service: service)
        )
        let store = ControllableXPCPermissionStore(initialState: .granted) {
            // 模拟在异步读取权限挂起期间，外部并发关闭了全局功能开关。
            if let client = box.client {
                await client.updateConfiguration(.disabledDefault)
            }
        }

        let client = ReadOnlyXPCClient(
            configuration: XPCTestFixtures.makeEnabledConfiguration(),
            clientIdentity: XPCTestFixtures.validIdentity,
            permissionStore: store,
            transport: transport
        )
        box.client = client

        let result = await client.queryHelperStatus()
        XCTAssertEqual(result, .failure(.featureDisabled))

        let sendCount = await transport.sendCount
        XCTAssertEqual(sendCount, 0, "挂起期间配置被禁用后，绝不应继续调用传输层发送请求")
    }

    func testPermissionRevocationDuringTransportSuspensionBlocksResponse() async {
        final class Box: @unchecked Sendable {
            weak var client: ReadOnlyXPCClient?
        }
        let box = Box()

        let service = ReadOnlyXPCService(
            validator: ReadOnlyXPCServerValidator(trustedIdentities: [XPCTestFixtures.validIdentity]),
            dataSource: StubReadOnlyXPCDataSource()
        )
        let transport = RecordingReadOnlyXPCTransport(
            inner: InMemoryLoopbackXPCTransport(service: service)
        ) {
            // 模拟在传输挂起期间，权限被显式撤销。
            if let client = box.client {
                await client.revokePermission()
            }
        }
        let store = InMemoryXPCPermissionStore(initialState: .granted)
        let client = ReadOnlyXPCClient(
            configuration: XPCTestFixtures.makeEnabledConfiguration(),
            clientIdentity: XPCTestFixtures.validIdentity,
            permissionStore: store,
            transport: transport
        )
        box.client = client

        let result = await client.listLocalAPFSSnapshots()
        XCTAssertEqual(result, .failure(.permissionRevoked))
    }
}
