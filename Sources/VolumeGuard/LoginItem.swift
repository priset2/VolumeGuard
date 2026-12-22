import Foundation
import ServiceManagement
import Combine

/// 登录时自动启动（使用 macOS 13+ 的 SMAppService）。
final class LoginItem: ObservableObject {
    @Published private(set) var isEnabled = false
    @Published private(set) var errorMessage: String?

    init() {
        refresh()
    }

    func refresh() {
        isEnabled = SMAppService.mainApp.status == .enabled
    }

    func setEnabled(_ enabled: Bool) {
        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else {
                if SMAppService.mainApp.status == .enabled {
                    try SMAppService.mainApp.unregister()
                }
            }
            errorMessage = nil
        } catch {
            errorMessage = "无法设置登录自启：\(error.localizedDescription)"
            AppLog.info("SMAppService error: \(error.localizedDescription)")
        }
        refresh()
    }
}