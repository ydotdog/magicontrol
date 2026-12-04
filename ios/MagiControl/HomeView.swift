import SwiftUI

enum HomeTab: String, CaseIterable {
    case computers, phones
    var title: String { self == .computers ? "电脑" : "手机" }
    var icon: String { self == .computers ? "laptopcomputer" : "iphone" }
}

struct HomeView: View {
    @EnvironmentObject var store: AppStore
    @AppStorage("tab") private var tabRaw = HomeTab.computers.rawValue
    @State private var open: RemoteTarget?
    @State private var showHosts = false
    @State private var selfTapped = false
    @Environment(\.scenePhase) private var scenePhase

    private var tab: HomeTab { HomeTab(rawValue: tabRaw) ?? .computers }

    private var visible: [RemoteTarget] {
        let list = store.allTargets.filter { tab == .computers ? $0.info.isMac : !$0.info.isMac }
        // This phone goes last.
        return list.filter { !isSelf($0) } + list.filter { isSelf($0) }
    }

    /// Is this card the phone you're holding? Matched by LAN address (exact), else by model when
    /// only one phone of this model is listed.
    private func isSelf(_ t: RemoteTarget) -> Bool {
        guard !t.info.isMac else { return false }
        if let ip = t.info.lanIP, let mine = store.connection(for: t)?.peerIP {
            if ip == mine { return true }
        }
        guard let pt = t.info.productType, pt == DeviceIdentity.productType else { return false }
        return store.allTargets.filter { $0.info.productType == pt }.count == 1
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Color(red: 0.04, green: 0.04, blue: 0.05).ignoresSafeArea()
            ScrollView {
                VStack(spacing: 18) {
                    header
                    if store.hosts.isEmpty {
                        EmptyHostsView { showHosts = true }
                    } else {
                        connectionWarnings
                        grid
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 110)
            }
            .refreshable { store.reconnectAll() }
            tabBar
        }
        .preferredColorScheme(.dark)
        .fullScreenCover(item: $open) { t in
            if let c = store.connection(for: t) {
                ControlView(remote: t, connection: c)
            }
        }
        .sheet(isPresented: $showHosts) { HostsView().environmentObject(store) }
        .alert("这是你正在用的这台手机", isPresented: $selfTapped) {
            Button("好") {}
        } message: {
            Text("手机不能控制自己。它出现在列表里，是为了让别的手机（或另一台电脑上的 App）能控制它。不需要的话可以长按卡片暂停，省电。")
        }
        .onAppear(perform: subscribeThumbs)
        .onChange(of: store.allTargets.map(\.id)) { _, _ in subscribeThumbs() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { store.reconnectAll(); subscribeThumbs() }
        }
        .overlay(alignment: .top) {
            if let b = store.banner {
                Text(b).font(.subheadline.weight(.medium))
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.top, 8)
                    .task { try? await Task.sleep(nanoseconds: 2_500_000_000); store.banner = nil }
            }
        }
    }

    private func subscribeThumbs() {
        for t in store.allTargets where open?.id != t.id {
            store.connection(for: t)?.subscribe(t.info.id, mode: "thumb")
        }
    }

    // MARK: header

    private var header: some View {
        ZStack {
            HStack {
                CircleButton(system: "plus") { showHosts = true }
                Spacer()
                CircleButton(system: "gearshape") { showHosts = true }
            }
            VStack(spacing: -8) {
                ZStack {
                    Circle()
                        .fill(LinearGradient(colors: [Color(red: 0.62, green: 0.45, blue: 1), Color(red: 0.42, green: 0.27, blue: 0.95)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: 56, height: 56)
                        .shadow(color: .purple.opacity(0.5), radius: 14)
                    Image(systemName: "rectangle.on.rectangle.angled")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(.white)
                }
                Text("MagiControl")
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Color(white: 0.16), in: Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.08)))
            }
        }
        .padding(.top, 6)
    }

    @ViewBuilder private var connectionWarnings: some View {
        ForEach(store.hosts) { h in
            if let c = store.connections[h.id] {
                switch c.state {
                case .failed(let msg):
                    HStack(spacing: 10) {
                        Image(systemName: "wifi.exclamationmark").foregroundStyle(.orange)
                        Text(msg).font(.footnote).foregroundStyle(.white.opacity(0.75))
                        Spacer()
                        Button("重试") { c.connect() }.font(.footnote.weight(.semibold))
                    }
                    .padding(12)
                    .background(Color(white: 0.11), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                case .connecting where c.targets.isEmpty:
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在连接 \(h.name)…").font(.footnote).foregroundStyle(.secondary)
                        Spacer()
                    }.padding(.horizontal, 4)
                default: EmptyView()
                }
            }
        }
    }

    // MARK: grid

    private var grid: some View {
        let columns = tab == .computers
            ? [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]
            : [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]
        return Group {
            if visible.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: tab.icon).font(.system(size: 34)).foregroundStyle(.secondary)
                    Text(tab == .computers ? "还没有在线的电脑" : "还没有发现 iPhone")
                        .font(.subheadline).foregroundStyle(.secondary)
                    if tab == .phones {
                        Text("把 iPhone 和 Mac 配对（Xcode 里连过一次即可），并打开开发者模式。")
                            .font(.footnote).foregroundStyle(.tertiary).multilineTextAlignment(.center)
                    }
                }
                .padding(.top, 60)
            } else {
                LazyVGrid(columns: columns, spacing: 16) {
                    ForEach(visible) { t in
                        Button { if isSelf(t) { selfTapped = true } else { open = t } } label: {
                            let up = store.connection(for: t)?.state == .connected
                            if t.info.isMac {
                                MacCard(target: t, image: store.connection(for: t)?.thumbs[t.info.id], linkUp: up)
                            } else {
                                PhoneCard(target: t, image: store.connection(for: t)?.thumbs[t.info.id], isSelf: isSelf(t), linkUp: up)
                            }
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            if !t.info.isMac, store.connection(for: t)?.state == .connected {
                                if t.info.status == "disabled" {
                                    Button("启动", systemImage: "play") { store.connection(for: t)?.control(t.info.id, "start") }
                                } else {
                                    Button("重启 WDA", systemImage: "arrow.clockwise") {
                                        store.connection(for: t)?.control(t.info.id, "restart")
                                        store.banner = "正在重启 \(t.info.name) 的 WDA…"
                                    }
                                    Button("暂停", systemImage: "pause") { store.connection(for: t)?.control(t.info.id, "stop") }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: tab bar

    private var tabBar: some View {
        HStack(spacing: 4) {
            ForEach(HomeTab.allCases, id: \.rawValue) { t in
                Button {
                    withAnimation(.spring(duration: 0.3)) { tabRaw = t.rawValue }
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: t.icon).font(.system(size: 18, weight: .semibold))
                        Text(t.title).font(.system(size: 11, weight: .semibold))
                    }
                    .frame(width: 76, height: 50)
                    .foregroundStyle(tab == t ? Color(red: 0.75, green: 0.62, blue: 1) : .white.opacity(0.75))
                    .background {
                        if tab == t { Capsule().fill(Color(red: 0.45, green: 0.32, blue: 0.95).opacity(0.28)) }
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(6)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.1)))
        .shadow(color: .black.opacity(0.5), radius: 20, y: 8)
        .padding(.bottom, 6)
    }
}

// MARK: - Cards

struct StatusPill: View {
    let info: TargetInfo
    /// Is the Mac this device hangs off connected? If not, nothing the host said earlier still holds.
    var linkUp = true
    var body: some View {
        HStack(spacing: 5) {
            switch linkUp ? info.status : "nolink" {
            case "nolink":
                Image(systemName: "wifi.slash").font(.system(size: 10))
                Text("未连接")
            case "idle":
                Circle().fill(Color.green).frame(width: 7, height: 7)
                Text("空闲")
            case "starting":
                ProgressView().controlSize(.mini).tint(.white)
                Text("启动中")
            case "disabled":
                Image(systemName: "pause.fill").font(.system(size: 9))
                Text("已暂停")
            case "offline":
                Image(systemName: "moon.zzz.fill").font(.system(size: 10))
                Text("离线")
            default:
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10)).foregroundStyle(.yellow)
                Text("需处理")
            }
        }
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(.white)
        .padding(.horizontal, 9).padding(.vertical, 5)
        .background(Color.black.opacity(0.6), in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.12)))
    }
}

