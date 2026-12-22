import Foundation
import CoreAudio
import AudioToolbox
import VLAtomics

/// 输出前限幅器：CoreAudio Process Tap + 私有聚合设备 + 实时回调。
///
/// 两种工作方式：
/// - `.probe`：只创建 Tap 与仅含 Tap 的聚合设备（不影响原输出），用来确认
///   TCC 系统音频权限是否已经拿到。
/// - `.active`：Tap 设为 `mutedWhenTapped`，原输出被静音，音频经过本回调
///   乘以软件增益后，由聚合设备的物理子设备（耳机/扬声器）播出。
///
/// 实时回调内不加锁、不分配内存、不调用 Objective-C。
final class PreOutputLimiter {

    enum Mode {
        case probe
        case active
    }

    enum LimiterError: LocalizedError {
        case unsupportedSystem
        case processObject(String)
        case createTap(OSStatus)
        case readFormat(String)
        case incompatibleFormat(String)
        case createAggregate(OSStatus)
        case createIOProc(OSStatus)
        case start(OSStatus)

        var errorDescription: String? {
            switch self {
            case .unsupportedSystem: return "此系统不支持 CoreAudio Process Tap（需要 macOS 14.2 及以上）"
            case .processObject(let s): return "无法解析本进程的音频对象：\(s)"
            case .createTap(let s): return "创建系统音频 Tap 失败（错误 \(s)）"
            case .readFormat(let s): return "读取音频格式失败：\(s)"
            case .incompatibleFormat(let s): return "音频格式不兼容：\(s)"
            case .createAggregate(let s): return "创建私有聚合设备失败（错误 \(s)）"
            case .createIOProc(let s): return "创建音频回调失败（错误 \(s)）"
            case .start(let s): return "启动音频限幅链路失败（错误 \(s)，可能是系统音频权限未允许）"
            }
        }
    }

    let mode: Mode
    private(set) var tapID: AudioObjectID = kAudioObjectUnknown
    private(set) var aggregateID: AudioObjectID = kAudioObjectUnknown
    private(set) var deviceUID: String

    private var ioProcID: AudioDeviceIOProcID?
    private var rt: OpaquePointer?
    private var smoothGain: Float = 0

    init(deviceID: AudioDeviceID, deviceUID: String, mode: Mode, initialGain: Float = 0) throws {
        self.deviceUID = deviceUID
        self.mode = mode
        guard let state = vl_rt_create() else {
            throw LimiterError.createTap(kAudioHardwareUnspecifiedError)
        }
        self.rt = state
        vl_rt_set_gain(state, initialGain)
        smoothGain = initialGain

        do {
            try build(deviceID: deviceID, deviceUID: deviceUID)
        } catch {
            cleanup()
            throw error
        }
        AppLog.info("PreOutputLimiter ready mode=\(mode == .probe ? "probe" : "active") tap=\(tapID) agg=\(aggregateID)")
    }

    deinit {
        cleanup()
    }

    // MARK: - Public control

    func setGain(_ gain: Float) {
        guard let rt else { return }
        vl_rt_set_gain(rt, min(max(gain, 0), 1))
    }

    func currentGain() -> Float {
        guard let rt else { return 0 }
        return vl_rt_get_gain(rt)
    }

    func callbacks() -> UInt64 {
        guard let rt else { return 0 }
        return vl_rt_callbacks(rt)
    }

    func resetStats() {
        guard let rt else { return }
        vl_rt_reset_stats(rt)
    }

    func inputPeak() -> Float {
        guard let rt else { return 0 }
        return vl_rt_input_peak(rt)
    }

    func outputPeak() -> Float {
        guard let rt else { return 0 }
        return vl_rt_output_peak(rt)
    }

    /// 带衰减的输入峰值保持：用于判断最近几秒是否真的有音频在播放。
    func inputPeakHold() -> Float {
        guard let rt else { return 0 }
        return vl_rt_input_peak_hold(rt)
    }

    func outputPeakHold() -> Float {
        guard let rt else { return 0 }
        return vl_rt_output_peak_hold(rt)
    }

    func stop() {
        cleanup()
    }

    // MARK: - Construction

