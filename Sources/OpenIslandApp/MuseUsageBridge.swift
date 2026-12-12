import AppKit
import ApplicationServices
import Foundation
import OpenIslandCore
import OSLog

/// Read the Usage card through Muse’s own Settings interface.
enum MuseUsageBridge {
    static let pollingIntervalSeconds = 3_600
    static let maxReadingAge: TimeInterval = 3_600

    enum ReadFailure: String, Error {
        case accessibilityNotGranted
        case windowsUnavailable
        case settingsNotOpen
        case settingsMenuUnavailable
        case activationFailed
        case usageHeadingNotFound
        case usageValueNotFound
        case interrupted
    }

    enum RefreshStatus: Equatable {
        case checking
        case current
        case waitingForMuse
        case waitingForAccessibility
        case waitingForIdle
        case retrying(ReadFailure)

        var detail: String {
            switch self {
            case .checking: "Checking Muse usage"
            case .current: "Passive check every hour"
            case .waitingForMuse: "Waiting for Muse to start"
            case .waitingForAccessibility: "Open Island needs Accessibility permission"
            case .waitingForIdle: "Passive check every hour"
            case .retrying: "Muse usage could not be read yet"
            }
        }
    }

    private static let bundleIdentifier = "com.meta.endo"
    private static let logger = Logger(subsystem: "app.openisland.dev", category: "MuseUsage")
    private static let minimumIdleSeconds: TimeInterval = 45
    private static let anyInput = CGEventType(rawValue: UInt32.max)!
    private static let explicitInputEvents: [CGEventType] = [
        .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel,
    ]

    @MainActor private(set) static var isOpeningSettings = false

    @MainActor
    static func reserveSettingsInteraction() -> Bool {
        guard !isOpeningSettings else { return false }
        isOpeningSettings = true
        return true
    }

    @MainActor
    static func finishSettingsInteraction() {
        isOpeningSettings = false
    }

