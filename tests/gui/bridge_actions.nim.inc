## Binary replay using the same action tags and field IDs as the generated store.
proc input(id: uint16, value: string): PatchField =
  PatchField(fieldId: id, valueType: bridgeTypeString, payload: bytesFromString(value))
proc input(id: uint16, value: int): PatchField =
  PatchField(fieldId: id, valueType: bridgeTypeInt64, payload: encodeInt64Bytes(value.int64))
proc input(id: uint16, value: bool): PatchField =
  PatchField(fieldId: id, valueType: bridgeTypeBool, payload: @[byte(value)])
proc issue(tag: uint32, entries: openArray[PatchField] = [],
           capabilities: uint16 = 0): BridgeDispatchTestResult {.discardable.} =
  var frame: seq[byte]
  appendLeU32(frame, tag)
  appendLeU16(frame, entries.len.uint16)
  appendLeU16(frame, capabilities)
  for entry in entries:
    appendLeU16(frame, entry.fieldId)
    frame.add(entry.valueType)
    frame.add(0)
    appendLeU32(frame, entry.payload.len.uint32)
    frame.add(entry.payload)
  result = dispatchTest(gRuntime, frame)
  doAssert result.status == 0, result.diagnostics

proc stringValue(patch: BridgeDispatchTestResult, id: uint16, expectedType = 0'u8): string =
  let bytes = patch.statePatch
  if bytes.len < 4: return
  let raw = cast[ptr UncheckedArray[uint8]](unsafeAddr bytes[0])
  var offset = 4
  while offset + 8 <= bytes.len:
    let field = decodeLeU16(raw, offset)
    if field == id and expectedType != 0: doAssert bytes[offset + 2] == expectedType
    let size = decodeLeU32(raw, offset + 4).int
    inc offset, 8
    doAssert offset + size <= bytes.len
    if field == id: return decodeStringBytes(bytes.toOpenArray(offset, offset + size - 1))
    inc offset, size

proc library(ids, operation: string, value = "") =
  issue(tagLibraryCommand, [input(fldLibraryIds, ids), input(fldLibraryOperation, operation),
                            input(fldLibraryValue, value)])
