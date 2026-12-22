import Foundation

// MARK: - Volume log model

enum VolumeLogKind: String, Codable {
    case change
    case sample
    case intercept
    case confirmed
    case declined
    case modeChange

    var title: String {
        switch self {
        case .change: return "音量变化"
        case .sample: return "播放采样"
        case .intercept: return "已拦截骤升"
        case .confirmed: return "已确认放行"
        case .declined: return "保持安全"
        case .modeChange: return "模式/设备"
        }
    }
}

struct VolumeLogEntry: Codable, Identifiable, Equatable {
    let id: UUID
    let timestamp: Date
    let kind: VolumeLogKind
    let deviceName: String
    let deviceUID: String
    let transportLabel: String
    let isBluetooth: Bool
    let mode: String
    let actualVolume: Float
    let systemVolume: Float
    let safeCap: Float
    let sessionAuthorized: Bool
    let playing: Bool
    let note: String

    var actualPercent: Int { Fmt.percent(actualVolume) }
    var systemPercent: Int { Fmt.percent(systemVolume) }
    var capPercent: Int { Fmt.percent(safeCap) }

    var modeTitle: String {
        GuardMode(rawValue: mode)?.shortTitle ?? mode
    }
}

// MARK: - Hearing model

/// 听力暴露估算模型。没有声压计校准，只能按常见耳机灵敏度做趋势估算：
/// 假设 100% 系统音量约 95 dB SPL，按每 +3 dB 安全时长减半的等能量原则，
/// 对照 WHO-ITU 建议的 80 dB SPL / 每周 40 小时。
enum HearingModel {
    static let referenceMaxSPL: Double = 95.0
    static let safeSPL: Double = 80.0
    static let weeklyBudgetSeconds: Double = 40.0 * 3600.0
    static let dailyBudgetSeconds: Double = weeklyBudgetSeconds / 7.0

    static func estimatedSPL(for volume: Float) -> Double {
        let v = max(Double(volume), 0.001)
        return referenceMaxSPL + 20.0 * log10(v)
    }

    /// 相对 80 dB 的剂量倍率：1 秒该音量相当于多少秒 80 dB 暴露。
    static func doseFactor(for volume: Float) -> Double {
        let db = min(estimatedSPL(for: volume), 120.0)
        return pow(2.0, (db - safeSPL) / 3.0)
    }
}

enum HearingRisk: String, Equatable {
    case collecting
    case low
    case caution
    case high

    var title: String {
        switch self {
        case .collecting: return "数据积累中"
        case .low: return "估算风险较低"
        case .caution: return "接近建议上限"
        case .high: return "超出建议上限"
        }
    }

    var advice: String {
        switch self {
        case .collecting:
            return "聆听一段时间后这里会给出本周估算暴露与趋势；日志仅在播放声音时累计时长。"
        case .low:
            return "当前音量与时长组合在估算安全范围内，继续保持低音量、分段休息。"
        case .caution:
            return "本周估算暴露已超过建议额度的一半，建议调低安全上限或减少高音量时长。"
        case .high:
            return "本周估算暴露已超过 80 dB / 40 小时的等能量额度，请立即降低音量并让耳朵休息。"
        }
    }
}

struct DailyExposure: Identifiable, Equatable {
    let id: Date
    let date: Date
    let label: String
    let listeningSeconds: Double
    let doseSeconds: Double
    let highVolumeSeconds: Double
    let unprotectedHighSeconds: Double
    let maxActual: Float
    let intercepts: Int
    let confirms: Int
}

struct HearingReport: Equatable {
    var todayListeningSeconds: Double = 0
    var weekListeningSeconds: Double = 0
    var weekDoseSeconds: Double = 0
    var weekBudgetSeconds: Double = HearingModel.weeklyBudgetSeconds
    var weekHighVolumeSeconds: Double = 0
    var weekUnprotectedHighSeconds: Double = 0
    var weekLongestHighStreakSeconds: Double = 0
    var weekMaxActual: Float = 0
    var weekIntercepts: Int = 0
    var weekConfirms: Int = 0
    var daily: [DailyExposure] = []
    var risk: HearingRisk = .collecting

