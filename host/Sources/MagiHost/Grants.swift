import Foundation

/// An AI (or any other program) that was let in through magi-mcp. Unlike a paired phone, which holds
/// the pairing code and may do everything, a grant has its own token, its own limits, and can be
/// taken away at any time from the menu bar.
struct ClientGrant: Codable, Equatable {
    var id: String
    var name: String
    var token: String
    /// "view": look only (device list and screenshots). "control": may also operate the devices.
    var level: String
    /// Target ids this grant may see; nil = every device.
    var devices: [String]?
    /// May unlock a phone with the passcode saved on this Mac.
    var unlock: Bool
    var created: Date

    var canControl: Bool { level == "control" }
    func sees(_ target: String) -> Bool { devices?.contains(target) ?? true }
}

/// Compares two secrets without stopping at the first difference.
func sameSecret(_ a: String, _ b: String) -> Bool {
    let x = Array(a.utf8), y = Array(b.utf8)
    var diff = UInt8(x.count == y.count ? 0 : 1)
    for i in 0..<y.count { diff |= y[i] ^ (x.isEmpty ? 0xFF : x[i % x.count]) }
    return diff == 0
}

/// Slows guessing down: after a burst of wrong pairing codes every new attempt waits, and only a
/// few may wait at once. A right code still gets in, so nobody can lock the owner out. (hubQueue)
enum AuthThrottle {
    private static var failures: [Date] = []
    private(set) static var waiting = 0
    static let maxWaiting = 8

    static var delay: TimeInterval {
        let cutoff = Date().addingTimeInterval(-60)
        failures.removeAll { $0 < cutoff }
        return failures.count >= 10 ? 2 : 0
    }
    static func failed() {
        failures.append(Date())
        if failures.count == 10 { Log.info("many wrong pairing codes in a minute: slowing sign-in down") }
    }
    static func hold() { waiting += 1 }
    static func release() { waiting -= 1 }
}

enum Grants {
    private static let url = HostConfig.dir.appendingPathComponent("clients.json")
    private static let lock = NSLock()
    private static var cache: [ClientGrant]?

    private static func read() -> [ClientGrant] {
        if let cache { return cache }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let list = (try? Data(contentsOf: url)).flatMap { try? dec.decode([ClientGrant].self, from: $0) } ?? []
        cache = list
        return list
    }

    private static func write(_ list: [ClientGrant]) {
        cache = list
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let d = try? enc.encode(list) else { return }
        try? d.write(to: url, options: .atomic)
        chmod(url.path, 0o600)
    }

    static var all: [ClientGrant] {
        lock.lock(); defer { lock.unlock() }
        return read()
    }

    static func find(token: String) -> ClientGrant? {
        guard !token.isEmpty else { return nil }
        // Every grant is compared, each in constant time: the answer does not leak through timing.
        return all.reduce(nil) { found, g in sameSecret(g.token, token) ? g : found }
    }

    static func find(id: String) -> ClientGrant? { all.first { $0.id == id } }

    static func create(name: String, level: String, unlock: Bool) -> ClientGrant {
        lock.lock(); defer { lock.unlock() }
        var list = read()
        let g = ClientGrant(id: String(UUID().uuidString.prefix(8)).lowercased(), name: name,
                            token: HostConfig.randomToken() + HostConfig.randomToken(),
                            level: level == "view" ? "view" : "control", devices: nil,
                            unlock: unlock && level != "view", created: Date())
        list.append(g)
        write(list)
        Log.info("[grant \(g.id)] created: \(g.name) (\(g.level)\(g.unlock ? ", unlock" : ""))")
        return g
    }

    /// Takes the grant away and drops whoever is connected with it.
    static func revoke(_ id: String) {
        lock.lock()
        var list = read()
        list.removeAll { $0.id == id }
        write(list)
        lock.unlock()
        Log.info("[grant \(id)] revoked")
        hubQueue.async {
            ClientSession.drop(grant: id)
            Agents.stopAll(owner: id)
        }
    }

    /// What magi-mcp is started with: where the host is (remote ID and local port) and the token.
    static func link(_ g: ClientGrant, port: UInt16) -> String {
        var c = URLComponents()
        c.queryItems = [URLQueryItem(name: "t", value: g.token), URLQueryItem(name: "p", value: String(port))]
            + (RemoteLink.id.map { [URLQueryItem(name: "n", value: $0)] } ?? [])
        return "magi:?" + (c.percentEncodedQuery ?? "")
    }
}
