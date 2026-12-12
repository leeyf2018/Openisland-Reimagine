import Foundation

/// Last verified WorkBuddy points balance.
///
/// WorkBuddy exposes one whole-number balance rather than a reset window, so
/// this snapshot intentionally has no percentage or reset-date fields.
public struct WorkBuddyUsageSnapshot: Equatable, Codable, Sendable {
    public var source: String
    public var capturedAt: Date?
    public var pointsRemaining: Int

    public init(
        source: String,
        capturedAt: Date? = nil,
        pointsRemaining: Int
    ) {
        self.source = source
        self.capturedAt = capturedAt
        self.pointsRemaining = max(0, pointsRemaining)
    }

    public func isFresh(now: Date = .now, maxAge: TimeInterval) -> Bool {
        guard let capturedAt, capturedAt <= now else { return false }
        return now.timeIntervalSince(capturedAt) <= maxAge
    }
}

public enum WorkBuddyUsageLoader {
    /// A small, secret-free bridge file. WorkBuddy does not currently expose
    /// its account balance through its public local probe.
    public static var defaultSnapshotURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/OpenIsland", isDirectory: true)
            .appendingPathComponent("workbuddy-usage.json")
    }

    public static func load(
        from url: URL = defaultSnapshotURL,
        fileManager: FileManager = .default
    ) throws -> WorkBuddyUsageSnapshot? {
        guard fileManager.fileExists(atPath: url.path) else {
            return nil
        }

        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(WorkBuddyUsageSnapshot.self, from: data)
    }

    public static func write(
        _ snapshot: WorkBuddyUsageSnapshot,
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

public enum WorkBuddyUsageParser {
    private static let trailingKeywords = [
        "总剩余积分",
        "總剩餘積分",
        "剩余可用积分",
        "total remaining credits",
    ]

    private static let forwardKeywords = [
        "积分余额",
        "積分餘額",
        "credits balance",
        "credit balance",
        "剩余积分",
        "剩餘積分",
    ]

    private static let promoKeywords = [
        "去邀约",
        "最高得",
        "积分/人",
        "invite",
    ]

    private static let boundaryKeywords = [
        "套餐",
        "plan",
        "购买积分",
        "buy credits",
        "升级套餐",
        "upgrade",
        "账号",
        "account",
        "用量",
        "usage",
    ]

    private static let chromeTokens = Set([
        "刷新",
        "refresh",
        ">",
        "loading",
        "加载中",
    ])

    /// Parses the combined accessibility label emitted by WorkBuddy's balance
    /// row or Settings → Plan & Credits overview, for example:
    /// `积分余额 刷新 6,200`, `积分余额 5,553.03 15秒后可刷新`, or `5,553.03 总剩余积分`.
    public static func pointsBalance(from accessibilityText: String) -> Int? {
        let lowered = accessibilityText.lowercased()
        guard promoKeywords.contains(where: { lowered.contains($0) }) == false else {
            return nil
        }

        let sanitized = stripCooldownPhrases(from: accessibilityText)
        let sanitizedLower = sanitized.lowercased()

        for keyword in trailingKeywords {
            if let range = sanitizedLower.range(of: keyword) {
                let prefix = String(sanitized[..<range.lowerBound])
                if let value = lastNumber(in: prefix) {
                    return value
                }
                let suffix = String(sanitized[range.upperBound...])
                if let value = firstNumber(in: suffix) {
                    return value
                }
            }
        }

        for keyword in forwardKeywords {
            if let range = sanitizedLower.range(of: keyword) {
                let suffix = String(sanitized[range.upperBound...])
                if let value = firstNumber(in: suffix) {
                    return value
                }
            }
        }

        return nil
    }

    /// Parses WorkBuddy's balance across an ordered list of accessibility texts,
    /// handling Electron trees where the label (`积分余额` / `总剩余积分`) and
    /// numeric value (`5,553.03`) live on adjacent sibling nodes.
    public static func pointsBalance(from accessibilityTexts: [String]) -> Int? {
        if let direct = accessibilityTexts.lazy.compactMap(pointsBalance(from:)).first {
            return direct
        }

        let items = accessibilityTexts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        for index in items.indices {
            let item = items[index]
            let lowered = item.lowercased()
            guard promoKeywords.contains(where: { lowered.contains($0) }) == false else {
                continue
            }

            if trailingKeywords.contains(where: { lowered.contains($0) }) {
                let candidates = [index - 1, index - 2, index + 1]
                for idx in candidates where items.indices.contains(idx) {
                    if let value = standaloneNumber(from: items[idx]) {
                        return value
                    }
                }
            }

            if forwardKeywords.contains(where: { lowered.contains($0) }) {
                let upper = min(index + 4, items.count - 1)
                if index + 1 <= upper {
                    for idx in (index + 1)...upper {
                        let candidate = items[idx]
                        let candidateLower = candidate.lowercased()
                        if chromeTokens.contains(candidateLower) || isCooldownText(candidateLower) {
                            continue
                        }
                        if let value = standaloneNumber(from: candidate) {
                            return value
                        }
                        if boundaryKeywords.contains(where: { candidateLower.contains($0) }) {
                            break
                        }
                    }
                }
            }
        }

        return nil
    }

    private static func stripCooldownPhrases(from text: String) -> String {
        var result = text
        let patterns = [
            #"\d+\s*秒后可刷新"#,
            #"refresh\s+available\s+in\s+\d+\s*s"#,
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                result = regex.stringByReplacingMatches(
                    in: result,
                    range: NSRange(result.startIndex..., in: result),
                    withTemplate: " "
                )
            }
        }
        return result
    }

    private static func isCooldownText(_ lowered: String) -> Bool {
        lowered.contains("秒后可刷新") || lowered.contains("refresh available in")
    }

    private static func standaloneNumber(from text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.range(of: #"^[0-9][0-9,，\s]*(?:\.[0-9]+)?$"#, options: .regularExpression) != nil else {
            return nil
        }
        return parseNumberToken(trimmed)
    }

    private static func firstNumber(in text: String) -> Int? {
        allNumbers(in: text).first
    }

    private static func lastNumber(in text: String) -> Int? {
        allNumbers(in: text).last
    }

    private static func allNumbers(in text: String) -> [Int] {
        let pattern = #"([0-9][0-9,，\s]*(?:\.[0-9]+)?)"#
        guard let expression = try? NSRegularExpression(pattern: pattern) else {
            return []
        }
        return expression.matches(
            in: text,
            range: NSRange(text.startIndex..., in: text)
        ).compactMap { match in
            guard let range = Range(match.range(at: 1), in: text) else { return nil }
            return parseNumberToken(String(text[range]))
        }
    }

    private static func parseNumberToken(_ token: String) -> Int? {
        let normalized = token.filter { $0.isNumber || $0 == "." }
        guard !normalized.isEmpty else { return nil }
        return Double(normalized).map(Int.init)
    }
}
