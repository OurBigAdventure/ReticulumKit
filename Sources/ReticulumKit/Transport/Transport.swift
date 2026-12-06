// SPDX-License-Identifier: MIT
// Transport.swift — Central coordinator for interfaces, packet routing, and announce management
//
// The Transport actor is the "central nervous system" of a ReticulumKit node.
// It reads packets from interfaces, validates announces, updates the routing table,
// and sends announces out through all connected interfaces.

import Foundation
import Crypto
import Logging
import MessagePack

/// Central coordinator that wires network interfaces to announce handling and routing.
///
/// Transport reads packets from all registered interfaces, validates incoming announces,
/// inserts them into the routing table, and sends outgoing announces through all online
/// interfaces while respecting per-interface rate limits.
public actor Transport {

    // MARK: - Public Properties

    /// Routing table populated by validated incoming announces.
    public let routingTable = RoutingTable()

    // MARK: - Private State

    /// All registered network interfaces.
    private var interfaces: [any NetworkInterface] = []

    /// Per-interface rate limiters keyed by interfaceId.
    private var rateLimiters: [String: AnnounceRateLimiter] = [:]

    /// Tracks random hashes from accepted announces for replay protection (T-02-10).
    private var seenAnnounceHashes: Set<Data> = []

    /// Maximum number of tracked announce hashes before pruning.
    private static let maxSeenHashes = 16_384

    /// Number of entries to remove when pruning seen hashes.
    private static let pruneCount = 1_000

    /// Background task for periodic re-announce.
    private var reAnnounceTask: Task<Void, Never>?

    /// Background tasks listening to each interface's incoming packet stream, keyed by interfaceId.
    private var interfaceListenerTasks: [String: Task<Void, Never>] = [:]

    /// Destinations this node announces for.
    private var localDestinations: [Destination] = []

    /// Optional app data per destination hash.
    private var localAppData: [TruncatedHash: Data] = [:]

    /// Tracks last path request time per destination for rate limiting (T-03-02).
    private var pathRequestTimes: [TruncatedHash: Date] = [:]

    /// Active links keyed by link ID.
    private var activeLinks: [TruncatedHash: Link] = [:]

    /// Pending initiator links keyed by target destination hash.
    private var pendingLinks: [TruncatedHash: Link] = [:]

    /// Destination hash → link ID after an initiator handshake completes.
    /// `pendingLinks` is cleared on proof, so LXMF still needs this to send.
    private var initiatorDestToLinkId: [TruncatedHash: TruncatedHash] = [:]

    /// Identities for local destinations, keyed by destination hash.
    private var localIdentities: [TruncatedHash: Identity] = [:]

    /// Callbacks for link data packets with contexts not handled internally (RTT, keepalive, close).
    private var linkDataCallbacks: [@Sendable (Packet, Link) async -> Void] = []

    /// Fired when a responder accepts an inbound link request (destination hash + link).
    private var responderLinkCallbacks: [@Sendable (TruncatedHash, Link) async -> Void] = []

    /// Fired when an active link is closed (local or remote).
    private var linkClosedCallbacks: [@Sendable (TruncatedHash, Link) async -> Void] = []

    /// Callback for single-destination data packets (non-link addressed).
    private var packetDataCallback: (@Sendable (Packet) async -> Void)?

    /// Callback for non-link proof packets (delivery proofs).
    private var proofCallback: (@Sendable (Packet) async -> Void)?

    /// Callbacks for validated incoming announces.
    private var announceCallbacks: [@Sendable (AnnounceResult) async -> Void] = []

    /// Preferred egress interface for an active/pending link (linkId or dest hash).
    private var linkEgressInterface: [TruncatedHash: String] = [:]

    /// Optional IFAC per interface id (Python `network_name` / `passphrase`).
    private var interfaceAccessCodes: [String: InterfaceAccessCode] = [:]

    /// Incoming assembled resource payload (receiver side).
    private var incomingResourceCallback: (@Sendable (Data, Link) async -> Void)?

    /// Outgoing resource reached COMPLETE (initiator side).
    private var outgoingResourceCallback: (@Sendable (Resource, Link) async -> Void)?

    /// Pending link REQUEST continuations keyed by truncated request id.
    private var pendingLinkRequests: [Data: CheckedContinuation<Data, Error>] = [:]

    /// Optional handler for inbound link REQUEST payloads `(link, pathHash, payload) -> responseData`.
    private var linkRequestHandler: (@Sendable (Link, Data, Data) async -> Data?)?

    /// Maximum assembled Resource plaintext accepted from peers (Python delivery limit).
    private var maxResourceDeliveryBytes: Int = ResourceConstants.maxEfficientSize

    /// When true, outgoing announces include an ephemeral X25519 ratchet (Python `enable_ratchets`).
    private var emitRatchetAnnounces = false

    public func setMaxResourceDeliveryBytes(_ bytes: Int) {
        maxResourceDeliveryBytes = bytes
    }

    /// Enable or disable ratchet emission on outgoing announces (default off).
    public func setEmitRatchetAnnounces(_ enabled: Bool) {
        emitRatchetAnnounces = enabled
    }

    /// Find a known identity by Ed25519 signing public key (32 bytes).
    func lookupIdentity(bySigningKey signingKey: Data) async -> Identity? {
        for entry in await routingTable.allEntries() {
            guard entry.publicKey.count == 64 else { continue }
            if Data(entry.publicKey.suffix(32)) == signingKey {
                return try? Identity(publicKeyBytes: entry.publicKey)
            }
        }
        return nil
    }

    /// Optional directory for persisting `destination_table.json` (Python path table).
    private let storageDirectory: URL?

    /// Minimum seconds between disk writes of the path table (dirty-flag driven).
    ///
    /// Busy hubs otherwise re-encode a multi‑MB JSON file every few hundred ms.
    private let pathTablePersistInterval: TimeInterval

    /// Soft maximum path-table entries (`0` = unlimited).
    private let pathTableMaxEntries: Int

    /// How often to expire stale paths and enforce ``pathTableMaxEntries``.
    private let pathTablePruneInterval: TimeInterval

    /// Set when the in-memory table changes and needs a future disk write.
    private var pathTableDirty = false

    /// Last successful (or skipped-nil) persist attempt.
    private var lastPathTablePersistAt: Date = .distantPast

    /// Background maintenance: prune + throttled persist.
    private var pathTableMaintenanceTask: Task<Void, Never>?

    /// Logger for transport events.
    private let logger = Logger(label: "reticulumkit.transport")

    /// Default minimum interval between path-table JSON writes.
    public static let defaultPathTablePersistInterval: TimeInterval = 600

    /// Default soft cap on learned paths (keeps persist/RSS bounded on public hubs).
    public static let defaultPathTableMaxEntries: Int = 12_000

    /// Default interval for expiry + size-cap maintenance.
    public static let defaultPathTablePruneInterval: TimeInterval = 300

    // MARK: - Initialization

    /// - Parameters:
    ///   - storageDirectory: When set, learned paths are loaded at
    ///     ``loadPersistedRoutes()`` and written on a throttled schedule (and on shutdown).
    ///   - pathTablePersistInterval: Minimum seconds between disk writes while dirty
    ///     (default 600). Pass `0` only for tests that need immediate persist semantics.
    ///   - pathTableMaxEntries: Soft cap after expiry prune (default 12 000; `0` = no cap).
    ///   - pathTablePruneInterval: Seconds between periodic ``RoutingTable/removeExpired``
    ///     + cap enforcement (default 300).
    public init(
        storageDirectory: URL? = nil,
        pathTablePersistInterval: TimeInterval = Transport.defaultPathTablePersistInterval,
        pathTableMaxEntries: Int = Transport.defaultPathTableMaxEntries,
        pathTablePruneInterval: TimeInterval = Transport.defaultPathTablePruneInterval
    ) {
        self.storageDirectory = storageDirectory
        self.pathTablePersistInterval = max(0, pathTablePersistInterval)
        self.pathTableMaxEntries = max(0, pathTableMaxEntries)
        self.pathTablePruneInterval = max(5, pathTablePruneInterval)
    }

    /// Load a previously saved path table. Call once after `init` before traffic.
    public func loadPersistedRoutes() async {
        await routingTable.load(from: storageDirectory)
        await routingTable.removeExpired()
        if pathTableMaxEntries > 0 {
            let trimmed = await routingTable.enforceMaxEntries(pathTableMaxEntries)
            if trimmed > 0 {
                logger.info("Trimmed \(trimmed) path table entries to max \(pathTableMaxEntries)")
                pathTableDirty = true
            }
        }
        let count = await routingTable.count
        if count > 0 {
            logger.info("Loaded \(count) persisted path table entries")
        }
        // Rewrite once after load-time trim so disk matches the capped in-memory table.
        if pathTableDirty {
            await persistPathTableIfNeeded(force: true)
        }
        startPathTableMaintenance()
    }

    // MARK: - Interface Management

    /// Register a network interface and start listening for incoming packets.
    ///
    /// Creates a per-interface rate limiter and spawns a background task that
    /// iterates the interface's incoming packet stream, dispatching each packet
    /// to `processIncomingPacket`.
    ///
    /// - Parameter interface: The network interface to add.
    public func addInterface(_ interface: any NetworkInterface, accessCode: InterfaceAccessCode? = nil) async {
        interfaces.append(interface)
        rateLimiters[interface.interfaceId] = AnnounceRateLimiter(bitrate: interface.bitrate)
        if let accessCode {
            interfaceAccessCodes[interface.interfaceId] = accessCode
        }

        let task = Task { [weak self] in
            for await raw in interface.incomingPackets {
                guard let self else { return }
                await self.processIncomingPacket(raw, from: interface)
            }
        }
        interfaceListenerTasks[interface.interfaceId] = task
    }

    /// Unregister a network interface by id.
    ///
    /// Cancels the interface's packet listener task and removes its rate limiter.
    /// The caller is responsible for stopping the interface before (or instead of)
    /// calling this method — `InterfaceManager.remove(interfaceId:)` already does so.
    ///
    /// - Parameter id: The `interfaceId` of the interface to remove.
    public func removeInterface(id: String) async {
        interfaceListenerTasks[id]?.cancel()
        interfaceListenerTasks.removeValue(forKey: id)
        rateLimiters.removeValue(forKey: id)
        interfaceAccessCodes.removeValue(forKey: id)
        interfaces.removeAll { $0.interfaceId == id }
    }

    // MARK: - Destination Registration

    /// Register a local destination for announcing.
    ///
    /// - Parameters:
    ///   - destination: The destination to register.
    ///   - identity: Optional identity for this destination (needed for link request handling).
    ///   - appData: Optional application data to include in announces.
    public func registerDestination(_ destination: Destination, identity: Identity? = nil, appData: Data? = nil) {
        localDestinations.append(destination)
        if let identity {
            localIdentities[destination.hash] = identity
        }
        if let appData {
            localAppData[destination.hash] = appData
        }
    }

    // MARK: - Data Callback Registration

    /// Register a callback for link data packets with contexts not handled internally
    /// (RTT, keepalive, close are handled internally; all other contexts go to this callback).
    ///
    /// Multiple callbacks are supported so LXMF and live-call demux can both observe traffic.
    public func onLinkData(_ callback: @escaping @Sendable (Packet, Link) async -> Void) {
        linkDataCallbacks.append(callback)
    }

    /// Register a callback when this node accepts an inbound link as responder.
    public func onResponderLinkEstablished(
        _ callback: @escaping @Sendable (TruncatedHash, Link) async -> Void
    ) {
        responderLinkCallbacks.append(callback)
    }

    /// Register a callback when an active link closes.
    public func onLinkClosed(_ callback: @escaping @Sendable (TruncatedHash, Link) async -> Void) {
        linkClosedCallbacks.append(callback)
    }

    /// Register a callback for non-link single-destination data packets.
    public func onPacketData(_ callback: @escaping @Sendable (Packet) async -> Void) {
        packetDataCallback = callback
    }

    /// Register a callback for non-link proof packets (delivery proofs).
    public func onProof(_ callback: @escaping @Sendable (Packet) async -> Void) {
        proofCallback = callback
    }

    /// Register a callback for validated incoming announces.
    public func onAnnounce(_ callback: @escaping @Sendable (AnnounceResult) async -> Void) {
        announceCallbacks.append(callback)
    }

    /// Called when an incoming resource has been assembled (plaintext payload).
    public func onIncomingResource(_ callback: @escaping @Sendable (Data, Link) async -> Void) {
        incomingResourceCallback = callback
    }

    /// Called when an outgoing resource transfer completes.
    public func onOutgoingResource(_ callback: @escaping @Sendable (Resource, Link) async -> Void) {
        outgoingResourceCallback = callback
    }

    /// Handle inbound link REQUEST packets (Python `Link.handle_request`) on hosted destinations.
    public func onLinkRequest(_ handler: @escaping @Sendable (Link, Data, Data) async -> Data?) {
        linkRequestHandler = handler
    }

    // MARK: - Interface Status

    /// Return the current status of all registered interfaces.
    ///
    /// Queries each interface's `isOnline` property and returns a list of
    /// (id, isOnline) tuples for UI display. Replaces the Phase 5 placeholder
    /// in AppService.refreshInterfaceStatus().
    ///
    /// - Returns: Array of interface ID and online status pairs.
    public func interfaceStatuses() async -> [(id: String, isOnline: Bool)] {
        var statuses: [(id: String, isOnline: Bool)] = []
        for iface in interfaces {
            let online = await iface.isOnline
            statuses.append((id: iface.interfaceId, isOnline: online))
        }
        return statuses
    }

    // MARK: - Packet Sending

    /// Send a packet, matching Python `Transport.outbound`.
    ///
    /// SINGLE dests with a known path go out the path's receive interface.
    /// When hops > 1 and `nextHop` is a real transport id (not the dest itself),
    /// the wire form is rebuilt as HEADER_2 TRANSPORT so a hub can reverse-route
    /// proofs. Last-hop HEADER_1 announces store nextHop == dest; wrapping those
    /// as HEADER_2 addressed to the peer is dropped by public TCP hubs — send
    /// HEADER_1 and let the hub insert into transport.
    /// PLAIN broadcasts (path requests) still go to every online interface.
    public func sendPacket(_ packet: Packet) async throws {
        let packedData: Data
        let preferred: String?
        if packet.header.packetType == .announce
            || packet.header.destinationType == .plain
            || packet.header.destinationType == .group {
            packedData = try packet.pack()
            preferred = packet.header.destinationType == .plain ? nil
                : await routingTable.interfaceId(for: packet.destinationHash)
        } else if let route = await routingTable.lookup(packet.destinationHash) {
            preferred = route.interfaceId
            let type1 = try packet.pack()
            let canWrap = packet.header.headerType == .type1
                && route.hops > 1
                && route.nextHop != route.destinationHash
            if canWrap {
                packedData = try Packet.insertIntoTransport(type1Raw: type1, nextHop: route.nextHop)
            } else {
                packedData = type1
            }
        } else {
            packedData = try packet.pack()
            preferred = nil
        }
        await sendPacked(packedData, preferringInterfaceId: preferred)
    }

    /// Wrap with IFAC when configured, then send on one interface.
    private func sendOnInterface(_ interface: any NetworkInterface, packed: Data) async throws {
        var wire = packed
        if let ifac = interfaceAccessCodes[interface.interfaceId] {
            wire = try ifac.wrap(packed)
        }
        try await interface.send(wire)
    }

    /// Transmit packed bytes on one preferred online interface, or all if none.
    private func sendPacked(_ packedData: Data, preferringInterfaceId preferredId: String?) async {
        if let preferredId,
           let match = interfaces.first(where: { $0.interfaceId == preferredId }) {
            let online = await match.isOnline
            if online {
                do {
                    try await sendOnInterface(match, packed: packedData)
                    return
                } catch {
                    logger.warning("Failed to send on preferred \(preferredId): \(error)")
                }
            }
        }
        for interface in interfaces {
            let isOnline = await interface.isOnline
            guard isOnline else { continue }
            do {
                try await sendOnInterface(interface, packed: packedData)
            } catch {
                logger.warning("Failed to send packet on \(interface.interfaceId): \(error)")
            }
        }
    }

    // MARK: - Incoming Packet Processing

    /// Process a raw packet received from an interface.
    ///
    /// Unpacks the packet and dispatches based on packet type. Only announce
    /// packets are handled in Phase 2; other types are logged and skipped.
    /// Malformed packets are silently dropped (T-02-11).
    ///
    /// - Parameters:
    ///   - raw: Raw wire-format bytes.
    ///   - interface: The interface the packet arrived on.
    private func processIncomingPacket(_ raw: Data, from interface: any NetworkInterface) async {
        var payload = raw
        if let ifac = interfaceAccessCodes[interface.interfaceId] {
            guard let unwrapped = ifac.unwrap(raw) else { return }
            payload = unwrapped
        } else if raw.count > 0, raw[raw.startIndex] & 0x80 == 0x80 {
            // IFAC flag set on a non-IFAC interface — drop (Python Transport.inbound).
            return
        }
        guard var packet = try? Packet.unpack(payload) else {
            logger.warning("Failed to unpack packet from \(interface.interfaceId)")
            return
        }
        packet = packet.incrementingHops()

        logger.info("rx: type=\(packet.header.packetType) ctx=\(packet.context) dstType=\(packet.header.destinationType) dst=\(packet.destinationHash.data.prefix(4).hexEncodedString) bytes=\(raw.count) iface=\(interface.interfaceId)")

        switch packet.header.packetType {
        case .announce:
            // Handles both normal announces (context=.none) and pathResponse announces
            // (context=.pathResponse). Announce.validate() does not check context,
            // so path responses are validated identically and inserted into routing table.
            await handleAnnounce(packet, from: interface)
        case .linkRequest:
            await handleLinkRequest(payload, packet: packet, from: interface)
        case .proof:
            if packet.context == .lrProof {
                await handleLinkProof(payload, packet: packet, from: interface)
            } else if packet.context == .resourcePRF {
                await handleResourceProof(packet)
            } else if let proofCallback {
                await proofCallback(packet)
            } else {
                logger.debug("Non-link proof context \(packet.context), no handler registered")
            }
        case .data:
            if packet.header.destinationType == .link {
                await handleLinkData(packet, from: interface)
            } else if packet.header.destinationType == .plain,
                      let target = PathRequest.targetHash(from: packet) {
                await handleIncomingPathRequest(targetHash: target, from: interface)
            } else if packet.header.destinationType == .plain
                && localDestinations.contains(where: { $0.hash == packet.destinationHash }) {
                // Legacy Kit format: path request addressed to our LXMF dest.
                await handleIncomingPathRequest(targetHash: packet.destinationHash, from: interface)
            } else {
                if let packetDataCallback {
                    await packetDataCallback(packet)
                } else {
                    logger.debug("Non-link data packet, skipping (Phase 4+)")
                }
            }
        }
    }

    /// Reply with our announce in `pathResponse` context when a peer looks us up.
    private func handleIncomingPathRequest(targetHash: TruncatedHash, from interface: any NetworkInterface) async {
        let targetHex = targetHash.data.prefix(4).hexEncodedString

        guard let localDest = localDestinations.first(where: { $0.hash == targetHash }) else {
            logger.debug("path request: not for a local destination \(targetHex)")
            return
        }

        do {
            let appData = localAppData[targetHash]
            let basePacket = try Announce.create(destination: localDest, appData: appData)
            // Re-emit with pathResponse context so recipients know this is a reply.
            let response = Packet(
                header: basePacket.header,
                destinationHash: basePacket.destinationHash,
                transportId: basePacket.transportId,
                context: .pathResponse,
                data: basePacket.data
            )
            let packedData = try response.pack()
            try await sendOnInterface(interface, packed: packedData)
            logger.info("path request: replied for local \(targetHex) on \(interface.interfaceId) (\(packedData.count) bytes)")
        } catch {
            logger.warning("path request: failed to build response for \(targetHex): \(error)")
        }
    }

    // MARK: - Path Requests

    /// Send a path request for an unknown destination through all online interfaces.
    ///
    /// If the destination is already in the routing table, returns immediately.
    /// Rate limited to one request per destination per `LinkConstants.pathRequestMinInterval` (T-03-02).
    ///
    /// - Parameter destinationHash: The destination hash to request a path for.
    /// - Throws: If packet creation or packing fails.
    public func requestPath(to destinationHash: TruncatedHash) async throws {
        let destHex = destinationHash.data.prefix(4).hexEncodedString
        // Skip if destination already known
        if await routingTable.hasPath(for: destinationHash) {
            logger.info("requestPath: path already known for \(destHex)")
            return
        }

        // Rate limit: refuse if last request was less than pathRequestMinInterval ago
        if let lastRequest = pathRequestTimes[destinationHash] {
            let elapsed = Date().timeIntervalSince(lastRequest)
            if elapsed < LinkConstants.pathRequestMinInterval {
                logger.warning("requestPath: rate-limited for \(destHex) (last request \(Int(elapsed))s ago)")
                return
            }
        }

        let packet = try PathRequest.create(targetHash: destinationHash)
        let packedData = try packet.pack()

        var sentOn = 0
        await sendPacked(packedData, preferringInterfaceId: nil)
        for interface in interfaces {
            if await interface.isOnline { sentOn += 1 }
        }
        logger.info("requestPath: broadcast for \(destHex) on \(sentOn) interface(s)")

        pathRequestTimes[destinationHash] = Date()
    }

    /// Handle an incoming announce packet.
    ///
    /// Validates the announce (signature + destination hash reconstruction),
    /// checks for replay (duplicate random hash), then inserts into the routing table.
    /// Logs only the first 4 bytes of the destination hash (T-02-12).
    ///
    /// - Parameters:
    ///   - packet: The unpacked announce packet.
    ///   - interface: The interface it arrived on.
    private func handleAnnounce(_ packet: Packet, from interface: any NetworkInterface) async {
        // T-02-09: Validate signature and destination hash before any routing table insertion
        guard let result = try? Announce.validate(packet: packet) else {
            logger.warning("Invalid announce rejected from \(interface.interfaceId)")
            return
        }

        // T-02-10: Replay protection via random hash tracking
        guard !seenAnnounceHashes.contains(result.randomHash) else {
            logger.debug("Duplicate announce ignored from \(interface.interfaceId)")
            return
        }

        seenAnnounceHashes.insert(result.randomHash)

        // Cap seen hashes to prevent unbounded growth
        if seenAnnounceHashes.count > Self.maxSeenHashes {
            let toRemove = Array(seenAnnounceHashes.prefix(Self.pruneCount))
            for hash in toRemove {
                seenAnnounceHashes.remove(hash)
            }
        }

        let emittedAt = Self.announceEmitted(at: result.randomHash)
        // Python `received_from`: HEADER_2 transport_id, else dest hash.
        let nextHop = packet.transportId ?? result.destinationHash
        let entry = RouteEntry(
            destinationHash: result.destinationHash,
            publicKey: result.publicKey,
            nameHash: result.nameHash,
            appData: result.appData,
            hops: packet.header.hops,
            timestamp: Date(),
            interfaceId: interface.interfaceId,
            emittedAt: emittedAt,
            expires: Date().addingTimeInterval(RoutingTable.defaultExpiry),
            nextHop: nextHop,
            ratchet: result.ratchet,
            randomBlobs: [result.randomHash]
        )

        let changed = await routingTable.addEntry(entry)
        if changed {
            if pathTableMaxEntries > 0, await routingTable.count > pathTableMaxEntries {
                _ = await routingTable.enforceMaxEntries(pathTableMaxEntries)
            }
            markPathTableDirty()
        }

        // Notify announce callbacks
        for callback in announceCallbacks {
            await callback(result)
        }

        // T-02-12: Log only first 4 bytes of destination hash
        logger.debug("Announce accepted: \(result.destinationHash.data.prefix(4).hexEncodedString)")
    }

    // MARK: - Link Management

    /// Establish a link to a remote destination.
    ///
    /// Creates an initiator Link, sends the link request through all online interfaces,
    /// and stores the link in pendingLinks keyed by the target destination hash.
    ///
    /// - Parameters:
    ///   - destinationHash: The destination hash to link to.
    ///   - identity: The local identity for the initiator side.
    /// - Returns: The created Link (in .pending status).
    public func establishLink(to destinationHash: TruncatedHash, identity: Identity) async throws -> Link {
        let link = Link.initiator(to: destinationHash, identity: identity)
        let (packet, _) = try await link.createRequest()
        let linkId = await link.linkId
        let destHex = destinationHash.data.prefix(4).hexEncodedString
        let linkHex = linkId.data.prefix(4).hexEncodedString

        let routeEntry = await routingTable.lookup(destinationHash)
        if routeEntry == nil {
            logger.warning("establishLink: no route for \(destHex) -- link request will be broadcast blindly")
        } else {
            logger.debug("establishLink: route known for \(destHex)")
        }

        pendingLinks[destinationHash] = link
        if let routeEntry {
            linkEgressInterface[destinationHash] = routeEntry.interfaceId
        }

        try await sendPacket(packet)
        if routeEntry == nil {
            logger.info("establishLink: link=\(linkHex) -> \(destHex) request broadcast on online interfaces")
        } else {
            logger.info("establishLink: link=\(linkHex) -> \(destHex) request sent on \(routeEntry!.interfaceId)")
        }

        return link
    }

    /// Drop a learned path (Python `Reticulum.drop_path`) so the next lookup
    /// requests a fresh announce.
    public func dropPath(_ destinationHash: TruncatedHash) async {
        await routingTable.removeEntry(destinationHash)
        markPathTableDirty()
        logger.info("dropPath: \(destinationHash.data.prefix(4).hexEncodedString)")
    }

    /// Close an active link, sending a teardown packet.
    ///
    /// - Parameters:
    ///   - linkId: The link ID to close.
    ///   - reason: The teardown reason.
    public func closeLink(_ linkId: TruncatedHash, reason: Link.TeardownReason) async throws {
        guard let link = activeLinks[linkId] else { return }

        let teardownPacket = await link.close(reason: reason)
        activeLinks.removeValue(forKey: linkId)
        initiatorDestToLinkId = initiatorDestToLinkId.filter { $0.value != linkId }

        if let teardownPacket {
            let packedData = try teardownPacket.pack()
            await sendPacked(packedData, preferringInterfaceId: linkEgressInterface[linkId])
            linkEgressInterface.removeValue(forKey: linkId)
        }
        for callback in linkClosedCallbacks {
            await callback(linkId, link)
        }
    }

    /// Look up an active link by link ID.
    ///
    /// - Parameter linkId: The link ID to look up.
    /// - Returns: The active Link if found, nil otherwise.
    public func link(for linkId: TruncatedHash) -> Link? {
        activeLinks[linkId]
    }

    /// Initiator link waiting for a proof, if any.
    public func pendingLink(for destinationHash: TruncatedHash) -> Link? {
        pendingLinks[destinationHash]
    }

    /// Initiator link to a destination: pending handshake or already active.
    public func initiatorLink(for destinationHash: TruncatedHash) -> Link? {
        if let pending = pendingLinks[destinationHash] { return pending }
        if let linkId = initiatorDestToLinkId[destinationHash] {
            return activeLinks[linkId]
        }
        return nil
    }

    /// Drop a pending initiator link so the next `establishLink` can start fresh.
    public func abandonPendingLink(to destinationHash: TruncatedHash) {
        pendingLinks.removeValue(forKey: destinationHash)
        initiatorDestToLinkId.removeValue(forKey: destinationHash)
        linkEgressInterface.removeValue(forKey: destinationHash)
    }

    // MARK: - Link Request Handling

    /// Handle an incoming link request: create responder link if destination is local.
    private func handleLinkRequest(_ raw: Data, packet: Packet, from interface: any NetworkInterface) async {
        // T-03-10: Only process link requests for registered local destinations
        guard let responderIdentity = localIdentities[packet.destinationHash] else {
            logger.debug("Link request for unregistered destination \(packet.destinationHash.data.prefix(4).hexEncodedString), dropping")
            return
        }

        do {
            let (responderLink, proofPacket) = try Link.respondToRequest(
                rawPacket: raw,
                packet: packet,
                responderIdentity: responderIdentity
            )

            let linkId = await responderLink.linkId
            activeLinks[linkId] = responderLink
            linkEgressInterface[linkId] = interface.interfaceId

            let packedProof = try proofPacket.pack()
            try await sendOnInterface(interface, packed: packedProof)
            logger.info("Link request accepted, proof sent for \(linkId.data.prefix(4).hexEncodedString)")
            for callback in responderLinkCallbacks {
                await callback(packet.destinationHash, responderLink)
            }
        } catch {
            logger.warning("Failed to respond to link request: \(error)")
        }
    }

    /// Handle an incoming link proof: complete initiator handshake.
    private func handleLinkProof(_ raw: Data, packet: Packet, from interface: any NetworkInterface) async {
        // The proof packet's destinationHash is the linkId
        let proofLinkId = packet.destinationHash
        let proofHex = proofLinkId.data.prefix(4).hexEncodedString
        logger.info("handleLinkProof: received proof for link=\(proofHex) on \(interface.interfaceId) (\(raw.count) bytes)")

        // Find the pending link whose linkId matches
        var matchedDestHash: TruncatedHash?
        var matchedLink: Link?
        for (destHash, link) in pendingLinks {
            let linkId = await link.linkId
            if linkId == proofLinkId {
                matchedDestHash = destHash
                matchedLink = link
                break
            }
        }

        guard let destHash = matchedDestHash, let link = matchedLink else {
            logger.warning("handleLinkProof: no pending link matches proof \(proofHex); pendingLinks count=\(pendingLinks.count)")
            return
        }

        // Look up peer identity from routing table. If we don't have an announce
        // yet for the responder, fall back to processing the proof's ECDH portion
        // alone — the link is then "tentatively" authenticated (confidential
        // tunnel via ECDH, but no peer-identity verification until an announce
        // catches up). This is the difference between "messages can flow now"
        // and "messages never flow because we missed the 30-min announce window".
        let routeEntryOpt = await routingTable.lookup(destHash)

        do {
            if let routeEntry = routeEntryOpt, routeEntry.publicKey.count == 64 {
                let peerIdentity = try Identity(publicKeyBytes: routeEntry.publicKey)
                try await link.processProof(
                    rawProofPacket: raw,
                    proofPacket: packet,
                    peerIdentity: peerIdentity
                )
            } else {
                logger.warning("handleLinkProof: no announce in routing table for \(destHash.data.prefix(4).hexEncodedString); accepting proof via ECDH only (peer identity NOT verified)")
                try await link.processProofWithoutSignatureCheck(
                    rawProofPacket: raw,
                    proofPacket: packet
                )
            }

            // Create and send RTT packet
            let rttPacket = try await link.createRTTPacket()
            let packedRTT = try rttPacket.pack()

            // Move from pending to active
            let linkId = await link.linkId
            pendingLinks.removeValue(forKey: destHash)
            activeLinks[linkId] = link
            initiatorDestToLinkId[destHash] = linkId
            linkEgressInterface[linkId] = interface.interfaceId
            linkEgressInterface.removeValue(forKey: destHash)

            await sendPacked(packedRTT, preferringInterfaceId: interface.interfaceId)

            logger.info("Link established with \(linkId.data.prefix(4).hexEncodedString)")
        } catch {
            logger.warning("Failed to process link proof: \(error)")
        }
    }

    /// Handle link-addressed data packets (RTT, keepalive, teardown).
    private func handleLinkData(_ packet: Packet, from interface: any NetworkInterface) async {
        let linkId = packet.destinationHash

        guard let link = activeLinks[linkId] else {
            logger.debug("No active link for \(linkId.data.prefix(4).hexEncodedString)")
            return
        }

        do {
            switch packet.context {
            case .lrRTT:
                try await link.processRTT(packet: packet)
                logger.debug("RTT processed for link \(linkId.data.prefix(4).hexEncodedString)")

            case .keepalive:
                let reply = try await link.handleKeepalive(packet: packet)
                if let reply {
                    let packedReply = try reply.pack()
                    try await sendOnInterface(interface, packed: packedReply)
                }

            case .linkClose:
                try await link.handleIncomingTeardown(packet: packet)
                activeLinks.removeValue(forKey: linkId)
                initiatorDestToLinkId = initiatorDestToLinkId.filter { $0.value != linkId }
                logger.info("Link \(linkId.data.prefix(4).hexEncodedString) closed by peer")
                for callback in linkClosedCallbacks {
                    await callback(linkId, link)
                }

            case .linkIdentify:
                if let pubKey = try await link.verifiedIdentifyPublicKey(from: packet) {
                    let peerIdentity = await lookupIdentity(bySigningKey: pubKey)
                    await link.setRemoteIdentity(peerIdentity)
                }

            case .request:
                let plaintext = try await link.decrypt(packet.data)
                if let unpacked = LinkRequestCodec.unpackRequest(plaintext),
                   let handler = linkRequestHandler,
                   let responsePayload = await handler(link, unpacked.pathHash, unpacked.payload) {
                    // Python `Link.handle_request`: request_id = packet.getTruncatedHash().
                    let requestId = try packet.truncatedHash()
                    let response = LinkRequestCodec.packResponse(requestId: requestId, payload: responsePayload)
                    if response.count <= LinkConstants.mdu {
                        let encrypted = try await link.encrypt(response)
                        let reply = Packet(
                            header: PacketHeader(
                                headerType: .type1,
                                propagationType: .broadcast,
                                destinationType: .link,
                                packetType: .data
                            ),
                            destinationHash: linkId,
                            context: .response,
                            data: encrypted
                        )
                        try await sendPacket(reply)
                    } else {
                        // Python Link.request: oversized packed response rides a Resource
                        // with is_response + request_id so the peer completes linkRequest.
                        let resource = try await Resource.outgoing(
                            plaintext: response,
                            link: link,
                            sendPacket: { [weak self] packet in
                                guard let self else { return }
                                try await self.sendPacket(packet)
                            },
                            autoCompress: true,
                            requestId: requestId,
                            isResponse: true
                        )
                        await link.registerOutgoingResource(resource)
                        try await resource.advertise()
                    }
                }

            case .response:
                let plaintext = try await link.decrypt(packet.data)
                if let unpacked = LinkRequestCodec.unpackResponse(plaintext),
                   let cont = pendingLinkRequests.removeValue(forKey: unpacked.requestId) {
                    cont.resume(returning: unpacked.payload)
                } else if !linkDataCallbacks.isEmpty {
                    for callback in linkDataCallbacks {
                        await callback(packet, link)
                    }
                }

            case .resourceAdv:
                await handleResourceAdvertisement(packet, link: link)
            case .resourceReq:
                await handleResourceRequest(packet, link: link)
            case .resourceHMU:
                await handleResourceHashmapUpdate(packet, link: link)
            case .resource:
                for resource in await link.incomingResourceList() {
                    await resource.receivePart(packet.data)
                    if await resource.status == .complete, let data = await resource.assembledData {
                        let completed = await completePendingLinkRequestIfNeeded(
                            resourceData: data,
                            responseRequestId: await resource.responseRequestId
                        )
                        if !completed {
                            // Only generic (non-response) Resources go to LXMF / app callbacks.
                            if let orphanId = await resource.responseRequestId {
                                logger.warning(
                                    "Response Resource with no matching pending linkRequest id=\(orphanId.prefix(4).hexEncodedString)"
                                )
                            } else if let unpacked = LinkRequestCodec.unpackResponse(data),
                                      let cont = pendingLinkRequests.removeValue(forKey: unpacked.requestId) {
                                cont.resume(returning: unpacked.payload)
                            } else {
                                await incomingResourceCallback?(data, link)
                            }
                        }
                        await link.removeResource(hash: await resource.hash, outgoing: false)
                    }
                }
            case .resourceICL:
                if let plaintext = try? await link.decrypt(packet.data) {
                    let hash = Data(plaintext.prefix(ResourceConstants.identityHashLength))
                    if let resource = await link.incomingResource(hash: hash) {
                        await resource.cancel()
                        await link.removeResource(hash: hash, outgoing: false)
                    }
                }
            case .resourceRCL:
                if let plaintext = try? await link.decrypt(packet.data) {
                    let hash = Data(plaintext.prefix(ResourceConstants.identityHashLength))
                    if let resource = await link.outgoingResource(hash: hash) {
                        await resource.cancel(rejected: true)
                        await link.removeResource(hash: hash, outgoing: true)
                    }
                }
            case .channel:
                let plaintext = try await link.decrypt(packet.data)
                if let channel = await link.channel {
                    await channel.receive(plaintext)
                } else {
                    logger.debug("Channel data with no Channel attached on \(linkId.data.prefix(4).hexEncodedString)")
                }

            default:
                if !linkDataCallbacks.isEmpty {
                    for callback in linkDataCallbacks {
                        await callback(packet, link)
                    }
                } else {
                    logger.debug("Unhandled link data context \(packet.context) for \(linkId.data.prefix(4).hexEncodedString)")
                }
            }
        } catch {
            logger.warning("Failed to handle link data: \(error)")
        }
    }

    // MARK: - Link application data

    /// Send application plaintext on an active link (`RNS.Packet(link, data).send()`).
    ///
    /// Encrypts with the link token and emits a link-addressed DATA packet with
    /// `PacketContext.none`. Used by live audio calls and similar streams.
    ///
    /// - Parameters:
    ///   - link: An active link.
    ///   - plaintext: Payload that must fit in one link packet (`LinkConstants.mdu`).
    /// - Throws: `ReticulumError.packetTooLong` when plaintext exceeds the MDU,
    ///   or link encryption / send failures.
    public func sendLinkData(on link: Link, plaintext: Data) async throws {
        guard plaintext.count <= LinkConstants.mdu else {
            throw ReticulumError.packetTooLong(plaintext.count)
        }
        let status = await link.status
        guard status == .active else {
            throw ReticulumError.linkInvalidState("sendLinkData requires .active, got \(status)")
        }
        let encrypted = try await link.encrypt(plaintext)
        let linkId = await link.linkId
        let packet = Packet(
            header: PacketHeader(
                headerType: .type1,
                propagationType: .broadcast,
                destinationType: .link,
                packetType: .data
            ),
            destinationHash: linkId,
            context: .none,
            data: encrypted
        )
        try await sendPacket(packet)
    }

    // MARK: - Resources

    /// Send `plaintext` as an RNS Resource on an active link and wait until the
    /// peer proves the transfer (Python `RNS.Resource`).
    public func sendResource(
        on link: Link,
        plaintext: Data,
        timeout: TimeInterval = 120,
        autoCompress: Bool = false
    ) async throws {
        let resource = try await Resource.outgoing(
            plaintext: plaintext,
            link: link,
            sendPacket: { [weak self] packet in
                guard let self else { return }
                try await self.sendPacket(packet)
            },
            autoCompress: autoCompress
        )
        await link.registerOutgoingResource(resource)
        try await resource.advertise()
        try await resource.waitUntilComplete(timeout: timeout)
        await link.removeResource(hash: await resource.hash, outgoing: true)
    }

    /// Send a Python `Link.request` and await the RESPONSE payload bytes.
    public func linkRequest(
        on link: Link,
        path: String,
        payload: Data?,
        timeout: TimeInterval = 120
    ) async throws -> Data {
        let plaintext = LinkRequestCodec.packRequest(path: path, payload: payload)
        let encrypted = try await link.encrypt(plaintext)
        let linkId = await link.linkId
        let packet = Packet(
            header: PacketHeader(
                headerType: .type1,
                propagationType: .broadcast,
                destinationType: .link,
                packetType: .data
            ),
            destinationHash: linkId,
            context: .request,
            data: encrypted
        )
        // Python RequestReceipt: request_id = packet_receipt.truncated_hash
        // (`Packet.getTruncatedHash()`), not truncated_hash(plaintext).
        let requestId = try packet.truncatedHash()
        return try await withCheckedThrowingContinuation { continuation in
            pendingLinkRequests[requestId] = continuation
            Task {
                do {
                    try await sendPacket(packet)
                } catch {
                    if pendingLinkRequests.removeValue(forKey: requestId) != nil {
                        continuation.resume(throwing: error)
                    }
                }
            }
            Task {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                if pendingLinkRequests.removeValue(forKey: requestId) != nil {
                    continuation.resume(throwing: ReticulumError.resourceFailed("link request timeout"))
                }
            }
        }
    }

    /// Resume a pending `linkRequest` from an assembled Resource when possible.
    ///
    /// - Returns: `true` if a pending continuation was completed.
    private func completePendingLinkRequestIfNeeded(
        resourceData: Data,
        responseRequestId: Data?
    ) -> Bool {
        if let requestId = responseRequestId,
           let cont = pendingLinkRequests.removeValue(forKey: requestId) {
            // Packed RESPONSE Resource: msgpack [request_id, payload].
            // File responses may be raw bytes; fall back to whole body.
            if let unpacked = LinkRequestCodec.unpackResponse(resourceData) {
                cont.resume(returning: unpacked.payload)
            } else {
                cont.resume(returning: resourceData)
            }
            return true
        }
        return false
    }

    /// Open a Channel on an active link (creates one if needed).
    public func channel(on link: Link) async -> Channel {
        if let existing = await link.channel { return existing }
        let channel = Channel(link: link) { [weak self] packet in
            guard let self else { return }
            try await self.sendPacket(packet)
        }
        await link.attachChannel(channel)
        return channel
    }

    private func handleResourceAdvertisement(_ packet: Packet, link: Link) async {
        guard let plaintext = try? await link.decrypt(packet.data),
              let advertisement = try? ResourceAdvertisement.unpack(plaintext) else {
            logger.warning("Invalid resource advertisement")
            return
        }
        if advertisement.dataSize > maxResourceDeliveryBytes {
            logger.info("Rejecting resource over delivery limit \(advertisement.dataSize) bytes plaintext (max \(maxResourceDeliveryBytes))")
            if let encrypted = try? await link.encrypt(advertisement.hash) {
                let reject = Packet(
                    header: PacketHeader(
                        headerType: .type1,
                        propagationType: .broadcast,
                        destinationType: .link,
                        packetType: .data
                    ),
                    destinationHash: await link.linkId,
                    context: .resourceRCL,
                    data: encrypted
                )
                try? await sendPacket(reject)
            }
            return
        }
        if advertisement.totalSegments > 1, advertisement.segmentIndex > 1 {
            let expecting = await link.isExpectingSplitSegment(
                originalHash: advertisement.originalHash,
                segmentIndex: advertisement.segmentIndex
            )
            guard expecting else {
                logger.debug(
                    "Ignoring split resource ADV segment \(advertisement.segmentIndex)/\(advertisement.totalSegments) — not expected"
                )
                return
            }
        }
        let resource = await Resource.incoming(advertisement: advertisement, link: link) { [weak self] packet in
            guard let self else { return }
            try await self.sendPacket(packet)
        }
        await link.registerIncomingResource(resource)
        logger.info("resource incoming hash=\(advertisement.hash.prefix(4).hexEncodedString) parts=\(advertisement.partCount)")
        await resource.requestNext()
    }

    private func handleResourceRequest(_ packet: Packet, link: Link) async {
        guard let plaintext = try? await link.decrypt(packet.data) else { return }
        let hashOffset: Int
        if plaintext.first == ResourceConstants.hashmapExhausted {
            hashOffset = 1 + ResourceConstants.mapHashLength
        } else {
            hashOffset = 1
        }
        guard plaintext.count >= hashOffset + ResourceConstants.identityHashLength else { return }
        let hash = Data(plaintext.dropFirst(hashOffset).prefix(ResourceConstants.identityHashLength))
        if let resource = await link.outgoingResource(hash: hash) {
            await resource.handleRequest(plaintext)
        }
    }

    private func handleResourceHashmapUpdate(_ packet: Packet, link: Link) async {
        guard let plaintext = try? await link.decrypt(packet.data),
              plaintext.count > ResourceConstants.identityHashLength else { return }
        let hash = Data(plaintext.prefix(ResourceConstants.identityHashLength))
        let rest = Data(plaintext.dropFirst(ResourceConstants.identityHashLength))
        guard let decoded = try? MessagePackDecoder().decode(HashmapUpdateWire.self, from: rest) else { return }
        if let resource = await link.incomingResource(hash: hash) {
            await resource.hashmapUpdate(segment: decoded.segment, hashmapBytes: decoded.hashmap)
        }
    }

    private func handleResourceProof(_ packet: Packet) async {
        guard let link = activeLinks[packet.destinationHash] else { return }
        let hash = Data(packet.data.prefix(ResourceConstants.identityHashLength))
        if let resource = await link.outgoingResource(hash: hash) {
            await resource.validateProof(packet.data)
            if await resource.status == .complete {
                await outgoingResourceCallback?(resource, link)
                await link.removeResource(hash: hash, outgoing: true)
            }
        }
    }

    private struct HashmapUpdateWire: Decodable {
        let segment: Int
        let hashmap: Data

        init(from decoder: Decoder) throws {
            var container = try decoder.unkeyedContainer()
            self.segment = try container.decode(Int.self)
            self.hashmap = try container.decode(Data.self)
        }
    }

    // MARK: - Outgoing Announces

    /// Send an announce for a destination through all online interfaces.
    ///
    /// Creates a signed announce packet and sends it through each interface,
    /// respecting per-interface rate limits.
    ///
    /// - Parameters:
    ///   - destination: The destination to announce.
    ///   - appData: Optional app data (falls back to registered app data).
    /// - Throws: If announce creation or packing fails.
    public func sendAnnounce(for destination: Destination, appData: Data? = nil) async throws {
        let ratchet: Data? = emitRatchetAnnounces
            ? Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
            : nil
        let packet = try Announce.create(
            destination: destination,
            appData: appData ?? localAppData[destination.hash],
            ratchet: ratchet
        )
        let packedData = try packet.pack()
        let destHex = destination.hash.data.prefix(4).hexEncodedString

        var sentOn: [String] = []
        var rateLimitedOn: [String] = []
        var offlineOn: [String] = []
        var failedOn: [String] = []

        for interface in interfaces {
            let limiter = rateLimiters[interface.interfaceId]
            if let limiter, await !limiter.canSend() {
                rateLimitedOn.append(interface.interfaceId)
                continue
            }
            let online = await interface.isOnline
            guard online else {
                offlineOn.append(interface.interfaceId)
                logger.warning("sendAnnounce: \(destHex) -- interface \(interface.interfaceId) is offline; announce NOT transmitted there")
                continue
            }
            do {
                try await sendOnInterface(interface, packed: packedData)
                await limiter?.recordSend(packetSize: packedData.count)
                sentOn.append(interface.interfaceId)
            } catch {
                failedOn.append("\(interface.interfaceId)(\(error))")
                logger.warning("Failed to send announce on \(interface.interfaceId): \(error)")
            }
        }
        if sentOn.isEmpty {
            logger.warning("sendAnnounce: \(destHex) NOT TRANSMITTED -- offline=\(offlineOn) rateLimited=\(rateLimitedOn) failed=\(failedOn) (\(packedData.count) bytes)")
        } else {
            logger.info("sendAnnounce: \(destHex) sent on \(sentOn) (\(packedData.count) bytes)")
        }
    }

    // MARK: - Periodic Re-Announce

    /// Returns true if at least one registered interface currently reports `isOnline`.
    ///
    /// Used by `startReAnnounce` to defer the very first announce until a transport
    /// is actually capable of carrying bytes — without this, an announce issued
    /// before BLE finishes its scan/connect/detect handshake is silently dropped.
    public func hasAnyOnlineInterface() async -> Bool {
        for iface in interfaces {
            if await iface.isOnline { return true }
        }
        return false
    }

    /// Start periodic re-announce of all registered destinations.
    ///
    /// Behaviour:
    ///   1. Wait (up to `initialOnlineTimeout`) for at least one interface to come
    ///      online, polling every 1s. This avoids the BLE-not-yet-online race where
    ///      `sendAnnounce` would otherwise log "NOT TRANSMITTED" and lose the
    ///      first announce.
    ///   2. Send the first announce immediately on every local destination.
    ///   3. Loop: sleep `interval` seconds, send again.
    ///
    /// If no interface comes online within `initialOnlineTimeout`, the first
    /// announce is still attempted (so the warning surfaces in logs) and the
    /// periodic loop continues — a later online transition will be picked up
    /// by the next iteration.
    ///
    /// - Parameters:
    ///   - interval: Time between re-announces in seconds. Defaults to 1800 (30 minutes).
    ///   - initialOnlineTimeout: Max seconds to wait for an interface before the
    ///     first announce. Defaults to 60s.
    public func startReAnnounce(interval: TimeInterval = 1800, initialOnlineTimeout: TimeInterval = 60) async {
        reAnnounceTask?.cancel()
        reAnnounceTask = Task { [weak self] in
            guard let self else { return }

            // Phase 1: wait for at least one online interface, with a safety deadline.
            let deadline = Date().addingTimeInterval(initialOnlineTimeout)
            while !Task.isCancelled {
                if await self.hasAnyOnlineInterface() { break }
                if Date() >= deadline {
                    self.logger.warning("startReAnnounce: no interface came online within \(Int(initialOnlineTimeout))s; sending initial announce anyway (will log NOT TRANSMITTED)")
                    break
                }
                try? await Task.sleep(for: .seconds(1))
            }
            if Task.isCancelled { return }

            // Phase 2: initial announce on every local destination.
            for dest in await self.localDestinations {
                try? await self.sendAnnounce(for: dest)
            }

            // Phase 3: periodic re-announce.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled else { return }
                for dest in await self.localDestinations {
                    try? await self.sendAnnounce(for: dest)
                }
            }
        }
    }

    /// Stop periodic re-announce.
    public func stopReAnnounce() {
        reAnnounceTask?.cancel()
        reAnnounceTask = nil
    }

    /// Mark the path table dirty; disk write happens on the maintenance schedule (or shutdown).
    private func markPathTableDirty() {
        pathTableDirty = true
        // Interval 0: keep legacy “almost immediate” behavior for tests / special callers.
        if pathTablePersistInterval == 0 {
            Task { [weak self] in
                await self?.persistPathTableIfNeeded(force: true)
            }
        }
    }

    /// Periodic expiry + size cap + throttled JSON persist.
    private func startPathTableMaintenance() {
        pathTableMaintenanceTask?.cancel()
        guard storageDirectory != nil || pathTableMaxEntries > 0 else { return }
        let pruneEvery = pathTablePruneInterval
        pathTableMaintenanceTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(pruneEvery))
                guard !Task.isCancelled, let self else { return }
                await self.runPathTableMaintenance()
            }
        }
    }

    private func runPathTableMaintenance() async {
        let expired = await routingTable.removeExpired()
        var trimmed = 0
        if pathTableMaxEntries > 0 {
            trimmed = await routingTable.enforceMaxEntries(pathTableMaxEntries)
        }
        if expired > 0 || trimmed > 0 {
            pathTableDirty = true
            let size = await routingTable.count
            logger.debug(
                "Path table maintenance expired=\(expired) trimmed=\(trimmed) size=\(size)"
            )
        }
        await persistPathTableIfNeeded(force: false)
    }

    /// Write `destination_table.json` when dirty and the persist interval has elapsed.
    private func persistPathTableIfNeeded(force: Bool) async {
        guard storageDirectory != nil else { return }
        guard pathTableDirty || force else { return }
        let now = Date()
        if !force, pathTablePersistInterval > 0,
           now.timeIntervalSince(lastPathTablePersistAt) < pathTablePersistInterval
        {
            return
        }
        await routingTable.save(to: storageDirectory)
        pathTableDirty = false
        lastPathTablePersistAt = now
        let size = await routingTable.count
        logger.debug("Persisted path table (\(size) entries)")
    }

    /// Unix seconds packed in announce `random_hash[5..<10]` (Python `announce_emitted`).
    private static func announceEmitted(at randomHash: Data) -> UInt64 {
        guard randomHash.count >= 10 else { return 0 }
        return randomHash.subdata(in: 5..<10).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }

    // MARK: - Lifecycle

    /// Shut down the transport: stop re-announce, cancel all listeners, stop all interfaces.
    public func shutdown() async {
        stopReAnnounce()
        pathTableMaintenanceTask?.cancel()
        pathTableMaintenanceTask = nil

        for task in interfaceListenerTasks.values {
            task.cancel()
        }
        interfaceListenerTasks.removeAll()

        for interface in interfaces {
            await interface.stop()
        }
        // Final flush so a dirty table is not lost on clean stop.
        await persistPathTableIfNeeded(force: true)
    }
}

// MARK: - Data Hex String Extension

extension Data {
    /// Hex string representation for logging (e.g., "a1b2c3d4").
    var hexEncodedString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}
