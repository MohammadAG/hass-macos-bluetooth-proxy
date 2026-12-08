import Foundation
import Network

struct DeviceIdentity {
    let macAddress: String // "AA:BB:CC:DD:EE:FF"
    let model: String
    let version: String
    /// ESPHome release whose API we mirror; Home Assistant checks it for Bluetooth proxy support.
    let esphomeVersion = "2026.11.0"
    let startTime = Date()
}

final class APIServer {
    let queue: DispatchQueue
    private(set) var config: Config
    /// Where settings changed from the menu are saved; nil leaves the file alone.
    var configURL: URL?
    /// Called (on the queue) with whether any client is connected.
    var onClientsChanged: ((Bool) -> Void)?
    let identity: DeviceIdentity
    let psk: Data?
    private let bluetooth: BluetoothManager
    private var listener: NWListener?
    private var clients: [Int: APIClient] = [:]
    private var nextClientID = 1
    private var pendingAdvertisements: [BluetoothManager.Advertisement] = []
    private var flushTimer: DispatchSourceTimer?
    private var advertisementCount = 0
    private var listenerRetry: DispatchWorkItem?
    /// Whether to announce the proxy over mDNS so Home Assistant discovers it.
    private let advertiseService: Bool

    private static let apiVersion: (major: UInt64, minor: UInt64) = (1, 14)
    private static let advertisementBatchSize = 16

    init(queue: DispatchQueue, config: Config, identity: DeviceIdentity, bluetooth: BluetoothManager,
         advertiseService: Bool = true) throws {
        self.advertiseService = advertiseService
        self.queue = queue
        self.config = config
        self.identity = identity
        self.bluetooth = bluetooth
        psk = try config.psk

        bluetooth.onAdvertisement = { [weak self] in self?.enqueue($0) }
        bluetooth.onScannerStateChanged = { [weak self] in self?.broadcastScannerState() }
        bluetooth.onConnectionsChanged = { [weak self] in self?.broadcastConnectionsFree() }
    }

    private var featureFlags: ProxyFeatures {
        var flags: ProxyFeatures = [.passiveScan, .rawAdvertisements, .stateAndMode]
        if config.activeConnections {
            flags.formUnion([.activeConnections, .remoteCaching, .cacheClearing])
        }
        return flags
    }

    // MARK: - Listener

