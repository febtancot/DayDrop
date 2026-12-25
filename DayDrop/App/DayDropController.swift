import AppKit
import Combine
import Darwin
import Foundation
import UniformTypeIdentifiers

enum DayDropRuntime {
    static var isRunningUnitTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }
}

enum ExistingFileOrganizationScope: Equatable, Sendable {
    case topLevel
    case includingImmediateSubfolders

    var maximumSourceDepth: Int {
        switch self {
        case .topLevel: 1
        case .includingImmediateSubfolders: 2
        }
    }
}

enum LibraryQueryScope: String, CaseIterable, Sendable {
    case files
    case operations

    var displayName: String {
        switch self {
        case .files: return "下载文件"
        case .operations: return "整理记录"
        }
    }
}

struct TodayFileItem: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let completedAt: Date
    let fileSystemIdentity: String
    var isDirectory = false
}

enum ArchiveTargetOwnershipDecision: Equatable {
    case manage
    case repairMarkerAndManage
    case claimAndManage
    case leaveUnmanaged
    case reject(String)
}

/// Detects a managed-folder record whose directory the user has trashed, renamed
/// or replaced. Such a record protects nothing and must not block its date.
enum ManagedFolderRecordPolicy {
    enum PathState: Equatable {
        case missing
        case present(directoryIdentity: String?)
        case unknown
    }

    static func isStale(_ folder: ManagedDayFolder, recordedPath: PathState) -> Bool {
        // Unfinished migrations and unverifiable legacy records are resolved only
        // by the migration pass.
        guard folder.pendingRelativePath == nil, let recorded = folder.directoryIdentity else {
            return false
        }
        switch recordedPath {
        case .missing:
            return true
        case .present(let current?):
            return current != recorded
                && !FileSystemIdentity.isLegacyIdentifier(recorded, compatibleWith: current)
        case .present(nil), .unknown:
            return false
        }
    }

    static func pathState(at url: URL) -> PathState {
        var status = stat()
        guard lstat(url.path, &status) == 0 else {
            return errno == ENOENT || errno == ENOTDIR ? .missing : .unknown
        }
        return .present(directoryIdentity: FileSystemIdentity.directoryIdentifier(at: url))
    }
}

/// Failed moves are retried indefinitely but ever less often, and only the first
/// failure and changed reasons are written to history.
enum MoveRetryPolicy {
    static let maximumBackoff: TimeInterval = 600

    static func backoff(afterFailures count: Int) -> TimeInterval {
        min(pow(2, Double(min(count, 32))), maximumBackoff)
    }

    static func shouldRecord(error: String?, previouslyRecorded: String?) -> Bool {
        previouslyRecorded == nil || (error ?? "") != previouslyRecorded
    }
}

enum ArchiveTargetOwnershipPolicy {
    static func evaluate(
        preparation: ArchiveFolderPreparationResult,
        existingFolder: ManagedDayFolder?,
        dateIdentifier: String
    ) -> ArchiveTargetOwnershipDecision {
        if let existingFolder {
            guard existingFolder.relativePath == preparation.relativeFolderPath,
                  existingFolder.directoryIdentity == preparation.directoryIdentity,
                  existingFolder.pendingRelativePath == nil
            else {
                return .reject("同一日期已有其他受管理目录或未完成迁移，已拒绝覆盖记录。")
            }

            if preparation.ownershipDateIdentifier == dateIdentifier {
                return .manage
            }
            if preparation.ownershipDateIdentifier == nil {
                return .repairMarkerAndManage
            }
            return .reject("目标日期目录的所有权标记与受管理记录不一致。")
        }

        if preparation.wasCreated
            || preparation.ownershipDateIdentifier == dateIdentifier {
            return .claimAndManage
        }
        if preparation.ownershipDateIdentifier != nil {
            return .reject("目标目录属于另一个日期，已拒绝移动。")
        }
        return .leaveUnmanaged
    }
}

@MainActor
final class DayDropController: ObservableObject {
    static let shared = DayDropController()

    @Published private(set) var isPaused: Bool
    @Published private(set) var hasFolderAccess = false
    @Published private(set) var folderDisplayName = "下载"
    @Published private(set) var todayFiles: [TodayFileItem] = []
    @Published private(set) var recentOperations: [OperationRecord] = []
    @Published private(set) var historyOperations: [OperationRecord] = []
    @Published private(set) var historyFilter = HistoryFilter.all
    @Published private(set) var historyTotalCount = 0
    @Published private(set) var totalOperationCount = 0
    @Published private(set) var isLoadingHistory = false
    @Published private(set) var historyErrorMessage: String?
    @Published private(set) var libraryQueryScope = LibraryQueryScope.files
    @Published private(set) var indexedFiles: [IndexedDownloadFile] = []
    @Published private(set) var indexedFileFilter = DownloadFileFilter.current
    @Published private(set) var indexedFileQueryCount = 0
    @Published private(set) var indexedFileCount = 0
    @Published private(set) var isLoadingIndexedFiles = false
    @Published private(set) var isReconcilingDownloadsIndex = false
    @Published private(set) var downloadsIndexErrorMessage: String?
    /// The index is usable, but some items could not be read in the last scan.
    @Published private(set) var downloadsIndexWarningMessage: String?
    @Published private(set) var launchAtLogin = false
    @Published private(set) var notificationsEnabled: Bool
    @Published private(set) var delayedOrganizationEnabled: Bool
    @Published private(set) var organizeExtractedFoldersEnabled: Bool
    @Published private(set) var statusMessage: String?
    @Published private(set) var isShowingRecentActivity = false
    @Published private(set) var isShowingSettings = false
    @Published private(set) var forNowIntegrationAvailability: ForNowIntegrationAvailability = .notInstalled

    private enum DefaultsKey {
        static let onboardingCompleted = "DayDrop.OnboardingCompleted"
        static let paused = "DayDrop.IsPaused"
        static let notificationsEnabled = "DayDrop.NotificationsEnabled"
        static let delayedOrganizationEnabled = "DayDrop.DelayedOrganizationEnabled"
        static let organizeExtractedFolders = "DayDrop.OrganizeExtractedFolders"
    }

    private enum CandidateOrigin {
        case runtimeDownload
        case manualExistingFile
    }

    private struct PendingCandidate {
        var snapshot: TopLevelFileSnapshot
        var finalization: FileFinalizationTracker
        /// Nil for extracted folders, while waiting for a free monitor slot, and
        /// while backing off after a failed move.
        var finalizationMonitor: FileFinalizationMonitor?
        var origin: CandidateOrigin
        var extractedFolder: ExtractedFolderEvidence?
        var folderFinalization: ExtractedFolderFinalization?
        var organizationScope: ExistingFileOrganizationScope = .topLevel
        var failureCount = 0
        var nextMoveAttempt = Date.distantPast
        var lastRecordedError: String?

        @MainActor
        func hasBeenQuiet(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
            if let folderFinalization {
                return uptime - folderFinalization.lastActivityUptime >= ExtractedFolderFinalization.quietInterval
            }
            return finalizationMonitor?.hasBeenQuiet(for: DayDropController.finalizationQuietInterval, atUptime: uptime) == true
        }
    }

    private static let finalizationQuietInterval: TimeInterval = 2
    /// Each monitor holds one open descriptor. Further candidates stay queued and
    /// are monitored as earlier ones finish.
    static let maximumActiveMonitors = 128

    var onOnboardingCompleted: (() -> Void)?
    var onShowOnboarding: (() -> Void)?
    var onRequestDeepOrganizationConfirmation: (() -> Void)?

    var onboardingCompleted: Bool {
        defaults.bool(forKey: DefaultsKey.onboardingCompleted)
    }

    private let defaults: UserDefaults
    private let bookmarkStore: DownloadsBookmarkStore
    private let metadataStore: LocalMetadataStore?
    private let historyStore: HistoryStore?
    private let downloadsIndexStore: DownloadsIndexStore?
    private let loginItemService: LoginItemService
    private let notificationService: BatchNotificationService
    private let archiveEngine: ArchiveEngine
    private let scanner: FileCandidateScanner
    private let extractedFolderRecognizer = ExtractedFolderRecognizer()
    private let fileManager: FileManager
    private let currentDate: @MainActor () -> Date

    private var folderAccess: SecurityScopedFolderAccess?
    private var downloadsURL: URL?
    private var rootMonitor: DirectoryEventMonitor?
    private var downloadsTreeMonitor: DownloadsTreeEventMonitor?
    private var todayMonitor: DirectoryEventMonitor?
    private var todayMonitorURL: URL?
    private var baselineIdentities: Set<String> = []
    private var pendingCandidates: [String: PendingCandidate] = [:]
    private var monitoredIdentities: Set<String> = []
    private var processingIdentities: Set<String> = []
    private var retryTask: Task<Void, Never>?
    private var historySearchTask: Task<Void, Never>?
    private var historyCursor: HistoryCursor?
    private var historyQueryGeneration = 0
    private var indexedFileSearchTask: Task<Void, Never>?
    private var indexedFileCursor: DownloadFileCursor?
    private var indexedFileQueryGeneration = 0
    private var downloadsIndexDebounceTask: Task<Void, Never>?
    private var downloadsIndexScanRequested = false
    private var rootDebounceTask: Task<Void, Never>?
    private var midnightTask: Task<Void, Never>?
    private var notificationObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var automaticOrganizationGeneration = 0
    private var hasStarted = false
    private var scanInProgress = false
    private var scanRequested = false
    private var migrationInProgress = false
    private var migrationCancellationToken: ArchiveMigrationCancellationToken?
    private var blockingFailureRequiresRestart = false
    private var blockingFailureMessage: String?

    init(
        defaults: UserDefaults = .standard,
        fileManager: FileManager = .default,
        stores: DayDropControllerStores? = nil,
        currentDate: @escaping @MainActor () -> Date = Date.init
    ) {
        self.defaults = defaults
        self.fileManager = fileManager
        self.currentDate = currentDate
        self.bookmarkStore = DownloadsBookmarkStore(defaults: defaults)
        self.loginItemService = LoginItemService()
        self.notificationService = BatchNotificationService()
        self.archiveEngine = ArchiveEngine()
        self.scanner = FileCandidateScanner(fileManager: fileManager)
        self.isPaused = defaults.bool(forKey: DefaultsKey.paused)
        self.notificationsEnabled = defaults.bool(forKey: DefaultsKey.notificationsEnabled)
        self.delayedOrganizationEnabled = defaults.bool(forKey: DefaultsKey.delayedOrganizationEnabled)
        self.organizeExtractedFoldersEnabled = defaults.object(forKey: DefaultsKey.organizeExtractedFolders) as? Bool ?? true

        var initializedMetadataStore = stores?.metadata
        var initializedHistoryStore = stores?.history
        var initializedDownloadsIndexStore = stores?.index
        var storageInitializationError: Error?
        var indexInitializationError: Error?
        if stores == nil, !DayDropRuntime.isRunningUnitTests {
            do {
                initializedMetadataStore = try LocalMetadataStore()
                initializedHistoryStore = try HistoryStore()
            } catch {
                storageInitializationError = error
            }
            do {
                initializedDownloadsIndexStore = try DownloadsIndexStore()
            } catch {
                indexInitializationError = error
            }
        }
        self.metadataStore = initializedMetadataStore
        self.historyStore = initializedHistoryStore
        self.downloadsIndexStore = initializedDownloadsIndexStore
        if let storageInitializationError {
            self.isPaused = true
            defaults.set(true, forKey: DefaultsKey.paused)
            let message = "本地记录存储不可用：\(storageInitializationError.localizedDescription)"
            self.statusMessage = message
            self.blockingFailureMessage = message
        }
        if let indexInitializationError {
            self.downloadsIndexErrorMessage = indexInitializationError.localizedDescription
        }
    }

