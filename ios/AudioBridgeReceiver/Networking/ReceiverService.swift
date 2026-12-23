import Foundation
import Network

protocol ReceiverServiceDelegate: AnyObject {
    func receiverServiceDidChangeState(_ state: ReceiverConnectionState)
    func receiverServiceDidUpdateMetrics(_ metrics: ReceiverMetrics)
    func receiverServiceDidChangeRoute(_ routeName: String)
    func receiverServiceDidLog(_ message: String)
}

final class ReceiverService {
    weak var delegate: ReceiverServiceDelegate?

    private let networkQueue = DispatchQueue(label: "com.audiobridge.network", qos: .userInitiated)
    private let audioSession = AudioSessionController()
    private var playbackEngine: PCMPlaybackEngine?
    private var connection: NWConnection?
    private var heartbeatTimer: DispatchSourceTimer?
    private var metricsTimer: DispatchSourceTimer?
    private var jitterBuffer = JitterBuffer(targetDepth: BufferPreset.balanced.targetPacketCount)
    private var pendingPlaybackData = Data()
    private var configuration: ReceiverConfiguration?
    private var bufferPreset = BufferPreset.balanced
    private var isInterrupted = false
    private var metrics = ReceiverMetrics.zero
    private var packetsInCurrentSecond = 0
    private var lastPacketArrival: TimeInterval?
    private var lastValidPacketAt: TimeInterval = 0
    private var calculatedJitter: Double = 0
    private var hasAcknowledgement = false
    private var hasPlayedAudio = false
    private var helloAttempts = 0

    init() {
        audioSession.onRouteChanged = { [weak self] routeName in
            self?.notifyRoute(routeName)
        }
        audioSession.onInterruptionChanged = { [weak self] type in
            self?.networkQueue.async {
                guard let self, self.hasAcknowledgement else { return }
                self.isInterrupted = type == .began
                if self.isInterrupted {
                    self.resetPlaybackQueue()
                    self.notifyState(.waitingForAudio)
                } else {
                    self.rebuildPlaybackEngine(reason: "Audio interruption ended; playback recovered automatically.")
                }
            }
        }
        audioSession.onMediaServicesReset = { [weak self] in
            self?.networkQueue.async {
                self?.rebuildPlaybackEngine(reason: "iOS audio services restarted; playback recovered automatically.")
            }
        }
    }

    func connect(configuration: ReceiverConfiguration) {
        networkQueue.async { [weak self] in
            guard let self else { return }
            self.disconnectInternal(notify: false)
            self.configuration = configuration
            self.bufferPreset = configuration.bufferPreset
            self.jitterBuffer = JitterBuffer(targetDepth: configuration.bufferPreset.targetPacketCount)
            self.metrics = .zero
            self.pendingPlaybackData.removeAll(keepingCapacity: true)
            self.hasAcknowledgement = false
            self.hasPlayedAudio = false
            self.helloAttempts = 0
            self.notifyState(.connecting)

            guard let port = NWEndpoint.Port(rawValue: configuration.port) else {
                self.notifyState(.failed("The Windows port number is invalid."))
                return
            }

            let parameters = NWParameters.udp
            parameters.requiredLocalEndpoint = .hostPort(
                host: "0.0.0.0",
                port: NWEndpoint.Port(rawValue: AudioBridgeProtocol.receiverPort)!
            )
            parameters.allowLocalEndpointReuse = true
            let connection = NWConnection(
                host: NWEndpoint.Host(configuration.host),
                port: port,
                using: parameters
            )
            self.connection = connection
            connection.stateUpdateHandler = { [weak self, weak connection] state in
                guard let self, let connection, self.connection === connection else { return }
                self.handleConnectionState(state)
            }
            connection.start(queue: self.networkQueue)
        }
    }

    func updateBufferPreset(_ preset: BufferPreset) {
        networkQueue.async { [weak self] in
            guard let self, self.bufferPreset != preset else { return }
            self.bufferPreset = preset
            self.jitterBuffer.setTargetDepth(preset.targetPacketCount)
            self.resetPlaybackQueue()
            if self.hasAcknowledgement { self.notifyState(.waitingForAudio) }
        }
    }

    func disconnect() {
        networkQueue.async { [weak self] in
            self?.disconnectInternal(notify: true)
        }
    }

    private func handleConnectionState(_ state: NWConnection.State) {
        switch state {
        case .ready:
            log("UDP connection is ready.")
            sendHello()
            if heartbeatTimer == nil, let connection {
                receiveNextMessage(on: connection)
                startTimers()
            }
        case .waiting(let error):
            log("Network is waiting: \(error.localizedDescription)")
            notifyState(.reconnecting)
        case .failed(let error):
            fail("Could not reach the Windows sender: \(error.localizedDescription)")
        case .cancelled:
            break
        default:
            break
        }
    }

