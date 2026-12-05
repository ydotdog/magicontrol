import SwiftUI
import Photos

struct ControlView: View {
    let remote: RemoteTarget
    @ObservedObject var connection: HostConnection
    @Environment(\.dismiss) private var dismiss
    @StateObject private var controller = RemoteController()
    @AppStorage("quality") private var qualityRaw = StreamQuality.balanced.rawValue
    @State private var showPassword = false
    @State private var showUnlock = false
    @State private var toast: String?
    @State private var shooting = false
    /// "Retry" was tapped and the host has not reported anything new yet.
    @State private var retrying = false
    /// Connected and ready, but the picture has not arrived for a while.
    @State private var pictureLate = false
    @State private var showHint = false

    private var info: TargetInfo {
        connection.targets.first { $0.id == remote.info.id } ?? remote.info
    }
    private var linkUp: Bool { connection.state == .connected }
    /// The only state in which what is on screen is the device as it is right now.
    private var live: Bool { linkUp && info.status == "idle" && controller.hasFrame }

    private var dotColor: Color {
        if live { return .green }
        if !linkUp { return .red }
        switch info.status {
        case "idle", "starting": return .orange
        case "disabled": return .gray
        default: return .red
        }
    }
    private var stateText: String {
        if !linkUp { return "未连接到 Mac" }
        switch info.status {
        case "idle": return "等待画面"
        case "starting": return "启动中"
        case "disabled": return "已暂停"
        case "offline": return "离线"
        default: return "需处理"
        }
    }
    /// Changes whenever a new wait for the picture begins.
    private var waitingForPicture: Bool { linkUp && info.status == "idle" && !controller.hasFrame }
    private var quality: StreamQuality { StreamQuality(rawValue: qualityRaw) ?? .balanced }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            RemoteScreenView(target: info, connection: connection, controller: controller)
                .ignoresSafeArea()
                .opacity(live ? 1 : 0.35)
                .allowsHitTesting(live)

            if !live {
                statusOverlay
            }

