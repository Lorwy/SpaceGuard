import Foundation
@testable import SpaceGuardApp
import Testing

@Suite
struct SelectedAppRuleCacheDetailsTests {
    @Test func keepsOnlyCurrentExtraPathsAndDescribesSignedEvidenceInBothLanguages() throws {
        let date = Date(timeIntervalSince1970: 2_000_000_000)
        let standard = "/fixture/Library/Caches/test.sg.app"
        let render = standard + ".Render"
        func row(_ path: String, offset: Double) -> SelectedAppRuleCacheVerifier.Row {
            .init(path: path, ruleID: "app-cache-discovery.test", source: .ota,
                  packVersion: "2.0-test", expiresAt: date.addingTimeInterval(offset))
        }
        let usable = SelectedAppRuleCacheDetails.visibleRows(
            [row(standard, offset: 100), row(render, offset: 0),
             row(render, offset: 100), row(render, offset: 200)],
            cache: .unverified(path: standard), now: date
        )
        #expect(usable.map(\.path) == [render])
        let selected = try #require(usable.first)
        for english in [true, false] {
            let label = SelectedAppRuleCacheDetails.evidenceLabel(selected, isEnglish: english)
            #expect(label.contains("app-cache-discovery.test"))
            #expect(label.contains("2.0-test"))
            #expect(label.hasPrefix(english ? "Signed rule:" : "签名规则："))
        }
        #expect(SelectedAppRuleCacheDetails.visibleRows(
            usable, cache: .unverified(path: standard), now: date.addingTimeInterval(100)
        ).isEmpty)
    }
}