    func start() async {
        guard !hasStarted else { return }
        hasStarted = true

        refreshForNowIntegrationStatus()

        if let metadataStore, let historyStore {
            do {
                let legacyRecords = await metadataStore.loadOperationRecords()
                try await historyStore.importLegacyRecords(legacyRecords)
                let recentPage = try await historyStore.page(limit: 100)
                recentOperations = recentPage.records
                historyTotalCount = recentPage.totalCount
                totalOperationCount = recentPage.totalCount
            } catch {
                pauseAfterBlockingFailure(
                    "无法迁移或读取整理记录，自动整理已暂停：\(error.localizedDescription)"
                )
            }
        }

        switch loginItemService.state {
        case .enabled:
            launchAtLogin = true
        case .requiresApproval:
            launchAtLogin = true
            statusMessage = "登录启动需要在“系统设置”中批准。"
        case .disabled, .unavailable:
            launchAtLogin = false
        }

        if notificationsEnabled {
            let status = await notificationService.authorizationStatus()
            if status != .authorized && status != .provisional {
                notificationsEnabled = false
                defaults.set(false, forKey: DefaultsKey.notificationsEnabled)
            }
        }

        restoreFolderAuthorization()
        installCalendarObservers()
        scheduleMidnightRefresh()

        guard hasFolderAccess else { return }
        captureCurrentFilesAsBaseline()
        startDownloadsTreeMonitor()
        await reconcileDownloadsIndex()

        if !isPaused, onboardingCompleted, metadataStore != nil, historyStore != nil {
            await migrateManagedFolders()
            startRootMonitor()
            await processDelayedDownloadsIfNeeded()
        }
        refreshTodayFilesNow()
    }

    func refreshForNowIntegrationStatus() {
        let applicationURL = NSWorkspace.shared.urlForApplication(
            withBundleIdentifier: ForNowIntegrationContract.bundleIdentifier
        )
        let bundle = applicationURL.flatMap(Bundle.init(url:))
        let capabilityVersion = (bundle?.object(
            forInfoDictionaryKey: ForNowIntegrationContract.externalFileImportInfoKey
        ) as? NSNumber)?.intValue

        forNowIntegrationAvailability = ForNowIntegrationContract.availability(
            resolvedApplicationURL: applicationURL,
            resolvedBundleIdentifier: bundle?.bundleIdentifier,
            externalFileImportVersion: capabilityVersion
        )
    }

    var isForNowIntegrationReady: Bool {
        if case .ready = forNowIntegrationAvailability { return true }
        return false
    }

    func stop() {
        automaticOrganizationGeneration += 1
        hasFolderAccess = false
        downloadsURL = nil
        rootDebounceTask?.cancel()
        retryTask?.cancel()
        historySearchTask?.cancel()
        indexedFileSearchTask?.cancel()
        downloadsIndexDebounceTask?.cancel()
        midnightTask?.cancel()
        rootMonitor?.stop()
        downloadsTreeMonitor?.stop()
        todayMonitor?.stop()
        stopAllFinalizationMonitors()
        pendingCandidates.removeAll()
        migrationCancellationToken?.cancel()
        notificationObservers.forEach(NotificationCenter.default.removeObserver)
        notificationObservers.removeAll()
        workspaceObservers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        workspaceObservers.removeAll()
        folderAccess?.stop()
        folderAccess = nil
        hasStarted = false
    }

    func togglePaused() {
        if isPaused,
           metadataStore == nil || historyStore == nil || blockingFailureRequiresRestart {
            statusMessage = blockingFailureMessage
                ?? "DayDrop 检测到需要处理的存储或目录安全问题，请解决后重新启动。"
            return
        }
        isPaused.toggle()
        automaticOrganizationGeneration += 1
        defaults.set(isPaused, forKey: DefaultsKey.paused)

        if isPaused {
            migrationCancellationToken?.cancel()
            rootMonitor?.stop()
            rootMonitor = nil
            let automaticIdentities = pendingCandidates.compactMap { identity, candidate in
                candidate.origin == .runtimeDownload ? identity : nil
            }
            for identity in automaticIdentities {
                removePendingCandidate(identity)
            }
            statusMessage = "自动整理已暂停。"
            scheduleRetryIfNeeded()
        } else {
            guard hasFolderAccess else {
                statusMessage = "请先授权“下载”文件夹。"
                return
            }
            captureCurrentFilesAsBaseline()
            startRootMonitor()
            statusMessage = "自动整理已开启。"
            Task {
                await migrateManagedFolders()
                await processDelayedDownloadsIfNeeded()
            }
        }
    }

    func chooseDownloadsFolder() {
        let panel = NSOpenPanel()
        panel.title = "授权 DayDrop 访问“下载”文件夹"
        panel.message = "请选择当前用户的“下载”文件夹。DayDrop 整理顶层文件与已识别的解压文件夹；深度整理仅在你再次确认后处理下一层文件夹中的文件。"
        panel.prompt = "授权"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.directoryURL = fileManager.urls(for: .downloadsDirectory, in: .userDomainMask).first

        guard panel.runModal() == .OK, let selectedURL = panel.url else {
            if !hasFolderAccess {
                statusMessage = "未授权文件夹，DayDrop 不会整理任何文件。"
            }
            return
        }
        let selectionScopeStarted = selectedURL.startAccessingSecurityScopedResource()
        defer {
            if selectionScopeStarted {
                selectedURL.stopAccessingSecurityScopedResource()
            }
        }

        guard isStandardDownloadsFolder(selectedURL) else {
            statusMessage = "请选择当前用户的“下载”文件夹。"
            return
        }

        do {
            try bookmarkStore.saveBookmark(for: selectedURL)
            try activateSavedFolderAuthorization()
            captureCurrentFilesAsBaseline()
            refreshTodayFilesNow()
            Task {
                startDownloadsTreeMonitor()
                await reconcileDownloadsIndex()
                if !isPaused, onboardingCompleted {
                    startRootMonitor()
                    await migrateManagedFolders()
                    await processDelayedDownloadsIfNeeded()
                }
                statusMessage = "已授权“下载”文件夹。"
            }
        } catch {
            revokeFolderAccess(message: "无法保存文件夹授权：\(error.localizedDescription)")
        }
    }

    func organizeExistingFiles(
        scope: ExistingFileOrganizationScope = .topLevel
    ) {
        guard metadataStore != nil, historyStore != nil else {
            statusMessage = "本地记录存储不可用，未移动任何文件。"
            return
        }
        guard let downloadsURL, hasFolderAccess else {
            statusMessage = "请先授权“下载”文件夹。"
            return
        }

        guard let metadataStore else { return }

        Task {
            do {
                let managedTopLevelIdentities: Set<String> = Set(
                    await metadataStore.loadManagedFolders().compactMap { folder in
                        guard let topLevelName = folder.relativePath.split(separator: "/").first else {
                            return nil
                        }
                        let folderURL = downloadsURL.appendingPathComponent(
                            String(topLevelName),
                            isDirectory: true
                        )
                        return FileSystemIdentity.directoryIdentifier(at: folderURL)
                    }
                )

                let rootSnapshots = try scanner.topLevelSnapshots(in: downloadsURL)
                let extractionScan = await identifyExtractedFolders(rootSnapshots, in: downloadsURL)
                let extractedFolders = extractionScan.matchedFolders

                let snapshots: [TopLevelFileSnapshot]
                switch scope {
                case .topLevel:
                    snapshots = rootSnapshots
                case .includingImmediateSubfolders:
                    snapshots = try scanner.snapshotsIncludingImmediateSubfolders(
                        in: downloadsURL
                    ) { folder in
                        !managedTopLevelIdentities.contains(folder.identity)
                            && !extractionScan.protectedFolderIdentities.contains(folder.identity)
                            && DayDropDirectoryOwnershipMarker.managedDateIdentifier(
                                at: folder.url
                            ) == nil
                            && !DayDropDirectoryOwnershipMarker.isManagedContainer(folder.url)
                    }
                }

                var queued = 0

                for snapshot in snapshots where scanner.isEligible(snapshot)
                    || (organizeExtractedFoldersEnabled && extractedFolders[snapshot.identity] != nil) {
                    guard scanner.isSupportedSourceURL(
                        snapshot.url,
                        in: downloadsURL,
                        maximumDepth: scope.maximumSourceDepth
                    ) else {
                        continue
                    }
                    if let pending = pendingCandidates[snapshot.identity], pending.failureCount > 0 {
                        // An explicit request retries now instead of waiting for
                        // the backoff, and reports its outcome again.
                        pendingCandidates[snapshot.identity]?.failureCount = 0
                        pendingCandidates[snapshot.identity]?.nextMoveAttempt = .distantPast
                        pendingCandidates[snapshot.identity]?.lastRecordedError = nil
                        queued += 1
                    } else if pendingCandidates[snapshot.identity] == nil,
                       enqueuePendingCandidate(
                            snapshot,
                            origin: .manualExistingFile,
                            organizationScope: scope,
                            extractedFolder: extractedFolders[snapshot.identity]
                       ) {
                        queued += 1
                    }
                }

                if queued == 0 {
                    statusMessage = scope == .topLevel
                        ? "没有需要整理的顶层文件或已识别的解压文件夹。"
                        : "顶层和下一层文件夹中没有需要整理的文件。"
                    refreshTodayFilesNow()
                    return
                }

                statusMessage = scope == .topLevel
                    ? "正在确认 \(queued) 个项目是否已下载或解压完成…"
                    : "正在确认 \(queued) 个文件（含下一层文件夹）是否可安全整理…"
                await scanAndProcessCandidates(discoverAutomaticFiles: !isPaused)
            } catch {
                revokeFolderAccess(
                    message: "无法读取“下载”文件夹，请重新授权：\(error.localizedDescription)"
                )
            }
        }
    }

    func requestDeepOrganizationConfirmation() {
        guard hasFolderAccess else {
            statusMessage = "请先授权“下载”文件夹。"
            return
        }
        guard let onRequestDeepOrganizationConfirmation else {
            statusMessage = "无法显示深度整理确认窗口，请重新启动 DayDrop。"
            return
        }
        onRequestDeepOrganizationConfirmation()
    }

    func openDownloadsFolder() {
        guard let downloadsURL, hasFolderAccess else {
            statusMessage = "请先授权“下载”文件夹。"
            return
        }
        NSWorkspace.shared.open(downloadsURL)
    }

