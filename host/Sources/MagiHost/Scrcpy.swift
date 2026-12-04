import Foundation
import VideoToolbox
import CoreMedia
import CoreVideo

// Android phones are driven through the scrcpy server (https://github.com/Genymobile/scrcpy,
// Apache-2.0): a small program pushed to the phone over adb and run with shell rights. It streams
// the screen as H.264 and injects touches/keys. Nothing is installed on the phone. This file is the
// Mac side of its protocol (v5.0.1 — the version must match the bundled server exactly).

// MARK: - adb

enum ADB {
    static let path: String? = {
        if let p = Proc.which("adb") { return p }
        let sdk = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Android/sdk/platform-tools/adb").path
        return FileManager.default.isExecutableFile(atPath: sdk) ? sdk : nil
    }()

    @discardableResult
    static func run(_ args: [String], timeout: TimeInterval = 15) -> (code: Int32, out: String) {
        guard let path else { return (-1, "") }
        return Proc.run(path, args, timeout: timeout, mergeErrors: true)
    }

    /// `adb -s <serial> shell <command>`; the command is one string, interpreted by the phone's shell.
    @discardableResult
    static func shell(_ serial: String, _ command: String, timeout: TimeInterval = 15) -> String {
        run(["-s", serial, "shell", command], timeout: timeout).out
    }

    /// Binary stdout of a command (screenshots).
    static func data(_ args: [String], timeout: TimeInterval = 20) -> Data? {
        guard let path else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        var data = Data()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { data = pipe.fileHandleForReading.readDataToEndOfFile(); done.signal() }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            p.terminate()
            return nil
        }
        p.waitUntilExit()
        return p.terminationStatus == 0 ? data : nil
    }
}

// MARK: - blocking loopback socket

private final class Sock {
    private let fd: Int32

    init?(port: UInt16) {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if r != 0 { close(fd); return nil }
    }

    deinit { close(fd) }

    /// Exactly `n` bytes, or nil when the connection ended.
    func read(_ n: Int) -> Data? {
        guard n > 0 else { return Data() }
        var data = Data(count: n)
        var got = 0
        let ok = data.withUnsafeMutableBytes { (buf: UnsafeMutableRawBufferPointer) -> Bool in
            while got < n {
                let r = recv(fd, buf.baseAddress! + got, n - got, 0)
                if r > 0 { got += r } else if r < 0 && errno == EINTR { continue } else { return false }
            }
            return true
        }
        return ok ? data : nil
    }

    @discardableResult
    func write(_ data: Data) -> Bool {
        data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) -> Bool in
            var sent = 0
            while sent < buf.count {
                let r = send(fd, buf.baseAddress! + sent, buf.count - sent, 0)
                if r > 0 { sent += r } else if r < 0 && errno == EINTR { continue } else { return false }
            }
            return true
        }
    }

    /// Unblocks a thread sitting in `read`.
    func shutdown() { Darwin.shutdown(fd, SHUT_RDWR) }
}

private extension Data {
    mutating func be(_ v: UInt16) { append(UInt8(v >> 8)); append(UInt8(v & 0xff)) }
    mutating func be(_ v: UInt32) { for s in stride(from: 24, through: 0, by: -8) { append(UInt8((v >> UInt32(s)) & 0xff)) } }
    mutating func be(_ v: UInt64) { for s in stride(from: 56, through: 0, by: -8) { append(UInt8((v >> UInt64(s)) & 0xff)) } }
    func u32(_ at: Int) -> UInt32 {
        let b = startIndex + at
        return UInt32(self[b]) << 24 | UInt32(self[b + 1]) << 16 | UInt32(self[b + 2]) << 8 | UInt32(self[b + 3])
    }
}

// MARK: - one run of the scrcpy server

final class ScrcpySession {
    struct Options: Equatable {
        var bitrate = 16_000_000
        var maxFps = 60
        var maxSize = 2400
    }

    enum Key: UInt32 {
        case home = 3, back = 4, volumeUp = 24, volumeDown = 25, power = 26, enter = 66, del = 67, menu = 82
        case appSwitch = 187, sleep = 223, wakeup = 224
    }
    enum Touch: UInt8 { case down = 0, up = 1, move = 2, cancel = 3 }
    enum Panel: UInt8 { case notifications = 5, settings = 6, collapse = 7 }

