## The generic generator serializes every editable scalar for each action.
## Reuse its tags, field IDs, types and encoders, choosing the fields before
## constructing any Data. This only affects Swell's paired Swift client.
import std/[os, strutils, tables]

let root = getEnv("SWELL_GUI_SWIFT")
doAssert root.len > 0
let path = root / "GUI.generated.swift"
let source = readFile(path)

proc position(anchor: string, start = 0): int =
  result = source.find(anchor, start)
  doAssert result >= 0, "Missing CPS GUI declaration: " & anchor

let tagStart = position("func guiActionTag(_ action: GUIAction) -> UInt32 {")
let tagEnd = position("\n}", tagStart)
var tags = initTable[string, string]()
for line in source[tagStart ..< tagEnd].splitLines:
  if line.startsWith("  case ."):
    let parts = line[8..^1].split(": return ")
    doAssert parts.len == 2 and parts[1].allCharsInSet(Digits), "Unexpected action: " & line
    tags[parts[0]] = parts[1]

let encoder = position("func guiBridgeEncodeRequestFields(")
let first = position("  var out: [GUIBridgeFieldValue] = []\n", encoder) +
            "  var out: [GUIBridgeFieldValue] = []\n".len
let last = position("  return out\n}", first)
var fields = initTable[string, string]()
for line in source[first ..< last].splitLines:
  if line.len == 0: continue
  doAssert line.startsWith("  out.append(GUIBridgeFieldValue(") and line.count("state.") == 1,
    "Unexpected scalar encoder: " & line
  let name = line.split("state.")[1].split({' ', ')'})[0]
  doAssert name.len > 0 and name notin fields
  fields[name] = line.strip

proc encode(names: string, indent = "    "): string =
  for name in names.splitWhitespace:
    doAssert name in fields, "Missing generated input field: " & name
    result.add(indent & fields[name] & "\n")

var body = "  switch actionTag {\n"
proc request(actions: string, names = "", extra = "") =
  var cases: seq[string]
  for action in actions.splitWhitespace:
    doAssert action in tags, "Unknown or repeated action: " & action
    cases.add(tags[action])
    tags.del(action)
  if names.len == 0: return
  body.add("  case " & cases.join(", ") & ": // " & actions & "\n")
  body.add("    out.reserveCapacity(" & $names.splitWhitespace.len & ")\n")
  body.add(encode(names) & extra)

# Swift resets the tab when clearing selection. File edits and layout reads
# also need a consistent detail owner, independently of actionTorrentId.
const selection = "selectedTorrentId detailTab"
request("selectTorrent setDetailTab navigateTransfer readPieceLayout", selection)
request("setFilePriority", selection & " actionTorrentId actionPriority")
request("setAllFilePriorities", selection & " actionPriority")
request("downloadOnlyFile", selection & " actionTorrentId")
request("pauseTorrent resumeTorrent recheckTorrent openInFinder copyMagnetLink showRemoveConfirm",
        "actionTorrentId")
request("removeTorrent confirmRemove", "actionTorrentId removeDeleteFiles")
request("toggleRemoveFiles", "removeDeleteFiles")
request("changeTorrentLocation", "actionTorrentId locationPath locationMove")

# A dialog response echoes the other sheets' visibility. In particular,
# cancelling Remove is Swift-only and must not reopen it on a later Save.
# Keep a live Add draft intact if Settings is saved in another window.
const dialogs = "showAddTorrent showSettings showRemoveConfirm removeDeleteFiles"
const draft = "addMagnetLink addTorrentPath"
const add = dialogs & " " & draft & " addDownloadDir addPaused addFilePriorities"
request("addTorrentFromFile", add & " addSeedSource")
request("addTorrentFromMagnet", add)
request("torrentFileSelected magnetLinkChanged previewTorrent", draft)
request("dropTorrentFile", dialogs & " addTorrentPath")
request("dropTorrents", dialogs & " importSources")
request("importTransfers", "importSources importFolder importPolicy")
request("validateImports", "importSources importPolicy")
request("libraryCommand", "libraryIds libraryOperation libraryValue",
  "    if state.libraryOperation == \"duplicate\" {\n" & encode(dialogs, "      ") & "    }\n")
request("setDownloadDir", "downloadDir")
request("setDhtEnabled", "dhtEnabled")
request("saveSettings", dialogs &
  " downloadDir listenPort maxDownloadRate maxUploadRate downloadBandwidthUnit uploadBandwidthUnit" &
  " bandwidthPercent maxPeers dhtEnabled pexEnabled lsdEnabled utpEnabled webSeedEnabled" &
  " trackerScrapeEnabled holepunchEnabled encryptionMode portMappingEnabled pauseAfterDownload" &
  " maxConcurrent scheduleRules incompleteDir completedDir superSeedingDefault shareModeDefault" &
  " shareTargetDefault trackerExchangeDefault magnetPeersEnabled httpSeedsEnabled urlSeedsEnabled" &
  " trackerIpHintsEnabled trackerUrlDataEnabled dhtScrapeEnabled dhtItemsEnabled dhtSampleRepliesEnabled" &
  " optimisticVerificationEnabled blockRacingEnabled incomingPeersEnabled webTorrentEnabled",
  "    if state.showAddTorrent {\n" & encode(draft, "      ") & "    }\n" &
  "    if !state.settingsEdits.isEmpty {\n" & encode("settingsEdits", "      ") & "    }\n")

# Polls, commands without arguments, Swift-only actions and the two binary
# message channels never need a state snapshot. Require a deliberate choice
# for each newly generated action.
request("poll startPoll pauseAll resumeAll showAddTorrent hideAddTorrent showSettings hideSettings" &
        " hideRemoveConfirm setBandwidth50 setBandwidth80 setBandwidth100 appShutdown toggleSidebar" &
        " checkRouter cancelPreview readPreview connectionCommand suspendLibraryDisplay resumeLibraryDisplay")
doAssert tags.len == 0, "Missing input projection for " & $tags
body.add("  default: break\n  }\n")
writeFile(path, source[0 ..< first] & body & source[last .. ^1])
