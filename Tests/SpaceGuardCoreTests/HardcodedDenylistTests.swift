import XCTest
@testable import SpaceGuardCore

/// 硬编码 Denylist 路径规范化与安全阻断测试。
final class HardcodedDenylistTests: XCTestCase {
    private let denylist = HardcodedDenylist(homeDirectory: "/Users/alice")

    func testNormalizePathHandlesTraversalSlashesTildeAndUnicode() {
        XCTAssertEqual(denylist.normalizePath("/"), "/")
        XCTAssertEqual(denylist.normalizePath("///"), "/")
        XCTAssertEqual(denylist.normalizePath("/../../.."), "/")
        XCTAssertEqual(denylist.normalizePath("/Users//alice/./Downloads/../Caches/"), "/Users/alice/Caches")
        XCTAssertEqual(denylist.normalizePath("~"), "/Users/alice")
        XCTAssertEqual(denylist.normalizePath("~/.ssh/"), "/Users/alice/.ssh")
        XCTAssertEqual(denylist.normalizePath("~/Library/Caches//App/"), "/Users/alice/Library/Caches/App")

        // Unicode NFD 应被规范化为 NFC
        let nfdPath = "/Users/alice/Cafe\u{0301}"
        let nfcPath = "/Users/alice/Caf\u{00E9}"
        XCTAssertEqual(denylist.normalizePath(nfdPath), nfcPath)
    }

    func testFailClosedRejectsMalformedPaths() {
        let invalidInputs = ["", "   ", "\t\n", "/Users/alice\0/.ssh", "relative/path", "~root/.ssh"]
        for path in invalidInputs {
            XCTAssertNil(denylist.normalizePath(path), "预期非法路径被拒绝: \(path)")
            XCTAssertTrue(denylist.isBlocked(path: path), "预期非法路径 Fail-Closed 阻断: \(path)")
            XCTAssertThrowsError(try denylist.validateDeletable(path: path)) { error in
                guard case .invalidPath = error as? SpaceGuardError else {
                    XCTFail("预期抛出 invalidPath，实际为: \(error)")
                    return
                }
            }
        }
    }

    func testExactProtectedRootsBlockRootButAllowValidChildren() {
        let exactBlocked = [
            "/",
            "~",
            "~/",
            "/Users",
            "/users/",
            "/Library",
            "~/Library",
            "/Applications",
            "~/Applications",
            "~/.codex",
            "~/.claude",
            "~/.gemini"
        ]
        for path in exactBlocked {
            XCTAssertTrue(denylist.isBlocked(path: path), "预期精确根路径被阻断: \(path)")
            XCTAssertThrowsError(try denylist.validateDeletable(path: path))
        }

        let allowedChildren = [
            "/Users/alice/Downloads/temp.dmg",
            "/Library/Caches/com.example.cache",
            "~/Library/Caches/com.example.cache",
            "/Applications/OldApp.app",
            "~/Applications/TestApp.app",
            "~/.codex/tmp/session.log",
            "~/.claude/statsig/cache.json",
            "~/.gemini/tmp/scratch.txt"
        ]
        for path in allowedChildren {
            XCTAssertFalse(denylist.isBlocked(path: path), "预期合法子目录不被误伤: \(path)")
            XCTAssertNoThrow(try denylist.validateDeletable(path: path))
        }
    }

    func testSubtreeRulesBlockDescendantsCaseInsensitivelyAndRespectSegmentBoundaries() {
        let blockedPaths = [
            "/System",
            "/system/Library/CoreServices",
            "/Users/alice/../../usr/bin/swift",
            "/usr/local/bin",
            "/bin/zsh",
            "/sbin/mount",
            "/dev/null",
            "/etc/hosts",
            "/private/etc/hosts",
            "/var/db/dslocal",
            "/private/var/db/uuidtext",
            "~/.SSH/id_rsa",
            "~/.gnupg/private-keys-v1.d/key",
            "~/.aws/credentials",
            "~/.kube/config",
            "~/Library/Keychains/login.keychain-db",
            "/Library/Keychains/System.keychain",
            "~/.codex/config.toml",
            "~/.codex/auth.json",
            "~/.claude/projects/repo/transcript.jsonl",
            "~/.claude/settings.json",
            "~/.claude.json"
        ]
        for path in blockedPaths {
            XCTAssertTrue(denylist.isBlocked(path: path), "预期受保护子树被阻断: \(path)")
            XCTAssertThrowsError(try denylist.validateDeletable(path: path)) { error in
                guard case .denylistBlocked = error as? SpaceGuardError else {
                    XCTFail("预期抛出 denylistBlocked，实际为: \(error)")
                    return
                }
            }
        }

        // `/usr` 不应误伤 `/Users/...` 或 `/usr2/...`
        XCTAssertFalse(denylist.isBlocked(path: "/Users/alice/Documents/draft.txt"))
        XCTAssertFalse(denylist.isBlocked(path: "/usr2/custom/cache"))
    }

