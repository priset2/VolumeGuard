import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var engine: GuardEngine!
    private let fixedVolume = FixedVolumeManager()
    private var alertController: VolumeAlertController!
    private var statusController: StatusBarController!
    private var wakeObserver: NSObjectProtocol?
    private var showPanelObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 已经有 VolumeGuard 在运行时，直接通知它打开设置面板并退出，避免两份引擎互抢音量。
        if !SingleInstanceLock.acquire() {
            DistributedNotificationCenter.default().postNotificationName(
                volumeGuardShowPanelNotification, object: nil, userInfo: nil, deliverImmediately: true
            )
            exit(0)
        }

        engine = GuardEngine()
        // 打开应用时：如果启用了固定音量点，先调到固定值，再启动意外退出守护进程。
        let launchSettings = SettingsStore.load()
        fixedVolume.prepareAtLaunch(enabled: launchSettings.fixedVolumeEnabled, level: launchSettings.fixedVolume)
        engine.onFixedVolumeSettingsChanged = { [weak self] enabled, level in
            self?.fixedVolume.update(enabled: enabled, level: level)
        }
        alertController = VolumeAlertController()
        alertController.onConfirm = { [weak self] event in
            self?.engine.confirmAlert(event)
        }
        alertController.onDecline = { [weak self] event in
            self?.engine.declineAlert(event)
        }
        engine.onAlert = { [weak self] event in
            self?.alertController.show(event)
        }
        engine.onDismissAlert = { [weak self] in
            self?.alertController.hide()
        }

        statusController = StatusBarController(engine: engine)
        engine.start()

        showPanelObserver = DistributedNotificationCenter.default().addObserver(
            forName: volumeGuardShowPanelNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.statusController.showPopover()
        }

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            AppLog.info("system did wake; reconfiguring audio guard")
            self?.engine.handleSystemWake()
        }

        AppLog.info("VolumeGuard launched")

        if !SettingsStore.hasShownFirstRunPanel {
            SettingsStore.hasShownFirstRunPanel = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.statusController.showPopover()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        if let showPanelObserver {
            DistributedNotificationCenter.default().removeObserver(showPanelObserver)
        }
        engine.shutdown()
        // 正常退出：引擎先把硬件还原为实际音量，这里再覆盖为固定点位并让守护进程正常结束。
        fixedVolume.handleCleanExit()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// 再次从“应用程序”或 Spotlight 打开已运行的应用时显示面板，即使菜单栏图标暂时不可见也能进入界面。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        statusController.showPopover()
        return true
    }
}