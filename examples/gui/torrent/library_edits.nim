## Session-local undo. No log or command payload contains a torrent's
## name, path or URL. The bounded in-memory removal snapshot is transient.
import ./magnet_cache

const
  MaxUndoBytes* = 16 * 1024 * 1024
  MaxUndoEdits* = 32
  FileLevels* = ["normal", "high", "sequential", "stream", "skip"]

type
  LibraryEditKind* = enum
    editQueue, editPriority, editFiles, editRemove
  LibraryEdit* = ref object
    kind*: LibraryEditKind
    serial*, target*, fileIndex*, fileCount*: int
    resolved*, wasPaused*, pauseReset*: bool
    source*, before*, after*: string
    metadata*: ref RemovedMagnet  # Immutable from capture through a successful Undo.
    order*: seq[int]
    priorities*: seq[tuple[id: int, priority: string]]
  LibraryEdits* = object
    stack*: seq[LibraryEdit]
    serial*: int
    used: int

func actionName*(edit: LibraryEdit): string =
  case edit.kind
  of editQueue: "Move in Queue"
  of editPriority: "Change Queue Priority"
  of editFiles: "Change File Priority"
  of editRemove: "Remove Torrent"

func cost(edit: LibraryEdit): int =
  result = sizeof(edit[]) + edit.source.len + edit.before.len + edit.after.len +
    sizeof(int) * edit.order.len + 48 * edit.priorities.len
  if edit.metadata != nil:
    result += sizeof(edit.metadata[]) + edit.metadata.info.len + edit.metadata.hints.len

proc latest*(history: LibraryEdits): LibraryEdit =
  if history.stack.len > 0 and history.stack[^1].resolved:
    return history.stack[^1]

proc dropEdit*(history: var LibraryEdits, index: int) =
  history.used -= history.stack[index].cost
  history.stack.delete(index)

proc cancelRemoval*(history: var LibraryEdits, id: int): bool =
  ## A discarded duplicate or a stopped worker cannot acknowledge a
  ## pending removal. Keep earlier reversible actions accessible.
  for index in countdown(history.stack.high, 0):
    let edit = history.stack[index]
    if edit.kind == editRemove and not edit.resolved and (id < 0 or edit.target == id):
      history.dropEdit(index)
      result = true

proc trim(history: var LibraryEdits) =
  while history.stack.len > MaxUndoEdits or history.used > MaxUndoBytes:
    history.dropEdit(0)

proc pushEdit*(history: var LibraryEdits, edit: LibraryEdit) =
  inc history.serial
  edit.serial = history.serial
  history.used += edit.cost
  history.stack.add(edit)
  history.trim()

proc finishRemoval*(history: var LibraryEdits, id: int, snapshot: sink string,
                    metadata: sink ref RemovedMagnet): bool =
  for i, edit in history.stack:
    if edit.kind == editRemove and edit.target == id and not edit.resolved:
      if snapshot.len == 0:
        history.dropEdit(i)
        return false
      history.used -= edit.cost
      edit.before = move snapshot
      edit.metadata = move metadata
      edit.resolved = true
      history.used += edit.cost
      history.trim()
      return history.stack.len > 0 and history.stack[0].serial <= edit.serial

proc remapEdits*(history: var LibraryEdits, oldId, newId: int) =
  ## Restored transfers get new identities. Only the private undo history
  ## follows an undo, never old menu selections or network requests.
  for entry in history.stack:
    if entry.kind == editFiles and entry.target == oldId: entry.target = newId
    for target in entry.order.mitems:
      if target == oldId: target = newId
    for rule in entry.priorities.mitems:
      if rule.id == oldId: rule.id = newId
