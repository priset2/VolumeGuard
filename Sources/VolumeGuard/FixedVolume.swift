import Foundation
import CoreAudio

/// 可选功能：在应用打开、正常退出，以及被强制退出/崩溃后，把当前输出设备音量调到固定点位。
/// 意外退出的处理由同可执行文件启动的一个极轻量子进程完成：它阻塞读取父进程管道，
/// 父进程正常退出时发送 "clean"，管道断开（EOF）则说明父进程崩溃或被强杀，此时写回固定音量。
enum FixedVolumeGuardian {
    /// 子进程入口：`VolumeGuard --volume-guardian <0...1>`，通过 stdin 接收 "level <v>" / "clean"。
    static func run(levelArgument: String) -> Int32 {
        var level = min(max(Double(levelArgument) ?? 0.20, 0), 1)
        let monitor = CoreAudioMonitor(queue: DispatchQueue(label: "com.hainabaichuan.volumeguard.fixed-guardian"))
        var cleanExit = false

        while let line = readLine(strippingNewline: true) {
            if line == "clean" {
                cleanExit = true
                break
            }
            if line.hasPrefix("level "),
               let value = Double(line.dropFirst(6)) {
                level = min(max(value, 0), 1)
            }
        }

        if !cleanExit {
            // 父进程没有发送 clean 就消失：等待极短时间让 CoreAudio 完成设备回收，再写入固定音量。
            apply(level: level, monitor: monitor, attempts: 4)
        }
        return 0
    }

    static func apply(level: Double, monitor: CoreAudioMonitor, attempts: Int = 1) {
        let clamped = Float(min(max(level, 0), 1))
        for attempt in 0..<max(1, attempts) {
            if let id = monitor.defaultOutputDeviceID(),
               let device = monitor.makeOutputDevice(id),
               device.hasVolumeControl, !device.volumeElements.isEmpty {
                if monitor.writeVolume(deviceID: device.audioID, elements: device.volumeElements, value: clamped) {
                    return
                }
            }
            if attempt + 1 < attempts {
                Thread.sleep(forTimeInterval: 0.12)
            }
        }
    }
}

/// 父进程侧：负责在启动时应用固定音量、运行时维护守护子进程、退出时写回固定音量。
final class FixedVolumeManager {
    private var process: Process?
    private var input: FileHandle?
    private var enabled = false
    private var level: Double = 0.20
    private let monitor = CoreAudioMonitor(queue: DispatchQueue(label: "com.hainabaichuan.volumeguard.fixed-manager"))

    /// 启动时调用：如果开启该功能，先应用一次固定音量（“打开软件时”），再启动意外退出守护进程。
    func prepareAtLaunch(enabled: Bool, level: Double) {
        self.enabled = enabled
        self.level = Self.clamp(level)
        stopGuardian(sendClean: true)
        if enabled {
            FixedVolumeGuardian.apply(level: self.level, monitor: monitor, attempts: 2)
            startGuardian()
        }
    }

    /// 面板中的开关/滑条变化。只在必要时重启或通知守护进程，不立即改变当前音量。
    func update(enabled newEnabled: Bool, level newLevel: Double) {
        let wasEnabled = enabled
        enabled = newEnabled
        level = Self.clamp(newLevel)

        if !newEnabled {
            stopGuardian(sendClean: true)
            return
        }
        if !wasEnabled || process == nil {
            stopGuardian(sendClean: true)
            startGuardian()
        } else {
            send("level \(level)\n")
        }
    }

    /// 正常退出时调用：若启用则在引擎收尾之后把音量设为固定点位，再通知守护进程正常结束。
    func handleCleanExit() {
        if enabled {
            FixedVolumeGuardian.apply(level: level, monitor: monitor, attempts: 3)
        }
        stopGuardian(sendClean: true)
    }

    private func startGuardian() {
        let exe = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        let pipe = Pipe()
        let p = Process()
        p.executableURL = exe
        p.arguments = ["--volume-guardian", String(level)]
        p.standardInput = pipe
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            process = p
            input = pipe.fileHandleForWriting
        } catch {
            AppLog.info("failed to start fixed-volume guardian: \(error.localizedDescription)")
            process = nil
            input = nil
        }
    }

    private func send(_ text: String) {
        guard let input else { return }
        do {
            try input.write(contentsOf: Data(text.utf8))
        } catch {
            // 管道断了说明守护进程异常退出，重新拉起一次。
            stopGuardian(sendClean: false)
            if enabled { startGuardian() }
        }
    }

    private func stopGuardian(sendClean: Bool) {
        if sendClean, let input {
            try? input.write(contentsOf: Data("clean\n".utf8))
        }
        try? input?.close()
        input = nil
        if let process, process.isRunning {
            process.waitUntilExit()
        }
        process = nil
    }

    private static func clamp(_ value: Double) -> Double {
        min(max(value, 0), 1)
    }
}