import Foundation

/// The single serial queue that owns all hub/session/target bookkeeping.
let hubQueue = DispatchQueue(label: "magicontrol.hub")

enum StreamDemand: Int, Comparable {
    case none = 0, thumb = 1, live = 2
    static func < (a: StreamDemand, b: StreamDemand) -> Bool { a.rawValue < b.rawValue }
}

enum StreamQuality: String, Codable {
    case low, balanced, high
}

struct TargetInfo: Codable, Equatable {
    var id: String
    var kind: String            // "mac" | "iphone" | "android"
    var name: String
    var model: String
    var status: String          // idle | offline | starting | error | disabled
    var detail: String
    var width: Double           // logical size (points) of the remote screen
    var height: Double
    var connection: String      // "local" | "wired" | "wifi"
    var productType: String? = nil   // e.g. "iPhone18,4" — lets a phone recognise itself in the list
    var lanIP: String? = nil         // last LAN address WDA reported for this device
    var hint: String? = nil          // works, but the person should fix something (shown in the app)
    /// Foldable Android phones only: which screen is in use, "folded" (cover) or "unfolded" (inner).
    var fold: String? = nil
    /// The fold state is forced from the app instead of following the hinge.
    var foldForced: Bool? = nil
    /// An agent task is driving this device right now.
    var agent: Bool? = nil
}

struct Frame {
    enum Kind: Equatable {
        case jpeg
        /// Hardware-encoded video (see `EncodedVideo` for the payload layout).
        case video(key: Bool, hevc: Bool)
    }
    let targetId: String
    let data: Data
    let live: Bool
    var kind: Kind = .jpeg
}

/// What all viewers of a target need from it, combined.
struct StreamRequest: Equatable {
    var demand: StreamDemand = .none
    var quality: StreamQuality = .balanced
    /// At least one live viewer can take hardware video.
    var video = false
    /// Every video viewer can decode HEVC.
    var hevc = false
    /// At least one live viewer needs full-rate JPEG (an older app).
    var jpegLive = false
    /// A live viewer is authorized to use the saved passcode.
    var mayAutoUnlock = false
}

/// Something the phone can look at and control.
protocol Target: AnyObject {
    var id: String { get }
    var info: TargetInfo { get }
    /// Called on hubQueue whenever the aggregated demand for this target changes.
    func setDemand(_ request: StreamRequest)
    /// A viewer needs a fresh key frame (it just joined, or dropped frames). Called on hubQueue.
    func requestKeyframe()
    /// A viewer cannot keep up with the video bitrate. Called on hubQueue.
    func reportCongestion()
    /// Called on hubQueue. `event` is the decoded JSON body of an input message.
    func handleInput(_ event: [String: Any])
    func control(_ action: String)
    /// Full-resolution still of the screen (PNG/JPEG data) or an error message.
    func screenshot(_ done: @escaping (Data?, String?) -> Void)
}

final class Hub {
    static let shared = Hub()

    private(set) var targets: [String: Target] = [:]
    private var order: [String] = []
    private var sessions: [ObjectIdentifier: ClientSession] = [:]
    private var lastFrames: [String: Frame] = [:]
    private var demands: [String: StreamRequest] = [:]

    var onChange: (() -> Void)?

    // MARK: targets

    func add(_ t: Target) {
        hubQueue.async {
            if self.targets[t.id] == nil { self.order.append(t.id) }
            self.targets[t.id] = t
            self.broadcastTargets()
            self.recomputeDemand(for: t.id)
        }
    }

    func remove(id: String) {
        hubQueue.async {
            self.targets[id] = nil
            self.order.removeAll { $0 == id }
            self.lastFrames[id] = nil
            self.demands[id] = nil
            self.broadcastTargets()
        }
    }

    /// Targets call this (from any queue) when their info changed.
    func targetChanged() {
        hubQueue.async { self.broadcastTargets() }
    }

