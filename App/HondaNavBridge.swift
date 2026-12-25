import Foundation

/// 导航→仪表桥：把同设备 CarPlay 的 iAP2 Route Guidance（0x5201/0x5202）整流成
/// 本田 CarLife TBT 卡片（0x10030），并处理导航模块启停播报与数据订阅握手。
///
/// 稳定化规则（型格 CarLife 反汇编 + 奥迪 mib2q 实车项目双重验证）：
/// - route_state=0 是"真结束"和"瞬态重置帧"两用的：同帧活跃证据立即撤销，否则挂起
///   800ms（重算路线后的 0 挂起 30s），期满仍无证据才清卡停模块——否则仪表卡片每 30 秒闪一次。
/// - 重算路线（state=5）期间暂停刷新，等 0x5201 重放。
/// - totalDistance 锁存每个 maneuver 首次收到的值，剩余米持续递减，换路口重置。
/// - 模块 0→1（IDLE→START）播报必须先于每条新路线第一张卡，播报间防抖可调。
/// - 卡片只在内容真正变化时发 Update，距离每秒抖动不重发。
final class HondaNavBridge {
    /// CMD 通道出口：(消息 id, 负载)。由 CarLifeOutput.navSend 落地。
    var emit: ((Int, Data) -> Void)?
    var log: ((String) -> Void)?

    private let queue = DispatchQueue(label: "HondaNav.bridge")

    // —— 会话与订阅
    private var sessionReady = false
    private var tbtStarted = false          // 车机已发 0x18045 订阅开始
    private var moduleRunning = false       // 已播报 IDLE→START 且未停止
    // —— Route Guidance 状态
    private var routeActive = false
    private var rerouting = false
    private var sourceSupportsRG = true
    private var currentRoad = ""
    private var destination = ""
    private var etaSeconds: Int64?
    private var distanceToManeuver: Int64?
    private var order: [UInt16] = []
    private var maneuvers: [UInt16: Slot] = [:]
    private var currentManeuverIndex: UInt16?
    private var lastCard: HondaNavCard?
    private var arrivedCardShown = false
    // —— 防抖令牌
    private var zeroToken = 0
    private var hideToken = 0
    private var lastAnnounceAt = TimeInterval(0)

    private struct Slot {
        var maneuver: HondaRGI.Maneuver
        var totalDistance: Int64?
    }

    private enum Constants {
        /// route_state=0 的普通宽限（毫秒）；重算路线后的 0 用长宽限。
        static let zeroGraceSeconds = 0.8
        static let zeroGraceAfterReroute = 30.0
        /// 到达卡片展示多久后清除。
        static let arrivalCardSeconds = 5.0
        /// 缓存上限（对齐 luka 项目 MANEUVER_CACHE_SIZE；长途高速常见 20+ 引导点）。
        static let maneuverCacheLimit = 32
    }

    // MARK: - 入口（线程安全）

    /// SameDeviceProbe 主线程收到 0x5201/0x5202/0x5204 时调用。
    func ingest(messageID: UInt16, parameters: [IAP2Parameter]) {
        queue.async { [weak self] in
            guard let self else { return }
            switch messageID {
            case HondaRGI.updateID: self.apply(HondaRGI.parseUpdate(parameters))
            case HondaRGI.maneuverID: self.apply(HondaRGI.parseManeuver(parameters))
            default: break // 0x5204 车道引导：本田卡片用不到
            }
        }
    }

    /// CarLife 会话事件（CarLifeOutput 队列进入）。
    func carLife(event: CarLifeNavEvent) {
        queue.async { [weak self] in self?.handle(event) }
    }

    // MARK: - CarLife 会话事件

    private func handle(_ event: CarLifeNavEvent) {
        switch event {
        case .sessionReady:
            sessionReady = true; tbtStarted = false; moduleRunning = false
        case .sessionEnded:
            sessionReady = false; tbtStarted = false; moduleRunning = false
            routeActive = false; rerouting = false; arrivedCardShown = false
            currentManeuverIndex = nil; order = []; maneuvers.removeAll()
            distanceToManeuver = nil; etaSeconds = nil; lastCard = nil
        case .moduleControl(let moduleID, let status):
            guard moduleID == HondaNavWire.naviModuleID else {
                log?(CWL("车机控制了非导航模块 {1}（状态 {2}），忽略", [String(describing: moduleID), String(describing: status)]))
                return
            }
            // 官方时序 10.4-4：每个 MODULE_CONTROL 后必须回报 MODULE_STATUS。
            emit?(HondaNavWire.moduleStatusID, HondaNavWire.moduleStatus(moduleID: moduleID, status: status))
            log?(CWL("车机导航模块控制：状态 {1}", [String(describing: status)]))
            if status == 1 {
                moduleRunning = true
                refreshCard()
            } else {
                moduleRunning = false
                sendHideCard(stopModule: false)
            }
        case .dataSubscribe(let entries):
            // 逐项如实应答：TBT 支持，辅助引导（相机卡）暂无数据源。
            let answer = entries.map {
                HondaNavSubscribeEntry(moduleID: $0.moduleID,
                                       support: $0.moduleID == HondaNavWire.tbtDataModuleID)
            }
            emit?(HondaNavWire.subscribeDoneID, HondaNavWire.subscribeDone(answer))
            log?(CWL("车机探测导航数据订阅，已应答支持 Turn-By-Turn"))
        case .subscribeStart(let entries):
            guard entries.contains(where: { $0.moduleID == HondaNavWire.tbtDataModuleID }) else { return }
            tbtStarted = true
            log?(CWL("车机已开始订阅导航 TBT，等待 CarPlay 引导数据"))
            refreshCard()
        case .subscribeStop:
            tbtStarted = false
            sendHideCard(stopModule: false)
        }
    }

