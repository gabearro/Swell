## Included by transfer_policy.nim. A profile is a separate choice layered
## over the user's schedule and ordinary limits. Deadlines are Unix seconds,
## so a sleeping Mac and a closed app both consume the requested interval.
type
  BandwidthChoices* = object
    selected*, temporary*: string
    customDownload*, customUpload*: int
    pauseUntil*, limitUntil*: int

const BandwidthKeys* = ["unlimited", "balanced", "background", "custom"]

func defaultChoices*(): BandwidthChoices =
  BandwidthChoices(selected: "automatic", customDownload: 4096, customUpload: 512)

func namedProfile*(choices: BandwidthChoices, key: string): BandwidthProfile =
  case key
  of "unlimited": BandwidthProfile(name: "Unlimited")
  of "balanced": BandwidthProfile(name: "Balanced", download: 8192, upload: 1024)
  of "background": BandwidthProfile(name: "Background", download: 1024, upload: 128)
  of "custom": BandwidthProfile(name: "Custom", download: choices.customDownload, upload: choices.customUpload)
  else: raise newException(ValueError, "Choose an available bandwidth profile.")

func currentKey*(choices: BandwidthChoices): string =
  if choices.limitUntil > 0: choices.temporary else: choices.selected

func effectiveProfile*(choices: BandwidthChoices, schedule: BandwidthProfile): BandwidthProfile =
  let key = choices.currentKey
  if key in BandwidthKeys: choices.namedProfile(key) else: schedule

func automaticRates*(choices: var BandwidthChoices) =
  choices.selected = "automatic"
  choices.temporary = ""
  choices.limitUntil = 0

proc selectProfile*(choices: var BandwidthChoices, value: JsonNode) =
  let key = value{"key"}.getStr
  if key != "automatic" and key notin BandwidthKeys:
    raise newException(ValueError, "Choose an available bandwidth profile.")
  if value.hasKey("saveOnly") and
      (value["saveOnly"].kind != JBool or key != "custom" or not value.hasKey("download")):
    raise newException(ValueError, "Choose valid custom profile settings.")
  if value.hasKey("download") or value.hasKey("upload"):
    if key != "custom": raise newException(ValueError, "Only the custom profile can be edited.")
    let down = requiredInt(value, "download", 0, MaxTransferRate)
    let up = requiredInt(value, "upload", 0, MaxTransferRate)
    choices.customDownload = down
    choices.customUpload = up
    if value{"saveOnly"}.getBool: return
  choices.automaticRates()
  choices.selected = key

proc deadlineFor*(duration: string, clock: DateTime): int =
  case duration
  of "15m": result = clock.toTime.toUnix.int + 15 * 60
  of "1h": result = clock.toTime.toUnix.int + 60 * 60
  of "tomorrow":
    # Advance only the civil date. Carrying today's hour into tomorrow
    # can land in a late DST gap and normalize into the day after that.
    # Use UTC for date arithmetic, then resolve midnight in the local zone.
    let tomorrow = dateTime(clock.year, clock.month, clock.monthday, zone = utc()) +
                   initDuration(days = 1)
    result = dateTime(tomorrow.year, tomorrow.month, tomorrow.monthday,
                      zone = clock.timezone).toTime.toUnix.int
  else: raise newException(ValueError, "Choose 15 minutes, an hour or until tomorrow.")

func validDeadline(value, current: int): int =
  # Never perpetuate a corrupt far-future deadline from a session file.
  if value > current and value <= current + 48 * 3600: value else: 0

proc loadChoices*(node: JsonNode, current: int): BandwidthChoices =
  result = defaultChoices()
  if node == nil or node.kind != JObject: return
  let down = node{"customDownload"}.getInt(-1)
  let up = node{"customUpload"}.getInt(-1)
  let custom = down in 0..MaxTransferRate and up in 0..MaxTransferRate
  if custom:
    result.customDownload = down
    result.customUpload = up
  let selected = node{"selected"}.getStr
  if selected in BandwidthKeys and (selected != "custom" or custom): result.selected = selected
  result.pauseUntil = validDeadline(node{"pauseUntil"}.getInt, current)
  let temporary = node{"temporary"}.getStr
  if temporary in BandwidthKeys and (temporary != "custom" or custom):
    result.limitUntil = validDeadline(node{"limitUntil"}.getInt, current)
    if result.limitUntil > 0: result.temporary = temporary

func rememberDeadline*(next: var int, deadline: int) =
  if deadline > 0 and (next == 0 or deadline < next): next = deadline

func clearTemporaryLimit*(policy: var TransferPolicy) =
  policy.temporaryLimitUntil = 0
  policy.temporaryDownload = 0
  policy.temporaryUpload = 0

func activeRates*(policy: TransferPolicy): tuple[download, upload: int] =
  if policy.temporaryLimitUntil > 0: (policy.temporaryDownload, policy.temporaryUpload)
  else: (policy.downloadLimit, policy.uploadLimit)

func heldUntil*(policy: TransferPolicy, choices: BandwidthChoices): int =
  ## A manual Resume during Pause All overrides just this row. Remember
  ## which pause it overrides so the next Pause All includes it again.
  if policy.resumedDuringPause == choices.pauseUntil: policy.temporaryPauseUntil
  else: max(policy.temporaryPauseUntil, choices.pauseUntil)

proc restoreTemporary(policy: var TransferPolicy, node: JsonNode) =
  if node{"temporaryPauseUntil"}.getInt <= 0 and node{"temporaryLimitUntil"}.getInt <= 0 and
      node{"resumedDuringPause"}.getInt <= 0: return
  let current = getTime().toUnix.int
  policy.temporaryPauseUntil = validDeadline(node{"temporaryPauseUntil"}.getInt, current)
  policy.resumedDuringPause = validDeadline(node{"resumedDuringPause"}.getInt, current)
  let deadline = validDeadline(node{"temporaryLimitUntil"}.getInt, current)
  let down = node{"temporaryDownload"}.getInt(-1)
  let up = node{"temporaryUpload"}.getInt(-1)
  if deadline > 0 and down in 0..MaxTransferRate and up in 0..MaxTransferRate:
    policy.temporaryLimitUntil = deadline
    policy.temporaryDownload = down
    policy.temporaryUpload = up
