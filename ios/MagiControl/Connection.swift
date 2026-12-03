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

    var isMac: Bool { kind == "mac" }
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
    private var liveHandlers: [String: (UIImage) -> Void] = [:]
    private var generation = 0
    private var pingTimer: Timer?
    private var retryWork: DispatchWorkItem?
    private var retryDelay: TimeInterval = 1
    private var wantConnected = false
    private let decodeQueue = DispatchQueue(label: "decode", qos: .userInteractive)

    init(host: SavedHost) {
        self.host = host
        let cfg = URLSessionConfiguration.default
        cfg.waitsForConnectivity = false
        cfg.timeoutIntervalForRequest = 6
        session = URLSession(configuration: cfg)
    }

    func update(host: SavedHost) { self.host = host }

    // MARK: connect

    func connect() {
        wantConnected = true
        if state == .connected || state == .connecting { return }
        attempt()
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
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
    }

    private var orderedAddresses: [String] {
        var a = host.addresses
        if let good = host.lastGoodAddress, let i = a.firstIndex(of: good) { a.remove(at: i); a.insert(good, at: 0) }
        return a
    }

    private func attempt() {
        teardown()
        state = .connecting
        let gen = generation
        let addrs = orderedAddresses
        let node = host.nodeId
        Task { @MainActor in
            let remote: Task<Int, Error>? = node.map { id in Task { try await RemoteTunnel.open(id) } }
            for addr in addrs {
                guard gen == self.generation, self.wantConnected else { return }
                if await self.tryAddress(addr, port: self.host.port, remote: false, gen: gen) { return }
            }
            var why = ""
            if let remote {
                do {
                    let port = try await remote.value
                    guard gen == self.generation, self.wantConnected else { return }
                    if await self.tryAddress("127.0.0.1", port: port, remote: true, gen: gen) { return }
                } catch {
                    why = error.localizedDescription
                }
            }
            guard gen == self.generation else { return }
            if node == nil {
                self.state = .failed("连不上 \(self.host.name)。请确认 Mac 上 MagiHost 正在运行、手机和 Mac 在同一网络。连上一次后，以后在任何网络都能远程连接。")
            } else {
                self.state = .failed("连不上 \(self.host.name)。请确认 Mac 开着、没有睡眠、MagiHost 在运行，并且能上网。" + (why.isEmpty ? "" : "\n（\(why)）"))
            }
            self.scheduleRetry()
        }
    }

    private func hostPart(_ addr: String) -> String {
        addr.contains(":") && !addr.contains(".") ? "[\(addr)]" : addr
    }

    private func tryAddress(_ addr: String, port: Int, remote: Bool, gen: Int) async -> Bool {
        guard let url = URL(string: "ws://\(hostPart(addr)):\(port)/") else { return false }
        let t = session.webSocketTask(with: url)
        t.maximumMessageSize = 16 * 1024 * 1024
        task = t
        t.resume()
        let hello: [String: Any] = ["t": "hello", "token": host.token, "client": "ios"]
        do {
            try await t.send(.string(Self.json(hello)))
            // LAN addresses fail fast when we're away; the remote tunnel is already up by now.
            let first = try await withTimeout(seconds: remote ? 10 : (host.nodeId == nil ? 4 : 2.5)) { try await t.receive() }
            guard gen == generation else { t.cancel(); return false }
            guard case .string(let s) = first, let obj = Self.parse(s) else { t.cancel(); return false }
            if obj["t"] as? String == "error" {
                state = .failed(obj["msg"] as? String ?? "认证失败")
                t.cancel()
                return true // don't try other addresses with a bad token
            }
            guard obj["t"] as? String == "welcome" else { t.cancel(); return false }
            if !remote { peerIP = (obj["you"] as? String).flatMap { $0.isEmpty ? nil : $0 } }
            if let n = obj["node"] as? String, !n.isEmpty, n != host.nodeId {
                // Learned the Mac's remote ID: from now on it's reachable from any network.
                host.nodeId = n
                onHostUpdated?(host)
            }
        } catch {
            t.cancel()
            return false
        }
        state = .connected
        retryDelay = 1
        viaTunnel = remote
        updateRoute()
        if !remote, host.lastGoodAddress != addr {
            host.lastGoodAddress = addr
            onHostUpdated?(host)
        }
        for (id, s) in subs { sendSub(id, s.mode, s.quality) }
        startPing()
        receiveLoop(t, gen: gen)
        return true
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

    private func receiveLoop(_ t: URLSessionWebSocketTask, gen: Int) {
        t.receive { [weak self] result in
            Task { @MainActor in
                guard let self, gen == self.generation else { return }
                switch result {
                case .failure:
                    self.state = .failed("连接已断开，正在重连…")
                    self.teardown()
                    self.scheduleRetry()
                case .success(let msg):
                    switch msg {
                    case .string(let s): self.handleText(s)
                    case .data(let d): self.handleFrame(d)
                    @unknown default: break
                    }
                    self.receiveLoop(t, gen: gen)
                }
            }
        }
    }

    private func startPing() {
        pingTimer?.invalidate()
        pingTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.send(["t": "ping", "ts": Date().timeIntervalSince1970 * 1000])
                self?.updateRoute()
            }
        }
    }

    private func updateRoute() {
        guard viaTunnel, let id = host.nodeId else { route = "局域网"; return }
        switch RemoteTunnel.route(id)?.0 {
        case .direct: route = "远程 · 直连"
        case .relay: route = "远程 · 中继"
        case nil: route = "远程"
        }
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
                rttMs = Int(Date().timeIntervalSince1970 * 1000 - ts)
            }
        case "shot":
            if let req = obj["req"] as? Int, let cb = shotCallbacks.removeValue(forKey: req) {
                if let b64 = obj["data"] as? String, let data = Data(base64Encoded: b64) { cb(data, nil) }
                else { cb(nil, obj["error"] as? String ?? "截屏失败") }
            }
        case "error":
            state = .failed(obj["msg"] as? String ?? "错误")
        default: break
        }
    }

    private func handleFrame(_ d: Data) {
        guard d.count > 2 else { return }
        let idLen = Int(d[d.startIndex])
        guard d.count > idLen + 2 else { return }
        let idData = d.subdata(in: d.startIndex + 1 ..< d.startIndex + 1 + idLen)
        let id = String(decoding: idData, as: UTF8.self)
        let jpeg = d.subdata(in: d.startIndex + 2 + idLen ..< d.endIndex)
        let wantsLive = liveHandlers[id] != nil
        let wantsThumb = subs[id]?.mode == "thumb" || thumbs[id] == nil
        guard wantsLive || wantsThumb else { return }
        decodeQueue.async {
            guard let img = UIImage(data: jpeg)?.preparingForDisplay() else { return }
            Task { @MainActor in
                if let h = self.liveHandlers[id] {
                    h(img)
                    // Keep the thumbnail roughly fresh without re-rendering the grid every frame.
                    if self.thumbs[id] == nil { self.thumbs[id] = img }
                    self.pendingThumb[id] = img
                } else {
                    self.thumbs[id] = img
                }
            }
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

    func setLiveHandler(_ id: String, _ h: ((UIImage) -> Void)?) {
        liveHandlers[id] = h
        if h == nil, let img = pendingThumb.removeValue(forKey: id) { thumbs[id] = img }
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

    func control(_ id: String, _ action: String) {
        send(["t": "control", "target": id, "action": action])
    }

    private func send(_ obj: [String: Any]) {
        guard state == .connected, let t = task else { return }
        t.send(.string(Self.json(obj))) { _ in }
    }

    // MARK: utils

    static func json(_ obj: [String: Any]) -> String {
        (try? JSONSerialization.data(withJSONObject: obj)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    static func parse(_ s: String) -> [String: Any]? {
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
