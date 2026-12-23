import Foundation

/// Monitors USB-attached Android devices via `adb` and manages bidirectional TCP port tunnels.
public final class ADBManager: @unchecked Sendable {
    public var onDevicesChanged: (@Sendable ([ADBDeviceInfo]) -> Void)?

    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var monitoring = false
    private var activeForwardSerial: String?
    private var latestDevices: [ADBDeviceInfo] = []
    public private(set) var adbPath: String?

    public init() {
        self.adbPath = Self.locateADB()
    }

    public static func locateADB() -> String? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let resURL = Bundle.main.resourceURL {
            candidates.append(resURL.appendingPathComponent("adb").path)
        }
        candidates.append(contentsOf: [
            "/opt/homebrew/share/android-commandlinetools/platform-tools/adb",
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb",
            NSHomeDirectory() + "/Library/Android/sdk/platform-tools/adb",
            "/usr/local/share/android-commandlinetools/platform-tools/adb",
        ])
        for path in candidates {
            if fm.isExecutableFile(atPath: path) {
                return path
            }
        }
        // Fallback to PATH lookup
        if let output = try? runProcess("/usr/bin/which", arguments: ["adb"], timeout: 2.0),
           !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let found = output.trimmingCharacters(in: .whitespacesAndNewlines)
            if fm.isExecutableFile(atPath: found) { return found }
        }
        return nil
    }

    public func currentDevices() -> [ADBDeviceInfo] {
        lock.lock()
        defer { lock.unlock() }
        return latestDevices
    }

    public func startMonitoring() {
        lock.lock()
        guard !monitoring else { lock.unlock(); return }
        monitoring = true
        adbPath = Self.locateADB()
        let q = DispatchQueue(label: "com.beamline.adb", qos: .utility)
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 0.5, repeating: 3.0)
        t.setEventHandler { [weak self] in
            self?.pollOnce()
        }
        timer = t
        lock.unlock()
        t.resume()
    }

    public func stopMonitoring() {
        lock.lock()
        monitoring = false
        let t = timer
        timer = nil
        lock.unlock()
        t?.cancel()
    }

    public func refreshNow() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.pollOnce()
        }
    }

    public func reconnectTunnels() {
        lock.lock()
        activeForwardSerial = nil
        lock.unlock()
        refreshNow()
    }

    private func pollOnce() {
        if adbPath == nil {
            adbPath = Self.locateADB()
        }
        guard let adb = adbPath else {
            updateDevices([])
            return
        }
        guard let raw = try? Self.runProcess(adb, arguments: ["devices", "-l"], timeout: 4.0) else {
            updateDevices([])
            return
        }

        var devices: [ADBDeviceInfo] = []
        let lines = raw.components(separatedBy: .newlines)
        for line in lines.dropFirst() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("*") else { continue }
            let parts = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard parts.count >= 2 else { continue }
            let serial = parts[0]
            let state = parts[1]
            // Ignore wireless ADB entries (IP:port or _adb-tls-connect._tcp) so only wired USB tunnels are treated as wired
            if (serial.contains(":") && !serial.hasPrefix("emulator-")) || serial.contains("_adb-tls-connect") || serial.contains("_adb._tcp") {
                continue
            }

            var model = "Android Device"
            for token in parts.dropFirst(2) where token.hasPrefix("model:") {
                model = token.dropFirst(6).replacingOccurrences(of: "_", with: " ")
            }

            var forwardOK = false
            var reverseOK = false
            var speedHint: String?

            if state == "device" {
                forwardOK = ensureForward(adb: adb, serial: serial)
                reverseOK = ensureReverse(adb: adb, serial: serial)
                speedHint = queryUSBSpeedHint(adb: adb, serial: serial)
            }

            devices.append(ADBDeviceInfo(
                serial: serial,
                state: state,
                model: model,
                forwardActive: forwardOK,
                reverseActive: reverseOK,
                usbSpeedHint: speedHint
            ))
        }

        updateDevices(devices)
    }

    private func ensureForward(adb: String, serial: String) -> Bool {
        let localPort = "tcp:\(BeamlineConstants.adbForwardPort)"
        let remotePort = "tcp:\(BeamlineConstants.defaultPort)"
        if let list = try? Self.runProcess(adb, arguments: ["-s", serial, "forward", "--list"], timeout: 3.0),
           list.contains("\(localPort) \(remotePort)") {
            return true
        }
        let ok = (try? Self.runProcess(adb, arguments: ["-s", serial, "forward", localPort, remotePort], timeout: 4.0)) != nil
        if ok {
            lock.lock()
            activeForwardSerial = serial
            lock.unlock()
        }
        return ok
    }

    private func ensureReverse(adb: String, serial: String) -> Bool {
        let port = "tcp:\(BeamlineConstants.defaultPort)"
        if let list = try? Self.runProcess(adb, arguments: ["-s", serial, "reverse", "--list"], timeout: 3.0),
           list.contains("\(port) \(port)") {
            return true
        }
        return (try? Self.runProcess(adb, arguments: ["-s", serial, "reverse", port, port], timeout: 4.0)) != nil
    }

    private func queryUSBSpeedHint(adb: String, serial: String) -> String? {
        // Best-effort read of USB controller speed (non-fatal if restricted by SELinux on some builds)
        guard let out = try? Self.runProcess(
            adb,
            arguments: ["-s", serial, "shell", "cat /sys/class/udc/*/current_speed 2>/dev/null | head -n 1"],
            timeout: 2.0
        ) else { return nil }
        let speed = out.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch speed {
        case "super-speed-plus": return "USB 3.2 Gen 2 (10 Gbps)"
        case "super-speed": return "USB 3.x (5 Gbps)"
        case "high-speed": return "USB 2.0 (480 Mbps — consider a USB 3.x cable!)"
        default: return nil
        }
    }

    private func updateDevices(_ devices: [ADBDeviceInfo]) {
        lock.lock()
        let changed = (devices != latestDevices)
        latestDevices = devices
        let cb = onDevicesChanged
        lock.unlock()
        if changed {
            cb?(devices)
        }
    }

    private static func runProcess(_ executable: String, arguments: [String], timeout: Double) throws -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()

        let deadline = Date().addingTimeInterval(timeout)
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if proc.isRunning {
            proc.terminate()
            throw BeamlineError.ioError("Process timed out: \(executable)")
        }
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        guard proc.terminationStatus == 0 else {
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            let errText = String(data: errData, encoding: .utf8) ?? ""
            throw BeamlineError.ioError(errText.isEmpty ? "adb exited \(proc.terminationStatus)" : errText)
        }
        return String(data: data, encoding: .utf8) ?? ""
    }
}
