import Combine
import Foundation
import UserNotifications

@preconcurrency import PastaCore
import PastaDetectors
import PastaSync

#if canImport(AppKit)
import AppKit
#endif

/// Singleton service that runs clipboard monitoring in the background.
/// This ensures clipboard capture works even when the panel is closed.
@MainActor
final class BackgroundService: ObservableObject {
    static let shared = BackgroundService()
    
    @Published private(set) var entries: [ClipboardEntry] = []
    @Published private(set) var isLoadingEntries: Bool = false
    @Published var lastError: PastaError? = nil
    
    let database: DatabaseManager
    let syncManager: SyncManager
    /// Opt-in meaning-based search; inert until configured in Settings → Search.
    let semanticSearch: SemanticSearchService
    private(set) var tailnetSync: TailnetSyncController?
    
    private let imageStorage: ImageStorageManager
    /// A dismissed error must not turn temporary fallback storage into healthy
    /// persistence for the release smoke test.
    private let hasDurableStorage: Bool
    private let clipboardMonitor: ClipboardMonitor
    private let contentTypeDetector: ContentTypeDetector
    private let screenshotMonitor: ScreenshotMonitor
    private var detectorConfiguration: DetectorConfiguration
    
    private var cancellables: Set<AnyCancellable> = []
    private var pruneTimer: Timer?
    private var refreshTask: Task<Void, Never>?
    private let syncReceiver = SyncReceiveScheduler()
    /// Last pause state applied to the monitors, so the (debounced) defaults
    /// observer only starts/stops them when the setting actually flipped.
    private var monitorsPausedBySetting = UserDefaults.standard.bool(forKey: Defaults.pauseMonitoring)
    /// Whether the most recent `refresh()` finished paging the whole window
    /// in. Explicit state rather than an inference from counts: after a
    /// delete, the head-merged interim array can be LARGER than the fresh
    /// `totalEntryCount` (stale rows are only removed by the final wholesale
    /// replacement), so `entries.count >= total` must not be read as "fully
    /// loaded" or a cancelled reload would never be resumed.
    private var isHistoryPagingComplete = false
    /// `displayLimit` and writer `PRAGMA data_version` captured by the last
    /// refresh that ran to completion. Reopening the panel only reloads when
    /// either moved: this service already patches `entries` for every write
    /// it makes, other in-app writers post `pasta.entriesDidChange`, and
    /// writes through any other connection change `data_version`.
    private var loadedDisplayLimit: Int?
    private var loadedDataVersion: Int?
    private var staleCheckTask: Task<Void, Never>?
    /// Bumped whenever a pin or delete is applied to `entries` in place, so a
    /// head merge that snapshotted `entries` earlier can tell its snapshot is
    /// stale and reload instead of publishing the old rows back.
    private var localMutationGeneration = 0
    /// Set by `start()` once the clipboard monitor is polling. Together with
    /// `isHistoryPagingComplete` this gates the `PASTA_CI` readiness marker.
    private var isMonitoringStarted = false
    private var hasSignalledCIReadiness = false

    private enum RefreshTuning {
        static let initialDisplayLimit = 200
        static let backgroundPageSize = 1_000
        static let minHeadFetchLimit = 100
        static let insertedCountMultiplier = 4
        /// Beyond this many pulled records (e.g. a first full download) a
        /// paged reload is cheaper than re-reading each row by ID.
        static let maxInPlacePulledRows = 200
    }

    private nonisolated static func jevLiveConfiguration() -> (configuration: JevConfiguration, apiKey: String)? {
        let configuration = DecisionModelSelection.configuration()
        guard configuration.isEnabled, configuration.mode != .comparison else { return nil }
        do {
            guard let apiKey = try JevKeychain.read(provider: configuration.provider), configuration.isComparisonAllowed(apiKey: apiKey) else { return nil }
            return (configuration, apiKey)
        } catch {
            PastaLogger.logError(error, logger: PastaLogger.clipboard, context: "Could not read the selected decision model API key")
            return nil
        }
    }
    
    private enum Defaults {
        static let maxEntries = "pasta.maxEntries"
        static let retentionDays = "pasta.retentionDays"
        static let pauseMonitoring = "pasta.pauseMonitoring"
        static let playSounds = "pasta.playSounds"
        static let showNotifications = "pasta.showNotifications"
        static let storeImages = "pasta.storeImages"
        static let deduplicateEntries = "pasta.deduplicateEntries"
        static let skipAPIKeys = "pasta.skipAPIKeys"
        static let extractContent = "pasta.extractContent"
    }
    
