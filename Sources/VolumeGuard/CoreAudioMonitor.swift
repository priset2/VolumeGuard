import Foundation
import CoreAudio

/// 对 CoreAudio HAL 的薄封装：读取设备信息、音量，并注册属性监听。
/// 所有回调都在初始化时传入的串行队列上执行。
final class CoreAudioMonitor {
    private struct Listener {
        let objectID: AudioObjectID
        let address: AudioObjectPropertyAddress
        let block: AudioObjectPropertyListenerBlock
    }

    private let queue: DispatchQueue
    private let systemObject = AudioObjectID(kAudioObjectSystemObject)

    private var systemListeners: [Listener] = []
    private var volumeListeners: [Listener] = []
    private var formatListeners: [Listener] = []
    private var started = false

    var onDefaultDeviceChanged: (() -> Void)?
    var onDeviceListChanged: (() -> Void)?
    var onVolumeChanged: (() -> Void)?
    var onDeviceFormatChanged: (() -> Void)?

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    deinit {
        stop()
    }

    // MARK: - Lifecycle

    func start() {
        guard !started else { return }
        started = true
        addSystemListener(kAudioHardwarePropertyDefaultOutputDevice) { [weak self] in
            self?.onDefaultDeviceChanged?()
        }
        addSystemListener(kAudioHardwarePropertyDevices) { [weak self] in
            self?.onDeviceListChanged?()
        }
    }

    func stop() {
        for item in systemListeners {
            var addr = item.address
            AudioObjectRemovePropertyListenerBlock(item.objectID, &addr, queue, item.block)
        }
        systemListeners.removeAll()
        removeVolumeListeners()
        removeFormatListeners()
        started = false
    }

    private func addSystemListener(_ selector: AudioObjectPropertySelector, handler: @escaping () -> Void) {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
        let status = AudioObjectAddPropertyListenerBlock(systemObject, &addr, queue, block)
        if status == noErr {
            systemListeners.append(Listener(objectID: systemObject, address: addr, block: block))
        } else {
            AppLog.info("failed to add system listener \(selector): \(status)")
        }
    }

    // MARK: - Default device & volume listeners

