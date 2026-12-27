## Queue rules and wall-clock bandwidth profiles, shared by session restore,
## Swift commands and the network worker. Rates here are always KiB/s.
import std/[json, strutils, times]
from std/unicode import runeLen, toLower, validateUtf8

type
  TransferPolicy* = object
    position*: int
    priority*, tags*: string
    downloadLimit*, uploadLimit*, seedMinutes*: int
    temporaryPauseUntil*, resumedDuringPause*: int
    temporaryLimitUntil*, temporaryDownload*, temporaryUpload*: int
    seedRatio*, seededSeconds*: float
    seedGoalMet*: bool
    protectLastSeed*: bool = true
    seedHealthyCopies*: int
    connectionLimit*, shareTarget*: int
    superSeeding*, shareMode*, trackerExchange*: bool
    customProtocols*: bool

  BandwidthProfile* = object
    name*: string
    days*, start*, finish*, download*, upload*: int

  SeedingDefaults* = object
    protectLastSeed*: bool = true
    seedRatio*: float
    seedMinutes*, seedHealthyCopies*: int

const
  # Never reinterpret a missing setting in an existing library as a
  # request for today's limits. The CLI shares the rate and peer settings.
  NewLibraryDefaults* = (downloads: "4", peers: "100", percent: "100", writers: 2)
  LegacyLibraryDefaults* = (downloads: "0", peers: "50", percent: "80", writers: 1)
  MaxTransferRate* = 10_000_000
  MaxSeedMinutes* = 5_256_000
  MaxHealthyCopies* = 16
  MaxQueueSize* = 100_000

func transferWeight*(p: TransferPolicy): int =
  case p.priority
  of "first": 12
  of "background": 1
  else: 4

proc updateTags*(tags, changes: string, remove = false): string =
  var labels, normalized: seq[string]
  for section, part in [tags, changes]:
    for tag in part.split(','):
      let label = tag.strip
      if label.len == 0: continue
      if label.len > 256 or label.validateUtf8 >= 0 or label.runeLen > 64 or
         label.find({'\x00'..'\x1f', '\x7f'}) >= 0:
        raise newException(ValueError, "Use up to 64 characters per tag and avoid control characters.")
      let key = label.toLower
      let i = normalized.find(key)
      if section == 1 and remove:
        if i >= 0:
          labels.delete(i)
          normalized.delete(i)
      elif i < 0:
        if labels.len >= 128: raise newException(ValueError, "A torrent can have up to 128 tags.")
        labels.add(label)
        normalized.add(key)
  labels.join(",")

proc requiredInt(node: JsonNode, key: string, minimum, maximum: int): int =
  if node == nil or node.kind != JObject or not node.hasKey(key) or node[key].kind != JInt:
    raise newException(ValueError, "Expected a whole number for " & key & ".")
  let n = node[key].getBiggestInt
  if n < minimum or n > maximum:
    raise newException(ValueError, "Use " & $minimum & " to " & $maximum & " for " & key & ".")
  int(n)

include ./temporary_policy

proc withLimits*(policy: TransferPolicy, node: JsonNode): TransferPolicy =
  ## Apply partial edits atomically, retaining untouched values for mixed selection.
  result = policy
  if node == nil or node.kind != JObject: raise newException(ValueError, "Invalid transfer limits.")
  if node.hasKey("downloadLimit") or node.hasKey("uploadLimit"):
    result.clearTemporaryLimit()
  if node.hasKey("downloadLimit"):
    result.downloadLimit = requiredInt(node, "downloadLimit", 0, MaxTransferRate)
  if node.hasKey("uploadLimit"):
    result.uploadLimit = requiredInt(node, "uploadLimit", 0, MaxTransferRate)
  if node.hasKey("connectionLimit"):
    result.connectionLimit = requiredInt(node, "connectionLimit", 0, high(int32).int)
  if node.hasKey("shareTarget"):
    result.shareTarget = requiredInt(node, "shareTarget", 0, 10000)
    if result.shareTarget == 1: raise newException(ValueError, "Choose a share target of at least two.")
  for name in ["superSeeding", "shareMode", "trackerExchange"]:
    if node.hasKey(name):
      if node[name].kind != JBool: raise newException(ValueError, "Expected a switch for " & name)
      case name
      of "superSeeding": result.superSeeding = node[name].getBool
      of "shareMode": result.shareMode = node[name].getBool
      else: result.trackerExchange = node[name].getBool
  if node.hasKey("seedMinutes"):
    result.seedMinutes = requiredInt(node, "seedMinutes", 0, MaxSeedMinutes)
  if node.hasKey("seedHealthyCopies"):
    result.seedHealthyCopies = requiredInt(node, "seedHealthyCopies", 0, MaxHealthyCopies)
  if node.hasKey("protectLastSeed"):
    if node["protectLastSeed"].kind != JBool:
      raise newException(ValueError, "Choose whether to protect the last seed.")
    result.protectLastSeed = node["protectLastSeed"].getBool
  if node.hasKey("seedRatio"):
    let ratio = node["seedRatio"].getFloat(-1)
    if not (ratio >= 0 and ratio <= 10_000):
      raise newException(ValueError, "Use a seed ratio from 0 to 10,000.")
    result.seedRatio = ratio
  # A manual resume after an automatic stop means keep sharing. Rearm
  # the stop only when the goal changes or is no longer satisfied.
  if result.seedRatio != policy.seedRatio or result.seedMinutes != policy.seedMinutes or
      result.seedHealthyCopies != policy.seedHealthyCopies:
    result.seedGoalMet = false

