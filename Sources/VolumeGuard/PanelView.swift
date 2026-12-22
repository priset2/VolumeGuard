import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct PanelView: View {
    @EnvironmentObject var engine: GuardEngine
    @EnvironmentObject var loginItem: LoginItem
    var closePopover: () -> Void
    /// 仅离屏预览时用于拉高面板查看全部卡片；正式面板固定 680。
    var previewHeight: CGFloat? = nil

    @State private var capDraft: Double = 0.40
    @State private var capEditing = false
    @State private var fixedDraft: Double = 0.20
    @State private var fixedEditing = false

    private var snap: EngineSnapshot { engine.snapshot }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(spacing: 12) {
                    deviceCard
                    modeCard
                    scopeCard
                    capCard
                    fixedVolumeCard
                    actionRow
                    hearingCard
                    volumeLogCard
                    recordsCard
                    loginCard
                }
                .padding(14)
            }
            Divider()
            footer
        }
        .frame(width: 400, height: previewHeight ?? 680)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            capDraft = Double(snap.safeCap)
            fixedDraft = Double(snap.fixedVolume)
            loginItem.refresh()
        }
        .onChange(of: snap.safeCap) { _, newValue in
            if !capEditing { capDraft = Double(newValue) }
        }
        .onChange(of: snap.fixedVolume) { _, newValue in
            if !fixedEditing { fixedDraft = Double(newValue) }
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 11) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(LinearGradient(colors: [Color.teal, Color.blue], startPoint: .topLeading, endPoint: .bottomTrailing))
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: 40, height: 40)

            VStack(alignment: .leading, spacing: 2) {
                Text("音量护栏")
                    .font(.system(size: 16, weight: .semibold))
                Text("VolumeGuard · 保护你的听力")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                Toggle("", isOn: Binding(
                    get: { snap.protectionEnabled },
                    set: { engine.setProtectionEnabled($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                Text(snap.protectionEnabled ? "保护已开启" : "保护已关闭")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    // MARK: - Current device

    private var deviceCard: some View {
        card {
            if let device = snap.currentDevice {
                HStack(spacing: 10) {
                    Image(systemName: device.iconName)
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(Color.accentColor.opacity(0.12)))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(device.name)
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                        Text("当前输出 · \(device.transportLabel)")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 0) {
                        Text(actualVolumeText)
                            .font(.system(size: 22, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(volumeColor)
                        Text("实际输出")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }

                if snap.mode.isProtecting, let actual = snap.actualVolume {
                    let maxValue: Double = snap.sessionAuthorized ? 1.0 : Double(snap.safeCap)
                    VStack(spacing: 6) {
                        Slider(
                            value: Binding(
                                get: { Double(min(max(actual, 0), Float(maxValue))) },
                                set: { engine.setActualVolume(Float($0)) }
                            ),
                            in: 0...maxValue
                        )
                        .controlSize(.small)
                        .tint(volumeColor)

                        HStack(spacing: 6) {
                            Text(volumeCaption)
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                            Spacer()
                            if snap.sessionAuthorized {
                                Button("恢复护栏") { engine.restoreGuardNow() }
                                    .buttonStyle(.link)
                                    .font(.system(size: 11))
                            } else {
                                Button("临时放开上限") { engine.requestManualUnlock() }
                                    .buttonStyle(.link)
                                    .font(.system(size: 11))
                            }
                        }
                    }
                } else {
                    Text(snap.modeDetail)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                HStack(spacing: 10) {
                    Image(systemName: "speaker.slash")
                        .foregroundStyle(.secondary)
                    Text("未检测到可用的输出设备")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var actualVolumeText: String {
        guard snap.mode.isProtecting, let actual = snap.actualVolume else { return "—" }
        return "\(Fmt.percent(actual))%"
    }

    private var volumeColor: Color {
        guard snap.mode.isProtecting, let actual = snap.actualVolume else { return .secondary }
        let cap = snap.safeCap
        if snap.sessionAuthorized && actual > cap { return .orange }
        if actual >= cap * 0.9 { return .orange }
        return .green
    }

    private var volumeCaption: String {
        let cap = Fmt.percent(snap.safeCap)
        if snap.sessionAuthorized {
            if snap.authorizedAboveCap {
                return "已临时放行高音量：系统音量 = 实际音量。降到 \(cap)% 以下自动恢复护栏。"
            }
            return "已临时解除上限（当前 \(Fmt.percent(snap.actualVolume ?? 0))%）：调高并超过 \(cap)% 后再降回会自动恢复护栏。"
        }
        switch snap.mode {
        case .preOutput:
            let ceiling = Fmt.percent(min(1, Double(snap.safeCap) + 0.25))
            return "系统音量固定在 \(ceiling)%，软件增益控制实际音量（0–\(cap)%）。"
        case .postClamp, .permissionPending:
            return "即时回压模式：系统音量 = 实际音量，超过 \(cap)% 会立即被压回。"
        default:
            return ""
        }
    }

    // MARK: - Mode card

    private var modeCard: some View {
        card {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: snap.mode.symbolName)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(modeColor)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(modeColor.opacity(0.14)))
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(snap.mode.title)
                            .font(.system(size: 13, weight: .semibold))
                        if snap.mode == .preOutput {
                            Text("推荐")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(Capsule().fill(Color.green))
                        }
                        Spacer()
                    }
                    Text(snap.modeDetail)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if snap.protectionEnabled {
                        HStack(alignment: .top, spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("输出前限幅（事前拦截）")
                                    .font(.system(size: 11, weight: .semibold))
                                Text(snap.preOutputEnabled
                                     ? "已开启：系统音量钉在 \(Fmt.percent(min(1, snap.safeCap + 0.25)))%，音量键调节的是实际音量；关闭后系统音量键与 HUD 恢复原生行为。"
                                     : "已关闭：系统音量键和 HUD 恢复原生；音量骤升要等系统改完后立即回压，反应期间有几毫秒未衰减。")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 4)
                            Toggle("", isOn: Binding(
                                get: { snap.preOutputEnabled },
                                set: { engine.setPreOutputEnabled($0) }
                            ))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                        }
                        .padding(.top, 4)
                    }
                    if snap.preOutputEnabled && (snap.mode == .postClamp || snap.mode == .permissionPending) {
                        HStack(spacing: 8) {
                            Button {
                                engine.retryPreOutput()
                            } label: {
                                Label("启用输出前限幅", systemImage: "waveform.badge.magnifyingglass")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .font(.system(size: 11))
                            Text("需要“系统音频录制”权限，仅在本机内存中限幅，不录音、不上传。")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
    }

    private var modeColor: Color {
        switch snap.mode {
        case .preOutput: return .green
        case .permissionPending: return .orange
        case .postClamp: return .orange
        case .idle: return .secondary
        case .disabled: return .secondary
        }
    }

    // MARK: - Scope

    private var scopeCard: some View {
        card {
            sectionTitle("保护范围", systemImage: "scope")
            Picker("保护范围", selection: Binding(
                get: { snap.scope },
                set: { engine.setScope($0) }
            )) {
                ForEach(ProtectionScope.allCases) { scope in
                    Text(scope.title).tag(scope)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)

            if snap.scope == .selected {
                if snap.devices.isEmpty {
                    Text("没有可保护的输出设备。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                } else {
                    VStack(spacing: 4) {
                        ForEach(snap.devices) { device in
                            let selected = snap.selectedUIDs.contains(device.uid)
                            Button {
                                engine.setDeviceSelected(device.uid, selected: !selected)
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: device.iconName)
                                        .font(.system(size: 12))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 18)
                                    Text(device.name)
                                        .font(.system(size: 12))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(device.transportLabel)
                                        .font(.system(size: 10))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(selected ? Color.accentColor : Color.secondary.opacity(0.6))
                                }
                                .padding(.vertical, 4)
                                .padding(.horizontal, 6)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(selected ? Color.accentColor.opacity(0.08) : Color.clear)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            } else {
                Text(snap.scope == .bluetooth
                     ? "只保护蓝牙耳机/音箱。切到内置扬声器时护栏自动待机。"
                     : "所有带音量控制的输出设备（包括内置扬声器）都会纳入保护。")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Cap

    private var capCard: some View {
        card {
            HStack {
                sectionTitle("安全上限", systemImage: "dial.medium.fill")
                Spacer()
                Text("\(Fmt.percent(capDraft))%")
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
            }
            Slider(value: $capDraft, in: 0.10...0.80, step: 0.05, onEditingChanged: { editing in
                capEditing = editing
                if !editing { engine.commitSafeCap(capDraft) }
            })
            .controlSize(.small)
            Text("超过上限需要勾选确认后才能放行。建议 30%–50%；蓝牙耳机灵敏度高，可从 30% 开始。")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Fixed volume point

    private var fixedVolumeCard: some View {
        card {
            HStack {
                sectionTitle("固定音量点", systemImage: "pin")
                Spacer()
                Toggle("", isOn: Binding(
                    get: { snap.fixedVolumeEnabled },
                    set: { engine.setFixedVolumeEnabled($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
            }
            HStack {
                Text("打开 / 退出时调到的音量")
                    .font(.system(size: 11))
                    .foregroundStyle(snap.fixedVolumeEnabled ? .primary : .secondary)
                Spacer()
                Text("\(Int((fixedDraft * 100).rounded()))%")
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(snap.fixedVolumeEnabled ? Color.accentColor : .secondary)
            }
            Slider(value: $fixedDraft, in: 0...1, step: 0.05, onEditingChanged: { editing in
                fixedEditing = editing
                if !editing { engine.setFixedVolume(fixedDraft) }
            })
            .controlSize(.small)
            .disabled(!snap.fixedVolumeEnabled)
            .opacity(snap.fixedVolumeEnabled ? 1 : 0.45)

            Text("开启后：打开软件时、正常退出时，以及崩溃或被强制退出后，把当前输出设备音量调到该值。意外退出由后台极轻量守护进程完成；若当前处于护栏保护中，实际音量仍受安全上限限制。")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Action row

    private var actionRow: some View {
        HStack(spacing: 10) {
            Button {
                closePopover()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    engine.previewAlert()
                }
            } label: {
                Label("预览安全警报", systemImage: "bell.badge")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .font(.system(size: 11))

            Spacer()

            if snap.mode.isProtecting {
                Button {
                    if snap.sessionAuthorized {
                        engine.restoreGuardNow()
                    } else {
                        engine.requestManualUnlock()
                    }
                } label: {
                    Label(snap.sessionAuthorized ? "恢复护栏" : "临时放开上限",
                          systemImage: snap.sessionAuthorized ? "shield.lefthalf.filled" : "lock.open")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .font(.system(size: 11))
            }
        }
    }

    // MARK: - Hearing safety

    private var hearingCard: some View {
        let report = snap.hearingReport
        let ratio = min(max(report.doseRatio, 0), 1.5)
        let riskTint = riskColor(report.risk)
        return card {
            HStack {
                sectionTitle("听力安全分析", systemImage: "ear.fill")
                Spacer()
                Text(report.risk.title)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(riskTint)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(Capsule().fill(riskTint.opacity(0.14)))
            }

            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 0) {
                    Text("\(Int((report.doseRatio * 100).rounded()))%")
                        .font(.system(size: 26, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(riskTint)
                    Text("本周估算暴露剂量")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text("对照 WHO 80 dB / 每周 40 小时")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                    Text("已聆听 \(Fmt.duration(report.weekListeningSeconds))")
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                }
            }

            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.08))
                    Capsule()
                        .fill(riskTint)
                        .frame(width: max(4, proxy.size.width * CGFloat(min(ratio, 1))))
                }
            }
            .frame(height: 8)

            Text(report.risk.advice)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 6) {
                metricTile("今日聆听", Fmt.duration(report.todayListeningSeconds))
                metricTile("近 7 天聆听", Fmt.duration(report.weekListeningSeconds))
                metricTile("最高实际音量", "\(Fmt.percent(report.weekMaxActual))%",
                           tint: report.weekMaxActual >= 0.8 ? .orange : .primary)
                metricTile("≥80% 高音量时长", Fmt.duration(report.weekHighVolumeSeconds),
                           tint: report.weekHighVolumeSeconds >= 300 ? .orange : .primary)
                metricTile("非硬限幅高音量", Fmt.duration(report.weekUnprotectedHighSeconds),
                           tint: report.weekUnprotectedHighSeconds >= 300 ? .orange : .primary)
                metricTile("骤升拦截 / 放行",
                           "\(report.weekIntercepts) 次 / \(report.weekConfirms) 次",
                           tint: report.weekIntercepts > 0 ? .green : .primary)
            }

            hearingChart(report.daily)

            if report.weekLongestHighStreakSeconds >= 60 {
                Text("近 7 天最长连续 ≥80% 音量：\(Fmt.duration(report.weekLongestHighStreakSeconds))")
                    .font(.system(size: 10))
                    .foregroundStyle(report.weekLongestHighStreakSeconds >= 1800 ? .orange : .secondary)
            }

            Text("估算方式：假设 100% 系统音量约 95 dB SPL，按每 +3 dB 安全时长减半，对照 80 dB / 每周 40 小时。实际声压因耳机灵敏度与耳道而异，仅供趋势参考，不能替代专业声压测量。")
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func metricTile(_ title: String, _ value: String, tint: Color = .primary) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(value)
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(tint)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(0.04)))
    }

    private func riskColor(_ risk: HearingRisk) -> Color {
        switch risk {
        case .collecting: return .secondary
        case .low: return .green
        case .caution: return .orange
        case .high: return .red
        }
    }

    private func hearingChart(_ days: [DailyExposure]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("近 7 天每日估算剂量")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("柱高 = 当日占日均建议额度")
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
            }
            HStack(alignment: .bottom, spacing: 8) {
                ForEach(days) { day in
                    let share = day.doseSeconds / HearingModel.dailyBudgetSeconds
                    VStack(spacing: 3) {
                        GeometryReader { proxy in
                            ZStack(alignment: .bottom) {
                                RoundedRectangle(cornerRadius: 3, style: .continuous)
                                    .fill(Color.primary.opacity(0.06))
                                RoundedRectangle(cornerRadius: 3, style: .continuous)
                                    .fill(barColor(share))
                                    .frame(height: share > 0.005 ? max(3, proxy.size.height * CGFloat(min(share, 1))) : 0)
                            }
                        }
                        .frame(height: 40)
                        Text(day.label)
                            .font(.system(size: 8))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.025)))
    }

    private func barColor(_ share: Double) -> Color {
        if share >= 1.0 { return .red }
        if share >= 0.5 { return .orange }
        return .green
    }

    // MARK: - Volume log

    private var volumeLogCard: some View {
        card {
            HStack {
                sectionTitle("最近音量日志", systemImage: "waveform.path.ecg")
                Spacer()
                Button {
                    exportVolumeLog()
                } label: {
                    Label("导出 CSV", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.link)
                .font(.system(size: 11))
            }
            if snap.recentLogs.isEmpty {
                Text("暂无音量日志。开始播放或调节音量后，这里会记录变化、拦截与采样。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(spacing: 6) {
                    ForEach(Array(snap.recentLogs.prefix(5))) { entry in
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: logIcon(entry.kind))
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(logColor(entry.kind))
                                .frame(width: 15, height: 16)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("\(entry.kind.title) · \(entry.note)")
                                    .font(.system(size: 11))
                                    .lineLimit(1)
                                Text("\(Fmt.relativeTime(entry.timestamp)) · \(entry.deviceName) · 实际 \(entry.actualPercent)%")
                                    .font(.system(size: 9))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }
                    }
                }
            }
            Text("日志仅记录时间、设备名、音量百分比与保护事件，不保存任何音频内容。历史明细最多保留最近 4000 条，小时暴露统计保留 15 天。")
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func logIcon(_ kind: VolumeLogKind) -> String {
        switch kind {
        case .change: return "speaker.wave.2.fill"
        case .sample: return "waveform"
        case .intercept: return "shield.fill"
        case .confirmed: return "lock.open.fill"
        case .declined: return "checkmark.shield.fill"
        case .modeChange: return "arrow.triangle.2.circlepath"
        }
    }

    private func logColor(_ kind: VolumeLogKind) -> Color {
        switch kind {
        case .change: return .teal
        case .sample: return .secondary
        case .intercept: return .red
        case .confirmed: return .orange
        case .declined: return .green
        case .modeChange: return .blue
        }
    }

    private func exportVolumeLog() {
        closePopover()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyyMMdd-HHmm"
            let savePanel = NSSavePanel()
            savePanel.title = "导出音量日志"
            savePanel.prompt = "导出"
            savePanel.nameFieldStringValue = "VolumeGuard-音量日志-\(formatter.string(from: Date())).csv"
            savePanel.allowedContentTypes = [.commaSeparatedText]
            savePanel.canCreateDirectories = true
            guard savePanel.runModal() == .OK, let url = savePanel.url else { return }
            engine.exportVolumeLog(to: url) { ok in
                if !ok {
                    let alert = NSAlert()
                    alert.messageText = "导出失败"
                    alert.informativeText = "无法写入所选位置，请换一个文件夹后重试。"
                    alert.alertStyle = .warning
                    alert.runModal()
                }
            }
        }
    }

    // MARK: - Records

    private var recordsCard: some View {
        card {
            HStack {
                sectionTitle("最近拦截", systemImage: "clock.arrow.circlepath")
                Spacer()
                if !snap.records.isEmpty {
                    Text("\(snap.records.count) 条")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            }
            if snap.records.isEmpty {
                Text("暂无拦截记录。触发一次音量骤升或点击“预览安全警报”可查看效果。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(spacing: 6) {
                    ForEach(Array(snap.records.prefix(5))) { record in
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: record.outcome == .blocked ? "shield.fill" : "checkmark.shield.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(record.outcome == .blocked ? Color.green : Color.orange)
                                .frame(width: 16)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("「\(record.deviceName)」 \(record.requestedPercent)% → \(record.restoredPercent)%")
                                    .font(.system(size: 11))
                                    .lineLimit(1)
                                Text("\(Fmt.relativeTime(record.timestamp)) · \(record.outcomeTitle)")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                    }
                }
            }
        }
    }

    // MARK: - Login item

    private var loginCard: some View {
        card {
            Toggle(isOn: Binding(
                get: { loginItem.isEnabled },
                set: { loginItem.setEnabled($0) }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("登录时自动启动")
                        .font(.system(size: 12, weight: .medium))
                    Text("后台常驻菜单栏，启动后先安静待命。")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            if let error = loginItem.errorMessage {
                Text(error)
                    .font(.system(size: 10))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 12) {
            Button {
                let logURL = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Library/Logs/VolumeGuard.log")
                if FileManager.default.fileExists(atPath: logURL.path) {
                    NSWorkspace.shared.open(logURL)
                } else {
                    NSWorkspace.shared.activateFileViewerSelecting([logURL])
                }
            } label: {
                Label("日志", systemImage: "doc.text")
            }
            .buttonStyle(.link)
            .font(.system(size: 11))

            Text("v1.3.1")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)

            Spacer()

            Button {
                NSApp.terminate(nil)
            } label: {
                Label("退出", systemImage: "power")
            }
            .buttonStyle(.link)
            .font(.system(size: 11))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    // MARK: - Building blocks

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
        )
    }

    private func sectionTitle(_ title: String, systemImage: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.primary)
        }
    }
}