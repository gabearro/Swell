## Shared CLI and inspector categories for the transfer's bounded history.
## Do not expose socket messages, peer endpoints or URLs in the summary.
import std/[sets, strutils]
import cps/bittorrent/[client, peer]

type DhtFailures* = object
  resets*, timeouts*, refusals*, endpoints*: int

proc livePeerSource*(p: PeerConn): PeerSource {.inline.} =
  ## The connection's confirmed introduction takes precedence over its
  ## discovery source. A pending attempt is not proof of a successful route.
  when compiles(p.pendingIntroductions):
    if p.transport == ptUtp and p.introducedBy.len > 0: return srcHolepunch
    if p.source == srcHolepunch:
      return if p.inbound: srcIncoming else: srcUnknown
  p.source

proc peerClosureKind*(reason: string): string =
  let detail = reason.toLowerAscii
  if "reset by peer" in detail: "reset"
  elif "timed out" in detail or "timeout" in detail: "timeout"
  elif "refused" in detail: "refused"
  elif "already pending" in detail: "overlap"
  elif "handshake" in detail or "info hash" in detail: "handshake error"
  elif "closed" in detail: "closed"
  elif "read failed" in detail: "read error"
  else: "other"

when declared(DhtPeerDials):
  proc recentDhtFailures*(events: openArray[PeerRecord]): DhtFailures =
    ## Only count recognizable connection errors before establishment.
    ## A policy change, an introduction or an idle close is not a failed dial.
    var endpoints: HashSet[string]
    for event in events:
      if event.source != "DHT" or event.phase notin ["Connecting",
          "Encryption negotiation", "BitTorrent handshake", "Extension handshake"]: continue
      case peerClosureKind(event.detail)
      of "reset": inc result.resets
      of "timeout": inc result.timeouts
      of "refused": inc result.refusals
      else: continue
      endpoints.incl(event.endpoint)
    result.endpoints = endpoints.len
