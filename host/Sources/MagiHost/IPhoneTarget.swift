import Foundation

struct DeviceRecord: Equatable {
    var udid: String
    var name: String
    var model: String
    var transport: String   // wired | localNetwork
    var reachable: Bool
    var tunnelIP: String? = nil   // CoreDevice tunnel address (IPv6), reachable wired or wireless
    var productType: String? = nil

    /// Equality ignoring the tunnel address (which churns as tunnels come and go).
    func sameDevice(_ o: DeviceRecord) -> Bool {
        udid == o.udid && name == o.name && model == o.model && transport == o.transport && reachable == o.reachable
    }
}

func hostURL(_ host: String, _ port: Int) -> URL {
    URL(string: host.contains(":") ? "http://[\(host)]:\(port)" : "http://\(host):\(port)")!
}

/// An iPhone/iPad driven through WebDriverAgent, launched by `xcodebuild test-without-building`.
final class IPhoneTarget: Target {
    let id: String
    var record: DeviceRecord
    private let index: Int
    private var status = "starting"
    private var detail = "正在启动 WDA…"
    private var size = CGSize(width: 390, height: 844)

    private var runner: Process?
    private var proxy: Process?
    private var wda: WDAClient?
    private var mjpegBase: URL?
    private var reader: MJPEGReader?
    private var demand: StreamDemand = .none
    private var quality: StreamQuality = .balanced
    private var retryDelay: TimeInterval = 5
    private var stopped = false
    private var launching = false
    private var sizeTimer: DispatchSourceTimer?
    private struct PendingInput { let kind: String; let at: Date; let work: (WDAClient) async throws -> Void }
    private var inputQueue: [PendingInput] = []
    private var inputBusy = false
    private var lastFrameAt = Date.distantPast
    private var healthFailures = 0
    /// True once a WDA session is up. Gates streaming (the status string is updated asynchronously,
    /// so checking it right after connecting raced and left the stream off after every restart).
    private var sessionReady = false
    /// Auto-unlock bookkeeping. A wrong saved code must never be retried in a loop (iOS disables
    /// the phone after repeated failures), so one failed attempt turns auto-unlock off until a new
    /// code is entered.
    private var autoUnlockAt = Date.distantPast
    private var autoUnlockBroken = false

    var enabled: Bool

    init(record: DeviceRecord, index: Int, enabled: Bool) {
        self.id = "ios-" + record.udid
        self.record = record
        self.index = index
        self.enabled = enabled
        if !enabled { status = "disabled"; detail = "已暂停（点开可启动）" }
    }

    var info: TargetInfo {
        TargetInfo(id: id, kind: "iphone", name: record.name, model: record.model,
                   status: status, detail: detail, width: size.width, height: size.height,
                   connection: record.transport == "wired" ? "wired" : "wifi",
                   productType: record.productType, lanIP: WDABuild.lastKnownIP[record.udid])
    }

    private func set(_ s: String, _ d: String) {
        hubQueue.async {
            guard self.status != s || self.detail != d else { return }
            self.status = s; self.detail = d
            Log.info("[\(self.record.name)] \(s): \(d)")
            Hub.shared.targetChanged()
        }
    }

    func update(record r: DeviceRecord) {
        let becameReachable = r.reachable && !record.reachable
        let transportChanged = r.transport != record.transport
        record = r
        if transportChanged && enabled && wda != nil {
            Log.info("[\(r.name)] transport -> \(r.transport), re-probing endpoint")
            Task {
                if let url = await self.probeExisting() {
                    hubQueue.async { if self.wda?.base != url { self.teardownStream(); self.connect(url) } }
                }
            }
        }
        if !r.reachable && wda == nil && runner == nil && enabled {
            set("offline", "Mac 连不上这台 iPhone：请点亮并解锁它。插着线的话，在 iPhone 上点“允许/信任”这台电脑")
        }
        if becameReachable && enabled && runner == nil { launch() }
        Hub.shared.targetChanged()
    }

    // MARK: lifecycle

