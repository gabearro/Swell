## Selected Trackers inspector only. This report never enters a session,
## the library rows, or the user's editable tracker list.
when declared(TrackerExchangeStats):
  type ExchangeReport = TrackerExchangeStats
else:
  # Older engines have no counters. Keep the same shape and report unavailable.
  type ExchangeReport = object
    enabled, available: bool
    advertisedPeers, negotiatedPeers, shareableUrls, activeUrls, successfulUrls: int
    messagesSent, messagesReceived, urlsSent, urlsReceived, urlsAccepted, urlsRejected: int
    invalidMessages: int
    lastActivity: float
    lastPeer: string
    recent: seq[tuple[time: float, action, peer, url, reason: string, count: int]]

proc trackerOrigin(url: string): string =
  # A private key can be in either the path or the query. Construct an
  # origin from validated components rather than trimming the input.
  if url.len == 0: return
  try:
    let parsed = parseUri(url)
    let scheme = parsed.scheme.toLowerAscii
    let host = trackerHost(parsed)
    if scheme notin ["https", "http", "udp"] or host.len == 0: return
    result = scheme & "://" & (if ':' in host: "[" & host & "]" else: host)
    if parsed.port.len in 1..5 and parsed.port.allCharsInSet(Digits) and
        parseInt(parsed.port) in 1..65535:
      result.add(":" & parsed.port)
  except ValueError:
    return ""

proc trackerErrorLabel(message: string): string =
  # A remote tracker may repeat an entire request in its failure reason.
  # Keep common errors actionable without emitting arbitrary server text.
  if message.len == 0: return
  let detail = message[0 ..< min(message.len, 256)].toLowerAscii
  let failure = if detail.startsWith("scrape failed"): "Scrape failed" else: "Announce failed"
  if "upgrade cps-tls" in detail: return "HTTPS requires cps-tls 2.0.2 or newer."
  if "udp trackers are disabled by the proxy" in detail: return "The proxy does not support UDP trackers."
  if "proxy" in detail: return failure & " · Proxy connection failed"
  if "certificate" in detail or "tls" in detail: return failure & " · TLS connection failed"
  if "dns" in detail or "resolve" in detail: return failure & " · Host lookup failed"
  if "timed out" in detail or "timeout" in detail: return failure & " · Timed out"
  if "connection" in detail: return failure & " · Could not connect"
  if "scrape failed" in detail and not detail.startsWith("scrape failed"): return "Announce and scrape failed"
  failure

proc exchangeEndpoint(address: string): string =
  # Numeric endpoints only, in the same form as PeerInfo.address.
  if address.len notin 3..56: return
  let colon = address.rfind(':')
  if colon <= 0 or address.len - colon notin 2..6: return
  let port = address[colon+1..^1]
  if not port.allCharsInSet(Digits) or parseInt(port) notin 1..65535: return
  let ip = if address[0] == '[' and address[colon-1] == ']': address[1 ..< colon-1]
           else: address[0 ..< colon]
  if isIpAddress(ip): result = formatPeerAddr(ip, parseInt(port).uint16)

proc encodeExchangeReport(id: int, stats: ExchangeReport, rows: openArray[RawTrackerData]): string =
  var w = initJsonWriter(768 + stats.recent.len * 140)
  w.beginObject()
  w.writeField("torrentId", id)
  w.writeField("enabled", stats.enabled)
  w.writeField("available", stats.available)
  w.writeField("advertisedPeers", stats.advertisedPeers)
  w.writeField("negotiatedPeers", stats.negotiatedPeers)
  w.writeField("shareableUrls", stats.shareableUrls)
  w.writeField("activeUrls", stats.activeUrls)
  w.writeField("successfulUrls", stats.successfulUrls)
  w.writeField("messagesSent", stats.messagesSent)
  w.writeField("messagesReceived", stats.messagesReceived)
  w.writeField("urlsSent", stats.urlsSent)
  w.writeField("urlsReceived", stats.urlsReceived)
  w.writeField("urlsAccepted", stats.urlsAccepted)
  w.writeField("urlsRejected", stats.urlsRejected)
  w.writeField("invalidMessages", stats.invalidMessages)
  w.writeField("lastActivity", stats.lastActivity)
  w.writeField("lastPeer", exchangeEndpoint(stats.lastPeer))
  w.key("recent")
  w.beginArray()
  for item in stats.recent:
    if item.action notin ["sent", "received", "accepted", "rejected", "announced", "failed"]: continue
    let origin = if item.action in ["accepted", "announced", "failed"]: trackerOrigin(item.url) else: ""
    let reason = if item.reason.len <= 160 and item.reason.allCharsInSet(Letters + {' ', '-', ','}):
                   item.reason
                 else: ""
    w.beginObject()
    w.writeField("time", item.time)
    w.writeField("action", item.action)
    w.writeField("peer", exchangeEndpoint(item.peer))
    w.writeField("url", origin)
    w.writeField("reason", reason)
    w.writeField("count", item.count)
    w.endObject()
  w.endArray()
  # Index the exact same ordered snapshot. Different tracker paths can
  # legitimately have an identical redacted origin.
  w.key("suggestions")
  w.beginArray()
  for index, row in rows:
    if row.source != "Peer Exchange": continue
    w.beginObject()
    w.writeField("index", index)
    w.writeField("peer", exchangeEndpoint(row.contributor))
    w.writeField("verified", row.exchangeVerified)
    w.endObject()
  w.endArray()
  w.endObject()
  w.finish()

proc liveExchangeReport(id: int, client: TorrentClient, rows: openArray[RawTrackerData]): string =
  when declared(trackerExchangeStats):
    encodeExchangeReport(id, client.trackerExchangeStats(), rows)
  else: ""

proc visibleExchangeReport(ts: ptr TorrentState): string =
  if ts == nil or detailMask(gDetailTab) != dmTrackers: return
  if ts.clientActive and not ts.paused and not ts.pausePending and ts.trackerExchangeReport.len > 0:
    return ts.trackerExchangeReport
  let policy = effectiveProtocolPolicy(ts[])
  encodeExchangeReport(ts.id, ExchangeReport(enabled: policy.trackerExchange and not ts.protocol.isPrivate), [])
