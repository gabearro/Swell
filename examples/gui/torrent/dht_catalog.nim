## Local descriptions only. The caller must verify metadata and exclude private
## torrents before constructing an entry. Call on a blocking worker, never on
## the network reactor. No handles or pointers survive an operation.
import std/[algorithm, os, sets, strutils, times]
from std/unicode import toLower, validateUtf8

type
  DhtEstimate* = object
    ## An unanswered refresh must never turn a known count into zero.
    checked*, measured*: int64
    seeds*, peers*, replies*, observed*: int

  DhtEntry* = object
    name*, infoHash*, v2Hash*: string
    size*: int64
    files*: int
    indexed*: int64  ## Unix seconds, filled on insert when zero.
    estimate*: DhtEstimate
    paths*: seq[string]  ## Write only. A result includes only a matching path.
    matchingFile*: string
    pathsTruncated*: bool

const
  DhtCatalogLimit* = 50_000
  DhtResultLimit* = 100
  DhtPathByteLimit* = 4096
  DhtEstimateLifetime* = 3600
  MaxNameBytes = 512

# Use the platform SQLite library without requiring a Nimble database driver.
{.passL: "-lsqlite3".}
const header = "<sqlite3.h>"
type
  Sqlite {.importc: "sqlite3", header: header, incompleteStruct.} = object
  Statement {.importc: "sqlite3_stmt", header: header, incompleteStruct.} = object
  Db = ptr Sqlite
  Stmt = ptr Statement
  Destructor = proc(p: pointer) {.cdecl.}

{.push importc, cdecl, header: header, gcsafe, raises: [].}
proc sqlite3_open_v2(path: cstring, db: ptr Db, flags: cint, vfs: cstring): cint
proc sqlite3_close(db: Db): cint
proc sqlite3_busy_timeout(db: Db, ms: cint): cint
proc sqlite3_errmsg(db: Db): cstring
proc sqlite3_extended_errcode(db: Db): cint
proc sqlite3_exec(db: Db, sql: cstring, callback, context: pointer, error: ptr cstring): cint
proc sqlite3_prepare_v2(db: Db, sql: cstring, len: cint, stmt: ptr Stmt, tail: ptr cstring): cint
proc sqlite3_finalize(stmt: Stmt): cint
proc sqlite3_bind_text(stmt: Stmt, i: cint, s: cstring, len: cint, free: Destructor): cint
proc sqlite3_bind_int64(stmt: Stmt, i: cint, n: int64): cint
proc sqlite3_reset(stmt: Stmt): cint
proc sqlite3_changes(db: Db): cint
proc sqlite3_step(stmt: Stmt): cint
proc sqlite3_column_int64(stmt: Stmt, i: cint): int64
proc sqlite3_column_text(stmt: Stmt, i: cint): cstring
{.pop.}
var transient {.importc: "SQLITE_TRANSIENT", header: header.}: Destructor

proc check(db: Db, rc: cint) =
  if rc != 0:
    let message = if db == nil: "Cannot open database"
                  else: $sqlite3_errmsg(db) & " (" & $sqlite3_extended_errcode(db) & ")"
    raise newException(IOError, "DHT catalog: " & message)

proc exec(db: Db, sql: string) =
  db.check(sqlite3_exec(db, sql.cstring, nil, nil, nil))

proc prepare(db: Db, sql: string): Stmt =
  db.check(sqlite3_prepare_v2(db, sql.cstring, -1, addr result, nil))

proc step(db: Db, stmt: Stmt): bool =
  let rc = sqlite3_step(stmt)
  case rc
  of 100: true   # SQLITE_ROW
  of 101: false  # SQLITE_DONE
  else:
    db.check(rc)
    false

proc put(db: Db, stmt: Stmt, i: cint, value: string) =
  db.check(sqlite3_bind_text(stmt, i, value.cstring, value.len.cint, transient))

proc put(db: Db, stmt: Stmt, i: cint, value: int64) =
  db.check(sqlite3_bind_int64(stmt, i, value))

proc hasTable(db: Db, name: string): bool =
  let stmt = db.prepare("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?")
  defer: discard sqlite3_finalize(stmt)
  db.put(stmt, 1, name)
  db.step(stmt)

