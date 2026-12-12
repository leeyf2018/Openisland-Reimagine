import Foundation
import Testing
@testable import OpenIslandCore

struct AntigravityUsageTests {
    @Test
    func parsesStandardLabelsAndConvertsRemainingToUsed() {
        let now = Date(timeIntervalSince1970: 1_788_000_000)
        let labels = [
            "Gemini Models",
            "Five hour limit remaining",
            "Refreshes in 4 hours 30 minutes",
            "95%",
            "Weekly limit remaining",
            "Refreshes in 6 days 2 hours",
            "100%",
            "Claude and GPT Models",
            "Five hour limit remaining",
            "Refreshes in less than a minute",
            "85%",
            "Weekly limit remaining",
            "Refreshes in 3 days",
            "92%",
        ]

        let snapshot = AntigravityUsageSnapshot.parse(labels, now: now)
        #expect(snapshot != nil)
        #expect(snapshot?.readings[.geminiFiveHour]?.usedPercentage == 5)
        #expect(snapshot?.readings[.geminiWeekly]?.usedPercentage == 0)
        #expect(snapshot?.readings[.claudeFiveHour]?.usedPercentage == 15)
        #expect(snapshot?.readings[.claudeWeekly]?.usedPercentage == 8)
        #expect(snapshot?.readings[.geminiFiveHour]?.resetsAt == now.addingTimeInterval(4 * 3_600 + 30 * 60))
        #expect(snapshot?.readings[.claudeFiveHour]?.resetsAt == now.addingTimeInterval(60))
    }

    @Test
    func attachesTrailingRefreshLabelAndTrimsWhitespace() {
        let now = Date(timeIntervalSince1970: 1_788_000_000)
        let labels = [
            " Gemini Models ",
            "Five hour limit remaining",
            " 90.0% ",
            "Refreshes in 2 hrs 15 mins",
            "Weekly limit remaining",
            "98%",
            "Refreshes in 5 days",
            "Claude and GPT Models",
            "Five hour limit remaining",
            "100%",
            "Refreshes in 45 seconds",
            "Weekly limit remaining",
            "80%",
            "Refreshes in 1 day",
        ]

        let snapshot = AntigravityUsageSnapshot.parse(labels, now: now)
        #expect(snapshot?.readings[.geminiFiveHour]?.usedPercentage == 10)
        #expect(snapshot?.readings[.geminiFiveHour]?.resetsAt == now.addingTimeInterval(2 * 3_600 + 15 * 60))
        #expect(snapshot?.readings[.claudeFiveHour]?.usedPercentage == 0)
        #expect(snapshot?.readings[.claudeFiveHour]?.resetsAt == now.addingTimeInterval(45))
    }

    @Test
    func parsesCombinedRowsFromAntigravityModelsAndUsage() throws {
        let now = Date(timeIntervalSince1970: 1_788_000_000)
        let labels = [
            "Gemini Models",
            "Weekly Limit Remaining You have used some of your weekly limit, it will fully refresh in 3 days, 21 hours. 16%",
            "Five Hour Limit Remaining You have used some of your 5-hour limit, it will fully refresh in 4 hours, 56 minutes. 99%",
            "Claude and GPT models",
            "Weekly Limit Remaining You have used some of your weekly limit, it will fully refresh in 6 days, 5 hours. 97%",
            "Five Hour Limit Remaining 100%",
        ]

        let snapshot = try #require(AntigravityUsageSnapshot.parse(labels, now: now))
        #expect(snapshot.capturedAt == now)
        #expect(snapshot.readings[.geminiFiveHour] == .init(usedPercentage: 1, resetsAt: now.addingTimeInterval(17_760)))
        #expect(snapshot.readings[.geminiWeekly] == .init(usedPercentage: 84, resetsAt: now.addingTimeInterval(334_800)))
        #expect(snapshot.readings[.claudeFiveHour] == .init(usedPercentage: 0, resetsAt: nil))
        #expect(snapshot.readings[.claudeWeekly] == .init(usedPercentage: 3, resetsAt: now.addingTimeInterval(536_400)))
        #expect(AntigravityUsageSnapshot.parse(Array(labels.dropLast()), now: now) == nil)
    }

