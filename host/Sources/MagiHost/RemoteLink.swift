import Foundation
import MagiLink

/// Makes this Mac reachable from anywhere by its ID (no account, no VPN). Incoming tunnels are
/// forwarded to our own WebSocket server, so token auth and the protocol stay exactly the same.
enum RemoteLink {
    private static let lock = NSLock()
    private static var hostID: String?
    static var id: String? { lock.withLock { hostID } }
    private static var startupError: String?
    static var error: String? { lock.withLock { startupError } }

    static var online: Bool { id != nil && ml_host_online() == 1 }

    static func start(port: UInt16, completion: @escaping () -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let key = loadKey()
            var buf = [CChar](repeating: 0, count: 512)
            let r = key.withUnsafeBytes { ml_host_start($0.bindMemory(to: UInt8.self).baseAddress, port, &buf, buf.count) }
            let s = String(cString: buf)
            lock.withLock {
                if r == 0 { hostID = s } else { startupError = s }
            }
            Log.info(r == 0 ? "remote link id \(s)" : "remote link failed: \(s)")
            DispatchQueue.main.async { completion() }
        }
    }

    /// The secret key is the Mac's identity: keep it stable so paired phones keep working.
    private static func loadKey() -> Data {
        let url = HostConfig.dir.appendingPathComponent("link.key")
        if let d = try? Data(contentsOf: url), d.count == 32 { return d }
        var k = [UInt8](repeating: 0, count: 32)
        ml_generate_key(&k)
        let d = Data(k)
        try? d.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return d
    }
}