    static let version = "5.0.1"
    static var serverJar: String? {
        var candidates: [String] = []
        if let r = Bundle.main.resourceURL { candidates.append(r.appendingPathComponent("scrcpy-server").path) }
        candidates.append(HostConfig.dir.appendingPathComponent("scrcpy-server").path)
        // Running from `swift run` in the repository.
        var dir = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
        for _ in 0..<6 {
            candidates.append(dir.appendingPathComponent("vendor/scrcpy/scrcpy-server-v\(version)").path)
            dir.deleteLastPathComponent()
        }
        return candidates.first { FileManager.default.fileExists(atPath: $0) }
    }

    /// The picture's pixel size (sent at start and whenever it changes: rotation, fold/unfold).
    var onSize: ((Int, Int) -> Void)?
    var onFrame: ((CVPixelBuffer) -> Void)?
    /// Called once, with the reason, when the session is over (unless `stop()` ended it).
    var onClosed: ((String) -> Void)?

    private let serial: String
    private let name: String
    private let options: Options
    private let scid = UInt32.random(in: 1..<0x7fff_ffff)
    private let lock = NSLock()
    private var proc: Process?
    private var video: Sock?
    private var control: Sock?
    private var port: UInt16 = 0
    private var stopped = false
    private var closedReported = false
    private var size: (Int, Int) = (0, 0)
    private var lastServerLine = ""
    private let writeQueue = DispatchQueue(label: "scrcpy.control", qos: .userInteractive)
    private let decoder = H264Decoder()

    init(serial: String, name: String, options: Options) {
        self.serial = serial
        self.name = name
        self.options = options
    }

    var videoSize: (Int, Int) { lock.lock(); defer { lock.unlock() }; return size }

    func start() {
        let t = Thread { [self] in run() }
        t.name = "scrcpy.video"
        t.qualityOfService = .userInteractive
        t.start()
    }

    func stop() {
        lock.lock()
        let was = stopped
        stopped = true
        let (v, c, p, port) = (video, control, proc, self.port)
        lock.unlock()
        guard !was else { return }
        v?.shutdown(); c?.shutdown()
        if let p, p.isRunning { p.terminate() }
        if port != 0 {
            let serial = self.serial
            DispatchQueue.global(qos: .utility).async { ADB.run(["-s", serial, "forward", "--remove", "tcp:\(port)"], timeout: 5) }
        }
    }

    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    private func fail(_ why: String) {
        lock.lock()
        let report = !stopped && !closedReported
        closedReported = true
        lock.unlock()
        if report { Log.info("[\(name)] scrcpy ended: \(why)") }
        stop()
        if report { onClosed?(why) }
    }

