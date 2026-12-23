import AppKit
import Darwin
import Dispatch
import Foundation
import Observation
import OpenIslandCore
import OSLog

private let antigravityUsageLogger = Logger(subsystem: "app.openisland.dev", category: "AntigravityUsage")
private let museUsageLogger = Logger(subsystem: "app.openisland.dev", category: "MuseUsage")

enum WorkBuddyUsageRefreshPolicy {
    static let pollingInterval: Duration = WorkBuddyUsageBridge.pollingInterval

    static func shouldForceRefresh(isApplicationActive: Bool) -> Bool {
        false
    }
}

@MainActor
@Observable
final class HookInstallationCoordinator {
    @ObservationIgnored
    let intentStore: AgentIntentStore

    init(intentStore: AgentIntentStore = AgentIntentStore()) {
        self.intentStore = intentStore
    }

    var codexHookStatus: CodexHookInstallationStatus?
    var claudeHookStatus: ClaudeHookInstallationStatus?
    var qoderHookStatus: ClaudeHookInstallationStatus?
    var qwenCodeHookStatus: ClaudeHookInstallationStatus?
    var factoryHookStatus: ClaudeHookInstallationStatus?
    var codebuddyHookStatus: ClaudeHookInstallationStatus?
    var openCodePluginStatus: OpenCodePluginInstallationStatus?
    var cursorHookStatus: CursorHookInstallationStatus?
    var geminiHookStatus: GeminiHookInstallationStatus?
    var kimiHookStatus: KimiHookInstallationStatus?
    var claudeStatusLineStatus: ClaudeStatusLineInstallationStatus?
    var claudeUsageSnapshot: ClaudeUsageSnapshot?
    var codexUsageSnapshot: CodexUsageSnapshot?
    var grokUsageSnapshot: GrokUsageSnapshot?
    var workBuddyUsageSnapshot: WorkBuddyUsageSnapshot?
    /// OpenCode badge = GitHub Copilot premium quota (scheme B). Kept for
    /// rollback; the island no longer shows the O chip.
    var openCodeUsageSnapshot: OpenCodeUsageSnapshot?
    /// Grok Bot weekly included usage (Cursor Sand). Chat slice is fallback only.
    var grokBotUsageSnapshot: GrokBotUsageSnapshot?
    private(set) var antigravityUsageSnapshot: AntigravityUsageSnapshot?
    private(set) var antigravityUsageStatus: AntigravityUsageBridge.RefreshStatus = .checking
    private(set) var isRefreshingAntigravityUsage = false
    private(set) var showsAntigravityUsage = false
    var museUsageSnapshot: MuseUsageSnapshot?
    private(set) var museUsageStatus: MuseUsageBridge.RefreshStatus = .checking
    var hooksBinaryURL: URL?
    var isCodexSetupBusy = false
    var isClaudeHookSetupBusy = false
    var isQoderHookSetupBusy = false
    var isQwenCodeHookSetupBusy = false
    var isFactoryHookSetupBusy = false
    var isCodebuddyHookSetupBusy = false
    var isOpenCodeSetupBusy = false
    var isCursorHookSetupBusy = false
    var isGeminiHookSetupBusy = false
    var isKimiHookSetupBusy = false
    var isClaudeUsageSetupBusy = false

    @ObservationIgnored
    var onStatusMessage: ((String) -> Void)?

    @ObservationIgnored
    private let codexHookInstallationManager = CodexHookInstallationManager()

    /// Computed so it always reflects the latest `ClaudeConfigDirectory` setting.
    private var claudeHookInstallationManager: ClaudeHookInstallationManager {
        ClaudeHookInstallationManager()
    }

