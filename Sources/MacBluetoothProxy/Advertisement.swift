import CoreBluetooth
import Foundation

/// CoreBluetooth only hands out parsed advertisement fields, while Home Assistant wants the raw
/// AD structures. This rebuilds an equivalent payload (advertisement + scan response merged).
enum AdvertisementEncoder {
    private static func structure(_ type: UInt8, _ body: Data) -> Data {
        // A single AD structure cannot be longer than 255 bytes including the type byte.
        guard !body.isEmpty, body.count <= 254 else { return Data() }
        var out = Data([UInt8(body.count + 1), type])
        out.append(body)
        return out
    }

    /// CBUUID.data is big-endian; AD structures carry UUIDs little-endian.
    private static func littleEndian(_ uuid: CBUUID) -> Data {
        Data(uuid.data.reversed())
    }

    private static func uuidList(_ uuids: [CBUUID], type16: UInt8, type32: UInt8, type128: UInt8) -> Data {
        var grouped: [Int: Data] = [:]
        for uuid in uuids {
            grouped[uuid.data.count, default: Data()].append(littleEndian(uuid))
        }
        var out = Data()
        if let d = grouped[2] { out.append(structure(type16, d)) }
        if let d = grouped[4] { out.append(structure(type32, d)) }
        if let d = grouped[16] { out.append(structure(type128, d)) }
        return out
    }

    static func encode(_ adv: [String: Any], appleManufacturerData: Data?) -> Data {
        var out = Data()

        if let connectable = adv[CBAdvertisementDataIsConnectable] as? NSNumber, connectable.boolValue {
            // LE General Discoverable, BR/EDR not supported: what virtually every connectable peripheral sends.
            out.append(structure(0x01, Data([0x06])))
        }
        if let manufacturer = adv[CBAdvertisementDataManufacturerDataKey] as? Data, manufacturer.count >= 2 {
            out.append(structure(0xFF, manufacturer))
        } else if let apple = appleManufacturerData, apple.count >= 2 {
            out.append(structure(0xFF, apple))
        }
        if let serviceData = adv[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] {
            for (uuid, data) in serviceData.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
                let type: UInt8
                switch uuid.data.count {
                case 2: type = 0x16
                case 4: type = 0x20
                default: type = 0x21
                }
                out.append(structure(type, littleEndian(uuid) + data))
            }
        }
        var uuids = adv[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        uuids += adv[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID] ?? []
        out.append(uuidList(uuids, type16: 0x03, type32: 0x05, type128: 0x07))
        if let solicited = adv[CBAdvertisementDataSolicitedServiceUUIDsKey] as? [CBUUID] {
            out.append(uuidList(solicited, type16: 0x14, type32: 0x1F, type128: 0x15))
        }
        if let power = adv[CBAdvertisementDataTxPowerLevelKey] as? NSNumber {
            out.append(structure(0x0A, Data([UInt8(bitPattern: Int8(clamping: power.intValue))])))
        }
        if let name = adv[CBAdvertisementDataLocalNameKey] as? String {
            out.append(structure(0x09, Data(name.utf8.prefix(248))))
        }
        return out
    }
}