    var doseRatio: Double {
        weekBudgetSeconds > 0 ? weekDoseSeconds / weekBudgetSeconds : 0
    }

    static let empty = HearingReport()
}

// MARK: - Exposure bucket

struct HourlyBucket: Codable, Equatable {
    var hour: Date
    var listeningSeconds: Double = 0
    var doseSeconds: Double = 0
    var highVolumeSeconds: Double = 0
    var unprotectedHighSeconds: Double = 0
    var longestHighStreakSeconds: Double = 0
    var maxActual: Float = 0
    var maxSystem: Float = 0
    var intercepts: Int = 0
    var confirms: Int = 0

    init(hour: Date) {
        self.hour = hour
    }

    enum CodingKeys: String, CodingKey {
        case hour, listeningSeconds, doseSeconds, highVolumeSeconds, unprotectedHighSeconds
        case longestHighStreakSeconds, maxActual, maxSystem, intercepts, confirms
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hour = try c.decode(Date.self, forKey: .hour)
        listeningSeconds = try c.decodeIfPresent(Double.self, forKey: .listeningSeconds) ?? 0
        doseSeconds = try c.decodeIfPresent(Double.self, forKey: .doseSeconds) ?? 0
        highVolumeSeconds = try c.decodeIfPresent(Double.self, forKey: .highVolumeSeconds) ?? 0
        unprotectedHighSeconds = try c.decodeIfPresent(Double.self, forKey: .unprotectedHighSeconds) ?? 0
        longestHighStreakSeconds = try c.decodeIfPresent(Double.self, forKey: .longestHighStreakSeconds) ?? 0
        maxActual = try c.decodeIfPresent(Float.self, forKey: .maxActual) ?? 0
        maxSystem = try c.decodeIfPresent(Float.self, forKey: .maxSystem) ?? 0
        intercepts = try c.decodeIfPresent(Int.self, forKey: .intercepts) ?? 0
        confirms = try c.decodeIfPresent(Int.self, forKey: .confirms) ?? 0
    }
}

// MARK: - Store

/// 音量日志与听力暴露统计。所有方法只在 GuardEngine 的串行队列上调用；
/// 磁盘写入放到独立的 utility 队列，不阻塞音频监听与界面。
final class VolumeLogStore {

    struct ObservedState {
        let deviceName: String
        let deviceUID: String
        let transportLabel: String
        let isBluetooth: Bool
        let mode: GuardMode
        let actual: Float
        let system: Float
        let cap: Float
        let sessionAuthorized: Bool
    }

    private struct LogSignature: Equatable {
        let deviceUID: String
        let mode: String
        let actualPct: Int
        let systemPct: Int
        let authorized: Bool
    }

    static let maxEntries = 4000
    private static let maxLogBytes = 1_500_000
    private static let retentionDays = 15

    let directory: URL
    private let entriesURL: URL
    private let exposureURL: URL
    private let ioQueue = DispatchQueue(label: "com.hainabaichuan.volumeguard.volume-log.io", qos: .utility)
    private let calendar: Calendar

    private(set) var entries: [VolumeLogEntry] = []
    private var buckets: [Date: HourlyBucket] = [:]

    // 暴露积分状态：记录上一次观察时的音量与是否正在播放。
    private var lastIntegrationTime: Date?
    private var lastActual: Float = 0
    private var lastSystem: Float = 0
    private var lastPlaying = false
    private var lastHardLimited = false
    private var currentHighStreak: Double = 0

    private var lastLogSignature: LogSignature?
    private var lastSampleAt: Date = .distantPast
    private var lastFlushAt: Date = .distantPast

    static func defaultDirectory() -> URL {
        if let custom = ProcessInfo.processInfo.environment["VOLUMEGUARD_DATA_DIR"], !custom.isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("VolumeGuard", isDirectory: true)
    }

    init(directory: URL = VolumeLogStore.defaultDirectory()) {
        self.directory = directory
        self.calendar = Calendar.current
        self.entriesURL = directory.appendingPathComponent("volume-log.jsonl")
        self.exposureURL = directory.appendingPathComponent("exposure.json")
        try? FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        loadEntries()
        loadBuckets()
    }

