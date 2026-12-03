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
    var kind: String            // "mac" | "iphone"
    var name: String
    var model: String
    var status: String          // idle | offline | starting | error | disabled
    var detail: String
    var width: Double           // logical size (points) of the remote screen
    var height: Double
    var connection: String      // "local" | "wired" | "wifi"
    var productType: String? = nil   // e.g. "iPhone18,4" — lets a phone recognise itself in the list
    var lanIP: String? = nil         // last LAN address WDA reported for this device
}

struct Frame {
    let targetId: String
    let jpeg: Data
    let live: Bool
}

/// Something the phone can look at and control.
protocol Target: AnyObject {
    var id: String { get }
    var info: TargetInfo { get }
    /// Called on hubQueue whenever the aggregated demand for this target changes.
    func setDemand(_ demand: StreamDemand, quality: StreamQuality)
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
    private var demands: [String: (StreamDemand, StreamQuality)] = [:]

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
        order.compactMap { targets[$0]?.info }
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
            self.lastFrames[frame.targetId] = frame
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

    func recomputeDemand(for id: String) {
        guard let t = targets[id] else { return }
        var demand = StreamDemand.none
        var quality = StreamQuality.balanced
        for s in sessions.values {
            if let sub = s.subscriptions[id], sub.demand > demand {
                demand = sub.demand
                quality = sub.quality
            }
        }
        let prev = demands[id]
        if prev?.0 != demand || prev?.1 != quality {
            demands[id] = (demand, quality)
            Log.info("demand \(id) -> \(demand) \(quality.rawValue)")
            t.setDemand(demand, quality: quality)
            PowerManager.shared.update(liveViewers: demands.values.contains { $0.0 == .live })
        }
    }
}
