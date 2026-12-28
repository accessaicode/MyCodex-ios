import Foundation

enum ConnectionState: Sendable, Equatable {
    case disconnected, authenticating, handshaking, ready, failed(TransportError)
}

actor ConnectionSession: RemoteGateway {
    private struct Pending {
        let token: UUID
        let continuation: CheckedContinuation<RemoteEvent, any Error>
        let timeout: Task<Void, Never>
        let started: ContinuousClock.Instant
    }
    private let ticket: @Sendable (TrustedBinding) async throws -> RelayTicket
    private let openSocket: @Sendable (RelayTicket) throws -> any RelaySocket
    private let now: @Sendable () -> Int64
    private let heartbeatInterval: Duration
    private let heartbeatTimeout: Duration
    private let transportTimeout: Duration
    private let handshakeLimit: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private var generation: UInt64 = 0
    private var selected: BindingID?
    private var connectionState: ConnectionState = .disconnected
    private var socket: (any RelaySocket)?
    private var secure: SecureSession?
    private var connectionTask: Task<Void, any Error>?
    private var receiveTask: Task<Void, Never>?
    private var sendTask: Task<Void, Never>?
    private var handshakeTimeout: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var activeWriteID: UUID?
    private var activePingID: UUID?
    private var pending: [String: Pending] = [:]
    /// The failure that ended an attempt; a deadline cancels the attempt, which must still report it.
    private var lastFailure: (stamp: UInt64, error: TransportError)?
    private var outgoing: [RemoteCommand] = []
    private var eventObservers: [UUID: AsyncStream<RemoteEvent>.Continuation] = [:]
    private var stateObservers: [UUID: AsyncStream<ConnectionState>.Continuation] = [:]

    /// `ticket` asks Cloud to open the target and returns a fresh single-use ticket. A computer may
    /// need a minute to start MyCodex or a closed target first, so ticket and socket share an 80-second limit.
    init(ticket: @escaping @Sendable (TrustedBinding) async throws -> RelayTicket,
         openSocket: @escaping @Sendable (RelayTicket) throws -> any RelaySocket = { try RelayWebSocket.open($0) },
         now: @escaping @Sendable () -> Int64 = { SecureProtocol.milliseconds() },
         heartbeatInterval: Duration = .seconds(30), heartbeatTimeout: Duration = .seconds(10),
         transportTimeout: Duration = .seconds(80), handshakeTimeout: Duration = .seconds(8),
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.ticket = ticket; self.openSocket = openSocket; self.now = now
        self.heartbeatInterval = max(.milliseconds(1), heartbeatInterval)
        self.heartbeatTimeout = max(.milliseconds(1), heartbeatTimeout)
        self.transportTimeout = max(.milliseconds(1), transportTimeout)
        self.handshakeLimit = max(.milliseconds(1), handshakeTimeout)
        self.sleep = sleep
    }

    func state() -> ConnectionState { connectionState }
    func states() -> AsyncStream<ConnectionState> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(8)) { continuation in
            stateObservers[id] = continuation
            continuation.yield(connectionState)
            continuation.onTermination = { [weak self] _ in Task { await self?.removeStateObserver(id) } }
        }
    }
    func events() -> AsyncStream<RemoteEvent> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingOldest(64)) { continuation in
            eventObservers[id] = continuation
            continuation.onTermination = { [weak self] _ in Task { await self?.removeEventObserver(id) } }
        }
    }
    private func removeStateObserver(_ id: UUID) { stateObservers.removeValue(forKey: id) }
    private func removeEventObserver(_ id: UUID) { eventObservers.removeValue(forKey: id) }
    private func publish(_ value: ConnectionState) {
        connectionState = value
        for observer in stateObservers.values { observer.yield(value) }
        Task {
            switch value {
            case .authenticating: await Diagnostics.shared.record(stage: .connection, outcome: .started)
            case .ready: await Diagnostics.shared.record(stage: .connection, outcome: .succeeded)
            case .failed(let error): await Diagnostics.shared.record(stage: .connection, outcome: .failed, code: DiagnosticCode.classify(error))
            case .disconnected: await Diagnostics.shared.record(stage: .connection, outcome: .cancelled)
            case .handshaking: break
            }
        }
    }

    func connect(binding: TrustedBinding, identity: DeviceIdentity) async throws {
        if selected == binding.id, connectionState == .ready { return }
        if selected == binding.id, let connectionTask { return try await connectionTask.value }
        if let selected, selected != binding.id { finishEventObservers() }
        let oldSocket = invalidate(error: .disconnected)
        let stamp = generation
        selected = binding.id
        publish(.authenticating)
        let task = Task { [weak self] in
            if let oldSocket { await oldSocket.close() }
            guard let self else { throw TransportError.cancelled }
            try await self.establish(binding: binding, identity: identity, stamp: stamp)
        }
        connectionTask = task
        do {
            try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: {
                task.cancel()
                Task { await self.fail(.cancelled, stamp: stamp) }
            })
            if generation == stamp { connectionTask = nil }
        } catch {
            if let last = lastFailure, last.stamp == stamp { throw last.error }
            let failure = Self.classify(error)
            await fail(failure, stamp: stamp)
            throw failure
        }
    }

    private func establish(binding: TrustedBinding, identity: DeviceIdentity, stamp: UInt64) async throws {
        try check(stamp)
        let keys = try await identity.publicKeys()
        try check(stamp)
        guard keys.keyVersion == binding.deviceKeyVersion, keys.signingKey == binding.deviceSigningPublicKey,
              keys.agreementKey == binding.deviceAgreementPublicKey else { throw TransportError.trustFailure }
        let route = WireRoute(tenantId: binding.tenantId, hostId: binding.hostId, deviceId: binding.deviceId)
        let deadline = Task { [weak self, sleep, transportTimeout] in
            do { try await sleep(transportTimeout); await self?.transportDidTimeout(stamp: stamp) } catch { }
        }
        defer { deadline.cancel() }
        let issued: RelayTicket
        do { issued = try await ticket(binding) }
        catch let error as CloudError { throw error.isNetwork ? TransportError.network : TransportError.cloud(error.status, error.code) }
        try check(stamp)
        let started = try await SecureSession.begin(route: route, hostSigningPublicKey: binding.hostSigningPublicKey,
            hostAgreementPublicKey: binding.hostAgreementPublicKey, hostKeyVersion: binding.hostKeyVersion,
            deviceKeyVersion: binding.deviceKeyVersion, bindingVersion: binding.bindingVersion, now: now(),
            sign: { [identity] in try await identity.sign($0) })
        try check(stamp)
        let activeSocket = try openSocket(issued)
        socket = activeSocket
        secure = started.session
        publish(.handshaking)
        // Opening the socket (TCP, TLS, upgrade) still counts against the transport deadline; the
        // 8-second handshake limit starts once the hello has been written, as on Android.
        try await activeSocket.send(String(decoding: started.hello, as: UTF8.self))
        try check(stamp)
        deadline.cancel()
        handshakeTimeout = Task { [weak self, sleep, handshakeLimit] in
            do { try await sleep(handshakeLimit); await self?.handshakeDidTimeout(stamp: stamp) } catch { }
        }
        while connectionState == .handshaking {
            let text = try await activeSocket.receive()
            try check(stamp)
            guard var channel = secure else { throw TransportError.handshakeFailed }
            let outcome = try channel.receive(Data(text.utf8))
            secure = channel
            switch outcome {
            case .send(let data):
                try await activeSocket.send(String(decoding: data, as: UTF8.self))
                try check(stamp)
            case .established:
                handshakeTimeout?.cancel(); handshakeTimeout = nil
                publish(.ready)
            case .payload: throw TransportError.handshakeFailed
            }
        }
        try check(stamp)
        receiveTask = Task { [weak self] in await self?.receiveLoop(socket: activeSocket, stamp: stamp) }
        heartbeatTask = Task { [weak self] in await self?.heartbeatLoop(socket: activeSocket, stamp: stamp) }
    }

    func disconnect() async {
        let oldSocket = invalidate(error: .disconnected)
        finishEventObservers()
        publish(.disconnected)
        if let oldSocket { await oldSocket.close() }
    }

    private func finishEventObservers() {
        for observer in eventObservers.values { observer.finish() }
        eventObservers.removeAll()
    }

    private func check(_ stamp: UInt64) throws {
        guard generation == stamp, !Task.isCancelled else { throw TransportError.cancelled }
    }

    private func invalidate(error: TransportError) -> (any RelaySocket)? {
        generation &+= 1
        connectionTask?.cancel(); connectionTask = nil
        receiveTask?.cancel(); receiveTask = nil
        sendTask?.cancel(); sendTask = nil
        handshakeTimeout?.cancel(); handshakeTimeout = nil
        heartbeatTask?.cancel(); heartbeatTask = nil
        activeWriteID = nil; activePingID = nil
        for item in pending.values { item.timeout.cancel(); item.continuation.resume(throwing: error) }
        pending.removeAll(); outgoing.removeAll()
        secure?.close(); secure = nil
        let oldSocket = socket
        socket = nil; selected = nil
        return oldSocket
    }

    private func fail(_ error: TransportError, stamp: UInt64) async {
        guard generation == stamp else { return }
        lastFailure = (stamp, error)
        let oldSocket = invalidate(error: error)
        publish(.failed(error))
        if let oldSocket { await oldSocket.close() }
    }

    private func handshakeDidTimeout(stamp: UInt64) async {
        guard !Task.isCancelled, generation == stamp, connectionState == .handshaking else { return }
        await fail(.timeout, stamp: stamp)
    }

    private func transportDidTimeout(stamp: UInt64) async {
        guard !Task.isCancelled, generation == stamp, handshakeTimeout == nil,
              connectionState == .authenticating || connectionState == .handshaking else { return }
        await fail(.timeout, stamp: stamp)
    }

    private func sendDidTimeout(_ token: UUID, stamp: UInt64) async {
        guard !Task.isCancelled, generation == stamp, activeWriteID == token else { return }
        await fail(.timeout, stamp: stamp)
    }

    private func pingDidTimeout(_ token: UUID, stamp: UInt64) async {
        guard !Task.isCancelled, generation == stamp, activePingID == token else { return }
        await fail(.timeout, stamp: stamp)
    }

    func request(_ command: RemoteCommand) async throws -> RemoteEvent {
        let event = try await exchange(command)
        if let code = event.errorCode { throw TransportError.remote(code) }
        return event
    }

    func exchange(_ command: RemoteCommand) async throws -> RemoteEvent {
        guard connectionState == .ready, secure != nil else { throw TransportError.disconnected }
        guard pending.count < 64 else { throw TransportError.queueFull }
        guard pending[command.requestID] == nil, command.timeout.isFinite, command.timeout > 0, command.timeout <= 300 else { throw TransportError.invalidResponse }
        let stamp = generation
        let token = UUID()
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let timeout = Task { [weak self, sleep] in
                    do {
                        try await sleep(.seconds(command.timeout))
                        await self?.finish(command.requestID, token: token, stamp: stamp, error: .timeout)
                    } catch { }
                }
                pending[command.requestID] = Pending(token: token, continuation: continuation, timeout: timeout, started: ContinuousClock.now)
                outgoing.append(command)
                if sendTask == nil { sendTask = Task { [weak self] in await self?.drain(stamp: stamp) } }
            }
        }, onCancel: { Task { await self.finish(command.requestID, token: token, stamp: stamp, error: .cancelled) } })
    }

    private func finish(_ requestID: String, token: UUID, stamp: UInt64, error: TransportError) {
        guard generation == stamp, let item = pending[requestID], item.token == token else { return }
        pending.removeValue(forKey: requestID)
        outgoing.removeAll { $0.requestID == requestID }
        item.timeout.cancel(); item.continuation.resume(throwing: error)
        recordRequest(item, error: error)
    }

    private func drain(stamp: UInt64) async {
        defer { if generation == stamp { sendTask = nil } }
        while generation == stamp, !outgoing.isEmpty {
            let command = outgoing.removeFirst()
            guard pending[command.requestID] != nil else { continue }
            do {
                guard var channel = secure, let socket, let selected else { throw TransportError.disconnected }
                let frame = try channel.seal(command.encoded(deviceID: selected.deviceId), now: now())
                secure = channel
                // A timed-out RPC is removed from pending, but an unfinished socket write
                // would otherwise keep this serial drain occupied forever.
                let writeID = UUID()
                activeWriteID = writeID
                let sendDeadline = Task { [weak self, sleep] in
                    do {
                        try await sleep(.seconds(min(command.timeout, 10)))
                        await self?.sendDidTimeout(writeID, stamp: stamp)
                    } catch { }
                }
                defer {
                    sendDeadline.cancel()
                    if activeWriteID == writeID { activeWriteID = nil }
                }
                try await socket.send(String(decoding: frame, as: UTF8.self))
                try check(stamp)
            } catch { await fail(Self.classify(error), stamp: stamp); return }
        }
    }

    private func receiveLoop(socket: any RelaySocket, stamp: UInt64) async {
        do {
            while generation == stamp {
                let text = try await socket.receive()
                try check(stamp)
                guard var channel = secure else { throw TransportError.disconnected }
                let outcome = try channel.receive(Data(text.utf8))
                secure = channel
                guard case .payload(let kind, let data) = outcome else { throw TransportError.invalidResponse }
                let response = kind == "rpc.response"
                let event = try RemoteEvent.decode(data, response: response)
                if response, let id = event.requestId, let item = pending.removeValue(forKey: id) {
                    item.timeout.cancel()
                    item.continuation.resume(returning: event)
                    recordRequest(item, error: event.errorCode.map { TransportError.remote($0) })
                } else if !response {
                    for observer in eventObservers.values {
                        if case .dropped = observer.yield(event) { throw TransportError.queueFull }
                    }
                }
            }
        } catch { await fail(Self.classify(error), stamp: stamp) }
    }

    private func heartbeatLoop(socket: any RelaySocket, stamp: UInt64) async {
        do {
            while generation == stamp {
                try await sleep(heartbeatInterval)
                try check(stamp)
                let pingID = UUID()
                activePingID = pingID
                let deadline = Task { [weak self, heartbeatTimeout, sleep] in
                    do {
                        try await sleep(heartbeatTimeout)
                        await self?.pingDidTimeout(pingID, stamp: stamp)
                    } catch { }
                }
                defer {
                    deadline.cancel()
                    if activePingID == pingID { activePingID = nil }
                }
                try await socket.ping()
                try check(stamp)
            }
        } catch { await fail(Self.classify(error), stamp: stamp) }
    }

    private func recordRequest(_ item: Pending, error: TransportError?) {
        let duration = item.started.duration(to: .now).components
        let milliseconds = Int(min(duration.seconds, 3_600)) * 1_000 + Int(duration.attoseconds / 1_000_000_000_000_000)
        Task { await Diagnostics.shared.record(stage: .request, outcome: error == nil ? .succeeded : .failed, code: error.map(DiagnosticCode.classify), milliseconds: milliseconds) }
    }

    private static func classify(_ error: any Error) -> TransportError {
        if let error = error as? TransportError { return error }
        if error is CancellationError { return .cancelled }
        if let error = error as? CloudError { return error.isNetwork ? .network : .cloud(error.status, error.code) }
        if error is SecureProtocolError { return .trustFailure }
        if let error = error as? PersistenceError {
            switch error {
            case .missingIdentity, .corruptRecord, .unsupportedSchema: return .identityMissing
            case .invalidBinding, .trustReplacementRequiresPairing: return .trustFailure
            default: return .identityUnavailable
            }
        }
        return .network
    }
}
