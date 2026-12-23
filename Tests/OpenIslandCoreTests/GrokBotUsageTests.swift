import Foundation
import Testing
@testable import OpenIslandCore

struct GrokBotUsageTests {
    private static let midPeriodNow = isoDate("2026-09-06T08:00:00.000Z")!

    @Test
    func parseReadsGrokChatSliceFromLiveCreditsPayload() throws {
        let snapshot = try GrokBotUsageLoader.parse(
            data: creditsJSON(
                overall: 67,
                products: [
                    ("GrokBuild", 52),
                    ("GrokImagine", 14),
                    ("GrokChat", 1),
                ]
            ),
            source: "test",
            capturedAt: Self.midPeriodNow
        )

        #expect(snapshot?.roundedUsedPercentage == 1)
        #expect(snapshot?.product == "GrokChat")
        #expect(snapshot?.overallUsedPercentage == 67)
        #expect(snapshot?.windowLabel == "7d")
        #expect(snapshot?.resetsAt == isoDate("2026-09-09T15:11:55.430921Z"))
        #expect(snapshot?.subscriptionTier == "SuperGrok")
        #expect(snapshot?.isSandMeter == false)
    }

    @Test
    func parseSandReadsFractionalGrokBotWeeklyPercent() throws {
        let json = """
        {"currentPeriodStart":"2026-09-05T18:22:04.315Z","nextResetTimestampUtc":"2026-09-11T11:10:57.236Z","usagePercent":7.934295,"hasAvailableUsage":true,"hasNonZeroIncludedLimit":true,"includedUsageSuperGrokPlan":"supergrok","grokPlanLabel":"SuperGrok"}
        """.data(using: .utf8)!

        let snapshot = try GrokBotUsageLoader.parseSand(
            data: json,
            capturedAt: Self.midPeriodNow
        )

        #expect(snapshot?.roundedUsedPercentage == 8)
        #expect(snapshot?.product == "GrokBot")
        #expect(snapshot?.isSandMeter == true)
        #expect(snapshot?.subscriptionTier == "SuperGrok")
        #expect(snapshot?.resetsAt == isoDate("2026-09-11T11:10:57.236Z"))
        #expect(snapshot?.periodStart == isoDate("2026-09-05T18:22:04.315Z"))
        #expect(snapshot?.source.contains("GetSandUsageStatus") == true)
    }

    @Test
    func parseSandReturnsNilWhenBotAllowanceIsZero() throws {
        let json = """
        {"usagePercent":0,"hasNonZeroIncludedLimit":false,"nextResetTimestampUtc":"2026-09-11T11:10:57.236Z"}
        """.data(using: .utf8)!

        let snapshot = try GrokBotUsageLoader.parseSand(data: json, capturedAt: Self.midPeriodNow)
        #expect(snapshot == nil)
    }

    @Test
    func isChatProductNameDoesNotTreatGrokBotAsChat() {
        #expect(GrokBotUsageLoader.isChatProductName("GrokBot") == false)
        #expect(GrokBotUsageLoader.isSandProductName("GrokBot") == true)
        #expect(GrokBotUsageLoader.isSandProductName("GrokChat") == false)
    }

    @Test
    func parseAcceptsProductGrokChatAliasAndIgnoresGrokBotInCreditsPayload() throws {
        let chat = try GrokBotUsageLoader.parse(
            data: creditsJSON(products: [("PRODUCT_GROK_CHAT", 3)]),
            source: "test",
            capturedAt: Self.midPeriodNow
        )
        #expect(chat?.roundedUsedPercentage == 3)

        let botRow = try GrokBotUsageLoader.parse(
            data: creditsJSON(products: [("GrokBot", 8)]),
            source: "test",
            capturedAt: Self.midPeriodNow
        )
        #expect(botRow?.roundedUsedPercentage == 0)
        #expect(botRow?.product == "GrokChat")
        #expect(GrokBotUsageLoader.isChatProductName("GrokBuild") == false)
        #expect(GrokBotUsageLoader.isChatProductName("GrokImagine") == false)
        #expect(GrokBotUsageLoader.isChatProductName("GrokBot") == false)
    }

