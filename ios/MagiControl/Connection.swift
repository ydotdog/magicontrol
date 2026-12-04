import Foundation
import UIKit
import Combine

struct SavedHost: Codable, Identifiable, Equatable {
    var id: UUID
    var name: String
    var addresses: [String]
    var port: Int
    var token: String
    var lastGoodAddress: String?
    /// MagiHost's remote ID: lets the phone reach the Mac from any network.
    var nodeId: String?

    /// Parses `magicontrol://pair?name=..&a=ip1,ip2&p=7788&t=token`.
    static func fromPairingURL(_ url: URL) -> SavedHost? {
        guard url.scheme == "magicontrol",
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        var q: [String: String] = [:]
        for item in comps.queryItems ?? [] { q[item.name] = item.value }
        guard let token = q["t"], !token.isEmpty else { return nil }
        let addrs = (q["a"] ?? "").split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let node = q["n"].flatMap { $0.isEmpty ? nil : $0 }
        guard !addrs.isEmpty || node != nil else { return nil }
        return SavedHost(id: UUID(), name: q["name"] ?? "Mac", addresses: addrs,
                         port: Int(q["p"] ?? "") ?? 7788, token: token, lastGoodAddress: nil, nodeId: node)
    }
}

struct TargetInfo: Codable, Identifiable, Equatable {
    var id: String
    var kind: String
    var name: String
    var model: String
    var status: String
    var detail: String
    var width: Double
    var height: Double
    var connection: String
    var productType: String?
    var lanIP: String?
    /// Control works, but something on the device should be fixed (the host explains what).
    var hint: String?
    /// Foldable Android phones: "folded" (cover screen) or "unfolded" (inner screen).
    var fold: String?
    /// The fold state was chosen here rather than by the hinge.
    var foldForced: Bool?
    /// An agent task is driving this device right now.
    var agent: Bool?

    var isMac: Bool { kind == "mac" }
    var isAndroid: Bool { kind == "android" }
    /// What "restart" means to the person: WDA on iPhones, the adb link on Android.
    var restartLabel: String { isAndroid ? "重新连接" : "重启 WDA" }
    var aspect: CGFloat { width > 0 && height > 0 ? CGFloat(width / height) : (isMac ? 1.6 : 0.46) }
}

/// A target plus the host connection it belongs to.
struct RemoteTarget: Identifiable, Equatable {
    var info: TargetInfo
    var hostId: UUID
    var hostName: String
    var id: String { hostId.uuidString + "/" + info.id }
}

enum StreamQuality: String, CaseIterable {
    case low, balanced, high
    var label: String { ["low": "流畅", "balanced": "均衡", "high": "清晰"][rawValue]! }
}

/// Everything that happens per frame, kept off the main thread: video goes straight to its
/// decoder, JPEGs are decoded newest-first (a picture that is already out of date is skipped,
/// never queued).
final class StreamRouter: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionWebSocketTask?
    private var videos: [String: VideoStream] = [:]
    private var slots: [String: (data: Data, live: Bool)] = [:]
    private var decoding = false
    private var heard = Date()
    private let decodeQueue = DispatchQueue(label: "decode", qos: .userInteractive)
    /// Called on the decode queue.
    var onImage: ((String, UIImage, Bool) -> Void)?

    func attach(_ t: URLSessionWebSocketTask?) {
        lock.lock(); defer { lock.unlock() }
        task = t
        heard = Date()
        slots.removeAll()
    }

    func noteHeard() {
        lock.lock(); heard = Date(); lock.unlock()
    }

    /// Seconds since the host last sent anything.
    var silence: TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return Date().timeIntervalSince(heard)
    }

    func setVideo(_ id: String, _ v: VideoStream?) {
        lock.lock(); videos[id] = v; lock.unlock()
    }

    func send(_ obj: [String: Any]) {
        lock.lock(); let t = task; lock.unlock()
        t?.send(.string(HostConnection.json(obj))) { _ in }
    }

    /// `[u8 idLen][id][u8 flags][payload]` — flags: 1 live · 2 video · 4 key frame · 8 HEVC.
    func handle(_ d: Data, from t: URLSessionWebSocketTask) {
        guard d.count > 2 else { return }
        let base = d.startIndex
        let idLen = Int(d[base])
        guard d.count > idLen + 2 else { return }
        let id = String(decoding: d[base + 1 ..< base + 1 + idLen], as: UTF8.self)
        let flags = d[base + 1 + idLen]
        let body = base + 2 + idLen
        if flags & 2 != 0 {
            guard d.endIndex - body > 4 else { return }
            let seq = d[body ..< body + 4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            // Tell the host right away: this is how it knows the link is keeping up.
            t.send(.string(HostConnection.json(["t": "ack", "target": id, "seq": seq]))) { _ in }
            lock.lock(); let v = videos[id]; lock.unlock()
            v?.receive(seq: seq, key: flags & 4 != 0, hevc: flags & 8 != 0, payload: d[(body + 4)...])
            return
        }
        lock.lock()
        guard t === task else { lock.unlock(); return }
        slots[id] = (d[body...], flags & 1 != 0)
        let start = !decoding
        if start { decoding = true }
        lock.unlock()
        if start { decodeQueue.async { self.drain() } }
    }

    private func drain() {
        while true {
            lock.lock()
            guard let next = slots.first else { decoding = false; lock.unlock(); return }
            slots[next.key] = nil
            lock.unlock()
            if let img = UIImage(data: next.value.data)?.preparingForDisplay() {
                onImage?(next.key, img, next.value.live)
            }
        }
    }
}