    // MARK: - Route Guidance 整流

    private func apply(_ update: HondaRGI.Update) {
        if let supports = update.sourceSupportsRouteGuidance {
            sourceSupportsRG = supports
            if !supports {
                log?(CWL("导航源（{1}）不提供引导元数据，清除仪表卡片", [String(describing: update.sourceName ?? "?")]))
                clearRoute(reason: CWL("导航源不支持"))
                return
            }
        }
        if let road = update.currentRoad { currentRoad = road }
        if let name = update.destination { destination = name }
        if let eta = update.etaSeconds { etaSeconds = eta }
        if let distance = update.distanceToManeuver { distanceToManeuver = distance }
        if !update.maneuverOrder.isEmpty { order = update.maneuverOrder }

        if let state = update.routeState {
            switch state {
            case 0:
                // 真结束 vs 瞬态重置帧：同帧自带活跃证据则立即撤销，否则挂起宽限。
                if hasActivityEvidence(update) {
                    cancelZeroHold()
                    if !routeActive { beginRoute(); routeActive = true }
                    refreshCard()
                } else if routeActive {
                    scheduleZeroHold(afterReroute: rerouting)
                }
            case HondaRGI.RouteState.rerouting:
                cancelZeroHold()
                rerouting = true
                log?(CWL("CarPlay 导航重算路线，暂停仪表刷新"))
            case HondaRGI.RouteState.arrived:
                cancelZeroHold(); rerouting = false
                showArrivalCard()
            default: // 1 ROUTE_SET / 3 LOADING / 4 LOCATING / 6 PROCEED
                cancelZeroHold()
                rerouting = false
                if !routeActive { beginRoute(); routeActive = true }
                refreshCard()
            }
            return
        }
        // 增量帧（无 routeState）：携带活跃证据即撤销挂起的清除。
        if hasActivityEvidence(update) {
            cancelZeroHold()
            rerouting = false
            if !routeActive { beginRoute(); routeActive = true }
            refreshCard()
        }
    }

    private func apply(_ maneuver: HondaRGI.Maneuver) {
        guard let index = maneuver.index else { return }
        var slot = maneuvers[index] ?? Slot(maneuver: maneuver, totalDistance: nil)
        slot.maneuver = maneuver
        maneuvers[index] = slot
        trimCache()
        // 当前引导点更新，或尚未出过卡（等第一个引导点数据）时刷新。
        if index == currentManeuverIndex || currentManeuverIndex == nil { refreshCard() }
    }

    private func trimCache() {
        guard maneuvers.count > Constants.maneuverCacheLimit else { return }
        let keep = Set(order.prefix(Constants.maneuverCacheLimit))
        for stale in maneuvers.keys where !keep.contains(stale) && stale != currentManeuverIndex {
            maneuvers.removeValue(forKey: stale)
        }
    }

    /// luka 项目同款活跃证据列表：距离/计数/序号列表/路名/ETA 任一非零非空。
    private func hasActivityEvidence(_ update: HondaRGI.Update) -> Bool {
        (update.distanceToManeuver ?? 0) > 0 || (update.distanceRemaining ?? 0) > 0
            || (update.maneuverCount ?? 0) > 0 || !update.maneuverOrder.isEmpty
            || update.currentRoad?.isEmpty == false || update.destination?.isEmpty == false
            || update.etaSeconds != nil
    }

    private func scheduleZeroHold(afterReroute: Bool) {
        zeroToken += 1
        let token = zeroToken
        let grace = afterReroute ? Constants.zeroGraceAfterReroute : Constants.zeroGraceSeconds
        queue.asyncAfter(deadline: .now() + grace) { [weak self] in
            guard let self, token == self.zeroToken, self.routeActive else { return }
            self.clearRoute(reason: CWL("路线结束"))
        }
    }

    private func cancelZeroHold() { zeroToken += 1 }

    private func beginRoute() {
        arrivedCardShown = false
        currentManeuverIndex = nil
        log?(CWL("CarPlay 导航引导开始，等待转向数据"))
    }

    // MARK: - 卡片生成

