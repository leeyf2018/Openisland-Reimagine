import Foundation

/// Last verified Antigravity quota snapshot.
public struct AntigravityUsageSnapshot: Equatable, Codable, Sendable {
    public enum Meter: String, CaseIterable, Codable, Sendable {
        case geminiFiveHour = "GF"
        case geminiWeekly = "GW"
        case claudeFiveHour = "CF"
        case claudeWeekly = "CW"

        public var label: String {
            switch self {
            case .geminiFiveHour: "Gemini · 5 hours"
            case .geminiWeekly: "Gemini · weekly"
            case .claudeFiveHour: "Claude and GPT shared quota · 5 hours"
            case .claudeWeekly: "Claude and GPT shared quota · weekly"
            }
        }
    }

    public struct Reading: Equatable, Codable, Sendable {
        public let usedPercentage: Int
        public let resetsAt: Date?

        public init(usedPercentage: Int, resetsAt: Date?) {
            self.usedPercentage = min(max(usedPercentage, 0), 100)
            self.resetsAt = resetsAt
        }
    }

    public let readings: [Meter: Reading]
    public let metersBlockedByWeeklyLimit: Set<Meter>
    public let capturedAt: Date

    public init(readings: [Meter: Reading], capturedAt: Date) {
        self.init(readings: readings, metersBlockedByWeeklyLimit: [], capturedAt: capturedAt)
    }

    private init(readings: [Meter: Reading], metersBlockedByWeeklyLimit: Set<Meter>, capturedAt: Date) {
        self.readings = readings
        self.metersBlockedByWeeklyLimit = metersBlockedByWeeklyLimit
        self.capturedAt = capturedAt
    }

    private enum CodingKeys: String, CodingKey {
        case readings
        case metersBlockedByWeeklyLimit
        case capturedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        capturedAt = try container.decode(Date.self, forKey: .capturedAt)
        let rawReadings = try container.decode([String: Reading].self, forKey: .readings)
        let blocked = try container.decodeIfPresent([String].self, forKey: .metersBlockedByWeeklyLimit) ?? []
        metersBlockedByWeeklyLimit = Set(blocked.compactMap(Meter.init(rawValue:)))
        var decoded: [Meter: Reading] = [:]
        for (key, value) in rawReadings {
            if let meter = Meter(rawValue: key) {
                decoded[meter] = value
            }
        }
        readings = decoded
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(capturedAt, forKey: .capturedAt)
        let rawReadings = Dictionary(uniqueKeysWithValues: readings.map { ($0.key.rawValue, $0.value) })
        try container.encode(rawReadings, forKey: .readings)
        if !metersBlockedByWeeklyLimit.isEmpty {
            try container.encode(metersBlockedByWeeklyLimit.map(\.rawValue).sorted(), forKey: .metersBlockedByWeeklyLimit)
        }
    }

    public func hasAnyUsableReading(now: Date = .now) -> Bool {
        guard capturedAt <= now else { return false }
        return readings.values.contains { reading in
            reading.resetsAt.map { $0 > now } ?? true
        }
    }

    package static func parseCLI(_ data: Data, now: Date = .now) -> Self? {
        guard let response = try? JSONDecoder().decode(CLIResponse.self, from: data),
              response.status == "SUCCESS", response.command.name == "usage" else { return nil }
        let resetFormatter = ISO8601DateFormatter()
        let fractionalResetFormatter = ISO8601DateFormatter()
        fractionalResetFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var readings: [Meter: Reading] = [:]
        var blocked: Set<Meter> = []

        for bucket in response.command.data.groups.flatMap(\.buckets) {
            let meter: Meter
            switch bucket.id {
            case "gemini-weekly": meter = .geminiWeekly
            case "gemini-5h": meter = .geminiFiveHour
            case "3p-weekly": meter = .claudeWeekly
            case "3p-5h": meter = .claudeFiveHour
            default: continue
            }
            guard readings[meter] == nil, !blocked.contains(meter) else { return nil }
            if bucket.disabled == true {
                guard meter == .geminiFiveHour || meter == .claudeFiveHour else { return nil }
                blocked.insert(meter)
                continue
            }
            guard let remaining = bucket.remainingFraction, (0...1).contains(remaining) else { return nil }
            let resetsAt: Date?
            if let reset = bucket.resetTime {
                guard let date = resetFormatter.date(from: reset) ?? fractionalResetFormatter.date(from: reset) else {
                    return nil
                }
                resetsAt = date
            } else {
                resetsAt = nil
            }
            readings[meter] = Reading(usedPercentage: Int(((1 - remaining) * 100).rounded()), resetsAt: resetsAt)
        }

        guard readings.count + blocked.count == Meter.allCases.count,
              !blocked.contains(.geminiFiveHour) || readings[.geminiWeekly]?.usedPercentage == 100,
              !blocked.contains(.claudeFiveHour) || readings[.claudeWeekly]?.usedPercentage == 100 else { return nil }
        return Self(readings: readings, metersBlockedByWeeklyLimit: blocked, capturedAt: now)
    }

