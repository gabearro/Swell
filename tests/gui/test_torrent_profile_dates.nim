## Run in this test process only. No UI, session files or network runtime.
import std/[os, times]
import ../../examples/gui/torrent/transfer_policy

proc checkDate(start, expected: DateTime) =
  doAssert deadlineFor("tomorrow", start) == expected.toTime.toUnix, $start
  doAssert deadlineFor("15m", start) == start.toTime.toUnix + 900
  doAssert deadlineFor("1h", start) == start.toTime.toUnix + 3600

checkDate(dateTime(2026, mDec, 31, 23, 59, 59, zone = utc()),
          dateTime(2027, mJan, 1, zone = utc()))
checkDate(dateTime(2028, mFeb, 28, 23, 30, zone = utc()),
          dateTime(2028, mFeb, 29, zone = utc()))

when defined(posix):
  proc tzset() {.importc, header: "<time.h>".}
  proc useZone(zone: string) =
    putEnv("TZ", zone)
    tzset()

  useZone("America/Nuuk")
  # Saturday skips its last hour. A pause requested late on Friday must
  # still end at the start of Saturday, even when Saturday 23:30 is absent.
  let saturday = dateTime(2026, mMar, 28)
  let sunday = dateTime(2026, mMar, 29)
  doAssert (sunday - saturday).inHours == 23
  for hour in [22, 23]:
    for minute in [0, 30, 59]:
      checkDate(dateTime(2026, mMar, 27, hour, minute), saturday)
  checkDate(dateTime(2026, mMar, 28, 22, 30), sunday)

  useZone("America/New_York")
  checkDate(dateTime(2026, mMar, 8), dateTime(2026, mMar, 9))
  checkDate(dateTime(2026, mNov, 1), dateTime(2026, mNov, 2))

  useZone("America/Santiago")
  # Local midnight itself is missing. Resume at the first valid instant.
  checkDate(dateTime(2026, mSep, 5, 23, 30), dateTime(2026, mSep, 6, 1))

echo "PASS: local midnight, time changes and fixed-duration controls"