    func openTodayFolder(targetDisplayID: String? = nil) {
        guard let downloadsURL, hasFolderAccess else {
            statusMessage = "请先授权“下载”文件夹。"
            return
        }
        guard let metadataStore else {
            statusMessage = "本地记录存储不可用，无法安全创建今日文件夹。"
            return
        }

        Task {
            let today = ArchiveDay(date: currentDate())
            let preparation = await archiveEngine.prepareTargetFolder(
                for: today,
                relativeTo: today,
                in: downloadsURL
            )

            guard preparation.succeeded,
                  let preparedIdentity = preparation.directoryIdentity
            else {
                statusMessage = "无法创建今日文件夹：\(preparation.errorMessage ?? "未知错误")"
                return
            }

            let existingManagedFolder = await currentManagedFolder(
                for: today,
                in: downloadsURL,
                metadataStore: metadataStore
            )
            let decision = ArchiveTargetOwnershipPolicy.evaluate(
                preparation: preparation,
                existingFolder: existingManagedFolder,
                dateIdentifier: today.encoded
            )

            switch decision {
            case .manage, .leaveUnmanaged:
                break
            case .repairMarkerAndManage:
                do {
                    try DayDropDirectoryOwnershipMarker.mark(
                        preparation.folderURL,
                        dateIdentifier: today.encoded
                    )
                } catch {
                    statusMessage = "无法修复今日文件夹标记：\(error.localizedDescription)"
                    return
                }
            case .claimAndManage:
                let folder = ManagedDayFolder(
                    dateIdentifier: today.encoded,
                    relativePath: preparation.relativeFolderPath,
                    directoryIdentity: preparedIdentity
                )
                guard await persistManagedFolder(folder) else {
                    _ = await archiveEngine.discardPreparedTargetFolderIfEmpty(
                        preparation,
                        in: downloadsURL
                    )
                    return
                }
            case .reject(let message):
                if preparation.wasCreated {
                    _ = await archiveEngine.discardPreparedTargetFolderIfEmpty(
                        preparation,
                        in: downloadsURL
                    )
                }
                statusMessage = "无法打开今日文件夹：\(message)"
                return
            }

            refreshTodayFilesNow()
            if preparation.wasCreated {
                statusMessage = "已创建今日文件夹。"
            }
            switch FinderFolderPresenter.open(
                preparation.folderURL,
                targetDisplayID: targetDisplayID
            ) {
            case .positioned, .openedNormally:
                break
            case .openedWithoutRequestedPosition:
                statusMessage = "已打开今日文件夹，但未能把访达窗口定位到点击的显示器。请检查 DayDrop 的“自动化 → 访达”权限。"
            case .failed:
                statusMessage = "无法在访达中打开今日文件夹。"
            }
        }
    }

    func canAddTodayFileToForNow(_ file: TodayFileItem) -> Bool {
        guard isForNowIntegrationReady, let downloadsURL, hasFolderAccess else { return false }
        return TodayFileLocationResolver().existingItemURL(
            for: file,
            in: downloadsURL
        ) != nil
    }

    func addTodayFileToForNow(_ file: TodayFileItem) {
        guard let downloadsURL, hasFolderAccess,
              let url = TodayFileLocationResolver().existingItemURL(
                  for: file,
                  in: downloadsURL
              )
        else {
            statusMessage = "该今日下载文件已移动、删除或被替换，无法添加到\(ForNowIntegrationContract.displayName)。"
            return
        }
        sendFileToForNow(url, displayName: file.name)
    }

    func revealTodayFile(_ file: TodayFileItem) {
        guard let downloadsURL, hasFolderAccess,
              let url = TodayFileLocationResolver().existingItemURL(
                  for: file,
                  in: downloadsURL
              )
        else {
            statusMessage = "该今日下载文件已移动、删除或被替换。"
            refreshTodayFilesNow()
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func showOnboarding() {
        onShowOnboarding?()
    }

    func showRecentActivity() {
        isShowingSettings = false
        isShowingRecentActivity = true
        libraryQueryScope = .files
        resetIndexedFileQuery()
        resetHistoryQuery()
    }

    func hideRecentActivity() {
        historySearchTask?.cancel()
        indexedFileSearchTask?.cancel()
        isShowingRecentActivity = false
    }

    func setLibraryQueryScope(_ scope: LibraryQueryScope) {
        guard libraryQueryScope != scope else { return }
        libraryQueryScope = scope
        switch scope {
        case .files: resetIndexedFileQuery()
        case .operations: resetHistoryQuery()
        }
    }

    func updateIndexedFileSearchText(_ value: String) {
        indexedFileFilter.searchText = value
        indexedFileQueryGeneration += 1
        indexedFileSearchTask?.cancel()
        indexedFileSearchTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled, let self else { return }
            await self.reloadIndexedFiles()
        }
    }

    func setIndexedFileCategory(_ category: HistoryFileCategory?) {
        guard indexedFileFilter.category != category else { return }
        indexedFileFilter.category = category
        resetIndexedFileQuery()
    }

    func setIndexedFilePresence(_ presence: DownloadFilePresenceFilter) {
        guard indexedFileFilter.presence != presence else { return }
        indexedFileFilter.presence = presence
        resetIndexedFileQuery()
    }

    func setIndexedFileModificationSortOrder(_ order: DownloadFileModificationSortOrder) {
        guard indexedFileFilter.modificationSortOrder != order else { return }
        indexedFileFilter.modificationSortOrder = order
        resetIndexedFileQuery()
    }

    func clearIndexedFileFilters() {
        indexedFileSearchTask?.cancel()
        let sortOrder = indexedFileFilter.modificationSortOrder
        indexedFileFilter = .current
        indexedFileFilter.modificationSortOrder = sortOrder
        resetIndexedFileQuery()
    }

    func loadMoreIndexedFiles() {
        guard indexedFileCursor != nil, !isLoadingIndexedFiles else { return }
        let generation = indexedFileQueryGeneration
        Task { await loadIndexedFilePage(replacing: false, generation: generation) }
    }

    func revealIndexedFile(_ file: IndexedDownloadFile) {
        guard let downloadsURL, hasFolderAccess else {
            statusMessage = "请先重新授权“下载”文件夹。"
            return
        }

        let resolver = IndexedDownloadFileLocationResolver()
        if let existingURL = resolver.existingItemURL(for: file, in: downloadsURL) {
            NSWorkspace.shared.activateFileViewerSelecting([existingURL])
            return
        }

        guard let candidate = resolver.recordedItemURL(for: file, in: downloadsURL) else {
            statusMessage = "索引路径不在当前授权的“下载”文件夹内。"
            return
        }

        var parent = candidate.deletingLastPathComponent()
        while parent.pathComponents.count >= downloadsURL.pathComponents.count {
            if FileSystemIdentity.directoryIdentifier(at: parent) != nil {
                NSWorkspace.shared.open(parent)
                statusMessage = "文件已移动或删除，已打开最后记录位置。"
                return
            }
            guard parent != downloadsURL else { break }
            parent.deleteLastPathComponent()
        }
        statusMessage = "文件及其最后记录位置已不存在。"
    }

    func canAddIndexedFileToForNow(_ file: IndexedDownloadFile) -> Bool {
        guard isForNowIntegrationReady, let downloadsURL, hasFolderAccess else { return false }
        return IndexedDownloadFileLocationResolver().existingItemURL(
            for: file,
            in: downloadsURL
        ) != nil
    }

    func addIndexedFileToForNow(_ file: IndexedDownloadFile) {
        guard let downloadsURL, hasFolderAccess,
              let url = IndexedDownloadFileLocationResolver().existingItemURL(
                  for: file,
                  in: downloadsURL
              )
        else {
            statusMessage = "该下载记录对应的文件已移动、删除或被替换，无法添加到\(ForNowIntegrationContract.displayName)。"
            return
        }
        sendFileToForNow(url, displayName: file.fileName)
    }

    func updateHistorySearchText(_ value: String) {
        historyFilter.searchText = value
        historyQueryGeneration += 1
        historySearchTask?.cancel()
        historySearchTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled, let self else { return }
            await self.reloadHistory()
        }
    }

    func setHistoryOutcome(_ outcome: HistoryOutcomeFilter) {
        guard historyFilter.outcome != outcome else { return }
        historyFilter.outcome = outcome
        resetHistoryQuery()
    }

    func setHistoryCategory(_ category: HistoryFileCategory?) {
        guard historyFilter.category != category else { return }
        historyFilter.category = category
        resetHistoryQuery()
    }

    func clearHistoryFilters() {
        historySearchTask?.cancel()
        historyFilter = .all
        resetHistoryQuery()
    }

    func loadMoreHistory() {
        guard historyCursor != nil, !isLoadingHistory else { return }
        let generation = historyQueryGeneration
        Task { await loadHistoryPage(replacing: false, generation: generation) }
    }

    func exportHistory(_ format: HistoryExportFormat) {
        guard let historyStore else {
            statusMessage = "整理历史存储不可用，无法导出。"
            return
        }

        let panel = NSSavePanel()
        panel.title = "导出整理记录"
        panel.nameFieldStringValue = "DayDrop-整理记录-\(ArchiveDay(date: currentDate()).encoded).\(format.fileExtension)"
        panel.prompt = "导出"
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.allowedContentTypes = format == .csv ? [.commaSeparatedText] : [.json]
        guard panel.runModal() == .OK, let destinationURL = panel.url else { return }

        let filter = historyFilter
        Task {
            do {
                let count = try await historyStore.export(
                    filter: filter,
                    to: destinationURL,
                    format: format
                )
                statusMessage = "已导出 \(count) 条整理记录。"
                NSWorkspace.shared.activateFileViewerSelecting([destinationURL])
            } catch {
                statusMessage = "导出整理记录失败：\(error.localizedDescription)"
            }
        }
    }

    func revealHistoryRecord(_ record: OperationRecord) {
        guard let downloadsURL, hasFolderAccess else {
            statusMessage = "请先授权“下载”文件夹。"
            return
        }
        guard let resolution = HistoryRecordLocationResolver().resolve(
            record: record,
            in: downloadsURL
        ) else {
            statusMessage = "记录中的文件和所在文件夹已不存在，或路径不在当前授权的“下载”文件夹内。"
            return
        }

        switch resolution {
        case .revealItem(let url):
            NSWorkspace.shared.activateFileViewerSelecting([url])
        case .openRecordedDirectory(let url):
            NSWorkspace.shared.open(url)
            statusMessage = "记录中的文件可能已移动或删除，已打开其记录位置。"
        }
    }

    func canAddHistoryRecordToForNow(_ record: OperationRecord) -> Bool {
        guard isForNowIntegrationReady, let downloadsURL, hasFolderAccess else { return false }
        return HistoryRecordLocationResolver().existingItemURL(
            record: record,
            in: downloadsURL
        ) != nil
    }

    func addHistoryRecordToForNow(_ record: OperationRecord) {
        guard let downloadsURL, hasFolderAccess,
              let url = HistoryRecordLocationResolver().existingItemURL(
                  record: record,
                  in: downloadsURL
              )
        else {
            statusMessage = "该整理记录对应的文件已移动或删除，无法添加到\(ForNowIntegrationContract.displayName)。"
            return
        }
        sendFileToForNow(url, displayName: record.fileName)
    }

    private func sendFileToForNow(_ url: URL, displayName: String) {
        refreshForNowIntegrationStatus()
        guard case .ready(let applicationURL) = forNowIntegrationAvailability else {
            statusMessage = "未检测到兼容的\(ForNowIntegrationContract.displayName)，请先安装或更新\(ForNowIntegrationContract.displayName)。"
            return
        }
        guard let fileURL = ForNowIntegrationContract.normalizedFileURLs([url]).first,
              FileSystemIdentity.itemIdentifier(at: fileURL) != nil
        else {
            statusMessage = "文件已不存在或当前路径不可用，无法添加到\(ForNowIntegrationContract.displayName)。"
            return
        }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        configuration.allowsRunningApplicationSubstitution = false
        statusMessage = "正在将“\(displayName)”添加到\(ForNowIntegrationContract.displayName)…"
        NSWorkspace.shared.open(
            [fileURL],
            withApplicationAt: applicationURL,
            configuration: configuration
        ) { [weak self] _, error in
            Task { @MainActor in
                if let error {
                    self?.statusMessage = "无法添加到\(ForNowIntegrationContract.displayName)：\(error.localizedDescription)"
                } else {
                    self?.statusMessage = "已将“\(displayName)”发送到\(ForNowIntegrationContract.displayName)。"
                }
            }
        }
    }

    func showSettings() {
        isShowingRecentActivity = false
        isShowingSettings = true
    }

