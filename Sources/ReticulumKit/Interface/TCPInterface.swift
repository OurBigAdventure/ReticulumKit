// SPDX-License-Identifier: MIT
// TCPInterface.swift — TCP client interface (Network.framework on Apple, POSIX on Linux)

import Foundation
import Logging
#if canImport(Network)
import Network
#endif
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// TCP client interface for connecting to Reticulum transport nodes.
///
/// Uses Network.framework `NWConnection` on Apple platforms, or POSIX sockets on Linux,
/// with HDLC framing and exponential reconnect backoff (5s base, 2x, 60s cap).
///
/// Logging policy (T-02-04): Only connection state transitions and packet sizes
/// are logged at info level. Raw packet bytes are never logged at default level.
public actor TCPInterface: NetworkInterface {

    public nonisolated let interfaceId: String
    public nonisolated let bitrate: Int
    public nonisolated let incomingPackets: AsyncStream<Data>

    public var isOnline: Bool { _isOnline }

    private let host: String
    private let port: UInt16
    private var deframer = HDLCDeframer()
    private var _isOnline = false
    private var packetContinuation: AsyncStream<Data>.Continuation?
    private var reconnectAttempts = 0
    private var shouldReconnect = true
    private let logger = Logger(label: "ReticulumKit.TCPInterface")

    #if canImport(Network)
    private var connection: NWConnection?
    #else
    private var socketFD: Int32 = -1
    private var readTask: Task<Void, Never>?
    #endif

    private static let maxReconnectDelay: TimeInterval = 60.0
    private static let baseReconnectDelay: TimeInterval = 5.0

    public init(host: String, port: UInt16, bitrate: Int = 10_000_000) {
        self.host = host
        self.port = port
        self.bitrate = bitrate
        self.interfaceId = "tcp-\(host):\(port)"

        let (stream, continuation) = AsyncStream.makeStream(of: Data.self)
        self.incomingPackets = stream
        self.packetContinuation = continuation
    }

    public func start() async throws {
        shouldReconnect = true
        createAndStartConnection()
    }

    public func stop() async {
        shouldReconnect = false
        _isOnline = false
        #if canImport(Network)
        connection?.cancel()
        connection = nil
        #else
        readTask?.cancel()
        readTask = nil
        if socketFD >= 0 {
            close(socketFD)
            socketFD = -1
        }
        #endif
        packetContinuation?.finish()
        packetContinuation = nil
        logger.info("Stopped interface \(self.interfaceId)")
    }

    public func onBackground() async {
        _isOnline = false
        #if canImport(Network)
        connection?.cancel()
        connection = nil
        #else
        readTask?.cancel()
        readTask = nil
        if socketFD >= 0 {
            close(socketFD)
            socketFD = -1
        }
        #endif
        logger.info("Background: cancelled connection for \(self.interfaceId)")
    }

    public func onForeground() async {
        if shouldReconnect && !_isOnline {
            logger.info("Foreground: reconnecting \(self.interfaceId)")
            createAndStartConnection()
        }
    }

    public func send(_ data: Data) async throws {
        guard _isOnline else { throw ReticulumError.interfaceOffline }
        let framed = HDLC.frame(data)
        #if canImport(Network)
        guard let connection else { throw ReticulumError.interfaceOffline }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: framed, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
        #else
        guard socketFD >= 0 else { throw ReticulumError.interfaceOffline }
        try framed.withUnsafeBytes { raw in
            var sent = 0
            let total = raw.count
            let base = raw.bindMemory(to: UInt8.self).baseAddress!
            while sent < total {
                let n = Glibc.write(socketFD, base.advanced(by: sent), total - sent)
                if n < 0 {
                    throw ReticulumError.interfaceOffline
                }
                sent += Int(n)
            }
        }
        #endif
        logger.debug("Sent \(data.count) bytes on \(self.interfaceId)")
    }

    public static func reconnectDelay(
        attempt: Int,
        base: TimeInterval = 5.0,
        max: TimeInterval = 60.0
    ) -> TimeInterval {
        Swift.min(base * pow(2.0, Double(attempt)), max)
    }

    // MARK: - Connect

    private func createAndStartConnection() {
        #if canImport(Network)
        let nwHost = NWEndpoint.Host(host)
        let nwPort = NWEndpoint.Port(rawValue: port)!
        let conn = NWConnection(host: nwHost, port: nwPort, using: .tcp)

        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                Task { await self.handleReady() }
            case .failed(let error):
                Task { await self.handleFailed(error.localizedDescription) }
            case .waiting:
                Task { await self.handleWaiting() }
            case .cancelled:
                break
            default:
                break
            }
        }

        self.connection = conn
        conn.start(queue: DispatchQueue(label: "ReticulumKit.TCPInterface.\(interfaceId)"))
        logger.info("Connecting \(self.interfaceId)")
        #else
        Task { await self.posixConnect() }
        #endif
    }

    #if canImport(Network)
    private func handleReady() {
        _isOnline = true
        reconnectAttempts = 0
        deframer = HDLCDeframer()
        logger.info("Connected \(self.interfaceId)")
        startReadLoop()
    }

    private func handleFailed(_ message: String) {
        _isOnline = false
        connection?.cancel()
        connection = nil
        logger.warning("Connection failed for \(self.interfaceId): \(message)")
        scheduleReconnect()
    }

    private func handleWaiting() {
        _isOnline = false
        logger.info("Waiting for network on \(self.interfaceId)")
    }

    private func startReadLoop() {
        guard let connection else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] content, _, isComplete, error in
            guard let self else { return }
            Task { await self.handleReceive(content: content, isComplete: isComplete, error: error) }
        }
    }

    private func handleReceive(content: Data?, isComplete: Bool, error: NWError?) {
        if let data = content, !data.isEmpty {
            let packets = deframer.feed(data)
            for packet in packets {
                logger.debug("Received \(packet.count) bytes on \(self.interfaceId)")
                packetContinuation?.yield(packet)
            }
        }

        if isComplete || error != nil {
            _isOnline = false
            if let error {
                logger.warning("Read error on \(self.interfaceId): \(error.localizedDescription)")
            } else {
                logger.info("Connection closed on \(self.interfaceId)")
            }
            connection?.cancel()
            connection = nil
            scheduleReconnect()
            return
        }

        startReadLoop()
    }
    #else
    private func posixConnect() async {
        logger.info("Connecting \(self.interfaceId)")
        if socketFD >= 0 {
            close(socketFD)
            socketFD = -1
        }

        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        #if canImport(Darwin)
        hints.ai_socktype = SOCK_STREAM
        #else
        hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
        #endif
        var result: UnsafeMutablePointer<addrinfo>?
        let portStr = String(port)
        let rc = getaddrinfo(host, portStr, &hints, &result)
        guard rc == 0, let first = result else {
            logger.warning("DNS failed for \(self.interfaceId)")
            scheduleReconnect()
            return
        }
        defer { freeaddrinfo(first) }

        var connectedFD: Int32 = -1
        var ptr: UnsafeMutablePointer<addrinfo>? = first
        while let info = ptr {
            defer { ptr = info.pointee.ai_next }
            let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            guard fd >= 0 else { continue }
            let ok = connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen) == 0
            if ok {
                connectedFD = fd
                break
            }
            close(fd)
        }

        guard connectedFD >= 0 else {
            logger.warning("Connect failed for \(self.interfaceId)")
            scheduleReconnect()
            return
        }

        socketFD = connectedFD
        _isOnline = true
        reconnectAttempts = 0
        deframer = HDLCDeframer()
        logger.info("Connected \(self.interfaceId)")
        readTask?.cancel()
        readTask = Task { await self.posixReadLoop() }
    }

    private func posixReadLoop() async {
        while !Task.isCancelled, shouldReconnect, socketFD >= 0 {
            let fd = socketFD
            let data: Data? = await Task.detached(priority: .utility) {
                var buffer = [UInt8](repeating: 0, count: 16384)
                let n = Glibc.read(fd, &buffer, buffer.count)
                if n <= 0 { return nil as Data? }
                return Data(buffer.prefix(Int(n)))
            }.value

            guard let data else {
                _isOnline = false
                if socketFD >= 0 {
                    close(socketFD)
                    socketFD = -1
                }
                logger.info("Connection closed on \(self.interfaceId)")
                scheduleReconnect()
                return
            }

            let packets = deframer.feed(data)
            for packet in packets {
                logger.debug("Received \(packet.count) bytes on \(self.interfaceId)")
                packetContinuation?.yield(packet)
            }
        }
    }
    #endif

    private func scheduleReconnect() {
        guard shouldReconnect else { return }
        let delay = Self.reconnectDelay(
            attempt: reconnectAttempts,
            base: Self.baseReconnectDelay,
            max: Self.maxReconnectDelay
        )
        reconnectAttempts += 1
        logger.info("Reconnecting \(self.interfaceId) in \(delay)s (attempt \(self.reconnectAttempts))")

        Task.detached { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            await self?.attemptReconnect()
        }
    }

    private func attemptReconnect() {
        guard shouldReconnect && !_isOnline else { return }
        createAndStartConnection()
    }
}