    private func run() {
        guard let jar = Self.serverJar else { fail("找不到 scrcpy-server，请重新运行 scripts/build-host.sh"); return }
        let push = ADB.run(["-s", serial, "push", jar, "/data/local/tmp/magicontrol-scrcpy.jar"], timeout: 30)
        guard push.code == 0 else { fail("无法把控制程序推到手机：\(push.out.trimmingCharacters(in: .whitespacesAndNewlines))"); return }
        if isStopped { return }

        let scidText = String(format: "%08x", scid)
        let fwd = ADB.run(["-s", serial, "forward", "tcp:0", "localabstract:scrcpy_\(scidText)"], timeout: 10)
        guard fwd.code == 0, let port = UInt16(fwd.out.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            fail("adb forward 失败：\(fwd.out.trimmingCharacters(in: .whitespacesAndNewlines))"); return
        }
        lock.lock(); self.port = port; lock.unlock()

        let p = Process()
        p.executableURL = URL(fileURLWithPath: ADB.path ?? "/usr/bin/false")
        p.arguments = ["-s", serial, "shell",
                       "CLASSPATH=/data/local/tmp/magicontrol-scrcpy.jar", "app_process", "/", "com.genymobile.scrcpy.Server", Self.version,
                       "scid=\(scidText)", "log_level=info", "audio=false", "tunnel_forward=true",
                       "video_bit_rate=\(options.bitrate)", "max_fps=\(options.maxFps)", "max_size=\(options.maxSize)",
                       // Looking at a thumbnail must not light the phone up; opening it wakes it explicitly.
                       "power_on=false", "clipboard_autosync=false"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = FileHandle.nullDevice
        pipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard !d.isEmpty, let self else { h.readabilityHandler = nil; return }
            for line in String(decoding: d, as: UTF8.self).split(whereSeparator: \.isNewline) {
                Log.info("[\(self.name)] scrcpy: \(line)")
                self.lock.lock(); self.lastServerLine = String(line); self.lock.unlock()
            }
        }
        do { try p.run() } catch { fail("无法运行 adb"); return }
        lock.lock(); proc = p; let stoppedNow = stopped; lock.unlock()
        if stoppedNow { p.terminate(); return }

        // adb accepts the connection even before the server listens; the dummy byte tells them apart.
        var first: Sock?
        for _ in 0..<100 {
            if isStopped { return }
            if !p.isRunning { break }
            if let s = Sock(port: port), s.read(1) != nil { first = s; break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        guard let videoSock = first, let controlSock = Sock(port: port) else {
            lock.lock(); let line = lastServerLine; lock.unlock()
            fail(line.isEmpty ? "手机上的控制程序没有启动" : line); return
        }
        lock.lock(); video = videoSock; control = controlSock; let stoppedNow2 = stopped; lock.unlock()
        if stoppedNow2 { videoSock.shutdown(); controlSock.shutdown(); return }

        // Nothing we need comes back on the control channel, but it must be drained.
        let drain = Thread {
            while true {
                guard let t = controlSock.read(1) else { return }
                switch t[t.startIndex] {
                case 0: guard let n = controlSock.read(4), controlSock.read(Int(n.u32(0))) != nil else { return }
                case 1: guard controlSock.read(8) != nil else { return }
                case 2:
                    guard let h = controlSock.read(4) else { return }
                    let len = Int(h[h.startIndex + 2]) << 8 | Int(h[h.startIndex + 3])
                    guard controlSock.read(len) != nil else { return }
                default: return
                }
            }
        }
        drain.start()

        guard videoSock.read(64) != nil, let codec = videoSock.read(4) else { fail("连接中断"); return }
        guard codec.u32(0) == 0x6832_3634 else { fail("手机没有给出 H.264 画面（\(String(codec.u32(0), radix: 16))）"); return }
        Log.info("[\(name)] scrcpy connected")

        while true {
            guard let h = videoSock.read(12) else { break }
            if h[h.startIndex] & 0x80 != 0 {
                let w = Int(h.u32(4)), ht = Int(h.u32(8))
                lock.lock(); size = (w, ht); lock.unlock()
                Log.info("[\(name)] screen \(w)x\(ht)")
                onSize?(w, ht)
                continue
            }
            let config = h[h.startIndex] & 0x40 != 0
            let len = Int(h.u32(8))
            guard len > 0, len < 32_000_000, let payload = videoSock.read(len) else { break }
            if config {
                decoder.configure(payload)
            } else {
                switch decoder.decode(payload) {
                case .frame(let pb): onFrame?(pb)
                case .needKey: resetVideo()
                case .skipped: break
                }
            }
        }
        lock.lock(); let line = lastServerLine; lock.unlock()
        fail(line.contains("ERROR") || line.contains("Exception") ? line : "与手机的连接断开")
    }

    // MARK: control messages (big endian; see scrcpy's ControlMessageReader)

    private func send(_ data: Data) {
        lock.lock(); let c = control; lock.unlock()
        guard let c else { return }
        writeQueue.async { c.write(data) }
    }

    /// `x`, `y` are 0…1 across the current picture.
    func touch(_ action: Touch, x: Double, y: Double, pointer: UInt64 = 0) {
        let (w, h) = videoSize
        guard w > 0, h > 0 else { return }
        var d = Data([2, action.rawValue])
        d.be(pointer)
        d.be(UInt32(min(max(x, 0), 1) * Double(w - 1)))
        d.be(UInt32(min(max(y, 0), 1) * Double(h - 1)))
        d.be(UInt16(w)); d.be(UInt16(h))
        d.be(UInt16(action == .up || action == .cancel ? 0 : 0xffff))
        d.be(UInt32(0)); d.be(UInt32(0))
        send(d)
    }

    func key(_ key: Key, down: Bool) {
        var d = Data([0, down ? 0 : 1])
        d.be(key.rawValue); d.be(UInt32(0)); d.be(UInt32(0))
        send(d)
    }

    func press(_ k: Key) { key(k, down: true); key(k, down: false) }

    /// Types text: plain ASCII as key events, anything else through the phone's clipboard + paste.
    func type(_ s: String) {
        var ascii = ""
        var other = ""
        func flush() {
            if !ascii.isEmpty {
                var bytes = Array(ascii.utf8)[...]
                while !bytes.isEmpty {
                    let chunk = bytes.prefix(250)
                    bytes = bytes.dropFirst(chunk.count)
                    var d = Data([1]); d.be(UInt32(chunk.count)); d.append(contentsOf: chunk)
                    send(d)
                }
                ascii = ""
            }
            if !other.isEmpty {
                let bytes = Array(other.utf8)
                var d = Data([9]); d.be(UInt64(0)); d.append(1); d.be(UInt32(bytes.count)); d.append(contentsOf: bytes)
                send(d)
                other = ""
            }
        }
        for ch in s {
            if ch == "\n" || ch == "\r\n" { flush(); press(.enter); continue }
            if ch == "\u{7F}" || ch == "\u{8}" { flush(); press(.del); continue }
            if ch.isASCII, let v = ch.asciiValue, v >= 0x20 {
                if !other.isEmpty { flush() }
                ascii.append(ch)
            } else {
                if !ascii.isEmpty { flush() }
                other.append(ch)
            }
        }
        flush()
    }

    func panel(_ p: Panel) { send(Data([p.rawValue])) }

    /// Restart capture on the phone: the next frame is a key frame.
    func resetVideo() { send(Data([17])) }
}

// MARK: - H.264 (Annex B, as Android's MediaCodec emits it) → pixel buffers

final class H264Decoder {
    enum Result {
        case frame(CVPixelBuffer)
        case skipped
        /// Cannot continue without a key frame.
        case needKey
    }

    private var sps: Data?
    private var pps: Data?
    private var format: CMFormatDescription?
    private var session: VTDecompressionSession?
    private var waitingForKey = true
    private var askedForKeyAt = Date.distantPast

    deinit { if let s = session { VTDecompressionSessionInvalidate(s) } }

    /// NAL units of an Annex-B buffer (start codes 00 00 01 / 00 00 00 01 removed).
    static func nals(_ data: Data) -> [Range<Int>] {
        var out: [Range<Int>] = []
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let b = raw.bindMemory(to: UInt8.self)
            let n = b.count
            var start = -1
            var i = 0
            while i + 2 < n {
                if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
                    if start >= 0 {
                        var end = i
                        while end > start, b[end - 1] == 0 { end -= 1 }
                        if end > start { out.append(start..<end) }
                    }
                    start = i + 3
                    i += 3
                } else {
                    i += 1
                }
            }
            if start >= 0, start < n { out.append(start..<n) }
        }
        return out
    }

