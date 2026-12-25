import Foundation

/// CarLife 会话 surfaced 给导航桥的事件（由 CarLifeOutput.Session.onNavEvent 发出）。
enum CarLifeNavEvent {
    case sessionReady
    case sessionEnded
    /// 0x18028 MODULE_CONTROL：车机要求启停我们的模块。
    case moduleControl(moduleID: Int64, status: Int64)
    /// 0x18043 数据订阅探测。
    case dataSubscribe([HondaNavSubscribeEntry])
    /// 0x18045 订阅开始：车机要求开始推送。
    case subscribeStart([HondaNavSubscribeEntry])
    /// 0x18046 订阅停止。
    case subscribeStop([HondaNavSubscribeEntry])
}

struct HondaNavSubscribeEntry {
    var moduleID: Int64
    var support: Bool
}

/// TBT 卡片动作（官方表 13.1-2）。
enum HondaNaviAction {
    case invalid, show, update, hide
    var code: Int64 {
        switch self { case .invalid: return 0; case .show: return 1; case .update: return 2; case .hide: return 3 }
    }
}

/// 一张仪表转向卡（CarlifeNaviNextTurnInfo）。
struct HondaNavCard {
    var action: HondaNaviAction
    var turnKindCode: Int
    var roadName: String
    var totalDistance: Int64
    var remainDistance: Int64
    var etaSeconds: Int64
}

/// 本田 TurnKind 76 码全表（官方表 13.1-3，0x01–0x4C）。
enum HondaTurnKind: Int {
    case front = 0x01                        // 直行
    case rightFront = 0x02                   // 右前方转弯
    case right = 0x03                        // 右转
    case rightBack = 0x04                    // 右后方转弯
    case back = 0x05                         // 调头
    case leftBack = 0x06                     // 左后方转弯
    case left = 0x07                         // 左转
    case leftFront = 0x08                    // 左前方转弯
    case ring = 0x09                         // 环岛
    case ringOut = 0x0A                      // 环岛出口
    case leftSide = 0x0B                     // 普通/JCT/SAPA 二分歧靠左
    case rightSide = 0x0C                    // 普通/JCT/SAPA 二分歧靠右
    case leftSideMain = 0x0D                 // 左侧走本线
    case branchLeftMain = 0x0E               // 靠最左走本线
    case rightSideMain = 0x0F                // 右侧走本线
    case branchRightMain = 0x10              // 靠最右走本线
    case centerMain = 0x11                   // 中间走本线
    case leftSideIC = 0x12                   // IC 二分歧左侧走 IC
    case rightSideIC = 0x13                  // IC 二分歧右侧走 IC
    case branchLeft = 0x14                   // 三分歧左侧
    case branchRight = 0x15                  // 三分歧右侧
    case branchCenter = 0x16                 // 三分歧中央
    case startPoint = 0x17                   // 起始点
    case destination = 0x18                  // 终点
    case via1 = 0x19, via2 = 0x1A, via3 = 0x1B, via4 = 0x1C
    case inFerry = 0x1D                      // 进渡口
    case outFerry = 0x1E                     // 出渡口
    case tollGate = 0x1F                     // 收费站
    case leftSideStraightIC = 0x20, rightSideStraightIC = 0x21
    case leftSideStraight = 0x22, rightSideStraight = 0x23
    case branchLeftStraight = 0x24, branchCenterStraight = 0x25, branchRightStraight = 0x26
    case branchLeftIC = 0x27, branchCenterIC = 0x28, branchRightIC = 0x29
    case branchLeftICStraight = 0x2A, branchCenterICStraight = 0x2B, branchRightICStraight = 0x2C
    case straightTwoBranchLeft = 0x2D, straightTwoBranchRight = 0x2E
    case straightThreeBranchLeft = 0x2F, straightThreeBranchMiddle = 0x30, straightThreeBranchRight = 0x31
    case leftTwoBranchLeft = 0x32, leftTwoBranchRight = 0x33
    case leftThreeBranchLeft = 0x34, leftThreeBranchMiddle = 0x35, leftThreeBranchRight = 0x36
    case rightTwoBranchLeft = 0x37, rightTwoBranchRight = 0x38
    case rightThreeBranchLeft = 0x39, rightThreeBranchMiddle = 0x3A, rightThreeBranchRight = 0x3B
    case leftFrontTwoBranchLeft = 0x3C, leftFrontTwoBranchRight = 0x3D
    case rightFrontTwoBranchLeft = 0x3E, rightFrontTwoBranchRight = 0x3F
    case backTwoBranchLeft = 0x40, backTwoBranchRight = 0x41
    case backThreeBranchLeft = 0x42, backThreeBranchMiddle = 0x43, backThreeBranchRight = 0x44
    case ringFront = 0x45                    // 环岛向前
    case ringLeft = 0x46                     // 环岛向左
    case ringLeftBack = 0x47                 // 环岛向左后
    case ringLeftFront = 0x48                // 环岛向左前
    case ringRight = 0x49                    // 环岛向右
    case ringRightBack = 0x4A                // 环岛向右后
    case ringRightFront = 0x4B               // 环岛向右前
    case ringTurnBack = 0x4C                 // 环岛向后
}