    private init() {
        // Initialize database with fallback to in-memory on error.
        // If even the in-memory fallback fails (only possible under extreme
        // resource pressure or a broken GRDB build) we surface the error and
        // crash deliberately with a descriptive message rather than via try!.
        var dbError: PastaError? = nil
        let db: DatabaseManager = {
            do {
                return try DatabaseManager()
            } catch {
                let wrapped = (error as? PastaError) ?? PastaError.unknown(underlying: error)
                PastaLogger.logError(wrapped, logger: PastaLogger.database, context: "Database initialization failed, using in-memory fallback")
                SentryManager.capture(error: wrapped, context: ["stage": "database-init"])
                dbError = wrapped
                do {
                    return try DatabaseManager.inMemory()
                } catch {
                    SentryManager.capture(error: error, context: ["stage": "database-inmemory-fallback"])
                    PastaLogger.logError(error, logger: PastaLogger.database, context: "In-memory database fallback also failed")
                    fatalError("Pasta could not initialize even an in-memory database: \(error)")
                }
            }
        }()
        self.database = db
        self.semanticSearch = SemanticSearchService(database: db)

        // Initialize image storage with fallback to temporary directory.
        var storageError: PastaError? = nil
        let storage: ImageStorageManager = {
            do {
                return try ImageStorageManager()
            } catch {
                let wrapped = (error as? PastaError) ?? PastaError.unknown(underlying: error)
                PastaLogger.logError(wrapped, logger: PastaLogger.storage, context: "Image storage initialization failed, using temporary fallback")
                SentryManager.capture(error: wrapped, context: ["stage": "image-storage-init"])
                storageError = wrapped
                do {
                    return try ImageStorageManager(imagesDirectoryURL: .temporaryDirectory)
                } catch {
                    SentryManager.capture(error: error, context: ["stage": "image-storage-tmp-fallback"])
                    PastaLogger.logError(error, logger: PastaLogger.storage, context: "Temporary image-storage fallback also failed")
                    fatalError("Pasta could not initialize image storage in any location: \(error)")
                }
            }
        }()
        self.imageStorage = storage
        self.hasDurableStorage = dbError == nil && storageError == nil
        if dbError != nil || storageError != nil {
            // Readiness will be refused (see signalCIReadinessIfReady); tell the
            // CI harness why instead of letting it time out.
            CIReadiness.reportDegraded(reason: dbError != nil ? "in-memory-database" : "temporary-image-storage")
        }
        self.syncManager = SyncManager(containerIdentifier: ReleaseTrain.current.cloudContainer)
        if !CIReadiness.isEnabled && dbError == nil && storageError == nil {
            do { self.tailnetSync = try TailnetSyncController(database: db) }
            catch { PastaLogger.app.error("Tailnet storage unavailable; peer sync disabled") }
        }
        
        self.clipboardMonitor = ClipboardMonitor()
        self.contentTypeDetector = ContentTypeDetector()
        self.screenshotMonitor = ScreenshotMonitor()
        self.detectorConfiguration = DetectorConfigurationStore.load()
        
        // Set error after initialization completes
        if let error = dbError ?? storageError {
            self.lastError = error
        }
        
        subscribe()
        refresh()
        setupSync()
        
        // Run initial pruning
        pruneOldEntries()
    }
    
    func start() {
        tailnetSync?.start()
        setupSync()
        let semanticSearch = semanticSearch
        Task { await semanticSearch.reloadConfiguration() }
        let isPaused = UserDefaults.standard.bool(forKey: Defaults.pauseMonitoring)
        if isPaused {
            PastaLogger.app.info("Clipboard monitoring is paused by user setting")
            return
        }
        
        clipboardMonitor.start()
        screenshotMonitor.start()
        startPruneTimer()
        isMonitoringStarted = true
        PastaLogger.app.info("Background clipboard monitoring started")
        signalCIReadinessIfReady()
    }

    /// Under `PASTA_CI` the launch smoke test waits for this marker instead of
    /// merely checking the process is alive. It fires exactly once, when the
    /// database has answered the initial history load, the clipboard monitor
    /// is running, and neither persistent service fell back to volatile storage.
    private func signalCIReadinessIfReady() {
        guard CIReadiness.isEnabled,
              hasDurableStorage,
              !hasSignalledCIReadiness,
              isMonitoringStarted,
              isHistoryPagingComplete else { return }
        hasSignalledCIReadiness = true
        CIReadiness.signal(entryCount: entries.count)
    }
    
    /// Settings uses this single operation in both window entry points.
    /// Publish a fresh history window only after downloaded changes commit.
    func syncNow() async throws {
        try await syncReceiver.run {
            try await synchronizeHistory()
        }
    }

    func applyJevClassification(
        _ classification: JevClassification,
        to snapshot: ClipboardEntry,
        configuration: JevConfiguration,
        apiKey: String,
        detectorConfiguration: DetectorConfiguration,
        extractContent: Bool,
        skipAPIKeys: Bool,
        extractionConfiguration: ContentExtractionConfiguration,
        requirePreferredProvider: Bool = false
    ) async throws -> JevReclassificationService.Outcome {
        try await syncReceiver.runWhenAvailable {
            let db = self.database
            let result = await withCancellableDetachedTask(priority: .utility) {
                Result {
                    try Task.checkCancellation()
                    guard Self.isCurrentJevConfiguration(configuration, apiKey: apiKey),
                          !requirePreferredProvider || DecisionModelSelection.provider() == configuration.provider,
                          DetectorConfigurationStore.load() == detectorConfiguration,
                          ContentExtractionConfiguration.load() == extractionConfiguration,
                          UserDefaults.standard.bool(forKey: Defaults.extractContent) == extractContent,
                          UserDefaults.standard.bool(forKey: Defaults.skipAPIKeys) == skipAPIKeys else {
                        throw JevConfigurationError.validationRequired
                    }
                    return try JevReclassificationService().apply(
                        classification, to: snapshot, database: db, configuration: configuration,
                        detectorConfiguration: detectorConfiguration, extractContent: extractContent,
                        skipAPIKeys: skipAPIKeys, extractionConfiguration: extractionConfiguration
                    )
                }
            }
            return try result.get()
        }
    }

    /// Upload pending local rows before applying cloud versions of those IDs.
    /// Automatic attempts use the same order as manual sync: receiving first
    /// could overwrite an offline local change or image with its older cloud row.
    private func synchronizeHistory() async throws {
        try Task.checkCancellation()
        try await syncManager.setupZone()
        let database = database
        let syncManager = syncManager
        let uploaded = try await database.backfillUnsynced(deleting: { id in try await syncManager.deleteEntry(id: id) }) { entries, onBatchSynced in
            try await syncManager.pushEntries(entries, onBatchSynced: onBatchSynced)
        }
        try Task.checkCancellation()
        let pulled = try await syncManager.pullChanges(into: database)
        try Task.checkCancellation()
        // The receive loop runs every minute, and CloudKit echoes this Mac's
        // own uploads back. Re-paging the whole history (and re-running the
        // panel's preload/search) on every pass made each active minute cost
        // a full reload; now only rows the pass actually changed are patched.
        if uploaded > 0 {
            refresh()
        } else if !pulled.isEmpty {
            await applyPulledChanges(pulled)
        }
    }

