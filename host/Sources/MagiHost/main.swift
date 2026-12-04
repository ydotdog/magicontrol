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
        RemoteLink.start(port: config.port) { [weak self] in
            if let self, let w = self.pairWindow, w.isVisible { self.renderPairing(in: w) }
        }
        Hub.shared.add(MacTarget())
        WDABuild.killOrphans()
        IPhoneManager.shared.start()
        AndroidManager.shared.start()
        Hub.shared.onChange = { [weak self] in self?.refreshIcon() }

        if CommandLine.arguments.contains("--pair") || !UserDefaults.standard.bool(forKey: "pairedOnce") {
            UserDefaults.standard.set(true, forKey: "pairedOnce")
            showPairing()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        IPhoneManager.shared.shutdownAll()
        AndroidManager.shared.shutdownAll()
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
        menu.addItem(withTitle: AgentKey.isSet ? "Agent：更换 Claude API Key…" : "⚠️ 设置 Agent 的 API Key…",
                     action: #selector(setAgentKey), keyEquivalent: "").target = self
        let ai = NSMenuItem(title: "AI 接入", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        // One step: the app gets a pass of its own and its configuration is written for it.
        for (key, title) in [("claude-code", "Claude Code"), ("claude-desktop", "Claude 桌面版"), ("codex", "Codex"), ("cursor", "Cursor")] {
            let item = NSMenuItem(title: "一键接入 \(title)", action: #selector(connectApp(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = key
            sub.addItem(item)
        }
        // Conversations that run in the cloud go through the gateway that scripts/deploy-gateway.sh set up.
        if let gw = Self.gateway {
            let cloud = NSMenuItem(title: "云端对话（Claude 网页版 / ChatGPT）", action: nil, keyEquivalent: "")
            let more = NSMenu()
            let url = NSMenuItem(title: "复制连接器地址", action: #selector(copyText(_:)), keyEquivalent: "")
            url.target = self; url.representedObject = gw.url
            let pass = NSMenuItem(title: "复制登录口令", action: #selector(copyText(_:)), keyEquivalent: "")
            pass.target = self; pass.representedObject = gw.pass
            let how = NSMenuItem(title: "怎么用…", action: #selector(cloudHelp), keyEquivalent: "")
            how.target = self
            more.addItem(url); more.addItem(pass); more.addItem(.separator()); more.addItem(how)
            cloud.submenu = more
            sub.addItem(cloud)
        }
        sub.addItem(.separator())
        for g in Grants.all {
            let what = g.level == "view" ? "只能查看" : g.unlock ? "可操作，可解锁手机" : "可操作"
            let item = NSMenuItem(title: "\(g.name) — \(what)", action: nil, keyEquivalent: "")
            let more = NSMenu()
            let copy = NSMenuItem(title: "复制连接串", action: #selector(copyGrant(_:)), keyEquivalent: "")
            copy.target = self; copy.representedObject = g.id
            let drop = NSMenuItem(title: "撤销这个接入", action: #selector(revokeGrant(_:)), keyEquivalent: "")
            drop.target = self; drop.representedObject = g.id
            more.addItem(copy); more.addItem(drop)
            item.submenu = more
            sub.addItem(item)
        }
        if !sub.items.isEmpty { sub.addItem(.separator()) }
        sub.addItem(withTitle: "手动新建接入（连接串）…", action: #selector(newGrant), keyEquivalent: "").target = self
        ai.submenu = sub
        menu.addItem(ai)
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

    /// A menu bar app has no Edit menu, and without one ⌘V / ⌘C / ⌘A do nothing in text fields.
    private func installEditMenu() {
        guard NSApp.mainMenu == nil else { return }
        let edit = NSMenu(title: "编辑")
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let item = NSMenuItem()
        item.submenu = edit
        let main = NSMenu()
        main.addItem(NSMenuItem())
        main.addItem(item)
        NSApp.mainMenu = main
    }

    @objc private func setAgentKey() {
        installEditMenu()
        let alert = NSAlert()
        alert.messageText = "Agent 的 Claude API Key"
        alert.informativeText = "手机上交给 Agent 的任务由这台 Mac 调用 Claude 来执行。Key 只存在这台 Mac 的钥匙串里。留空并保存会删除已存的 Key。"
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = "sk-ant-…"
        alert.accessoryView = field
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")
        // Whatever is on the clipboard that looks like a key is filled in already.
        if let clip = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
           clip.hasPrefix("sk-ant-"), !clip.contains(" ") {
            field.stringValue = clip
            alert.informativeText += "\n\n已从剪贴板填入你刚复制的 Key，点保存即可。"
        }
        alert.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        AgentKey.save(field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: AI access

    /// Lets an AI in through magi-mcp: its own token and limits, revocable here at any time.
    @objc private func newGrant() {
        installEditMenu()
        let alert = NSAlert()
        alert.messageText = "新建 AI 接入"
        alert.informativeText = "给一个 AI（Claude、ChatGPT、Codex…）单独的通行证。它通过 magi-mcp 连进来，只能做这里允许的事，随时可以在菜单里撤销。"
        let name = NSTextField(frame: NSRect(x: 0, y: 62, width: 320, height: 24))
        name.placeholderString = "名字，例如：我的 Claude"
        let level = NSPopUpButton(frame: NSRect(x: 0, y: 30, width: 320, height: 26))
        level.addItems(withTitles: ["可以操作设备", "只能查看（设备列表和截图）"])
        let unlock = NSButton(checkboxWithTitle: "允许用保存在这台 Mac 上的密码解锁手机", target: nil, action: nil)
        unlock.frame = NSRect(x: 0, y: 2, width: 320, height: 22)
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 88))
        [name, level, unlock].forEach { box.addSubview($0) }
        alert.accessoryView = box
        alert.addButton(withTitle: "创建并复制连接串")
        alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = name
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let n = name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let g = Grants.create(name: n.isEmpty ? "AI" : n, level: level.indexOfSelectedItem == 1 ? "view" : "control",
                              unlock: unlock.state == .on)
        copy(grant: g)
    }

    /// The magi-mcp that ships inside this app; AI apps are pointed at it.
    private var helper: String? {
        let p = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/magi-mcp").path
        return FileManager.default.isExecutableFile(atPath: p) ? p : nil
    }

    @objc private func connectApp(_ item: NSMenuItem) {
        guard let app = item.representedObject as? String else { return }
        guard let helper else {
            say("这个 MagiHost 里没有带 magi-mcp", "请用 scripts/build-host.sh 重新构建安装。")
            return
        }
        // Off the main thread: the helper talks to this very process to get its pass.
        DispatchQueue.global().async {
            let r = Proc.run(helper, ["setup", app], timeout: 40, mergeErrors: true)
            let out = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
            DispatchQueue.main.async {
                if r.code == 0 {
                    self.say("接入完成", out + "\n\n它可以查看并操作这台 Mac 和连着的手机（不能解锁手机）。随时可以在「AI 接入」菜单里撤销。")
                } else {
                    self.say("没有接入成功", out.replacingOccurrences(of: "magi-mcp: ", with: ""))
                }
            }
        }
    }

    /// The cloud gateway of this Mac, if one was deployed: its connector address and sign-in passphrase.
    private static var gateway: (url: String, pass: String)? {
        guard let d = try? Data(contentsOf: HostConfig.dir.appendingPathComponent("gateway.json")),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let url = o["url"] as? String, let pass = o["passphrase"] as? String else { return nil }
        return (url, pass)
    }

    @objc private func copyText(_ item: NSMenuItem) {
        guard let text = item.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func cloudHelp() {
        say("在云端对话里使用", """
        1. 在这个菜单里点「复制连接器地址」。
        2. Claude：设置 › 连接器 › 添加自定义连接器，粘贴地址。
            ChatGPT：设置 › 应用与连接器 › 创建（需要先打开开发者模式），粘贴地址。
        3. 它会打开一个登录页，回到这个菜单点「复制登录口令」，粘贴进去。

        之后在手机或网页上的对话里就能让 AI 查看和操作这台 Mac 和连着的手机。        不想让它再用时，撤销「云端网关」这个接入即可。
        """)
    }

    private func say(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }

    private func copy(grant g: ClientGrant) {
        let link = Grants.link(g, port: config.port)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(link, forType: .string)
        let a = NSAlert()
        a.messageText = "连接串已复制"
        a.informativeText = "把它交给 magi-mcp（例如 magi-mcp --link '连接串'）。它等同于一把钥匙，不要发到公开的地方。"
            + (link.contains("n=") ? "" : "\n\n远程访问还没就绪，这个连接串目前只能在这台 Mac 上用；稍后再复制一次就能在别处用。")
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }

    @objc private func copyGrant(_ item: NSMenuItem) {
        guard let id = item.representedObject as? String, let g = Grants.find(id: id) else { return }
        copy(grant: g)
    }

    @objc private func revokeGrant(_ item: NSMenuItem) {
        guard let id = item.representedObject as? String, let g = Grants.find(id: id) else { return }
        let a = NSAlert()
        a.messageText = "撤销「\(g.name)」？"
        a.informativeText = "它会立刻断开，正在跑的任务会停止，之后再也连不上。"
        a.addButton(withTitle: "撤销")
        a.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return }
        Grants.revoke(id)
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
        let w = pairWindow ?? NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 470),
                                       styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "配对 MagiControl"
        w.isReleasedWhenClosed = false
        renderPairing(in: w)
        w.center()
        pairWindow = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    private func renderPairing(in w: NSWindow) {
        guard RemoteLink.id != nil else {
            let status = RemoteLink.error.map { "安全连接启动失败：\($0)" } ?? "正在准备安全配对二维码…"
            w.contentView = NSTextField(wrappingLabelWithString: status)
            return
        }
        let url = Self.pairingURL(config)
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
