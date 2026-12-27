## Shared UI row encoding. Readers opt in on each request. When absent, the
## identical row projection uses the standard CPS GUI JSON updates.
const AppRows = allSchemas(staticRead(currentSourcePath().parentDir / "app.gui"))

type
  RowOperation = enum replaceRows, appendRows, changeRows
  RowWriter[model: static RowModel] = object
    compact: bool
    mode: RowOperation
    bytes: seq[byte]
    json: JsonWriter

proc initRows(model: static RowModel, compact: bool, total, count: int,
              offsets: openArray[int], appendFrom = -1): RowWriter[model] =
  result.compact = compact
  result.mode = if offsets.len > 0: changeRows
                elif appendFrom >= 0: appendRows else: replaceRows
  let previous = case result.mode
    of changeRows: total
    of appendRows: appendFrom
    of replaceRows: 0
  if compact:
    const size = [270, 72, 152, 144][ord(model)]
    result.bytes = newSeqOfCap[byte](13 + count * size)
    const signature = AppRows[model].signature
    result.bytes.appendLeU32(signature)
    result.bytes.add(byte(result.mode))
    result.bytes.appendLeU32(uint32(previous))
    result.bytes.appendLeU32(uint32(count))
  else:
    const size = [1960, 128, 192, 256][ord(model)]
    result.json = initJsonWriter(count * size)
    if result.mode == changeRows:
      result.json.beginIndexedRows(total, offsets)
    elif result.mode == appendRows:
      result.json.beginObject()
      result.json.writeField("previousCount", previous)
      result.json.writeField("removeFirst", 0)
      result.json.key("items")
    result.json.beginArray()

proc beginRow[M](w: var RowWriter[M], index: int) {.inline.} =
  if w.compact:
    if w.mode == changeRows: w.bytes.appendLeU32(uint32(index))
  else: w.json.beginObject()

proc endRow[M](w: var RowWriter[M]) {.inline.} =
  if w.compact: w.bytes.add(0)
  else: w.json.endObject()

proc beginGroup[M](w: var RowWriter[M], name: static string) {.inline.} =
  const tag = AppRows[M].memberTag(name, "group")
  if w.compact: w.bytes.add(tag)
  else:
    w.json.key(name)
    w.json.beginObject()

proc endGroup[M](w: var RowWriter[M]) {.inline.} =
  if not w.compact: w.json.endObject()

proc writeWord(bytes: var seq[byte], value: uint64) {.inline.} =
  when cpuEndian == littleEndian:
    let base = bytes.len
    bytes.setLen(base + 8)
    copyMem(addr bytes[base], unsafeAddr value, 8)
  else:
    bytes.appendLeU32(uint32(value and 0xffffffff'u64))
    bytes.appendLeU32(uint32(value shr 32))

proc writeField[M, V](w: var RowWriter[M], name: static string, value: V) {.inline.} =
  const kind = when V is bool: "Bool"
               elif V is SomeInteger: "Int"
               elif V is SomeFloat: "Double"
               elif V is string: "String"
               else: {.error: "Missing row member encoder".}
  const tag = AppRows[M].memberTag(name, kind)
  if not w.compact:
    w.json.writeField(name, value)
    return
  # The first member is mandatory even when zero. Omitting default values
  # is safe because each item replaces a whole row, including optional groups.
  when V is bool:
    if value: w.bytes.add(tag)
  elif V is SomeInteger:
    if tag == 1 or value != 0:
      w.bytes.add(tag)
      w.bytes.writeWord(cast[uint64](value.int64))
  elif V is SomeFloat:
    if value != 0 and value > NegInf and value < Inf:
      w.bytes.add(tag)
      w.bytes.writeWord(cast[uint64](value.float64))
  elif V is string:
    if tag == 1 or value.len > 0:
      w.bytes.add(tag)
      w.bytes.appendLeU32(uint32(value.len))
      if value.len > 0:
        let base = w.bytes.len
        w.bytes.setLen(base + value.len)
        copyMem(addr w.bytes[base], unsafeAddr value[0], value.len)

proc finishRows[M](fields: var seq[PatchField], id: uint16, w: var RowWriter[M]) =
  if w.compact:
    addPatchField(fields, id, RowValueType, move w.bytes)
  else:
    w.json.endArray()
    if w.mode == replaceRows:
      addPatchJsonStringField(fields, id, w.json.finish())
    else:
      w.json.endObject()
      let kind = if w.mode == changeRows: bridgeTypeIndexedUpdate else: bridgeTypeArrayUpdate
      addPatchField(fields, id, kind, bytesFromString(w.json.finish()))
