import Foundation
import CoreAudio
import Darwin

/// 无界面端到端自检：真实创建 Tap/聚合设备、播放测试音、模拟系统音量跳到 100%，
/// 验证拦截、确认放行、自动恢复护栏、退出还原音量。
/// 运行方式：VolumeGuard --engine-selftest /path/to/tone4.wav
enum EngineSelfTest {

    static func run(tonePath: String) -> Int32 {
        var failures: [String] = []

        func check(_ condition: Bool, _ message: String) {
            if condition {
                print("PASS: \(message)")
            } else {
                print("FAIL: \(message)")
                failures.append(message)
            }
        }

        func pump(_ seconds: TimeInterval) {
            RunLoop.current.run(until: Date().addingTimeInterval(seconds))
        }

        func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if condition() { return true }
                pump(0.08)
            }
            return condition()
        }

        // 把引擎的日志/暴露数据隔离到测试目录，避免污染真实使用数据。
        let selftestDataDir = URL(fileURLWithPath: tonePath)
            .deletingLastPathComponent()
            .appendingPathComponent("selftest-data", isDirectory: true)
        setenv("VOLUMEGUARD_DATA_DIR", selftestDataDir.path, 1)
        try? FileManager.default.removeItem(at: selftestDataDir)

        // ---------- 音量日志 / 听力暴露单元自检 ----------
        let unitDir = URL(fileURLWithPath: tonePath)
            .deletingLastPathComponent()
            .appendingPathComponent("log-unit-test", isDirectory: true)
        try? FileManager.default.removeItem(at: unitDir)
        do {
            let store = VolumeLogStore(directory: unitDir)
            var t = Date()
            let base = VolumeLogStore.ObservedState(
                deviceName: "测试耳机", deviceUID: "test-headphone", transportLabel: "蓝牙",
                isBluetooth: true, mode: .preOutput, actual: 0.40, system: 0.40,
                cap: 0.40, sessionAuthorized: false
            )
            store.observe(now: t, state: base, playing: true)
            for _ in 0..<18 {
                t = t.addingTimeInterval(10)
                store.observe(now: t, state: base, playing: true)
            }
            let report1 = store.report(now: t)
            let expectedDose = 180.0 * HearingModel.doseFactor(for: 0.40)
            check(abs(report1.todayListeningSeconds - 180) < 0.5, "日志：聆听时长累计 180 秒（实际 \(Int(report1.todayListeningSeconds))）")
            check(abs(report1.weekDoseSeconds - expectedDose) / expectedDose < 0.02, "日志：暴露剂量按等能量模型累计")
            check(report1.weekHighVolumeSeconds == 0, "日志：40% 音量不计入 ≥80% 高音量")
            check(report1.daily.count == 7, "日志：生成 7 天趋势数据")

            let loud = VolumeLogStore.ObservedState(
                deviceName: "测试耳机", deviceUID: "test-headphone", transportLabel: "蓝牙",
                isBluetooth: true, mode: .postClamp, actual: 0.85, system: 0.85,
                cap: 0.40, sessionAuthorized: false
            )
            for _ in 0..<3 {
                t = t.addingTimeInterval(10)
                store.observe(now: t, state: loud, playing: true)
            }
            let report2 = store.report(now: t)
            check(abs(report2.weekHighVolumeSeconds - 20) < 0.6, "日志：85% 音量累计 20 秒高音量（实际 \(Int(report2.weekHighVolumeSeconds))）")
            check(abs(report2.weekUnprotectedHighSeconds - 20) < 0.6, "日志：非硬限幅高音量单独统计")
            check(abs(report2.weekMaxActual - 0.85) < 0.001, "日志：记录最高实际音量 85%")

            let guarded = VolumeLogStore.ObservedState(
                deviceName: "测试耳机", deviceUID: "test-headphone", transportLabel: "蓝牙",
                isBluetooth: true, mode: .preOutput, actual: 0.13, system: 0.40,
                cap: 0.40, sessionAuthorized: false
            )
            t = t.addingTimeInterval(10)
            store.recordEvent(now: t, kind: .intercept, state: guarded, playing: true,
                              note: "系统请求 100% → 压回 13%", countIntercept: true)
            t = t.addingTimeInterval(10)
            store.observe(now: t, state: guarded, playing: true)
            store.recordEvent(now: t, kind: .confirmed, state: guarded, playing: true,
                              note: "确认放行到 100%", countConfirm: true)
            let report3 = store.report(now: t)
            check(report3.weekIntercepts == 1, "日志：拦截次数写入小时桶")
            check(report3.weekConfirms == 1, "日志：确认放行次数写入小时桶")
            check(report3.daily.last?.intercepts == 1, "日志：当日趋势包含拦截次数")

            let csvData = store.exportCSV()
            let csvBody = csvData.count >= 3 ? csvData.dropFirst(3) : csvData
            let csvText = String(decoding: csvBody, as: UTF8.self)
            check(csvText.contains("已拦截骤升") && csvText.contains("测试耳机"), "日志：CSV 导出包含事件与设备名")
            check(csvData.prefix(3) == Data([0xEF, 0xBB, 0xBF]) && csvText.hasPrefix("时间,类型"),
                  "日志：CSV 含 UTF-8 BOM 与表头")

            store.flushAndWait()
            let reloaded = VolumeLogStore(directory: unitDir)
            let report4 = reloaded.report(now: t)
            check(abs(report4.weekListeningSeconds - report3.weekListeningSeconds) < 0.5, "日志：暴露小时桶可持久化并重新加载")
            check(report4.weekIntercepts == 1, "日志：拦截计数可持久化")
            check(reloaded.recentEntries(limit: 1).first?.kind == .confirmed, "日志：明细日志可持久化并重新加载")
        }

        let monitor = CoreAudioMonitor(queue: DispatchQueue(label: "volumeguard.selftest.monitor"))
        guard let deviceID = monitor.defaultOutputDeviceID(),
              let device = monitor.makeOutputDevice(deviceID),
              device.hasVolumeControl,
              !device.volumeElements.isEmpty else {
            print("FAIL: 找不到带音量控制的输出设备")
            return 1
        }
        let originalVolume = monitor.readVolume(deviceID: device.audioID, elements: device.volumeElements) ?? 0.3
        print("TEST DEVICE: \(device.name) uid=\(device.uid) original=\(Fmt.percent(originalVolume))%")
        if !FileManager.default.fileExists(atPath: tonePath) {
            print("FAIL: 测试音频不存在：\(tonePath)")
            return 2
        }

        let defaults = UserDefaults.standard
        let keys = ["protectionEnabled", "scope", "selectedDeviceUIDs", "safeCap", "preOutputEnabled",
                    "fixedVolumeEnabled", "fixedVolume",
                    "tapPermissionConfirmed.v1", "interceptRecords.v1"]
        let saved = keys.reduce(into: [String: Any]()) { result, key in
            if let value = defaults.object(forKey: key) { result[key] = value }
        }

        func readH() -> Float {
            monitor.readVolume(deviceID: device.audioID, elements: device.volumeElements) ?? -1
        }
        func writeH(_ value: Float) {
            _ = monitor.writeVolume(deviceID: device.audioID, elements: device.volumeElements, value: value)
        }

        // 测试环境：所有设备、上限 40%、初始系统音量 13%、假设已获得 Tap 权限。
        defaults.set(true, forKey: "protectionEnabled")
        defaults.set(ProtectionScope.all.rawValue, forKey: "scope")
        defaults.set([String](), forKey: "selectedDeviceUIDs")
        defaults.set(0.40, forKey: "safeCap")
        defaults.set(true, forKey: "preOutputEnabled")
        defaults.set(false, forKey: "fixedVolumeEnabled")
        defaults.set(0.20, forKey: "fixedVolume")
        defaults.set(true, forKey: "tapPermissionConfirmed.v1")
        defaults.removeObject(forKey: "interceptRecords.v1")
        writeH(0.13)
        pump(0.3)

        let engine = GuardEngine()
        var autoConfirm = false
        var lastAlert: InterceptEvent?
        engine.onAlert = { event in
            print("ALERT: reason=\(event.reason.rawValue) requested=\(event.requestedPercent)% restored=\(event.restoredPercent)% actual=\(event.actualAfterPercent)% preOutput=\(event.preOutputLimiterActive) demo=\(event.isDemo)")
            lastAlert = event
            if autoConfirm {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    engine.confirmAlert(event)
                }
            }
        }
        engine.onDismissAlert = {
            print("ALERT dismissed")
        }

        engine.start()
        let becamePreOutput = waitUntil(4.0) { engine.snapshot.mode == .preOutput }
        print("MODE after start: \(engine.snapshot.mode.rawValue) detail=\(engine.snapshot.modeDetail)")
        check(becamePreOutput, "输出前限幅已启用（Tap + 私有聚合设备）")
        // 默认安全上限 40%，硬件护栏值高 25 个百分点 = 65%，给软件增益留余量。
        check(abs(readH() - 0.65) < 0.05, "硬件音量已钉在护栏值 65%（实际 \(Fmt.percent(readH()))%）")
        if let g = engine.debugLimiterGain() {
            check(abs(g - Float(0.13 / 0.65)) < 0.03, "实际 13% 时软件增益约 0.20（实际 \(String(format: "%.2f", g))）")
        } else {
            check(false, "读取软件增益失败")
        }
        check(abs((engine.snapshot.actualVolume ?? 0) - 0.13) < 0.04, "实际输出保持约 13%（实际 \(Fmt.percent(engine.snapshot.actualVolume ?? 0))%）")

        // 场景零：模拟按一次系统音量加键（硬件从 65% 到 71.25%），应换算为实际音量 +6.25%，硬件回到 65%。
        writeH(max(0.65, readH()) + 0.0625)
        pump(0.35)
        let keyActual = engine.snapshot.actualVolume ?? 0
        check(abs(keyActual - 0.1925) < 0.04 && abs(readH() - 0.65) < 0.05,
              "系统音量键可调节实际音量（13% → \(Fmt.percent(keyActual))%），硬件保持 65%")
        engine.setActualVolume(0.13)
        pump(0.3)
        check(abs((engine.snapshot.actualVolume ?? 0) - 0.13) < 0.04, "重置实际音量回 13%")

        // 播放 4 秒 440Hz 测试音，让 Tap 回调跑起来。
        let player = Process()
        player.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
        player.arguments = [tonePath]
        do {
            try player.run()
        } catch {
            print("FAIL: 无法启动 afplay：\(error)")
            engine.shutdown()
            writeH(originalVolume)
            return 3
        }
        pump(2.5)
        print("MODE after 2.5s tone: \(engine.snapshot.mode.rawValue) detail=\(engine.snapshot.modeDetail)")
        check(engine.snapshot.mode == .preOutput, "播放声音后仍保持输出前限幅（Tap 回调正常，未被 watchdog 降级）")

        // 场景一：模拟电话把系统音量从护栏值 65% 瞬间拉到 100%，应当自动拦截并弹确认。
        writeH(1.0)
        let alerted = waitUntil(2.0) { engine.snapshot.pendingIntercept != nil }
        check(alerted, "检测到音量骤升并弹出安全警告")
        if let event = engine.snapshot.pendingIntercept ?? lastAlert {
            check(event.requestedPercent == 100, "警告记录请求音量为 100%")
            check(abs(readH() - 0.65) < 0.05, "系统音量已恢复到护栏值 65%（实际 \(Fmt.percent(readH()))%）")
            check(abs((engine.snapshot.actualVolume ?? 0) - 0.13) < 0.06, "实际输出保持约 13%（实际 \(Fmt.percent(engine.snapshot.actualVolume ?? 0))%）")
            engine.declineAlert(event)
        }
        pump(0.8)
        check(engine.snapshot.pendingIntercept == nil && !engine.snapshot.sessionAuthorized, "选择“保持安全音量”后继续护栏状态")
        check(abs(readH() - 0.65) < 0.06 && abs((engine.snapshot.actualVolume ?? 0) - 0.13) < 0.06, "拒绝后音量仍为 65% 硬件 / 约 13% 实际")

        // 场景一点五：拒绝后 2 秒内外部程序又写回同一个 100%，应继续压回但不再重复弹窗。
        lastAlert = nil
        writeH(1.0)
        pump(0.45)
        check(engine.snapshot.pendingIntercept == nil, "拒绝后 2 秒内同一高音量请求不重复弹窗")
        check(abs(readH() - 0.65) < 0.06, "重复高音量请求仍被压回 65% 护栏值")

        // 场景二：用户重新操作后再遇到骤升（例如再次按音量键），确认放行到 100%。
        autoConfirm = true
        lastAlert = nil
        engine.setActualVolume(0.13)
        pump(0.2)
        writeH(1.0)
        let confirmed = waitUntil(2.5) { engine.snapshot.sessionAuthorized }
        check(confirmed, "确认后放行高音量")
        pump(0.5)
        print("AFTER CONFIRM: authorized=\(engine.snapshot.sessionAuthorized) actual=\(Fmt.percent(engine.snapshot.actualVolume ?? 0))% hardware=\(Fmt.percent(readH()))%")
        check(abs((engine.snapshot.actualVolume ?? 0) - 1.0) < 0.05, "放行后实际输出到 100%")
        check(abs(readH() - 1.0) < 0.05, "放行后系统音量到 100%")
        autoConfirm = false

        // 场景三：把系统音量降到 20%，1.2 秒后应自动恢复护栏并保持实际约 20%。
        writeH(0.20)
        let rearmed = waitUntil(3.0) { !engine.snapshot.sessionAuthorized && abs(readH() - 0.65) < 0.06 }
        check(rearmed, "音量降到安全线以下后自动恢复护栏")
        pump(0.4)
        print("AFTER REARM: actual=\(Fmt.percent(engine.snapshot.actualVolume ?? 0))% hardware=\(Fmt.percent(readH()))%")
        check(abs(readH() - 0.65) < 0.06, "恢复护栏后硬件音量回到护栏值 65%")
        check(abs((engine.snapshot.actualVolume ?? 0) - 0.20) < 0.06, "恢复护栏后实际输出保持约 20%")

        // 日志与听力报告：此时应已记录拦截与确认事件。
        let snapBeforeShutdown = engine.snapshot
        check(snapBeforeShutdown.recentLogs.contains { $0.kind == .intercept }, "引擎：快照包含音量骤升拦截日志")
        check(snapBeforeShutdown.recentLogs.contains { $0.kind == .confirmed }, "引擎：快照包含确认放行日志")
        check(snapBeforeShutdown.hearingReport.weekIntercepts >= 2, "引擎：听力分析统计到至少 2 次骤升拦截（实际 \(snapBeforeShutdown.hearingReport.weekIntercepts)）")
        check(snapBeforeShutdown.hearingReport.weekConfirms >= 1, "引擎：听力分析统计到确认放行")

        // 场景四：把实际音量调到安全上限 40%，确认软件增益仍小于 1（有 65% 护栏余量），
        // 再模拟瞬间拉到 100% 仍能拦截，最后退出还原为实际音量。
        engine.setActualVolume(0.40)
        pump(0.4)
        if let g = engine.debugLimiterGain() {
            check(abs((engine.snapshot.actualVolume ?? 0) - 0.40) < 0.05, "实际音量可调到安全上限 40%")
            check(g < 0.70 && abs(g - Float(0.40 / 0.65)) < 0.03,
                  "实际 40% 时软件增益仍约 0.62（实际 \(String(format: "%.2f", g))），瞬跳有衰减余量")
        } else {
            check(false, "读取上限增益失败")
            engine.setActualVolume(0.20)
            pump(0.3)
        }
        lastAlert = nil
        writeH(1.0)
        let capAlerted = waitUntil(2.0) { engine.snapshot.pendingIntercept != nil }
        check(capAlerted && abs(readH() - 0.65) < 0.06, "实际在安全上限时仍拦截 100% 骤升并恢复 65%")
        if let event = engine.snapshot.pendingIntercept ?? lastAlert {
            engine.declineAlert(event)
        }
        pump(0.5)
        check(abs((engine.snapshot.actualVolume ?? 0) - 0.40) < 0.06, "拒绝后保持 40% 实际输出")
        engine.setActualVolume(0.20)
        pump(0.4)

        // 场景四点五：关闭“输出前限幅”，应切回即时回压、硬件音量跟随系统（快捷键原生行为），
        // 音量骤升仍会弹窗拦截；再重新开启应回到输出前限幅。
        engine.setPreOutputEnabled(false)
        pump(0.6)
        check(engine.snapshot.mode == .postClamp && !engine.snapshot.preOutputEnabled,
              "关闭输出前限幅后切回即时回压模式")
        check(abs(readH() - 0.20) < 0.06, "关闭后硬件音量恢复为实际音量约 20%（系统 HUD 与实际一致）")
        engine.setActualVolume(0.30)
        pump(0.35)
        check(abs(readH() - 0.30) < 0.06 && abs((engine.snapshot.actualVolume ?? 0) - 0.30) < 0.05,
              "即时回压模式下实际音量与系统音量一致（约 30%）")
        writeH(0.40)
        pump(0.35)
        check(abs((engine.snapshot.actualVolume ?? 0) - 0.40) < 0.05 && abs(readH() - 0.40) < 0.06,
              "即时回压模式下快捷键调高到上限正常生效")
        lastAlert = nil
        writeH(1.0)
        let fallbackAlerted = waitUntil(2.0) { engine.snapshot.pendingIntercept != nil }
        check(fallbackAlerted, "即时回压模式下音量骤升仍会弹窗拦截")
        if let event = engine.snapshot.pendingIntercept ?? lastAlert {
            check(event.requestedPercent == 100 && !event.preOutputLimiterActive, "即时回压拦截记录标注为事后回压")
            engine.declineAlert(event)
        }
        pump(0.5)
        engine.setPreOutputEnabled(true)
        let reenabled = waitUntil(4.0) { engine.snapshot.mode == .preOutput }
        pump(0.4)
        check(reenabled && abs(readH() - 0.65) < 0.06, "重新开启输出前限幅后恢复 65% 护栏与事前限幅")
        engine.setActualVolume(0.20)
        pump(0.4)

        // 场景五：退出时把硬件音量还原为实际音量，避免退出后跳到护栏值 65%。
        engine.shutdown()
        pump(0.3)
        let finalH = readH()
        print("AFTER SHUTDOWN: hardware=\(Fmt.percent(finalH))%")
        check(abs(finalH - 0.20) < 0.08, "退出后硬件音量停留在实际音量约 20%，不会跳到 65%")
        check(FileManager.default.fileExists(atPath: selftestDataDir.appendingPathComponent("volume-log.jsonl").path),
              "引擎：音量日志文件已写入磁盘")
        check(FileManager.default.fileExists(atPath: selftestDataDir.appendingPathComponent("exposure.json").path),
              "引擎：小时暴露统计已写入磁盘")

        // 场景六：意外退出守护子进程。模拟父进程消失（stdin 管道 EOF）时应把音量设为固定点位；
        // 正常收到 "clean" 时不改动音量。
        let exePath = CommandLine.arguments[0].hasPrefix("/")
            ? CommandLine.arguments[0]
            : FileManager.default.currentDirectoryPath + "/" + CommandLine.arguments[0]
        func runGuardian(level: Float, hold: Float, clean: Bool) {
            writeH(hold)
            pump(0.25)
            let pipe = Pipe()
            let p = Process()
            p.executableURL = URL(fileURLWithPath: exePath)
            p.arguments = ["--volume-guardian", String(level)]
            p.standardInput = pipe
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch {
                print("FAIL: 无法启动守护子进程：\(error)")
                return
            }
            pump(0.45)
            if clean {
                try? pipe.fileHandleForWriting.write(contentsOf: Data("clean\n".utf8))
            }
            try? pipe.fileHandleForWriting.close()
            p.waitUntilExit()
            pump(0.4)
        }
        runGuardian(level: 0.25, hold: 0.55, clean: false)
        check(abs(readH() - 0.25) < 0.06,
              "意外退出守护：父进程消失后音量变为固定点位 25%（实际 \(Fmt.percent(readH()))%）")
        runGuardian(level: 0.30, hold: 0.42, clean: true)
        check(abs(readH() - 0.42) < 0.06,
              "意外退出守护：正常退出（clean）时不改动音量，保持 42%（实际 \(Fmt.percent(readH()))%）")

        // 还原用户环境
        writeH(originalVolume)
        for key in keys {
            if let value = saved[key] {
                defaults.set(value, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
        pump(0.2)

        if failures.isEmpty {
            print("SELFTEST RESULT: ALL PASS")
            return 0
        } else {
            print("SELFTEST RESULT: \(failures.count) FAILURE(S)")
            for item in failures { print("  - \(item)") }
            return 4
        }
    }
}