    @MainActor
    static func runningProcessIdentifier() -> pid_t? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
            .first?.processIdentifier
    }

    static func capture(processIdentifier: pid_t) -> Result<MuseUsageSnapshot, ReadFailure> {
        guard AXIsProcessTrusted() else { return .failure(.accessibilityNotGranted) }

        let application = AXUIElementCreateApplication(processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.2)
        _ = AXUIElementSetAttributeValue(application, "AXManualAccessibility" as CFString, kCFBooleanTrue)

        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        guard let windows = attribute(kAXWindowsAttribute, of: application) as? [AXUIElement] else {
            return .failure(.windowsUnavailable)
        }
        guard let settings = settingsContainer(in: windows, before: deadline) else {
            return .failure(.settingsNotOpen)
        }

        var texts: [String] = []
        var meters: [String: Double] = [:]
        let readingDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        for element in elements(startingAt: [settings], before: readingDeadline) {
            let title = attribute(kAXTitleAttribute, of: element) as? String
            let description = attribute(kAXDescriptionAttribute, of: element) as? String
            let value = attribute(kAXValueAttribute, of: element)
            texts.append(contentsOf: [title, description, value as? String].compactMap { $0 })

            if attribute(kAXRoleAttribute, of: element) as? String == kAXProgressIndicatorRole,
               let label = title ?? description,
               let percentage = percentage(of: element, value: value) {
                meters[label] = percentage
            }
        }

        if let snapshot = MuseUsageParser.snapshot(from: texts) { return .success(snapshot) }
        guard texts.contains(where: {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare("Usage") == .orderedSame
        }) else { return .failure(.usageHeadingNotFound) }

        // Muse exposes a labeled accessibility progress indicator beside its
        // percentage text. Match the indicator to the visible quota plan.
        if let plan = texts.lazy.compactMap(MuseUsageParser.planName(from:)).first,
           let percentage = meters[plan],
           let snapshot = MuseUsageParser.snapshot(from: texts + ["\(percentage)% used"]) {
            return .success(snapshot)
        }
        return .failure(.usageValueNotFound)
    }

    private static func percentage(of element: AXUIElement, value: CFTypeRef?) -> Double? {
        guard let value = value as? NSNumber,
              let minimum = attribute(kAXMinValueAttribute, of: element) as? NSNumber,
              let maximum = attribute(kAXMaxValueAttribute, of: element) as? NSNumber else { return nil }
        let span = maximum.doubleValue - minimum.doubleValue
        guard span > 0 else { return nil }
        let percentage = (value.doubleValue - minimum.doubleValue) / span * 100
        return (0...100).contains(percentage) ? percentage : nil
    }

    @MainActor
    static func canOpenSettings(onDemand: Bool = false) -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              session["kCGSSessionOnConsoleKey"] as? Bool == true,
              session["CGSSessionScreenIsLocked"] as? Bool != true,
              CGDisplayIsAsleep(CGMainDisplayID()) == 0,
              let foreground = NSWorkspace.shared.frontmostApplication,
              foreground.bundleIdentifier != "com.apple.loginwindow",
              foreground.bundleIdentifier != "com.apple.ScreenSaver.Engine" else { return false }
        return onDemand || secondsSinceLastInput >= minimumIdleSeconds
    }

    private static var secondsSinceLastInput: TimeInterval {
        CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: anyInput)
    }

    @MainActor
    static func refreshByOpeningSettings(
        processIdentifier: pid_t,
        onDemand: Bool,
        restoreForegroundOnCompletion: Bool = true
    ) async -> Result<MuseUsageSnapshot, ReadFailure> {
        let canInteract = { canOpenSettings(onDemand: onDemand) }
        guard !Task.isCancelled, canInteract(), AXIsProcessTrusted(),
              let foreground = NSWorkspace.shared.frontmostApplication, reserveSettingsInteraction() else {
            return .failure(.interrupted)
        }

        defer { finishSettingsInteraction() }

        let application = AXUIElementCreateApplication(processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.2)
        _ = AXUIElementSetAttributeValue(application, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        // The panel could already belong to the user by the time the Mac is idle.
        if visibleSettings(in: application) != nil {
            return await Task.detached(priority: .utility) {
                capture(processIdentifier: processIdentifier)
            }.value
        }

        guard !Task.isCancelled, canInteract(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == foreground.processIdentifier else {
            return .failure(.interrupted)
        }
        let openingStarted = ContinuousClock.now
        let canContinue = {
            guard canInteract() else { return false }
            guard onDemand else { return true }
            // A pointer move or mouse-up from the refresh click should not
            // leave Settings open. A new click, key or scroll takes priority.
            let elapsed = openingStarted.duration(to: .now).components
            let elapsedSeconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            guard elapsedSeconds > 0.15 else { return true }
            return explicitInputEvents.allSatisfy {
                CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) >= (elapsedSeconds - 0.15)
            }
        }
        // A background menu item can acknowledge AXPress without creating the
        // embedded panel. Activate the existing Muse process before using it.
        guard await UsageSettingsActivation.activateForSettingsCheck(
            processIdentifier: processIdentifier,
            bundleIdentifier: bundleIdentifier,
            application: application,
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
            return .failure(Task.isCancelled || !canContinue() ? .interrupted : .activationFailed)
        }
        guard !Task.isCancelled, canContinue(),
              let menuBar = elementAttribute(kAXMenuBarAttribute, of: application),
              let appMenu = children(of: menuBar).first(where: {
                  matches($0, role: kAXMenuBarItemRole, title: "Muse")
              }),
              await openSettings(from: appMenu, canInteract: canContinue) else {
            if restoreForegroundOnCompletion {
                await UsageSettingsActivation.restoreForeground(
                    processIdentifier: processIdentifier,
                    foreground: foreground,
                    canInteract: canContinue,
                    logger: logger
                )
            }
            return .failure(Task.isCancelled || !canContinue() ? .interrupted : .settingsMenuUnavailable)
        }
        logger.notice("Requested Muse Settings for a usage check (manual: \(onDemand))")
        let deadline = ContinuousClock.now.advanced(by: .seconds(12))
        var reading: Result<MuseUsageSnapshot, ReadFailure> = .failure(.settingsNotOpen)
        repeat {
            try? await Task.sleep(for: .milliseconds(500))
            // The read itself is passive. In a manual refresh new input only
            // vetoes cleanup, so the card can still publish the real result.
            guard !Task.isCancelled, canInteract() else {
                reading = .failure(.interrupted)
                break
            }
            reading = await Task.detached(priority: .utility) {
                capture(processIdentifier: processIdentifier)
            }.value
            switch reading {
            case .success, .failure(.accessibilityNotGranted), .failure(.interrupted):
                break
            default:
                continue
            }
            break
        } while ContinuousClock.now < deadline

        if case .success = reading {
            logger.notice("Read Muse quota from the temporary Settings panel")
        }
        await closeSettingsAfterRefresh(
            application,
            processIdentifier: processIdentifier,
            foreground: foreground,
            canInteract: canContinue,
            restoreForegroundOnCompletion: restoreForegroundOnCompletion
        )
        return reading
    }

    @MainActor
    private static func openSettings(from appMenu: AXUIElement, canInteract: () -> Bool) async -> Bool {
        func settingsItem() -> AXUIElement? {
            elements(startingAt: [appMenu], before: .now.advanced(by: .milliseconds(400)))
                .first { matches($0, role: kAXMenuItemRole, title: "Settings") }
        }
        func pressSettings(_ item: AXUIElement) -> Bool {
            guard !Task.isCancelled, canInteract() else { return false }
            let result = AXUIElementPerformAction(item, kAXPressAction as CFString)
            return result == .success || result == .cannotComplete
        }
        if let item = settingsItem(), pressSettings(item) { return true }

        // Some versions only expose menu items after the menu is opened.
        guard !Task.isCancelled, canInteract(),
              AXUIElementPerformAction(appMenu, kAXPressAction as CFString) == .success else { return false }
        defer {
            if canInteract() { _ = AXUIElementPerformAction(appMenu, kAXCancelAction as CFString) }
        }
        for _ in 0..<4 {
            guard !Task.isCancelled, canInteract() else { return false }
            if let item = settingsItem() { return pressSettings(item) }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    @MainActor
    private static func closeSettingsAfterRefresh(
        _ application: AXUIElement,
        processIdentifier: pid_t,
        foreground: NSRunningApplication,
        canInteract: () -> Bool,
        restoreForegroundOnCompletion: Bool
    ) async {
        guard canInteract() else {
            logger.notice("Muse Settings left open after user activity")
            return
        }
        if let settings = visibleSettings(in: application) {
            let close = elements(startingAt: [settings], before: .now.advanced(by: .seconds(1)))
                .first { matches($0, role: kAXButtonRole, title: "Close") }
                ?? elementAttribute(kAXCloseButtonAttribute, of: settings)
            guard canInteract() else { return }
            if let close, AXUIElementPerformAction(close, kAXPressAction as CFString) == .success {
                logger.notice("Closed Muse Settings after the usage check")
            } else {
                logger.error("Could not close Muse Settings after the usage check")
            }
        }
        if restoreForegroundOnCompletion {
            await UsageSettingsActivation.restoreForeground(
                processIdentifier: processIdentifier,
                foreground: foreground,
                canInteract: canInteract,
                logger: logger
            )
        }
    }

    private static func visibleSettings(in application: AXUIElement) -> AXUIElement? {
        let windows = attribute(kAXWindowsAttribute, of: application) as? [AXUIElement] ?? []
        return settingsContainer(in: windows, before: .now.advanced(by: .seconds(1)))
    }

    private static func matches(_ element: AXUIElement, role: String, title: String) -> Bool {
        guard attribute(kAXRoleAttribute, of: element) as? String == role else { return false }
        return [kAXTitleAttribute, kAXDescriptionAttribute].contains { name in
            guard let label = attribute(name, of: element) as? String else { return false }
            return label.replacingOccurrences(of: "…", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(title) == .orderedSame
        }
    }

    private static func children(of element: AXUIElement) -> [AXUIElement] {
        attribute(kAXChildrenAttribute, of: element) as? [AXUIElement] ?? []
    }

    private static func settingsContainer(
        in windows: [AXUIElement],
        before deadline: ContinuousClock.Instant
    ) -> AXUIElement? {
        for element in elements(startingAt: windows, before: deadline) {
            let role = attribute(kAXRoleAttribute, of: element) as? String
            guard role == kAXWindowRole || role == kAXGroupRole || role == kAXSheetRole
                    || role == "AXDialog" else { continue }

            for name in [kAXTitleAttribute, kAXDescriptionAttribute] {
                if let label = attribute(name, of: element) as? String,
                   label.trimmingCharacters(in: .whitespacesAndNewlines)
                    .caseInsensitiveCompare("Settings") == .orderedSame {
                    return element
                }
            }
        }
        return nil
    }

    private static func elements(
        startingAt roots: [AXUIElement],
        before deadline: ContinuousClock.Instant
    ) -> some Sequence<AXUIElement> {
        var pending = roots
        var index = 0
        return AnyIterator {
            guard index < pending.count, index < 4_000, ContinuousClock.now < deadline else {
                return nil
            }
            let element = pending[index]
            index += 1
            pending.append(contentsOf: children(of: element))
            return element
        }
    }

    private static func elementAttribute(_ name: String, of element: AXUIElement) -> AXUIElement? {
        guard let value = attribute(name, of: element),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else {
            return nil
        }
        return value
    }
}
