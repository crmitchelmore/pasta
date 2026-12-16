import CloudKit
import Foundation
import os.log
import PastaCore
import PastaDetectors
import PastaSync
#if canImport(UIKit)
import UIKit
#endif

/// Manages app-level state: local database, sync orchestration, and entry loading.
@MainActor
final class AppState: ObservableObject {
    private enum Defaults {
        static let iCloudSyncConsent = "pasta.ios.iCloudSyncConsent.v1"
        static let hasCompletedOnboarding = "hasCompletedOnboarding"
        static let syncDetectedSecrets = "pasta.ios.syncDetectedSecrets.v1"
    }

    /// Read by the Shortcuts actions, which run without an `AppState`.
    nonisolated static let syncDetectedSecretsKey = Defaults.syncDetectedSecrets

    @Published var entries: [ClipboardEntry] = []
    @Published var isLoading = true
    @Published var hasCompletedOnboarding: Bool
    @Published var isShowingOnboarding = false
    @Published var isShowingWhatsNew = false
    @Published private(set) var isICloudSyncEnabled: Bool
    /// Off by default: detected secrets copied here stay on this device.
    @Published private(set) var syncsDetectedSecrets: Bool
    @Published var iCloudStatus: SyncAccountRecovery.Availability = .disabled
    @Published private(set) var isCheckingSync = false
    @Published private(set) var syncErrorMessage: String?
    @Published private(set) var syncFeedbackMessage: String?
    @Published private(set) var isResettingSync = false
    var iCloudAvailable: Bool { iCloudStatus == .available }
    private let accountRecovery = SyncAccountRecovery()
    @Published var errorMessage: String?

    private var database: DatabaseManager?
    private let logger = Logger(subsystem: "com.pasta.ios", category: "AppState")
    private var lastObservedPasteboardChangeCount: Int?
    private var isSyncInProgress = false
    private var hasCompletedSync = false
    private var isClipboardCaptureInProgress = false
    /// Bumped by every history read and local insert, so a slower read that
    /// finishes after a newer one cannot replace fresher entries.
    private var entriesGeneration = 0
    private let activationRequests = SyncRequestQueue()
    private let syncRequests = SyncRequestQueue()
    private var shortcutsObserver: NSObjectProtocol?