    /// Mirrors an applied pull in `entries`, reloading only when the change
    /// cannot be placed locally (new rows, moved rows, capped-window removals).
    private func applyPulledChanges(_ pulled: SyncPullResult) async {
        guard pulled.count <= RefreshTuning.maxInPlacePulledRows else {
            refresh()
            return
        }
        let db = database
        let ids = pulled.modifiedIDs
        let generation = localMutationGeneration
        let fetched = await Task.detached(priority: .utility) {
            Result { try ids.compactMap { try db.fetchHistoryEntry(id: $0) } }
        }.value
        // A local edit (e.g. a pin) during the read may be newer than `rows`.
        guard case .success(let rows) = fetched,
              refreshTask == nil,
              generation == localMutationGeneration else {
            refresh()
            return
        }
        let present = Set(rows.map(\.id))
        let removed = Set(pulled.deletedIDs).union(ids.filter { !present.contains($0) })
        let change = HistoryWindow.applying(
            changedRows: rows,
            removedIDs: removed,
            to: entries,
            canRemoveLocally: HistoryWindow.canApplyLocalRemoval(
                loadedCount: entries.count,
                limit: displayLimit,
                isPagingComplete: isHistoryPagingComplete,
                isRefreshing: false
            )
        )
        switch change {
        case .unchanged:
            break
        case .updated(let updated):
            localMutationGeneration += 1
            entries = updated
        case .needsReload:
            refresh()
        }
    }

    private func setupSync() {
        guard !CIReadiness.isEnabled else { return }
        syncReceiver.start(receive: { [weak self] in
            guard let self else { return }
            let status = try await self.syncManager.checkAccountStatus()
            guard status == .available else {
                PastaLogger.app.info("iCloud not available; receiving will retry automatically")
                return
            }
            try Task.checkCancellation()
            try await self.synchronizeHistory()
        }, onError: { error in
            PastaLogger.logError(error, logger: PastaLogger.app, context: "CloudKit receive failed; retrying automatically")
        })
    }
    
    func stop() {
        tailnetSync?.stop()
        syncReceiver.stop()
        clipboardMonitor.stop()
        screenshotMonitor.stop()
        refreshTask?.cancel()
        refreshTask = nil
        pruneTimer?.invalidate()
        pruneTimer = nil
        PastaLogger.app.info("Background clipboard monitoring stopped")
    }
    
    func refresh() {
        let db = self.database
        let limit = displayLimit
        let initialLimit = min(limit, RefreshTuning.initialDisplayLimit)
        let pageSize = RefreshTuning.backgroundPageSize

        refreshTask?.cancel()
        isLoadingEntries = true
        isHistoryPagingComplete = false

        refreshTask = Task {
            let signposter = PastaSignpost.signposter
            let signpostID = signposter.makeSignpostID()
            let signpostState = signposter.beginInterval("History load", id: signpostID)
            defer { signposter.endInterval("History load", signpostState) }
            do {
                let totalTask = Task.detached(priority: .utility) {
                    try db.countEntries()
                }

                // Keyset paging: each page seeks the timestamp index at the
                // previous page's last (timestamp, rowid) instead of OFFSET,
                // which re-walked every skipped row on every page.
                let (startDataVersion, firstHistoryPage) = try await Task.detached(priority: .userInitiated) {
                    // Read before any page so a foreign write that lands
                    // mid-refresh registers as a newer version on the next
                    // reopen instead of being recorded as already loaded.
                    let version = try? db.dataVersion()
                    return (version, try db.fetchHistoryPage(after: nil, limit: initialLimit))
                }.value
                guard !Task.isCancelled else { return }
                let firstPage = firstHistoryPage.entries
                var cursor = firstHistoryPage.nextCursor

                let total = try await totalTask.value
                let expectedCount = min(total, limit)
                if entries.isEmpty || firstPage.count >= expectedCount {
                    // Initial load, or the first page already holds the whole
                    // (post-change) library — it IS the fresh state. Assigning
                    // unconditionally here also covers deletes that shrink the
                    // library to a single page, which previously early-returned
                    // below without ever replacing the stale array.
                    entries = firstPage
                } else {
                    // Non-initial refresh (after a delete/prune/pin): publish the
                    // fresh head immediately instead of withholding every update
                    // until the full library has re-paged in. The stale tail is
                    // replaced once paging completes below.
                    entries = HistoryWindow.merge(head: firstPage, into: entries, limit: limit)
                }
                signposter.emitEvent("History first page", id: signpostID)
                PastaLogger.ui.debug("Loaded initial clipboard history page: \(firstPage.count)/\(expectedCount) items")

                guard firstPage.count < expectedCount else {
                    isHistoryPagingComplete = true
                    isLoadingEntries = false
                    refreshTask = nil
                    recordLoadedState(dataVersion: startDataVersion, displayLimit: limit)
                    signalCIReadinessIfReady()
                    return
                }

                var allEntries = firstPage
                allEntries.reserveCapacity(expectedCount)

                while allEntries.count < expectedCount, let pageCursor = cursor {
                    guard !Task.isCancelled else { return }
                    let nextLimit = min(pageSize, expectedCount - allEntries.count)
                    let nextPage = try await Task.detached(priority: .utility) {
                        try db.fetchHistoryPage(after: pageCursor, limit: nextLimit)
                    }.value
                    guard !Task.isCancelled else { return }
                    guard !nextPage.entries.isEmpty else { break }

                    allEntries.append(contentsOf: nextPage.entries)
                    cursor = nextPage.nextCursor
                }

                entries = allEntries
                isHistoryPagingComplete = true
                isLoadingEntries = false
                refreshTask = nil
                recordLoadedState(dataVersion: startDataVersion, displayLimit: limit)
                PastaLogger.ui.debug("Refreshed entries incrementally: \(allEntries.count) items")
                signalCIReadinessIfReady()
            } catch {
                guard !Task.isCancelled else { return }
                let wrapped = (error as? PastaError) ?? PastaError.unknown(underlying: error)
                PastaLogger.logError(wrapped, logger: PastaLogger.database, context: "Failed to refresh clipboard history")
                lastError = wrapped
                isLoadingEntries = false
                refreshTask = nil
            }
        }
    }

