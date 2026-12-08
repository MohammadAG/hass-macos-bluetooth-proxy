import CoreBluetooth
import Foundation

/// One proxied GATT connection, owned by the API client that asked for it.
final class GATTConnection: NSObject, CBPeripheralDelegate {
    enum State { case connecting, connected, disconnecting }

    let address: UInt64
    let peripheral: CBPeripheral
    weak var owner: MessageSink?
    var state: State = .connecting
    var connectTimeout: DispatchWorkItem?

    private enum Attribute {
        case characteristic(CBCharacteristic)
        case descriptor(CBDescriptor)
    }

    private var attributes: [UInt32: Attribute] = [:]
    private var handles: [ObjectIdentifier: UInt32] = [:]
    private var serviceHandles: [ObjectIdentifier: UInt32] = [:]

    private var discoveryPending = 0
    private var discoveryDone: (() -> Void)?
    private var pendingReads: [UInt32: Int] = [:]
    private var pendingNotify: [UInt32: [UInt32]] = [:] // characteristic handle -> response message types

    private static let cccd = CBUUID(string: "2902")

    init(address: UInt64, peripheral: CBPeripheral, owner: MessageSink) {
        self.address = address
        self.peripheral = peripheral
        self.owner = owner
        super.init()
        peripheral.delegate = self
    }

    var mtu: UInt32 {
        UInt32(peripheral.maximumWriteValueLength(for: .withoutResponse) + 3)
    }

    // MARK: - Outgoing messages

    private func send(_ type: UInt32, handle: UInt32, _ build: (inout ProtoWriter) -> Void = { _ in }) {
        var w = ProtoWriter()
        w.uint(1, address)
        w.uint(2, UInt64(handle))
        build(&w)
        owner?.send(type, w.data)
    }

    private func sendError(handle: UInt32, _ error: Error?) {
        sendError(handle: handle, code: GATTConnection.statusCode(error))
    }

    private func sendError(handle: UInt32, code: Int32) {
        Log.debug("[\(formatMAC(address))] GATT error \(code) on handle \(handle)")
        send(Msg.gattErrorResponse, handle: handle) { $0.int32(3, code) }
    }

    static func statusCode(_ error: Error?) -> Int32 {
        guard let error = error as NSError? else { return GATTStatus.genericError }
        if error.domain == CBATTErrorDomain, error.code > 0 { return Int32(error.code) }
        if error.domain == CBErrorDomain {
            switch CBError.Code(rawValue: error.code) {
            case .connectionTimeout: return GATTStatus.connectionTimeout
            case .peripheralDisconnected: return GATTStatus.remoteTerminated
            case .notConnected: return GATTStatus.notConnected
            default: break
            }
        }
        return GATTStatus.genericError
    }

    // MARK: - Service discovery

    /// Discovers the whole GATT table and numbers it. This runs on every connection, before
    /// Home Assistant is told the device is connected: Home Assistant caches the services of a
    /// device it has seen and then uses the handles straight away, without asking again.
    func discover(then done: @escaping () -> Void) {
        discoveryDone = done
        discoveryPending = 1
        peripheral.discoverServices(nil)
    }