/// Apple ManeuverType（0..53、255）→ 本田 TurnKind。
/// 按右行交通（中国大陆）假设；环岛出口序号按绕行方位近似：1–2 出≈向右、3–4 出≈向前、≥5 出≈向左。
/// 高德 CarPlay 环岛恒发 junctionType=0 且无角度（反汇编实证），因此映射不依赖 junctionType 与角度。
/// 与型格 0.7.1 的差异：8(匝道出口)/9(汇入)/17(换渡轮)/51(变高速)型格不发卡，这里给出合理箭头
/// （国内高速匝道在右侧），避免高速全程无卡——这是"仪表卡片简陋"抱怨的一个来源；
/// 255(NOT_SET)/未知值双方都不映射：错误的箭头不如没有箭头。
enum HondaTurnKindMap {
    static func hondaCode(appleType: Int64) -> Int? {
        switch appleType {
        case 1: return HondaTurnKind.left.rawValue
        case 2: return HondaTurnKind.right.rawValue
        case 3, 0, 5: return HondaTurnKind.front.rawValue   // NO_TURN / STRAIGHT / FOLLOW_ROAD
        case 4, 18, 26: return HondaTurnKind.back.rawValue
        case 6: return HondaTurnKind.ring.rawValue
        case 7: return HondaTurnKind.ringOut.rawValue
        case 8: return HondaTurnKind.rightSide.rawValue     // 匝道出口：按国内惯例右侧分歧
        case 9: return HondaTurnKind.centerMain.rawValue    // 汇入本线
        case 10, 12, 24, 25, 27: return HondaTurnKind.destination.rawValue
        case 11: return HondaTurnKind.startPoint.rawValue
        case 13: return HondaTurnKind.leftSide.rawValue     // KEEP_LEFT
        case 14: return HondaTurnKind.rightSide.rawValue    // KEEP_RIGHT
        case 15: return HondaTurnKind.inFerry.rawValue
        case 16, 17: return HondaTurnKind.outFerry.rawValue
        case 19: return HondaTurnKind.ringTurnBack.rawValue
        case 20: return HondaTurnKind.left.rawValue         // 路端左转
        case 21: return HondaTurnKind.right.rawValue
        case 22: return HondaTurnKind.leftSideIC.rawValue   // 高速左出
        case 23: return HondaTurnKind.rightSideIC.rawValue
        case 47: return HondaTurnKind.leftBack.rawValue     // 急左转≈左后方
        case 48: return HondaTurnKind.rightBack.rawValue
        case 49: return HondaTurnKind.leftFront.rawValue    // 缓左转≈左前方
        case 50: return HondaTurnKind.rightFront.rawValue
        case 51: return HondaTurnKind.centerMain.rawValue   // 变高速
        case 52: return HondaTurnKind.leftSideMain.rawValue
        case 53: return HondaTurnKind.rightSideMain.rawValue
        case 28...46:                                       // 环岛第 N 出口（N = type − 27）
            let exit = Int(appleType) - 27
            if exit <= 2 { return HondaTurnKind.ringRight.rawValue }
            if exit <= 4 { return HondaTurnKind.ringFront.rawValue }
            return HondaTurnKind.ringLeft.rawValue
        default: return nil                                  // 255 NOT_SET / 未知值：不发卡
        }
    }
}

/// 导航→仪表功能设置（即时读取，改动下一次数据刷新即生效）。
enum HondaNavSettings {
    static var enabled: Bool { bool("hondaNavEnabled", true) }
    /// 敏捷播报：模块启动播报防抖 1 秒（opt1 实证值）；关闭则回到型格原厂 5 秒。
    static var agileAnnounce: Bool { bool("hondaNavAgileAnnounce", true) }
    /// 长路名：路名预算放宽到 20 字 / 60 字节（opt1 实证值）；关闭则 14 字 / 31 字节（会截断中文）。
    static var longRoadName: Bool { bool("hondaNavLongRoadName", true) }