    func testWeChatContainerProtectsMessageAndAllowsCaches() {
        let weChatMessage = "/Users/alice/Library/Containers/com.tencent.xinWeChat/Data/Library/Application Support/com.tencent.xinWeChat/2.0b4.0.9/hash123/Message"
        let weChatMessageDB = weChatMessage + "/msg_0.db"
        let weChatMixedCase = "/Users/alice/Library/Containers/COM.TENCENT.XINWECHAT/Data/MESSAGE/Attachment"

        XCTAssertTrue(denylist.isBlocked(path: weChatMessage))
        XCTAssertTrue(denylist.isBlocked(path: weChatMessageDB))
        XCTAssertTrue(denylist.isBlocked(path: weChatMixedCase))

        let weChatCaches = "/Users/alice/Library/Containers/com.tencent.xinWeChat/Data/Library/Caches/ImageCache"
        let weChatTemp = "/Users/alice/Library/Containers/com.tencent.xinWeChat/Data/tmp/upload"
        XCTAssertFalse(denylist.isBlocked(path: weChatCaches))
        XCTAssertFalse(denylist.isBlocked(path: weChatTemp))
    }

    func testDirectoryIntersectionBlocksAncestorsAndUnprovenContainersWithoutFalsePositives() {
        // 保护项的祖先目录（整体删除会波及 `/private/etc`、`/private/var/db`、`/var/db`）必须阻断
        let ancestorDirectories = [
            "/private",
            "/var",
            "~/Library/Containers",
            "~/Library/Group Containers",
            "~/Library/Containers/com.tencent.xinWeChat",
            "~/Library/Containers/com.tencent.xinWeChat/Data",
            "~/Library/Containers/com.tencent.xinWeChat/Data/Library/Application Support/com.tencent.xinWeChat/2.0/hash123"
        ]
        for path in ancestorDirectories {
            XCTAssertTrue(denylist.isBlocked(path: path, isDirectory: true), "预期包含受保护项的目录被阻断: \(path)")
            XCTAssertThrowsError(try denylist.validateDeletable(path: path, isDirectory: true))
        }

        // 合法精确缓存子目录及独立非敏感目录不应被误伤
        let safeDirectories = [
            "/private/tmp/spaceguard-cache",
            "~/Library/Caches/com.example.safe",
            "~/Library/Containers/com.tencent.xinWeChat/Data/Library/Caches",
            "~/Library/Containers/com.tencent.xinWeChat/Data/Library/Caches/ImageCache",
            "~/Library/Containers/com.tencent.xinWeChat/Data/tmp",
            "~/Downloads/build-artifacts"
        ]
        for path in safeDirectories {
            XCTAssertFalse(denylist.isBlocked(path: path, isDirectory: true), "预期合法缓存目录放行: \(path)")
            XCTAssertNoThrow(try denylist.validateDeletable(path: path, isDirectory: true))
        }
    }

    func testInvalidHomeDirectoryFailsClosedForAllChecks() {
        let invalidHomes = ["", "   ", "/Users/a\0b", "relative/home", "/", "///", "/tmp/.."]
        for home in invalidHomes {
            let invalidDenylist = HardcodedDenylist(homeDirectory: home)
            XCTAssertFalse(invalidDenylist.hasValidHomeDirectory, "预期无效 home 配置被拒绝: \(home)")
            XCTAssertNil(invalidDenylist.homeDirectory, "预期无效 home 置为 nil: \(home)")
            XCTAssertNil(invalidDenylist.normalizePath("/tmp/safe-cache"))
            XCTAssertTrue(invalidDenylist.isBlocked(path: "/tmp/safe-cache"))
            XCTAssertNotNil(invalidDenylist.match(path: "/tmp/safe-cache"))
            XCTAssertThrowsError(try invalidDenylist.validateDeletable(path: "/tmp/safe-cache")) { error in
                guard case .invalidPath = error as? SpaceGuardError else {
                    XCTFail("预期无效 home 抛出 invalidPath，实际为: \(error)")
                    return
                }
            }
        }
    }

    func testDualPathSymlinkCheckBlocksTargetInDenylist() {
        let symlinkPath = "/Users/alice/Downloads/innocent-link"
        let resolvedTarget = "/Users/alice/.ssh/id_ed25519"

        XCTAssertFalse(denylist.isBlocked(path: symlinkPath))
        XCTAssertTrue(denylist.isBlocked(path: symlinkPath, resolvedPath: resolvedTarget))
        XCTAssertThrowsError(try denylist.validateDeletable(path: symlinkPath, resolvedPath: resolvedTarget)) { error in
            XCTAssertEqual(
                error as? SpaceGuardError,
                .denylistBlocked(path: "/Users/alice/.ssh/id_ed25519", matchedRule: "~/.ssh")
            )
        }
    }
}