            VStack {
                topBar
                Spacer()
                if let toast {
                    Text(toast)
                        .font(.system(size: 13, weight: .medium))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .glass(in: Capsule())
                        .foregroundStyle(.white)
                        .transition(.opacity)
                        .padding(.bottom, 6)
                }
                bottomBar
            }
            .padding(.horizontal, 12)
            .padding(.bottom, controller.keyboardShown ? 4 : 8)
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .onAppear { connection.subscribe(info.id, mode: "live", quality: quality) }
        .onDisappear { connection.subscribe(info.id, mode: "thumb") }
        .onChange(of: info.status) { _, s in
            // Device restarted / dropped: whatever is on screen is now stale until a new frame arrives.
            if s != "idle" { controller.hasFrame = false }
            retrying = false
        }
        .onChange(of: info.detail) { _, _ in retrying = false }
        .onChange(of: linkUp) { _, up in
            // Lost the Mac: the picture is frozen from here on, never show it as live.
            if !up { controller.hasFrame = false; retrying = false }
        }
        .task(id: waitingForPicture) {
            pictureLate = false
            guard waitingForPicture else { return }
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            // Ask again once; if it still does not come, offer a way out instead of spinning forever.
            connection.subscribe(info.id, mode: "live", quality: quality)
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            pictureLate = true
        }
        .alert("Wi-Fi 直连被拦住了", isPresented: $showHint) {
            Button("好") {}
        } message: {
            Text(info.hint ?? "")
        }
        .onChange(of: qualityRaw) { _, _ in connection.subscribe(info.id, mode: "live", quality: quality) }
        .sheet(isPresented: $showUnlock) {
            UnlockSheet(target: info, send: { code, remember in
                connection.input(info.id, ["k": "unlockCode", "s": code, "remember": remember])
                showToast("正在解锁…")
            }, forget: {
                connection.input(info.id, ["k": "forgetCode"])
            })
            .presentationDetents([.medium])
        }
        .sheet(isPresented: $showPassword) {
            PasswordSheet { text, pressReturn in
                connection.input(info.id, ["k": "text", "s": text])
                if pressReturn { connection.input(info.id, ["k": "key", "key": "return", "mods": [String]()]) }
            }
            .presentationDetents([.medium])
        }
    }

    // MARK: bars

    private var topBar: some View {
        HStack(spacing: 10) {
            CircleButton(system: "chevron.down") { dismiss() }
            VStack(alignment: .leading, spacing: 1) {
                Text(info.name).font(.system(size: 15, weight: .semibold))
                HStack(spacing: 6) {
                    Circle().fill(dotColor).frame(width: 6, height: 6)
                    if live {
                        Text("\(controller.fps) fps")
                        if let route = connection.route { Text(route) }
                        if let rtt = connection.rttMs { Text("网络 \(rtt) ms") }
                        Text(quality.label)
                    } else {
                        Text(stateText)
                        if linkUp, let route = connection.route { Text(route) }
                    }
                }
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(.white.opacity(0.6))
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .glass(in: Capsule())
            if live, info.hint != nil {
                Button { showHint = true } label: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 14)).foregroundStyle(.yellow)
                        .frame(width: 34, height: 34)
                        .glass(in: Circle(), interactive: true)
                }
            }
            Spacer()
            Menu {
                Picker("画质", selection: $qualityRaw) {
                    ForEach(StreamQuality.allCases, id: \.rawValue) { q in Text(q.label).tag(q.rawValue) }
                }
                if info.isMac {
                    Toggle("触控板模式", isOn: $controller.trackpadMode)
                }
                Button("还原缩放", systemImage: "arrow.down.right.and.arrow.up.left") { controller.resetZoom() }
                if !info.isMac {
                    Button(info.restartLabel, systemImage: "arrow.clockwise") { restart() }.disabled(!linkUp)
                    Button("暂停这台设备", systemImage: "pause.circle") { connection.control(info.id, "stop"); dismiss() }.disabled(!linkUp)
                }
            } label: {
                CircleButtonLabel(system: "ellipsis")
            }
        }
        .foregroundStyle(.white)
    }

    private var bottomBar: some View {
        HStack(spacing: 4) {
            BarButton(system: controller.keyboardShown ? "keyboard.chevron.compact.down" : "keyboard") { controller.toggleKeyboard() }
            BarButton(system: "key.fill") { showPassword = true }
            BarButton(system: shooting ? "hourglass" : "camera.viewfinder") { takeScreenshot() }
            Divider().frame(height: 22).overlay(Color.white.opacity(0.2)).padding(.horizontal, 4)
            if info.isMac {
                macButtons
            } else if info.isAndroid {
                androidButtons
            } else {
                phoneButtons
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .glass(in: Capsule())
        .foregroundStyle(.white)
    }

    private func showToast(_ s: String) {
        withAnimation { toast = s }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { withAnimation { if toast == s { toast = nil } } }
    }

    /// One tap is enough: the host keeps trying on its own, tapping again changes nothing.
    private func restart() {
        guard linkUp, !retrying else { return }
        retrying = true
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        connection.control(info.id, "restart")
        if live { showToast(info.isAndroid ? "正在重新连接…" : "正在重启 WDA…") }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { retrying = false }
    }

    /// Full-resolution screenshot of the remote screen, saved to this phone's Photos.
    private func takeScreenshot() {
        guard live else { showToast("还没有连上，无法截屏"); return }
        guard !shooting else { return }
        shooting = true
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        connection.screenshot(info.id) { data, err in
            shooting = false
            guard let data, let img = UIImage(data: data) else { showToast(err ?? "截屏失败"); return }
            PhotoSaver.save(img) { ok in showToast(ok ? "截图已保存到相册" : "没有相册权限，无法保存") }
        }
    }

    private func key(_ k: String, _ mods: [String] = []) {
        // Keys go nowhere unless the device is ready; say so instead of silently dropping them.
        guard linkUp, info.status == "idle" else { showToast(linkUp ? "设备还没准备好" : "还没有连上 Mac"); return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        connection.input(info.id, ["k": "key", "key": k, "mods": mods])
    }

    @ViewBuilder private var macButtons: some View {
        BarButton(system: "magnifyingglass") { key("space", ["cmd"]) }
        BarButton(system: "square.grid.3x1.below.line.grid.1x2") { key("up", ["ctrl"]) }
        BarButton(system: "arrow.left.arrow.right.square") { key("tab", ["cmd"]) }
        Menu {
            Section("编辑") {
                Button("复制 ⌘C") { key("c", ["cmd"]) }
                Button("粘贴 ⌘V") { key("v", ["cmd"]) }
                Button("剪切 ⌘X") { key("x", ["cmd"]) }
                Button("全选 ⌘A") { key("a", ["cmd"]) }
                Button("撤销 ⌘Z") { key("z", ["cmd"]) }
            }
            Section("窗口") {
                Button("新标签 ⌘T") { key("t", ["cmd"]) }
                Button("关闭窗口 ⌘W") { key("w", ["cmd"]) }
                Button("退出 App ⌘Q") { key("q", ["cmd"]) }
                Button("全屏 ⌃⌘F") { key("f", ["ctrl", "cmd"]) }
                Button("显示桌面 F11") { key("f11") }
            }
            Section("系统") {
                Button("ESC") { key("esc") }
                Button("音量 +") { key("volup") }
                Button("音量 −") { key("voldown") }
                Button("锁定屏幕 ⌃⌘Q") { key("q", ["ctrl", "cmd"]) }
            }
        } label: {
            Image(systemName: "command").font(.system(size: 17, weight: .medium)).frame(width: 40, height: 36)
        }
    }

    @ViewBuilder private var phoneButtons: some View {
        BarButton(system: "circle.circle") { key("home") }
        BarButton(system: "square.stack") { key("appswitcher") }
        BarButton(system: "lock.open") { showUnlock = true }
        Menu {
            Button("控制中心", systemImage: "switch.2") { key("controlcenter") }
            Button("通知中心", systemImage: "bell") { key("notifications") }
            Button("音量 +", systemImage: "speaker.plus") { key("volup") }
            Button("音量 −", systemImage: "speaker.minus") { key("voldown") }
            Button("锁屏", systemImage: "lock") { key("lock") }
            Button("点亮屏幕", systemImage: "sun.max") { key("unlock") }
        } label: {
            Image(systemName: "ellipsis.circle").font(.system(size: 17, weight: .medium)).frame(width: 40, height: 36)
        }
    }

    /// Fold / unfold a foldable: the picture (and this view) takes the other screen's shape.
    private func setFold(_ action: String) {
        guard linkUp, info.status == "idle" else { showToast(linkUp ? "设备还没准备好" : "还没有连上 Mac"); return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        controller.resetZoom()
        connection.control(info.id, action)
        showToast(action == "fold" ? "切到外屏（折叠）" : action == "unfold" ? "切到内屏（展开）" : "跟随手机实际的开合")
    }

    @ViewBuilder private var androidButtons: some View {
        BarButton(system: "arrowtriangle.backward", width: 36) { key("back") }
        BarButton(system: "circle.circle", width: 36) { key("home") }
        BarButton(system: "square.stack", width: 36) { key("appswitcher") }
        if let fold = info.fold {
            // Shows what a tap switches to.
            BarButton(system: fold == "folded" ? "book" : "book.closed", width: 36) { setFold(fold == "folded" ? "unfold" : "fold") }
        } else {
            BarButton(system: "lock.open", width: 36) { showUnlock = true }
        }
        Menu {
            if info.fold != nil {
                Section("折叠屏") {
                    Button("展开（内屏）", systemImage: "book") { setFold("unfold") }
                    Button("折叠（外屏）", systemImage: "book.closed") { setFold("fold") }
                    if info.foldForced == true {
                        Button("跟随手机实际的开合", systemImage: "arrow.uturn.backward") { setFold("foldauto") }
                    }
                }
            }
            Button("解锁…", systemImage: "lock.open") { showUnlock = true }
            Button("快捷设置", systemImage: "switch.2") { key("controlcenter") }
            Button("通知", systemImage: "bell") { key("notifications") }
            Button("音量 +", systemImage: "speaker.plus") { key("volup") }
            Button("音量 −", systemImage: "speaker.minus") { key("voldown") }
            Button("锁屏", systemImage: "lock") { key("lock") }
            Button("点亮屏幕", systemImage: "sun.max") { key("unlock") }
        } label: {
            Image(systemName: "ellipsis.circle").font(.system(size: 17, weight: .medium)).frame(width: 36, height: 36)
        }
    }

    // MARK: overlay

    @ViewBuilder private var statusOverlay: some View {
        VStack(spacing: 12) {
            if !linkUp {
                ProgressView().tint(.white)
                Text("与 Mac 的连接断开了").font(.headline)
                Text("正在自动重连，画面恢复前这里显示的是旧画面。")
                    .font(.footnote).foregroundStyle(.white.opacity(0.7)).multilineTextAlignment(.center)
                Button("立即重连") { connection.connect() }
                    .buttonStyle(.bordered)
            } else if retrying {
                ProgressView().tint(.white)
                Text("正在重试…").font(.subheadline)
            } else { switch info.status {
            case "idle":
                ProgressView().tint(.white)
                Text(pictureLate ? "画面还没有传过来" : "正在接收画面…").font(.subheadline)
                if pictureLate && !info.isMac {
                    Button(info.restartLabel) { restart() }.buttonStyle(.bordered)
                }
            case "starting":
                ProgressView().tint(.white)
                Text(info.detail).font(.subheadline).multilineTextAlignment(.center)
            case "disabled":
                Image(systemName: "pause.circle").font(.system(size: 34))
                Text("这台设备已暂停").font(.headline)
                // Says why when the host paused it on its own (automation ended on the phone).
                if info.detail.contains("自动化") {
                    Text(info.detail).font(.subheadline).multilineTextAlignment(.center)
                }
                Button("启动") { connection.control(info.id, "start") }
                    .buttonStyle(.borderedProminent).tint(.purple)
            default:
                Image(systemName: info.status == "offline" ? "moon.zzz" : "exclamationmark.triangle").font(.system(size: 30))
                Text(info.detail).font(.subheadline).multilineTextAlignment(.center)
                if info.isMac {
                    Button("在 Mac 上请求权限") { connection.control(info.id, "requestPermissions") }
                        .buttonStyle(.bordered)
                } else {
                    Button("重试") { restart() }
                        .buttonStyle(.borderedProminent).tint(.purple)
                    Text("主机也会自动重试，不需要反复点。")
                        .font(.caption).foregroundStyle(.white.opacity(0.6))
                }
            } }
        }
        .foregroundStyle(.white)
        .padding(24)
        .frame(maxWidth: 300)
        .glass(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}


enum PhotoSaver {
    static func save(_ img: UIImage, done: @escaping (Bool) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else { DispatchQueue.main.async { done(false) }; return }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAsset(from: img)
            }) { ok, _ in DispatchQueue.main.async { done(ok) } }
        }
    }
}

struct BarButton: View {
    let system: String
    var width: CGFloat = 40
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: system).font(.system(size: 17, weight: .medium)).frame(width: width, height: 36)
        }
    }
}

