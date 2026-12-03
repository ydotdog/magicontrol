import Foundation
import Network
import MagiLink

/// Reaches a Mac from any network by its MagiHost ID (built-in, no VPN or account): a local
/// 127.0.0.1 port that tunnels to the Mac over an encrypted peer-to-peer link (relayed when
/// the networks in between don't allow a direct path).
enum RemoteTunnel {
    enum Route { case direct, relay }

    private static let monitor: NWPathMonitor = {
        let m = NWPathMonitor()
        m.pathUpdateHandler = { _ in ml_network_change() }
        m.start(queue: DispatchQueue(label: "magilink.path"))
        return m
    }()

    /// Blocks up to ~15 s. Returns the local port, or throws with the reason.
    static func open(_ nodeId: String) async throws -> Int {
        _ = monitor
        return try await Task.detached(priority: .userInitiated) {
            var err = [CChar](repeating: 0, count: 512)
            let port = ml_client_open(nodeId, &err, err.count)
            if port > 0 { return Int(port) }
            throw NSError(domain: "magilink", code: 1, userInfo: [NSLocalizedDescriptionKey: String(cString: err)])
        }.value
    }

    static func route(_ nodeId: String) -> (Route, Int)? {
        var rtt: UInt32 = 0
        switch ml_client_path(nodeId, &rtt) {
        case 1: return (.direct, Int(rtt))
        case 2: return (.relay, Int(rtt))
        default: return nil
        }
    }

    static func networkChanged() { ml_network_change() }
}
