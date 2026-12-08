import AppKit
import Foundation

let version = "1.0.0"

func usage() -> Never {
    print("""
    MacBluetoothProxy \(version): ESPHome-compatible Bluetooth proxy for Home Assistant.

    Usage: MacBluetoothProxy [--config <path>] [--verbose] [--headless] [--print-config-path] [--simulate]

    Settings live in \(Config.defaultURL.path) (created on first run).
    --headless runs without the menu bar item.
    --simulate skips Bluetooth entirely and serves made-up advertisements, for protocol testing.
    """)
    exit(0)
}

var configURL = Config.defaultURL
var verbose = false
var simulate = false
var headless = false
var arguments = CommandLine.arguments.dropFirst()
while let argument = arguments.popFirst() {
    switch argument {
    case "--config":
        guard let path = arguments.popFirst() else { usage() }
        configURL = URL(fileURLWithPath: path)
    case "--verbose", "-v":
        verbose = true
    case "--simulate":
        simulate = true
    case "--headless":
        headless = true
    case "--print-config-path":
        print(configURL.path)
        exit(0)
    default:
        usage()
    }
}

func hardwareModel() -> String {
    var size = 0
    sysctlbyname("hw.model", nil, &size, nil, 0)
    var buffer = [CChar](repeating: 0, count: max(size, 1))
    sysctlbyname("hw.model", &buffer, &size, nil, 0)
    return String(cString: buffer)
}

setvbuf(stdout, nil, _IOLBF, 0)

let logURL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("Logs/MacBluetoothProxy.log")
let showMenu = !simulate && !headless
if showMenu {
    // Opened from Finder there is nowhere for the log to go, so send it to the usual file.
    var info = stat()
    if isatty(STDERR_FILENO) == 0, fstat(STDERR_FILENO, &info) != 0 || (info.st_mode & S_IFMT) != S_IFREG {
        freopen(logURL.path, "a", stderr)
    }
    if let bundleID = Bundle.main.bundleIdentifier,
       NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).count > 1 {
        Log.info("Already running; exiting")
        exit(0)
    }
}
signal(SIGPIPE, SIG_IGN)

// Blocks until the user has answered the Bluetooth permission prompt on first launch.
guard let controller = simulate ? "02:00:00:00:00:FE" : BluetoothManager.controllerAddress() else {
    Log.info("No Bluetooth controller available (is Bluetooth access allowed in System Settings > Privacy & Security?)")
    exit(1)
}

let queue = DispatchQueue(label: "MacBluetoothProxy")
var keepAlive: [Any] = []
var statusMenu: StatusMenu?

do {
    let suffix = controller.replacingOccurrences(of: ":", with: "").suffix(6).lowercased()
    let config = try Config.load(from: configURL, macSuffix: suffix)
    Log.verbose = verbose || config.verbose
    Log.info("MacBluetoothProxy \(version), controller \(controller), config \(configURL.path)")

    let identity = DeviceIdentity(macAddress: controller, model: hardwareModel(), version: version)
    let bluetooth = BluetoothManager(
        queue: queue,
        maxConnections: config.maxConnections,
        allowActiveScan: config.allowActiveScan,
        activeScan: config.activeScan,
        simulate: simulate)
    let server = try APIServer(
        queue: queue, config: config, identity: identity, bluetooth: bluetooth, advertiseService: !simulate)
    server.configURL = configURL
    if showMenu {
        statusMenu = StatusMenu(server: server, queue: queue, configURL: configURL, logURL: logURL)
    }
    queue.async { server.start() }
    keepAlive = [bluetooth, server]
} catch {
    Log.info("Startup failed: \(error)")
    exit(1)
}

for sig in [SIGINT, SIGTERM] {
    signal(sig, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: sig, queue: queue)
    source.setEventHandler {
        Log.info("Shutting down")
        exit(0)
    }
    source.resume()
    keepAlive.append(source)
}

if let statusMenu {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    app.delegate = statusMenu
    app.run()
} else {
    dispatchMain()
}