    private var displayLimit: Int {
        let configuredLimit = UserDefaults.standard.integer(forKey: Defaults.maxEntries)
        return configuredLimit > 0 ? configuredLimit : .max
    }

    private func recordLoadedState(dataVersion: Int?, displayLimit: Int) {
        loadedDataVersion = dataVersion
        loadedDisplayLimit = displayLimit
    }

    /// Reopening the main window used to re-page the entire history (and
    /// republish `entries` twice, re-running every downstream derivation)
    /// even when nothing had changed. Reload only when the last load was
    /// interrupted, the configured window size changed, or another database
    /// connection committed since the last completed load.
    func refreshIfStale() {
        guard !isLoadingEntries else { return }
        guard isHistoryPagingComplete,
              loadedDisplayLimit == displayLimit,
              loadedDataVersion != nil else {
            refresh()
            return
        }

        let db = database
        staleCheckTask?.cancel()
        staleCheckTask = Task {
            let currentVersion = await Task.detached(priority: .userInitiated) {
                try? db.dataVersion()
            }.value
            guard !Task.isCancelled else { return }
            staleCheckTask = nil
            // A refresh may have started (or finished and re-recorded the
            // version) while the check was off-main; compare against the
            // state as it is now.
            guard !isLoadingEntries else { return }
            if currentVersion == nil || currentVersion != loadedDataVersion || !isHistoryPagingComplete {
                PastaLogger.ui.debug("History changed outside this connection; reloading")
                refresh()
            }
        }
    }

    private func refreshAfterInsert(insertedCount: Int) async {
        guard insertedCount > 0 else { return }

        // Cancelling a refresh that is still paging leaves `entries` without
        // its final wholesale replacement; `isHistoryPagingComplete` stays
        // false so the load is resumed below.
        refreshTask?.cancel()
        refreshTask = nil
        isLoadingEntries = false

        let displayLimit = self.displayLimit
        let headLimit = min(
            displayLimit,
            max(RefreshTuning.minHeadFetchLimit, insertedCount * RefreshTuning.insertedCountMultiplier)
        )
        let db = self.database
        let currentEntries = entries
        let generation = localMutationGeneration

        let latestHead = await Task.detached(priority: .userInitiated) {
            (try? db.fetchHistoryPage(after: nil, limit: headLimit).entries) ?? []
        }.value

        guard !latestHead.isEmpty else {
            refresh()
            return
        }

        let merged = await Task.detached(priority: .userInitiated) {
            HistoryWindow.merge(head: latestHead, into: currentEntries, limit: displayLimit)
        }.value

        // A pin/delete landed while we were off the main actor: both the
        // snapshot and possibly the head predate it, so reload instead.
        guard generation == localMutationGeneration else {
            refresh()
            return
        }

        entries = merged
        PastaLogger.ui.debug("Incrementally refreshed entries: \(entries.count) items")

        // The head merge only refreshes the top of the list. If the last full
        // load never finished (cancelled mid-paging, or it errored), restart
        // it — otherwise the visible history stays truncated, or keeps stale
        // rows that only the wholesale replacement removes. The completion
        // FLAG matters here: the merged array's count can exceed the fresh
        // database total after a delete, so counts cannot tell us whether
        // the load finished.
        guard !isHistoryPagingComplete else { return }

        PastaLogger.ui.debug("Resuming interrupted paged load after insert")
        refresh()
    }
    
