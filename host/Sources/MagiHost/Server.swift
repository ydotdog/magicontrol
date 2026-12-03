import Foundation
import Network
import IOKit.pwr_mgt

/// WebSocket server. One connection per phone; JSON text messages for control,
/// binary messages for frames: [u8 idLen][id utf8][u8 live(0/1)][jpeg bytes].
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
    // Per target back-pressure: at most one frame in flight, newest pending wins.
    private var inFlight: Set<String> = []
    private var pending: [String: Frame] = [:]
    private var lastThumbSent: [String: Date] = [:]
    private var closed = false
    let peer: String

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
            Hub.shared.register(self)
            var you = ""
            if case .hostPort(let h, _) = conn.endpoint {
                you = "\(h)".components(separatedBy: "%").first ?? ""
            }
            // "you" = the client's address as seen here; a phone uses it to spot itself in the list.
            sendJSON(["t": "welcome", "host": Host.current().localizedName ?? "Mac", "version": 1, "you": you, "node": RemoteLink.id ?? ""])
            sendTargets(Hub.shared.targetInfos())
            return
        }
        switch type {
        case "ping":
            sendJSON(["t": "pong", "ts": obj["ts"] ?? 0])
        case "sub":
            guard let id = obj["target"] as? String else { return }
            let mode = obj["mode"] as? String ?? "off"
            let demand: StreamDemand = mode == "live" ? .live : mode == "thumb" ? .thumb : .none
            let quality = StreamQuality(rawValue: obj["quality"] as? String ?? "") ?? .balanced
            if demand == .none {
                subscriptions[id] = nil
                pending[id] = nil
            } else {
                subscriptions[id] = Subscription(demand: demand, quality: quality)
                lastThumbSent[id] = nil
                if let f = Hub.shared.lastFrame(id) { offer(f) }
            }
            Hub.shared.recomputeDemand(for: id)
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
        guard authed, let data = try? JSONEncoder().encode(["t": "targets"]),
              var obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let td = try? JSONEncoder().encode(infos),
              let arr = try? JSONSerialization.jsonObject(with: td) else { return }
        obj["targets"] = arr
        sendJSON(obj)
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
        if sub.demand == .thumb {
            if let last = lastThumbSent[frame.targetId], Date().timeIntervalSince(last) < 1.0 { return }
        }
        if inFlight.contains(frame.targetId) {
            pending[frame.targetId] = frame
            return
        }
        send(frame)
    }

    private func send(_ frame: Frame) {
        let id = frame.targetId
        inFlight.insert(id)
        lastThumbSent[id] = Date()
        let idBytes = Array(id.utf8)
        var data = Data(capacity: frame.jpeg.count + idBytes.count + 2)
        data.append(UInt8(idBytes.count))
        data.append(contentsOf: idBytes)
        data.append(frame.live ? 1 : 0)
        data.append(frame.jpeg)
        let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
        let ctx = NWConnection.ContentContext(identifier: "frame", metadata: [meta])
        conn.send(content: data, contentContext: ctx, isComplete: true, completion: .contentProcessed { [weak self] err in
            guard let self else { return }
            self.inFlight.remove(id)
            if err != nil { return }
            if let next = self.pending.removeValue(forKey: id) { self.offer(next) }
        })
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