proc openCatalog(path: string, create = false): Db =
  if path.len == 0 or '\0' in path: raise newException(ValueError, "Invalid DHT catalog path")
  let fresh = not fileExists(path)
  if fresh:
    if not create: return nil
    if path.parentDir.len > 0: createDir(path.parentDir)
  # Open existing files with READWRITE so SQLite can recover an interrupted
  # write on the next search. Only a store may create the catalog.
  let flags = if create: 2 or 4 else: 2
  try:
    let rc = sqlite3_open_v2(path.cstring, addr result, flags.cint, nil)
    result.check(rc)
    when defined(posix):
      if fresh: setFilePermissions(path, {fpUserRead, fpUserWrite})
    result.check(sqlite3_busy_timeout(result, 3000))
    if not create and not result.hasTable("dht_catalog"):
      discard sqlite3_close(result)
      result = nil
  except CatchableError:
    discard sqlite3_close(result)
    raise

func validHash(hash: string, digits: int): bool =
  hash.len == digits and hash.allCharsInSet(HexDigits)

proc title(text: string): string =
  let clean = text.strip
  if clean.len == 0 or clean.validateUtf8 >= 0 or clean.find({'\0'..'\x1f', '\x7f'}) >= 0:
    raise newException(ValueError, "Invalid DHT catalog title")
  if clean.len <= MaxNameBytes: return clean
  var n = MaxNameBytes
  while n > 0 and (ord(clean[n]) and 0xc0) == 0x80: dec n
  clean[0..<n]

proc createDetails(db: Db) =
  # Older indexes are readable without migration. Extend them only when
  # there is something to write. The title scan stays independent of paths.
  db.exec("""
    CREATE TABLE IF NOT EXISTS dht_files (
      hash TEXT PRIMARY KEY REFERENCES dht_catalog(hash) ON DELETE CASCADE,
      paths TEXT NOT NULL, folded TEXT NOT NULL, partial INTEGER NOT NULL
    ) WITHOUT ROWID;
    CREATE TABLE IF NOT EXISTS dht_health (
      hash TEXT PRIMARY KEY REFERENCES dht_catalog(hash) ON DELETE CASCADE,
      checked INTEGER NOT NULL, measured INTEGER NOT NULL,
      seeds INTEGER NOT NULL, peers INTEGER NOT NULL, replies INTEGER NOT NULL,
      observed INTEGER NOT NULL
    ) WITHOUT ROWID;
  """)

proc catalogStoreBatch*(path: string, entries: openArray[DhtEntry]) =
  ## One transaction keeps a batch and its retention bound atomic. Closing an
  ## uncommitted connection rolls the batch back, including failed validation.
  if entries.len == 0: return
  let db = openCatalog(path, create = true)
  defer: discard sqlite3_close(db)
  # Cluster descriptions by time. A newest-first keyword scan walks the table
  # itself instead of doing a separate row lookup for every timestamp.
  db.exec("""
    PRAGMA foreign_keys=ON;
    BEGIN IMMEDIATE;
    CREATE TABLE IF NOT EXISTS dht_catalog (
      hash TEXT UNIQUE NOT NULL, v2 TEXT NOT NULL, name TEXT NOT NULL, folded TEXT NOT NULL,
      size INTEGER NOT NULL, files INTEGER NOT NULL, indexed INTEGER NOT NULL,
      PRIMARY KEY(indexed, hash)) WITHOUT ROWID;
  """)
  db.createDetails()
  let files = db.prepare("""
    INSERT INTO dht_files (hash, paths, folded, partial) VALUES (?,?,?,?)
    ON CONFLICT(hash) DO UPDATE SET
      paths=excluded.paths, folded=excluded.folded, partial=excluded.partial
  """)
  defer: discard sqlite3_finalize(files)
  let insert = db.prepare("""
    INSERT INTO dht_catalog (hash, v2, name, folded, size, files, indexed) VALUES (?,?,?,?,?,?,?)
    ON CONFLICT(hash) DO UPDATE SET
      v2=CASE WHEN excluded.v2='' THEN v2 ELSE excluded.v2 END,
      name=excluded.name, folded=excluded.folded, size=excluded.size, files=excluded.files,
      indexed=excluded.indexed WHERE excluded.indexed >= indexed
  """)
  defer: discard sqlite3_finalize(insert)
  let now = getTime().toUnix
  for item in entries:
    if not validHash(item.infoHash, 40) or (item.v2Hash.len > 0 and not validHash(item.v2Hash, 64)) or
        item.size < 0 or item.files < 1 or item.indexed < 0:
      raise newException(ValueError, "Invalid DHT catalog entry")
    let name = title(item.name)
    db.put(insert, 1, item.infoHash.toLowerAscii)
    db.put(insert, 2, item.v2Hash.toLowerAscii)
    db.put(insert, 3, name)
    db.put(insert, 4, name.toLower)
    db.put(insert, 5, item.size)
    db.put(insert, 6, item.files.int64)
    db.put(insert, 7, if item.indexed == 0: now else: item.indexed)
    discard db.step(insert)
    db.check(sqlite3_reset(insert))
    if (item.paths.len > 0 or item.pathsTruncated) and sqlite3_changes(db) > 0:
      var paths = ""
      var partial = item.pathsTruncated
      for name in item.paths:
        if name.len == 0 or name.len + paths.len + 1 > DhtPathByteLimit or
            name.find({'\0'..'\x1f', '\x7f'}) >= 0 or name.validateUtf8 >= 0:
          partial = true
          continue
        if paths.len > 0: paths.add('\n')
        paths.add(name)
      db.put(files, 1, item.infoHash.toLowerAscii)
      db.put(files, 2, paths)
      db.put(files, 3, paths.toLower)
      db.put(files, 4, ord(partial).int64)
      discard db.step(files)
      db.check(sqlite3_reset(files))
  # Delete just the overrun using the oldest end of the time index.
  db.exec("""DELETE FROM dht_catalog WHERE hash IN
    (SELECT hash FROM dht_catalog ORDER BY indexed, hash
      LIMIT MAX(0,(SELECT COUNT(*) FROM dht_catalog)-""" & $DhtCatalogLimit & ")); COMMIT;")

