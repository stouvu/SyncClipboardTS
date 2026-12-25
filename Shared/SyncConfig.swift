import Foundation

enum OTPNotificationFilterMode: String, Codable, CaseIterable, Equatable {
    case all = "all"
    case messagesAndMail = "messagesAndMail"
    case customBlacklist = "customBlacklist"

    var displayName: String {
        switch self {
        case .all:
            return "全部通知"
        case .messagesAndMail:
            return "仅信息与邮件"
        case .customBlacklist:
            return "排除指定应用"
        }
    }
}

struct SyncConfig: Codable, Equatable {
    // WebDAV 连接配置
    var webDavURL: String = ""
    var username: String = ""
    var password: String = ""
    var allowInsecureSSL: Bool = false

    // 同步行为配置（对齐原版 SyncClipboard SyncConfig.cs）
    var syncEnabled: Bool = true
    var autoPull: Bool = true
    var autoPush: Bool = true
    var syncText: Bool = true
    var syncImage: Bool = true
    var syncSingleFile: Bool = true
    var syncMultiFile: Bool = true
    var maxFileSizeMB: Int = AppConstants.defaultMaxFileSizeMB
    var retryTimes: Int = 3
    var timeoutSeconds: Int = 100
    var pollIntervalSeconds: Double = 2.5

    // 顶部弹窗配置（对齐原版 NotifyOnDownloaded & NotificationDurationSeconds）
    var notifyOnFileDownloaded: Bool = true
    var notificationDurationSeconds: Int = 6

    // 历史记录配置（对齐原版 HistoryConfig.cs，MaxItemCount 限制最大 100）
    var enableHistory: Bool = true
    var maxHistoryCount: Int = AppConstants.maxAllowedHistoryCount

    /// 是否将超过 10240 字的长文本直接内联在 SyncClipboard.json 中而不拆分为 .txt 附件。
    /// 注：无论开关与否，type 始终为 "Text"，电脑端 SyncClipboard 均会还原为纯文本而非文件。
    var inlineLongText: Bool = true

    /// 推送新剪贴板前自动清理远端 /file/ 目录中的历史附件（对齐原版 DeletePreviousFilesOnPush）
    var deletePreviousFilesOnPush: Bool = true

    /// 精细逐个删除远端 /file/ 下文件（对齐原版 PreciseDelete；关闭时直接删除并重建 /file 目录）
    var preciseDelete: Bool = false

    /// 辅助静音音频保活（主保活已由 FBSystemShellInitialize 承担，此项作为极端场景可选双保险）
    var enableSilentAudioBackup: Bool = false

    // 左下角全局存活呼吸绿点配置
    var indicatorEnabled: Bool = true
    var indicatorFollowOrientation: Bool = true
    var indicatorOffsetX: Double = 18.0
    var indicatorOffsetY: Double = 18.0
    var indicatorSize: Double = 8.0
    var indicatorMaxOpacity: Double = 0.85
    var indicatorHideWhenLocked: Bool = true

    // 全局通知验证码自动识别与上传配置
    var autoUploadOTP: Bool = false
    var otpWriteLocalPasteboard: Bool = true
    var otpShowTopBanner: Bool = true
    var otpExcludePickupCodes: Bool = true
    var otpFilterMode: OTPNotificationFilterMode = .all
    var otpExcludedBundleIDs: String = ""
    var otpCustomRegex: String = ""
    var otpCustomRegexOverrideBuiltin: Bool = false

