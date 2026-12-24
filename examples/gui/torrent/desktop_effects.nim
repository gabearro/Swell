## Blocking desktop operations. Only fixed messages may cross back to the UI.
import std/[os, osproc, streams]

type
  BridgeEffectKind* = enum
    effCopyText, effOpenPath, effRevealOriginal

  DesktopRunner* = proc(program: string, args: seq[string], input: string): int {.gcsafe.}

proc runDesktopCommand*(program: string, args: seq[string], input: string): int {.gcsafe.} =
  # Never interpolate a path or a magnet into a shell command. In particular
  # a magnet can contain tracker credentials, so send it on stdin only.
  let child = startProcess(program, args = args, options = {})
  defer: child.close()
  try:
    let pipe = child.inputStream
    defer: pipe.close()
    if input.len > 0: pipe.write(input)
  finally:
    result = child.waitForExit(timeout = 10_000)

func effectFailure*(kind: BridgeEffectKind): string =
  if kind == effCopyText: "Could not copy the magnet link. Please try again."
  else: "Could not show the item in Finder. Check the drive and try again."

proc runEffect*(kind: BridgeEffectKind, payload: string, run: DesktopRunner): string {.gcsafe.} =
  result = effectFailure(kind)
  if payload.len == 0 or '\0' in payload: return
  try:
    if kind == effCopyText:
      if run("/usr/bin/pbcopy", @[], payload) == 0:
        result = "Magnet link copied"
      return

    if not payload.isAbsolute: return
    var path = payload
    if kind == effOpenPath:
      # Single-file downloads live in a same-named subfolder. Read-only
      # originals always point at the file or folder the user supplied.
      let nested = payload / payload.lastPathPart
      if fileExists(nested): path = nested
    if fileExists(path) or dirExists(path):
      if run("/usr/bin/open", @["-R", path], "") == 0:
        result = "Revealed in Finder"
    elif dirExists(payload.parentDir):
      if run("/usr/bin/open", @[payload.parentDir], "") == 0:
        result = "Item not found. Opened its containing folder in Finder."
    else:
      result = "Folder unavailable. Reconnect the drive or check the download location."
  except CatchableError:
    # Process and filesystem diagnostics may include the complete payload.
    discard
