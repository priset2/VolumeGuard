import Foundation
import CoreAudio

// MARK: - Protection settings

enum ProtectionScope: String, Codable, CaseIterable, Identifiable {
    case bluetooth
    case all
    case selected

    var id: String { rawValue }

    var title: String {
        switch self {
        case .bluetooth: return "蓝牙设备"
        case .all: return "所有设备"
        case .selected: return "指定设备"
        }
    }
}

struct AppSettings: Codable, Equatable {
    var protectionEnabled: Bool = true
    var scope: ProtectionScope = .bluetooth
    var selectedDeviceUIDs: [String] = []
    /// 0.10 ... 0.80
    var safeCap: Double = 0.40
    /// 是否启用输出前限幅（CoreAudio Tap）。关闭后退回即时回压，系统音量键恢复原生行为。
    var preOutputEnabled: Bool = true
    /// 可选：打开/退出（含意外退出）时把音量调到固定点位。
    var fixedVolumeEnabled: Bool = false
    var fixedVolume: Double = 0.20
}

// MARK: - Guard mode

enum GuardMode: String, Equatable {
    /// 用户关闭了保护。
    case disabled
    /// 当前输出设备不在保护范围内，或设备不可保护。
    case idle
    /// 仅靠属性监听 + 即时把系统音量写回（事后回压）。
    case postClamp
    /// 已在探测系统音频权限，当前仍由即时回压保护。
    case permissionPending
    /// CoreAudio Tap + 私有聚合设备在线，音频在进入硬件前经过软件增益。
    case preOutput

    var title: String {
        switch self {
        case .disabled: return "保护已关闭"
        case .idle: return "当前设备未受保护"
        case .postClamp: return "即时回压模式"
        case .permissionPending: return "等待系统音频授权"
        case .preOutput: return "输出前限幅中"
        }
    }

    var shortTitle: String {
        switch self {
        case .disabled: return "已关闭"
        case .idle: return "未保护"
        case .postClamp: return "仅回压"
        case .permissionPending: return "待授权"
        case .preOutput: return "限幅中"
        }
    }

    var symbolName: String {
        switch self {
        case .disabled: return "shield.slash"
        case .idle: return "shield"
        case .postClamp: return "shield.lefthalf.filled"
        case .permissionPending: return "hourglass"
        case .preOutput: return "checkmark.shield.fill"
        }
    }

    var isProtecting: Bool {
        self == .preOutput || self == .postClamp || self == .permissionPending
    }
}

// MARK: - Audio device

struct OutputDevice: Identifiable, Hashable {
    let uid: String
    let audioID: AudioDeviceID
    let name: String
    let transportLabel: String
    let isBluetooth: Bool
    let isBuiltIn: Bool
    let isSelectable: Bool
    let outputChannels: Int
    /// CoreAudio 中实际可读写的音量元素（主元素 0，或左右声道 1/2 等）
    let volumeElements: [AudioObjectPropertyElement]

    var id: String { uid }
    var hasVolumeControl: Bool { !volumeElements.isEmpty }

    var iconName: String {
        if isBluetooth { return "headphones" }
        if isBuiltIn { return "hifispeaker.fill" }
        if transportLabel == "HDMI" || transportLabel == "DisplayPort" { return "display" }
        return "speaker.wave.2.fill"
    }
}

// MARK: - Intercept event

enum InterceptReason: String, Codable {
    case suddenJump
    case deviceConnected
    case launch
    case policyChanged
    case manualUnlock
    case demo

    var title: String {
        switch self {
        case .suddenJump: return "音量突然升高，已拦截"
        case .deviceConnected: return "设备接入时音量过高，已拦截"
        case .launch: return "启动时检测到高音量，已拦截"
        case .policyChanged: return "保护已生效，高音量已拦截"
        case .manualUnlock: return "临时放开高音量上限？"
        case .demo: return "音量骤升警报（预览）"
        }
    }
}

struct InterceptEvent: Identifiable, Equatable {
    let id: UUID
    let timestamp: Date
    let deviceName: String
    let deviceUID: String
    /// 系统侧请求/跳到的音量（0...1）
    let requestedVolume: Float
    /// 已恢复到的系统音量（0...1）
    let restoredTo: Float
    let safeCap: Float
    let reactionMs: Double
    let restoreFailed: Bool
    let reason: InterceptReason
    let isDemo: Bool
    /// 拦截之后耳机端的实际输出电平（0...1）
    let actualAfter: Float
    /// 拦截时是否已启用输出前软件限幅
    let preOutputLimiterActive: Bool
    /// “临时放开上限”确认事件：确认时不会直接把音量拉到 100%
    let isManualUnlock: Bool

    var requestedPercent: Int { Int((min(max(requestedVolume, 0), 1) * 100).rounded()) }
    var restoredPercent: Int { Int((min(max(restoredTo, 0), 1) * 100).rounded()) }
    var safeCapPercent: Int { Int((min(max(safeCap, 0), 1) * 100).rounded()) }
    var actualAfterPercent: Int { Int((min(max(actualAfter, 0), 1) * 100).rounded()) }

