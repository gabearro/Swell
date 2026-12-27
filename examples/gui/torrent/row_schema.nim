## Single source of truth for Swell's optional binary row format. The same
## declarations drive the Nim writer at compile time and the Swift reader at
## project generation. Models never serialize memory layouts or pointers.
import std/strutils

type
  RowModel* = enum
    rowTorrent = "Torrent", rowFile = "TorrentFile", rowPeer = "PeerInfo", rowTracker = "TrackerInfo"
  RowField* = object
    name*, parent*, kind*: string
  RowSchema* = object
    fields*: seq[RowField]
    signature*: uint32

const
  RowCapability* = 0x8000'u16   # App-specific capability in the v5 envelope
  RowValueType* = 0x81'u8
  TraceCapability* = 0x4000'u16 # Polls acknowledge the last applied Overview revision.
  TraceValueType* = 0x82'u8
  RowReceiptCapability* = 0x2000'u16 # Echo the last complete row patch on the next poll.
  RowRepair* = 0x8000'u16  # Response header only. Lower 15 bits are a rolling sequence.
  RowVersion = "SwellRows1"

func declaration(source, model: string): seq[RowField] =
  var inside = false
  for line in source.splitLines:
    let field = line.strip()
    if not inside:
      inside = field.startsWith("model " & model & ":") or field.startsWith("model " & model & " {")
      continue
    if field == "}": break
    if field.len == 0 or field.startsWith("//"): continue
    let tokens = field.strip(chars = {','}).split(':')
    doAssert tokens.len == 2, "Unrecognized " & model & " member: " & field
    result.add(RowField(name: tokens[0].strip, kind: tokens[1].strip))
  doAssert result.len > 0, "Missing " & model & " in app.gui"

func schemaFor*(source: string, model: RowModel): RowSchema =
  # A tag identifies a unique member within a row, including optional
  # groups. A group marker precedes any of its children.
  var signature = RowVersion & $model
  for member in declaration(source, $model):
    result.fields.add(member)
    if member.kind.endsWith("?"):
      for nested in declaration(source, member.kind[0..^2]):
        result.fields.add(RowField(name: nested.name, parent: member.name, kind: nested.kind))
  doAssert result.fields.len <= 127, "The row field set uses two 64-bit masks."
  var names: seq[string]
  for field in result.fields:
    doAssert field.kind in ["String", "Double", "Int", "Bool"] or
      (field.kind.endsWith("?") and field.parent.len == 0)
    doAssert field.name notin names, "Ambiguous field in " & $model & ": " & field.name
    names.add(field.name)
    signature.add("|" & field.parent & "." & field.name & ":" & field.kind)
  # Stable schema discriminator, solely for detecting a mismatched bundle.
  for c in signature:
    result.signature = result.signature * 31'u32 + c.byte.uint32

func allSchemas*(source: string): array[RowModel, RowSchema] =
  for model in RowModel: result[model] = schemaFor(source, model)

func memberTag*(schema: RowSchema, name, kind: string): byte =
  for i, member in schema.fields:
    if member.name == name:
      doAssert member.kind == kind or (kind == "group" and member.kind.endsWith("?")),
        "Wrong type for " & name & ": " & kind & " expected " & member.kind
      return byte(i+1)
  doAssert false, "Missing row field " & name
