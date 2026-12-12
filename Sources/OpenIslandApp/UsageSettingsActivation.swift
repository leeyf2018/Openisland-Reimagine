import AppKit
import ApplicationServices
import Foundation
import OSLog

/// Shared macOS Accessibility activation and foreground-restoration helpers for
/// usage bridges that briefly inspect an app's Settings UI on demand.
@MainActor
enum UsageSettingsActivation {
    private static var lastExternalFrontmostApp: NSRunningApplication?
    private static var activationObserver: NSObjectProtocol?

    /// Tracks the most recent external frontmost app so clicking the notch
    /// (which briefly makes Open Island frontmost) still restores the user's
    /// real working app instead of reopening Open Island Settings.
    static func startTrackingExternalFrontmostAppIfNeeded() {
        guard activationObserver == nil else { return }
        let selfPID = ProcessInfo.processInfo.processIdentifier
        if let current = NSWorkspace.shared.frontmostApplication,
           current.processIdentifier != selfPID {
            lastExternalFrontmostApp = current
        }

        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { notification in
            let activated = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard let activated else { return }
            Task { @MainActor in
                recordActivatedApplication(activated)
            }
        }
    }

    private static func recordActivatedApplication(_ app: NSRunningApplication) {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        guard app.processIdentifier != selfPID, !app.isTerminated else { return }
        // Don't overwrite the user's real working app while a usage bridge
        // temporarily brings Muse, WorkBuddy, or Antigravity forward.
        guard !MuseUsageBridge.isOpeningSettings else { return }
        lastExternalFrontmostApp = app
    }

    /// Resolves the external app to restore after a temporary UI check.
    static func resolveRestoreTarget(
        from foreground: NSRunningApplication?,
        excluding targetPID: pid_t = 0
    ) -> NSRunningApplication? {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        if let foreground, foreground.processIdentifier != selfPID {
            return (!foreground.isTerminated && foreground.processIdentifier != targetPID) ? foreground : nil
        }
        if let lastExternal = lastExternalFrontmostApp,
           !lastExternal.isTerminated,
           lastExternal.processIdentifier != selfPID,
           lastExternal.processIdentifier != targetPID {
            return lastExternal
        }
        return nil
    }

    /// Brings `processIdentifier` to the foreground so macOS delivers menu-bar
    /// actions and keyboard shortcuts reliably from a background `.accessory` app.
    static func activateForSettingsCheck(
        processIdentifier: pid_t,
        bundleIdentifier: String,
        application: AXUIElement,
        canInteract: () -> Bool,
        logger: Logger
    ) async -> Bool {
        _ = AXUIElementSetAttributeValue(application, "AXManualAccessibility" as CFString, kCFBooleanTrue)

        if NSWorkspace.shared.frontmostApplication?.processIdentifier == processIdentifier {
            return true
        }
        guard !Task.isCancelled, canInteract(),
              let targetApp = NSRunningApplication(processIdentifier: processIdentifier) else {
            return false
        }

        if targetApp.isHidden {
            targetApp.unhide()
        }

        // First ask WindowServer via Accessibility, then poll before falling back
        // to NSWorkspace.openApplication (cooperative NSRunningApplication.activate
        // is ignored when called by a background .accessory process on macOS 14+).
        _ = AXUIElementSetAttributeValue(application, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        if await waitUntilFrontmost(processIdentifier: processIdentifier, timeout: .milliseconds(350), canInteract: canInteract) {
            return true
        }
        guard !Task.isCancelled, canInteract() else { return false }

        if let bundleURL = targetApp.bundleURL ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            configuration.addsToRecentItems = false
            configuration.promptsUserIfNeeded = false
            do {
                _ = try await NSWorkspace.shared.openApplication(at: bundleURL, configuration: configuration)
            } catch {
                logger.error("Failed to open application for Settings check: \(error.localizedDescription, privacy: .public)")
            }
        }

        if await waitUntilFrontmost(processIdentifier: processIdentifier, timeout: .milliseconds(1_500), canInteract: canInteract) {
            return true
        }

        logger.error("Could not bring target app (pid: \(processIdentifier)) to the foreground")
        return false
    }

    /// Restores the user's previous external foreground app if no user input vetoed cleanup.
    static func restoreForeground(
        processIdentifier: pid_t,
        foreground: NSRunningApplication,
        canInteract: () -> Bool,
        logger: Logger
    ) async {
        let restoreApp = resolveRestoreTarget(from: foreground, excluding: processIdentifier)
        await restoreApplication(
            restoreApp,
            currentActivePID: processIdentifier,
            canInteract: canInteract,
            logger: logger
        )
    }

    /// Restores a previously captured external application to the foreground.
    static func restoreApplication(
        _ restoreApp: NSRunningApplication?,
        currentActivePID: pid_t?,
        canInteract: () -> Bool,
        logger: Logger
    ) async {
        guard let restoreApp, !restoreApp.isTerminated else { return }
        let restorePID = restoreApp.processIdentifier
        guard canInteract(), restorePID != ProcessInfo.processInfo.processIdentifier else { return }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == restorePID {
            logger.notice("Previous app stayed in the foreground")
            return
        }
        if let currentActivePID,
           NSWorkspace.shared.frontmostApplication?.processIdentifier != currentActivePID {
            return
        }

        // Activating a third-party app from an accessory app can be rejected
        // by AppKit. Restore the existing app via Accessibility first.
        let previousApp = AXUIElementCreateApplication(restorePID)
        AXUIElementSetMessagingTimeout(previousApp, 0.2)
        _ = AXUIElementSetAttributeValue(previousApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        if await waitUntilFrontmost(processIdentifier: restorePID, timeout: .milliseconds(250), canInteract: canInteract) {
            logger.notice("Restored the previous foreground app")
            return
        }

        if canInteract(),
           NSWorkspace.shared.frontmostApplication?.processIdentifier != restorePID,
           let bundleURL = restoreApp.bundleURL {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            configuration.addsToRecentItems = false
            configuration.promptsUserIfNeeded = false
            _ = try? await NSWorkspace.shared.openApplication(at: bundleURL, configuration: configuration)
            _ = await waitUntilFrontmost(processIdentifier: restorePID, timeout: .milliseconds(1_000), canInteract: canInteract)
        }

        if NSWorkspace.shared.frontmostApplication?.processIdentifier == restorePID {
            logger.notice("Restored the previous foreground app")
        } else {
            logger.error("Could not verify restoration of the previous foreground app")
        }
    }

    private static func waitUntilFrontmost(
        processIdentifier: pid_t,
        timeout: Duration,
        canInteract: () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !Task.isCancelled, canInteract() {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == processIdentifier {
                return true
            }
            if ContinuousClock.now >= deadline {
                return false
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }
}
