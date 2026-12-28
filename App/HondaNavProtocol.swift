import Foundation

/// iAP2 Route Guidance（Apple 原生仪表导航机制）。
/// 订阅 0x5200，接收 0x5201 路线态 / 0x5202 转向点；0x5204 车道引导本田卡片用不到。
/// 帧格式与 TDSCarKitCore.IAP2 一致：消息 `40 40` + len BE16 + msgid BE16 + 4 字节头 TLV，
/// 多字节字段全大端。TLV 语义经 mib2q-carplay-rgi（奥迪 MHI2Q 实车）与型格 CarLife 反汇编交叉验证。
enum HondaRGI {
    static let startUpdatesID: UInt16 = 0x5200
    static let stopUpdatesID: UInt16 = 0x5203
    static let updateID: UInt16 = 0x5201
    static let maneuverID: UInt16 = 0x5202
    static let laneID: UInt16 = 0x5204
    /// 订阅与 Identify 0x001E 组件声明共用的虚拟车机 RouteGuidance 组件 ID。
    /// 型格 0.7.1 实证值：Identify、0x5200、0x5203 三处必须一致，否则 iOS 忽略请求。
    static let componentID: UInt16 = 0x0010

    /// RouteGuidanceState（mediabase CDIONavigationMetadataTypeInfo 枚举，实机验证值）。
    enum RouteState {
        static let noRoute: Int64 = 0       // NO_ROUTE_SET：路线结束，或重算中的瞬态重置帧
        static let routeSet: Int64 = 1      // ROUTE_SET：引导中
        static let arrived: Int64 = 2       // ARRIVED：已到达
        static let loading: Int64 = 3       // LOADING
        static let locating: Int64 = 4      // LOCATING
        static let rerouting: Int64 = 5     // REROUTING：重算路线（之后常见 0 → 新路线数据）
        static let proceed: Int64 = 6       // PROCEED_TO_ROUTE
    }

    /// StartRouteGuidanceUpdates（0x5200）：组件 ID + 三个空载荷 presence TLV
    /// （请求 sourceName / sourceSupportsRouteGuidance / exitInfo），字节形状照抄原生 libesoiap2。
    static func startUpdates() -> IAP2Message {
        let component = Data([UInt8(componentID >> 8), UInt8(componentID & 0xff)])
        return IAP2Message(id: startUpdatesID, parameters: [
            IAP2Parameter(id: 0x0000, value: component),
            IAP2Parameter(id: 0x0001, value: Data()),
            IAP2Parameter(id: 0x0002, value: Data()),
            IAP2Parameter(id: 0x0003, value: Data()),
        ])
    }

    /// StopRouteGuidanceUpdates 必须携带同一组件 ID，iOS 才会停推 0x5201/0x5202。
    static func stopUpdates() -> IAP2Message {
        let component = Data([UInt8(componentID >> 8), UInt8(componentID & 0xff)])
        return IAP2Message(id: stopUpdatesID, parameters: [IAP2Parameter(id: 0x0000, value: component)])
    }

    // MARK: - 0x5201 RouteGuidanceUpdate

    struct Update {
        var routeState: Int64?
        var maneuverState: Int64?
        var currentRoad: String?
        var destination: String?
        /// ETA / 剩余时间，秒。
        var etaSeconds: Int64?
        var timeRemainingSeconds: Int64?
        /// 到终点 / 到下个转向点的距离，米。
        var distanceRemaining: Int64?
        var distanceToManeuver: Int64?
        /// 当前引导点序号列表（0x0D ManeuverCurrentList），首元素即当前引导点。
        var maneuverOrder: [UInt16]
        var maneuverCount: Int64?
        var visibleInApp: Bool?
        var laneShowing: Bool?
        var sourceName: String?
        var sourceSupportsRouteGuidance: Bool?
    }

