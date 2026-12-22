import AppKit
import SwiftUI

/// 调试/验收用：把 PanelView 离屏渲染成 PNG（上半部与滚动到底部各一张）。
enum PanelPreview {
    static func render(to path: String) -> Int32 {
        guard !path.isEmpty else {
            print("usage: VolumeGuard --render-panel <out.png>")
            return 2
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        let engine = GuardEngine()
        let login = LoginItem()
        engine.installPreviewSnapshot(makeSnapshot())

        let root = PanelView(closePopover: {}, previewHeight: 1900)
            .environmentObject(engine)
            .environmentObject(login)
        let hosting = NSHostingView(rootView: root)
        hosting.appearance = NSAppearance(named: .aqua)
        hosting.frame = NSRect(x: 0, y: 0, width: 400, height: 1900)
        hosting.layoutSubtreeIfNeeded()
        hosting.displayIfNeeded()

        let url = URL(fileURLWithPath: path)
        guard let top = capture(hosting, to: url) else {
            print("failed to render panel")
            return 1
        }
        print("rendered \(top.path)")
        return 0
    }

    private static func capture(_ view: NSView, to url: URL) -> URL? {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { return nil }
        do {
            try data.write(to: url)
            return url
        } catch {
            return nil
        }
    }

    private static func findScrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        for sub in view.subviews {
            if let found = findScrollView(in: sub) { return found }
        }
        return nil
    }

    private static func makeSnapshot() -> EngineSnapshot {
        let device = OutputDevice(
            uid: "preview-wh1000xm5",
            audioID: 0,
            name: "WH-1000XM5",
            transportLabel: "蓝牙",
            isBluetooth: true,
            isBuiltIn: false,
            isSelectable: true,
            outputChannels: 2,
            volumeElements: [1, 2]
        )
        var snap = EngineSnapshot.empty
        snap.currentDevice = device
        snap.devices = [device]
        snap.scope = .bluetooth
        snap.protectionEnabled = true
        snap.safeCap = 0.40
        snap.preOutputEnabled = true
        snap.fixedVolumeEnabled = false
        snap.fixedVolume = 0.20
        snap.mode = .preOutput
        snap.modeDetail = "音频在进入「WH-1000XM5」前已加软件限幅。系统音量显示固定在 65%，请用本面板或系统音量键调节实际音量（0–40%）。"
        snap.actualVolume = 0.13
        snap.systemVolume = 0.65
        snap.tapPermissionConfirmed = true

        let store = VolumeLogStore()
        snap.recentLogs = store.recentEntries(limit: 6)
        snap.hearingReport = demoReport()
        return snap
    }

    /// 固定的演示数据，方便检查图表与风险配色（不参与正式运行）。
    private static func demoReport() -> HearingReport {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "M/d"
        let shares: [Double] = [0.18, 0.62, 1.08, 0.34, 0.86, 0.05, 0.48]
        var daily: [DailyExposure] = []
        for (i, share) in shares.enumerated() {
            let day = calendar.date(byAdding: .day, value: i - 6, to: today) ?? today
            let dose = share * HearingModel.dailyBudgetSeconds
            daily.append(DailyExposure(
                id: day,
                date: day,
                label: formatter.string(from: day),
                listeningSeconds: dose / HearingModel.doseFactor(for: 0.45),
                doseSeconds: dose,
                highVolumeSeconds: share > 0.5 ? 900 : 120,
                unprotectedHighSeconds: share > 1.0 ? 240 : 0,
                maxActual: share > 1.0 ? 0.92 : (share > 0.5 ? 0.72 : 0.45),
                intercepts: i == 2 ? 2 : (i == 4 ? 1 : 0),
                confirms: i == 2 ? 1 : 0
            ))
        }
        var report = HearingReport()
        report.todayListeningSeconds = 4200
        report.weekListeningSeconds = 32640
        report.weekDoseSeconds = 0.57 * HearingModel.weeklyBudgetSeconds
        report.weekHighVolumeSeconds = 1320
        report.weekUnprotectedHighSeconds = 240
        report.weekLongestHighStreakSeconds = 420
        report.weekMaxActual = 0.92
        report.weekIntercepts = 3
        report.weekConfirms = 1
        report.daily = daily
        report.risk = .caution
        return report
    }
}
