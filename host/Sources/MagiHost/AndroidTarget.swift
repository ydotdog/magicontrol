import Foundation
import CoreImage
import CoreVideo

/// How adb currently reaches a phone.
struct AndroidLink: Equatable {
    var adbSerial: String       // what `adb -s` takes: the USB serial, or ip:port over Wi-Fi
    var wifi: Bool
    var state: String           // device | unauthorized | offline | …
}

/// Capture groups of every match of `pattern` in `text`.
private func rx(_ pattern: String, _ text: String) -> [[String]] {
    guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
    let ns = text as NSString
    return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { m in
        (1..<m.numberOfRanges).map { m.range(at: $0).location == NSNotFound ? "" : ns.substring(with: m.range(at: $0)) }
    }
}

// MARK: - discovery

/// Watches `adb devices` and keeps an AndroidTarget per phone. A phone is known by its hardware
/// serial, so the same phone on USB and on Wi-Fi is one target (USB wins while plugged in).
final class AndroidManager {
    static let shared = AndroidManager()
    private var targets: [String: AndroidTarget] = [:]       // hubQueue
    private var identity: [String: String] = [:]             // adb serial → hardware serial (scanQueue)
    private var lastConnect: [String: Date] = [:]            // scanQueue
    private var timer: DispatchSourceTimer?
    private let scanQueue = DispatchQueue(label: "android.scan")
    private let connectQueue = DispatchQueue(label: "android.connect")

    func start() {
        guard ADB.path != nil else {
            Log.info("adb not found — Android phones are off (brew install android-platform-tools)")
            return
        }
        hubQueue.async {
            for k in IPhoneManager.shared.config.androidDevices ?? [] { _ = self.target(k.serial, name: k.name, model: k.model) }
        }
        let t = DispatchSource.makeTimerSource(queue: scanQueue)
        t.schedule(deadline: .now() + 0.5, repeating: 4)
        t.setEventHandler { [weak self] in self?.scan() }
        t.resume()
        timer = t
    }

    func rescan() { scanQueue.async { self.scan() } }

    func shutdownAll() {
        hubQueue.sync { for t in targets.values { t.shutdown() } }
    }

    /// hubQueue only.
    private func target(_ serial: String, name: String, model: String) -> AndroidTarget {
        if let t = targets[serial] { return t }
        let id = "android-" + serial
        let t = AndroidTarget(serial: serial, name: name, model: model,
                              enabled: !IPhoneManager.shared.config.disabledDevices.contains(id))
        targets[serial] = t
        Hub.shared.add(t)
        return t
    }

    /// Remember a phone (hubQueue only), so it is listed while away and found again over Wi-Fi.
    func remember(_ k: AndroidKnown) {
        var list = IPhoneManager.shared.config.androidDevices ?? []
        if let i = list.firstIndex(where: { $0.serial == k.serial }) {
            var merged = k
            if merged.ip == nil { merged.ip = list[i].ip }
            guard list[i] != merged else { return }
            list[i] = merged
        } else {
            list.append(k)
        }
        IPhoneManager.shared.config.androidDevices = list
        IPhoneManager.shared.config.save()
    }

