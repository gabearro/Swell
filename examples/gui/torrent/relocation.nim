## Run on a blocking worker, with the transfer stopped and both folders
## reserved. Publish a complete copy before changing the library. Only call
## finishRelocation after the new location has been durably saved.
import std/[algorithm, atomics, os, posix, sets, strutils]
import cps/bittorrent/[metainfo, storage]
when defined(macosx) and not declared(payloadPathKey):
  from std/unicode import validateUtf8, toLower

type
  Cancellation = proc(): bool {.gcsafe.}
  StagedCheck* = proc(root, volume: string) {.gcsafe.}
  CopyProgress* = ref object
    # One writer owns the byte counters. The reactor samples only the
    # normalized fraction, so one large file cannot flood the UI mailbox.
    completed, total: float
    position: Atomic[int]
  Identity = tuple[device, inode: uint64]
  Stamp = tuple[id: Identity, bytes, mtime, mtimeNs, ctime, ctimeNs: int64]
  Boundary = ref object
    path: string
    offset, length: int64
  CopyEntry = object
    path: string
    boundary: Boundary  # Read only this overlap from a skipped original.
    original, replica: Stamp
    verifyContents: bool
  PreparedRelocation* = ref object
    downloadDir*, volumeId*: string
    copied*: bool
    sourceRoot, targetRoot, sourceVolume: string
    originalRoot, replicaRoot: Identity
    files: seq[CopyEntry]
    cancelled: Cancellation
    finished: bool

