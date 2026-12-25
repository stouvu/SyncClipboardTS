import Foundation
import WidgetKit
import AppIntents

enum WidgetWakeHelper {
    /// 检查主程序是否存活；若未存活（如设备刚重启进入桌面）则立即静默拉起，若已存活则直接投递 Darwin 通知
    static func dispatchActionOrWake(_ action: PendingCommandAction) async {
        CommandQueueStore.enqueue(action)

        let snapshot = RuntimeStatusSnapshot.load()
        let pidAlive = SCTWidgetLauncher.isProcessRunning(pid: snapshot.pid) && snapshot.isProcessAliveEstimate

        if pidAlive {
            SCTWidgetLauncher.postDarwinNotification(AppConstants.commandDarwinNotification)
            // 留出短暂窗口让主程序更新状态文件再返回刷新小组件
            try? await Task.sleep(nanoseconds: 350_000_000)
            return
        }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            SCTWidgetLauncher.wakeHostAppInBackground(AppConstants.appBundleID) { _, _ in
                SCTWidgetLauncher.postDarwinNotification(AppConstants.commandDarwinNotification)
                continuation.resume()
            }
        }
        try? await Task.sleep(nanoseconds: 600_000_000)
    }

    /// Timeline 刷新时的伪开机自启看门狗检查
    static func ensureHostAliveOnTimelineLoad(completion: @escaping (Bool) -> Void) {
        let snapshot = RuntimeStatusSnapshot.load()
        let pidAlive = SCTWidgetLauncher.isProcessRunning(pid: snapshot.pid) && snapshot.isProcessAliveEstimate
        if pidAlive {
            completion(true)
            return
        }

        CommandQueueStore.enqueue(.wakeOnly, onlyIfEmpty: true)
        SCTWidgetLauncher.wakeHostAppInBackground(AppConstants.appBundleID) { ok, _ in
            completion(ok)
        }
    }
}

@available(iOS 16.0, *)
struct PullNowWidgetIntent: AppIntent {
    static var title: LocalizedStringResource = "立即拉取剪贴板"
    static var description = IntentDescription("静默唤醒后台并从 WebDAV 拉取最新剪贴板")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult {
        await WidgetWakeHelper.dispatchActionOrWake(.pullNow)
        return .result()
    }
}

@available(iOS 16.0, *)
struct PushNowWidgetIntent: AppIntent {
    static var title: LocalizedStringResource = "立即上传剪贴板"
    static var description = IntentDescription("静默唤醒后台并将当前本机剪贴板上传到 WebDAV")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult {
        await WidgetWakeHelper.dispatchActionOrWake(.pushNow)
        return .result()
    }
}

@available(iOS 16.0, *)
struct WakeKeepAliveWidgetIntent: AppIntent {
    static var title: LocalizedStringResource = "唤醒后台守护"
    static var description = IntentDescription("检查并在后台静默拉起 SyncClipboard TS 服务")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult {
        await WidgetWakeHelper.dispatchActionOrWake(.wakeOnly)
        return .result()
    }
}
