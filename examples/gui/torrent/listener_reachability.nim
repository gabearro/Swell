## Passive evidence for the shared peer sockets. A router lease is never a
## successful test. A lack of incoming traffic is never a failed test.
import cps/io/nat
import cps/bittorrent/peer
from cps/bittorrent/holepunch import DefaultExpectedSec
from cps/bittorrent/tracker_exchange import publicTrackerAddress
from cps/bittorrent/utils import unmapIpv4, parseIpv6Words

type
  ListenerFamily* = enum ipv4Peers, ipv6Peers
  ListenerPath* = enum lpOff, lpUnknown, lpListening, lpMissing
  PeerReach* = enum prOff, prUnverified, prConfirmed, prUnreachable
  ListenerBindings* = object
    ports*: array[MappingProto, uint16]
    paths*: array[ListenerFamily, array[MappingProto, ListenerPath]]
    localV6*: string
  PeerReachability* = array[ListenerFamily, array[MappingProto, PeerReach]]
  ListenerEvidence* = object
    bindings: ListenerBindings
    since, newest: array[ListenerFamily, array[MappingProto, float]]
    wanIp: string
    lastCheck: float

const ReachWindow* = 600.0

proc invalidate*(evidence: var ListenerEvidence, family: ListenerFamily,
                 proto: MappingProto, now: float) =
  evidence.since[family][proto] = now
  evidence.newest[family][proto] = 0

proc configure*(evidence: var ListenerEvidence, bindings: ListenerBindings, now: float) =
  for family in ListenerFamily:
    for proto in MappingProto:
      if evidence.lastCheck == 0 or evidence.bindings.ports[proto] != bindings.ports[proto] or
          evidence.bindings.paths[family][proto] != bindings.paths[family][proto] or
          (family == ipv6Peers and evidence.bindings.localV6 != bindings.localV6):
        evidence.invalidate(family, proto, now)
  evidence.bindings = bindings
  evidence.lastCheck = now

proc setWanAddress*(evidence: var ListenerEvidence, ip: string, now: float) =
  if ip == evidence.wanIp: return
  for proto in MappingProto: evidence.invalidate(ipv4Peers, proto, now)
  evidence.wanIp = ip

proc samePrefix(a, b: string): bool =
  # A device on the local /64 may have a globally routable address.
  if b.len == 0: return false
  try:
    let remote = parseIpv6Words(a)
    let local = parseIpv6Words(b)
    for i in 0..3:
      if remote[i] != local[i]: return false
    return true
  except ValueError:
    return true # Don't infer external reachability from ambiguous addresses.

proc observe*(evidence: var ListenerEvidence, peer: PeerConn, now: float) =
  # Only completed incoming BitTorrent handshakes count. Exclude ICE, dial
  # races, replacement streams and BEP 55 even when a SYN beat its CONNECT.
  if not peer.inbound or peer.source != srcIncoming or peer.transport notin {ptTcp, ptUtp} or
      not peer.handshakeComplete or peer.handshakeAt <= 0 or peer.handshakeAt > now or
      peer.reconnectedAt > 0 or peer.requireIntroduction or peer.duringRendezvous or
      peer.pendingIntroductions.len != 0 or peer.introducedBy.len != 0: return
  let udp = peer.transport == ptUtp
  let proto = if udp: mpUdp else: mpTcp
  let started = if udp and peer.incomingSynAt > 0: peer.incomingSynAt else: peer.connectedAt
  if started <= 0 or started > now or now - started >= ReachWindow or
      (udp and now - started < DefaultExpectedSec): return
  let ip = unmapIpv4(peer.ip)
  let family = if ':' in ip: ipv6Peers else: ipv4Peers
  if evidence.bindings.paths[family][proto] != lpListening or
      started < evidence.since[family][proto] or started <= evidence.newest[family][proto]:
    return
  if not publicTrackerAddress(ip) or ip == evidence.wanIp: return
  if family == ipv6Peers and samePrefix(ip, evidence.bindings.localV6): return
  # Never refresh a result just because the same connection remains active.
  evidence.newest[family][proto] = started

proc reachability*(evidence: var ListenerEvidence, now: float): PeerReachability =
  for family in ListenerFamily:
    for proto in MappingProto:
      if now < evidence.lastCheck: evidence.invalidate(family, proto, now)
      let seen = evidence.newest[family][proto]
      result[family][proto] = case evidence.bindings.paths[family][proto]
        of lpOff: prOff
        of lpMissing: prUnreachable
        of lpUnknown: prUnverified
        of lpListening:
          if seen > 0 and now >= seen and now - seen < ReachWindow: prConfirmed
          else: prUnverified
  evidence.lastCheck = now

proc peerSummary*(pair: array[MappingProto, PeerReach]): string =
  const label = ["off", "unverified", "confirmed", "unreachable (no listener)"]
  if pair[mpTcp] == pair[mpUdp]:
    return "TCP and UDP " & label[pair[mpTcp].ord]
  "TCP " & label[pair[mpTcp].ord] & " · UDP " & label[pair[mpUdp].ord]