    @Test
    func parseTreatsMissingChatRowAsZeroWhenProductUsageExists() throws {
        let snapshot = try GrokBotUsageLoader.parse(
            data: creditsJSON(products: [("GrokBuild", 52), ("GrokImagine", 14)]),
            source: "test",
            capturedAt: Self.midPeriodNow
        )

        #expect(snapshot?.roundedUsedPercentage == 0)
        #expect(snapshot?.product == "GrokChat")
    }

    @Test
    func parseReturnsNilWithoutProductUsageArray() throws {
        let json = """
        {"config":{"creditUsagePercent":67.0,"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","start":"2026-09-02T15:11:55.430921Z","end":"2026-09-09T15:11:55.430921Z"}}}
        """.data(using: .utf8)!

        let snapshot = try GrokBotUsageLoader.parse(data: json, source: "test")
        #expect(snapshot == nil)
    }

    @Test
    func normalizeZerosUsedAfterPeriodEnd() throws {
        let live = GrokBotUsageSnapshot(
            source: "test",
            capturedAt: isoDate("2026-09-09T14:00:00.000Z"),
            usedPercentage: 91,
            product: "GrokChat",
            periodType: "USAGE_PERIOD_TYPE_WEEKLY",
            periodStart: isoDate("2026-09-02T15:11:55.430921Z"),
            resetsAt: isoDate("2026-09-09T15:11:55.430921Z")
        )

        let snapshot = GrokBotUsageLoader.normalizeForCurrentPeriod(
            live,
            now: isoDate("2026-09-09T16:00:00.000Z")!
        )

        #expect(snapshot.roundedUsedPercentage == 0)
        #expect(snapshot.periodStart == isoDate("2026-09-09T15:11:55.430921Z"))
        #expect(snapshot.resetsAt == isoDate("2026-09-16T15:11:55.430921Z"))
    }

    @Test
    func parseGrokBotAppPersistenceReadsWeeklyUsageCache() {
        let v3JSON = """
        {"schemaVersion":3,"value":{"kind":"present","selectedTeamId":null,"reading":{"usage":{"percentUsed":98.489808,"nextResetMs":1795777857236,"isSandTrial":false,"hasNonZeroIncludedLimit":true,"isTeamSeat":false,"onDemand":null,"grokPlanLabel":"SuperGrok","readForTeamId":null},"readAtMs":1795770045366},"expiresAtMs":1795856446207}}
        """.data(using: .utf8)!

        let v3Snapshot = GrokBotUsageLoader.parseGrokBotAppPersistence(
            data: v3JSON,
            capturedAt: Self.midPeriodNow
        )

        #expect(v3Snapshot?.roundedUsedPercentage == 98)
        #expect(v3Snapshot?.product == "GrokBot")
        #expect(v3Snapshot?.isSandMeter == true)
        #expect(v3Snapshot?.subscriptionTier == "SuperGrok")
        #expect(v3Snapshot?.resetsAt == Date(timeIntervalSince1970: 1_795_777_857.236))
        #expect(v3Snapshot?.capturedAt == Date(timeIntervalSince1970: 1_795_770_045.366))
        #expect(v3Snapshot?.source.contains("weekly-usage") == true)

        let v2JSON = """
        {"schemaVersion":2,"value":{"kind":"present","selectedTeamId":null,"reading":{"usage":{"percentUsed":51.580959,"nextResetMs":1793963457236,"isSandTrial":false,"hasNonZeroIncludedLimit":true,"isTeamSeat":false,"onDemand":null,"grokPlanLabel":"SuperGrok"},"readAtMs":1793777144247},"expiresAtMs":1793863544619}}
        """.data(using: .utf8)!

        let v2Snapshot = GrokBotUsageLoader.parseGrokBotAppPersistence(
            data: v2JSON,
            capturedAt: Self.midPeriodNow
        )
        #expect(v2Snapshot?.roundedUsedPercentage == 52)

        let absentJSON = """
        {"schemaVersion":3,"value":{"kind":"absent","reading":{"usage":{"percentUsed":98,"nextResetMs":1795777857236}}}}
        """.data(using: .utf8)!
        #expect(GrokBotUsageLoader.parseGrokBotAppPersistence(data: absentJSON) == nil)

        let dismissalJSON = """
        {"schemaVersion":2,"value":{"individual":{"thresholdPercent":75,"dismissedAtPercent":83.47463,"nextResetMs":1795777857236,"teamId":null},"teamSeat":null}}
        """.data(using: .utf8)!
        #expect(GrokBotUsageLoader.parseGrokBotAppPersistence(data: dismissalJSON) == nil)
    }