    private func build(deviceID: AudioDeviceID, deviceUID: String) throws {
        // 排除本进程，避免把我们自己播出的声音再次 Tap 进来形成反馈。
        var ownProcess = AudioObjectID(kAudioObjectUnknown)
        var ownPID = getpid()
        var ownSize = UInt32(MemoryLayout<AudioObjectID>.size)
        var ownAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let ownStatus = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &ownAddr,
            UInt32(MemoryLayout<pid_t>.size), &ownPID, &ownSize, &ownProcess
        )
        if ownStatus != noErr || ownProcess == kAudioObjectUnknown {
            throw LimiterError.processObject("OSStatus \(ownStatus)")
        }

        let description = CATapDescription(excludingProcesses: [ownProcess],
                                           deviceUID: deviceUID,
                                           stream: 0)
        description.uuid = UUID()
        description.isPrivate = true
        description.name = mode == .probe ? "VolumeGuard Probe" : "VolumeGuard Limiter"
        description.muteBehavior = mode == .probe
            ? CATapMuteBehavior(rawValue: 0)!   // unmuted：仅探测权限，不影响原输出
            : CATapMuteBehavior(rawValue: 2)!   // mutedWhenTapped：原输出交给聚合设备

        var tap = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(description, &tap)
        guard tapStatus == noErr, tap != kAudioObjectUnknown else {
            throw LimiterError.createTap(tapStatus)
        }
        self.tapID = tap

        var tapFormat = AudioStreamBasicDescription()
        var fmtAddr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var fmtSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let fmtStatus = AudioObjectGetPropertyData(tap, &fmtAddr, 0, nil, &fmtSize, &tapFormat)
        guard fmtStatus == noErr else { throw LimiterError.readFormat("tap OSStatus \(fmtStatus)") }

        if mode == .active {
            var deviceFormat = AudioStreamBasicDescription()
            var devAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreamFormat,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            var devSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            let devStatus = AudioObjectGetPropertyData(deviceID, &devAddr, 0, nil, &devSize, &deviceFormat)
            guard devStatus == noErr else { throw LimiterError.readFormat("device OSStatus \(devStatus)") }
            try Self.validate(tapFormat: tapFormat, deviceFormat: deviceFormat)
        }

