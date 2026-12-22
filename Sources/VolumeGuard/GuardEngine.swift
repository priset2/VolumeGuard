import Foundation
import Combine
import CoreAudio

/// 音量护栏的核心控制器。所有 CoreAudio 状态只在内部串行队列 `queue` 上读写；
/// 对外通过 `@Published snapshot` 给 SwiftUI 提供不可变快照。
final class GuardEngine: ObservableObject {

    @Published private(set) var snapshot: EngineSnapshot = .empty

    /// 需要弹出安全警告时在主线程调用。
    var onAlert: ((InterceptEvent) -> Void)?
    /// 需要关闭正在显示的警告时在主线程调用。
    var onDismissAlert: (() -> Void)?

    private let queue: DispatchQueue
    private let monitor: CoreAudioMonitor
    private let logStore: VolumeLogStore

    private var settings: AppSettings
    private var records: [InterceptRecord]
    private var devices: [OutputDevice] = []
    private var current: OutputDevice?

    private var mode: GuardMode = .idle
    private var modeDetail: String = ""
    private var sessionAuthorized = false
    private var pending: InterceptEvent?
    private var pendingRecordID: UUID?
    /// 用户刚拒绝过一次高音量拦截后，短暂合并同一请求的重复告警，避免外部程序反复写入导致弹窗风暴。
    private var lastDeclineAt = Date.distantPast
    private var lastDeclineRequested: Float = -1

    /// 护栏内用户期望的实际输出音量（0...cap）；授权高音量后等于系统音量。
    private var desiredActual: Float = 0
    /// 最近一次认可/写入的物理音量基线。
    private var lastHardwareH: Float = 0
    private var actualVolume: Float?
    private var systemVolume: Float?
    private var lastWrittenH: Float = -1
    private var ignoreOwnWritesUntil: Date = .distantPast
    private var safetyMuted = false

    private var limiter: PreOutputLimiter?
    private var activeTimer: DispatchSourceTimer?
    private var lastCallbackCount: UInt64 = 0
    private var stalledChecks = 0

    private var probe: PreOutputLimiter?
    private var probeTimer: DispatchSourceTimer?
    private var probeStartedAt: Date?

    private var rearmWorkItem: DispatchWorkItem?
    private var tapConfirmed: Bool
    private var started = false
    private var isShuttingDown = false

    // 音量日志 / 听力暴露 / 兜底轮询
    private var exposureTimer: DispatchSourceTimer?
    private var fallbackTimer: DispatchSourceTimer?
    private var formatChangeWorkItem: DispatchWorkItem?
    private var lastFormatRebuildAt = Date.distantPast
    private var decreaseVerifyWork: DispatchWorkItem?
    private var lastPlaying = false
    /// 临时放行后，是否已经出现过超过安全上限的音量；用于判断何时可以自动恢复护栏。
    private var authorizedHighWater = false
    /// 是否允许创建输出前限幅（CoreAudio Tap）；关闭后使用即时回压。
    private var preOutputEnabled = true
    /// 固定音量点开关变化时通知 AppDelegate 更新守护进程。
    var onFixedVolumeSettingsChanged: ((Bool, Double) -> Void)?

    private var cap: Float {
        Float(min(max(settings.safeCap, 0.10), 0.80))
    }

    /// 护栏态硬件钉住的音量：比安全上限高 25 个百分点，给软件增益留出余量。
    /// 这样即使用户把实际音量调到安全上限（增益接近或等于 1），系统把硬件瞬间拉到 100% 时，
    /// 进入耳机的输出仍被限制在约 cap/ceiling；崩溃强杀后残留的硬件音量也不会是 100%。
    private var guardCeiling: Float {
        min(1, cap + 0.25)
    }

    // MARK: - Lifecycle

    init() {
        queue = DispatchQueue(label: "com.hainabaichuan.volumeguard.engine", qos: .userInteractive)
        monitor = CoreAudioMonitor(queue: queue)
        settings = SettingsStore.load()
        records = SettingsStore.loadRecords()
        tapConfirmed = SettingsStore.tapPermissionConfirmed
        preOutputEnabled = settings.preOutputEnabled
        logStore = VolumeLogStore()
    }

    /// 自检用：读取当前软件增益。
    func debugLimiterGain() -> Float? {
        queue.sync { limiter?.currentGain() }
    }

    /// 仅供离屏预览/诊断使用：直接安装一个快照，不启动音频引擎。
    func installPreviewSnapshot(_ snap: EngineSnapshot) {
        snapshot = snap
    }

    func start() {
        queue.async { [weak self] in
            guard let self, !self.started else { return }
            self.started = true
            self.monitor.onDefaultDeviceChanged = { [weak self] in
                self?.handleDefaultDeviceChanged(initial: false)
            }
            self.monitor.onDeviceListChanged = { [weak self] in
                self?.handleDeviceListChanged()
            }
            self.monitor.onVolumeChanged = { [weak self] in
                self?.handleVolumeNotification()
            }
            self.monitor.onDeviceFormatChanged = { [weak self] in
                self?.handleDeviceFormatChanged()
            }
            self.monitor.start()
            self.refreshDevices()
            self.handleDefaultDeviceChanged(initial: true)
            self.startExposureTimer()
            self.publish()
        }
    }

    /// 主线程退出时调用：保住当前实际音量，拆掉 Tap，把声音交还给系统。
    func shutdown() {
        cancelDecreaseVerify()
        queue.sync {
            guard !self.isShuttingDown else { return }
            self.isShuttingDown = true
            self.cancelRearm()
            self.cancelFormatChange()
            self.stopExposureTimer()
            self.stopFallbackPoll()
            self.dismissPending(notify: false)
            self.stopProbe()
            self.stopActiveWatchdog()
            if self.mode == .preOutput, self.limiter != nil, !self.sessionAuthorized {
                _ = self.writeRawHardware(self.desiredActual)
            }
            self.limiter?.stop()
            self.limiter = nil
            self.monitor.stop()
            self.logStore.flushAndWait()
            AppLog.info("VolumeGuard shutdown; hardware volume restored")
        }
    }

    /// 系统唤醒后重建音频链路。
    func handleSystemWake() {
        queue.async { [weak self] in
            guard let self, !self.isShuttingDown else { return }
            self.lastPlaying = false
            self.refreshDevices()
            self.reconfigure(reason: .policyChanged, alertIfHigh: false)
        }
    }

    // MARK: - UI actions

