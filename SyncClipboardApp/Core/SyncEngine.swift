import Foundation
import UIKit
import WidgetKit
import Combine
import Network
import UniformTypeIdentifiers

enum LivePullOutcome: String, Equatable {
    case updated = "已同步"
    case unchanged = "无变化"
    case empty = "远端为空"
    case skipped = "已跳过"
    case error = "拉取报错"
}

struct LivePullRecord: Identifiable, Equatable {
    let id: UUID
    let sequence: Int
    let timestamp: TimeInterval
    let isManual: Bool
    let outcome: LivePullOutcome
    let contentSummary: String
    let detail: String?
    let errorMessage: String?
    let repeatCount: Int

    init(
        id: UUID = UUID(),
        sequence: Int,
        timestamp: TimeInterval,
        isManual: Bool,
        outcome: LivePullOutcome,
        contentSummary: String,
        detail: String?,
        errorMessage: String?,
        repeatCount: Int = 1
    ) {
        self.id = id
        self.sequence = sequence
        self.timestamp = timestamp
        self.isManual = isManual
        self.outcome = outcome
        self.contentSummary = contentSummary
        self.detail = detail
        self.errorMessage = errorMessage
        self.repeatCount = repeatCount
    }
}

/// 独立承载「实时拉取显示」卡片状态：
/// 1. 与 SyncEngine 解耦，避免每轮轮询触发整页 DashboardTabView 重绘；
/// 2. App 处于后台时仅更新内存缓存、零 @Published 广播，回到前台时一次性刷入 UI；
/// 3. 连续相同的自动无变化/空剪贴板轮询原地复用 UUID 合并计数，避免 ForEach 频繁销毁重建节点。
@MainActor
final class LivePullMonitorStore: ObservableObject {
    static let shared = LivePullMonitorStore()

    @Published private(set) var isPullingNow: Bool = false
    @Published private(set) var latestPullRecord: LivePullRecord?
    @Published private(set) var livePullHistory: [LivePullRecord] = []

    private var pendingLatestRecord: LivePullRecord?
    private var pendingHistory: [LivePullRecord] = []
    private var hasPendingChanges: Bool = false
    private var isAppActive: Bool

    private init() {
        self.isAppActive = (UIApplication.shared.applicationState == .active)
    }

    func setAppActive(_ active: Bool) {
        guard isAppActive != active else { return }
        isAppActive = active
        if active {
            flushPendingToUI()
        } else if isPullingNow {
            isPullingNow = false
        }
    }

    func setPulling(_ pulling: Bool) {
        guard isAppActive else { return }
        if isPullingNow != pulling {
            isPullingNow = pulling
        }
    }

    func record(
        sequence: Int,
        manual: Bool,
        outcome: LivePullOutcome,
        summary: String,
        detail: String?,
        errorMessage: String?
    ) {
        let now = Date().timeIntervalSince1970
        var history = hasPendingChanges ? pendingHistory : livePullHistory

        if !manual,
           (outcome == .unchanged || outcome == .empty),
           let first = history.first,
           !first.isManual,
           first.outcome == outcome,
           first.contentSummary == summary,
           first.detail == detail {
            let merged = LivePullRecord(
                id: first.id,
                sequence: sequence,
                timestamp: now,
                isManual: false,
                outcome: outcome,
                contentSummary: summary,
                detail: detail,
                errorMessage: nil,
                repeatCount: first.repeatCount + 1
            )
            history[0] = merged
            commit(latest: merged, history: history)
            return
        }

        let record = LivePullRecord(
            sequence: sequence,
            timestamp: now,
            isManual: manual,
            outcome: outcome,
            contentSummary: summary,
            detail: detail,
            errorMessage: errorMessage,
            repeatCount: 1
        )
        history.insert(record, at: 0)
        if history.count > 20 {
            history.removeLast(history.count - 20)
        }
        commit(latest: record, history: history)
    }

    func clear() {
        pendingLatestRecord = nil
        pendingHistory.removeAll()
        hasPendingChanges = false
        latestPullRecord = nil
        livePullHistory.removeAll()
    }

    private func commit(latest: LivePullRecord, history: [LivePullRecord]) {
        if isAppActive {
            pendingLatestRecord = nil
            pendingHistory.removeAll()
            hasPendingChanges = false
            latestPullRecord = latest
            livePullHistory = history
        } else {
            pendingLatestRecord = latest
            pendingHistory = history
            hasPendingChanges = true
        }
    }

    private func flushPendingToUI() {
        guard hasPendingChanges else { return }
        let latest = pendingLatestRecord
        let history = pendingHistory
        pendingLatestRecord = nil
        pendingHistory.removeAll()
        hasPendingChanges = false
        latestPullRecord = latest
        livePullHistory = history
    }
}

private struct PullSupersededError: Error {}

@MainActor
private final class SyncOperationGate {
    private var isLocked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func tryAcquire() -> Bool {
        if isLocked { return false }
        isLocked = true
        return true
    }

    func acquire() async {
        if !isLocked {
            isLocked = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            isLocked = false
        }
    }
}

@MainActor
final class SyncEngine: ObservableObject {
    static let shared = SyncEngine()

    @Published var config: SyncConfig
    @Published private(set) var status: RuntimeStatusSnapshot
    @Published private(set) var isTestingConnection: Bool = false
    @Published private(set) var isUploadingFiles: Bool = false
    @Published private(set) var bulletinConnectionState: SCTBulletinConnectionState = .stopped
    @Published private(set) var bulletinStatusDetail: String = "未开启"
    @Published private(set) var lastCapturedOTPCode: String?
    @Published private(set) var lastCapturedOTPSource: String?
    @Published private(set) var lastCapturedOTPTime: TimeInterval?
    @Published private(set) var totalOTPCapturedCount: Int = 0

    private var webDavClient: WebDavClient
    private let syncGate = SyncOperationGate()
    private var pollTask: Task<Void, Never>?
    private var heartbeatTimer: Timer?
    private let statusIOQueue = DispatchQueue(label: "com.troll.syncclipboard.status.io", qos: .utility)
    private var pullSequenceCounter: Int = 0
    private var syncGeneration: UInt64 = 0
    private var consecutivePollFailureCount: Int = 0
    private var canUseConditionalPoll: Bool = false
    private var lastRemoteOutcomeIsEmpty: Bool = false
    private var lastRemoteIdentityForSummary: String = ""
    private var lastRemoteSummary: String = "远端内容无变化"
    private var lastRemoteHashDetail: String?
    private var recentBulletinIDs: [(id: String, time: TimeInterval)] = []
    private var recentOTPCodes: [(code: String, time: TimeInterval)] = []
    private var pathMonitor: NWPathMonitor?
    private let pathMonitorQueue = DispatchQueue(label: "com.troll.syncclipboard.netmonitor")
    private var wasNetworkUnavailable: Bool = false
    private var lastWidgetReloadSignature: String = ""
    private var needsForegroundExitWidgetRefresh: Bool = false

    /// 记录最近已同步的 Profile 身份键（"{TYPE}-{HASH}"），严格避免多端乒乓死循环与删除后重复拉取
    private var lastSyncedIdentityKey: String = ""

    private struct PendingSharePayload {
        let items: [Any]
        let cleanupDirs: [URL]
    }

    /// 全局悬浮分享失败降级时暂存待分享条目，唤醒前台后立刻弹出系统分享面板
    private var pendingSharePayload: PendingSharePayload?

    private var commandNotifyToken: Int32 = -1
    private var configNotifyToken: Int32 = -1

    private init() {
        let loadedConfig = SyncConfig.load()
        self.config = loadedConfig
        self.webDavClient = WebDavClient(config: loadedConfig)

        var initialStatus = RuntimeStatusSnapshot.load()
        initialStatus.pid = getpid()
        initialStatus.startedAt = Date().timeIntervalSince1970
        initialStatus.lastHeartbeat = Date().timeIntervalSince1970
        self.status = initialStatus
    }

    func start() {
        LivePullMonitorStore.shared.setAppActive(UIApplication.shared.applicationState == .active)
        clearAllShareStagingDirs()
        applyRuntimeSettings()
        HistoryStore.shared.enforceMaxCount(config.clampedMaxHistoryCount)
        registerDarwinListeners()
        registerLifecycleListeners()
        startHeartbeatTimer()
        startPasteboardObserver()
        startNetworkPathMonitor()
        restartPollingLoop()

        // 处理可能由桌面小组件唤醒时投递的待执行指令
        Task {
            await processPendingCommandIfNeeded()
        }
    }

    func updateConfig(_ newConfig: SyncConfig) {
        let oldConfig = self.config
        var sanitized = newConfig
        sanitized.maxHistoryCount = sanitized.clampedMaxHistoryCount
        sanitized.maxFileSizeMB = max(1, min(200, sanitized.maxFileSizeMB))
        sanitized.retryTimes = max(0, min(5, sanitized.retryTimes))
        sanitized.timeoutSeconds = max(15, min(300, sanitized.timeoutSeconds))
        sanitized.pollIntervalSeconds = max(0.5, min(60.0, sanitized.pollIntervalSeconds))
        sanitized.notificationDurationSeconds = max(0, min(30, sanitized.notificationDurationSeconds))

        self.config = sanitized
        sanitized.save()

        let webDavChanged = oldConfig.normalizedBaseURL != sanitized.normalizedBaseURL ||
            oldConfig.username != sanitized.username ||
            oldConfig.password != sanitized.password ||
            oldConfig.allowInsecureSSL != sanitized.allowInsecureSSL ||
            oldConfig.timeoutSeconds != sanitized.timeoutSeconds

        // 仅当 WebDAV 连接参数实际变更时重建客户端，避免微调界面/绿点滑块中断正在进行的同步
        if webDavChanged {
            self.webDavClient = WebDavClient(config: sanitized)
            self.canUseConditionalPoll = false
            self.consecutivePollFailureCount = 0
            self.lastRemoteIdentityForSummary = ""
        }

        applyRuntimeSettings()

        // 若最大历史记录条数调小，立即淘汰并物理清除超限条目及磁盘文件
        if sanitized.clampedMaxHistoryCount != oldConfig.clampedMaxHistoryCount {
            HistoryStore.shared.enforceMaxCount(sanitized.clampedMaxHistoryCount)
        }

        if webDavChanged ||
           oldConfig.pollIntervalSeconds != sanitized.pollIntervalSeconds ||
           oldConfig.syncEnabled != sanitized.syncEnabled ||
           oldConfig.autoPull != sanitized.autoPull {
            restartPollingLoop()
        }
    }

    /// 供设置页拖动绿点滑块时无副作用实时预览（不落盘、不重建 WebDAV 会话）
    func previewIndicatorSettings(from previewConfig: SyncConfig) {
        SCTOverlayIndicator.shared().applyEnabled(
            previewConfig.indicatorEnabled,
            followOrientation: previewConfig.indicatorFollowOrientation,
            offsetX: CGFloat(previewConfig.indicatorOffsetX),
            offsetY: CGFloat(previewConfig.indicatorOffsetY),
            diameter: CGFloat(previewConfig.indicatorSize),
            maxOpacity: CGFloat(previewConfig.indicatorMaxOpacity),
            hideWhenLocked: previewConfig.indicatorHideWhenLocked
        )
    }

