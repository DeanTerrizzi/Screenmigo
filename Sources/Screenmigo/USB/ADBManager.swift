import Foundation

/// Wired connections for Android: `adb reverse` makes the Mac's server reachable at
/// http://localhost:<port> on the tablet. Localhost is a secure context in browsers, so USB
/// gets hardware H.264 without any certificate warnings, plus lower latency and charging.
final class ADBManager: ObservableObject {
    struct Device: Identifiable, Equatable {
        let serial: String
        let state: String     // "device", "unauthorized", "offline", …
        let model: String?
        var forwarded: Bool
        var id: String { serial }
        var displayName: String { model ?? serial }
    }

    enum ToolState: Equatable {
        case searching
        case missing
        case ready(String)
        case downloading(Double)
        case failed(String)
    }

    @Published private(set) var tool: ToolState = .searching
    @Published private(set) var devices: [Device] = []

    /// Set on the main queue.
    var port: UInt16 = 7070
    var autoSetup = true

    private let worker = DispatchQueue(label: "screenmigo.adb")
    private var timer: Timer?
    private var polling = false
    private var serverStarted = false
    private var forwardedPorts: [String: UInt16] = [:] // worker queue only
    private var progressObservation: NSKeyValueObservation?

    static var toolsDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Screenmigo/platform-tools", isDirectory: true)
    }

    func start() {
        locate()
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.poll() }
        poll()
    }

    func locate() {
        var candidates = [
            ADBManager.toolsDirectory.appendingPathComponent("adb").path,
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb",
            NSHomeDirectory() + "/Library/Android/sdk/platform-tools/adb",
        ]
        for key in ["ANDROID_HOME", "ANDROID_SDK_ROOT"] {
            if let value = ProcessInfo.processInfo.environment[key] { candidates.append(value + "/platform-tools/adb") }
        }
        if let found = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            if tool != .ready(found) { Log.info("Using Android tools at \(found)") }
            tool = .ready(found)
        } else if case .downloading = tool {
            // keep showing progress
        } else {
            tool = .missing
        }
    }

    func poll() {
        guard case .ready(let path) = tool, !polling else { return }
        polling = true
        let port = self.port
        let auto = autoSetup
        worker.async {
            if !self.serverStarted {
                _ = Shell.run(path, ["start-server"], timeout: 20, captureOutput: false)
                self.serverStarted = true
            }
            let result = Shell.run(path, ["devices", "-l"], timeout: 8)
            var found = ADBManager.parseDevices(result.output)
            let present = Set(found.map(\.serial))
            self.forwardedPorts = self.forwardedPorts.filter { present.contains($0.key) }
            for index in found.indices where found[index].state == "device" {
                let serial = found[index].serial
                if auto, self.forwardedPorts[serial] != port {
                    self.forward(path: path, serial: serial, port: port, name: found[index].displayName)
                }
                found[index].forwarded = self.forwardedPorts[serial] == port
            }
            DispatchQueue.main.async {
                if self.devices != found { self.devices = found }
                self.polling = false
            }
        }
    }

    /// Manually forwards the port (when automatic setup is off), then refreshes.
    func setUp(_ serial: String) {
        guard case .ready(let path) = tool else { return }
        let port = self.port
        worker.async {
            self.forward(path: path, serial: serial, port: port, name: serial)
            DispatchQueue.main.async { self.poll() }
        }
    }

    /// Opens the web client in the tablet's default browser.
    func openOnDevice(_ serial: String) {
        guard case .ready(let path) = tool else { return }
        let port = self.port
        worker.async {
            if self.forwardedPorts[serial] != port {
                self.forward(path: path, serial: serial, port: port, name: serial)
            }
            let result = Shell.run(path, ["-s", serial, "shell", "am", "start", "-a", "android.intent.action.VIEW",
                                          "-d", "http://localhost:\(port)/"], timeout: 10)
            if result.status != 0 { Log.error("Couldn't open the browser on the tablet: \(result.output)") }
        }
    }

    private func forward(path: String, serial: String, port: UInt16, name: String) {
        let result = Shell.run(path, ["-s", serial, "reverse", "tcp:\(port)", "tcp:\(port)"], timeout: 8)
        if result.status == 0 {
            forwardedPorts[serial] = port
            Log.info("USB: \(name) can now open http://localhost:\(port)")
        } else {
            Log.error("USB setup failed for \(name): \(result.output.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }

    static func parseDevices(_ output: String) -> [Device] {
        output.split(whereSeparator: \.isNewline).compactMap { rawLine in
            let line = String(rawLine)
            if line.hasPrefix("List of devices") || line.hasPrefix("*") || line.hasPrefix("adb ") { return nil }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard parts.count >= 2 else { return nil }
            let model = parts.first(where: { $0.hasPrefix("model:") })
                .map { String($0.dropFirst(6)).replacingOccurrences(of: "_", with: "-") }
            return Device(serial: parts[0], state: parts[1], model: model.map(AndroidNames.friendly), forwarded: false)
        }
    }

    /// Downloads Google's official platform-tools into Application Support (no admin rights needed).
    func downloadPlatformTools() {
        guard let url = URL(string: "https://dl.google.com/android/repository/platform-tools-latest-darwin.zip") else { return }
        tool = .downloading(0)
        Log.info("Downloading Android platform tools from Google…")
        let task = URLSession.shared.downloadTask(with: url) { [weak self] location, response, error in
            guard let self = self else { return }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard let location = location, error == nil, status == 200 else {
                let reason = error?.localizedDescription ?? "server returned \(status)"
                DispatchQueue.main.async { self.tool = .failed("Download failed: \(reason)") }
                return
            }
            let fm = FileManager.default
            let zip = fm.temporaryDirectory.appendingPathComponent("screenmigo-platform-tools-\(UUID().uuidString).zip")
            do { try fm.moveItem(at: location, to: zip) } catch {
                DispatchQueue.main.async { self.tool = .failed("Couldn't save the download: \(error.localizedDescription)") }
                return
            }
            let destination = ADBManager.toolsDirectory.deletingLastPathComponent()
            try? fm.createDirectory(at: destination, withIntermediateDirectories: true)
            try? fm.removeItem(at: ADBManager.toolsDirectory)
            let result = Shell.run("/usr/bin/ditto", ["-x", "-k", zip.path, destination.path], timeout: 120)
            try? fm.removeItem(at: zip)
            DispatchQueue.main.async {
                self.progressObservation = nil
                if result.status == 0 {
                    Log.info("Installed Android platform tools")
                    self.tool = .searching
                    self.locate()
                    self.poll()
                } else {
                    self.tool = .failed("Couldn't unpack the Android tools: \(result.output)")
                }
            }
        }
        progressObservation = task.progress.observe(\.fractionCompleted) { [weak self] progress, _ in
            DispatchQueue.main.async {
                guard let self = self, case .downloading = self.tool else { return }
                self.tool = .downloading(progress.fractionCompleted)
            }
        }
        task.resume()
    }
}

enum AndroidNames {
    private static let samsung: [String: String] = [
        "SM-T860": "Galaxy Tab S6", "SM-T865": "Galaxy Tab S6",
        "SM-P610": "Galaxy Tab S6 Lite", "SM-P615": "Galaxy Tab S6 Lite", "SM-P613": "Galaxy Tab S6 Lite",
        "SM-P619": "Galaxy Tab S6 Lite", "SM-P620": "Galaxy Tab S6 Lite", "SM-P625": "Galaxy Tab S6 Lite",
        "SM-T870": "Galaxy Tab S7", "SM-T875": "Galaxy Tab S7", "SM-T970": "Galaxy Tab S7+", "SM-T975": "Galaxy Tab S7+",
        "SM-T730": "Galaxy Tab S7 FE", "SM-T733": "Galaxy Tab S7 FE", "SM-T736": "Galaxy Tab S7 FE",
        "SM-X700": "Galaxy Tab S8", "SM-X706": "Galaxy Tab S8", "SM-X800": "Galaxy Tab S8+", "SM-X806": "Galaxy Tab S8+",
        "SM-X900": "Galaxy Tab S8 Ultra", "SM-X906": "Galaxy Tab S8 Ultra",
        "SM-X710": "Galaxy Tab S9", "SM-X716": "Galaxy Tab S9", "SM-X810": "Galaxy Tab S9+", "SM-X816": "Galaxy Tab S9+",
        "SM-X910": "Galaxy Tab S9 Ultra", "SM-X916": "Galaxy Tab S9 Ultra",
        "SM-X510": "Galaxy Tab S9 FE", "SM-X516": "Galaxy Tab S9 FE", "SM-X610": "Galaxy Tab S9 FE+", "SM-X616": "Galaxy Tab S9 FE+",
        "SM-X820": "Galaxy Tab S10+", "SM-X826": "Galaxy Tab S10+", "SM-X920": "Galaxy Tab S10 Ultra", "SM-X926": "Galaxy Tab S10 Ultra",
        "SM-T500": "Galaxy Tab A7", "SM-T505": "Galaxy Tab A7", "SM-X200": "Galaxy Tab A8", "SM-X205": "Galaxy Tab A8",
        "SM-X110": "Galaxy Tab A9", "SM-X115": "Galaxy Tab A9", "SM-X210": "Galaxy Tab A9+", "SM-X216": "Galaxy Tab A9+",
    ]

    static func friendly(_ model: String) -> String {
        let upper = model.uppercased()
        if let name = samsung[String(upper.prefix(7))] { return name }
        if upper.hasPrefix("SM-") { return "Galaxy (\(model))" }
        return model
    }
}

enum Shell {
    struct Result {
        let status: Int32
        let output: String
    }

    /// Runs a tool with a timeout. Output is collected without ever blocking on a pipe
    /// that a spawned daemon might keep open.
    static func run(_ path: String, _ arguments: [String], timeout: TimeInterval, captureOutput: Bool = true) -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        let collected = NSMutableData()
        let lock = NSLock()
        if captureOutput {
            process.standardOutput = pipe
            process.standardError = pipe
            pipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if !data.isEmpty { lock.lock(); collected.append(data); lock.unlock() }
            }
        } else {
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
        }
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            return Result(status: -1, output: error.localizedDescription)
        }
        var timedOut = false
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            process.terminate()
            _ = finished.wait(timeout: .now() + 1)
        }
        if captureOutput {
            Thread.sleep(forTimeInterval: 0.05)
            pipe.fileHandleForReading.readabilityHandler = nil
            // Drain whatever is left without blocking.
            let fd = pipe.fileHandleForReading.fileDescriptor
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = read(fd, &buffer, buffer.count)
                if count <= 0 { break }
                lock.lock(); collected.append(buffer, length: count); lock.unlock()
            }
        }
        lock.lock()
        let text = String(decoding: collected as Data, as: UTF8.self)
        lock.unlock()
        return Result(status: timedOut ? -2 : process.terminationStatus, output: timedOut ? "timed out" : text)
    }
}
