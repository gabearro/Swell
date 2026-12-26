## Synthetic payloads only. Run again with -d:relocationForceCopy to exercise
## the cross-volume copy path on a single APFS volume.
import std/tempfiles
# Access the private copy plan to simulate an exFAT clock tick on APFS.
include ../../examples/gui/torrent/relocation

proc fixture(cSize = 3, pieceSize = 4): ref TorrentMetainfo =
  new(result)
  result[] = parseTorrent("d4:infod5:filesl" &
    "d6:lengthi3e4:pathl3:sub1:aee" &
    "d6:lengthi2e4:pathl1:bee" &
    "d6:lengthi" & $cSize & "e4:pathl1:cee" &
    "d6:lengthi0e4:pathl5:emptyeee" &
    "4:name4:data12:piece lengthi" & $pieceSize & "e6:pieces40:" & repeat('x', 40) & "ee")

template rejected(body: untyped) =
  block:
    var failed = false
    try: discard body
    except CatchableError: failed = true
    doAssert failed

proc hasStage(path: string): bool {.gcsafe.} =
  for kind, name in walkDir(path, relative = true):
    if kind == pcDir and name.startsWith(".cps-move-"): return true

template withFolders(body: untyped) =
  block:
    let home {.inject.} = createTempDir("cps-relocation-", "")
    defer: removeDir(home)
    let src {.inject.} = home / "old"
    let dst {.inject.} = home / "new"
    createDir(dst)
    let meta {.inject.} = fixture()
    let old {.inject.} = src / meta.info.name
    let fresh {.inject.} = dst / meta.info.name
    body
    doAssert not hasStage(dst)

proc populate(old: string) =
  createDir(old / "sub")
  writeFile(old / "sub/a", "abc")
  writeFile(old / "c", "xy")
  writeFile(old / "empty", "")

proc sameTick(plan: PreparedRelocation, path: string, original: bool) =
  # Local ctime normally exposes the edit. Supply the actual post-edit
  # stamp as the expected stamp so only the content check can detect it.
  let root = openRoot(if original: plan.sourceRoot else: plan.targetRoot)
  defer: discard posix.close(root)
  for entry in plan.files.mitems:
    if entry.path == path:
      if original: entry.original = root.fileStamp(path)
      else: entry.replica = root.fileStamp(path)
      entry.verifyContents = true
      return
  doAssert false, "Missing test file"