    func targetInfos() -> [TargetInfo] {
        let driven = Agents.busyTargets
        return order.compactMap { id in
            guard var info = targets[id]?.info else { return nil }
            if driven.contains(id) || outside[id] != nil { info.agent = true }
            return info
        }
    }

    private var lastBroadcast: [TargetInfo] = []
    private func broadcastTargets() {
        let infos = targetInfos()
        guard infos != lastBroadcast else { return }
        lastBroadcast = infos
        for s in sessions.values { s.sendTargets(infos) }
        DispatchQueue.main.async { self.onChange?() }
    }

    // MARK: frames

    /// Targets call this from any queue.
    func publish(_ frame: Frame) {
        hubQueue.async {
            if frame.kind == .jpeg { self.lastFrames[frame.targetId] = frame }
            for s in self.sessions.values { s.offer(frame) }
        }
    }

    func lastFrame(_ id: String) -> Frame? { lastFrames[id] }

    /// Forget a target's cached frame (e.g. its stream restarted) so nobody is shown a stale picture.
    func dropFrame(_ id: String) { hubQueue.async { self.lastFrames[id] = nil } }

    // MARK: sessions

    func register(_ s: ClientSession) {
        sessions[ObjectIdentifier(s)] = s
        DispatchQueue.main.async { self.onChange?() }
    }

    func unregister(_ s: ClientSession) {
        sessions[ObjectIdentifier(s)] = nil
        for id in targets.keys { recomputeDemand(for: id) }
        DispatchQueue.main.async { self.onChange?() }
    }

    var sessionCount: Int { sessions.count }

    /// A JSON message for every connected phone (hubQueue).
    func broadcast(_ obj: [String: Any]) {
        for s in sessions.values where s.wants(obj) { s.sendJSON(obj) }
    }

    // MARK: outside drivers

    /// Devices an AI connected through a grant has operated in the last few seconds.
    private var outside: [String: Date] = [:]
    private static let outsideHold: TimeInterval = 12

    /// A limited client just operated this device: show it as driven for a while. (hubQueue)
    func driven(_ id: String, by g: ClientGrant) {
        let fresh = outside[id].map { Date().timeIntervalSince($0) > Hub.outsideHold } ?? true
        outside[id] = Date()
        guard fresh else { return }
        Log.info("[grant \(g.id)] \(g.name) is operating \(targets[id]?.info.name ?? id)")
        broadcastTargets()
        expire(id)
    }

    private func expire(_ id: String) {
        hubQueue.asyncAfter(deadline: .now() + Hub.outsideHold / 2) {
            guard let at = self.outside[id] else { return }
            if Date().timeIntervalSince(at) > Hub.outsideHold {
                self.outside[id] = nil
                self.broadcastTargets()
            } else { self.expire(id) }
        }
    }

    func recomputeDemand(for id: String) {
        guard let t = targets[id] else { return }
        var r = StreamRequest()
        var videoViewers = 0, hevcViewers = 0
        for s in sessions.values {
            guard let sub = s.subscriptions[id] else { continue }
            if sub.demand > r.demand {
                r.demand = sub.demand
                r.quality = sub.quality
            }
            guard sub.demand == .live else { continue }
            if s.grant?.unlock ?? true { r.mayAutoUnlock = true }
            if s.supportsVideo {
                videoViewers += 1
                if s.supportsHEVC { hevcViewers += 1 }
            } else {
                r.jpegLive = true
            }
        }
        if t is AndroidTarget, r.demand == .none, Agents.busyTargets.contains(id) { r.demand = .thumb }
        r.video = videoViewers > 0
        r.hevc = videoViewers > 0 && hevcViewers == videoViewers
        guard demands[id] != r else { return }
        demands[id] = r
        Log.info("demand \(id) -> \(r.demand) \(r.quality.rawValue)\(r.video ? (r.hevc ? " hevc" : " h264") : "")\(r.jpegLive ? " +jpeg" : "")")
        t.setDemand(r)
        PowerManager.shared.update(liveViewers: demands.values.contains { $0.demand == .live })
    }
}
