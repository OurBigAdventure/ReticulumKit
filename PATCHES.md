# ReticulumKit patches (RNode)

Vendored from [J-Krush/ReticulumKit](https://github.com/J-Krush/ReticulumKit) (`0.1.0` / `d718b875`) so RNode can align leaf-node routing with Python RNS (Crosstalk / MeshChat / Sideband).

These changes are intended to be upstreamed if they prove out on the mesh.

## Path table (`RoutingTable.swift`)

Python `Transport.inbound` does **not** keep the lowest hop count forever. It prefers a more recently **emitted** announce (`random_hash[5..<10]` unix seconds). A newer emission replaces the stored next-hop interface even when hops are worse; an older emission is ignored unless the path has expired (`PATHFINDER_E` = 1 week).

ReticulumKit previously replaced only when hops were strictly fewer, which could pin a stale hub interface.

## Path requests (`PathRequest.swift`)

Python `Transport.request_path` (non-transport client) addresses a PLAIN destination `rnstransport.path.request` and puts `targetHash(16) + tag(16)` in the payload. Hubs listen on that dest (`path_request_handler`).

ReticulumKit previously addressed the **target** hash with a 10-byte tag. Public TCP hubs therefore never treated our packets as path requests.

Inbound handling accepts both the Python control dest and the legacy “addressed to our LXMF dest” form.

## Egress interface (`Transport.sendPacket` / `establishLink`)

Python `Transport.outbound` sends SINGLE traffic on `path_table[dest][received_interface]`. Link requests, RTT, and teardown now prefer that interface (or the interface a proof arrived on) instead of flooding every online iface.

## HEADER_2 insert (`Packet.insertIntoTransport` / `Transport.sendPacket`)

Python `Transport.outbound` does **not** send HEADER_1 SINGLE packets across a multi-hop path. When `path_table[dest].hops > 1`, it rebuilds the wire as HEADER_2 TRANSPORT, inserts `next_hop` (`received_from` from the announce: HEADER_2 `transport_id`, else dest hash), and transmits on the learned interface. Hubs then fill `reverse_table` so opportunistic **delivery proofs** can return.

ReticulumKit stores `RouteEntry.nextHop` from announces. `sendPacket` wraps only when hops > 1 **and** nextHop is not the destination (HEADER_2 announce / hub id). Last-hop announces arrive as HEADER_1, so nextHop == dest; wrapping those with `transport_id` = peer is dropped by public TCP hubs. Those stay HEADER_1 so the hub inserts into transport. Hops == 1 stays HEADER_1. Packet hashable parts are unchanged so LXMF proof matching still works. **Link requests** now go through `sendPacket` as well (`establishLink`), matching Python outbound for LINKREQUEST.

## Inbound hops

Python `Transport.inbound` does `packet.hops += 1` before path-table insertion. ReticulumKit now does the same (`Packet.incrementingHops`) so stored hop counts match Crosstalk.

## Path invalidation

`Transport.dropPath` removes a dest from the table (Python `Reticulum.drop_path`). LXMFKit calls it on retry attempt `MAX_PATHLESS_TRIES+1` when a path exists but delivery has not succeeded, then requests a fresh path.

## Announce ratchets

`RouteEntry.ratchet` stores the 32-byte X25519 pub from HEADER context_flag announces. `Identity.encrypt(..., ratchetPublicKey:)` ECDHs against that key with HKDF salt = recipient identity hash (Python `Identity.encrypt`). LXMF opportunistic send uses the stored ratchet when present. `Announce.create(..., ratchet:)` emits context_flag = 1 when a ratchet is supplied; `Transport.setEmitRatchetAnnounces` toggles outbound emit (default off).

## Link identify

After an initiator sends LXMF on a new link, LXMRouter sends `Link.identify` (Python backchannel) so Crosstalk can map the link to our LXMF dest.

## IFAC (interface access codes)

Python `Transport.transmit` / `inbound` signs each frame with an identity derived from `network_name` + `passphrase` (HKDF salt `IFAC_SALT`), inserts a 9-byte tag after the 2-byte header, and XOR-masks header/payload (not the tag).

Inbound **re-signs** the unwrapped packet and compares the tag suffix. Apple CryptoKit Ed25519 is hedged (non-deterministic), so IFAC uses RFC 8032 signing via vendored [Monocypher](https://monocypher.org) (`CMonocypher` / `crypto_ed25519_sign`).

`Transport.addInterface(_:accessCode:)` wraps every egress path (data, announce, link proof, keepalive, path response). Packets with the IFAC flag set are dropped on interfaces without an access code. Public TCP hubs typically have IFAC off; RNode Network settings expose optional `network_name` / `passphrase`.

## Resource / Channel / Link.request

Chat images (JPEG ~180–400KB) exceed one Reticulum packet (MTU 500, link MDU 431). Python LXMF sends those as `RNS.Resource` on the link:

1. Encrypt `random4 + plaintext` with the link Token, split into SDU parts, advertise hashmap.
2. Receiver requests map hashes; parts use context `resource` (no second packet-layer encrypt).
3. Receiver decrypts the stream, proves with `SHA-256(plaintext + resource_hash)` (`RESOURCE_PRF`). There is no separate LXMF packet proof.

`Transport.sendResource` implements Resources with optional **bz2 auto-compress** (`Resource.outgoing(autoCompress:)`, `CBZip2`); inbound inflates when ADV compressed bit is set. Hash is always over **uncompressed** plaintext. Large hashmaps use the first ADV slice plus **RESOURCE_HMU** follow-on segments (Python `ResourceAdvertisement.HASHMAP_MAX_LEN`). Payloads over `MAX_EFFICIENT_SIZE` (1 MB) use size-split ADV with chained segments on the initiator and **split reassembly on the receiver** (`Link.splitResourceAssemblies`).

`Transport.setEmitRatchetAnnounces(_:)` (default off in the kit; **RNode enables** on start) adds an ephemeral X25519 ratchet to outgoing announces.

Advertisements are packed as a Python umsgpack map of 11 keys (`t d n h r o i l q f m`) with `q` present even when nil — omitting `q` makes Crosstalk tear down the link.

`Transport.linkRequest(on:path:payload:)` implements Python `Link.request` / RESPONSE (used by LXMFKit propagation `/get` sync and NomadNet `/page` / `/file`). Request ids match Python `Packet.getTruncatedHash()` of the REQUEST packet (not a hash of the plaintext body). Oversized replies and file bodies arrive as Resources with `is_response` + `request_id`; inbound completion resumes the pending `linkRequest` continuation. Hosts send oversized packed replies the same way when RESPONSE exceeds `Link.MDU`.

`LinkRequestCodec.packStringMap` / `unpackStringMap` and `packBinaryPayload` / `unpackBinaryPayload` support NomadNet form posts and page bodies.

`Transport.setMaxResourceDeliveryBytes` caps inbound assembled Resource size (LXMFKit sets 10 MB from PN app_data).

`Channel` packs `>HHH` envelopes (`PacketContext.channel`).

## Live voice / multi-app demux

`Transport.sendLinkData(on:plaintext:)` encrypts and sends a link DATA packet with `PacketContext.none` (Crosstalk `RNS.Packet(link, data).send()`), rejecting payloads larger than `LinkConstants.mdu`.

`onLinkData` appends to a callback list so LXMF and live-call demux can both observe traffic. `onResponderLinkEstablished` and `onLinkClosed` notify apps when inbound links are accepted or torn down (used by NomadLink `AudioCallManager` for `call.audio`).

## Not yet (leaf-client gaps)

- **Channel RING / retries** — basic send/receive only.
- **Transport-node forwarding** — full `reverse_table` mesh relay (out of leaf scope).

## Persistence

`Transport(storageDirectory:)` loads/saves `destination_table.json`. RNode stores this under Application Support `RNode/reticulum/`.