    func hideSettings() {
        isShowingSettings = false
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            try loginItemService.setEnabled(enabled)
            switch loginItemService.state {
            case .enabled:
                launchAtLogin = true
                statusMessage = "已开启登录时自动启动。"
            case .requiresApproval:
                launchAtLogin = true
                statusMessage = "请在“系统设置 › 通用 › 登录项”中批准 DayDrop。"
            case .disabled:
                launchAtLogin = false
                statusMessage = "已关闭登录时自动启动。"
            case .unavailable:
                launchAtLogin = false
                statusMessage = "当前构建无法配置登录启动；请使用已签名并安装的应用重试。"
            }
        } catch {
            launchAtLogin = loginItemService.state == .enabled || loginItemService.state == .requiresApproval
            statusMessage = "登录启动设置失败：\(error.localizedDescription)"
        }
    }

    func setDelayedOrganizationEnabled(_ enabled: Bool) {
        guard delayedOrganizationEnabled != enabled else { return }
        delayedOrganizationEnabled = enabled
        defaults.set(enabled, forKey: DefaultsKey.delayedOrganizationEnabled)
        automaticOrganizationGeneration += 1

        // Re-evaluate automatic work under the new setting without retaining
        // one descriptor and a one-second retry for every file held until tomorrow.
        for identity in Array(pendingCandidates.keys)
        where pendingCandidates[identity]?.origin == .runtimeDownload {
            removePendingCandidate(identity)
        }
        scheduleRetryIfNeeded()
        statusMessage = enabled
            ? "已开启延迟整理：当天下载留在原处，次日整理昨日及更早的文件。"
            : "已关闭延迟整理，恢复自动整理新下载的文件。"

        guard !isPaused, onboardingCompleted else { return }
        Task { await scanAndProcessCandidates(discoverAutomaticFiles: true) }
    }

    func setOrganizeExtractedFoldersEnabled(_ enabled: Bool) {
        guard organizeExtractedFoldersEnabled != enabled else { return }
        organizeExtractedFoldersEnabled = enabled
        defaults.set(enabled, forKey: DefaultsKey.organizeExtractedFolders)
        automaticOrganizationGeneration += 1
        if !enabled {
            for identity in Array(pendingCandidates.keys) where pendingCandidates[identity]?.extractedFolder != nil {
                removePendingCandidate(identity)
            }
        }
        scheduleRetryIfNeeded()
        statusMessage = enabled
            ? "已开启解压文件夹整理：核对 ZIP、RAR 或 7z 内容并等待稳定后，整体归档。"
            : "已关闭解压文件夹整理。"
        guard !isPaused, onboardingCompleted else { return }
        Task { await scanAndProcessCandidates(discoverAutomaticFiles: true) }
    }

    func setNotificationsEnabled(_ enabled: Bool) {
        if !enabled {
            notificationsEnabled = false
            defaults.set(false, forKey: DefaultsKey.notificationsEnabled)
            statusMessage = "已关闭整理完成通知。"
            return
        }

        Task {
            do {
                let granted = try await notificationService.requestAuthorization()
                notificationsEnabled = granted
                defaults.set(granted, forKey: DefaultsKey.notificationsEnabled)
                statusMessage = granted
                    ? "已开启整理完成通知。"
                    : "通知权限未获批准。"
            } catch {
                notificationsEnabled = false
                defaults.set(false, forKey: DefaultsKey.notificationsEnabled)
                statusMessage = "通知设置失败：\(error.localizedDescription)"
            }
        }
    }

    func completeOnboarding(organizeExisting: Bool, launchAtLogin: Bool) {
        guard metadataStore != nil, historyStore != nil else {
            statusMessage = "本地记录存储不可用，暂时无法完成设置。"
            return
        }
        guard hasFolderAccess else {
            statusMessage = "请先授权“下载”文件夹。"
            return
        }

        defaults.set(true, forKey: DefaultsKey.onboardingCompleted)
        setLaunchAtLogin(launchAtLogin)
        captureCurrentFilesAsBaseline()
        if !isPaused {
            startRootMonitor()
            Task {
                await migrateManagedFolders()
                await processDelayedDownloadsIfNeeded()
            }
        }
        if organizeExisting {
            organizeExistingFiles()
        }
        onOnboardingCompleted?()
    }

    func refreshTodayFilesNow() {
        guard let downloadsURL, hasFolderAccess else {
            todayFiles = []
            stopTodayMonitor()
            return
        }

        let today = ArchiveDay(date: currentDate())
        let todayRoute = ArchivePathRouter().route(for: today, relativeTo: today)
        guard let todayFolder = managedFolderURL(
            relativePath: todayRoute.relativePath,
            rootURL: downloadsURL
        ) else {
            todayFiles = []
            stopTodayMonitor()
            statusMessage = "今日归档路径无效。"
            return
        }
        if (try? todayFolder.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true {
            todayFiles = []
            stopTodayMonitor()
            statusMessage = "今日归档路径是符号链接，DayDrop 不会访问该路径。"
            return
        }
        let keys: [URLResourceKey] = [
            .isRegularFileKey,
            .isDirectoryKey,
            .isSymbolicLinkKey,
            .isHiddenKey,
            .addedToDirectoryDateKey,
            .creationDateKey,
            .contentModificationDateKey
        ]

        let operationDates = Dictionary(
            recentOperations
                .filter(\.succeeded)
                .map { (URL(fileURLWithPath: $0.destinationPath).standardizedFileURL.path, $0.performedAt) },
            uniquingKeysWith: max
        )

        let urls = (try? fileManager.contentsOfDirectory(
            at: todayFolder,
            includingPropertiesForKeys: keys,
            options: [.skipsSubdirectoryDescendants]
        )) ?? []

        todayFiles = urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true || values.isDirectory == true,
                  values.isSymbolicLink != true,
                  values.isHidden != true,
                  !url.lastPathComponent.hasPrefix("."),
                  let fileSystemIdentity = FileSystemIdentity.itemIdentifier(at: url)
            else {
                return nil
            }

            let standardizedPath = url.standardizedFileURL.path
            let completedAt = operationDates[standardizedPath]
                ?? values.addedToDirectoryDate
                ?? values.contentModificationDate
                ?? values.creationDate
                ?? .distantPast
            return TodayFileItem(
                id: standardizedPath,
                name: url.lastPathComponent,
                completedAt: completedAt,
                fileSystemIdentity: fileSystemIdentity,
                isDirectory: values.isDirectory == true
            )
        }.sorted { lhs, rhs in
            if lhs.completedAt == rhs.completedAt {
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
            return lhs.completedAt > rhs.completedAt
        }

        armTodayMonitorIfPossible(at: todayFolder)
    }

    func quit() {
        stop()
        NSApp.terminate(nil)
    }

    private func restoreFolderAuthorization() {
        guard bookmarkStore.hasSavedBookmark else {
            revokeFolderAccess(message: nil, clearBookmark: false)
            return
        }

        do {
            try activateSavedFolderAuthorization()
        } catch {
            revokeFolderAccess(message: "“下载”文件夹授权已失效，请重新授权：\(error.localizedDescription)")
        }
    }

    private func activateSavedFolderAuthorization() throws {
        let newAccess = try bookmarkStore.beginAccessingDownloadsFolder(
            rebuildIfStale: true,
            requireSecurityScope: true
        )

        guard isStandardDownloadsFolder(newAccess.url) else {
            newAccess.stop()
            throw DayDropControllerError.authorizedFolderIsNotCurrentDownloads
        }

        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: newAccess.url.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else {
            newAccess.stop()
            throw DayDropControllerError.authorizedFolderUnavailable
        }

        _ = try fileManager.contentsOfDirectory(
            at: newAccess.url,
            includingPropertiesForKeys: nil,
            options: [.skipsSubdirectoryDescendants]
        )

        rootMonitor?.stop()
        rootMonitor = nil
        downloadsTreeMonitor?.stop()
        downloadsTreeMonitor = nil
        downloadsIndexDebounceTask?.cancel()
        stopTodayMonitor()
        folderAccess?.stop()
        folderAccess = newAccess
        downloadsURL = newAccess.url.standardizedFileURL
        hasFolderAccess = true
        folderDisplayName = displayPath(for: newAccess.url)
        stopAllFinalizationMonitors()
        pendingCandidates.removeAll()
        processingIdentities.removeAll()
    }

    private func revokeFolderAccess(message: String?, clearBookmark: Bool = false) {
        rootMonitor?.stop()
        rootMonitor = nil
        downloadsTreeMonitor?.stop()
        downloadsTreeMonitor = nil
        downloadsIndexDebounceTask?.cancel()
        stopTodayMonitor()
        folderAccess?.stop()
        folderAccess = nil
        downloadsURL = nil
        hasFolderAccess = false
        todayFiles = []
        baselineIdentities = []
        stopAllFinalizationMonitors()
        pendingCandidates = [:]
        retryTask?.cancel()
        if clearBookmark {
            bookmarkStore.clearBookmark()
        }
        if let message {
            statusMessage = message
        }
    }

    private func isStandardDownloadsFolder(_ selectedURL: URL) -> Bool {
        guard let expectedURL = fileManager.urls(
            for: .downloadsDirectory,
            in: .userDomainMask
        ).first else {
            return false
        }
        return selectedURL.standardizedFileURL.resolvingSymlinksInPath()
            == expectedURL.standardizedFileURL.resolvingSymlinksInPath()
    }

    private func displayPath(for url: URL) -> String {
        let homePath = fileManager.homeDirectoryForCurrentUser.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(homePath) else { return path }
        return "~" + String(path.dropFirst(homePath.count))
    }

    private func managedFolderURL(relativePath: String, rootURL: URL) -> URL? {
        guard ManagedDayFolder.isValidRelativePath(relativePath) else { return nil }
        return relativePath.split(separator: "/").reduce(rootURL) { partial, component in
            partial.appendingPathComponent(String(component), isDirectory: true)
        }.standardizedFileURL
    }

    /// Loads the record for a day, dropping it first when its directory is gone.
    /// If the record cannot be dropped it is returned, so the caller still refuses
    /// to overwrite it.
    private func currentManagedFolder(
        for day: ArchiveDay,
        in rootURL: URL,
        metadataStore: LocalMetadataStore
    ) async -> ManagedDayFolder? {
        guard let folder = await metadataStore.loadManagedFolders()
            .first(where: { $0.id == day.encoded })
        else { return nil }
        // A running migration works from its own copy of the records.
        guard !migrationInProgress,
              let folderURL = managedFolderURL(relativePath: folder.relativePath, rootURL: rootURL),
              ManagedFolderRecordPolicy.isStale(
                  folder,
                  recordedPath: ManagedFolderRecordPolicy.pathState(at: folderURL)
              )
        else { return folder }
        do {
            try await metadataStore.removeManagedFolder(id: folder.id)
            return nil
        } catch {
            return folder
        }
    }

    private func captureCurrentFilesAsBaseline() {
        guard let downloadsURL else {
            baselineIdentities = []
            return
        }
        do {
            baselineIdentities = Set(
                try scanner.topLevelSnapshots(in: downloadsURL)
                    .filter { !scanner.isUnfinishedDownload($0) }
                    .map(\.identity)
            )
        } catch {
            revokeFolderAccess(message: "无法读取“下载”文件夹：\(error.localizedDescription)")
        }
    }

    private func startRootMonitor() {
        guard !isPaused, onboardingCompleted, hasFolderAccess, let downloadsURL else { return }
        if rootMonitor?.isRunning == true { return }

        let monitor = DirectoryEventMonitor(directoryURL: downloadsURL)
        do {
            try monitor.start { [weak self] event in
                Task { @MainActor in
                    self?.handleRootEvent(event)
                }
            }
            rootMonitor = monitor
        } catch {
            statusMessage = "无法监控“下载”文件夹：\(error.localizedDescription)"
        }
    }

    private func startDownloadsTreeMonitor() {
        guard hasFolderAccess, let downloadsURL else { return }
        if downloadsTreeMonitor?.isRunning == true { return }

        let monitor = DownloadsTreeEventMonitor(rootURL: downloadsURL)
        do {
            try monitor.start { [weak self] event in
                Task { @MainActor in
                    self?.handleDownloadsTreeEvent(event)
                }
            }
            downloadsTreeMonitor = monitor
        } catch {
            downloadsIndexErrorMessage = error.localizedDescription
        }
    }

    private func handleDownloadsTreeEvent(_ event: DownloadsTreeChangeEvent) {
        guard hasFolderAccess else { return }
        let uptime = ProcessInfo.processInfo.systemUptime
        for identity in Array(pendingCandidates.keys) {
            guard var candidate = pendingCandidates[identity], candidate.extractedFolder != nil else { continue }
            let folderPath = candidate.snapshot.url.standardizedFileURL.path
            if event.requiresFullScan || event.paths.contains(where: {
                $0 == folderPath || $0.hasPrefix(folderPath + "/")
            }) {
                candidate.folderFinalization?.recordActivity(at: uptime)
                pendingCandidates[identity] = candidate
            }
        }
        downloadsIndexDebounceTask?.cancel()
        downloadsIndexDebounceTask = Task { [weak self] in
            // FSEvents may coalesce a burst of file and parent-directory events.
            // A slightly longer debounce avoids scanning once per copy/write phase.
            try? await Task.sleep(nanoseconds: event.requiresFullScan ? 100_000_000 : 450_000_000)
            guard !Task.isCancelled, let self else { return }
            await self.reconcileDownloadsIndex()
            if self.organizeExtractedFoldersEnabled, !self.isPaused {
                await self.scanAndProcessCandidates(discoverAutomaticFiles: true)
            }
        }
    }

    private func identifyExtractedFolders(
        _ snapshots: [TopLevelFileSnapshot],
        in rootURL: URL
    ) async -> ExtractionRecognition {
        guard organizeExtractedFoldersEnabled,
              snapshots.contains(where: ExtractedFolderRecognizer.isCandidateFolder)
        else { return .empty }
        var archiveURLs = snapshots.filter {
            scanner.isEligible($0) && ArchiveManifestReader.supportedExtensions.contains($0.url.pathExtension.lowercased())
        }.map(\.url)
        if let downloadsIndexStore {
            var filter = DownloadFileFilter.current
            filter.category = .archive
            if let page = try? await downloadsIndexStore.page(filter: filter, limit: 500) {
                let resolver = IndexedDownloadFileLocationResolver(fileManager: fileManager)
                archiveURLs += page.records.compactMap { resolver.existingItemURL(for: $0, in: rootURL) }
            }
        }
        let managedFolders = await metadataStore?.loadManagedFolders() ?? []
        let matches = await extractedFolderRecognizer.scan(
            folders: snapshots, archiveURLs: archiveURLs, managedFolders: managedFolders, in: rootURL
        )
        guard hasFolderAccess, downloadsURL == rootURL, organizeExtractedFoldersEnabled else { return .empty }
        return matches
    }

    private func reconcileDownloadsIndex() async {
        guard let downloadsIndexStore, let downloadsURL, hasFolderAccess else { return }
        if isReconcilingDownloadsIndex {
            downloadsIndexScanRequested = true
            return
        }

        isReconcilingDownloadsIndex = true
        defer {
            isReconcilingDownloadsIndex = false
            if downloadsIndexScanRequested {
                downloadsIndexScanRequested = false
                Task { await reconcileDownloadsIndex() }
            }
        }

        do {
            let scanRoot = downloadsURL
            let scan = try await Task.detached(priority: .utility) {
                try DownloadsFileScanner().scan(in: scanRoot)
            }.value
            guard hasFolderAccess, self.downloadsURL == scanRoot else { return }
            let summary = try await downloadsIndexStore.reconcile(
                scan.snapshots,
                unscannedPaths: scan.unscannedPaths
            )
            indexedFileCount = summary.indexedFileCount
            downloadsIndexErrorMessage = nil
            downloadsIndexWarningMessage = scan.unscannedPaths.isEmpty
                ? nil
                : "有 \(scan.unscannedPaths.count) 个项目无法读取，其索引信息可能不是最新的。"
            if isShowingRecentActivity, libraryQueryScope == .files {
                await reloadIndexedFiles()
            }
        } catch {
            downloadsIndexErrorMessage = error.localizedDescription
        }
    }

    private func handleRootEvent(_ event: DirectoryChangeEvent) {
        guard !isPaused else { return }
        rootDebounceTask?.cancel()
        rootDebounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, let self else { return }

            if event.requiresRearm {
                do {
                    try self.rootMonitor?.rearm()
                } catch {
                    self.revokeFolderAccess(
                        message: "文件夹监听已中断，请重新授权：\(error.localizedDescription)"
                    )
                    return
                }
            }
            await self.scanAndProcessCandidates(discoverAutomaticFiles: true)
            self.refreshTodayFilesNow()
        }
    }

    private func scanAndProcessCandidates(discoverAutomaticFiles: Bool) async {
        guard let metadataStore, historyStore != nil, let downloadsURL, hasFolderAccess else {
            return
        }
        if scanInProgress {
            scanRequested = true
            return
        }

        scanInProgress = true
        defer {
            scanInProgress = false
            scheduleRetryIfNeeded()
            if scanRequested {
                scanRequested = false
                Task {
                    await scanAndProcessCandidates(discoverAutomaticFiles: !isPaused)
                }
            }
        }

        let snapshots: [TopLevelFileSnapshot]
        do {
            snapshots = try scanner.topLevelSnapshots(in: downloadsURL)
        } catch {
            revokeFolderAccess(
                message: "无法扫描“下载”文件夹，请重新授权：\(error.localizedDescription)"
            )
            return
        }

        let extractedFolders = await identifyExtractedFolders(snapshots, in: downloadsURL).matchedFolders
        guard hasFolderAccess, self.downloadsURL == downloadsURL else { return }

        var snapshotsByIdentity = Dictionary(
            snapshots.map { ($0.identity, $0) },
            uniquingKeysWith: { _, latest in latest }
        )

        for (identity, candidate) in pendingCandidates
        where candidate.organizationScope.maximumSourceDepth > 1
            && snapshotsByIdentity[identity] == nil {
            guard let snapshot = scanner.snapshot(at: candidate.snapshot.url),
                  snapshot.identity == identity,
                  scanner.isSupportedSourceURL(
                    snapshot.url,
                    in: downloadsURL,
                    maximumDepth: candidate.organizationScope.maximumSourceDepth
                  )
            else {
                continue
            }
            snapshotsByIdentity[identity] = snapshot
        }

        for identity in pendingCandidates.keys where snapshotsByIdentity[identity] == nil {
            removePendingCandidate(identity)
            processingIdentities.remove(identity)
        }

        for identity in Array(pendingCandidates.keys) {
            guard let candidate = pendingCandidates[identity],
                  candidate.extractedFolder == nil,
                  candidate.finalizationMonitor?.isRunning != true,
                  currentDate() >= candidate.nextMoveAttempt,
                  monitoredIdentities.contains(identity)
                    || monitoredIdentities.count < Self.maximumActiveMonitors,
                  let snapshot = snapshotsByIdentity[identity]
            else {
                continue
            }

            let origin = candidate.origin
            let organizationScope = candidate.organizationScope
            let failureCount = candidate.failureCount
            let nextMoveAttempt = candidate.nextMoveAttempt
            let lastRecordedError = candidate.lastRecordedError
            removePendingCandidate(identity)
            if enqueuePendingCandidate(
                snapshot,
                origin: origin,
                organizationScope: organizationScope
            ) {
                pendingCandidates[identity]?.failureCount = failureCount
                pendingCandidates[identity]?.nextMoveAttempt = nextMoveAttempt
                pendingCandidates[identity]?.lastRecordedError = lastRecordedError
            }
        }

        if discoverAutomaticFiles && !isPaused && onboardingCompleted {
            let policy = AutomaticOrganizationPolicy(delayed: delayedOrganizationEnabled)
            let discoveryDate = currentDate()
            for snapshot in snapshots where scanner.isEligible(snapshot) || extractedFolders[snapshot.identity] != nil {
                guard policy.sourceDay(
                        for: snapshot,
                        isBaseline: baselineIdentities.contains(snapshot.identity),
                        at: discoveryDate
                      ) != nil,
                      pendingCandidates[snapshot.identity] == nil
                else { continue }
                _ = enqueuePendingCandidate(snapshot, origin: .runtimeDownload, extractedFolder: extractedFolders[snapshot.identity])
            }
        }

        var succeededCount = 0
        var failedCount = 0
        var persistenceFailed = false
        var unmanagedDestinationCount = 0

        candidateLoop: for identity in Array(pendingCandidates.keys) {
            guard !blockingFailureRequiresRestart else { break }
            guard !processingIdentities.contains(identity),
                  let latestSnapshot = snapshotsByIdentity[identity],
                  var candidate = pendingCandidates[identity]
            else { continue }

            if candidate.extractedFolder != nil {
                guard let evidence = extractedFolders[identity] else {
                    removePendingCandidate(identity)
                    continue
                }
                candidate.extractedFolder = evidence
            } else if !scanner.isEligible(latestSnapshot) {
                continue
            }

            if candidate.origin == .runtimeDownload {
                guard !isPaused, onboardingCompleted else { continue }
                guard AutomaticOrganizationPolicy(delayed: delayedOrganizationEnabled)
                    .sourceDay(for: latestSnapshot, isBaseline: false, at: currentDate()) != nil
                else {
                    removePendingCandidate(identity)
                    continue
                }
            }

            candidate.snapshot = latestSnapshot
            let observationUptime = ProcessInfo.processInfo.systemUptime
            let isStable: Bool
            if let evidence = candidate.extractedFolder {
                isStable = candidate.folderFinalization?.observe(evidence.tree, at: observationUptime) == true
            } else {
                guard let size = latestSnapshot.size else { continue }
                isStable = candidate.finalization.observe(
                    size: size, modificationDate: latestSnapshot.modificationDate, atUptime: observationUptime
                ) == .quiet
            }
            pendingCandidates[identity] = candidate
            guard isStable,
                  candidate.hasBeenQuiet(at: observationUptime),
                  currentDate() >= candidate.nextMoveAttempt,
                  candidate.extractedFolder != nil || scanner.canAcquireExclusiveAdvisoryLock(on: latestSnapshot.url)
            else { continue }

            let processingDate = currentDate()
            let processingToday = ArchiveDay(date: processingDate)
            let sourceDay: ArchiveDay
            switch candidate.origin {
            case .runtimeDownload:
                guard let day = AutomaticOrganizationPolicy(delayed: delayedOrganizationEnabled)
                    .sourceDay(for: latestSnapshot, isBaseline: false, at: processingDate)
                else { continue }
                sourceDay = day
            case .manualExistingFile:
                guard let resolvedDay = ExistingFileDateResolver().archiveDay(
                    creationDate: latestSnapshot.creationDate,
                    modificationDate: latestSnapshot.modificationDate
                ) else {
                    let record = OperationRecord(
                        fileName: latestSnapshot.fileName,
                        sourcePath: latestSnapshot.url.path,
                        destinationPath: latestSnapshot.url.path,
                        succeeded: false,
                        errorMessage: "无法读取文件创建日期或修改日期。",
                        trigger: historyTrigger(for: candidate)
                    )
                    persistenceFailed = !(await persistOperation(record)) || persistenceFailed
                    removePendingCandidate(identity)
                    failedCount += 1
                    continue
                }
                sourceDay = resolvedDay
            }

            let organizationGeneration = automaticOrganizationGeneration
            processingIdentities.insert(identity)
            let preparation = await archiveEngine.prepareTargetFolder(
                for: sourceDay,
                relativeTo: processingToday,
                in: downloadsURL
            )
            if candidate.origin == .runtimeDownload,
               isPaused || organizationGeneration != automaticOrganizationGeneration {
                _ = await archiveEngine.discardPreparedTargetFolderIfEmpty(
                    preparation,
                    in: downloadsURL
                )
                processingIdentities.remove(identity)
                continue
            }

            var ownershipError: String?
            var targetIsManaged = false
            if preparation.succeeded,
               let preparedIdentity = preparation.directoryIdentity {
                let existingManagedFolder = await currentManagedFolder(
                    for: sourceDay,
                    in: downloadsURL,
                    metadataStore: metadataStore
                )

                switch ArchiveTargetOwnershipPolicy.evaluate(
                    preparation: preparation,
                    existingFolder: existingManagedFolder,
                    dateIdentifier: sourceDay.encoded
                ) {
                case .manage:
                    targetIsManaged = true
                case .repairMarkerAndManage:
                    do {
                        try DayDropDirectoryOwnershipMarker.mark(
                            preparation.folderURL,
                            dateIdentifier: sourceDay.encoded
                        )
                        targetIsManaged = true
                    } catch {
                        ownershipError = "无法写入日期目录所有权标记：\(error.localizedDescription)"
                    }
                case .claimAndManage:
                    let folder = ManagedDayFolder(
                        dateIdentifier: sourceDay.encoded,
                        relativePath: preparation.relativeFolderPath,
                        directoryIdentity: preparedIdentity
                    )
                    guard await persistManagedFolder(folder) else {
                        _ = await archiveEngine.discardPreparedTargetFolderIfEmpty(
                            preparation,
                            in: downloadsURL
                        )
                        persistenceFailed = true
                        processingIdentities.remove(identity)
                        break candidateLoop
                    }
                    targetIsManaged = true
                case .leaveUnmanaged:
                    break
                case .reject(let message):
                    ownershipError = message
                    if preparation.wasCreated {
                        _ = await archiveEngine.discardPreparedTargetFolderIfEmpty(
                            preparation,
                            in: downloadsURL
                        )
                    }
                }
            } else {
                ownershipError = preparation.errorMessage ?? "无法准备目标日期目录。"
            }

            if candidate.origin == .runtimeDownload,
               isPaused || organizationGeneration != automaticOrganizationGeneration {
                processingIdentities.remove(identity)
                continue
            }

            guard let currentCandidate = pendingCandidates[identity],
                  currentCandidate.hasBeenQuiet(),
                  let revalidatedSnapshot = scanner.snapshot(at: latestSnapshot.url),
                  revalidatedSnapshot.identity == latestSnapshot.identity,
                  revalidatedSnapshot.size == latestSnapshot.size,
                  revalidatedSnapshot.modificationDate == latestSnapshot.modificationDate
            else {
                processingIdentities.remove(identity)
                continue
            }
            candidate = currentCandidate

            if candidate.origin == .runtimeDownload,
               AutomaticOrganizationPolicy(delayed: delayedOrganizationEnabled)
                .sourceDay(for: revalidatedSnapshot, isBaseline: false, at: currentDate()) != sourceDay {
                processingIdentities.remove(identity)
                continue
            }

            let result: ArchiveFileMoveResult
            if let ownershipError {
                result = ArchiveFileMoveResult(
                    sourceURL: latestSnapshot.url,
                    destinationURL: preparation.folderURL.appendingPathComponent(
                        latestSnapshot.fileName,
                        isDirectory: false
                    ),
                    sourceDay: sourceDay,
                    relativeFolderPath: preparation.relativeFolderPath,
                    succeeded: false,
                    errorMessage: ownershipError
                )
            } else if let evidence = candidate.extractedFolder {
                result = await archiveEngine.moveExtractedFolder(
                    evidence, sourceDay: sourceDay, relativeTo: processingToday, in: downloadsURL,
                    expectedTargetDirectoryIdentity: preparation.directoryIdentity
                )
            } else {
                result = await archiveEngine.moveFile(
                    at: latestSnapshot.url,
                    sourceDay: sourceDay,
                    relativeTo: processingToday,
                    in: downloadsURL,
                    expectedSourceIdentity: latestSnapshot.identity,
                    expectedTargetDirectoryIdentity: preparation.directoryIdentity
                )
            }
            processingIdentities.remove(identity)

            let record = OperationRecord(
                fileName: latestSnapshot.fileName,
                sourcePath: result.sourceURL.path,
                destinationPath: result.destinationURL.path,
                succeeded: result.succeeded,
                errorMessage: result.errorMessage,
                fileCategory: candidate.extractedFolder == nil ? nil : .other,
                trigger: historyTrigger(for: candidate)
            )

            var shouldRecord = true
            if result.succeeded {
                removePendingCandidate(identity)
                baselineIdentities.insert(identity)
                succeededCount += 1
                if !targetIsManaged {
                    unmanagedDestinationCount += 1
                }
            } else {
                // A setting change or pause may have cleared this candidate
                // while the archive actor was moving it. Do not resurrect it.
                if candidate.origin == .manualExistingFile
                    || (!isPaused && organizationGeneration == automaticOrganizationGeneration) {
                    var retryCandidate = pendingCandidates[identity] ?? candidate
                    retryCandidate.failureCount += 1
                    retryCandidate.nextMoveAttempt = currentDate().addingTimeInterval(
                        MoveRetryPolicy.backoff(afterFailures: retryCandidate.failureCount)
                    )
                    shouldRecord = MoveRetryPolicy.shouldRecord(
                        error: result.errorMessage,
                        previouslyRecorded: retryCandidate.lastRecordedError
                    )
                    retryCandidate.lastRecordedError = result.errorMessage ?? ""
                    // Free the descriptor while waiting; the next attempt starts a
                    // new monitor and observes a full quiet window again.
                    retryCandidate.finalizationMonitor?.stop()
                    retryCandidate.finalizationMonitor = nil
                    monitoredIdentities.remove(identity)
                    pendingCandidates[identity] = retryCandidate
                }
                if shouldRecord { failedCount += 1 }
            }
            if shouldRecord {
                persistenceFailed = !(await persistOperation(record)) || persistenceFailed
            }
        }

        if succeededCount > 0 || failedCount > 0 {
            if !persistenceFailed {
                statusMessage = batchStatus(succeeded: succeededCount, failed: failedCount)
                if unmanagedDestinationCount > 0 {
                    statusMessage? += " \(unmanagedDestinationCount) 个文件进入了已有日期目录；该目录不会自动迁移。"
                }
            }
            refreshTodayFilesNow()
            if notificationsEnabled, succeededCount > 0, !persistenceFailed {
                _ = try? await notificationService.sendBatchNotification(
                    succeededCount: succeededCount,
                    failedCount: failedCount
                )
            }
        }
    }

    private func scheduleRetryIfNeeded() {
        retryTask?.cancel()
        guard !pendingCandidates.isEmpty else {
            retryTask = nil
            return
        }

        // Poll once per second while anything can make progress. If every candidate
        // is backing off, sleep until the first one is due.
        let now = currentDate()
        let nextAttempt = pendingCandidates.values.map(\.nextMoveAttempt).min() ?? now
        let delay = min(max(nextAttempt.timeIntervalSince(now), 1), MoveRetryPolicy.maximumBackoff)
        retryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            await self.scanAndProcessCandidates(discoverAutomaticFiles: !self.isPaused)
        }
    }

    @discardableResult
    private func enqueuePendingCandidate(
        _ snapshot: TopLevelFileSnapshot,
        origin: CandidateOrigin,
        organizationScope: ExistingFileOrganizationScope = .topLevel,
        extractedFolder: ExtractedFolderEvidence? = nil
    ) -> Bool {
        let observedUptime = ProcessInfo.processInfo.systemUptime
        if let extractedFolder {
            guard organizeExtractedFoldersEnabled, extractedFolder.folderIdentity == snapshot.identity else { return false }
            pendingCandidates[snapshot.identity] = PendingCandidate(
                snapshot: snapshot,
                finalization: FileFinalizationTracker(size: nil, modificationDate: nil, observedUptime: observedUptime, quietInterval: Self.finalizationQuietInterval),
                finalizationMonitor: nil,
                origin: origin,
                extractedFolder: extractedFolder,
                folderFinalization: ExtractedFolderFinalization(tree: extractedFolder.tree, lastActivityUptime: observedUptime),
                organizationScope: organizationScope
            )
            return true
        }
        var monitor: FileFinalizationMonitor?
        if monitoredIdentities.count < Self.maximumActiveMonitors {
            monitor = FileFinalizationMonitor(fileURL: snapshot.url)
        }
        do {
            try monitor?.start(observedUptime: observedUptime) { [weak self] event in
                Task { @MainActor in
                    self?.handleFinalizationEvent(
                        event,
                        identity: snapshot.identity
                    )
                }
            }
        } catch {
            statusMessage = "无法确认“\(snapshot.fileName)”已最终落盘，未移动该文件。"
            return false
        }

        if monitor != nil { monitoredIdentities.insert(snapshot.identity) }
        pendingCandidates[snapshot.identity] = PendingCandidate(
            snapshot: snapshot,
            finalization: FileFinalizationTracker(
                size: snapshot.size,
                modificationDate: snapshot.modificationDate,
                observedUptime: observedUptime,
                quietInterval: Self.finalizationQuietInterval
            ),
            finalizationMonitor: monitor,
            origin: origin,
            organizationScope: organizationScope
        )
        return true
    }

    private func handleFinalizationEvent(
        _ event: FileFinalizationEvent,
        identity: String
    ) {
        guard var candidate = pendingCandidates[identity] else { return }
        candidate.finalization.recordFilesystemActivity(
            atUptime: event.observedUptime
        )
        pendingCandidates[identity] = candidate

        if event.invalidatesMonitor {
            Task {
                await scanAndProcessCandidates(discoverAutomaticFiles: !isPaused)
            }
        }
    }

    private func removePendingCandidate(_ identity: String) {
        pendingCandidates.removeValue(forKey: identity)?.finalizationMonitor?.stop()
        monitoredIdentities.remove(identity)
    }

    private func stopAllFinalizationMonitors() {
        for candidate in pendingCandidates.values {
            candidate.finalizationMonitor?.stop()
        }
        monitoredIdentities.removeAll()
    }

    private func persistOperation(_ record: OperationRecord) async -> Bool {
        guard let historyStore else { return false }
        do {
            try await historyStore.append(record)
            try await refreshRecentOperations()
            return true
        } catch {
            pauseAfterBlockingFailure(
                "无法保存整理记录，自动整理已暂停：\(error.localizedDescription)"
            )
            return false
        }
    }

    private func historyTrigger(for candidate: PendingCandidate) -> HistoryOperationTrigger {
        switch candidate.origin {
        case .runtimeDownload:
            return .automaticDownload
        case .manualExistingFile:
            return candidate.organizationScope == .includingImmediateSubfolders
                ? .manualDeep
                : .manualTopLevel
        }
    }

    private func refreshRecentOperations() async throws {
        guard let historyStore else { return }
        let page = try await historyStore.page(limit: 100)
        recentOperations = page.records
        totalOperationCount = page.totalCount
        if isShowingRecentActivity {
            await reloadHistory()
        }
    }

    private func resetHistoryQuery() {
        historySearchTask?.cancel()
        Task { await reloadHistory() }
    }

    private func resetIndexedFileQuery() {
        indexedFileSearchTask?.cancel()
        Task { await reloadIndexedFiles() }
    }

    private func reloadIndexedFiles() async {
        indexedFileQueryGeneration += 1
        let generation = indexedFileQueryGeneration
        indexedFileCursor = nil
        await loadIndexedFilePage(replacing: true, generation: generation)
    }

    private func loadIndexedFilePage(replacing: Bool, generation: Int) async {
        guard let downloadsIndexStore else {
            downloadsIndexErrorMessage = downloadsIndexErrorMessage ?? "下载文件索引不可用。"
            return
        }
        if !replacing, isLoadingIndexedFiles { return }
        isLoadingIndexedFiles = true
        defer {
            if generation == indexedFileQueryGeneration {
                isLoadingIndexedFiles = false
            }
        }

        do {
            let page = try await downloadsIndexStore.page(
                filter: indexedFileFilter,
                after: replacing ? nil : indexedFileCursor
            )
            guard generation == indexedFileQueryGeneration else { return }
            indexedFiles = replacing ? page.records : indexedFiles + page.records
            indexedFileCursor = page.nextCursor
            indexedFileQueryCount = page.totalCount
            if !indexedFileFilter.hasActiveFilters {
                indexedFileCount = page.totalCount
            }
            downloadsIndexErrorMessage = nil
        } catch {
            guard generation == indexedFileQueryGeneration else { return }
            downloadsIndexErrorMessage = error.localizedDescription
        }
    }

    private func reloadHistory() async {
        historyQueryGeneration += 1
        let generation = historyQueryGeneration
        historyCursor = nil
        await loadHistoryPage(replacing: true, generation: generation)
    }

    private func loadHistoryPage(replacing: Bool, generation: Int) async {
        guard let historyStore else { return }
        if !replacing, isLoadingHistory { return }
        isLoadingHistory = true
        historyErrorMessage = nil
        defer {
            if generation == historyQueryGeneration {
                isLoadingHistory = false
            }
        }

        do {
            let page = try await historyStore.page(
                filter: historyFilter,
                after: replacing ? nil : historyCursor
            )
            guard generation == historyQueryGeneration else { return }
            historyOperations = replacing ? page.records : historyOperations + page.records
            historyCursor = page.nextCursor
            historyTotalCount = page.totalCount
        } catch {
            guard generation == historyQueryGeneration else { return }
            historyErrorMessage = error.localizedDescription
        }
    }

    private func persistManagedFolder(_ folder: ManagedDayFolder) async -> Bool {
        guard let metadataStore else { return false }
        do {
            try await metadataStore.upsertManagedFolder(folder)
            return true
        } catch {
            pauseAfterBlockingFailure(
                "无法保存受管理目录信息，自动整理已暂停：\(error.localizedDescription)"
            )
            return false
        }
    }

    private func pauseAfterBlockingFailure(_ message: String) {
        blockingFailureRequiresRestart = true
        blockingFailureMessage = message
        isPaused = true
        defaults.set(true, forKey: DefaultsKey.paused)
        rootMonitor?.stop()
        rootMonitor = nil
        stopAllFinalizationMonitors()
        pendingCandidates.removeAll()
        processingIdentities.removeAll()
        retryTask?.cancel()
        migrationCancellationToken?.cancel()
        statusMessage = message
    }

    private func migrateManagedFolders() async {
        guard !migrationInProgress,
              !isPaused,
              let downloadsURL,
              let metadataStore,
              let historyStore
        else { return }

        migrationInProgress = true
        let cancellationToken = ArchiveMigrationCancellationToken()
        migrationCancellationToken = cancellationToken
        defer {
            if migrationCancellationToken === cancellationToken {
                migrationCancellationToken = nil
            }
            migrationInProgress = false
        }

        var folders = await metadataStore.loadManagedFolders()
        let legacyCandidates = LegacyArchiveFolderRecovery(fileManager: fileManager)
            .candidates(
                in: downloadsURL,
                operationRecords: await metadataStore.loadOperationRecords(),
                existingFolders: folders
            )
        for candidate in legacyCandidates {
            guard let sourceURL = managedFolderURL(
                relativePath: candidate.relativePath,
                rootURL: downloadsURL
            ),
                  FileSystemIdentity.directoryIdentifier(at: sourceURL)
                    == candidate.directoryIdentity
            else {
                continue
            }

            do {
                try DayDropDirectoryOwnershipMarker.mark(
                    sourceURL,
                    dateIdentifier: candidate.dateIdentifier
                )
                let recoveredFolder = ManagedDayFolder(
                    dateIdentifier: candidate.dateIdentifier,
                    relativePath: candidate.relativePath,
                    directoryIdentity: candidate.directoryIdentity
                )
                try await metadataStore.upsertManagedFolder(recoveredFolder)
                folders.append(recoveredFolder)
            } catch {
                pauseAfterBlockingFailure(
                    "无法升级旧版日期目录：\(error.localizedDescription)"
                )
                return
            }
        }
        let today = ArchiveDay(date: currentDate())
        var records: [OperationRecord] = []
        var succeededCount = 0
        var failedCount = 0
        var needsFollowUpPass = false

        let router = ArchivePathRouter()

        migrationLoop: for originalFolder in folders {
            guard !isPaused else { break }

            var folder = originalFolder
            if folder.directoryIdentity == nil {
                guard let sourceURL = managedFolderURL(
                    relativePath: folder.relativePath,
                    rootURL: downloadsURL
                ),
                      let sourceIdentity = FileSystemIdentity.directoryIdentifier(
                          at: sourceURL
                      )
                else {
                    pauseAfterBlockingFailure(
                        "旧版受管理目录缺少可验证身份，未执行迁移。"
                    )
                    break migrationLoop
                }

                folder = ManagedDayFolder(
                    dateIdentifier: folder.dateIdentifier,
                    relativePath: folder.relativePath,
                    directoryIdentity: sourceIdentity,
                    pendingRelativePath: folder.pendingRelativePath,
                    pendingDestinationIdentity: folder.pendingDestinationIdentity,
                    pendingDestinationExpectedAbsent: folder.pendingDestinationExpectedAbsent
                )
                do {
                    try await metadataStore.upsertManagedFolder(folder)
                } catch {
                    pauseAfterBlockingFailure(
                        "无法升级受管理目录身份：\(error.localizedDescription)"
                    )
                    break migrationLoop
                }
            }

            if let sourceURL = managedFolderURL(
                relativePath: folder.relativePath,
                rootURL: downloadsURL
            ),
               let currentSourceIdentity = FileSystemIdentity.directoryIdentifier(
                   at: sourceURL
               ) {
                if currentSourceIdentity != folder.directoryIdentity {
                    let ownershipDate = DayDropDirectoryOwnershipMarker
                        .managedDateIdentifier(at: sourceURL)
                    guard let persistedIdentity = folder.directoryIdentity,
                          ownershipDate == folder.dateIdentifier,
                          FileSystemIdentity.isLegacyIdentifier(
                              persistedIdentity,
                              compatibleWith: currentSourceIdentity
                          )
                    else {
                        pauseAfterBlockingFailure(
                            "受管理目录的文件系统身份已变化，未执行迁移。"
                        )
                        break migrationLoop
                    }

                    // A kernel-assigned st_dev value can change across reboot.
                    // The matching inode plus DayDrop ownership marker proves
                    // this is the same managed directory, so persist the stable
                    // volume-UUID identity before continuing.
                    folder = ManagedDayFolder(
                        dateIdentifier: folder.dateIdentifier,
                        relativePath: folder.relativePath,
                        directoryIdentity: currentSourceIdentity,
                        pendingRelativePath: folder.pendingRelativePath,
                        pendingDestinationIdentity: folder.pendingDestinationIdentity,
                        pendingDestinationExpectedAbsent: folder.pendingDestinationExpectedAbsent
                    )
                    do {
                        try await metadataStore.upsertManagedFolder(folder)
                    } catch {
                        pauseAfterBlockingFailure(
                            "无法升级受管理目录的持久身份：\(error.localizedDescription)"
                        )
                        break migrationLoop
                    }
                }
                let ownershipDate = DayDropDirectoryOwnershipMarker
                    .managedDateIdentifier(at: sourceURL)
                if ownershipDate == nil {
                    do {
                        try DayDropDirectoryOwnershipMarker.mark(
                            sourceURL,
                            dateIdentifier: folder.dateIdentifier
                        )
                    } catch {
                        pauseAfterBlockingFailure(
                            "无法写入受管理目录所有权标记：\(error.localizedDescription)"
                        )
                        break migrationLoop
                    }
                } else if ownershipDate != folder.dateIdentifier {
                    pauseAfterBlockingFailure(
                        "受管理目录的所有权标记已变化，未执行迁移。"
                    )
                    break migrationLoop
                }
            }

            // A restart can also occur after a migration intent was saved but
            // before it was finalized. Upgrade the recorded destination (or a
            // completed move that was expected to create the destination) with
            // the same inode + ownership proof used for the source directory.
            if let pendingPath = folder.pendingRelativePath,
               let pendingURL = managedFolderURL(
                   relativePath: pendingPath,
                   rootURL: downloadsURL
               ),
               let currentPendingIdentity = FileSystemIdentity.directoryIdentifier(
                   at: pendingURL
               ),
               DayDropDirectoryOwnershipMarker.managedDateIdentifier(at: pendingURL)
                    == folder.dateIdentifier {
                var upgradedDirectoryIdentity = folder.directoryIdentity
                var upgradedPendingIdentity = folder.pendingDestinationIdentity
                var identityWasUpgraded = false

                if let persistedPendingIdentity = folder.pendingDestinationIdentity,
                   persistedPendingIdentity != currentPendingIdentity,
                   FileSystemIdentity.isLegacyIdentifier(
                       persistedPendingIdentity,
                       compatibleWith: currentPendingIdentity
                   ) {
                    upgradedPendingIdentity = currentPendingIdentity
                    identityWasUpgraded = true
                } else if folder.pendingDestinationExpectedAbsent,
                          let persistedSourceIdentity = folder.directoryIdentity,
                          persistedSourceIdentity != currentPendingIdentity,
                          FileSystemIdentity.isLegacyIdentifier(
                              persistedSourceIdentity,
                              compatibleWith: currentPendingIdentity
                          ) {
                    // The source was renamed into the destination before the
                    // metadata finalization write. Its inode is unchanged.
                    upgradedDirectoryIdentity = currentPendingIdentity
                    identityWasUpgraded = true
                }

                if identityWasUpgraded {
                    folder = ManagedDayFolder(
                        dateIdentifier: folder.dateIdentifier,
                        relativePath: folder.relativePath,
                        directoryIdentity: upgradedDirectoryIdentity,
                        pendingRelativePath: folder.pendingRelativePath,
                        pendingDestinationIdentity: upgradedPendingIdentity,
                        pendingDestinationExpectedAbsent: folder.pendingDestinationExpectedAbsent
                    )
                    do {
                        try await metadataStore.upsertManagedFolder(folder)
                    } catch {
                        pauseAfterBlockingFailure(
                            "无法升级目录迁移意图的持久身份：\(error.localizedDescription)"
                        )
                        break migrationLoop
                    }
                }
            }

            let desiredPath: String
            if let sourceDay = ArchiveDay(encoded: folder.dateIdentifier) {
                desiredPath = router.route(for: sourceDay, relativeTo: today).relativePath
            } else {
                failedCount += 1
                records.append(OperationRecord(
                    fileName: folder.relativePath,
                    sourcePath: folder.relativePath,
                    destinationPath: folder.relativePath,
                    succeeded: false,
                    errorMessage: "受管理目录的完整日期无效。",
                    fileCategory: .other,
                    trigger: .scheduledMigration,
                    operationKind: .managedFolderMigration
                ))
                continue
            }

            if folder.pendingRelativePath == nil,
               folder.relativePath != desiredPath {
                guard let destinationURL = managedFolderURL(
                    relativePath: desiredPath,
                    rootURL: downloadsURL
                ) else {
                    pauseAfterBlockingFailure("目录迁移目标路径无效，未执行迁移。")
                    break migrationLoop
                }
                let destinationExists = fileManager.fileExists(atPath: destinationURL.path)
                let destinationIdentity = FileSystemIdentity.directoryIdentifier(
                    at: destinationURL
                )
                if destinationExists, destinationIdentity == nil {
                    pauseAfterBlockingFailure(
                        "目录迁移目标无法验证或不是普通目录，未执行迁移。"
                    )
                    break migrationLoop
                }
                if destinationExists,
                   DayDropDirectoryOwnershipMarker.managedDateIdentifier(
                       at: destinationURL
                   ) != folder.dateIdentifier {
                    pauseAfterBlockingFailure(
                        "迁移目标是未经 DayDrop 管理的已有目录；为避免移动用户文件，已拒绝合并。"
                    )
                    break migrationLoop
                }
                folder = ManagedDayFolder(
                    dateIdentifier: folder.dateIdentifier,
                    relativePath: folder.relativePath,
                    directoryIdentity: folder.directoryIdentity,
                    pendingRelativePath: desiredPath,
                    pendingDestinationIdentity: destinationIdentity,
                    pendingDestinationExpectedAbsent: !destinationExists
                )

                do {
                    // Persist the intent before any physical move. Finalizing
                    // the path, identity, and clearing these fields is one
                    // later atomic upsert.
                    try await metadataStore.upsertManagedFolder(folder)
                } catch {
                    pauseAfterBlockingFailure(
                        "无法保存目录迁移意图，未移动任何目录：\(error.localizedDescription)"
                    )
                    break migrationLoop
                }
            }

            guard !isPaused else { break migrationLoop }

            let result = await archiveEngine.migrateManagedFolder(
                ManagedFolderDescriptor(
                    dateIdentifier: folder.dateIdentifier,
                    relativePath: folder.relativePath,
                    directoryIdentity: folder.directoryIdentity,
                    pendingRelativePath: folder.pendingRelativePath,
                    pendingDestinationIdentity: folder.pendingDestinationIdentity,
                    pendingDestinationExpectedAbsent: folder.pendingDestinationExpectedAbsent
                ),
                relativeTo: today,
                in: downloadsURL,
                cancellationToken: cancellationToken
            )

            switch result.state {
            case .unchanged:
                guard let identity = FileSystemIdentity.directoryIdentifier(
                    at: result.destinationURL
                ) else {
                    failedCount += 1
                    pauseAfterBlockingFailure(
                        "无法验证受管理目录身份，自动整理已暂停。"
                    )
                    break migrationLoop
                }

                if folder.directoryIdentity != identity || folder.pendingRelativePath != nil {
                    do {
                        try await metadataStore.upsertManagedFolder(
                            ManagedDayFolder(
                                dateIdentifier: folder.dateIdentifier,
                                relativePath: result.expectedRelativePath,
                                directoryIdentity: identity
                            )
                        )
                    } catch {
                        pauseAfterBlockingFailure(
                            "无法更新受管理目录身份：\(error.localizedDescription)"
                        )
                        break migrationLoop
                    }
                }
                needsFollowUpPass = needsFollowUpPass
                    || result.expectedRelativePath != desiredPath
            case .moved:
                do {
                    guard let identity = FileSystemIdentity.directoryIdentifier(
                        at: result.destinationURL
                    ) else {
                        throw DayDropControllerError.managedFolderIdentityUnavailable
                    }
                    try await metadataStore.upsertManagedFolder(
                        ManagedDayFolder(
                            dateIdentifier: folder.dateIdentifier,
                            relativePath: result.expectedRelativePath,
                            directoryIdentity: identity
                        )
                    )
                    succeededCount += 1
                    records.append(OperationRecord(
                        fileName: result.sourceURL.lastPathComponent,
                        sourcePath: result.sourceURL.path,
                        destinationPath: result.destinationURL.path,
                        succeeded: true,
                        fileCategory: .other,
                        trigger: .scheduledMigration,
                        operationKind: .managedFolderMigration
                    ))
                    needsFollowUpPass = needsFollowUpPass
                        || result.expectedRelativePath != desiredPath
                } catch {
                    failedCount += 1
                    pauseAfterBlockingFailure(
                        "目录已迁移，但元数据更新失败；自动整理已暂停：\(error.localizedDescription)"
                    )
                    break migrationLoop
                }
            case .sourceMissing:
                if folder.pendingRelativePath != nil {
                    failedCount += 1
                    records.append(OperationRecord(
                        fileName: result.sourceURL.lastPathComponent,
                        sourcePath: result.sourceURL.path,
                        destinationPath: result.destinationURL.path,
                        succeeded: false,
                        errorMessage: "迁移意图仍存在，但来源与可验证目标均不可用。",
                        fileCategory: .other,
                        trigger: .scheduledMigration,
                        operationKind: .managedFolderMigration
                    ))
                    pauseAfterBlockingFailure(
                        "无法安全恢复未完成的目录迁移，记录已保留并暂停自动整理。"
                    )
                    break migrationLoop
                } else {
                    // With no pending transaction, a missing identity-bound
                    // source means the user removed it. Never adopt a
                    // similarly named destination.
                    do {
                        try await metadataStore.removeManagedFolder(id: folder.id)
                    } catch {
                        pauseAfterBlockingFailure(
                            "无法更新受管理目录记录；自动整理已暂停：\(error.localizedDescription)"
                        )
                        break migrationLoop
                    }
                }
            case .cancelled:
                statusMessage = "目录迁移已暂停；恢复自动整理后会从已保存的迁移意图继续。"
                break migrationLoop
            case .failed:
                failedCount += 1
                records.append(OperationRecord(
                    fileName: result.sourceURL.lastPathComponent,
                    sourcePath: result.sourceURL.path,
                    destinationPath: result.destinationURL.path,
                    succeeded: false,
                    errorMessage: result.errorMessage,
                    fileCategory: .other,
                    trigger: .scheduledMigration,
                    operationKind: .managedFolderMigration
                ))
                pauseAfterBlockingFailure(
                    result.errorMessage.map {
                        "目录迁移未能安全完成，已暂停：\($0)"
                    } ?? "目录迁移未能安全完成，自动整理已暂停。"
                )
                break migrationLoop
            }

            // A pause requested while the current actor operation was in
            // flight takes effect before the next managed directory begins.
            if isPaused { break migrationLoop }
        }

        if !records.isEmpty {
            do {
                try await historyStore.append(records)
                try await refreshRecentOperations()
            } catch {
                pauseAfterBlockingFailure(
                    "无法保存迁移记录；自动整理已暂停：\(error.localizedDescription)"
                )
            }
        }

        if (succeededCount > 0 || failedCount > 0), !isPaused {
            statusMessage = batchStatus(succeeded: succeededCount, failed: failedCount)
            if notificationsEnabled, succeededCount > 0 {
                _ = try? await notificationService.sendBatchNotification(
                    succeededCount: succeededCount,
                    failedCount: failedCount
                )
            }
        }
        if needsFollowUpPass, !isPaused {
            Task { [weak self] in
                await self?.migrateManagedFolders()
            }
        }
        refreshTodayFilesNow()
    }

    private func batchStatus(succeeded: Int, failed: Int) -> String {
        switch (succeeded, failed) {
        case (_, 0):
            return "已整理 \(succeeded) 个项目。"
        case (0, _):
            return "\(failed) 个项目整理失败，原项目已保留。"
        default:
            return "已整理 \(succeeded) 个项目，\(failed) 个失败。"
        }
    }

    private func armTodayMonitorIfPossible(at folderURL: URL) {
        guard let values = try? folderURL.resourceValues(
            forKeys: [.isDirectoryKey, .isSymbolicLinkKey]
        ),
              values.isDirectory == true,
              values.isSymbolicLink != true
        else {
            stopTodayMonitor()
            return
        }

        if todayMonitorURL?.standardizedFileURL == folderURL.standardizedFileURL,
           todayMonitor?.isRunning == true {
            return
        }

        stopTodayMonitor()
        let monitor = DirectoryEventMonitor(directoryURL: folderURL)
        do {
            try monitor.start { [weak self] event in
                Task { @MainActor in
                    guard let self else { return }
                    if event.requiresRearm {
                        try? self.todayMonitor?.rearm()
                    }
                    self.refreshTodayFilesNow()
                }
            }
            todayMonitor = monitor
            todayMonitorURL = folderURL
        } catch {
            statusMessage = "今日列表监听不可用：\(error.localizedDescription)"
        }
    }

    private func stopTodayMonitor() {
        todayMonitor?.stop()
        todayMonitor = nil
        todayMonitorURL = nil
    }

    private func installCalendarObservers() {
        guard notificationObservers.isEmpty else { return }
        let names = [
            Notification.Name.NSSystemClockDidChange,
            Notification.Name.NSSystemTimeZoneDidChange,
            Notification.Name.NSCalendarDayChanged
        ]

        for name in names {
            let token = NotificationCenter.default.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    await self?.handleCalendarChange()
                }
            }
            notificationObservers.append(token)
        }

        let wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                await self?.handleCalendarChange()
            }
        }
        workspaceObservers.append(wakeObserver)
    }

    private func scheduleMidnightRefresh() {
        midnightTask?.cancel()
        let calendar = DayDropCalendar.local()
        let nextDay = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: currentDate()))
            ?? currentDate().addingTimeInterval(24 * 60 * 60)
        let interval = max(1, nextDay.timeIntervalSince(currentDate()) + 0.25)

        midnightTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            await self.handleCalendarChange()
        }
    }

    private func handleCalendarChange() async {
        refreshTodayFilesNow()
        if !isPaused {
            await migrateManagedFolders()
            await processDelayedDownloadsIfNeeded()
        }
        scheduleMidnightRefresh()
    }

    private func processDelayedDownloadsIfNeeded() async {
        guard delayedOrganizationEnabled, !isPaused, onboardingCompleted else { return }
        await scanAndProcessCandidates(discoverAutomaticFiles: true)
    }

