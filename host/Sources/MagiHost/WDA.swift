import Foundation

/// Minimal client for appium/WebDriverAgent's HTTP API.
final class WDAClient {
    let base: URL
    private(set) var sessionId: String?
    private let http: URLSession

    init(base: URL) {
        self.base = base
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]  // never route device traffic through a system proxy
        cfg.timeoutIntervalForRequest = 15
        cfg.httpMaximumConnectionsPerHost = 4
        http = URLSession(configuration: cfg)
    }

    struct WDAError: Error, CustomStringConvertible { let description: String }

    @discardableResult
    func request(_ method: String, _ path: String, _ body: Any? = nil, timeout: TimeInterval = 15) async throws -> Any? {
        var req = URLRequest(url: URL(string: path, relativeTo: base)!)
        req.httpMethod = method
        req.timeoutInterval = timeout
        if let body {
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, resp) = try await http.data(for: req)
        let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let value = obj?["value"]
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            let msg = (value as? [String: Any])?["message"] as? String ?? "HTTP \(http.statusCode)"
            throw WDAError(description: msg)
        }
        return value
    }

    func status() async -> Bool {
        (try? await request("GET", "/status", timeout: 3)) != nil
    }

    func ensureSession() async throws -> String {
        if let s = sessionId { return s }
        // Don't wait for the app to go idle/quiescent before and after every gesture:
        // that wait is what made each swipe take seconds and pile up.
        let caps: [String: Any] = ["shouldWaitForQuiescence": false, "waitForIdleTimeout": 0,
                                   "shouldUseTestManagerForVisibilityDetection": false]
        let v = try await request("POST", "/session", ["capabilities": ["alwaysMatch": caps, "firstMatch": [[String: Any]()]]], timeout: 30)
        guard let dict = v as? [String: Any], let sid = dict["sessionId"] as? String else {
            throw WDAError(description: "无法创建 WDA 会话")
        }
        sessionId = sid
        _ = try? await request("POST", "/session/\(sid)/appium/settings", ["settings": [
            "waitForIdleTimeout": 0, "animationCoolOffTimeout": 0,
            // Every command first snapshots the foreground app's accessibility tree; in big apps
            // (WeChat…) a full snapshot takes 4–8 s per tap. We only use coordinates, so keep it shallow.
            "snapshotMaxDepth": 1,
        ]], timeout: 10)
        return sid
    }

    /// Runs a session-scoped command, recreating the session once if it went stale.
    @discardableResult
    func sessionCall(_ method: String, _ path: String, _ body: Any? = nil, timeout: TimeInterval = 15) async throws -> Any? {
        let sid = try await ensureSession()
        do {
            return try await request(method, "/session/\(sid)\(path)", body, timeout: timeout)
        } catch let error as WDAError {
            // Only a real WDA "invalid session" error warrants a retry. Network errors must not be
            // retried: the gesture may already have run, and replaying it caused phantom swipes.
            let text = error.description.lowercased()
            if text.contains("session") {
                sessionId = nil
                let sid2 = try await ensureSession()
                return try await request(method, "/session/\(sid2)\(path)", body, timeout: timeout)
            }
            throw error
        }
    }

    func windowSize() async throws -> CGSize {
        let v = try await request("GET", "/window/size")
        guard let d = v as? [String: Any], let w = d["width"] as? Double, let h = d["height"] as? Double else {
            throw WDAError(description: "bad window size")
        }
        return CGSize(width: w, height: h)
    }

    func setStreamSettings(fps: Int, scale: Int, quality: Int) async {
        _ = try? await sessionCall("POST", "/appium/settings", ["settings": [
            "mjpegServerFramerate": fps,
            "mjpegScalingFactor": scale,
            "mjpegServerScreenshotQuality": quality,
            "mjpegFixOrientation": true,
        ]])
    }

    // MARK: gestures (points)

    func tap(_ p: CGPoint) async throws {
        try await sessionCall("POST", "/wda/tap", ["x": p.x, "y": p.y])
    }

    func touchAndHold(_ p: CGPoint, duration: Double) async throws {
        try await sessionCall("POST", "/wda/touchAndHold", ["x": p.x, "y": p.y, "duration": duration])
    }

    func swipe(from a: CGPoint, to b: CGPoint, durationMs: Int, holdMs: Int = 0) async throws {
        var steps: [[String: Any]] = [
            ["type": "pointerMove", "duration": 0, "x": a.x, "y": a.y],
            ["type": "pointerDown", "button": 0],
        ]
        if holdMs > 0 { steps.append(["type": "pause", "duration": holdMs]) }
        steps.append(["type": "pointerMove", "duration": max(durationMs, 16), "x": b.x, "y": b.y])
        steps.append(["type": "pointerUp", "button": 0])
        try await sessionCall("POST", "/actions", ["actions": [[
            "type": "pointer", "id": "finger1",
            "parameters": ["pointerType": "touch"],
            "actions": steps,
        ]]], timeout: 30)
    }

    func type(_ text: String) async throws {
        // Typing has to find the keyboard, which needs a deeper snapshot.
        _ = try? await sessionCall("POST", "/appium/settings", ["settings": ["snapshotMaxDepth": 50]])
        defer { Task { _ = try? await self.sessionCall("POST", "/appium/settings", ["settings": ["snapshotMaxDepth": 1]]) } }
        try await sessionCall("POST", "/wda/keys", ["value": [text], "frequency": 60], timeout: 60)
    }

    /// Full-resolution PNG of the screen.
    func screenshot() async throws -> Data {
        guard let b64 = try await request("GET", "/screenshot", timeout: 20) as? String,
              let data = Data(base64Encoded: b64, options: .ignoreUnknownCharacters) else {
            throw WDAError(description: "截屏失败")
        }
        return data
    }

    func pressButton(_ name: String) async throws {
        try await sessionCall("POST", "/wda/pressButton", ["name": name])
    }

    func isLocked() async -> Bool {
        ((try? await request("GET", "/wda/locked", timeout: 5)) as? Bool) ?? false
    }

    func home() async throws { try await request("POST", "/wda/homescreen", [String: Any]()) }
    func lock() async throws { try await request("POST", "/wda/lock", [String: Any]()) }
    func unlock() async throws { try await request("POST", "/wda/unlock", [String: Any]()) }
}

