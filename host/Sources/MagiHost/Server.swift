import Foundation
import Network
import ImageIO
import IOKit.pwr_mgt

/// WebSocket server. One connection per phone; JSON text messages for control, binary messages for
/// frames:
///
///     [u8 idLen][target id utf8][u8 flags][payload]
///
/// flags: bit0 live · bit1 video · bit2 key frame · bit3 HEVC (else H.264).
/// JPEG frames (bit1 clear) carry the JPEG as payload. Video frames carry `[u32 seq, big endian]`
/// followed by the encoder payload (see `EncodedVideo`); the client acknowledges each one with
/// `{"t":"ack","target":…,"seq":…}` so the host can tell when the link falls behind.
final class Server {
    private var listener: NWListener?
    private let config: HostConfig

    init(config: HostConfig) { self.config = config }

    func start() throws {
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = 4 * 1024 * 1024
        let params = NWParameters.tcp
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        params.allowLocalEndpointReuse = true
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
        }
        let listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: config.port)!)
        listener.service = NWListener.Service(name: Host.current().localizedName ?? "Mac", type: "_magicontrol._tcp")
        listener.stateUpdateHandler = { state in Log.info("listener: \(state)") }
        listener.newConnectionHandler = { [config] conn in
            let s = ClientSession(conn: conn, token: config.token)
            s.start()
        }
        listener.start(queue: hubQueue)
        self.listener = listener
    }
}

struct Subscription {
    var demand: StreamDemand
    var quality: StreamQuality
}

final class ClientSession {
    /// Strong refs for live sessions (all access on hubQueue).
    private static var live: [ObjectIdentifier: ClientSession] = [:]
    private let conn: NWConnection
    private let token: String
    private var authed = false
    /// Set when this is not a paired phone but an AI let in with limits (see `ClientGrant`).
    private(set) var grant: ClientGrant?
    private(set) var subscriptions: [String: Subscription] = [:]
    /// The client decodes hardware video (it said so in its hello).
    private(set) var supportsVideo = false
    private(set) var supportsHEVC = false
    // JPEG back-pressure, per target: at most one frame in flight, newest pending wins.
    private var inFlight: Set<String> = []
    private var pending: [String: Frame] = [:]
    private var lastThumbSent: [String: Date] = [:]
    private var video: [String: VideoFlow] = [:]
    private var closed = false
    let peer: String

    /// Video cannot skip frames freely: after dropping one, the next frame sent must be a key frame.
    /// So frames are sent as they come while the client's acks keep up, and when they don't, sending
    /// stops, the encoder is told to back off, and the stream resumes with a key frame once the
    /// backlog has drained. That bounds the delay to roughly `limit` instead of letting it grow.
    private struct VideoFlow {
        var flowing = false
        var seq: UInt32 = 0
        var unacked: [(seq: UInt32, at: Date, key: Bool)] = []
        var ackDelay: TimeInterval = 0.05
        var lastOffer = Date()
        var stalls = 0

        var limit: TimeInterval {
            let base = max(0.25, ackDelay * 3 + 0.1)
            return unacked.first?.key == true ? base + 0.5 : base
        }
    }

    private var authWaiting = false
    private var authDelayed = false

    init(conn: NWConnection, token: String) {
        self.conn = conn
        self.token = token
        self.peer = "\(conn.endpoint)"
    }

