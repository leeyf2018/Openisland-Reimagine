import Foundation
import Testing
@testable import OpenIslandCore

struct WorkBuddyUsageTests {
    @Test
    func workBuddyUsageRoundTripsWholePointsWithoutResetWindow() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let url = directory.appendingPathComponent("workbuddy-usage.json")
        defer { try? FileManager.default.removeItem(at: directory) }

        let snapshot = WorkBuddyUsageSnapshot(
            source: "workbuddy-account-menu",
            capturedAt: Date(timeIntervalSince1970: 1_788_000_000),
            pointsRemaining: 6_200
        )

        try WorkBuddyUsageLoader.write(snapshot, to: url)
        let loaded = try WorkBuddyUsageLoader.load(from: url)

        #expect(loaded == snapshot)
        #expect(loaded?.pointsRemaining == 6_200)
    }

    @Test
    func workBuddyUsageClampsInvalidNegativeBalance() {
        let snapshot = WorkBuddyUsageSnapshot(
            source: "fixture",
            pointsRemaining: -1
        )

        #expect(snapshot.pointsRemaining == 0)
    }

    @Test
    func workBuddyUsageFreshnessRespectsMaxAge() {
        let now = Date(timeIntervalSince1970: 1_788_003_600)
        let fresh = WorkBuddyUsageSnapshot(
            source: "fixture",
            capturedAt: now.addingTimeInterval(-600),
            pointsRemaining: 5_553
        )
        let stale = WorkBuddyUsageSnapshot(
            source: "fixture",
            capturedAt: now.addingTimeInterval(-3_601),
            pointsRemaining: 6_900
        )

        #expect(fresh.isFresh(now: now, maxAge: 3_600) == true)
        #expect(stale.isFresh(now: now, maxAge: 3_600) == false)
    }

    @Test
    func workBuddyUsageParsesChineseAndEnglishAccessibilityLabels() {
        #expect(WorkBuddyUsageParser.pointsBalance(from: "积分余额 刷新 6,200") == 6_200)
        #expect(WorkBuddyUsageParser.pointsBalance(from: "积分余额 刷新 6,291.18") == 6_291)
        #expect(WorkBuddyUsageParser.pointsBalance(from: "积分余额 5,553.03 15秒后可刷新 购买积分") == 5_553)
        #expect(WorkBuddyUsageParser.pointsBalance(from: "Credits balance Refresh 12,345") == 12_345)
        #expect(WorkBuddyUsageParser.pointsBalance(from: "Credits Balance 5,553.03 Refresh available in 12s") == 5_553)
        #expect(WorkBuddyUsageParser.pointsBalance(from: "5,553.03 总剩余积分") == 5_553)
        #expect(WorkBuddyUsageParser.pointsBalance(from: "去邀约 最高得 650 积分/人") == nil)
    }

    @Test
    func workBuddyUsageParsesSplitSiblingAccessibilityNodes() {
        let popoverTexts = [
            "套餐",
            "体验版",
            "升级套餐",
            "积分余额",
            "5,553.03",
            "购买积分",
        ]
        #expect(WorkBuddyUsageParser.pointsBalance(from: popoverTexts) == 5_553)

        let settingsTexts = [
            "套餐与积分",
            "5,553.03",
            "总剩余积分",
            "购买积分",
        ]
        #expect(WorkBuddyUsageParser.pointsBalance(from: settingsTexts) == 5_553)

        let englishSettingsTexts = [
            "Plan & Credits",
            "5,553.03",
            "Total Remaining Credits",
        ]
        #expect(WorkBuddyUsageParser.pointsBalance(from: englishSettingsTexts) == 5_553)
    }
}