    func getServices() {
        sendServices()
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        for service in peripheral.services ?? [] {
            discoveryPending += 1
            peripheral.discoverCharacteristics(nil, for: service)
        }
        discoveryStepDone()
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        for characteristic in service.characteristics ?? [] {
            discoveryPending += 1
            peripheral.discoverDescriptors(for: characteristic)
        }
        discoveryStepDone()
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverDescriptorsFor characteristic: CBCharacteristic, error: Error?) {
        discoveryStepDone()
    }

    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        Log.debug("[\(formatMAC(address))] services changed")
    }

    private func discoveryStepDone() {
        discoveryPending -= 1
        guard discoveryPending == 0, let done = discoveryDone else { return }
        discoveryDone = nil
        assignHandles()
        done()
    }

    private static func encodeUUID(_ uuid: CBUUID, into w: inout ProtoWriter, shortField: Int) {
        let bytes = [UInt8](uuid.data)
        if bytes.count <= 4 {
            w.uint(shortField, bytes.reduce(0) { $0 << 8 | UInt64($1) })
        } else {
            w.uint(1, bytes[0..<8].reduce(0) { $0 << 8 | UInt64($1) }, force: true)
            w.uint(1, bytes[8..<16].reduce(0) { $0 << 8 | UInt64($1) }, force: true)
        }
    }

    /// CoreBluetooth hides ATT handles, so synthesize a numbering that mirrors the usual layout:
    /// service declaration, then per characteristic a declaration, a value and its descriptors.
    /// It depends only on the order of the table, so it is the same on every connection.
    private func assignHandles() {
        attributes.removeAll()
        handles.removeAll()
        serviceHandles.removeAll()
        var next: UInt32 = 1
        for service in peripheral.services ?? [] {
            serviceHandles[ObjectIdentifier(service)] = next
            next += 1
            for characteristic in service.characteristics ?? [] {
                next += 1 // declaration
                attributes[next] = .characteristic(characteristic)
                handles[ObjectIdentifier(characteristic)] = next
                next += 1
                for descriptor in characteristic.descriptors ?? [] {
                    attributes[next] = .descriptor(descriptor)
                    handles[ObjectIdentifier(descriptor)] = next
                    next += 1
                }
            }
        }
    }

    private func sendServices() {
        for service in peripheral.services ?? [] {
            guard let serviceHandle = serviceHandles[ObjectIdentifier(service)] else { continue }
            var message = ProtoWriter()
            message.uint(1, address)
            message.message(2) { s in
                GATTConnection.encodeUUID(service.uuid, into: &s, shortField: 4)
                s.uint(2, UInt64(serviceHandle))
                for characteristic in service.characteristics ?? [] {
                    guard let valueHandle = handles[ObjectIdentifier(characteristic)] else { continue }
                    s.message(3) { c in
                        GATTConnection.encodeUUID(characteristic.uuid, into: &c, shortField: 5)
                        c.uint(2, UInt64(valueHandle))
                        c.uint(3, UInt64(characteristic.properties.rawValue & 0xFF))
                        for descriptor in characteristic.descriptors ?? [] {
                            guard let descriptorHandle = handles[ObjectIdentifier(descriptor)] else { continue }
                            c.message(4) { d in
                                GATTConnection.encodeUUID(descriptor.uuid, into: &d, shortField: 3)
                                d.uint(2, UInt64(descriptorHandle))
                            }
                        }
                    }
                }
            }
            owner?.send(Msg.gattGetServicesResponse, message.data)
        }

        var done = ProtoWriter()
        done.uint(1, address)
        owner?.send(Msg.gattGetServicesDone, done.data)
        Log.info("[\(formatMAC(address))] sent \(peripheral.services?.count ?? 0) services")
    }

    // MARK: - Requests

    func read(handle: UInt32) {
        switch attributes[handle] {
        case .characteristic(let characteristic):
            pendingReads[handle, default: 0] += 1
            peripheral.readValue(for: characteristic)
        case .descriptor(let descriptor):
            peripheral.readValue(for: descriptor)
        case nil:
            sendError(handle: handle, code: Int32(CBATTError.invalidHandle.rawValue))
        }
    }

    func write(handle: UInt32, data: Data, withResponse: Bool) {
        switch attributes[handle] {
        case .characteristic(let characteristic):
            // Without-response writes get no acknowledgement in the ESPHome protocol either.
            let type: CBCharacteristicWriteType
            if withResponse, characteristic.properties.contains(.write) {
                type = .withResponse
            } else if !withResponse, characteristic.properties.contains(.writeWithoutResponse) {
                type = .withoutResponse
            } else {
                type = withResponse ? .withResponse : .withoutResponse
            }
            peripheral.writeValue(data, for: characteristic, type: type)
        case .descriptor(let descriptor):
            writeDescriptor(handle: handle, descriptor: descriptor, data: data)
        case nil:
            sendError(handle: handle, code: Int32(CBATTError.invalidHandle.rawValue))
        }
    }

    func writeDescriptor(handle: UInt32, data: Data) {
        guard case .descriptor(let descriptor) = attributes[handle] else {
            sendError(handle: handle, code: Int32(CBATTError.invalidHandle.rawValue))
            return
        }
        writeDescriptor(handle: handle, descriptor: descriptor, data: data)
    }

    private func writeDescriptor(handle: UInt32, descriptor: CBDescriptor, data: Data) {
        if descriptor.uuid == GATTConnection.cccd {
            // CoreBluetooth refuses direct CCCD writes; translate them into setNotifyValue.
            guard let characteristic = descriptor.characteristic,
                  let characteristicHandle = handles[ObjectIdentifier(characteristic)] else {
                sendError(handle: handle, code: GATTStatus.internalError)
                return
            }
            let enable = (data.first ?? 0) & 0x03 != 0
            if characteristic.isNotifying == enable {
                send(Msg.gattWriteResponse, handle: handle)
            } else {
                pendingNotify[characteristicHandle, default: []].append(handle << 8 | Msg.gattWriteResponse)
                peripheral.setNotifyValue(enable, for: characteristic)
            }
            return
        }
        peripheral.writeValue(data, for: descriptor)
    }

    func notify(handle: UInt32, enable: Bool) {
        guard case .characteristic(let characteristic) = attributes[handle] else {
            sendError(handle: handle, code: Int32(CBATTError.invalidHandle.rawValue))
            return
        }
        if characteristic.isNotifying == enable {
            send(Msg.gattNotifyResponse, handle: handle)
        } else {
            pendingNotify[handle, default: []].append(handle << 8 | Msg.gattNotifyResponse)
            peripheral.setNotifyValue(enable, for: characteristic)
        }
    }

    // MARK: - CBPeripheralDelegate responses

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let handle = handles[ObjectIdentifier(characteristic)] else { return }
        if let pending = pendingReads[handle], pending > 0 {
            pendingReads[handle] = pending - 1
            if let error {
                sendError(handle: handle, error)
            } else {
                send(Msg.gattReadResponse, handle: handle) { $0.bytes(3, characteristic.value ?? Data()) }
            }
        } else if error == nil {
            send(Msg.gattNotifyData, handle: handle) { $0.bytes(3, characteristic.value ?? Data()) }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let handle = handles[ObjectIdentifier(characteristic)] else { return }
        if let error {
            sendError(handle: handle, error)
        } else {
            send(Msg.gattWriteResponse, handle: handle)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor descriptor: CBDescriptor, error: Error?) {
        guard let handle = handles[ObjectIdentifier(descriptor)] else { return }
        if let error {
            sendError(handle: handle, error)
            return
        }
        let data: Data
        switch descriptor.value {
        case let value as Data: data = value
        case let value as String: data = Data(value.utf8)
        case let value as NSNumber:
            let v = value.uint16Value
            data = Data([UInt8(v & 0xFF), UInt8(v >> 8)])
        default: data = Data()
        }
        send(Msg.gattReadResponse, handle: handle) { $0.bytes(3, data) }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor descriptor: CBDescriptor, error: Error?) {
        guard let handle = handles[ObjectIdentifier(descriptor)] else { return }
        if let error {
            sendError(handle: handle, error)
        } else {
            send(Msg.gattWriteResponse, handle: handle)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard let handle = handles[ObjectIdentifier(characteristic)],
              let waiting = pendingNotify.removeValue(forKey: handle) else { return }
        for entry in waiting {
            let responseHandle = entry >> 8
            if let error {
                sendError(handle: responseHandle, error)
            } else {
                send(entry & 0xFF, handle: responseHandle)
            }
        }
    }
}
