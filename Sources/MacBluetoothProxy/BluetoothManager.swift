import CoreBluetooth
import Foundation
import IOBluetooth

/// Looks up CoreBluetooth string constants that are exported but not in the public headers.
private func privateConstant(_ name: String) -> String? {
    guard let handle = dlopen("/System/Library/Frameworks/CoreBluetooth.framework/CoreBluetooth", RTLD_LAZY),
          let symbol = dlsym(handle, name) else { return nil }
    return symbol.assumingMemoryBound(to: NSString?.self).pointee as String?
}

final class BluetoothManager: NSObject, CBCentralManagerDelegate {
    enum ScanMode: UInt64 { case passive = 0, active = 1 }
    enum ScannerState: UInt64 { case idle = 0, starting = 1, running = 2, failed = 3, stopping = 4, stopped = 5 }

    struct Advertisement {
        let address: UInt64
        let addressType: UInt32
        let rssi: Int32
        let data: Data
    }

    private struct KnownPeripheral {
        let peripheral: CBPeripheral
        var lastSeen: Date
    }

    private struct ResolvedAddress {
        let address: UInt64
        let type: UInt32
        let resolvedAt: Date
    }

    let queue: DispatchQueue
    let maxConnections: Int
    private(set) var allowActiveScan: Bool
    private(set) var mode: ScanMode
    private(set) var configuredMode: ScanMode
    private(set) var state: ScannerState = .idle

    var onAdvertisement: ((Advertisement) -> Void)?
    var onScannerStateChanged: (() -> Void)?
    var onConnectionsChanged: (() -> Void)?

    /// nil in simulation mode (no Bluetooth access; fake advertisements for protocol testing).
    private var central: CBCentralManager?
    private var simulationTimer: DispatchSourceTimer?
    private var poweredOn: Bool { central?.state == .poweredOn }
    private var wantsScan = false
    private var peripherals: [UInt64: KnownPeripheral] = [:]
    private var addressCache: [UUID: ResolvedAddress] = [:]
    private var connections: [UInt64: GATTConnection] = [:]
    private var pruneTimer: DispatchSourceTimer?
    private var unresolved = 0

    private let retrieveAddressSelector = NSSelectorFromString("retrieveAddressForPeripheral:")
    private let keyScanActive = privateConstant("CBCentralManagerScanOptionActive")
    private let keyDeviceAddress = privateConstant("CBAdvertisementDataDeviceAddress")
    private let keyDeviceAddressType = privateConstant("CBAdvertisementDataDeviceAddressType")
    private let keyAppleMfgData = privateConstant("CBAdvertisementDataAppleMfgData")

