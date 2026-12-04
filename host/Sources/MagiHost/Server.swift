import Foundation
import Network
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
            guard type == "hello", let t = obj["token"] as? String, t == token else {
                sendJSON(["t": "error", "code": "auth", "msg": "配对码不正确，请重新扫码配对"])
                hubQueue.asyncAfter(deadline: .now() + 0.5) { self.close() }
                return
            }
            authed = true
            let codecs = obj["video"] as? [String] ?? []
            supportsVideo = codecs.contains("h264")
            supportsHEVC = supportsVideo && codecs.contains("hevc")
            Hub.shared.register(self)
            var you = ""
            if case .hostPort(let h, _) = conn.endpoint {
                you = "\(h)".components(separatedBy: "%").first ?? ""
            }
            // "you" = the client's address as seen here; a phone uses it to spot itself in the list.
            sendJSON(["t": "welcome", "host": Host.current().localizedName ?? "Mac", "version": 2, "you": you, "node": RemoteLink.id ?? ""])
            sendTargets(Hub.shared.targetInfos())
            return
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
            guard let id = obj["target"] as? String, let e = obj["e"] as? [String: Any],
                  let t = Hub.shared.targets[id] else { return }
            t.handleInput(e)
        case "control":
            guard let id = obj["target"] as? String, let action = obj["action"] as? String,
                  let t = Hub.shared.targets[id] else { return }
            t.control(action)
        case "shot":
            guard let id = obj["target"] as? String, let t = Hub.shared.targets[id] else { return }
            let req = obj["req"] ?? 0
            t.screenshot { data, err in
                hubQueue.async {
                    var msg: [String: Any] = ["t": "shot", "target": id, "req": req]
                    if let data { msg["data"] = data.base64EncodedString() } else { msg["error"] = err ?? "截屏失败" }
                    self.sendJSON(msg)
                }
            }
        default:
            break
        }
    }

    // MARK: sending

    func sendTargets(_ infos: [TargetInfo]) {
        guard authed, let td = try? JSONEncoder().encode(infos),
              let arr = try? JSONSerialization.jsonObject(with: td) else { return }
        sendJSON(["t": "targets", "targets": arr])
    }

    private func sendJSON(_ obj: [String: Any]) {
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
        let now = Date()
        var n = 0
        while n < v.unacked.count, v.unacked[n].seq <= seq {
            if v.unacked[n].seq == seq {
                v.ackDelay = v.ackDelay * 0.8 + now.timeIntervalSince(v.unacked[n].at) * 0.2
            }
            n += 1
        }
        if n > 0 { v.unacked.removeFirst(n) }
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