    private func sendHello() {
        guard let configuration else { return }
        helloAttempts += 1
        let data = PacketCodec.encodeHello(
            pairingCode: configuration.pairingCode,
            preset: bufferPreset
        )
        send(data)
        log("Pairing request sent to \(configuration.host):\(configuration.port).")
    }

    private func send(_ data: Data) {
        connection?.send(content: data, completion: .contentProcessed { [weak self] error in
            if let error {
                self?.networkQueue.async {
                    self?.log("Send failed: \(error.localizedDescription)")
                }
            }
        })
    }

    private func receiveNextMessage(on connection: NWConnection) {
        connection.receiveMessage { [weak self, weak connection] data, _, _, error in
            guard let self, let connection, self.connection === connection else { return }
            if let error {
                self.fail("AudioBridge lost its connection: \(error.localizedDescription)")
                return
            }
            if let data {
                self.handleIncoming(data)
            }
            if self.connection === connection {
                self.receiveNextMessage(on: connection)
            }
        }
    }

    private func handleIncoming(_ data: Data) {
        do {
            let packet = try PacketCodec.decode(data)
            switch packet.type {
            case .helloAcknowledgement where packet.payload.isEmpty:
                lastValidPacketAt = ProcessInfo.processInfo.systemUptime
                handleAcknowledgement()
            case .audio where hasAcknowledgement:
                lastValidPacketAt = ProcessInfo.processInfo.systemUptime
                handleAudio(packet)
            case .pong where hasAcknowledgement && packet.payload.isEmpty:
                lastValidPacketAt = ProcessInfo.processInfo.systemUptime
            case .stop where hasAcknowledgement && packet.payload.isEmpty:
                fail("The Windows sender disconnected. Enter its current pairing code to reconnect.", sendStop: false)
            default:
                break
            }
        } catch {
            return
        }
    }

    private func handleAcknowledgement() {
        guard !hasAcknowledgement else { return }
        hasAcknowledgement = true
        do {
            try startPlaybackEngine()
            notifyState(.waitingForAudio)
            log("Pairing accepted. Audio output is ready.")
        } catch {
            fail("The iPhone audio engine could not start: \(error.localizedDescription)")
        }
    }

    private func handleAudio(_ packet: AudioBridgePacket) {
        guard !isInterrupted else { return }

        let now = ProcessInfo.processInfo.systemUptime
        if let lastPacketArrival {
            let interval = now - lastPacketArrival
            if interval > 0.3 {
                resetPlaybackQueue()
            } else {
                let deviation = abs(interval * 1_000 - Double(AudioBridgeProtocol.frameMilliseconds))
                calculatedJitter += (deviation - calculatedJitter) / 16
            }
        }
        lastPacketArrival = now

        let inserted = jitterBuffer.push(
            BufferedAudioPacket(
                sequence: packet.sequence,
                timestamp: packet.timestamp,
                payload: packet.payload
            )
        )
        guard inserted else { return }

        metrics.packetsReceived += 1
        packetsInCurrentSecond += 1
        drainJitterBuffer()
    }

    private func drainJitterBuffer() {
        let chunkBytes = AudioBridgeProtocol.audioPayloadSize * bufferPreset.playbackChunkPackets
        while let packet = jitterBuffer.popReady() {
            pendingPlaybackData.append(packet.payload)
            while pendingPlaybackData.count >= chunkBytes {
                playbackEngine?.enqueue(pcm16LittleEndian: Data(pendingPlaybackData.prefix(chunkBytes)))
                pendingPlaybackData.removeAll(keepingCapacity: true)
                if !hasPlayedAudio {
                    hasPlayedAudio = true
                    notifyState(.playing)
                }
            }
        }
    }

    private func startTimers() {
        heartbeatTimer?.cancel()
        let heartbeat = DispatchSource.makeTimerSource(queue: networkQueue)
        heartbeat.schedule(deadline: .now() + 2, repeating: 2)
        heartbeat.setEventHandler { [weak self] in
            guard let self else { return }
            let now = ProcessInfo.processInfo.systemUptime
            self.send(PacketCodec.encode(type: .ping, timestamp: UInt64(now * 1_000)))
            if !self.hasAcknowledgement {
                if self.helloAttempts >= 3 {
                    self.fail("Windows did not accept the connection. Check the address, pairing code, and firewall.")
                } else {
                    self.sendHello()
                }
            } else if now - self.lastValidPacketAt > 6 {
                self.hasAcknowledgement = false
                self.helloAttempts = 0
                self.resetPlaybackQueue()
                self.notifyState(.reconnecting)
                self.sendHello()
            }
        }
        heartbeat.resume()
        heartbeatTimer = heartbeat

        metricsTimer?.cancel()
        let metricTimer = DispatchSource.makeTimerSource(queue: networkQueue)
        metricTimer.schedule(deadline: .now() + 1, repeating: 1)
        metricTimer.setEventHandler { [weak self] in
            self?.publishMetrics()
        }
        metricTimer.resume()
        metricsTimer = metricTimer
    }

