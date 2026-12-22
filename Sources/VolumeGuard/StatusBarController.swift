import AppKit
import SwiftUI
import Combine

final class StatusBarController {
    private let engine: GuardEngine
    private let loginItem = LoginItem()
    private let statusItem: NSStatusItem
    private let popover = NSPopover()
    private var cancellables = Set<AnyCancellable>()

    init(engine: GuardEngine) {
        self.engine = engine
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        popover.behavior = .transient
        popover.animates = true
        popover.contentSize = NSSize(width: 400, height: 680)
        let root = PanelView(closePopover: { [weak self] in self?.closePopover() })
            .environmentObject(engine)
            .environmentObject(loginItem)
        popover.contentViewController = NSHostingController(rootView: root)

        if let button = statusItem.button {
            button.imagePosition = .imageLeading
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        }

        engine.$snapshot
            .receive(on: RunLoop.main)
            .sink { [weak self] snapshot in
                self?.updateButton(snapshot)
            }
            .store(in: &cancellables)
        updateButton(engine.snapshot)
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