import Foundation
import CoreImage
import CoreVideo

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

/// An iPhone/iPad driven through WebDriverAgent.
///
/// WDA is started as a standalone app on the phone (`devicectl device process launch`), so it keeps
/// running when the cable is pulled, when the Mac sleeps and when MagiHost restarts — and as long
/// as it runs, the phone can be reached over Wi-Fi and unlocked remotely. iOS only refuses to
/// *start* an app on a locked phone, so the fewer times WDA has to be started the better.
/// `xcodebuild test-without-building` is the fallback (it also installs the runner the first time).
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
    private var request = StreamRequest()
    private var demand: StreamDemand { request.demand }
    private lazy var pipeline: PhoneStream = {
        let p = PhoneStream(id: id, name: record.name)
        // The picture changed shape (rotation): the logical size the taps are scaled by changed too.
        p.onDimensions = { [weak self] in hubQueue.async { self?.refreshSize() } }
        return p
    }()
    private var retryDelay: TimeInterval = 5
    private var stopped = false
    private var launching = false
    private var forceRelaunch = false
    /// WDA still answers on the phone but iOS no longer lets it see or touch the screen. Only
    /// starting it again helps, so the next launch replaces it instead of connecting to it.
    private var agentBroken = false
    private var sessionFailures = 0
    /// Automation was ended on the phone itself: the phone is its owner's until they ask for it
    /// back from the app. Nothing starts WDA on its own meanwhile.
    private var heldByOwner = false
    private var standaloneMisses = 0
    /// When this host last started WDA itself. A WDA that young may simply not be ready yet.
    private var startedAgentAt = Date.distantPast
    /// How many times in a row a broken WDA was replaced without getting a working one.
    private var replacements = 0
    /// Something the person should fix on the phone although control works right now.
    private var hint: String?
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
                   productType: record.productType, lanIP: WDABuild.lastKnownIP[record.udid], hint: hint)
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
        if becameReachable && enabled && runner == nil && wda == nil { retryDelay = 5; launch() }
        Hub.shared.targetChanged()
    }

    // MARK: lifecycle

    /// Every start/stop bumps this; a launch that is still working when a newer one (or a stop)
    /// came along drops out instead of fighting it.
    private var launchSeq = 0
    /// Asking the Mac's device service to reconnect to the phone (slow; at most one at a time).
    private var waking = false
    private static let unreachableText = "WDA 没在运行，Mac 也连不上这台 iPhone。请点亮并解锁它一次，主机会自动接上"

    /// `quiet`: an automatic retry — keep whatever the status says instead of flashing "connecting".
    func launch(quiet: Bool = false) {
        guard enabled, !heldByOwner, !launching, runner == nil, wda == nil || forceRelaunch else { return }
        guard let xctestrun = WDABuild.findXctestrun() else {
            set("error", "未找到 WDA 构建，请运行 scripts/build-wda.sh")
            return
        }
        launching = true
        stopped = false
        launchSeq += 1
        let seq = launchSeq
        let reachable = record.reachable
        let force = forceRelaunch || agentBroken
        let broken = agentBroken
        if broken { replacements += 1 }
        forceRelaunch = false
        if !quiet || status == "disabled" { set("starting", "正在连接这台 iPhone…") }

        Task {
            // WDA usually is still running on the phone — over Wi-Fi even when the Mac's own device
            // link is down (phone locked, cable pulled). Use it.
            if let url = await self.probeExisting() {
                // A restart was asked for — but never kill WDA on a locked phone: iOS would not
                // let it start again until someone unlocks the phone by hand.
                let locked = force ? await WDAClient(base: url).isLocked() : false
                if !broken, !force || locked || !reachable {
                    await self.onHub { if seq == self.launchSeq { self.launching = false; self.connect(url) } }
                    return
                }
            }
            guard reachable else {
                await self.onHub {
                    guard seq == self.launchSeq else { return }
                    self.launching = false
                    if broken {
                        self.set("offline", "WDA 需要重新启动，但 Mac 现在连不上这台 iPhone。请插上数据线并解锁它，主机会自动接上")
                    } else if self.waking {
                        self.set("starting", "正在重新连接这台 iPhone…")
                    } else {
                        self.set("offline", Self.unreachableText)
                    }
                    self.scheduleRelaunch()
                }
                return
            }
            await self.launchStandalone(seq: seq, fallback: xctestrun)
        }
    }

    private func devicectl(_ args: [String], timeout: TimeInterval) async -> (code: Int32, out: String) {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: Proc.run("/usr/bin/xcrun", ["devicectl"] + args, timeout: timeout, mergeErrors: true))
            }
        }
    }

    /// Starts the runner app directly on the phone. Falls back to xcodebuild when there is no
    /// standalone build, or it does not come up on this phone.
    private func launchStandalone(seq: Int, fallback xctestrun: String) async {
        let udid = record.udid, name = record.name
        func fallBack(_ why: String) async {
            Log.info("[\(name)] \(why) — starting WDA through xcodebuild")
            await onHub {
                guard seq == self.launchSeq else { return }
                self.set("starting", "正在启动 WDA（约 20 秒）…")
                self.spawnRunner(xctestrun)
            }
        }
        guard let app = WDABuild.standaloneApp(xctestrun: xctestrun), let bundle = WDABuild.bundleID(of: app) else {
            await fallBack("no standalone WDA build (run scripts/build-wda.sh once)")
            return
        }
        if replacements >= 2 {
            await fallBack("WDA started on the phone keeps failing")
            return
        }
        let stamp = WDABuild.stamp(of: app)
        if WDABuild.standaloneFailed[udid] == stamp {
            await fallBack("standalone WDA did not work on this phone before")
            return
        }
        await onHub { if seq == self.launchSeq { self.set("starting", "正在启动 WDA（约 10 秒）…") } }
        let started = Date()
        if WDABuild.standaloneInstalled[udid] != stamp {
            let r = await devicectl(["device", "install", "app", "--device", udid, app.path], timeout: 90)
            guard seq == launchSeq else { return }
            if r.code != 0 {
                Log.info("[\(name)] installing standalone WDA failed (\(r.code)): \(r.out.suffix(300).replacingOccurrences(of: "\n", with: " "))")
                await fallBack("standalone WDA could not be installed")
                return
            }
            WDABuild.standaloneInstalled[udid] = stamp
        }
        await onHub { self.startedAgentAt = Date() }
        let result = await devicectl(["device", "process", "launch", "--device", udid, "--terminate-existing", bundle], timeout: 40)
        guard seq == launchSeq else { return }
        if result.code == 0 {
            // Be patient: the other way to start it (xcodebuild) installs the app again, and iOS
            // then turns its Wireless Data permission off — the phone is lost once the cable is out.
            let deadline = Date().addingTimeInterval(25)
            while Date() < deadline {
                if let url = await probeExisting() {
                    await onHub { self.standaloneMisses = 0 }
                    Log.info("[\(name)] standalone WDA is up after \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
                    await onHub { if seq == self.launchSeq { self.launching = false; self.connect(url) } }
                    return
                }
                guard seq == launchSeq else { return }
                try? await Task.sleep(nanoseconds: 700_000_000)
            }
            // Twice in a row: remember, so the next start does not waste this wait again.
            let misses = await withCheckedContinuation { (c: CheckedContinuation<Int, Never>) in
                hubQueue.async { self.standaloneMisses += 1; c.resume(returning: self.standaloneMisses) }
            }
            if misses >= 2 { WDABuild.standaloneFailed[udid] = stamp }
            await fallBack("standalone WDA launched but never answered")
            return
        }
        let out = result.out
        Log.info("[\(name)] standalone launch failed (\(result.code)): \(out.suffix(400).replacingOccurrences(of: "\n", with: " "))")
        let lower = out.lowercased()
        if lower.contains("locked") {
            // iOS will not start any app on a locked phone. Keep looking; start it once it is unlocked.
            await onHub {
                guard seq == self.launchSeq else { return }
                self.launching = false
                self.set("starting", "WDA 没在运行，而 iOS 不允许在锁屏时启动它。请解锁这台 iPhone 一次，主机会自动接上")
                self.scheduleRelaunch()
            }
        } else {
            WDABuild.standaloneInstalled[udid] = nil
            await fallBack("standalone WDA could not be launched")
        }
    }

    private func scheduleRelaunch() {
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, 20)
        let seq = launchSeq
        hubQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, seq == self.launchSeq, self.enabled, !self.stopped, self.runner == nil, self.wda == nil else { return }
            self.launch(quiet: true)
        }
    }

    /// WDA stopped answering on every address: forget it and start over (reuse it if it comes back,
    /// start it again otherwise).
    private func lostAgent() {
        guard runner == nil, !launching else { return }
        Log.info("[\(record.name)] WDA is gone, recovering")
        inputQueue.removeAll()
        sessionReady = false
        Hub.shared.dropFrame(id)
        teardownStream()
        wda = nil
        sizeTimer?.cancel(); sizeTimer = nil
        healthFailures = 0
        retryDelay = 5
        launch()
    }

    private var portBase: Int { 18200 + index * 10 }
    private var linkLabel: String { wda?.base.host == "127.0.0.1" ? "数据线连接" : "无线连接" }

    /// `devicectl` takes a second or more: run it off the async executor's threads.
    private func currentTunnelIP() async -> String? {
        let udid = record.udid
        return await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: IPhoneManager.listDevices().first { $0.udid == udid }?.tunnelIP)
            }
        }
    }

    private func onHub(_ body: @escaping () -> Void) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            hubQueue.async { body(); cont.resume() }
        }
    }

    /// Every address WDA might answer on, best first: Wi-Fi (survives the cable being pulled),
    /// the cable, then the Mac's device tunnel.
    private func endpoints() async -> [URL] {
        var list: [URL] = []
        if let ip = WDABuild.lastKnownIP[record.udid] { list.append(hostURL(ip, 8100)) }
        if record.transport == "wired" {
            await onHub { self.startProxy() }
            list.append(URL(string: "http://127.0.0.1:\(portBase)")!)
        }
        if let t = record.tunnelIP { list.append(hostURL(t, 8100)) }
        return list
    }

    /// Asks all addresses at once (a dead one costs 2 s, not 2 s each) and returns the best that answers.
    private func probeExisting() async -> URL? {
        let list = await endpoints()
        guard !list.isEmpty else { return nil }
        let alive = await withTaskGroup(of: (Int, Bool).self) { group -> [Int] in
            for (i, url) in list.enumerated() {
                group.addTask { (i, await WDAClient(base: url).status(timeout: 2)) }
            }
            var ok: [Int] = []
            for await (i, up) in group where up { ok.append(i) }
            return ok
        }
        return alive.min().map { list[$0] }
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
            startedAgentAt = Date()
            // xcodebuild installs its own build of the runner over the one that starts by itself.
            WDABuild.standaloneInstalled[record.udid] = nil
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
        // Wi-Fi address first: it survives the cable / device tunnel flapping.
        let reported = URL(string: urlString)
        if let host = reported?.host, !host.contains(":") { WDABuild.lastKnownIP[record.udid] = host }
        let seq = launchSeq
        for attempt in 0..<12 {
            var found = await probeExisting()
            if found == nil, let reported, await WDAClient(base: reported).status(timeout: 2) { found = reported }
            if let found {
                await onHub { if seq == self.launchSeq, self.runner != nil { self.connect(found) } }
                return
            }
            guard seq == launchSeq else { return }
            if attempt == 0 { Log.info("[\(record.name)] WDA reported \(urlString) but does not answer yet") }
            try? await Task.sleep(nanoseconds: 700_000_000)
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
                // Remember the phone's Wi-Fi address: that is how it is found without a cable.
                var lanBlocked = false
                if let ip = await client.deviceIP() {
                    WDABuild.lastKnownIP[self.record.udid] = ip
                    // Reached through the cable / device tunnel only: check that Wi-Fi works too,
                    // otherwise control is lost the moment the cable is pulled.
                    if url.host != ip { lanBlocked = !(await WDAClient(base: hostURL(ip, 8100)).status(timeout: 2)) }
                }
                let newHint = lanBlocked ? "这台 iPhone 拦住了 Mac 通过 Wi-Fi 直连 WDA，拔线后可能连不上。请在它的 设置 › 隐私与安全性 › 本地网络 里打开 WebDriverAgentRunner-Runner，并在 设置 › App › WebDriverAgentRunner-Runner › 无线数据 里选“无线局域网与蜂窝网络”" : nil
                if lanBlocked { Log.info("[\(self.record.name)] WDA answers on \(url.host ?? "?") but not on its Wi-Fi address (iOS drops the connection: Local Network / Wireless Data permission of the runner app)") }
                hubQueue.async {
                    guard self.wda === client else { return }   // stopped or replaced meanwhile
                    self.agentBroken = false
                    self.sessionFailures = 0
                    self.replacements = 0
                    self.size = s
                    self.hint = newHint
                    self.sessionReady = true
                    self.set("idle", self.linkLabel)
                    self.applyStream()
                    self.startSizeTimer()
                    self.autoUnlockIfNeeded()
                }
            } catch {
                Log.info("[\(self.record.name)] WDA session failed on \(url.absoluteString): \(error)")
                hubQueue.async {
                    guard self.wda === client else { return }
                    let unauthorized = "\(error)".contains("Not authorized")
                    if unauthorized, Date().timeIntervalSince(self.startedAgentAt) > 30 {
                        self.handOver()
                    } else if self.runner != nil, unauthorized {
                        self.replaceRunner()
                    } else if self.runner != nil {
                        self.set("starting", "WDA 还没准备好，正在重试…")
                        hubQueue.asyncAfter(deadline: .now() + 3) { if self.wda === client { self.connect(url) } }
                    } else {
                        // Look for it again from scratch (another address, or start it again).
                        self.wda = nil
                        self.sessionFailures += 1
                        // It answered and then refused the work: iOS took its permission to drive
                        // the screen away (or it is stuck). Connecting to it again never helps.
                        if unauthorized || self.sessionFailures >= 3 {
                            if !self.agentBroken { Log.info("[\(self.record.name)] WDA answers but cannot work, replacing it") }
                            self.agentBroken = true
                            self.retryDelay = min(self.retryDelay, 3)
                            self.set("starting", "WDA 失效了，正在重新启动它…")
                        } else {
                            self.set("starting", "WDA 没有回应，正在重试…")
                        }
                        self.scheduleRelaunch()
                    }
                }
            }
        }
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
                let answer: Result<CGSize, Error>
                do { answer = .success(try await client.windowSize()) } catch { answer = .failure(error) }
                if case .failure(let error) = answer, "\(error)".contains("Not authorized") {
                    // iOS ended the automation session (someone stopped it on the phone, say).
                    hubQueue.async {
                        if self.wda === client { self.handOver() }
                    }
                } else if case .success(let s) = answer {
                    hubQueue.async {
                        self.healthFailures = 0
                        if s != self.size { self.size = s; Hub.shared.targetChanged() }
                        self.autoUnlockIfNeeded()
                        // Self-heal: someone is watching but no stream is running.
                        if self.demand != .none, self.reader == nil, self.mjpegFailures == 0 { self.applyStream() }
                        if self.status != "idle" { self.set("idle", self.linkLabel) }
                    }
                } else {
                    hubQueue.async {
                        self.healthFailures += 1
                        if !streaming && !self.inputBusy && self.healthFailures >= 2 {
                            self.set("offline", "WDA 无响应（iPhone 可能断网了）")
                        }
                        // Standalone WDA has no process on the Mac to tell us it died.
                        if !streaming && self.healthFailures >= 3 { self.lostAgent() }
                    }
                }
            }
        }
        t.resume()
        sizeTimer = t
    }

    /// iOS ended the automation session of a WDA that had been running: someone stopped it on the
    /// phone to use it by hand. Leave the phone alone until they tap Start in the app.
    private func handOver() {
        Log.info("[\(record.name)] automation was ended on the phone, waiting for the owner to start it again")
        shutdown()
        heldByOwner = true
        agentBroken = true   // what is left on the phone cannot work: the next start replaces it
        set("disabled", "这台 iPhone 上的自动化已被退出。点“启动”重新接管")
    }

    /// The WDA that xcodebuild started lost its permission to drive the screen: stop that run, and
    /// the normal "it exited" path starts a fresh one.
    private func replaceRunner() {
        guard let runner, runner.isRunning else { return }
        Log.info("[\(record.name)] WDA lost its permission to drive the screen, starting it again")
        agentBroken = true
        retryDelay = 3
        set("starting", "WDA 失效了，正在重新启动它…")
        runner.terminate()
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
        launchSeq += 1
        hint = nil
        inputQueue.removeAll()
        sessionReady = false
        Hub.shared.dropFrame(id)
        teardownStream()
        sizeTimer?.cancel(); sizeTimer = nil
        runner?.terminate(); runner = nil
        launching = false
        proxy?.terminate(); proxy = nil
        wda = nil
    }

    // MARK: streaming

    func setDemand(_ r: StreamRequest) {
        let couldUnlock = request.mayAutoUnlock
        request = r
        applyStream()
        if r.mayAutoUnlock && !couldUnlock { autoUnlockAt = .distantPast; autoUnlockIfNeeded() }
    }

    func requestKeyframe() { pipeline.requestKeyframe() }
    func reportCongestion() { pipeline.reportCongestion() }

    private var applyingStream = false
    private var applyStreamAgain = false
    private var mjpegFailures = 0

    /// The phone's own JPEG stream is huge (tens of Mbit/s at any setting, it re-encodes at high
    /// quality whatever we ask). For live viewing we take it at full resolution with the cheapest
    /// setting and compress it properly on the Mac; thumbnails are passed through small and slow.
    private func applyStream() {
        guard let client = wda, sessionReady else { return }
        if demand == .none {
            teardownStream()
            return
        }
        // One settings change at a time, and always ending on the latest request.
        if applyingStream { applyStreamAgain = true; return }
        applyingStream = true
        let r = request
        var mode = PhoneStream.Mode()
        let (fps, scale, jq): (Int, Int, Int)
        if r.demand == .live {
            mode.live = true
            mode.jpegLive = r.jpegLive || !r.video
            let bitrate: Int
            switch r.quality {
            case .low: (fps, scale, jq) = (60, 100, 12); bitrate = 3_000_000; mode.jpegScale = 0.35; mode.jpegQuality = 0.4
            case .balanced: (fps, scale, jq) = (60, 100, 25); bitrate = 6_000_000; mode.jpegScale = 0.5; mode.jpegQuality = 0.5
            case .high: (fps, scale, jq) = (60, 100, 25); bitrate = 10_000_000; mode.jpegScale = 0.75; mode.jpegQuality = 0.6
            }
            if r.video {
                mode.video = VideoEncoder.Settings(hevc: r.hevc, fps: 30, maxBitrate: r.hevc ? bitrate * 3 / 4 : bitrate)
            }
        } else {
            (fps, scale, jq) = (2, 25, 40)
        }
        // Leaving live: stop transcoding before the small frames arrive. Entering it: only start
        // once the phone has switched, so the encoder isn't set up for thumbnail-sized frames first.
        if !mode.live { pipeline.setMode(mode) }
        Task {
            await client.setStreamSettings(fps: fps, scale: scale, quality: jq)
            hubQueue.async {
                self.applyingStream = false
                if mode.live { self.pipeline.setMode(mode) }
                if self.reader == nil, self.wda != nil, self.demand != .none { self.startReader() }
                if self.applyStreamAgain { self.applyStreamAgain = false; self.applyStream() }
            }
        }
    }

    private func refreshSize() {
        guard let client = wda, sessionReady else { return }
        Task {
            guard let s = try? await client.windowSize() else { return }
            hubQueue.async { if s != self.size { self.size = s; Hub.shared.targetChanged() } }
        }
    }

    private func startReader() {
        guard let base = mjpegBase else { return }
        var seen = false
        let r = MJPEGReader(onFrame: { [weak self] jpeg in
            guard let self else { return }
            self.pipeline.push(jpeg)
            // Bookkeeping only needs to hear about the stream now and then, not per frame.
            let now = Date()
            if !seen || now.timeIntervalSince(self.frameNoted) > 0.5 {
                seen = true
                self.frameNoted = now
                hubQueue.async { self.lastFrameAt = now; self.mjpegFailures = 0 }
            }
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
                    hubQueue.asyncAfter(deadline: .now() + delay) { if self.reader == nil, self.demand != .none, self.wda != nil { self.startReader() } }
                }
            }
        })
        reader = r
        r.start(base)
    }

    /// Touched only by the MJPEG reader's serial queue.
    private var frameNoted = Date.distantPast

    private func teardownStream() {
        let r = reader
        reader = nil
        r?.stop()
        pipeline.setMode(PhoneStream.Mode())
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
        guard let initiallyLocked = await c.lockState() else { return false }
        guard initiallyLocked else { return true }
        _ = try? await c.unlock()
        try? await Task.sleep(nanoseconds: 900_000_000)
        guard let stillLocked = await c.lockState() else { return false }
        guard stillLocked else { return true }
        let w = size.width, h = size.height
        _ = try? await c.swipe(from: CGPoint(x: w / 2, y: h - 2), to: CGPoint(x: w / 2, y: h * 0.4), durationMs: 250)
        try? await Task.sleep(nanoseconds: 700_000_000)
        guard let locked = await c.lockState() else { return false }
        guard locked else { return true }
        try? await c.type(code)
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        return await c.lockState() == false
    }

    /// Someone is looking at this phone and it locked itself: unlock it with the passcode saved on
    /// this Mac, so nobody has to type it again.
    private func autoUnlockIfNeeded() {
        guard request.mayAutoUnlock, demand == .live, sessionReady, !autoUnlockBroken, !inputBusy,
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
        // WDA may well be answering over Wi-Fi although the Mac's own device link is down: look
        // for it right away, and ask the Mac to reconnect to the phone alongside.
        if !waking {
            waking = true
            let udid = record.udid
            DispatchQueue.global(qos: .userInitiated).async {
                _ = Proc.run("/usr/bin/xcrun", ["devicectl", "device", "info", "details", "--device", udid], timeout: 20)
                let fresh = IPhoneManager.listDevices().first { $0.udid == udid }
                hubQueue.async {
                    self.waking = false
                    if let fresh { self.update(record: fresh) }   // starts WDA if the phone is back
                    if !self.record.reachable, self.enabled, self.wda == nil, self.runner == nil, !self.launching {
                        self.set("offline", Self.unreachableText)
                    }
                    IPhoneManager.shared.rescan()
                }
            }
        }
        launch()
    }

    func control(_ action: String) {
        switch action {
        case "start":
            Log.info("[\(record.name)] user start")
            heldByOwner = false
            enabled = true
            IPhoneManager.shared.setEnabled(record.udid, true)
            retryDelay = 3
            wakeThenLaunch()
        case "stop":
            heldByOwner = false
            enabled = false
            IPhoneManager.shared.setEnabled(record.udid, false)
            shutdown()
            set("disabled", "已暂停（点开可启动）")
        case "restart":
            Log.info("[\(record.name)] user restart (reachable=\(record.reachable), connected=\(wda != nil), launching=\(launching))")
            heldByOwner = false
            enabled = true
            if wda == nil && runner == nil {
                // Nothing is running, so this is "try again": tapping it repeatedly must not start
                // over each time (that only made it slower).
                guard !launching else { return }
                retryDelay = 3
                wakeThenLaunch()
            } else if !launching {
                shutdown()
                forceRelaunch = true
                retryDelay = 3
                hubQueue.asyncAfter(deadline: .now() + 0.3) { self.wakeThenLaunch() }
            }
        default: break
        }
    }
}

