import SwiftUI
import UniformTypeIdentifiers

struct MainDashboardView: View {
    var body: some View {
        TabView {
            DashboardTabView()
                .tabItem {
                    Label("同步", systemImage: "arrow.triangle.2.circlepath.circle.fill")
                }

            HistoryListView()
                .tabItem {
                    Label("历史", systemImage: "clock.arrow.circlepath")
                }
        }
    }
}

private struct DashboardTabView: View {
    @EnvironmentObject private var engine: SyncEngine
    @EnvironmentObject private var historyStore: HistoryStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var draftConfig: SyncConfig = SyncConfig.load()
    @State private var toastBanner: String?
    @State private var toastToken: Int = 0
    @State private var toastDismissTask: Task<Void, Never>?
    @State private var showPassword: Bool = false
    @State private var showFileImporter: Bool = false
    @State private var otpTestInput: String = ""
    @State private var showOTPAdvancedRegex: Bool = false
    @State private var showOTPTester: Bool = false

    var body: some View {
        NavigationView {
            Group {
                if horizontalSizeClass == .regular {
                    // iPad 宽屏双栏工作台布局
                    ScrollView {
                        HStack(alignment: .top, spacing: 20) {
                            VStack(spacing: 20) {
                                statusOverviewCard
                                livePullMonitorCard
                                quickActionsCard
                                indicatorTuningCard
                            }
                            .frame(maxWidth: 440)

                            VStack(spacing: 20) {
                                webDavConfigCard
                                otpAutoUploadCard
                                syncBehaviorCard
                                recentLogsCard
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .padding(24)
                    }
                    .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
                } else {
                    // iPhone 或 iPad 窄分屏紧凑单栏布局
                    ScrollView {
                        VStack(spacing: 16) {
                            statusOverviewCard
                            livePullMonitorCard
                            quickActionsCard
                            webDavConfigCard
                            otpAutoUploadCard
                            indicatorTuningCard
                            syncBehaviorCard
                            recentLogsCard
                        }
                        .padding(16)
                    }
                    .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
                }
            }
            .navigationTitle("SyncClipboard TS")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        applyDraftAndNotify("配置已保存并立即生效")
                    } label: {
                        Label("保存配置", systemImage: "checkmark.circle.fill")
                            .font(.headline)
                    }
                }
            }
            .overlay(alignment: .top) {
                Group {
                    if let banner = toastBanner {
                        Text(banner)
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(.white)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 10)
                            .background(Capsule().fill(Color.black.opacity(0.82)))
                            .padding(.top, 12)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                }
                .allowsHitTesting(false)
                .animation(.easeInOut(duration: 0.2), value: toastToken)
            }
        }
        .navigationViewStyle(.stack)
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                guard !urls.isEmpty else { return }
                Task {
                    await engine.uploadSelectedFiles(urls)
                    showToast("已完成文件发送处理")
                }
            case .failure(let err):
                showToast("选择文件失败：\(err.localizedDescription)")
            }
        }
        .onAppear {
            draftConfig = engine.config
        }
        .onChange(of: engine.config.enableHistory) { newVal in
            if draftConfig.enableHistory != newVal {
                draftConfig.enableHistory = newVal
            }
        }
    }

    // MARK: - 1. 运行状态总览卡片

    private var statusOverviewCard: some View {
        SectionCard(title: "后台存活与同步状态", icon: "waveform.path.ecg") {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    Circle()
                        .fill(statusDotColor)
                        .frame(width: 12, height: 12)
                        .shadow(color: statusDotColor.opacity(0.75), radius: 5)

                    Text(engine.status.connectionState)
                        .font(.title3.bold())

                    Spacer()

                    Text("PID \(engine.status.pid)")
                        .font(.caption.monospaced())
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color(UIColor.secondarySystemFill))
                        .clipShape(Capsule())
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("最近同步摘要")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Spacer()
                        if let ts = engine.status.lastSyncTime {
                            Text(Self.formatTime(ts))
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                    }
                    Text(engine.status.lastContentSummary)
                        .font(.subheadline)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                if let err = engine.status.lastErrorMessage, !err.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                        Text(err)
                            .font(.caption)
                            .foregroundColor(.orange)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.12))
                    .cornerRadius(8)
                }

                HStack(spacing: 16) {
                    StatPill(title: "累计拉取", value: "\(engine.status.totalPulledCount)", icon: "arrow.down.circle.fill", color: .blue)
                    StatPill(title: "累计上传", value: "\(engine.status.totalPushedCount)", icon: "arrow.up.circle.fill", color: .green)
                }
            }
        }
    }

    // MARK: - 1.5 实时拉取监控卡片（独立子视图订阅，彻底与整页 Dashboard 解耦）

    private var livePullMonitorCard: some View {
        LivePullMonitorCard(
            isConfigured: engine.config.isConfigured,
            syncEnabled: engine.config.syncEnabled,
            autoPull: engine.config.autoPull,
            pollIntervalSeconds: engine.config.pollIntervalSeconds,
            onClear: { engine.clearLivePullHistory() }
        )
    }

    // MARK: - 2. 快捷操作卡片

    private var quickActionsCard: some View {
        SectionCard(title: "手动控制", icon: "bolt.fill") {
            VStack(spacing: 12) {
                Toggle("启用后台自动同步", isOn: Binding(
                    get: { draftConfig.syncEnabled },
                    set: { val in
                        draftConfig.syncEnabled = val
                        engine.updateConfig(draftConfig)
                    }
                ))
                .tint(.green)

                HStack(spacing: 12) {
                    ActionButton(title: "立即拉取远端", icon: "icloud.and.arrow.down", tint: .blue) {
                        engine.updateConfig(draftConfig)
                        Task {
                            await engine.pullFromRemoteNow(manual: true)
                            showToast("已执行远端拉取")
                        }
                    }

                    ActionButton(title: "上传本机剪贴板", icon: "icloud.and.arrow.up", tint: .teal) {
                        engine.updateConfig(draftConfig)
                        Task {
                            await engine.pushLocalClipboardNow(manual: true)
                            showToast("已上传当前剪贴板")
                        }
                    }
                }

                ActionButton(
                    title: engine.isUploadingFiles ? "正在打包/上传文件…" : "选择文件发送到电脑 (支持多选)",
                    icon: "doc.badge.arrow.up",
                    tint: .indigo,
                    isDisabled: engine.isUploadingFiles
                ) {
                    engine.updateConfig(draftConfig)
                    showFileImporter = true
                }
            }
        }
    }

    // MARK: - 3. 屏幕左下角存活呼吸小绿点实时调校卡片

    private var indicatorTuningCard: some View {
        SectionCard(title: "左下角存活呼吸小绿点", icon: "record.circle.fill") {
            VStack(alignment: .leading, spacing: 14) {
                Toggle("显示全局呼吸小绿点", isOn: liveConfigBinding(\.indicatorEnabled))
                    .tint(.green)

                Text("小绿点悬浮在桌面及所有应用之上，100% 触摸穿透不挡手势，GPU 硬件动画零 CPU 开销。连接异常时会变为橙色提醒。")
                    .font(.caption)
                    .foregroundColor(.secondary)

                if draftConfig.indicatorEnabled {
                    Divider()

                    Toggle("跟随 iPad 屏幕旋转自动保持在左下角", isOn: liveConfigBinding(\.indicatorFollowOrientation))
                    Toggle("锁屏熄屏时自动隐藏省电", isOn: liveConfigBinding(\.indicatorHideWhenLocked))

                    Divider()

                    CoordinateSliderRow(
                        title: "距左边缘 X",
                        value: indicatorPreviewBinding(\.indicatorOffsetX),
                        range: 2...600,
                        unit: "pt",
                        onCommit: { engine.updateConfig(draftConfig) }
                    )

                    CoordinateSliderRow(
                        title: "距下边缘 Y",
                        value: indicatorPreviewBinding(\.indicatorOffsetY),
                        range: 2...600,
                        unit: "pt",
                        onCommit: { engine.updateConfig(draftConfig) }
                    )

                    CoordinateSliderRow(
                        title: "绿点直径",
                        value: indicatorPreviewBinding(\.indicatorSize),
                        range: 4...22,
                        unit: "pt",
                        onCommit: { engine.updateConfig(draftConfig) }
                    )

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("呼吸峰值不透明度")
                                .font(.subheadline)
                            Spacer()
                            Text("\(Int(draftConfig.indicatorMaxOpacity * 100))%")
                                .font(.subheadline.monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                        Slider(
                            value: indicatorPreviewBinding(\.indicatorMaxOpacity),
                            in: 0.2...1.0,
                            step: 0.05,
                            onEditingChanged: { editing in
                                if !editing {
                                    engine.updateConfig(draftConfig)
                                }
                            }
                        )
                    }

                    Button {
                        draftConfig.indicatorOffsetX = 18.0
                        draftConfig.indicatorOffsetY = 18.0
                        draftConfig.indicatorSize = 8.0
                        draftConfig.indicatorMaxOpacity = 0.85
                        engine.updateConfig(draftConfig)
                        showToast("已恢复左下角默认位置 (18, 18)")
                    } label: {
                        Label("重置绿点默认位置与大小", systemImage: "arrow.counterclockwise")
                            .font(.footnote.weight(.medium))
                    }
                    .padding(.top, 2)
                }
            }
        }
    }

    // MARK: - 4. 云端 WebDAV 配置卡片

    private var webDavConfigCard: some View {
        SectionCard(title: "云端 WebDAV 服务器设置", icon: "externaldrive.connected.to.line.below.fill") {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("WebDAV 同步目录 URL（与电脑端 SyncClipboard 保持相同目录）")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    TextField("https://dav.example.com/dav/SyncClipboard", text: $draftConfig.webDavURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                        .padding(10)
                        .background(Color(UIColor.secondarySystemBackground))
                        .cornerRadius(8)
                }

                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("用户名")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        TextField("WebDAV 用户名", text: $draftConfig.username)
                            .textInputAutocapitalization(.never)
                            .disableAutocorrection(true)
                            .padding(10)
                            .background(Color(UIColor.secondarySystemBackground))
                            .cornerRadius(8)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("密码 / 应用专用密码")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        HStack {
                            if showPassword {
                                TextField("密码", text: $draftConfig.password)
                                    .textInputAutocapitalization(.never)
                                    .disableAutocorrection(true)
                            } else {
                                SecureField("密码", text: $draftConfig.password)
                            }
                            Button {
                                showPassword.toggle()
                            } label: {
                                Image(systemName: showPassword ? "eye.slash" : "eye")
                                    .foregroundColor(.secondary)
                            }
                        }
                        .padding(10)
                        .background(Color(UIColor.secondarySystemBackground))
                        .cornerRadius(8)
                    }
                }

                Toggle("忽略自签名 HTTPS 证书校验（内网 NAS 可选）", isOn: $draftConfig.allowInsecureSSL)
                    .font(.subheadline)

                HStack(spacing: 12) {
                    Button {
                        engine.updateConfig(draftConfig)
                        Task {
                            let res = await engine.testWebDavConnection()
                            switch res {
                            case .success(let msg):
                                showToast(msg)
                            case .failure(let err):
                                showToast("测试失败：\(err.localizedDescription)")
                            }
                        }
                    } label: {
                        HStack {
                            if engine.isTestingConnection {
                                ProgressView()
                                    .padding(.trailing, 4)
                            } else {
                                Image(systemName: "network")
                            }
                            Text(engine.isTestingConnection ? "正在探测..." : "保存并测试连接")
                                .fontWeight(.semibold)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(Color.accentColor)
                        .foregroundColor(.white)
                        .cornerRadius(10)
                    }
                    .disabled(engine.isTestingConnection)
                }
            }
        }
    }

    // MARK: - 4.5 验证码自动识别与上传卡片

    private var otpAutoUploadCard: some View {
        SectionCard(title: "验证码自动识别与上传", icon: "key.viewfinder") {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Circle()
                        .fill(otpConnectionColor)
                        .frame(width: 9, height: 9)
                    Text(engine.bulletinStatusDetail)
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    if engine.totalOTPCapturedCount > 0 {
                        Text("已捕获 \(engine.totalOTPCapturedCount) 次")
                            .font(.caption.monospacedDigit())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.teal.opacity(0.14))
                            .foregroundColor(.teal)
                            .cornerRadius(6)
                    } else if draftConfig.autoUploadOTP && engine.bulletinConnectionState == .unavailable {
                        Button("重试连接") {
                            engine.reconnectBulletinMonitor()
                        }
                        .font(.caption.weight(.medium))
                    }
                }

                if let lastCode = engine.lastCapturedOTPCode,
                   let lastTime = engine.lastCapturedOTPTime {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.seal.fill")
                            .foregroundColor(.teal)
                        Text("最近识别：\(lastCode)")
                            .font(.footnote.bold().monospaced())
                        if let src = engine.lastCapturedOTPSource, !src.isEmpty {
                            Text("· \(src)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Text(Self.formatTime(lastTime))
                            .font(.caption2.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                    .padding(10)
                    .background(Color.teal.opacity(0.08))
                    .cornerRadius(8)
                }

                Toggle("监听系统通知自动提取并上传验证码", isOn: liveConfigBinding(\.autoUploadOTP))
                    .font(.subheadline.weight(.medium))

                // 隐私与 HTTPS 安全提醒
                let isUnsafeSSLActive = draftConfig.autoUploadOTP && draftConfig.allowInsecureSSL
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: isUnsafeSSLActive ? "exclamationmark.triangle.fill" : "lock.shield")
                        .font(.subheadline)
                        .foregroundColor(isUnsafeSSLActive ? .orange : .secondary)
                        .padding(.top, 1)
                    Text(
                        isUnsafeSSLActive
                            ? "安全警告：当前已同时开启「忽略自签名 HTTPS 证书校验」，短信验证码属于高度敏感的隐私内容，存在被中间人截获的风险！强烈建议关闭忽略证书校验后再使用。"
                            : "隐私提醒：短信验证码属于敏感隐私内容，请务必在可信 HTTPS 环境下使用，最好不要在打开「忽略自签名 HTTPS 证书校验」的情况下开启此功能。"
                    )
                    .font(.caption)
                    .foregroundColor(isUnsafeSSLActive ? .orange : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(isUnsafeSSLActive ? Color.orange.opacity(0.12) : Color(UIColor.secondarySystemBackground))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(isUnsafeSSLActive ? Color.orange.opacity(0.55) : Color.clear, lineWidth: 1)
                )
                .cornerRadius(8)

                Divider()

                Toggle("识别后同时静默写入本机剪贴板", isOn: liveConfigBinding(\.otpWriteLocalPasteboard))
                Toggle("同步成功后弹出顶部轻提示横幅", isOn: liveConfigBinding(\.otpShowTopBanner))
                Toggle("自动排除快递取件码 / 提货码 / 核销码", isOn: liveConfigBinding(\.otpExcludePickupCodes))

                VStack(alignment: .leading, spacing: 8) {
                    Text("通知来源过滤范围")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Picker("通知来源过滤范围", selection: liveConfigBinding(\.otpFilterMode)) {
                        ForEach(OTPNotificationFilterMode.allCases, id: \.self) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)

                    if draftConfig.otpFilterMode == .customBlacklist {
                        VStack(alignment: .leading, spacing: 4) {
                            TextField(
                                "输入要屏蔽的 Bundle ID（逗号分隔，如 com.tencent.xin, com.taobao.taobao4iphone）",
                                text: liveConfigBinding(\.otpExcludedBundleIDs)
                            )
                            .font(.caption.monospaced())
                            .textInputAutocapitalization(.never)
                            .disableAutocorrection(true)
                            .padding(10)
                            .background(Color(UIColor.secondarySystemBackground))
                            .cornerRadius(8)
                            Text("提示：留空则不屏蔽任何应用；多个 Bundle ID 可用英文/中文逗号或换行分隔。")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                }

                Divider()

                DisclosureGroup("自定义正则规则（高级可选）", isExpanded: $showOTPAdvancedRegex) {
                    VStack(alignment: .leading, spacing: 10) {
                        TextField(
                            "可选自定义正则，支持 (?<code>...) 命名捕获组",
                            text: liveConfigBinding(\.otpCustomRegex)
                        )
                        .font(.caption.monospaced())
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                        .padding(10)
                        .background(Color(UIColor.secondarySystemBackground))
                        .cornerRadius(8)

                        let regexError = OTPExtractor.validateCustomRegex(draftConfig.otpCustomRegex)
                        if !draftConfig.otpCustomRegex.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            HStack(spacing: 6) {
                                Image(systemName: regexError == nil ? "checkmark.circle.fill" : "xmark.octagon.fill")
                                    .foregroundColor(regexError == nil ? .green : .red)
                                Text(regexError == nil ? "自定义正则语法有效" : "正则语法错误：\(regexError!)")
                                    .font(.caption)
                                    .foregroundColor(regexError == nil ? .green : .red)
                            }
                        }

                        Toggle("仅使用自定义正则（关闭内置双向引擎）", isOn: liveConfigBinding(\.otpCustomRegexOverrideBuiltin))
                            .font(.subheadline)
                    }
                    .padding(.top, 8)
                }
                .font(.subheadline.weight(.medium))

                DisclosureGroup("内置规则实时测试器", isExpanded: $showOTPTester) {
                    VStack(alignment: .leading, spacing: 10) {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                otpPresetChip("中文短信") {
                                    otpTestInput = "【淘宝】您的验证码是8520，5分钟内有效，请勿泄露给他人。"
                                }
                                otpPresetChip("英文反向") {
                                    otpTestInput = "849201 is your Instagram code. Don't share it."
                                }
                                otpPresetChip("长英文邮件") {
                                    otpTestInput = "Enter this code to complete verification:\n\n098346\nNeed help? Contact us at support@ente.com."
                                }
                                otpPresetChip("多行邮件") {
                                    otpTestInput = "要完成操作，请输入一次性密码(OTP)。 \n\n代码： \n252297 \n\n请勿与任何人共享此代码或转发此电子邮件。"
                                }
                                otpPresetChip("带横线/空格") {
                                    otpTestInput = "Your Google verification code is G-123 456"
                                }
                                otpPresetChip("取件码排错") {
                                    otpTestInput = "【顺丰速运】取件码：884210，请前往丰巢柜领取。"
                                }
                            }
                        }

                        ZStack(alignment: .topLeading) {
                            if otpTestInput.isEmpty {
                                Text("粘贴任意短信或通知全文，实时查看提取结果与过滤原因…")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 10)
                            }
                            TextEditor(text: $otpTestInput)
                                .font(.caption)
                                .frame(minHeight: 74, maxHeight: 110)
                                .padding(4)
                                .opacity(otpTestInput.isEmpty ? 0.85 : 1.0)
                        }
                        .background(Color(UIColor.secondarySystemBackground))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(Color.secondary.opacity(0.22), lineWidth: 1)
                        )
                        .cornerRadius(8)

                        if !otpTestInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            let eval = OTPExtractor.extractFromRawText(otpTestInput, config: draftConfig)
                            HStack(spacing: 8) {
                                Image(systemName: eval.isMatched ? "checkmark.circle.fill" : "minus.circle.fill")
                                    .foregroundColor(eval.isMatched ? .green : .orange)
                                if let matchedCode = eval.code {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("提取成功：\(matchedCode)")
                                            .font(.subheadline.bold().monospaced())
                                            .foregroundColor(.green)
                                        if let ruleName = eval.matchedRuleName {
                                            Text("命中规则：\(ruleName)")
                                                .font(.caption2)
                                                .foregroundColor(.secondary)
                                        }
                                    }
                                } else {
                                    Text("未触发上传：\(eval.rejectionReason ?? "未匹配")")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                            }
                            .padding(10)
                            .background((eval.isMatched ? Color.green : Color.orange).opacity(0.10))
                            .cornerRadius(8)
                        }
                    }
                    .padding(.top, 8)
                }
                .font(.subheadline.weight(.medium))
            }
        }
    }

    private func otpPresetChip(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.accentColor.opacity(0.12))
                .foregroundColor(.accentColor)
                .cornerRadius(12)
        }
        .buttonStyle(.plain)
    }

    private var otpConnectionColor: Color {
        switch engine.bulletinConnectionState {
        case .connected: return .green
        case .connecting: return .blue
        case .unavailable: return .red
        case .stopped: return .gray
        @unknown default: return .gray
        }
    }

    // MARK: - 5. 同步策略与保活进阶设置

    private var syncBehaviorCard: some View {
        SectionCard(title: "同步策略与自启保活", icon: "gearshape.2.fill") {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("WebDAV 定时轮询间隔")
                            .font(.subheadline)
                        Spacer()
                        Text(String(format: "%.1f 秒", draftConfig.pollIntervalSeconds))
                            .font(.subheadline.monospacedDigit())
                            .foregroundColor(.accentColor)
                    }
                    Slider(
                        value: $draftConfig.pollIntervalSeconds,
                        in: 1.0...30.0,
                        step: 0.5,
                        onEditingChanged: { editing in
                            if !editing {
                                engine.updateConfig(draftConfig)
                            }
                        }
                    )
                }

                Divider()

                Toggle("自动拉取远端剪贴板写入本机", isOn: liveConfigBinding(\.autoPull))
                Toggle("本机复制时静默自动上传", isOn: liveConfigBinding(\.autoPush))
                Toggle("同步文本 (Text)", isOn: liveConfigBinding(\.syncText))
                Toggle("同步图片 (Image，严格校验双 SHA-256)", isOn: liveConfigBinding(\.syncImage))
                Toggle("同步单个文件 (File，自动校验 SHA-256)", isOn: liveConfigBinding(\.syncSingleFile))
                Toggle("同步多文件 / 文件夹压缩包 (Group ZIP)", isOn: liveConfigBinding(\.syncMultiFile))

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("单次传输文件大小上限")
                            .font(.subheadline)
                        Spacer()
                        Text("\(draftConfig.maxFileSizeMB) MB")
                            .font(.subheadline.monospacedDigit())
                            .foregroundColor(.accentColor)
                    }
                    Slider(
                        value: Binding(
                            get: { Double(draftConfig.maxFileSizeMB) },
                            set: { newVal in
                                draftConfig.maxFileSizeMB = max(1, min(200, Int(newVal)))
                            }
                        ),
                        in: 1...200,
                        step: 1,
                        onEditingChanged: { editing in
                            if !editing {
                                engine.updateConfig(draftConfig)
                            }
                        }
                    )
                }

                HStack {
                    Text("失败重试次数")
                        .font(.subheadline)
                    Spacer()
                    Stepper("\(draftConfig.retryTimes) 次", value: liveConfigBinding(\.retryTimes), in: 0...5)
                        .labelsHidden()
                    Text("\(draftConfig.retryTimes) 次")
                        .font(.subheadline.monospacedDigit())
                        .foregroundColor(.secondary)
                        .frame(minWidth: 42, alignment: .trailing)
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("网络请求超时时间")
                            .font(.subheadline)
                        Spacer()
                        Text("\(draftConfig.timeoutSeconds) 秒")
                            .font(.subheadline.monospacedDigit())
                            .foregroundColor(.accentColor)
                    }
                    Slider(
                        value: Binding(
                            get: { Double(draftConfig.timeoutSeconds) },
                            set: { newVal in
                                draftConfig.timeoutSeconds = max(15, min(300, Int(newVal)))
                            }
                        ),
                        in: 15...300,
                        step: 5,
                        onEditingChanged: { editing in
                            if !editing {
                                engine.updateConfig(draftConfig)
                            }
                        }
                    )
                }

                Divider()

                Toggle("收到同步文件时弹出 CopyLog 风格顶部弹窗", isOn: liveConfigBinding(\.notifyOnFileDownloaded))
                if draftConfig.notifyOnFileDownloaded {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("顶部弹窗自动收起时长")
                                .font(.subheadline)
                            Spacer()
                            Text(draftConfig.notificationDurationSeconds == 0 ? "不自动关闭" : "\(draftConfig.notificationDurationSeconds) 秒")
                                .font(.subheadline.monospacedDigit())
                                .foregroundColor(.accentColor)
                        }
                        Slider(
                            value: Binding(
                                get: { Double(draftConfig.notificationDurationSeconds) },
                                set: { newVal in
                                    draftConfig.notificationDurationSeconds = max(0, min(30, Int(newVal)))
                                }
                            ),
                            in: 0...30,
                            step: 1,
                            onEditingChanged: { editing in
                                if !editing {
                                    engine.updateConfig(draftConfig)
                                }
                            }
                        )
                    }
                    Button {
                        engine.showPreviewFileBanner()
                    } label: {
                        Label("预览顶部文件弹窗效果", systemImage: "rectangle.topthird.inset.filled")
                            .font(.footnote.weight(.medium))
                    }
                }

                Divider()

                Toggle("启用剪贴板与文件历史记录", isOn: liveConfigBinding(\.enableHistory))
                if draftConfig.enableHistory {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("最大历史数量 (上限 100)")
                                .font(.subheadline)
                            Spacer()
                            Text("\(draftConfig.clampedMaxHistoryCount) 条")
                                .font(.subheadline.monospacedDigit())
                                .foregroundColor(.accentColor)
                        }
                        Slider(
                            value: Binding(
                                get: { Double(draftConfig.clampedMaxHistoryCount) },
                                set: { newVal in
                                    draftConfig.maxHistoryCount = max(1, min(100, Int(newVal)))
                                }
                            ),
                            in: 1...100,
                            step: 1,
                            onEditingChanged: { editing in
                                if !editing {
                                    engine.updateConfig(draftConfig)
                                }
                            }
                        )
                    }
                    HStack {
                        Text("当前占用 \(CryptoHelper.formatByteSize(historyStore.totalStorageBytes)) · 已存 \(historyStore.records.count) 条")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Spacer()
                        Button("清理孤儿缓存") {
                            historyStore.reconcileOrphanFiles()
                            historyStore.recalculateStorageBytes()
                            showToast("已清扫磁盘孤儿缓存")
                        }
                        .font(.caption)
                    }
                }
                Text("超出最大数量后会自动删除最旧记录并物理清理对应本地文件/压缩包；弹窗点击删除时也会同步从历史记录移除。")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Divider()

                Toggle("超长文本 (>10240字) 直接内联不拆分 .txt", isOn: liveConfigBinding(\.inlineLongText))
                Text("说明：开启后超长文本也直接存放在 SyncClipboard.json 的 text 字段内；即便关闭此项拆分为 .txt，type 依然是 Text，电脑端 SyncClipboard 同样会还原为纯文本粘贴，绝不会变成复制文件。接收电脑端发来的长文本时两种格式均自动兼容。")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Divider()

                Toggle("推送前自动清理远端旧附件 (/file)", isOn: liveConfigBinding(\.deletePreviousFilesOnPush))
                if draftConfig.deletePreviousFilesOnPush {
                    Toggle("精细逐个删除（兼容不支持删目录的网盘）", isOn: liveConfigBinding(\.preciseDelete))
                }
                Text("对齐原版 SyncClipboard 行为：每次推送新文本或图片前先清空远端 /file 目录，防止历史图片长期堆积膨胀；若网盘不允许直接删除目录，可开启精细逐个删除。")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Divider()

                Toggle("开启静音混音辅助保活（极端杀后台兜底）", isOn: liveConfigBinding(\.enableSilentAudioBackup))
                Text("提示：应用启动时已通过 ImmortalizerTS 同款 FBSystemShell 系统断言驻留后台。将「SyncClipboard TS」桌面小组件放到 iPad 主屏幕后，每次重启解锁加载桌面时小组件都会自动在后台无感唤醒本程序。")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }

    // MARK: - 6. 最近同步日志卡片

    private var recentLogsCard: some View {
        SectionCard(title: "最近同步记录", icon: "list.bullet.rectangle.portrait") {
            VStack(alignment: .leading, spacing: 10) {
                if engine.status.recentLogs.isEmpty {
                    Text("暂无日志记录")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .padding(.vertical, 8)
                } else {
                    HStack {
                        Text("保留最近 \(engine.status.recentLogs.count) 条")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Spacer()
                        Button("清空日志") {
                            engine.clearLogs()
                        }
                        .font(.caption)
                    }

                    ForEach(engine.status.recentLogs.prefix(15)) { item in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(item.direction)
                                    .font(.caption.bold())
                                    .foregroundColor(logColor(for: item.direction))
                                Spacer()
                                Text(Self.formatTime(item.timestamp))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundColor(.secondary)
                            }
                            Text(item.summary)
                                .font(.footnote)
                                .lineLimit(2)
                            if let detail = item.detail {
                                Text(detail)
                                    .font(.caption2.monospaced())
                                    .foregroundColor(.secondary)
                            }
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(UIColor.secondarySystemBackground))
                        .cornerRadius(8)
                    }
                }
            }
        }
    }

    // MARK: - 辅助方法

    private var statusDotColor: Color {
        switch engine.status.connectionState {
        case "运行中": return .green
        case "连接异常": return .orange
        case "已暂停": return .yellow
        default: return .gray
        }
    }

    private func logColor(for direction: String) -> Color {
        if direction.contains("验证码") { return .teal }
        if direction.contains("上传") { return .green }
        if direction.contains("下载") { return .blue }
        if direction.contains("错误") { return .orange }
        return .secondary
    }

    private func indicatorPreviewBinding(_ keyPath: WritableKeyPath<SyncConfig, Double>) -> Binding<Double> {
        Binding(
            get: { draftConfig[keyPath: keyPath] },
            set: { newVal in
                draftConfig[keyPath: keyPath] = newVal
                engine.previewIndicatorSettings(from: draftConfig)
            }
        )
    }

    private func liveConfigBinding<T>(_ keyPath: WritableKeyPath<SyncConfig, T>) -> Binding<T> {
        Binding(
            get: { draftConfig[keyPath: keyPath] },
            set: { newVal in
                draftConfig[keyPath: keyPath] = newVal
                engine.updateConfig(draftConfig)
            }
        )
    }

    private func applyDraftAndNotify(_ message: String) {
        engine.updateConfig(draftConfig)
        showToast(message)
    }

    private func showToast(_ message: String) {
        toastDismissTask?.cancel()
        toastToken &+= 1
        let activeToken = toastToken
        toastBanner = message
        toastDismissTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_400_000_000)
            guard !Task.isCancelled, toastToken == activeToken else { return }
            toastToken &+= 1
            toastBanner = nil
        }
    }

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    private static func formatTime(_ ts: TimeInterval) -> String {
        timeFormatter.string(from: Date(timeIntervalSince1970: ts))
    }
}