# Resolve children relative to open directories. Neither copying nor removal
# should follow a symlink introduced below the chosen parent.
var
  noFollow {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint
  directoryOnly {.importc: "O_DIRECTORY", header: "<fcntl.h>".}: cint
  statLink {.importc: "AT_SYMLINK_NOFOLLOW", header: "<fcntl.h>".}: cint
  removeDirectory {.importc: "AT_REMOVEDIR", header: "<fcntl.h>".}: cint

proc openAt(fd: cint, name: cstring, flags: cint, mode = Mode(0)): cint
  {.importc: "openat", header: "<fcntl.h>".}
proc statAt(fd: cint, name: cstring, status: var Stat, flags: cint): cint
  {.importc: "fstatat", header: "<sys/stat.h>".}
proc mkdirAt(fd: cint, name: cstring, mode: Mode): cint
  {.importc: "mkdirat", header: "<sys/stat.h>".}
proc unlinkAt(fd: cint, name: cstring, flags: cint): cint
  {.importc: "unlinkat", header: "<unistd.h>".}
proc renameFolder(src, dst: cstring): cint {.importc: "rename", header: "<stdio.h>".}

when defined(macosx):
  var exclusive {.importc: "RENAME_EXCL", header: "<stdio.h>".}: cuint
  proc renameExclusive(src, dst: cstring, flags: cuint): cint
    {.importc: "renamex_np", header: "<stdio.h>".}
  when not defined(relocationForceCopy):
    proc cloneAt(source, directory: cint, name: cstring, flags: uint32): cint
      {.importc: "fclonefileat", header: "<sys/clonefile.h>".}
elif defined(linux):
  {.emit: """
  #include <unistd.h>
  #include <sys/syscall.h>
  #include <fcntl.h>
  static int publish_exclusively(const char *src, const char *dst) {
    return syscall(SYS_renameat2, AT_FDCWD, src, AT_FDCWD, dst, 1 /* RENAME_NOREPLACE */);
  }
  """.}
  proc publishExclusive(src, dst: cstring): cint {.importc: "publish_exclusively", nodecl.}

proc fail(message: string) {.noreturn.} =
  raise newException(IOError, message)

proc checkCancelled(cancelled: Cancellation) =
  if cancelled == nil: return
  # A caller-supplied callback can throw. The post-commit cleanup API
  # reports such failures as a warning and leaves the originals in place.
  var stop: bool
  try: stop = cancelled()
  except Defect as err: raise err
  except Exception as err: fail("Could not check for cancellation — " & err.msg)
  if stop: fail("Changing the download folder was cancelled.")

proc fractionCopied*(meter: CopyProgress): float =
  ## A negative result means the file list is still being prepared.
  let position = meter.position.load(moRelaxed)
  if position == 0: return -1.0
  (position - 1).float / 1000.0

proc advance(meter: CopyProgress, bytes: float) =
  if meter == nil or meter.total <= 0: return
  meter.completed += bytes
  meter.position.store(1 + min(1000, int(1000.0 * meter.completed / meter.total)), moRelaxed)

proc identity(s: Stat): Identity =
  (s.st_dev.uint64, s.st_ino.uint64)

proc stamp(s: Stat): Stamp =
  (s.identity, s.st_size.int64, s.st_mtim.tv_sec.int64, s.st_mtim.tv_nsec.int64,
   s.st_ctim.tv_sec.int64, s.st_ctim.tv_nsec.int64)

func coarse(stamp: Stamp): bool =
  # Match the engine's fast-resume rule. On exFAT, edits within the same
  # 10 ms tick (or restoring mtime) can leave even ctime unchanged.
  stamp.ctimeNs mod 10_000_000 == 0

proc status(fd: cint): Stat =
  if fstat(fd, result) != 0: raiseOSError(osLastError())

proc checkDrive(path: string): string =
  when declared(storageVolumeId):
    result = storageVolumeId(path)
  elif defined(macosx):
    if path == "/Volumes" or path.startsWith("/Volumes/"):
      fail("Update the torrent engine to confirm the mounted drive.")

proc absoluteFolder(path: string): string =
  if '\0' in path or not path.expandTilde.isAbsolute:
    fail("Choose an absolute download folder.")
  path.expandTilde.normalizedPath

proc canonical(path: string): string =
  # Resolve aliases even when the last several components are absent.
  var existing = path
  var suffix = ""
  while true:
    try:
      return existing.expandFilename / suffix
    except OSError as e:
      if e.errorCode != ENOENT or existing == "/": raise
      suffix = existing.lastPathPart / suffix
      existing = existing.parentDir

proc resolveDownloadParent*(path: string): string {.gcsafe.} =
  ## Clients and moves must reserve the same spelling of a directory,
  ## including when only an ancestor exists yet. May touch removable media.
  canonical(absoluteFolder(path)).normalizedPath

proc key(path: string): string =
  when defined(macosx) and declared(payloadPathKey):
    payloadPathKey(path, ignoreCase = true)
  elif defined(macosx):
    if path.validateUtf8 < 0: return path.toLower
    return path.toLowerAscii
  else:
    path

proc within(path, root: string): bool =
  let child = path.normalizedPath.key
  let parent = root.normalizedPath.key
  child == parent or parent == "/" or child.startsWith(parent & "/")

proc checkOccupied(root: string, occupiedRoots: seq[string], cancelled: Cancellation,
                   known = true) =
  for other in occupiedRoots:
    cancelled.checkCancelled()
    if other.len == 0: continue
    let resolved = canonical(absoluteFolder(other))
    if root.within(resolved) or (known and resolved.within(root)):
      fail("Another torrent uses this folder or part of it — " & other)

proc checkComponent(name: string) =
  if name in ["", ".", ".."] or name.find({'/', '\\', '\0'}) >= 0 or
      (name.len >= 2 and name[1] == ':'):
    fail("Invalid torrent path component — " & name)

proc validate(info: TorrentInfo, cancelled: Cancellation): string =
  checkComponent(info.name)
  var paths, directories, roots: HashSet[string]
  for file in info.files:
    cancelled.checkCancelled()
    for component in file.path.split('/'): checkComponent(component)
    let name = file.path.key
    if name in directories or paths.containsOrIncl(name):
      fail("Overlapping file names in this torrent — " & file.path)
    var parent = name.parentDir
    while parent.len > 0:
      if parent in paths: fail("Overlapping file names in this torrent — " & file.path)
      directories.incl(parent)
      parent = parent.parentDir
    roots.incl(name.split('/', 1)[0].toLowerAscii())
  # Match StorageManager's disambiguation when the usual parts directory
  # name is itself a declared file or directory.
  let prefix = ".cps-parts-" & info.infoHashHex
  result = prefix
  var suffix = 0
  while result in roots:
    inc suffix
    result = prefix & "-" & $suffix

proc openRoot(path: string, missingOk = false): cint =
  result = posix.open(path.cstring, O_RDONLY or O_CLOEXEC or directoryOnly or noFollow)
  if result < 0 and not (missingOk and osLastError().int == ENOENT):
    raiseOSError(osLastError(), path)

proc openDirectory(root: cint, path: string, create = false): cint =
  # Returns an owned descriptor, or -1 for a missing directory on lookup.
  result = dup(root)
  if result < 0: raiseOSError(osLastError())
  if path.len == 0: return
  try:
    let device = root.status.st_dev
    for component in path.split('/'):
      if create and mkdirAt(result, component.cstring, Mode(0o700)) < 0 and
          osLastError().int != EEXIST:
        raiseOSError(osLastError(), path)
      let child = openAt(result, component.cstring,
                         O_RDONLY or O_CLOEXEC or directoryOnly or noFollow)
      if child < 0:
        if not create and osLastError().int == ENOENT:
          discard posix.close(result)
          return -1
        raiseOSError(osLastError(), path)
      discard posix.close(result)
      result = child
      if result.status.st_dev != device: fail("A nested mount is in use — " & path)
  except CatchableError as err:
    discard posix.close(result)
    raise err

proc fileStamp(directory: cint, path: string, missingOk = false): Stamp =
  var s: Stat
  if statAt(directory, path.lastPathPart.cstring, s, statLink) != 0:
    if missingOk and osLastError().int == ENOENT: return
    raiseOSError(osLastError(), path)
  if not S_ISREG(s.st_mode) or s.st_nlink != 1 or s.st_dev != directory.status.st_dev:
    fail("Expected a regular file without links — " & path)
  result = s.stamp

proc fragmentSize(info: TorrentInfo, starts: seq[int64], name: string): int64 =
  # Only StorageManager's exact piece-file.part names for a shared piece.
  let dash = name.find('-')
  if info.pieceLength <= 0 or dash <= 0 or dash >= name.len - 6 or
      not name.endsWith(".part"): return
  try:
    let piece = parseInt(name[0 ..< dash])
    let index = parseInt(name[dash+1 ..< name.len-5])
    if piece notin 0 ..< info.pieceCount or index notin 0 ..< info.files.len or
        name != $piece & "-" & $index & ".part": return
    let start = piece.int64 * info.pieceLength
    let length = info.pieceSize(piece)
    let count = min(start + length, starts[index] + info.files[index].length) -
                max(start, starts[index])
    if count > 0 and count < length: return count
  except ValueError:
    discard

func sourcePath(entry: CopyEntry): string =
  if entry.boundary == nil: entry.path else: entry.boundary.path

func copySize(entry: CopyEntry): int64 =
  if entry.boundary == nil: entry.original.bytes else: entry.boundary.length

func sourceOffset(entry: CopyEntry): int64 =
  if entry.boundary == nil: 0'i64 else: entry.boundary.offset

proc addBoundaries(entries: var seq[CopyEntry], root: cint, info: TorrentInfo,
                   starts: seq[int64], parts: string, priorities: seq[string],
                   cancelled: Cancellation) =
  # A promoted file or a transfer verified from existing data can have no
  # .part fragments. A skipped neighbor can then hold bytes needed for the
  # first or last selected piece. Copy just those bytes into compact parts.
  var edges: HashSet[int]
  var existing: HashSet[string]
  let size = info.pieceLength.int64
  for i, file in info.files:
    cancelled.checkCancelled()
    if file.length == 0 or (i < priorities.len and priorities[i] == "skip"): continue
    edges.incl(int(starts[i] div size))
    edges.incl(int((starts[i] + file.length - 1) div size))
  let prefix = parts & "/"
  for entry in entries:
    if entry.path.startsWith(prefix): existing.incl(entry.path)
  for i, file in info.files:
    cancelled.checkCancelled()
    if file.length == 0 or i >= priorities.len or priorities[i] != "skip": continue
    let first = int(starts[i] div size)
    let last = int((starts[i] + file.length - 1) div size)
    for n, piece in [first, last]:
      if (n > 0 and piece == first) or piece notin edges: continue
      let filename = $piece & "-" & $i & ".part"
      let path = parts / filename
      if path in existing: continue
      let offset = max(0'i64, piece.int64 * size - starts[i])
      let length = info.fragmentSize(starts, filename)
      let dir = openDirectory(root, file.path.parentDir)
      if dir < 0: fail("Missing shared piece data. Recheck this transfer.")
      defer: discard posix.close(dir)
      let original = dir.fileStamp(file.path)
      if length <= 0 or offset + length > original.bytes:
        fail("Missing shared piece data. Recheck this transfer.")
      entries.add(CopyEntry(path: path, original: original,
        boundary: Boundary(path: file.path, offset: offset, length: length)))

proc gather(root: cint, rootPath: string, info: TorrentInfo, parts: string,
            moving: bool, cancelled: Cancellation, priorities: seq[string] = @[]): seq[CopyEntry] =
  var starts = newSeq[int64](info.files.len)
  var offset = 0'i64
  for i, file in info.files:
    cancelled.checkCancelled()
    starts[i] = offset
    offset += file.length
    when compiles(file.padLength): offset += file.padLength
    # Unattended moves cannot claim an existing skipped file. Shared piece
    # fragments still move through the parts directory below.
    if i < priorities.len and priorities[i] == "skip": continue
    let parent = openDirectory(root, file.path.parentDir)
    if parent == -1: continue
    defer: discard posix.close(parent)
    let original = parent.fileStamp(file.path, missingOk = true)
    if original == default(Stamp): continue
    if original.bytes > file.length:
      fail("A file is larger than the torrent expects — " & file.path)
    if moving: result.add(CopyEntry(path: file.path, original: original))
  let dir = openDirectory(root, parts)
  if dir >= 0:
    defer: discard posix.close(dir)
    for _, name in walkDir(rootPath / parts, relative = true, checkDir = true):
      cancelled.checkCancelled()
      let expected = info.fragmentSize(starts, name)
      if expected <= 0: continue
      let original = dir.fileStamp(name)
      if moving and original.bytes == expected:
        result.add(CopyEntry(path: parts / name, original: original))
  if moving and "skip" in priorities:
    result.addBoundaries(root, info, starts, parts, priorities, cancelled)

proc missingPayload*(parent: string, info: TorrentInfo, originalFile: bool,
                     priorities: seq[string], allSelected: bool, verified: string,
                     cancelled: Cancellation): string {.gcsafe.} =
  ## Check the selected file paths without creating them. A partial download
  ## need not have opened every selected file yet. Its verified pieces tell
  ## us which of those files must already exist. Check skipped paths for
  ## links as well, since the hash scan can read shared boundary data.
  let parts = validate(info, cancelled)
  let folder = if originalFile: parent else: parent / info.name
  let root = openRoot(folder, missingOk = true)
  if root < 0: return info.name
  defer: discard posix.close(root)
  if getFileInfo(parent).id.device.uint64 != root.status.st_dev.uint64:
    fail("The folder is on a different drive.")
  if not originalFile: discard gather(root, folder, info, parts, false, cancelled)
  var offset = 0'i64
  for i, file in info.files:
    cancelled.checkCancelled()
    let start = offset
    offset += file.length
    when compiles(file.padLength): offset += file.padLength
    if i < priorities.len and priorities[i] == "skip": continue
    var required = allSelected
    if not required and file.length > 0 and verified.len > 0 and info.pieceLength > 0:
      let first = int(start div info.pieceLength)
      let last = min(verified.high, int((start + file.length - 1) div info.pieceLength))
      for piece in first .. last:
        if verified[piece] == '3':
          required = true
          break
    if not required: continue
    let directory = openDirectory(root, file.path.parentDir)
    if directory < 0: return file.path
    defer: discard posix.close(directory)
    let item = directory.fileStamp(file.path, missingOk = true)
    if item == default(Stamp): return file.path
    if allSelected and item.bytes != file.length:
      fail("File size changed — " & file.path)

proc syncData(fd: cint) =
  while fsync(fd) < 0:
    if osLastError().int != EINTR: raiseOSError(osLastError())

proc transfer(fd: cint, buf: pointer, count: int, writing = false) =
  var offset = 0
  while offset < count:
    let p = cast[pointer](cast[uint](buf) + offset.uint)
    let n = if writing: posix.write(fd, p, count - offset)
            else: posix.read(fd, p, count - offset)
    if n < 0:
      if osLastError().int == EINTR: continue
      raiseOSError(osLastError())
    if n == 0: fail("Incomplete file while copying torrent data.")
    offset += n

proc ensureBuffers(buf, other: var string) =
  if buf.len == 0:
    buf = newString(1024 * 1024)
    other = newString(buf.len)

proc compareContents(source, replica: cint, size: int64, buf, other: var string,
                     cancelled: Cancellation, meter: CopyProgress = nil) =
  ensureBuffers(buf, other)
  var remaining = size
  while remaining > 0:
    cancelled.checkCancelled()
    let count = min(buf.len.int64, remaining).int
    transfer(source, addr buf[0], count)
    transfer(replica, addr other[0], count)
    if not equalMem(addr buf[0], addr other[0], count):
      fail("The copy differs from its source.")
    remaining -= count
    meter.advance(count.float)

proc copyAndVerify(source, replica: cint, size, offset: int64, buf, other: var string,
                   cancelled: Cancellation, meter: CopyProgress) =
  # Reuse buffers across the entire transfer. Avoid allocating space for
  # all-zero extents in a partially downloaded, sparse payload.
  ensureBuffers(buf, other)
  if offset > 0 and lseek(source, offset.Off, SEEK_SET) < 0: raiseOSError(osLastError())
  zeroMem(addr other[0], min(size, other.len.int64).int)
  var remaining = size
  while remaining > 0:
    cancelled.checkCancelled()
    let count = min(buf.len.int64, remaining).int
    transfer(source, addr buf[0], count)
    if equalMem(addr buf[0], addr other[0], count):
      if lseek(replica, count.Off, SEEK_CUR) < 0: raiseOSError(osLastError())
    else:
      transfer(replica, addr buf[0], count, writing = true)
    remaining -= count
    meter.advance(count.float)
  if ftruncate(replica, size.Off) < 0: raiseOSError(osLastError())
  replica.syncData()
  if lseek(source, offset.Off, SEEK_SET) < 0 or lseek(replica, 0, SEEK_SET) < 0:
    raiseOSError(osLastError())
  compareContents(source, replica, size, buf, other, cancelled, meter)

proc copyOne(entry: var CopyEntry, sourceRoot, stage: cint, buf, other: var string,
             cancelled: Cancellation, meter: CopyProgress) =
  let parent = entry.path.parentDir
  let name = entry.path.lastPathPart
  let origin = entry.sourcePath
  let fromDir = openDirectory(sourceRoot, origin.parentDir)
  if fromDir < 0: fail("The original folder changed — " & entry.path)
  defer: discard posix.close(fromDir)
  let into = openDirectory(stage, parent, create = true)
  defer: discard posix.close(into)
  let sourceName = origin.lastPathPart
  let source = openAt(fromDir, sourceName.cstring, O_RDONLY or noFollow or O_NONBLOCK or O_CLOEXEC)
  if source < 0: raiseOSError(osLastError(), entry.path)
  defer: discard posix.close(source)
  if source.status.stamp != entry.original: fail("The original file changed — " & entry.path)
  var cloned = false
  when defined(macosx) and not defined(relocationForceCopy):
    if entry.boundary == nil and entry.original.id.device == stage.status.st_dev.uint64:
      cloned = cloneAt(source, into, name.cstring, 0) == 0
  let flags = O_RDWR or noFollow or O_CLOEXEC or
              (if cloned: 0.cint else: O_CREAT or O_EXCL)
  let replica = openAt(into, name.cstring, flags, Mode(0o600))
  if replica < 0: raiseOSError(osLastError(), entry.path)
  var closed = false
  try:
    if cloned:
      # fclonefileat captures a copy-on-write snapshot of this exact fd.
      replica.syncData()
      meter.advance(2.0 * entry.original.bytes.float)
    else:
      copyAndVerify(source, replica, entry.copySize, entry.sourceOffset, buf, other, cancelled, meter)
    entry.replica = replica.status.stamp
    entry.verifyContents = entry.original.coarse or entry.replica.coarse
    if entry.replica.bytes != entry.copySize or entry.replica.id == entry.original.id or
        source.status.stamp != entry.original:
      fail("The original file changed while copying — " & entry.path)
  finally:
    closed = posix.close(replica) == 0
  if not closed: raiseOSError(osLastError(), entry.path)

proc checkRoot(path: string, expected: Identity) =
  var s: Stat
  if lstat(path.cstring, s) != 0 or not S_ISDIR(s.st_mode) or s.identity != expected:
    fail("The download folder changed — " & path)

proc matchFile(root: cint, path: string, expected: Stamp, delete = false) =
  let dir = openDirectory(root, path.parentDir)
  if dir < 0: fail("A folder disappeared — " & path)
  defer: discard posix.close(dir)
  if dir.fileStamp(path) != expected: fail("The file changed — " & path)
  if delete and unlinkAt(dir, path.lastPathPart.cstring, 0) != 0:
    raiseOSError(osLastError(), path)

proc openForComparison(root: cint, path: string): cint =
  let dir = openDirectory(root, path.parentDir)
  if dir < 0: fail("A folder disappeared — " & path)
  defer: discard posix.close(dir)
  result = openAt(dir, path.lastPathPart.cstring, O_RDONLY or noFollow or O_NONBLOCK or O_CLOEXEC)
  if result < 0: raiseOSError(osLastError(), path)

proc checkCopy(source, target: cint, entry: CopyEntry, buf, other: var string,
               cancelled: Cancellation, meter: CopyProgress = nil) =
  let original = openForComparison(source, entry.sourcePath)
  defer: discard posix.close(original)
  let replica = openForComparison(target, entry.path)
  defer: discard posix.close(replica)
  if original.status.stamp != entry.original or replica.status.stamp != entry.replica:
    fail("The file changed — " & entry.path)
  if entry.sourceOffset > 0 and lseek(original, entry.sourceOffset.Off, SEEK_SET) < 0:
    raiseOSError(osLastError())
  compareContents(original, replica, entry.copySize, buf, other, cancelled, meter)

proc tidy(root: cint, path: string, files: seq[CopyEntry], touched = -1) =
  # Never recursively remove a tree. Ignore nonempty directories, including
  # ones containing the original .torrent, unrelated files or stale fragments.
  for index, entry in files:
    if index == touched: break
    if touched < 0 and entry.boundary != nil: continue
    try:
      var parent = entry.path.parentDir
      if touched >= 0:
        let dir = openDirectory(root, parent)
        if dir >= 0:
          discard unlinkAt(dir, entry.path.lastPathPart.cstring, 0)
          discard posix.close(dir)
      while parent.len > 0:
        let dir = openDirectory(root, parent.parentDir)
        if dir < 0: break
        let gone = unlinkAt(dir, parent.lastPathPart.cstring, removeDirectory) == 0
        discard posix.close(dir)
        if not gone: break
        parent = parent.parentDir
    except CatchableError: discard
  try:
    checkRoot(path, root.status.identity)
    discard rmdir(path.cstring)
  except CatchableError: discard

proc verifyRoots(plan: PreparedRelocation, target: string) =
  plan.sourceRoot.checkRoot(plan.originalRoot)
  target.checkRoot(plan.replicaRoot)
  if checkDrive(plan.sourceRoot) != plan.sourceVolume or
      checkDrive(target) != plan.volumeId or
      plan.downloadDir.expandFilename != plan.targetRoot.parentDir:
    fail("The download drive or folder changed. Reconnect it and try again.")

proc publishFolder(staging, target: string) =
  when defined(macosx) and not defined(relocationForceCopy):
    if renameExclusive(staging.cstring, target.cstring, exclusive) == 0: return
    let err = osLastError()
    if err.cint notin [ENOTSUP, EOPNOTSUPP]: raiseOSError(err, target)
  elif defined(linux) and not defined(relocationForceCopy):
    if publishExclusive(staging.cstring, target.cstring) == 0: return
    let err = osLastError()
    if err.cint notin [ENOSYS, EOPNOTSUPP, EINVAL]: raiseOSError(err, target)
  # Darwin's exFAT driver does not implement RENAME_EXCL. Claim an empty
  # directory with an exclusive mkdir. A POSIX directory rename can replace
  # that placeholder, but cannot overwrite a file or a nonempty directory.
  if mkdir(target.cstring, Mode(0o700)) != 0: raiseOSError(osLastError(), target)
  var placeholder: Stat
  if lstat(target.cstring, placeholder) != 0: raiseOSError(osLastError(), target)
  target.checkRoot(placeholder.identity)
  if renameFolder(staging.cstring, target.cstring) != 0:
    let err = osLastError()
    target.checkRoot(placeholder.identity)
    discard rmdir(target.cstring)
    raiseOSError(err, target)

proc publish(plan: PreparedRelocation, source, directory: cint, cancelled: Cancellation,
             meter: CopyProgress, stagedCheck: StagedCheck) =
  var staging = plan.targetRoot.parentDir / ".cps-move-XXXXXX"
  if mkdtemp(cast[cstring](addr staging[0])) == nil: raiseOSError(osLastError(), staging)
  var stage = -1.cint
  var published = false
  var touched = 0
  defer:
    if stage < 0: discard rmdir(staging.cstring)
    else:
      if not published: tidy(stage, staging, plan.files, touched)
      discard posix.close(stage)
  stage = openRoot(staging)
  plan.replicaRoot = stage.status.identity
  var buf, other: string
  if meter != nil:
    # Each file is copied once, then compared against its source.
    meter.total = 0
    meter.completed = 0
    for entry in plan.files: meter.total += 2.0 * entry.copySize.float
    meter.advance(0)
  for entry in plan.files.mitems:
    cancelled.checkCancelled()
    inc touched
    entry.copyOne(source, stage, buf, other, cancelled, meter)
  # A resumed automatic move must never promote stale progress. Check
  # the selected pieces before publishing, while failure can still remove
  # only this worker's private staging directory.
  if stagedCheck != nil: stagedCheck(staging, plan.volumeId)
  var seen: HashSet[string]
  var folders: seq[string]
  for entry in plan.files:
    cancelled.checkCancelled()
    source.matchFile(entry.sourcePath, entry.original)
    stage.matchFile(entry.path, entry.replica)
    var parent = entry.path.parentDir
    while parent.len > 0 and not seen.containsOrIncl(parent):
      folders.add(parent)
      parent = parent.parentDir
  # Sync each newly created directory once, after all its files and child
  # directories. Syncing only the staging root misses nested file names.
  folders.sort(proc(a, b: string): int = cmp(b.len, a.len))
  for path in folders:
    cancelled.checkCancelled()
    let dir = openDirectory(stage, path)
    if dir < 0: fail("A staged folder disappeared — " & path)
    defer: discard posix.close(dir)
    dir.syncData()
  plan.verifyRoots(staging)
  stage.syncData()
  cancelled.checkCancelled()
  publishFolder(staging, plan.targetRoot)
  published = true
  directory.syncData()
  plan.verifyRoots(plan.targetRoot)
  plan.copied = true

proc prepareRelocation*(sourceParent, targetParent, expectedVolumeId: string,
                        meta: ref TorrentMetainfo, moveData: bool, occupiedRoots: seq[string],
                        cancelled: proc(): bool {.gcsafe.} = nil,
                        meter: CopyProgress = nil, readOnly = false,
                        stagedCheck: StagedCheck = nil, expectedTargetVolumeId = "",
                        priorities: seq[string] = @[]): PreparedRelocation {.gcsafe.} =
  ## Validate a new parent and optionally stage its payload. occupiedRoots
  ## contains the full payload roots of *other* transfers. Use Location does
  ## not need access to the old drive, or metadata for an unresolved magnet.
  ## On success the destination is ready. Originals are always left intact.
  ## The optional cancellation check also applies to cleanup after commit.
  ## Read-only sources can only relink. Their storage manager verifies
  ## every file at the candidate location before the library is committed.
  cancelled.checkCancelled()
  if readOnly and (moveData or meta == nil):
    fail("To relink a read-only source, provide its torrent file and choose Use Existing Folder.")
  let folder = absoluteFolder(targetParent)
  let parent = folder.expandFilename
  let volume = parent.checkDrive()
  if (stagedCheck != nil or expectedTargetVolumeId.len > 0) and volume != expectedTargetVolumeId:
    fail("Cannot confirm the destination drive. Reconnect it and try again.")
  let directory = openRoot(parent)
  defer: discard posix.close(directory)
  if access(parent.cstring, if readOnly: X_OK else: W_OK or X_OK) != 0:
    raiseOSError(osLastError(), parent)
  result = PreparedRelocation(downloadDir: folder, volumeId: volume)
  # Preserve the /Volumes guard on subsequent opens through a local alias.
  if parent.startsWith("/Volumes/"): result.downloadDir = parent
  if meta == nil:
    if moveData: fail("Wait for torrent information before moving files, or use the new location without moving files.")
    parent.checkOccupied(occupiedRoots, cancelled, known = false)
    return
  let parts = validate(meta.info, cancelled)
  result.targetRoot = parent / meta.info.name
  result.targetRoot.checkOccupied(occupiedRoots, cancelled)
  if readOnly: return
  let existing = openRoot(result.targetRoot, missingOk = true)
  if existing >= 0:
    defer: discard posix.close(existing)
    if moveData: fail("The destination already exists. Use this location without moving files or choose another folder.")
    if existing.status.st_dev != directory.status.st_dev:
      fail("Choose a folder on the destination drive.")
    if access(result.targetRoot.cstring, W_OK or X_OK) != 0:
      raiseOSError(osLastError(), result.targetRoot)
    discard gather(existing, result.targetRoot, meta.info, parts, false, cancelled)
  if not moveData: return
  cancelled.checkCancelled()
  let oldParent = absoluteFolder(sourceParent).canonical
  result.sourceVolume = oldParent.checkDrive()
  if (expectedVolumeId.len > 0 or stagedCheck != nil) and expectedVolumeId != result.sourceVolume:
    fail("Cannot confirm the original drive. Reconnect it or use the new location without moving files.")
  result.sourceRoot = oldParent / meta.info.name
  if result.sourceRoot.within(result.targetRoot) or result.targetRoot.within(result.sourceRoot):
    fail("Choose a separate download folder outside the current torrent.")
  result.sourceRoot.checkOccupied(occupiedRoots, cancelled)
  let source = openRoot(result.sourceRoot, missingOk = stagedCheck == nil)
  if source < 0: return
  defer: discard posix.close(source)
  result.originalRoot = source.status.identity
  if result.originalRoot.device != getFileInfo(oldParent).id.device.uint64:
    fail("The torrent folder is on a different drive.")
  result.files = gather(source, result.sourceRoot, meta.info, parts, true, cancelled,
                        if stagedCheck != nil: priorities else: @[])
  if result.files.len == 0 and stagedCheck != nil:
    fail("The selected download files could not be found.")
  if result.files.len > 0:
    result.publish(source, directory, cancelled, meter, stagedCheck)
    result.cancelled = cancelled

proc finishRelocation*(prepared: PreparedRelocation,
                       librarySources: seq[string] = @[],
                       meter: CopyProgress = nil): string {.gcsafe, raises: [].} =
  ## Perform best-effort cleanup only after committing the new library path.
  ## Call before reopening the files. A nonempty warning means some or all
  ## originals were kept. The published copy is never modified here.
  if prepared == nil or not prepared.copied or prepared.finished: return
  prepared.finished = true
  let cancelled = move prepared.cancelled
  try:
    cancelled.checkCancelled()
    prepared.verifyRoots(prepared.targetRoot)
    let source = openRoot(prepared.sourceRoot)
    defer: discard posix.close(source)
    let target = openRoot(prepared.targetRoot)
    defer: discard posix.close(target)
    # A torrent can distribute other .torrent files. Copy them as normal
    # payloads, keeping the originals of any used to reopen a library row.
    # Check identity, including references through a symlinked parent.
    var keep: HashSet[Identity]
    for entry in prepared.files:
      cancelled.checkCancelled()
      if entry.path.toLowerAscii.endsWith(".torrent"):
        for path in librarySources:
          cancelled.checkCancelled()
          var info: Stat
          if stat(path.cstring, info) == 0:
            keep.incl(info.identity)
          else:
            let err = osLastError()
            if err.cint notin [ENOENT, ENOTDIR]: raiseOSError(err, path)
        break
    # A same-size edit since publication can preserve coarse timestamps.
    # Compare both files before removing *any* original, then check every
    # pathname again in case a file changed during this pass.
    if meter != nil:
      meter.completed = 0
      meter.total = 0
      for entry in prepared.files:
        if entry.verifyContents: meter.total += entry.copySize.float
      meter.advance(0)
    var buf, other: string
    for entry in prepared.files:
      if entry.verifyContents and entry.copySize > 0:
        cancelled.checkCancelled()
        checkCopy(source, target, entry, buf, other, cancelled, meter)
    for entry in prepared.files:
      cancelled.checkCancelled()
      source.matchFile(entry.sourcePath, entry.original)
      target.matchFile(entry.path, entry.replica)
    for entry in prepared.files:
      cancelled.checkCancelled()
      if entry.boundary != nil or entry.original.id in keep: continue
      prepared.sourceRoot.checkRoot(prepared.originalRoot)
      prepared.targetRoot.checkRoot(prepared.replicaRoot)
      target.matchFile(entry.path, entry.replica)
      source.matchFile(entry.path, entry.original, delete = true)
    tidy(source, prepared.sourceRoot, prepared.files)
  except CatchableError as err:
    result = "Some original files were kept — " & err.msg
