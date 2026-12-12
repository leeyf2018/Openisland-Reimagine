import AppKit
import ApplicationServices
import Foundation
import OpenIslandCore
import OSLog

/// Reads WorkBuddy's own, freshly fetched balance through macOS Accessibility.
/// This deliberately avoids WorkBuddy's private daemon token and private RPC.
enum WorkBuddyUsageBridge {
    static let pollingInterval: Duration = .seconds(3_600)
    static let maxReadingAge: TimeInterval = 3_600

    private static let bundleIdentifiers = [
        "com.tencent.workbuddy.mac",
        "com.workbuddy.workbuddy",
    ]
    private static let logger = Logger(subsystem: "app.openisland.dev", category: "WorkBuddyUsage")
    private static let maxNodesPerWindow = 10_000
    private static let maxDepth = 45
    private static let perWindowTimeout: Duration = .milliseconds(1_500)
    private static let electronAccessibilityWarmupDelay: TimeInterval = 0.25
    private static let explicitInputEvents: [CGEventType] = [
        .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel,
    ]

    @MainActor
    static func runningProcessIdentifier() -> pid_t? {
        runningApplication()?.processIdentifier
    }

    @MainActor
    static func runningApplication() -> NSRunningApplication? {
        bundleIdentifiers.lazy.compactMap { bundleIdentifier in
            NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).first
        }.first
    }

    @MainActor
    static func isApplicationActive() -> Bool {
        runningApplication()?.isActive == true
    }

    /// A forced refresh is user initiated, so it is the right moment to show
    /// macOS's one-time Accessibility permission prompt. Passive polling never
    /// prompts or steals focus.
    static func ensureAccessibilityPermission(prompt: Bool) -> Bool {
        guard prompt else { return AXIsProcessTrusted() }
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    /// 100% silent passive capture: reads any already-visible WorkBuddy popover
    /// or Settings → Plan & Credits view without activating or clicking anything.
    static func capturePassive(processIdentifier: pid_t) -> WorkBuddyUsageSnapshot? {
        guard AXIsProcessTrusted() else { return nil }
        let application = applicationElement(processIdentifier)
        let nodes = preparedAccessibilityNodes(from: application)
        guard let points = balance(from: nodes) else { return nil }
        return WorkBuddyUsageSnapshot(
            source: "workbuddy-visible-ui",
            capturedAt: .now,
            pointsRemaining: points
        )
    }

    /// User-triggered refresh: reads an already-open balance (pressing WorkBuddy's
    /// Refresh button if present), or briefly activates WorkBuddy to open the
    /// account popover / Settings → Plan & Credits, reads the live balance,
    /// closes the temporary UI, and restores the previous external foreground app.
    @MainActor
    static func refreshOnDemand(
        processIdentifier: pid_t,
        restoreForegroundOnCompletion: Bool = true
    ) async -> WorkBuddyUsageSnapshot? {
        guard !Task.isCancelled,
              AXIsProcessTrusted(),
              MuseUsageBridge.canOpenSettings(onDemand: true),
              let foreground = NSWorkspace.shared.frontmostApplication,
              let targetApp = NSRunningApplication(processIdentifier: processIdentifier),
              MuseUsageBridge.reserveSettingsInteraction() else {
            return nil
        }
        defer { MuseUsageBridge.finishSettingsInteraction() }

        let targetBundleID = targetApp.bundleIdentifier ?? bundleIdentifiers[0]
        let openingStarted = ContinuousClock.now
        let canContinue = {
            guard MuseUsageBridge.canOpenSettings(onDemand: true) else { return false }
            let elapsed = openingStarted.duration(to: .now).components
            let elapsedSeconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            guard elapsedSeconds > 0.15 else { return true }
            return explicitInputEvents.allSatisfy {
                CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) >= (elapsedSeconds - 0.15)
            }
        }

        // Fast path: if the user already has the popover or Plan & Credits open,
        // refresh in-place and leave it open.
        let alreadyOpenOutcome = await Task.detached(priority: .utility) {
            tryPassiveWithOptionalRefresh(processIdentifier: processIdentifier)
        }.value
        if alreadyOpenOutcome.didPressRefresh {
            try? await Task.sleep(for: .milliseconds(1_200))
            guard !Task.isCancelled else { return nil }
            if let fresh = await Task.detached(priority: .utility, operation: {
                capturePassive(processIdentifier: processIdentifier)
            }).value {
                logger.notice("Refreshed WorkBuddy balance from already-open UI")
                return fresh
            }
        }
        if let existing = alreadyOpenOutcome.snapshot {
            logger.notice("Read WorkBuddy balance from already-open UI")
            return existing
        }

        guard await UsageSettingsActivation.activateForSettingsCheck(
            processIdentifier: processIdentifier,
            bundleIdentifier: targetBundleID,
            application: applicationElement(processIdentifier),
            canInteract: canContinue,
            logger: logger
        ) else {
            if restoreForegroundOnCompletion {
                await UsageSettingsActivation.restoreForeground(
                    processIdentifier: processIdentifier,
                    foreground: foreground,
                    canInteract: canContinue,
                    logger: logger
                )
            }
            return nil
        }

        // Path A: Try opening the bottom-left avatar popover and reading balance.
        var snapshot: WorkBuddyUsageSnapshot?
        let triggerCount = await Task.detached(priority: .utility) {
            accountTriggerCount(processIdentifier: processIdentifier)
        }.value

        for index in 0..<min(triggerCount, 5) {
            guard !Task.isCancelled, canContinue() else { break }
            let pressed = await Task.detached(priority: .utility) {
                pressAccountTrigger(processIdentifier: processIdentifier, index: index)
            }.value
            guard pressed else { continue }

            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { break }

            let outcome = await Task.detached(priority: .utility) {
                tryPassiveWithOptionalRefresh(processIdentifier: processIdentifier)
            }.value

            var resolved = outcome.snapshot
            if outcome.didPressRefresh {
                try? await Task.sleep(for: .milliseconds(1_200))
                if !Task.isCancelled,
                   let refreshed = await Task.detached(priority: .utility, operation: {
                       capturePassive(processIdentifier: processIdentifier)
                   }).value {
                    resolved = refreshed
                }
            }

            if canContinue() {
                _ = await Task.detached(priority: .utility) {
                    closePopover(processIdentifier: processIdentifier, triggerIndex: index)
                }.value
            }

            if let resolved {
                snapshot = WorkBuddyUsageSnapshot(
                    source: "workbuddy-live-refresh",
                    capturedAt: resolved.capturedAt ?? .now,
                    pointsRemaining: resolved.pointsRemaining
                )
                logger.notice("Read WorkBuddy balance from temporary account popover")
                break
            }
        }

        // Path B: Deterministic fallback via Cmd+, → Plan & Credits (套餐与积分).
        if snapshot == nil, !Task.isCancelled, canContinue(),
           NSWorkspace.shared.frontmostApplication?.processIdentifier == processIdentifier {
            for down in [true, false] {
                let key = CGEvent(keyboardEventSource: nil, virtualKey: 43, keyDown: down)
                key?.flags = .maskCommand
                key?.postToPid(processIdentifier)
            }
            logger.notice("Requested WorkBuddy Settings for a usage check")
            try? await Task.sleep(for: .milliseconds(450))

            var selectedPlanTab = false
            var sawSettings = false
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !Task.isCancelled, ContinuousClock.now < deadline {
                guard canContinue(),
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == processIdentifier else {
                    break
                }
                let allowPress = !selectedPlanTab
                let step = await Task.detached(priority: .utility) {
                    pollSettingsForCredits(processIdentifier: processIdentifier, pressPlanTabIfNeeded: allowPress)
                }.value
                switch step {
                case .found(let found):
                    sawSettings = true
                    snapshot = found
                case .selectedTab:
                    sawSettings = true
                    selectedPlanTab = true
                case .settingsVisible:
                    sawSettings = true
                case .notVisible:
                    break
                }
                if snapshot != nil { break }
                try? await Task.sleep(for: .milliseconds(400))
            }

            if snapshot != nil {
                logger.notice("Read WorkBuddy balance from temporary Settings → Plan & Credits")
            }

            if sawSettings, canContinue() {
                let closed = await Task.detached(priority: .utility) {
                    closeSettingsUI(processIdentifier: processIdentifier)
                }.value
                if !closed {
                    for down in [true, false] {
                        let key = CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: down)
                        key?.postToPid(processIdentifier)
                    }
                }
            }
        }

        if restoreForegroundOnCompletion {
            await UsageSettingsActivation.restoreForeground(
                processIdentifier: processIdentifier,
                foreground: foreground,
                canInteract: canContinue,
                logger: logger
            )
        }
        return snapshot
    }

    // MARK: - Detached AX helpers

    private struct PassiveRefreshOutcome: Sendable {
        let snapshot: WorkBuddyUsageSnapshot?
        let didPressRefresh: Bool
    }

    private enum SettingsPollOutcome: Sendable {
        case notVisible
        case settingsVisible
        case selectedTab
        case found(WorkBuddyUsageSnapshot)
    }

    private static func tryPassiveWithOptionalRefresh(processIdentifier: pid_t) -> PassiveRefreshOutcome {
        let application = applicationElement(processIdentifier)
        let nodes = preparedAccessibilityNodes(from: application)
        let points = balance(from: nodes)
        var didPressRefresh = false
        if points != nil, let refreshBtn = refreshButton(in: nodes) {
            didPressRefresh = AXUIElementPerformAction(refreshBtn, kAXPressAction as CFString) == .success
        }
        let snapshot = points.map {
            WorkBuddyUsageSnapshot(source: "workbuddy-visible-ui", capturedAt: .now, pointsRemaining: $0)
        }
        return PassiveRefreshOutcome(snapshot: snapshot, didPressRefresh: didPressRefresh)
    }

    private static func accountTriggerCount(processIdentifier: pid_t) -> Int {
        let application = applicationElement(processIdentifier)
        let nodes = preparedAccessibilityNodes(from: application)
        return accountTriggerCandidates(in: nodes).count
    }

    private static func pressAccountTrigger(processIdentifier: pid_t, index: Int) -> Bool {
        let application = applicationElement(processIdentifier)
        let nodes = preparedAccessibilityNodes(from: application)
        let candidates = accountTriggerCandidates(in: nodes)
        guard candidates.indices.contains(index) else { return false }
        return AXUIElementPerformAction(candidates[index], kAXPressAction as CFString) == .success
    }

    private static func closePopover(processIdentifier: pid_t, triggerIndex: Int) -> Bool {
        let application = applicationElement(processIdentifier)
        let nodes = accessibilityNodes(from: application)
        if let menu = nodes.first(where: { $0.role == (kAXMenuRole as String) || $0.role == (kAXPopoverRole as String) })?.element,
           AXUIElementPerformAction(menu, kAXCancelAction as CFString) == .success {
            return true
        }
        let candidates = accountTriggerCandidates(in: nodes)
        if candidates.indices.contains(triggerIndex),
           AXUIElementPerformAction(candidates[triggerIndex], kAXPressAction as CFString) == .success {
            return true
        }
        return false
    }

    private static func pollSettingsForCredits(
        processIdentifier: pid_t,
        pressPlanTabIfNeeded: Bool
    ) -> SettingsPollOutcome {
        let application = applicationElement(processIdentifier)
        let nodes = preparedAccessibilityNodes(from: application)
        if let points = balance(from: nodes) {
            return .found(
                WorkBuddyUsageSnapshot(
                    source: "workbuddy-settings-refresh",
                    capturedAt: .now,
                    pointsRemaining: points
                )
            )
        }
        let hasSettingsChrome = nodes.contains { node in
            let t = node.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return t == "设置" || t.caseInsensitiveCompare("Settings") == .orderedSame
                || t == "关闭设置" || t.caseInsensitiveCompare("Close settings") == .orderedSame
        }
        if pressPlanTabIfNeeded, let planTab = planAndCreditsButton(in: nodes) {
            if AXUIElementPerformAction(planTab, kAXPressAction as CFString) == .success {
                return .selectedTab
            }
        }
        return hasSettingsChrome ? .settingsVisible : .notVisible
    }

    private static func closeSettingsUI(processIdentifier: pid_t) -> Bool {
        let application = applicationElement(processIdentifier)
        let nodes = accessibilityNodes(from: application)
        if let closeBtn = nodes.first(where: { node in
            node.role == (kAXButtonRole as String) && [
                "关闭设置", "Close settings", "关闭", "Close",
            ].contains { node.text.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare($0) == .orderedSame }
        })?.element {
            return AXUIElementPerformAction(closeBtn, kAXPressAction as CFString) == .success
        }
        return false
    }

    // MARK: - AX traversal & matching

    private static func applicationElement(_ pid: pid_t) -> AXUIElement {
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, 0.2)
        _ = AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        return element
    }

    private struct AccessibilityNode {
        let element: AXUIElement
        let role: String
        let text: String
    }

    /// Electron keeps its web-content accessibility tree disabled until an
    /// assistive client opts in. Without this attribute WorkBuddy exposes only
    /// a handful of native shell nodes.
    private static func preparedAccessibilityNodes(from application: AXUIElement) -> [AccessibilityNode] {
        _ = AXUIElementSetAttributeValue(
            application,
            "AXManualAccessibility" as CFString,
            kCFBooleanTrue
        )

        var nodes = accessibilityNodes(from: application)
        if nodes.count <= 15 {
            Thread.sleep(forTimeInterval: electronAccessibilityWarmupDelay)
            nodes = accessibilityNodes(from: application)
        }
        return nodes
    }

    private static func accessibilityNodes(from application: AXUIElement) -> [AccessibilityNode] {
        let windows = attribute(kAXWindowsAttribute as CFString, of: application) as? [AXUIElement] ?? []
        let roots = windows.isEmpty ? [application] : windows
        var result: [AccessibilityNode] = []

        for window in roots {
            let deadline = ContinuousClock.now.advanced(by: perWindowTimeout)
            var queue: [(AXUIElement, Int)] = [(window, 0)]
            var queueIndex = 0
            var windowCount = 0

            while queueIndex < queue.count, windowCount < maxNodesPerWindow, ContinuousClock.now < deadline {
                let (element, depth) = queue[queueIndex]
                queueIndex += 1
                windowCount += 1

                let role = stringAttribute(kAXRoleAttribute as CFString, of: element) ?? ""
                let text = [
                    stringAttribute(kAXTitleAttribute as CFString, of: element),
                    stringAttribute(kAXDescriptionAttribute as CFString, of: element),
                    stringAttribute(kAXValueAttribute as CFString, of: element),
                ]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")

                result.append(AccessibilityNode(element: element, role: role, text: text))

                guard depth < maxDepth else { continue }
                if let children = attribute(kAXChildrenAttribute as CFString, of: element) as? [AXUIElement] {
                    queue.append(contentsOf: children.map { ($0, depth + 1) })
                }
            }
        }

        return result
    }

    private static func balance(from nodes: [AccessibilityNode]) -> Int? {
        WorkBuddyUsageParser.pointsBalance(from: nodes.map(\.text))
    }

    private static func refreshButton(in nodes: [AccessibilityNode]) -> AXUIElement? {
        nodes.first { node in
            node.role == (kAXButtonRole as String)
                && ["刷新", "Refresh"].contains(node.text.trimmingCharacters(in: .whitespacesAndNewlines))
        }?.element
    }

    private static func planAndCreditsButton(in nodes: [AccessibilityNode]) -> AXUIElement? {
        let clickableRoles: Set<String> = [
            kAXButtonRole as String,
            kAXRadioButtonRole as String,
            kAXMenuItemRole as String,
            "AXTab",
        ]
        return nodes.first { node in
            guard clickableRoles.contains(node.role) else { return false }
            let trimmed = node.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed == "套餐与积分"
                || trimmed == "套餐與積分"
                || trimmed.caseInsensitiveCompare("Plan & Credits") == .orderedSame
        }?.element
    }

    private static func accountTriggerCandidates(in nodes: [AccessibilityNode]) -> [AXUIElement] {
        let exclusions = [
            "消息中心", "扫码", "选择工作空间", "小程序", "新建", "设置", "关闭", "最小化", "全屏",
            "Message", "QR", "workspace", "Mini Program", "New", "Settings", "Close", "Minimize", "Zoom",
        ]
        let triggerRoles: Set<String> = [
            kAXPopUpButtonRole as String,
            kAXButtonRole as String,
        ]
        let candidates = nodes.filter { node in
            guard triggerRoles.contains(node.role) else { return false }
            let trimmed = node.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 40 else { return false }
            return exclusions.contains { trimmed.localizedCaseInsensitiveContains($0) } == false
        }
        // Prefer PopUpButtons or explicit avatar-menu buttons near the bottom/sidebar first.
        let prioritized = candidates.sorted { lhs, rhs in
            let lhsScore = (lhs.role == (kAXPopUpButtonRole as String) ? 2 : 0)
                + (lhs.text.contains("头像") || lhs.text.localizedCaseInsensitiveContains("avatar") ? 2 : 0)
            let rhsScore = (rhs.role == (kAXPopUpButtonRole as String) ? 2 : 0)
                + (rhs.text.contains("头像") || rhs.text.localizedCaseInsensitiveContains("avatar") ? 2 : 0)
            return lhsScore > rhsScore
        }
        return prioritized.map(\.element)
    }

    private static func stringAttribute(_ name: CFString, of element: AXUIElement) -> String? {
        attribute(name, of: element) as? String
    }

    private static func attribute(_ name: CFString, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name, &value) == .success else {
            return nil
        }
        return value
    }
}
