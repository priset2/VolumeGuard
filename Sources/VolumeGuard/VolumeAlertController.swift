import AppKit
import SwiftUI

/// 无边框、置顶、可覆盖全屏视频的安全警告窗。
final class AlertPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 580),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isMovableByWindowBackground = false
        becomesKeyOnlyIfNeeded = false
        animationBehavior = .alertPanel
    }
}

final class VolumeAlertController {
    private var panel: AlertPanel?
    private var current: InterceptEvent?

    var onConfirm: ((InterceptEvent) -> Void)?
    var onDecline: ((InterceptEvent) -> Void)?

    var isShowing: Bool { panel != nil }

    func show(_ event: InterceptEvent) {
        // 已经有一个警告时，用最新的替换（引擎不会连弹两个真实警告）。
        hide()

        let root = AlertView(
            event: event,
            onDecline: { [weak self] in self?.handleDecline() },
            onConfirm: { [weak self] in self?.handleConfirm() }
        )
        let hosting = NSHostingController(rootView: root)
        hosting.view.frame = NSRect(x: 0, y: 0, width: 560, height: 580)

        let alertPanel = AlertPanel()
        alertPanel.contentViewController = hosting
        alertPanel.setContentSize(NSSize(width: 560, height: 580))
        alertPanel.setFrameOrigin(Self.centeredOrigin(for: NSSize(width: 560, height: 580)))

        self.panel = alertPanel
        self.current = event

        NSApp.activate(ignoringOtherApps: true)
        alertPanel.makeKeyAndOrderFront(nil)
        alertPanel.orderFrontRegardless()
        AppLog.info("alert panel shown: \(event.reason.rawValue) requested=\(event.requestedPercent)% demo=\(event.isDemo)")
    }

    func hide() {
        panel?.orderOut(nil)
        panel?.contentViewController = nil
        panel = nil
        current = nil
    }

    private func handleDecline() {
        let event = current
        hide()
        if let event { onDecline?(event) }
    }

    private func handleConfirm() {
        let event = current
        hide()
        if let event { onConfirm?(event) }
    }

    private static func centeredOrigin(for size: NSSize) -> NSPoint {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let frame = screen?.visibleFrame else { return NSPoint(x: 200, y: 200) }
        return NSPoint(
            x: frame.midX - size.width / 2,
            y: frame.midY - size.height / 2
        )
    }
}

struct AlertView: View {
    let event: InterceptEvent
    var onDecline: () -> Void
    var onConfirm: () -> Void

    @State private var confirmed = false

    private var accent: Color {
        event.isManualUnlock ? .orange : .red
    }

    private var headline: String {
        if event.reason == .manualUnlock {
            return "解除「\(event.deviceName)」的临时音量上限？"
        }
        if event.isDemo {
            return "「\(event.deviceName)」音量骤升警报预览"
        }
        return "「\(event.deviceName)」的音量被瞬间调到 \(event.requestedPercent)%"
    }

    private var confirmLabel: String {
        if event.reason == .manualUnlock {
            return "我确认解除本次安全上限，并自行承担高音量风险"
        }
        return "我确认要放行到 \(event.requestedPercent)% 音量（可能损伤听力）"
    }

    private var confirmTitle: String {
        if event.reason == .manualUnlock {
            return "确认放开上限"
        }
        return "放行 \(event.requestedPercent)% 音量"
    }

    private var declineTitle: String {
        event.reason == .manualUnlock ? "保持护栏" : "保持安全音量"
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Circle()
                    .fill(accent.opacity(0.14))
                    .frame(width: 66, height: 66)
                Image(systemName: event.isManualUnlock ? "lock.open.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(accent)
            }
            .padding(.top, 24)

            Text(event.reason.title)
                .font(.system(size: 21, weight: .bold))
                .foregroundStyle(accent)
                .padding(.top, 10)

            Text(headline)
                .font(.system(size: 14, weight: .medium))
                .multilineTextAlignment(.center)
                .padding(.top, 6)
                .padding(.horizontal, 30)

            Text(event.subtitle)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)
                .padding(.horizontal, 36)

            volumeComparison
                .padding(.top, 16)
                .padding(.horizontal, 42)

            Toggle(isOn: $confirmed) {
                Text(confirmLabel)
                    .font(.system(size: 12))
                    .foregroundStyle(.primary)
            }
            .toggleStyle(.checkbox)
            .padding(.top, 16)
            .padding(.horizontal, 42)

            HStack(spacing: 12) {
                Button(action: onDecline) {
                    Text(declineTitle)
                        .frame(minWidth: 120)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)

                Button(action: onConfirm) {
                    Text(confirmTitle)
                        .frame(minWidth: 150)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .tint(accent)
                .disabled(!confirmed)
            }
            .padding(.top, 12)

            Text(event.isDemo ? "这只是预览，不会改变任何音量。" : "Volumeguard 已自动拦截 · 保护你的听力")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .padding(.top, 12)
        }
        .frame(width: 560, height: 580)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Color(nsColor: .windowBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(accent.opacity(0.22), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private var volumeComparison: some View {
        VStack(spacing: 12) {
            if event.reason == .manualUnlock {
                VolumeBarRow(label: "当前实际输出", percent: event.actualAfterPercent, color: .green)
                VolumeBarRow(label: "放行后最高", percent: 100, color: .orange)
            } else {
                VolumeBarRow(label: "系统请求", percent: event.requestedPercent, color: accent)
                VolumeBarRow(label: event.isDemo ? "恢复后（预览）" : "已恢复到", percent: event.restoredPercent, color: .green)
                HStack(spacing: 6) {
                    Image(systemName: event.preOutputLimiterActive ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(event.preOutputLimiterActive ? Color.green : Color.orange)
                    Text(event.preOutputLimiterActive
                         ? "输出前硬限幅已生效 · 安全上限 \(event.safeCapPercent)%"
                         : "当前为即时回压 · 安全上限 \(event.safeCapPercent)%")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
    }
}

private struct VolumeBarRow: View {
    let label: String
    let percent: Int
    let color: Color

    var body: some View {
        HStack(spacing: 10) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(width: 86, alignment: .leading)
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.08))
                    Capsule()
                        .fill(color)
                        .frame(width: max(6, proxy.size.width * CGFloat(min(max(percent, 0), 100)) / 100))
                }
            }
            .frame(height: 10)
            Text("\(percent)%")
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(color)
                .frame(width: 40, alignment: .trailing)
        }
    }
}