/// One WebSocket connection to a MagiHost running on a Mac.
@MainActor
final class HostConnection: ObservableObject {
    enum State: Equatable { case idle, connecting, connected, failed(String) }

    @Published private(set) var host: SavedHost
    @Published private(set) var state: State = .idle
    @Published private(set) var targets: [TargetInfo] = []
    @Published private(set) var thumbs: [String: UIImage] = [:]
    @Published private(set) var rttMs: Int?
    /// This phone's address as the host sees it.
    @Published private(set) var peerIP: String?
    /// How we reach the Mac right now: "局域网", "远程 · 直连" or "远程 · 中继".
    @Published private(set) var route: String?
    private var viaTunnel = false

    var onHostUpdated: ((SavedHost) -> Void)?

    private var task: URLSessionWebSocketTask?
    private let session: URLSession
    private var subs: [String: (mode: String, quality: StreamQuality)] = [:]
    private var liveHandlers: [String: (UIImage, Bool) -> Void] = [:]
    private let router = StreamRouter()
    private var generation = 0
    private var pingTimer: Timer?
    private var retryWork: DispatchWorkItem?
    private var retryDelay: TimeInterval = 0.5
    private var wantConnected = false

    init(host: SavedHost) {
        self.host = host
        let cfg = URLSessionConfiguration.default
        cfg.waitsForConnectivity = false
        cfg.timeoutIntervalForRequest = 6
        session = URLSession(configuration: cfg)
        router.onImage = { [weak self] id, img, live in
            Task { @MainActor in self?.deliver(id, img, live) }
        }
    }

    func update(host: SavedHost) { self.host = host }

    // MARK: connect

    func connect() {
        wantConnected = true
        if state == .connecting { return }
        if state == .connected { verify(); return }
        attempt()
    }