struct CircleButtonLabel: View {
    let system: String
    var body: some View {
        Image(systemName: system)
            .font(.system(size: 16, weight: .semibold))
            .frame(width: 40, height: 40)
            .glass(in: Circle(), interactive: true)
    }
}

struct CircleButton: View {
    let system: String
    let action: () -> Void
    var body: some View {
        Button(action: action) { CircleButtonLabel(system: system) }.foregroundStyle(.white)
    }
}

/// Fill passwords from Apple Passwords / 1Password locally, then type them on the remote device.
struct PasswordSheet: View {
    var send: (String, Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var username = ""
    @State private var password = ""
    @State private var pressReturn = false
    @FocusState private var focus: Field?
    enum Field { case user, pass }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("账号", text: $username)
                        .textContentType(.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focus, equals: .user)
                    SecureField("密码", text: $password)
                        .textContentType(.password)
                        .focused($focus, equals: .pass)
                } footer: {
                    Text("点输入框，键盘上方会出现“密码”自动填充（支持 Apple 密码 和 1Password）。先在远端点中对应的输入框，再点下面的按钮发送。密码不会被保存。")
                }
                Section {
                    Toggle("发送后按回车", isOn: $pressReturn)
                    Button("发送账号") { send(username, false) }.disabled(username.isEmpty)
                    Button("发送密码") {
                        send(password, pressReturn)
                        password = ""; username = ""
                        dismiss()
                    }.disabled(password.isEmpty)
                }
            }
            .navigationTitle("填充密码")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
            .onAppear { focus = .user }
            .onDisappear { password = ""; username = "" }
        }
        .preferredColorScheme(.dark)
    }
}