/// Turns one phone's MJPEG stream into what its viewers asked for: hardware video for live viewers,
/// small JPEGs for thumbnails and older apps. Only the newest frame is ever worked on — if the Mac
/// falls behind, frames are skipped rather than queued.
final class PhoneStream {
    struct Mode: Equatable {
        var live = false
        var video: VideoEncoder.Settings?
        /// Someone needs full-rate JPEG (an app without video support).
        var jpegLive = false
        var jpegScale: CGFloat = 0.5
        var jpegQuality: CGFloat = 0.5
    }

    private let id: String
    private let name: String
    private let lock = NSLock()
    private var mode = Mode()
    private var slot: Data?
    private var busy = false
    private var encoder: VideoEncoder?
    private var videoFailed = false
    private let queue = DispatchQueue(label: "iphone.stream", qos: .userInteractive)

    // `queue` only
    private let decoder = JPEGDecoder()
    private lazy var ciContext = CIContext(options: [.cacheIntermediates: false])
    private var lastPoster = Date.distantPast
    private var dims = (0, 0)

    var onDimensions: (() -> Void)?

    init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    func setMode(_ m: Mode) {
        lock.lock(); defer { lock.unlock() }
        mode = m
        if let v = m.video, !videoFailed {
            if let e = encoder { e.update(v) } else {
                let id = self.id
                encoder = VideoEncoder(name: name, settings: v) { f in
                    Hub.shared.publish(Frame(targetId: id, data: f.payload, live: true, kind: .video(key: f.key, hevc: f.hevc)))
                }
            }
            encoder?.requestKeyframe()
        } else if let e = encoder {
            e.invalidate()
            encoder = nil
        }
    }