    static var announceDebounce: TimeInterval { agileAnnounce ? 1 : 5 }
    static var maximumRoadCharacters: Int { longRoadName ? 20 : 14 }
    static var maximumRoadBytes: Int { longRoadName ? 60 : 31 }

    private static func bool(_ key: String, _ fallback: Bool) -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? fallback
    }
}

/// 仪表卡片路名预算：字符数与 UTF-8 字节双上限，按字符边界截断。
enum HondaClusterText {
    static func fit(_ source: String) -> String {
        var result = String(source.prefix(HondaNavSettings.maximumRoadCharacters))
        while result.utf8.count > HondaNavSettings.maximumRoadBytes, !result.isEmpty {
            result = String(result.dropLast())
        }
        return result
    }
}

/// CarLife 导航模块 CMD 消息编码器（官方指南 §13 + 型格反汇编实证；全部走通道 1）。
enum HondaNavWire {
    static let moduleStatusID = 0x10026        // 65574 MSG_CMD_MODULE_STATUS
    static let subscribeDoneID = 0x10044       // 65604 MSG_CMD_CARLIFE_DATA_SUBSCRIBE_DONE
    static let nextTurnInfoID = 0x10030        // 65584 MSG_CMD_NAVI_NEXT_TURN_INFO
    static let assistantGuideID = 0x10047      // 65607 MSG_CMD_NAVI_ASSITANTGUIDE_INFO
    static let naviModuleID: Int64 = 2         // ModuleId.NAVI
    static let tbtDataModuleID: Int64 = 0      // CARLIFE_DATA_TURNBYTURN
    static let guideDataModuleID: Int64 = 1    // CARLFIE_DATA_ASSISTANTGUIDE（官方文档拼写即如此）

    /// CarlifeModuleStatusList{cnt, moduleStatus{moduleID, statusID}}。
    /// NaviState 官方只定义 0=IDLE / 1=START(RUNNING)，不要发明状态 2。
    static func moduleStatus(moduleID: Int64, status: Int64) -> Data {
        CarLifeProtoWriter().number(1, 1)
            .bytes(2, CarLifeProtoWriter().number(1, moduleID).number(2, status).data).data
    }

    /// CarlifeSubscribeMobileCarLifeInfoList：0x18043 探测的逐项应答（supportFlag 为 proto bool）。
    static func subscribeDone(_ entries: [(moduleID: Int64, support: Bool)]) -> Data {
        var writer = CarLifeProtoWriter().number(1, Int64(entries.count))
        for entry in entries {
            writer = writer.bytes(2, CarLifeProtoWriter()
                .number(1, entry.moduleID).number(2, entry.support ? 1 : 0).data)
        }
        return writer.data
    }

    /// CarlifeNaviNextTurnInfo。字段 6 双写：先 varint（本田固件当 ETA 读）。
    /// 官方指南把字段 6 定义为纯位图 bytes，双写形状来自型格反汇编与实车实证（两种 proto 定义都合法）；
    /// PNG 箭头字节可在 varint 之后追加（本田 CONNECT 3.0 按 nextTurn 码自绘箭头，暂不发送图片）。
    static func nextTurnInfo(_ card: HondaNavCard, arrowPNG: Data? = nil) -> Data {
        var writer = CarLifeProtoWriter()
            .number(1, card.action.code)
            .number(2, Int64(card.turnKindCode))
            .text(3, card.roadName)
            .number(4, card.totalDistance)
            .number(5, card.remainDistance)
            .number(6, card.etaSeconds)
        if let arrowPNG { writer = writer.bytes(6, arrowPNG) }
        return writer.data
    }

    /// CarLifeNaviAssitantGuideInfo（相机卡）。cameraSpeed 单位 m/s，仅测速摄像头（type 2）有效。
    /// 注意：上游 iAP2 Route Guidance 不含测速点信息，此编码器目前没有数据源，保留备用。
    static func assistantGuide(action: HondaNaviAction, assistantType: Int64, totalDistance: Int64,
                               remainDistance: Int64, cameraSpeed: Int64) -> Data {
        CarLifeProtoWriter().number(1, action.code).number(2, assistantType).number(3, 0)
            .number(4, totalDistance).number(5, remainDistance).number(6, cameraSpeed).data
    }
}