    private struct CLIResponse: Decodable {
        struct Command: Decodable {
            struct Usage: Decodable {
                struct Group: Decodable {
                    struct Bucket: Decodable {
                        let id: String
                        let disabled: Bool?
                        let remainingFraction: Double?
                        let resetTime: String?

                        enum CodingKeys: String, CodingKey {
                            case id, disabled
                            case remainingFraction = "remaining_fraction"
                            case resetTime = "reset_time"
                        }
                    }
                    let buckets: [Bucket]
                }
                let groups: [Group]
            }
            let name: String
            let data: Usage
        }
        let status: String
        let command: Command
    }

    public static func parse(_ labels: [String], now: Date = .now) -> Self? {
        var group: String?
        var row: Meter?
        var activeMeter: Meter?
        var pendingResetsAt: Date?
        var readings: [Meter: Reading] = [:]
        var blocked: Set<Meter> = []

        for rawLabel in labels {
            let trimmed = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let lowered = trimmed.lowercased()
            var value = trimmed[...]

            switch lowered {
            case "gemini models", "claude and gpt models":
                group = lowered
                row = nil
                activeMeter = nil
                pendingResetsAt = nil
            default:
                let title = lowered.prefixMatch(of: #/(?:weekly|five hour) limit remaining\b/#)
                if let title {
                    let weekly = title.output.hasPrefix("weekly")
                    switch group {
                    case "gemini models": row = weekly ? .geminiWeekly : .geminiFiveHour
                    case "claude and gpt models": row = weekly ? .claudeWeekly : .claudeFiveHour
                    default: row = nil
                    }
                    activeMeter = nil
                    pendingResetsAt = nil
                    value = value.dropFirst(title.output.count)
                }

                if value.localizedCaseInsensitiveContains("refresh"),
                   let delay = resetDelay(from: String(value)) {
                    let resetDate = now.addingTimeInterval(delay)
                    if row != nil {
                        pendingResetsAt = resetDate
                    } else if let meter = activeMeter,
                              let existing = readings[meter],
                              existing.resetsAt == nil {
                        readings[meter] = Reading(
                            usedPercentage: existing.usedPercentage,
                            resetsAt: resetDate
                        )
                    }
                }

                guard let meter = row else { continue }
                let readingText = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if (meter == .geminiFiveHour || meter == .claudeFiveHour),
                   readingText.localizedCaseInsensitiveContains("5-hour limit does not currently apply") {
                    blocked.insert(meter)
                    readings.removeValue(forKey: meter)
                    row = nil
                    activeMeter = nil
                    pendingResetsAt = nil
                    continue
                }
                let percentagePattern = title == nil ? #/^(\d+(?:\.\d+)?)%$/# : #/(?:^|\s)(\d+(?:\.\d+)?)%$/#
                if let percentage = readingText.firstMatch(of: percentagePattern),
                   let remaining = Double(percentage.1), (0...100).contains(remaining) {
                    let used = Int((100 - remaining).rounded())
                    blocked.remove(meter)
                    readings[meter] = Reading(usedPercentage: used, resetsAt: pendingResetsAt)
                    activeMeter = meter
                    row = nil
                    pendingResetsAt = nil
                }
            }
        }

        guard readings.count + blocked.count == Meter.allCases.count else { return nil }
        return Self(readings: readings, metersBlockedByWeeklyLimit: blocked, capturedAt: now)
    }

    private static func resetDelay(from text: String) -> TimeInterval? {
        let lowered = text.lowercased()
        let matches = lowered.matches(of: #/(\d+)\s+(day|hour|hr|minute|min|second|sec)s?/#)
        if !matches.isEmpty {
            let total = matches.reduce(0.0) { total, match in
                let seconds: Double = switch match.2 {
                case "day": 86_400
                case "hour", "hr": 3_600
                case "minute", "min": 60
                default: 1
                }
                return total + Double(Int(match.1) ?? 0) * seconds
            }
            return total > 0 ? total : nil
        }
        if lowered.contains("less than a minute")
            || lowered.contains("less than 1 minute")
            || lowered.contains("< 1 minute")
            || lowered.contains("<1 minute")
            || lowered.contains("soon") {
            return 60
        }
        return nil
    }
}

public enum AntigravityUsageLoader {
    /// Secret-free cache populated from Antigravity's visible Settings → Models UI.
    public static var defaultSnapshotURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/OpenIsland", isDirectory: true)
            .appendingPathComponent("antigravity-usage.json")
    }

    public static func load(
        from url: URL = defaultSnapshotURL,
        fileManager: FileManager = .default
    ) throws -> AntigravityUsageSnapshot? {
        guard fileManager.fileExists(atPath: url.path) else {
            return nil
        }

        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(AntigravityUsageSnapshot.self, from: data)
    }

    public static func write(
        _ snapshot: AntigravityUsageSnapshot,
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
