## Tracker presentation is shared by the console and the local inspector.
## Paths, credentials and free-form tracker responses must not reach logs.
import std/[strutils, uri]
from std/net import isIpAddress
import cps/bittorrent/[client, tracker]

proc trackerHost*(parsed: Uri): string =
  let host = parsed.hostname.toLowerAscii
  if host.len in 1..253 and (host.allCharsInSet(Letters + Digits + {'.', '-', '_'}) or
      (':' in host and isIpAddress(host))):
    result = host

proc trackerOrigin*(url: string): string =
  # A private key can be in either the path or the query. Construct an
  # origin from validated components rather than trimming the input.
  if url.len == 0: return
  try:
    let parsed = parseUri(url)
    let scheme = parsed.scheme.toLowerAscii
    let host = trackerHost(parsed)
    if scheme notin ["https", "http", "udp", "ws", "wss"] or host.len == 0: return
    result = scheme & "://" & (if ':' in host: "[" & host & "]" else: host)
    if parsed.port.len in 1..5 and parsed.port.allCharsInSet(Digits) and
        parseInt(parsed.port) in 1..65535:
      result.add(":" & parsed.port)
  except ValueError:
    return ""

proc trackerErrorLabel*(message: string): string =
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

proc trackerProblem*(tr: TrackerRuntime): string =
  result = tr.errorText
  when compiles(tr.scrapeError):
    if tr.scrapeError.len > 0:
      if result.len > 0: result.add " · "
      result.add "Scrape failed — " & tr.scrapeError

func isWebTracker(url: string): bool =
  if url.len < 6 or url[0] notin {'w', 'W'}: return false
  let prefix = url[0 ..< 6].toLowerAscii
  prefix.startsWith("ws://") or prefix == "wss://"

proc waitingTrackerStatus*(url: string, privateTorrent, urlDataEnabled: bool,
                           webTorrentEnabled = false): string =
  ## A tracker without an active route has no announce in progress.
  if isWebTracker(url):
    return if privateTorrent or not webTorrentEnabled: "disabled" else: "pending"
  when declared(requiresTrackerUrlData):
    if not urlDataEnabled:
      try:
        if requiresTrackerUrlData(url): return "disabled"
      except ValueError:
        return "disabled"
  if privateTorrent: "standby" else: "pending"

proc trackerStatus*(client: TorrentClient, url, current: string, stopped: bool): string =
  if stopped: return "disabled"
  if isWebTracker(url):
    # A cached success must not appear active after a privacy/route change.
    when compiles(client.webTorrentEnabled()):
      if client.webTorrentEnabled():
        when compiles(client.webTrackerStandby(url)):
          if client.webTrackerStandby(url): return "standby"
        return if current.len > 0: current else: "pending"
    return "disabled"
  if current.len > 0: return current
  let urlDataEnabled = when compiles(client.config.disableTrackerUrlData):
                         not client.config.disableTrackerUrlData
                       else: true
  waitingTrackerStatus(url, client.isPrivate, urlDataEnabled)