        var aggregateDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: mode == .probe ? "VolumeGuard Probe (private)" : "VolumeGuard Limiter (private)",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: description.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true
            ]],
            kAudioAggregateDeviceTapAutoStartKey: true
        ]
        if mode == .active {
            // 主设备就是物理输出设备：回调写出的数据直接进入耳机/扬声器。
            aggregateDescription[kAudioAggregateDeviceMainSubDeviceKey] = deviceUID
            aggregateDescription[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: deviceUID]]
        }

        var aggregate = AudioObjectID(kAudioObjectUnknown)
        let aggStatus = AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &aggregate)
        guard aggStatus == noErr, aggregate != kAudioObjectUnknown else {
            throw LimiterError.createAggregate(aggStatus)
        }
        self.aggregateID = aggregate

        var proc: AudioDeviceIOProcID?
        let procStatus = AudioDeviceCreateIOProcID(
            aggregate,
            volumeGuardIOProc,
            Unmanaged.passUnretained(self).toOpaque(),
            &proc
        )
        guard procStatus == noErr, let proc else {
            throw LimiterError.createIOProc(procStatus)
        }
        self.ioProcID = proc

        if mode == .active {
            // 只启用 Tap 输入流，避免把带麦克风耳机的麦克风也打开（否则蓝牙会掉到 HFP）。
            enableOnlyTapInputStream(aggregate: aggregate, ioProc: proc)
            setPreferredBufferSize(512, aggregate: aggregate)
        }

        let startStatus = AudioDeviceStart(aggregate, proc)
        guard startStatus == noErr else {
            throw LimiterError.start(startStatus)
        }
    }

    private static func validate(tapFormat: AudioStreamBasicDescription,
                                 deviceFormat: AudioStreamBasicDescription) throws {
        let linearPCM = kAudioFormatLinearPCM
        let isFloat: (AudioStreamBasicDescription) -> Bool = { fmt in
            fmt.mFormatID == linearPCM &&
            (fmt.mFormatFlags & kAudioFormatFlagIsFloat) != 0 &&
            fmt.mBitsPerChannel == 32
        }
        guard isFloat(tapFormat), isFloat(deviceFormat) else {
            throw LimiterError.incompatibleFormat("仅支持 32 位 Float 线性 PCM")
        }
        guard tapFormat.mChannelsPerFrame == 2, deviceFormat.mChannelsPerFrame == 2 else {
            throw LimiterError.incompatibleFormat("仅支持双声道输出（Tap \(tapFormat.mChannelsPerFrame) 声道 / 设备 \(deviceFormat.mChannelsPerFrame) 声道）")
        }
        guard tapFormat.mSampleRate == deviceFormat.mSampleRate else {
            throw LimiterError.incompatibleFormat("Tap 采样率 \(Int(tapFormat.mSampleRate))Hz 与设备 \(Int(deviceFormat.mSampleRate))Hz 不一致")
        }
    }

    private func enableOnlyTapInputStream(aggregate: AudioDeviceID, ioProc: AudioDeviceIOProcID) {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(aggregate, &addr, 0, nil, &size) == noErr, size > 0 else {
            return
        }
        let count = Int(size) / MemoryLayout<AudioStreamID>.size
        guard count > 0 else { return }
        var streams = [AudioStreamID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(aggregate, &addr, 0, nil, &size, &streams) == noErr else {
            return
        }

        // Tap 流追加在物理子设备的输入流之后：起始声道号最大的就是 Tap。
        var tapIndex = count - 1
        var maxStartChannel: UInt32 = 0
        for (index, stream) in streams.enumerated() {
            var startAddr = AudioObjectPropertyAddress(
                mSelector: kAudioStreamPropertyStartingChannel,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var startChannel: UInt32 = 0
            var startSize = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(stream, &startAddr, 0, nil, &startSize, &startChannel) == noErr,
               startChannel >= maxStartChannel {
                maxStartChannel = startChannel
                tapIndex = index
            }
        }

        let headerSize = MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn) ?? 12
        let totalSize = headerSize + count * MemoryLayout<UInt32>.size
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: totalSize,
            alignment: MemoryLayout<AudioHardwareIOProcStreamUsage>.alignment
        )
        defer { raw.deallocate() }
        memset(raw, 0, totalSize)
        let usage = raw.bindMemory(to: AudioHardwareIOProcStreamUsage.self, capacity: 1)
        usage.pointee.mIOProc = unsafeBitCast(ioProc, to: UnsafeMutableRawPointer.self)
        usage.pointee.mNumberStreams = UInt32(count)
        let flags = raw.advanced(by: headerSize).assumingMemoryBound(to: UInt32.self)
        for i in 0..<count {
            flags[i] = (i == tapIndex) ? 1 : 0
        }

        var usageAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyIOProcStreamUsage,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectSetPropertyData(aggregate, &usageAddr, 0, nil, UInt32(totalSize), raw)
        if status != noErr {
            AppLog.info("enableOnlyTapInputStream failed status=\(status) count=\(count) tapIndex=\(tapIndex)")
        } else {
            AppLog.info("IOProcStreamUsage set: count=\(count) tapIndex=\(tapIndex) startCh=\(maxStartChannel)")
        }
    }

    private func setPreferredBufferSize(_ frames: UInt32, aggregate: AudioDeviceID) {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSizeRange,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var range = AudioValueRange(mMinimum: 0, mMaximum: 0)
        var size = UInt32(MemoryLayout<AudioValueRange>.size)
        var target = frames
        if AudioObjectGetPropertyData(aggregate, &addr, 0, nil, &size, &range) == noErr {
            target = UInt32(min(max(Float64(frames), range.mMinimum), range.mMaximum))
        }
        var sizeAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value = UInt32(target)
        let status = AudioObjectSetPropertyData(aggregate, &sizeAddr, 0, nil,
                                                UInt32(MemoryLayout<UInt32>.size), &value)
        if status != noErr {
            AppLog.info("setPreferredBufferSize(\(frames)) failed status=\(status)")
        }
    }

    private func cleanup() {
        if let proc = ioProcID, aggregateID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateID, proc)
            AudioDeviceDestroyIOProcID(aggregateID, proc)
        }
        ioProcID = nil
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = kAudioObjectUnknown
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = kAudioObjectUnknown
        }
        if let rt {
            vl_rt_destroy(rt)
            self.rt = nil
        }
    }

    // MARK: - Real-time render

    @inline(__always)
    fileprivate func handleIO(input: UnsafePointer<AudioBufferList>,
                              output: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
        guard let rt else { return noErr }

        if mode == .probe {
            vl_rt_report(rt, 0, 0)
            return noErr
        }

        guard let output else {
            vl_rt_report(rt, 0, 0)
            return noErr
        }

        let goal = vl_rt_get_gain(rt)
        if goal < smoothGain { smoothGain = goal } // 降增益立即生效（安全优先）

        let inList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        var src0: UnsafeMutablePointer<Float>?
        var src1: UnsafeMutablePointer<Float>?
        var srcStride0 = 1
        var srcStride1 = 1
        var srcChannels = 0
        var frames = Int.max

        var b = inList.count - 1
        while b >= 0 {
            let buffer = inList[b]
            if let data = buffer.mData, buffer.mNumberChannels > 0 {
                let channels = Int(buffer.mNumberChannels)
                let samples = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
                let pointer = data.assumingMemoryBound(to: Float.self)
                if channels >= 2 {
                    src0 = pointer
                    src1 = pointer.advanced(by: 1)
                    srcStride0 = channels
                    srcStride1 = channels
                    srcChannels = 2
                    frames = samples / channels
                    break
                } else {
                    if src0 == nil {
                        src0 = pointer
                        srcStride0 = 1
                        srcChannels = 1
                    } else if src1 == nil {
                        src1 = pointer
                        srcStride1 = 1
                        srcChannels = 2
                    }
                    frames = min(frames, samples)
                    if srcChannels == 2 { break }
                }
            }
            b -= 1
        }

        let outList = UnsafeMutableAudioBufferListPointer(output)
        var dst0: UnsafeMutablePointer<Float>?
        var dst1: UnsafeMutablePointer<Float>?
        var dstStride0 = 1
        var dstStride1 = 1
        var dstChannels = 0
        var outFrames = Int.max

        for index in 0..<outList.count {
            let buffer = outList[index]
            guard let data = buffer.mData else { continue }
            memset(data, 0, Int(buffer.mDataByteSize))
            let channels = Int(buffer.mNumberChannels)
            guard channels > 0 else { continue }
            let samples = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
            let pointer = data.assumingMemoryBound(to: Float.self)
            if dstChannels == 0 {
                dst0 = pointer
                dstStride0 = channels
                dstChannels = 1
                if channels >= 2 {
                    dst1 = pointer.advanced(by: 1)
                    dstStride1 = channels
                    dstChannels = 2
                }
            } else if dstChannels == 1 {
                dst1 = pointer
                dstStride1 = channels
                dstChannels = 2
            }
            outFrames = min(outFrames, samples / channels)
            if dstChannels == 2 { break }
        }

        guard let src0, let dst0, frames != Int.max, outFrames != Int.max else {
            vl_rt_report(rt, 0, 0)
            return noErr
        }
        let srcB = src1 ?? src0
        let srcStrideB = src1 == nil ? srcStride0 : srcStride1
        let dstB = dst1
        let useFrames = min(frames, outFrames)

        var inPeak: Float = 0
        var outPeak: Float = 0

        for frame in 0..<useFrames {
            if smoothGain < goal {
                let next = smoothGain + 0.004
                smoothGain = next > goal ? goal : next
            }
            let gain = smoothGain
            let a = src0[frame * srcStride0]
            let aPeak = abs(a)
            if aPeak > inPeak { inPeak = aPeak }
            var v = a * gain
            if v > 1 { v = 1 } else if v < -1 { v = -1 }
            let aOut = abs(v)
            if aOut > outPeak { outPeak = aOut }
            dst0[frame * dstStride0] = v

            if let dstB {
                let bValue = srcB[frame * srcStrideB]
                let bPeak = abs(bValue)
                if bPeak > inPeak { inPeak = bPeak }
                var w = bValue * gain
                if w > 1 { w = 1 } else if w < -1 { w = -1 }
                let bOut = abs(w)
                if bOut > outPeak { outPeak = bOut }
                dstB[frame * dstStride1] = w
            }
        }

        vl_rt_report(rt, inPeak, outPeak)
        return noErr
    }
}

/// C 回调入口：不捕获上下文，不做任何堆分配。
private func volumeGuardIOProc(
    _ device: AudioObjectID,
    _ now: UnsafePointer<AudioTimeStamp>,
    _ input: UnsafePointer<AudioBufferList>,
    _ inTime: UnsafePointer<AudioTimeStamp>,
    _ output: UnsafeMutablePointer<AudioBufferList>,
    _ outTime: UnsafePointer<AudioTimeStamp>,
    _ context: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let context else { return noErr }
    let limiter = Unmanaged<PreOutputLimiter>.fromOpaque(context).takeUnretainedValue()
    return limiter.handleIO(input: input, output: output)
}