    enum CodingKeys: String, CodingKey {
        case webDavURL
        case username
        case password
        case allowInsecureSSL
        case syncEnabled
        case autoPull
        case autoPush
        case syncText
        case syncImage
        case syncSingleFile
        case syncMultiFile
        case maxFileSizeMB
        case retryTimes
        case timeoutSeconds
        case pollIntervalSeconds
        case notifyOnFileDownloaded
        case notificationDurationSeconds
        case enableHistory
        case maxHistoryCount
        case inlineLongText
        case deletePreviousFilesOnPush
        case preciseDelete
        case enableSilentAudioBackup
        case indicatorEnabled
        case indicatorFollowOrientation
        case indicatorOffsetX
        case indicatorOffsetY
        case indicatorSize
        case indicatorMaxOpacity
        case indicatorHideWhenLocked
        case autoUploadOTP
        case otpWriteLocalPasteboard
        case otpShowTopBanner
        case otpExcludePickupCodes
        case otpFilterMode
        case otpExcludedBundleIDs
        case otpCustomRegex
        case otpCustomRegexOverrideBuiltin
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = SyncConfig()
        webDavURL = try c.decodeIfPresent(String.self, forKey: .webDavURL) ?? defaults.webDavURL
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? defaults.username
        password = try c.decodeIfPresent(String.self, forKey: .password) ?? defaults.password
        allowInsecureSSL = try c.decodeIfPresent(Bool.self, forKey: .allowInsecureSSL) ?? defaults.allowInsecureSSL

        syncEnabled = try c.decodeIfPresent(Bool.self, forKey: .syncEnabled) ?? defaults.syncEnabled
        autoPull = try c.decodeIfPresent(Bool.self, forKey: .autoPull) ?? defaults.autoPull
        autoPush = try c.decodeIfPresent(Bool.self, forKey: .autoPush) ?? defaults.autoPush
        syncText = try c.decodeIfPresent(Bool.self, forKey: .syncText) ?? defaults.syncText
        syncImage = try c.decodeIfPresent(Bool.self, forKey: .syncImage) ?? defaults.syncImage
        syncSingleFile = try c.decodeIfPresent(Bool.self, forKey: .syncSingleFile) ?? defaults.syncSingleFile
        syncMultiFile = try c.decodeIfPresent(Bool.self, forKey: .syncMultiFile) ?? defaults.syncMultiFile

        let rawMaxSizeMB = try c.decodeIfPresent(Int.self, forKey: .maxFileSizeMB) ?? defaults.maxFileSizeMB
        maxFileSizeMB = max(1, min(200, rawMaxSizeMB))

        let rawRetry = try c.decodeIfPresent(Int.self, forKey: .retryTimes) ?? defaults.retryTimes
        retryTimes = max(0, min(5, rawRetry))

        let rawTimeout = try c.decodeIfPresent(Int.self, forKey: .timeoutSeconds) ?? defaults.timeoutSeconds
        timeoutSeconds = max(15, min(300, rawTimeout))

        let rawPoll = try c.decodeIfPresent(Double.self, forKey: .pollIntervalSeconds) ?? defaults.pollIntervalSeconds
        pollIntervalSeconds = max(0.5, min(60.0, rawPoll))

        notifyOnFileDownloaded = try c.decodeIfPresent(Bool.self, forKey: .notifyOnFileDownloaded) ?? defaults.notifyOnFileDownloaded
        let rawDuration = try c.decodeIfPresent(Int.self, forKey: .notificationDurationSeconds) ?? defaults.notificationDurationSeconds
        notificationDurationSeconds = max(0, min(30, rawDuration))

        enableHistory = try c.decodeIfPresent(Bool.self, forKey: .enableHistory) ?? defaults.enableHistory
        let rawMaxHistory = try c.decodeIfPresent(Int.self, forKey: .maxHistoryCount) ?? defaults.maxHistoryCount
        maxHistoryCount = max(1, min(AppConstants.maxAllowedHistoryCount, rawMaxHistory))

        inlineLongText = try c.decodeIfPresent(Bool.self, forKey: .inlineLongText) ?? defaults.inlineLongText
        deletePreviousFilesOnPush = try c.decodeIfPresent(Bool.self, forKey: .deletePreviousFilesOnPush) ?? defaults.deletePreviousFilesOnPush
        preciseDelete = try c.decodeIfPresent(Bool.self, forKey: .preciseDelete) ?? defaults.preciseDelete
        enableSilentAudioBackup = try c.decodeIfPresent(Bool.self, forKey: .enableSilentAudioBackup) ?? defaults.enableSilentAudioBackup