    /// 0x5202 RouteGuidanceManeuverUpdate（单个转向点）。
    struct Maneuver {
        var index: UInt16?
        var type: Int64?
        var maneuverDescription: String?
        /// 转向后驶入的道路名（本田卡片路名的首选来源）。
        var afterRoadName: String?
        /// 与下个引导点之间的距离，米。
        var distanceBetween: Int64?
        var drivingSide: Int64?
        /// 0 = 普通路口，1 = 环岛（iOS 只发这两种；高德恒发 0，映射时不依赖它）。
        var junctionType: Int64?
        var junctionAngles: [Int16]
        var exitAngle: Int16?
    }

    static func parseUpdate(_ parameters: [IAP2Parameter]) -> Update {
        var out = Update(maneuverOrder: [])
        for parameter in parameters {
            let value = parameter.value
            switch parameter.id {
            case 0x0001: out.routeState = value.first.map { Int64($0) }
            case 0x0002: out.maneuverState = value.first.map { Int64($0) }
            case 0x0003: out.currentRoad = text(value)
            case 0x0004: out.destination = text(value)
            case 0x0005: out.etaSeconds = u64(value)
            case 0x0006: out.timeRemainingSeconds = u64(value)
            case 0x0007: out.distanceRemaining = u32(value).map(Int64.init)
            case 0x000A: out.distanceToManeuver = u32(value).map(Int64.init)
            case 0x000D: out.maneuverOrder = u16List(value)
            case 0x000E: out.maneuverCount = u16(value).map(Int64.init)
            case 0x000F: out.visibleInApp = value.first.map { $0 != 0 }
            case 0x0012: out.laneShowing = value.first.map { $0 != 0 }
            case 0x0013: out.sourceName = text(value)
            case 0x0014: out.sourceSupportsRouteGuidance = value.first.map { $0 != 0 }
            default: break
            }
        }
        return out
    }

    static func parseManeuver(_ parameters: [IAP2Parameter]) -> Maneuver {
        var out = Maneuver(junctionAngles: [])
        for parameter in parameters {
            let value = parameter.value
            switch parameter.id {
            case 0x0001: out.index = u16(value)
            case 0x0002: out.maneuverDescription = text(value)
            case 0x0003: out.type = value.first.map { Int64($0) }
            case 0x0004: out.afterRoadName = text(value)
            case 0x0005: out.distanceBetween = u32(value).map(Int64.init)
            case 0x0008: out.drivingSide = value.first.map { Int64($0) }
            case 0x0009: out.junctionType = value.first.map { Int64($0) }
            case 0x000A: out.junctionAngles = s16List(value)
            case 0x000B: out.exitAngle = s16(value)
            default: break
            }
        }
        return out
    }

    // MARK: - 字节读取（大端）

    private static func u16(_ value: Data) -> UInt16? {
        guard value.count >= 2 else { return nil }
        return UInt16(value[value.startIndex]) << 8 | UInt16(value[value.startIndex + 1])
    }
    private static func u32(_ value: Data) -> UInt64? {
        guard value.count >= 4 else { return nil }
        var raw: UInt64 = 0
        for index in 0..<4 { raw = raw << 8 | UInt64(value[value.startIndex + index]) }
        return raw
    }
    private static func u64(_ value: Data) -> Int64? {
        guard value.count >= 8 else { return nil }
        var raw: UInt64 = 0
        for index in 0..<8 { raw = raw << 8 | UInt64(value[value.startIndex + index]) }
        return Int64(bitPattern: raw)
    }
    private static func s16(_ value: Data) -> Int16? {
        u16(value).map { Int16(bitPattern: $0) }
    }
    private static func u16List(_ value: Data) -> [UInt16] {
        var list: [UInt16] = []
        var index = value.startIndex
        while value.count - (index - value.startIndex) >= 2 {
            list.append(UInt16(value[index]) << 8 | UInt16(value[index + 1]))
            index += 2
        }
        return list
    }
    private static func s16List(_ value: Data) -> [Int16] {
        u16List(value).map { Int16(bitPattern: $0) }
    }
    private static func text(_ value: Data) -> String {
        var bytes = [UInt8](value)
        while bytes.last == 0 { bytes.removeLast() }
        return String(decoding: bytes, as: UTF8.self)
    }
}