    @Test
    func weeklyExhaustionKeepsTheOtherThreeReadingsAndPreservesTheInactiveMeter() throws {
        let now = Date(timeIntervalSince1970: 1_788_000_000)
        let labels = [
            "Gemini Models",
            "Weekly Limit Remaining You have used some of your weekly limit, it will fully refresh in 2 days, 19 hours. 3%",
            "Five Hour Limit Remaining You have used some of your 5-hour limit, it will fully refresh in 27 minutes. 77%",
            "Claude and GPT models",
            "Weekly Limit Remaining You have hit your weekly limit, it refreshes in 8 hours, 15 minutes. 0%",
            "Five Hour Limit Remaining You have hit your weekly limit, the 5-hour limit does not currently apply. Your weekly limit will fully refresh in 8 hours, 15 minutes.",
        ]

        let snapshot = try #require(AntigravityUsageSnapshot.parse(labels, now: now))
        #expect(snapshot.readings[.geminiFiveHour]?.usedPercentage == 23)
        #expect(snapshot.readings[.geminiWeekly]?.usedPercentage == 97)
        #expect(snapshot.readings[.claudeWeekly]?.usedPercentage == 100)
        #expect(snapshot.readings[.claudeFiveHour] == nil)
        #expect(snapshot.metersBlockedByWeeklyLimit == [.claudeFiveHour])
        #expect(AntigravityUsageSnapshot.parse(Array(labels.dropLast()) + ["Five Hour Limit Remaining"], now: now) == nil)
        #expect(AntigravityUsageSnapshot.parse(Array(labels.dropLast()) + ["Five Hour Limit Remaining 100%"], now: now)?
            .metersBlockedByWeeklyLimit.isEmpty == true)

        let data = try JSONEncoder().encode(snapshot)
        #expect(try JSONDecoder().decode(AntigravityUsageSnapshot.self, from: data) == snapshot)
    }

    @Test
    func parsesOfficialCLIQuotaStatesAndRejectsIncompleteResponses() throws {
        let now = Date(timeIntervalSince1970: 1_788_000_000)
        let disabled = #"{"id":"3p-5h","disabled":true,"remaining_fraction":1}"#
        let payload = """
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
          {"buckets":[
            {"id":"gemini-weekly","remaining_fraction":0.03,"reset_time":"2026-12-13T02:04:30Z"},
            {"id":"gemini-5h","remaining_fraction":0.77,"reset_time":"2026-12-10T12:17:46.123Z"}
          ]},
          {"buckets":[{"id":"3p-weekly","remaining_fraction":0},\(disabled)]}
        ]}}}
        """
        let snapshot = try #require(AntigravityUsageSnapshot.parseCLI(Data(payload.utf8), now: now))
        #expect(snapshot.capturedAt == now)
        #expect(snapshot.readings[.geminiWeekly]?.usedPercentage == 97)
        #expect(snapshot.readings[.geminiFiveHour]?.usedPercentage == 23)
        let reset = try #require(snapshot.readings[.geminiFiveHour]?.resetsAt)
        #expect(reset.ISO8601Format().hasPrefix("2026-12-10T12:17:46"))
        #expect(snapshot.readings[.claudeWeekly]?.usedPercentage == 100)
        #expect(snapshot.metersBlockedByWeeklyLimit == [.claudeFiveHour])
        #expect(snapshot.readings[.claudeFiveHour] == nil)

        for badResponse in [
            payload.replacingOccurrences(of: "," + disabled, with: ""),
            payload.replacingOccurrences(of: disabled, with: disabled + "," + disabled),
            payload.replacingOccurrences(of: "0.77", with: "1.25"),
            payload.replacingOccurrences(of: "2026-12-13T02:04:30Z", with: "unknown"),
            payload.replacingOccurrences(of: "SUCCESS", with: "ERROR"),
        ] {
            #expect(AntigravityUsageSnapshot.parseCLI(Data(badResponse.utf8), now: now) == nil)
        }
        let active = payload.replacingOccurrences(of: disabled, with: #"{"id":"3p-5h","remaining_fraction":1}"#)
        #expect(AntigravityUsageSnapshot.parseCLI(Data(active.utf8), now: now)?.readings[.claudeFiveHour]?.usedPercentage == 0)
    }

    @Test
    func antigravityUsageRoundTripsToDisk() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let url = directory.appendingPathComponent("antigravity-usage.json")
        defer { try? FileManager.default.removeItem(at: directory) }

        let now = Date(timeIntervalSince1970: 1_788_000_000)
        let snapshot = AntigravityUsageSnapshot(
            readings: [
                .geminiFiveHour: .init(usedPercentage: 5, resetsAt: now.addingTimeInterval(3_600)),
                .geminiWeekly: .init(usedPercentage: 2, resetsAt: now.addingTimeInterval(86_400)),
                .claudeFiveHour: .init(usedPercentage: 15, resetsAt: now.addingTimeInterval(7_200)),
                .claudeWeekly: .init(usedPercentage: 8, resetsAt: now.addingTimeInterval(172_800)),
            ],
            capturedAt: now
        )

        try AntigravityUsageLoader.write(snapshot, to: url)
        let loaded = try AntigravityUsageLoader.load(from: url)

        #expect(loaded == snapshot)
        #expect(loaded?.hasAnyUsableReading(now: now) == true)
    }
}
