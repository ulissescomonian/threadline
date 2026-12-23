import AppKit
import ConversationCore
import Foundation
import Observation
import OSLog
import ThreadlineRuntime

private actor LatestIngestionProgressBuffer {
    private var latest: IngestionProgress?

    func submit(_ progress: IngestionProgress) {
        latest = progress
    }

    func takeLatest() -> IngestionProgress? {
        defer { latest = nil }
        return latest
    }

    func reset() {
        latest = nil
    }
}

private final class NotificationObservation: @unchecked Sendable {
    private let center: NotificationCenter
    private let token: NSObjectProtocol

    init(center: NotificationCenter, token: NSObjectProtocol) {
        self.center = center
        self.token = token
    }

    deinit {
        center.removeObserver(token)
    }
}

/// A deliberately separate observation domain for high-frequency ingestion
/// telemetry. Updating this object invalidates only the small progress view
/// that reads it, instead of the navigation split view and transcript.
@MainActor
@Observable
final class IngestionPresentation {
    private(set) var provider: ProviderKind?
    private(set) var processedConversationCount = 0

    fileprivate func reset() {
        provider = nil
        processedConversationCount = 0
    }

    fileprivate func publish(_ progress: IngestionProgress) {
        provider = progress.provider
        processedConversationCount = progress.committedConversationCount
    }
}

@MainActor
@Observable
final class AppModel {
    enum RecoverableAction { case start, reload, refresh, sync }
    enum SidebarSelection: Hashable {
        case all
        case codex
        case claude
        case favorites
        case attention
    }

    var conversations: [ConversationSummary] = []
    var selectedConversationID: String?
    var selectedDetail: ConversationDetail?
    var sidebarSelection: SidebarSelection = .all
    var searchText = ""
    var health = HealthSnapshot()
    var isLoading = false
    var isImporting = false
    var isSyncing = false
    private(set) var syncProgress: SyncProgress?
    var errorMessage: String?
    var deviceSnapshot: DeviceRegistrySnapshot?
    var isLoadingDevices = false
    var deviceError: String?
    var syncConfiguration: SyncConfigurationSnapshot?
    var isLoadingSyncConfiguration = false
    var isChangingSyncConfiguration = false
    var syncConfigurationError: String?
    private(set) var automaticReconciliationError: String?
    var latestRecoveryKey: String?
    /// Size of the sync space in the cloud folder, refreshed in the background.
    private(set) var storageUsage: SyncStorageUsage?
    /// Outcome of the most recent storage-maintenance pass.
    private(set) var storageCompaction: SyncStorageCompaction?
    private(set) var isOptimizingStorage = false
    /// Removing superseded versions deletes files from the user's cloud
    /// storage, so it stays off until the user turns it on.
    var optimizesSyncStorage = UserDefaults.standard.bool(forKey: AppModel.optimizesSyncStorageKey) {
        didSet {
            guard optimizesSyncStorage != oldValue else { return }
            UserDefaults.standard.set(optimizesSyncStorage, forKey: Self.optimizesSyncStorageKey)
            if optimizesSyncStorage {
                Task { await automaticReconciliationScheduler?.request(.periodic) }
            }
        }
    }
    /// Result of the most recent exchange of resumable sessions.
    private(set) var sessionContinuity: SessionContinuitySummary?
    private(set) var sessionContinuityError: String?
    private(set) var isStoppingSessionContinuity = false
    @ObservationIgnored private var sessionProgressShownAt: ContinuousClock.Instant?
    /// Adds files to the histories of Claude Code and Codex, so it stays off
    /// until the user turns it on.
    private(set) var continuesSessions = UserDefaults.standard.bool(forKey: AppModel.continuesSessionsKey)
    private(set) var recoverableAction: RecoverableAction?
    @ObservationIgnored let ingestionPresentation = IngestionPresentation()

    /// Global durable count from SQLite, independent of the active provider,
    /// favorites, attention, or search filter.
    var totalConversationCount: Int {
        health.indexedConversationCount
    }

    /// Written by the runtime only after an entire synchronization succeeds.
    /// Page-level storage timestamps must not be presented as completed syncs.
    var lastSuccessfulSyncAt: Date? {
        syncConfiguration?.lastSuccessfulSyncAt
    }

    var isReconciliationBusy: Bool {
        isImporting
            || isSyncing
            || isChangingSyncConfiguration
    }

    var isConfigurationBusy: Bool {
        isReconciliationBusy || isAutomaticReconciliationRunning
    }

    private var services: ApplicationServices?
    @ObservationIgnored private var libraryRequestGeneration = 0
    @ObservationIgnored private var healthRequestGeneration = 0
    @ObservationIgnored private var detailRequestGeneration = 0
    @ObservationIgnored private var detailRequestID: String?
    @ObservationIgnored private let ingestionProgressBuffer = LatestIngestionProgressBuffer()
    @ObservationIgnored private var ingestionProgressTask: Task<Void, Never>?
    @ObservationIgnored private var syncInvocationID: UUID?
    @ObservationIgnored private var revealedImportQueries: Set<LibraryQuery> = []
    @ObservationIgnored private var automaticReconciliationScheduler: AutomaticReconciliationScheduler?
    @ObservationIgnored private var sourceEventMonitor: FileSystemEventMonitor?
    @ObservationIgnored private var wakeObservation: NotificationObservation?
    @ObservationIgnored private var startupTask: Task<Void, Never>?
    @ObservationIgnored private var integrityMaintenanceTask: Task<Void, Never>?
    @ObservationIgnored private var pendingSourceEvents: [SourceFileSystemChanges.Event] = []
    @ObservationIgnored private var automaticSyncFailureCount = 0
    @ObservationIgnored private var automaticSyncNotBefore: Date?
    /// Set when the user asks to refresh or sync while an automatic run is in
    /// progress: the follow-up publishes everything instead of waiting for
    /// active conversations to settle.
    @ObservationIgnored private var userRequestedFollowUp = false
    @ObservationIgnored private var storageUsageRefreshedAt: Date?
    @ObservationIgnored private var storageUsageTask: Task<Void, Never>?
    private var isAutomaticReconciliationRunning = false