    /// Parameter sets (SPS/PPS) — a new stream, possibly with a new picture size.
    func configure(_ data: Data) {
        let base = data.startIndex
        var changed = false
        for r in Self.nals(data) {
            let nal = data.subdata(in: (base + r.lowerBound)..<(base + r.upperBound))
            guard let first = nal.first else { continue }
            switch first & 0x1f {
            case 7: if sps != nal { sps = nal; changed = true }
            case 8: if pps != nal { pps = nal; changed = true }
            default: break
            }
        }
        guard changed || format == nil, let sps, let pps else { return }
        var fmt: CMFormatDescription?
        let st = sps.withUnsafeBytes { (s: UnsafeRawBufferPointer) -> OSStatus in
            pps.withUnsafeBytes { (p: UnsafeRawBufferPointer) -> OSStatus in
                let ptrs = [s.bindMemory(to: UInt8.self).baseAddress!, p.bindMemory(to: UInt8.self).baseAddress!]
                let sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: 2,
                                                                           parameterSetPointers: ptrs, parameterSetSizes: sizes,
                                                                           nalUnitHeaderLength: 4, formatDescriptionOut: &fmt)
            }
        }
        guard st == noErr, let fmt else { return }
        format = fmt
        if let s = session { VTDecompressionSessionInvalidate(s); session = nil }
        waitingForKey = true
    }

    private func makeSession() -> Bool {
        guard let format else { return false }
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var s: VTDecompressionSession?
        guard VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: nil,
                                           imageBufferAttributes: attrs as CFDictionary, outputCallback: nil,
                                           decompressionSessionOut: &s) == noErr, let s else { return false }
        VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        session = s
        return true
    }

    private func needKey() -> Result {
        waitingForKey = true
        // Asking restarts capture on the phone; don't do that in a loop.
        guard Date().timeIntervalSince(askedForKeyAt) > 1 else { return .skipped }
        askedForKeyAt = Date()
        return .needKey
    }

    func decode(_ data: Data) -> Result {
        let base = data.startIndex
        var sample = Data(capacity: data.count + 16)
        var isKey = false
        var inlineConfig = Data()
        for r in Self.nals(data) {
            let type = data[base + r.lowerBound] & 0x1f
            switch type {
            case 7, 8:
                // Some encoders repeat the parameter sets in front of key frames.
                inlineConfig.append(contentsOf: [0, 0, 0, 1])
                inlineConfig.append(data[(base + r.lowerBound)..<(base + r.upperBound)])
            case 9: break
            default:
                if type == 5 { isKey = true }
                var len = UInt32(r.count).bigEndian
                withUnsafeBytes(of: &len) { sample.append(contentsOf: $0) }
                sample.append(data[(base + r.lowerBound)..<(base + r.upperBound)])
            }
        }
        if !inlineConfig.isEmpty { configure(inlineConfig) }
        guard !sample.isEmpty else { return .skipped }
        if waitingForKey {
            guard isKey else { return needKey() }
            waitingForKey = false
        }
        if session == nil, !makeSession() { return needKey() }
        guard let session, let format else { return .skipped }

        var block: CMBlockBuffer?
        let count = sample.count
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: count, blockAllocator: nil,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: count, flags: 0,
                                                 blockBufferOut: &block) == noErr, let block else { return .skipped }
        let copied = sample.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: count) }
        guard copied == noErr else { return .skipped }
        var sb: CMSampleBuffer?
        var sampleSize = count
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
                                        sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1,
                                        sampleSizeArray: &sampleSize, sampleBufferOut: &sb) == noErr, let sb else { return .skipped }
        var result: CVPixelBuffer?
        // No async flag: the handler runs before this call returns.
        let st = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sb, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
            if status == noErr { result = image }
        }
        if st != noErr || result == nil {
            VTDecompressionSessionInvalidate(session)
            self.session = nil
            return needKey()
        }
        return .frame(result!)
    }
}