    var subtitle: String {
        let name = "「\(deviceName)」"
        let req = "\(requestedPercent)%"
        let restored = "\(restoredPercent)%"
        let actual = "\(actualAfterPercent)%"
        let cap = "\(safeCapPercent)%"
        let ms = String(format: "%.1f", reactionMs)

        if reason == .manualUnlock {
            return "确认后将解除本次安全上限，系统音量可继续调高，最高 100%。"
        }
        if isDemo {
            return "预览：\(name)的音量被瞬间调到 \(req)。真实拦截时，会立即恢复到 \(restored)，并在音频进入耳机前限幅。"
        }
        if restoreFailed {
            if preOutputLimiterActive {
                return "\(name)的系统音量被瞬间调到 \(req)，自动恢复没有成功；已把软件增益降到 0 保护听力。请手动调低系统音量并检查设备。"
            }
            return "\(name)的音量被瞬间调到 \(req)，但自动压低没有成功。请立即手动调低音量！"
        }
        switch reason {
        case .launch, .deviceConnected, .policyChanged:
            if preOutputLimiterActive {
                return "\(name)接入时音量在 \(req)，超过 \(cap) 安全线。已自动压低到 \(restored)，并在音频进入耳机前限幅，实际输出不超过 \(actual)。"
            }
            return "\(name)当前音量在 \(req)，超过 \(cap) 安全线。已立即压回 \(restored)。"
        case .suddenJump:
            if preOutputLimiterActive {
                return "\(name)的系统音量被瞬间调到 \(req)。已在 \(ms) 毫秒内恢复到 \(restored)，音频进入耳机前另有软件限幅，实际输出保持 \(actual)（安全上限 \(cap)）。"
            }
            return "\(name)的音量被瞬间调到 \(req)。已在 \(ms) 毫秒内恢复到 \(restored)。当前为即时回压模式，尚未启用输出前限幅。"
        case .manualUnlock, .demo:
            return "\(name)的音量被瞬间调到 \(req)。已恢复到 \(restored)。"
        }
    }
}

enum InterceptOutcome: String, Codable {
    case blocked
    case confirmed
}

struct InterceptRecord: Codable, Identifiable, Equatable {
    let id: UUID
    let timestamp: Date
    let deviceName: String
    let requestedVolume: Float
    let restoredTo: Float
    let reactionMs: Double
    var outcome: InterceptOutcome

    var requestedPercent: Int { Int((min(max(requestedVolume, 0), 1) * 100).rounded()) }
    var restoredPercent: Int { Int((min(max(restoredTo, 0), 1) * 100).rounded()) }
    var outcomeTitle: String { outcome == .confirmed ? "已确认放行" : "已拦截" }
}

// MARK: - Engine snapshot

struct EngineSnapshot: Equatable {
    var currentDevice: OutputDevice?
    var devices: [OutputDevice]
    var scope: ProtectionScope
    var selectedUIDs: Set<String>
    var protectionEnabled: Bool
    var safeCap: Float
    var preOutputEnabled: Bool
    var fixedVolumeEnabled: Bool
    var fixedVolume: Float
    var mode: GuardMode
    var modeDetail: String
    /// 用户实际听到的音量（0...1）
    var actualVolume: Float?
    /// CoreAudio 设备上的系统音量（0...1）
    var systemVolume: Float?
    var sessionAuthorized: Bool
    /// 临时放行后是否已经出现过高于安全上限的音量（决定何时可自动恢复护栏）。
    var authorizedAboveCap: Bool
    var pendingIntercept: InterceptEvent?
    var records: [InterceptRecord]
    var tapPermissionConfirmed: Bool
    /// 最近几条音量日志（最新在前），用于面板展示。
    var recentLogs: [VolumeLogEntry]
    /// 听力安全分析（按当前时间从小时桶实时汇总）。
    var hearingReport: HearingReport

    var isProtected: Bool { mode.isProtecting }

    static let empty = EngineSnapshot(
        currentDevice: nil,
        devices: [],
        scope: .bluetooth,
        selectedUIDs: [],
        protectionEnabled: true,
        safeCap: 0.40,
        preOutputEnabled: true,
        fixedVolumeEnabled: false,
        fixedVolume: 0.20,
        mode: .idle,
        modeDetail: "",
        actualVolume: nil,
        systemVolume: nil,
        sessionAuthorized: false,
        authorizedAboveCap: false,
        pendingIntercept: nil,
        records: [],
        tapPermissionConfirmed: false,
        recentLogs: [],
        hearingReport: .empty
    )
}

// MARK: - Formatting helpers

enum Fmt {
    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "HH:mm"
        return f
    }()

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日 HH:mm"
        return f
    }()

    static func percent(_ value: Float) -> Int {
        Int((min(max(value, 0), 1) * 100).rounded())
    }

    static func percent(_ value: Double) -> Int {
        Int((min(max(value, 0), 1) * 100).rounded())
    }

    static func relativeTime(_ date: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) {
            return "今天 " + timeFormatter.string(from: date)
        }
        if cal.isDateInYesterday(date) {
            return "昨天 " + timeFormatter.string(from: date)
        }
        return dayFormatter.string(from: date)
    }

    /// 紧凑时长：分钟或小时+分钟。
    static func duration(_ seconds: Double) -> String {
        let total = Int(max(0, seconds).rounded())
        if total < 60 { return "\(total) 秒" }
        let minutes = total / 60
        if minutes < 60 { return "\(minutes) 分钟" }
        let hours = minutes / 60
        let rem = minutes % 60
        if rem == 0 { return "\(hours) 小时" }
        return "\(hours) 小时 \(rem) 分"
    }
}