    private static let optimizesSyncStorageKey = "optimizesSyncStorage"
    static let continuesSessionsKey = "continuesSessions"
    /// Upper bound for maintenance inside one automatic run.
    private static let storageMaintenanceBudget = Duration.seconds(240)

    private static let syncSetupLogger = Logger(subsystem: "com.ulisses.threadline", category: "sync-setup")
    private static let logger = Logger(
        subsystem: "com.ulisses.threadline",
        category: "automatic-reconciliation"
    )

    /// Progress is useful feedback, but it is not frame-level information.
    /// Publishing at 0.8 Hz keeps VoiceOver and visible status current without
    /// forcing SwiftUI to continuously reconcile views during SQLite writes.
    private static let ingestionProgressPublishInterval = Duration.milliseconds(1_250)

    private struct LibraryQuery: Hashable {
        let text: String?
        let provider: ProviderKind?
        let favoritesOnly: Bool
        let sidebarSelection: SidebarSelection
    }

    private enum ReconciliationStepResult {
        case success
        case failure(String)
        case cancelled

        var failureMessage: String? {
            guard case let .failure(message) = self else { return nil }
            return message
        }
    }

    deinit {
        sourceEventMonitor?.stop()
        integrityMaintenanceTask?.cancel()
        let scheduler = automaticReconciliationScheduler
        Task {
            await scheduler?.stop()
        }
    }