    func launch() {
        guard enabled, !launching, runner == nil else { return }
        guard record.reachable else { set("offline", "Mac 连不上这台 iPhone：请点亮并解锁它。插着线的话，在 iPhone 上点“允许/信任”这台电脑"); return }
        guard let xctestrun = WDABuild.findXctestrun() else {
            set("error", "未找到 WDA 构建，请运行 scripts/build-wda.sh")
            return
        }
        launching = true
        stopped = false
        set("starting", "正在启动 WDA…")

        // If WDA is already running on the phone (e.g. left over), reuse it.
        Task {
            if let url = await self.probeExisting() {
                hubQueue.async { self.launching = false; self.connect(url) }
                return
            }
            hubQueue.async { self.spawnRunner(xctestrun) }
        }
    }

    private var portBase: Int { 18200 + index * 10 }

    private func currentTunnelIP() -> String? {
        IPhoneManager.listDevices().first { $0.udid == record.udid }?.tunnelIP
    }

    private func probeExisting() async -> URL? {
        if let ip = WDABuild.lastKnownIP[record.udid] {
            let url = hostURL(ip, 8100)
            if await WDAClient(base: url).status() { return url }
        }
        if let t = currentTunnelIP() {
            let url = hostURL(t, 8100)
            if await WDAClient(base: url).status() { return url }
        }
        if record.transport == "wired" {
            startProxy()
            let url = URL(string: "http://127.0.0.1:\(portBase)")!
            for _ in 0..<3 {
                if await WDAClient(base: url).status() { return url }
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
        if let ip = WDABuild.lastKnownIP[record.udid] {
            let url = hostURL(ip, 8100)
            if await WDAClient(base: url).status() { return url }
        }
        return nil
    }

    private func startProxy() {
        guard proxy == nil, let iproxy = Proc.which("iproxy") else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: iproxy)
        p.arguments = ["\(portBase):8100", "\(portBase + 1):9100", "-u", record.udid]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        proxy = p
    }

    private func spawnRunner(_ xctestrun: String) {
        guard runner == nil, enabled, !stopped else { launching = false; return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xcodebuild")
        p.arguments = ["test-without-building", "-xctestrun", xctestrun,
                       "-destination", "id=\(record.udid)", "-destination-timeout", "60"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        var lineBuf = ""
        let logURL = HostConfig.dir.appendingPathComponent("wda-\(record.udid).log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let logHandle = try? FileHandle(forWritingTo: logURL)
        pipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            guard !data.isEmpty else { h.readabilityHandler = nil; return }
            logHandle?.write(data)
            lineBuf += String(decoding: data, as: UTF8.self)
            while let nl = lineBuf.firstIndex(of: "\n") {
                let line = String(lineBuf[..<nl])
                lineBuf = String(lineBuf[lineBuf.index(after: nl)...])
                self?.runnerOutput(line)
            }
            // The ServerURL line may arrive without a trailing newline for a long time.
            if lineBuf.contains("<-ServerURLHere") {
                self?.runnerOutput(lineBuf)
                lineBuf = ""
            }
        }
        p.terminationHandler = { [weak self] proc in
            try? logHandle?.close()
            hubQueue.async {
                // Ignore exits of runners we've already replaced/shut down.
                guard let self, self.runner === proc else { return }
                self.runnerExited(code: proc.terminationStatus)
            }
        }
        do {
            try p.run()
            runner = p
            Log.info("[\(record.name)] xcodebuild started pid=\(p.processIdentifier)")
        } catch {
            launching = false
            set("error", "无法启动 xcodebuild：\(error.localizedDescription)")
        }
    }

    private var runnerHint: String?

    private func runnerOutput(_ line: String) {
        if let r = line.range(of: "ServerURLHere->"), let e = line.range(of: "<-ServerURLHere") {
            let urlString = String(line[r.upperBound..<e.lowerBound])
            Log.info("[\(record.name)] WDA at \(urlString)")
            hubQueue.async {
                self.launching = false
                Task { await self.pickEndpoint(urlString) }
            }
        } else if line.contains("Developer Mode") || line.contains("developer mode") {
            set("error", "请在 iPhone 上开启开发者模式")
        } else if line.contains("Unlock") && line.contains("to Continue") || line.contains("is locked") {
            set("starting", "请解锁这台 iPhone 以启动 WDA")
        } else if line.contains("not trusted") || line.contains("Untrusted Developer") {
            set("error", "请在 iPhone 设置 > 通用 > VPN与设备管理 中信任开发者")
        } else if line.contains("Authentication canceled") || line.contains("failed to initialize for UI testing") {
            runnerHint = "请在 iPhone 上输入锁屏密码允许 UI 自动化（设置 > 开发者 > 启用 UI 自动化）"
            set("error", runnerHint!)
        } else if line.contains("** TEST EXECUTE FAILED **") || line.contains("Testing failed") {
            set("error", runnerHint ?? "WDA 启动失败，详见日志")
        } else if line.contains("Testing started") {
            runnerHint = nil
        }
    }

    private func pickEndpoint(_ urlString: String) async {
        // LAN address first: it survives the cable/Wi-Fi tunnel flapping that kept dropping control.
        var candidates: [URL] = []
        if let u = URL(string: urlString) {
            candidates.append(u)
            if let host = u.host { WDABuild.lastKnownIP[record.udid] = host }
        }
        if record.transport == "wired" {
            hubQueue.sync { self.startProxy() }
            candidates.append(URL(string: "http://127.0.0.1:\(portBase)")!)
        }
        var attempt = 0
        for _ in 0..<10 {
            var round = candidates
            if let t = currentTunnelIP() { round.append(hostURL(t, 8100)) }
            if attempt == 0 || attempt == 9 { Log.info("[\(record.name)] probing \(round.map(\.absoluteString))") }
            attempt += 1
            for c in round where await WDAClient(base: c).status() {
                hubQueue.async { self.connect(c) }
                return
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        set("error", "WDA 已启动但连不上（Mac 和 iPhone 需在同一网络，或插上数据线）")
    }

    private func connect(_ url: URL) {
        sessionReady = false
        let client = WDAClient(base: url)
        wda = client
        let isLocal = url.host == "127.0.0.1"
        mjpegBase = isLocal ? URL(string: "http://127.0.0.1:\(portBase + 1)") : hostURL(url.host ?? "", 9100)
        Log.info("[\(record.name)] using WDA at \(url.absoluteString)")
        retryDelay = 5
        Task {
            do {
                _ = try await client.ensureSession()
                let s = try await client.windowSize()
                hubQueue.async {
                    self.size = s
                    self.sessionReady = true
                    self.set("idle", self.record.transport == "wired" ? "数据线连接" : "无线连接")
                    self.applyStream()
                    self.startSizeTimer()
                    self.autoUnlockIfNeeded()
                }
            } catch {
                set("error", "WDA 会话失败：\(error)")
                hubQueue.asyncAfter(deadline: .now() + 5) { self.connectRetry() }
            }
        }
    }

    private func connectRetry() {
        guard enabled, let base = wda?.base else { return }
        connect(base)
    }

    private func startSizeTimer() {
        sizeTimer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: hubQueue)
        t.schedule(deadline: .now() + 5, repeating: 5)
        t.setEventHandler { [weak self] in
            // WDA runs commands one at a time on the phone's main thread, so a probe sent while a
            // gesture is running just waits. Don't treat that (or a live picture) as "not responding".
            guard let self, let client = self.wda, !self.inputBusy else { return }
            let streaming = Date().timeIntervalSince(self.lastFrameAt) < 4
            Task {
                if let s = try? await client.windowSize() {
                    hubQueue.async {
                        self.healthFailures = 0
                        if s != self.size { self.size = s; Hub.shared.targetChanged() }
                        self.autoUnlockIfNeeded()
                        // Self-heal: someone is watching but no stream is running.
                        if self.demand != .none, self.reader == nil, self.mjpegFailures == 0 { self.applyStream() }
                        if self.status != "idle" { self.set("idle", self.record.transport == "wired" ? "数据线连接" : "无线连接") }
                    }
                } else {
                    hubQueue.async {
                        self.healthFailures += 1
                        if !streaming && !self.inputBusy && self.healthFailures >= 2 {
                            self.set("offline", "WDA 无响应（iPhone 可能已锁屏或断网）")
                        }
                    }
                }
            }
        }
        t.resume()
        sizeTimer = t
    }

    private func runnerExited(code: Int32) {
        Log.info("[\(record.name)] xcodebuild exited \(code)")
        runner = nil
        launching = false
        inputQueue.removeAll()
        sessionReady = false
        Hub.shared.dropFrame(id)
        teardownStream()
        wda = nil
        sizeTimer?.cancel(); sizeTimer = nil
        guard enabled, !stopped else { return }
        if status != "error" { set("starting", "WDA 已退出，\(Int(retryDelay)) 秒后重试") }
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, 20)
        hubQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.enabled, self.runner == nil else { return }
            self.launch()
        }
    }

    func shutdown() {
        stopped = true
        inputQueue.removeAll()
        sessionReady = false
        Hub.shared.dropFrame(id)
        teardownStream()
        sizeTimer?.cancel(); sizeTimer = nil
        runner?.terminate(); runner = nil
        launching = false
        proxy?.terminate(); proxy = nil
        wda = nil
        launching = false
    }

    // MARK: streaming

    func setDemand(_ d: StreamDemand, quality q: StreamQuality) {
        let wasLive = demand == .live
        demand = d
        quality = q
        applyStream()
        if d == .live && !wasLive { autoUnlockAt = .distantPast; autoUnlockIfNeeded() }
    }

    private func applyStream() {
        guard let client = wda, sessionReady else { return }
        if demand == .none { teardownStream(); return }
        let (fps, scale, jq): (Int, Int, Int)
        switch (demand, quality) {
        case (.live, .low): (fps, scale, jq) = (20, 35, 35)
        case (.live, .balanced): (fps, scale, jq) = (30, 50, 50)
        case (.live, .high): (fps, scale, jq) = (30, 75, 70)
        default: (fps, scale, jq) = (2, 25, 40)
        }
        let isLive = demand == .live
        Task {
            await client.setStreamSettings(fps: fps, scale: scale, quality: jq)
            hubQueue.async {
                self.currentLive = isLive
                if self.reader == nil { self.startReader() }
            }
        }
    }

    private var currentLive = false
    private var mjpegFailures = 0

    private func startReader() {
        guard let base = mjpegBase else { return }
        let r = MJPEGReader(onFrame: { [weak self] jpeg in
            guard let self else { return }
            hubQueue.async { self.lastFrameAt = Date(); if self.mjpegFailures != 0 { self.mjpegFailures = 0 } }
            Hub.shared.publish(Frame(targetId: self.id, jpeg: jpeg, live: self.currentLive))
        }, onEnd: { [weak self] err in
            hubQueue.async {
                guard let self else { return }
                self.reader = nil
                if self.demand != .none && self.wda != nil {
                    self.mjpegFailures += 1
                    let delay = min(Double(self.mjpegFailures), 10)
                    if self.mjpegFailures <= 3 || self.mjpegFailures % 20 == 0 {
                        Log.info("[\(self.record.name)] mjpeg ended (\(err?.localizedDescription ?? "eof")), retry #\(self.mjpegFailures) in \(Int(delay))s")
                    }
                    hubQueue.asyncAfter(deadline: .now() + delay) { if self.reader == nil, self.demand != .none { self.startReader() } }
                }
            }
        })
        reader = r
        r.start(base)
    }

    private func teardownStream() {
        let r = reader
        reader = nil
        r?.stop()
    }

    // MARK: input

    private func pt(_ e: [String: Any], _ kx: String = "x", _ ky: String = "y") -> CGPoint {
        let x = (e[kx] as? NSNumber)?.doubleValue ?? 0
        let y = (e[ky] as? NSNumber)?.doubleValue ?? 0
        return CGPoint(x: min(max(x, 0), 1) * size.width, y: min(max(y, 0), 1) * size.height)
    }

    /// Inputs run strictly in order so a tap never overtakes the text typed before it — but gestures
    /// never pile up: a newer swipe replaces one that hasn't started, and stale gestures are dropped.
    private func enqueue(_ kind: String = "gesture", _ work: @escaping (WDAClient) async throws -> Void) {
        guard wda != nil else { return }
        if kind == "swipe", let last = inputQueue.last, last.kind == "swipe" { inputQueue.removeLast() }
        if inputQueue.count >= 6 { inputQueue.removeAll { $0.kind != "text" } }
        inputQueue.append(PendingInput(kind: kind, at: Date(), work: work))
        pumpInput()
    }

    private func pumpInput() {
        guard !inputBusy, let client = wda, !inputQueue.isEmpty else { return }
        let item = inputQueue.removeFirst()
        if item.kind != "text", Date().timeIntervalSince(item.at) > 2.5 {
            Log.info("[\(record.name)] dropped stale \(item.kind)")
            pumpInput(); return
        }
        inputBusy = true
        Task {
            let t0 = Date()
            do { try await item.work(client) } catch { Log.info("[\(self.record.name)] \(item.kind) error: \(error)") }
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            hubQueue.async {
                if ms > 1200 { Log.info("[\(self.record.name)] slow \(item.kind): \(ms)ms") }
                self.inputBusy = false
                self.pumpInput()
            }
        }
    }

    /// Wake → reveal the passcode pad → type. The pad itself is invisible in the stream (iOS blanks
    /// secure UI from screen capture), so it's done in one go. Returns whether the phone is unlocked.
    private func runUnlock(_ c: WDAClient, _ code: String) async -> Bool {
        guard await c.isLocked() else { return true }
        _ = try? await c.unlock()
        try? await Task.sleep(nanoseconds: 900_000_000)
        if await c.isLocked() {
            let w = size.width, h = size.height
            // Swipe up from the bottom edge to reveal the passcode pad (Face ID iPhones).
            _ = try? await c.swipe(from: CGPoint(x: w / 2, y: h - 2), to: CGPoint(x: w / 2, y: h * 0.4), durationMs: 250)
            try? await Task.sleep(nanoseconds: 700_000_000)
        }
        try? await c.type(code)
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        return !(await c.isLocked())
    }

    /// Someone is looking at this phone and it locked itself: unlock it with the passcode saved on
    /// this Mac, so nobody has to type it again.
    private func autoUnlockIfNeeded() {
        guard demand == .live, sessionReady, !autoUnlockBroken, !inputBusy,
              Date().timeIntervalSince(autoUnlockAt) > 15,
              let code = PasscodeStore.load(record.udid) else { return }
        autoUnlockAt = Date()
        enqueue("text") { c in
            guard await c.isLocked() else { return }
            let ok = await self.runUnlock(c, code)
            Log.info("[\(self.record.name)] auto-unlock \(ok ? "ok" : "failed — paused until a new passcode is entered")")
            if !ok { hubQueue.async { self.autoUnlockBroken = true } }
        }
    }

    func screenshot(_ done: @escaping (Data?, String?) -> Void) {
        guard let client = wda else { done(nil, "设备未连接"); return }
        Task {
            do { done(try await client.screenshot(), nil) } catch { done(nil, "\(error)") }
        }
    }

    func handleInput(_ e: [String: Any]) {
        guard let k = e["k"] as? String else { return }
        switch k {
        case "tap":
            let p = pt(e)
            enqueue("tap") { try await $0.tap(p) }
        case "longpress":
            let p = pt(e)
            let dur = (e["dur"] as? NSNumber)?.doubleValue ?? 0.8
            enqueue { try await $0.touchAndHold(p, duration: dur) }
        case "swipe":
            var a = pt(e, "x1", "y1")
            let b = pt(e, "x2", "y2")
            // Snap swipes that start near an edge onto the edge, so system edge gestures work:
            // home indicator (bottom), notification/control center (top), back (left).
            let w = size.width, h = size.height
            if a.y > h * 0.95, b.y < a.y - 20 { a.y = h - 2 }
            else if a.y < h * 0.04, b.y > a.y + 20 { a.y = 2 }
            if a.x < w * 0.04, b.x > a.x + 20 { a.x = 1 }
            let ms = (e["ms"] as? NSNumber)?.intValue ?? 200
            let hold = (e["hold"] as? NSNumber)?.intValue ?? 0
            enqueue("swipe") { try await $0.swipe(from: a, to: b, durationMs: ms, holdMs: hold) }
        case "unlockCode":
            // Wake → bring up the passcode pad → type the code. The pad itself is invisible in the
            // stream (iOS blanks secure UI from screen capture), so do it in one go.
            guard let code = e["s"] as? String, !code.isEmpty else { return }
            let remember = (e["remember"] as? Bool) ?? true
            let udid = record.udid
            enqueue("text") { c in
                let ok = await self.runUnlock(c, code)
                if remember && ok { PasscodeStore.save(code, for: udid) }
                hubQueue.async { if ok { self.autoUnlockBroken = false } }
                Log.info("[\(self.record.name)] unlock \(ok ? "ok" : "failed")\(remember && ok ? ", passcode saved on Mac" : "")")
            }
        case "forgetCode":
            PasscodeStore.delete(record.udid)
            Log.info("[\(record.name)] saved passcode removed")
        case "text":
            guard let s = e["s"] as? String, !s.isEmpty else { return }
            enqueue("text") { try await $0.type(s) }
        case "key":
            let key = e["key"] as? String ?? ""
            let w = size.width, h = size.height
            switch key {
            case "home": enqueue { try await $0.home() }
            case "lock": enqueue { try await $0.lock() }
            case "unlock": enqueue { try await $0.unlock() }
            case "volup": enqueue { try await $0.pressButton("volumeUp") }
            case "voldown": enqueue { try await $0.pressButton("volumeDown") }
            case "return", "enter": enqueue("text") { try await $0.type("\n") }
            case "backspace": enqueue("text") { try await $0.type("\u{7F}") }
            case "appswitcher":
                enqueue { try await $0.swipe(from: CGPoint(x: w / 2, y: h - 3), to: CGPoint(x: w / 2, y: h * 0.55), durationMs: 450, holdMs: 0) }
            case "controlcenter":
                enqueue { try await $0.swipe(from: CGPoint(x: w - 30, y: 4), to: CGPoint(x: w - 30, y: h * 0.45), durationMs: 250) }
            case "notifications":
                enqueue { try await $0.swipe(from: CGPoint(x: 40, y: 4), to: CGPoint(x: 40, y: h * 0.5), durationMs: 250) }
            default: break
            }
        default:
            break
        }
    }

    /// If the Mac has lost the phone, ask CoreDevice to reconnect (this is what Xcode does when
    /// you open the Devices window) before giving up with "offline".
    private func wakeThenLaunch() {
        guard !record.reachable else { launch(); return }
        set("starting", "正在重新连接这台 iPhone…")
        let udid = record.udid
        DispatchQueue.global(qos: .userInitiated).async {
            _ = Proc.run("/usr/bin/xcrun", ["devicectl", "device", "info", "details", "--device", udid], timeout: 25)
            let fresh = IPhoneManager.listDevices().first { $0.udid == udid }
            hubQueue.async {
                if let fresh { self.update(record: fresh) }
                if self.record.reachable { self.launch() } else {
                    self.set("offline", "Mac 连不上这台 iPhone：请点亮并解锁它。插着线的话，在 iPhone 上点“允许/信任”这台电脑")
                }
                IPhoneManager.shared.rescan()
            }
        }
    }

    func control(_ action: String) {
        switch action {
        case "start":
            Log.info("[\(record.name)] user start")
            enabled = true
            IPhoneManager.shared.setEnabled(record.udid, true)
            retryDelay = 3
            wakeThenLaunch()
        case "stop":
            enabled = false
            IPhoneManager.shared.setEnabled(record.udid, false)
            shutdown()
            set("disabled", "已暂停（点开可启动）")
        case "restart":
            Log.info("[\(record.name)] user restart (reachable=\(record.reachable))")
            shutdown()
            enabled = true
            retryDelay = 3
            hubQueue.asyncAfter(deadline: .now() + 1) { self.wakeThenLaunch() }
        default: break
        }
    }
}

enum WDABuild {
    /// Persisted so a phone can still recognise itself after the host restarts.
    static var lastKnownIP: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: "lastKnownIP") as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: "lastKnownIP") }
    }

    /// Kill WDA runners / proxies left behind by a previous MagiHost instance.
    static func killOrphans() {
        _ = Proc.run("/usr/bin/pkill", ["-f", "xcodebuild test-without-building -xctestrun .*MagiControl"], timeout: 5)
        _ = Proc.run("/usr/bin/pkill", ["-f", "iproxy 18[0-9]{3}:8100"], timeout: 5)
    }

    static var buildDir: URL { HostConfig.dir.appendingPathComponent("wda") }

    static func findXctestrun() -> String? {
        if let p = IPhoneManager.shared.config.xctestrun, FileManager.default.fileExists(atPath: p) { return p }
        let products = buildDir.appendingPathComponent("Build/Products")
        let files = (try? FileManager.default.contentsOfDirectory(atPath: products.path)) ?? []
        return files.filter { $0.hasSuffix(".xctestrun") && $0.contains("iphoneos") }
            .sorted().last.map { products.appendingPathComponent($0).path }
    }
}
