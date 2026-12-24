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
  # BEP 24 reports belong only to the same selected tracker snapshot. An
  # observation is neither an address for routing nor an activity event.
  w.key("observations")
  w.beginArray()
  for index, row in rows:
    let ip = row.observedIp
    if ip.len notin 2..45 or not ip.allCharsInSet(HexDigits + {':', '.'}) or
        not isIpAddress(ip): continue
    w.beginObject()
    w.writeField("index", index)
    w.writeField("address", ip)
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