        indicatorEnabled = try c.decodeIfPresent(Bool.self, forKey: .indicatorEnabled) ?? defaults.indicatorEnabled
        indicatorFollowOrientation = try c.decodeIfPresent(Bool.self, forKey: .indicatorFollowOrientation) ?? defaults.indicatorFollowOrientation
        indicatorOffsetX = try c.decodeIfPresent(Double.self, forKey: .indicatorOffsetX) ?? defaults.indicatorOffsetX
        indicatorOffsetY = try c.decodeIfPresent(Double.self, forKey: .indicatorOffsetY) ?? defaults.indicatorOffsetY
        indicatorSize = try c.decodeIfPresent(Double.self, forKey: .indicatorSize) ?? defaults.indicatorSize
        indicatorMaxOpacity = try c.decodeIfPresent(Double.self, forKey: .indicatorMaxOpacity) ?? defaults.indicatorMaxOpacity
        indicatorHideWhenLocked = try c.decodeIfPresent(Bool.self, forKey: .indicatorHideWhenLocked) ?? defaults.indicatorHideWhenLocked

        autoUploadOTP = try c.decodeIfPresent(Bool.self, forKey: .autoUploadOTP) ?? defaults.autoUploadOTP
        otpWriteLocalPasteboard = try c.decodeIfPresent(Bool.self, forKey: .otpWriteLocalPasteboard) ?? defaults.otpWriteLocalPasteboard
        otpShowTopBanner = try c.decodeIfPresent(Bool.self, forKey: .otpShowTopBanner) ?? defaults.otpShowTopBanner
        otpExcludePickupCodes = try c.decodeIfPresent(Bool.self, forKey: .otpExcludePickupCodes) ?? defaults.otpExcludePickupCodes
        otpFilterMode = try c.decodeIfPresent(OTPNotificationFilterMode.self, forKey: .otpFilterMode) ?? defaults.otpFilterMode
        otpExcludedBundleIDs = try c.decodeIfPresent(String.self, forKey: .otpExcludedBundleIDs) ?? defaults.otpExcludedBundleIDs
        otpCustomRegex = try c.decodeIfPresent(String.self, forKey: .otpCustomRegex) ?? defaults.otpCustomRegex
        otpCustomRegexOverrideBuiltin = try c.decodeIfPresent(Bool.self, forKey: .otpCustomRegexOverrideBuiltin) ?? defaults.otpCustomRegexOverrideBuiltin
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(webDavURL, forKey: .webDavURL)
        try c.encode(username, forKey: .username)
        // password 交由 CredentialStore（Keychain / 加密存储）单独持久化，绝不写入明文 config.json
        try c.encode(allowInsecureSSL, forKey: .allowInsecureSSL)

        try c.encode(syncEnabled, forKey: .syncEnabled)
        try c.encode(autoPull, forKey: .autoPull)
        try c.encode(autoPush, forKey: .autoPush)
        try c.encode(syncText, forKey: .syncText)
        try c.encode(syncImage, forKey: .syncImage)
        try c.encode(syncSingleFile, forKey: .syncSingleFile)
        try c.encode(syncMultiFile, forKey: .syncMultiFile)
        try c.encode(maxFileSizeMB, forKey: .maxFileSizeMB)
        try c.encode(retryTimes, forKey: .retryTimes)
        try c.encode(timeoutSeconds, forKey: .timeoutSeconds)
        try c.encode(pollIntervalSeconds, forKey: .pollIntervalSeconds)

        try c.encode(notifyOnFileDownloaded, forKey: .notifyOnFileDownloaded)
        try c.encode(notificationDurationSeconds, forKey: .notificationDurationSeconds)