/// Reads WDA's MJPEG stream (multipart with Content-Length headers).
final class MJPEGReader: NSObject, URLSessionDataDelegate {
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var buffer = Data()
    private let onFrame: (Data) -> Void
    private let onEnd: (Error?) -> Void
    private let queue = OperationQueue()

    init(onFrame: @escaping (Data) -> Void, onEnd: @escaping (Error?) -> Void) {
        self.onFrame = onFrame
        self.onEnd = onEnd
        queue.maxConcurrentOperationCount = 1
    }

    func start(_ url: URL) {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]  // never route device traffic through a system proxy
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = .infinity
        session = URLSession(configuration: cfg, delegate: self, delegateQueue: queue)
        task = session?.dataTask(with: url)
        task?.resume()
    }

    func stop() {
        task?.cancel()
        session?.invalidateAndCancel()
        task = nil
        session = nil
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        // URLSession splits multipart/x-mixed-replace itself and calls this once per part.
        flushRawJPEG()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        buffer.append(data)
        if buffer.starts(with: [0xFF, 0xD8]) {
            // Part bodies delivered without part headers: a complete JPEG ends with EOI.
            if buffer.count > 4, buffer[buffer.endIndex - 2] == 0xFF, buffer[buffer.endIndex - 1] == 0xD9 { flushRawJPEG() }
        } else {
            parse()
        }
        if buffer.count > 8 * 1024 * 1024 { buffer.removeAll() }
    }

    private func flushRawJPEG() {
        if buffer.starts(with: [0xFF, 0xD8]), buffer.count > 4 { onFrame(buffer) }
        buffer = Data()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        onEnd(error)
    }

    private static let headerEnd = Data("\r\n\r\n".utf8)

    private func parse() {
        while true {
            guard let hdrRange = buffer.range(of: Self.headerEnd) else { return }
            let header = String(decoding: buffer[buffer.startIndex..<hdrRange.lowerBound], as: UTF8.self)
            var length: Int?
            for line in header.components(separatedBy: "\r\n") {
                let lower = line.lowercased()
                if lower.hasPrefix("content-length:") {
                    length = Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces))
                }
            }
            if let length {
                let start = hdrRange.upperBound
                guard buffer.distance(from: start, to: buffer.endIndex) >= length else { return }
                let end = buffer.index(start, offsetBy: length)
                let jpeg = Data(buffer[start..<end])
                buffer = Data(buffer[end...])
                onFrame(jpeg)
            } else {
                // No length: fall back to SOI/EOI scanning.
                let start = hdrRange.upperBound
                guard let eoi = buffer.range(of: Data([0xFF, 0xD9]), in: start..<buffer.endIndex) else { return }
                let jpeg = Data(buffer[start..<eoi.upperBound])
                buffer = Data(buffer[eoi.upperBound...])
                if jpeg.starts(with: [0xFF, 0xD8]) { onFrame(jpeg) }
            }
        }
    }
}