    // MARK: Observation

    /// 记录一次状态观察：先把上一段时间按旧状态计入暴露，再在音量/模式变化或到达采样间隔时写日志。
    func observe(now: Date = Date(), state: ObservedState, playing: Bool, forceSample: Bool = false) {
        integrate(now: now, state: state, playing: playing)

        let sig = signature(for: state)
        let previous = lastLogSignature
        let changed = previous != sig
        let intervalSample = forceSample
            && previous != nil
            && now.timeIntervalSince(lastSampleAt) >= 25
            && !changed

        if previous == nil || changed || intervalSample {
            let kind: VolumeLogKind
            let note: String
            if previous == nil || previous?.deviceUID != sig.deviceUID {
                kind = .modeChange
                note = previous == nil
                    ? "开始记录 · \(state.mode.title)"
                    : "输出设备切换 · \(state.mode.title)"
            } else if previous?.mode != sig.mode || previous?.authorized != sig.authorized {
                kind = .modeChange
                note = state.sessionAuthorized
                    ? "\(state.mode.title)（已临时放行高音量）"
                    : state.mode.title
            } else if intervalSample {
                kind = .sample
                note = "播放中定期采样"
            } else {
                kind = .change
                note = "实际 \(Fmt.percent(state.actual))% · 系统 \(Fmt.percent(state.system))%"
            }
            appendEntry(now: now, kind: kind, state: state, playing: playing, note: note)
            lastSampleAt = now
        }

        lastLogSignature = sig
        flushExposureIfNeeded(now: now)
    }

    /// 记录拦截 / 确认 / 保持安全等关键事件，并同步更新小时桶计数。
    func recordEvent(
        now: Date = Date(),
        kind: VolumeLogKind,
        state: ObservedState,
        playing: Bool,
        note: String,
        countIntercept: Bool = false,
        countConfirm: Bool = false
    ) {
        integrate(now: now, state: state, playing: playing)

        let hour = calendar.dateInterval(of: .hour, for: now)?.start ?? now
        var bucket = buckets[hour] ?? HourlyBucket(hour: hour)
        if countIntercept { bucket.intercepts += 1 }
        if countConfirm { bucket.confirms += 1 }
        buckets[hour] = bucket

        appendEntry(now: now, kind: kind, state: state, playing: playing, note: note)
        lastLogSignature = signature(for: state)
        lastSampleAt = now
        flushExposureIfNeeded(now: now)
    }

    // MARK: Exposure integration

    private func integrate(now: Date, state: ObservedState, playing: Bool) {
        defer {
            lastIntegrationTime = now
            lastActual = state.actual
            lastSystem = state.system
            lastPlaying = playing
            lastHardLimited = state.mode == .preOutput && !state.sessionAuthorized
        }
        guard let previousTime = lastIntegrationTime else { return }
        let dt = now.timeIntervalSince(previousTime)
        // 定时器每 10 秒触发；超过 30 秒说明系统休眠或应用被挂起，不能算作聆听。
        guard dt > 0, dt <= 30 else { return }

        guard lastPlaying, lastActual > 0.01 else {
            if !lastPlaying || lastActual < 0.8 { currentHighStreak = 0 }
            return
        }

        let hour = calendar.dateInterval(of: .hour, for: previousTime)?.start ?? previousTime
        var bucket = buckets[hour] ?? HourlyBucket(hour: hour)
        bucket.listeningSeconds += dt
        bucket.doseSeconds += dt * HearingModel.doseFactor(for: lastActual)

        if lastActual >= 0.8 {
            bucket.highVolumeSeconds += dt
            currentHighStreak += dt
            if currentHighStreak > bucket.longestHighStreakSeconds {
                bucket.longestHighStreakSeconds = currentHighStreak
            }
        } else {
            currentHighStreak = 0
        }
        if lastActual >= 0.6 && !lastHardLimited {
            bucket.unprotectedHighSeconds += dt
        }
        if lastActual > bucket.maxActual { bucket.maxActual = lastActual }
        if lastSystem > bucket.maxSystem { bucket.maxSystem = lastSystem }
        buckets[hour] = bucket
    }

