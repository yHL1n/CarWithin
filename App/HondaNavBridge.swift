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
    // —— 防抖令牌
    private var zeroToken = 0
    private var lastAnnounceAt = TimeInterval(0)
    // —— 诊断与看门狗
    private var lastRGIActivity: TimeInterval?
    private var sourceLogged = false
    private var notSubscribedLogged = false
    private var unmappedLogged = false
    private var staleTimer: DispatchSourceTimer?

    private struct Slot {
        var maneuver: HondaRGI.Maneuver
        var totalDistance: Int64?
    }

    private enum Constants {
        /// route_state=0 的普通宽限（毫秒）；重算路线后的 0 用长宽限。
        static let zeroGraceSeconds = 0.8
        static let zeroGraceAfterReroute = 30.0
        /// 引导数据停止更新多久视为路线结束（型格 0.7.1 同值）：导航 App 崩溃或被划掉后，
        /// 仪表不能永久挂着最后一个箭头。
        static let staleSeconds = 15.0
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

    // MARK: - Stale 看门狗（事件驱动不来的话，定时兜底清卡）

    private func startStaleWatch() {
        staleTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in self?.checkStale() }
        timer.resume()
        staleTimer = timer
    }

    private func stopStaleWatch() {
        staleTimer?.cancel()
        staleTimer = nil
    }

    private func checkStale() {
        guard routeActive, let last = lastRGIActivity else { return }
        if Date().timeIntervalSince1970 - last > Constants.staleSeconds {
            clearRoute(reason: CWL("导航数据停止更新"))
        }
    }

    // MARK: - CarLife 会话事件

    private func handle(_ event: CarLifeNavEvent) {
        switch event {
        case .sessionReady:
            sessionReady = true; tbtStarted = false; moduleRunning = false
            startStaleWatch()
        case .sessionEnded:
            sessionReady = false; tbtStarted = false; moduleRunning = false
            stopStaleWatch()
            routeActive = false; rerouting = false
            currentManeuverIndex = nil; order = []; maneuvers.removeAll()
            distanceToManeuver = nil; etaSeconds = nil; lastCard = nil
            lastRGIActivity = nil; sourceLogged = false; notSubscribedLogged = false; unmappedLogged = false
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
        lastRGIActivity = Date().timeIntervalSince1970
        if !sourceLogged, let name = update.sourceName, !name.isEmpty {
            sourceLogged = true
            log?(CWL("导航源：{1}，引导元数据支持={2}", [String(describing: name), String(describing: update.sourceSupportsRouteGuidance ?? true)]))
        }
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
                // 型格 0.7.1 同款：arrived 视为路线结束（终点卡已由 ARRIVE 机动提前渲染）。
                cancelZeroHold(); rerouting = false
                clearRoute(reason: CWL("已到达"))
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
        lastRGIActivity = Date().timeIntervalSince1970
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
        currentManeuverIndex = nil
        log?(CWL("CarPlay 导航引导开始，等待转向数据"))
    }

    // MARK: - 卡片生成

    private func refreshCard() {
        guard sessionReady, routeActive, !rerouting else { return }
        guard tbtStarted else {
            if !notSubscribedLogged {
                notSubscribedLogged = true
                log?(CWL("引导数据已就绪，车机尚未订阅 TBT（等待 0x18045 订阅开始）"))
            }
            return
        }
        guard let index = order.first, var slot = maneuvers[index] else { return }
        let distance = max(0, distanceToManeuver ?? slot.maneuver.distanceBetween ?? 0)
        if slot.totalDistance == nil {
            // 距离格锁存：totalDistance 固定为该 maneuver 首次收到值，剩余米递减；换路口重置。
            slot.totalDistance = distance
            maneuvers[index] = slot
        }
        let total = max(0, slot.totalDistance ?? distance)
        let isNewManeuver = index != currentManeuverIndex
        if isNewManeuver { currentManeuverIndex = index }
        let appleType = slot.maneuver.type ?? 255
        guard let kindCode = HondaTurnKindMap.hondaCode(appleType: appleType) else {
            if !unmappedLogged {
                unmappedLogged = true
                log?(CWL("机动类型 {1} 无安全映射，跳过卡片（错误的箭头不如没有箭头）", [String(describing: appleType)]))
            }
            return
        }
        let roadCandidates = [slot.maneuver.afterRoadName, slot.maneuver.maneuverDescription, currentRoad]
        let roadName = HondaClusterText.fit(roadCandidates.compactMap { $0 }.first(where: { !$0.isEmpty }) ?? "")
        let card = HondaNavCard(
            action: (isNewManeuver || lastCard == nil) ? .show : .update,
            turnKindCode: kindCode,
            roadName: roadName,
            totalDistance: total,
            remainDistance: distance,
            // 型格 0.7.1 实证安全值：iOS 只发布到终点的时间，不是到下一引导点的，宁可不发。
            etaSeconds: 0)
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
        currentManeuverIndex = nil
        order = []
        maneuvers.removeAll()
        distanceToManeuver = nil
        etaSeconds = nil
        sendHideCard(stopModule: true)
        log?(CWL("导航引导结束（{1}），仪表卡片已清除", [String(describing: reason)]))
    }
}