    private func refreshCard() {
        guard sessionReady, tbtStarted, routeActive, !rerouting else { return }
        guard let index = order.first, var slot = maneuvers[index] else { return }
        let distance = max(0, distanceToManeuver ?? slot.maneuver.distanceBetween ?? 0)
        if slot.totalDistance == nil {
            // 距离格锁存：totalDistance 固定为该 maneuver 首次收到值，剩余米递减；换路口重置。
            slot.totalDistance = distance
            maneuvers[index] = slot
        }
        let total = max(0, slot.totalDistance ?? distance)
        let isNewManeuver = index != currentManeuverIndex
        if isNewManeuver {
            currentManeuverIndex = index
            arrivedCardShown = false
        }
        let appleType = slot.maneuver.type ?? 255
        let roadCandidates = [slot.maneuver.afterRoadName, slot.maneuver.maneuverDescription, currentRoad]
        let roadName = HondaClusterText.fit(roadCandidates.first(where: { !($0 ?? "").isEmpty }) ?? "")
        let card = HondaNavCard(
            action: (isNewManeuver || lastCard == nil) ? .show : .update,
            turnKindCode: HondaTurnKindMap.hondaCode(appleType: appleType),
            roadName: roadName,
            totalDistance: total,
            remainDistance: distance,
            etaSeconds: etaSeconds ?? 0)
        // 内容没变就不发（距离每秒都会刷新，重复发只会让车机忙）。
        if let last = lastCard, !isNewManeuver, last.turnKindCode == card.turnKindCode,
           last.roadName == card.roadName, last.totalDistance == card.totalDistance,
           last.remainDistance == card.remainDistance, last.etaSeconds == card.etaSeconds {
            return
        }
        announceIfNeeded()
        lastCard = card
        emit?(HondaNavWire.nextTurnInfoID, HondaNavWire.nextTurnInfo(card))
    }

    /// 模块 0→1 播报必须先于新路线第一张卡；播报间防抖（默认 1s，可回退 5s）。
    private func announceIfNeeded() {
        guard !moduleRunning else { return }
        let now = Date().timeIntervalSince1970
        if now - lastAnnounceAt < HondaNavSettings.announceDebounce {
            moduleRunning = true // 快速重算路线：跳过重复播报，续用运行态
            return
        }
        lastAnnounceAt = now
        emit?(HondaNavWire.moduleStatusID, HondaNavWire.moduleStatus(moduleID: HondaNavWire.naviModuleID, status: 0))
        emit?(HondaNavWire.moduleStatusID, HondaNavWire.moduleStatus(moduleID: HondaNavWire.naviModuleID, status: 1))
        moduleRunning = true
        log?(CWL("已向车机播报导航模块启动"))
    }

    private func showArrivalCard() {
        guard sessionReady, tbtStarted else { return }
        announceIfNeeded()
        let name = destination.isEmpty ? CWL("到达目的地") : destination
        let card = HondaNavCard(action: arrivedCardShown ? .update : .show,
                                turnKindCode: HondaTurnKind.destination.rawValue,
                                roadName: HondaClusterText.fit(name),
                                totalDistance: 0, remainDistance: 0, etaSeconds: etaSeconds ?? 0)
        arrivedCardShown = true
        lastCard = card
        emit?(HondaNavWire.nextTurnInfoID, HondaNavWire.nextTurnInfo(card))
        hideToken += 1
        let token = hideToken
        queue.asyncAfter(deadline: .now() + Constants.arrivalCardSeconds) { [weak self] in
            guard let self, token == self.hideToken, self.arrivedCardShown else { return }
            self.clearRoute(reason: CWL("已到达"))
        }
    }

    /// 停止/清除：先发 action=3 隐藏卡，再发模块 IDLE（官方约定的顺序）。
    private func sendHideCard(stopModule: Bool) {
        guard sessionReady else { lastCard = nil; return }
        if lastCard != nil {
            let hide = HondaNavCard(action: .hide,
                                    turnKindCode: lastCard?.turnKindCode ?? HondaTurnKind.front.rawValue,
                                    roadName: "", totalDistance: 0, remainDistance: 0, etaSeconds: 0)
            emit?(HondaNavWire.nextTurnInfoID, HondaNavWire.nextTurnInfo(hide))
        }
        lastCard = nil
        if stopModule, moduleRunning {
            moduleRunning = false
            emit?(HondaNavWire.moduleStatusID, HondaNavWire.moduleStatus(moduleID: HondaNavWire.naviModuleID, status: 0))
        }
    }

    private func clearRoute(reason: String) {
        cancelZeroHold()
        routeActive = false
        rerouting = false
        arrivedCardShown = false
        currentManeuverIndex = nil
        order = []
        maneuvers.removeAll()
        distanceToManeuver = nil
        etaSeconds = nil
        sendHideCard(stopModule: true)
        log?(CWL("导航引导结束（{1}），仪表卡片已清除", [String(describing: reason)]))
    }
}