    /// "Connected" may be stale — a socket usually doesn't survive the app being in the background,
    /// and nobody tells us. Ask the host; if it stays silent, reconnect now instead of showing a
    /// frozen picture.
    private func verify() {
        let gen = generation
        let sent = Date()
        send(["t": "ping", "ts": sent.timeIntervalSince1970 * 1000])
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            // Dead only if nothing at all (not even the pong) arrived since the ping went out.
            guard let self, gen == self.generation, self.state == .connected,
                  self.router.silence >= Date().timeIntervalSince(sent) else { return }
            self.dropped()
        }
    }

    private func dropped() {
        state = .failed("连接已断开，正在重连…")
        retryWork?.cancel()
        retryDelay = 0.5
        if wantConnected { attempt() } else { teardown() }
    }

    func disconnect() {
        wantConnected = false
        retryWork?.cancel()
        teardown()
        state = .idle
    }

    private func teardown() {
        generation += 1
        pingTimer?.invalidate(); pingTimer = nil
        router.attach(nil)
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        rttMs = nil   // a number from the dead link would look like a live measurement
    }

    private var orderedAddresses: [String] {
        var a = host.addresses
        if let good = host.lastGoodAddress, let i = a.firstIndex(of: good) { a.remove(at: i); a.insert(good, at: 0) }
        return a
    }

    /// A finished handshake with the host, not yet adopted as the connection.
    private struct Probe {
        let task: URLSessionWebSocketTask
        let address: String
        let remote: Bool
        var you: String?
        var node: String?
        var denied: String?
    }

    private func attempt() {
        teardown()
        state = .connecting
        let gen = generation
        let addrs = orderedAddresses
        let node = host.nodeId
        let port = host.port
        Task { @MainActor in
            // The remote tunnel is prepared while the local addresses are tried, all of them at
            // once: away from home nobody waits for one dead address after another.
            let remote: Task<Int, Error>? = node.map { id in Task { try await RemoteTunnel.open(id) } }
            var found = await self.race(addrs, port: port, timeout: node == nil ? 4 : 2.5)
            var why = ""
            if found == nil, let remote {
                do {
                    let tunnelPort = try await remote.value
                    if gen == self.generation, self.wantConnected {
                        found = await self.probe("127.0.0.1", port: tunnelPort, remote: true, timeout: 10)
                    }
                } catch {
                    why = error.localizedDescription
                }
            }
            guard gen == self.generation, self.wantConnected else { found?.task.cancel(); return }
            if let found {
                self.adopt(found, gen: gen)
                return
            }
            if node == nil {
                self.state = .failed("连不上 \(self.host.name)。请确认 Mac 上 MagiHost 正在运行、手机和 Mac 在同一网络。连上一次后，以后在任何网络都能远程连接。")
            } else {
                self.state = .failed("连不上 \(self.host.name)。请确认 Mac 开着、没有睡眠、MagiHost 在运行，并且能上网。" + (why.isEmpty ? "" : "\n（\(why)）"))
            }
            self.scheduleRetry()
        }
    }

    /// Tries every address at the same time and keeps the first that answers. The address that
    /// worked last time gets a small head start so it wins when several are good.
    private func race(_ addrs: [String], port: Int, timeout: Double) async -> Probe? {
        await withTaskGroup(of: Probe?.self) { group in
            for (i, addr) in addrs.enumerated() {
                group.addTask { @MainActor in
                    if i > 0 { try? await Task.sleep(nanoseconds: 120_000_000) }
                    if Task.isCancelled { return nil }
                    return await self.probe(addr, port: port, remote: false, timeout: timeout)
                }
            }
            var winner: Probe?
            for await result in group {
                guard let result else { continue }
                if winner == nil {
                    winner = result
                    group.cancelAll()
                } else {
                    result.task.cancel()
                }
            }
            return winner
        }
    }

    private func hostPart(_ addr: String) -> String {
        addr.contains(":") && !addr.contains(".") ? "[\(addr)]" : addr
    }

    private func probe(_ addr: String, port: Int, remote: Bool, timeout: Double) async -> Probe? {
        guard let url = URL(string: "ws://\(hostPart(addr)):\(port)/") else { return nil }
        let t = session.webSocketTask(with: url)
        t.maximumMessageSize = 16 * 1024 * 1024
        t.resume()
        // "video": this app can show hardware video, in order of preference.
        let hello: [String: Any] = ["t": "hello", "token": host.token, "client": "ios", "video": ["hevc", "h264"]]
        do {
            let first = try await withTimeout(seconds: timeout) {
                try await t.send(.string(Self.json(hello)))
                return try await t.receive()
            }
            guard case .string(let s) = first, let obj = Self.parse(s) else { t.cancel(); return nil }
            var p = Probe(task: t, address: addr, remote: remote)
            switch obj["t"] as? String {
            case "welcome":
                p.you = (obj["you"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                p.node = (obj["node"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            case "error":
                p.denied = obj["msg"] as? String ?? "认证失败"
            default:
                t.cancel()
                return nil
            }
            return p
        } catch {
            t.cancel()
            return nil
        }
    }

    private func adopt(_ p: Probe, gen: Int) {
        if let denied = p.denied {
            // A bad token will not get better by retrying.
            p.task.cancel()
            state = .failed(denied)
            return
        }
        task = p.task
        router.attach(p.task)
        if !p.remote { peerIP = p.you }
        if let n = p.node, n != host.nodeId {
            // Learned the Mac's remote ID: from now on it's reachable from any network.
            host.nodeId = n
            onHostUpdated?(host)
        }
        state = .connected
        NotificationCenter.default.post(name: .hostConnected, object: self)
        retryDelay = 0.5
        viaTunnel = p.remote
        updateRoute()
        if !p.remote, host.lastGoodAddress != p.address {
            host.lastGoodAddress = p.address
            onHostUpdated?(host)
        }
        for (id, s) in subs { sendSub(id, s.mode, s.quality) }
        startPing()
        receiveLoop(p.task, gen: gen)
    }

    private func scheduleRetry() {
        guard wantConnected else { return }
        retryWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.wantConnected, self.state != .connected else { return }
                self.attempt()
            }
        }
        retryWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + retryDelay, execute: w)
        retryDelay = min(retryDelay * 2, 15)
    }

    /// Runs on the socket's own queue: pictures never wait for the main thread.
    nonisolated private func receiveLoop(_ t: URLSessionWebSocketTask, gen: Int) {
        t.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure:
                Task { @MainActor in
                    guard gen == self.generation else { return }
                    self.state = .failed("连接已断开，正在重连…")
                    self.teardown()
                    self.scheduleRetry()
                }
            case .success(let msg):
                self.router.noteHeard()
                switch msg {
                case .data(let d): self.router.handle(d, from: t)
                case .string(let s):
                    Task { @MainActor in
                        if gen == self.generation { self.handleText(s) }
                    }
                @unknown default: break
                }
                self.receiveLoop(t, gen: gen)
            }
        }
    }

    private func startPing() {
        pingTimer?.invalidate()
        pingTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.state == .connected else { return }
                // The host answers every ping, so a long silence means the link is dead even
                // though the socket hasn't noticed yet.
                if self.router.silence > 8 { self.dropped(); return }
                self.send(["t": "ping", "ts": Date().timeIntervalSince1970 * 1000])
                self.updateRoute()
            }
        }
    }

    private func updateRoute() {
        let now: String
        if viaTunnel, let id = host.nodeId {
            switch RemoteTunnel.route(id)?.0 {
            case .direct: now = "远程 · 直连"
            case .relay: now = "远程 · 中继"
            case nil: now = "远程"
            }
        } else {
            now = "局域网"
        }
        // Publishing an unchanged value would still redraw every screen that shows this connection.
        if route != now { route = now }
    }

    // MARK: messages

    private func handleText(_ s: String) {
        guard let obj = Self.parse(s), let type = obj["t"] as? String else { return }
        switch type {
        case "targets":
            if let arr = obj["targets"], let data = try? JSONSerialization.data(withJSONObject: arr),
               let infos = try? JSONDecoder().decode([TargetInfo].self, from: data) {
                targets = infos
            }
        case "pong":
            if let ts = obj["ts"] as? Double {
                let ms = max(0, Int(Date().timeIntervalSince1970 * 1000 - ts))
                if rttMs != ms { rttMs = ms }
            }
        case "shot":
            if let req = obj["req"] as? Int, let cb = shotCallbacks.removeValue(forKey: req) {
                if let b64 = obj["data"] as? String, let data = Data(base64Encoded: b64) { cb(data, nil) }
                else { cb(nil, obj["error"] as? String ?? "截屏失败") }
            }
        case "agent":
            NotificationCenter.default.post(name: .agentEvent, object: self, userInfo: obj)
        case "error":
            state = .failed(obj["msg"] as? String ?? "错误")
        default: break
        }
    }

    private func deliver(_ id: String, _ img: UIImage, _ live: Bool) {
        if let h = liveHandlers[id] {
            h(img, live)
            // Keep the thumbnail roughly fresh without re-rendering the grid every frame.
            if thumbs[id] == nil { thumbs[id] = img }
            pendingThumb[id] = img
        } else {
            thumbs[id] = img
        }
    }

    private var pendingThumb: [String: UIImage] = [:]

    // MARK: API

    func subscribe(_ id: String, mode: String, quality: StreamQuality = .balanced) {
        if mode == "off" { subs[id] = nil } else { subs[id] = (mode, quality) }
        sendSub(id, mode, quality)
    }

    private func sendSub(_ id: String, _ mode: String, _ quality: StreamQuality) {
        send(["t": "sub", "target": id, "mode": mode, "quality": quality.rawValue])
    }

    /// `h` gets every decoded JPEG for the target; the flag says whether it is part of a live
    /// stream (as opposed to a thumbnail / first picture while video is starting).
    func setLiveHandler(_ id: String, _ h: ((UIImage, Bool) -> Void)?) {
        liveHandlers[id] = h
        if h == nil, let img = pendingThumb.removeValue(forKey: id) { thumbs[id] = img }
    }

    /// Where this target's hardware video goes while its screen is open.
    func setVideo(_ id: String, _ v: VideoStream?) {
        if let v {
            let router = router
            v.requestKey = { router.send(["t": "key", "target": id]) }
        }
        router.setVideo(id, v)
    }

    func input(_ id: String, _ e: [String: Any]) {
        send(["t": "input", "target": id, "e": e])
    }

    private var shotCallbacks: [Int: (Data?, String?) -> Void] = [:]
    private var shotReq = 0

    /// Asks the host for a full-resolution screenshot of a target.
    func screenshot(_ id: String, done: @escaping (Data?, String?) -> Void) {
        guard state == .connected else { done(nil, "未连接"); return }
        shotReq += 1
        let req = shotReq
        shotCallbacks[req] = done
        send(["t": "shot", "target": id, "req": req])
        DispatchQueue.main.asyncAfter(deadline: .now() + 25) { [weak self] in
            if let cb = self?.shotCallbacks.removeValue(forKey: req) { cb(nil, "截屏超时") }
        }
    }

    /// A message for the host's agent runner. False when there is no connection to carry it.
    @discardableResult
    func agent(_ body: [String: Any]) -> Bool {
        guard state == .connected else { return false }
        var m = body
        m["t"] = "agent"
        send(m)
        return true
    }

    func control(_ id: String, _ action: String) {
        send(["t": "control", "target": id, "action": action])
    }

    private func send(_ obj: [String: Any]) {
        guard state == .connected, let t = task else { return }
        t.send(.string(Self.json(obj))) { _ in }
    }

    // MARK: utils

    nonisolated static func json(_ obj: [String: Any]) -> String {
        (try? JSONSerialization.data(withJSONObject: obj)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    nonisolated static func parse(_ s: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any]
    }
}

