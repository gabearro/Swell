## The only inputs are synthetic descriptions and a disposable SQLite file.
import std/[monotimes, os, strutils, tempfiles, times]
from std/unicode import validateUtf8
import ../../examples/gui/torrent/dht_catalog

func key(id: int): string = repeat('a', 32) & toHex(id, 8).toLowerAscii

func fixture(id: int): DhtEntry =
  DhtEntry(infoHash: key(id), name: "Field Notes – archival edition #" & $id & ".tar.zst",
           size: 9_000_000_000'i64 + id, files: 1 + id mod 100, indexed: 1_700_000_000'i64 + id)

proc basic(path: string) =
  catalogClear(path)
  doAssert catalogCount(path) == 0 and catalogSearch(path, "").len == 0
  doAssert catalogMissing(path, @[key(2).toUpperAscii, "bad", key(2), key(1)]) == @[key(2), key(1)]
  doAssert not fileExists(path)

  var row = fixture(1)
  row.infoHash = row.infoHash.toUpperAscii
  row.v2Hash = repeat("BCDE", 16)
  row.name = "Café [Пример].v1.0 – 日本語 100%_edition"
  catalogStore(path, row)
  row.infoHash = row.infoHash.toLowerAscii
  row.v2Hash = row.v2Hash.toLowerAscii
  # Each call opens a new connection, just as on restart.
  doAssert catalogSearch(path, "  ") == @[row]
  doAssert catalogSearch(path, "日本語 CAFÉ ПРИМ") == @[row]
  doAssert catalogSearch(path, "100%_ [Пример].v1.") == @[row]
  doAssert catalogSearch(path, "Café missing").len == 0
  doAssert catalogSearch(path, "foo' OR 1=1 --").len == 0
  doAssert catalogSearch(path, row.infoHash.toUpperAscii) == @[row]
  doAssert catalogSearch(path, "BCdE") == @[row]
  doAssert catalogSearch(path, row.v2Hash) == @[row]
  doAssert catalogMissing(path, @[key(2), key(1), key(2).toUpperAscii, key(3)]) == @[key(2), key(3)]

  var replacement = row
  replacement.name = "Updated description"
  replacement.indexed += 10
  replacement.v2Hash = ""
  catalogStore(path, replacement)
  catalogStore(path, row)
  replacement.v2Hash = row.v2Hash
  doAssert catalogSearch(path, "") == @[replacement] and catalogCount(path) == 1

  var long = fixture(2)
  long.name = repeat('x', 510) & "🌎" & repeat("ü", 100)
  long.indexed = 0
  let before = getTime().toUnix
  catalogStore(path, long)
  let hit = catalogSearch(path, "", 1)[0]
  doAssert hit.infoHash == key(2) and hit.name == repeat('x', 510)
  doAssert hit.name.validateUtf8 < 0 and hit.indexed >= before

  for invalid in ["", " \t ", "broken\0name", "a\nb", "\xff"]:
    var bad = fixture(4)
    bad.name = invalid
    doAssertRaises(ValueError): catalogStoreBatch(path, [fixture(3), bad])
  var bad = fixture(4)
  bad.infoHash = repeat('g', 40)
  doAssertRaises(ValueError): catalogStore(path, bad)
  bad = fixture(4)
  bad.v2Hash = repeat('0', 40)
  doAssertRaises(ValueError): catalogStore(path, bad)
  bad = fixture(4)
  bad.size = -1
  doAssertRaises(ValueError): catalogStore(path, bad)
  bad = fixture(4)
  bad.files = 0
  doAssertRaises(ValueError): catalogStore(path, bad)
  doAssert catalogCount(path) == 2 and catalogMissing(path, @[key(3)]) == @[key(3)]
  doAssertRaises(ValueError): discard catalogSearch(path, repeat('x', 513))
  doAssertRaises(ValueError): discard catalogSearch(path, "1 2 3 4 5 6 7 8 9")
  catalogClear(path)
  catalogClear(path)
  doAssert catalogCount(path) == 0 and catalogSearch(path, "").len == 0
  echo "PASS: title and hash lookup, Unicode, punctuation, replacement, clipping, rollback and reset"

when compileOption("threads"):
  type Worker = tuple[path: string, offset: int]

  proc insertSome(work: Worker) {.thread.} =
    for i in 1..12:
      let item = fixture(work.offset + i)
      catalogStore(work.path, item)
      doAssert catalogMissing(work.path, @[item.infoHash]).len == 0
      doAssert catalogSearch(work.path, item.infoHash) == @[item]

  proc concurrent(path: string) =
    var workers: array[2, Thread[Worker]]
    for i in 0..1: createThread(workers[i], insertSome, (path, i * 100))
    joinThreads(workers)
    doAssert catalogCount(path) == 24
    echo "PASS: independent worker connections read and write a shared catalog"

proc scale(path: string) =
  const count = DhtCatalogLimit + 123
  var rows = newSeq[DhtEntry](count)
  for i in 1..count: rows[i - 1] = fixture(i)
  let start = getMonoTime()
  catalogStoreBatch(path, rows)
  let inserted = (getMonoTime() - start).inMilliseconds
  doAssert catalogCount(path) == DhtCatalogLimit
  doAssert catalogSearch(path, "", 1000).len == DhtResultLimit
  doAssert catalogSearch(path, "", 0).len == 0 and catalogSearch(path, "", -1).len == 0
  doAssert catalogSearch(path, "archive", 10).len == 0
  doAssert catalogSearch(path, "ARCHIVAL field", 1) == @[fixture(count)]
  doAssert catalogSearch(path, "NOTES #124.tar") == @[fixture(124)]
  doAssert catalogMissing(path, @[key(123), key(124), key(count)]) == @[key(123)]
  var batch = newSeq[string](1024)
  for i in 0..<batch.len: batch[i] = key(count - 511 + i)
  let checked = getMonoTime()
  doAssert catalogMissing(path, batch) == batch[512..^1]
  let lookup = (getMonoTime() - checked).inMicroseconds
  let scan = getMonoTime()
  for i in 1..5:
    doAssert catalogSearch(path, "edition #" & $(124+i) & ".tar") == @[fixture(124+i)]
  let elapsed = (getMonoTime() - scan).inMicroseconds div 5
  doAssert catalogSearch(path, key(124)) == @[fixture(124)]
  catalogStore(path, fixture(count + 1))
  doAssert catalogCount(path) == DhtCatalogLimit and catalogMissing(path, @[key(124)]) == @[key(124)]
  echo "PASS: ", DhtCatalogLimit, " retained; insert ", inserted, " ms, missing 1024 keys ", lookup,
    " us, rare query mean ", elapsed, " us"
  catalogClear(path)
  doAssert catalogCount(path) == 0

let root = createTempDir("cps-dht-catalog-", "")
try:
  basic(root / "nested" / "test.sqlite")
  when compileOption("threads"): concurrent(root / "shared.sqlite")
  scale(root / "large.sqlite")
finally:
  removeDir(root)
