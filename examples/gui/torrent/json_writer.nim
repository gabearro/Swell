## Compact JSON for session saves and UI patches. Only internal ASCII
## field names can be written as keys. Escape all user and peer values.

type
  JsonWriter = object
    buf: string
    needsComma: bool  # track whether next value needs a leading comma

proc initJsonWriter(capacity: int = 4096): JsonWriter =
  result.buf = newStringOfCap(capacity)
  result.needsComma = false

proc sep(w: var JsonWriter) {.inline.} =
  if w.needsComma: w.buf.add ','
  w.needsComma = true

proc beginArray(w: var JsonWriter) {.inline.} =
  w.sep()
  w.buf.add '['
  w.needsComma = false

proc endArray(w: var JsonWriter) {.inline.} =
  w.buf.add ']'
  w.needsComma = true

proc beginObject(w: var JsonWriter) {.inline.} =
  w.sep()
  w.buf.add '{'
  w.needsComma = false

proc endObject(w: var JsonWriter) {.inline.} =
  w.buf.add '}'
  w.needsComma = true

proc key(w: var JsonWriter, k: string) {.inline.} =
  w.sep()
  w.buf.add '"'
  w.buf.add k  # keys are all ASCII literals — no escaping needed
  w.buf.add '"'
  w.buf.add ':'
  w.needsComma = false

proc writeString(w: var JsonWriter, v: string) {.inline.} =
  w.sep()
  w.buf.add '"'
  for c in v:
    case c
    of '"': w.buf.add "\\\""
    of '\\': w.buf.add "\\\\"
    of '\n': w.buf.add "\\n"
    of '\r': w.buf.add "\\r"
    of '\t': w.buf.add "\\t"
    of '\0'..'\x08', '\x0b', '\x0c', '\x0e'..'\x1f':
      w.buf.add "\\u00"
      const hexChars = "0123456789abcdef"
      w.buf.add hexChars[c.ord shr 4]
      w.buf.add hexChars[c.ord and 0xf]
    else:
      w.buf.add c
  w.buf.add '"'

proc writeInt(w: var JsonWriter, v: SomeInteger) {.inline.} =
  w.sep()
  w.buf.addInt v

proc writeFloat(w: var JsonWriter, v: float) {.inline.} =
  w.sep()
  # JSON rejects NaN and infinities. One bad sample must not invalidate
  # all rows in a library or peer list.
  if v > NegInf and v < Inf:
    w.buf.addFloat v
  else:
    w.buf.add '0'

proc writeBool(w: var JsonWriter, v: bool) {.inline.} =
  w.sep()
  w.buf.add(if v: "true" else: "false")

proc finish(w: var JsonWriter): string {.inline.} =
  move w.buf

template writeField(w: var JsonWriter, name: static string, value: untyped) =
  w.key(name)
  when value is string: w.writeString(value)
  elif value is bool: w.writeBool(value)
  elif value is SomeInteger: w.writeInt(value)
  elif value is SomeFloat: w.writeFloat(value)
  else: {.error: "Missing session field encoder".}
