import CoreWLAN
import Foundation
import SystemConfiguration

struct AppConfig: Decodable {
    let homeSSID: String
    let homeLocation: String
    let defaultLocation: String
    let wifiService: String
    let settleDelaySeconds: TimeInterval

    func validate() throws {
        if homeSSID.isEmpty {
            throw AppError.config("homeSSID must not be empty")
        }
        if homeLocation.isEmpty {
            throw AppError.config("homeLocation must not be empty")
        }
        if defaultLocation.isEmpty {
            throw AppError.config("defaultLocation must not be empty")
        }
        if wifiService.isEmpty {
            throw AppError.config("wifiService must not be empty")
        }
        if settleDelaySeconds < 0 {
            throw AppError.config("settleDelaySeconds must be zero or greater")
        }
    }
}

enum AppError: Error, CustomStringConvertible {
    case config(String)
    case command(String)

    var description: String {
        switch self {
        case .config(let message):
            return "config error: \(message)"
        case .command(let message):
            return "command error: \(message)"
        }
    }
}

struct Options {
    var configPath: String?
    var runOnce = false
    var verbose = false
}

struct CommandResult {
    let status: Int32
    let stdout: String
    let stderr: String
}

final class NetworkSetup {
    private let executable = URL(fileURLWithPath: "/usr/sbin/networksetup")
    private let verbose: Bool

    init(verbose: Bool) {
        self.verbose = verbose
    }