proc catalogStore*(path: string, entry: DhtEntry) =
  catalogStoreBatch(path, [entry])

proc catalogCount*(path: string): int =
  let db = openCatalog(path)
  if db == nil: return 0
  defer: discard sqlite3_close(db)
  let stmt = db.prepare("SELECT COUNT(*) FROM dht_catalog")
  defer: discard sqlite3_finalize(stmt)
  if db.step(stmt): result = sqlite3_column_int64(stmt, 0).int

proc catalogGrowth*(path: string, now = getTime().toUnix): tuple[day, week: int] =
  let db = openCatalog(path)
  if db == nil: return
  defer: discard sqlite3_close(db)
  let stmt = db.prepare("""
    SELECT COUNT(*), COUNT(CASE WHEN indexed>=? THEN 1 END)
    FROM dht_catalog WHERE indexed BETWEEN ? AND ?
  """)
  defer: discard sqlite3_finalize(stmt)
  db.put(stmt, 1, now - 86_400)
  db.put(stmt, 2, now - 7 * 86_400)
  db.put(stmt, 3, now)
  if db.step(stmt):
    result.week = sqlite3_column_int64(stmt, 0).int
    result.day = sqlite3_column_int64(stmt, 1).int

proc catalogClear*(path: string) =
  let db = openCatalog(path)
  if db == nil: return
  defer: discard sqlite3_close(db)
  db.exec("PRAGMA secure_delete=ON; PRAGMA foreign_keys=ON; DELETE FROM dht_catalog; VACUUM;")

proc catalogMissing*(path: string, hashes: seq[string]): seq[string] =
  ## Reuse one indexed lookup and one read snapshot across the batch.
  ## Return valid, distinct lowercase DHT keys in first-seen order.
  if hashes.len == 0: return
  let db = openCatalog(path)
  defer: discard sqlite3_close(db)
  var lookup: Stmt
  if db != nil:
    db.exec("BEGIN")
    lookup = db.prepare("SELECT 1 FROM dht_catalog WHERE hash=?")
  defer: discard sqlite3_finalize(lookup)
  var seen: HashSet[string]
  for raw in hashes:
    if not validHash(raw, 40): continue
    let hash = raw.toLowerAscii
    if seen.containsOrIncl(hash): continue
    if db != nil:
      db.put(lookup, 1, hash)
      let found = db.step(lookup)
      db.check(sqlite3_reset(lookup))
      if found: continue
    result.add(hash)