struct Thumb: View {
    let image: UIImage?
    let aspect: CGFloat
    let dim: Bool
    var body: some View {
        Color(white: 0.07)
            .aspectRatio(aspect, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().aspectRatio(contentMode: .fill)
                        .opacity(dim ? 0.35 : 1)
                }
            }
            .clipped()
    }
}

struct MacCard: View {
    let target: RemoteTarget
    let image: UIImage?
    var linkUp = true
    private var ok: Bool { linkUp && target.info.status == "idle" }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            VStack(spacing: 0) {
                HStack(spacing: 4) {
                    ForEach(0..<3) { _ in Circle().fill(Color.white.opacity(0.25)).frame(width: 6, height: 6) }
                    Spacer()
                    Text(target.info.name).font(.system(size: 11, weight: .semibold)).lineLimit(1)
                        .foregroundStyle(.white.opacity(0.85))
                    Spacer()
                    Color.clear.frame(width: 26, height: 1)
                }
                .padding(.horizontal, 8).frame(height: 22)
                .background(Color(white: 0.15))
                Thumb(image: image, aspect: target.info.aspect, dim: !ok)
                    .overlay {
                        if !ok || image == nil { StatusPill(info: target.info, linkUp: linkUp) }
                    }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.white.opacity(0.08)))
            HStack(spacing: 4) {
                Image(systemName: "desktopcomputer").font(.system(size: 10))
                Text(!linkUp ? "未连接到这台 Mac" : target.info.status == "idle" ? target.info.model : target.info.detail).lineLimit(1)
            }
            .font(.system(size: 11))
            .foregroundStyle(.white.opacity(0.55))
            .padding(.leading, 2)
        }
    }
}