    @Test
    func loadPrefersGrokBotAppPersistenceOverStaleSandCache() throws {
        let cacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("open-island-grokbot-\(UUID().uuidString).json")
        let persistenceDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("open-island-grokbot-pers-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: cacheURL)
            try? FileManager.default.removeItem(at: persistenceDir)
        }

        let staleSandCache = GrokBotUsageSnapshot(
            source: "grok-bot weekly-usage.cache",
            capturedAt: isoDate("2026-11-26T14:38:12Z"),
            usedPercentage: 83.47463,
            product: "GrokBot",
            periodType: "USAGE_PERIOD_TYPE_WEEKLY",
            periodStart: isoDate("2026-11-20T11:10:57Z"),
            resetsAt: isoDate("2026-11-27T11:10:57Z"),
            subscriptionTier: "SuperGrok"
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(staleSandCache).write(to: cacheURL, options: .atomic)

        try FileManager.default.createDirectory(at: persistenceDir, withIntermediateDirectories: true)
        let blob = """
        {"schemaVersion":3,"value":{"kind":"present","selectedTeamId":null,"reading":{"usage":{"percentUsed":98.489808,"nextResetMs":1795777857236,"isSandTrial":false,"hasNonZeroIncludedLimit":true,"isTeamSeat":false,"onDemand":null,"grokPlanLabel":"SuperGrok","readForTeamId":null},"readAtMs":1795770045366},"expiresAtMs":1795856446207}}
        """.data(using: .utf8)!
        try blob.write(to: persistenceDir.appendingPathComponent("weekly-usage.blob"))

        let missing = cacheURL.deletingLastPathComponent()
            .appendingPathComponent("missing-\(UUID().uuidString)")
        let snapshot = try GrokBotUsageLoader.load(
            authURL: missing,
            cursorStateURL: missing,
            cacheURL: cacheURL,
            grokBotPersistenceDirectoryURL: persistenceDir,
            now: isoDate("2026-11-27T09:05:00Z")!
        )

        #expect(snapshot?.roundedUsedPercentage == 98)
        #expect(snapshot?.product == "GrokBot")
        #expect(snapshot?.isSandMeter == true)

        let updatedCache = try Data(contentsOf: cacheURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decodedCache = try decoder.decode(GrokBotUsageSnapshot.self, from: updatedCache)
        #expect(decodedCache.roundedUsedPercentage == 98)
    }

    @Test
    func loadIgnoresChatCacheWhenSandSourcesAreMissing() throws {
        let cacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("open-island-grokbot-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: cacheURL) }

        let cached = GrokBotUsageSnapshot(
            source: "cli-chat-proxy /v1/billing?format=credits",
            capturedAt: Self.midPeriodNow,
            usedPercentage: 1,
            product: "GrokChat",
            periodType: "USAGE_PERIOD_TYPE_WEEKLY",
            periodStart: isoDate("2026-09-02T15:11:55.430921Z"),
            resetsAt: isoDate("2026-09-09T15:11:55.430921Z")
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(cached).write(to: cacheURL, options: .atomic)

        let missing = cacheURL.deletingLastPathComponent()
            .appendingPathComponent("missing-\(UUID().uuidString)")
        let snapshot = try GrokBotUsageLoader.load(
            authURL: missing,
            cursorStateURL: missing,
            cacheURL: cacheURL,
            grokBotPersistenceDirectoryURL: missing,
            now: Self.midPeriodNow
        )

        #expect(snapshot == nil)
    }

    @Test
    func loadFallsBackToSandCacheWhenSourcesAreMissing() throws {
        let cacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("open-island-grokbot-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: cacheURL) }

        let cached = GrokBotUsageSnapshot(
            source: "cursor api2 GetSandUsageStatus",
            capturedAt: Self.midPeriodNow,
            usedPercentage: 8,
            product: "GrokBot",
            periodStart: isoDate("2026-09-05T18:22:04.315Z"),
            resetsAt: isoDate("2026-09-11T11:10:57.236Z")
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(cached).write(to: cacheURL, options: .atomic)

        let missing = cacheURL.deletingLastPathComponent()
            .appendingPathComponent("missing-\(UUID().uuidString)")
        let snapshot = try GrokBotUsageLoader.load(
            authURL: missing,
            cursorStateURL: missing,
            cacheURL: cacheURL,
            grokBotPersistenceDirectoryURL: missing,
            now: Self.midPeriodNow
        )

        #expect(snapshot?.roundedUsedPercentage == 8)
        #expect(snapshot?.product == "GrokBot")
    }

    @Test
    func jwtExpiryReadsExpClaim() {
        let payload = Data("{\"exp\":1792939285}".utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: "="))
        let token = "eyJhbGciOiJub25lIn0.\(payload)."
        let expiry = GrokBotUsageLoader.jwtExpiry(of: token)
        #expect(expiry == Date(timeIntervalSince1970: 1_792_939_285))
        #expect(GrokBotUsageLoader.isUsableAccessToken("short", now: Self.midPeriodNow) == false)
    }

    @Test
    func readBearerTokenSkipsExpiredEntries() throws {
        let authURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("open-island-grokbot-auth-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: authURL) }

        let payload: [String: Any] = [
            "https://auth.x.ai::test": [
                "key": "expired-token-value-that-is-long-enough",
                "expires_at": "2026-09-01T00:00:00.000Z",
            ],
        ]
        try JSONSerialization.data(withJSONObject: payload).write(to: authURL)

        let token = GrokBotUsageLoader.readBearerToken(from: authURL, now: Self.midPeriodNow)
        #expect(token == nil)
    }
}

private func creditsJSON(
    overall: Double = 67,
    products: [(String, Double)]
) -> Data {
    let productUsage: [[String: Any]] = products.map { name, percent in
        ["product": name, "usagePercent": percent]
    }
    let object: [String: Any] = [
        "config": [
            "creditUsagePercent": overall,
            "currentPeriod": [
                "type": "USAGE_PERIOD_TYPE_WEEKLY",
                "start": "2026-09-02T15:11:55.430921Z",
                "end": "2026-09-09T15:11:55.430921Z",
            ],
            "productUsage": productUsage,
            "subscriptionTier": "SuperGrok",
        ],
    ]
    return try! JSONSerialization.data(withJSONObject: object)
}

private func isoDate(_ value: String) -> Date? {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = formatter.date(from: value) {
        return date
    }
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.date(from: value)
}

extension GrokBotUsageTests {
    @Test
    func keyedWeeklyReadingReplacesFullLegacyReadingBeforeScheduledReset() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = #"{"value":{"reading":{"usage":{"percentUsed":100,"nextResetMs":1700604800000},"readAtMs":1700000000000}}}"#
        let fresh = #"{"schemaVersion":3,"value":{"kind":"present","reading":{"usage":{"percentUsed":7.75,"nextResetMs":1700604800000},"readAtMs":1700000060000}}}"#
        let header = #""sand.client.slice.account.test.weekly-usage.cache""# + "\n"
        try Data(old.utf8).write(to: directory.appendingPathComponent("old.blob"))
        try Data((header + fresh).utf8).write(to: directory.appendingPathComponent("new.kblob"))
        try Data(("\"unrelated\"\n" + old.replacingOccurrences(of: "1700000000000", with: "1700000080000")).utf8)
            .write(to: directory.appendingPathComponent("other.kblob"))
        let now = Date(timeIntervalSince1970: 1700000120)
        let snapshot = try GrokBotUsageLoader.readGrokBotAppPersistence(from: directory, now: now)
        #expect(snapshot?.usedPercentage == 7.75)
        #expect(snapshot?.capturedAt == Date(timeIntervalSince1970: 1700000060))
        #expect(snapshot?.displayedWeeklyPercent == 7)
    }
}