    func start() async {
        if let startupTask {
            await startupTask.value
            return
        }
        guard services == nil else { return }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performStartup()
        }
        startupTask = task
        await task.value
    }

    private func performStartup() async {
        defer { startupTask = nil }
        isLoading = true
        do {
            let services = try await ApplicationServices.makeDefault()
            self.services = services
            syncConfiguration = await services.syncConfigurationSnapshot()
            // The cached registry is cheap and immediately useful. Its selected
            // folder transport is refreshed independently so device discovery
            // never delays the durable library or provider import.
            deviceSnapshot = await services.devicesSnapshot(refreshRemote: false)
            Task { [weak self] in
                await self?.loadDevices(refreshRemote: true)
            }
            // Show the durable local library immediately. Source discovery can
            // take time on large histories and must never block first paint.
            await reload()
            isLoading = false
            await startAutomaticReconciliation(configuration: services.configuration)
            startIntegrityMaintenance()
        } catch {
            isLoading = false
            recoverableAction = .start
            errorMessage = error.localizedDescription
        }
    }

    func reload(
        refreshSelectedDetail: Bool = false,
        reportErrors: Bool = true
    ) async {
        await loadLibrary(
            refreshHealth: true,
            refreshSelectedDetail: refreshSelectedDetail,
            reportErrors: reportErrors
        )
    }

    /// Reloads the current list/filter without performing status diagnostics.
    /// This is used for UI navigation and search while ingestion may own the
    /// storage actor; explicit refresh/sync operations still request health.
    func reloadCurrentView(refreshSelectedDetail: Bool = false) async {
        await loadLibrary(
            refreshHealth: false,
            refreshSelectedDetail: refreshSelectedDetail,
            reportErrors: true
        )
    }

    /// Refreshes the small status snapshot used by the menu bar without
    /// scanning providers or rebuilding the conversation list.
    func refreshStatus() async {
        guard let services else { return }
        healthRequestGeneration &+= 1
        let generation = healthRequestGeneration
        let snapshot = await services.healthSnapshot()
        let configuration = await services.syncConfigurationSnapshot()
        guard generation == healthRequestGeneration else { return }
        if health != snapshot {
            health = snapshot
        }
        if syncConfiguration != configuration {
            syncConfiguration = configuration
        }
    }

    func selectConversation(
        _ id: String?,
        forceReload: Bool = false,
        reportErrors: Bool = true
    ) async {
        if !forceReload, let id {
            if id == detailRequestID { return }
            if id == selectedConversationID, selectedDetail?.id == id { return }
        } else if !forceReload,
                  selectedConversationID == nil,
                  selectedDetail == nil {
            return
        }

        detailRequestGeneration &+= 1
        let generation = detailRequestGeneration
        if selectedConversationID != id {
            selectedConversationID = id
        }
        guard let id, let services else {
            detailRequestID = nil
            if selectedDetail != nil {
                selectedDetail = nil
            }
            return
        }

        detailRequestID = id
        if let currentDetail = selectedDetail, currentDetail.id != id {
            selectedDetail = nil
        }
        do {
            let detail = try await services.store.conversation(id: id)
            guard generation == detailRequestGeneration,
                  selectedConversationID == id else { return }
            if selectedDetail != detail {
                selectedDetail = detail
            }
            detailRequestID = nil
        } catch {
            guard generation == detailRequestGeneration else { return }
            detailRequestID = nil
            if reportErrors {
                recoverableAction = .reload
                errorMessage = error.localizedDescription
            } else {
                Self.logger.error(
                    "Automatic detail reload failed: \(error.localizedDescription, privacy: .private(mask: .hash))"
                )
            }
        }
    }

    func refresh() async {
        guard let services else { return }
        if isAutomaticReconciliationRunning, !isReconciliationBusy {
            // A user explicitly asked to refresh. Do not let this follow-up
            // inherit an empty FSEvents path set from the automatic run.
            userRequestedFollowUp = true
            await automaticReconciliationScheduler?.request(.wake)
            return
        }
        guard !isReconciliationBusy else { return }
        await prepareIngestionPresentation()
        isImporting = true
        defer { isImporting = false }
        do {
            let progressBuffer = ingestionProgressBuffer
            try await services.ingestAll { progress in
                await progressBuffer.submit(progress)
            }
            await flushPendingIngestionProgress()
            await reload(refreshSelectedDetail: true)
        } catch is CancellationError {
            cancelIngestionProgressPublishing()
            return
        } catch {
            cancelIngestionProgressPublishing()
            recoverableAction = .refresh
            errorMessage = error.localizedDescription
        }
    }

    func syncNow() async {
        guard let services else { return }
        if isAutomaticReconciliationRunning, !isReconciliationBusy {
            userRequestedFollowUp = true
            await automaticReconciliationScheduler?.request(.wake)
            return
        }
        guard !isReconciliationBusy else { return }
        let result = await synchronize(
            services: services,
            reportErrors: true,
            reloadAfterward: true,
            presentsProgress: true,
            automaticTrigger: nil
        )
        if case .cancelled = result { return }
        if continuesSessions {
            // Sessions are exchanged by the automatic run, which never overlaps.
            userRequestedFollowUp = true
            await automaticReconciliationScheduler?.request(.wake)
        }
    }

    func setContinuesSessions(_ isEnabled: Bool) async {
        guard isEnabled != continuesSessions else { return }
        sessionContinuityError = nil
        if isEnabled {
            continuesSessions = true
            UserDefaults.standard.set(true, forKey: Self.continuesSessionsKey)
            userRequestedFollowUp = true
            await automaticReconciliationScheduler?.request(.wake)
            return
        }
        isStoppingSessionContinuity = true
        defer { isStoppingSessionContinuity = false }
        do {
            try await services?.stopSharingSessions()
            continuesSessions = false
            sessionContinuity = nil
            UserDefaults.standard.set(false, forKey: Self.continuesSessionsKey)
        } catch {
            sessionContinuityError = error.localizedDescription
        }
    }

    /// Runs inside the automatic reconciliation, before the library
    /// synchronizes: these are the conversations someone wants to continue now,
    /// and a library that cannot finish must not hold them back.
    private func continueSessions(_ services: ApplicationServices, immediately: Bool) async {
        guard continuesSessions, !Task.isCancelled else { return }
        do {
            guard let summary = try await services.continueSessions(immediately: immediately, onProgress: {
                [weak self] progress in await self?.showSessionProgress(progress)
            }) else { return }
            if summary != sessionContinuity {
                sessionContinuity = summary
                storageUsageRefreshedAt = nil
            }
            if sessionContinuityError != nil { sessionContinuityError = nil }
        } catch is CancellationError {
            return
        } catch {
            sessionContinuityError = error.localizedDescription
            Self.logger.error(
                "Session exchange stopped: \(error.localizedDescription, privacy: .private(mask: .hash))"
            )
        }
    }

    /// Only the counters of a long exchange change, at a calm pace.
    private func showSessionProgress(_ progress: SessionContinuitySummary) {
        let now = ContinuousClock.now
        if let sessionProgressShownAt, now - sessionProgressShownAt < .seconds(1) { return }
        sessionProgressShownAt = now
        if progress != sessionContinuity { sessionContinuity = progress }
    }

    private func synchronize(
        services: ApplicationServices,
        reportErrors: Bool,
        reloadAfterward: Bool,
        presentsProgress: Bool,
        automaticTrigger: AutomaticReconciliationScheduler.Trigger?
    ) async -> ReconciliationStepResult {
        var result = ReconciliationStepResult.success
        let invocationID = presentsProgress ? UUID() : nil
        if let invocationID {
            syncInvocationID = invocationID
            syncProgress = nil
            isSyncing = true
        }
        defer {
            if let invocationID,
               syncInvocationID == invocationID {
                syncInvocationID = nil
                isSyncing = false
            }
        }
        do {
            if let invocationID {
                try await services.syncNow { [weak self] progress in
                    await self?.publishSyncProgress(
                        progress,
                        invocationID: invocationID
                    )
                }
            } else {
                let policy: SyncPublicationPolicy = userRequestedFollowUp ? .immediate : .settled
                userRequestedFollowUp = false
                try await services.syncNow(policy: policy)
            }
            if presentsProgress, syncProgress?.phase != .completed {
                syncProgress = nil
            }
            if reloadAfterward {
                await reload(
                    refreshSelectedDetail: true,
                    reportErrors: reportErrors
                )
            }
        } catch is CancellationError {
            if presentsProgress {
                syncProgress = nil
            }
            result = .cancelled
        } catch {
            if presentsProgress {
                syncProgress = nil
            }
            result = .failure(error.localizedDescription)
            if reportErrors {
                recoverableAction = .sync
                errorMessage = error.localizedDescription
            } else {
                Self.logger.notice(
                    "Automatic sync deferred after \(Self.triggerName(automaticTrigger), privacy: .public): \(error.localizedDescription, privacy: .private(mask: .hash))"
                )
            }
        }
        // Cloud sync can update this Mac's heartbeat or registry readiness.
        // Always reload the durable local snapshot, including after failure.
        let devices = await services.devicesSnapshot(refreshRemote: false)
        if deviceSnapshot != devices {
            deviceSnapshot = devices
        }
        let configuration = await services.syncConfigurationSnapshot()
        if syncConfiguration != configuration {
            syncConfiguration = configuration
        }
        return result
    }

    private func startAutomaticReconciliation(
        configuration: RuntimeConfiguration
    ) async {
        guard automaticReconciliationScheduler == nil else { return }

        let scheduler = AutomaticReconciliationScheduler { [weak self] trigger in
            await self?.performAutomaticReconciliation(trigger)
        }
        automaticReconciliationScheduler = scheduler

        let monitor = FileSystemEventMonitor(
            paths: [
                configuration.codexHomeURL.appending(
                    path: "sessions",
                    directoryHint: .isDirectory
                ).path,
                configuration.codexHomeURL.appending(
                    path: "archived_sessions",
                    directoryHint: .isDirectory
                ).path,
                configuration.claudeHomeURL.appending(
                    path: "projects",
                    directoryHint: .isDirectory
                ).path,
            ]
        ) { [weak self, weak scheduler] changes in
            await self?.recordSourceChanges(changes)
            await scheduler?.request(.sourceChange)
        }
        sourceEventMonitor = monitor

        let notificationCenter = NSWorkspace.shared.notificationCenter
        let wakeToken = notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak scheduler] _ in
            Task {
                await scheduler?.request(.wake)
            }
        }
        wakeObservation = NotificationObservation(
            center: notificationCenter,
            token: wakeToken
        )

        monitor.start()
        await scheduler.start()
        Self.logger.info("Automatic reconciliation started")
    }

    private func performAutomaticReconciliation(
        _ trigger: AutomaticReconciliationScheduler.Trigger
    ) async {
        let startedAt = ContinuousClock.now
        guard await waitForInteractiveOperationToFinish() else { return }
        guard await waitForThermalSourceChangeDelayIfNeeded(trigger) else { return }
        guard let services else { return }
        isAutomaticReconciliationRunning = true
        defer { isAutomaticReconciliationRunning = false }

        if isImporting || isSyncing || isChangingSyncConfiguration {
            Self.logger.debug(
                "Automatic reconciliation deferred after operation state changed"
            )
            return
        }

        Self.logger.debug(
            "Automatic reconciliation started for \(Self.triggerName(trigger), privacy: .public)"
        )
        let ingestionScope = automaticIngestionScope(for: trigger)
        let ingestion = await performAutomaticIngestion(
            services: services,
            trigger: trigger,
            scope: ingestionScope.scope,
            providers: ingestionScope.providers
        )
        let ingestionResult = ingestion.result
        if let ingestionFailure = ingestionResult.failureMessage {
            updateAutomaticReconciliationError(
                "Automatic import failed: \(ingestionFailure)"
            )
        }
        guard !Task.isCancelled else { return }
        if case .cancelled = ingestionResult { return }
        let sourceChangeHasNoLocalWork: Bool
        if syncConfiguration?.connectionState == .localOnly {
            // Without a sync space there is nothing to reconcile remotely.
            // Attempting it would report a permanent, meaningless failure.
            sourceChangeHasNoLocalWork = true
        } else if trigger == .sourceChange, ingestion.committedConversationCount == 0 {
            sourceChangeHasNoLocalWork = !(await hasPendingSyncWork(services))
        } else {
            sourceChangeHasNoLocalWork = false
        }
        let syncWasDeferred = sourceChangeHasNoLocalWork || shouldDeferAutomaticSync()
        if !sourceChangeHasNoLocalWork {
            await continueSessions(services, immediately: userRequestedFollowUp)
            guard !Task.isCancelled else { return }
        }
        let syncResult: ReconciliationStepResult
        if syncWasDeferred {
            syncResult = .success
            Self.logger.notice(
                "Automatic sync deferred: reason=\(sourceChangeHasNoLocalWork ? "no-local-work" : "backoff", privacy: .public)"
            )
        } else {
            syncResult = await synchronize(
                services: services,
                reportErrors: false,
                reloadAfterward: false,
                presentsProgress: false,
                automaticTrigger: trigger
            )
            recordAutomaticSyncOutcome(syncResult)
        }
        if case .cancelled = syncResult { return }
        if !syncWasDeferred, case .success = syncResult {
            await maintainSyncStorage(services)
        }
        let failures = [
            ingestionResult.failureMessage.map { "Automatic import failed: \($0)" },
            syncResult.failureMessage.map { "Automatic sync failed: \($0)" },
        ].compactMap { $0 }
        if !syncWasDeferred || ingestionResult.failureMessage != nil {
            updateAutomaticReconciliationError(
                failures.isEmpty ? nil : failures.joined(separator: "\n")
            )
        }
        await reload(refreshSelectedDetail: true, reportErrors: false)
        Self.logger.debug(
            "Automatic reconciliation finished: trigger=\(Self.triggerName(trigger), privacy: .public), milliseconds=\(Self.milliseconds(ContinuousClock.now - startedAt), privacy: .public)"
        )
    }

    /// Runs inside the automatic reconciliation so it can never overlap an
    /// import or a synchronization. Large cleanups continue across runs.
    private func maintainSyncStorage(_ services: ApplicationServices) async {
        if optimizesSyncStorage {
            let deadline = ContinuousClock.now + Self.storageMaintenanceBudget
            isOptimizingStorage = true
            defer { isOptimizingStorage = false }
            do {
                while !Task.isCancelled, optimizesSyncStorage, !userRequestedFollowUp,
                      ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue,
                      let pass = try await services.maintainSyncStorage() {
                    storageCompaction = pass
                    if pass.removedVersionCount > 0 || pass.requeuedConversationCount > 0 {
                        storageUsageRefreshedAt = nil
                    }
                    if pass.requeuedConversationCount > 0 {
                        try await services.syncNow(policy: .settled)
                    }
                    if pass.isFinished || !pass.outdatedDeviceNames.isEmpty { break }
                    guard ContinuousClock.now < deadline else {
                        continueStorageMaintenanceSoon()
                        break
                    }
                }
            } catch {
                Self.logger.error(
                    "Sync storage maintenance stopped: \(error.localizedDescription, privacy: .private(mask: .hash))"
                )
            }
        }
        await refreshStorageUsage()
    }

    private func continueStorageMaintenanceSoon() {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            await self?.automaticReconciliationScheduler?.request(.periodic)
        }
    }

    /// Listing a large cloud folder is not free, so the measured size is reused
    /// for an hour unless maintenance changed it.
    func refreshStorageUsage() async {
        guard let services, syncConfiguration?.connectionState == .ready else { return }
        if let storageUsageRefreshedAt, Date().timeIntervalSince(storageUsageRefreshedAt) < 3_600 { return }
        if let storageUsageTask {
            await storageUsageTask.value
            return
        }
        // Not a child of the view's task: closing Settings must not cancel the
        // measurement and leave the size unknown until the next hour.
        let task = Task { [weak self] in
            do {
                let usage = try await services.syncStorageUsage()
                // The sync location may have changed while measuring.
                guard let self, self.services === services else { return }
                // A disconnected transport has no size to reuse for an hour.
                self.storageUsageRefreshedAt = usage == nil ? nil : Date()
                if usage != self.storageUsage { self.storageUsage = usage }
            } catch {
                Self.syncSetupLogger.error(
                    "Storage measurement failed: \(SyncSetupDiagnostics.code(for: error), privacy: .public)"
                )
            }
        }
        storageUsageTask = task
        await task.value
        if storageUsageTask == task { storageUsageTask = nil }
    }

    private func waitForInteractiveOperationToFinish() async -> Bool {
        var reportedWaiting = false
        while isImporting || isSyncing || isChangingSyncConfiguration {
            if !reportedWaiting {
                Self.logger.debug(
                    "Automatic reconciliation waiting for an active operation"
                )
                reportedWaiting = true
            }
            do {
                try await Task.sleep(for: .milliseconds(250))
            } catch {
                return false
            }
        }
        return !Task.isCancelled
    }

    private func waitForThermalSourceChangeDelayIfNeeded(
        _ trigger: AutomaticReconciliationScheduler.Trigger
    ) async -> Bool {
        guard trigger == .sourceChange else { return !Task.isCancelled }
        let delay: Duration? = switch ProcessInfo.processInfo.thermalState {
        case .serious: .seconds(60)
        case .critical: .seconds(180)
        case .nominal, .fair: nil
        @unknown default: nil
        }
        guard let delay else { return !Task.isCancelled }
        Self.logger.notice("Source reconciliation deferred for thermal state")
        do {
            try await Task.sleep(for: delay)
            return !Task.isCancelled
        } catch {
            return false
        }
    }

    private func startIntegrityMaintenance() {
        guard integrityMaintenanceTask == nil else { return }
        integrityMaintenanceTask = Task { @MainActor [weak self] in
            defer { self?.integrityMaintenanceTask = nil }
            do {
                try await Task.sleep(for: .seconds(60))
            } catch {
                return
            }
            while !Task.isCancelled {
                await self?.runIntegrityMaintenanceIfIdle()
                do {
                    try await Task.sleep(for: .seconds(900))
                } catch {
                    return
                }
            }
        }
    }

    private func runIntegrityMaintenanceIfIdle() async {
        guard let services,
              !isReconciliationBusy,
              !isAutomaticReconciliationRunning
        else { return }
        switch ProcessInfo.processInfo.thermalState {
        case .nominal, .fair:
            break
        case .serious, .critical:
            return
        @unknown default:
            return
        }
        do {
            if let result = try await services.runIntegrityMaintenanceIfDue(), result != "ok" {
                Self.logger.error("Scheduled database integrity check reported a failure")
            }
        } catch {
            Self.logger.error(
                "Scheduled database integrity maintenance failed: \(error.localizedDescription, privacy: .private(mask: .hash))"
            )
        }
    }

    private func performAutomaticIngestion(
        services: ApplicationServices,
        trigger: AutomaticReconciliationScheduler.Trigger,
        scope: ProviderIngestionScope,
        providers: Set<ProviderKind>
    ) async -> (result: ReconciliationStepResult, committedConversationCount: Int) {
        do {
            let result = try await services.ingestAll(scope: scope, providers: providers)
            return (.success, result.committedConversationCount)
        } catch is CancellationError {
            return (.cancelled, 0)
        } catch {
            Self.logger.error(
                "Automatic ingestion failed after \(Self.triggerName(trigger), privacy: .public): \(error.localizedDescription, privacy: .private(mask: .hash))"
            )
            return (.failure(error.localizedDescription), 0)
        }
    }

    private func updateAutomaticReconciliationError(_ message: String?) {
        guard automaticReconciliationError != message else { return }
        automaticReconciliationError = message
    }

    private func recordSourceChanges(_ changes: SourceFileSystemChanges) {
        pendingSourceEvents.append(contentsOf: changes.events)
        if pendingSourceEvents.count > 512 {
            pendingSourceEvents.removeFirst(pendingSourceEvents.count - 512)
        }
    }

    private func automaticIngestionScope(
        for trigger: AutomaticReconciliationScheduler.Trigger
    ) -> (scope: ProviderIngestionScope, providers: Set<ProviderKind>) {
        switch trigger {
        case .sourceChange:
            let events = pendingSourceEvents
            pendingSourceEvents.removeAll(keepingCapacity: true)
            let mapped = providerKinds(for: events.map(\.path))
            let providers = mapped.isEmpty ? Set(ProviderKind.allCases) : mapped
            return (
                .changed(paths: events.map { URL(filePath: $0.path) }, allowAppServer: false),
                providers
            )
        case .startup, .wake:
            return (.full(allowAppServer: true), Set(ProviderKind.allCases))
        case .periodic:
            return (.full(allowAppServer: false), Set(ProviderKind.allCases))
        }
    }

    private func providerKinds(for paths: [String]) -> Set<ProviderKind> {
        guard let configuration = services?.configuration else { return [] }
        let codexRoots = ["sessions", "archived_sessions"].map {
            configuration.codexHomeURL.appending(path: $0, directoryHint: .isDirectory).path
        }
        let claudeRoot = configuration.claudeHomeURL.appending(
            path: "projects", directoryHint: .isDirectory
        ).path
        var result: Set<ProviderKind> = []
        for path in paths {
            if codexRoots.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) {
                result.insert(.codex)
            }
            if path == claudeRoot || path.hasPrefix(claudeRoot + "/") {
                result.insert(.claude)
            }
        }
        return result
    }

    private func shouldDeferAutomaticSync() -> Bool {
        guard let automaticSyncNotBefore else { return false }
        guard automaticSyncNotBefore > Date() else {
            self.automaticSyncNotBefore = nil
            return false
        }
        return true
    }

    private func hasPendingSyncWork(_ services: ApplicationServices) async -> Bool {
        do {
            return try await services.hasPendingSyncWork()
        } catch {
            // A failed local check must not suppress a reconciliation that may
            // be needed to recover the durable sync state.
            return true
        }
    }

    private nonisolated static func milliseconds(_ duration: Duration) -> Int64 {
        let components = duration.components
        return components.seconds * 1_000
            + components.attoseconds / 1_000_000_000_000_000
    }

    private func recordAutomaticSyncOutcome(_ result: ReconciliationStepResult) {
        switch result {
        case .success:
            automaticSyncFailureCount = 0
            automaticSyncNotBefore = nil
        case .failure:
            automaticSyncFailureCount = min(automaticSyncFailureCount + 1, 4)
            let baseSeconds = min(1_800, 300 * (1 << (automaticSyncFailureCount - 1)))
            let jitter = Double(automaticSyncFailureCount % 4) * 0.05
            automaticSyncNotBefore = Date().addingTimeInterval(Double(baseSeconds) * (1 + jitter))
        case .cancelled:
            break
        }
    }

    private nonisolated static func triggerName(
        _ trigger: AutomaticReconciliationScheduler.Trigger?
    ) -> String {
        switch trigger {
        case .startup: "startup"
        case .sourceChange: "source-change"
        case .periodic: "periodic"
        case .wake: "wake"
        case nil: "manual"
        }
    }

    private func publishSyncProgress(_ progress: SyncProgress, invocationID: UUID) {
        guard isSyncing, syncInvocationID == invocationID else { return }
        if let previous = syncProgress,
           previous.phase == progress.phase,
           progress.phase != .completed,
           progress.updatedAt.timeIntervalSince(previous.updatedAt) < 0.2,
           progress.totalItemCount != progress.completedItemCount {
            return
        }
        syncProgress = progress
    }

    /// Newest conversations for the menu bar, independent of the main window's
    /// filter and search.
    func menuConversations(matching query: String, limit: Int) async -> [ConversationSummary] {
        guard let services else { return [] }
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return (try? await services.store.listConversations(
            query: text.isEmpty ? nil : text, provider: nil, favoritesOnly: false, limit: limit
        )) ?? []
    }

    /// Shows one conversation in the main window, clearing any filter that
    /// would hide it from the list.
    func revealConversation(_ id: String) async {
        if !searchText.isEmpty { searchText = "" }
        if sidebarSelection != .all { sidebarSelection = .all }
        await selectConversation(id)
        await reloadCurrentView()
    }

    func toggleFavorite(_ conversation: ConversationSummary) async {
        guard let services else { return }
        do {
            try await services.store.setFavorite(!conversation.isFavorite, conversationID: conversation.id)
            await reloadCurrentView()
        } catch {
            recoverableAction = .reload
            errorMessage = error.localizedDescription
        }
    }

    func loadDevices(refreshRemote: Bool = true) async {
        guard let services, !isLoadingDevices else { return }
        isLoadingDevices = true
        defer { isLoadingDevices = false }
        deviceSnapshot = await services.devicesSnapshot(refreshRemote: refreshRemote)
        deviceError = nil
    }

    func renameDevice(_ device: RegisteredDevice, displayName: String) async {
        guard let services else { return }
        let normalizedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedName.isEmpty else { return }
        isLoadingDevices = true
        defer { isLoadingDevices = false }
        deviceSnapshot = await services.renameDevice(id: device.id, displayName: normalizedName)
        deviceError = nil
    }

    func forgetDevice(_ device: RegisteredDevice) async {
        guard let services, device.id != deviceSnapshot?.currentDeviceID else { return }
        isLoadingDevices = true
        defer { isLoadingDevices = false }
        deviceSnapshot = await services.retireDevice(id: device.id)
        deviceError = nil
    }

    func reconnectCurrentDevice() async {
        guard let services else { return }
        isLoadingDevices = true
        defer { isLoadingDevices = false }
        deviceSnapshot = await services.reactivateCurrentDevice()
        deviceError = nil
    }

    func loadSyncConfiguration() async {
        guard let services, !isLoadingSyncConfiguration else { return }
        isLoadingSyncConfiguration = true
        defer { isLoadingSyncConfiguration = false }
        syncConfiguration = await services.syncConfigurationSnapshot()
    }

    func configureFolderSync(
        location: SyncLocationKind,
        intent: SyncSetupIntent,
        folderURL: URL,
        recoveryKey: String?
    ) async {
        guard let services, canChangeSyncConfiguration else {
            // Leaving an earlier message on screen would describe the wrong problem.
            Self.syncSetupLogger.notice("Setup not started: Threadline is busy")
            syncConfigurationError = "Threadline is finishing an update. Try again in a moment."
            return
        }
        isChangingSyncConfiguration = true
        syncConfigurationError = nil
        latestRecoveryKey = nil
        Self.syncSetupLogger.notice("Setup started: \(intent == .create ? "create" : "join", privacy: .public)")
        defer { isChangingSyncConfiguration = false }
        do {
            let result = try await services.configureFolderSync(
                location: location,
                intent: intent,
                folderURL: folderURL,
                recoveryKey: recoveryKey
            )
            latestRecoveryKey = result.recoveryKey
            syncConfiguration = result.snapshot
            Self.syncSetupLogger.notice("Setup saved")
            try await rebuildServicesAfterSyncChange()
            Self.syncSetupLogger.notice("Setup finished")
        } catch {
            logSyncSetupFailure(error)
            syncConfigurationError = error.localizedDescription
            syncConfiguration = await services.syncConfigurationSnapshot()
        }
    }

    func hasSavedSyncKey(forSpaceAt folderURL: URL) async -> Bool {
        await services?.hasSavedKey(forSpaceAt: folderURL) ?? false
    }

    private func logSyncSetupFailure(_ error: any Error) {
        Self.syncSetupLogger.error(
            "Setup failed: \(SyncSetupDiagnostics.code(for: error), privacy: .public) \(error.localizedDescription, privacy: .private)"
        )
    }

    func reconnectSyncFolder(_ folderURL: URL) async {
        guard let services, canChangeSyncConfiguration else { return }
        isChangingSyncConfiguration = true
        syncConfigurationError = nil
        defer { isChangingSyncConfiguration = false }
        do {
            syncConfiguration = try await services.reconnectSyncFolder(folderURL)
            try await rebuildServicesAfterSyncChange()
        } catch {
            logSyncSetupFailure(error)
            syncConfigurationError = error.localizedDescription
        }
    }

    func migrateSync(to location: SyncLocationKind, folderURL: URL) async {
        guard let services, canChangeSyncConfiguration else { return }
        isChangingSyncConfiguration = true
        syncConfigurationError = nil
        defer { isChangingSyncConfiguration = false }
        if let current = syncConfiguration {
            syncConfiguration = SyncConfigurationSnapshot(
                location: current.location,
                connectionState: .migrating,
                folderDisplayName: current.folderDisplayName,
                syncSpaceID: current.syncSpaceID,
                lastSuccessfulSyncAt: current.lastSuccessfulSyncAt
            )
        }
        do {
            syncConfiguration = try await services.migrateSync(
                to: location,
                folderURL: folderURL
            )
            try await rebuildServicesAfterSyncChange()
        } catch {
            syncConfigurationError = error.localizedDescription
            syncConfiguration = await services.syncConfigurationSnapshot()
        }
    }

    func followExistingMigration(to location: SyncLocationKind, folderURL: URL) async {
        guard let services, canChangeSyncConfiguration else { return }
        isChangingSyncConfiguration = true
        syncConfigurationError = nil
        defer { isChangingSyncConfiguration = false }
        if let current = syncConfiguration {
            syncConfiguration = SyncConfigurationSnapshot(
                location: current.location,
                connectionState: .migrating,
                folderDisplayName: current.folderDisplayName,
                syncSpaceID: current.syncSpaceID,
                lastSuccessfulSyncAt: current.lastSuccessfulSyncAt
            )
        }
        do {
            syncConfiguration = try await services.followExistingMigration(
                to: location,
                folderURL: folderURL
            )
            try await rebuildServicesAfterSyncChange()
        } catch {
            syncConfigurationError = error.localizedDescription
            syncConfiguration = await services.syncConfigurationSnapshot()
        }
    }

    func switchToLocalOnly() async {
        guard let services, canChangeSyncConfiguration else { return }
        isChangingSyncConfiguration = true
        syncConfigurationError = nil
        defer { isChangingSyncConfiguration = false }
        do {
            syncConfiguration = try await services.switchToLocalOnly()
            latestRecoveryKey = nil
            try await rebuildServicesAfterSyncChange()
        } catch {
            syncConfigurationError = error.localizedDescription
        }
    }

    func dismissSyncConfigurationError() {
        syncConfigurationError = nil
    }

    private var canChangeSyncConfiguration: Bool {
        !isConfigurationBusy
    }

    private func rebuildServicesAfterSyncChange() async throws {
        syncProgress = nil
        storageUsage = nil
        storageCompaction = nil
        storageUsageRefreshedAt = nil
        storageUsageTask?.cancel()
        storageUsageTask = nil
        let replacement = try await ApplicationServices.makeDefault()
        services = replacement
        // Settings may have asked the previous services while these were being
        // prepared, which takes longer than a minute for a large library.
        storageUsage = nil
        storageUsageRefreshedAt = nil
        storageUsageTask?.cancel()
        storageUsageTask = nil
        syncConfiguration = await replacement.syncConfigurationSnapshot()
        deviceSnapshot = await replacement.devicesSnapshot(refreshRemote: true)
        await reload(refreshSelectedDetail: true)
        // The Settings view is already on screen and does not ask again.
        Task { await refreshStorageUsage() }
    }

    func retryLastAction() async {
        let action = recoverableAction
        errorMessage = nil
        switch action {
        case .start: await start()
        case .reload: await reload()
        case .refresh: await refresh()
        case .sync: await syncNow()
        case nil: break
        }
    }

    private func startIngestionProgressPublishing() {
        guard ingestionProgressTask == nil else { return }
        ingestionProgressTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: Self.ingestionProgressPublishInterval)
                } catch {
                    return
                }
                guard let self else { return }
                await self.publishPendingIngestionProgress()
            }
        }
    }

    private func publishPendingIngestionProgress() async {
        guard let progress = await ingestionProgressBuffer.takeLatest() else { return }
        ingestionPresentation.publish(progress)

        // On an empty installation, reveal one durable batch as soon as the
        // selected provider has committed data. Thereafter keep that list
        // stable and usable until the exact final reload. Existing libraries
        // never need incremental replacement during a background reindex.
        await revealFirstImportBatchIfNeeded(for: progress.provider)
    }

    private func flushPendingIngestionProgress() async {
        cancelIngestionProgressPublishing()
        guard let progress = await ingestionProgressBuffer.takeLatest() else { return }
        ingestionPresentation.publish(progress)
    }

    private func cancelIngestionProgressPublishing() {
        ingestionProgressTask?.cancel()
        ingestionProgressTask = nil
    }

    private func prepareIngestionPresentation() async {
        cancelIngestionProgressPublishing()
        await ingestionProgressBuffer.reset()
        revealedImportQueries.removeAll(keepingCapacity: true)
        ingestionPresentation.reset()
        startIngestionProgressPublishing()
    }

    private func revealFirstImportBatchIfNeeded(for provider: ProviderKind) async {
        guard conversations.isEmpty, searchText.isEmpty else { return }
        let request = libraryQuery()
        guard !revealedImportQueries.contains(request) else { return }

        let providerMatchesSelection = switch request.sidebarSelection {
        case .all: true
        case .codex: provider == .codex
        case .claude: provider == .claude
        case .favorites, .attention: false
        }
        guard providerMatchesSelection else { return }

        // Record before suspension so a coalesced callback cannot enqueue the
        // same query while SQLite is serving this one.
        revealedImportQueries.insert(request)
        await reloadCurrentView()
    }

    private func loadLibrary(
        refreshHealth: Bool,
        refreshSelectedDetail: Bool,
        reportErrors: Bool
    ) async {
        guard let services else { return }
        let request = libraryQuery()
        libraryRequestGeneration &+= 1
        let generation = libraryRequestGeneration
        healthRequestGeneration &+= 1
        let healthGeneration = healthRequestGeneration

        do {
            let loadedConversations = try await services.store.listConversations(
                query: request.text,
                provider: request.provider,
                favoritesOnly: request.favoritesOnly
            )

            let loadedHealth: HealthSnapshot?
            if refreshHealth {
                loadedHealth = await services.healthSnapshot()
            } else {
                loadedHealth = nil
            }

            if !reportErrors {
                let selectionBeforeRefresh = selectedConversationID
                let targetID: String? = if request.sidebarSelection == .attention {
                    nil
                } else if let selectionBeforeRefresh,
                          loadedConversations.contains(where: { $0.id == selectionBeforeRefresh }) {
                    selectionBeforeRefresh
                } else {
                    loadedConversations.first?.id
                }

                let loadedDetail: ConversationDetail?
                if let targetID,
                   refreshSelectedDetail || selectedDetail?.id != targetID {
                    loadedDetail = try await services.store.conversation(id: targetID)
                } else if targetID != nil {
                    loadedDetail = selectedDetail
                } else {
                    loadedDetail = nil
                }

                guard generation == libraryRequestGeneration,
                      request == libraryQuery(),
                      selectedConversationID == selectionBeforeRefresh else { return }

                if conversations != loadedConversations {
                    conversations = loadedConversations
                }
                if let loadedHealth,
                   healthGeneration == healthRequestGeneration,
                   health != loadedHealth {
                    health = loadedHealth
                }
                if selectedConversationID != targetID {
                    selectedConversationID = targetID
                }
                if selectedDetail != loadedDetail {
                    selectedDetail = loadedDetail
                }
                return
            }

            guard generation == libraryRequestGeneration,
                  request == libraryQuery() else { return }

            if conversations != loadedConversations {
                conversations = loadedConversations
            }
            if let loadedHealth,
               healthGeneration == healthRequestGeneration {
                if health != loadedHealth {
                    health = loadedHealth
                }
            }

            if request.sidebarSelection == .attention {
                await selectConversation(nil, reportErrors: reportErrors)
            } else if let selectedConversationID,
                      let summary = loadedConversations.first(where: { $0.id == selectedConversationID }) {
                if refreshSelectedDetail || selectedDetail?.id != selectedConversationID {
                    await selectConversation(
                        selectedConversationID,
                        forceReload: refreshSelectedDetail,
                        reportErrors: reportErrors
                    )
                } else {
                    if selectedDetail?.summary != summary {
                        selectedDetail?.summary = summary
                    }
                }
            } else if let first = loadedConversations.first {
                await selectConversation(first.id, reportErrors: reportErrors)
            } else {
                await selectConversation(nil, reportErrors: reportErrors)
            }
        } catch {
            guard generation == libraryRequestGeneration else { return }
            if reportErrors {
                recoverableAction = .reload
                errorMessage = error.localizedDescription
            } else {
                Self.logger.error(
                    "Automatic library reload failed: \(error.localizedDescription, privacy: .private(mask: .hash))"
                )
            }
        }
    }

    private func libraryQuery() -> LibraryQuery {
        let provider: ProviderKind? = switch sidebarSelection {
        case .codex: .codex
        case .claude: .claude
        default: nil
        }
        return LibraryQuery(
            text: searchText.isEmpty ? nil : searchText,
            provider: provider,
            favoritesOnly: sidebarSelection == .favorites,
            sidebarSelection: sidebarSelection
        )
    }
}