    private func scan() {
        let out = ADB.run(["devices"], timeout: 10).out
        var links: [String: AndroidLink] = [:]
        var present = Set<String>()
        for line in out.split(whereSeparator: \.isNewline) {
            let f = line.split(whereSeparator: { $0 == "\t" || $0 == " " })
            guard f.count >= 2, !line.hasPrefix("List of"), !line.hasPrefix("*") else { continue }
            let adbSerial = String(f[0])
            let state = f[1...].joined(separator: " ")
            let wifi = adbSerial.contains(":") || adbSerial.contains("._adb")
            present.insert(adbSerial)
            // Testing aid: MAGI_ANDROID_WIFI_ONLY=1 ignores USB so the Wi-Fi path runs with the cable in.
            if !wifi, ProcessInfo.processInfo.environment["MAGI_ANDROID_WIFI_ONLY"] == "1" { continue }
            if wifi && state != "device" {
                // A dead Wi-Fi entry only gets in the way of reconnecting.
                ADB.run(["disconnect", adbSerial], timeout: 5)
                identity[adbSerial] = nil
                continue
            }
            var serial: String?
            if state == "device" {
                serial = identity[adbSerial]
                if serial == nil {
                    let s = ADB.shell(adbSerial, "getprop ro.serialno", timeout: 6).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !s.isEmpty, !s.contains(" ") { identity[adbSerial] = s; serial = s }
                }
            } else {
                serial = adbSerial
            }
            guard let serial else { continue }
            let link = AndroidLink(adbSerial: adbSerial, wifi: wifi, state: state)
            if let have = links[serial] {
                let better = (have.state != "device" && state == "device") || (have.wifi && !wifi && state == "device")
                if !better { continue }
            }
            links[serial] = link
        }
        identity = identity.filter { present.contains($0.key) }

        let known = hubQueue.sync { IPhoneManager.shared.config.androidDevices ?? [] }
        for k in known where links[k.serial] == nil {
            guard let ip = k.ip, Date().timeIntervalSince(lastConnect[k.serial] ?? .distantPast) > 20 else { continue }
            lastConnect[k.serial] = Date()
            connectQueue.async {
                var r = ADB.run(["connect", "\(ip):5555"], timeout: 6)
                if !r.out.contains("connected to"), let port = AdbRelay.port(for: ip) {
                    // adb itself may not be allowed onto the LAN (see AdbRelay); go through us.
                    ADB.run(["disconnect", "\(ip):5555"], timeout: 5)
                    r = ADB.run(["connect", "127.0.0.1:\(port)"], timeout: 8)
                }
                if r.out.contains("connected to") { self.rescan() }
            }
        }

        hubQueue.async {
            for (serial, link) in links {
                self.target(serial, name: "Android", model: "Android").update(link: link)
            }
            for (serial, t) in self.targets where links[serial] == nil { t.update(link: nil) }
        }
    }
}

// MARK: - target

/// An Android phone driven through adb + the scrcpy server (see Scrcpy.swift).
///
/// The phone's own H.264 is decoded here and encoded again by the same `VideoEncoder` every other
/// target uses, so viewers get key frames on request, the bitrate that follows their connection and
/// HEVC — and a foldable switching screens is just a picture that changes size.
final class AndroidTarget: Target {
    let id: String
    let serial: String
    private var name: String
    private var model: String
    private var link: AndroidLink?
    private var status = "offline"
    private var detail = AndroidTarget.awayText
    private var size = CGSize(width: 1080, height: 2340)
    /// The phone's details are known and it can be streamed.
    private var ready = false
    private var preparing = false
    private var request = StreamRequest()
    private var demand: StreamDemand { request.demand }
    private var session: ScrcpySession?
    private var sessionGen = 0
    private var failures = 0
    private var retryDelay: TimeInterval = 1
    private var linger: DispatchWorkItem?
    private var wakePending = false
    private let stream: AndroidStream
    /// Blocking adb commands, one at a time.
    private let work = DispatchQueue(label: "android.adb", qos: .userInitiated)
    /// Taps and swipes from apps that send whole gestures: played back as touch events over time.
    private let gestures = DispatchQueue(label: "android.gesture", qos: .userInteractive)

    // Foldables: the device-state ids of "closed" and "opened" (nil on ordinary phones).
    private var foldClosed: Int?
    private var foldOpened: Int?
    private var fold: String?
    private var foldForced = false

    private var awake = true
    private var locked = false
    private var pollTimer: DispatchSourceTimer?
    private var polling = false
    private var autoUnlockAt = Date.distantPast
    private var autoUnlockBroken = false
    /// The person locked it from the app: leave it locked until they ask for it back.
    private var userLocked = false
    private var secure = true
    private var foldHoldUntil = Date.distantPast
    private var unlocking = false

    var enabled: Bool

    private static let awayText = "没连上。用数据线接到 Mac（需打开 USB 调试），或让它和 Mac 在同一个 Wi-Fi 下"

    init(serial: String, name: String, model: String, enabled: Bool) {
        self.id = "android-" + serial
        self.serial = serial
        self.name = name
        self.model = model
        self.enabled = enabled
        self.stream = AndroidStream(id: id, name: name)
        if !enabled { status = "disabled"; detail = "已暂停（点开可启动）" }
    }