    private func applyRuntimeSettings() {
        // 1. 同步左下角全局呼吸小绿点状态与位置
        SCTOverlayIndicator.shared().applyEnabled(
            config.indicatorEnabled,
            followOrientation: config.indicatorFollowOrientation,
            offsetX: CGFloat(config.indicatorOffsetX),
            offsetY: CGFloat(config.indicatorOffsetY),
            diameter: CGFloat(config.indicatorSize),
            maxOpacity: CGFloat(config.indicatorMaxOpacity),
            hideWhenLocked: config.indicatorHideWhenLocked
        )

        // 2. 同步可选静音音频辅助保活开关
        SCTKeepAliveRuntime.shared().setSilentAudioKeepAliveEnabled(config.enableSilentAudioBackup)

        // 3. 同步全局通知验证码监听通道状态
        syncBulletinMonitorState()

        // 4. 同步历史配置镜像（供历史页独立订阅，避免与高频轮询耦合）
        HistoryStore.shared.syncHistorySettings(
            enabled: config.enableHistory,
            maxCount: config.clampedMaxHistoryCount
        )

        // 4.5 同步剪贴板文件提取大小上限与暂存目录（用于流式物化前置拦截超大文件）
        let pbMonitor = SCTPasteboardMonitor.shared()
        pbMonitor.maxFileSizeBytes = config.maxFileSizeBytes
        pbMonitor.stagingParentDirectoryURL = SharedContainer.tempTransferDirURL

        // 5. 更新连接状态标签
        if !config.isConfigured {
            status.connectionState = "未配置"
            status.isSyncActive = false
            SCTOverlayIndicator.shared().setWarningState(false)
        } else if !config.syncEnabled {
            status.connectionState = "已暂停"
            status.isSyncActive = false
            SCTOverlayIndicator.shared().setWarningState(false)
        } else {
            status.connectionState = "运行中"
            status.isSyncActive = true
        }
        persistStatus(reloadWidget: true)
    }

