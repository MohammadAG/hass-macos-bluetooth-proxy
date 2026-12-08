import AppKit
import ServiceManagement

/// What the menu shows; read from the proxy's queue.
struct ProxyStatus {
    var clients: [String] = []
    var scanning = false
    var activeScan = false
    var devicesSeen = 0
    var connections: [String] = []
    var activeConnections = false
    var allowActiveScan = false
    var encrypted = false
}

/// The menu bar item: status at a glance, the two switches worth flipping, and a way to quit.
final class StatusMenu: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let server: APIServer
    private let queue: DispatchQueue
    private let configURL: URL
    private let logURL: URL
    private var item: NSStatusItem?

    init(server: APIServer, queue: DispatchQueue, configURL: URL, logURL: URL) {
        self.server = server
        self.queue = queue
        self.configURL = configURL
        self.logURL = logURL
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        self.item = item
        updateIcon(connected: false)
        server.onClientsChanged = { [weak self] connected in
            DispatchQueue.main.async { self?.updateIcon(connected: connected) }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        Log.info("Shutting down")
    }

    private func updateIcon(connected: Bool) {
        let name = connected ? "antenna.radiowaves.left.and.right" : "antenna.radiowaves.left.and.right.slash"
        let description = connected ? "Bluetooth proxy, Home Assistant connected" : "Bluetooth proxy, no client"
        let image = NSImage(systemSymbolName: name, accessibilityDescription: description)
            ?? NSImage(systemSymbolName: "antenna.radiowaves.left.and.right", accessibilityDescription: description)
        image?.isTemplate = true
        item?.button?.image = image
        if image == nil { item?.button?.title = "BT" }
    }

    // MARK: - Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        let status = queue.sync { server.status }
        menu.removeAllItems()

        func info(_ title: String) {
            let entry = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            entry.isEnabled = false
            menu.addItem(entry)
        }
        func action(_ title: String, _ selector: Selector, checked: Bool? = nil, key: String = "") {
            let entry = NSMenuItem(title: title, action: selector, keyEquivalent: key)
            entry.target = self
            if let checked { entry.state = checked ? .on : .off }
            menu.addItem(entry)
        }

        if status.clients.isEmpty {
            info("No client connected")
        } else {
            for client in status.clients { info("Connected: \(client)") }
        }
        if status.scanning {
            info("Scanning (\(status.activeScan ? "active" : "passive")), \(status.devicesSeen) devices nearby")
        } else {
            info("Not scanning")
        }
        if !status.connections.isEmpty {
            menu.addItem(.separator())
            info("Device connections")
            for connection in status.connections {
                let entry = NSMenuItem(title: connection, action: nil, keyEquivalent: "")
                entry.isEnabled = false
                entry.indentationLevel = 1
                menu.addItem(entry)
            }
        }

        menu.addItem(.separator())
        action("Allow Device Connections", #selector(toggleConnections), checked: status.activeConnections)
        action("Allow Active Scanning", #selector(toggleActiveScan), checked: status.allowActiveScan)

        menu.addItem(.separator())
        if status.encrypted { action("Copy Encryption Key", #selector(copyKey)) }
        action("Open Config File", #selector(openConfig))
        action("Open Log", #selector(openLog))

        menu.addItem(.separator())
        // A source install starts through its own LaunchAgent, so the login item is not offered.
        if !FileManager.default.fileExists(atPath: StatusMenu.launchAgentURL.path) {
            action("Start at Login", #selector(toggleLoginItem), checked: SMAppService.mainApp.status == .enabled)
        }
        action("Quit Mac Bluetooth Proxy", #selector(quit), key: "q")
    }

    @objc private func toggleConnections() {
        queue.async { [server] in server.updateSettings { $0.activeConnections.toggle() } }
    }

    @objc private func toggleActiveScan() {
        queue.async { [server] in server.updateSettings { $0.allowActiveScan.toggle() } }
    }

    @objc private func copyKey() {
        let key = queue.sync { server.config.encryptionKey }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(key, forType: .string)
    }

    @objc private func openConfig() {
        NSWorkspace.shared.open(configURL)
    }

    @objc private func openLog() {
        NSWorkspace.shared.open(logURL)
    }

    private static let launchAgentURL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("LaunchAgents/local.macbluetoothproxy.plist")

    @objc private func toggleLoginItem() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
                Log.info("Start at login: off")
            } else {
                try SMAppService.mainApp.register()
                Log.info("Start at login: on")
            }
        } catch {
            Log.info("Could not change the login item: \(error.localizedDescription)")
        }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}