    func start() {
        do {
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            if let tcp = parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
                tcp.noDelay = true
                tcp.enableKeepalive = true
                tcp.keepaliveIdle = 30
            }
            let listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: config.port)!)
            if advertiseService {
                listener.service = NWListener.Service(name: config.name, type: "_esphomelib._tcp", txtRecord: txtRecord())
            }
            listener.newConnectionHandler = { [weak self] in self?.accept($0) }
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    Log.info("Listening on port \(self?.config.port ?? 0) as \(self?.config.name ?? "")"
                        + (self?.psk == nil ? " (no encryption)" : " (encrypted)"))
                case .failed(let error):
                    Log.info("Listener failed: \(error); retrying in 5s")
                    self?.restartListener()
                default: break
                }
            }
            listener.serviceRegistrationUpdateHandler = { change in
                if case .add(let endpoint) = change { Log.info("mDNS: advertising \(endpoint)") }
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            Log.info("Could not start listener: \(error); retrying in 5s")
            restartListener()
        }

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.1, repeating: .milliseconds(100), leeway: .milliseconds(20))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        flushTimer = timer
    }

    private func restartListener() {
        listener?.cancel()
        listener = nil
        flushTimer?.cancel()
        listenerRetry?.cancel()
        let retry = DispatchWorkItem { [weak self] in self?.start() }
        listenerRetry = retry
        queue.asyncAfter(deadline: .now() + 5, execute: retry)
    }

    private func txtRecord() -> NWTXTRecord {
        var txt = NWTXTRecord()
        txt["friendly_name"] = config.friendlyName
        txt["version"] = identity.esphomeVersion
        txt["mac"] = identity.macAddress.replacingOccurrences(of: ":", with: "").lowercased()
        txt["platform"] = "macOS"
        txt["board"] = identity.model
        txt["network"] = "wifi"
        txt["project_name"] = "macbluetoothproxy.MacBluetoothProxy"
        txt["project_version"] = identity.version
        if psk != nil { txt["api_encryption"] = "Noise_NNpsk0_25519_ChaChaPoly_SHA256" }
        return txt
    }

    private func accept(_ connection: NWConnection) {
        let client = APIClient(id: nextClientID, connection: connection, server: self)
        nextClientID += 1
        clients[client.id] = client
        client.start()
        onClientsChanged?(true)
    }

    // MARK: - Menu support

    var status: ProxyStatus {
        ProxyStatus(
            clients: clients.values.sorted { $0.id < $1.id }.map { $0.clientInfo.isEmpty ? "client \($0.id)" : $0.clientInfo },
            scanning: bluetooth.isScanning,
            activeScan: bluetooth.mode == .active,
            devicesSeen: bluetooth.knownDeviceCount,
            connections: bluetooth.connectionSummaries,
            activeConnections: config.activeConnections,
            allowActiveScan: config.allowActiveScan,
            encrypted: psk != nil)
    }

    /// Changes settings while running. Clients learn what the proxy can do when they connect,
    /// so they are dropped and left to reconnect.
    func updateSettings(_ change: (inout Config) -> Void) {
        change(&config)
        Log.info("Settings changed: device connections \(config.activeConnections ? "on" : "off"), "
            + "active scanning \(config.allowActiveScan ? "allowed" : "not allowed")")
        if let configURL {
            do { try config.save(to: configURL) } catch { Log.info("Could not save \(configURL.path): \(error)") }
        }
        bluetooth.setAllowActiveScan(config.allowActiveScan)
        for client in Array(clients.values) { client.close(reason: "settings changed") }
    }

    func clientClosed(_ client: APIClient) {
        clients[client.id] = nil
        bluetooth.releaseAll(owner: client)
        onClientsChanged?(!clients.isEmpty)
        updateScanning()
    }

    private func updateScanning() {
        bluetooth.setScanning(clients.values.contains { $0.subscribedToAdvertisements })
    }

    // MARK: - Periodic work

    private var ticks = 0

    private func tick() {
        flushAdvertisements()
        ticks += 1
        guard ticks % 100 == 0 else { return } // every 10s
        // Home Assistant only pings when it hears nothing from us, and with advertisements
        // flowing that never happens. So a quiet client is probed, and dropped only if it
        // stays silent after that.
        for client in Array(clients.values) {
            if client.idleTime > 90 {
                client.close(reason: "no reply to pings for 90s")
            } else if client.idleTime > 30 {
                client.send(Msg.pingRequest, Data())
            }
        }
        if ticks % 3000 == 0, advertisementCount > 0 {
            Log.info("Forwarded \(advertisementCount) advertisements in the last 5 minutes")
            advertisementCount = 0
        }
    }

    private func enqueue(_ advertisement: BluetoothManager.Advertisement) {
        pendingAdvertisements.append(advertisement)
        if pendingAdvertisements.count >= 256 { flushAdvertisements() }
    }

    private func flushAdvertisements() {
        guard !pendingAdvertisements.isEmpty else { return }
        let batch = pendingAdvertisements
        pendingAdvertisements.removeAll(keepingCapacity: true)
        let subscribers = clients.values.filter { $0.subscribedToAdvertisements }
        guard !subscribers.isEmpty else { return }
        advertisementCount += batch.count

        var index = 0
        while index < batch.count {
            var w = ProtoWriter()
            for adv in batch[index..<min(index + APIServer.advertisementBatchSize, batch.count)] {
                w.message(1) { m in
                    m.uint(1, adv.address, force: true)
                    m.sint32(2, adv.rssi, force: true)
                    m.uint(3, UInt64(adv.addressType))
                    m.bytes(4, adv.data, force: true)
                }
            }
            index += APIServer.advertisementBatchSize
            for client in subscribers { client.send(Msg.rawAdvertisements, w.data) }
        }
    }

    // MARK: - Broadcasts

    private func scannerStatePayload() -> Data {
        var w = ProtoWriter()
        w.uint(1, bluetooth.state.rawValue)
        w.uint(2, bluetooth.mode.rawValue)
        w.uint(3, bluetooth.configuredMode.rawValue)
        return w.data
    }

    private func broadcastScannerState() {
        let payload = scannerStatePayload()
        for client in clients.values where client.subscribedToAdvertisements {
            client.send(Msg.scannerStateResponse, payload)
        }
    }

    private func connectionsFreePayload() -> Data {
        var w = ProtoWriter()
        w.uint(1, UInt64(bluetooth.freeConnections))
        w.uint(2, UInt64(bluetooth.maxConnections))
        for address in bluetooth.allocatedAddresses { w.uint(3, address) }
        return w.data
    }

    private func broadcastConnectionsFree() {
        let payload = connectionsFreePayload()
        for client in clients.values where client.subscribedToConnectionsFree {
            client.send(Msg.connectionsFreeResponse, payload)
        }
    }

    // MARK: - Message handling

    private func deviceInfoPayload() -> Data {
        var w = ProtoWriter()
        w.string(2, config.name)
        w.string(3, identity.macAddress)
        w.string(4, identity.esphomeVersion)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        w.string(5, formatter.string(from: identity.startTime))
        w.string(6, identity.model)
        w.string(8, "macbluetoothproxy.MacBluetoothProxy")
        w.string(9, identity.version)
        w.string(12, "Apple")
        w.string(13, config.friendlyName)
        w.uint(15, UInt64(featureFlags.rawValue))
        w.string(18, identity.macAddress)
        w.bool(19, psk != nil)
        return w.data
    }

    func handle(_ client: APIClient, type: UInt32, message: ProtoMessage) {
        switch type {
        case Msg.helloRequest:
            var w = ProtoWriter()
            w.uint(1, APIServer.apiVersion.major)
            w.uint(2, APIServer.apiVersion.minor)
            w.string(3, "MacBluetoothProxy \(identity.version)")
            w.string(4, config.name)
            client.send(Msg.helloResponse, w.data)

        case Msg.authenticationRequest:
            client.send(Msg.authenticationResponse, Data())

        case Msg.disconnectRequest:
            client.send(Msg.disconnectResponse, Data())
            queue.asyncAfter(deadline: .now() + 0.2) { client.close(reason: "client requested disconnect") }

        case Msg.pingRequest:
            client.send(Msg.pingResponse, Data())

        case Msg.pingResponse:
            break

        case Msg.deviceInfoRequest:
            client.send(Msg.deviceInfoResponse, deviceInfoPayload())

        case Msg.deviceCapabilitiesRequest:
            var w = ProtoWriter()
            w.message(1) { b in
                b.uint(1, UInt64(self.featureFlags.rawValue))
                b.string(2, self.identity.macAddress)
            }
            client.send(Msg.deviceCapabilitiesResponse, w.data)

        case Msg.listEntitiesRequest:
            client.send(Msg.listEntitiesDoneResponse, Data())

        case Msg.subscribeAdvertisements:
            guard !client.subscribedToAdvertisements else { break }
            // Starting the scan broadcasts the state; otherwise tell the newcomer where things stand.
            let alreadyScanning = clients.values.contains { $0.subscribedToAdvertisements }
            client.subscribedToAdvertisements = true
            updateScanning()
            if alreadyScanning {
                client.send(Msg.scannerStateResponse, scannerStatePayload())
            }
            Log.info("\(client.label) subscribed to advertisements")

        case Msg.unsubscribeAdvertisements:
            client.subscribedToAdvertisements = false
            updateScanning()

        case Msg.scannerSetModeRequest:
            bluetooth.setMode(message.uint(1) == 1 ? .active : .passive)

        case Msg.subscribeConnectionsFree:
            client.subscribedToConnectionsFree = true
            client.send(Msg.connectionsFreeResponse, connectionsFreePayload())

        case Msg.deviceRequest:
            handleDeviceRequest(client, message)

        case Msg.gattGetServicesRequest, Msg.gattReadRequest, Msg.gattReadDescriptorRequest,
             Msg.gattWriteRequest, Msg.gattWriteDescriptorRequest, Msg.gattNotifyRequest:
            handleGATT(client, type: type, message)

        case Msg.setConnectionParamsRequest:
            // CoreBluetooth offers no control over connection parameters.
            var w = ProtoWriter()
            w.uint(1, message.uint(1))
            w.int32(2, GATTStatus.notSupported)
            client.send(Msg.setConnectionParamsResponse, w.data)

        default:
            // State/log/service subscriptions and time responses need no answer: there are no entities.
            Log.debug("\(client.label): ignoring message \(type)")
        }
    }

    private func handleDeviceRequest(_ client: APIClient, _ message: ProtoMessage) {
        let address = message.uint(1)
        func reply(_ type: UInt32, ok: Bool, error: Int32) {
            var w = ProtoWriter()
            w.uint(1, address)
            w.bool(2, ok)
            w.int32(3, error)
            client.send(type, w.data)
        }
        guard config.activeConnections else {
            Log.info("\(client.label): device request refused, active connections are disabled")
            var w = ProtoWriter()
            w.uint(1, address)
            w.int32(4, GATTStatus.notSupported)
            client.send(Msg.deviceConnectionResponse, w.data)
            return
        }
        switch DeviceRequestType(rawValue: message.uint(2)) {
        case .connect, .connectWithCache, .connectWithoutCache:
            bluetooth.connect(address: address, owner: client)
        case .disconnect:
            bluetooth.disconnect(address: address, owner: client)
        case .pair:
            // macOS pairs on its own when a characteristic demands encryption.
            reply(Msg.pairingResponse, ok: false, error: GATTStatus.notSupported)
        case .unpair:
            reply(Msg.unpairingResponse, ok: false, error: GATTStatus.notSupported)
        case .clearCache:
            // Services are rediscovered on every connection, so there is nothing to clear.
            reply(Msg.clearCacheResponse, ok: true, error: 0)
        case nil:
            Log.info("\(client.label): unknown device request type \(message.uint(2))")
        }
    }

    private func handleGATT(_ client: APIClient, type: UInt32, _ message: ProtoMessage) {
        let address = message.uint(1)
        let handle = UInt32(truncatingIfNeeded: message.uint(2))
        guard config.activeConnections, let connection = bluetooth.connection(address, for: client) else {
            var w = ProtoWriter()
            w.uint(1, address)
            w.uint(2, UInt64(handle))
            w.int32(3, GATTStatus.notConnected)
            client.send(Msg.gattErrorResponse, w.data)
            return
        }
        switch type {
        case Msg.gattGetServicesRequest:
            connection.getServices()
        case Msg.gattReadRequest, Msg.gattReadDescriptorRequest:
            connection.read(handle: handle)
        case Msg.gattWriteRequest:
            connection.write(handle: handle, data: message.bytes(4), withResponse: message.bool(3))
        case Msg.gattWriteDescriptorRequest:
            connection.writeDescriptor(handle: handle, data: message.bytes(3))
        case Msg.gattNotifyRequest:
            connection.notify(handle: handle, enable: message.bool(3))
        default:
            break
        }
    }
}