    var info: TargetInfo {
        TargetInfo(id: id, kind: "android", name: name, model: model, status: status, detail: detail,
                   width: size.width, height: size.height, connection: link?.wifi == true ? "wifi" : "wired",
                   fold: fold, foldForced: fold == nil ? nil : foldForced)
    }

    private func set(_ s: String, _ d: String) {
        guard status != s || detail != d else { return }
        status = s; detail = d
        Log.info("[\(name)] \(s): \(d)")
        Hub.shared.targetChanged()
    }

    private func refreshStatus() {
        guard enabled else { set("disabled", "已暂停（点开可启动）"); return }
        guard let link else { set("offline", Self.awayText); return }
        switch link.state {
        case "device":
            if ready { set("idle", link.wifi ? "Wi-Fi 已连接" : "USB 已连接") } else { set("starting", "正在连接这台手机…") }
        case "unauthorized":
            set("error", "请在手机上点「允许 USB 调试」（勾选“始终允许”）")
        case "offline":
            set("offline", "手机没有回应，重新插一下数据线试试")
        default:
            set("error", "adb 无法使用这台手机（\(link.state)）")
        }
    }

    // MARK: lifecycle (hubQueue)

    func update(link l: AndroidLink?) {
        guard l != link else { return }
        let old = link
        link = l
        if old?.adbSerial != l?.adbSerial || l?.state != "device" {
            stopSession()
            ready = false
        }
        Hub.shared.targetChanged()
        guard enabled else { return }
        refreshStatus()
        if l?.state == "device", !ready { prepare() }
    }

