import Foundation
import CoreImage
import AppKit

// MARK: - Logging

enum Log {
    static let url: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/MagiControl")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("host.log")
    }()
    private static let queue = DispatchQueue(label: "log")
    private static let formatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f
    }()

    /// Kept open: logging used to reopen the file for every line. Touched on `queue` only.
    private static var handle: FileHandle?

    static func info(_ msg: String) {
        let data = Data("\(formatter.string(from: Date())) \(msg)\n".utf8)
        queue.async {
            FileHandle.standardError.write(data)
            if handle == nil {
                if !FileManager.default.fileExists(atPath: url.path) {
                    FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
                }
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                handle = try? FileHandle(forWritingTo: url)
                _ = try? handle?.seekToEnd()
            }
            do { try handle?.write(contentsOf: data) } catch { handle = nil }
        }
    }
}

// MARK: - Config

struct HostConfig: Codable {
    var token: String
    var port: UInt16
    var keepAwake: Bool
    /// UDIDs of iPhones the user switched off in the app.
    var disabledDevices: [String]
    /// Path to a WebDriverAgentRunner .xctestrun file (optional override).
    var xctestrun: String?
    /// Android phones seen so far (listed while away, and reconnected over Wi-Fi).
    var androidDevices: [AndroidKnown]?
    /// Set to false to keep MagiHost from switching on adb-over-Wi-Fi on Android phones.
    var androidWifi: Bool?

    static let dir: URL = {
        let d = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/MagiControl")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    static let url = dir.appendingPathComponent("config.json")

    static func load() -> HostConfig {
        if let data = try? Data(contentsOf: url), let c = try? JSONDecoder().decode(HostConfig.self, from: data) {
            return c
        }
        let c = HostConfig(token: randomToken(), port: 7788, keepAwake: true, disabledDevices: [], xctestrun: nil)
        c.save()
        return c
    }

    func save() {
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let d = try? enc.encode(self) {
            try? d.write(to: HostConfig.url, options: .atomic)
            chmod(HostConfig.url.path, 0o600)
        }
    }

    static func randomToken() -> String {
        let chars = Array("abcdefghjkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        return String((0..<24).map { _ in chars.randomElement()! })
    }
}

struct AndroidKnown: Codable, Equatable {
    var serial: String
    var name: String
    var model: String
    var ip: String?
}

// MARK: - Process helpers

enum Proc {
    /// Runs a command to completion and returns stdout.
    @discardableResult
    static func run(_ path: String, _ args: [String], timeout: TimeInterval = 30, mergeErrors: Bool = false) -> (code: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        if mergeErrors { p.standardError = pipe } else { p.standardError = FileHandle.nullDevice }
        do { try p.run() } catch { return (-1, "") }
        var data = Data()
        let reader = DispatchQueue(label: "proc.read")
        let done = DispatchSemaphore(value: 0)
        reader.async { data = pipe.fileHandleForReading.readDataToEndOfFile(); done.signal() }
        // The pipe closes when the command exits, so this returns the moment it is done.
        if done.wait(timeout: .now() + timeout) == .timedOut {
            p.terminate()
            _ = done.wait(timeout: .now() + 2)
            return (-1, String(decoding: data, as: UTF8.self))
        }
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    static func which(_ name: String) -> String? {
        for dir in ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"] {
            let p = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }
}

// MARK: - Network addresses

enum NetInfo {
    /// IPv4 addresses that a phone might reach this Mac on (LAN first, then Tailscale).
    static func addresses() -> [String] {
        var lan: [String] = [], tailscale: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            guard let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let flags = Int32(ifa.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            let ip = String(cString: host)
            let name = String(cString: ifa.ifa_name)
            let parts = ip.split(separator: ".").compactMap { Int($0) }
            if parts.count == 4, parts[0] == 100, (64...127).contains(parts[1]) {
                tailscale.append(ip)
            } else if name.hasPrefix("en") || name.hasPrefix("bridge") {
                lan.append(ip)
            }
        }
        var result = lan
        if let local = Host.current().localizedName {
            let mdns = local.replacingOccurrences(of: " ", with: "-")
                .filter { $0.isLetter || $0.isNumber || $0 == "-" } + ".local"
            result.append(mdns)
        }
        return result + tailscale
    }
}

// MARK: - QR

enum QR {
    static func image(_ text: String, size: CGFloat) -> NSImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(text.data(using: .utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let out = filter.outputImage else { return nil }
        let scale = size / out.extent.width
        let scaled = out.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let rep = NSCIImageRep(ciImage: scaled)
        let img = NSImage(size: rep.size)
        img.addRepresentation(rep)
        return img
    }
}
