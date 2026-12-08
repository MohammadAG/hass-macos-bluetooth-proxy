import Foundation

/// ESPHome native API message ids (see esphome/aioesphomeapi api.proto).
enum Msg {
    static let helloRequest: UInt32 = 1
    static let helloResponse: UInt32 = 2
    static let authenticationRequest: UInt32 = 3
    static let authenticationResponse: UInt32 = 4
    static let disconnectRequest: UInt32 = 5
    static let disconnectResponse: UInt32 = 6
    static let pingRequest: UInt32 = 7
    static let pingResponse: UInt32 = 8
    static let deviceInfoRequest: UInt32 = 9
    static let deviceInfoResponse: UInt32 = 10
    static let listEntitiesRequest: UInt32 = 11
    static let listEntitiesDoneResponse: UInt32 = 19
    static let subscribeAdvertisements: UInt32 = 66
    static let deviceRequest: UInt32 = 68
    static let deviceConnectionResponse: UInt32 = 69
    static let gattGetServicesRequest: UInt32 = 70
    static let gattGetServicesResponse: UInt32 = 71
    static let gattGetServicesDone: UInt32 = 72
    static let gattReadRequest: UInt32 = 73
    static let gattReadResponse: UInt32 = 74
    static let gattWriteRequest: UInt32 = 75
    static let gattReadDescriptorRequest: UInt32 = 76
    static let gattWriteDescriptorRequest: UInt32 = 77
    static let gattNotifyRequest: UInt32 = 78
    static let gattNotifyData: UInt32 = 79
    static let subscribeConnectionsFree: UInt32 = 80
    static let connectionsFreeResponse: UInt32 = 81
    static let gattErrorResponse: UInt32 = 82
    static let gattWriteResponse: UInt32 = 83
    static let gattNotifyResponse: UInt32 = 84
    static let pairingResponse: UInt32 = 85
    static let unpairingResponse: UInt32 = 86
    static let unsubscribeAdvertisements: UInt32 = 87
    static let clearCacheResponse: UInt32 = 88
    static let rawAdvertisements: UInt32 = 93
    static let scannerStateResponse: UInt32 = 126
    static let scannerSetModeRequest: UInt32 = 127
    static let setConnectionParamsRequest: UInt32 = 145
    static let setConnectionParamsResponse: UInt32 = 146
    static let deviceCapabilitiesRequest: UInt32 = 149
    static let deviceCapabilitiesResponse: UInt32 = 150
}

enum DeviceRequestType: UInt64 {
    case connect = 0
    case disconnect = 1
    case pair = 2
    case unpair = 3
    case connectWithCache = 4
    case connectWithoutCache = 5
    case clearCache = 6
}

struct ProxyFeatures: OptionSet {
    let rawValue: UInt32
    static let passiveScan = ProxyFeatures(rawValue: 1 << 0)
    static let activeConnections = ProxyFeatures(rawValue: 1 << 1)
    static let remoteCaching = ProxyFeatures(rawValue: 1 << 2)
    static let pairing = ProxyFeatures(rawValue: 1 << 3)
    static let cacheClearing = ProxyFeatures(rawValue: 1 << 4)
    static let rawAdvertisements = ProxyFeatures(rawValue: 1 << 5)
    static let stateAndMode = ProxyFeatures(rawValue: 1 << 6)
}

/// Error codes Home Assistant understands (ESP-IDF GATT status / disconnect reasons).
enum GATTStatus {
    static let connectionTimeout: Int32 = 0x08
    static let remoteTerminated: Int32 = 0x13
    static let localTerminated: Int32 = 0x16
    static let noResources: Int32 = 0x80
    static let internalError: Int32 = 0x81
    static let genericError: Int32 = 0x85
    static let notConnected: Int32 = 0x100 // ESP_GATT_CONN_CANCEL
    static let notSupported: Int32 = 0x106 // ESP_ERR_NOT_SUPPORTED
}

/// Something that can receive API messages (an API client connection).
protocol MessageSink: AnyObject {
    func send(_ type: UInt32, _ payload: Data)
}