        try c.encode(enableHistory, forKey: .enableHistory)
        try c.encode(maxHistoryCount, forKey: .maxHistoryCount)

        try c.encode(inlineLongText, forKey: .inlineLongText)
        try c.encode(deletePreviousFilesOnPush, forKey: .deletePreviousFilesOnPush)
        try c.encode(preciseDelete, forKey: .preciseDelete)
        try c.encode(enableSilentAudioBackup, forKey: .enableSilentAudioBackup)

        try c.encode(indicatorEnabled, forKey: .indicatorEnabled)
        try c.encode(indicatorFollowOrientation, forKey: .indicatorFollowOrientation)
        try c.encode(indicatorOffsetX, forKey: .indicatorOffsetX)
        try c.encode(indicatorOffsetY, forKey: .indicatorOffsetY)
        try c.encode(indicatorSize, forKey: .indicatorSize)
        try c.encode(indicatorMaxOpacity, forKey: .indicatorMaxOpacity)
        try c.encode(indicatorHideWhenLocked, forKey: .indicatorHideWhenLocked)

        try c.encode(autoUploadOTP, forKey: .autoUploadOTP)
        try c.encode(otpWriteLocalPasteboard, forKey: .otpWriteLocalPasteboard)
        try c.encode(otpShowTopBanner, forKey: .otpShowTopBanner)
        try c.encode(otpExcludePickupCodes, forKey: .otpExcludePickupCodes)
        try c.encode(otpFilterMode, forKey: .otpFilterMode)
        try c.encode(otpExcludedBundleIDs, forKey: .otpExcludedBundleIDs)
        try c.encode(otpCustomRegex, forKey: .otpCustomRegex)
        try c.encode(otpCustomRegexOverrideBuiltin, forKey: .otpCustomRegexOverrideBuiltin)
    }

    var clampedMaxHistoryCount: Int {
        max(1, min(AppConstants.maxAllowedHistoryCount, maxHistoryCount))
    }

    var maxFileSizeBytes: Int64 {
        Int64(max(1, min(200, maxFileSizeMB))) * 1024 * 1024
    }

    var normalizedBaseURL: String {
        var trimmed = webDavURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed
    }

    var isConfigured: Bool {
        guard let url = URL(string: normalizedBaseURL),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else {
            return false
        }
        return true
    }

    static func load() -> SyncConfig {
        let url = SharedContainer.configFileURL
        guard let data = try? Data(contentsOf: url),
              var decoded = try? JSONDecoder().decode(SyncConfig.self, from: data) else {
            var fallback = SyncConfig()
            if let storedPassword = CredentialStore.loadPassword() {
                fallback.password = storedPassword
            }
            return fallback
        }

        if !decoded.password.isEmpty {
            // 兼容旧版明文配置：自动迁移密码至安全存储并清除 config.json 中的明文密码
            CredentialStore.savePassword(decoded.password)
            decoded.saveConfigJSONOnly()
        } else if let storedPassword = CredentialStore.loadPassword() {
            decoded.password = storedPassword
        }
        return decoded
    }

    func save() {
        var sanitized = self
        sanitized.maxHistoryCount = clampedMaxHistoryCount
        sanitized.maxFileSizeMB = max(1, min(200, sanitized.maxFileSizeMB))
        sanitized.retryTimes = max(0, min(5, sanitized.retryTimes))
        sanitized.timeoutSeconds = max(15, min(300, sanitized.timeoutSeconds))
        sanitized.pollIntervalSeconds = max(0.5, min(60.0, sanitized.pollIntervalSeconds))
        sanitized.notificationDurationSeconds = max(0, min(30, sanitized.notificationDurationSeconds))

        CredentialStore.savePassword(sanitized.password)
        sanitized.saveConfigJSONOnly()
    }

    private func saveConfigJSONOnly() {
        let url = SharedContainer.configFileURL
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(self) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
