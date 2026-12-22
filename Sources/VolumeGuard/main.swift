import AppKit
import Foundation

// 意外退出守护子进程：由父进程通过 stdin 管道控制，父进程消失（EOF）时写回固定音量。
if let index = CommandLine.arguments.firstIndex(of: "--volume-guardian") {
    let level = index + 1 < CommandLine.arguments.count ? CommandLine.arguments[index + 1] : "0.20"
    exit(FixedVolumeGuardian.run(levelArgument: level))
}

// 诊断用：无界面端到端自检（不弹窗，使用当前输出设备播放测试音）。
if let index = CommandLine.arguments.firstIndex(of: "--engine-selftest") {
    let tone = index + 1 < CommandLine.arguments.count ? CommandLine.arguments[index + 1] : ""
    exit(EngineSelfTest.run(tonePath: tone))
}

// 诊断用：离屏渲染面板（顶部与滚动到底部两张图），用于检查界面布局。
if let index = CommandLine.arguments.firstIndex(of: "--render-panel") {
    let out = index + 1 < CommandLine.arguments.count ? CommandLine.arguments[index + 1] : ""
    exit(PanelPreview.render(to: out))
}

// 菜单栏常驻应用：无 Dock 图标、无主窗口。
let application = NSApplication.shared
let appDelegate = AppDelegate()
application.delegate = appDelegate
application.setActivationPolicy(.accessory)
application.run()