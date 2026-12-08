// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ExternalAccessory

/// Wired CarLife transport over an MFi External Accessory session (iAP2 EAP).
///
/// The head unit exposes "com.baidu.CarLifeVehicleProtocol" on its USB port. One EA session
/// multiplexes all seven CarLife channels: every message is prefixed with an 8-byte outer
/// header (u32 big-endian channel, u32 big-endian total length) and large bodies are written
/// in 16 KiB chunks (Baidu CarLife integration guide §6.1.2.5; the same framing the
/// OpenXPlay-Stream USB mode speaks). Incoming bytes are demultiplexed by channel and handed
/// to CarLifeOutput, which parses each channel's inner frame headers there.
final class CarLifeWiredTransport: NSObject, StreamDelegate {
    static let protocolString = "com.baidu.CarLifeVehicleProtocol"
    /// Largest single write handed to the stream at once.
    private static let chunkBytes = 16 * 1024
    /// Above this write backlog the socket counts as stalled.
    static let maximumBacklogBytes = 4 * 1024 * 1024

    private let queue: DispatchQueue
    private var accessory: EAAccessory?
    private var session: EASession?
    private var inputStream: InputStream?
    private var outputStream: OutputStream?
    private var pumpRunLoop: RunLoop?
    private var pumpThread: Thread?
    private let stateLock = NSLock()
    private var writeBacklog = Data()
    private var readBuffer = Data()
    private var observers: [NSObjectProtocol] = []
    private(set) var open = false
    /// Total bytes queued for the accessory but not yet handed to the stream.
    private(set) var backlogBytes = 0

    var onFrame: ((Int, Data) -> Void)?
    var onOpen: (() -> Void)?
    var onClosed: ((String) -> Void)?
    var onLog: ((String) -> Void)?

    init(queue: DispatchQueue) {
        self.queue = queue
        super.init()
    }

