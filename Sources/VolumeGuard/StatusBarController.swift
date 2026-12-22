import AppKit
import SwiftUI
import Combine

final class StatusBarController {
    private let engine: GuardEngine
    private let loginItem = LoginItem()
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private var cancellables = Set<AnyCancellable>()
    private var spaceObserver: NSObjectProtocol?
    private var spaceCheckWork: DispatchWorkItem?

    init(engine: GuardEngine) {
        self.engine = engine
        createStatusItem()

        popover.behavior = .transient
        popover.animates = true
        popover.contentSize = NSSize(width: 400, height: 680)
        let root = PanelView(closePopover: { [weak self] in self?.closePopover() })
            .environmentObject(engine)
            .environmentObject(loginItem)
        popover.contentViewController = NSHostingController(rootView: root)

        engine.$snapshot
            .receive(on: RunLoop.main)
            .sink { [weak self] snapshot in
                self?.updateButton(snapshot)
            }
            .store(in: &cancellables)
        updateButton(engine.snapshot)

        // 在某个全屏应用里启动时，macOS 可能把新建的状态栏项放到屏幕顶部之外（全屏隐藏的菜单栏里）；
        // 切回普通桌面后它不一定会自动归位，表现为“菜单栏找不到图标”。每次切换空间后检查位置并重建。
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // 连续切换空间时只执行最后一次检查。
            self?.spaceCheckWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.ensureStatusItemOnVisibleMenuBar()
            }
            self?.spaceCheckWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
        }
    }

    private func createStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        guard let button = statusItem.button else { return }
        button.imagePosition = .imageLeading
        button.target = self
        button.action = #selector(statusItemClicked(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        button.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
    }

    private func ensureStatusItemOnVisibleMenuBar() {
        guard let button = statusItem.button, let window = button.window else { return }
        let screen = window.screen ?? NSScreen.main
        guard let screen else { return }
        let f = window.frame
        // 刚创建的状态栏项在布局完成前可能是零尺寸；全屏应用隐藏菜单栏时则可能落在屏幕顶边之上。
        let laidOut = f.width > 1 && f.height > 1
        let insideScreen = f.minX >= screen.frame.minX - 1 && f.maxX <= screen.frame.maxX + 1
            && f.minY >= screen.frame.minY - 1 && f.maxY <= screen.frame.maxY + 1
        if laidOut && insideScreen { return }

        let old = statusItem
        statusItem = nil
        if let old { NSStatusBar.system.removeStatusItem(old) }
        createStatusItem()
        updateButton(engine.snapshot)
        AppLog.info("status item rebuilt after space change (old=\(Int(f.origin.x)),\(Int(f.origin.y)) \(Int(f.width))x\(Int(f.height)))")
    }

    func showPopover() {
        guard let button = statusItem.button else { return }
        loginItem.refresh()
        if !popover.isShown {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
        NSApp.activate(ignoringOtherApps: true)
        popover.contentViewController?.view.window?.makeKey()
    }

    func closePopover() {
        popover.performClose(nil)
    }

    @objc private func statusItemClicked(_ sender: Any?) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            showContextMenu()
            return
        }
        if popover.isShown {
            closePopover()
        } else {
            showPopover()
        }
    }

    private func showContextMenu() {
        guard let button = statusItem.button else { return }
        let menu = NSMenu()
        let openItem = NSMenuItem(title: "打开音量护栏", action: #selector(openPanelFromMenu), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)

        let protectedItem = NSMenuItem(title: engine.snapshot.mode.title, action: nil, keyEquivalent: "")
        protectedItem.isEnabled = false
        menu.addItem(protectedItem)
        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出 VolumeGuard", action: #selector(quitFromMenu), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        menu.popUp(positioning: nil,
                   at: NSPoint(x: 0, y: button.bounds.height + 4),
                   in: button)
    }

    @objc private func openPanelFromMenu() {
        showPopover()
    }

    @objc private func quitFromMenu() {
        NSApp.terminate(nil)
    }

    private func updateButton(_ snapshot: EngineSnapshot) {
        guard let button = statusItem.button else { return }
        let symbol: String
        switch snapshot.mode {
        case .preOutput: symbol = "checkmark.shield.fill"
        case .postClamp: symbol = "shield.lefthalf.filled"
        case .permissionPending: symbol = "hourglass"
        case .disabled: symbol = "shield.slash"
        case .idle: symbol = "shield"
        }
        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "音量护栏")?
            .withSymbolConfiguration(config)
        image?.isTemplate = true
        button.image = image

        if snapshot.mode.isProtecting, let actual = snapshot.actualVolume {
            button.attributedTitle = NSAttributedString(
                string: " \(Fmt.percent(actual))%",
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
                    .foregroundColor: NSColor.labelColor
                ]
            )
        } else {
            button.title = ""
        }

        var tip = "音量护栏 · \(snapshot.mode.title)"
        if let device = snapshot.currentDevice {
            tip += " · \(device.name)"
        }
        if snapshot.mode.isProtecting, let actual = snapshot.actualVolume {
            tip += " · 实际输出 \(Fmt.percent(actual))%"
        }
        button.toolTip = tip
    }
}