    func start() {
        ClientSession.live[ObjectIdentifier(self)] = self
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready: Log.info("client connected \(self.peer)")
            case .failed(let e): Log.info("client failed \(self.peer): \(e)"); self.close()
            case .cancelled: self.close()
            default: break
            }
        }
        conn.start(queue: hubQueue)
        receive()
        // Must authenticate quickly.
        hubQueue.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, !self.authed else { return }
            self.conn.cancel()
        }
    }

    /// A grant was taken away: whoever uses it is disconnected. (hubQueue)
    static func drop(grant id: String) {
        for s in live.values where s.grant?.id == id { s.close() }
    }

    /// Does this client get to see a message that goes out to everyone?
    func wants(_ obj: [String: Any]) -> Bool {
        guard let g = grant else { return true }
        guard obj["t"] as? String == "agent", let id = obj["id"] as? String else { return false }
        return Agents.owner(of: id) == g.id
    }

    private func deny(_ obj: [String: Any], _ code: String, _ msg: String) {
        var m: [String: Any] = ["t": "error", "code": code, "msg": msg]
        if let r = obj["req"] { m["req"] = r }
        sendJSON(m)
    }

    /// The current state of the grant (its limits may have been edited since the client connected).
    private func limits() -> ClientGrant? {
        guard let g = grant else { return nil }
        return Grants.find(id: g.id)
    }

    private func close() {
        guard !closed else { return }
        closed = true
        Log.info("client closed \(peer)")
        ClientSession.live[ObjectIdentifier(self)] = nil
        pending.removeAll()
        video.removeAll()
        if authed { Hub.shared.unregister(self) }
        conn.cancel()
    }

    private func receive() {
        conn.receiveMessage { [weak self] data, context, _, error in
            guard let self else { return }
            if let error { Log.info("recv error \(error)"); self.close(); return }
            if let data, let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata {
                if meta.opcode == .text || meta.opcode == .binary {
                    self.handle(data)
                } else if meta.opcode == .close {
                    self.close(); return
                }
            }
            if !self.closed { self.receive() }
        }
    }

    private func handle(_ data: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["t"] as? String else { return }
        if !authed {
            if authWaiting { return }
            if !authDelayed {
                let delay = AuthThrottle.delay
                if delay > 0 {
                    guard AuthThrottle.waiting < AuthThrottle.maxWaiting else { close(); return }
                    authWaiting = true
                    AuthThrottle.hold()
                    hubQueue.asyncAfter(deadline: .now() + delay) {
                        AuthThrottle.release()
                        self.authWaiting = false
                        self.authDelayed = true
                        if !self.closed { self.handle(data) }
                    }
                    return
                }
            }
            let given = (type == "hello" ? obj["token"] as? String : nil) ?? ""
            let owner = sameSecret(token, given)
            if !owner { grant = Grants.find(token: given) }
            guard type == "hello", owner || grant != nil else {
                AuthThrottle.failed()
                sendJSON(["t": "error", "code": "auth", "msg": "配对码不正确，请重新扫码配对"])
                hubQueue.asyncAfter(deadline: .now() + 0.5) { self.close() }
                return
            }
            authed = true
            if let g = grant { Log.info("[grant \(g.id)] \(g.name) connected from \(peer)") }
            let codecs = obj["video"] as? [String] ?? []
            supportsVideo = codecs.contains("h264")
            supportsHEVC = supportsVideo && codecs.contains("hevc")
            Hub.shared.register(self)
            var you = ""
            if case .hostPort(let h, _) = conn.endpoint {
                you = "\(h)".components(separatedBy: "%").first ?? ""
            }
            // "you" = the client's address as seen here; a phone uses it to spot itself in the list.
            var welcome: [String: Any] = ["t": "welcome", "host": Host.current().localizedName ?? "Mac", "version": 4, "you": you, "node": RemoteLink.id ?? ""]
            if let g = grant { welcome["grant"] = ["id": g.id, "name": g.name, "level": g.level, "unlock": g.unlock] }
            sendJSON(welcome)
            sendTargets(Hub.shared.targetInfos())
            return
        }
        if grant != nil {
            guard let g = limits() else { close(); return }
            guard gate(type, obj, g) else { return }
        }
        switch type {
        case "ack":
            guard let id = obj["target"] as? String, let n = (obj["seq"] as? NSNumber)?.uint32Value else { return }
            acknowledge(id, n)
        case "ping":
            sendJSON(["t": "pong", "ts": obj["ts"] ?? 0])
        case "sub":
            guard let id = obj["target"] as? String else { return }
            let mode = obj["mode"] as? String ?? "off"
            let demand: StreamDemand = mode == "live" ? .live : mode == "thumb" ? .thumb : .none
            guard id.utf8.count <= Int(UInt8.max) else { deny(obj, "target", "设备标识过长"); return }
            let quality = StreamQuality(rawValue: obj["quality"] as? String ?? "") ?? .balanced
            pending[id] = nil
            video[id] = nil
            if demand == .none {
                subscriptions[id] = nil
            } else {
                subscriptions[id] = Subscription(demand: demand, quality: quality)
                lastThumbSent[id] = nil
                // Something to look at right away; a video viewer shows it until its first key frame.
                if let f = Hub.shared.lastFrame(id) { offer(f) }
            }
            Hub.shared.recomputeDemand(for: id)
            if demand == .live, supportsVideo { Hub.shared.targets[id]?.requestKeyframe() }
        case "key":
            // The client lost its decoder state (e.g. the app was in the background).
            guard let id = obj["target"] as? String, video[id] != nil else { return }
            video[id]?.flowing = false
            Hub.shared.targets[id]?.requestKeyframe()
        case "input":
            guard let id = obj["target"] as? String, var e = obj["e"] as? [String: Any],
                  let t = Hub.shared.targets[id] else { deny(obj, "gone", "找不到这台设备"); return }
            if e["k"] as? String == "unlockSaved" {
                // The passcode the owner saved on this Mac; the client never sees it.
                let udid = id.hasPrefix("ios-") ? String(id.dropFirst(4)) : id
                guard let code = PasscodeStore.load(udid) ?? PasscodeStore.load(id) else {
                    deny(obj, "nocode", "这台手机没有保存锁屏密码"); return
                }
                e = ["k": "unlockCode", "s": code, "remember": false]
            }
            t.handleInput(e)
            if let r = obj["req"] { sendJSON(["t": "ok", "req": r]) }
        case "control":
            guard let id = obj["target"] as? String, let action = obj["action"] as? String,
                  let t = Hub.shared.targets[id] else { return }
            t.control(action)
        case "agent":
            Agents.handle(obj, from: self)
        case "grant":
            // Only the owner gets here (gate() turns passes away): magi-mcp setting up an AI app on this Mac.
            let name = (obj["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if obj["op"] as? String == "revoke" {
                let gone = Grants.all.filter { $0.name == name }
                gone.forEach { Grants.revoke($0.id) }
                sendJSON(["t": "grant", "req": obj["req"] ?? 0, "revoked": gone.count])
                return
            }
            guard obj["op"] as? String == "create" else { return }
            let grantName = name.isEmpty ? "AI" : String(name.prefix(60))
            if obj["replace"] as? Bool == true {
                for old in Grants.all where old.name == grantName { Grants.revoke(old.id) }
            }
            let g = Grants.create(name: grantName, level: obj["level"] as? String ?? "control",
                                  unlock: obj["unlock"] as? Bool ?? false)
            sendJSON(["t": "grant", "req": obj["req"] ?? 0, "id": g.id, "link": Grants.link(g, port: HostConfig.load().port)])
        case "shot":
            guard let id = obj["target"] as? String, let t = Hub.shared.targets[id] else {
                deny(obj, "gone", "找不到这台设备"); return
            }
            let req = obj["req"] ?? 0
            // "max": the client wants a JPEG no larger than this on its long edge (what an AI looks at).
            let longEdge = (obj["max"] as? NSNumber)?.doubleValue
            t.screenshot { data, err in
                var msg: [String: Any] = ["t": "shot", "target": id, "req": req]
                if let data, let longEdge {
                    if let src = CGImageSourceCreateWithData(data as CFData, nil),
                       let img = CGImageSourceCreateImageAtIndex(src, 0, nil),
                       let (jpeg, size) = try? AgentImage.encode(img, longEdge: min(max(longEdge, 320), 4096)) {
                        msg["data"] = jpeg.base64EncodedString()
                        msg["w"] = Int(size.width)
                        msg["h"] = Int(size.height)
                        msg["fmt"] = "jpeg"
                    } else { msg["error"] = "截屏失败" }
                } else if let data { msg["data"] = data.base64EncodedString() } else { msg["error"] = err ?? "截屏失败" }
                hubQueue.async { self.sendJSON(msg) }
            }
        default:
            break
        }
    }

    /// What a limited client may ask for. Says why not when it may not. (hubQueue)
    private func gate(_ type: String, _ obj: [String: Any], _ g: ClientGrant) -> Bool {
        let id = obj["target"] as? String ?? ""
        switch type {
        case "ping": return true
        case "ack", "key", "sub", "shot":
            if g.sees(id) { return true }
            deny(obj, "denied", "这个接入看不到这台设备")
            return false
        case "input":
            guard g.sees(id) else { deny(obj, "denied", "这个接入看不到这台设备"); return false }
            guard g.canControl else { deny(obj, "denied", "这个接入只能查看，不能操作"); return false }
            let k = (obj["e"] as? [String: Any])?["k"] as? String ?? ""
            // Only the owner's phone sets or clears a saved passcode.
            if k == "unlockCode" || k == "forgetCode" { deny(obj, "denied", "不允许"); return false }
            if k == "unlockSaved", !g.unlock { deny(obj, "denied", "这个接入不允许解锁手机"); return false }
            if Agents.busyTargets.contains(id) { deny(obj, "busy", "这台设备上有 Agent 任务在跑"); return false }
            Hub.shared.driven(id, by: g)
            return true
        case "agent":
            let task = obj["id"] as? String ?? ""
            if Agents.known(task), Agents.owner(of: task) != g.id {
                sendJSON(["t": "agent", "id": task, "ev": "gone"])
                return false
            }
            if obj["op"] as? String == "start", !Agents.known(task) {
                guard g.sees(id), g.canControl else {
                    sendJSON(["t": "agent", "id": task, "ev": "done", "n": 1, "status": "failed", "text": "这个接入不能操作这台设备"])
                    return false
                }
            } else if !Agents.known(task) {
                sendJSON(["t": "agent", "id": task, "ev": "gone"])
                return false
            }
            return true
        default:
            // Starting, stopping and restarting devices stays with the owner.
            deny(obj, "denied", "不允许")
            return false
        }
    }

    // MARK: sending

    func sendTargets(_ infos: [TargetInfo]) {
        let infos = grant.map { g in infos.filter { g.sees($0.id) } } ?? infos
        guard authed, let td = try? JSONEncoder().encode(infos),
              let arr = try? JSONSerialization.jsonObject(with: td) else { return }
        sendJSON(["t": "targets", "targets": arr])
    }

    func sendJSON(_ obj: [String: Any]) {
        guard !closed, let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let ctx = NWConnection.ContentContext(identifier: "text", metadata: [meta])
        conn.send(content: data, contentContext: ctx, isComplete: true, completion: .idempotent)
    }

    /// Called on hubQueue for every new frame from any target.
    func offer(_ frame: Frame) {
        guard authed, !closed, let sub = subscriptions[frame.targetId] else { return }
        let id = frame.targetId
        let wantsVideo = sub.demand == .live && supportsVideo
        if case .video(let key, let hevc) = frame.kind {
            if wantsVideo, !hevc || supportsHEVC { offerVideo(frame, key: key, hevc: hevc) }
            return
        }
        // JPEG. A video viewer only takes these until its video arrives (or if video stops coming,
        // e.g. the encoder failed and the target fell back to JPEG).
        if wantsVideo, let v = video[id], Date().timeIntervalSince(v.lastOffer) < 2 { return }
        // Posters/thumbnails are paced; live JPEG (older apps, or a target whose video encoder
        // failed) goes out as fast as the link takes it.
        if sub.demand == .thumb || (wantsVideo && !frame.live) {
            if let last = lastThumbSent[id], Date().timeIntervalSince(last) < 1.0 { return }
        }
        if inFlight.contains(id) {
            pending[id] = frame
            return
        }
        sendJPEG(frame)
    }

    private func header(_ id: String, flags: UInt8, extra: Int) -> Data {
        let idBytes = Array(id.utf8)
        var data = Data(capacity: extra + idBytes.count + 2)
        data.append(UInt8(idBytes.count))
        data.append(contentsOf: idBytes)
        data.append(flags)
        return data
    }

    private func sendJPEG(_ frame: Frame) {
        let id = frame.targetId
        inFlight.insert(id)
        lastThumbSent[id] = Date()
        var data = header(id, flags: frame.live ? 1 : 0, extra: frame.data.count)
        data.append(frame.data)
        let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
        let ctx = NWConnection.ContentContext(identifier: "frame", metadata: [meta])
        conn.send(content: data, contentContext: ctx, isComplete: true, completion: .contentProcessed { [weak self] err in
            guard let self else { return }
            self.inFlight.remove(id)
            if err != nil { return }
            if let next = self.pending.removeValue(forKey: id) { self.offer(next) }
        })
    }

    private func offerVideo(_ frame: Frame, key: Bool, hevc: Bool) {
        let id = frame.targetId
        var v = video[id] ?? VideoFlow()
        let now = Date()
        v.lastOffer = now
        if v.flowing, let oldest = v.unacked.first, now.timeIntervalSince(oldest.at) > v.limit {
            v.flowing = false
            v.stalls += 1
            if v.stalls <= 3 || v.stalls % 50 == 0 {
                Log.info("video to \(peer) fell behind on \(id) (\(v.unacked.count) frames unacked, stall #\(v.stalls))")
            }
            Hub.shared.targets[id]?.reportCongestion()
        }
        if !v.flowing {
            // Resume only on a key frame, and only once the client has caught up.
            guard key, v.unacked.isEmpty else { video[id] = v; return }
            v.flowing = true
        }
        v.seq &+= 1
        v.unacked.append((v.seq, now, key))
        video[id] = v

        var flags: UInt8 = 2
        if frame.live { flags |= 1 }
        if key { flags |= 4 }
        if hevc { flags |= 8 }
        var data = header(id, flags: flags, extra: frame.data.count + 4)
        withUnsafeBytes(of: v.seq.bigEndian) { data.append(contentsOf: $0) }
        data.append(frame.data)
        let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
        let ctx = NWConnection.ContentContext(identifier: "video", metadata: [meta])
        conn.send(content: data, contentContext: ctx, isComplete: true, completion: .idempotent)
    }

    private func acknowledge(_ id: String, _ seq: UInt32) {
        guard var v = video[id] else { return }
        guard let index = v.unacked.firstIndex(where: { $0.seq == seq }) else { return }
        v.ackDelay = v.ackDelay * 0.8 + Date().timeIntervalSince(v.unacked[index].at) * 0.2
        v.unacked.removeFirst(index + 1)
        let caughtUp = !v.flowing && v.unacked.isEmpty
        video[id] = v
        if caughtUp { Hub.shared.targets[id]?.requestKeyframe() }
    }
}

/// Keeps the Mac awake while the host runs, and the display on while someone watches live.
final class PowerManager {
    static let shared = PowerManager()
    private var systemAssertion: IOPMAssertionID = 0
    private var displayAssertion: IOPMAssertionID = 0

    func keepSystemAwake(_ on: Bool) {
        if on, systemAssertion == 0 {
            IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                        IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                        "MagiControl remote access" as CFString, &systemAssertion)
        } else if !on, systemAssertion != 0 {
            IOPMAssertionRelease(systemAssertion); systemAssertion = 0
        }
    }

    func update(liveViewers: Bool) {
        if liveViewers, displayAssertion == 0 {
            IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                        IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                        "MagiControl live view" as CFString, &displayAssertion)
        } else if !liveViewers, displayAssertion != 0 {
            IOPMAssertionRelease(displayAssertion); displayAssertion = 0
        }
    }
}
