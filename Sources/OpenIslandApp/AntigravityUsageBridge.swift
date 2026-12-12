import AppKit
import ApplicationServices
import Foundation
import OpenIslandCore
import OSLog
import SystemConfiguration

struct AntigravityUsageSchedule {
    private(set) var nextCheck: ContinuousClock.Instant
    private(set) var hasPendingHourlyCheck = false

    init(startingAt start: ContinuousClock.Instant) {
        nextCheck = start
    }

    mutating func advanceIfDue(at now: ContinuousClock.Instant) -> Bool {
        guard nextCheck <= now else { return false }
        repeat {
            nextCheck = nextCheck.advanced(by: AntigravityUsageBridge.pollingInterval)
        } while nextCheck <= now
        hasPendingHourlyCheck = true
        return true
    }

    mutating func completePendingCheck() {
        hasPendingHourlyCheck = false
    }

    func nextWake(after now: ContinuousClock.Instant) -> ContinuousClock.Instant {
        guard hasPendingHourlyCheck else { return nextCheck }
        return min(nextCheck, now.advanced(by: .seconds(300)))
    }
}

enum AntigravityUsageBridge {
    static let pollingInterval: Duration = .seconds(3_600)
    static let maxReadingAge: TimeInterval = 3_600

    enum ReadFailure: String, Error, Sendable {
        case cliUnavailable
        case cliTimedOut
        case cliFailed
        case cliResponseInvalid
        case snapshotWriteFailed
        case accessibilityNotGranted
        case waitingForIdle
        case settingsInUse
        case activationFailed
        case settingsOpenFailed
        case modelsSelectionFailed
        case quotasNotParsed
        case interrupted
    }

    enum RefreshStatus: Equatable, Sendable {
        case checking
        case current
        case waitingForAccessibility
        case waitingForIdle
        case waitingForModelsPage
        case retrying(ReadFailure)

        var detail: String {
            switch self {
            case .checking: "Checking Antigravity usage"
            case .current: "Scheduled check every hour"
            case .waitingForAccessibility: "Open Island needs Accessibility permission"
            case .waitingForIdle: "Waiting for a background quota reading"
            case .waitingForModelsPage: "Waiting for Antigravity’s Models & Usage page"
            case .retrying(let reason): "Antigravity usage check failed (\(reason.rawValue))"
            }
        }
    }

    private static let bundleIdentifier = "com.google.antigravity"
    private static let logger = Logger(subsystem: "app.openisland.dev", category: "AntigravityUsage")
    private static let minimumIdleSeconds: TimeInterval = 45
    private static let idleInputEvents: [CGEventType] = [
        .keyDown, .keyUp, .flagsChanged, .mouseMoved, .scrollWheel,
        .leftMouseDown, .leftMouseUp, .leftMouseDragged,
        .rightMouseDown, .rightMouseUp, .rightMouseDragged,
        .otherMouseDown, .otherMouseUp, .otherMouseDragged,
    ]
    private static let explicitInputEvents: [CGEventType] = [
        .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel,
    ]

