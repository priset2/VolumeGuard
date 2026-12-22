import Foundation
import Darwin

/// 防止同时运行两个 VolumeGuard 实例：两份引擎会互相把音量写回各自的目标值，
/// 表现为系统音量来回跳、拦截弹窗每秒重复弹出、界面像卡死一样。
enum SingleInstanceLock {
    private static var fd: Int32 = -1

    private static var lockURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("VolumeGuard", isDirectory: true)
            .appendingPathComponent("instance.lock")
    }

    static func acquire() -> Bool {
        let url = lockURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let f = open(url.path, O_CREAT | O_RDWR, 0o600)
        guard f >= 0 else { return true } // 无法创建锁文件时不阻止启动
        if flock(f, LOCK_EX | LOCK_NB) != 0 {
            close(f)
            return false
        }
        ftruncate(f, 0)
        _ = "\(getpid())\n".withCString { write(f, $0, strlen($0)) }
        fd = f
        return true
    }
}

/// 第二次打开应用时通知已运行的实例把设置面板显示出来。
let volumeGuardShowPanelNotification = Notification.Name("com.hainabaichuan.volumeguard.showPanel")