proc runTests() =
  withFolders:
    populate(old)
    writeFile(old / "original.torrent", "unrelated")
    writeFile(old / "sub/notes", "notes")
    let parts = ".cps-parts-" & meta.info.infoHashHex
    createDir(old / parts)
    for name in ["0-1.part", "1-1.part", "0-2.part", "1-0.part", "0-01.part", "notes"]:
      writeFile(old / parts / name, "!")
    writeFile(old / parts / "0-0.part", "too long")
    let move = prepareRelocation(src, dst, "", meta, true, @[])
    doAssert move.copied and move.downloadDir == dst and move.volumeId.len == 0
    for name in ["sub/a", "c", "empty", parts / "0-1.part", parts / "1-1.part"]:
      doAssert readFile(fresh / name) == readFile(old / name)
    for name in ["b", "original.torrent", "sub/notes", parts / "0-0.part",
                 parts / "0-2.part", parts / "1-0.part", parts / "0-01.part", parts / "notes"]:
      doAssert not fileExists(fresh / name)
    doAssert finishRelocation(move) == ""
    doAssert finishRelocation(move) == ""
    doAssert readFile(old / "original.torrent") == "unrelated"
    doAssert readFile(old / "sub/notes") == "notes" and readFile(old / parts / "notes") == "!"
    doAssert readFile(old / parts / "0-0.part") == "too long"
    for name in ["sub/a", "c", "empty", parts / "0-1.part", parts / "1-1.part"]:
      doAssert not fileExists(old / name) and fileExists(fresh / name)
  echo "PASS: partial files, skipped regions, empty files and unrelated data"

  withFolders:
    populate(old)
    meta.info.files[0].path = "sub/kept.torrent"
    meta.info.files[1].path = "other.torrent"
    moveFile(old / "sub/a", old / "sub/kept.torrent")
    writeFile(old / "other.torrent", "bb")
    createSymlink(old / "sub", home / "library")
    let move = prepareRelocation(src, dst, "", meta, true, @[])
    doAssert finishRelocation(move, @[home / "library/kept.torrent"]) == ""
    doAssert readFile(old / "sub/kept.torrent") == "abc"
    doAssert readFile(fresh / "sub/kept.torrent") == "abc"
    doAssert readFile(fresh / "other.torrent") == "bb"
    doAssert not fileExists(old / "other.torrent") and not fileExists(old / "c")
  echo "PASS: metadata in a payload moves without breaking library references"

  withFolders:
    populate(old)
    let payload = ".cps-parts-" & meta.info.infoHashHex
    meta.info.files[1].path = payload / "b"
    createDir(old / payload)
    createDir(old / (payload & "-1"))
    writeFile(old / payload / "b", "xx")
    writeFile(old / payload / "0-1.part", "?")
    writeFile(old / (payload & "-1") / "0-1.part", "!")
    let move = prepareRelocation(src, dst, "", meta, true, @[])
    doAssert finishRelocation(move) == ""
    doAssert readFile(fresh / payload / "b") == "xx"
    doAssert readFile(fresh / (payload & "-1") / "0-1.part") == "!"
    doAssert readFile(old / payload / "0-1.part") == "?"
  echo "PASS: hidden directory name collisions preserve the declared payload"

  withFolders:
    createDir(old)
    let payload = repeat('a', 1024 * 1024) & repeat('\0', 1024 * 1024) & "last"
    meta[] = parseTorrent("d4:infod6:lengthi" & $payload.len & "e4:name4:data" &
      "12:piece lengthi4194304e6:pieces20:" & repeat('x', 20) & "ee")
    writeFile(old / "data", payload)
    let meter = CopyProgress()
    doAssert meter.fractionCopied() < 0
    var previous = -1.0
    var intermediate = false
    proc monitor(): bool {.gcsafe.} =
      let progress = meter.fractionCopied()
      doAssert progress >= previous and progress <= 1
      if progress > 0 and progress < 1: intermediate = true
      previous = progress
    let move = prepareRelocation(src, dst, "", meta, true, @[], monitor, meter)
    when defined(relocationForceCopy): doAssert intermediate
    doAssert meter.fractionCopied() == 1
    doAssert readFile(fresh / "data") == payload
    doAssert readFile(old / "data") == payload
    doAssert finishRelocation(move) == ""
    doAssert not dirExists(old) and readFile(fresh / "data") == payload
  echo "PASS: single-file nested layout and multi-block verification"

  withFolders:
    let empty = prepareRelocation(src, dst, "", meta, true, @[])
    doAssert not empty.copied and not dirExists(fresh)
    doAssert finishRelocation(empty) == ""
    rejected prepareRelocation(src, dst, "unconfirmed-drive", meta, true, @[])
    rejected prepareRelocation(src, dst, "", nil, true, @[])
    rejected prepareRelocation(src, dst / "missing", "", meta, false, @[])
    rejected prepareRelocation(src, "relative", "", meta, false, @[])
    let cold = prepareRelocation("/Volumes/Detached", dst, "missing-drive", nil, false, @[])
    doAssert not cold.copied and cold.volumeId.len == 0
    doAssert not dirExists(fresh)
    populate(fresh)
    let use = prepareRelocation("/Volumes/Detached", dst, "missing-drive", meta, false, @[])
    doAssert not use.copied and use.volumeId.len == 0
    doAssert finishRelocation(use) == "" and readFile(fresh / "c") == "xy"
    doAssert not fileExists(fresh / "b")
    rejected prepareRelocation(src, dst, "", meta, true, @[])
  echo "PASS: new transfers and use-location recovery without the original drive"

  withFolders:
    populate(old)
    for collision in [old, fresh, dst, old / "sub", fresh / "sub"]:
      rejected prepareRelocation(src, dst, "", meta, true, @[collision])
    let alias = home / "alias"
    createSymlink(dst, alias)
    rejected prepareRelocation(src, dst, "", meta, true, @[alias / "data"])
    rejected prepareRelocation(src, old, "", meta, true, @[])
    rejected prepareRelocation(src, src, "", meta, true, @[])
    meta.info.name = "../escape"
    rejected prepareRelocation(src, dst, "", meta, true, @[])
    meta.info.name = "data"
    for path in ["../secret", "sub/../secret", "/outside", "sub", "sub/a", "sub//z"]:
      meta.info.files[1].path = path
      rejected prepareRelocation(src, dst, "", meta, true, @[])
    when defined(macosx) and declared(payloadPathKey):
      meta.info.files[0].path = "café"
      meta.info.files[1].path = "cafe\u0301"
      rejected prepareRelocation(src, dst, "", meta, true, @[])
      doAssert (dst / "CAFÉ/child").within(dst / "cafe\u0301")
      doAssert (dst / "Straße").within(dst / "STRASSE")
    doAssert not dirExists(fresh) and readFile(old / "sub/a") == "abc"
  echo "PASS: overlaps, aliases and invalid file layouts are rejected"

  withFolders:
    populate(old)
    createSymlink(old / "c", old / "b")
    rejected prepareRelocation(src, dst, "", meta, true, @[])
    removeFile(old / "b")
    createSymlink(old, fresh)
    rejected prepareRelocation(src, dst, "", meta, false, @[])
    removeFile(fresh)
    createDir(fresh)
    createSymlink(old / "sub", fresh / "sub")
    rejected prepareRelocation(src, dst, "", meta, false, @[])
    doAssert readFile(old / "sub/a") == "abc"
  echo "PASS: symlinked payloads and descendants are rejected"

  for changed in ["original", "copy", "directory", "replacement"]:
    withFolders:
      populate(old)
      let move = prepareRelocation(src, dst, "", meta, true, @[])
      case changed
      of "original": writeFile(old / "c", "zz")
      of "copy": writeFile(fresh / "c", "zz")
      of "directory":
        moveDir(fresh / "sub", fresh / "other")
        createSymlink(fresh / "other", fresh / "sub")
      else:
        removeFile(fresh / "c")
        writeFile(fresh / "c", "xy")
      doAssert finishRelocation(move).len > 0
      doAssert readFile(old / "sub/a") == "abc" and fileExists(old / "c")
  echo "PASS: source and destination changes retain every original"

  block:
    var stamp: Stamp
    doAssert stamp.coarse
    stamp.ctimeNs = 120_000_000
    doAssert stamp.coarse
    inc stamp.ctimeNs
    doAssert not stamp.coarse
  for changed in ["original", "copy", "neither"]:
    withFolders:
      populate(old)
      let payload = repeat('a', 1024 * 1024 + 1)
      meta[] = fixture(payload.len, 1024 * 1024)[]
      writeFile(old / "c", payload)
      let plan = prepareRelocation(src, dst, "", meta, true, @[])
      let changedPath = (if changed == "original": old else: fresh) / "c"
      if changed != "neither":
        let file = open(changedPath, fmReadWriteExisting)
        try:
          file.setFilePos(payload.len - 1)
          file.write('!')
        finally:
          file.close()
      plan.sameTick("c", original = changed == "original")
      let verified = CopyProgress()
      doAssert verified.fractionCopied() < 0
      let warning = finishRelocation(plan, meter = verified)
      if changed == "neither":
        doAssert verified.fractionCopied() == 1
        doAssert warning == "" and not dirExists(old)
        doAssert readFile(fresh / "c") == payload
      else:
        doAssert "differs from its source" in warning
        doAssert verified.fractionCopied() > 0 and verified.fractionCopied() < 1
        # A late mismatch must also preserve the *first* file in the list.
        doAssert readFile(old / "sub/a") == "abc" and fileExists(old / "empty")
        doAssert readFile(changedPath)[^1] == '!'
        doAssert readFile((if changed == "original": fresh else: old) / "c") == payload
  echo "PASS: same-stamp changes in either copy retain all originals, matching data cleans up"

  withFolders:
    populate(old)
    var closing = false
    proc cancelled(): bool {.gcsafe.} = closing
    let plan = prepareRelocation(src, dst, "", meta, true, @[], cancelled)
    closing = true
    doAssert "cancelled" in finishRelocation(plan)
    doAssert readFile(old / "sub/a") == "abc" and readFile(fresh / "sub/a") == "abc"
    doAssert readFile(old / "c") == "xy" and readFile(fresh / "c") == "xy"
  echo "PASS: shutdown after publishing the move keeps both copies"

  withFolders:
    let payload = repeat('a', 1024 * 1024 + 1)
    meta[] = fixture(payload.len, 1024 * 1024)[]
    populate(old)
    writeFile(old / "c", payload)
    let plan = prepareRelocation(src, dst, "", meta, true, @[])
    let source = openRoot(old)
    defer: discard posix.close(source)
    let target = openRoot(fresh)
    defer: discard posix.close(target)
    var checks = 0
    proc stopAfterOneBlock(): bool {.gcsafe.} =
      inc checks
      checks == 2
    var buf, other: string
    var interrupted = false
    for entry in plan.files:
      if entry.path == "c":
        try: checkCopy(source, target, entry, buf, other, stopAfterOneBlock)
        except IOError as err: interrupted = "cancelled" in err.msg
    doAssert interrupted and checks == 2
    doAssert readFile(old / "c") == payload and readFile(fresh / "c") == payload
  echo "PASS: cancellation is checked between blocks during the final comparison"

  for shouldInterrupt in [false, true]:
    # The callback needs an owned value, not Nim 2.4's lent loop variable.
    let interrupt = shouldInterrupt
    withFolders:
      populate(old)
      proc callback(): bool {.gcsafe.} =
        if hasStage(dst):
          if interrupt: return true
          createDir(fresh)
          writeFile(fresh / "mine", "keep")
      rejected prepareRelocation(src, dst, "", meta, true, @[], callback)
      doAssert readFile(old / "sub/a") == "abc"
      if interrupt: doAssert not dirExists(fresh)
      else: doAssert readFile(fresh / "mine") == "keep"
  withFolders:
    populate(old)
    var started = false
    proc cancelAfterFirstFile(): bool {.gcsafe.} =
      for kind, name in walkDir(dst, relative = true):
        if kind == pcDir and name.startsWith(".cps-move-"):
          let copy = dst / name / "sub/a"
          if fileExists(copy) and getFileSize(copy) == 3:
            started = true
            return true
    rejected prepareRelocation(src, dst, "", meta, true, @[], cancelAfterFirstFile)
    doAssert started and not dirExists(fresh)
    doAssert readFile(old / "sub/a") == "abc"
  echo "PASS: cancellation and late collisions leave originals untouched"

runTests()