    /// Reads what the phone is (name, screen, fold states) and makes it reachable over Wi-Fi.
    private func prepare() {
        guard !preparing, let link, link.state == "device" else { return }
        preparing = true
        let adb = link.adbSerial
        let allowWifi = IPhoneManager.shared.config.androidWifi != false
        work.async {
            func prop(_ k: String) -> String { ADB.shell(adb, "getprop \(k)", timeout: 6).trimmingCharacters(in: .whitespacesAndNewlines) }
            let maker = prop("ro.product.manufacturer")
            let modelName = prop("ro.product.model")
            var deviceName = ADB.shell(adb, "settings get global device_name", timeout: 6).trimmingCharacters(in: .whitespacesAndNewlines)
            if deviceName.isEmpty || deviceName == "null" || deviceName.contains("\n") { deviceName = modelName }
            let wm = ADB.shell(adb, "wm size", timeout: 6)
            let states = ADB.shell(adb, "cmd device_state print-states", timeout: 6)
            var ip: String?
            if !link.wifi {
                let addr = ADB.shell(adb, "ip -f inet addr show wlan0", timeout: 6)
                ip = rx(#"inet (\d+\.\d+\.\d+\.\d+)"#, addr).first?[0]
                // adb over Wi-Fi, so the phone stays controllable after the cable is pulled. It lasts
                // until the phone reboots; only this Mac (already trusted by the phone) can use it.
                if allowWifi, ip != nil, prop("service.adb.tcp.port") != "5555" {
                    Log.info("[\(deviceName)] switching on adb over Wi-Fi")
                    ADB.run(["-s", adb, "tcpip", "5555"], timeout: 10)
                    ADB.run(["-s", adb, "wait-for-device"], timeout: 12)
                }
            }
            let st = Self.readState(adb)
            hubQueue.async {
                self.preparing = false
                guard self.link == link else { if self.link?.state == "device" { self.prepare() }; return }
                guard !modelName.isEmpty else {
                    // adb answered nothing: try again shortly.
                    hubQueue.asyncAfter(deadline: .now() + 3) { if !self.ready { self.prepare() } }
                    return
                }
                self.name = deviceName
                self.model = maker.isEmpty ? modelName : "\(maker.prefix(1).uppercased())\(maker.dropFirst()) \(modelName)"
                self.stream.name = deviceName
                if self.session == nil, let s = Self.parseSize(wm) { self.size = s }
                (self.foldClosed, self.foldOpened) = Self.parseFoldStates(states)
                AndroidManager.shared.remember(AndroidKnown(serial: self.serial, name: self.name, model: self.model, ip: ip))
                self.ready = true
                self.failures = 0
                self.retryDelay = 1
                self.apply(st)
                self.refreshStatus()
                Hub.shared.targetChanged()
                Log.info("[\(self.name)] ready: \(self.model), \(link.wifi ? "Wi-Fi" : "USB")\(self.foldClosed != nil ? ", foldable" : "")")
                self.applyStream()
            }
        }
    }

    func shutdown() {
        linger?.cancel(); linger = nil
        stopSession()
        pollTimer?.cancel(); pollTimer = nil
    }

    private func stopSession() {
        sessionGen += 1
        session?.stop()
        session = nil
        stream.reset()
    }

    private func startSession() {
        guard session == nil, enabled, ready, let link, link.state == "device" else { return }
        sessionGen += 1
        let gen = sessionGen
        var opts = ScrcpySession.Options()
        if link.wifi { opts.bitrate = 8_000_000 }
        let s = ScrcpySession(serial: link.adbSerial, name: name, options: opts)
        s.onSize = { [weak self] w, h in
            hubQueue.async {
                guard let self, gen == self.sessionGen else { return }
                self.failures = 0
                self.retryDelay = 1
                self.refreshStatus()
                let n = CGSize(width: w, height: h)
                if n != self.size { self.size = n; Hub.shared.targetChanged() }
                if self.wakePending, self.demand == .live { self.wakePending = false; self.session?.press(.wakeup) }
                self.poll()
            }
        }
        let stream = self.stream
        s.onFrame = { stream.push($0) }
        s.onClosed = { [weak self] why in
            hubQueue.async {
                guard let self, gen == self.sessionGen else { return }
                self.session = nil
                self.stream.reset()
                self.failures += 1
                if self.failures >= 3, self.enabled, self.link?.state == "device" { self.set("error", why) }
                let delay = self.retryDelay
                self.retryDelay = min(self.retryDelay * 2, 10)
                hubQueue.asyncAfter(deadline: .now() + delay) {
                    if self.session == nil, self.demand != .none { self.startSession() }
                }
            }
        }
        session = s
        s.start()
    }

    // MARK: streaming

    func setDemand(_ r: StreamRequest) {
        let wasLive = demand == .live
        request = r
        applyStream()
        if r.demand == .live && !wasLive {
            // Someone opened it: light the screen up (thumbnails alone never do).
            if let s = session, s.videoSize.0 > 0 { s.press(.wakeup) } else { wakePending = true }
            autoUnlockAt = .distantPast
            userLocked = false
            hubQueue.asyncAfter(deadline: .now() + 0.6) { self.poll() }
        }
    }

    func requestKeyframe() { stream.requestKeyframe() }
    func reportCongestion() { stream.reportCongestion() }

    private func applyStream() {
        linger?.cancel(); linger = nil
        guard enabled, ready, link?.state == "device" else { return }
        let r = request
        var mode = PhoneStream.Mode()
        if r.demand == .live {
            mode.live = true
            mode.jpegLive = r.jpegLive || !r.video
            let bitrate: Int
            switch r.quality {
            case .low: bitrate = 3_000_000; mode.jpegScale = 0.35; mode.jpegQuality = 0.4
            case .balanced: bitrate = 6_000_000; mode.jpegScale = 0.5; mode.jpegQuality = 0.5
            case .high: bitrate = 10_000_000; mode.jpegScale = 0.75; mode.jpegQuality = 0.6
            }
            if r.video {
                mode.video = VideoEncoder.Settings(hevc: r.hevc, fps: 60, maxBitrate: r.hevc ? bitrate * 3 / 4 : bitrate)
            }
        }
        stream.setMode(mode)
        if r.demand == .none {
            // Keep the session for a moment: people flip between screens, and starting takes a second.
            let w = DispatchWorkItem { [weak self] in
                guard let self, self.demand == .none else { return }
                self.stopSession()
                self.pollTimer?.cancel(); self.pollTimer = nil
            }
            linger = w
            hubQueue.asyncAfter(deadline: .now() + 20, execute: w)
            return
        }
        if session == nil { startSession() }
        if pollTimer == nil {
            let t = DispatchSource.makeTimerSource(queue: hubQueue)
            t.schedule(deadline: .now() + 3, repeating: 3)
            t.setEventHandler { [weak self] in self?.poll() }
            t.resume()
            pollTimer = t
        }
    }

    // MARK: phone state (screen on, locked, folded)

    struct PhoneState {
        var awake = true
        var locked = false
        var secure = true
        var foldState: Int?
        var foldForced = false
    }

    /// One round trip to the phone. Runs on any queue (blocking).
    static func readState(_ adb: String) -> PhoneState {
        let out = ADB.shell(adb, "dumpsys power | grep -m1 mWakefulness=; echo ==; dumpsys window policy | grep -m4 -iE 'mIsShowing=|showing=|^ *secure='; echo ==; cmd device_state state 2>&1", timeout: 8)
        let parts = out.components(separatedBy: "==")
        var st = PhoneState()
        guard parts.count >= 3 else { return st }
        st.awake = !parts[0].contains("mWakefulness=") || parts[0].contains("Awake")
        if let m = rx(#"(?i)showing=(true|false)"#, parts[1]).first { st.locked = m[0].lowercased() == "true" }
        if let m = rx(#"(?m)^\s*secure=(true|false)"#, parts[1]).first { st.secure = m[0] == "true" }
        let fold = parts[2...].joined(separator: "==")
        if let m = rx(#"Committed state:[^\n]*?identifier=(\d+)"#, fold).first { st.foldState = Int(m[0]) }
        if let m = rx(#"Override state:\s*([^\n]*)"#, fold).first { st.foldForced = m[0].contains("identifier=") }
        return st
    }

    static func parseSize(_ wm: String) -> CGSize? {
        // "Physical size: 1768x2208", possibly followed by "Override size: …" which wins.
        var result: CGSize?
        for m in rx(#"size:\s*(\d+)x(\d+)"#, wm) {
            if let w = Double(m[0]), let h = Double(m[1]), w > 0, h > 0 { result = CGSize(width: w, height: h) }
        }
        return result
    }

    /// (closed, opened) device-state ids from `cmd device_state print-states`; nil when not a foldable.
    static func parseFoldStates(_ out: String) -> (Int?, Int?) {
        var closed: Int?, opened: Int?
        for m in rx(#"identifier=(\d+),\s*name='?([A-Za-z_]+)"#, out) {
            guard let id = Int(m[0]) else { continue }
            let n = m[1].uppercased()
            if n.contains("HALF") || n.contains("REAR") || n.contains("CONCURRENT") || n.contains("TENT") || n.contains("FLEX") { continue }
            if closed == nil, n.contains("CLOSE") || n == "FOLDED" { closed = id }
            if opened == nil, n.hasPrefix("OPEN") || n == "UNFOLDED" { opened = id }
        }
        guard closed != nil, opened != nil else { return (nil, nil) }
        return (closed, opened)
    }

    private func apply(_ st: PhoneState) {
        awake = st.awake
        locked = st.locked
        secure = st.secure
        if !locked { userLocked = false }
        // Just after a fold/unfold request an older reading may still say the previous state.
        guard Date() >= foldHoldUntil else { return }
        var f: String?
        if foldClosed != nil, let cur = st.foldState { f = cur == foldClosed ? "folded" : "unfolded" }
        if f != fold || (f != nil && st.foldForced != foldForced) {
            fold = f
            foldForced = st.foldForced
            Hub.shared.targetChanged()
        }
    }

    private func poll() {
        guard !polling, ready, let adb = link?.adbSerial, link?.state == "device" else { return }
        polling = true
        work.async {
            let st = Self.readState(adb)
            hubQueue.async {
                self.polling = false
                self.apply(st)
                self.autoUnlockIfNeeded()
            }
        }
    }

    // MARK: unlock

    /// Wake → bring up the PIN pad → type → confirm. Returns whether the phone ended up unlocked.
    private static func runUnlock(_ adb: String, _ code: String?) -> Bool {
        var st = readState(adb)
        if st.awake && !st.locked { return true }
        ADB.shell(adb, "input keyevent KEYCODE_WAKEUP; wm dismiss-keyguard")
        Thread.sleep(forTimeInterval: 0.8)
        st = readState(adb)
        if !st.locked { return true }       // it only needed a swipe
        guard let code else { return false }
        // One shell word: single quotes around it, spaces the way `input text` wants them.
        let quoted = "'" + code.replacingOccurrences(of: "'", with: "'\\''").replacingOccurrences(of: " ", with: "%s") + "'"
        ADB.shell(adb, "input text \(quoted)")
        Thread.sleep(forTimeInterval: 0.7)
        if readState(adb).locked {
            ADB.shell(adb, "input keyevent KEYCODE_ENTER")
            Thread.sleep(forTimeInterval: 1.0)
        }
        return !readState(adb).locked
    }

    /// A wrong saved code is tried once, never in a loop (Android locks out after a few failures).
    private func autoUnlockIfNeeded() {
        guard request.mayAutoUnlock, demand == .live, locked, !unlocking, !autoUnlockBroken, !userLocked,
              Date().timeIntervalSince(autoUnlockAt) > 15,
              let adb = link?.adbSerial else { return }
        // No PIN on the phone: waking it and dismissing the lock screen is all it takes.
        let code = PasscodeStore.load(id)
        guard code != nil || !secure else { return }
        autoUnlockAt = Date()
        unlocking = true
        work.async {
            let ok = Self.runUnlock(adb, code)
            Log.info("[\(self.name)] auto-unlock \(ok ? "ok" : "failed — paused until a new passcode is entered")")
            hubQueue.async {
                self.unlocking = false
                if ok { self.locked = false } else if code != nil { self.autoUnlockBroken = true }
            }
        }
    }

    // MARK: input

    private func num(_ e: [String: Any], _ k: String) -> Double { min(max((e[k] as? NSNumber)?.doubleValue ?? 0, 0), 1) }

    func handleInput(_ e: [String: Any]) {
        guard let k = e["k"] as? String else { return }
        if k == "unlockCode" || k == "forgetCode" { handleCode(k, e); return }
        guard let s = session else { return }
        switch k {
        case "touch":
            // Fingers as they move — the phone sees a real touch, so every gesture works as on the glass.
            var x = num(e, "x"), y = num(e, "y")
            let pointer = (e["id"] as? NSNumber)?.uint64Value ?? 0
            switch e["a"] as? String ?? "" {
            case "down":
                if !awake { s.press(.wakeup); awake = true }
                // Starting right at the rim is how Android's edge gestures (home, back) begin.
                if x < 0.02 { x = 0 } else if x > 0.98 { x = 1 }
                if y > 0.975 { y = 1 }
                s.touch(.down, x: x, y: y, pointer: pointer)
            case "move": s.touch(.move, x: x, y: y, pointer: pointer)
            case "up": s.touch(.up, x: x, y: y, pointer: pointer)
            case "cancel": s.touch(.cancel, x: x, y: y, pointer: pointer)
            default: break
            }
        case "tap":
            let x = num(e, "x"), y = num(e, "y")
            if !awake { s.press(.wakeup); awake = true }
            gestures.async {
                s.touch(.down, x: x, y: y)
                Thread.sleep(forTimeInterval: 0.05)
                s.touch(.up, x: x, y: y)
            }
        case "longpress":
            let x = num(e, "x"), y = num(e, "y")
            let dur = min(max((e["dur"] as? NSNumber)?.doubleValue ?? 0.8, 0.3), 5)
            gestures.async {
                s.touch(.down, x: x, y: y)
                Thread.sleep(forTimeInterval: dur)
                s.touch(.up, x: x, y: y)
            }
        case "swipe":
            var x1 = num(e, "x1"), y1 = num(e, "y1")
            let x2 = num(e, "x2"), y2 = num(e, "y2")
            if y1 > 0.95, y2 < y1 - 0.02 { y1 = 1 } else if y1 < 0.04, y2 > y1 + 0.02 { y1 = 0 }
            if x1 < 0.04, x2 > x1 + 0.03 { x1 = 0 } else if x1 > 0.96, x2 < x1 - 0.03 { x1 = 1 }
            let ms = min(max((e["ms"] as? NSNumber)?.doubleValue ?? 200, 40), 3000)
            let hold = min(max((e["hold"] as? NSNumber)?.doubleValue ?? 0, 0), 3000)
            gestures.async {
                let steps = max(2, Int(ms / 8))
                s.touch(.down, x: x1, y: y1)
                for i in 1...steps {
                    Thread.sleep(forTimeInterval: ms / 1000 / Double(steps))
                    let t = Double(i) / Double(steps)
                    s.touch(.move, x: x1 + (x2 - x1) * t, y: y1 + (y2 - y1) * t)
                }
                if hold > 0 { Thread.sleep(forTimeInterval: hold / 1000) }
                s.touch(.up, x: x2, y: y2)
            }
        case "text":
            guard let text = e["s"] as? String, !text.isEmpty else { return }
            s.type(text)
        case "key":
            switch e["key"] as? String ?? "" {
            case "home": s.press(.home)
            case "back": s.press(.back)
            case "appswitcher": s.press(.appSwitch)
            case "menu": s.press(.menu)
            case "lock": userLocked = true; s.press(.sleep)
            case "unlock", "wake": userLocked = false; autoUnlockAt = .distantPast; s.press(.wakeup)
            case "power": s.press(.power)
            case "volup": s.press(.volumeUp)
            case "voldown": s.press(.volumeDown)
            case "return", "enter": s.press(.enter)
            case "backspace": s.press(.del)
            case "notifications": s.panel(.notifications)
            case "controlcenter": s.panel(.settings)
            case "collapse": s.panel(.collapse)
            default: break
            }
            hubQueue.asyncAfter(deadline: .now() + 0.5) { self.poll() }
        default:
            break
        }
    }

    private func handleCode(_ k: String, _ e: [String: Any]) {
        if k == "forgetCode" {
            PasscodeStore.delete(id)
            Log.info("[\(name)] saved passcode removed")
            return
        }
        guard let code = e["s"] as? String, !code.isEmpty, let adb = link?.adbSerial, link?.state == "device" else { return }
        let remember = (e["remember"] as? Bool) ?? true
        let id = self.id
        unlocking = true
        work.async {
            let ok = Self.runUnlock(adb, code)
            if remember && ok { PasscodeStore.save(code, for: id) }
            Log.info("[\(self.name)] unlock \(ok ? "ok" : "failed")\(remember && ok ? ", passcode saved on Mac" : "")")
            hubQueue.async {
                self.unlocking = false
                if ok { self.autoUnlockBroken = false; self.userLocked = false; self.locked = false }
            }
        }
    }

    func screenshot(_ done: @escaping (Data?, String?) -> Void) {
        guard let adb = link?.adbSerial, link?.state == "device" else { done(nil, "设备未连接"); return }
        DispatchQueue.global(qos: .userInitiated).async {
            // Phones with two screens print a warning before the picture; the PNG starts at its magic.
            if let d = ADB.data(["-s", adb, "exec-out", "screencap", "-p"]),
               let r = d.range(of: Data([0x89, 0x50, 0x4E, 0x47])), d.count - r.lowerBound > 100 {
                done(d.subdata(in: r.lowerBound..<d.count), nil)
            } else { done(nil, "截图失败") }
        }
    }

    func control(_ action: String) {
        switch action {
        case "start":
            enabled = true
            IPhoneManager.shared.setEnabled(id, true)
            refreshStatus()
            if link?.state == "device" { if ready { applyStream() } else { prepare() } }
            AndroidManager.shared.rescan()
        case "stop":
            enabled = false
            IPhoneManager.shared.setEnabled(id, false)
            shutdown()
            refreshStatus()
        case "restart":
            Log.info("[\(name)] user restart")
            enabled = true
            IPhoneManager.shared.setEnabled(id, true)
            stopSession()
            failures = 0
            retryDelay = 1
            ready = false
            refreshStatus()
            if link?.state == "device" { prepare() }
            AndroidManager.shared.rescan()
        case "fold", "unfold", "foldauto":
            guard let adb = link?.adbSerial, link?.state == "device", let closed = foldClosed, let opened = foldOpened else { return }
            let arg = action == "fold" ? "\(closed)" : action == "unfold" ? "\(opened)" : "reset"
            Log.info("[\(name)] \(action)")
            if action != "foldauto" {
                // Show the choice at once; the next poll confirms it.
                fold = action == "fold" ? "folded" : "unfolded"
                foldForced = true
                foldHoldUntil = Date().addingTimeInterval(3)
                Hub.shared.targetChanged()
            }
            work.async {
                let out = ADB.shell(adb, "cmd device_state state \(arg) 2>&1; input keyevent KEYCODE_WAKEUP")
                if !out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { Log.info("[\(self.name)] device_state: \(out.trimmingCharacters(in: .whitespacesAndNewlines))") }
                Thread.sleep(forTimeInterval: 0.4)
                let st = Self.readState(adb)
                hubQueue.async { self.foldHoldUntil = .distantPast; self.apply(st) }
            }
        default: break
        }
    }
}

// MARK: - decoded frames → what viewers asked for

/// Same job as `PhoneStream`, but fed with decoded frames. A phone only sends frames when its
/// screen changes, so the last one is kept: a viewer that joins (or asks for a key frame) while the
/// screen is still gets that picture encoded again instead of waiting for the next change.
final class AndroidStream {
    private let id: String
    var name: String
    private let lock = NSLock()
    private var mode = PhoneStream.Mode()
    private var slot: CVPixelBuffer?
    private var busy = false
    private var encoder: VideoEncoder?
    private var videoFailed = false
    private var last: CVPixelBuffer?
    private var lastAt = Date.distantPast
    private var posterDue = false
    private let queue = DispatchQueue(label: "android.stream", qos: .userInteractive)
    private var timer: DispatchSourceTimer?

    // `queue` only
    private lazy var ciContext = CIContext(options: [.cacheIntermediates: false])
    private var lastPoster = Date.distantPast

    init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    func setMode(_ m: PhoneStream.Mode) {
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
        if timer == nil {
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 0.1, repeating: 0.1)
            t.setEventHandler { [weak self] in self?.tick() }
            t.resume()
            timer = t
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

    /// The stream ended: forget the picture, it may be stale by the time the next one starts.
    func reset() {
        lock.lock()
        slot = nil; last = nil
        lock.unlock()
    }

    /// A decoded frame. Returns immediately; if the Mac falls behind, frames are skipped, not queued.
    func push(_ pb: CVPixelBuffer) {
        lock.lock()
        slot = pb
        let start = !busy
        if start { busy = true }
        lock.unlock()
        if start { queue.async { self.drain() } }
    }

    private func drain() {
        while true {
            lock.lock()
            guard let pb = slot else { busy = false; lock.unlock(); return }
            slot = nil
            last = pb
            lastAt = Date()
            let m = mode
            let enc = encoder
            lock.unlock()
            process(pb, m, enc, repeated: false)
        }
    }

    /// Still screen: serve a pending key frame / thumbnail from the last picture.
    private func tick() {
        lock.lock()
        let pb = last, m = mode, enc = encoder
        let idle = Date().timeIntervalSince(lastAt) > 0.08 && !busy
        lock.unlock()
        guard let pb, idle else { return }
        if m.live {
            if enc?.keyframePending == true { process(pb, m, enc, repeated: true) }
        } else if posterDue, Date().timeIntervalSince(lastPoster) >= 1 {
            poster(pb)
        }
    }

    private func poster(_ pb: CVPixelBuffer) {
        lastPoster = Date()
        posterDue = false
        let w = CGFloat(CVPixelBufferGetWidth(pb))
        if let data = jpegData(pb, scale: min(1, 480 / w), quality: 0.45) {
            Hub.shared.publish(Frame(targetId: id, data: data, live: false))
        }
    }

    private func process(_ pb: CVPixelBuffer, _ m: PhoneStream.Mode, _ enc: VideoEncoder?, repeated: Bool) {
        guard m.live else {
            // Thumbnails: at most one a second, and always the newest picture in the end.
            if Date().timeIntervalSince(lastPoster) >= 1 { poster(pb) } else { posterDue = true }
            return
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
        } else if !repeated, Date().timeIntervalSince(lastPoster) >= 1 {
            poster(pb)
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
