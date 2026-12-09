import XCTest
@testable import SpaceGuardXPC

/// 默认关闭、安装态、权限状态机与签名身份格式校验测试。
final class XPCConfigurationAndPermissionTests: XCTestCase {
    func testDefaultConfigurationIsDisabledAndNotInstalled() async {
        let config = XPCFeatureConfiguration.disabledDefault
        XCTAssertFalse(config.isEnabled)
        XCTAssertEqual(config.installationState, .notInstalled)

        let client = ReadOnlyXPCClient(clientIdentity: XPCTestFixtures.validIdentity)
        let availability = await client.evaluateAvailability()
        XCTAssertEqual(availability, .degraded(reason: .featureDisabled))

        let statusResult = await client.queryHelperStatus()
        XCTAssertEqual(statusResult, .failure(.featureDisabled))

        let snapshotsResult = await client.listLocalAPFSSnapshots()
        XCTAssertEqual(snapshotsResult, .failure(.featureDisabled))
    }

    func testInstallationStatesDegradeGracefully() async {
        let cases: [(XPCInstallationState, ReadOnlyXPCError)] = [
            (.notInstalled, .helperNotInstalled),
            (.installedDisabled, .helperDisabledInSystem),
            (.requiresApproval, .helperRequiresApproval)
        ]

        for (state, expectedError) in cases {
            let client = XPCTestFixtures.makeLoopbackClient(
                configuration: XPCTestFixtures.makeEnabledConfiguration(installationState: state)
            )
            let availability = await client.evaluateAvailability()
            XCTAssertEqual(availability, .degraded(reason: expectedError))
            let result = await client.queryHelperStatus()
            XCTAssertEqual(result, .failure(expectedError))
        }
    }

    func testPermissionStatesAndRevocationBlocksSilentRegrant() async {
        let store = InMemoryXPCPermissionStore()
        let initial = await store.currentState()
        XCTAssertEqual(initial, .notDetermined)

        // 撤销后立即变为 .revoked，且普通 grant() 不可免确认恢复
        let revoked = await store.revoke()
        XCTAssertEqual(revoked, .revoked)

        let silentRegrant = await store.grant(reauthorizeAfterRevocation: false)
        XCTAssertEqual(silentRegrant, .revoked)

        let deniedAfterRevoke = await store.deny()
        XCTAssertEqual(deniedAfterRevoke, .revoked)

        // 仅当用户显式重新确认授权时方可恢复为 .granted
        let explicitRegrant = await store.grant(reauthorizeAfterRevocation: true)
        XCTAssertEqual(explicitRegrant, .granted)
    }

    func testRevokingPermissionOnClientImmediatelyRejectsSubsequentRequests() async {
        let client = XPCTestFixtures.makeLoopbackClient(permissionState: .granted)

        let initialAvailability = await client.evaluateAvailability()
        XCTAssertEqual(initialAvailability, .available)

        let revokedState = await client.revokePermission()
        XCTAssertEqual(revokedState, .revoked)

        let afterRevokeAvailability = await client.evaluateAvailability()
        XCTAssertEqual(afterRevokeAvailability, .degraded(reason: .permissionRevoked))

        let result = await client.listLocalAPFSSnapshots()
        XCTAssertEqual(result, .failure(.permissionRevoked))
    }

    func testClientIdentityRejectsEmptyWhitespaceAndPlaceholderValues() {
        let invalidIdentities = [
            XPCClientIdentity(teamID: "", bundleID: "com.lorwy.SpaceGuard", designatedRequirementDigest: "9f86d081884c7d65"),
            XPCClientIdentity(teamID: "   ", bundleID: "com.lorwy.SpaceGuard", designatedRequirementDigest: "9f86d081884c7d65"),
            XPCClientIdentity(teamID: "AB12CD34EF", bundleID: "placeholder", designatedRequirementDigest: "9f86d081884c7d65"),
            XPCClientIdentity(teamID: "0000000000", bundleID: "com.lorwy.SpaceGuard", designatedRequirementDigest: "9f86d081884c7d65"),
            XPCClientIdentity(teamID: "AB12CD34EF", bundleID: "com.example.placeholder", designatedRequirementDigest: "9f86d081884c7d65"),
            XPCClientIdentity(teamID: "AB12CD34EF", bundleID: "com.lorwy.SpaceGuard", designatedRequirementDigest: "unknown"),
            XPCClientIdentity(teamID: "AB12CD34EF", bundleID: "com/lorwy/SpaceGuard", designatedRequirementDigest: "9f86d081884c7d65")
        ]

        for identity in invalidIdentities {
            XCTAssertFalse(identity.isValidFormat(), "应拒绝非法或占位符身份：\(identity)")
        }
        XCTAssertTrue(XPCTestFixtures.validIdentity.isValidFormat())
    }
}