    private func registerLifecycleListeners() {
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                LivePullMonitorStore.shared.setAppActive(true)
                self?.consumePendingShareIfNeeded()
            }
        }

        NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                LivePullMonitorStore.shared.setAppActive(false)
                guard let self = self, self.needsForegroundExitWidgetRefresh else { return }
                self.needsForegroundExitWidgetRefresh = false
                WidgetCenter.shared.reloadTimelines(ofKind: AppConstants.widgetKind)
            }
        }

        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                LivePullMonitorStore.shared.setAppActive(false)
            }
        }
    }

    private func startNetworkPathMonitor() {
        pathMonitor?.cancel()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                guard let self = self else { return }
                if path.status == .satisfied {
                    if self.wasNetworkUnavailable {
                        self.wasNetworkUnavailable = false
                        self.consecutivePollFailureCount = 0
                        if self.config.isConfigured && self.config.syncEnabled && self.config.autoPull {
                            try? await Task.sleep(nanoseconds: 200_000_000)
                            await self.pullFromRemoteNow(manual: false)
                        }
                    }
                } else {
                    self.wasNetworkUnavailable = true
                }
            }
        }
        monitor.start(queue: pathMonitorQueue)
        pathMonitor = monitor
    }

    // MARK: - 心跳与跨进程指令监听

    private func startHeartbeatTimer() {
        heartbeatTimer?.invalidate()
        status.pid = getpid()
        status.lastHeartbeat = Date().timeIntervalSince1970
        persistStatus(reloadWidget: true)

        // 每 8 秒写入心跳（远小于 20 秒超时阈值）并允许 2 秒系统合并唤醒；磁盘序列化与原子写移出主线程
        let timer = Timer.scheduledTimer(withTimeInterval: 8.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                var snapshot = self.status
                snapshot.pid = getpid()
                snapshot.lastHeartbeat = Date().timeIntervalSince1970
                self.statusIOQueue.async {
                    snapshot.save()
                }
            }
        }
        timer.tolerance = 2.0
        heartbeatTimer = timer
    }

    func enableHistoryFromUI() {
        var updated = config
        updated.enableHistory = true
        updateConfig(updated)
    }

    private func registerDarwinListeners() {
        if commandNotifyToken == -1 {
            commandNotifyToken = SCTKeepAliveRuntime.shared().registerDarwinNotification(
                AppConstants.commandDarwinNotification
            ) { [weak self] in
                Task { @MainActor in
                    await self?.processPendingCommandIfNeeded()
                }
            }
        }

        if configNotifyToken == -1 {
            configNotifyToken = SCTKeepAliveRuntime.shared().registerDarwinNotification(
                AppConstants.configChangedDarwinNotification
            ) { [weak self] in
                Task { @MainActor in
                    guard let self = self else { return }
                    let reloaded = SyncConfig.load()
                    if reloaded != self.config {
                        self.updateConfig(reloaded)
                    }
                }
            }
        }
    }

    func processPendingCommandIfNeeded() async {
        guard let cmd = CommandQueueStore.consume() else { return }
        switch cmd.action {
        case .syncNow:
            appendLog(direction: "• 系统", summary: "收到小组件指令：立即拉取同步")
            await pullFromRemoteNow(manual: true)
        case .pullNow:
            appendLog(direction: "• 系统", summary: "收到小组件指令：立即拉取远端")
            await pullFromRemoteNow(manual: true)
        case .pushNow:
            appendLog(direction: "• 系统", summary: "收到小组件指令：立即上传本机剪贴板")
            await pushLocalClipboardNow(manual: true)
        case .wakeOnly:
            appendLog(direction: "• 系统", summary: "由主屏幕小组件静默唤醒成功")
            persistStatus(reloadWidget: true)
        }
    }

    // MARK: - 本地剪贴板静默监听 & 文件选择主动上传

    private func startPasteboardObserver() {
        let monitor = SCTPasteboardMonitor.shared()
        monitor.maxFileSizeBytes = config.maxFileSizeBytes
        monitor.stagingParentDirectoryURL = SharedContainer.tempTransferDirURL
        monitor.startMonitoring { [weak self] payload in
            Task { @MainActor in
                guard let self = self,
                      self.config.isConfigured,
                      self.config.syncEnabled,
                      self.config.autoPush else {
                    if let stagingDir = payload.stagingDirectoryURL {
                        try? FileManager.default.removeItem(at: stagingDir)
                    }
                    return
                }
                await self.handleLocalClipboardChanged(payload, manual: false)
            }
        }
    }

    func pushLocalClipboardNow(manual: Bool = true) async {
        guard config.isConfigured else {
            status.lastErrorMessage = "请先配置 WebDAV 地址"
            persistStatus(reloadWidget: true)
            return
        }
        let monitor = SCTPasteboardMonitor.shared()
        monitor.maxFileSizeBytes = config.maxFileSizeBytes
        monitor.stagingParentDirectoryURL = SharedContainer.tempTransferDirURL
        let payload = await withCheckedContinuation { continuation in
            monitor.readCurrentPayloadAsync { resolvedPayload in
                continuation.resume(returning: resolvedPayload)
            }
        }
        await handleLocalClipboardChanged(payload, manual: manual)
    }

    /// 供 App 内「发送文件」选择器调用，支持单文件（File）与多文件/文件夹（Group）上传
    func uploadSelectedFiles(_ urls: [URL]) async {
        guard !urls.isEmpty else { return }
        guard config.isConfigured else {
            reportLocalError("请先配置 WebDAV 地址后再发送文件")
            return
        }

        isUploadingFiles = true
        defer { isUploadingFiles = false }

        var scopedURLs: [URL] = []
        for url in urls {
            if url.startAccessingSecurityScopedResource() {
                scopedURLs.append(url)
            }
        }
        defer {
            for url in scopedURLs {
                url.stopAccessingSecurityScopedResource()
            }
        }

        await uploadFilesList(urls, force: true)
    }

    private func handleLocalClipboardChanged(_ payload: SCTClipboardPayload, manual: Bool) async {
        defer {
            if let stagingDir = payload.stagingDirectoryURL {
                try? FileManager.default.removeItem(at: stagingDir)
            }
        }

        switch payload.kind {
        case .text:
            guard config.syncText || manual else { return }
            guard let fullText = payload.text, !fullText.isEmpty else { return }
            await uploadTextProfile(fullText, force: manual)

        case .image:
            guard config.syncImage || manual else { return }
            guard let imageData = payload.pngData, !imageData.isEmpty else { return }
            let ext = (payload.imageFileExtension?.isEmpty == false) ? payload.imageFileExtension! : "png"
            await uploadImageProfile(imageData, fileExtension: ext, force: manual)

        case .file:
            if let reason = payload.skippedReason, !reason.isEmpty {
                appendLog(direction: "• 系统", summary: reason)
            }
            guard let fileURLs = payload.fileURLs, !fileURLs.isEmpty else { return }
            await uploadFilesList(fileURLs, force: manual)

        case .empty:
            if let reason = payload.skippedReason, !reason.isEmpty {
                appendLog(direction: "• 系统", summary: reason)
                if manual {
                    reportLocalError(reason)
                }
            } else if manual {
                appendLog(direction: "• 系统", summary: "当前本机剪贴板为空，无需上传")
            }
        @unknown default:
            break
        }
    }

    private func uploadFilesList(_ urls: [URL], force: Bool) async {
        let fm = FileManager.default
        let validURLs = urls.filter { fm.fileExists(atPath: $0.path) }
        guard !validURLs.isEmpty else {
            if force {
                reportLocalError("所选文件不存在或无法访问")
            }
            return
        }

        if validURLs.count == 1 {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: validURLs[0].path, isDirectory: &isDir), !isDir.boolValue {
                guard config.syncSingleFile || force else { return }
                await uploadSingleFileProfile(fileURL: validURLs[0], force: force)
                return
            }
        }

        guard config.syncMultiFile || force else { return }
        await uploadGroupFilesProfile(urls: validURLs, force: force)
    }

    @discardableResult
    private func uploadTextProfile(
        _ fullText: String,
        force: Bool,
        logDirection: String = "↑ 上传",
        summaryOverride: String? = nil,
        minimumRetryTimes: Int? = nil
    ) async -> Bool {
        syncGeneration &+= 1
        let myGen = syncGeneration

        await syncGate.acquire()
        defer { syncGate.release() }

        if !force && syncGeneration != myGen {
            return true
        }

        let textHash = CryptoHelper.sha256UpperHex(fullText)
        let identity = "TEXT-\(textHash)"
        if !force && identity == lastSyncedIdentityKey {
            return true
        }

        let effectiveRetry = max(config.retryTimes, minimumRetryTimes ?? 0)
        let client = self.webDavClient

        do {
            if !force, let remote = try? await client.getProfileDto(), remote.identityKey == identity {
                lastSyncedIdentityKey = identity
                return true
            }

            try await cleanupPreviousRemoteFilesIfNeeded(using: client)

            let utf16Len = fullText.utf16.count
            let dto: ProfileDto

            if utf16Len > AppConstants.inlineTextThreshold && !config.inlineLongText {
                let textData = Data(fullText.utf8)
                if Int64(textData.count) > config.maxFileSizeBytes {
                    let msg = "跳过上传超长文本：大小 \(CryptoHelper.formatByteSize(Int64(textData.count))) 超出上限 \(config.maxFileSizeMB) MB"
                    appendLog(direction: "• 系统", summary: msg)
                    if force { reportLocalError(msg) }
                    return false
                }

                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
                let fileName = "Text_\(formatter.string(from: Date()))_\(textHash.prefix(6)).txt"

                try await client.withRetry(retryTimes: effectiveRetry) {
                    try await client.putTransferFile(fileName: fileName, data: textData)
                }

                let preview = CryptoHelper.utf16SafePrefix(fullText, maxUTF16Units: AppConstants.inlineTextThreshold)
                dto = ProfileDto(
                    type: .text,
                    hash: textHash,
                    text: preview,
                    hasData: true,
                    dataName: fileName,
                    transferDataHash: textHash,
                    size: Int64(utf16Len),
                    syncedAt: ProfileDto.iso8601Now()
                )
            } else {
                dto = ProfileDto(
                    type: .text,
                    hash: textHash,
                    text: fullText,
                    hasData: false,
                    dataName: nil,
                    transferDataHash: nil,
                    size: Int64(utf16Len),
                    syncedAt: ProfileDto.iso8601Now()
                )
            }

            try await client.withRetry(retryTimes: effectiveRetry) {
                try await client.putProfileDto(dto)
            }
            lastSyncedIdentityKey = identity

            if config.enableHistory {
                HistoryStore.shared.addTextRecord(
                    text: fullText,
                    hash: textHash,
                    direction: logDirection,
                    maxCount: config.clampedMaxHistoryCount
                )
            }

            let snippet = summaryOverride ?? Self.makeSummary(fromText: fullText)
            markSyncSuccess(direction: logDirection, summary: snippet, hash: textHash, isUpload: true)
            return true
        } catch {
            markSyncError("上传文本失败：\(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    private func uploadImageProfile(
        _ imageData: Data,
        preferredFileName: String? = nil,
        fileExtension: String = "png",
        force: Bool
    ) async -> Bool {
        syncGeneration &+= 1
        let myGen = syncGeneration

        let imageSize = Int64(imageData.count)
        if imageSize > config.maxFileSizeBytes {
            let msg = "跳过上传图片：大小 \(CryptoHelper.formatByteSize(imageSize)) 超出上限 \(config.maxFileSizeMB) MB"
            appendLog(direction: "• 系统", summary: msg)
            if force { reportLocalError(msg) }
            return false
        }

        let contentHash = await Task.detached(priority: .utility) {
            CryptoHelper.sha256UpperHex(imageData)
        }.value

        await syncGate.acquire()
        defer { syncGate.release() }

        if !force && syncGeneration != myGen {
            return true
        }

        let cleanExt = fileExtension.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).lowercased()
        let finalExt = cleanExt.isEmpty ? "png" : cleanExt
        let fallbackName = "Image_\(contentHash.prefix(32)).\(finalExt)"
        let fileName: String
        if let preferred = preferredFileName, !preferred.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            fileName = ZipArchiveHelper.sanitizedFileName(preferred, fallback: fallbackName)
        } else {
            fileName = fallbackName
        }
        let profileHash = CryptoHelper.combineFileProfileHash(fileName: fileName, contentHashUpper: contentHash)
        let identity = "IMAGE-\(profileHash)"

        if !force && identity == lastSyncedIdentityKey {
            return true
        }

        let client = self.webDavClient

        do {
            if !force, let remote = try? await client.getProfileDto(), remote.identityKey == identity {
                lastSyncedIdentityKey = identity
                return true
            }

            try await cleanupPreviousRemoteFilesIfNeeded(using: client)

            try await client.withRetry(retryTimes: config.retryTimes) {
                try await client.putTransferFile(fileName: fileName, data: imageData)
            }

            let dto = ProfileDto(
                type: .image,
                hash: profileHash,
                text: fileName,
                hasData: true,
                dataName: fileName,
                transferDataHash: contentHash,
                size: imageSize,
                syncedAt: ProfileDto.iso8601Now()
            )
            try await client.withRetry(retryTimes: config.retryTimes) {
                try await client.putProfileDto(dto)
            }
            lastSyncedIdentityKey = identity

            if config.enableHistory {
                let tempImgURL = SharedContainer.tempTransferDirURL.appendingPathComponent("up_\(UUID().uuidString)_\(fileName)")
                do {
                    try await Task.detached(priority: .utility) {
                        try imageData.write(to: tempImgURL, options: .atomic)
                    }.value
                    _ = try await HistoryStore.shared.addFileBasedRecord(
                        type: .image,
                        hash: profileHash,
                        transferDataHash: contentHash,
                        displayText: fileName,
                        fileName: fileName,
                        sourceFileURL: tempImgURL,
                        moveSource: true,
                        direction: "↑ 上传",
                        maxCount: config.clampedMaxHistoryCount
                    )
                } catch {
                    try? FileManager.default.removeItem(at: tempImgURL)
                }
            }

            let sizeStr = CryptoHelper.formatByteSize(imageSize)
            markSyncSuccess(direction: "↑ 上传", summary: "[图片] \(fileName) (\(sizeStr))", hash: profileHash, isUpload: true)
            return true
        } catch {
            markSyncError("上传图片失败：\(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    private func uploadSingleFileProfile(fileURL: URL, force: Bool) async -> Bool {
        syncGeneration &+= 1
        let myGen = syncGeneration
        let fm = FileManager.default
        let fileName = ZipArchiveHelper.sanitizedFileName(fileURL.lastPathComponent, fallback: "file")
        let attrs = try? fm.attributesOfItem(atPath: fileURL.path)
        let fileSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0

        if fileSize > config.maxFileSizeBytes {
            let msg = "跳过上传文件 \(fileName)：大小 \(CryptoHelper.formatByteSize(fileSize)) 超出上限 \(config.maxFileSizeMB) MB"
            appendLog(direction: "• 系统", summary: msg)
            if force {
                reportLocalError(msg)
            }
            return false
        }

        do {
            // 在后台线程流式计算大文件 SHA-256，避免阻塞 UI 主线程
            let contentHash = try await Task.detached(priority: .utility) {
                try CryptoHelper.sha256UpperHex(fileURL: fileURL)
            }.value

            await syncGate.acquire()
            defer { syncGate.release() }

            if !force && syncGeneration != myGen {
                return true
            }

            let profileHash = CryptoHelper.combineFileProfileHash(fileName: fileName, contentHashUpper: contentHash)
            let isImageExt = ProfileDto(type: .file, hash: profileHash, text: fileName, hasData: true, dataName: fileName).effectiveIsImage
            let targetType: SyncProfileType = isImageExt ? .image : .file
            let identity = "\(targetType.rawValue.uppercased())-\(profileHash)"

            if !force && identity == lastSyncedIdentityKey {
                return true
            }

            let client = self.webDavClient

            if !force, let remote = try? await client.getProfileDto(), remote.identityKey == identity {
                lastSyncedIdentityKey = identity
                return true
            }

            try await cleanupPreviousRemoteFilesIfNeeded(using: client)

            try await client.withRetry(retryTimes: config.retryTimes) {
                try await client.putTransferFile(fileName: fileName, fromFile: fileURL)
            }

            let dto = ProfileDto(
                type: targetType,
                hash: profileHash,
                text: fileName,
                hasData: true,
                dataName: fileName,
                transferDataHash: contentHash,
                size: fileSize,
                syncedAt: ProfileDto.iso8601Now()
            )
            try await client.withRetry(retryTimes: config.retryTimes) {
                try await client.putProfileDto(dto)
            }
            lastSyncedIdentityKey = identity

            if config.enableHistory {
                _ = try? await HistoryStore.shared.addFileBasedRecord(
                    type: isImageExt ? .image : .file,
                    hash: profileHash,
                    transferDataHash: contentHash,
                    displayText: fileName,
                    fileName: fileName,
                    sourceFileURL: fileURL,
                    moveSource: false,
                    direction: "↑ 上传",
                    maxCount: config.clampedMaxHistoryCount
                )
            }

            let sizeStr = CryptoHelper.formatByteSize(fileSize)
            let label = isImageExt ? "[图片]" : "[文件]"
            markSyncSuccess(direction: "↑ 上传", summary: "\(label) \(fileName) (\(sizeStr))", hash: profileHash, isUpload: true)
            return true
        } catch {
            markSyncError("上传文件 \(fileName) 失败：\(error.localizedDescription)")
            return false
        }
    }

    private func uploadGroupFilesProfile(urls: [URL], force: Bool) async {
        syncGeneration &+= 1
        let myGen = syncGeneration
        let fm = FileManager.default
        let workDir = SharedContainer.tempTransferDirURL.appendingPathComponent("zip_\(UUID().uuidString)", isDirectory: true)
        defer {
            // 确保打包临时目录无论成功与否均彻底清除
            try? fm.removeItem(at: workDir)
        }

        do {
            // 在后台线程执行目录遍历、逐文件哈希与 Store ZIP 打包，彻底释放主线程
            let result = try await Task.detached(priority: .utility) {
                try ZipArchiveHelper.buildGroupArchive(from: urls, outputDirectory: workDir)
            }.value

            let checkSize = max(result.zipSize, result.totalUncompressedSize)
            if result.zipSize > config.maxFileSizeBytes {
                let msg = "跳过上传文件组：归档大小 \(CryptoHelper.formatByteSize(result.zipSize)) 超出上限 \(config.maxFileSizeMB) MB"
                appendLog(direction: "• 系统", summary: msg)
                if force { reportLocalError(msg) }
                return
            }

            await syncGate.acquire()
            defer { syncGate.release() }

            if !force && syncGeneration != myGen {
                return
            }

            let identity = "GROUP-\(result.profileHash)"
            if !force && identity == lastSyncedIdentityKey {
                return
            }

            let client = self.webDavClient

            if !force, let remote = try? await client.getProfileDto(), remote.identityKey == identity {
                lastSyncedIdentityKey = identity
                return
            }

            try await cleanupPreviousRemoteFilesIfNeeded(using: client)

            try await client.withRetry(retryTimes: config.retryTimes) {
                try await client.putTransferFile(fileName: result.zipFileName, fromFile: result.zipURL)
            }

            let joinedNames = result.topLevelFileNames.joined(separator: "\n")
            let dto = ProfileDto(
                type: .group,
                hash: result.profileHash,
                text: joinedNames,
                hasData: true,
                dataName: result.zipFileName,
                transferDataHash: result.transferDataHash,
                size: result.totalUncompressedSize > 0 ? result.totalUncompressedSize : checkSize,
                syncedAt: ProfileDto.iso8601Now()
            )
            try await client.withRetry(retryTimes: config.retryTimes) {
                try await client.putProfileDto(dto)
            }
            lastSyncedIdentityKey = identity

            if config.enableHistory {
                _ = try? await HistoryStore.shared.addFileBasedRecord(
                    type: .group,
                    hash: result.profileHash,
                    transferDataHash: result.transferDataHash,
                    displayText: joinedNames,
                    fileName: result.zipFileName,
                    sourceFileURL: result.zipURL,
                    moveSource: true,
                    groupFileNames: result.topLevelFileNames,
                    direction: "↑ 上传",
                    maxCount: config.clampedMaxHistoryCount
                )
            }

            let sizeStr = CryptoHelper.formatByteSize(result.zipSize)
            let summary = "[文件组] \(result.topLevelFileNames.count) 个项目 (\(sizeStr))"
            markSyncSuccess(direction: "↑ 上传", summary: summary, hash: result.profileHash, isUpload: true)
        } catch {
            markSyncError("打包上传文件组失败：\(error.localizedDescription)")
        }
    }

    private func cleanupPreviousRemoteFilesIfNeeded(using client: WebDavClient) async throws {
        guard config.deletePreviousFilesOnPush else { return }
        do {
            try await client.cleanupRemoteTransferFiles(precise: config.preciseDelete)
        } catch WebDavError.unauthorized {
            throw WebDavError.unauthorized
        } catch WebDavError.invalidURL {
            throw WebDavError.invalidURL
        } catch {
            appendLog(direction: "• 系统", summary: "清理远端旧附件已跳过：\(error.localizedDescription)")
        }
    }

    // MARK: - 定时轮询 WebDAV -> 哈希校验并同步本机（文本/图片写入剪贴板，文件弹顶部弹窗）

    func restartPollingLoop() {
        pollTask?.cancel()
        pollTask = nil
        consecutivePollFailureCount = 0

        guard config.isConfigured, config.syncEnabled, config.autoPull else {
            return
        }

        let interval = max(0.5, config.pollIntervalSeconds)
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self = self else { break }
                await self.pullFromRemoteNow(manual: false)
                let delaySeconds = self.nextPollDelaySeconds(baseInterval: interval)
                let ns = UInt64(delaySeconds * 1_000_000_000)
                try? await Task.sleep(nanoseconds: ns)
            }
        }
    }

    private func nextPollDelaySeconds(baseInterval: Double) -> Double {
        guard consecutivePollFailureCount > 0 else {
            return baseInterval
        }
        let backoff = 2.5 * pow(2.0, Double(consecutivePollFailureCount - 1))
        return min(30.0, max(baseInterval, backoff))
    }

    func pullFromRemoteNow(manual: Bool = true) async {
        guard config.isConfigured else {
            let msg = "请先填写合法的 WebDAV 地址"
            recordLivePull(manual: manual, outcome: .error, summary: "配置未完成", detail: nil, errorMessage: msg)
            if manual {
                reportLocalError(msg)
            }
            return
        }

        if manual {
            consecutivePollFailureCount = 0
            await syncGate.acquire()
        } else {
            guard syncGate.tryAcquire() else { return }
        }
        LivePullMonitorStore.shared.setPulling(true)
        let pullGen = syncGeneration
        let client = self.webDavClient
        let useConditional = !manual && canUseConditionalPoll
        defer {
            LivePullMonitorStore.shared.setPulling(false)
            syncGate.release()
        }

        do {
            let fetchResult = try await client.fetchProfileDto(conditional: useConditional)
            if syncGeneration != pullGen {
                return
            }

            let dto: ProfileDto
            switch fetchResult {
            case .notModified:
                consecutivePollFailureCount = 0
                recoverConnectionStateIfNeeded(reloadWidget: true)
                recordLivePull(
                    manual: false,
                    outcome: lastRemoteOutcomeIsEmpty ? .empty : .unchanged,
                    summary: lastRemoteSummary,
                    detail: lastRemoteHashDetail,
                    errorMessage: nil
                )
                return
            case .modified(let fetchedDto):
                dto = fetchedDto
            }

            // 空剪贴板忽略
            if dto.type == .text && dto.text.isEmpty && !dto.hasData {
                consecutivePollFailureCount = 0
                canUseConditionalPoll = true
                lastRemoteOutcomeIsEmpty = true
                lastRemoteIdentityForSummary = ""
                lastRemoteSummary = "远端剪贴板为空"
                lastRemoteHashDetail = "SyncClipboard.json 无有效内容"
                recoverConnectionStateIfNeeded(reloadWidget: false)
                recordLivePull(
                    manual: manual,
                    outcome: .empty,
                    summary: lastRemoteSummary,
                    detail: lastRemoteHashDetail,
                    errorMessage: nil
                )
                return
            }

            let remoteIdentity = dto.identityKey
            if !manual && remoteIdentity == lastSyncedIdentityKey {
                consecutivePollFailureCount = 0
                canUseConditionalPoll = true
                lastRemoteOutcomeIsEmpty = false
                if lastRemoteIdentityForSummary != remoteIdentity {
                    lastRemoteIdentityForSummary = remoteIdentity
                    lastRemoteSummary = Self.describeRemoteDto(dto)
                    lastRemoteHashDetail = Self.hashShortDetail(dto.hash)
                }
                recoverConnectionStateIfNeeded(reloadWidget: true)
                recordLivePull(
                    manual: manual,
                    outcome: .unchanged,
                    summary: lastRemoteSummary,
                    detail: lastRemoteHashDetail,
                    errorMessage: nil
                )
                return
            }

            // 检查是否已与当前本机剪贴板内容相同（避免应用首次启动时把已有内容重复刷写）
            if !manual && isAlreadyMatchingLocalPasteboard(dto) {
                lastSyncedIdentityKey = remoteIdentity
                consecutivePollFailureCount = 0
                canUseConditionalPoll = true
                lastRemoteOutcomeIsEmpty = false
                lastRemoteIdentityForSummary = remoteIdentity
                lastRemoteSummary = Self.describeRemoteDto(dto)
                lastRemoteHashDetail = Self.hashShortDetail(dto.hash)
                recoverConnectionStateIfNeeded(reloadWidget: true)
                recordLivePull(
                    manual: manual,
                    outcome: .unchanged,
                    summary: lastRemoteSummary,
                    detail: "与本机剪贴板一致 · \(lastRemoteHashDetail ?? "")",
                    errorMessage: nil
                )
                return
            }

            if dto.type == .text {
                guard config.syncText || manual else {
                    consecutivePollFailureCount = 0
                    canUseConditionalPoll = true
                    lastRemoteOutcomeIsEmpty = false
                    lastRemoteIdentityForSummary = remoteIdentity
                    lastRemoteSummary = Self.describeRemoteDto(dto)
                    lastRemoteHashDetail = "已关闭文本自动同步"
                    recoverConnectionStateIfNeeded(reloadWidget: false)
                    recordLivePull(
                        manual: manual,
                        outcome: .skipped,
                        summary: lastRemoteSummary,
                        detail: lastRemoteHashDetail,
                        errorMessage: nil
                    )
                    return
                }
                if dto.hasData, let remoteSize = dto.size, remoteSize > config.maxFileSizeBytes {
                    lastSyncedIdentityKey = remoteIdentity
                    consecutivePollFailureCount = 0
                    canUseConditionalPoll = true
                    lastRemoteOutcomeIsEmpty = false
                    let msg = "长文本附件超出上限 (\(CryptoHelper.formatByteSize(remoteSize)) > \(config.maxFileSizeMB) MB)"
                    lastRemoteIdentityForSummary = remoteIdentity
                    lastRemoteSummary = Self.describeRemoteDto(dto)
                    lastRemoteHashDetail = msg
                    recordLivePull(
                        manual: manual,
                        outcome: .skipped,
                        summary: lastRemoteSummary,
                        detail: msg,
                        errorMessage: nil
                    )
                    appendLog(direction: "• 系统", summary: "已跳过接收：\(dto.dataName ?? "长文本") — \(msg)")
                    return
                }
                let applied = try await applyRemoteTextProfile(dto, remoteIdentity: remoteIdentity, pullGen: pullGen, client: client)
                consecutivePollFailureCount = 0
                canUseConditionalPoll = true
                lastRemoteOutcomeIsEmpty = false
                lastRemoteIdentityForSummary = remoteIdentity
                lastRemoteSummary = applied.summary
                lastRemoteHashDetail = Self.hashShortDetail(applied.hash)
                recordLivePull(
                    manual: manual,
                    outcome: .updated,
                    summary: applied.summary,
                    detail: "已写入本机剪贴板 · SHA256 \(applied.hash.prefix(12))",
                    errorMessage: nil
                )
            } else if dto.effectiveIsImage {
                guard config.syncImage || manual else {
                    consecutivePollFailureCount = 0
                    canUseConditionalPoll = true
                    lastRemoteOutcomeIsEmpty = false
                    lastRemoteIdentityForSummary = remoteIdentity
                    lastRemoteSummary = Self.describeRemoteDto(dto)
                    lastRemoteHashDetail = "已关闭图片自动同步"
                    recoverConnectionStateIfNeeded(reloadWidget: false)
                    recordLivePull(
                        manual: manual,
                        outcome: .skipped,
                        summary: lastRemoteSummary,
                        detail: lastRemoteHashDetail,
                        errorMessage: nil
                    )
                    return
                }
                if let remoteSize = dto.size, remoteSize > config.maxFileSizeBytes {
                    lastSyncedIdentityKey = remoteIdentity
                    consecutivePollFailureCount = 0
                    canUseConditionalPoll = true
                    lastRemoteOutcomeIsEmpty = false
                    let msg = "图片超出上限 (\(CryptoHelper.formatByteSize(remoteSize)) > \(config.maxFileSizeMB) MB)"
                    lastRemoteIdentityForSummary = remoteIdentity
                    lastRemoteSummary = Self.describeRemoteDto(dto)
                    lastRemoteHashDetail = msg
                    recordLivePull(
                        manual: manual,
                        outcome: .skipped,
                        summary: lastRemoteSummary,
                        detail: msg,
                        errorMessage: nil
                    )
                    appendLog(direction: "• 系统", summary: "已跳过接收：\(dto.dataName ?? dto.text) — \(msg)")
                    return
                }
                let applied = try await applyRemoteImageProfile(dto, remoteIdentity: remoteIdentity, pullGen: pullGen, client: client)
                consecutivePollFailureCount = 0
                canUseConditionalPoll = true
                lastRemoteOutcomeIsEmpty = false
                lastRemoteIdentityForSummary = remoteIdentity
                lastRemoteSummary = applied.summary
                lastRemoteHashDetail = Self.hashShortDetail(applied.hash)
                recordLivePull(
                    manual: manual,
                    outcome: .updated,
                    summary: applied.summary,
                    detail: "已写入本机剪贴板 · SHA256 \(applied.hash.prefix(12))",
                    errorMessage: nil
                )
            } else if dto.type == .file {
                guard config.syncSingleFile || manual else {
                    consecutivePollFailureCount = 0
                    canUseConditionalPoll = true
                    lastRemoteOutcomeIsEmpty = false
                    lastRemoteIdentityForSummary = remoteIdentity
                    lastRemoteSummary = Self.describeRemoteDto(dto)
                    lastRemoteHashDetail = "已关闭单文件自动同步"
                    recoverConnectionStateIfNeeded(reloadWidget: false)
                    recordLivePull(
                        manual: manual,
                        outcome: .skipped,
                        summary: lastRemoteSummary,
                        detail: lastRemoteHashDetail,
                        errorMessage: nil
                    )
                    return
                }
                if let remoteSize = dto.size, remoteSize > config.maxFileSizeBytes {
                    lastSyncedIdentityKey = remoteIdentity
                    consecutivePollFailureCount = 0
                    canUseConditionalPoll = true
                    lastRemoteOutcomeIsEmpty = false
                    let msg = "文件超出上限 (\(CryptoHelper.formatByteSize(remoteSize)) > \(config.maxFileSizeMB) MB)"
                    lastRemoteIdentityForSummary = remoteIdentity
                    lastRemoteSummary = Self.describeRemoteDto(dto)
                    lastRemoteHashDetail = msg
                    recordLivePull(
                        manual: manual,
                        outcome: .skipped,
                        summary: lastRemoteSummary,
                        detail: msg,
                        errorMessage: nil
                    )
                    appendLog(direction: "• 系统", summary: "已跳过接收：\(dto.dataName ?? dto.text) — \(msg)")
                    return
                }
                let applied = try await applyRemoteFileProfile(dto, remoteIdentity: remoteIdentity, manual: manual, pullGen: pullGen, client: client)
                consecutivePollFailureCount = 0
                canUseConditionalPoll = true
                lastRemoteOutcomeIsEmpty = false
                lastRemoteIdentityForSummary = remoteIdentity
                lastRemoteSummary = applied.summary
                lastRemoteHashDetail = Self.hashShortDetail(applied.hash)
                recordLivePull(
                    manual: manual,
                    outcome: .updated,
                    summary: applied.summary,
                    detail: "文件已接收就绪 · SHA256 \(applied.hash.prefix(12))",
                    errorMessage: nil
                )
            } else if dto.type == .group {
                guard config.syncMultiFile || manual else {
                    consecutivePollFailureCount = 0
                    canUseConditionalPoll = true
                    lastRemoteOutcomeIsEmpty = false
                    lastRemoteIdentityForSummary = remoteIdentity
                    lastRemoteSummary = Self.describeRemoteDto(dto)
                    lastRemoteHashDetail = "已关闭多文件自动同步"
                    recoverConnectionStateIfNeeded(reloadWidget: false)
                    recordLivePull(
                        manual: manual,
                        outcome: .skipped,
                        summary: lastRemoteSummary,
                        detail: lastRemoteHashDetail,
                        errorMessage: nil
                    )
                    return
                }
                if let remoteSize = dto.size, remoteSize > config.maxFileSizeBytes {
                    lastSyncedIdentityKey = remoteIdentity
                    consecutivePollFailureCount = 0
                    canUseConditionalPoll = true
                    lastRemoteOutcomeIsEmpty = false
                    let msg = "文件组超出上限 (\(CryptoHelper.formatByteSize(remoteSize)) > \(config.maxFileSizeMB) MB)"
                    lastRemoteIdentityForSummary = remoteIdentity
                    lastRemoteSummary = Self.describeRemoteDto(dto)
                    lastRemoteHashDetail = msg
                    recordLivePull(
                        manual: manual,
                        outcome: .skipped,
                        summary: lastRemoteSummary,
                        detail: msg,
                        errorMessage: nil
                    )
                    appendLog(direction: "• 系统", summary: "已跳过接收文件组：\(msg)")
                    return
                }
                let applied = try await applyRemoteGroupProfile(dto, remoteIdentity: remoteIdentity, manual: manual, pullGen: pullGen, client: client)
                consecutivePollFailureCount = 0
                canUseConditionalPoll = true
                lastRemoteOutcomeIsEmpty = false
                lastRemoteIdentityForSummary = remoteIdentity
                lastRemoteSummary = applied.summary
                lastRemoteHashDetail = Self.hashShortDetail(applied.hash)
                recordLivePull(
                    manual: manual,
                    outcome: .updated,
                    summary: applied.summary,
                    detail: "文件组已接收就绪 · SHA256 \(applied.hash.prefix(12))",
                    errorMessage: nil
                )
            } else {
                lastSyncedIdentityKey = remoteIdentity
                consecutivePollFailureCount = 0
                canUseConditionalPoll = true
                lastRemoteOutcomeIsEmpty = false
                recoverConnectionStateIfNeeded(reloadWidget: false)
                let skippedSummary = "远端为未知类型 \(dto.type.rawValue) (\(dto.text))"
                lastRemoteIdentityForSummary = remoteIdentity
                lastRemoteSummary = skippedSummary
                lastRemoteHashDetail = "不支持的同步类型"
                recordLivePull(
                    manual: manual,
                    outcome: .skipped,
                    summary: skippedSummary,
                    detail: "不支持的同步类型",
                    errorMessage: nil
                )
            }
        } catch is PullSupersededError {
            // 下载期间本机已触发新上传，静默放弃旧拉取结果，避免覆盖用户刚复制的内容
            return
        } catch {
            consecutivePollFailureCount = min(consecutivePollFailureCount + 1, 6)
            canUseConditionalPoll = false
            await client.resetProfileCache()

            let errText = error.localizedDescription
            recordLivePull(
                manual: manual,
                outcome: .error,
                summary: "拉取异常",
                detail: nil,
                errorMessage: errText
            )
            if case WebDavError.httpStatus(-3, _) = error {
                reportLocalError(errText)
            } else {
                markSyncError("轮询拉取失败：\(errText)")
            }
        }
    }

    @discardableResult
    private func applyRemoteTextProfile(
        _ dto: ProfileDto,
        remoteIdentity: String,
        pullGen: UInt64,
        client: WebDavClient
    ) async throws -> (summary: String, hash: String) {
        let finalText: String
        let verifiedHash: String

        if dto.hasData, let dataName = dto.dataName, !dataName.isEmpty {
            let safeName = ZipArchiveHelper.sanitizedFileName(dataName, fallback: "remote_text.txt")
            let tempURL = SharedContainer.tempTransferDirURL.appendingPathComponent("dl_\(UUID().uuidString)_\(safeName)")
            defer {
                if FileManager.default.fileExists(atPath: tempURL.path) {
                    try? FileManager.default.removeItem(at: tempURL)
                }
            }

            try await client.withRetry(retryTimes: config.retryTimes) {
                try await client.downloadTransferFile(fileName: dataName, to: tempURL)
            }

            let attrs = try FileManager.default.attributesOfItem(atPath: tempURL.path)
            let actualSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            if actualSize > config.maxFileSizeBytes {
                lastSyncedIdentityKey = remoteIdentity
                let msg = "下载的长文本附件 \(safeName) (\(CryptoHelper.formatByteSize(actualSize))) 超出上限 \(config.maxFileSizeMB) MB，已拒绝保存"
                throw WebDavError.httpStatus(-3, msg)
            }

            let (actualHash, decodedText) = try await Task.detached(priority: .utility) { () -> (String, String) in
                let hash = try CryptoHelper.sha256UpperHex(fileURL: tempURL)
                let fileData = try Data(contentsOf: tempURL)
                return (hash, String(decoding: fileData, as: UTF8.self))
            }.value

            let expectedFileHash = dto.transferDataHash ?? dto.hash
            if !expectedFileHash.isEmpty && !CryptoHelper.sha256Equal(actualHash, expectedFileHash) {
                throw WebDavError.hashMismatch(expected: expectedFileHash, actual: actualHash)
            }
            finalText = decodedText
            verifiedHash = actualHash
        } else {
            finalText = dto.text
            let actualHash = CryptoHelper.sha256UpperHex(finalText)
            if !dto.hash.isEmpty && !CryptoHelper.sha256Equal(actualHash, dto.hash) {
                throw WebDavError.hashMismatch(expected: dto.hash, actual: actualHash)
            }
            verifiedHash = actualHash
        }

        guard syncGeneration == pullGen else {
            throw PullSupersededError()
        }

        _ = SCTPasteboardMonitor.shared().writeTextSilently(finalText)
        lastSyncedIdentityKey = remoteIdentity

        if config.enableHistory {
            HistoryStore.shared.addTextRecord(
                text: finalText,
                hash: verifiedHash,
                direction: "↓ 下载",
                maxCount: config.clampedMaxHistoryCount
            )
        }

        let snippet = Self.makeSummary(fromText: finalText)
        markSyncSuccess(direction: "↓ 下载", summary: snippet, hash: verifiedHash, isUpload: false)
        return (snippet, verifiedHash)
    }

    @discardableResult
    private func applyRemoteImageProfile(
        _ dto: ProfileDto,
        remoteIdentity: String,
        pullGen: UInt64,
        client: WebDavClient
    ) async throws -> (summary: String, hash: String) {
        guard let dataName = dto.dataName, !dataName.isEmpty else {
            throw WebDavError.emptyData
        }
        let safeName = ZipArchiveHelper.sanitizedFileName(dataName, fallback: "Image.png")
        let tempURL = SharedContainer.tempTransferDirURL.appendingPathComponent("dl_\(UUID().uuidString)_\(safeName)")
        defer {
            if FileManager.default.fileExists(atPath: tempURL.path) {
                try? FileManager.default.removeItem(at: tempURL)
            }
        }

        // 流式下载到临时文件，防止超大图片直接撑爆内存
        try await client.withRetry(retryTimes: config.retryTimes) {
            try await client.downloadTransferFile(fileName: dataName, to: tempURL)
        }

        let attrs = try FileManager.default.attributesOfItem(atPath: tempURL.path)
        let actualSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard actualSize > 0 else {
            throw WebDavError.emptyData
        }

        if actualSize > config.maxFileSizeBytes {
            lastSyncedIdentityKey = remoteIdentity
            let msg = "下载的图片 \(safeName) (\(CryptoHelper.formatByteSize(actualSize))) 超出上限 \(config.maxFileSizeMB) MB，已拒绝保存"
            throw WebDavError.httpStatus(-3, msg)
        }

        let actualContentHash = try await Task.detached(priority: .utility) {
            try CryptoHelper.sha256UpperHex(fileURL: tempURL)
        }.value

        if let expectedTransferHash = dto.transferDataHash, !expectedTransferHash.isEmpty {
            if !CryptoHelper.sha256Equal(actualContentHash, expectedTransferHash) {
                throw WebDavError.hashMismatch(expected: expectedTransferHash, actual: actualContentHash)
            }
        }
        let actualProfileHash = CryptoHelper.combineFileProfileHash(fileName: dataName, contentHashUpper: actualContentHash)
        if !dto.hash.isEmpty && !CryptoHelper.sha256Equal(actualProfileHash, dto.hash) {
            throw WebDavError.hashMismatch(expected: dto.hash, actual: actualProfileHash)
        }

        let imgData = try await Task.detached(priority: .utility) {
            try Data(contentsOf: tempURL)
        }.value

        guard syncGeneration == pullGen else {
            throw PullSupersededError()
        }

        let ok = SCTPasteboardMonitor.shared().writeImageDataSilently(imgData)
        guard ok else {
            throw WebDavError.httpStatus(-2, "图片解码或写入系统剪贴板失败")
        }

        lastSyncedIdentityKey = remoteIdentity

        if config.enableHistory {
            let finalSafeName = ZipArchiveHelper.sanitizedFileName(dataName, fallback: "Image_\(actualContentHash.prefix(12)).png")
            _ = try? await HistoryStore.shared.addFileBasedRecord(
                type: .image,
                hash: actualProfileHash,
                transferDataHash: actualContentHash,
                displayText: finalSafeName,
                fileName: finalSafeName,
                sourceFileURL: tempURL,
                moveSource: true,
                direction: "↓ 下载",
                maxCount: config.clampedMaxHistoryCount
            )
        }

        let sizeStr = CryptoHelper.formatByteSize(actualSize)
        let summary = "[图片] \(dataName) (\(sizeStr))"
        markSyncSuccess(direction: "↓ 下载", summary: summary, hash: actualProfileHash, isUpload: false)
        return (summary, actualProfileHash)
    }

    @discardableResult
    private func applyRemoteFileProfile(
        _ dto: ProfileDto,
        remoteIdentity: String,
        manual: Bool,
        pullGen: UInt64,
        client: WebDavClient
    ) async throws -> (summary: String, hash: String) {
        let rawName = dto.dataName ?? dto.text
        let safeFileName = ZipArchiveHelper.sanitizedFileName(rawName, fallback: "received_file")
        guard let remoteDataName = dto.dataName, !remoteDataName.isEmpty else {
            throw WebDavError.emptyData
        }

        let tempURL = SharedContainer.tempTransferDirURL.appendingPathComponent("dl_\(UUID().uuidString)_\(safeFileName)")
        defer {
            if FileManager.default.fileExists(atPath: tempURL.path) {
                try? FileManager.default.removeItem(at: tempURL)
            }
        }

        try await client.withRetry(retryTimes: config.retryTimes) {
            try await client.downloadTransferFile(fileName: remoteDataName, to: tempURL)
        }

        let attrs = try FileManager.default.attributesOfItem(atPath: tempURL.path)
        let actualSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard actualSize > 0 else {
            throw WebDavError.emptyData
        }

        if actualSize > config.maxFileSizeBytes {
            lastSyncedIdentityKey = remoteIdentity
            let msg = "下载的文件 \(safeFileName) (\(CryptoHelper.formatByteSize(actualSize))) 超出上限 \(config.maxFileSizeMB) MB，已拒绝保存"
            throw WebDavError.httpStatus(-3, msg)
        }

        let actualContentHash = try await Task.detached(priority: .utility) {
            try CryptoHelper.sha256UpperHex(fileURL: tempURL)
        }.value

        if let expectedTransfer = dto.transferDataHash, !expectedTransfer.isEmpty {
            if !CryptoHelper.sha256Equal(actualContentHash, expectedTransfer) {
                throw WebDavError.hashMismatch(expected: expectedTransfer, actual: actualContentHash)
            }
        }
        let actualProfileHash = CryptoHelper.combineFileProfileHash(fileName: remoteDataName, contentHashUpper: actualContentHash)
        if !dto.hash.isEmpty && !CryptoHelper.sha256Equal(actualProfileHash, dto.hash) {
            throw WebDavError.hashMismatch(expected: dto.hash, actual: actualProfileHash)
        }

        guard syncGeneration == pullGen else {
            throw PullSupersededError()
        }

        // 落盘：开启历史记录则直接迁入 history/items/<id>/ 并触发 maxCount 裁剪；关闭历史则写入 received_temp
        var savedRecordID: String?
        var savedTempDirID: String?
        let persistedURL: URL

        if config.enableHistory {
            let record = try await HistoryStore.shared.addFileBasedRecord(
                type: .file,
                hash: actualProfileHash,
                transferDataHash: actualContentHash,
                displayText: safeFileName,
                fileName: safeFileName,
                sourceFileURL: tempURL,
                moveSource: true,
                direction: "↓ 下载",
                maxCount: config.clampedMaxHistoryCount
            )
            savedRecordID = record.id
            persistedURL = record.localFileURL ?? tempURL
        } else {
            let tmp = try await HistoryStore.shared.storeTemporaryReceivedFile(sourceFileURL: tempURL, fileName: safeFileName)
            savedTempDirID = tmp.tempDirID
            persistedURL = tmp.savedFileURL
        }

        lastSyncedIdentityKey = remoteIdentity
        let sizeStr = CryptoHelper.formatByteSize(actualSize)
        let summary = "[文件] \(safeFileName) (\(sizeStr))"
        markSyncSuccess(direction: "↓ 下载", summary: summary, hash: actualProfileHash, isUpload: false)

        if config.notifyOnFileDownloaded || manual {
            presentReceivedFileBanner(
                title: "已接收同步文件",
                subtitle: "\(safeFileName) · \(sizeStr)",
                symbolName: Self.symbolName(forFileName: safeFileName, isGroup: false),
                recordID: savedRecordID,
                tempDirID: savedTempDirID,
                fileURL: persistedURL,
                displayName: safeFileName
            )
        }

        return (summary, actualProfileHash)
    }

    @discardableResult
    private func applyRemoteGroupProfile(
        _ dto: ProfileDto,
        remoteIdentity: String,
        manual: Bool,
        pullGen: UInt64,
        client: WebDavClient
    ) async throws -> (summary: String, hash: String) {
        guard let remoteZipName = dto.dataName, !remoteZipName.isEmpty else {
            throw WebDavError.emptyData
        }
        let safeZipName = ZipArchiveHelper.sanitizedFileName(remoteZipName, fallback: "SyncFiles.zip")

        let tempURL = SharedContainer.tempTransferDirURL.appendingPathComponent("dl_\(UUID().uuidString)_\(safeZipName)")
        defer {
            if FileManager.default.fileExists(atPath: tempURL.path) {
                try? FileManager.default.removeItem(at: tempURL)
            }
        }

        try await client.withRetry(retryTimes: config.retryTimes) {
            try await client.downloadTransferFile(fileName: remoteZipName, to: tempURL)
        }

        let attrs = try FileManager.default.attributesOfItem(atPath: tempURL.path)
        let actualZipSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard actualZipSize > 0 else {
            throw WebDavError.emptyData
        }

        if actualZipSize > config.maxFileSizeBytes {
            lastSyncedIdentityKey = remoteIdentity
            let msg = "下载的文件组压缩包 (\(CryptoHelper.formatByteSize(actualZipSize))) 超出上限 \(config.maxFileSizeMB) MB，已拒绝保存"
            throw WebDavError.httpStatus(-3, msg)
        }

        let actualTransferHash = try await Task.detached(priority: .utility) {
            try CryptoHelper.sha256UpperHex(fileURL: tempURL)
        }.value

        if let expectedTransfer = dto.transferDataHash, !expectedTransfer.isEmpty {
            if !CryptoHelper.sha256Equal(actualTransferHash, expectedTransfer) {
                throw WebDavError.hashMismatch(expected: expectedTransfer, actual: actualTransferHash)
            }
        }

        guard syncGeneration == pullGen else {
            throw PullSupersededError()
        }

        let itemNames = dto.text
            .components(separatedBy: CharacterSet.newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let finalHash = dto.hash.isEmpty ? actualTransferHash : dto.hash.uppercased()
        let displayText = itemNames.isEmpty ? safeZipName : itemNames.joined(separator: "\n")

        var savedRecordID: String?
        var savedTempDirID: String?
        let persistedURL: URL

        if config.enableHistory {
            let record = try await HistoryStore.shared.addFileBasedRecord(
                type: .group,
                hash: finalHash,
                transferDataHash: actualTransferHash,
                displayText: displayText,
                fileName: safeZipName,
                sourceFileURL: tempURL,
                moveSource: true,
                groupFileNames: itemNames.isEmpty ? [safeZipName] : itemNames,
                direction: "↓ 下载",
                maxCount: config.clampedMaxHistoryCount
            )
            savedRecordID = record.id
            persistedURL = record.localFileURL ?? tempURL
        } else {
            let tmp = try await HistoryStore.shared.storeTemporaryReceivedFile(sourceFileURL: tempURL, fileName: safeZipName)
            savedTempDirID = tmp.tempDirID
            persistedURL = tmp.savedFileURL
        }

        lastSyncedIdentityKey = remoteIdentity
        let sizeStr = CryptoHelper.formatByteSize(actualZipSize)
        let countLabel = itemNames.isEmpty ? safeZipName : "\(itemNames.count) 个项目 (\(itemNames.prefix(2).joined(separator: ", ")))"
        let summary = "[文件组] \(countLabel) · \(sizeStr)"
        markSyncSuccess(direction: "↓ 下载", summary: summary, hash: finalHash, isUpload: false)

        if config.notifyOnFileDownloaded || manual {
            let bannerSub = itemNames.isEmpty
                ? "\(safeZipName) · \(sizeStr)"
                : "\(itemNames.count) 个文件 · \(itemNames.first ?? safeZipName) · \(sizeStr)"
            presentReceivedFileBanner(
                title: "已接收同步文件组",
                subtitle: bannerSub,
                symbolName: Self.symbolName(forFileName: safeZipName, isGroup: true),
                recordID: savedRecordID,
                tempDirID: savedTempDirID,
                fileURL: persistedURL,
                displayName: countLabel
            )
        }

        return (summary, finalHash)
    }

    private func isAlreadyMatchingLocalPasteboard(_ dto: ProfileDto) -> Bool {
        let local = SCTPasteboardMonitor.shared().readLightweightPayloadForMatching()
        if dto.type == .text && local.kind == .text, let localText = local.text {
            let localHash = CryptoHelper.sha256UpperHex(localText)
            return CryptoHelper.sha256Equal(localHash, dto.hash)
        }
        if dto.effectiveIsImage && local.kind == .image, let png = local.pngData, let name = dto.dataName {
            let contentHash = CryptoHelper.sha256UpperHex(png)
            if let expectedTransfer = dto.transferDataHash, CryptoHelper.sha256Equal(contentHash, expectedTransfer) {
                return true
            }
            let combined = CryptoHelper.combineFileProfileHash(fileName: name, contentHashUpper: contentHash)
            return CryptoHelper.sha256Equal(combined, dto.hash)
        }
        return false
    }

    // MARK: - CopyLog 风格顶部文件弹窗 + 删除/分享闭环

    private func presentReceivedFileBanner(
        title: String,
        subtitle: String,
        symbolName: String,
        recordID: String?,
        tempDirID: String?,
        fileURL: URL,
        displayName: String
    ) {
        let duration = TimeInterval(config.notificationDurationSeconds)
        SCTFileToastBanner.shared().show(
            title: title,
            subtitle: subtitle,
            symbolName: symbolName,
            durationSeconds: duration,
            onShare: { [weak self] in
                Task { @MainActor in
                    self?.requestShareItems([fileURL])
                }
            },
            onDelete: { [weak self] in
                Task { @MainActor in
                    self?.deleteReceivedFile(
                        recordID: recordID,
                        tempDirID: tempDirID,
                        fileURL: fileURL,
                        displayName: displayName
                    )
                }
            }
        )
    }

    /// 点击弹窗右上角「删除」按钮：同步删除磁盘文件与历史记录，并保持 lastSyncedIdentityKey 防止被下一轮自动拉取重新下载
    func deleteReceivedFile(
        recordID: String?,
        tempDirID: String?,
        fileURL: URL,
        displayName: String
    ) {
        if let rid = recordID, !rid.isEmpty {
            HistoryStore.shared.deleteRecord(id: rid)
        }
        if let tid = tempDirID, !tid.isEmpty {
            HistoryStore.shared.removeTemporaryReceivedDir(tempDirID: tid)
        }
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try? FileManager.default.removeItem(at: fileURL)
        }
        appendLog(direction: "• 系统", summary: "已删除接收的文件：\(displayName)")
        persistStatus(reloadWidget: false)
    }

    func showPreviewFileBanner() {
        let hasValidFile = config.syncSingleFile
        SCTFileToastBanner.shared().show(
            title: "已接收同步文件（预览）",
            subtitle: hasValidFile ? "SyncClipboard_Demo.pdf · 2.4 MB" : "当前已关闭单文件自动接收",
            symbolName: "doc.richtext.fill",
            durationSeconds: TimeInterval(max(4, config.notificationDurationSeconds)),
            onShare: { [weak self] in
                Task { @MainActor in
                    self?.requestShareItems(["SyncClipboard TS 顶部弹窗分享按钮预览"])
                }
            },
            onDelete: { [weak self] in
                Task { @MainActor in
                    self?.appendLog(direction: "• 系统", summary: "已触发顶部弹窗「删除」预览操作")
                    self?.persistStatus(reloadWidget: false)
                }
            }
        )
    }

    func requestShareItems(_ items: [Any]) {
        guard !items.isEmpty else { return }

        // 若包含文件 URL，先确认文件在磁盘真实存在
        for item in items {
            if let url = item as? URL, url.isFileURL, !FileManager.default.fileExists(atPath: url.path) {
                reportLocalError("文件已被删除或不存在，无法分享：\(url.lastPathComponent)")
                return
            }
        }

        Task { @MainActor [weak self] in
            guard let self = self else { return }
            let staged = await Self.prepareShareItemsAsync(items)
            self.presentPreparedShareItems(staged.items, cleanupDirs: staged.cleanupDirs)
        }
    }

    private func presentPreparedShareItems(_ items: [Any], cleanupDirs: [URL]) {
        if UIApplication.shared.applicationState == .active {
            if canFindForegroundPresenter() {
                presentActivityController(items: items, cleanupDirs: cleanupDirs)
            } else {
                // 前台场景若刚好处于上个弹窗 dismiss 过渡中，短暂等待后重试前台弹出，绝不误切到后台悬浮窗
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    guard let self = self else { return }
                    if UIApplication.shared.applicationState == .active,
                       self.topMostPresenterViewController() != nil {
                        self.presentActivityController(items: items, cleanupDirs: cleanupDirs)
                    } else {
                        self.cleanupShareStagingDirs(cleanupDirs)
                        self.appendLog(direction: "• 系统", summary: "当前窗口正忙，已取消本次分享弹窗")
                    }
                }
            }
            return
        }

        // 当前处于后台：直接在当前屏幕上通过全局悬浮分享窗弹出系统分享菜单，不跳转回主程序
        let presentedGlobally = SCTGlobalSharePresenter.shared().present(items: items) { [weak self] _ in
            Task { @MainActor in
                self?.cleanupShareStagingDirs(cleanupDirs)
            }
        }
        if presentedGlobally {
            return
        }

        // 极端降级兜底（例如锁屏或无法建立悬浮窗口）：暂存条目并拉起前台后弹出
        if let oldPayload = pendingSharePayload {
            cleanupShareStagingDirs(oldPayload.cleanupDirs)
        }
        pendingSharePayload = PendingSharePayload(items: items, cleanupDirs: cleanupDirs)
        SCTKeepAliveRuntime.shared().activateAppToForeground { [weak self] ok in
            Task { @MainActor in
                guard let self = self else { return }
                if ok {
                    try? await Task.sleep(nanoseconds: 180_000_000)
                    self.consumePendingShareIfNeeded()
                }
            }
        }
    }

    func consumePendingShareIfNeeded() {
        guard UIApplication.shared.applicationState == .active,
              let payload = pendingSharePayload, !payload.items.isEmpty,
              canFindForegroundPresenter() else {
            return
        }
        pendingSharePayload = nil
        presentActivityController(items: payload.items, cleanupDirs: payload.cleanupDirs)
    }

    private func canFindForegroundPresenter() -> Bool {
        topMostPresenterViewController() != nil
    }

    private func topMostPresenterViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let activeScene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else {
            return nil
        }
        let normalWindows = activeScene.windows.filter {
            $0.windowLevel == .normal && !$0.isHidden && $0.rootViewController != nil
        }
        let keyWin = normalWindows.first { $0.isKeyWindow } ?? normalWindows.first
        guard var top = keyWin?.rootViewController else { return nil }
        if top.isBeingDismissed {
            return nil
        }
        while let presented = top.presentedViewController {
            if presented.isBeingDismissed {
                return nil
            }
            top = presented
        }
        guard top.view.window != nil else {
            return nil
        }
        return top
    }

    private func presentActivityController(items: [Any], cleanupDirs: [URL]) {
        guard let presenter = topMostPresenterViewController() else {
            if let oldPayload = pendingSharePayload {
                cleanupShareStagingDirs(oldPayload.cleanupDirs)
            }
            pendingSharePayload = PendingSharePayload(items: items, cleanupDirs: cleanupDirs)
            return
        }

        // 若已有系统分享面板正在展示，先安全收起并在完成回调中弹出新的分享面板
        if let existingActivity = presenter as? UIActivityViewController,
           let parent = existingActivity.presentingViewController {
            existingActivity.dismiss(animated: false) { [weak self, weak parent] in
                Task { @MainActor in
                    guard let self = self else { return }
                    guard let target = parent, target.view.window != nil, !target.isBeingDismissed else {
                        self.cleanupShareStagingDirs(cleanupDirs)
                        return
                    }
                    self.presentActivityController(items: items, cleanupDirs: cleanupDirs, on: target)
                }
            }
            return
        }

        presentActivityController(items: items, cleanupDirs: cleanupDirs, on: presenter)
    }

    private func presentActivityController(items: [Any], cleanupDirs: [URL], on presenter: UIViewController) {
        let activityVC = UIActivityViewController(activityItems: items, applicationActivities: nil)
        activityVC.completionWithItemsHandler = { [weak self] _, _, _, _ in
            Task { @MainActor in
                self?.cleanupShareStagingDirs(cleanupDirs)
            }
        }
        if let popover = activityVC.popoverPresentationController {
            popover.sourceView = presenter.view
            popover.sourceRect = CGRect(
                x: presenter.view.bounds.midX,
                y: max(60.0, presenter.view.safeAreaInsets.top + 32.0),
                width: 1,
                height: 1
            )
            popover.permittedArrowDirections = [.up]
        }
        presenter.present(activityVC, animated: true)
    }

    private nonisolated static var shareStagingRootURL: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("sct_share", isDirectory: true)
    }

    private static func prepareShareItemsAsync(_ items: [Any]) async -> (items: [Any], cleanupDirs: [URL]) {
        // 仅将需要磁盘链接/复制的 URL 放到后台线程执行，非文件对象直接原样透传
        var indexedFileURLs: [(index: Int, url: URL)] = []
        for (idx, item) in items.enumerated() {
            if let url = item as? URL, url.isFileURL {
                indexedFileURLs.append((idx, url))
            }
        }
        if indexedFileURLs.isEmpty {
            return (items, [])
        }

        let stagedFiles = await Task.detached(priority: .userInitiated) { () -> (replacements: [Int: URL], cleanupDirs: [URL]) in
            let fm = FileManager.default
            var replacements: [Int: URL] = [:]
            var cleanupDirs: [URL] = []

            for entry in indexedFileURLs {
                let sessionDir = Self.shareStagingRootURL.appendingPathComponent(UUID().uuidString, isDirectory: true)
                let stagedURL = sessionDir.appendingPathComponent(entry.url.lastPathComponent)
                do {
                    try fm.createDirectory(at: sessionDir, withIntermediateDirectories: true)
                    do {
                        try fm.linkItem(at: entry.url, to: stagedURL)
                    } catch {
                        try fm.copyItem(at: entry.url, to: stagedURL)
                    }
                    replacements[entry.index] = stagedURL
                    cleanupDirs.append(sessionDir)
                } catch {
                    try? fm.removeItem(at: sessionDir)
                }
            }
            return (replacements, cleanupDirs)
        }.value

        var prepared = items
        for (idx, stagedURL) in stagedFiles.replacements {
            prepared[idx] = stagedURL
        }
        return (prepared, stagedFiles.cleanupDirs)
    }

    private func cleanupShareStagingDirs(_ dirs: [URL]) {
        let fm = FileManager.default
        for dir in dirs where fm.fileExists(atPath: dir.path) {
            try? fm.removeItem(at: dir)
        }
    }

    private func clearAllShareStagingDirs() {
        let fm = FileManager.default
        let root = Self.shareStagingRootURL
        if fm.fileExists(atPath: root.path) {
            try? fm.removeItem(at: root)
        }
        // 同时清扫上次进程异常中止可能遗留的剪贴板文件暂存目录（pb_stage_*）
        let transferRoot = SharedContainer.tempTransferDirURL
        if let entries = try? fm.contentsOfDirectory(at: transferRoot, includingPropertiesForKeys: nil) {
            for entry in entries where entry.lastPathComponent.hasPrefix("pb_stage_") {
                try? fm.removeItem(at: entry)
            }
        }
    }

    // MARK: - 历史记录快捷操作（复制 / 重传 / 分享 / 删除）

    func copyHistoryRecordToClipboard(_ record: ClipboardHistoryRecord) -> Bool {
        switch record.type {
        case .text:
            let full = HistoryStore.shared.readFullText(for: record)
            let ok = SCTPasteboardMonitor.shared().writeTextSilently(full)
            if ok {
                appendLog(direction: "• 系统", summary: "已从历史记录复制文本到剪贴板")
            }
            return ok
        case .image:
            guard let url = record.localFileURL,
                  let data = try? Data(contentsOf: url) else {
                reportLocalError("历史图片文件已不存在")
                return false
            }
            let ok = SCTPasteboardMonitor.shared().writeImageDataSilently(data)
            if ok {
                appendLog(direction: "• 系统", summary: "已从历史记录复制图片到剪贴板")
            }
            return ok
        case .file, .group:
            guard let url = record.localFileURL, FileManager.default.fileExists(atPath: url.path) else {
                reportLocalError("历史文件已不存在")
                return false
            }
            requestShareItems([url])
            return true
        }
    }

    @discardableResult
    func shareHistoryRecord(_ record: ClipboardHistoryRecord) -> (ok: Bool, message: String?) {
        switch record.type {
        case .text:
            let full = HistoryStore.shared.readFullText(for: record)
            requestShareItems([full])
            return (true, nil)
        case .image:
            if let url = record.localFileURL, FileManager.default.fileExists(atPath: url.path) {
                requestShareItems([url])
                return (true, nil)
            } else {
                let msg = "历史图片文件已不存在"
                reportLocalError(msg)
                return (false, msg)
            }
        case .file, .group:
            if let url = record.localFileURL, FileManager.default.fileExists(atPath: url.path) {
                requestShareItems([url])
                return (true, nil)
            } else {
                let msg = "历史文件已不存在"
                reportLocalError(msg)
                return (false, msg)
            }
        }
    }

    @discardableResult
    func reuploadHistoryRecord(_ record: ClipboardHistoryRecord) async -> (ok: Bool, message: String) {
        guard config.isConfigured else {
            let msg = "请先配置 WebDAV 地址"
            reportLocalError(msg)
            return (false, msg)
        }
        switch record.type {
        case .text:
            let full = HistoryStore.shared.readFullText(for: record)
            let ok = await uploadTextProfile(full, force: true)
            return ok ? (true, "已重新上传到云端") : (false, status.lastErrorMessage ?? "重传失败")
        case .image:
            guard let url = record.localFileURL,
                  let data = try? Data(contentsOf: url) else {
                let msg = "历史图片文件已丢失，无法重传"
                reportLocalError(msg)
                return (false, msg)
            }
            let ext = url.pathExtension.isEmpty ? "png" : url.pathExtension.lowercased()
            let ok = await uploadImageProfile(
                data,
                preferredFileName: record.fileName ?? url.lastPathComponent,
                fileExtension: ext,
                force: true
            )
            return ok ? (true, "已重新上传到云端") : (false, status.lastErrorMessage ?? "重传失败")
        case .file:
            guard let url = record.localFileURL, FileManager.default.fileExists(atPath: url.path) else {
                let msg = "历史文件已丢失，无法重传"
                reportLocalError(msg)
                return (false, msg)
            }
            let ok = await uploadSingleFileProfile(fileURL: url, force: true)
            return ok ? (true, "已重新上传到云端") : (false, status.lastErrorMessage ?? "重传失败")
        case .group:
            guard let zipURL = record.localFileURL, FileManager.default.fileExists(atPath: zipURL.path) else {
                let msg = "历史文件组归档已丢失，无法重传"
                reportLocalError(msg)
                return (false, msg)
            }
            let ok = await reuploadGroupArchiveRecord(record, zipURL: zipURL)
            return ok ? (true, "已重新上传到云端") : (false, status.lastErrorMessage ?? "重传失败")
        }
    }

    @discardableResult
    private func reuploadGroupArchiveRecord(_ record: ClipboardHistoryRecord, zipURL: URL) async -> Bool {
        syncGeneration &+= 1
        let zipName = record.fileName ?? zipURL.lastPathComponent
        let attrs = try? FileManager.default.attributesOfItem(atPath: zipURL.path)
        let zipSize = (attrs?[.size] as? NSNumber)?.int64Value ?? record.sizeBytes
        if zipSize > config.maxFileSizeBytes {
            reportLocalError("重传文件组失败：归档大小 \(CryptoHelper.formatByteSize(zipSize)) 超出上限 \(config.maxFileSizeMB) MB")
            return false
        }

        do {
            let transferHash: String
            if let existingTransfer = record.transferDataHash, !existingTransfer.isEmpty {
                transferHash = existingTransfer
            } else {
                transferHash = try await Task.detached(priority: .utility) {
                    try CryptoHelper.sha256UpperHex(fileURL: zipURL)
                }.value
            }

            await syncGate.acquire()
            defer { syncGate.release() }

            let client = self.webDavClient
            try await cleanupPreviousRemoteFilesIfNeeded(using: client)
            try await client.withRetry(retryTimes: config.retryTimes) {
                try await client.putTransferFile(fileName: zipName, fromFile: zipURL)
            }
            let dto = ProfileDto(
                type: .group,
                hash: record.hash,
                text: record.text,
                hasData: true,
                dataName: zipName,
                transferDataHash: transferHash,
                size: record.sizeBytes,
                syncedAt: ProfileDto.iso8601Now()
            )
            try await client.withRetry(retryTimes: config.retryTimes) {
                try await client.putProfileDto(dto)
            }
            lastSyncedIdentityKey = record.identityKey
            markSyncSuccess(direction: "↑ 上传", summary: "[文件组] 重传 \(zipName)", hash: record.hash, isUpload: true)
            return true
        } catch {
            markSyncError("重传文件组失败：\(error.localizedDescription)")
            return false
        }
    }

    // MARK: - 全局通知监听 & 验证码自动识别上传

    func reconnectBulletinMonitor() {
        guard config.autoUploadOTP else { return }
        SCTBulletinMonitor.shared().reconnectIfNeeded()
    }

    private func syncBulletinMonitorState() {
        if config.autoUploadOTP {
            SCTBulletinMonitor.shared().startMonitoring(
                bulletinHandler: { [weak self] payload in
                    Task { @MainActor in
                        await self?.handleIncomingBulletin(payload)
                    }
                },
                stateHandler: { [weak self] state, detail in
                    Task { @MainActor in
                        guard let self = self else { return }
                        self.bulletinConnectionState = state
                        if let detail = detail, !detail.isEmpty {
                            self.bulletinStatusDetail = detail
                        } else {
                            switch state {
                            case .connected:
                                self.bulletinStatusDetail = "已连接系统通知流"
                            case .connecting:
                                self.bulletinStatusDetail = "正在连接通知服务…"
                            case .unavailable:
                                self.bulletinStatusDetail = "通知通道不可用"
                            case .stopped:
                                self.bulletinStatusDetail = "未开启"
                            @unknown default:
                                self.bulletinStatusDetail = "未知状态"
                            }
                        }
                    }
                }
            )
        } else {
            SCTBulletinMonitor.shared().stopMonitoring()
            bulletinConnectionState = .stopped
            bulletinStatusDetail = "未开启"
        }
    }

    private func handleIncomingBulletin(_ payload: SCTBulletinPayload) async {
        guard config.autoUploadOTP else { return }

        let now = Date().timeIntervalSince1970
        recentBulletinIDs.removeAll { now - $0.time > 120.0 }

        if !payload.bulletinID.isEmpty {
            if recentBulletinIDs.contains(where: { $0.id == payload.bulletinID }) {
                return
            }
            recentBulletinIDs.append((id: payload.bulletinID, time: now))
        }

        let result = OTPExtractor.extract(
            title: payload.title,
            subtitle: payload.subtitle,
            message: payload.message,
            bundleID: payload.sectionID,
            config: config
        )

        guard let code = result.code, !code.isEmpty else { return }

        recentOTPCodes.removeAll { now - $0.time > 60.0 }
        if recentOTPCodes.contains(where: { $0.code == code }) {
            return
        }
        recentOTPCodes.append((code: code, time: now))

        let sourceName = Self.displayName(forBundleID: payload.sectionID)
        lastCapturedOTPCode = code
        lastCapturedOTPSource = sourceName
        lastCapturedOTPTime = now
        totalOTPCapturedCount += 1

        if config.otpWriteLocalPasteboard {
            _ = SCTPasteboardMonitor.shared().writeTextSilently(code)
        }

        var cloudUploadAttempted = false
        var cloudUploadSucceeded = false
        if config.isConfigured && config.syncEnabled {
            cloudUploadAttempted = true
            cloudUploadSucceeded = await uploadTextProfile(
                code,
                force: true,
                logDirection: "↑ 验证码",
                summaryOverride: "[验证码] \(code) · \(sourceName)",
                minimumRetryTimes: 2
            )
        } else {
            appendLog(direction: "↑ 验证码", summary: "[验证码] \(code) · \(sourceName)（已写入本机，未启用云端同步）")
            persistStatus(reloadWidget: false)
        }

        if config.otpShowTopBanner {
            let bannerTitle: String
            let bannerSymbol: String
            if cloudUploadAttempted {
                if cloudUploadSucceeded {
                    bannerTitle = "已自动同步验证码"
                    bannerSymbol = "key.fill"
                } else {
                    bannerTitle = config.otpWriteLocalPasteboard ? "验证码云端上传失败（已写本机）" : "验证码云端上传失败"
                    bannerSymbol = "exclamationmark.triangle.fill"
                }
            } else {
                bannerTitle = config.otpWriteLocalPasteboard ? "已识别验证码（仅写入本机）" : "已识别验证码（未开启云端同步）"
                bannerSymbol = "key.fill"
            }

            SCTFileToastBanner.shared().show(
                title: bannerTitle,
                subtitle: "\(code) · 来自 \(sourceName)",
                symbolName: bannerSymbol,
                durationSeconds: 3.0,
                onShare: nil,
                onDelete: nil
            )
        }
    }

    private static func displayName(forBundleID bundleID: String) -> String {
        let lower = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "":
            return "系统通知"
        case "com.apple.mobilesms", "com.apple.messages":
            return "信息"
        case "com.apple.mobilemail":
            return "邮件"
        case "com.tencent.xin":
            return "微信"
        case "com.tencent.mqq":
            return "QQ"
        case "com.google.gmail":
            return "Gmail"
        case "com.microsoft.office.outlook":
            return "Outlook"
        case "com.alipay.iphoneclient":
            return "支付宝"
        case "com.taobao.taobao4iphone":
            return "淘宝"
        case "com.jd.jdmall":
            return "京东"
        default:
            return bundleID
        }
    }

    // MARK: - 测试连接与状态记录

    func testWebDavConnection() async -> Result<String, Error> {
        isTestingConnection = true
        defer { isTestingConnection = false }

        let tempClient = WebDavClient(config: config)
        do {
            let msg = try await tempClient.testAndInitializeDirectories()
            appendLog(direction: "• 系统", summary: msg)
            status.lastErrorMessage = nil
            if config.syncEnabled {
                status.connectionState = "运行中"
            }
            SCTOverlayIndicator.shared().setWarningState(false)
            persistStatus(reloadWidget: true)
            return .success(msg)
        } catch {
            markSyncError("连接测试失败：\(error.localizedDescription)")
            return .failure(error)
        }
    }

    func clearLogs() {
        status.recentLogs.removeAll()
        persistStatus(reloadWidget: false)
    }

    func clearLivePullHistory() {
        LivePullMonitorStore.shared.clear()
    }

    private func recoverConnectionStateIfNeeded(reloadWidget: Bool) {
        let targetState = config.syncEnabled ? "运行中" : "已暂停"
        let stateChanged = (status.connectionState != targetState)
        if stateChanged || status.lastErrorMessage != nil {
            status.connectionState = targetState
            status.lastErrorMessage = nil
            SCTOverlayIndicator.shared().setWarningState(false)
            persistStatus(reloadWidget: reloadWidget || stateChanged)
        }
    }

    private func recordLivePull(
        manual: Bool,
        outcome: LivePullOutcome,
        summary: String,
        detail: String?,
        errorMessage: String?
    ) {
        pullSequenceCounter += 1
        LivePullMonitorStore.shared.record(
            sequence: pullSequenceCounter,
            manual: manual,
            outcome: outcome,
            summary: summary,
            detail: detail,
            errorMessage: errorMessage
        )
    }

    private static func symbolName(forFileName name: String, isGroup: Bool) -> String {
        if isGroup { return "folder.fill" }
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "zip", "rar", "7z", "tar", "gz", "bz2", "xz":
            return "doc.zipper"
        case "pdf", "doc", "docx", "rtf", "pages":
            return "doc.richtext.fill"
        case "txt", "md", "log", "json", "xml", "yml", "yaml", "csv":
            return "doc.text.fill"
        case "mp3", "wav", "m4a", "flac", "aac", "ogg":
            return "music.note"
        case "mp4", "mov", "mkv", "avi", "webm":
            return "film.fill"
        case "ipa", "tipa", "deb", "apk", "exe", "dmg", "msi":
            return "shippingbox.fill"
        default:
            return "doc.fill"
        }
    }

    private static func describeRemoteDto(_ dto: ProfileDto) -> String {
        if dto.type == .text {
            if dto.hasData, let dataName = dto.dataName, !dataName.isEmpty {
                let preview = makeSummary(fromText: dto.text)
                return preview.isEmpty ? "[长文本] \(dataName)" : "[长文本] \(preview)"
            }
            return "[文本] \(makeSummary(fromText: dto.text))"
        }
        if dto.effectiveIsImage {
            let name = dto.dataName ?? (dto.text.isEmpty ? "Image" : dto.text)
            if let size = dto.size, size > 0 {
                return "[图片] \(name) (\(CryptoHelper.formatByteSize(size)))"
            }
            return "[图片] \(name)"
        }
        if dto.type == .file {
            let name = dto.dataName ?? (dto.text.isEmpty ? "File" : dto.text)
            if let size = dto.size, size > 0 {
                return "[文件] \(name) (\(CryptoHelper.formatByteSize(size)))"
            }
            return "[文件] \(name)"
        }
        if dto.type == .group {
            let items = dto.text.components(separatedBy: CharacterSet.newlines).filter { !$0.isEmpty }
            let countDesc = items.isEmpty ? (dto.dataName ?? "文件组") : "\(items.count) 个文件"
            if let size = dto.size, size > 0 {
                return "[文件组] \(countDesc) (\(CryptoHelper.formatByteSize(size)))"
            }
            return "[文件组] \(countDesc)"
        }
        return "[\(dto.type.rawValue)] \(dto.text)"
    }

    private static func hashShortDetail(_ hash: String) -> String? {
        guard !hash.isEmpty else { return nil }
        return "SHA256: \(hash.prefix(12))"
    }

    private func markSyncSuccess(direction: String, summary: String, hash: String, isUpload: Bool) {
        status.connectionState = config.syncEnabled ? "运行中" : "已暂停"
        status.lastSyncTime = Date().timeIntervalSince1970
        status.lastSyncDirection = direction
        status.lastContentSummary = summary
        status.lastProfileHash = hash
        status.lastErrorMessage = nil
        if isUpload {
            status.totalPushedCount += 1
            consecutivePollFailureCount = 0
            canUseConditionalPoll = true
            lastRemoteOutcomeIsEmpty = false
            lastRemoteIdentityForSummary = lastSyncedIdentityKey
            lastRemoteSummary = summary
            lastRemoteHashDetail = Self.hashShortDetail(hash)
        } else {
            status.totalPulledCount += 1
        }

        SCTOverlayIndicator.shared().setWarningState(false)
        SCTOverlayIndicator.shared().pulseSyncFlash()

        appendLog(direction: direction, summary: summary, detail: "SHA256: \(hash.prefix(16))...")
        persistStatus(reloadWidget: true)
    }

    /// 记录本地业务错误（例如文件不存在、超出大小上限），不污染 WebDAV 全局连接状态与呼吸绿点告警色
    private func reportLocalError(_ message: String) {
        status.lastErrorMessage = message
        if status.recentLogs.first?.direction == "! 错误" && status.recentLogs.first?.summary == message {
            status.recentLogs[0].timestamp = Date().timeIntervalSince1970
        } else {
            appendLog(direction: "! 错误", summary: message)
        }
        persistStatus(reloadWidget: false)
    }

    private func markSyncError(_ message: String) {
        let stateChanged = (status.connectionState != "连接异常")
        status.connectionState = "连接异常"
        status.lastErrorMessage = message
        SCTOverlayIndicator.shared().setWarningState(true)
        if status.recentLogs.first?.direction == "! 错误" && status.recentLogs.first?.summary == message {
            status.recentLogs[0].timestamp = Date().timeIntervalSince1970
        } else {
            appendLog(direction: "! 错误", summary: message)
        }
        persistStatus(reloadWidget: stateChanged)
    }

    private func appendLog(direction: String, summary: String, detail: String? = nil) {
        let entry = SyncLogEntry(direction: direction, summary: summary, detail: detail)
        status.recentLogs.insert(entry, at: 0)
        if status.recentLogs.count > 40 {
            status.recentLogs = Array(status.recentLogs.prefix(40))
        }
    }

    private func persistStatus(reloadWidget: Bool) {
        status.pid = getpid()
        status.lastHeartbeat = Date().timeIntervalSince1970
        let snapshot = status
        statusIOQueue.async {
            snapshot.save()
        }
        if reloadWidget {
            let widgetSig = "\(status.connectionState)|\(status.lastContentSummary)|\(Int(status.lastSyncTime ?? 0))"
            if widgetSig != lastWidgetReloadSignature {
                lastWidgetReloadSignature = widgetSig
                needsForegroundExitWidgetRefresh = true
                WidgetCenter.shared.reloadTimelines(ofKind: AppConstants.widgetKind)
            }
        }
    }

    private static func makeSummary(fromText text: String) -> String {
        let head = String(text.prefix(256))
        let cleaned = head
            .replacingOccurrences(of: "\r\n", with: " ↵ ")
            .replacingOccurrences(of: "\n", with: " ↵ ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.count <= 48 && head.utf8.count == text.utf8.count {
            return cleaned
        }
        return String(cleaned.prefix(48)) + "… (\(text.count)字)"
    }
}
