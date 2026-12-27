## Session-independent state shared by the queue and seeding policies.
import std/[json, times]

type
  UploadCalendar* = object
    day*: int
    today*, week*: float
    highWater: float

  DownloadStandby* = object
    progressAt*, since*, readySince*, lastAttempt*: float
    request*: int
    yielded*, ready*, forceWake*, grantedGrace*: bool
    draining*, cancellingDrain*: bool

const
  YieldAfter* = 90.0
  SilentAfter* = 2 * YieldAfter
  ReadyAfter* = 3.0
  ProbeInterval* = 300.0
  HealthyAfter* = 30.0
  ObservationLifetime* = 8.0

proc calendarDay*(clock: DateTime): int =
  ## Local calendar components, converted at midnight UTC for arithmetic.
  ## Dividing a local timestamp by 86400 would miss short/long DST days.
  int(dateTime(clock.year, clock.month, clock.monthday, zone = utc()).toTime.toUnix div 86400)

func weekOf(day: int): int =
  # Day zero was a Thursday. Each week starts on Monday.
  (day + 3) div 7

proc rollTo*(calendar: var UploadCalendar, day: int): bool {.discardable.} =
  if day == calendar.day: return false
  result = calendar.today > 0
  if weekOf(day) != weekOf(calendar.day):
    result = result or calendar.week > 0
    calendar.week = 0
  calendar.today = 0
  calendar.day = day

proc recordUpload*(calendar: var UploadCalendar, previous, total: float, day: int) =
  ## A pause, final flush or reordered sample can repeat an absolute count.
  ## Never reconstruct past activity from a transfer's lifetime counter.
  let delta = total - max(previous, calendar.highWater)
  if delta <= 0: return
  calendar.rollTo(day)
  calendar.today += delta
  calendar.week += delta
  calendar.highWater = total

proc restoreUploads*(entry: JsonNode, lifetime: float, day: int): UploadCalendar =
  result.highWater = lifetime
  result.day = day
  let saved = entry{"uploadDay"}.getInt(-1)
  if saved < 0 or saved > day or weekOf(saved) != weekOf(day): return
  let week = entry{"uploadedWeek"}.getFloat(0.0)
  let today = entry{"uploadedToday"}.getFloat(0.0)
  if week >= 0 and week <= lifetime:
    result.week = week
    if day == saved and today >= 0 and today <= week:
      result.today = today