    @MainActor static var isInstalled: Bool {
        FileManager.default.isExecutableFile(atPath: cliExecutable.path)
            || NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) != nil
            || !NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).isEmpty
    }

    @MainActor static var runningProcessIdentifier: pid_t? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).first?.processIdentifier
    }

    static var hasAccessibility: Bool { AXIsProcessTrusted() }

    private static var cliExecutable: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/agy")
    }

    static func captureFromCLI() async -> Result<AntigravityUsageSnapshot, ReadFailure> {
        for delay in [2, 4] {
            let result = await runQuotaCommand()
            switch result {
            case .failure(.cliTimedOut), .failure(.cliFailed):
                logger.notice("Retrying Antigravity CLI quota lookup in \(delay) seconds")
                do {
                    try await Task.sleep(for: .seconds(delay))
                } catch {
                    return .failure(.interrupted)
                }
            default:
                return result
            }
        }
        return await runQuotaCommand()
    }

    private static func runQuotaCommand() async -> Result<AntigravityUsageSnapshot, ReadFailure> {
        let executable = cliExecutable
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { return .failure(.cliUnavailable) }
        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("openisland-quota-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: temporaryDirectory, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
            defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
            let outputURL = temporaryDirectory.appendingPathComponent("usage.json")
            try Data().write(to: outputURL)
            let output = try FileHandle(forUpdating: outputURL)
            defer { try? output.close() }
            let diagnosticURL = temporaryDirectory.appendingPathComponent("exit.txt")
            try Data().write(to: diagnosticURL)
            let diagnostics = try FileHandle(forUpdating: diagnosticURL)
            defer { try? diagnostics.close() }

            let process = Process()
            process.executableURL = executable
            process.arguments = ["usage", "--json"]
            process.currentDirectoryURL = temporaryDirectory
            process.environment = cliEnvironment()
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = output
            process.standardError = diagnostics
            try Task.checkCancellation()
            try process.run()
            defer { if process.isRunning { process.terminate() } }

            let deadline = ContinuousClock.now.advanced(by: .seconds(60))
            while process.isRunning {
                guard ContinuousClock.now < deadline else { return .failure(.cliTimedOut) }
                try await Task.sleep(for: .milliseconds(200))
            }
            guard process.terminationStatus == 0 else {
                try diagnostics.seek(toOffset: 0)
                let details = try diagnostics.read(upToCount: 4096) ?? Data()
                let category = cliDiagnosticCategory(details)
                logger.notice("Antigravity CLI exited with status \(process.terminationStatus), category: \(category, privacy: .public)")
                return .failure(.cliFailed)
            }
            try output.seek(toOffset: 0)
            let maximumSize = 64 * 1024
            guard let data = try output.read(upToCount: maximumSize + 1), data.count <= maximumSize,
                  let snapshot = AntigravityUsageSnapshot.parseCLI(data) else {
                return .failure(.cliResponseInvalid)
            }
            return .success(snapshot)
        } catch is CancellationError {
            return .failure(.interrupted)
        } catch {
            return .failure(.cliFailed)
        }
    }

    private static func cliDiagnosticCategory(_ data: Data) -> String {
        let message = String(decoding: data, as: UTF8.self).lowercased()
        if ["timeout", "connection", "proxy", "eof", "deadline", "502", "503"].contains(where: message.contains) {
            return "transport"
        }
        if ["sign in", "login", "unauthorized"].contains(where: message.contains) { return "account" }
        return data.isEmpty ? "no diagnostic" : "unclassified"
    }

    private static func cliEnvironment() -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        // A Finder-launched app does not inherit the shell's proxy variables.
        // Keep the current system HTTPS route when the environment has none.
        if environment["HTTPS_PROXY"] == nil, environment["https_proxy"] == nil,
           let proxies = SCDynamicStoreCopyProxies(nil) as? [String: Any],
           proxies[kSCPropNetProxiesHTTPSEnable as String] as? Int == 1,
           let host = proxies[kSCPropNetProxiesHTTPSProxy as String] as? String,
           let port = proxies[kSCPropNetProxiesHTTPSPort as String] as? Int {
            var proxy = URLComponents()
            proxy.scheme = "http"
            proxy.host = host
            proxy.port = port
            environment["HTTPS_PROXY"] = proxy.string
        }
        if environment["NO_PROXY"] == nil, environment["no_proxy"] == nil {
            environment["NO_PROXY"] = "localhost,127.0.0.1,::1"
        }
        return environment
    }

    @MainActor private static func canOpenSettings(onDemand: Bool) -> Bool {
        guard MuseUsageBridge.canOpenSettings(onDemand: true) else { return false }
        return onDemand || idleInputEvents.allSatisfy {
            CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) >= minimumIdleSeconds
        }
    }

    @MainActor
    static func refreshByOpeningSettings(
        processIdentifier: pid_t,
        onDemand: Bool
    ) async -> Result<AntigravityUsageSnapshot, ReadFailure> {
        let startedAt = ContinuousClock.now
        let canSessionInteract: @MainActor @Sendable () -> Bool = {
            !Task.isCancelled && canOpenSettings(onDemand: onDemand)
        }
        guard AXIsProcessTrusted() else { return .failure(.accessibilityNotGranted) }
        guard canSessionInteract(),
              let foreground = NSWorkspace.shared.frontmostApplication,
              MuseUsageBridge.reserveSettingsInteraction() else {
            logger.notice(
                "Antigravity usage exited at entry_guard (manual: \(onDemand), frontPID: \(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1), elapsedMs: \(elapsedMilliseconds(since: startedAt)))"
            )
            return .failure(onDemand ? .interrupted : .waitingForIdle)
        }
        defer { MuseUsageBridge.finishSettingsInteraction() }

        let initialFrontPID = foreground.processIdentifier
        let restoreTarget = UsageSettingsActivation.resolveRestoreTarget(
            from: foreground,
            excluding: processIdentifier
        )

        let existingSettings = await Task.detached(priority: .utility) {
            let visible = settings(in: applicationElement(processIdentifier))
            return (isOpen: visible.models != nil, showsUsage: visible.showsUsage)
        }.value
        let currentFrontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
        let canProceedAfterProbe = canSessionInteract() && (onDemand || currentFrontPID == initialFrontPID)
        guard canProceedAfterProbe else {
            logger.notice(
                "Antigravity usage exited at after_probe (manual: \(onDemand), initialPID: \(initialFrontPID), frontPID: \(currentFrontPID), elapsedMs: \(elapsedMilliseconds(since: startedAt)))"
            )
            return .failure(onDemand ? .interrupted : .waitingForIdle)
        }

        if existingSettings.isOpen {
            // Preserve a Settings panel that the user opened, including its active tab on automatic checks.
            guard onDemand || existingSettings.showsUsage else { return .failure(.settingsInUse) }
            let canContinueExisting: @MainActor @Sendable () -> Bool = {
                canSessionInteract() && (onDemand || NSWorkspace.shared.frontmostApplication?.processIdentifier == initialFrontPID)
            }
            return await readOpenSettings(
                processIdentifier: processIdentifier,
                selectModels: onDemand,
                canContinue: canContinueExisting,
                canPress: canContinueExisting
            )
        }

        let target = NSRunningApplication(processIdentifier: processIdentifier)
        let wasHidden = target?.isHidden == true
        let activated = await UsageSettingsActivation.activateForSettingsCheck(
            processIdentifier: processIdentifier,
            bundleIdentifier: bundleIdentifier,
            application: applicationElement(processIdentifier),
            canInteract: canSessionInteract,
            logger: logger
        )

        let canOperateTemporarySettings: @MainActor @Sendable () -> Bool = {
            canSessionInteract() && NSWorkspace.shared.frontmostApplication?.processIdentifier == processIdentifier
        }
        var cleanupGuardStarted = ContinuousClock.now
        let hasNoNewExplicitInput: @MainActor @Sendable () -> Bool = {
            guard onDemand else { return true }
            // Ignore the card click and synthetic shortcut; only veto cleanup if
            // the user types, clicks, or scrolls after Settings opens.
            let elapsed = cleanupGuardStarted.duration(to: .now).components
            let elapsedSeconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            guard elapsedSeconds > 0.35 else { return true }
            return explicitInputEvents.allSatisfy {
                CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) >= (elapsedSeconds - 0.35)
            }
        }
        let canCleanupSession: @MainActor @Sendable () -> Bool = {
            canSessionInteract() && hasNoNewExplicitInput()
        }
        let canCloseTemporarySettings: @MainActor @Sendable () -> Bool = {
            canCleanupSession() && NSWorkspace.shared.frontmostApplication?.processIdentifier == processIdentifier
        }

        var openedSettings = false
        let result: Result<AntigravityUsageSnapshot, ReadFailure>
        if activated, canOperateTemporarySettings() {
            openedSettings = await Task.detached(priority: .utility) {
                await pressSidebarSettings(processIdentifier: processIdentifier, canPress: canOperateTemporarySettings)
            }.value
            if openedSettings {
                logger.notice("Opened Antigravity Settings using its sidebar button")
            } else if await openSettingsFromMenuBar(processIdentifier: processIdentifier, canPress: canOperateTemporarySettings) {
                openedSettings = true
                logger.notice("Opened Antigravity Settings using the menu bar")
            } else if onDemand, canOperateTemporarySettings() {
                // Older versions may only expose the keyboard shortcut.
                for down in [true, false] {
                    let key = CGEvent(keyboardEventSource: nil, virtualKey: 43, keyDown: down)
                    key?.flags = .maskCommand
                    key?.postToPid(processIdentifier)
                }
                openedSettings = true
                logger.notice("Opened Antigravity Settings using Cmd+,")
            }

            if openedSettings {
                cleanupGuardStarted = .now
                let canContinueRead: @MainActor @Sendable () -> Bool = {
                    onDemand ? canSessionInteract() : canOperateTemporarySettings()
                }
                result = await readOpenSettings(
                    processIdentifier: processIdentifier,
                    selectModels: true,
                    canContinue: canContinueRead,
                    canPress: canOperateTemporarySettings
                )
            } else {
                let failure: ReadFailure = canOperateTemporarySettings() ? .settingsOpenFailed : .interrupted
                logger.notice(
                    "Antigravity usage exited at open_settings_failed (manual: \(onDemand), reason: \(failure.rawValue, privacy: .public), frontPID: \(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1), elapsedMs: \(elapsedMilliseconds(since: startedAt)))"
                )
                result = .failure(failure)
            }
        } else {
            let failure: ReadFailure = canSessionInteract() ? .activationFailed : .interrupted
            logger.notice(
                "Antigravity usage exited at activation_failed (manual: \(onDemand), activated: \(activated), reason: \(failure.rawValue, privacy: .public), frontPID: \(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1), elapsedMs: \(elapsedMilliseconds(since: startedAt)))"
            )
            result = .failure(failure)
        }

        if case .success = result {
            logger.notice("Read Antigravity quotas from the temporary Settings panel")
        } else if case .failure(let reason) = result, openedSettings {
            logger.notice(
                "Antigravity usage exited at read_failed (manual: \(onDemand), reason: \(reason.rawValue, privacy: .public), frontPID: \(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1), elapsedMs: \(elapsedMilliseconds(since: startedAt)))"
            )
        }

        if openedSettings {
            if canCloseTemporarySettings() {
                let closed = await Task.detached(priority: .utility) {
                    await closeVisibleSettings(processIdentifier: processIdentifier, canPress: canCloseTemporarySettings)
                }.value
                if closed {
                    logger.notice("Closed Antigravity Settings after the usage check")
                } else if canCloseTemporarySettings() {
                    logger.error("Could not close Antigravity Settings after the usage check")
                }
            } else {
                logger.notice(
                    "Antigravity stopped interacting with Settings after user activity (stage: cleanup_skipped, frontPID: \(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1), elapsedMs: \(elapsedMilliseconds(since: startedAt)))"
                )
            }
        }

        if canCleanupSession(),
           NSWorkspace.shared.frontmostApplication?.processIdentifier == processIdentifier {
            await UsageSettingsActivation.restoreForeground(
                processIdentifier: processIdentifier,
                foreground: foreground,
                canInteract: canCleanupSession,
                logger: logger
            )
        }

        let expectedRestoredPID = restoreTarget?.processIdentifier ?? initialFrontPID
        if wasHidden, canCleanupSession(),
           NSWorkspace.shared.frontmostApplication?.processIdentifier == expectedRestoredPID {
            _ = target?.hide()
        }
        return result
    }

    private static func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Int {
        let components = start.duration(to: .now).components
        let seconds = Double(components.seconds) + Double(components.attoseconds) / 1e18
        return Int((seconds * 1000).rounded())
    }

    private enum PollStepOutcome: Sendable {
        case notVisible
        case waiting
        case selectedModels
        case requestedRefresh
        case parsed(AntigravityUsageSnapshot)
    }

    @MainActor
    private static func readOpenSettings(
        processIdentifier: pid_t,
        selectModels: Bool,
        canContinue: @escaping @MainActor @Sendable () -> Bool,
        canPress: @escaping @MainActor @Sendable () -> Bool
    ) async -> Result<AntigravityUsageSnapshot, ReadFailure> {
        var sawSettings = false
        var selectedModels = false
        var requestedRefresh = false
        let deadline = ContinuousClock.now.advanced(by: .seconds(7))
        while !Task.isCancelled, canContinue(), ContinuousClock.now < deadline {
            let maySelectModels = selectModels && !selectedModels
            let didRequestRefresh = requestedRefresh
            let step = await Task.detached(priority: .utility) {
                await pollSettingsStep(
                    processIdentifier: processIdentifier,
                    selectModels: maySelectModels,
                    requestedRefresh: didRequestRefresh,
                    canPress: canPress
                )
            }.value
            guard !Task.isCancelled, canContinue() else { return .failure(.interrupted) }
            switch step {
            case .notVisible:
                break
            case .waiting:
                sawSettings = true
            case .selectedModels:
                sawSettings = true
                selectedModels = true
            case .requestedRefresh:
                sawSettings = true
                requestedRefresh = true
                logger.notice("Requested fresh quota data from Antigravity")
            case .parsed(let snapshot):
                return .success(snapshot)
            }
            try? await Task.sleep(for: .milliseconds(300))
        }
        if Task.isCancelled || !canContinue() { return .failure(.interrupted) }
        if !sawSettings { return .failure(.settingsOpenFailed) }
        return .failure(.quotasNotParsed)
    }

    private static func pollSettingsStep(
        processIdentifier: pid_t,
        selectModels: Bool,
        requestedRefresh: Bool,
        canPress: @MainActor @Sendable () -> Bool
    ) async -> PollStepOutcome {
        let application = applicationElement(processIdentifier)
        let visible = settings(in: application)
        guard let models = visible.models else { return .notVisible }

        if let refresh = visible.refresh {
            guard attribute(kAXEnabledAttribute, of: refresh) as? Bool != false else { return .waiting }
            if !requestedRefresh {
                guard await canPress(), AXUIElementPerformAction(refresh, kAXPressAction as CFString) == .success else {
                    return .waiting
                }
                return .requestedRefresh
            }
        } else if requestedRefresh {
            return .waiting
        }

        if let parsed = AntigravityUsageSnapshot.parse(visible.labels) {
            return .parsed(parsed)
        }
        if visible.refresh == nil, selectModels, await canPress(),
           AXUIElementPerformAction(models, kAXPressAction as CFString) == .success {
            return .selectedModels
        }
        return .waiting
    }

    private static func pressSidebarSettings(
        processIdentifier: pid_t,
        canPress: @MainActor @Sendable () -> Bool
    ) async -> Bool {
        let application = applicationElement(processIdentifier)
        for attempt in 0..<3 {
            guard await canPress() else { return false }
            let focusedWindow = elementAttribute(kAXFocusedWindowAttribute, of: application)
            let windows = attribute(kAXWindowsAttribute, of: application) as? [AXUIElement] ?? []
            var candidates: [AXUIElement] = []
            if let focusedWindow {
                candidates.append(focusedWindow)
            }
            for window in windows where !candidates.contains(where: { CFEqual($0, window) }) {
                candidates.append(window)
            }
            for window in candidates {
                guard let button = findNearRoot(of: window, matching: { node in
                    attribute(kAXRoleAttribute, of: node) as? String == kAXButtonRole
                        && label(of: node) == "Settings"
                }) else { continue }
                return await canPress() && AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
            }
            if attempt < 2 {
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        return false
    }

    @MainActor
    private static func openSettingsFromMenuBar(
        processIdentifier: pid_t,
        canPress: () -> Bool
    ) async -> Bool {
        guard !Task.isCancelled, canPress() else { return false }
        let application = applicationElement(processIdentifier)
        guard let menuBar = elementAttribute(kAXMenuBarAttribute, of: application) else { return false }
        let menuBarItems = (attribute(kAXChildrenAttribute, of: menuBar) as? [AXUIElement] ?? [])
            .filter { attribute(kAXRoleAttribute, of: $0) as? String == kAXMenuBarItemRole }
        let appMenu = menuBarItems.first(where: { label(of: $0)?.caseInsensitiveCompare("Antigravity") == .orderedSame })
            ?? (menuBarItems.count > 1 ? menuBarItems[1] : menuBarItems.first)
        guard let appMenu else { return false }

        func findSettingsMenuItem() -> AXUIElement? {
            findNearRoot(of: appMenu, matching: { node in
                guard attribute(kAXRoleAttribute, of: node) as? String == kAXMenuItemRole,
                      let rawLabel = label(of: node) else { return false }
                let normalized = rawLabel
                    .replacingOccurrences(of: "…", with: "")
                    .replacingOccurrences(of: "...", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return normalized.caseInsensitiveCompare("Settings") == .orderedSame
            })
        }

        func pressMenuItem(_ item: AXUIElement) -> Bool {
            guard !Task.isCancelled, canPress() else { return false }
            let result = AXUIElementPerformAction(item, kAXPressAction as CFString)
            return result == .success || result == .cannotComplete
        }

        if let item = findSettingsMenuItem(), pressMenuItem(item) {
            return true
        }

        guard !Task.isCancelled, canPress(),
              AXUIElementPerformAction(appMenu, kAXPressAction as CFString) == .success else { return false }
        defer {
            if canPress() { _ = AXUIElementPerformAction(appMenu, kAXCancelAction as CFString) }
        }
        for _ in 0..<4 {
            guard !Task.isCancelled, canPress() else { return false }
            if let item = findSettingsMenuItem() {
                return pressMenuItem(item)
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    private static func closeVisibleSettings(
        processIdentifier: pid_t,
        canPress: @MainActor @Sendable () -> Bool
    ) async -> Bool {
        let application = applicationElement(processIdentifier)
        let visible = settings(in: application)
        guard let close = visible.close, await canPress() else { return false }
        return AXUIElementPerformAction(close, kAXPressAction as CFString) == .success
    }

    private static func applicationElement(_ pid: pid_t) -> AXUIElement {
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, 0.2)
        _ = AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        return element
    }

    private struct VisibleSettings {
        var models: AXUIElement?
        var close: AXUIElement?
        var refresh: AXUIElement?
        var labels: [String] = []

        var showsUsage: Bool {
            refresh != nil || AntigravityUsageSnapshot.parse(labels) != nil
        }
    }

    private static func settings(in application: AXUIElement) -> VisibleSettings {
        let windows = attribute(kAXWindowsAttribute, of: application) as? [AXUIElement] ?? []
        return settings(in: windows, focusing: application)
    }

    private static func settings(in windows: [AXUIElement], focusing application: AXUIElement) -> VisibleSettings {
        // Antigravity embeds Settings in its main window. Prefer the focused
        // dialog so the conversation tree cannot consume the scan budget.
        if let dialog = focusedSettingsDialog(in: application) {
            let visible = scanSettings(in: dialog)
            if visible.models != nil { return visible }
        }

        // Standalone Settings windows still take priority over workspaces.
        let orderedWindows = windows.sorted { lhs, rhs in
            windowLooksLikeSettings(lhs) && !windowLooksLikeSettings(rhs)
        }

        for window in orderedWindows {
            let dialog = findNearRoot(of: window, matching: isSettingsDialog)
            var visible = scanSettings(in: dialog ?? window)
            if visible.models != nil {
                if visible.close == nil, windowLooksLikeSettings(window) {
                    visible.close = elementAttribute(kAXCloseButtonAttribute, of: window)
                }
                return visible
            }
        }
        return VisibleSettings()
    }

    private static func focusedSettingsDialog(in application: AXUIElement) -> AXUIElement? {
        var ancestor = elementAttribute(kAXFocusedUIElementAttribute, of: application)
        for _ in 0..<16 {
            guard let node = ancestor else { break }
            if isSettingsDialog(node) { return node }
            ancestor = elementAttribute(kAXParentAttribute, of: node)
        }
        return nil
    }

    private static func isSettingsDialog(_ node: AXUIElement) -> Bool {
        let role = attribute(kAXRoleAttribute, of: node) as? String
        return (role == kAXGroupRole || role == kAXSheetRole) && label(of: node) == "Settings"
    }

    private static func findNearRoot(of root: AXUIElement, matching matches: (AXUIElement) -> Bool) -> AXUIElement? {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(600))
        var queue = [root]
        var index = 0
        while index < queue.count, index < 1_500, ContinuousClock.now < deadline {
            let node = queue[index]
            index += 1
            if matches(node) { return node }
            let children = attribute(kAXChildrenAttribute, of: node) as? [AXUIElement] ?? []
            queue.append(contentsOf: children)
        }
        return nil
    }

    private static func scanSettings(in root: AXUIElement) -> VisibleSettings {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(1_200))
        var stack = [root]
        var visible = VisibleSettings()
        var closeBeforeModels: AXUIElement?
        var closeAfterModels: AXUIElement?
        var count = 0

        while let node = stack.popLast(), count < 10_000, ContinuousClock.now < deadline {
            count += 1
            let role = attribute(kAXRoleAttribute, of: node) as? String
            if role == kAXButtonRole {
                switch label(of: node) {
                case "Models": visible.models = node
                case "Refresh quota and credits data": visible.refresh = node
                case "Close" where visible.models == nil: closeBeforeModels = node
                case "Close" where closeAfterModels == nil: closeAfterModels = node
                default: break
                }
            } else if role == kAXStaticTextRole, let label = label(of: node) {
                visible.labels.append(label)
            }
            let children = attribute(kAXChildrenAttribute, of: node) as? [AXUIElement] ?? []
            stack.append(contentsOf: children.reversed())
        }
        visible.close = closeBeforeModels ?? closeAfterModels
        return visible
    }

    private static func label(of element: AXUIElement) -> String? {
        [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute]
            .lazy.compactMap { attribute($0, of: element) as? String }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }

    private static func windowLooksLikeSettings(_ window: AXUIElement) -> Bool {
        for name in [kAXTitleAttribute, kAXDescriptionAttribute] {
            if let value = attribute(name, of: window) as? String,
               value.localizedCaseInsensitiveContains("Settings") {
                return true
            }
        }
        return false
    }

    private static func elementAttribute(_ name: String, of element: AXUIElement) -> AXUIElement? {
        guard let value = attribute(name, of: element),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }
}