#if DEBUG
    /// XCTest-only entry to exercise the real coordinator against isolated stores
    /// and temporary files. Production authorization still requires its bookmark.
    func startWithTestFolder(_ rootURL: URL) async {
        precondition(DayDropRuntime.isRunningUnitTests)
        downloadsURL = rootURL.standardizedFileURL
        hasFolderAccess = true
        defaults.set(true, forKey: DefaultsKey.onboardingCompleted)
        captureCurrentFilesAsBaseline()
        startDownloadsTreeMonitor()
        await reconcileDownloadsIndex()
        await scanAndProcessCandidates(discoverAutomaticFiles: !isPaused)
    }

    func handleTestCalendarChange() async {
        precondition(DayDropRuntime.isRunningUnitTests)
        await handleCalendarChange()
    }
#endif
}

struct DayDropControllerStores {
    let metadata: LocalMetadataStore
    let history: HistoryStore
    let index: DownloadsIndexStore
}

private enum DayDropControllerError: LocalizedError {
    case authorizedFolderUnavailable
    case authorizedFolderIsNotCurrentDownloads
    case managedFolderIdentityUnavailable

    var errorDescription: String? {
        switch self {
        case .authorizedFolderUnavailable:
            return "授权的文件夹不存在或不再是文件夹。"
        case .authorizedFolderIsNotCurrentDownloads:
            return "已保存的授权不再指向当前用户的“下载”文件夹。"
        case .managedFolderIdentityUnavailable:
            return "无法验证迁移后目录的文件系统身份。"
        }
    }
}
