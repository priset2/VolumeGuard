import Foundation

/// 轻量文件日志：写入 ~/Library/Logs/VolumeGuard.log，方便回看拦截记录与排障。
enum AppLog {
    private static let queue = DispatchQueue(label: "com.hainabaichuan.volumeguard.log", qos: .utility)
    private static let maxBytes: UInt64 = 512 * 1024

    private static let logURL: URL = {
        let base = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("VolumeGuard.log")
    }()

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    static func info(_ message: String) {
        let line = "[\(formatter.string(from: Date()))] \(message)\n"
        queue.async {
            guard let data = line.data(using: .utf8) else { return }
            rotateIfNeeded()
            if !FileManager.default.fileExists(atPath: logURL.path) {
                FileManager.default.createFile(atPath: logURL.path, contents: nil,
                                               attributes: [.posixPermissions: 0o600])
            }
            guard let handle = try? FileHandle(forWritingTo: logURL) else { return }
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        }
    }

    private static func rotateIfNeeded() {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: logURL.path),
              let size = attrs[.size] as? NSNumber, size.uint64Value > maxBytes else { return }
        let backup = logURL.deletingLastPathComponent().appendingPathComponent("VolumeGuard.old.log")
        try? FileManager.default.removeItem(at: backup)
        try? FileManager.default.moveItem(at: logURL, to: backup)
    }
}

/// 设置与拦截记录的持久化。
enum SettingsStore {
    private static let d = UserDefaults.standard

    static func load() -> AppSettings {
        var s = AppSettings()
        if d.object(forKey: "protectionEnabled") != nil {
            s.protectionEnabled = d.bool(forKey: "protectionEnabled")
        }
        if let raw = d.string(forKey: "scope"), let scope = ProtectionScope(rawValue: raw) {
            s.scope = scope
        }
        s.selectedDeviceUIDs = d.stringArray(forKey: "selectedDeviceUIDs") ?? []
        if d.object(forKey: "safeCap") != nil {
            s.safeCap = min(max(d.double(forKey: "safeCap"), 0.10), 0.80)
        }
        if d.object(forKey: "preOutputEnabled") != nil {
            s.preOutputEnabled = d.bool(forKey: "preOutputEnabled")
        }
        if d.object(forKey: "fixedVolumeEnabled") != nil {
            s.fixedVolumeEnabled = d.bool(forKey: "fixedVolumeEnabled")
        }
        if d.object(forKey: "fixedVolume") != nil {
            s.fixedVolume = min(max(d.double(forKey: "fixedVolume"), 0), 1)
        }
        return s
    }

    static func save(_ settings: AppSettings) {
        d.set(settings.protectionEnabled, forKey: "protectionEnabled")
        d.set(settings.scope.rawValue, forKey: "scope")
        d.set(settings.selectedDeviceUIDs, forKey: "selectedDeviceUIDs")
        d.set(settings.safeCap, forKey: "safeCap")
        d.set(settings.preOutputEnabled, forKey: "preOutputEnabled")
        d.set(settings.fixedVolumeEnabled, forKey: "fixedVolumeEnabled")
        d.set(settings.fixedVolume, forKey: "fixedVolume")
    }

    static func loadRecords() -> [InterceptRecord] {
        guard let data = d.data(forKey: "interceptRecords.v1"),
              let records = try? JSONDecoder().decode([InterceptRecord].self, from: data) else {
            return []
        }
        return Array(records.prefix(20))
    }

    static func saveRecords(_ records: [InterceptRecord]) {
        guard let data = try? JSONEncoder().encode(Array(records.prefix(20))) else { return }
        d.set(data, forKey: "interceptRecords.v1")
    }

    /// 是否已经成功收到过一次系统音频 Tap 回调。仅用于跳过“探测授权”阶段，
    /// 真正的权限状态仍以 TCC 为准。
    static var tapPermissionConfirmed: Bool {
        get { d.bool(forKey: "tapPermissionConfirmed.v1") }
        set { d.set(newValue, forKey: "tapPermissionConfirmed.v1") }
    }

    static var hasShownFirstRunPanel: Bool {
        get { d.bool(forKey: "hasShownFirstRunPanel.v1") }
        set { d.set(newValue, forKey: "hasShownFirstRunPanel.v1") }
    }
}