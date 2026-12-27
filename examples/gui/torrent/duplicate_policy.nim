## A duplicate is a proposal, never a request to change an existing item.
## Only the main bridge holds the tier URLs. Swift receives display hosts.
import std/[json, sets, strutils, uri]
import cps/bittorrent/[client, tracker_exchange, magnet_fetch]

type DuplicateOffer* = ref object
  ticket*, id*: int
  key*, expectedV1*, expectedV2*: string
  proposed*, baseline*, merged*: seq[seq[string]]
  hosts*: seq[string]
  privateSource*, verified*: bool

proc publicSuggestions*(tiers: openArray[seq[string]]): seq[seq[string]] =
  var seen = initHashSet[string]()
  for tier in tiers:
    var row: seq[string]
    for url in tier:
      if seen.len >= MaxTrackerUrls: break
      # Keep the user's URL intact. Check WSS against the same conservative
      # path and authority rules as public HTTP(S) and UDP announces.
      if url.len notin 8..480: continue
      let checked = if url.startsWith("wss://"): "https://" & url[6..^1] else: url
      if not validTrackerUrl(checked, exchange = true) or
          not validPublicHost(parseUri(checked).hostname): continue
      if not seen.containsOrIncl(normalizedTrackerUrl(url)):
        row.add(url)
    if row.len > 0: result.add(move row)
    if seen.len >= MaxTrackerUrls: break

proc proposeTiers*(offer: DuplicateOffer, original: seq[seq[string]]) =
  offer.baseline = original
  offer.hosts.setLen(0)
  offer.merged.setLen(0)
  if offer.privateSource or not offer.verified: return
  var seen = initHashSet[string]()
  for tier in original:
    for url in tier: seen.incl(normalizedTrackerUrl(url))
  var combined = original
  for tier in offer.proposed:
    var row: seq[string]
    for url in tier:
      if seen.len >= MaxTrackerUrls: break
      if seen.containsOrIncl(normalizedTrackerUrl(url)): continue
      row.add(url)
      offer.hosts.add(parseUri(url).hostname)
    if row.len > 0: combined.add(move row)
  if offer.hosts.len == 0: return
  when declared(validateTrackerTiers):
    if validateTrackerTiers(combined):
      offer.merged = move combined
      return
  offer.hosts.setLen(0)

proc duplicateJSON*(offer: DuplicateOffer): string =
  if offer == nil: return ""
  $(%*{"ticket": offer.ticket, "id": offer.id, "hosts": offer.hosts,
       "privateTorrent": offer.privateSource, "verified": offer.verified})