    private func publishMetrics() {
        let packetsThisSecond = packetsInCurrentSecond
        let chunkMilliseconds = AudioBridgeProtocol.frameMilliseconds * bufferPreset.playbackChunkPackets
        let recoveryThreshold = (bufferPreset.targetMilliseconds + 150) / chunkMilliseconds
        if packetsThisSecond > 0,
           hasPlayedAudio,
           !isInterrupted,
           playbackEngine?.needsRecovery(maxScheduledBuffers: recoveryThreshold) == true {
            rebuildPlaybackEngine(reason: "Playback stalled; AudioBridge recovered automatically.")
        }

        let snapshot = jitterBuffer.snapshot()
        metrics.packetsPerSecond = packetsThisSecond
        metrics.packetsDropped = snapshot.droppedPackets
        metrics.packetsReordered = snapshot.reorderedPackets
        metrics.bufferDepth = snapshot.depth
        metrics.jitterMilliseconds = calculatedJitter
        metrics.estimatedLatencyMilliseconds = bufferPreset.targetMilliseconds
            + audioSession.outputLatencyMilliseconds + chunkMilliseconds
        packetsInCurrentSecond = 0

        let metrics = metrics
        DispatchQueue.main.async { [weak self] in
            self?.delegate?.receiverServiceDidUpdateMetrics(metrics)
        }
    }

    private func startPlaybackEngine() throws {
        guard playbackEngine == nil else { return }
        let engine = try PCMPlaybackEngine(audioSession: audioSession)
        engine.onConfigurationChanged = { [weak self, weak engine] in
            self?.networkQueue.async {
                guard let self, let engine, self.playbackEngine === engine else { return }
                self.rebuildPlaybackEngine(reason: "Playback recovered after an audio route change.")
            }
        }
        try engine.start()
        playbackEngine = engine
        notifyRoute(audioSession.currentRouteName)
    }

    private func rebuildPlaybackEngine(reason: String) {
        guard hasAcknowledgement, !isInterrupted, playbackEngine != nil else { return }

        playbackEngine?.stop()
        playbackEngine = nil
        resetPlaybackQueue()

        do {
            try startPlaybackEngine()
            notifyState(.waitingForAudio)
            log(reason)
        } catch {
            fail("The iPhone audio engine could not recover: \(error.localizedDescription)")
        }
    }

    private func resetPlaybackQueue() {
        playbackEngine?.flush()
        jitterBuffer.reset(keepingMetrics: true)
        pendingPlaybackData.removeAll(keepingCapacity: true)
        lastPacketArrival = nil
        hasPlayedAudio = false
    }

    private func disconnectInternal(notify: Bool, sendStop: Bool = true) {
        if let connection {
            connection.stateUpdateHandler = nil
            if hasAcknowledgement && sendStop {
                connection.send(content: PacketCodec.encode(type: .stop), completion: .contentProcessed { _ in
                    connection.cancel()
                })
                networkQueue.asyncAfter(deadline: .now() + .milliseconds(500)) { connection.cancel() }
            } else {
                connection.cancel()
            }
        }
        connection = nil
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        metricsTimer?.cancel()
        metricsTimer = nil
        playbackEngine?.stop()
        playbackEngine = nil
        jitterBuffer.reset()
        pendingPlaybackData.removeAll(keepingCapacity: false)
        configuration = nil
        hasAcknowledgement = false
        hasPlayedAudio = false
        isInterrupted = false
        helloAttempts = 0
        lastPacketArrival = nil
        lastValidPacketAt = 0
        calculatedJitter = 0
        metrics = .zero
        packetsInCurrentSecond = 0
        if notify {
            notifyState(.idle)
            publishZeroMetrics()
            log("Disconnected.")
        }
    }

    private func fail(_ message: String, sendStop: Bool = true) {
        log(message)
        disconnectInternal(notify: false, sendStop: sendStop)
        publishZeroMetrics()
        notifyState(.failed(message))
    }

    private func notifyState(_ state: ReceiverConnectionState) {
        DispatchQueue.main.async { [weak self] in
            self?.delegate?.receiverServiceDidChangeState(state)
        }
    }

    private func notifyRoute(_ routeName: String) {
        DispatchQueue.main.async { [weak self] in
            self?.delegate?.receiverServiceDidChangeRoute(routeName)
        }
    }

    private func publishZeroMetrics() {
        DispatchQueue.main.async { [weak self] in
            self?.delegate?.receiverServiceDidUpdateMetrics(.zero)
        }
    }

    private func log(_ message: String) {
        DispatchQueue.main.async { [weak self] in
            self?.delegate?.receiverServiceDidLog(message)
        }
    }
}
