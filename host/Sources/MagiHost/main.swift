import AppKit
import ApplicationServices

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var server: Server!
    private var pairWindow: NSWindow?
    private let config = IPhoneManager.shared.config

    func applicationDidFinishLaunching(_ note: Notification) {
        Log.info("MagiHost starting, port \(config.port)")
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "rectangle.on.rectangle.circle", accessibilityDescription: "MagiControl")
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        PowerManager.shared.keepSystemAwake(config.keepAwake)
        Permissions.request()

        server = Server(config: config)
        do { try server.start() } catch {
            Log.info("server failed: \(error)")
            alert("无法监听端口 \(config.port)：\(error.localizedDescription)")
        }
        RemoteLink.start(port: config.port)
        Hub.shared.add(MacTarget())
        WDABuild.killOrphans()
        IPhoneManager.shared.start()
        Hub.shared.onChange = { [weak self] in self?.refreshIcon() }

        if CommandLine.arguments.contains("--pair") || !UserDefaults.standard.bool(forKey: "pairedOnce") {
            UserDefaults.standard.set(true, forKey: "pairedOnce")
            showPairing()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        IPhoneManager.shared.shutdownAll()
    }

    private func refreshIcon() {
        let n = hubQueue.sync { Hub.shared.sessionCount }
        statusItem.button?.image = NSImage(systemSymbolName: n > 0 ? "rectangle.on.rectangle.circle.fill" : "rectangle.on.rectangle.circle",
                                           accessibilityDescription: "MagiControl")
    }

    // MARK: menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let (infos, clients) = hubQueue.sync { (Hub.shared.targetInfos(), Hub.shared.sessionCount) }
        menu.addItem(withTitle: "MagiControl · \(clients) 台手机已连接", action: nil, keyEquivalent: "")
        menu.addItem(.separator())
        for t in infos {
            let dot = t.status == "idle" ? "🟢" : t.status == "starting" ? "🟡" : t.status == "disabled" ? "⚪️" : "🔴"
            let item = NSMenuItem(title: "\(dot) \(t.name) — \(t.detail)", action: nil, keyEquivalent: "")
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let remote = RemoteLink.id == nil ? (RemoteLink.error == nil ? "🟡 远程访问：启动中" : "🔴 远程访问：失败")
            : RemoteLink.online ? "🌐 远程访问：已开启（任何网络都能连）" : "🟡 远程访问：正在连接中继…"
        menu.addItem(withTitle: remote, action: nil, keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "显示配对二维码…", action: #selector(showPairing), keyEquivalent: "p").target = self
        if !CGPreflightScreenCaptureAccess() || !AXIsProcessTrusted() {
            menu.addItem(withTitle: "授予屏幕录制 / 辅助功能权限…", action: #selector(grant), keyEquivalent: "").target = self
        }
        menu.addItem(withTitle: "打开日志", action: #selector(openLog), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出 MagiHost", action: #selector(quit), keyEquivalent: "q").target = self
    }

    @objc private func grant() {
        Permissions.request()
        if !CGPreflightScreenCaptureAccess() {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
        } else if !AXIsProcessTrusted() {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
        }
    }

    @objc private func openLog() { NSWorkspace.shared.open(Log.url) }
    @objc private func quit() { NSApp.terminate(nil) }

    static func pairingURL(_ c: HostConfig) -> String {
        var comps = URLComponents()
        comps.scheme = "magicontrol"
        comps.host = "pair"
        comps.queryItems = [
            URLQueryItem(name: "name", value: Host.current().localizedName ?? "Mac"),
            URLQueryItem(name: "a", value: NetInfo.addresses().joined(separator: ",")),
            URLQueryItem(name: "p", value: String(c.port)),
            URLQueryItem(name: "t", value: c.token),
        ] + (RemoteLink.id.map { [URLQueryItem(name: "n", value: $0)] } ?? [])
        return comps.string!
    }

    @objc func showPairing() {
        let url = Self.pairingURL(config)
        Log.info("pairing url: \(url)")
        let w = pairWindow ?? NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 470),
                                       styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "配对 MagiControl"
        w.isReleasedWhenClosed = false
        let v = NSStackView()
        v.orientation = .vertical
        v.alignment = .centerX
        v.spacing = 12
        v.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        let title = NSTextField(labelWithString: "用 iPhone 相机扫码")
        title.font = .boldSystemFont(ofSize: 17)
        let img = NSImageView(image: QR.image(url, size: 280) ?? NSImage())
        img.imageScaling = .scaleProportionallyUpOrDown
        img.widthAnchor.constraint(equalToConstant: 280).isActive = true
        img.heightAnchor.constraint(equalToConstant: 280).isActive = true
        let hint = NSTextField(wrappingLabelWithString: "扫码后会打开 MagiControl App 并自动添加这台 Mac。离开家里的网络也能远程连接。\n地址：\(NetInfo.addresses().joined(separator: "  "))")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        hint.alignment = .center
        let copy = NSButton(title: "复制配对链接", target: self, action: #selector(copyLink))
        [title, img, hint, copy].forEach { v.addArrangedSubview($0) }
        w.contentView = v
        w.center()
        pairWindow = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    @objc private func copyLink() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(Self.pairingURL(config), forType: .string)
    }

    private func alert(_ text: String) {
        let a = NSAlert()
        a.messageText = "MagiHost"
        a.informativeText = text
        a.runModal()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