struct TimeoutError: Error {}

func withTimeout<T>(seconds: Double, _ op: @escaping () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await op() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw TimeoutError()
        }
        let r = try await group.next()!
        group.cancelAll()
        return r
    }
}

/// Owns all saved hosts and their connections.
@MainActor
final class AppStore: ObservableObject {
    @Published private(set) var hosts: [SavedHost] = []
    @Published private(set) var connections: [UUID: HostConnection] = [:]
    @Published var banner: String?
    private var cancellables: [UUID: AnyCancellable] = [:]
    private let key = "savedHosts.v1"

    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let h = try? JSONDecoder().decode([SavedHost].self, from: data) {
            hosts = h
        }
        for h in hosts { makeConnection(h) }
    }

    private func persist() {
        if let d = try? JSONEncoder().encode(hosts) { UserDefaults.standard.set(d, forKey: key) }
    }

    private func makeConnection(_ h: SavedHost) {
        let c = HostConnection(host: h)
        c.onHostUpdated = { [weak self] updated in
            guard let self, let i = self.hosts.firstIndex(where: { $0.id == updated.id }) else { return }
            self.hosts[i] = updated
            self.persist()
        }
        connections[h.id] = c
        // Re-publish when any connection changes so the grid refreshes.
        cancellables[h.id] = c.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
        c.connect()
    }

    func add(_ h: SavedHost) {
        if let i = hosts.firstIndex(where: { $0.name == h.name }) {
            var updated = h
            updated.id = hosts[i].id
            hosts[i] = updated
            connections[updated.id]?.disconnect()
            connections[updated.id]?.update(host: updated)
            connections[updated.id]?.connect()
        } else {
            hosts.append(h)
            makeConnection(h)
        }
        persist()
        banner = "已添加 \(h.name)"
    }

    func remove(_ id: UUID) {
        connections[id]?.disconnect()
        connections[id] = nil
        cancellables[id] = nil
        hosts.removeAll { $0.id == id }
        persist()
    }

    func handle(url: URL) {
        if let h = SavedHost.fromPairingURL(url) { add(h) } else { banner = "无法识别的配对链接" }
    }

    func reconnectAll() {
        RemoteTunnel.networkChanged()
        for c in connections.values { c.connect() }
    }

    var allTargets: [RemoteTarget] {
        hosts.flatMap { h in
            (connections[h.id]?.targets ?? []).map { RemoteTarget(info: $0, hostId: h.id, hostName: h.name) }
        }
    }

    func connection(for t: RemoteTarget) -> HostConnection? { connections[t.hostId] }
}

extension Notification.Name {
    /// An "agent" message arrived from a host (object: the HostConnection, userInfo: the message).
    static let agentEvent = Notification.Name("magi.agentEvent")
    /// A host connection just came up (object: the HostConnection).
    static let hostConnected = Notification.Name("magi.hostConnected")
}
