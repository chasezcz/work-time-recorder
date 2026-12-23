import AppKit
import CoreGraphics
import Foundation

/// 监听锁屏、解锁与休眠唤醒事件。
///
/// 系统通知（`com.apple.screenIsLocked` / `com.apple.screenIsUnlocked`）是主通道，
/// 另外用 `CGSessionCopyCurrentDictionary` 轮询兜底，避免个别系统版本不发通知。
final class ScreenLockMonitor {
    var onLock: ((Date) -> Void)?
    var onUnlock: ((_ unlockedAt: Date, _ lockedAt: Date?) -> Void)?

    private var distributedObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var pollTimer: Timer?
    private var lastKnownLocked: Bool?
    /// 本次锁屏/休眠的开始时刻（供解锁时按锁屏时间补下班）。
    private(set) var lockedAt: Date?

    func start() {
        guard distributedObservers.isEmpty else { return }

        let distributed = DistributedNotificationCenter.default()
        distributedObservers.append(
            distributed.addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
                self?.apply(locked: true, at: Date())
            }
        )
        distributedObservers.append(
            distributed.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
                self?.apply(locked: false, at: Date())
            }
        )

        let workspace = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(
            workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                self?.apply(locked: true, at: Date())
            }
        )
        workspaceObservers.append(
            workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                // 唤醒后不一定解锁（可能停在锁屏界面），以会话状态为准。
                // 唤醒后若仍在锁屏界面，以会话状态为准；若已解锁则触发解锁回调。
                self?.refreshFromSession(publish: true, detectedAt: Date())
            }
        )

        refreshFromSession(publish: false, detectedAt: Date())
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            self?.refreshFromSession(publish: true, detectedAt: Date())
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    func stop() {
        let distributed = DistributedNotificationCenter.default()
        distributedObservers.forEach { distributed.removeObserver($0) }
        distributedObservers.removeAll()
        let workspace = NSWorkspace.shared.notificationCenter
        workspaceObservers.forEach { workspace.removeObserver($0) }
        workspaceObservers.removeAll()
        pollTimer?.invalidate()
        pollTimer = nil
    }

    deinit {
        pollTimer?.invalidate()
    }

    /// 当前是否处于锁屏状态；无法判断时返回 nil。
    private func currentLockState() -> Bool? {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return nil }
        if let locked = session["CGSSessionScreenIsLocked"] as? Bool {
            return locked
        }
        return false
    }

    private func refreshFromSession(publish: Bool, detectedAt: Date) {
        guard let locked = currentLockState() else { return }
        if publish {
            apply(locked: locked, at: detectedAt)
        } else {
            lastKnownLocked = locked
            lockedAt = locked ? detectedAt : nil
        }
    }

    private func apply(locked: Bool, at date: Date) {
        guard lastKnownLocked != locked else { return }
        lastKnownLocked = locked
        if locked {
            lockedAt = date
            onLock?(date)
        } else {
            let previousLock = lockedAt
            lockedAt = nil
            onUnlock?(date, previousLock)
        }
    }
}
