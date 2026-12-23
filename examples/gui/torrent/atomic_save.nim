## Checked, same-directory replacement for private session and metadata files.
import std/[os, posix]

proc renameFile(source, destination: cstring): cint {.importc: "rename", header: "<stdio.h>".}

proc syncChecked(fd: cint, path: string) =
  while fsync(fd) < 0:
    let err = osLastError()
    if err.int != EINTR: raiseOSError(err, path)

proc savePrivateFile*(path, data: string) {.gcsafe.} =
  ## Called by the blocking writer or final shutdown flush. A failed write,
  ## file sync, close or rename leaves the last published file in place.
  ## Failure to persist the directory entry after publication is reported too.
  let directory = path.parentDir
  if directory.len > 0: createDir(directory)
  var temporary = directory / ".cps-save-XXXXXX"
  var fd = mkstemp(cast[cstring](addr temporary[0]))
  if fd < 0: raiseOSError(osLastError(), path)
  var published = false
  defer:
    if fd >= 0: discard posix.close(fd)
    if not published: discard unlink(temporary.cstring)

  if fcntl(fd, F_SETFD, FD_CLOEXEC) < 0 or fchmod(fd, Mode(0o600)) < 0:
    raiseOSError(osLastError(), path)
  var offset = 0
  while offset < data.len:
    let written = posix.write(fd, unsafeAddr data[offset], data.len - offset)
    if written < 0:
      let err = osLastError()
      if err.int == EINTR: continue
      raiseOSError(err, path)
    if written == 0: raiseOSError(OSErrorCode(EIO), path)
    offset += written

  # Unbuffered writes can still report delayed disk errors at sync or close.
  syncChecked(fd, path)
  let status = posix.close(fd)
  fd = -1  # Never retry close on a descriptor another thread could reuse.
  if status < 0: raiseOSError(osLastError(), path)
  # Use a single rename. A cross-device copy fallback could truncate path.
  if renameFile(temporary.cstring, path.cstring) < 0:
    raiseOSError(osLastError(), path)
  published = true
  # A successful session save can authorize removing a relocated original.
  # Persist the new name as well as the contents of the temporary file.
  let parent = if directory.len > 0: directory else: "."
  let parentFd = posix.open(parent.cstring, O_RDONLY or O_CLOEXEC)
  if parentFd < 0: raiseOSError(osLastError(), parent)
  defer: discard posix.close(parentFd)
  syncChecked(parentFd, parent)