    func setProtectionEnabled(_ enabled: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.settings.protectionEnabled = enabled
            SettingsStore.save(self.settings)
            AppLog.info("protectionEnabled -> \(enabled)")
            self.reconfigure(reason: .policyChanged, alertIfHigh: false)
        }
    }

    /// 开启/关闭“输出前限幅（事前拦截）”。关闭后不再创建 Tap，系统音量键与系统 HUD 恢复原生行为，
    /// 仅保留即时回压（事后回压）。切换会重建当前设备的音频链路并保留实际音量。
    func setPreOutputEnabled(_ enabled: Bool) {
        queue.async { [weak self] in
            guard let self, self.settings.preOutputEnabled != enabled else { return }
            self.settings.preOutputEnabled = enabled
            self.preOutputEnabled = enabled
            SettingsStore.save(self.settings)
            AppLog.info("preOutputEnabled -> \(enabled)")
            self.reconfigure(reason: .policyChanged, alertIfHigh: false)
        }
    }

    func setScope(_ scope: ProtectionScope) {
        queue.async { [weak self] in
            guard let self, self.settings.scope != scope else { return }
            self.settings.scope = scope
            SettingsStore.save(self.settings)
            AppLog.info("scope -> \(scope.rawValue)")
            self.reconfigure(reason: .policyChanged, alertIfHigh: false)
        }
    }

    func setDeviceSelected(_ uid: String, selected: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            var set = Set(self.settings.selectedDeviceUIDs)
            if selected { set.insert(uid) } else { set.remove(uid) }
            self.settings.selectedDeviceUIDs = Array(set).sorted()
            SettingsStore.save(self.settings)
            if self.settings.scope == .selected {
                self.reconfigure(reason: .policyChanged, alertIfHigh: false)
            } else {
                self.publish()
            }
        }
    }

    /// 拖动安全上限滑块时只更新草稿，不立刻重建音频链路。
    func previewSafeCap(_ value: Double) {
        queue.async { [weak self] in
            guard let self else { return }
            self.settings.safeCap = min(max(value, 0.10), 0.80)
            self.publish()
        }
    }

    /// 松开滑块后提交并重新配置保护。
    func commitSafeCap(_ value: Double) {
        queue.async { [weak self] in
            guard let self else { return }
            let clamped = min(max(value, 0.10), 0.80)
            let changed = abs(clamped - self.settings.safeCap) > 0.0001
            self.settings.safeCap = clamped
            SettingsStore.save(self.settings)
            self.settings = SettingsStore.load()
            self.reconfigure(reason: .policyChanged, alertIfHigh: false)
            if changed {
                AppLog.info("safeCap -> \(Fmt.percent(clamped))%")
            }
        }
    }

    /// 开启/关闭“打开与退出时固定音量点”。
    func setFixedVolumeEnabled(_ enabled: Bool) {
        queue.async { [weak self] in
            guard let self, self.settings.fixedVolumeEnabled != enabled else { return }
            self.settings.fixedVolumeEnabled = enabled
            SettingsStore.save(self.settings)
            AppLog.info("fixedVolumeEnabled -> \(enabled)")
            self.publish()
            let level = self.settings.fixedVolume
            DispatchQueue.main.async { self.onFixedVolumeSettingsChanged?(enabled, level) }
        }
    }

    /// 调整固定音量点的百分比（0...1）。
    func setFixedVolume(_ level: Double) {
        queue.async { [weak self] in
            guard let self else { return }
            let clamped = min(max(level, 0), 1)
            guard abs(clamped - self.settings.fixedVolume) > 0.0001 else { return }
            self.settings.fixedVolume = clamped
            SettingsStore.save(self.settings)
            self.publish()
            let enabled = self.settings.fixedVolumeEnabled
            DispatchQueue.main.async { self.onFixedVolumeSettingsChanged?(enabled, clamped) }
        }
    }

    /// 面板滑块：0...1 的实际输出音量。
    func setActualVolume(_ value: Float) {
        queue.async { [weak self] in
            guard let self, self.pending == nil || self.pending?.isDemo == true else { return }
            guard self.mode.isProtecting, self.current != nil else { return }
            let target = min(max(value, 0), 1)
            let cap = self.cap
            self.lastDeclineAt = .distantPast
            self.lastDeclineRequested = -1

            if self.sessionAuthorized {
                let ok = self.writeRawHardware(target)
                self.limiter?.setGain(1.0)
                self.desiredActual = ok ? target : (self.systemVolume ?? target)
                self.lastHardwareH = self.desiredActual
                self.actualVolume = self.desiredActual
                self.systemVolume = self.desiredActual
                if target <= cap + 0.001 { self.scheduleRearm() } else { self.cancelRearm() }
            } else if self.mode == .preOutput {
                let ceiling = self.guardCeiling
                let clamped = min(target, cap)
                self.desiredActual = clamped
                self.limiter?.setGain(ceiling > 0 ? clamped / ceiling : 0)
                let ok = self.writeRawHardware(ceiling)
                if !ok { self.limiter?.setGain(0) }
                self.safetyMuted = !ok
                self.actualVolume = ok ? clamped : 0
                self.systemVolume = ok ? ceiling : (self.systemVolume ?? ceiling)
                self.lastHardwareH = ok ? ceiling : (self.systemVolume ?? ceiling)
            } else {
                let clamped = min(target, cap)
                let ok = self.writeRawHardware(clamped)
                self.desiredActual = ok ? clamped : (self.systemVolume ?? clamped)
                self.lastHardwareH = self.desiredActual
                self.actualVolume = self.desiredActual
                self.systemVolume = self.desiredActual
            }
            self.publish()
        }
    }

    /// 面板上的“临时放开上限”：先弹确认，确认后保持当前实际音量不变，仅解除安全上限。
    func requestManualUnlock() {
        queue.async { [weak self] in
            guard let self, self.pending == nil, !self.sessionAuthorized,
                  self.mode.isProtecting, let device = self.current else { return }
            let actual = self.actualVolume ?? min(self.desiredActual, self.cap)
            let event = InterceptEvent(
                id: UUID(),
                timestamp: Date(),
                deviceName: device.name,
                deviceUID: device.uid,
                requestedVolume: 1.0,
                restoredTo: actual,
                safeCap: self.cap,
                reactionMs: 0,
                restoreFailed: false,
                reason: .manualUnlock,
                isDemo: false,
                actualAfter: actual,
                preOutputLimiterActive: self.mode == .preOutput,
                isManualUnlock: true
            )
            self.pending = event
            self.pendingRecordID = nil
            self.publish()
            DispatchQueue.main.async { self.onAlert?(event) }
        }
    }

    /// “立即恢复护栏”。
    func restoreGuardNow() {
        queue.async { [weak self] in
            guard let self else { return }
            self.cancelRearm()
            self.performRearm(force: true)
            self.publish()
        }
    }

    /// 尝试重新启用输出前限幅（会再次触发系统音频权限请求）。
    func retryPreOutput() {
        queue.async { [weak self] in
            guard let self, self.pending == nil, self.settings.protectionEnabled,
                  let device = self.current, self.isDeviceProtected(device),
                  device.hasVolumeControl, self.mode != .preOutput else { return }
            if !self.settings.preOutputEnabled {
                self.settings.preOutputEnabled = true
                self.preOutputEnabled = true
                SettingsStore.save(self.settings)
            }
            self.stopProbe()
            self.stopActiveWatchdog()
            self.limiter?.stop()
            self.limiter = nil
            let h = self.monitor.readVolume(deviceID: device.audioID, elements: device.volumeElements) ?? 1.0
            if self.tapConfirmed {
                self.startActivePreOutputGuard(device: device, hOld: h, alertReason: nil)
            } else {
                self.startPermissionProbe(device: device, hOld: h, alertReason: nil)
            }
            self.publish()
        }
    }

    func previewAlert() {
        queue.async { [weak self] in
            guard let self, let device = self.current else { return }
            let actual = self.actualVolume ?? min(self.desiredActual, self.cap)
            let event = InterceptEvent(
                id: UUID(),
                timestamp: Date(),
                deviceName: device.name,
                deviceUID: device.uid,
                requestedVolume: 1.0,
                restoredTo: actual,
                safeCap: self.cap,
                reactionMs: 1.4,
                restoreFailed: false,
                reason: .demo,
                isDemo: true,
                actualAfter: actual,
                preOutputLimiterActive: self.mode == .preOutput,
                isManualUnlock: false
            )
            DispatchQueue.main.async { self.onAlert?(event) }
        }
    }

    func confirmAlert(_ event: InterceptEvent) {
        queue.async { [weak self] in
            guard let self, let currentPending = self.pending, currentPending.id == event.id else { return }
            AppLog.info("alert confirmed: requested=\(event.requestedPercent)% manual=\(event.isManualUnlock)")
            self.resolveConfirm()
        }
    }

    func declineAlert(_ event: InterceptEvent) {
        queue.async { [weak self] in
            guard let self, let currentPending = self.pending, currentPending.id == event.id else { return }
            AppLog.info("alert declined/kept safe")
            self.resolveDecline()
        }
    }

    // MARK: - Device & policy handling

    private func refreshDevices() {
        devices = monitor.selectableOutputDevices().sorted { lhs, rhs in
            if lhs.isBluetooth != rhs.isBluetooth { return lhs.isBluetooth }
            if lhs.isBuiltIn != rhs.isBuiltIn { return !lhs.isBuiltIn }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    private func handleDeviceListChanged() {
        guard !isShuttingDown else { return }
        refreshDevices()
        let newDefaultID = monitor.defaultOutputDeviceID()
        if let newDefaultID, newDefaultID == current?.audioID,
           let updated = monitor.makeOutputDevice(newDefaultID) {
            if updated != current {
                current = updated
                reconfigure(reason: .policyChanged, alertIfHigh: false)
                return
            }
            publish()
            return
        }
        handleDefaultDeviceChanged(initial: false)
    }

    private func handleDefaultDeviceChanged(initial: Bool) {
        guard !isShuttingDown else { return }
        let newID = monitor.defaultOutputDeviceID()
        let newDevice = newID.flatMap { monitor.makeOutputDevice($0) }
        refreshDevices()

        if !initial, let newDevice, let current,
           newDevice.uid == current.uid, newDevice.audioID == current.audioID {
            if newDevice != current {
                self.current = newDevice
                reconfigure(reason: .policyChanged, alertIfHigh: false)
            }
            return
        }

        // 设备变化：先安全收尾旧设备（把实际音量还原成正常路径音量），再切换。
        cancelRearm()
        dismissPending(notify: true)
        // 切到 HFP 语音模式时不要再向系统写回音量（此时属性不可写，且会影响通话音频）。
        let voiceTransition = current.map {
            $0.isBluetooth && monitor.isBluetoothVoiceMode(deviceID: $0.audioID)
        } ?? false
        if voiceTransition {
            stopActiveWatchdog()
            stopProbe()
            stopFallbackPoll()
            limiter?.stop()
            limiter = nil
            probe = nil
            safetyMuted = false
        } else {
            teardownHardware(restoreVolume: true)
        }
        sessionAuthorized = false
        authorizedHighWater = false
        limiter = nil
        probe = nil

        current = newDevice
        if let newDevice {
            monitor.bindVolumeListeners(deviceID: newDevice.audioID, elements: newDevice.volumeElements)
            monitor.bindFormatListeners(deviceID: newDevice.audioID)
        } else {
            monitor.removeVolumeListeners()
            monitor.removeFormatListeners()
        }
        AppLog.info("default output -> \(newDevice?.name ?? "none") (uid=\(newDevice?.uid ?? "-"))")

        guard let device = newDevice else {
            mode = settings.protectionEnabled ? .idle : .disabled
            modeDetail = settings.protectionEnabled ? "没有可用的输出设备。" : "保护已关闭。"
            actualVolume = nil
            systemVolume = nil
            publish()
            return
        }

        if !settings.protectionEnabled {
            mode = .disabled
            modeDetail = "保护已关闭。"
            syncCurrentVolume(device)
            publish()
            return
        }

        guard isInProtectionScope(device) else {
            mode = .idle
            modeDetail = "当前设备不在保护范围内。"
            syncCurrentVolume(device)
            publish()
            return
        }
        if device.isBluetooth && monitor.isBluetoothVoiceMode(deviceID: device.audioID) {
            enterVolumeUnavailable(device: device)
            return
        }
        guard device.hasVolumeControl else {
            enterVolumeUnavailable(device: device)
            return
        }

        configureGuard(for: device, reason: initial ? .launch : .deviceConnected, alertIfHigh: true)
        publish()
    }

    private func reconfigure(reason: InterceptReason, alertIfHigh: Bool) {
        guard !isShuttingDown else { return }
        cancelRearm()
        cancelFormatChange()
        cancelDecreaseVerify()
        dismissPending(notify: true)
        // 切到 HFP 语音模式时不要再向系统写回音量（此时属性不可写，且会影响通话音频）。
        let voiceTransition = current.map {
            $0.isBluetooth && monitor.isBluetoothVoiceMode(deviceID: $0.audioID)
        } ?? false
        if voiceTransition {
            stopActiveWatchdog()
            stopProbe()
            stopFallbackPoll()
            limiter?.stop()
            limiter = nil
            probe = nil
            safetyMuted = false
        } else {
            teardownHardware(restoreVolume: true)
        }
        sessionAuthorized = false
        authorizedHighWater = false
        limiter = nil
        probe = nil

        guard let existing = current else {
            mode = settings.protectionEnabled ? .idle : .disabled
            modeDetail = settings.protectionEnabled ? "没有可用的输出设备。" : "保护已关闭。"
            actualVolume = nil
            systemVolume = nil
            publish()
            return
        }

        // 采样率/格式变化后重新读取设备能力，避免沿用 A2DP 时期缓存的音量元素。
        var device = existing
        if let fresh = monitor.makeOutputDevice(existing.audioID) {
            device = fresh
            current = fresh
            if let idx = devices.firstIndex(where: { $0.audioID == fresh.audioID }) {
                devices[idx] = fresh
            }
        }
        monitor.bindVolumeListeners(deviceID: device.audioID, elements: device.volumeElements)
        monitor.bindFormatListeners(deviceID: device.audioID)

        if !settings.protectionEnabled {
            mode = .disabled
            modeDetail = "保护已关闭。"
            syncCurrentVolume(device)
            publish()
            return
        }

        guard isInProtectionScope(device) else {
            mode = .idle
            modeDetail = "当前设备不在保护范围内。"
            syncCurrentVolume(device)
            publish()
            return
        }
        if device.isBluetooth && monitor.isBluetoothVoiceMode(deviceID: device.audioID) {
            enterVolumeUnavailable(device: device)
            return
        }
        let liveElements = monitor.liveVolumeElements(deviceID: device.audioID, channelCount: device.outputChannels)
        guard device.hasVolumeControl, !liveElements.isEmpty,
              monitor.readVolume(deviceID: device.audioID, elements: liveElements) != nil else {
            enterVolumeUnavailable(device: device)
            return
        }

        configureGuard(for: device, reason: reason, alertIfHigh: alertIfHigh)
        publish()
    }

    private func syncCurrentVolume(_ device: OutputDevice) {
        let h = monitor.readVolume(deviceID: device.audioID, elements: device.volumeElements) ?? 0
        lastHardwareH = h
        desiredActual = h
        actualVolume = h
        systemVolume = h
    }

    private func isInProtectionScope(_ device: OutputDevice) -> Bool {
        guard settings.protectionEnabled else { return false }
        guard device.isSelectable, device.outputChannels > 0 else { return false }
        switch settings.scope {
        case .bluetooth:
            return device.isBluetooth
        case .all:
            return true
        case .selected:
            return settings.selectedDeviceUIDs.contains(device.uid)
        }
    }

    private func isDeviceProtected(_ device: OutputDevice) -> Bool {
        guard isInProtectionScope(device) else { return false }
        return device.hasVolumeControl
    }

    /// 蓝牙耳机切到 HFP（微信语音输入、通话）时，系统音量属性可能暂时不可读/不可写；
    /// 此时安静地挂起保护，不弹出“音量骤升”误报，也不反复写音量干扰麦克风。
    private func enterVolumeUnavailable(device: OutputDevice) {
        cancelRearm()
        cancelDecreaseVerify()
        dismissPending(notify: true)
        stopActiveWatchdog()
        stopProbe()
        stopFallbackPoll()
        limiter?.stop()
        limiter = nil
        probe = nil
        safetyMuted = false

        mode = .idle
        if device.isBluetooth && monitor.isBluetoothVoiceMode(deviceID: device.audioID) {
            modeDetail = "检测到蓝牙耳机正在用于语音输入/通话（HFP 模式），系统音量暂不可控，保护已临时挂起；语音结束后会自动恢复。"
        } else {
            modeDetail = "当前输出设备的系统音量暂不可读取或控制，保护已临时挂起；设备恢复后会自动重建。"
        }
        actualVolume = nil
        systemVolume = nil
        AppLog.info("protection suspended: \(modeDetail)")
        publish()
    }

    // MARK: - Starting guard variants

    private func configureGuard(for device: OutputDevice, reason: InterceptReason, alertIfHigh: Bool) {
        guard let hOld = monitor.readVolume(deviceID: device.audioID, elements: device.volumeElements) else {
            enterVolumeUnavailable(device: device)
            return
        }
        let alertReason: InterceptReason? = alertIfHigh ? reason : nil
        guard preOutputEnabled else {
            startFallback(device: device, hOld: hOld, alertReason: alertReason, pendingProbe: false)
            return
        }
        if tapConfirmed {
            startActivePreOutputGuard(device: device, hOld: hOld, alertReason: alertReason)
        } else {
            startPermissionProbe(device: device, hOld: hOld, alertReason: alertReason)
        }
    }

    /// 回压模式（以及探测权限期间的临时保护）。
    private func startFallback(device: OutputDevice, hOld: Float, alertReason: InterceptReason?,
                               pendingProbe: Bool) {
        stopActiveWatchdog()
        stopProbe()
        limiter?.stop()
        limiter = nil
        safetyMuted = false

        let cap = self.cap
        var h = monitor.readVolume(deviceID: device.audioID, elements: device.volumeElements) ?? hOld
        var requestedHigh: Float?

        if h > cap + 0.02 {
            requestedHigh = h
            let ok = writeRawHardware(cap)
            if ok {
                h = cap
                desiredActual = cap
            } else {
                // 音量不可写（典型场景：微信语音输入把蓝牙耳机切到 HFP）。
                // 此时读数可能是瞬时异常值，不能算“拦截成功”，也不应误报骤升。
                enterVolumeUnavailable(device: device)
                return
            }
        } else {
            lastHardwareH = h
            desiredActual = h
        }

        actualVolume = desiredActual
        systemVolume = h
        mode = pendingProbe ? .permissionPending : .postClamp
        if pendingProbe {
            modeDetail = "正在请求系统音频录制权限：请在弹出的系统提示中点击“允许”，并播放任意声音完成启用。当前先以即时回压保护。"
        } else if !preOutputEnabled {
            modeDetail = "已关闭输出前限幅（事前拦截）：当前仅在系统音量升高后立即回压，系统音量键与音量 HUD 恢复原生行为。"
        } else {
            modeDetail = "输出前限幅未启用：当前靠属性监听在音量升高时立即写回（仅事后回压）。"
        }

        if let requestedHigh, let alertReason, pending == nil {
            let event = makeEvent(
                device: device,
                requestedH: requestedHigh,
                restoredH: cap,
                reason: alertReason,
                restoreFailed: false,
                actualAfter: desiredActual,
                preOutputActive: false
            )
            addRecord(event, outcome: .blocked)
            pending = event
            pendingRecordID = event.id
            presentAlert(event)
        }
        startFallbackPoll()
    }

    private func startPermissionProbe(device: OutputDevice, hOld: Float, alertReason: InterceptReason?) {
        // 先进入回压保护并发布快照，再启动不会影响原输出的探测 Tap。
        // 首次触发系统音频授权弹窗时，创建 Tap 的调用会停在弹窗上；提前发布可避免面板仍显示空状态。
        startFallback(device: device, hOld: hOld, alertReason: alertReason, pendingProbe: true)
        publish()
        stopProbe()
        do {
            let p = try PreOutputLimiter(deviceID: device.audioID, deviceUID: device.uid, mode: .probe, initialGain: 0)
            probe = p
            probeStartedAt = Date()
            startProbeTimer()
        } catch {
            mode = .postClamp
            modeDetail = "无法探测系统音频权限：\(error.localizedDescription)。当前仅即时回压。"
            AppLog.info("probe creation failed: \(error.localizedDescription)")
            publish()
        }
    }

    /// 输出前限幅（CoreAudio Tap + 私有聚合设备）。系统硬件音量钉在护栏值 guardCeiling
    /// （比安全上限高 25 个百分点，给软件增益留余量），软件增益 = 实际目标音量 / ceiling；
    /// 实时回调在音频进入耳机前乘以该增益。
    private func startActivePreOutputGuard(device: OutputDevice, hOld: Float, alertReason: InterceptReason?) {
        guard preOutputEnabled else {
            startFallback(device: device, hOld: hOld, alertReason: alertReason, pendingProbe: false)
            return
        }
        stopProbe()
        stopActiveWatchdog()
        stopFallbackPoll()
        limiter?.stop()
        limiter = nil

        let cap = self.cap
        let ceiling = self.guardCeiling
        var h = monitor.readVolume(deviceID: device.audioID, elements: device.volumeElements) ?? hOld
        var requestedHigh: Float?
        if h > cap + 0.02 {
            requestedHigh = h
            _ = writeRawHardware(ceiling)
        }

        do {
            let l = try PreOutputLimiter(deviceID: device.audioID, deviceUID: device.uid, mode: .active, initialGain: 0)
            limiter = l

            h = monitor.readVolume(deviceID: device.audioID, elements: device.volumeElements) ?? h
            if h > cap + 0.02 {
                requestedHigh = h
                _ = writeRawHardware(ceiling)
                h = monitor.readVolume(deviceID: device.audioID, elements: device.volumeElements) ?? ceiling
            }

            let clamped = min(max(h, 0), cap)
            desiredActual = clamped
            let pinOK = writeRawHardware(ceiling)
            guard pinOK else {
                // 无法把硬件音量钉在护栏值时（语音输入/通话切换瞬间），事前限幅不成立。
                // 不静音、不误报，挂起保护等待格式恢复。
                l.stop()
                limiter = nil
                enterVolumeUnavailable(device: device)
                return
            }
            lastHardwareH = ceiling
            systemVolume = ceiling
            let gain = ceiling > 0 ? clamped / ceiling : 0
            l.setGain(gain)

            actualVolume = clamped
            mode = .preOutput
            modeDetail = "音频在进入「\(device.name)」前已加软件限幅。系统音量显示固定在 \(Fmt.percent(ceiling))%，请用本面板或系统音量键调节实际音量（0–\(Fmt.percent(cap))%）。"
            startActiveWatchdog()

            if let requestedHigh, let alertReason, pending == nil {
                let event = makeEvent(
                    device: device,
                    requestedH: requestedHigh,
                    restoredH: pinOK ? desiredActual : h,
                    reason: alertReason,
                    restoreFailed: !pinOK,
                    actualAfter: desiredActual,
                    preOutputActive: true
                )
                addRecord(event, outcome: .blocked)
                pending = event
                pendingRecordID = event.id
                presentAlert(event)
            }
            AppLog.info("pre-output limiter active on \(device.name); desired=\(Fmt.percent(clamped))% pin=\(pinOK)")
        } catch {
            AppLog.info("active limiter failed: \(error.localizedDescription)")
            startFallback(device: device, hOld: h, alertReason: alertReason, pendingProbe: false)
            // 创建限幅器前可能已经把高音量写回安全上限，startFallback 读到的已是压低后的值，
            // 这里补回最初的高音量警告，避免“静默压低”丢失提示；若已挂起保护则不再误报。
            if let requestedHigh, let alertReason, pending == nil,
               mode == .postClamp || mode == .permissionPending {
                let actual = actualVolume ?? min(cap, requestedHigh)
                let event = makeEvent(
                    device: device,
                    requestedH: requestedHigh,
                    restoredH: actual,
                    reason: alertReason,
                    restoreFailed: false,
                    actualAfter: actual,
                    preOutputActive: false,
                    reactionMs: 0.4
                )
                addRecord(event, outcome: .blocked)
                pending = event
                pendingRecordID = event.id
                presentAlert(event)
            }
            mode = .postClamp
            modeDetail = "无法启用输出前限幅：\(error.localizedDescription)。当前仅即时回压。"
            publish()
        }
    }

    // MARK: - Volume notifications

    private func handleVolumeNotification() {
        guard !isShuttingDown else { return }
        guard let device = current else { return }
        if device.isBluetooth && monitor.isBluetoothVoiceMode(deviceID: device.audioID) {
            if isInProtectionScope(device),
               mode == .preOutput || mode == .postClamp || mode == .permissionPending {
                enterVolumeUnavailable(device: device)
            }
            return
        }
        guard let h = monitor.readVolume(deviceID: device.audioID, elements: device.volumeElements) else { return }

        // 自己的写入回音：数值与刚写入值一致，直接吞掉。
        if abs(h - lastHardwareH) < 0.002 {
            systemVolume = h
            publish()
            return
        }
        if Date() < ignoreOwnWritesUntil, abs(h - lastWrittenH) < 0.015 {
            systemVolume = h
            return
        }

        if let existing = pending, !existing.isManualUnlock {
            // 警告等待用户处理期间：持续把音量按回原来的基线。手动放行的等待提示不拦音量。
            let target: Float
            if mode == .preOutput && !sessionAuthorized {
                target = guardCeiling
            } else {
                target = lastHardwareH
            }
            _ = writeRawHardware(target)
            publish()
            return
        }

        switch mode {
        case .preOutput:
            if h < lastHardwareH - 0.001 {
                // 蓝牙耳机在写入/切换瞬间可能短暂回报 0 或中间值；先复核再做“调低”处理，
                // 避免把瞬时读数当成用户连续按音量减，把实际音量误降到 0。
                cancelDecreaseVerify()
                let work = DispatchWorkItem { [weak self] in
                    guard let self, !self.isShuttingDown else { return }
                    self.decreaseVerifyWork = nil
                    guard self.mode == .preOutput, self.pending == nil,
                          let device = self.current,
                          let h2 = self.monitor.readVolume(deviceID: device.audioID, elements: device.volumeElements) else { return }
                    if self.sessionAuthorized {
                        self.handleAuthorizedExternal(h2)
                    } else {
                        self.handleGuardedPreOutputExternal(h2)
                    }
                    self.publish()
                }
                decreaseVerifyWork = work
                queue.asyncAfter(deadline: .now() + 0.06, execute: work)
                return
            }
            cancelDecreaseVerify()
            if !sessionAuthorized {
                let ceiling = guardCeiling
                // 立体声设备逐声道写入时可能先回报一个中间值（例如 100% 写入中途读到 70%）。
                // 这类小幅上跳延迟 30ms 复核，合并成最终值；等待期间软件增益仍限制实际输出。
                if h > ceiling + 0.001 && h <= ceiling + 0.24 {
                    let work = DispatchWorkItem { [weak self] in
                        guard let self, !self.isShuttingDown else { return }
                        self.decreaseVerifyWork = nil
                        guard self.mode == .preOutput, self.pending == nil, !self.sessionAuthorized,
                              let device = self.current,
                              let h2 = self.monitor.readVolume(deviceID: device.audioID, elements: device.volumeElements) else { return }
                        self.handleGuardedPreOutputExternal(h2)
                        self.publish()
                    }
                    decreaseVerifyWork = work
                    queue.asyncAfter(deadline: .now() + 0.03, execute: work)
                    return
                }
            }
            if sessionAuthorized {
                handleAuthorizedExternal(h)
            } else {
                handleGuardedPreOutputExternal(h)
            }
        case .postClamp, .permissionPending:
            if h < lastHardwareH - 0.001 {
                cancelDecreaseVerify()
                let work = DispatchWorkItem { [weak self] in
                    guard let self, !self.isShuttingDown else { return }
                    self.decreaseVerifyWork = nil
                    guard (self.mode == .postClamp || self.mode == .permissionPending),
                          self.pending == nil,
                          let device = self.current,
                          let h2 = self.monitor.readVolume(deviceID: device.audioID, elements: device.volumeElements) else { return }
                    if self.sessionAuthorized {
                        self.handleAuthorizedExternal(h2)
                    } else {
                        self.handleFallbackGuardedExternal(h2)
                    }
                    self.publish()
                }
                decreaseVerifyWork = work
                queue.asyncAfter(deadline: .now() + 0.06, execute: work)
                return
            }
            cancelDecreaseVerify()
            if sessionAuthorized {
                handleAuthorizedExternal(h)
            } else {
                handleFallbackGuardedExternal(h)
            }
        case .disabled, .idle:
            systemVolume = h
        }
        publish()
    }

    /// 护栏 + 输出前限幅：硬件音量钉在 guardCeiling，软件增益映射 0...cap。
    private func handleGuardedPreOutputExternal(_ h: Float) {
        let cap = self.cap
        let pinned = guardCeiling
        let delta = h - lastHardwareH

        // 明显高出护栏值 / 大跳变：立即拦截。
        if h > pinned + 0.24 || delta >= 0.25 {
            interceptJump(requestedH: h, reason: .suddenJump, restoreH: pinned, preOutputActive: true)
            return
        }

        if h > pinned + 0.001 {
            let step = h - pinned
            if desiredActual >= cap - 0.001 {
                // 已在安全上限，继续往上 = 请求高音量
                interceptJump(requestedH: h, reason: .suddenJump, restoreH: pinned, preOutputActive: true)
                return
            }
            desiredActual = min(cap, desiredActual + step)
        } else if h < pinned - 0.001 {
            let step = pinned - h
            // 蓝牙设备在写入/切换瞬间可能短暂回报 0 或大幅跳低；这类异常下降不改变实际音量，
            // 直接把硬件重新钉回护栏值（正常按键/滑块都是小幅步进）。
            // 蓝牙量化误差：写入 65% 后设备可能回报 62.5%，与刚写入值相差很小，不算用户调低。
            let quantizedEcho = abs(lastWrittenH - pinned) < 0.001 && step <= 0.04
            let suspicious = step >= 0.25 || h < 0.01 || quantizedEcho
            if suspicious {
                AppLog.info("ignore suspicious volume drop h=\(Fmt.percent(h))% pinned=\(Fmt.percent(pinned))% desired=\(Fmt.percent(desiredActual))%")
            } else {
                desiredActual = max(0, desiredActual - step)
            }
        }

        let gain = pinned > 0 ? min(1, desiredActual / pinned) : 0
        limiter?.setGain(gain)
        let ok = writeRawHardware(pinned)
        if ok {
            safetyMuted = false
            actualVolume = desiredActual
            systemVolume = pinned
        } else {
            limiter?.setGain(0)
            safetyMuted = true
            actualVolume = 0
            systemVolume = h
        }
    }

    /// 护栏 + 即时回压（没有 Tap 时）：系统音量超过 cap 就写回。
    private func handleFallbackGuardedExternal(_ h: Float) {
        let cap = self.cap
        if h > cap + 0.02 || h - lastHardwareH >= 0.28 {
            let target = min(lastHardwareH, cap)
            interceptJump(requestedH: h, reason: .suddenJump, restoreH: target, preOutputActive: false)
            return
        }
        lastHardwareH = h
        desiredActual = h
        actualVolume = h
        systemVolume = h
    }

    /// 已确认放行高音量：系统音量正常 1:1 变化，但仍拦截“突然跳升”。
    private func handleAuthorizedExternal(_ h: Float) {
        if h - lastHardwareH >= 0.22 {
            interceptJump(requestedH: h, reason: .suddenJump, restoreH: lastHardwareH,
                          preOutputActive: mode == .preOutput)
            return
        }
        lastHardwareH = h
        desiredActual = h
        actualVolume = h
        systemVolume = h
        if mode == .preOutput {
            limiter?.setGain(1.0)
        }
        if h > cap + 0.001 { authorizedHighWater = true }
        if h <= cap + 0.001 && authorizedHighWater {
            scheduleRearm()
        } else {
            cancelRearm()
        }
    }

    private func interceptJump(requestedH: Float, reason: InterceptReason, restoreH: Float,
                               preOutputActive: Bool) {
        guard let device = current else { return }
        if device.isBluetooth && monitor.isBluetoothVoiceMode(deviceID: device.audioID) {
            enterVolumeUnavailable(device: device)
            return
        }
        if let existing = pending {
            if existing.isManualUnlock {
                pending = nil
                pendingRecordID = nil
                DispatchQueue.main.async { self.onDismissAlert?() }
            } else {
                _ = writeRawHardware(restoreH)
                return
            }
        }
        // 刚拒绝后 2 秒内，外部同一程序仍反复把音量写成相同的高值：继续压回，但不再重复弹窗。
        if !sessionAuthorized && Date().timeIntervalSince(lastDeclineAt) < 2.0
            && abs(requestedH - lastDeclineRequested) < 0.08 {
            _ = writeRawHardware(restoreH)
            return
        }
        let t0 = CFAbsoluteTimeGetCurrent()
        let ok = writeRawHardware(restoreH)
        let reactionMs = max(0.05, (CFAbsoluteTimeGetCurrent() - t0) * 1000)
        if !ok && !preOutputActive && !sessionAuthorized {
            let live = monitor.liveVolumeElements(deviceID: device.audioID, channelCount: device.outputChannels)
            if live.isEmpty || (device.isBluetooth && monitor.isBluetoothVoiceMode(deviceID: device.audioID)) {
                enterVolumeUnavailable(device: device)
                return
            }
        }
        let cap = self.cap
        let actualAfter: Float

        if preOutputActive && !sessionAuthorized {
            if ok {
                let ceiling = guardCeiling
                limiter?.setGain(ceiling > 0 ? min(1, desiredActual / ceiling) : 0)
                safetyMuted = false
                actualAfter = desiredActual
            } else {
                limiter?.setGain(0)
                safetyMuted = true
                actualAfter = 0
            }
        } else if sessionAuthorized {
            actualAfter = ok ? restoreH : requestedH
        } else {
            actualAfter = ok ? min(restoreH, cap) : min(requestedH, 1)
            if ok {
                lastHardwareH = restoreH
                desiredActual = actualAfter
            }
        }

        actualVolume = actualAfter
        systemVolume = ok ? restoreH : requestedH
        let eventRestoredH: Float
        if preOutputActive && !sessionAuthorized {
            eventRestoredH = ok ? actualAfter : 0
        } else {
            eventRestoredH = ok ? restoreH : requestedH
        }

        let event = makeEvent(
            device: device,
            requestedH: requestedH,
            restoredH: eventRestoredH,
            reason: reason,
            restoreFailed: !ok,
            actualAfter: actualAfter,
            preOutputActive: preOutputActive,
            reactionMs: reactionMs
        )
        addRecord(event, outcome: .blocked)
        pending = event
        pendingRecordID = event.id
        AppLog.info("INTERCEPT device=\(device.name) requested=\(Fmt.percent(requestedH))% restored=\(Fmt.percent(restoreH))% actual=\(Fmt.percent(actualAfter))% ok=\(ok) preOutput=\(preOutputActive)")
        publish()
        presentAlert(event)
    }

    // MARK: - Alert resolution

    private func resolveConfirm() {
        guard let event = pending else { return }
        let recordID = pendingRecordID
        pending = nil
        pendingRecordID = nil
        let cap = self.cap

        if event.isManualUnlock {
            sessionAuthorized = true
            authorizedHighWater = false
            cancelRearm()
            if mode == .preOutput {
                let target = min(max(desiredActual, 0), cap)
                limiter?.setGain(1.0)
                let ok = writeRawHardware(target)
                desiredActual = ok ? target : (systemVolume ?? target)
                lastHardwareH = desiredActual
                actualVolume = desiredActual
                systemVolume = desiredActual
                if !ok {
                    modeDetail = "已解除上限，但写入系统音量失败，请手动调节。"
                } else {
                    modeDetail = "已临时解除安全上限（本次会话）。调高音量超过 \(Fmt.percent(cap))% 后再降回 \(Fmt.percent(cap))% 以下，会自动恢复护栏；也可点“恢复护栏”立即恢复。"
                }
            } else {
                actualVolume = lastHardwareH
                desiredActual = lastHardwareH
                modeDetail = "已临时解除安全上限（本次会话，仅即时回压）。调高音量超过 \(Fmt.percent(cap))% 后再降回 \(Fmt.percent(cap))% 以下会自动恢复护栏。"
            }
            safetyMuted = false
            AppLog.info("manual unlock confirmed; actual=\(Fmt.percent(actualVolume ?? 0))%")
            logStore.recordEvent(
                kind: .confirmed,
                state: observedState(),
                playing: lastPlaying,
                note: "解除安全上限 · 当前实际 \(Fmt.percent(actualVolume ?? 0))%",
                countConfirm: false
            )
            publish()
            dismissAlertWindow()
            return
        }

        // 确认放行高音量：把系统音量恢复到请求值，解除 0...cap 的护栏。
        sessionAuthorized = true
        cancelRearm()
        safetyMuted = false
        let target = min(max(event.requestedVolume, 0), 1)
        authorizedHighWater = target > cap + 0.001
        if mode == .preOutput {
            limiter?.setGain(1.0)
        }
        let ok = writeRawHardware(target)
        let finalActual = ok ? target : (systemVolume ?? target)
        lastHardwareH = finalActual
        desiredActual = finalActual
        actualVolume = finalActual
        systemVolume = finalActual
        if !ok {
            modeDetail = "已确认放行，但设置系统音量失败；请手动调整系统音量。"
        } else if mode == .preOutput {
            modeDetail = "已临时放行高音量（本次会话）。系统音量降到 \(Fmt.percent(cap))% 以下会自动恢复护栏。"
        } else {
            modeDetail = "已临时放行高音量（本次会话，仅即时回压）。系统音量降到 \(Fmt.percent(cap))% 以下会自动恢复护栏。"
        }
        if let recordID {
            updateRecord(recordID, outcome: .confirmed)
        }
        AppLog.info("high volume confirmed: target=\(Fmt.percent(target))% ok=\(ok)")
        logStore.recordEvent(
            kind: .confirmed,
            state: observedState(),
            playing: lastPlaying,
            note: "确认放行到 \(Fmt.percent(finalActual))%",
            countConfirm: true
        )
        publish()
        dismissAlertWindow()
    }

    private func resolveDecline() {
        guard let event = pending else { return }
        pending = nil
        pendingRecordID = nil
        lastDeclineAt = Date()
        lastDeclineRequested = event.requestedVolume
        let cap = self.cap

        if event.isManualUnlock {
            logStore.recordEvent(
                kind: .declined,
                state: observedState(),
                playing: lastPlaying,
                note: "取消解除上限，保持护栏"
            )
            publish()
            dismissAlertWindow()
            return
        }

        if mode == .preOutput && !sessionAuthorized {
            let ceiling = guardCeiling
            let gain = ceiling > 0 ? min(1, desiredActual / ceiling) : 0
            limiter?.setGain(gain)
            let ok = writeRawHardware(ceiling)
            if ok {
                safetyMuted = false
                actualVolume = desiredActual
                systemVolume = ceiling
                lastHardwareH = ceiling
            } else {
                limiter?.setGain(0)
                safetyMuted = true
                actualVolume = 0
                systemVolume = systemVolume ?? ceiling
            }
        } else if !sessionAuthorized {
            let target = min(lastHardwareH, cap)
            let ok = writeRawHardware(target)
            if ok {
                desiredActual = target
                actualVolume = target
                lastHardwareH = target
                systemVolume = target
            }
        } else {
            _ = writeRawHardware(lastHardwareH)
        }
        let outcomeNote = "保持安全音量 · 实际 \(Fmt.percent(actualVolume ?? 0))%"
        logStore.recordEvent(
            kind: .declined,
            state: observedState(),
            playing: lastPlaying,
            note: outcomeNote
        )
        publish()
        dismissAlertWindow()
    }

    // MARK: - Rearm after authorized session

    private func scheduleRearm() {
        cancelRearm()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.rearmWorkItem = nil
            self.performRearm(force: false)
            self.publish()
        }
        rearmWorkItem = work
        queue.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    private func cancelRearm() {
        rearmWorkItem?.cancel()
        rearmWorkItem = nil
    }

    private func performRearm(force: Bool) {
        guard sessionAuthorized, pending == nil, let device = current else { return }
        let cap = self.cap
        authorizedHighWater = false
        let h = monitor.readVolume(deviceID: device.audioID, elements: device.volumeElements) ?? lastHardwareH
        if !force && h > cap + 0.001 { return }

        if mode == .preOutput {
            let ceiling = guardCeiling
            let targetActual = force ? min(h, cap) : h
            let newGain = ceiling > 0 ? min(1, targetActual / ceiling) : 0
            limiter?.setGain(newGain) // 先降软件增益，再改硬件，避免跳变
            let ok = writeRawHardware(ceiling)
            sessionAuthorized = false
            safetyMuted = !ok
            if !ok { limiter?.setGain(0) }
            desiredActual = targetActual
            actualVolume = ok ? targetActual : 0
            lastHardwareH = ok ? ceiling : h
            systemVolume = ok ? ceiling : h
            modeDetail = "音频在进入「\(device.name)」前已加软件限幅。系统音量显示固定在 \(Fmt.percent(ceiling))%，请用本面板或系统音量键调节实际音量（0–\(Fmt.percent(cap))%）。"
        } else {
            sessionAuthorized = false
            if force && h > cap + 0.001 {
                let ok = writeRawHardware(cap)
                if ok {
                    lastHardwareH = cap
                    desiredActual = cap
                    actualVolume = cap
                    systemVolume = cap
                }
            }
            modeDetail = "输出前限幅未启用：当前靠属性监听在音量升高时立即写回（仅事后回压）。"
        }
        AppLog.info("guard re-armed; actual=\(Fmt.percent(actualVolume ?? 0))%")
    }

    // MARK: - Permission probe

    private func startProbeTimer() {
        probeTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.35, repeating: 0.35, leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in self?.probeTick() }
        probeTimer = timer
        timer.resume()
    }

    private func stopProbe() {
        probeTimer?.cancel()
        probeTimer = nil
        probe?.stop()
        probe = nil
        probeStartedAt = nil
    }

    private func probeTick() {
        guard !isShuttingDown else { return }
        guard mode == .permissionPending, let probe else { return }
        if probe.callbacks() > 0 {
            if sessionAuthorized {
                // 用户刚刚放行过高音量：等系统音量回落到安全线后再接管，避免突然改变音量。
                return
            }
            AppLog.info("system audio permission confirmed (callbacks=\(probe.callbacks()))")
            tapConfirmed = true
            SettingsStore.tapPermissionConfirmed = true
            stopProbe()
            guard let device = current, isDeviceProtected(device), device.hasVolumeControl else { return }
            let h = monitor.readVolume(deviceID: device.audioID, elements: device.volumeElements) ?? cap
            startActivePreOutputGuard(device: device, hOld: h, alertReason: nil)
            publish()
            return
        }
        if let started = probeStartedAt, Date().timeIntervalSince(started) > 30 {
            stopProbe()
            mode = .postClamp
            modeDetail = "系统音频录制权限尚未允许（未收到任何音频回调）。当前仅即时回压；点“启用输出前限幅”可再次请求授权。"
            publish()
        }
    }

    // MARK: - Active limiter watchdog

    private func startActiveWatchdog() {
        stopActiveWatchdog()
        lastCallbackCount = limiter?.callbacks() ?? 0
        stalledChecks = 0
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in self?.activeTick() }
        activeTimer = timer
        timer.resume()
    }

    private func stopActiveWatchdog() {
        activeTimer?.cancel()
        activeTimer = nil
        stalledChecks = 0
    }

    private func activeTick() {
        guard !isShuttingDown else { return }
        guard mode == .preOutput, let limiter, let device = current, device.hasVolumeControl else { return }
        if device.isBluetooth && monitor.isBluetoothVoiceMode(deviceID: device.audioID) {
            limiter.stop()
            self.limiter = nil
            enterVolumeUnavailable(device: device)
            return
        }

        // 兜底轮询：CoreAudio 音量通知偶尔可能丢失，这里每秒核对一次硬件音量。
        // 等待用户确认期间持续把音量钉回安全值；护栏态只处理明显超出上限的情况，
        // 避免与迟到的通知重复计算。
        if let h = monitor.readVolume(deviceID: device.audioID, elements: device.volumeElements) {
            let ceiling = guardCeiling
            if let existing = pending, !existing.isManualUnlock {
                let target: Float = sessionAuthorized ? lastHardwareH : ceiling
                if abs(h - target) > 0.02 {
                    _ = writeRawHardware(target)
                    publish()
                }
            } else if pending == nil {
                if sessionAuthorized {
                    if abs(h - lastHardwareH) > 0.02 {
                        handleAuthorizedExternal(h)
                        publish()
                    }
                } else if safetyMuted {
                    if writeRawHardware(ceiling) {
                        safetyMuted = false
                        limiter.setGain(ceiling > 0 ? min(1, desiredActual / ceiling) : 0)
                        actualVolume = desiredActual
                        systemVolume = ceiling
                        lastHardwareH = ceiling
                        publish()
                    }
                } else if h > ceiling + 0.24 {
                    handleGuardedPreOutputExternal(h)
                    publish()
                } else if abs(h - ceiling) > 0.02 {
                    _ = writeRawHardware(ceiling)
                    publish()
                }
            }
        }

        let callbacks = limiter.callbacks()
        if callbacks != lastCallbackCount {
            lastCallbackCount = callbacks
            stalledChecks = 0
            return
        }
        guard monitor.anyOtherProcessIsProducingOutput() else { return }
        stalledChecks += 1
        if stalledChecks >= 4 {
            AppLog.info("active limiter watchdog: no callbacks while audio is playing -> fallback")
            let device = current
            let oldActual = desiredActual
            teardownHardware(restoreVolume: true)
            tapConfirmed = false
            SettingsStore.tapPermissionConfirmed = false
            if let device, isDeviceProtected(device), device.hasVolumeControl {
                startFallback(device: device, hOld: oldActual, alertReason: nil, pendingProbe: false)
                mode = .postClamp
                modeDetail = "没有收到系统音频回调（可能系统音频权限被撤销）。已退回即时回压；点“启用输出前限幅”可重新授权。"
            }
            publish()
        }
    }

    // MARK: - Fallback poll (post-clamp safety net)

    private func startFallbackPoll() {
        stopFallbackPoll()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in self?.fallbackTick() }
        fallbackTimer = timer
        timer.resume()
    }

    private func stopFallbackPoll() {
        fallbackTimer?.cancel()
        fallbackTimer = nil
    }

    /// 即时回压模式的兜底轮询：通知丢失时也能在 1 秒内把音量压回安全上限。
    private func fallbackTick() {
        guard !isShuttingDown else { return }
        guard mode == .postClamp || mode == .permissionPending else { return }
        guard let device = current, device.hasVolumeControl else { return }
        if device.isBluetooth && monitor.isBluetoothVoiceMode(deviceID: device.audioID) {
            enterVolumeUnavailable(device: device)
            return
        }
        guard let h = monitor.readVolume(deviceID: device.audioID, elements: device.volumeElements) else { return }

        if let existing = pending, !existing.isManualUnlock {
            let target: Float = sessionAuthorized ? lastHardwareH : min(lastHardwareH, cap)
            if abs(h - target) > 0.02 || h > cap + 0.02 {
                _ = writeRawHardware(target)
                publish()
            }
            return
        }
        if sessionAuthorized {
            if abs(h - lastHardwareH) > 0.02 {
                handleAuthorizedExternal(h)
                publish()
            }
        } else if h > cap + 0.02 || abs(h - lastHardwareH) > 0.02 {
            handleFallbackGuardedExternal(h)
            publish()
        }
    }

    // MARK: - Device format changes

    private func handleDeviceFormatChanged() {
        guard !isShuttingDown else { return }
        cancelFormatChange()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.formatChangeWorkItem = nil
            guard !self.isShuttingDown,
                  let device = self.current,
                  self.isInProtectionScope(device) else { return }
            // 防止采样率/格式在短时间内反复抖动导致重建死循环。
            let elapsed = Date().timeIntervalSince(self.lastFormatRebuildAt)
            if elapsed < 3.0 {
                AppLog.info("device format changed again too soon; retry after debounce")
                self.cancelFormatChange()
                let retry = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.formatChangeWorkItem = nil
                    guard !self.isShuttingDown,
                          let device = self.current,
                          self.isInProtectionScope(device) else { return }
                    self.lastFormatRebuildAt = Date()
                    AppLog.info("device format changed -> rebuild audio guard (delayed)")
                    // 语音输入/通话切换格式时不要触发“policyChanged 高音量”误报；
                    // 真正的骤升由音量监听与稳定态看门狗负责拦截。
                    self.reconfigure(reason: .policyChanged, alertIfHigh: false)
                }
                self.formatChangeWorkItem = retry
                self.queue.asyncAfter(deadline: .now() + max(0.35, 3.0 - elapsed + 0.1), execute: retry)
                return
            }
            self.lastFormatRebuildAt = Date()
            AppLog.info("device format changed -> rebuild audio guard")
            self.reconfigure(reason: .policyChanged, alertIfHigh: false)
        }
        formatChangeWorkItem = work
        queue.asyncAfter(deadline: .now() + 0.45, execute: work)
    }

    private func cancelFormatChange() {
        formatChangeWorkItem?.cancel()
        formatChangeWorkItem = nil
    }

    private func cancelDecreaseVerify() {
        decreaseVerifyWork?.cancel()
        decreaseVerifyWork = nil
    }

    // MARK: - Volume log / hearing analysis

    private func observedState() -> VolumeLogStore.ObservedState {
        VolumeLogStore.ObservedState(
            deviceName: current?.name ?? "无输出设备",
            deviceUID: current?.uid ?? "",
            transportLabel: current?.transportLabel ?? "—",
            isBluetooth: current?.isBluetooth ?? false,
            mode: mode,
            actual: actualVolume ?? 0,
            system: systemVolume ?? 0,
            cap: cap,
            sessionAuthorized: sessionAuthorized
        )
    }

    private func startExposureTimer() {
        stopExposureTimer()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 2.0, repeating: 10.0, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in self?.exposureTick() }
        exposureTimer = timer
        timer.resume()
    }

    private func stopExposureTimer() {
        exposureTimer?.cancel()
        exposureTimer = nil
    }

    /// 每 10 秒判断一次是否真的有声音在播放，用于累计聆听时长与暴露剂量。
    private func exposureTick() {
        guard !isShuttingDown else { return }
        let playing = detectPlaying()
        lastPlaying = playing
        logStore.observe(now: Date(), state: observedState(), playing: playing, forceSample: playing)
        publishSnapshot()
    }

    private func detectPlaying() -> Bool {
        if mode == .preOutput, let limiter {
            return limiter.inputPeakHold() > 0.0005
        }
        guard let device = current else { return false }
        if mode == .postClamp || mode == .permissionPending {
            return monitor.anyOtherProcessIsProducingOutput()
        }
        return monitor.isDeviceRunningSomewhere(deviceID: device.audioID)
    }

    // MARK: - Log export

    func exportVolumeLog(to url: URL, completion: @escaping (Bool) -> Void) {
        queue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion(false) }
                return
            }
            let data = self.logStore.exportCSV()
            do {
                try data.write(to: url, options: .atomic)
                DispatchQueue.main.async { completion(true) }
            } catch {
                AppLog.info("export volume log failed: \(error.localizedDescription)")
                DispatchQueue.main.async { completion(false) }
            }
        }
    }

    // MARK: - Teardown helpers

    /// 只拆 Tap/探测，不改变 mode。若当前在守护态，先把硬件音量还原成实际音量。
    private func teardownHardware(restoreVolume: Bool) {
        stopActiveWatchdog()
        stopProbe()
        stopFallbackPoll()
        if restoreVolume, mode == .preOutput, limiter != nil, !sessionAuthorized {
            _ = writeRawHardware(desiredActual)
        }
        limiter?.stop()
        limiter = nil
        safetyMuted = false
    }

    private func dismissPending(notify: Bool) {
        guard pending != nil else { return }
        pending = nil
        pendingRecordID = nil
        if notify {
            DispatchQueue.main.async { self.onDismissAlert?() }
        }
    }

    private func dismissAlertWindow() {
        DispatchQueue.main.async { self.onDismissAlert?() }
    }

    private func presentAlert(_ event: InterceptEvent) {
        DispatchQueue.main.async { self.onAlert?(event) }
    }

    // MARK: - Hardware volume IO

    @discardableResult
    private func writeRawHardware(_ value: Float) -> Bool {
        guard let device = current else { return false }
        let clamped = min(max(value, 0), 1)
        let ok = monitor.writeVolume(deviceID: device.audioID, elements: device.volumeElements, value: clamped)
        guard ok else { return false }
        lastWrittenH = clamped
        lastHardwareH = clamped
        systemVolume = clamped
        ignoreOwnWritesUntil = Date().addingTimeInterval(0.3)
        return true
    }

    // MARK: - Records

    private func makeEvent(device: OutputDevice, requestedH: Float, restoredH: Float,
                           reason: InterceptReason, restoreFailed: Bool, actualAfter: Float,
                           preOutputActive: Bool, reactionMs: Double = 0.6,
                           isManualUnlock: Bool = false) -> InterceptEvent {
        InterceptEvent(
            id: UUID(),
            timestamp: Date(),
            deviceName: device.name,
            deviceUID: device.uid,
            requestedVolume: requestedH,
            restoredTo: restoredH,
            safeCap: cap,
            reactionMs: reactionMs,
            restoreFailed: restoreFailed,
            reason: reason,
            isDemo: false,
            actualAfter: actualAfter,
            preOutputLimiterActive: preOutputActive,
            isManualUnlock: isManualUnlock
        )
    }

    private func addRecord(_ event: InterceptEvent, outcome: InterceptOutcome) {
        let record = InterceptRecord(
            id: event.id,
            timestamp: event.timestamp,
            deviceName: event.deviceName,
            requestedVolume: event.requestedVolume,
            restoredTo: event.restoredTo,
            reactionMs: event.reactionMs,
            outcome: outcome
        )
        records.insert(record, at: 0)
        if records.count > 20 { records = Array(records.prefix(20)) }
        SettingsStore.saveRecords(records)
        logStore.recordEvent(
            kind: .intercept,
            state: observedState(),
            playing: lastPlaying,
            note: interceptLogNote(for: event),
            countIntercept: true
        )
    }

    private func interceptLogNote(for event: InterceptEvent) -> String {
        let limiter = event.preOutputLimiterActive ? "输出前限幅生效" : "即时回压"
        if event.restoreFailed {
            return "\(event.reason.title) · 请求 \(event.requestedPercent)% → 自动恢复失败（实际 \(event.actualAfterPercent)%）"
        }
        switch event.reason {
        case .suddenJump:
            return "系统请求 \(event.requestedPercent)% → 已回压，实际 \(event.actualAfterPercent)%（\(limiter)）"
        case .deviceConnected, .launch, .policyChanged:
            return "\(event.reason.title) \(event.requestedPercent)% → \(event.restoredPercent)% · 实际 \(event.actualAfterPercent)%（\(limiter)）"
        case .manualUnlock, .demo:
            return "\(event.requestedPercent)% → \(event.restoredPercent)%"
        }
    }

    private func updateRecord(_ id: UUID, outcome: InterceptOutcome) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        records[index].outcome = outcome
        SettingsStore.saveRecords(records)
    }

    // MARK: - Snapshot

    private func publish() {
        logStore.observe(now: Date(), state: observedState(), playing: lastPlaying)
        publishSnapshot()
    }

    private func publishSnapshot() {
        let snap = EngineSnapshot(
            currentDevice: current,
            devices: devices,
            scope: settings.scope,
            selectedUIDs: Set(settings.selectedDeviceUIDs),
            protectionEnabled: settings.protectionEnabled,
            safeCap: cap,
            preOutputEnabled: preOutputEnabled,
            fixedVolumeEnabled: settings.fixedVolumeEnabled,
            fixedVolume: Float(settings.fixedVolume),
            mode: mode,
            modeDetail: modeDetail,
            actualVolume: actualVolume,
            systemVolume: systemVolume,
            sessionAuthorized: sessionAuthorized,
            authorizedAboveCap: authorizedHighWater,
            pendingIntercept: pending,
            records: records,
            tapPermissionConfirmed: tapConfirmed,
            recentLogs: logStore.recentEntries(limit: 6),
            hearingReport: logStore.report()
        )
        DispatchQueue.main.async { [weak self] in
            self?.snapshot = snap
        }
    }
}