// MARK: - 子组件

private struct LivePullMonitorCard: View {
    @ObservedObject private var monitor = LivePullMonitorStore.shared

    let isConfigured: Bool
    let syncEnabled: Bool
    let autoPull: Bool
    let pollIntervalSeconds: Double
    let onClear: () -> Void

    var body: some View {
        SectionCard(title: "实时拉取显示", icon: "antenna.radiowaves.left.and.right") {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(monitor.isPullingNow ? Color.accentColor : indicatorColor)
                        .frame(width: 8, height: 8)
                        .overlay(
                            Circle()
                                .stroke(Color.accentColor.opacity(monitor.isPullingNow ? 0.35 : 0.0), lineWidth: 3)
                        )

                    Text(headerText)
                        .font(.caption)
                        .foregroundColor(.secondary)

                    Spacer()

                    if !monitor.livePullHistory.isEmpty {
                        Button("清空", action: onClear)
                            .font(.caption)
                    }
                }

                if let latest = monitor.latestPullRecord {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            Text("#\(latest.sequence)")
                                .font(.caption2.monospacedDigit().bold())
                                .foregroundColor(.secondary)

                            Text(latest.isManual ? "手动" : "自动")
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color(UIColor.tertiarySystemFill))
                                .cornerRadius(4)

                            Text(latest.outcome.rawValue)
                                .font(.caption2.bold())
                                .foregroundColor(outcomeColor(for: latest.outcome))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(outcomeColor(for: latest.outcome).opacity(0.14))
                                .cornerRadius(5)

                            if latest.repeatCount > 1 {
                                Text("×\(latest.repeatCount)")
                                    .font(.caption2.monospacedDigit().weight(.medium))
                                    .foregroundColor(.secondary)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(Color(UIColor.tertiarySystemFill))
                                    .cornerRadius(4)
                            }

                            Spacer()

                            Text(Self.formatTime(latest.timestamp))
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.secondary)
                        }

                        if latest.outcome == .error, let errMsg = latest.errorMessage, !errMsg.isEmpty {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: "xmark.octagon.fill")
                                    .foregroundColor(.red)
                                    .font(.caption)
                                    .padding(.top, 2)
                                Text(errMsg)
                                    .font(.caption)
                                    .foregroundColor(.red)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                            }
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.red.opacity(0.10))
                            .cornerRadius(8)
                        } else {
                            Text(latest.contentSummary)
                                .font(.footnote.weight(.medium))
                                .lineLimit(2)
                                .frame(maxWidth: .infinity, alignment: .leading)

                            if let detail = latest.detail, !detail.isEmpty {
                                Text(detail)
                                    .font(.caption2.monospaced())
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(UIColor.secondarySystemBackground))
                    .cornerRadius(10)

                    let olderRecords = Array(monitor.livePullHistory.dropFirst().prefix(5))
                    if !olderRecords.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(olderRecords) { item in
                                HStack(alignment: .top, spacing: 6) {
                                    Text(Self.formatTime(item.timestamp))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundColor(.secondary)

                                    Text(item.repeatCount > 1 ? "\(item.outcome.rawValue)×\(item.repeatCount)" : item.outcome.rawValue)
                                        .font(.caption2.bold())
                                        .foregroundColor(outcomeColor(for: item.outcome))
                                        .frame(minWidth: 52, alignment: .leading)

                                    if item.outcome == .error, let err = item.errorMessage, !err.isEmpty {
                                        Text(err)
                                            .font(.caption2)
                                            .foregroundColor(.red)
                                            .lineLimit(2)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    } else {
                                        Text(item.contentSummary)
                                            .font(.caption2)
                                            .foregroundColor(.primary.opacity(0.85))
                                            .lineLimit(1)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                }
                            }
                        }
                        .padding(.top, 2)
                    }
                } else {
                    Text("等待下一次拉取…（前台实时更新，后台静默省电）")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .padding(.vertical, 4)
                }
            }
        }
    }

    private var indicatorColor: Color {
        if let latest = monitor.latestPullRecord {
            return outcomeColor(for: latest.outcome)
        }
        return (isConfigured && syncEnabled && autoPull) ? .blue : .gray
    }

    private var headerText: String {
        if monitor.isPullingNow {
            return "正在请求远端…"
        }
        if !isConfigured {
            return "未配置 WebDAV 地址"
        }
        if !syncEnabled || !autoPull {
            return "自动轮询已暂停（可点击手动拉取）"
        }
        return String(format: "每 %.1f 秒自动轮询", pollIntervalSeconds)
    }

    private func outcomeColor(for outcome: LivePullOutcome) -> Color {
        switch outcome {
        case .updated: return .green
        case .unchanged: return .blue
        case .empty: return .secondary
        case .skipped: return .orange
        case .error: return .red
        }
    }

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    private static func formatTime(_ ts: TimeInterval) -> String {
        timeFormatter.string(from: Date(timeIntervalSince1970: ts))
    }
}