// MARK: - Wi-Fi hop

import Network

/// A loopback port that forwards to a phone's adb port on the LAN.
///
/// macOS only lets a process reach LAN addresses when the app responsible for it has the Local
/// Network permission. The adb server is a long-lived daemon that may have been started by anything
/// (a terminal, an IDE), so its `adb connect <ip>` can fail with "No route to host" although the
/// phone is right there. MagiHost has the permission, so it carries the bytes and adb only ever
/// talks to 127.0.0.1.
final class AdbRelay {
    private static var relays: [String: AdbRelay] = [:]
    private static let lock = NSLock()
    private static let queue = DispatchQueue(label: "adb.relay", qos: .userInteractive)

    /// The loopback port that leads to `ip:5555` (nil if no port could be opened).
    static func port(for ip: String) -> UInt16? {
        lock.lock(); defer { lock.unlock() }
        if let r = relays[ip] { return r.port }
        guard let r = AdbRelay(ip: ip) else { return nil }
        relays[ip] = r
        return r.port
    }

    let port: UInt16
    private let listener: NWListener

    private init?(ip: String) {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        guard let l = try? NWListener(using: params) else { return nil }
        let ready = DispatchSemaphore(value: 0)
        l.stateUpdateHandler = { s in
            switch s {
            case .ready, .failed, .cancelled: ready.signal()
            default: break
            }
        }
        l.newConnectionHandler = { inbound in
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            tcp.connectionTimeout = 5
            let out = NWConnection(host: NWEndpoint.Host(ip), port: 5555, using: NWParameters(tls: nil, tcp: tcp))
            Self.pipe(inbound, out)
            Self.pipe(out, inbound)
            inbound.start(queue: Self.queue)
            out.start(queue: Self.queue)
        }
        l.start(queue: Self.queue)
        _ = ready.wait(timeout: .now() + 2)
        guard let p = l.port?.rawValue, p != 0 else { l.cancel(); return nil }
        listener = l
        port = p
    }

    private static func pipe(_ a: NWConnection, _ b: NWConnection) {
        a.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { data, _, done, err in
            if let data, !data.isEmpty {
                b.send(content: data, completion: .contentProcessed { e in
                    if e != nil { a.cancel(); b.cancel() } else if !done && err == nil { pipe(a, b) }
                })
            }
            if done || err != nil {
                // Let what is queued go out, then close both ways (adb sees a dropped device).
                b.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                    a.cancel(); b.cancel()
                })
            } else if data == nil || data!.isEmpty {
                pipe(a, b)
            }
        }
    }
}
