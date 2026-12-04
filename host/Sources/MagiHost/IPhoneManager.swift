import Foundation

/// Discovers paired iPhones/iPads via `devicectl` and keeps an IPhoneTarget per device.
final class IPhoneManager {
    static let shared = IPhoneManager()
    var config = HostConfig.load()
    private var targets: [String: IPhoneTarget] = [:]
    private var nextIndex = 0
    private var timer: DispatchSourceTimer?
    private let scanQueue = DispatchQueue(label: "iphone.scan")

    func start() {
        let t = DispatchSource.makeTimerSource(queue: scanQueue)
        t.schedule(deadline: .now(), repeating: 8)
        t.setEventHandler { [weak self] in self?.scan() }
        t.resume()
        timer = t
    }

    func setEnabled(_ udid: String, _ on: Bool) {
        config.disabledDevices.removeAll { $0 == udid }
        if !on { config.disabledDevices.append(udid) }
        config.save()
    }

    func shutdownAll() {
        hubQueue.sync { for t in targets.values { t.shutdown() } }
    }

    /// Scan now (e.g. right after the user taps restart) instead of waiting for the timer.
    func rescan() { scanQueue.async { self.scan() } }

    private func scan() {
        let records = Self.listDevices()
        hubQueue.async {
            for r in records {
                if let t = self.targets[r.udid] {
                    if !t.record.sameDevice(r) { t.update(record: r) } else { t.record.tunnelIP = r.tunnelIP }
                } else {
                    let enabled = !self.config.disabledDevices.contains(r.udid)
                    let t = IPhoneTarget(record: r, index: self.nextIndex, enabled: enabled)
                    self.nextIndex += 1
                    self.targets[r.udid] = t
                    Hub.shared.add(t)
                    Log.info("found \(r.name) \(r.udid) \(r.transport) reachable=\(r.reachable)")
                    if enabled { t.launch() }
                }
            }
        }
    }

    static func listDevices() -> [DeviceRecord] {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("magicontrol-devices-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: out) }
        Proc.run("/usr/bin/xcrun", ["devicectl", "list", "devices", "--json-output", out.path, "--quiet"], timeout: 30)
        guard let data = try? Data(contentsOf: out),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = root["result"] as? [String: Any],
              let devices = result["devices"] as? [[String: Any]] else { return [] }
        var records: [DeviceRecord] = []
        for d in devices {
            let hw = d["hardwareProperties"] as? [String: Any] ?? [:]
            let dp = d["deviceProperties"] as? [String: Any] ?? [:]
            let cp = d["connectionProperties"] as? [String: Any] ?? [:]
            guard (hw["platform"] as? String) == "iOS",
                  (hw["reality"] as? String) == "physical",
                  (cp["pairingState"] as? String) == "paired",
                  let udid = hw["udid"] as? String else { continue }
            let tunnel = cp["tunnelState"] as? String ?? ""
            records.append(DeviceRecord(
                udid: udid,
                name: dp["name"] as? String ?? "iPhone",
                model: hw["marketingName"] as? String ?? (hw["productType"] as? String ?? "iPhone"),
                transport: cp["transportType"] as? String ?? "localNetwork",
                reachable: tunnel != "unavailable",
                tunnelIP: tunnel == "connected" ? cp["tunnelIPAddress"] as? String : nil,
                productType: hw["productType"] as? String))
        }
        return records
    }
}