proc parseSeedingDefaults*(node: JsonNode): SeedingDefaults =
  ## Validate the same ranges as Transfer Limits. Defaults never inherit
  ## elapsed time, temporary limits, overrides or completion flags.
  if node == nil or node.kind != JObject or node.len != 4 or
      not node.hasKey("protectLastSeed") or not node.hasKey("seedRatio") or
      not node.hasKey("seedMinutes") or not node.hasKey("seedHealthyCopies"):
    raise newException(ValueError, "Check the seeding defaults.")
  let policy = TransferPolicy().withLimits(node)
  SeedingDefaults(protectLastSeed: policy.protectLastSeed, seedRatio: policy.seedRatio,
                  seedMinutes: policy.seedMinutes, seedHealthyCopies: policy.seedHealthyCopies)

func newTransfer*(defaults: SeedingDefaults, tags: string): TransferPolicy =
  TransferPolicy(tags: tags, protectLastSeed: defaults.protectLastSeed, seedRatio: defaults.seedRatio,
                 seedMinutes: defaults.seedMinutes, seedHealthyCopies: defaults.seedHealthyCopies)

proc parsePolicy*(node: JsonNode, position: int): TransferPolicy =
  # Older sessions have no switch. A Nim return slot may be zero-filled
  # without evaluating object field defaults, so set the migration explicitly.
  result.protectLastSeed = true
  result.position = position
  result.priority = "normal"
  if node == nil or node.kind != JObject: return
  result.position = clamp(node{"position"}.getInt(position), 0, MaxQueueSize)
  if node{"priority"}.getStr in ["first", "background"]:
    result.priority = node["priority"].getStr
  try: result.tags = updateTags("", node{"tags"}.getStr)
  except ValueError: discard
  let seconds = node{"seededSeconds"}.getFloat
  if seconds >= 0 and seconds <= 1e11: result.seededSeconds = seconds
  try: result = result.withLimits(node)
  except ValueError: discard
  result.restoreTemporary(node)
  # Older versions wrote a positive share target when the user saved
  # Peers > Options. Preserve those choices, including an explicit all-off.
  result.customProtocols = node{"customProtocols"}.getBool(
    result.superSeeding or result.shareMode or result.trackerExchange or result.shareTarget > 0)
  if result.seedRatio > 0 or result.seedMinutes > 0 or result.seedHealthyCopies > 0:
    result.seedGoalMet = node{"seedGoalMet"}.getBool(false)

proc parseSchedules*(text: string): seq[BandwidthProfile] =
  if text.len == 0: return
  if text.len > 65_536: raise newException(ValueError, "Reduce the number or size of schedules.")
  let list = parseJson(text)
  if list.kind != JArray or list.len > 128:
    raise newException(ValueError, "Use a list of up to 128 bandwidth schedules.")
  for row in list.items:
    let name = row{"name"}.getStr.strip
    if name.len == 0 or name.validateUtf8 >= 0 or name.runeLen > 128:
      raise newException(ValueError, "Give each schedule a name of up to 128 characters.")
    result.add(BandwidthProfile(name: name,
      days: requiredInt(row, "days", 1, 127),
      start: requiredInt(row, "start", 0, 1439),
      finish: requiredInt(row, "end", 0, 1439),
      download: requiredInt(row, "download", 0, MaxTransferRate),
      upload: requiredInt(row, "upload", 0, MaxTransferRate)))

func matches*(profile: BandwidthProfile, weekday, minute: int): bool =
  ## Half-open intervals. After midnight an overnight window belongs to
  ## the preceding day. Equal endpoints denote a full day from that time.
  var day = weekday
  if profile.start < profile.finish:
    if minute < profile.start or minute >= profile.finish: return false
  elif minute < profile.start:
    if minute >= profile.finish: return false
    day = (day + 6) mod 7
  (profile.days and (1 shl day)) != 0

proc currentProfile*(rules: openArray[BandwidthProfile], clock: DateTime): BandwidthProfile =
  for profile in rules:
    if profile.matches(ord(clock.weekday), clock.hour * 60 + clock.minute):
      return profile