    init(queue: DispatchQueue, maxConnections: Int, allowActiveScan: Bool, activeScan: Bool, simulate: Bool = false) {
        self.queue = queue
        self.maxConnections = maxConnections
        self.allowActiveScan = allowActiveScan
        let initial: ScanMode = (activeScan && allowActiveScan) ? .active : .passive
        mode = initial
        configuredMode = initial
        super.init()
        if !simulate {
            central = CBCentralManager(delegate: self, queue: queue)
        }

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 60, repeating: 60)
        timer.setEventHandler { [weak self] in self?.prune() }
        timer.resume()
        pruneTimer = timer
    }

    /// Address of this Mac's Bluetooth controller, e.g. "AA:BB:CC:DD:EE:FF".
    static func controllerAddress() -> String? {
        guard let text = IOBluetoothHostController.default()?.addressAsString(),
              let address = parseMAC(text) else { return nil }
        return formatMAC(address)
    }

    var allocatedAddresses: [UInt64] { connections.keys.sorted() }
    var isScanning: Bool { state == .running }
    var knownDeviceCount: Int { peripherals.count }

    /// One line per proxied connection, for the menu.
    var connectionSummaries: [String] {
        connections.values.sorted { $0.address < $1.address }.map {
            let name = $0.peripheral.name.map { "\($0) " } ?? ""
            return "\(name)\(formatMAC($0.address))\($0.state == .connecting ? " (connecting)" : "")"
        }
    }

    func setAllowActiveScan(_ allowed: Bool) {
        allowActiveScan = allowed
        if !allowed, mode == .active { setMode(.passive) }
    }
    var freeConnections: Int { max(0, maxConnections - connections.count) }

    // MARK: - Scanning

    func setScanning(_ enabled: Bool) {
        guard wantsScan != enabled else { return }
        wantsScan = enabled
        applyScan()
    }

    func setMode(_ requested: ScanMode) {
        let effective: ScanMode = (requested == .active && !allowActiveScan) ? .passive : requested
        if requested != effective {
            Log.info("Active scanning requested but disabled in config; staying passive")
        }
        guard effective != mode else {
            onScannerStateChanged?()
            return
        }
        mode = effective
        Log.info("Scan mode -> \(effective)")
        applyScan()
    }

    private func setState(_ new: ScannerState) {
        guard state != new else { return }
        state = new
        onScannerStateChanged?()
    }

    private func applyScan() {
        guard let central else {
            applySimulatedScan()
            return
        }
        guard central.state == .poweredOn else {
            setState(wantsScan ? .failed : .idle)
            return
        }
        if central.isScanning { central.stopScan() }
        guard wantsScan else {
            setState(.stopped)
            return
        }
        var options: [String: Any] = [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        if let keyScanActive {
            options[keyScanActive] = mode == .active
        }
        central.scanForPeripherals(withServices: nil, options: options)
        state = .running
        onScannerStateChanged?()
        Log.info("Scanning (\(mode))")
    }

    /// Simulation mode: one made-up advertisement per second while a client is subscribed.
    private func applySimulatedScan() {
        simulationTimer?.cancel()
        simulationTimer = nil
        guard wantsScan else {
            setState(.stopped)
            return
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.5, repeating: 1)
        timer.setEventHandler { [weak self] in
            let adv: [String: Any] = [
                CBAdvertisementDataLocalNameKey: "Simulated",
                CBAdvertisementDataManufacturerDataKey: Data([0xFF, 0xFF, 0x01, 0x02]),
                CBAdvertisementDataServiceUUIDsKey: [CBUUID(string: "180F")],
                CBAdvertisementDataServiceDataKey: [CBUUID(string: "FCD2"): Data([0x40, 0x01, 0x64])],
            ]
            let data = AdvertisementEncoder.encode(adv, appleManufacturerData: nil)
            self?.onAdvertisement?(Advertisement(address: 0x0200_0000_0001, addressType: 1, rssi: -60, data: data))
        }
        timer.resume()
        simulationTimer = timer
        state = .running
        onScannerStateChanged?()
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Log.info("Bluetooth state: \(describe(central.state))")
        if central.state != .poweredOn {
            for connection in Array(connections.values) {
                finish(connection, error: GATTStatus.localTerminated)
            }
        }
        applyScan()
    }

    private func describe(_ state: CBManagerState) -> String {
        switch state {
        case .poweredOn: return "powered on"
        case .poweredOff: return "powered off"
        case .unauthorized: return "unauthorized (grant Bluetooth access in System Settings > Privacy & Security > Bluetooth)"
        case .unsupported: return "unsupported"
        case .resetting: return "resetting"
        default: return "unknown"
        }
    }

    private func resolveAddress(_ peripheral: CBPeripheral, _ adv: [String: Any]) -> ResolvedAddress? {
        let now = Date()
        var type: UInt32?
        if let keyDeviceAddressType, let value = adv[keyDeviceAddressType] as? NSNumber {
            type = value.uint32Value
        }
        if let keyDeviceAddress, let value = adv[keyDeviceAddress] {
            if let address = BluetoothManager.address(from: value) {
                return ResolvedAddress(address: address.0, type: type ?? address.1, resolvedAt: now)
            }
        }
        // Resolvable private addresses rotate roughly every 15 minutes; refresh well within that.
        if let cached = addressCache[peripheral.identifier], now.timeIntervalSince(cached.resolvedAt) < 30 {
            return cached
        }
        guard let central, central.responds(to: retrieveAddressSelector),
              let value = central.perform(retrieveAddressSelector, with: peripheral)?.takeUnretainedValue(),
              let address = BluetoothManager.address(from: value) else {
            return nil
        }
        let resolved = ResolvedAddress(address: address.0, type: type ?? address.1, resolvedAt: now)
        addressCache[peripheral.identifier] = resolved
        return resolved
    }

    /// On macOS 27 `retrieveAddressForPeripheral:` returns the 6 address bytes with no address type,
    /// so the type is reported as public (0); it is only a hint and is not needed to connect here.
    /// Also accepts the other shapes the private API has used: "AA:BB:CC:DD:EE:FF",
    /// "Public AA:BB:…" / "Random AA:BB:…", or 6/7 raw bytes (optional leading type byte).
    private static func address(from value: Any) -> (UInt64, UInt32)? {
        if let text = value as? String, let address = parseMAC(text) {
            let lower = text.lowercased()
            let random = lower.contains("random") || lower.contains("static") || lower.contains("private")
            return (address, random ? 1 : 0)
        }
        if let data = value as? Data, data.count == 6 || data.count == 7 {
            let bytes = [UInt8](data.suffix(6))
            let address = bytes.reduce(0) { $0 << 8 | UInt64($1) }
            let type: UInt32 = data.count == 7 ? UInt32(data[data.startIndex] & 1) : 0
            return (address, type)
        }
        return nil
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        if Log.verbose, addressCache[peripheral.identifier] == nil {
            let address = keyDeviceAddress.flatMap { advertisementData[$0] }
            let type = keyDeviceAddressType.flatMap { advertisementData[$0] }
            Log.debug("adv \(peripheral.identifier) keys=\(advertisementData.keys.sorted())"
                + " address=\(address.map { "\(Swift.type(of: $0)) \($0)" } ?? "-") type=\(type.map { "\($0)" } ?? "-")")
        }
        guard let resolved = resolveAddress(peripheral, advertisementData) else {
            unresolved += 1
            if unresolved == 1 || unresolved % 1000 == 0 {
                Log.info("Could not resolve the address of \(unresolved) advertisement(s); dropped")
            }
            return
        }
        peripherals[resolved.address] = KnownPeripheral(peripheral: peripheral, lastSeen: Date())

        let rssi = RSSI.int32Value
        guard rssi < 0, rssi > -128 else { return } // 127 means "not available"
        let apple = keyAppleMfgData.flatMap { advertisementData[$0] as? Data }
        let data = AdvertisementEncoder.encode(advertisementData, appleManufacturerData: apple)
        onAdvertisement?(Advertisement(address: resolved.address, addressType: resolved.type, rssi: rssi, data: data))
    }

    private func prune() {
        let cutoff = Date().addingTimeInterval(-600)
        peripherals = peripherals.filter { $0.value.lastSeen > cutoff || connections[$0.key] != nil }
        let live = Set(peripherals.values.map { $0.peripheral.identifier })
        addressCache = addressCache.filter { live.contains($0.key) }
    }

    // MARK: - Connections

    private func sendConnectionState(_ sink: MessageSink?, address: UInt64, connected: Bool, mtu: UInt32 = 0, error: Int32 = 0) {
        var w = ProtoWriter()
        w.uint(1, address)
        w.bool(2, connected)
        w.uint(3, UInt64(mtu))
        w.int32(4, error)
        sink?.send(Msg.deviceConnectionResponse, w.data)
    }

    func connection(_ address: UInt64, for owner: MessageSink) -> GATTConnection? {
        guard let connection = connections[address], connection.owner === owner, connection.state == .connected else {
            return nil
        }
        return connection
    }

    func connect(address: UInt64, owner: MessageSink) {
        if let existing = connections[address] {
            if existing.owner === owner, existing.state == .connected {
                sendConnectionState(owner, address: address, connected: true, mtu: existing.mtu)
            } else if existing.owner !== owner {
                sendConnectionState(owner, address: address, connected: false, error: GATTStatus.noResources)
            }
            return
        }
        guard let central, poweredOn, let known = peripherals[address] else {
            Log.info("[\(formatMAC(address))] connect refused: device not seen recently")
            sendConnectionState(owner, address: address, connected: false, error: GATTStatus.genericError)
            return
        }
        guard connections.count < maxConnections else {
            Log.info("[\(formatMAC(address))] connect refused: no free connection slots")
            sendConnectionState(owner, address: address, connected: false, error: GATTStatus.noResources)
            return
        }
        Log.info("[\(formatMAC(address))] connecting")
        let connection = GATTConnection(address: address, peripheral: known.peripheral, owner: owner)
        connections[address] = connection
        let timeout = DispatchWorkItem { [weak self, weak connection] in
            guard let self, let connection, connection.state == .connecting else { return }
            Log.info("[\(formatMAC(address))] connect timed out")
            self.finish(connection, error: GATTStatus.connectionTimeout)
        }
        connection.connectTimeout = timeout
        queue.asyncAfter(deadline: .now() + 30, execute: timeout)
        central.connect(known.peripheral, options: nil)
        onConnectionsChanged?()
    }

    func disconnect(address: UInt64, owner: MessageSink) {
        guard let connection = connections[address], connection.owner === owner else {
            sendConnectionState(owner, address: address, connected: false)
            return
        }
        Log.info("[\(formatMAC(address))] disconnect requested")
        if connection.state == .connecting {
            finish(connection, error: 0)
        } else {
            connection.state = .disconnecting
            central?.cancelPeripheralConnection(connection.peripheral)
        }
    }

    /// Drops every connection held by a client that went away.
    func releaseAll(owner: MessageSink) {
        for connection in connections.values where connection.owner === owner {
            connection.owner = nil
            finish(connection, error: 0)
        }
    }

    /// Removes the connection, tells the owner and makes sure the link is torn down.
    private func finish(_ connection: GATTConnection, error: Int32) {
        guard connections[connection.address] === connection else { return }
        connections[connection.address] = nil
        connection.connectTimeout?.cancel()
        connection.peripheral.delegate = nil
        if connection.peripheral.state != .disconnected, poweredOn {
            central?.cancelPeripheralConnection(connection.peripheral)
        }
        sendConnectionState(connection.owner, address: connection.address, connected: false, error: error)
        onConnectionsChanged?()
    }

    private func connection(for peripheral: CBPeripheral) -> GATTConnection? {
        connections.values.first { $0.peripheral === peripheral }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard let connection = connection(for: peripheral) else {
            central.cancelPeripheralConnection(peripheral)
            return
        }
        // The connect timeout keeps running until the GATT table is known.
        connection.discover { [weak self, weak connection] in
            guard let self, let connection, self.connections[connection.address] === connection,
                  connection.state == .connecting else { return }
            connection.connectTimeout?.cancel()
            connection.state = .connected
            Log.info("[\(formatMAC(connection.address))] connected, MTU \(connection.mtu)")
            self.sendConnectionState(connection.owner, address: connection.address, connected: true, mtu: connection.mtu)
        }
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard let connection = connection(for: peripheral) else { return }
        Log.info("[\(formatMAC(connection.address))] connect failed: \(error?.localizedDescription ?? "unknown")")
        finish(connection, error: GATTConnection.statusCode(error))
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard let connection = connection(for: peripheral) else { return }
        Log.info("[\(formatMAC(connection.address))] disconnected\(error.map { ": \($0.localizedDescription)" } ?? "")")
        let code: Int32
        if connection.state == .disconnecting {
            code = GATTStatus.localTerminated
        } else if let error {
            code = GATTConnection.statusCode(error) == GATTStatus.connectionTimeout
                ? GATTStatus.connectionTimeout : GATTStatus.remoteTerminated
        } else {
            code = GATTStatus.remoteTerminated
        }
        finish(connection, error: code)
    }
}