    @ObservationIgnored
    private let qoderHookInstallationManager = ClaudeHookInstallationManager(
        claudeDirectory: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".qoder", isDirectory: true),
        hookSource: "qoder"
    )

    @ObservationIgnored
    private let qwenCodeHookInstallationManager = ClaudeHookInstallationManager(
        claudeDirectory: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".qwen", isDirectory: true),
        hookSource: "qwen"
    )

    @ObservationIgnored
    private let factoryHookInstallationManager = ClaudeHookInstallationManager(
        claudeDirectory: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".factory", isDirectory: true),
        hookSource: "factory"
    )

    @ObservationIgnored
    private let codebuddyHookInstallationManager = ClaudeHookInstallationManager(
        claudeDirectory: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codebuddy", isDirectory: true),
        hookSource: "codebuddy"
    )

    @ObservationIgnored
    private let openCodePluginInstallationManager = OpenCodePluginInstallationManager()

    @ObservationIgnored
    private let cursorHookInstallationManager = CursorHookInstallationManager()

    @ObservationIgnored
    private let geminiHookInstallationManager = GeminiHookInstallationManager()

    @ObservationIgnored
    private let kimiHookInstallationManager = KimiHookInstallationManager()

    /// Computed so it always reflects the latest `ClaudeConfigDirectory` setting.
    private var claudeStatusLineInstallationManager: ClaudeStatusLineInstallationManager {
        ClaudeStatusLineInstallationManager()
    }

    @ObservationIgnored
    private var claudeUsageMonitorTask: Task<Void, Never>?

    @ObservationIgnored
    private var codexUsageMonitorTask: Task<Void, Never>?

    @ObservationIgnored
    private var grokUsageMonitorTask: Task<Void, Never>?

    @ObservationIgnored
    private var workBuddyUsageMonitorTask: Task<Void, Never>?

    @ObservationIgnored
    private var openCodeUsageMonitorTask: Task<Void, Never>?

    @ObservationIgnored
    private var grokBotUsageMonitorTask: Task<Void, Never>?

    @ObservationIgnored
    private var antigravityUsageMonitorTask: Task<Void, Never>?
    @ObservationIgnored
    private var antigravityUsageSleep: Task<Void, Never>?
    @ObservationIgnored
    private var antigravityRefreshRequested = false
    @ObservationIgnored
    private var museUsageMonitorTask: Task<Void, Never>?
    @ObservationIgnored
    private var museUsageSleep: Task<Void, Never>?
    @ObservationIgnored
    private var museRefreshRequestedAt: ContinuousClock.Instant?
    @ObservationIgnored
    private var museSettingsRetryAt: ContinuousClock.Instant?
    @ObservationIgnored
    private var usageWorkspaceObservers: [NSObjectProtocol] = []

    /// Watches `~/.grok/logs/unified.jsonl` so usage chips update when Grok
    /// writes a new `billing: fetched credits config` line — not only on the
    /// periodic timer (which used to be 120s and lagged the website).
    @ObservationIgnored
    private var grokUsageLogWatchSource: DispatchSourceFileSystemObject?

    @ObservationIgnored
    private var grokUsageLogWatchFileDescriptor: Int32 = -1

    @ObservationIgnored
    private var relativeTimestampFormatter: RelativeDateTimeFormatter {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter
    }

    // MARK: - Computed display properties

    var codexHooksInstalled: Bool {
        codexHookStatus?.managedHooksPresent == true
    }

    var claudeHooksInstalled: Bool {
        claudeHookStatus?.managedHooksPresent == true
    }

    var qoderHooksInstalled: Bool {
        qoderHookStatus?.managedHooksPresent == true
    }

    var qwenCodeHooksInstalled: Bool {
        qwenCodeHookStatus?.managedHooksPresent == true
    }

    var factoryHooksInstalled: Bool {
        factoryHookStatus?.managedHooksPresent == true
    }

    var codebuddyHooksInstalled: Bool {
        codebuddyHookStatus?.managedHooksPresent == true
    }

    var openCodePluginInstalled: Bool {
        openCodePluginStatus?.isInstalled == true
    }

    var cursorHooksInstalled: Bool {
        cursorHookStatus?.managedHooksPresent == true
    }

    var geminiHooksInstalled: Bool {
        geminiHookStatus?.managedHooksPresent == true
    }

    var kimiHooksInstalled: Bool {
        kimiHookStatus?.managedHooksPresent == true
    }

    var claudeUsageInstalled: Bool {
        claudeStatusLineStatus?.managedStatusLineInstalled == true
    }

    var claudeHookStatusTitle: String {
        if claudeHooksInstalled {
            return "Claude hooks installed"
        }

        if hooksBinaryURL == nil {
            return "Hook binary not found"
        }

        return "Claude hooks not installed"
    }

    var claudeHookStatusSummary: String {
        guard let status = claudeHookStatus else {
            return "Reading \(ClaudeConfigDirectory.resolved().appendingPathComponent("settings.json").path)."
        }

        if claudeHooksInstalled {
            if status.hasClaudeIslandHooks {
                return "managed hooks present · claude-island hooks also detected"
            }
            return "managed hooks present"
        }

        if hooksBinaryURL == nil {
            return "Build OpenIslandHooks before installing."
        }

        if status.hasClaudeIslandHooks {
            return "claude-island hooks detected · managed hooks absent"
        }

        return "no managed Claude hooks"
    }

    var claudeUsageStatusTitle: String {
        guard let status = claudeStatusLineStatus else {
            return "Claude usage status unavailable"
        }

        if status.managedStatusLineInstalled {
            return "Claude usage bridge installed"
        }

        if status.managedStatusLineNeedsRepair {
            return "Claude usage bridge needs repair"
        }

        if status.hasConflictingStatusLine {
            return "Custom Claude status line detected"
        }

        return "Claude usage bridge not installed"
    }

    var claudeUsageStatusSummary: String {
        guard let status = claudeStatusLineStatus else {
            return "Reading \(ClaudeConfigDirectory.resolved().appendingPathComponent("settings.json").path)."
        }

        if status.managedStatusLineInstalled {
            if let summary = claudeUsageSummaryText {
                return "Caching rate limits from Claude Code · \(summary)"
            }
            return "Caching rate limits from Claude Code into \(status.cacheURL.path)."
        }

        if status.managedStatusLineNeedsRepair {
            return "Open Island detected a missing managed Claude status line script and will repair it automatically."
        }

        if status.hasConflictingStatusLine {
            return "Open Island will not overwrite an existing Claude status line automatically."
        }

        return "Install a managed Claude status line to cache 5h and 7d usage locally."
    }

    var claudeUsageSummaryText: String? {
        guard let snapshot = claudeUsageSnapshot else {
            return nil
        }

        var components: [String] = []
        if let fiveHour = snapshot.fiveHour {
            components.append("5h \(fiveHour.roundedUsedPercentage)%")
        }
        if let sevenDay = snapshot.sevenDay {
            components.append("7d \(sevenDay.roundedUsedPercentage)%")
        }
        if let cachedAt = snapshot.cachedAt {
            components.append("updated \(relativeTimestampFormatter.localizedString(for: cachedAt, relativeTo: .now))")
        }
        return components.isEmpty ? nil : components.joined(separator: " · ")
    }

    var codexUsageStatusTitle: String {
        if codexUsageSnapshot?.isEmpty == false {
            return "Codex rate limits detected"
        }

        return "Waiting for Codex rate limits"
    }

    var codexUsageStatusSummary: String {
        if let summary = codexUsageSummaryText {
            return "Reading the latest local rollout token_count snapshots · \(summary)"
        }

        return "Passively reading ~/.codex/sessions/**/rollout-*.jsonl and extracting token_count.rate_limits."
    }

    var codexUsageSummaryText: String? {
        guard let snapshot = codexUsageSnapshot else {
            return nil
        }

        var components = snapshot.windows.map { window in
            "\(window.label) \(window.roundedUsedPercentage)%"
        }

        if let planType = snapshot.planType {
            components.append("plan \(planType)")
        }

        if let capturedAt = snapshot.capturedAt {
            components.append("updated \(relativeTimestampFormatter.localizedString(for: capturedAt, relativeTo: .now))")
        }

        return components.isEmpty ? nil : components.joined(separator: " · ")
    }

    var openCodePluginStatusTitle: String {
        if openCodePluginInstalled {
            return "OpenCode plugin installed"
        }

        return "OpenCode plugin not installed"
    }

    var openCodePluginStatusSummary: String {
        guard let status = openCodePluginStatus else {
            return "Reading ~/.config/opencode state."
        }

        if status.isInstalled {
            return "managed plugin present in \(status.pluginsDirectory.path)"
        }

        if status.pluginFilePresent && !status.pluginRegistered {
            return "plugin file present but not registered in config.json"
        }

        return "no managed OpenCode plugin"
    }

    var cursorHookStatusTitle: String {
        if cursorHooksInstalled {
            return "Cursor hooks installed"
        }

        if hooksBinaryURL == nil {
            return "Hook binary not found"
        }

        return "Cursor hooks not installed"
    }

    var cursorHookStatusSummary: String {
        guard cursorHookStatus != nil else {
            return "Reading ~/.cursor/hooks.json."
        }

        if cursorHooksInstalled {
            return "managed hooks present"
        }

        if hooksBinaryURL == nil {
            return "Build OpenIslandHooks before installing."
        }

        return "no managed Cursor hooks"
    }

    var geminiHookStatusTitle: String {
        guard let status = geminiHookStatus else { return "Gemini hooks loading" }
        return status.managedHooksPresent ? "Gemini hooks installed" : "Gemini hooks not installed"
    }

    var geminiHookStatusSummary: String {
        guard let status = geminiHookStatus else {
            return "Reading ~/.gemini/settings.json."
        }

        if hooksBinaryURL == nil {
            return "Build OpenIslandHooks before installing."
        }

        return status.managedHooksPresent ? "managed hooks present" : "no managed Gemini hooks"
    }

    var kimiHookStatusTitle: String {
        if kimiHooksInstalled {
            return "Kimi hooks installed"
        }

        if hooksBinaryURL == nil {
            return "Hook binary not found"
        }

        return "Kimi hooks not installed"
    }

    var kimiHookStatusSummary: String {
        guard kimiHookStatus != nil else {
            return "Reading ~/.kimi/config.toml."
        }

        if kimiHooksInstalled {
            return "managed hooks present"
        }

        if hooksBinaryURL == nil {
            return "Build OpenIslandHooks before installing."
        }

        return "no managed Kimi hooks"
    }

    var codexHookStatusTitle: String {
        if codexHooksInstalled {
            return "Codex hooks installed"
        }

        if hooksBinaryURL == nil {
            return "Hook binary not found"
        }

        return "Codex hooks not installed"
    }

    var codexHookStatusSummary: String {
        guard let status = codexHookStatus else {
            return "Reading ~/.codex state."
        }

        if codexHooksInstalled {
            let featureText = status.featureFlagEnabled ? "feature on" : "feature off"
            return "\(featureText) · managed hooks present"
        }

        if hooksBinaryURL == nil {
            return "Build OpenIslandHooks before installing."
        }

        return status.featureFlagEnabled ? "feature on · no managed hooks" : "feature off · no managed hooks"
    }

    // MARK: - Claude config directory

    /// Updates the custom Claude config directory, cleans up old hooks if present, and refreshes status.
    func updateClaudeConfigDirectory(to newDirectory: URL?) {
        let oldDirectory = ClaudeConfigDirectory.resolved()
        let oldHadHooks = claudeHookStatus?.managedHooksPresent == true

        ClaudeConfigDirectory.customDirectory = newDirectory

        // Refresh status from the new directory
        refreshClaudeHookStatus()
        refreshClaudeUsageState()

        let newPath = ClaudeConfigDirectory.resolved().path
        if oldHadHooks {
            let oldPath = oldDirectory.path
            if oldPath != newPath {
                onStatusMessage?("Claude config directory changed to \(newPath). Hooks in \(oldPath) were not removed — uninstall them manually if no longer needed.")
            }
        } else {
            onStatusMessage?("Claude config directory set to \(newPath).")
        }
    }

    // MARK: - Auto-update hooks binary

    /// Overwrites the installed hooks binary if the app bundle ships a newer version.
    /// Call once at startup after hooksBinaryURL is set.
    func updateHooksBinaryIfNeeded() {
        guard let sourceURL = hooksBinaryURL else { return }

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let source = sourceURL
                let updated = try await Task.detached(priority: .utility) {
                    try ManagedHooksBinary.updateIfNeeded(from: source)
                }.value
                if updated {
                    self.onStatusMessage?("Hooks binary updated to match the current app version.")
                    self.refreshCodexHookStatus()
                    self.refreshClaudeHookStatus()
                    self.refreshCursorHookStatus()
                }
            } catch {
                self.onStatusMessage?("Failed to update hooks binary: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Health check & auto-repair

    var codexHealthReport: HookHealthReport?
    var claudeHealthReport: HookHealthReport?
    var openCodeHealthReport: HookHealthReport?
    var cursorHealthReport: HookHealthReport?
    var geminiHealthReport: HookHealthReport?


    /// Runs health checks for Claude, Codex and OpenCode hooks.
    func runHealthChecks() {
        Task { @MainActor [weak self] in
            guard let self else { return }

            let binaryURL = self.hooksBinaryURL
            let (claudeReport, codexReport, openCodeReport) = await Task.detached(priority: .utility) {
                let claude = HookHealthCheck.checkClaude(hooksBinaryURL: binaryURL)
                let codex = HookHealthCheck.checkCodex(hooksBinaryURL: binaryURL)
                let openCode = HookHealthCheck.checkOpenCode()
                return (claude, codex, openCode)
            }.value

            self.claudeHealthReport = claudeReport
            self.codexHealthReport = codexReport
            self.openCodeHealthReport = openCodeReport

            if !claudeReport.isHealthy || !codexReport.isHealthy || !openCodeReport.isHealthy {
                let claudeIssueCount = claudeReport.errors.count
                let codexIssueCount = codexReport.errors.count
                let openCodeIssueCount = openCodeReport.errors.count
                self.onStatusMessage?("Hook health check: \(claudeIssueCount) Claude, \(codexIssueCount) Codex, \(openCodeIssueCount) OpenCode issue(s).")
            }
        }
    }

    /// Attempts to auto-repair repairable issues by re-installing hooks.
    /// Returns true if any repairs were attempted.
    @discardableResult
    func repairHooksIfNeeded() async -> Bool {
        var repaired = false

        // Re-run health checks first
        let binaryURL = hooksBinaryURL
        let (claudeReport, codexReport, openCodeReport) = await Task.detached(priority: .utility) {
            let claude = HookHealthCheck.checkClaude(hooksBinaryURL: binaryURL)
            let codex = HookHealthCheck.checkCodex(hooksBinaryURL: binaryURL)
            let openCode = HookHealthCheck.checkOpenCode()
            return (claude, codex, openCode)
        }.value

        claudeHealthReport = claudeReport
        codexHealthReport = codexReport
        openCodeHealthReport = openCodeReport

        // Repair Claude hooks if there are repairable issues
        if !claudeReport.repairableIssues.isEmpty, hooksBinaryURL != nil {
            onStatusMessage?("Repairing Claude hooks: \(claudeReport.repairableIssues.map(\.description).joined(separator: "; "))")
            installClaudeHooks()
            repaired = true
        }

        // Repair Codex hooks if there are repairable issues
        if !codexReport.repairableIssues.isEmpty, hooksBinaryURL != nil {
            onStatusMessage?("Repairing Codex hooks: \(codexReport.repairableIssues.map(\.description).joined(separator: "; "))")
            installCodexHooks()
            repaired = true
        }

        // Repair OpenCode plugin if there are repairable issues
        if !openCodeReport.repairableIssues.isEmpty {
            onStatusMessage?("Repairing OpenCode plugin: \(openCodeReport.repairableIssues.map(\.description).joined(separator: "; "))")
            installOpenCodePlugin()
            repaired = true
        }

        // Refresh health reports after repair
        if repaired {
            try? await Task.sleep(for: .milliseconds(500))
            let (updatedClaude, updatedCodex, updatedOpenCode) = await Task.detached(priority: .utility) {
                let claude = HookHealthCheck.checkClaude(hooksBinaryURL: binaryURL)
                let codex = HookHealthCheck.checkCodex(hooksBinaryURL: binaryURL)
                let openCode = HookHealthCheck.checkOpenCode()
                return (claude, codex, openCode)
            }.value
            claudeHealthReport = updatedClaude
            codexHealthReport = updatedCodex
            openCodeHealthReport = updatedOpenCode

            if updatedClaude.isHealthy && updatedCodex.isHealthy && updatedOpenCode.isHealthy {
                onStatusMessage?("Hook repair completed successfully.")
            } else {
                let remaining = updatedClaude.errors.count + updatedCodex.errors.count + updatedOpenCode.errors.count
                onStatusMessage?("Hook repair finished with \(remaining) remaining issue(s).")
            }
        }

        return repaired
    }

    // MARK: - Refresh

    func refreshCodexHookStatus() {
        Task { [weak self] in
            guard let self else { return }

            do {
                let status = try self.codexHookInstallationManager.status(hooksBinaryURL: self.hooksBinaryURL)
                self.codexHookStatus = status
            } catch {
                self.onStatusMessage?("Failed to read Codex hook status: \(error.localizedDescription)")
            }
        }
    }

    func refreshClaudeHookStatus() {
        Task { [weak self] in
            guard let self else { return }

            do {
                let status = try self.claudeHookInstallationManager.status(hooksBinaryURL: self.hooksBinaryURL)
                self.claudeHookStatus = status
            } catch {
                self.onStatusMessage?("Failed to read Claude hook status: \(error.localizedDescription)")
            }
        }
    }

    func refreshCCForkHookStatuses() {
        refreshCCForkHookStatus(manager: qoderHookInstallationManager, name: "Qoder") { [weak self] in self?.qoderHookStatus = $0 }
        refreshCCForkHookStatus(manager: qwenCodeHookInstallationManager, name: "Qwen Code") { [weak self] in self?.qwenCodeHookStatus = $0 }
        refreshCCForkHookStatus(manager: factoryHookInstallationManager, name: "Factory") { [weak self] in self?.factoryHookStatus = $0 }
        refreshCCForkHookStatus(manager: codebuddyHookInstallationManager, name: "CodeBuddy") { [weak self] in self?.codebuddyHookStatus = $0 }
    }

    private func refreshCCForkHookStatus(
        manager: ClaudeHookInstallationManager,
        name: String,
        apply: @MainActor @escaping (ClaudeHookInstallationStatus) -> Void
    ) {
        Task { [weak self] in
            guard let self else { return }

            do {
                let status = try manager.status(hooksBinaryURL: self.hooksBinaryURL)
                apply(status)
            } catch {
                self.onStatusMessage?("Failed to read \(name) hook status: \(error.localizedDescription)")
            }
        }
    }

    /// Awaitable versions of refresh for use in startup flow to avoid race conditions.
    func refreshAllHookStatusAndWait() async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let status = try self.claudeHookInstallationManager.status(hooksBinaryURL: self.hooksBinaryURL)
                    self.claudeHookStatus = status
                } catch {
                    self.onStatusMessage?("Failed to read Claude hook status: \(error.localizedDescription)")
                }
            }

            group.addTask { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let status = try self.codexHookInstallationManager.status(hooksBinaryURL: self.hooksBinaryURL)
                    self.codexHookStatus = status
                } catch {
                    self.onStatusMessage?("Failed to read Codex hook status: \(error.localizedDescription)")
                }
            }

            group.addTask { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let status = try self.openCodePluginInstallationManager.status()
                    self.openCodePluginStatus = status
                } catch {
                    self.onStatusMessage?("Failed to read OpenCode plugin status: \(error.localizedDescription)")
                }
            }

            group.addTask { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let usageState = try self.readClaudeUsageState(repairManagedBridgeIfNeeded: true)
                    self.claudeStatusLineStatus = usageState.status
                    self.claudeUsageSnapshot = usageState.snapshot
                } catch {
                    self.onStatusMessage?("Failed to read Claude usage state: \(error.localizedDescription)")
                }
            }

            // CC fork agents
            group.addTask { @MainActor [weak self] in
                guard let self else { return }
                for (manager, name, apply) in [
                    (self.qoderHookInstallationManager, "Qoder", { [weak self] (s: ClaudeHookInstallationStatus) in self?.qoderHookStatus = s }),
                    (self.qwenCodeHookInstallationManager, "Qwen Code", { [weak self] (s: ClaudeHookInstallationStatus) in self?.qwenCodeHookStatus = s }),
                    (self.factoryHookInstallationManager, "Factory", { [weak self] (s: ClaudeHookInstallationStatus) in self?.factoryHookStatus = s }),
                    (self.codebuddyHookInstallationManager, "CodeBuddy", { [weak self] (s: ClaudeHookInstallationStatus) in self?.codebuddyHookStatus = s }),
                ] {
                    do {
                        let status = try manager.status(hooksBinaryURL: self.hooksBinaryURL)
                        apply(status)
                    } catch {
                        self.onStatusMessage?("Failed to read \(name) hook status: \(error.localizedDescription)")
                    }
                }
            }

            group.addTask { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let status = try self.geminiHookInstallationManager.status(hooksBinaryURL: self.hooksBinaryURL)
                    self.geminiHookStatus = status
                } catch {
                    self.onStatusMessage?("Failed to read Gemini hook status: \(error.localizedDescription)")
                }
            }

            group.addTask { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let status = try self.kimiHookInstallationManager.status(hooksBinaryURL: self.hooksBinaryURL)
                    self.kimiHookStatus = status
                } catch {
                    self.onStatusMessage?("Failed to read Kimi hook status: \(error.localizedDescription)")
                }
            }
        }
    }

    func refreshOpenCodePluginStatus() {
        Task { [weak self] in
            guard let self else { return }

            do {
                let status = try self.openCodePluginInstallationManager.status()
                self.openCodePluginStatus = status
            } catch {
                self.onStatusMessage?("Failed to read OpenCode plugin status: \(error.localizedDescription)")
            }
        }
    }

    func refreshCursorHookStatus() {
        Task { [weak self] in
            guard let self else { return }

            do {
                let status = try self.cursorHookInstallationManager.status(hooksBinaryURL: self.hooksBinaryURL)
                self.cursorHookStatus = status
            } catch {
                self.onStatusMessage?("Failed to read Cursor hook status: \(error.localizedDescription)")
            }
        }
    }

    func refreshGeminiHookStatus() {
        Task { [weak self] in
            guard let self else { return }

            do {
                let status = try self.geminiHookInstallationManager.status(hooksBinaryURL: self.hooksBinaryURL)
                self.geminiHookStatus = status
            } catch {
                self.onStatusMessage?("Failed to read Gemini hook status: \(error.localizedDescription)")
            }
        }
    }

    func refreshKimiHookStatus() {
        Task { [weak self] in
            guard let self else { return }

            do {
                let status = try self.kimiHookInstallationManager.status(hooksBinaryURL: self.hooksBinaryURL)
                self.kimiHookStatus = status
            } catch {
                self.onStatusMessage?("Failed to read Kimi hook status: \(error.localizedDescription)")
            }
        }
    }

    func refreshClaudeUsageState() {
        let manager = claudeStatusLineInstallationManager
        Task { [weak self] in
            guard let self else { return }

            do {
                let usageState = try await Task.detached(priority: .utility) {
                    var status = try manager.status()
                    var repairedManagedBridge = false
                    if status.managedStatusLineNeedsRepair {
                        status = try manager.install()
                        repairedManagedBridge = true
                    }
                    let snapshot = try ClaudeUsageLoader.load()
                    return (status: status, snapshot: snapshot, repairedManagedBridge: repairedManagedBridge)
                }.value
                self.claudeStatusLineStatus = usageState.status
                self.claudeUsageSnapshot = usageState.snapshot
                if usageState.repairedManagedBridge {
                    self.onStatusMessage?("Recovered the Claude usage bridge after repairing a missing managed script.")
                }
            } catch {
                self.onStatusMessage?("Failed to read Claude usage state: \(error.localizedDescription)")
            }
        }
    }

    func refreshCodexUsageState() {
        Task { [weak self] in
            guard let self else { return }

            do {
                let snapshot = try await Task.detached(priority: .utility) {
                    try CodexUsageLoader.load()
                }.value
                if let snapshot {
                    self.acceptCodexUsageSnapshot(snapshot)
                }
            } catch {
                self.onStatusMessage?("Failed to read Codex usage state: \(error.localizedDescription)")
            }
        }
    }

    /// Accept the newest snapshot regardless of whether it came from Codex's
    /// live account API or the offline rollout fallback. This prevents an old
    /// JSONL value from overwriting a just-fetched server-side reset.
    func acceptCodexUsageSnapshot(_ snapshot: CodexUsageSnapshot) {
        if let currentCapturedAt = codexUsageSnapshot?.capturedAt,
           let incomingCapturedAt = snapshot.capturedAt,
           incomingCapturedAt < currentCapturedAt {
            return
        }
        codexUsageSnapshot = snapshot
    }

    func refreshGrokUsageState(forceLive: Bool = false) {
        Task { [weak self] in
            guard let self else { return }

            do {
                let snapshot = try await Task.detached(priority: .utility) {
                    let logSnapshot = try GrokUsageLoader.load()
                    guard forceLive else { return logSnapshot }

                    if let liveBilling = try? GrokBotUsageLoader.fetchLiveSnapshot() {
                        let liveSnapshot = GrokUsageLoader.normalizeForCurrentPeriod(
                            GrokUsageSnapshot(
                                sourceFilePath: liveBilling.source,
                                capturedAt: liveBilling.capturedAt,
                                usedPercentage: min(max(liveBilling.overallUsedPercentage ?? 0, 0), 100),
                                periodType: liveBilling.periodType,
                                periodStart: liveBilling.periodStart,
                                resetsAt: liveBilling.resetsAt,
                                subscriptionTier: liveBilling.subscriptionTier
                            )
                        )
                        if let logCaptured = logSnapshot?.capturedAt,
                           let liveCaptured = liveSnapshot.capturedAt,
                           logCaptured > liveCaptured {
                            return logSnapshot
                        }
                        return liveSnapshot
                    }

                    return logSnapshot
                }.value
                // Always assign so Observation notifies even when only the
                // percentage field changed inside an otherwise similar snapshot.
                if self.grokUsageSnapshot != snapshot {
                    self.grokUsageSnapshot = snapshot
                }
            } catch {
                self.onStatusMessage?("Failed to read Grok usage state: \(error.localizedDescription)")
            }
        }
    }

    func refreshOpenCodeUsageState() {
        Task { [weak self] in
            guard let self else { return }

            do {
                let snapshot = try await Task.detached(priority: .utility) {
                    try OpenCodeUsageLoader.load()
                }.value
                if self.openCodeUsageSnapshot != snapshot {
                    self.openCodeUsageSnapshot = snapshot
                }
            } catch {
                // Keep last snapshot; avoid spamming the status bar every 15s.
            }
        }
    }

    func refreshGrokBotUsageState() {
        Task { [weak self] in
            guard let self else { return }

            do {
                let snapshot = try await Task.detached(priority: .utility) {
                    try GrokBotUsageLoader.load()
                }.value
                if self.grokBotUsageSnapshot != snapshot {
                    self.grokBotUsageSnapshot = snapshot
                }
            } catch {
                // Keep last snapshot; Sand JWT or CLI token can 401 mid-refresh.
            }
        }
    }

    func refreshWorkBuddyUsageState(
        forceRefresh: Bool = false,
        promptForAccessibility: Bool = false
    ) {
        Task { [weak self] in
            guard let self else { return }

            if promptForAccessibility,
               WorkBuddyUsageBridge.ensureAccessibilityPermission(prompt: true) == false {
                return
            }

            let processIdentifier = WorkBuddyUsageBridge.runningProcessIdentifier()
            let liveSnapshot: WorkBuddyUsageSnapshot?
            if let processIdentifier {
                if forceRefresh {
                    liveSnapshot = await WorkBuddyUsageBridge.refreshOnDemand(processIdentifier: processIdentifier)
                } else {
                    liveSnapshot = await Task.detached(priority: .utility) {
                        WorkBuddyUsageBridge.capturePassive(processIdentifier: processIdentifier)
                    }.value
                }
            } else {
                liveSnapshot = nil
            }

            do {
                if let liveSnapshot {
                    try WorkBuddyUsageLoader.write(liveSnapshot)
                }
                let snapshot: WorkBuddyUsageSnapshot?
                if let liveSnapshot {
                    snapshot = liveSnapshot
                } else {
                    snapshot = try WorkBuddyUsageLoader.load()
                }
                if self.workBuddyUsageSnapshot != snapshot {
                    self.workBuddyUsageSnapshot = snapshot
                }
            } catch {
                // Keep the last verified balance if the bridge snapshot is
                // temporarily unavailable or being atomically replaced.
            }
        }
    }

    // MARK: - Intent-aware helpers

    /// Reports whether the startup flow should auto-install hooks for the
    /// given agent.
    ///
    /// Post-onboarding, the only case that triggers auto-install is
    /// `.installed && !present` — i.e. the user asked for this hook in the
    /// past but it is currently missing (fresh machine, config wiped,
    /// upgraded binary path, etc). This is a repair, not a surprise
    /// install. `.untouched` and `.uninstalled` both return false;
    /// untouched agents are surfaced to the user via the first-run
    /// onboarding window and the empty-state banner instead.
    func shouldAutoInstall(_ agent: AgentIdentifier) -> Bool {
        guard intentStore.intent(for: agent) == .installed else {
            return false
        }

        switch agent {
        case .claudeCode: return !claudeHooksInstalled
        case .codex: return !codexHooksInstalled
        case .cursor: return !cursorHooksInstalled
        case .qoder: return !qoderHooksInstalled
        case .qwenCode: return !qwenCodeHooksInstalled
        case .factory: return !factoryHooksInstalled
        case .codebuddy: return !codebuddyHooksInstalled
        case .openCode: return !openCodePluginInstalled
        case .gemini: return !geminiHooksInstalled
        case .kimi: return !kimiHooksInstalled
        case .claudeUsageBridge: return !claudeUsageInstalled
        }
    }

    // MARK: - Intent store migration

    /// Reconciles the persisted intent store with the hook status currently
    /// observed on disk. Must be called only after
    /// `refreshAllHookStatusAndWait()` has returned, otherwise every agent
    /// will be recorded as `.untouched` and legacy users will have their
    /// installed hooks silently forgotten.
    func migrateIntentStoreIfNeeded() {
        intentStore.migrateFromLegacyStateIfNeeded { [self] agent in
            switch agent {
            case .claudeCode: return claudeHooksInstalled
            case .codex: return codexHooksInstalled
            case .cursor: return cursorHooksInstalled
            case .qoder: return qoderHooksInstalled
            case .qwenCode: return qwenCodeHooksInstalled
            case .factory: return factoryHooksInstalled
            case .codebuddy: return codebuddyHooksInstalled
            case .openCode: return openCodePluginInstalled
            case .gemini: return geminiHooksInstalled
            case .kimi: return kimiHooksInstalled
            case .claudeUsageBridge: return claudeUsageInstalled
            }
        }
    }

    // MARK: - Install / uninstall

    func installCodexHooks() {
        guard let hooksBinaryURL else {
            onStatusMessage?("Could not find a local OpenIslandHooks binary. Build the package first.")
            return
        }

        updateCodexHooks(userMessage: "Installing Codex hooks.", intent: .installed) { manager in
            try manager.install(hooksBinaryURL: hooksBinaryURL)
        }
    }

    func uninstallCodexHooks() {
        updateCodexHooks(userMessage: "Removing Codex hooks.", intent: .uninstalled) { manager in
            try manager.uninstall()
        }
    }

    func installClaudeHooks() {
        guard let hooksBinaryURL else {
            onStatusMessage?("Could not find a local OpenIslandHooks binary. Build the package first.")
            return
        }

        updateClaudeHooks(userMessage: "Installing Claude hooks.", intent: .installed) { manager in
            try manager.install(hooksBinaryURL: hooksBinaryURL)
        }
    }

    func uninstallClaudeHooks() {
        updateClaudeHooks(userMessage: "Removing Claude hooks.", intent: .uninstalled) { manager in
            try manager.uninstall()
        }
    }

    func installQoderHooks() {
        updateCCForkHooks(manager: qoderHookInstallationManager, name: "Qoder", agent: .qoder, isBusySetter: { [weak self] in self?.isQoderHookSetupBusy = $0 }, statusSetter: { [weak self] in self?.qoderHookStatus = $0 }, install: true)
    }

    func uninstallQoderHooks() {
        updateCCForkHooks(manager: qoderHookInstallationManager, name: "Qoder", agent: .qoder, isBusySetter: { [weak self] in self?.isQoderHookSetupBusy = $0 }, statusSetter: { [weak self] in self?.qoderHookStatus = $0 }, install: false)
    }

    func installQwenCodeHooks() {
        updateCCForkHooks(manager: qwenCodeHookInstallationManager, name: "Qwen Code", agent: .qwenCode, isBusySetter: { [weak self] in self?.isQwenCodeHookSetupBusy = $0 }, statusSetter: { [weak self] in self?.qwenCodeHookStatus = $0 }, install: true)
    }

    func uninstallQwenCodeHooks() {
        updateCCForkHooks(manager: qwenCodeHookInstallationManager, name: "Qwen Code", agent: .qwenCode, isBusySetter: { [weak self] in self?.isQwenCodeHookSetupBusy = $0 }, statusSetter: { [weak self] in self?.qwenCodeHookStatus = $0 }, install: false)
    }

    func installFactoryHooks() {
        updateCCForkHooks(manager: factoryHookInstallationManager, name: "Factory", agent: .factory, isBusySetter: { [weak self] in self?.isFactoryHookSetupBusy = $0 }, statusSetter: { [weak self] in self?.factoryHookStatus = $0 }, install: true)
    }

    func uninstallFactoryHooks() {
        updateCCForkHooks(manager: factoryHookInstallationManager, name: "Factory", agent: .factory, isBusySetter: { [weak self] in self?.isFactoryHookSetupBusy = $0 }, statusSetter: { [weak self] in self?.factoryHookStatus = $0 }, install: false)
    }

    func installCodebuddyHooks() {
        updateCCForkHooks(manager: codebuddyHookInstallationManager, name: "CodeBuddy", agent: .codebuddy, isBusySetter: { [weak self] in self?.isCodebuddyHookSetupBusy = $0 }, statusSetter: { [weak self] in self?.codebuddyHookStatus = $0 }, install: true)
    }

    func uninstallCodebuddyHooks() {
        updateCCForkHooks(manager: codebuddyHookInstallationManager, name: "CodeBuddy", agent: .codebuddy, isBusySetter: { [weak self] in self?.isCodebuddyHookSetupBusy = $0 }, statusSetter: { [weak self] in self?.codebuddyHookStatus = $0 }, install: false)
    }

    private func updateCCForkHooks(
        manager: ClaudeHookInstallationManager,
        name: String,
        agent: AgentIdentifier,
        isBusySetter: @MainActor @escaping (Bool) -> Void,
        statusSetter: @MainActor @escaping (ClaudeHookInstallationStatus) -> Void,
        install: Bool
    ) {
        guard let hooksBinaryURL else {
            onStatusMessage?("Could not find a local OpenIslandHooks binary. Build the package first.")
            return
        }

        isBusySetter(true)
        onStatusMessage?(install ? "Installing \(name) hooks." : "Removing \(name) hooks.")

        Task { [weak self] in
            guard let self else { return }

            defer { isBusySetter(false) }

            do {
                let status = install
                    ? try manager.install(hooksBinaryURL: hooksBinaryURL)
                    : try manager.uninstall()
                statusSetter(status)
                self.intentStore.setIntent(install ? .installed : .uninstalled, for: agent)
                if status.managedHooksPresent {
                    self.onStatusMessage?("\(name) hooks are installed and ready.")
                } else {
                    self.onStatusMessage?("\(name) hooks are not installed.")
                }
            } catch {
                self.onStatusMessage?("\(name) hook update failed: \(error.localizedDescription)")
            }
        }
    }

    func installOpenCodePlugin() {
        guard let pluginData = loadBundledOpenCodePlugin() else {
            onStatusMessage?("Could not find the bundled OpenCode plugin resource.")
            return
        }

        isOpenCodeSetupBusy = true
        onStatusMessage?("Installing OpenCode plugin.")

        Task { [weak self] in
            guard let self else { return }

            defer { self.isOpenCodeSetupBusy = false }

            do {
                let status = try self.openCodePluginInstallationManager.install(pluginSourceData: pluginData)
                self.openCodePluginStatus = status
                self.intentStore.setIntent(.installed, for: .openCode)
                if status.isInstalled {
                    self.onStatusMessage?("OpenCode plugin is installed. Restart OpenCode to activate.")
                } else {
                    self.onStatusMessage?("OpenCode plugin installation incomplete.")
                }
            } catch {
                self.onStatusMessage?("OpenCode plugin install failed: \(error.localizedDescription)")
            }
        }
    }

    func uninstallOpenCodePlugin() {
        isOpenCodeSetupBusy = true
        onStatusMessage?("Removing OpenCode plugin.")

        Task { [weak self] in
            guard let self else { return }

            defer { self.isOpenCodeSetupBusy = false }

            do {
                let status = try self.openCodePluginInstallationManager.uninstall()
                self.openCodePluginStatus = status
                self.intentStore.setIntent(.uninstalled, for: .openCode)
                self.onStatusMessage?("OpenCode plugin removed.")
            } catch {
                self.onStatusMessage?("OpenCode plugin removal failed: \(error.localizedDescription)")
            }
        }
    }

    func installCursorHooks() {
        guard let hooksBinaryURL else {
            onStatusMessage?("Could not find a local OpenIslandHooks binary. Build the package first.")
            return
        }

        updateCursorHooks(userMessage: "Installing Cursor hooks.", intent: .installed) { manager in
            try manager.install(hooksBinaryURL: hooksBinaryURL)
        }
    }

    func uninstallCursorHooks() {
        updateCursorHooks(userMessage: "Removing Cursor hooks.", intent: .uninstalled) { manager in
            try manager.uninstall()
        }
    }

    func installGeminiHooks() {
        guard let hooksBinaryURL else {
            onStatusMessage?("Could not find a local OpenIslandHooks binary. Build the package first.")
            return
        }

        updateGeminiHooks(userMessage: "Installing Gemini hooks.", intent: .installed) { manager in
            try manager.install(hooksBinaryURL: hooksBinaryURL)
        }
    }

    func uninstallGeminiHooks() {
        updateGeminiHooks(userMessage: "Removing Gemini hooks.", intent: .uninstalled) { manager in
            try manager.uninstall()
        }
    }

    func installKimiHooks() {
        guard let hooksBinaryURL else {
            onStatusMessage?("Could not find a local OpenIslandHooks binary. Build the package first.")
            return
        }

        updateKimiHooks(userMessage: "Installing Kimi hooks.", intent: .installed) { manager in
            try manager.install(hooksBinaryURL: hooksBinaryURL)
        }
    }

    func uninstallKimiHooks() {
        updateKimiHooks(userMessage: "Removing Kimi hooks.", intent: .uninstalled) { manager in
            try manager.uninstall()
        }
    }

    func installClaudeUsageBridge() {
        updateClaudeUsageBridge(userMessage: "Installing Claude usage bridge.", intent: .installed) { manager in
            do {
                return try manager.install()
            } catch ClaudeStatusLineInstallationError.existingStatusLineConflict {
                // User already has a custom statusLine (e.g. claude-hud). Install as a
                // wrapper so their script keeps running and we still get rate_limits.
                return try manager.installAsWrapper()
            }
        }
    }

    func uninstallClaudeUsageBridge() {
        updateClaudeUsageBridge(userMessage: "Removing Claude usage bridge.", intent: .uninstalled) { manager in
            try manager.uninstall()
        }
    }

    // MARK: - Monitoring

    func startAntigravityUsageMonitoringIfNeeded() {
        guard antigravityUsageMonitorTask == nil, AntigravityUsageBridge.isInstalled else { return }
        antigravityUsageSnapshot = antigravityUsageSnapshot ?? (try? AntigravityUsageLoader.load())
        showsAntigravityUsage = true
        antigravityUsageStatus = .checking
        installUsageWorkspaceObserversIfNeeded()
        antigravityUsageMonitorTask = Task { [weak self] in
            var schedule = AntigravityUsageSchedule(startingAt: .now)
            while !Task.isCancelled {
                if schedule.advanceIfDue(at: .now) {
                    antigravityUsageLogger.notice("Scheduled hourly Antigravity usage check")
                }
                guard let self else { return }
                let onDemand = self.antigravityRefreshRequested
                if onDemand || schedule.hasPendingHourlyCheck {
                    let finished = await self.checkAntigravityUsage(onDemand: onDemand)
                    if finished {
                        if onDemand, schedule.advanceIfDue(at: .now) {
                            antigravityUsageLogger.notice("Manual refresh also served the hourly Antigravity check")
                        }
                        schedule.completePendingCheck()
                    }
                }
                guard !Task.isCancelled else { return }
                await self.waitForAntigravityUsageCheck(until: schedule.nextWake(after: .now))
            }
        }
    }

    func requestAntigravityUsageRefresh(from meter: AntigravityUsageSnapshot.Meter) {
        guard antigravityUsageMonitorTask != nil, !antigravityRefreshRequested,
              !isRefreshingAntigravityUsage else { return }
        antigravityRefreshRequested = true
        setAntigravityUsageStatus(.checking)
        antigravityUsageLogger.notice("Antigravity usage refresh requested from \(meter.rawValue, privacy: .public)")
        antigravityUsageSleep?.cancel()
    }

    func stopAntigravityUsageMonitoring() {
        antigravityUsageMonitorTask?.cancel()
        antigravityUsageMonitorTask = nil
        antigravityUsageSleep?.cancel()
        antigravityUsageSleep = nil
        antigravityRefreshRequested = false
        isRefreshingAntigravityUsage = false
        showsAntigravityUsage = false
        removeUsageWorkspaceObserversIfIdle()
    }

    private func waitForAntigravityUsageCheck(until deadline: ContinuousClock.Instant) async {
        guard !antigravityRefreshRequested, !Task.isCancelled else { return }
        let sleep = Task<Void, Never> {
            try? await Task.sleep(until: deadline, clock: .continuous)
        }
        antigravityUsageSleep = sleep
        await sleep.value
        if !Task.isCancelled { antigravityUsageSleep = nil }
    }

    /// Returns true when the current scheduled slot has been served.
    private func checkAntigravityUsage(onDemand: Bool) async -> Bool {
        antigravityRefreshRequested = false
        isRefreshingAntigravityUsage = onDemand
        defer { if !Task.isCancelled { isRefreshingAntigravityUsage = false } }
        if onDemand { setAntigravityUsageStatus(.checking) }
        antigravityUsageLogger.notice("Starting Antigravity CLI quota lookup (manual: \(onDemand))")
        let cliReading = await AntigravityUsageBridge.captureFromCLI()
        guard !Task.isCancelled else { return false }
        switch cliReading {
        case .success(let snapshot):
            return saveAntigravityUsage(snapshot, onDemand: onDemand, source: "CLI")
        case .failure(let reason):
            guard onDemand, reason == .cliUnavailable,
                  let pid = AntigravityUsageBridge.runningProcessIdentifier,
                  AntigravityUsageBridge.hasAccessibility else {
                setAntigravityUsageStatus(.retrying(reason))
                return false
            }
            antigravityUsageLogger.notice("Antigravity CLI quota lookup failed (\(reason.rawValue, privacy: .public)); using Settings for this click")
            return await refreshAntigravityUsageFromSettings(processIdentifier: pid)
        }
    }

    private func refreshAntigravityUsageFromSettings(processIdentifier: pid_t) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !Task.isCancelled, MuseUsageBridge.isOpeningSettings, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(250))
        }
        guard !Task.isCancelled else { return false }
        let reading = await AntigravityUsageBridge.refreshByOpeningSettings(
            processIdentifier: processIdentifier,
            onDemand: true
        )
        guard !Task.isCancelled else { return false }

        switch reading {
        case .success(let snapshot):
            return saveAntigravityUsage(snapshot, onDemand: true, source: "Settings")
        case .failure(.accessibilityNotGranted):
            setAntigravityUsageStatus(.waitingForAccessibility)
            return false
        case .failure(.waitingForIdle):
            setAntigravityUsageStatus(.waitingForIdle)
            return false
        case .failure(.settingsInUse):
            setAntigravityUsageStatus(.waitingForModelsPage)
            return false
        case .failure(let reason):
            setAntigravityUsageStatus(.retrying(reason))
            return false
        }
    }

    private func saveAntigravityUsage(
        _ snapshot: AntigravityUsageSnapshot, onDemand: Bool, source: String
    ) -> Bool {
        do {
            try AntigravityUsageLoader.write(snapshot)
        } catch {
            setAntigravityUsageStatus(.retrying(.snapshotWriteFailed))
            return false
        }
        antigravityUsageSnapshot = snapshot
        setAntigravityUsageStatus(.current)
        antigravityUsageLogger.notice("Saved all four Antigravity quota states (source: \(source, privacy: .public), manual: \(onDemand))")
        return true
    }

    private func setAntigravityUsageStatus(_ status: AntigravityUsageBridge.RefreshStatus) {
        guard antigravityUsageStatus != status else { return }
        antigravityUsageStatus = status
        if case .retrying(let reason) = status {
            antigravityUsageLogger.notice("Antigravity usage check failed: \(reason.rawValue, privacy: .public)")
        } else {
            antigravityUsageLogger.notice("\(status.detail, privacy: .public)")
        }
    }

    func startMuseUsageMonitoringIfNeeded() {
        guard museUsageMonitorTask == nil else { return }

        museUsageSnapshot = museUsageSnapshot ?? (try? MuseUsageLoader.load())
        museUsageStatus = .checking
        installUsageWorkspaceObserversIfNeeded()
        museUsageMonitorTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let delay = await self?.checkMuseUsage(), !Task.isCancelled else { return }
                await self?.waitForMuseUsageCheck(for: delay)
            }
        }
    }

    func requestMuseUsageRefresh() {
        guard museUsageMonitorTask != nil else { return }
        museRefreshRequestedAt = .now
        setMuseUsageStatus(.checking)
        museUsageLogger.notice("Muse usage refresh requested from the card")
        museUsageSleep?.cancel()
    }

    func stopMuseUsageMonitoring() {
        museUsageMonitorTask?.cancel()
        museUsageMonitorTask = nil
        museUsageSleep?.cancel()
        museUsageSleep = nil
        museRefreshRequestedAt = nil
        museSettingsRetryAt = nil
        removeUsageWorkspaceObserversIfIdle()
    }

    private func installUsageWorkspaceObserversIfNeeded() {
        guard usageWorkspaceObservers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter

        let launchObserver = center.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let bundleID = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            guard let bundleID else { return }
            Task { @MainActor [weak self] in
                self?.handleTargetAppLaunched(bundleIdentifier: bundleID)
            }
        }

        let wakeObserver = center.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.wakeUsageMonitorsIfStale()
            }
        }

        let unlockObserver = center.addObserver(
            forName: NSWorkspace.sessionDidBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.wakeUsageMonitorsIfStale()
            }
        }

        usageWorkspaceObservers = [launchObserver, wakeObserver, unlockObserver]
    }

    private func removeUsageWorkspaceObserversIfIdle() {
        guard antigravityUsageMonitorTask == nil, museUsageMonitorTask == nil else { return }
        let center = NSWorkspace.shared.notificationCenter
        for observer in usageWorkspaceObservers {
            center.removeObserver(observer)
        }
        usageWorkspaceObservers.removeAll()
    }

    private func handleTargetAppLaunched(bundleIdentifier: String) {
        if bundleIdentifier == "com.google.antigravity", antigravityUsageMonitorTask != nil {
            let needsCheck = antigravityUsageSnapshot.map {
                Date.now.timeIntervalSince($0.capturedAt) >= AntigravityUsageBridge.maxReadingAge
                    || !$0.hasAnyUsableReading()
            } ?? true
            if needsCheck {
                antigravityUsageSleep?.cancel()
            }
        } else if bundleIdentifier == "com.meta.endo", museUsageMonitorTask != nil {
            let isFresh = museUsageSnapshot?.isFresh(maxAge: TimeInterval(MuseUsageBridge.pollingIntervalSeconds)) ?? false
            if !isFresh {
                museSettingsRetryAt = nil
                museUsageSleep?.cancel()
            }
        }
    }

    private func wakeUsageMonitorsIfStale() {
        if antigravityUsageMonitorTask != nil {
            let needsCheck = antigravityUsageSnapshot.map {
                Date.now.timeIntervalSince($0.capturedAt) >= AntigravityUsageBridge.maxReadingAge
                    || !$0.hasAnyUsableReading()
            } ?? true
            if needsCheck {
                antigravityUsageSleep?.cancel()
            }
        }
        if museUsageMonitorTask != nil {
            let isFresh = museUsageSnapshot?.isFresh(maxAge: TimeInterval(MuseUsageBridge.pollingIntervalSeconds)) ?? false
            if !isFresh {
                museUsageSleep?.cancel()
            }
        }
    }

    private func waitForMuseUsageCheck(for delay: Duration) async {
        guard museRefreshRequestedAt == nil, !Task.isCancelled else { return }
        let sleep = Task {
            let deadline = ContinuousClock.now.advanced(by: delay)
            try? await Task.sleep(until: deadline, clock: .continuous)
        }
        museUsageSleep = sleep
        await sleep.value
        if !Task.isCancelled { museUsageSleep = nil }
    }

    private func checkMuseUsage() async -> Duration {
        let hourlyDelay = Duration.seconds(MuseUsageBridge.pollingIntervalSeconds)
        let requestedAt = museRefreshRequestedAt
        museRefreshRequestedAt = nil
        let isManual = requestedAt != nil
        if isManual || museUsageStatus == .current {
            setMuseUsageStatus(.checking)
        }
        guard let pid = MuseUsageBridge.runningProcessIdentifier() else {
            museSettingsRetryAt = nil
            setMuseUsageStatus(.waitingForMuse)
            return hourlyDelay
        }

        // Background hourly check is strictly passive (never activates or opens UI).
        var reading = await Task.detached(priority: .utility) {
            MuseUsageBridge.capture(processIdentifier: pid)
        }.value
        guard !Task.isCancelled else { return .zero }

        if isManual,
           case .failure(let reason) = reading,
           reason == .settingsNotOpen || reason == .windowsUnavailable {
            guard MuseUsageBridge.canOpenSettings(onDemand: true) else {
                setMuseUsageStatus(.waitingForIdle)
                return hourlyDelay
            }
            setMuseUsageStatus(.checking)
            reading = await MuseUsageBridge.refreshByOpeningSettings(
                processIdentifier: pid,
                onDemand: true
            )
            guard !Task.isCancelled else { return .zero }
        }

        switch reading {
        case .success(let snapshot):
            museUsageSnapshot = snapshot
            museSettingsRetryAt = nil
            museRefreshRequestedAt = nil
            do {
                try MuseUsageLoader.write(snapshot)
            } catch {
                museUsageLogger.error("Could not save the Muse usage reading")
            }
            setMuseUsageStatus(.current)
            museUsageLogger.notice("Muse usage check completed with a live reading")
            return hourlyDelay
        case .failure(.accessibilityNotGranted):
            setMuseUsageStatus(.waitingForAccessibility)
            return hourlyDelay
        case .failure(.settingsNotOpen), .failure(.windowsUnavailable):
            setMuseUsageStatus(.waitingForIdle)
            return hourlyDelay
        case .failure(let reason):
            setMuseUsageStatus(.retrying(reason))
            return hourlyDelay
        }
    }

    private func setMuseUsageStatus(_ status: MuseUsageBridge.RefreshStatus) {
        guard museUsageStatus != status else { return }
        museUsageStatus = status
        if case .retrying(let reason) = status {
            museUsageLogger.notice("Muse usage check will retry: \(reason.rawValue, privacy: .public)")
        } else {
            museUsageLogger.notice("\(status.detail, privacy: .public)")
        }
    }

    func startClaudeUsageMonitoringIfNeeded() {
        guard claudeUsageMonitorTask == nil else { return }

        claudeUsageMonitorTask = Task { @MainActor [weak self] in
            guard let self else { return }

            while !Task.isCancelled {
                self.refreshClaudeUsageState()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    func startCodexUsageMonitoringIfNeeded() {
        guard codexUsageMonitorTask == nil else { return }

        codexUsageMonitorTask = Task { @MainActor [weak self] in
            guard let self else { return }

            while !Task.isCancelled {
                self.refreshCodexUsageState()
                try? await Task.sleep(for: .seconds(3_600))
            }
        }
    }

    func startGrokUsageMonitoringIfNeeded() {
        guard grokUsageMonitorTask == nil else { return }
        grokUsageMonitorTask = Task { @MainActor [weak self] in
            guard let self else { return }

            while !Task.isCancelled {
                self.refreshGrokUsageState()
                try? await Task.sleep(for: .seconds(3_600))
            }
        }
    }

    /// WorkBuddy points balance — retained for rollback, no longer started.
    func startWorkBuddyUsageMonitoringIfNeeded() {
        guard workBuddyUsageMonitorTask == nil else { return }

        workBuddyUsageMonitorTask = Task { @MainActor [weak self] in
            guard let self else { return }

            while !Task.isCancelled {
                try? await Task.sleep(for: WorkBuddyUsageRefreshPolicy.pollingInterval)
                guard !Task.isCancelled else { return }

                let shouldForceRefresh = WorkBuddyUsageRefreshPolicy.shouldForceRefresh(
                    isApplicationActive: WorkBuddyUsageBridge.isApplicationActive()
                )
                self.refreshWorkBuddyUsageState(forceRefresh: shouldForceRefresh)
            }
        }
    }

    /// OpenCode / Copilot premium quota — retained but no longer started.
    func startOpenCodeUsageMonitoringIfNeeded() {
        guard openCodeUsageMonitorTask == nil else { return }

        openCodeUsageMonitorTask = Task { @MainActor [weak self] in
            guard let self else { return }

            while !Task.isCancelled {
                self.refreshOpenCodeUsageState()
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    /// Check local changes every minute. Keep network fallback hourly or manual.
    func startGrokBotUsageMonitoringIfNeeded() {
        guard grokBotUsageMonitorTask == nil else { return }

        grokBotUsageMonitorTask = Task { @MainActor [weak self] in
            // AppModel already requests a full refresh at startup.
            var nextFullRefresh = Date.now.addingTimeInterval(3_600)
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                guard let self else { return }
                if Date.now >= nextFullRefresh {
                    self.refreshGrokBotUsageState()
                    nextFullRefresh = Date.now.addingTimeInterval(3_600)
                    continue
                }
                let local = await Task.detached(priority: .utility) {
                    try? GrokBotUsageLoader.readGrokBotAppPersistence(
                        from: GrokBotUsageLoader.defaultGrokBotPersistenceDirectoryURL
                    )
                }.value
                if let local, local != self.grokBotUsageSnapshot,
                   (local.capturedAt ?? .distantPast) >= (self.grokBotUsageSnapshot?.capturedAt ?? .distantPast) {
                    self.grokBotUsageSnapshot = local
                }
            }
        }
    }

    /// Near-real-time refresh when `unified.jsonl` is appended (session start,
    /// mid-session billing refresh). Complements the 15s timer.
    private func startGrokUsageLogWatcherIfNeeded() {
        guard grokUsageLogWatchSource == nil else { return }

        let path = GrokUsageLoader.defaultLogURL.path
        guard FileManager.default.fileExists(atPath: path) else { return }

        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return }

        grokUsageLogWatchFileDescriptor = fd
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .rename, .delete, .attrib],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            guard let self else { return }
            self.refreshGrokUsageState()

            // Log rotation / replace: drop the old fd watch and re-arm.
            let data = source.data
            if data.contains(.rename) || data.contains(.delete) {
                self.stopGrokUsageLogWatcher()
                self.startGrokUsageLogWatcherIfNeeded()
            }
        }
        source.setCancelHandler {
            if fd >= 0 {
                close(fd)
            }
        }
        grokUsageLogWatchSource = source
        source.resume()
    }

    private func stopGrokUsageLogWatcher() {
        grokUsageLogWatchSource?.cancel()
        grokUsageLogWatchSource = nil
        grokUsageLogWatchFileDescriptor = -1
    }

    // MARK: - Internal: readClaudeUsageState

    nonisolated func readClaudeUsageState(
        repairManagedBridgeIfNeeded: Bool
    ) throws -> (
        status: ClaudeStatusLineInstallationStatus,
        snapshot: ClaudeUsageSnapshot?,
        repairedManagedBridge: Bool
    ) {
        let manager = ClaudeStatusLineInstallationManager()
        var status = try manager.status()
        var repairedManagedBridge = false

        if repairManagedBridgeIfNeeded && status.managedStatusLineNeedsRepair {
            status = try manager.install()
            repairedManagedBridge = true
        }

        let snapshot = try ClaudeUsageLoader.load()
        return (status, snapshot, repairedManagedBridge)
    }

    // MARK: - Private helpers

    private func updateCodexHooks(
        userMessage: String,
        intent: AgentHookIntent,
        operation: @escaping (CodexHookInstallationManager) throws -> CodexHookInstallationStatus
    ) {
        isCodexSetupBusy = true
        onStatusMessage?(userMessage)

        Task { [weak self] in
            guard let self else { return }

            defer { self.isCodexSetupBusy = false }

            do {
                let status = try operation(self.codexHookInstallationManager)
                self.codexHookStatus = status
                self.intentStore.setIntent(intent, for: .codex)
                if status.managedHooksPresent {
                    self.onStatusMessage?("Codex hooks are installed and ready.")
                } else {
                    self.onStatusMessage?("Codex hooks are not installed.")
                }
            } catch {
                self.onStatusMessage?("Codex hook update failed: \(error.localizedDescription)")
            }
        }
    }

    private func updateClaudeHooks(
        userMessage: String,
        intent: AgentHookIntent,
        operation: @escaping (ClaudeHookInstallationManager) throws -> ClaudeHookInstallationStatus
    ) {
        isClaudeHookSetupBusy = true
        onStatusMessage?(userMessage)

        Task { [weak self] in
            guard let self else { return }

            defer { self.isClaudeHookSetupBusy = false }

            do {
                let status = try operation(self.claudeHookInstallationManager)
                self.claudeHookStatus = status
                self.intentStore.setIntent(intent, for: .claudeCode)
                if status.managedHooksPresent {
                    self.onStatusMessage?(status.hasClaudeIslandHooks
                        ? "Claude hooks are installed. claude-island hooks are also still present."
                        : "Claude hooks are installed and ready.")
                } else {
                    self.onStatusMessage?("Claude hooks are not installed.")
                }
            } catch {
                self.onStatusMessage?("Claude hook update failed: \(error.localizedDescription)")
            }
        }
    }

    private func updateCursorHooks(
        userMessage: String,
        intent: AgentHookIntent,
        operation: @escaping (CursorHookInstallationManager) throws -> CursorHookInstallationStatus
    ) {
        isCursorHookSetupBusy = true
        onStatusMessage?(userMessage)

        Task { [weak self] in
            guard let self else { return }

            defer { self.isCursorHookSetupBusy = false }

            do {
                let status = try operation(self.cursorHookInstallationManager)
                self.cursorHookStatus = status
                self.intentStore.setIntent(intent, for: .cursor)
                if status.managedHooksPresent {
                    self.onStatusMessage?("Cursor hooks are installed and ready.")
                } else {
                    self.onStatusMessage?("Cursor hooks are not installed.")
                }
            } catch {
                self.onStatusMessage?("Cursor hook update failed: \(error.localizedDescription)")
            }
        }
    }

    private func updateGeminiHooks(
        userMessage: String,
        intent: AgentHookIntent,
        operation: @escaping (GeminiHookInstallationManager) throws -> GeminiHookInstallationStatus
    ) {
        isGeminiHookSetupBusy = true
        onStatusMessage?(userMessage)

        Task { [weak self] in
            guard let self else { return }

            defer { self.isGeminiHookSetupBusy = false }

            do {
                let status = try operation(self.geminiHookInstallationManager)
                self.geminiHookStatus = status
                self.intentStore.setIntent(intent, for: .gemini)
                if status.managedHooksPresent {
                    self.onStatusMessage?("Gemini hooks are installed and ready.")
                } else {
                    self.onStatusMessage?("Gemini hooks are not installed.")
                }
            } catch {
                self.onStatusMessage?("Gemini hook update failed: \(error.localizedDescription)")
            }
        }
    }

    private func updateKimiHooks(
        userMessage: String,
        intent: AgentHookIntent,
        operation: @escaping (KimiHookInstallationManager) throws -> KimiHookInstallationStatus
    ) {
        isKimiHookSetupBusy = true
        onStatusMessage?(userMessage)

        Task { [weak self] in
            guard let self else { return }

            defer { self.isKimiHookSetupBusy = false }

            do {
                let status = try operation(self.kimiHookInstallationManager)
                self.kimiHookStatus = status
                self.intentStore.setIntent(intent, for: .kimi)
                if status.managedHooksPresent {
                    self.onStatusMessage?("Kimi hooks are installed and ready.")
                } else {
                    self.onStatusMessage?("Kimi hooks are not installed.")
                }
            } catch {
                self.onStatusMessage?("Kimi hook update failed: \(error.localizedDescription)")
            }
        }
    }

    private func updateClaudeUsageBridge(
        userMessage: String,
        intent: AgentHookIntent,
        operation: @escaping (ClaudeStatusLineInstallationManager) throws -> ClaudeStatusLineInstallationStatus
    ) {
        isClaudeUsageSetupBusy = true
        onStatusMessage?(userMessage)

        Task { [weak self] in
            guard let self else { return }

            defer { self.isClaudeUsageSetupBusy = false }

            do {
                let status = try operation(self.claudeStatusLineInstallationManager)
                self.claudeStatusLineStatus = status
                self.claudeUsageSnapshot = try ClaudeUsageLoader.load()
                self.intentStore.setIntent(intent, for: .claudeUsageBridge)
                if status.managedStatusLineInstalled {
                    if status.managedStatusLineIsWrapper {
                        self.onStatusMessage?("Claude usage bridge installed in wrapper mode — your existing statusLine is preserved. Start a Claude Code turn to refresh cached rate limits.")
                    } else {
                        self.onStatusMessage?("Claude usage bridge is installed. Start a Claude Code turn to refresh cached rate limits.")
                    }
                } else {
                    self.onStatusMessage?("Claude usage bridge is not installed.")
                }
            } catch {
                self.onStatusMessage?("Claude usage bridge update failed: \(error.localizedDescription)")
            }
        }
    }

    private func loadBundledOpenCodePlugin() -> Data? {
        // Use appResources which searches both Contents/Resources/ and .app root
        if let url = Bundle.appResources.url(forResource: "open-island-opencode", withExtension: "js") {
            return try? Data(contentsOf: url)
        }

        // Fallback: Bundle.main for Xcode builds
        if let url = Bundle.main.url(forResource: "open-island-opencode", withExtension: "js") {
            return try? Data(contentsOf: url)
        }

        return nil
    }
}