    private func startPruneTimer() {
        // Prune every hour
        pruneTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.pruneOldEntries()
            }
        }
    }
    
    private func pruneOldEntries() {
        let retentionDays = UserDefaults.standard.integer(forKey: Defaults.retentionDays)
        let db = self.database
        let storage = self.imageStorage
        
        Task {
            // Run all database/file operations off the main thread
            let prunedByRetention = await Task.detached(priority: .utility) { () -> Bool in
                guard retentionDays > 0 else { return false }
                do {
                    let result = try db.pruneOlderThan(days: retentionDays)
                    try? db.deleteUnreferencedImages(paths: result.imagePaths, using: storage)
                    if !result.imagePaths.isEmpty {
                        PastaLogger.database.debug("Pruned \(result.imagePaths.count) images due to retention policy")
                    }
                    return result.didPrune
                } catch {
                    PastaLogger.logError(error, logger: PastaLogger.database, context: "Failed to prune old entries")
                    return false
                }
            }.value

            // enforceMaxEntriesLimit is already async and runs off main thread
            let prunedByMaxEntries = await self.enforceMaxEntriesLimit()

            // Only reload when rows actually went away. This runs hourly and at
            // startup; unconditionally refreshing meant every launch paid for
            // two full history loads (this one plus the one issued in `init`).
            if prunedByRetention || prunedByMaxEntries {
                self.refresh()
            }
        }
    }
    
    private func subscribe() {
        // Observe pause monitoring setting. This notification fires for EVERY
        // defaults write, including Pasta's own (window frames, sync dates,
        // …), and the handler re-decodes the detector-configuration JSON and
        // touches the monitors — so debounce it and only restart monitors when
        // the pause state actually changed.
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .debounce(for: .milliseconds(300), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let isPaused = UserDefaults.standard.bool(forKey: Defaults.pauseMonitoring)
                if isPaused != self.monitorsPausedBySetting {
                    self.monitorsPausedBySetting = isPaused
                    if isPaused {
                        self.clipboardMonitor.stop()
                        self.screenshotMonitor.stop()
                        PastaLogger.app.info("Clipboard monitoring paused")
                    } else {
                        self.clipboardMonitor.start()
                        self.screenshotMonitor.start()
                        PastaLogger.app.info("Clipboard monitoring resumed")
                    }
                }
                self.detectorConfiguration = DetectorConfigurationStore.load()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: Notification.Name("pasta.entriesDidChange"))
            .sink { [weak self] _ in
                self?.refresh()
            }
            .store(in: &cancellables)

        // Every insert, sync pull, import and reparse republishes `entries`;
        // the semantic indexer picks up whatever is new or changed.
        $entries
            .dropFirst()
            .debounce(for: .seconds(2), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let semanticSearch = self?.semanticSearch else { return }
                Task { await semanticSearch.scheduleIndexing() }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .semanticSearchConfigurationDidChange)
            .sink { [weak self] _ in
                guard let semanticSearch = self?.semanticSearch else { return }
                Task { await semanticSearch.reloadConfiguration() }
            }
            .store(in: &cancellables)
        
        clipboardMonitor.publisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] entry in
                guard let self else { return }
                
                // Check if paused
                if UserDefaults.standard.bool(forKey: Defaults.pauseMonitoring) {
                    return
                }
                
                PastaLogger.clipboard.debug("New clipboard entry received: \(entry.contentType.rawValue)")
                
                let db = self.database
                let storage = self.imageStorage
                let detector = self.contentTypeDetector
                let storeImages = UserDefaults.standard.bool(forKey: Defaults.storeImages)
                let deduplicate = UserDefaults.standard.bool(forKey: Defaults.deduplicateEntries)
                let skipAPIKeys = UserDefaults.standard.bool(forKey: Defaults.skipAPIKeys)
                let extractContent = UserDefaults.standard.bool(forKey: Defaults.extractContent)
                let extractionConfiguration = ContentExtractionConfiguration.load()
                let detectorConfiguration = self.detectorConfiguration
                let syncManager = self.syncManager
                let jevConfiguration = DecisionModelSelection.configuration()
                
                Task.detached {
                    let result: EnrichResult
                    do {
                        result = try Self.enrich(
                            entry,
                            detector: detector,
                            imageStorage: storage,
                            storeImages: storeImages,
                            extractContent: extractContent,
                            detectorConfiguration: detectorConfiguration,
                            preserveEnvVarBlock: jevConfiguration.isEnabled && jevConfiguration.mode != .comparison,
                            extractionConfiguration: extractionConfiguration, skipAPIKeys: skipAPIKeys
                        )
                    } catch {
                        PastaLogger.logError(error, logger: PastaLogger.clipboard, context: "Failed to enrich entry")
                        result = EnrichResult(primaryEntry: entry, extractedEntries: [], envVarSplitEntries: [])
                    }

                    // Insert all entries
                    var insertedEntries: [ClipboardEntry] = []
                    var firstInsertionError: PastaError?
                    var persistedPrimaryID: UUID?
                    for var e in result.allEntries {
                        if e.parentEntryId != nil, let persistedPrimaryID { e.parentEntryId = persistedPrimaryID }
                        // Skip API keys if setting is enabled
                        if skipAPIKeys && e.contentType == .apiKey {
                            PastaLogger.clipboard.debug("Skipped API key entry - disabled in settings")
                            continue
                        }
                        
                        do {
                            // Use the PERSISTED row from here on: with dedup on,
                            // `e` may have folded into an existing row and its
                            // own UUID never reached the database. Uploading `e`
                            // created phantom remote records (pasta-109).
                            let outcome = try db.insert(e, deduplicate: deduplicate)
                            if e.parentEntryId == nil { persistedPrimaryID = outcome.entry.id }
                            insertedEntries.append(outcome.entry)
                            PastaLogger.clipboard.debug("\(outcome.isNewRow ? "Inserted" : "Deduplicated") entry: \(e.contentType.rawValue)\(e.isExtracted ? " (extracted)" : "")")
                        } catch {
                            PastaLogger.logError(error, logger: PastaLogger.database, context: "Failed to insert entry")
                            if firstInsertionError == nil {
                                firstInsertionError = (error as? PastaError) ?? .unknown(underlying: error)
                            }
                        }
                    }

                    // Push to CloudKit (fire-and-forget)
                    if !insertedEntries.isEmpty {
                        let db = self.database
                        let entriesToPush = insertedEntries
                        Task.detached(priority: .utility) {
                            var syncedEntries: [ClipboardEntry] = []
                            for entry in entriesToPush {
                                do {
                                    try await syncManager.pushEntry(entry)
                                    syncedEntries.append(entry)
                                } catch {}
                            }
                            do {
                                try db.markSynced(matching: syncedEntries)
                            } catch {
                                PastaLogger.logError(error, logger: PastaLogger.database, context: "Failed to acknowledge clipboard upload")
                            }
                            await self.reloadRowsInPlace(ids: syncedEntries.map(\.id))
                            if let jev = Self.jevLiveConfiguration(), jev.configuration == jevConfiguration {
                                for snapshot in entriesToPush where snapshot.parentEntryId == nil {
                                    let local = detector.detect(in: snapshot.content, configuration: detectorConfiguration)
                                    let localCategory = local.primaryType
                                    guard jev.configuration.shouldClassify(localConfidence: local.confidence),
                                          JevEligibility.skipReason(for: snapshot, configuration: jev.configuration) == nil,
                                          JevEligibility.skipReason(contentType: local.primaryType, content: snapshot.content, configuration: jev.configuration) == nil else { continue }
                                    let accepted = await JevLiveQueue.shared.enqueue {
                                        guard DecisionModelSelection.provider() == jev.configuration.provider,
                                              Self.isCurrentJevConfiguration(jev.configuration, apiKey: jev.apiKey),
                                              DetectorConfigurationStore.load() == detectorConfiguration else { return }
                                        do {
                                            let classification = try await JevClassifier().classify(content: snapshot.content, configuration: jev.configuration, apiKey: jev.apiKey,
                                                                                                    authorizationCheck: {
                                                Self.isCurrentJevConfiguration(jev.configuration, apiKey: jev.apiKey)
                                                    && DecisionModelSelection.provider() == jev.configuration.provider
                                                    && DetectorConfigurationStore.load() == detectorConfiguration
                                            })
                                            guard DecisionModelSelection.provider() == jev.configuration.provider,
                                                  Self.isCurrentJevConfiguration(jev.configuration, apiKey: jev.apiKey),
                                                  DetectorConfigurationStore.load() == detectorConfiguration,
                                                  UserDefaults.standard.bool(forKey: Defaults.extractContent) == extractContent,
                                                  ContentExtractionConfiguration.load() == extractionConfiguration else { return }
                                            if jev.configuration.mode != .comparison {
                                                let outcome = try await self.applyJevClassification(
                                                    classification, to: snapshot, configuration: jev.configuration, apiKey: jev.apiKey,
                                                    detectorConfiguration: detectorConfiguration, extractContent: extractContent,
                                                    skipAPIKeys: skipAPIKeys, extractionConfiguration: extractionConfiguration, requirePreferredProvider: true
                                                )
                                                if outcome == .applied {
                                                    await MainActor.run { NotificationCenter.default.post(name: Notification.Name("pasta.entriesDidChange"), object: nil) }
                                                }
                                            }
                                            PastaLogger.clipboard.info("\(jev.configuration.provider.title) completed: local=\(localCategory.rawValue), decision=\(classification.rawChoice), model=\(classification.modelVersion ?? "unknown"), mode=\(jev.configuration.mode.rawValue)")
                                        } catch {
                                            PastaLogger.logError(error, logger: PastaLogger.clipboard, context: "Decision model classification failed; local result retained")
                                            await MainActor.run { self.lastError = .unknown(underlying: error) }
                                        }
                                    }
                                    if !accepted {
                                        let error = NSError(domain: "Pasta.Jev", code: 1, userInfo: [NSLocalizedDescriptionKey: "The decision model's live request queue is full. This clipboard item's local classification was retained."])
                                        PastaLogger.logError(error, logger: PastaLogger.clipboard, context: "Decision model request not queued")
                                        await MainActor.run { self.lastError = .unknown(underlying: error) }
                                    }
                                }
                            }
                        }
                    }

                    let captureError = firstInsertionError ?? result.storageError
                    let feedbackEntry = insertedEntries.first
                    await self.enforceMaxEntriesLimit()
                    await self.refreshAfterInsert(insertedCount: insertedEntries.count)
                    await MainActor.run {
                        if let captureError {
                            self.lastError = captureError
                        } else {
                            // No success sound/notification for failed or fully
                            // excluded captures. Partial failures surface the error.
                            self.provideFeedback(for: feedbackEntry)
                        }
                    }
                }
            }
            .store(in: &cancellables)

        screenshotMonitor.publisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] entry in
                guard let self else { return }
                
                // Check if paused
                if UserDefaults.standard.bool(forKey: Defaults.pauseMonitoring) {
                    return
                }
                
                // Check if storing images is enabled
                if !UserDefaults.standard.bool(forKey: Defaults.storeImages) {
                    PastaLogger.clipboard.debug("Skipped screenshot - image storage disabled")
                    return
                }
                
                PastaLogger.clipboard.debug("New screenshot entry received")
                
                let db = self.database
                let storage = self.imageStorage
                let detector = self.contentTypeDetector
                let storeImages = UserDefaults.standard.bool(forKey: Defaults.storeImages)
                let deduplicate = UserDefaults.standard.bool(forKey: Defaults.deduplicateEntries)
                let detectorConfiguration = self.detectorConfiguration
                let syncManager = self.syncManager
                
                Task.detached {
                    let result: EnrichResult
                    do {
                        // Screenshots don't need content extraction
                        result = try Self.enrich(
                            entry,
                            detector: detector,
                            imageStorage: storage,
                            storeImages: storeImages,
                            extractContent: false,
                            detectorConfiguration: detectorConfiguration
                        )
                    } catch {
                        PastaLogger.logError(error, logger: PastaLogger.clipboard, context: "Failed to enrich screenshot entry")
                        result = EnrichResult(primaryEntry: entry, extractedEntries: [], envVarSplitEntries: [])
                    }

                    var insertedScreenshots: [ClipboardEntry] = []
                    var firstInsertionError: PastaError?
                    for e in result.allEntries {
                        do {
                            // Persisted row, not `e`: see the clipboard path above.
                            let outcome = try db.insert(e, deduplicate: deduplicate)
                            insertedScreenshots.append(outcome.entry)
                            PastaLogger.clipboard.debug("\(outcome.isNewRow ? "Inserted" : "Deduplicated") entry: \(e.contentType.rawValue)")
                        } catch {
                            PastaLogger.logError(error, logger: PastaLogger.database, context: "Failed to insert screenshot entry")
                            if firstInsertionError == nil {
                                firstInsertionError = (error as? PastaError) ?? .unknown(underlying: error)
                            }
                        }
                    }

                    // Push to CloudKit (fire-and-forget)
                    if !insertedScreenshots.isEmpty {
                        let db = self.database
                        let screenshotsToPush = insertedScreenshots
                        Task.detached(priority: .utility) {
                            var syncedIDs: [UUID] = []
                            for entry in screenshotsToPush {
                                do {
                                    try await syncManager.pushEntry(entry)
                                    syncedIDs.append(entry.id)
                                } catch {}
                            }
                            if !syncedIDs.isEmpty {
                                try? db.markSynced(ids: syncedIDs)
                                await self.reloadRowsInPlace(ids: syncedIDs)
                            }
                        }
                    }

                    let captureError = firstInsertionError ?? result.storageError
                    let feedbackEntry = insertedScreenshots.first
                    await self.enforceMaxEntriesLimit()
                    await self.refreshAfterInsert(insertedCount: insertedScreenshots.count)
                    await MainActor.run {
                        if let captureError {
                            self.lastError = captureError
                        } else {
                            self.provideFeedback(for: feedbackEntry)
                        }
                    }
                }
            }
            .store(in: &cancellables)
    }
    
    private func provideFeedback(for entry: ClipboardEntry?) {
        guard let entry else { return }
        
        // Play sound
        if UserDefaults.standard.bool(forKey: Defaults.playSounds) {
            #if canImport(AppKit)
            NSSound(named: .init("Tink"))?.play()
            #endif
        }
        
        // Show notification
        if UserDefaults.standard.bool(forKey: Defaults.showNotifications) {
            let content = UNMutableNotificationContent()
            content.title = "Clipboard captured"
            content.body = entry.content.prefix(100).trimmingCharacters(in: .whitespacesAndNewlines)
            if content.body.isEmpty {
                content.body = entry.contentType.rawValue.capitalized
            }
            
            let request = UNNotificationRequest(
                identifier: UUID().uuidString,
                content: content,
                trigger: nil
            )
            
            UNUserNotificationCenter.current().add(request) { error in
                if let error {
                    PastaLogger.app.warning("Failed to show notification: \(PastaLogger.diagnosticDescription(error))")
                }
            }
        }
    }
    
    /// - Returns: whether any entries were actually pruned.
    @discardableResult
    private func enforceMaxEntriesLimit() async -> Bool {
        let maxEntries = UserDefaults.standard.integer(forKey: Defaults.maxEntries)
        guard maxEntries > 0 else { return false }

        let db = self.database
        let storage = self.imageStorage
        return await Task.detached(priority: .utility) { () -> Bool in
            guard let result = try? db.pruneToMaxEntries(maxEntries) else { return false }
            if !result.imagePaths.isEmpty {
                PastaLogger.database.debug("Pruned \(result.imagePaths.count) images due to max entries limit")
            }
            try? db.deleteUnreferencedImages(paths: result.imagePaths, using: storage)
            return result.didPrune
        }.value
    }
    
    /// Result of enriching a clipboard entry with detected content types.
    struct EnrichResult {
        /// The primary entry (enriched with detected type and metadata).
        var primaryEntry: ClipboardEntry
        /// Entries extracted from the primary (emails, URLs, etc. found within).
        var extractedEntries: [ClipboardEntry]
        /// Whether this was an env var block that should be split (legacy behavior).
        var envVarSplitEntries: [ClipboardEntry]
        /// Non-fatal file-storage failure; inline image bytes remain available.
        var storageError: PastaError? = nil

        /// All entries to insert: either the split entries OR (primary + extracted).
        var allEntries: [ClipboardEntry] {
            if !envVarSplitEntries.isEmpty {
                return envVarSplitEntries
            }
            return [primaryEntry] + extractedEntries
        }
    }

    private nonisolated static func enrich(
        _ entry: ClipboardEntry,
        detector: ContentTypeDetector,
        imageStorage: ImageStorageManager,
        storeImages: Bool,
        extractContent: Bool,
        detectorConfiguration: DetectorConfiguration,
        preserveEnvVarBlock: Bool = false,
        extractionConfiguration: ContentExtractionConfiguration = .default,
        skipAPIKeys: Bool = false
    ) throws -> EnrichResult {
        var entry = entry

        if entry.contentType == .image || entry.contentType == .screenshot, entry.rawData != nil {
            var storageError: PastaError?
            if storeImages {
                do {
                    try imageStorage.persistImageData(in: &entry)
                } catch {
                    PastaLogger.logError(error, logger: PastaLogger.storage, context: "Failed to save image file, retaining image bytes in database")
                    storageError = (error as? PastaError) ?? .imageSaveFailed(underlying: error)
                }
            } else {
                // Don't store image data, just record that an image was copied
                entry.rawData = nil
                PastaLogger.clipboard.debug("Skipped storing image data - disabled in settings")
            }
            return EnrichResult(primaryEntry: entry, extractedEntries: [], envVarSplitEntries: [], storageError: storageError)
        }

        let output = detector.detect(in: entry.content, configuration: detectorConfiguration,
                                     extractionConfiguration: extractionConfiguration, skipAPIKeysForExtraction: skipAPIKeys)

        // Handle env var block splitting (legacy behavior - these don't have parent links)
        if !preserveEnvVarBlock, output.primaryType == .envVarBlock, !output.splitEntries.isEmpty {
            let splitEntries = output.splitEntries.map { split in
                ClipboardEntry(
                    content: split.content,
                    contentType: split.contentType,
                    timestamp: entry.timestamp,
                    sourceApp: entry.sourceApp,
                    metadata: split.metadataJSON
                )
            }

            return EnrichResult(primaryEntry: entry, extractedEntries: [], envVarSplitEntries: splitEntries)
        }

        // Keep the monitor's `.filePath` type: it comes from real file URLs on
        // the pasteboard, which is stronger evidence than any text heuristic.
        // For a multi-file Finder copy no single path covers most of the joined
        // text, so the detector would re-type the entry as prose and
        // PasteService would paste plain text instead of file URLs (pasta-af5).
        if entry.contentType != .filePath {
            entry.contentType = output.primaryType
        }
        entry.metadata = output.metadataJSON

        // Create extracted entries with parentEntryId set to the primary entry's ID
        var extractedEntries: [ClipboardEntry] = []
        if extractContent && !output.extractedItems.isEmpty {
            extractedEntries = output.extractedItems.map { item in
                ClipboardEntry(
                    content: item.content,
                    contentType: item.contentType,
                    timestamp: entry.timestamp,
                    sourceApp: entry.sourceApp,
                    metadata: item.metadataJSON,
                    parentEntryId: entry.id,
                    cloudSyncAllowed: entry.cloudSyncAllowed,
                    receivedViaTailnet: entry.receivedViaTailnet
                )
            }
            PastaLogger.clipboard.debug("Extracted \(extractedEntries.count) items from entry")
        }

        return EnrichResult(primaryEntry: entry, extractedEntries: extractedEntries, envVarSplitEntries: [])
    }

    private nonisolated static func isCurrentJevConfiguration(_ configuration: JevConfiguration, apiKey: String) -> Bool {
        guard JevConfiguration.load(provider: configuration.provider) == configuration, configuration.isComparisonAllowed(apiKey: apiKey) else { return false }
        do { return try JevKeychain.read(provider: configuration.provider) == apiKey }
        catch {
            PastaLogger.logError(error, logger: PastaLogger.clipboard, context: "Could not recheck Jev credentials")
            return false
        }
    }
    
    // MARK: - Delete Operations
    
    /// Deletes entries from the last X minutes and refreshes the entries list.
    ///
    /// The delete (a write transaction plus image-file removal) runs off the
    /// main actor; only the reload is hopped back on.
    @discardableResult
    func deleteRecent(minutes: Int) async throws -> Int {
        let deleteService = DeleteService(database: database, imageStorage: imageStorage)
        let count = try await Task.detached(priority: .userInitiated) {
            try deleteService.deleteRecent(minutes: minutes)
        }.value
        refresh()
        return count
    }

    /// Deletes all entries and refreshes the entries list.
    ///
    /// - Parameter includePinned: when `false` (the default), pinned entries are
    ///   preserved. Pass `true` from explicit "wipe everything" UI.
    @discardableResult
    func deleteAll(includePinned: Bool = false) async throws -> Int {
        let deleteService = DeleteService(database: database, imageStorage: imageStorage)
        let count = try await Task.detached(priority: .userInitiated) {
            try deleteService.deleteAll(includePinned: includePinned)
        }.value
        refresh()
        return count
    }

    /// Deletes many entries in one transaction, off the main actor, then
    /// updates the visible history.
    ///
    /// When the whole library is already in memory the deleted rows are just
    /// dropped from `entries`; re-paging every row (and re-running the panel's
    /// preload scan) for a single delete was the slow path on large histories.
    @discardableResult
    func delete(ids: [UUID]) async throws -> Int {
        guard !ids.isEmpty else { return 0 }
        let deleteService = DeleteService(database: database, imageStorage: imageStorage)
        let count = try await Task.detached(priority: .userInitiated) {
            try deleteService.delete(ids: ids)
        }.value
        if HistoryWindow.canApplyLocalRemoval(
            loadedCount: entries.count,
            limit: displayLimit,
            isPagingComplete: isHistoryPagingComplete,
            isRefreshing: refreshTask != nil
        ) {
            localMutationGeneration += 1
            entries = HistoryWindow.removing(ids: Set(ids), from: entries)
        } else {
            refresh()
        }
        return count
    }

    /// Sets the pinned state of a single entry, then updates the visible
    /// history if it changed (in place when no reload is in flight).
    @discardableResult
    func setPinned(id: UUID, pinned: Bool) throws -> Bool {
        let changed = try database.setPinned(id: id, pinned: pinned)
        guard changed else { return false }
        // A row outside the window (e.g. a search hit beyond a max-entries
        // limit, since pinned rows are never pruned) still needs the reload
        // that republishes `entries` and re-runs the panel's search.
        if HistoryWindow.canUpdateRowsInPlace(
            isPagingComplete: isHistoryPagingComplete,
            isRefreshing: refreshTask != nil
        ), let updated = HistoryWindow.settingPinned(pinned, id: id, in: entries) {
            localMutationGeneration += 1
            entries = updated
        } else {
            refresh()
        }
        return true
    }

    /// Re-reads `ids` and swaps the fresh rows into `entries` (e.g. after an
    /// upload flips `isSynced`). Capture uploads used to rely on the
    /// once-a-minute full sync refresh to update the row's sync badge.
    func reloadRowsInPlace(ids: [UUID]) async {
        guard !ids.isEmpty else { return }
        // A reload already in flight may have read these rows before the
        // change; let it land first so it cannot overwrite the patch.
        while let inFlight = refreshTask {
            await inFlight.value
            if refreshTask == inFlight { return }
        }
        let db = database
        let generation = localMutationGeneration
        let rows = await Task.detached(priority: .utility) {
            ids.compactMap { try? db.fetchHistoryEntry(id: $0) }
        }.value
        // A reload that started during the read sees the change itself.
        guard refreshTask == nil else { return }
        // A local edit (e.g. a pin) during the read may be newer than `rows`.
        guard generation == localMutationGeneration else {
            refresh()
            return
        }
        guard let updated = HistoryWindow.replacing(rows, in: entries) else { return }
        localMutationGeneration += 1
        entries = updated
    }
}