    static func matchingAccessory() -> EAAccessory? {
        EAAccessoryManager.shared().connectedAccessories.first {
            $0.protocolStrings.contains(Self.protocolString)
        }
    }

    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            self.observeNotifications()
            self.attachOnQueue(reason: "start")
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            for token in self.observers { NotificationCenter.default.removeObserver(token) }
            self.observers.removeAll()
            self.teardownOnQueue(reason: CWL("CarPlay 已停止"))
        }
    }

    /// Queues one inner frame for delivery on `channel`; returns false when the transport is
    /// not open or the backlog exceeds the stall threshold (caller skips, e.g. video).
    func enqueue(channel: Int, frame: Data) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard open, backlogBytes < Self.maximumBacklogBytes else { return false }
        var packet = Data(count: 8)
        packet[0] = UInt8(truncatingIfNeeded: UInt32(channel) >> 24)
        packet[1] = UInt8(truncatingIfNeeded: UInt32(channel) >> 16)
        packet[2] = UInt8(truncatingIfNeeded: UInt32(channel) >> 8)
        packet[3] = UInt8(truncatingIfNeeded: UInt32(channel))
        let total = UInt32(frame.count)
        packet[4] = UInt8(truncatingIfNeeded: total >> 24)
        packet[5] = UInt8(truncatingIfNeeded: total >> 16)
        packet[6] = UInt8(truncatingIfNeeded: total >> 8)
        packet[7] = UInt8(truncatingIfNeeded: total)
        packet.append(frame)
        writeBacklog.append(packet)
        backlogBytes += packet.count
        if let thread = pumpThread {
            // hasSpaceAvailable is edge-triggered: after queueing, explicitly ask the pump to drain.
            perform(#selector(CarLifeWiredTransport.kickWrites), on: thread, with: nil, waitUntilDone: false, modes: [RunLoop.Mode.default.rawValue])
        }
        return true
    }

    @objc private func kickWrites() { drainWritesOnPump() }

    private func observeNotifications() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .EAAccessoryDidConnect, object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.queue.async { self.attachOnQueue(reason: CWL("USB 已连接")) }
        })
        observers.append(center.addObserver(forName: .EAAccessoryDidDisconnect, object: nil, queue: nil) { [weak self] note in
            guard let self, let accessory = note.object as? EAAccessory, accessory.connectionID == self.accessory?.connectionID else { return }
            self.queue.async { self.teardownOnQueue(reason: CWL("USB 车机已断开")) }
        })
    }

    private func attachOnQueue(reason: String) {
        guard session == nil, pumpThread == nil else { return }
        guard let accessory = Self.matchingAccessory() else {
            onLog?(CWL("有线 CarLife：未发现支持 {1} 的 USB 车机（{2}）", [String(describing: Self.protocolString), String(describing: reason)]))
            return
        }
        onLog?(CWL("有线 CarLife：USB 已连接，等待车机握手（{1}）", [String(describing: accessory.name)]))
        guard let streamSession = EASession(accessory: accessory, forProtocol: Self.protocolString),
              let input = streamSession.inputStream, let output = streamSession.outputStream else {
            onLog?(CWL("有线 CarLife：无法打开 {1} 会话", [String(describing: Self.protocolString)]))
            return
        }
        self.accessory = accessory
        session = streamSession
        inputStream = input
        outputStream = output
        input.delegate = self
        output.delegate = self
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            guard let self else { return }
            let runLoop = RunLoop.current
            runLoop.add(Port(), forMode: .default)
            self.stateLock.lock()
            self.pumpRunLoop = runLoop
            self.stateLock.unlock()
            ready.signal()
            while !self.isStopped {
                runLoop.run(mode: .default, before: Date().addingTimeInterval(0.5))
            }
        }
        thread.name = "CarLife EAP"
        pumpThread = thread
        thread.start()
        ready.wait()
        perform(#selector(CarLifeWiredTransport.scheduleStreams), on: thread, with: nil, waitUntilDone: false, modes: [RunLoop.Mode.default.rawValue])
    }

    private var isStopped: Bool { Thread.current.isCancelled }

    @objc private func scheduleStreams() {
        guard let input = inputStream, let output = outputStream, let runLoop = pumpRunLoop else { return }
        for stream in [input as Stream, output as Stream] {
            stream.schedule(in: runLoop, forMode: .default)
            stream.open()
        }
        open = true
        onLog?(CWL("有线 CarLife：iAP2 外设通道（EAP）已打开"))
        queue.async { [weak self] in self?.onOpen?() }
    }

    func stream(_ stream: Stream, handle eventCode: Stream.Event) {
        switch eventCode {
        case .hasBytesAvailable:
            guard stream === inputStream else { return }
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while inputStream?.hasBytesAvailable == true {
                let read = inputStream!.read(&buffer, maxLength: buffer.count)
                guard read > 0 else { break }
                stateLock.lock()
                readBuffer.append(contentsOf: buffer[0..<read])
                let frames = drainReadBufferLocked()
                stateLock.unlock()
                for (channel, payload) in frames {
                    queue.async { [weak self] in self?.onFrame?(channel, payload) }
                }
            }
        case .hasSpaceAvailable:
            if stream === outputStream { drainWritesOnPump() }
        case .errorOccurred, .endEncountered:
            if stream === inputStream || stream === outputStream {
                queue.async { [weak self] in self?.teardownOnQueue(reason: CWL("有线 CarLife：USB 流已结束")) }
            }
        default:
            break
        }
    }

    /// Parses complete outer frames out of `readBuffer`. Called with stateLock held; runs on
    /// the pump thread, so the parsed payloads are handed to the caller for queue hops.
    private func drainReadBufferLocked() -> [(Int, Data)] {
        var frames: [(Int, Data)] = []
        while readBuffer.count >= 8 {
            let channel = Int(readBuffer[readBuffer.startIndex]) << 24 | Int(readBuffer[readBuffer.startIndex + 1]) << 16
                | Int(readBuffer[readBuffer.startIndex + 2]) << 8 | Int(readBuffer[readBuffer.startIndex + 3])
            let total = Int(readBuffer[readBuffer.startIndex + 4]) << 24 | Int(readBuffer[readBuffer.startIndex + 5]) << 16
                | Int(readBuffer[readBuffer.startIndex + 6]) << 8 | Int(readBuffer[readBuffer.startIndex + 7])
            guard (1...7).contains(channel), total >= 8, total <= 8 * 1024 * 1024 else {
                onLog?(CWL("有线 CarLife：外层帧头无效（通道 {1}，长度 {2}）", [String(describing: channel), String(describing: total)]))
                readBuffer.removeAll()
                return frames
            }
            guard readBuffer.count >= 8 + total else { return frames }
            let payload = Data(readBuffer[(readBuffer.startIndex + 8)..<(readBuffer.startIndex + 8 + total)])
            readBuffer.removeFirst(8 + total)
            frames.append((channel, payload))
            if frames.count >= 32 { return frames }
        }
        return frames
    }

    /// Drains queued writes onto the output stream. Runs on the pump thread.
    private func drainWritesOnPump() {
        guard let output = outputStream else { return }
        stateLock.lock()
        defer { stateLock.unlock() }
        while !writeBacklog.isEmpty && output.hasSpaceAvailable {
            let count = min(Self.chunkBytes, writeBacklog.count)
            let chunk = writeBacklog[writeBacklog.startIndex..<(writeBacklog.startIndex + count)]
            let written = chunk.withContiguousStorageIfAvailable { pointer -> Int in
                guard let base = pointer.baseAddress else { return 0 }
                return output.write(base, maxLength: count)
            } ?? 0
            guard written > 0 else { return }
            writeBacklog.removeFirst(written)
            backlogBytes = max(0, backlogBytes - written)
        }
    }

    private func teardownOnQueue(reason: String) {
        guard session != nil || pumpThread != nil else { return }
        perform(#selector(CarLifeWiredTransport.teardownStreams), on: pumpThread ?? Thread.current, with: nil, waitUntilDone: false, modes: [RunLoop.Mode.default.rawValue])
        onClosed?(reason)
        if let accessory { onLog?(CWL("USB 车机已断开：{1}", [String(describing: accessory.name)])) }
        stateLock.lock()
        writeBacklog.removeAll(); backlogBytes = 0; readBuffer.removeAll(); open = false
        stateLock.unlock()
        accessory = nil; session = nil; inputStream = nil; outputStream = nil
        let thread = pumpThread
        pumpRunLoop = nil
        pumpThread = nil
        // Let the pending perform land before cancelling the run loop.
        queue.asyncAfter(deadline: .now() + 0.3) { thread?.cancel() }
    }

    @objc private func teardownStreams() {
        for stream in [inputStream as Stream?, outputStream as Stream?].compactMap({ $0 }) {
            stream.delegate = nil
            stream.close()
            stream.remove(from: .current, forMode: .default)
        }
    }
}
