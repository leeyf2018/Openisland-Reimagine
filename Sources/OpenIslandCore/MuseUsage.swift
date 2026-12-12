import Foundation

/// Last verified Muse plan utilization shown by Muse's own Settings UI.
public struct MuseUsageSnapshot: Equatable, Codable, Sendable {
    public var source: String
    public var capturedAt: Date?
    public var usedPercentage: Double
    public var planName: String?
    public var resetsAt: Date?

    public init(
        source: String,
        capturedAt: Date? = nil,
        usedPercentage: Double,
        planName: String? = nil,
        resetsAt: Date? = nil
    ) {
        self.source = source
        self.capturedAt = capturedAt
        self.usedPercentage = min(max(usedPercentage, 0), 100)
        self.planName = planName
        self.resetsAt = resetsAt
    }

    /// A cached reading cannot be carried into a new quota cycle.
    public func isDisplayable(now: Date = .now) -> Bool {
        guard let capturedAt, capturedAt <= now,
              usedPercentage.isFinite, (0...100).contains(usedPercentage) else {
            return false
        }
        if let resetsAt, capturedAt < resetsAt {
            return now < resetsAt
        }
        return true
    }

    public func isFresh(now: Date = .now, maxAge: TimeInterval) -> Bool {
        guard isDisplayable(now: now), let capturedAt else { return false }
        return now.timeIntervalSince(capturedAt) <= maxAge
    }
}

public enum MuseUsageLoader {
    /// Secret-free cache populated from Muse's visible Settings UI.
    public static var defaultSnapshotURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/OpenIsland", isDirectory: true)
            .appendingPathComponent("muse-usage.json")
    }

    public static func load(
        from url: URL = defaultSnapshotURL,
        fileManager: FileManager = .default
    ) throws -> MuseUsageSnapshot? {
        guard fileManager.fileExists(atPath: url.path) else {
            return nil
        }

        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(MuseUsageSnapshot.self, from: data)
    }

    public static func write(
        _ snapshot: MuseUsageSnapshot,
        to url: URL = defaultSnapshotURL,
        fileManager: FileManager = .default
    ) throws {
        try fileManager.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(snapshot).write(to: url, options: .atomic)
    }
}

public enum MuseUsageParser {
    /// Parses the accessible text from Muse Settings. Muse currently exposes
    /// the percentage, plan name, and reset date as separate text nodes.
    public static func snapshot(
        from accessibilityTexts: [String],
        now: Date = .now,
        calendar: Calendar = .current
    ) -> MuseUsageSnapshot? {
        guard accessibilityTexts.contains(where: {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "usage"
        }),
        let usedPercentage = accessibilityTexts.lazy.compactMap(usedPercentage(from:)).first else {
            return nil
        }

        return MuseUsageSnapshot(
            source: "muse-settings-accessibility",
            capturedAt: now,
            usedPercentage: usedPercentage,
            planName: accessibilityTexts.lazy.compactMap(planName(from:)).first,
            resetsAt: accessibilityTexts.lazy.compactMap {
                resetDate(from: $0, now: now, calendar: calendar)
            }.first
        )
    }

    public static func usedPercentage(from accessibilityText: String) -> Double? {
        capture(
            pattern: #"([0-9]{1,3}(?:\.[0-9]+)?)\s*%\s*used\b"#,
            in: accessibilityText
        ).flatMap(Double.init)
    }

    public static func planName(from accessibilityText: String) -> String? {
        capture(
            pattern: #"\b([A-Za-z][A-Za-z ]{0,30}?\s+plan)\b"#,
            in: accessibilityText
        )
    }

    public static func resetDate(
        from accessibilityText: String,
        now: Date = .now,
        calendar: Calendar = .current
    ) -> Date? {
        guard let monthDay = capture(
            pattern: #"\blimit\s+resets\s+on\s+([A-Za-z]{3,9}\s+[0-9]{1,2})\b"#,
            in: accessibilityText
        ) else {
            return nil
        }

        var parsingCalendar = calendar
        parsingCalendar.locale = Locale(identifier: "en_US_POSIX")
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = parsingCalendar
        formatter.timeZone = parsingCalendar.timeZone
        formatter.dateFormat = "MMM d yyyy"

        let currentYear = parsingCalendar.component(.year, from: now)
        guard var candidate = formatter.date(from: "\(monthDay) \(currentYear)") else {
            return nil
        }

        if candidate < parsingCalendar.startOfDay(for: now) {
            candidate = parsingCalendar.date(byAdding: .year, value: 1, to: candidate) ?? candidate
        }
        return candidate
    }

    private static func capture(pattern: String, in text: String) -> String? {
        guard let expression = try? NSRegularExpression(
            pattern: pattern,
            options: [.caseInsensitive]
        ),
        let match = expression.firstMatch(
            in: text,
            range: NSRange(text.startIndex..., in: text)
        ),
        let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
