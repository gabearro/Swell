## Local descriptions only. The caller must verify metadata and exclude private
## torrents before constructing an entry. Call on a blocking worker, never on
## the network reactor. No handles or pointers survive an operation.
import std/[algorithm, os, sets, strutils, times]
from std/unicode import toLower, validateUtf8

type
  DhtEntry* = object
    name*, infoHash*, v2Hash*: string
    size*: int64
    files*: int
    indexed*: int64  ## Unix seconds, filled on insert when zero.

const
  DhtCatalogLimit* = 50_000
  DhtResultLimit* = 100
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

proc hasCatalog(db: Db): bool =
  let stmt = db.prepare("SELECT 1 FROM sqlite_master WHERE type='table' AND name='dht_catalog'")
  defer: discard sqlite3_finalize(stmt)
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
    if not create and not result.hasCatalog:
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

proc catalogStoreBatch*(path: string, entries: openArray[DhtEntry]) =
  ## One transaction keeps a batch and its retention bound atomic. Closing an
  ## uncommitted connection rolls the batch back, including failed validation.
  if entries.len == 0: return
  let db = openCatalog(path, create = true)
  defer: discard sqlite3_close(db)
  # Cluster descriptions by time. A newest-first keyword scan walks the table
  # itself instead of doing a separate row lookup for every timestamp.
  db.exec("""
    BEGIN IMMEDIATE;
    CREATE TABLE IF NOT EXISTS dht_catalog (
      hash TEXT UNIQUE NOT NULL, v2 TEXT NOT NULL, name TEXT NOT NULL, folded TEXT NOT NULL,
      size INTEGER NOT NULL, files INTEGER NOT NULL, indexed INTEGER NOT NULL,
      PRIMARY KEY(indexed, hash)) WITHOUT ROWID;
  """)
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

proc catalogClear*(path: string) =
  let db = openCatalog(path)
  if db == nil: return
  defer: discard sqlite3_close(db)
  db.exec("PRAGMA secure_delete=ON; DELETE FROM dht_catalog; VACUUM;")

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

proc catalogSearch*(path, query: string, limit = DhtResultLimit): seq[DhtEntry] =
  ## Literal case-insensitive substrings, all terms required. Short words
  ## search titles only so "a" doesn't match almost every hex key.
  if limit <= 0: return
  if query.len > MaxNameBytes or query.validateUtf8 >= 0 or '\0' in query:
    raise newException(ValueError, "Use a shorter, valid DHT search")
  var terms: seq[string]
  for term in query.toLower.splitWhitespace:
    if term in terms: continue
    if terms.len == 8: raise newException(ValueError, "Use up to eight DHT search terms")
    terms.add(term)
  # Check the most specific terms first so common short words do less work.
  terms.sort(proc(a, b: string): int = cmp(b.len, a.len))
  var sql = "SELECT hash,v2,name,size,files,indexed FROM dht_catalog"
  for i, term in terms:
    sql.add(if i == 0: " WHERE " else: " AND ")
    let param = "?" & $(i + 1)
    sql.add("(instr(folded," & param & ")")
    if term.len in 4..64 and term.allCharsInSet(HexDigits):
      sql.add(" OR instr(hash," & param & ") OR instr(v2," & param & ")")
    sql.add(")")
  sql.add(" ORDER BY indexed DESC,hash DESC LIMIT ?")
  let db = openCatalog(path)
  if db == nil: return
  defer: discard sqlite3_close(db)
  let stmt = db.prepare(sql)
  defer: discard sqlite3_finalize(stmt)
  for i, term in terms: db.put(stmt, cint(i + 1), term)
  db.put(stmt, cint(terms.len + 1), min(limit, DhtResultLimit).int64)
  while db.step(stmt):
    result.add(DhtEntry(infoHash: $sqlite3_column_text(stmt, 0), v2Hash: $sqlite3_column_text(stmt, 1),
      name: $sqlite3_column_text(stmt, 2), size: sqlite3_column_int64(stmt, 3),
      files: sqlite3_column_int64(stmt, 4).int, indexed: sqlite3_column_int64(stmt, 5)))