struct PhoneCard: View {
    let target: RemoteTarget
    let image: UIImage?
    var isSelf = false
    var linkUp = true
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Thumb(image: image, aspect: target.info.aspect, dim: !linkUp || target.info.status != "idle")
                .overlay(alignment: .bottom) {
                    StatusPill(info: target.info, linkUp: linkUp).padding(.bottom, 8)
                }
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.white.opacity(0.1)))
                .overlay(alignment: .topLeading) {
                    if isSelf {
                        Text("本机")
                            .font(.system(size: 10, weight: .bold))
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(Color(red: 0.45, green: 0.32, blue: 0.95), in: Capsule())
                            .padding(7)
                    }
                }
                .opacity(isSelf ? 0.55 : 1)
            Text(target.info.name).font(.system(size: 12, weight: .semibold)).lineLimit(1)
            Text(isSelf ? "本机 · 不能控制自己" : "真机 · \(target.hostName)").font(.system(size: 10)).foregroundStyle(.white.opacity(0.5)).lineLimit(1)
        }
    }
}

struct EmptyHostsView: View {
    var add: () -> Void
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "qrcode.viewfinder").font(.system(size: 44)).foregroundStyle(.purple)
                .padding(.top, 50)
            Text("配对你的 Mac").font(.title3.weight(.semibold))
            Text("1. 在 Mac 上打开 MagiHost（菜单栏图标）\n2. 选择“显示配对二维码”\n3. 用 iPhone 相机扫码")
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.leading)
            Button("手动添加 / 粘贴配对链接", action: add)
                .buttonStyle(.borderedProminent).tint(.purple)
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Hosts

struct HostsView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var link = ""
    @State private var name = ""
    @State private var address = ""
    @State private var port = "7788"
    @State private var token = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("已配对的 Mac") {
                    if store.hosts.isEmpty { Text("暂无").foregroundStyle(.secondary) }
                    ForEach(store.hosts) { h in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(h.name).font(.body.weight(.medium))
                                Spacer()
                                stateLabel(store.connections[h.id]?.state)
                            }
                            Text(h.addresses.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                            if h.nodeId != nil {
                                Label(store.connections[h.id]?.route ?? "支持远程连接（任何网络）", systemImage: "globe")
                                    .font(.caption).foregroundStyle(.green)
                            }
                        }
                        .swipeActions { Button("删除", role: .destructive) { store.remove(h.id) } }
                    }
                }
                Section {
                    TextField("magicontrol://pair?…", text: $link)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("粘贴并添加") {
                        if let s = UIPasteboard.general.string { link = s }
                        if let u = URL(string: link.trimmingCharacters(in: .whitespacesAndNewlines)) { store.handle(url: u); dismiss() }
                    }
                } header: { Text("用配对链接添加") } footer: {
                    Text("在 Mac 的 MagiHost 菜单里选“显示配对二维码”，用相机扫码最方便；也可以点“复制配对链接”，通过通用剪贴板粘贴到这里。")
                }
                Section("手动添加") {
                    TextField("名称", text: $name)
                    TextField("地址（IP 或 xxx.local，多个用逗号）", text: $address)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    TextField("端口", text: $port).keyboardType(.numberPad)
                    TextField("配对码 token", text: $token).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("添加") {
                        let addrs = address.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                        store.add(SavedHost(id: UUID(), name: name.isEmpty ? "Mac" : name, addresses: addrs,
                                            port: Int(port) ?? 7788, token: token, lastGoodAddress: nil, nodeId: nil))
                        dismiss()
                    }.disabled(address.isEmpty || token.isEmpty)
                }
            }
            .navigationTitle("设备主机")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
        .preferredColorScheme(.dark)
    }

    @ViewBuilder private func stateLabel(_ s: HostConnection.State?) -> some View {
        switch s {
        case .connected: Label("已连接", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .connecting: Label("连接中", systemImage: "ellipsis").foregroundStyle(.secondary)
        case .failed: Label("未连接", systemImage: "xmark.circle").foregroundStyle(.orange)
        default: EmptyView()
        }
    }
}