    func currentSSID(wifiService: String) throws -> String? {
        let interface = try wifiInterface(for: wifiService)

        if let ssid = ssidFromSystemConfiguration(interface: interface) {
            if verbose {
                log("resolved SSID from SystemConfiguration")
            }
            return ssid
        }

        if let ssid = CWWiFiClient.shared().interface(withName: interface)?.ssid(), !ssid.isEmpty {
            if verbose {
                log("resolved SSID from CoreWLAN")
            }
            return ssid
        }

        let result = try run(["-getairportnetwork", interface])

        guard result.status == 0 else {
            if verbose {
                log("could not read current SSID: \(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
            return nil
        }

        let output = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "Current Wi-Fi Network: "
        guard output.hasPrefix(prefix) else {
            return nil
        }

        return String(output.dropFirst(prefix.count))
    }

    func currentLocation() throws -> String {
        let result = try run(["-getcurrentlocation"])
        guard result.status == 0 else {
            throw AppError.command(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func switchLocation(to location: String) throws {
        let result = try run(["-switchtolocation", location])
        guard result.status == 0 else {
            throw AppError.command(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    func wifiInterface(for wifiService: String) throws -> String {
        let result = try run(["-listallhardwareports"])
        guard result.status == 0 else {
            throw AppError.command(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        var foundService = false
        for rawLine in result.stdout.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)

            if line == "Hardware Port: \(wifiService)" {
                foundService = true
                continue
            }

            if foundService, line.hasPrefix("Device: ") {
                return String(line.dropFirst("Device: ".count))
            }

            if line.hasPrefix("Hardware Port: ") {
                foundService = false
            }
        }

        throw AppError.command("could not find hardware device for network service '\(wifiService)'")
    }

    private func ssidFromSystemConfiguration(interface: String) -> String? {
        guard
            let store = SCDynamicStoreCreate(nil, "WifiSwitcherSSID" as CFString, nil, nil),
            let value = SCDynamicStoreCopyValue(store, "State:/Network/Interface/\(interface)/AirPort" as CFString),
            let dictionary = value as? [String: Any]
        else {
            return nil
        }

        if let ssid = dictionary["SSID_STR"] as? String, !ssid.isEmpty {
            return ssid
        }

        if let data = dictionary["CachedScanRecord"] as? Data {
            let allowedClasses: [AnyClass] = [
                NSDictionary.self,
                NSMutableDictionary.self,
                NSArray.self,
                NSMutableArray.self,
                NSString.self,
                NSMutableString.self,
                NSNumber.self,
                NSData.self,
                NSMutableData.self
            ]

            if
                let scanRecord = try? NSKeyedUnarchiver.unarchivedObject(ofClasses: allowedClasses, from: data) as? [String: Any],
                let ssid = scanRecord["SSID_STR"] as? String,
                !ssid.isEmpty
            {
                return ssid
            }
        }

        if
            let data = dictionary["SSID"] as? Data,
            let ssid = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .controlCharacters),
            !ssid.isEmpty
        {
            return ssid
        }

        return nil
    }

    private func run(_ arguments: [String]) throws -> CommandResult {
        if verbose {
            log("\(executable.path) \(arguments.joined(separator: " "))")
        }

        let process = Process()
        process.executableURL = executable
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        try process.run()
        process.waitUntilExit()

        return CommandResult(
            status: process.terminationStatus,
            stdout: String(data: stdoutPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "",
            stderr: String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        )
    }
}

final class WifiLocationSwitcher: NSObject, CWEventDelegate {
    private let config: AppConfig
    private let networkSetup: NetworkSetup
    private let verbose: Bool
    private var pendingWorkItem: DispatchWorkItem?
    private var lastRequestedLocation: String?
    private var dynamicStore: SCDynamicStore?
    private var dynamicStoreRunLoopSource: CFRunLoopSource?

    init(config: AppConfig, networkSetup: NetworkSetup, verbose: Bool) {
        self.config = config
        self.networkSetup = networkSetup
        self.verbose = verbose
        super.init()
    }

    func start(runOnce: Bool) {
        applyLocation()

        guard !runOnce else {
            return
        }

        let client = CWWiFiClient.shared()
        client.delegate = self

        do {
            try client.startMonitoringEvent(with: .ssidDidChange)
            try client.startMonitoringEvent(with: .linkDidChange)
        } catch {
            log("failed to start CoreWLAN monitoring: \(error)")
        }

        startSystemConfigurationMonitoring()

        if verbose {
            log("watching Wi-Fi events for SSID '\(config.homeSSID)'")
        }

        RunLoop.main.run()
    }

    func ssidDidChangeForWiFiInterface(withName interfaceName: String) {
        scheduleApply(reason: "ssid changed on \(interfaceName)")
    }

    func linkDidChangeForWiFiInterface(withName interfaceName: String) {
        scheduleApply(reason: "link changed on \(interfaceName)")
    }

    private func scheduleApply(reason: String) {
        if verbose {
            log(reason)
        }

        pendingWorkItem?.cancel()

        let item = DispatchWorkItem { [weak self] in
            self?.applyLocation()
        }
        pendingWorkItem = item

        DispatchQueue.main.asyncAfter(deadline: .now() + config.settleDelaySeconds, execute: item)
    }

    private func startSystemConfigurationMonitoring() {
        do {
            let interface = try networkSetup.wifiInterface(for: config.wifiService)
            let callback: SCDynamicStoreCallBack = { _, changedKeys, info in
                guard let info else {
                    return
                }

                let switcher = Unmanaged<WifiLocationSwitcher>.fromOpaque(info).takeUnretainedValue()
                let keys = (changedKeys as? [String])?.joined(separator: ", ") ?? "unknown keys"

                switcher.scheduleApply(reason: "system configuration changed: \(keys)")
            }

            var context = SCDynamicStoreContext(
                version: 0,
                info: Unmanaged.passUnretained(self).toOpaque(),
                retain: nil,
                release: nil,
                copyDescription: nil
            )

            guard let store = SCDynamicStoreCreate(nil, "WifiSwitcher" as CFString, callback, &context) else {
                log("failed to create SystemConfiguration dynamic store")
                return
            }

            let watchedKeys = [
                "State:/Network/Interface/\(interface)/AirPort",
                "State:/Network/Interface/\(interface)/IPv4",
                "State:/Network/Global/IPv4"
            ] as CFArray

            guard SCDynamicStoreSetNotificationKeys(store, watchedKeys, nil) else {
                log("failed to register SystemConfiguration notifications")
                return
            }

            guard let source = SCDynamicStoreCreateRunLoopSource(nil, store, 0) else {
                log("failed to create SystemConfiguration run loop source")
                return
            }

            CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
            dynamicStore = store
            dynamicStoreRunLoopSource = source

            if verbose {
                log("watching SystemConfiguration events for \(interface)")
            }
        } catch {
            log("\(error)")
        }
    }

    private func applyLocation() {
        do {
            let ssid = try networkSetup.currentSSID(wifiService: config.wifiService)
            let wantedLocation = ssid == config.homeSSID ? config.homeLocation : config.defaultLocation

            if verbose {
                log("current SSID: \(ssid ?? "<none>"); wanted location: \(wantedLocation)")
            }

            if wantedLocation == lastRequestedLocation {
                return
            }

            let currentLocation = try networkSetup.currentLocation()
            guard currentLocation != wantedLocation else {
                lastRequestedLocation = wantedLocation
                return
            }

            log("switching network location from '\(currentLocation)' to '\(wantedLocation)'")
            try networkSetup.switchLocation(to: wantedLocation)
            lastRequestedLocation = wantedLocation
        } catch {
            log("\(error)")
        }
    }
}

func loadConfig(path: String) throws -> AppConfig {
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    let decoder = JSONDecoder()
    let config = try decoder.decode(AppConfig.self, from: data)
    try config.validate()
    return config
}

func parseOptions(arguments: [String]) throws -> Options {
    var options = Options()
    var index = 1

    while index < arguments.count {
        let argument = arguments[index]

        switch argument {
        case "--config":
            index += 1
            guard index < arguments.count else {
                throw AppError.config("--config requires a path")
            }
            options.configPath = arguments[index]
        case "--once":
            options.runOnce = true
        case "--verbose":
            options.verbose = true
        case "--help", "-h":
            printUsage()
            Foundation.exit(0)
        default:
            throw AppError.config("unknown argument: \(argument)")
        }

        index += 1
    }

    return options
}

func defaultConfigPath() -> String {
    let localPath = FileManager.default.currentDirectoryPath + "/wifi-switcher.json"
    if FileManager.default.fileExists(atPath: localPath) {
        return localPath
    }

    return "/Library/Application Support/WifiSwitcher/config.json"
}

func printUsage() {
    print("""
    Usage: wifi-switcher [--config PATH] [--once] [--verbose]

    Watches native CoreWLAN Wi-Fi events and switches macOS Network Location:
      home SSID -> homeLocation
      any other SSID or disconnected Wi-Fi -> defaultLocation
    """)
}

func log(_ message: String) {
    let timestamp = ISO8601DateFormatter().string(from: Date())
    FileHandle.standardError.write(Data("[\(timestamp)] \(message)\n".utf8))
}

do {
    let options = try parseOptions(arguments: CommandLine.arguments)
    let config = try loadConfig(path: options.configPath ?? defaultConfigPath())
    let networkSetup = NetworkSetup(verbose: options.verbose)
    let switcher = WifiLocationSwitcher(config: config, networkSetup: networkSetup, verbose: options.verbose)
    switcher.start(runOnce: options.runOnce)
} catch {
    log("\(error)")
    Foundation.exit(1)
}