    func requestKeyframe() {
        lock.lock(); let e = encoder; lock.unlock()
        e?.requestKeyframe()
    }

    func reportCongestion() {
        lock.lock(); let e = encoder; lock.unlock()
        e?.reportCongestion()
    }

    /// A complete JPEG from the phone. Returns immediately.
    func push(_ jpeg: Data) {
        lock.lock()
        slot = jpeg
        let start = !busy
        if start { busy = true }
        lock.unlock()
        if start { queue.async { self.drain() } }
    }

    private func drain() {
        while true {
            lock.lock()
            guard let jpeg = slot else { busy = false; lock.unlock(); return }
            slot = nil
            let m = mode
            let enc = encoder
            lock.unlock()
            process(jpeg, m, enc)
        }
    }

    private func process(_ jpeg: Data, _ m: Mode, _ enc: VideoEncoder?) {
        guard m.live else {
            Hub.shared.publish(Frame(targetId: id, data: jpeg, live: false))
            return
        }
        guard let pb = decoder.decode(jpeg) else {
            // Can't decode here: hand it on as it is rather than show nothing.
            Hub.shared.publish(Frame(targetId: id, data: jpeg, live: true))
            return
        }
        let d = (CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb))
        if d != dims {
            if dims != (0, 0) { onDimensions?() }
            dims = d
        }
        var videoOK = false
        if let enc {
            videoOK = enc.encode(pb)
            if !videoOK { videoBroke() }
        }
        if m.jpegLive || !videoOK {
            if let data = jpegData(pb, scale: m.jpegScale, quality: m.jpegQuality) {
                Hub.shared.publish(Frame(targetId: id, data: data, live: true))
            }
        } else if Date().timeIntervalSince(lastPoster) >= 1 {
            // Keeps the device list's thumbnail and the "first picture" for new viewers current.
            lastPoster = Date()
            if let data = jpegData(pb, scale: min(1, 480 / CGFloat(d.0)), quality: 0.45) {
                Hub.shared.publish(Frame(targetId: id, data: data, live: false))
            }
        }
    }

    private func videoBroke() {
        lock.lock()
        let first = !videoFailed
        videoFailed = true
        let e = encoder
        encoder = nil
        lock.unlock()
        e?.invalidate()
        if first { Log.info("[\(name)] video encoder unavailable, falling back to JPEG") }
    }

    private func jpegData(_ pb: CVPixelBuffer, scale: CGFloat, quality: CGFloat) -> Data? {
        var image = CIImage(cvPixelBuffer: pb)
        if scale < 0.99 { image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) }
        let opts: [CIImageRepresentationOption: Any] = [
            CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality
        ]
        return ciContext.jpegRepresentation(of: image, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, options: opts)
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

    /// The runner packaged to run without xcodebuild (scripts/build-wda.sh makes it): same app,
    /// minus the bundled test frameworks, so the phone's own ones are used.
    static func standaloneApp(xctestrun: String) -> URL? {
        let app = URL(fileURLWithPath: xctestrun).deletingLastPathComponent()
            .appendingPathComponent("Standalone/WebDriverAgentRunner-Runner.app")
        return FileManager.default.fileExists(atPath: app.path) ? app : nil
    }

    static func bundleID(of app: URL) -> String? {
        NSDictionary(contentsOf: app.appendingPathComponent("Info.plist"))?["CFBundleIdentifier"] as? String
    }

    /// Identifies one build of the standalone app (so a rebuilt one gets installed and tried again).
    static func stamp(of app: URL) -> String {
        let date = (try? FileManager.default.attributesOfItem(atPath: app.path)[.modificationDate]) as? Date
        return String(Int(date?.timeIntervalSince1970 ?? 0))
    }

    private static func dict(_ key: String) -> [String: String] { UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:] }
    static var standaloneInstalled: [String: String] {
        get { dict("standaloneInstalled") }
        set { UserDefaults.standard.set(newValue, forKey: "standaloneInstalled") }
    }
    static var standaloneFailed: [String: String] {
        get { dict("standaloneFailedTwice") }
        set { UserDefaults.standard.set(newValue, forKey: "standaloneFailedTwice") }
    }

    static func findXctestrun() -> String? {
        if let p = IPhoneManager.shared.config.xctestrun, FileManager.default.fileExists(atPath: p) { return p }
        let products = buildDir.appendingPathComponent("Build/Products")
        let files = (try? FileManager.default.contentsOfDirectory(atPath: products.path)) ?? []
        return files.filter { $0.hasSuffix(".xctestrun") && $0.contains("iphoneos") }
            .sorted().last.map { products.appendingPathComponent($0).path }
    }
}