    // MARK: Log entries

    private func signature(for state: ObservedState) -> LogSignature {
        LogSignature(
            deviceUID: state.deviceUID,
            mode: state.mode.rawValue,
            actualPct: Fmt.percent(state.actual),
            systemPct: Fmt.percent(state.system),
            authorized: state.sessionAuthorized
        )
    }

    private func appendEntry(now: Date, kind: VolumeLogKind, state: ObservedState,
                             playing: Bool, note: String) {
        let entry = VolumeLogEntry(
            id: UUID(),
            timestamp: now,
            kind: kind,
            deviceName: state.deviceName,
            deviceUID: state.deviceUID,
            transportLabel: state.transportLabel,
            isBluetooth: state.isBluetooth,
            mode: state.mode.rawValue,
            actualVolume: state.actual,
            systemVolume: state.system,
            safeCap: state.cap,
            sessionAuthorized: state.sessionAuthorized,
            playing: playing,
            note: note
        )
        entries.append(entry)
        if entries.count > Self.maxEntries {
            entries.removeFirst(entries.count - Self.maxEntries)
        }
        guard let data = try? JSONEncoder().encode(entry) else { return }
        var line = data
        line.append(0x0A)
        let url = entriesURL
        let dir = directory
        let maxBytes = Self.maxLogBytes
        ioQueue.async {
            let fm = FileManager.default
            if let attrs = try? fm.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? NSNumber,
               size.intValue > maxBytes {
                let old = dir.appendingPathComponent("volume-log.old.jsonl")
                try? fm.removeItem(at: old)
                try? fm.moveItem(at: url, to: old)
            }
            if !fm.fileExists(atPath: url.path) {
                fm.createFile(atPath: url.path, contents: nil,
                              attributes: [.posixPermissions: 0o600])
            }
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: line)
            }
        }
    }

    func recentEntries(limit: Int = 6) -> [VolumeLogEntry] {
        Array(entries.suffix(max(0, limit)).reversed())
    }

    // MARK: Persistence

    private func loadEntries() {
        guard let data = try? Data(contentsOf: entriesURL),
              let text = String(data: data, encoding: .utf8) else { return }
        let decoder = JSONDecoder()
        var loaded: [VolumeLogEntry] = []
        for line in text.split(separator: "\n").suffix(Self.maxEntries) {
            if let lineData = line.data(using: .utf8),
               let entry = try? decoder.decode(VolumeLogEntry.self, from: lineData) {
                loaded.append(entry)
            }
        }
        entries = loaded
    }

    private func loadBuckets() {
        guard let data = try? Data(contentsOf: exposureURL),
              let list = try? JSONDecoder().decode([HourlyBucket].self, from: data) else { return }
        let cutoff = Date().addingTimeInterval(-Double(Self.retentionDays) * 86400)
        for bucket in list where bucket.hour >= cutoff {
            buckets[bucket.hour] = bucket
        }
    }

    func flushExposureIfNeeded(now: Date = Date(), force: Bool = false) {
        guard force || now.timeIntervalSince(lastFlushAt) >= 60 else { return }
        lastFlushAt = now
        pruneBuckets(now: now)
        let snapshot = buckets.values.sorted { $0.hour < $1.hour }
        let url = exposureURL
        ioQueue.async {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            }
        }
    }

    /// 退出或自检时调用：强制写入暴露数据，并等待所有日志文件写入完成。
    func flushAndWait() {
        flushExposureIfNeeded(now: Date(), force: true)
        ioQueue.sync {}
    }

    private func pruneBuckets(now: Date) {
        let cutoff = now.addingTimeInterval(-Double(Self.retentionDays) * 86400)
        buckets = buckets.filter { $0.key >= cutoff }
    }

    // MARK: Report

    func report(now: Date = Date()) -> HearingReport {
        let todayStart = calendar.startOfDay(for: now)
        let weekStart = calendar.date(byAdding: .day, value: -(Self.chartDays - 1), to: todayStart) ?? todayStart
        let weekEnd = calendar.date(byAdding: .day, value: 1, to: todayStart) ?? now.addingTimeInterval(86400)

        var report = HearingReport()
        report.weekBudgetSeconds = HearingModel.weeklyBudgetSeconds

        var todayListening = 0.0
        for bucket in buckets.values {
            if bucket.hour >= todayStart, bucket.hour < weekEnd {
                todayListening += bucket.listeningSeconds
            }
            guard bucket.hour >= weekStart, bucket.hour < weekEnd else { continue }
            report.weekListeningSeconds += bucket.listeningSeconds
            report.weekDoseSeconds += bucket.doseSeconds
            report.weekHighVolumeSeconds += bucket.highVolumeSeconds
            report.weekUnprotectedHighSeconds += bucket.unprotectedHighSeconds
            report.weekLongestHighStreakSeconds = max(report.weekLongestHighStreakSeconds,
                                                      bucket.longestHighStreakSeconds)
            report.weekMaxActual = max(report.weekMaxActual, bucket.maxActual)
            report.weekIntercepts += bucket.intercepts
            report.weekConfirms += bucket.confirms
        }
        report.todayListeningSeconds = todayListening

        var daily: [DailyExposure] = []
        for offset in stride(from: Self.chartDays - 1, through: 0, by: -1) {
            guard let dayStart = calendar.date(byAdding: .day, value: -offset, to: todayStart),
                  let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) else { continue }
            var listening = 0.0, dose = 0.0, high = 0.0, unprotected = 0.0
            var maxActual: Float = 0
            var intercepts = 0, confirms = 0
            for bucket in buckets.values where bucket.hour >= dayStart && bucket.hour < dayEnd {
                listening += bucket.listeningSeconds
                dose += bucket.doseSeconds
                high += bucket.highVolumeSeconds
                unprotected += bucket.unprotectedHighSeconds
                maxActual = max(maxActual, bucket.maxActual)
                intercepts += bucket.intercepts
                confirms += bucket.confirms
            }
            daily.append(DailyExposure(
                id: dayStart,
                date: dayStart,
                label: Self.dayLabel(dayStart),
                listeningSeconds: listening,
                doseSeconds: dose,
                highVolumeSeconds: high,
                unprotectedHighSeconds: unprotected,
                maxActual: maxActual,
                intercepts: intercepts,
                confirms: confirms
            ))
        }
        report.daily = daily

        if report.weekListeningSeconds < 60 {
            report.risk = .collecting
        } else if report.weekDoseSeconds >= HearingModel.weeklyBudgetSeconds {
            report.risk = .high
        } else if report.weekDoseSeconds >= HearingModel.weeklyBudgetSeconds * 0.5 {
            report.risk = .caution
        } else {
            report.risk = .low
        }
        return report
    }

    private static let chartDays = 7

    private static func dayLabel(_ date: Date) -> String {
        let comps = Calendar.current.dateComponents([.month, .day], from: date)
        return "\(comps.month ?? 0)/\(comps.day ?? 0)"
    }

    // MARK: Export

    func exportCSV() -> Data {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"

        var lines: [String] = [
            "时间,类型,设备,传输,保护模式,系统音量%,实际输出%,安全上限%,会话放行,正在播放,说明"
        ]
        for entry in entries {
            let fields: [String] = [
                formatter.string(from: entry.timestamp),
                entry.kind.title,
                entry.deviceName,
                entry.transportLabel,
                entry.modeTitle,
                "\(entry.systemPercent)",
                "\(entry.actualPercent)",
                "\(entry.capPercent)",
                entry.sessionAuthorized ? "是" : "否",
                entry.playing ? "是" : "否",
                entry.note
            ]
            lines.append(fields.map(Self.csvEscape).joined(separator: ","))
        }
        let text = "\u{FEFF}" + lines.joined(separator: "\r\n")
        return Data(text.utf8)
    }

    private static func csvEscape(_ field: String) -> String {
        if field.contains(",") || field.contains("\"") || field.contains("\n") || field.contains("\r") {
            return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return field
    }
}