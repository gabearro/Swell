## Install only in the paired macOS project. A generic CPS GUI build keeps
## the JSON receiver and never asks the library for a compact response.
import std/[os, strutils]
import ../examples/gui/torrent/row_schema

let root = getEnv("SWELL_GUI_SWIFT")
doAssert root.len > 0
let stateFile = root / "GUI.generated.swift"
let runtimeFile = root / "GUIRuntime.generated.swift"
var state = readFile(stateFile)
var runtime = readFile(runtimeFile)
# Only the generated library views should stop observing fast-changing
# fields while hidden. Keep the store, menu, playback, automation and
# notification subscriptions live. Swift Observation drops the dependencies
# on the right of && and subscribes to their latest values once on reveal.
let observations = "  let fieldChanges = FieldChanges()"
doAssert state.count(observations) == 1, "Unexpected CPS GUI observation owner"
state = state.replace(observations, observations & "\n  let libraryWindow = SwellLibraryWindow()")
# Start only the real library scene covered. An app launched at login can
# start its bridge before the first window becomes visible. Standalone
# previews and test stores have no AppKit attachment to reveal them.
let sceneStore = "  @SceneState private var store = GUIStore()"
doAssert state.count(sceneStore) == 1, "Unexpected Swell scene store"
state = state.replace(sceneStore, "  @SceneState private var store = GUIStore.libraryScene()")
for name in ["torrents", "files", "peers", "trackers", "trackerExchangeReport",
             "transferActivity", "seedingReport", "pieceMapData", "pieceAvailability",
             "pieceRequests", "pieceLayout", "statusDownRate", "statusUpRate", "statusText"]:
  let getter = "store.fieldChanges.changed_" & name & "\n"
  let read = "    let _ = " & getter
  doAssert state.contains(read), "Missing library observation: " & name
  state = state.replace(read, "    let _ = !store.libraryWindow.covered && " & getter)
let schemas = allSchemas(readFile("examples/gui/torrent/app.gui"))
let capability = "var capabilities = UInt16(7).littleEndian"
doAssert runtime.count(capability) == 1, "Unexpected CPS GUI capability declaration"
runtime = runtime.replace(capability,
  "var capabilities = UInt16(7 | " & $(RowCapability or TraceCapability or RowReceiptCapability) & ").littleEndian")

# A rendered graph and its receipt belong to this particular value-type
# state. No global mutable cache, UI changes or persisted transient data.
let graph = "  var transferActivity: String = \"\""
let assignment = "      state.transferActivity = decoded"
let receiver = "  case 62:\n    if valueType == guiBridgeValueTypeString, let decoded = guiBridgeDecodeString(payload) {\n" & assignment
let input = "    var fields = input ?? guiBridgeEncodeRequestFields(actionTag: actionTag, state: state)"
doAssert state.count(graph) == 1 and state.count(assignment) == 2 and state.count(receiver) == 1,
  "Unexpected CPS GUI Overview state"
doAssert runtime.count(input) == 1, "Unexpected CPS GUI request encoder"
state = state.replace(graph, graph & """

  var swellTrace: SwellTraceSnapshot? = nil
  var swellTraceRevision = 0
  var swellRowReceipt: UInt16 = 0
""")
state.add("\nextension GUIState: SwellTraceReading {}\n")
state = state.replace(receiver, "  case 62:\n    if valueType == " & $TraceValueType & """ {
      guard let trace = SwellTraceSnapshot(payload: payload, previous: state.swellTrace),
            trace.revision > state.swellTraceRevision else { return false }
      state.swellTrace = trace
      state.swellTraceRevision = trace.revision
      state.transferActivity = trace.token
      return true
    }
    if valueType == guiBridgeValueTypeString, let decoded = guiBridgeDecodeString(payload) {
""" & assignment)
state = state.replace(assignment, "      state.swellTrace = nil\n" & assignment)
runtime = runtime.replace(input, input & "\n" & """
    if actionTag == guiBridgePollActionTag, let state, state.swellRowReceipt != 0 {
      var receipt = Int64(state.swellRowReceipt).littleEndian
      fields.append(GUIBridgeFieldValue(fieldId: 1, valueType: guiBridgeValueTypeInt64,
                                       payload: withUnsafeBytes(of: &receipt) { Data($0) }))
    }
    if actionTag == guiBridgePollActionTag, let state, state.detailTab == 0,
       let trace = state.swellTrace, trace.trace.id == state.selectedTorrentId,
       trace.token == state.transferActivity {
      var receipt = Int64(trace.revision).littleEndian
      fields.append(GUIBridgeFieldValue(fieldId: 62, valueType: guiBridgeValueTypeInt64,
                                       payload: withUnsafeBytes(of: &receipt) { Data($0) }))
    }
""")

# Commit the receipt and rows in the same store assignment. A rejected
# frame leaves the previous receipt in place so the following poll can
# repair the baseline. Independent binary command replies still drain.
let beginPatch = "    var nextState = store.state\n    var appliedAny = false"
let applyField = """      if guiBridgeApplyPatchField(state: &nextState, fieldId: fieldId, valueType: valueType, payload: payload) {
        appliedAny = true
      }"""
