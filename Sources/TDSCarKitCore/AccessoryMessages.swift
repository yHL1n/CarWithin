import Foundation

/// iAP2 accessory identification and wireless session request fields.
public enum AccessoryMessages {
    public struct WiFi {
        public let ssid: String
        public let password: String
        public let channel: UInt8
        public init(ssid: String, password: String, channel: UInt8 = 36) throws {
            guard (1...32).contains(ssid.utf8.count), !ssid.contains("\0"),
                  password.isEmpty || ((8...63).contains(password.utf8.count) && !password.contains("\0")),
                  (1...196).contains(channel) else {
                throw ProtocolError.malformed("Wi-Fi name, password or channel")
            }
            self.ssid = ssid; self.password = password; self.channel = channel
        }
    }
    private static func string(_ id: UInt16, _ value: String) -> IAP2Parameter {
        IAP2Parameter(id: id, value: Data(value.utf8) + Data([0]))
    }
    private static func group(_ id: UInt16, _ values: [IAP2Parameter]) throws -> IAP2Parameter {
        IAP2Parameter(id: id, value: try values.reduce(into: Data()) { $0.append(try $1.encoded()) })
    }
    private static func u16be(_ value: UInt16) -> Data {
        Data([UInt8(value >> 8), UInt8(value & 0xff)])
    }
    /// RouteGuidanceDisplayComponent（0x001E）：9 个内层 TLV，形状与原生 libesoiap2 一致
    /// （组件 ID、名称、路名/描述长度上限 ×4、引导点与车道容量 ×2）。iOS 只认这个组件声明，
    /// 不声明就不发 0x5201/0x5202 路线引导。容量取公开实车项目验证过的值（0x0100 / 6）。
    public static func routeGuidanceDisplayComponent(componentID: UInt16) throws -> IAP2Parameter {
        let name = Data("RouteGuidanceDisplayComponent".utf8) + Data([0])
        return try group(0x001e, [
            IAP2Parameter(id: 0, value: u16be(componentID)),
            IAP2Parameter(id: 1, value: name),
            IAP2Parameter(id: 2, value: u16be(0x0100)),
            IAP2Parameter(id: 3, value: u16be(0x0100)),
            IAP2Parameter(id: 4, value: u16be(0x0100)),
            IAP2Parameter(id: 5, value: u16be(0x0100)),
            IAP2Parameter(id: 6, value: u16be(6)),
            IAP2Parameter(id: 7, value: u16be(0x0100)),
            IAP2Parameter(id: 8, value: u16be(6)),
        ])
    }
    public static func identification(name: String, deviceID: String,
                                      routeGuidanceComponent: UInt16? = nil) throws -> IAP2Message {
        let mac = deviceID.split(separator: ":").compactMap { UInt8($0, radix: 16) }
        guard mac.count == 6 else { throw ProtocolError.malformed("accessory device ID") }
        // 消息能力列表（参数 6=发出 / 7=接收）：开启路线引导时追加 0x52xx——型格 0.7.1 实证，
        // 只声明 RouteGuidanceDisplayComponent 而不加消息列表，iOS 不发路线引导。
        var sentIDs: [UInt16] = [0x4301]
        var receivedIDs: [UInt16] = [0x4300]
        if routeGuidanceComponent != nil {
            sentIDs += [0x5200, 0x5203]
            receivedIDs += [0x5201, 0x5202, 0x5204]
        }
        func idList(_ ids: [UInt16]) -> Data {
            var data = Data(capacity: ids.count * 2)
            for id in ids { data.append(UInt8(id >> 8)); data.append(UInt8(id & 0xff)) }
            return data
        }
        var fields = [string(0, name), string(1, "CP-Receiver-1"), string(2, "OEM"), string(3, "SN000001"),
            string(4, "1.0.0"), string(5, "1.0.0"),
            IAP2Parameter(id: 6, value: idList(sentIDs)), IAP2Parameter(id: 7, value: idList(receivedIDs)),
            IAP2Parameter(id: 8, value: Data([0])), IAP2Parameter(id: 9, value: Data([0, 0])),
            string(12, "en"), string(13, "en")]
        fields.append(try group(16, [IAP2Parameter(id: 0, value: Data([0, 1])), string(1, "USBHost"),
            IAP2Parameter(id: 2, value: Data()), IAP2Parameter(id: 3, value: Data([1])), IAP2Parameter(id: 4, value: Data())]))
        fields.append(try group(17, [IAP2Parameter(id: 0, value: Data([0, 2])), string(1, "Bluetooth"),
            IAP2Parameter(id: 2, value: Data()), IAP2Parameter(id: 3, value: Data(mac))]))
        fields.append(try group(24, [IAP2Parameter(id: 0, value: Data([0, 3])), string(1, "WiFiCarPlay"),
            IAP2Parameter(id: 2, value: Data()), IAP2Parameter(id: 4, value: Data())]))
        if let componentID = routeGuidanceComponent {
            fields.append(try routeGuidanceDisplayComponent(componentID: componentID))
        }
        return IAP2Message(id: 0x1d01, parameters: fields)
    }
    public static func startSession(address: String, port: UInt16, deviceID: String, wifi: WiFi? = nil) throws -> IAP2Message {
        // sendCarPlayStartSessionManual calls appendU32TLV for parameter 2.
        let portBytes = Data([0, 0, UInt8(truncatingIfNeeded: port >> 8), UInt8(truncatingIfNeeded: port)])
        var fields = [try group(0, [string(0, address)])]
        if let wifi {
            // Wireless group with single-byte channel and security fields.
            fields.append(try group(1, [string(0, wifi.ssid), string(1, wifi.password),
                IAP2Parameter(id: 2, value: Data([wifi.channel])), string(3, address),
                IAP2Parameter(id: 4, value: Data([wifi.password.isEmpty ? 0 : 2]))]))
        }
        fields += [IAP2Parameter(id: 2, value: portBytes), string(3, deviceID), string(4, ""), string(5, "509.11")]
        return IAP2Message(id: 0x4301, parameters: fields)
    }
}