    func defaultOutputDeviceID() -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(systemObject, &addr, 0, nil, &size, &deviceID)
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }

    /// 重新绑定当前默认输出设备的音量监听；调用前会先移除旧的监听。
    func bindVolumeListeners(deviceID: AudioDeviceID, elements: [AudioObjectPropertyElement]) {
        removeVolumeListeners()
        guard !elements.isEmpty else { return }
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.onVolumeChanged?()
        }
        for element in elements {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: element
            )
            let status = AudioObjectAddPropertyListenerBlock(deviceID, &addr, queue, block)
            if status == noErr {
                volumeListeners.append(Listener(objectID: deviceID, address: addr, block: block))
            } else {
                AppLog.info("failed to add volume listener (device \(deviceID), element \(element)): \(status)")
            }
        }
    }

    func removeVolumeListeners() {
        for item in volumeListeners {
            var addr = item.address
            AudioObjectRemovePropertyListenerBlock(item.objectID, &addr, queue, item.block)
        }
        volumeListeners.removeAll()
    }

    /// 监听输出设备的采样率 / 流格式变化（例如蓝牙在 A2DP 与 HFP 间切换、
    /// 视频会议抢占设备后采样率改变）。变化时需要重建聚合设备与限幅器。
    func bindFormatListeners(deviceID: AudioDeviceID) {
        removeFormatListeners()
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.onDeviceFormatChanged?()
        }
        let addresses: [AudioObjectPropertyAddress] = [
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyNominalSampleRate,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            ),
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreamFormat,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
        ]
        for var addr in addresses {
            let status = AudioObjectAddPropertyListenerBlock(deviceID, &addr, queue, block)
            if status == noErr {
                formatListeners.append(Listener(objectID: deviceID, address: addr, block: block))
            }
        }
    }

    func removeFormatListeners() {
        for item in formatListeners {
            var addr = item.address
            AudioObjectRemovePropertyListenerBlock(item.objectID, &addr, queue, item.block)
        }
        formatListeners.removeAll()
    }

    // MARK: - Device enumeration

    func selectableOutputDevices() -> [OutputDevice] {
        let ids = allDeviceIDs()
        var result: [OutputDevice] = []
        var seenUIDs = Set<String>()
        for id in ids {
            guard let device = makeOutputDevice(id) else { continue }
            guard device.outputChannels > 0, device.hasVolumeControl, device.isSelectable else { continue }
            guard seenUIDs.insert(device.uid).inserted else { continue }
            result.append(device)
        }
        return result
    }

    /// 读取指定设备描述。默认输出设备即使不在可选列表中，也会通过这里读取。
    func makeOutputDevice(_ id: AudioDeviceID) -> OutputDevice? {
        guard id != kAudioObjectUnknown else { return nil }
        let channels = outputChannelCount(id)
        guard channels > 0 else { return nil }
        guard let name = stringProperty(id, kAudioObjectPropertyName),
              let uid = stringProperty(id, kAudioDevicePropertyDeviceUID) else {
            return nil
        }
        let transport = uint32Property(id, kAudioDevicePropertyTransportType,
                                       kAudioObjectPropertyScopeGlobal,
                                       kAudioObjectPropertyElementMain) ?? 0
        let elements = volumeElements(for: id, channelCount: channels)
        let info = Self.transportInfo(transport)
        return OutputDevice(
            uid: uid,
            audioID: id,
            name: name.isEmpty ? "未命名音频设备" : name,
            transportLabel: info.label,
            isBluetooth: info.isBluetooth,
            isBuiltIn: info.isBuiltIn,
            isSelectable: info.isSelectable,
            outputChannels: channels,
            volumeElements: elements
        )
    }

    private func allDeviceIDs() -> [AudioDeviceID] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(systemObject, &addr, 0, nil, &size) == noErr, size > 0 else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(systemObject, &addr, 0, nil, &size, &ids) == noErr else {
            return []
        }
        return ids
    }

    // MARK: - Process activity

    /// 设备当前是否被任何进程用于输入或输出（用于未启用 Tap 时判断是否在播放）。
    func isDeviceRunningSomewhere(deviceID: AudioDeviceID) -> Bool {
        (uint32Property(deviceID, kAudioDevicePropertyDeviceIsRunningSomewhere,
                        kAudioObjectPropertyScopeGlobal,
                        kAudioObjectPropertyElementMain) ?? 0) != 0
    }

    /// 是否有除本进程之外的音频客户端正在向默认输出设备播放声音。
    /// 用于判断 Tap 在“应该有声音”时是否始终没有回调（通常是 TCC 权限被拒绝/撤销）。
    func anyOtherProcessIsProducingOutput() -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(systemObject, &addr, 0, nil, &size) == noErr, size > 0 else {
            return false
        }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var objects = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(systemObject, &addr, 0, nil, &size, &objects) == noErr else {
            return false
        }
        let myPID = getpid()
        for object in objects {
            if let pid = uint32Property(object, kAudioProcessPropertyPID,
                                        kAudioObjectPropertyScopeGlobal,
                                        kAudioObjectPropertyElementMain),
               pid_t(pid) == myPID {
                continue
            }
            if let running = uint32Property(object, kAudioProcessPropertyIsRunningOutput,
                                            kAudioObjectPropertyScopeGlobal,
                                            kAudioObjectPropertyElementMain),
               running != 0 {
                return true
            }
        }
        return false
    }

    // MARK: - Volume capability / voice mode

    /// 按当前设备状态重新探测可写音量元素；蓝牙切到 HFP（语音输入/通话）时可能返回空数组。
    func liveVolumeElements(deviceID: AudioDeviceID, channelCount: Int) -> [AudioObjectPropertyElement] {
        volumeElements(for: deviceID, channelCount: channelCount)
    }

    func nominalSampleRate(deviceID: AudioDeviceID) -> Float64? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &rate)
        return status == noErr ? rate : nil
    }

    /// 蓝牙耳机被语音输入/通话切到 HFP 时，输出采样率会降到 8/16 kHz（单声道），
    /// 此时系统音量属性可能暂时不可读/不可写，不应把它当成“音量骤升到 100%”。
    func isBluetoothVoiceMode(deviceID: AudioDeviceID) -> Bool {
        guard let rate = nominalSampleRate(deviceID: deviceID) else { return false }
        return rate > 0 && rate < 32000
    }

    // MARK: - Volume read / write

    func readVolume(deviceID: AudioDeviceID, elements: [AudioObjectPropertyElement]) -> Float? {
        guard !elements.isEmpty else { return nil }
        var values: [Float] = []
        values.reserveCapacity(elements.count)
        for element in elements {
            guard let value = floatProperty(deviceID, kAudioDevicePropertyVolumeScalar,
                                            kAudioObjectPropertyScopeOutput, element) else {
                return nil
            }
            values.append(min(max(value, 0), 1))
        }
        let average = values.reduce(0, +) / Float(values.count)
        // 量化到 0.01%，避免浮点噪声造成无意义的界面刷新
        return (average * 10000).rounded() / 10000
    }

    @discardableResult
    func writeVolume(deviceID: AudioDeviceID, elements: [AudioObjectPropertyElement], value: Float) -> Bool {
        guard !elements.isEmpty else { return false }
        let clamped = min(max(value, 0), 1)
        var allOK = true
        for element in elements {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: element
            )
            var v = clamped
            let size = UInt32(MemoryLayout<Float>.size)
            let status = AudioObjectSetPropertyData(deviceID, &addr, 0, nil, size, &v)
            if status != noErr {
                allOK = false
                AppLog.info("writeVolume failed (device \(deviceID), element \(element)): \(status)")
            }
        }
        return allOK
    }

    // MARK: - Property helpers

    private func volumeElements(for deviceID: AudioDeviceID, channelCount: Int) -> [AudioObjectPropertyElement] {
        let scope = kAudioObjectPropertyScopeOutput
        // 大多数设备提供主音量；蓝牙耳机通常只提供左右声道。
        if isSettable(deviceID, kAudioDevicePropertyVolumeScalar, scope, kAudioObjectPropertyElementMain) {
            return [kAudioObjectPropertyElementMain]
        }

        var candidates: [AudioObjectPropertyElement] = []
        if let preferred = uint32Property(deviceID, kAudioDevicePropertyPreferredChannelsForStereo, scope,
                                          kAudioObjectPropertyElementMain) {
            let left = preferred & 0xffff
            let right = (preferred >> 16) & 0xffff
            for ch in [left, right] where ch != 0 && !candidates.contains(ch) {
                candidates.append(ch)
            }
        }
        let maxChannel = AudioObjectPropertyElement(min(max(channelCount, 2), 8))
        if maxChannel >= 1 {
            for ch in AudioObjectPropertyElement(1)...maxChannel where !candidates.contains(ch) {
                candidates.append(ch)
            }
        }

        let found = candidates.filter {
            isSettable(deviceID, kAudioDevicePropertyVolumeScalar, scope, $0)
        }
        if !found.isEmpty { return Array(found.prefix(2)) }

        // 最后兜底：依次探测 1...8 声道。
        for ch in AudioObjectPropertyElement(1)...AudioObjectPropertyElement(8) {
            if isSettable(deviceID, kAudioDevicePropertyVolumeScalar, scope, ch) {
                return [ch]
            }
        }
        return []
    }

    private func isSettable(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                            _ scope: AudioObjectPropertyScope, _ element: AudioObjectPropertyElement) -> Bool {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
        guard AudioObjectHasProperty(id, &addr) else { return false }
        var settable = DarwinBoolean(false)
        return AudioObjectIsPropertySettable(id, &addr, &settable) == noErr && settable.boolValue
    }

    private func floatProperty(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                               _ scope: AudioObjectPropertyScope,
                               _ element: AudioObjectPropertyElement) -> Float? {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
        var value = Float(0)
        var size = UInt32(MemoryLayout<Float>.size)
        let status = AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }

    private func uint32Property(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                _ scope: AudioObjectPropertyScope,
                                _ element: AudioObjectPropertyElement) -> UInt32? {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
        var value = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }

    private func stringProperty(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(id, &addr) else { return nil }
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(id, &addr, 0, nil, &size, $0)
        }
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private func outputChannelCount(_ deviceID: AudioDeviceID) -> Int {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr, size > 0 else {
            return 0
        }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, raw) == noErr else {
            return 0
        }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    // MARK: - Transport mapping

    private struct TransportInfo {
        let label: String
        let isBluetooth: Bool
        let isBuiltIn: Bool
        let isSelectable: Bool
    }

    private static func fourCC(_ text: String) -> UInt32 {
        text.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
    }

    private static let codeBluetooth = fourCC("blue")
    private static let codeBluetoothLE = fourCC("blea")
    private static let codeBuiltIn = fourCC("bltn")
    private static let codeHDMI = fourCC("hdmi")
    private static let codeDisplayPort = fourCC("dprt")
    private static let codeUSB = fourCC("usb ")
    private static let codeThunderbolt = fourCC("thun")
    private static let codeAirPlay = fourCC("airp")
    private static let codeAVB = fourCC("eavb")
    private static let codeVirtual = fourCC("virt")
    private static let codeAggregate = fourCC("grup")
    private static let codeAutoAggregate = fourCC("auto")
    private static let codeContinuityWired = fourCC("ccwd")
    private static let codeContinuityWireless = fourCC("ccwl")

    private static func transportInfo(_ code: UInt32) -> TransportInfo {
        switch code {
        case codeBluetooth:
            return TransportInfo(label: "蓝牙", isBluetooth: true, isBuiltIn: false, isSelectable: true)
        case codeBluetoothLE:
            return TransportInfo(label: "蓝牙 LE", isBluetooth: true, isBuiltIn: false, isSelectable: true)
        case codeBuiltIn:
            return TransportInfo(label: "内建", isBluetooth: false, isBuiltIn: true, isSelectable: true)
        case codeHDMI:
            return TransportInfo(label: "HDMI", isBluetooth: false, isBuiltIn: false, isSelectable: true)
        case codeDisplayPort:
            return TransportInfo(label: "DisplayPort", isBluetooth: false, isBuiltIn: false, isSelectable: true)
        case codeUSB:
            return TransportInfo(label: "USB", isBluetooth: false, isBuiltIn: false, isSelectable: true)
        case codeThunderbolt:
            return TransportInfo(label: "雷雳", isBluetooth: false, isBuiltIn: false, isSelectable: true)
        case codeAirPlay:
            return TransportInfo(label: "AirPlay", isBluetooth: false, isBuiltIn: false, isSelectable: true)
        case codeAVB:
            return TransportInfo(label: "AVB", isBluetooth: false, isBuiltIn: false, isSelectable: true)
        case codeVirtual:
            return TransportInfo(label: "虚拟声卡", isBluetooth: false, isBuiltIn: false, isSelectable: false)
        case codeAggregate, codeAutoAggregate:
            return TransportInfo(label: "聚合设备", isBluetooth: false, isBuiltIn: false, isSelectable: false)
        case codeContinuityWired, codeContinuityWireless:
            return TransportInfo(label: "连续互通", isBluetooth: false, isBuiltIn: false, isSelectable: false)
        default:
            return TransportInfo(label: "音频设备", isBluetooth: false, isBuiltIn: false, isSelectable: true)
        }
    }
}