private struct SectionCard<Content: View>: View {
    let title: String
    let icon: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .foregroundColor(.accentColor)
                Text(title)
                    .font(.headline)
            }
            content
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(UIColor.systemBackground))
        .cornerRadius(16)
        .shadow(color: Color.black.opacity(0.04), radius: 8, x: 0, y: 2)
    }
}

private struct StatPill: View {
    let title: String
    let value: String
    let icon: String
    let color: Color

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundColor(color)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                Text(value)
                    .font(.subheadline.bold().monospacedDigit())
            }
            Spacer()
        }
        .padding(10)
        .background(Color(UIColor.secondarySystemBackground))
        .cornerRadius(10)
    }
}

private struct ActionButton: View {
    let title: String
    let icon: String
    let tint: Color
    var isDisabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                Text(title)
                    .font(.subheadline.weight(.semibold))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 11)
            .background(tint.opacity(isDisabled ? 0.08 : 0.14))
            .foregroundColor(tint.opacity(isDisabled ? 0.55 : 1.0))
            .cornerRadius(10)
        }
        .disabled(isDisabled)
    }
}

private struct CoordinateSliderRow: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let unit: String
    var onCommit: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.subheadline)
                Spacer()
                HStack(spacing: 8) {
                    Button {
                        value = max(range.lowerBound, value - 1)
                        onCommit()
                    } label: {
                        Image(systemName: "minus.circle.fill")
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)

                    Text("\(Int(value)) \(unit)")
                        .font(.subheadline.monospacedDigit())
                        .frame(minWidth: 52, alignment: .center)

                    Button {
                        value = min(range.upperBound, value + 1)
                        onCommit()
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            Slider(
                value: $value,
                in: range,
                step: 1,
                onEditingChanged: { editing in
                    if !editing {
                        onCommit()
                    }
                }
            )
        }
    }
}