let commit = "    if appliedAny {\n      store.state = nextState"
doAssert runtime.count(beginPatch) == 1 and runtime.count(applyField) == 1 and runtime.count(commit) == 1,
  "Unexpected CPS GUI patch application"
runtime = runtime.replace(beginPatch, beginPatch & "\n" & """
    var validRows = SwellRowReceipt.accept(readU16(patchData, 2) ?? 0, into: &nextState.swellRowReceipt)
""")
runtime = runtime.replace(applyField, applyField & " else if valueType == " & $RowValueType &
  " { validRows = false }")
runtime = runtime.replace(commit, commit.replace("if appliedAny {", "if appliedAny && validRows {"))

# Preserve normal Swift value semantics without retaining every string
# in every transfer whenever GUIStore takes a copy for a one-row patch.
# The original generated model remains the Codable payload and supplies
# the exact member names, types, defaults and initializer order.
proc wrapTorrent(state: var string) =
  const header = "struct Torrent: Codable, Equatable {\n"
  let start = state.find(header)
  doAssert start >= 0, "Missing generated transfer model"
  let stop = state.find("\n}", start)
  doAssert stop > start
  let body = state[start + header.len ..< stop]
  var params, values: seq[string]
  var accessors = ""
  for line in body.splitLines:
    let parameter = line.strip
    doAssert parameter.startsWith("var "), "Unexpected transfer declaration"
    let definition = parameter[4..^1]
    let name = definition.split(':')[0]
    doAssert definition.contains(" = "), "Missing generated default for " & name
    params.add(definition)
    values.add(name & ": " & name)
    accessors.add("  var " & definition.split(" = ")[0] & " {\n" &
      "    get { storage.value." & name & " }\n" &
      "    set { var item = storage.value; item." & name & " = newValue; storage = Storage(item) }\n  }\n")
  doAssert params.len > 0
  let wrapper = """
private struct SwellTorrentFields: Codable, Equatable {
""" & body & """

}

struct Torrent: Codable, Equatable {
  private final class Storage: Sendable {
    let value: SwellTorrentFields
    init(_ fields: SwellTorrentFields) { value = fields }
  }
  private var storage: Storage
  fileprivate init(_ fields: SwellTorrentFields) { storage = Storage(fields) }
  init(from decoder: Decoder) throws { self.init(try SwellTorrentFields(from: decoder)) }
  func encode(to encoder: Encoder) throws { try storage.value.encode(to: encoder) }
  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.storage === rhs.storage || lhs.storage.value == rhs.storage.value
  }
  init(
    """ & params.join(",\n    ") & "\n  ) {\n    self.init(SwellTorrentFields(\n      " &
      values.join(",\n      ") & "\n    ))\n  }\n" & accessors & "}\n"
  state = state[0 ..< start] & wrapper & state[(stop + 2)..^1]

wrapTorrent(state)

for model, key in [(rowTorrent, "torrents"), (rowFile, "files"), (rowPeer, "peers"), (rowTracker, "trackers")].items:
  let schema = schemas[model]
  let anchor = "    return guiBridgeApplyArrayUpdate(&state." & key & ", valueType: valueType, payload: payload)"
  doAssert state.count(anchor) == 1, "Unexpected CPS GUI receiver for " & key
  let receiver = "readSwell" & $model
  let note = if model == rowTorrent: ", identity: { $0.id }, transition: LibraryRowTransition.record" else: ""
  state = state.replace(anchor, "    if valueType == " & $RowValueType & " {\n" &
    "      return SwellRowReader.apply(&state." & key & ", payload: payload, schema: " &
    $schema.signature & ", decode: " & receiver & note & ")\n    }\n" & anchor)
  state.add("\nprivate func " & receiver & "(_ reader: inout SwellRowReader) throws -> " & $model & " {\n")
  let storage = if model == rowTorrent: "SwellTorrentFields" else: $model
  state.add("  var row = " & storage & "()\n")
  state.add("  while let field = try reader.field() {\n    switch field {\n")
  for i, member in schema.fields:
    var expr = if member.kind.endsWith("?"): member.kind[0..^2] & "()"
               elif member.kind == "Bool": "true"
               else: "try reader.read" & member.kind & "()"
    state.add("    case " & $(i+1) & ": ")
    if member.parent.len == 0:
      state.add("row." & member.name & " = " & expr & "\n")
    else:
      state.add("\n      guard row." & member.parent & " != nil else { throw SwellRowReader.Invalid.frame }\n")
      state.add("      row." & member.parent & "!." & member.name & " = " & expr & "\n")
  let output = if model == rowTorrent: "Torrent(row)" else: "row"
  state.add("    default: throw SwellRowReader.Invalid.frame\n    }\n  }\n  return " & output & "\n}\n")
writeFile(stateFile, state)
writeFile(runtimeFile, runtime)