    init() {
        // No-op unless launched by the XCUITest suite with `-uiTesting`.
        UITestConfiguration.applyIfNeeded(
            databaseURL: Self.databaseURL(),
            currentAppVersion: Self.currentAppVersion(),
            currentAppBuild: Self.currentAppBuild()
        )
        self.hasCompletedOnboarding = UserDefaults.standard.bool(forKey: Defaults.hasCompletedOnboarding)
        // Existing onboarding and old sync timestamps are not consent.
        self.isICloudSyncEnabled = UserDefaults.standard.bool(forKey: Defaults.iCloudSyncConsent)
        self.syncsDetectedSecrets = UserDefaults.standard.bool(forKey: Defaults.syncDetectedSecrets)
        shortcutsObserver = NotificationCenter.default.addObserver(
            forName: ShortcutsHistoryStore.historyChanged, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.database != nil else { return }
                try? await self.loadEntries()
            }
        }
    }

    deinit {
        if let shortcutsObserver { NotificationCenter.default.removeObserver(shortcutsObserver) }
    }

    func initialise(syncManager: SyncManager) async {
        syncManager.setSyncEnabled(isICloudSyncEnabled)
        do {
            // Opening runs migrations and the history read decodes every row;
            // keep both off the main thread so launch stays responsive.
            let url = Self.databaseURL()
            database = try await Task.detached(priority: .userInitiated) {
                try DatabaseManager(databaseURL: url)
            }.value
            try await loadEntries()
        } catch {
            logger.error("Database initialisation failed: \(error.localizedDescription)")
            errorMessage = error.localizedDescription
        }

        // Local history and offline release notes must not wait for CloudKit.
        isLoading = false
        evaluateWhatsNewIfNeeded()
        await performSync(syncManager: syncManager)

        await captureCurrentClipboardIfNeeded(syncManager: syncManager)
    }

    func handleAppDidBecomeActive(syncManager: SyncManager) async {
        await activationRequests.run {
            await self.performSync(syncManager: syncManager)
            await self.captureCurrentClipboardIfNeeded(syncManager: syncManager)
        }
    }

    func setICloudSyncEnabled(_ enabled: Bool, syncManager: SyncManager) {
        isICloudSyncEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Defaults.iCloudSyncConsent)
        syncManager.setSyncEnabled(enabled)
        if enabled {
            syncErrorMessage = nil
            syncFeedbackMessage = "Checking iCloud…"
            Task { await self.performSync(syncManager: syncManager) }
        } else {
            syncRequests.cancelAll()
            hasCompletedSync = false
            iCloudStatus = .disabled
            syncErrorMessage = nil
            syncFeedbackMessage = "Sync is off. Enable iCloud Sync above to sync with your Mac."
        }
    }

    /// Applies to items copied after the change; existing entries keep their policy.
    func setSyncsDetectedSecrets(_ enabled: Bool) {
        syncsDetectedSecrets = enabled
        UserDefaults.standard.set(enabled, forKey: Defaults.syncDetectedSecrets)
    }

    func captureCurrentClipboardIfNeeded(syncManager: SyncManager) async {
        #if canImport(UIKit)
        guard !isClipboardCaptureInProgress else { return }
        isClipboardCaptureInProgress = true
        defer {
            isClipboardCaptureInProgress = false
            refreshPendingUploadFeedback()
        }

        guard let database,
              UIPasteboard.general.hasStrings,
              let clipboardString = UIPasteboard.general.string,
              !clipboardString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return }

        let changeCount = UIPasteboard.general.changeCount
        if lastObservedPasteboardChangeCount == changeCount {
            return
        }

        do {
            // The text hash ignores the type, so dedupe before classifying.
            let alreadyExists = try database.existsWithHash(
                ClipboardEntry(content: clipboardString, contentType: .text).contentHash
            )
            if alreadyExists {
                lastObservedPasteboardChangeCount = changeCount
                return
            }

            let syncSecrets = syncsDetectedSecrets
            let entry = await Task.detached(priority: .userInitiated) {
                CloudSyncPolicy.applying(
                    to: CapturedTextClassifier.entry(content: clipboardString, sourceApp: "iOS Pasteboard"),
                    syncSensitiveContent: syncSecrets
                )
            }.value
            try database.insert(entry, deduplicate: false)
            lastObservedPasteboardChangeCount = changeCount

            // Show the durable local row, and invalidate an earlier sync
            // success, before awaiting an upload that can fail or be delayed.
            entriesGeneration += 1
            entries.insert(entry, at: 0)
            refreshPendingUploadFeedback()

            if isICloudSyncEnabled && iCloudAvailable && entry.allowsCloudUpload {
                do {
                    try await syncManager.pushEntry(entry)
                    try database.markSynced(ids: [entry.id])
                } catch {
                    logger.warning("Clipboard capture push failed: \(error.localizedDescription)")
                }
            }

            // A concurrent sync may have updated the row while capture was
            // awaiting CloudKit. Use durable state for the pending count.
            try await loadEntries()
            logger.info("Captured current clipboard on app activation")
        } catch {
            logger.error("Failed to capture current clipboard: \(error.localizedDescription)")
            errorMessage = "Clipboard capture failed: \(error.localizedDescription)"
        }
        #endif
    }

    private func refreshPendingUploadFeedback() {
        if let message = SyncAccountRecovery.captureFeedback(
            count: entries.lazy.filter(\.isAwaitingUpload).count,
            syncEnabled: isICloudSyncEnabled,
            availability: iCloudStatus,
            isBusy: isCheckingSync || isResettingSync,
            hasError: syncErrorMessage != nil,
            hasCompletedSync: hasCompletedSync
        ) {
            syncFeedbackMessage = message
        }
    }

    func syncDiagnosticReport(syncManager: SyncManager) async -> String {
        await syncManager.diagnosticReport(localDatabase: database)
    }

    func resetSync(syncManager: SyncManager) async {
        guard !isResettingSync else { return }
        isResettingSync = true
        hasCompletedSync = false
        syncErrorMessage = nil
        syncFeedbackMessage = "Resetting sync…"
        defer { isResettingSync = false }
        await syncRequests.run {
            guard let database = self.database else {
                self.syncErrorMessage = "Sync could not be reset because local history is unavailable. Reopen Pasta and try again."
                return
            }
            guard syncManager.syncState != .syncing else {
                self.syncErrorMessage = "Sync is still running. Wait for it to finish, then try Reset Sync again."
                return
            }
            do {
                try syncManager.resetSync(in: database)
                if self.isICloudSyncEnabled {
                    await self.performSyncAttempt(syncManager: syncManager, afterReset: true)
                } else {
                    self.syncFeedbackMessage = "Sync reset. Local history kept. Enable iCloud Sync to download your history again."
                }
            } catch {
                self.logger.error("Sync reset failed: \(error.localizedDescription)")
                self.syncErrorMessage = "Sync could not be reset. Your local history is kept. Reopen Pasta and try again."
            }
        }
    }

    func performSync(syncManager: SyncManager) async {
        guard isICloudSyncEnabled else { return }
        await syncRequests.run {
            await self.performSyncAttempt(syncManager: syncManager)
        }
    }

    private func performSyncAttempt(syncManager: SyncManager, afterReset: Bool = false) async {
        guard isICloudSyncEnabled, !Task.isCancelled else { return }
        guard let database else {
            syncErrorMessage = "Sync cannot start because local history is unavailable. Reopen Pasta and try again."
            return
        }
        guard !isSyncInProgress else { return }
        isSyncInProgress = true
        hasCompletedSync = false
        defer { isSyncInProgress = false }
        isCheckingSync = true
        defer { isCheckingSync = false }
        syncErrorMessage = nil
        syncFeedbackMessage = afterReset ? "Sync reset. Checking iCloud…" : "Checking iCloud…"
        var completedSync = false
        var pendingUploadCount = 0
        await accountRecovery.run(
            checkAccount: { try await syncManager.checkAccountStatus() },
            prepare: {
                try Task.checkCancellation()
                try await syncManager.setupZone()
                try Task.checkCancellation()
                try await syncManager.registerSubscription()
            },
            sync: {
                self.syncFeedbackMessage = afterReset ? "Sync reset. Syncing history…" : "Syncing history…"
                let backfilled = try await database.backfillUnsynced(deleting: { id in try await syncManager.deleteEntry(id: id) }) { entries, onBatchSynced in
                    try await syncManager.pushEntries(entries, onBatchSynced: onBatchSynced)
                }
                if backfilled > 0 {
                    self.logger.info("Backfilled \(backfilled) local clipboard entries to CloudKit")
                }
                try Task.checkCancellation()
                try await syncManager.pullChanges(into: database)
                let loaded = try await self.loadEntries()
                pendingUploadCount = loaded.lazy.filter(\.isAwaitingUpload).count
                try Task.checkCancellation()
                completedSync = true
            }
        )
        iCloudStatus = isICloudSyncEnabled ? accountRecovery.availability : .disabled
        syncErrorMessage = isICloudSyncEnabled ? accountRecovery.errorMessage : nil
        if isICloudSyncEnabled {
            let prefix = afterReset ? "Sync reset. Local history kept. " : ""
            if let error = syncErrorMessage {
                syncErrorMessage = prefix + error
                syncFeedbackMessage = nil
            } else if completedSync && !Task.isCancelled {
                hasCompletedSync = true
                if pendingUploadCount > 0 {
                    let items = pendingUploadCount == 1 ? "item is" : "items are"
                    syncFeedbackMessage = prefix + "History downloaded. \(pendingUploadCount) local \(items) still waiting to upload. Tap Sync Now to retry."
                } else {
                    syncFeedbackMessage = prefix + "Sync complete."
                }
            } else {
                syncFeedbackMessage = prefix + (iCloudStatus.guidance ?? "Sync was interrupted. Tap Sync Now to retry.")
            }
        }
        if let syncErrorMessage {
            logger.warning("\(syncErrorMessage)")
        }
    }

    /// Returns this read's rows even when a newer read supersedes them.
    @discardableResult
    func loadEntries() async throws -> [ClipboardEntry] {
        guard let database else { return entries }
        entriesGeneration += 1
        let generation = entriesGeneration
        let loaded = try await Task.detached(priority: .userInitiated) {
            try database.fetchHistoryList()
        }.value
        if generation == entriesGeneration {
            entries = loaded
        }
        return loaded
    }

    /// Removes entries from this device's history, like delete on Mac; iCloud copies are left alone.
    func deleteEntries(ids: [UUID]) async {
        guard let database, !ids.isEmpty else { return }
        do {
            try await Task.detached(priority: .userInitiated) {
                _ = try database.delete(ids: ids)
            }.value
            entriesGeneration += 1
            let removed = Set(ids)
            entries.removeAll { removed.contains($0.id) }
        } catch {
            logger.error("Delete failed: \(error.localizedDescription)")
            errorMessage = "Couldn't delete: \(error.localizedDescription)"
        }
    }

    func searchEntries(query: String, contentType: ContentType? = nil, mixedOnly: Bool = false) async -> [ClipboardEntry] {
        guard let database else { return [] }
        // Capture the thread-safe database on MainActor, then do the read off
        // the UI executor. Calling a synchronous MainActor method from a
        // detached task does not move the method's database work off-main.
        let logger = logger
        return await withCancellableDetachedTask(priority: .userInitiated) {
            guard !Task.isCancelled else { return [] }
            do {
                return try database.searchFTS(query: query, contentType: contentType, limit: 200, mixedOnly: mixedOnly)
            } catch {
                logger.error("Search failed: \(error.localizedDescription)")
                return []
            }
        }
    }

    func completeOnboarding() {
        let isFirstRun = !hasCompletedOnboarding
        hasCompletedOnboarding = true
        isShowingOnboarding = false
        UserDefaults.standard.set(true, forKey: Defaults.hasCompletedOnboarding)
        if isFirstRun { acknowledgeCurrentRelease() }
    }

    func replayOnboarding() {
        isShowingOnboarding = true
    }

    func dismissOnboarding() {
        isShowingOnboarding = false
    }

    func showWhatsNew() {
        isShowingWhatsNew = true
    }

    func dismissWhatsNew() {
        acknowledgeCurrentRelease()
        isShowingWhatsNew = false
    }

    nonisolated static func databaseURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport
            .appendingPathComponent(PastaStorageLocation.directoryName, isDirectory: true)
            .appendingPathComponent("pasta.sqlite")
    }

    private func evaluateWhatsNewIfNeeded() {
        guard !isShowingOnboarding else { return }
        isShowingWhatsNew = ReleaseNotesPresentation.shouldPresent(
            onboardingCompleted: hasCompletedOnboarding,
            acknowledged: UserDefaults.standard.string(forKey: ReleaseNotesPresentation.acknowledgedKey),
            version: Self.currentAppVersion(), build: Self.currentAppBuild()
        )
    }

    private func acknowledgeCurrentRelease() {
        UserDefaults.standard.set(
            ReleaseNotesPresentation.identity(version: Self.currentAppVersion(), build: Self.currentAppBuild()),
            forKey: ReleaseNotesPresentation.acknowledgedKey
        )
    }

    static func currentAppVersion() -> String {
        if let version = UITestConfiguration.releaseVersion { return version }
        return Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
    }

    static func currentAppBuild() -> String {
        if let build = UITestConfiguration.releaseBuild { return build }
        return Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
    }
}

private extension ClipboardEntry {
    /// Local-only entries never upload, so they are not "waiting".
    var isAwaitingUpload: Bool { !isSynced && allowsCloudUpload }
}