proc catalogRecordEstimate*(path, hash: string, value: DhtEstimate) =
  ## A concurrent eviction or Clear must never recreate an entry. Store
  ## aggregates only, with distinct times for attempts and useful results.
  if not hash.validHash(40) or value.checked <= 0 or value.seeds < 0 or
      value.peers < 0 or value.replies < 0 or value.observed < 0 or
      (value.replies == 0 and (value.seeds > 0 or value.peers > 0)):
    raise newException(ValueError, "Invalid DHT swarm estimate")
  let db = openCatalog(path)
  if db == nil: return
  defer: discard sqlite3_close(db)
  db.exec("PRAGMA foreign_keys=ON; BEGIN IMMEDIATE;")
  db.createDetails()
  let insert = db.prepare("""
    INSERT INTO dht_health(hash, checked, measured, seeds, peers, replies, observed)
    SELECT hash,?,?,?,?,?,? FROM dht_catalog WHERE hash=?
    ON CONFLICT(hash) DO UPDATE SET
      checked=excluded.checked,
      measured=CASE WHEN excluded.measured>0 THEN excluded.measured ELSE measured END,
      seeds=CASE WHEN excluded.measured>0 THEN excluded.seeds ELSE seeds END,
      peers=CASE WHEN excluded.measured>0 THEN excluded.peers ELSE peers END,
      replies=CASE WHEN excluded.measured>0 THEN excluded.replies ELSE replies END,
      observed=CASE WHEN excluded.measured>0 THEN excluded.observed ELSE observed END
      WHERE excluded.checked >= checked
  """)
  defer: discard sqlite3_finalize(insert)
  db.put(insert, 1, value.checked)
  db.put(insert, 2, if value.replies > 0 or value.observed > 0: value.checked else: 0'i64)
  db.put(insert, 3, value.seeds.int64)
  db.put(insert, 4, value.peers.int64)
  db.put(insert, 5, value.replies.int64)
  db.put(insert, 6, value.observed.int64)
  db.put(insert, 7, hash.toLowerAscii)
  discard db.step(insert)
  db.exec("COMMIT;")

proc catalogCandidates*(path: string, requested = "", now = getTime().toUnix,
                        manual = true): seq[DhtEntry] =
  ## Only a previously verified catalog entry can become a scrape target.
  ## Keep user-initiated repeats bounded too, even across a restart.
  if requested.len > 0 and not requested.validHash(40): return
  let db = openCatalog(path)
  if db == nil: return
  defer: discard sqlite3_close(db)
  let health = db.hasTable("dht_health")
  var sql = "SELECT c.hash,c.v2 FROM dht_catalog c"
  if health: sql.add(" LEFT JOIN dht_health h ON h.hash=c.hash")
  sql.add(" WHERE 1")
  if requested.len > 0: sql.add(" AND c.hash=?1")
  if health:
    let cutoff = now - (if manual and requested.len > 0: 30 else: DhtEstimateLifetime)
    sql.add(" AND (h.checked IS NULL OR h.checked<=" & $cutoff & " OR h.checked>" & $(now + 60) & ")")
    sql.add(" ORDER BY h.checked ASC,c.indexed DESC,c.hash DESC")
  else:
    sql.add(" ORDER BY c.indexed DESC,c.hash DESC")
  sql.add(" LIMIT 64")
  let stmt = db.prepare(sql)
  defer: discard sqlite3_finalize(stmt)
  if requested.len > 0: db.put(stmt, 1, requested.toLowerAscii)
  while db.step(stmt):
    let key = $sqlite3_column_text(stmt, 0)
    let v2 = $sqlite3_column_text(stmt, 1)
    if validHash(key, 40) and (v2.len == 0 or validHash(v2, 64)):
      result.add DhtEntry(infoHash: key, v2Hash: v2)

proc catalogSearch*(path, query: string, limit = DhtResultLimit, order = "",
                    includeFiles = false, now = getTime().toUnix,
                    since = 0'i64): seq[DhtEntry] =
  ## Literal case-insensitive substrings, all terms required. Sort across
  ## the entire catalog before limiting results, including older matches.
  if limit <= 0: return
  if query.len > MaxNameBytes or query.validateUtf8 >= 0 or '\0' in query:
    raise newException(ValueError, "Use a shorter, valid DHT search")
  var terms: seq[string]
  for term in query.toLower.splitWhitespace:
    if term in terms: continue
    if terms.len == 8: raise newException(ValueError, "Use up to eight DHT search terms")
    terms.add(term)
  terms.sort(proc(a, b: string): int = cmp(b.len, a.len))
  let db = openCatalog(path)
  if db == nil: return
  defer: discard sqlite3_close(db)
  let health = db.hasTable("dht_health")
  let paths = includeFiles and terms.len > 0 and db.hasTable("dht_files")
  var sql = "SELECT c.hash,c.v2,c.name,c.size,c.files,c.indexed"
  if health: sql.add(",h.checked,h.measured,h.seeds,h.peers,h.replies,h.observed")
  if paths: sql.add(",f.paths,f.partial")
  sql.add(" FROM dht_catalog c")
  if health: sql.add(" LEFT JOIN dht_health h ON h.hash=c.hash")
  if paths: sql.add(" LEFT JOIN dht_files f ON f.hash=c.hash")
  sql.add(" WHERE 1")
  if since > 0: sql.add(" AND c.indexed>=" & $since)
  for i, term in terms:
    let param = "?" & $(i + 1)
    sql.add(" AND (instr(c.folded," & param & ")")
    if term.len in 4..64 and term.allCharsInSet(HexDigits):
      sql.add(" OR instr(c.hash," & param & ") OR instr(c.v2," & param & ")")
    if paths: sql.add(" OR instr(f.folded," & param & ")")
    sql.add(")")
  sql.add(" ORDER BY ")
  case order
  of "", "recent": discard
  of "ranked":
    if terms.len > 0:
      sql.add("CASE WHEN c.hash=?1 OR c.v2=?1 OR c.folded=?1 THEN 0 " &
        "WHEN instr(c.folded,?1)=1 THEN 1 WHEN instr(c.folded,?1)>1 THEN 2 ELSE 3 END,")
  of "title": sql.add("c.folded,")
  of "size": sql.add("c.size DESC,")
  of "availability", "downloadability", "checked":
    if health:
      if order == "checked": sql.add("h.measured DESC,")
      else:
        let fresh = "h.measured BETWEEN " & $(now - DhtEstimateLifetime) & " AND " & $now
        if order == "availability":
          sql.add("CASE WHEN h.replies>0 AND " & fresh & " THEN h.seeds ELSE -1 END DESC,")
        else:
          # Favor plentiful seeds relative to demand, with an age penalty.
          # Contact lists do not establish that a seed exists.
          sql.add("CASE WHEN h.replies>0 AND " & fresh &
            " THEN 1.0*h.seeds*(1+MIN(h.seeds,20))*(7200+" &
            "h.measured-" & $now & ")/(1.0+h.seeds+h.peers) ELSE -1 END DESC,")
        sql.add("h.measured DESC,")
  else: raise newException(ValueError, "Choose a DHT result order.")
  sql.add("c.indexed DESC,c.hash DESC LIMIT ?")
  let stmt = db.prepare(sql)
  defer: discard sqlite3_finalize(stmt)
  for i, term in terms: db.put(stmt, cint(i + 1), term)
  db.put(stmt, cint(terms.len + 1), min(limit, DhtResultLimit).int64)
  while db.step(stmt):
    var row = DhtEntry(infoHash: $sqlite3_column_text(stmt, 0), v2Hash: $sqlite3_column_text(stmt, 1),
      name: $sqlite3_column_text(stmt, 2), size: sqlite3_column_int64(stmt, 3),
      files: sqlite3_column_int64(stmt, 4).int, indexed: sqlite3_column_int64(stmt, 5))
    if health:
      row.estimate = DhtEstimate(checked: sqlite3_column_int64(stmt, 6),
        measured: sqlite3_column_int64(stmt, 7), seeds: sqlite3_column_int64(stmt, 8).int,
        peers: sqlite3_column_int64(stmt, 9).int, replies: sqlite3_column_int64(stmt, 10).int,
        observed: sqlite3_column_int64(stmt, 11).int)
    if paths:
      let col = if health: 12.cint else: 6.cint
      row.pathsTruncated = sqlite3_column_int64(stmt, col + 1) != 0
      let filename = sqlite3_column_text(stmt, col)
      if filename != nil:
        let title = row.name.toLower
        var best = 0
        for line in ($filename).splitLines():
          let normalized = line.toLower
          var score = 0
          for term in terms:
            if term notin title and term in normalized: inc score
          if score > best:
            row.matchingFile = line
            best = score
    result.add(move row)
