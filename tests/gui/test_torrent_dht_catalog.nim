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

proc discovery(path: string) =
  let now = 1_800_000_000'i64
  var batch: seq[DhtEntry]
  for i in 1..160:
    var row = fixture(i)
    row.indexed = now - (if i == 1: 8 * 86_400 elif i == 2: 90_000 else: 161 - i)
    if i == 1:
      row.size = 50_000_000_000
      row.paths = @["docs/仕様書.txt", "Media/Road_Map 100%.pdf", "invalid\npath"]
    batch.add(row)
  catalogStoreBatch(path, batch)
  doAssert catalogGrowth(path, now) == (day: 158, week: 159)
  doAssert catalogSearch(path, "archival", order = "size")[0].infoHash == key(1)
  doAssert catalogSearch(path, "archival", since = now - 1).len == 1
  doAssert catalogSearch(path, "Road_Map").len == 0
  let found = catalogSearch(path, "archival road_map 100%", includeFiles = true)
  doAssert found.len == 1 and found[0].matchingFile == "Media/Road_Map 100%.pdf"
  doAssert found[0].paths.len == 0 and found[0].pathsTruncated
  doAssert catalogSearch(path, "仕様", includeFiles = true)[0].matchingFile == "docs/仕様書.txt"
  doAssert catalogSearch(path, "invalid", includeFiles = true).len == 0
  var outdated = batch[0]
  dec outdated.indexed
  outdated.paths = @["stale.txt"]
  catalogStore(path, outdated)
  doAssert catalogSearch(path, "stale.txt", includeFiles = true).len == 0
  doAssert catalogSearch(path, "Road_Map", includeFiles = true).len == 1
  doAssertRaises(ValueError): discard catalogSearch(path, "", order = "size; DROP TABLE dht_catalog")
  doAssert catalogCandidates(path, key(500)).len == 0
  doAssert catalogCandidates(path, "no").len == 0
  doAssert catalogCandidates(path, key(1), now).len == 1
  catalogRecordEstimate(path, key(1), DhtEstimate(checked: now - 20, seeds: 20, replies: 1, peers: 2000))
  catalogRecordEstimate(path, key(2), DhtEstimate(checked: now - 10, seeds: 5, replies: 2, peers: 2))
  catalogRecordEstimate(path, key(3), DhtEstimate(checked: now - 7200, seeds: 100, replies: 1))
  catalogRecordEstimate(path, key(4), DhtEstimate(checked: now, observed: 400))
  catalogRecordEstimate(path, key(5), DhtEstimate(checked: now, replies: 2))
  catalogRecordEstimate(path, key(500), DhtEstimate(checked: now, replies: 2))
  doAssert catalogCount(path) == 160
  doAssert catalogSearch(path, "", order = "availability", now = now)[0].infoHash == key(1)
  let sorted = catalogSearch(path, "", order = "downloadability", now = now)
  doAssert sorted[0].infoHash == key(2) and sorted[1].infoHash == key(1) and sorted[2].infoHash == key(5)
  doAssert catalogCandidates(path, key(1), now).len == 0
  doAssert catalogCandidates(path, key(1), now + 10).len == 1
  catalogRecordEstimate(path, key(1), DhtEstimate(checked: now))
  let missed = catalogSearch(path, key(1))[0].estimate
  doAssert missed.checked == now and missed.measured == now - 20 and missed.seeds == 20
  catalogRecordEstimate(path, key(1), DhtEstimate(checked: now - 1, seeds: 40, replies: 1))
  doAssert catalogSearch(path, key(1))[0].estimate == missed
  catalogClear(path)
  var fresh = batch[0]
  fresh.paths = @[]
  catalogStore(path, fresh)
  doAssert catalogSearch(path, key(1))[0].estimate == DhtEstimate()
  doAssert catalogSearch(path, "Road_Map", includeFiles = true).len == 0
  echo "PASS: catalog-wide sorting, growth, file matches, estimate age, demand and unanswered refreshes"

proc upgrade(path: string) =
  # Create an authentic title-only SQLite file, independent of today's
  # persistence code. A read must not migrate or replace the old database.
  type LegacyDb {.importc: "sqlite3", header: "<sqlite3.h>", incompleteStruct.} = object
  proc openDb(path: cstring, db: ptr ptr LegacyDb): cint {.importc: "sqlite3_open", header: "<sqlite3.h>".}
  proc run(db: ptr LegacyDb, sql: cstring, callback, context, err: pointer): cint {.
    importc: "sqlite3_exec", header: "<sqlite3.h>".}
  proc closeDb(db: ptr LegacyDb): cint {.importc: "sqlite3_close", header: "<sqlite3.h>".}
  var db: ptr LegacyDb
  doAssert openDb(path.cstring, addr db) == 0
  let sql = """
    CREATE TABLE dht_catalog (
      hash TEXT UNIQUE NOT NULL, v2 TEXT NOT NULL, name TEXT NOT NULL, folded TEXT NOT NULL,
      size INTEGER NOT NULL, files INTEGER NOT NULL, indexed INTEGER NOT NULL,
      PRIMARY KEY(indexed, hash)) WITHOUT ROWID;
    INSERT INTO dht_catalog VALUES ('""" & key(1) & """','','Legacy','legacy',100,2,123);"""
  doAssert run(db, sql.cstring, nil, nil, nil) == 0
  doAssert closeDb(db) == 0
  let before = readFile(path)
  let old = catalogSearch(path, "legacy", order = "availability", includeFiles = true)
  doAssert old.len == 1 and old[0].estimate == DhtEstimate() and old[0].indexed == 123
  doAssert readFile(path) == before
  catalogRecordEstimate(path, key(1), DhtEstimate(checked: 1000, replies: 1, seeds: 3))
  catalogStore(path, fixture(2))
  doAssert catalogCount(path) == 2 and catalogSearch(path, "legacy")[0].estimate.seeds == 3
  echo "PASS: read old catalogs without mutation and preserve records on first estimate"

let root = createTempDir("cps-dht-catalog-", "")
try:
  basic(root / "nested" / "test.sqlite")
  discovery(root / "discovery.sqlite")
  upgrade(root / "upgrade.sqlite")
  when compileOption("threads"): concurrent(root / "shared.sqlite")
  scale(root / "large.sqlite")
finally:
  removeDir(root)
