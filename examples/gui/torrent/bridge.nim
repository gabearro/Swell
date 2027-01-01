## Nim bridge logic for the BitTorrent GUI client.
##
## Connects the SwiftUI GUI to the CPS BitTorrent client via C FFI.
## The bridge runs a background CPS event loop thread for BitTorrent networking,
## communicating with the main (Swift) thread via lock-free mailbox queues.
##
## Threading model:
##   - Main thread (Swift): calls bridgeDispatch(). Owns gTorrents state.
##   - Event loop thread (CPS): runs TorrentClient tasks. Owns gClients table.
##   - Communication: two lock-free mailboxes (Treiber stack + atomic exchange).
##   - Command wake: a nonblocking pipe signals an AsyncEvent on the reactor.
##   - Under --mm:atomicArc, ref-counted types (strings, seqs) are thread-safe.
##
## Payload contract (ABI v5):
## - 4 bytes: action tag (u32 little-endian)
## - 2 bytes: request field count (u16 little-endian)
## - 2 bytes: capabilities (bits 0-2 append, indexed updates and binary
##   messages, bits 13-15 row receipts, Overview receipts and compact rows)
## - repeated fields:
##   - 2 bytes field id, 1 byte type, 1 byte reserved, 4 bytes payload length
##   - N bytes field payload

import std/nativesockets
from std/net import isIpAddress
from std/unicode import validateUtf8, runes
import std/locks
import std/base64 as b64
import cps/runtime
import cps/transform
import cps/eventloop
import cps/mt/mtruntime
import cps/bittorrent/client
import cps/bittorrent/storage
import ./atomic_save
import ./descriptor_budget
import ./desktop_effects
export BridgeEffectKind
import ./magnet_cache
import ./library_edits
import ./duplicate_policy
import ./relocation
import ./download_policy
import ./transfer_policy
import ./seed_insights
import ./transfer_lifecycle
import ./protocol_settings
import ./tracker_display
import ./connection_settings
import ./dht_index
import ./piece_map
import ./piece_strip
import ./row_schema
import ./file_progress
import cps/bittorrent/ratelimit
import cps/bittorrent/metainfo
import cps/bittorrent/metadata
import cps/bittorrent/pieces
import cps/bittorrent/peer
import ./peer_diagnostics
import ./peer_rates
import ./activity_archive
import cps/bittorrent/peerid
import cps/bittorrent/extensions
import cps/bittorrent/mse
import cps/concurrency/channels
import cps/concurrency/sync
import cps/private/spinlock
import cps/io/tcp
import cps/io/timeouts
import cps/io/nat
import ./port_mapping
import ./listener_reachability
import cps/bittorrent/utp_stream
import cps/bittorrent/utils
# completion_folders uses anyIt with either version of the magnet parser.
from std/sequtils import count, anyIt

import std/[algorithm, json, os, strutils, times, monotimes, atomics, posix, uri, tables, sets, math, deques]

# ============================================================
# Debug logging (lock-free buffered)
# ============================================================
#
# logBridge() is called at high frequency (~20+/sec per torrent) from both
# the event loop thread and CPS tasks. Synchronous writeLine would block
# the caller on every call. Instead, messages are pushed to a lock-free
# Treiber stack and flushed to disk in batches by a periodic timer.
#
# In production builds (without -d:bridgeDebug), logging is compiled out.

const enableBridgeLog* = defined(bridgeDebug) or not defined(release)

var gLogFile: File
var gLogReady: bool = false
# gLogBuffer declared after Mailbox type definition below

# ============================================================
# Lock-free mailbox (Treiber stack with atomic-exchange batch drain)
# ============================================================
#
# Replaces the previous lock-protected Mailbox that used Lock + seq[T].
# The lock could block the reactor thread when contended with workers,
# stalling all I/O processing.
#
# This implementation uses a Treiber stack (lock-free LIFO linked list):
#   - send(): CAS-push a node to the stack head (lock-free, wait-free
#     for single producer, lock-free for multiple producers)
#   - drainAll(): atomic exchange of the head pointer (wait-free),
#     then reverse to restore FIFO order
#
# AtomicARC protects reference counts. The process allocator (-d:useMalloc)
# keeps both nodes and moved payloads valid after the producer exits.
# Values are moved into nodes via copyMem + zeroMem (equivalent to =sink
# for built-in managed types: string, seq, ref).

const MailboxMaxCapacity = 16384  # Soft cap to prevent runaway growth
const LocationSlots = 2  # One copy and one comparison can make progress together.

type
  MailboxNode[T] = object
    next: ptr MailboxNode[T]
    value: T

  Mailbox[T] = object
    head: Atomic[pointer]   # ptr MailboxNode[T], Treiber stack top
    count: Atomic[int]      # Approximate count for soft capacity check

proc initMailbox[T](mb: var Mailbox[T]) =
  mb.head.store(nil, moRelaxed)
  mb.count.store(0, moRelaxed)

proc send[T](mb: var Mailbox[T], item: sink T, critical = false): bool =
  ## Producer: push an item.  Lock-free (CAS loop).
  ## Returns false if at capacity (item is destroyed by caller).
  if not critical and mb.count.load(moRelaxed) >= MailboxMaxCapacity:
    return false
  let node = cast[ptr MailboxNode[T]](allocShared0(sizeof(MailboxNode[T])))
  copyMem(addr node.value, unsafeAddr item, sizeof(T))
  zeroMem(unsafeAddr item, sizeof(T))
  # CAS-push to Treiber stack
  var oldHead = mb.head.load(moRelaxed)
  while true:
    node.next = cast[ptr MailboxNode[T]](oldHead)
    if mb.head.compareExchangeWeak(oldHead, cast[pointer](node),
                                   moRelease, moRelaxed):
      break
    # oldHead updated by CAS failure — retry
  discard mb.count.fetchAdd(1, moRelaxed)
  true

proc drainAll[T](mb: var Mailbox[T]): seq[T] =
  ## Consumer: atomically take all pending items in FIFO order.
  ## Wait-free (single atomic exchange) + single-pass in-place reversal.
  let head = cast[ptr MailboxNode[T]](mb.head.exchange(nil, moAcquireRelease))
  if head == nil:
    return @[]
  # Reverse the LIFO linked list in-place to get FIFO order (single pass)
  var prev: ptr MailboxNode[T] = nil
  var node = head
  var n = 0
  while node != nil:
    let next = node.next
    node.next = prev
    prev = node
    node = next
    inc n
  # Extract values from reversed list (now in FIFO order)
  result = newSeq[T](n)
  node = prev  # prev is now the head of the reversed list
  var i = 0
  while node != nil:
    let next = node.next
    copyMem(addr result[i], addr node.value, sizeof(T))
    zeroMem(addr node.value, sizeof(T))
    deallocShared(node)
    node = next
    inc i
  discard mb.count.fetchSub(n, moRelaxed)

# ============================================================
# Debug logging: lock-free buffer + periodic flush
# ============================================================

var gLogBuffer: Mailbox[string]
type SessionSave = object
  revision: uint64
  # The writer and relocation/ejection retries can outlive each other.
  # Share only the immutable JSON bytes, never the move-specific sources.
  encoded: ref string
  librarySources: seq[string]  # populated only for post-move cleanup

func data(snapshot: SessionSave): lent string {.inline.} =
  ## A positive revision owns an immutable snapshot.
  snapshot.encoded[]

var gPendingSessionSave: Mailbox[SessionSave]
var gNextRevision: uint64       # UI thread
var gSavedRevision: Atomic[uint64]  # written under gSessionWriter, observed by UI polls
# Only writers contend. Polls and UI actions never wait for disk I/O.
var gSessionWriter: Lock
initLock(gSessionWriter)

proc flushLogBuffer*() =
  ## Flush buffered log messages to disk. Called from timer callback or shutdown.
  if gLogBuffer.count.load(moAcquire) == 0: return
  if not gLogReady:
    gLogReady = gLogFile.open("/tmp/torrent_bridge_debug.log", fmAppend)
  if not gLogReady:
    # Can't open file — drain and discard to prevent unbounded growth
    discard gLogBuffer.drainAll()
    return
  let lines = gLogBuffer.drainAll()
  for line in lines:
    gLogFile.writeLine(line)
  if lines.len > 0:
    gLogFile.flushFile()

proc logBridge(msg: string) {.inline.} =
  when enableBridgeLog:
    let line = "[" & $epochTime() & "] " & msg
    discard gLogBuffer.send(line)

# ============================================================
# Crash signal handler (SIGSEGV / SIGABRT / SIGBUS)
# ============================================================
#
# On fatal signals, flush the log buffer and write a crash marker to the log
# file so we get diagnostics even when the process dies from a segfault.
# This runs in signal context, so only async-signal-safe operations are used
# (write(), _exit()). The lock-free log buffer drain is safe in signal
# context because drainAll uses a single atomic exchange (wait-free).

var gCrashHandlerInstalled: bool = false

proc crashSignalHandler(sig: cint) {.noconv.} =
  # Async-signal-safe crash handler: only uses write() syscall and sigaction().
  # No heap allocation, no Nim File I/O, no string conversion.
  var msg: cstring
  if sig == SIGSEGV: msg = cstring"[CRASH] SIGSEGV (segmentation fault)\n"
  elif sig == SIGBUS: msg = cstring"[CRASH] SIGBUS (bus error)\n"
  elif sig == SIGABRT: msg = cstring"[CRASH] SIGABRT (abort)\n"
  else: msg = cstring"[CRASH] Unknown signal\n"
  # Write to stderr (fd 2) — always available, no allocation
  discard posix.write(2, msg, msg.len)
  # Also write to log file fd if open (async-signal-safe)
  if gLogReady:
    let fd = getFileHandle(gLogFile)
    discard posix.write(fd, msg, msg.len)
  # Re-raise the signal with default handler to get proper exit code
  var act: Sigaction
  act.sa_handler = SIG_DFL
  discard sigaction(sig, act, nil)
  discard posix.raise(sig)

proc installCrashHandler() =
  if gCrashHandlerInstalled:
    return
  gCrashHandlerInstalled = true
  var act: Sigaction
  act.sa_handler = crashSignalHandler
  discard sigemptyset(act.sa_mask)
  act.sa_flags = SA_RESETHAND.cint  # One-shot: reset to default after first delivery
  discard sigaction(SIGSEGV, act, nil)
  discard sigaction(SIGBUS, act, nil)
  discard sigaction(SIGABRT, act, nil)

# ============================================================
# Action tags (must match action declaration order in app.gui)
# ============================================================

# The Swift generator assigns tags in declaration order. Derive the same
# ordering here, including Swift-only actions, for standalone bridge builds.
func declaredActions(source: string): seq[string] {.compileTime.} =
  for line in source.splitLines:
    let declaration = line.strip()
    if declaration.startsWith("action "):
      result.add declaration[7..^1].split({'(', ' '}, maxsplit = 1)[0]

const actionNames = declaredActions(staticRead(currentSourcePath().parentDir / "app.gui"))

func actionTagFor(name: string): uint32 {.compileTime.} =
  let index = actionNames.find(name)
  doAssert index >= 0, "Missing GUI action " & name
  index.uint32

const
  tagPoll = actionTagFor("Poll")
  tagStartPoll = actionTagFor("StartPoll")
  tagAddTorrentFromFile = actionTagFor("AddTorrentFromFile")
  tagAddTorrentFromMagnet = actionTagFor("AddTorrentFromMagnet")
  tagRemoveTorrent = actionTagFor("RemoveTorrent")
  tagPauseTorrent = actionTagFor("PauseTorrent")
  tagResumeTorrent = actionTagFor("ResumeTorrent")
  tagPauseAll = actionTagFor("PauseAll")
  tagResumeAll = actionTagFor("ResumeAll")
  tagSelectTorrent = actionTagFor("SelectTorrent")
  tagNavigateTransfer = actionTagFor("NavigateTransfer")
  tagSetDetailTab = actionTagFor("SetDetailTab")
  tagSuspendLibraryDisplay = actionTagFor("SuspendLibraryDisplay")
  tagResumeLibraryDisplay = actionTagFor("ResumeLibraryDisplay")
  tagShowAddTorrent = actionTagFor("ShowAddTorrent")
  tagHideAddTorrent = actionTagFor("HideAddTorrent")
  tagShowSettings = actionTagFor("ShowSettings")
  tagHideSettings = actionTagFor("HideSettings")
  tagShowRemoveConfirm = actionTagFor("ShowRemoveConfirm")
  tagHideRemoveConfirm = actionTagFor("HideRemoveConfirm")
  tagConfirmRemove = actionTagFor("ConfirmRemove")
  tagSaveSettings = actionTagFor("SaveSettings")
  tagCheckRouter = actionTagFor("CheckRouter")
  tagChangeTorrentLocation = actionTagFor("ChangeTorrentLocation")
  tagSetBandwidth50 = actionTagFor("SetBandwidth50")
  tagSetBandwidth80 = actionTagFor("SetBandwidth80")
  tagSetBandwidth100 = actionTagFor("SetBandwidth100")
  tagSetDownloadDir = actionTagFor("SetDownloadDir")
  tagSetDhtEnabled = actionTagFor("SetDhtEnabled")
  tagSetFilePriority = actionTagFor("SetFilePriority")
  tagSetAllFilePriorities = actionTagFor("SetAllFilePriorities")
  tagDownloadOnlyFile = actionTagFor("DownloadOnlyFile")
  tagTorrentFileSelected = actionTagFor("TorrentFileSelected")
  tagMagnetLinkChanged = actionTagFor("MagnetLinkChanged")
  tagToggleRemoveFiles = actionTagFor("ToggleRemoveFiles")
  tagCopyMagnetLink = actionTagFor("CopyMagnetLink")
  tagOpenInFinder = actionTagFor("OpenInFinder")
  tagRecheckTorrent = actionTagFor("RecheckTorrent")
  tagDropTorrentFile = actionTagFor("DropTorrentFile")
  tagAppShutdown = actionTagFor("AppShutdown")
  tagLibraryCommand = actionTagFor("LibraryCommand")
  tagPreviewTorrent = actionTagFor("PreviewTorrent")
  tagCancelPreview = actionTagFor("CancelPreview")
  tagReadPreview = actionTagFor("ReadPreview")
  tagImportTransfers = actionTagFor("ImportTransfers")
  tagValidateImports = actionTagFor("ValidateImports")
  tagDropTorrents = actionTagFor("DropTorrents")
  tagReadPieceLayout = actionTagFor("ReadPieceLayout")
  tagConnectionCommand = actionTagFor("ConnectionCommand")

const
  bridgeTypeBool = 1'u8
  bridgeTypeInt64 = 2'u8
  bridgeTypeDouble = 3'u8
  bridgeTypeString = 4'u8
  bridgeTypeJson = 5'u8
  bridgeTypeArrayUpdate = 6'u8    # request flag bit 0
  bridgeTypeIndexedUpdate = 7'u8  # request flag bit 1
  bridgeTypeMessage = 8'u8        # request flag bit 2

const
  # Field IDs must match the positional order in app.gui state block.
  # The Swift codegen assigns sequential IDs starting from 1.
  fldTorrents = 1'u16
  fldSelectedTorrentId = 2'u16
  fldFiles = 3'u16
  fldPeers = 4'u16
  fldTrackers = 5'u16
  fldDetailTab = 6'u16
  fldPieceMapData = 7'u16
  fldShowAddTorrent = 8'u16
  fldAddMagnetLink = 9'u16
  fldAddTorrentPath = 10'u16
  fldShowSettings = 11'u16
  fldDownloadDir = 12'u16
  fldListenPort = 13'u16
  fldMaxDownloadRate = 14'u16
  fldMaxUploadRate = 15'u16
  fldDownloadBandwidthUnit = 16'u16
  fldUploadBandwidthUnit = 17'u16
  fldBandwidthPercent = 18'u16
  fldMaxPeers = 19'u16
  fldDhtEnabled = 20'u16
  fldPexEnabled = 21'u16
  fldLsdEnabled = 22'u16
  fldUtpEnabled = 23'u16
  fldWebSeedEnabled = 24'u16
  fldTrackerScrapeEnabled = 25'u16
  fldHolepunchEnabled = 26'u16
  fldEncryptionMode = 27'u16
  fldActionPriority = 28'u16
  fldSettingsTab = 29'u16
  fldStatusDownRate = 30'u16
  fldStatusUpRate = 31'u16
  fldStatusDhtNodes = 32'u16
  fldPollActive = 33'u16
  fldStatusText = 34'u16
  fldShowRemoveConfirm = 35'u16
  fldRemoveDeleteFiles = 36'u16
  fldActionTorrentId = 37'u16
  fldNatProtocol = 38'u16
  fldNatExternalIp = 39'u16
  fldNatGatewayIp = 40'u16
  fldNatLocalIp = 41'u16
  fldNatDoubleNat = 42'u16
  fldNatOuterProtocol = 43'u16
  fldNatOuterGatewayIp = 44'u16
  fldNatPortsForwarded = 45'u16
  fldNatActiveMappings = 46'u16
  fldAddError = 47'u16
  fldSettingsError = 48'u16
  fldPortMappingEnabled = 49'u16
  # Field 50 (sidebarVisible) is local to Swift.
  fldAddDownloadDir = 51'u16
  fldAddPaused = 52'u16
  fldPauseAfterDownload = 53'u16
  fldNatDetail = 54'u16
  fldNatTcpMapping = 55'u16
  fldNatUdpMapping = 56'u16
  fldRouterCheck = 57'u16
  fldLocationPath = 58'u16
  fldLocationMove = 59'u16
  fldPieceAvailability = 60'u16
  fldPieceRequests = 61'u16
  fldTransferActivity = 62'u16
  fldLibraryIds = 63'u16
  fldLibraryOperation = 64'u16
  fldLibraryValue = 65'u16
  fldAddFilePriorities = 66'u16
  fldAddPreviewSource = 67'u16
  fldAddPreviewJSON = 68'u16
  fldAddPreviewError = 69'u16
  fldMaxConcurrent = 70'u16
  fldScheduleRules = 71'u16
  fldActiveSchedule = 72'u16
  fldPreviewRequest = 73'u16
  fldPreviewResult = 74'u16
  fldImportSources = 75'u16
  fldImportFolder = 76'u16
  fldImportPolicy = 77'u16
  fldImportResult = 78'u16
  fldImportSavedRevision = 79'u16
  fldSourceCacheKeys = 80'u16
  fldAddSeedSource = 81'u16
  fldCheckedImports = 82'u16
  fldPieceLayout = 83'u16
  fldIncompleteDir = 84'u16
  fldCompletedDir = 85'u16
  fldConnectionRequest = 86'u16
  fldConnectionReplies = 87'u16
  fldTrackerExchangeReport = 88'u16
  fldSuperSeedingDefault = 89'u16
  fldShareModeDefault = 90'u16
  fldShareTargetDefault = 91'u16
  fldTrackerExchangeDefault = 92'u16
  fldMagnetPeersEnabled = 93'u16
  fldHttpSeedsEnabled = 94'u16
  fldUrlSeedsEnabled = 95'u16
  fldTrackerIpHintsEnabled = 96'u16
  fldTrackerUrlDataEnabled = 97'u16
  fldDhtScrapeEnabled = 98'u16
  fldDhtItemsEnabled = 99'u16
  fldDhtSampleRepliesEnabled = 100'u16
  fldOptimisticVerificationEnabled = 101'u16
  fldBlockRacingEnabled = 102'u16
  fldIncomingPeersEnabled = 103'u16
  fldRouterMappings = 104'u16
  # 105 is the native form's removal target.
  fldWebTorrentEnabled = 106'u16
  fldWebTorrentAvailable = 107'u16
  fldNatIpv6Firewall = 108'u16
  fldNatInbound4 = 109'u16
  fldNatInbound6 = 110'u16
  fldAddSwarmJSON = 111'u16
  fldAutomaticQueue = 115'u16
  fldUndoTitle = 116'u16
  fldDuplicateInfo = 117'u16
  fldUndoRevision = 118'u16
  fldSeedingReport = 119'u16
  fldSettingsOptions = 120'u16
  fldSettingsEdits = 121'u16
  fldActivitySample = 112'u16
  fldDriveReport = 113'u16
  fldBandwidthState = 114'u16

const
  dmTorrents = 1'u32 shl 0
  dmFiles = 1'u32 shl 1
  dmPeers = 1'u32 shl 2
  dmTrackers = 1'u32 shl 3
  dmPieceCells = 1'u32 shl 4
  dmStatus = 1'u32 shl 5
  dmSelection = 1'u32 shl 6
  dmDialogs = 1'u32 shl 7
  dmSettings = 1'u32 shl 8
  dmNat = 1'u32 shl 9
  dmActivity = 1'u32 shl 10
  dmPreview = 1'u32 shl 11
  dmPlayback = 1'u32 shl 12
  dmImport = 1'u32 shl 13
  dmSchedule = 1'u32 shl 14
  dmSourceCache = 1'u32 shl 15
  dmCheckedImports = 1'u32 shl 16
  dmPieceAvailability = 1'u32 shl 17
  dmPieceRequests = 1'u32 shl 18
  dmPieceLayout = 1'u32 shl 19
  dmFolderReply = 1'u32 shl 20
  dmConnectionReply = 1'u32 shl 21
  dmTrackerExchange = 1'u32 shl 22  # A counter change needn't resend tracker rows.
  dmSwarm = 1'u32 shl 23  # Independent of the potentially large file preview.
  dmArchive = 1'u32 shl 24  # Opt-in, requested only by the Activity recorder.
  dmSeedingReport = 1'u32 shl 25  # Only the selected Overview uses live demand.
  dmLibraryState = 1'u32 shl 28
  dmSettingsOptions = 1'u32 shl 29  # Route and index changes leave open text fields alone.
  dmPieceMap = dmPieceCells or dmPieceAvailability or dmPieceRequests
  dmDetails = dmFiles or dmPeers or dmTrackers or dmPieceMap
  dmAll = dmTorrents or dmFiles or dmPeers or dmTrackers or dmPieceMap or
          dmStatus or dmSelection or dmDialogs or dmNat or dmActivity or dmPreview or dmSchedule or dmLibraryState
          ## Note: dmSettings is NOT in dmAll — settings are only pushed when
          ## Nim explicitly changes them (init, session restore). This prevents
          ## Nim from overwriting Swift-side edits (e.g. bandwidth preset buttons).

# ============================================================
# Types
# ============================================================

type
  NetworkOptions = object
    listenPort: uint16
    utp, portMapping, incomingPeersEnabled, pauseAfterDownload: bool
    profile: ConnectionProfile
    indexEnabled: bool
    indexChecksPerMinute: int
    indexConfig: ClientConfig
    indexExclusions: DhtExclusions

  FolderCheck = ref object
    working, completed: string
    workingVolume, completedVolume: string

  CompletionMove = ref object
    target, volumeId, issue: string
    due: bool
    skippedOnDisk: seq[bool]  # Before edits not yet applied by StorageManager.

  LocationRequest = ref object
    target, sourceVolume, targetVolume: string
    relinkExisting: bool
    expectedPieces: int
    verified: string
    completeSelection: bool
    automatic: bool
    moveData, hasChoice, inspect: bool
    occupied: seq[string]

  LocationChange = ref object
    # Main-thread intent. Keep the original row intact until publication
    # and the session write both succeed.
    target: string
    resume, wasActive, automatic: bool
    relinkExisting: bool
    remountedSource, relinkIssue: string
    ticket: int
    previousStatus: TorrentStatus
    candidate: ref TorrentState
    pending: LocationRequest
    phase: string
    progress: float

  VerifiedAliases = tuple[v1, v2: string]

  ImportItem = object
    source, expectedHash, error: string
    aliases: VerifiedAliases
    privateTorrent: bool
    preferredFile: int  # one-based index of matching verified metadata in this batch

  ImportBatch = ref object
    token, error: string
    items: seq[ImportItem]

  DriveTaskKind = enum
    dtPrepare, dtRemount, dtAudit
  DriveTask = ref object
    kind: DriveTaskKind
    path, volume: string
    candidates: seq[string]
    requiredRevision: uint64
    verified: int
    whole, originalFile, completeSelection: bool
  # Ownership passes once, either to a superseding UI action or to the
  # worker calling stop. No UI lock is taken on the transfer executor.
  SeedCheck = ref object
    id, minimum: int
    full: bool
    expires: float
    claimed: Atomic[bool]

  BridgeCommandKind = enum
    cmdAddTorrentFile, cmdAddTorrentMagnet, cmdRemoveTorrent,
    cmdPauseTorrent, cmdResumeTorrent, cmdReadMetadata, cmdReadVolume, cmdReadPieceMap, cmdReadPeers,
    cmdSaveSettings, cmdCheckRouter, cmdSetFilePriority, cmdRecheckTorrent, cmdExecuteEffect,
    cmdChangeLocation, cmdCommitLocation, cmdTransferPolicy, cmdStandby, cmdUndoCache, cmdPreview, cmdReadPlayback,
    cmdValidateImports, cmdConnection, cmdApplyNetwork, cmdShutdown

  # Main-thread authorization for one fully downloaded file. The worker
  # must independently verify its metadata and each piece it serves.
  PausedMediaFile = object
    id, file, generation: int
    length: int64
    hash, torrent, magnet, folder, volume, seedSource, path: string

  BridgeCommand = object
    pausedMedia: ref PausedMediaFile
    undoCache: ref RemovedMagnet
    startInStandby: bool
    drainRetries: bool
    expectedPayload: int64
    indexExclusions: DhtExclusions
    originalPrivateMagnet: bool  # exact saved source or a previously reviewed original
    kind: BridgeCommandKind
    connectionTask: ConnectionTask
    imports: ImportBatch
    folders: FolderCheck
    driveTask: DriveTask
    intParam: int
    intParam2: int
    text: string        # path or magnet URI
    pauseIds: seq[int]       # one ordered command for Pause All
    seedChecks: seq[SeedCheck]
    priorities: seq[string]  # full snapshot for resume, restore or bulk changes
    config: ClientConfig     # immutable values copied from committed UI settings
    policy: TransferPolicy
    policies: seq[tuple[id: int, policy: TransferPolicy]]
    pauseAfterDownload: bool
    portMappingEnabled: bool
    incomingPeersEnabled: bool
    catalogEnabled: bool
    catalogChecks: int
    expectedHash, verifiedSnapshot, magnetSource: string  # paused library metadata
    metadataGeneration: int
    location: LocationRequest
    commit: SessionSave
    boolParam: bool     # deleteFiles for remove, dhtEnabled for add

  UiEventKind = enum
    uiTorrentStarted, uiProgress, uiPieceMap, uiPeers, uiPeerConnected,
    uiPeerDisconnected, uiCompleted, uiError, uiInfo, uiStopped, uiTrackerResponse,
    # Lock-free state mutation events (event loop → main thread)
    uiClientReady,      # Client created + started; carries metadata copies
    uiMagnetTrackers,   # A verified xs response supplied the baseline tracker tiers
    uiClientError,      # Error creating/starting client
    uiAutoPausing,      # The last requested piece arrived and teardown started
    uiTorrentPaused,    # Client stopped for pause
    uiTorrentRemoved,   # Client stopped for removal
    uiDuplicate,        # Already registered under another path or a magnet
    uiRechecking, uiCheckProgress, uiRechecked, uiPausedMetadata, uiSessionWrite, uiWorkerError,
    uiRouterCheck, uiNatStatus,  # independent diagnostic and live mapping status
    uiLocationProgress, uiLocationPrepared, uiLocationFinished, uiPreview, uiPlayback, uiAllocation,
    uiVolumeChecked, uiImportsChecked, uiConnection, uiNetworkReady, uiSelectionApplied,
    uiEffectFinished, uiReactorLag, uiSwarm, uiStandby, uiUndoCache, uiSeedCheck

  ActivityMetrics = object
    archive: ActivityBreakdown
    requests, requestTarget, sampled, spacing: int
    queueDepth, queueBytes, queueLimit: int
    readRate, writeRate, hashRate, waitMs: float
    duplicateBytes, sampledBytes: int64
    resumeHits, resumeMisses: int
    resumeReason: string
    choked, interested: int
    available: bool

  ActivityPoint = object
    time, clockTime, down, up, verified, received, verifiedBytes: float
    peers, pending: int
    metrics: ActivityMetrics
    encoded: string

  ActivityHistory = ref object
    samples: seq[ActivityPoint]
    events: seq[JsonNode]
    cursor, sampleSerial, eventSerial: int
    lastSample, lastStored, lastDelayNotice: float

  TracePublication = object
    revision, id, samples, events, network: int

  SamplingWindow = object
    deadline, expires, maxInterval, maxPreparation, maxDelivery: float
    maxLateness, longestLateness, longestPreparation, longestDelivery: float
    intervals, within50, within100, interim: int
    samples, gaps, lateTimers: int

  AgreementSample = object
    accepted, confirmed, rejected, pending: int
    pendingBytes: int64

  TransferSample = object
    received, sent, stored: float
    agreement: AgreementSample
    valid: bool

  UiEvent = object
    seedCheck: SeedCheck
    undoCache: ref RemovedMagnet
    seed: SeedInsights
    connectionTask: ConnectionTask
    trackerTiers: seq[seq[string]]
    imports: ImportBatch
    kind: UiEventKind
    folders: FolderCheck
    expectedLayout: string
    freshPrivateMagnet: bool  # uiPreview resolved this URI without using a cached layout
    mapping: ref MappingStatus  # only allocated when router status changes
    torrentId: int
    metadataGeneration: int
    intParam: int
    intParam2: int
    intParam3: int       # verifiedCount for progress
    floatParam: float
    floatParam2: float
    transfer: TransferSample
    floatParam5: float   # progress (0.0 - 1.0)
    floatParam6: float   # totalSize (uiProgress, for magnet metadata update)
    text: string
    # Extended fields for lock-free mutation events
    text2: string        # name (uiClientReady), also torrent name update (uiProgress)
    text3: string        # infoHash on ready and terminal snapshots
    totalPieces, pieceLength, dhtNodeCount: int
    boolParam: bool      # deleteFiles (uiTorrentRemoved)
    peerSnapshot: seq[PeerSnapshotEntry]  # peer data snapshot (uiProgress)
    snapshotMask: uint32  # distinguishes an empty snapshot from a hidden tab
    metrics: ActivityMetrics
    allocationMask: seq[bool]  # specific to uiAllocation, empty selects all
    availability, requests: string
    mapCapturedAt: int64  # monotonic under client.mtx, independent of progress timing
    mapWarmBudget: int
    trackerChanges: seq[tuple[host, status: string]]
    filePads: seq[int64]
    torrentFormat, hashV2, hashV1: string
    pieceMapData: string  # compact piece states (uiProgress)
    pieceStrip, recentChecks: string  # bounded sidebar and activity snapshots
    fileRevision: uint64
    fileProgress: seq[float]
    filePriorities: seq[string] # file priority snapshot (uiProgress)
    trackerSnapshot: seq[TrackerState] # per-tracker runtime status (uiProgress)
    trackerExchangeReport: string
    # Data copied from TorrentClient for main-thread use (uiClientReady)
    fileInfo: seq[tuple[path: string, length: int64]]  # metainfo files
    announceUrls: seq[string]    # original tiers flattened in tracker order
    downloadDir: string          # client config download dir
    volumeId: string             # persistent ID of the mounted destination
    # Protocol/runtime telemetry snapshot (uiProgress)
    protocol: ProtocolSnapshot
    wantedProgress, wantedBytes, wantedRemaining: float
    peerSnapshotTime: float
    liveDown, liveUp: float   # Sum of the sampled peer rates plus any HTTP seeds.
    sampledAt, queuedAt: float  # Monotonic capture and handoff, independent of the visible tab.
    sampleDue: float           # Planned chart sample time. Zero for legacy producers.
    interimProgress: bool      # Peer/rate or metadata refresh between chart samples.
    verifiedSnapshot: string

  ProtocolSnapshot = object
    ## Protocol/runtime telemetry — shared between UiEvent and TorrentState.
    isPrivate: bool
    dhtEnabled: bool
    pexEnabled: bool
    lsdEnabled: bool
    utpEnabled: bool
    webTorrentEnabled: bool
    webSeedEnabled: bool
    scrapeEnabled: bool
    holepunchEnabled: bool
    encryptionMode: string
    utpPeers: int
    tcpPeers: int
    webTorrentPeers: int
    metadataPieces, metadataReceived: int
    lsdAnnounces: int
    lsdPeers: int
    lsdLastError: string
    lsdRestriction: string
    webSeedBytes: int64
    webSeedFailures: int
    webSeedActiveUrl: string
    holepunchAttempts: int
    holepunchSuccesses: int
    holepunchActive: int
    holepunchLastError: string
    dhtProbes, dhtConnects, dhtDeclines, dhtIntroduced: int

  PeerSnapshotEntry = object
    address: string       # "ip:port"
    connectionID: string
    clientName: string    # extension handshake, with peer ID as a fallback
    inbound: bool
    traffic: PeerTraffic
    progress: float       # precomputed from bitfield
    flags: string         # capability flags, independent of sample timing
    downState, upState: char  # fallback when the sample carries no payload
    flagsTooltip: string  # human-readable tooltip for this peer's flags
    source: string        # "Tracker", "DHT", "PEX", "LSD", "Incoming", "Holepunch"
    transport: string     # "TCP" or "uTP"

  TorrentStatus = enum
    tsDownloading = "downloading"
    tsSeeding = "seeding"
    tsSelected = "selected"
    tsIdle = "idle"
    tsPaused = "paused"
    tsChecking = "checking"
    tsError = "error"
    tsQueued = "queued"
    tsWaiting = "waiting"

  TorrentState = object
    id: int
    policy: TransferPolicy
    seed: SeedInsights
    seedSampleTime, healthySince, seedRejectedThrough: float
    goalCheck: SeedCheck
    selectionTicket: int  # Until the worker applies the edit and reports fresh progress.
    selectionConfirmed, selectionClaimsSlot: bool
    seedProtected: bool
    uploadCalendar: UploadCalendar
    standby: DownloadStandby
    probeRetiredAt: float  # Across a queue pause, never across app launches.
    connections: TorrentConnections
    trackerTiers: seq[seq[string]]
    history: ActivityHistory
    trackerHosts: string
    availability, requests, torrentFormat, hashV2, hashV1: string
    mapCapturedAt: int64
    filePads: seq[int64]
    allocatedBytes: int64
    lastActivity, lastSeedTick: float
    queueAfterPause, waitForVolume, volumePending: bool
    name: string
    infoHash: string
    status: TorrentStatus
    progress: float
    downloadRate: float
    uploadRate: float
    downloaded, uploaded: float
    downloadedAtStart, uploadedAtStart: float
    storedBytes: float
    agreement: AgreementSample
    totalSize: float
    peerCount: int
    seedCount: int
    eta: string
    addedDate: string
    completedDate: string
    errorText: string
    pieceCount, pieceLength: int
    verifiedPieces: int
    fileRevision: uint64  # client-local, never restored from session data
    scan: tuple[checked, total: int]  # transient, never part of resume metadata
    trackerCount: int
    dhtNodeCount: int
    paused, pausePending, removalPending, metadataRequested, recheckPending: bool
    inspectMagnetAfterVolume: bool  # Cache lookup deferred until the drive check admits or queues the row.
    location: LocationChange
    completion: CompletionMove  # Captured when adding, cleared on any successful relocation.
    metadataGeneration: int  # Ignore delayed reads across a resume and another pause.
    openingSource: bool  # Loading a local file or checking a magnet's cache.
    metadataPending: bool  # Current magnet client has no verified layout yet.
    torrentFilePath: string  # path to .torrent file for session persistence
    magnetUri: string        # original magnet URI for session persistence
    hasTrackerResponse: bool # received at least one tracker response
    # Owned copies of client data (safe for main-thread access)
    pieceMapData: string     # compact piece states from event loop
    pieceStrip, recentChecks: string
    fileInfo: seq[tuple[path: string, length: int64]]  # metainfo file info
    fileProgress: seq[float]
    filePriorities: seq[string]    # stream/sequential/high/normal/skip
    announceUrls: seq[string]    # all tracker URLs
    trackerStates: seq[TrackerState]  # announce/scrape runtime per tracker
    trackerExchangeReport: string  # live selected inspector only
    downloadDir: string          # download directory
    seedSource: string           # empty for downloads, "file" or "folder" for read-only originals
    volumeId: string
    clientActive: bool           # whether client is active (not stopped)
    protocol: ProtocolSnapshot
    wantedProgress, wantedBytes, wantedRemaining: float
    spacePending: bool  # no trustworthy selection size yet, distinct from Skip All
    peerSnapshotTime: float
    verifiedSnapshot: string

  TrackerState = object
    url: string
    source: string
    status: string      # "working", "updating", "error", "disabled"
    seeders: int
    leechers: int
    completed: int
    lastAnnounce: string
    nextAnnounce: string
    lastScrape: string
    nextScrape: string
    errorText: string

  GUIBridgeBuffer {.bycopy.} = object
    data: ptr uint8
    len: uint32

  GUIBridgeDispatchOutput {.bycopy.} = object
    statePatch: GUIBridgeBuffer
    effects: GUIBridgeBuffer
    emittedActions: GUIBridgeBuffer
    diagnostics: GUIBridgeBuffer

  GUIBridgeFunctionTable {.bycopy.} = object
    abiVersion: uint32
    alloc: proc(size: csize_t): pointer {.cdecl.}
    free: proc(p: pointer) {.cdecl.}
    dispatch: proc(payload: ptr uint8, payloadLen: uint32,
                   outp: ptr GUIBridgeDispatchOutput): int32 {.cdecl.}
    getNotifyFd: proc(): int32 {.cdecl.}
    waitShutdown: proc(timeoutMs: int32): int32 {.cdecl.}

const
  guiBridgeAbiVersion = 5'u32

# ============================================================
# Runtime state
# ============================================================

type
  BridgeRuntime* = object
    edits: LibraryEdits
    protocols: ProtocolPreferences
    # Thread-safe mailboxes (initialized in ensureInit)
    eventQueue: Mailbox[UiEvent]       # event loop → main thread
    commandQueue: Mailbox[BridgeCommand]  # main thread → event loop
    waitingLocations: Deque[int]
    activeLocations: HashSet[int]
    queueRetry: bool
    automaticQueue: bool
    seedingDefaults: SeedingDefaults
    standbySerial: int
    selectionSerial: int
    lastQueueService: float
    queueRevision: uint64

    eventLoopThread: Thread[NetworkOptions]
    shuttingDown: bool
    shutdownRequested: Atomic[bool]  # Also visible while a worker retires the old route.
    settingsError: string
    networkProfile: ConnectionProfile
    pendingNetwork: string
    pendingActivation: ConnectionTask  # Latest accepted change holds the queue closed.
    networkChanging: bool
    networkIssue: string  # Transient activation failure, never a saved preference.
    connectionRequests: Table[string, ConnectionTask]
    connectionReplies: seq[string]
    portMappingEnabled: bool
    incomingPeersEnabled: bool
    pauseAfterDownload: bool
    eventLoopRunning: bool
    shutdownComplete: Atomic[bool]
    initialized: bool

    # Torrent state (ONLY modified on main thread via dispatch/processUiEvents)
    torrents: seq[TorrentState]
    selectedTorrentId: int
    nextTorrentId: int
    detailTab: int

    # Per-selected-torrent detail data (populated during Poll on main thread)
    files: seq[tuple[index: int, path: string, size: float, progress: float, priority: string, padLength: float]]
    peers: seq[tuple[address: string, client: string, downloadRate: float,
                     uploadRate: float, progress: float, flags: string,
                     flagsTooltip: string, source: string, transport: string, connectionID: string, inbound: bool]]
    trackers: seq[TrackerState]
    pieceMapData: string

    # Per-torrent peer snapshots (populated from event queue, read on main thread)
    peerSnapshots: Table[int, seq[PeerSnapshotEntry]]

    # Add torrent form state
    showAddTorrent: bool
    addMagnetLink: string
    addTorrentPath: string
    addDownloadDir: string
    addPaused: bool
    previewGeneration: int
    addPreviewSource, addPreviewJSON, addPreviewError, addSwarmJSON: string
    previewHash: string
    previewAliases: VerifiedAliases
    previewTrackers: seq[seq[string]]
    duplicate: DuplicateOffer
    duplicateTicket: int
    # One recoverable source per retiring owner. Both IDs are session-local.
    pendingDuplicates: Table[int, int]
    previewPrivate: bool
    # Survive a canceled Add sheet without retaining tracker credentials.
    # Never persisted. The metadata cache authenticates no magnet parameters.
    reviewedPrivateMagnets: HashSet[Hash256]
    previewResult, importResult: string
    checkedImports: seq[ImportBatch]
    savedThroughId: int
    importRevision: uint64
    previewBinary: bool
    maxConcurrent, scheduleRules: string
    schedules: seq[BandwidthProfile]
    activeProfile: BandwidthProfile
    bandwidthChoices: BandwidthChoices
    nextTemporaryDeadline, deferredRateDeadline: int
    scheduleMinute: int64
    lastSeedService: float
    networkEvents: seq[JsonNode]
    networkSerial, traceSerial: int
    publishedTrace: TracePublication
    publishedRows: uint16
    sampling: SamplingWindow

    # Settings state
    showSettings: bool
    downloadDir, defaultVolumeId: string
    incompleteDir, completedDir, incompleteVolumeId, completedVolumeId: string
    folderDraft: JsonNode
    folderGeneration: int
    completionQueue: seq[int]
    listenPort: string
    downloadBandwidth: string
    uploadBandwidth: string
    downloadBandwidthUnit: string
    uploadBandwidthUnit: string
    bandwidthPercent: string
    maxPeers: string
    dhtEnabled: bool
    indexEnabled: bool
    indexChecksPerMinute: int
    indexExclusions: DhtExclusions
    pexEnabled: bool
    lsdEnabled: bool
    utpEnabled: bool
    webSeedEnabled: bool
    trackerScrapeEnabled: bool
    holepunchEnabled: bool
    encryptionMode: string
    actionPriority: string

    # Status bar
    statusDownRate: float
    statusUpRate: float
    statusDhtNodes: int
    statusText, addError, workerError: string
    noticeExpires: MonoTime
    addingId, noticeTorrentId: int
    pollActive: bool
    sessionLoaded, sessionWriteBlocked: bool
    sessionWarning, sessionSaveError: string
    mapping: MappingStatus
    routerCheck, routerMappings: string

    # Remove confirmation
    showRemoveConfirm: bool
    removeDeleteFiles: bool
    actionTorrentId: int

    # Dirty flag (atomic) & notify pipe
    dirty: Atomic[bool]
    dirtyMask: uint32
    publishedCount: int
    publishedSeedReport: bool
    lastSaveTime: float
    checkpointPending: bool
    notifyPipeRead: cint
    notifyPipeWrite: cint
    notifyPending: Atomic[bool]
    # Command notify pipe: main thread writes to wake event loop when commands enqueued
    cmdPipeRead: cint
    cmdPipeWrite: cint
    cmdNotifyPending: Atomic[bool]
    droppedEventCount: Atomic[uint64]
    droppedCommandCount: Atomic[uint64]

# Cross-thread selected torrent ID: written by main thread, read by event
# loop thread.  Allows drainClientEvents to skip building expensive peer/
# tracker snapshots for non-selected torrents, reducing allocation pressure.
func detailMask(tab: int): uint32 =
  case tab
  of 1: dmFiles
  of 2: dmPeers
  of 3: dmTrackers
  of 4: dmPieceMap
  else: 0'u32

var gSelectedTorrentIdAtomic: Atomic[int]
var gVisibleDetails: Atomic[uint32]
# A zero detail mask also represents a visible Overview. Only prewarm
# availability when there is a library window to switch tabs in.
var gLibraryCovered: Atomic[bool]
template libraryCovered: bool = gLibraryCovered.load(moAcquire)

proc driveBlocked(path: string, volume = ""): bool {.gcsafe.}
proc driveBlocked(ts: TorrentState): bool =
  driveBlocked(ts.downloadDir, ts.volumeId) or
    (ts.completion != nil and driveBlocked(ts.completion.target, ts.completion.volumeId))

proc resetDrives()
proc inspectDriveTask(cmd: BridgeCommand): UiEvent {.gcsafe.}
const DriveTaskId = -2

proc initRuntimeDefaults*(runtime: var BridgeRuntime) =
  gLibraryCovered.store(false, moRelease)
  runtime.edits = default(LibraryEdits)
  resetDrives()
  runtime.waitingLocations.clear()
  runtime.activeLocations.clear()
  runtime.queueRetry = false
  runtime.automaticQueue = true
  runtime.seedingDefaults = SeedingDefaults()
  runtime.lastQueueService = -1
  runtime.standbySerial = 0
  runtime.selectionSerial = 0
  runtime.queueRevision = 0
  runtime.selectedTorrentId = -1
  gSelectedTorrentIdAtomic.store(-1, moRelease)
  gVisibleDetails.store(0, moRelease)
  runtime.nextTorrentId = 0
  runtime.shuttingDown = false
  runtime.shutdownRequested.store(false, moRelaxed)
  runtime.settingsError = ""
  runtime.networkProfile = defaultConnectionProfile()
  runtime.pendingNetwork = ""
  runtime.pendingActivation = nil
  runtime.networkChanging = false
  runtime.networkIssue = ""
  runtime.connectionRequests.clear()
  runtime.connectionReplies.setLen(0)
  runtime.portMappingEnabled = true
  runtime.incomingPeersEnabled = true
  runtime.pauseAfterDownload = false
  runtime.detailTab = 0
  runtime.pieceMapData = ""
  runtime.showAddTorrent = false
  runtime.addMagnetLink = ""
  runtime.addTorrentPath = ""
  runtime.showSettings = false
  runtime.downloadDir = "~/Downloads"
  runtime.defaultVolumeId = ""
  runtime.incompleteDir = ""
  runtime.completedDir = ""
  runtime.incompleteVolumeId = ""
  runtime.completedVolumeId = ""
  runtime.folderDraft = nil
  runtime.folderGeneration = 0
  runtime.completionQueue.setLen(0)
  runtime.listenPort = "6881"
  runtime.downloadBandwidth = "0"
  runtime.uploadBandwidth = "0"
  runtime.downloadBandwidthUnit = "MiB"
  runtime.uploadBandwidthUnit = "MiB"
  runtime.bandwidthPercent = NewLibraryDefaults.percent
  runtime.maxPeers = NewLibraryDefaults.peers
  runtime.maxConcurrent = NewLibraryDefaults.downloads
  runtime.schedules = @[]
  runtime.scheduleRules = ""
  runtime.activeProfile = BandwidthProfile()
  runtime.bandwidthChoices = defaultChoices()
  runtime.nextTemporaryDeadline = 0
  runtime.deferredRateDeadline = 0
  runtime.networkEvents = @[]
  runtime.networkSerial = 0
  runtime.traceSerial = 0
  runtime.publishedTrace = TracePublication()
  runtime.publishedRows = 0
  runtime.sampling = SamplingWindow()
  if getEnv("CPS_TORRENT_TIMING") == "1":
    let start = getMonoTime().ticks.float / 1e9
    runtime.sampling = SamplingWindow(deadline: start + 10, expires: start + 900)
  runtime.addPreviewSource = ""
  runtime.addPreviewJSON = ""
  runtime.addPreviewError = ""
  runtime.addSwarmJSON = ""
  runtime.previewHash = ""
  runtime.previewAliases = default(VerifiedAliases)
  runtime.previewTrackers = @[]
  runtime.duplicate = nil
  runtime.duplicateTicket = 0
  runtime.pendingDuplicates.clear()
  runtime.previewPrivate = false
  runtime.reviewedPrivateMagnets.clear()
  runtime.previewGeneration = 0
  runtime.previewResult = ""
  runtime.previewBinary = false
  runtime.importResult = ""
  runtime.checkedImports.setLen(0)
  runtime.savedThroughId = -1
  runtime.importRevision = 0
  runtime.scheduleMinute = -1
  runtime.lastSeedService = -1
  runtime.protocols = defaultProtocols()
  runtime.dhtEnabled = true
  runtime.indexEnabled = false
  runtime.indexChecksPerMinute = 0
  runtime.indexExclusions = newDhtExclusions()
  runtime.pexEnabled = true
  runtime.lsdEnabled = true
  runtime.utpEnabled = true
  runtime.webSeedEnabled = true
  runtime.trackerScrapeEnabled = true
  runtime.holepunchEnabled = true
  runtime.encryptionMode = "prefer_encrypted"
  runtime.actionPriority = "normal"
  runtime.statusDownRate = 0.0
  runtime.statusUpRate = 0.0
  runtime.statusDhtNodes = 0
  runtime.statusText = ""
  runtime.addError = ""
  runtime.workerError = ""
  runtime.addingId = -1
  runtime.noticeTorrentId = -1
  runtime.noticeExpires = default(MonoTime)
  runtime.pollActive = false
  runtime.sessionLoaded = false
  runtime.sessionWriteBlocked = false
  runtime.sessionWarning = ""
  runtime.sessionSaveError = ""
  runtime.mapping = MappingStatus(protocol: "Discovering...")
  runtime.routerCheck = ""
  runtime.showRemoveConfirm = false
  runtime.removeDeleteFiles = false
  runtime.actionTorrentId = -1
  runtime.dirtyMask = dmAll or dmSettings
  runtime.publishedCount = -1
  runtime.publishedSeedReport = false
  runtime.lastSaveTime = 0.0
  runtime.checkpointPending = false
  runtime.notifyPipeRead = -1
  runtime.notifyPipeWrite = -1
  runtime.cmdPipeRead = -1
  runtime.cmdPipeWrite = -1

var gRuntime: BridgeRuntime
initRuntimeDefaults(gRuntime)

template gEventQueue: untyped = gRuntime.eventQueue
template gCommandQueue: untyped = gRuntime.commandQueue
template gEventLoopThread: untyped = gRuntime.eventLoopThread
template gEventLoopRunning: untyped = gRuntime.eventLoopRunning
template gShutdownComplete: untyped = gRuntime.shutdownComplete
template gInitialized: untyped = gRuntime.initialized
template gTorrents: untyped = gRuntime.torrents
template gSelectedTorrentId: untyped = gRuntime.selectedTorrentId
template gNextTorrentId: untyped = gRuntime.nextTorrentId
template gDetailTab: untyped = gRuntime.detailTab
template gFiles: untyped = gRuntime.files
template gPeers: untyped = gRuntime.peers
template gTrackers: untyped = gRuntime.trackers
template gPieceMapData: untyped = gRuntime.pieceMapData
template gPeerSnapshots: untyped = gRuntime.peerSnapshots
template gShowAddTorrent: untyped = gRuntime.showAddTorrent
template gAddMagnetLink: untyped = gRuntime.addMagnetLink
template gAddTorrentPath: untyped = gRuntime.addTorrentPath
template gShowSettings: untyped = gRuntime.showSettings
template gDownloadDir: untyped = gRuntime.downloadDir
template gListenPort: untyped = gRuntime.listenPort
template gDownloadBandwidth: untyped = gRuntime.downloadBandwidth
template gUploadBandwidth: untyped = gRuntime.uploadBandwidth
template gDownloadBandwidthUnit: untyped = gRuntime.downloadBandwidthUnit
template gUploadBandwidthUnit: untyped = gRuntime.uploadBandwidthUnit
template gBandwidthPercent: untyped = gRuntime.bandwidthPercent
template gMaxPeers: untyped = gRuntime.maxPeers
template gDhtEnabled: untyped = gRuntime.dhtEnabled
template gPexEnabled: untyped = gRuntime.pexEnabled
template gLsdEnabled: untyped = gRuntime.lsdEnabled
template gUtpEnabled: untyped = gRuntime.utpEnabled
template gWebSeedEnabled: untyped = gRuntime.webSeedEnabled
template gTrackerScrapeEnabled: untyped = gRuntime.trackerScrapeEnabled
template gHolepunchEnabled: untyped = gRuntime.holepunchEnabled
template gEncryptionMode: untyped = gRuntime.encryptionMode
template gActionPriority: untyped = gRuntime.actionPriority
template gStatusDownRate: untyped = gRuntime.statusDownRate
template gStatusUpRate: untyped = gRuntime.statusUpRate
template gStatusDhtNodes: untyped = gRuntime.statusDhtNodes
template gStatusText: untyped = gRuntime.statusText
template gPollActive: untyped = gRuntime.pollActive
template gSessionLoaded: untyped = gRuntime.sessionLoaded
template gShowRemoveConfirm: untyped = gRuntime.showRemoveConfirm
template gRemoveDeleteFiles: untyped = gRuntime.removeDeleteFiles
template gActionTorrentId: untyped = gRuntime.actionTorrentId
template gDirty: untyped = gRuntime.dirty
template gDirtyMask: untyped = gRuntime.dirtyMask
template gLastSaveTime: untyped = gRuntime.lastSaveTime
template gNotifyPipeRead: untyped = gRuntime.notifyPipeRead
template gNotifyPipeWrite: untyped = gRuntime.notifyPipeWrite
template gNotifyPending: untyped = gRuntime.notifyPending
template gCmdPipeRead: untyped = gRuntime.cmdPipeRead
template gCmdPipeWrite: untyped = gRuntime.cmdPipeWrite
template gCmdNotifyPending: untyped = gRuntime.cmdNotifyPending
template gDroppedEventCount: untyped = gRuntime.droppedEventCount
template gDroppedCommandCount: untyped = gRuntime.droppedCommandCount

var

  # Event loop thread's private client table.
  # Accessed from CPS tasks (synchronized via AsyncMutex on each TorrentClient).
  # NOT threadvar: with MT runtime, CPS continuations run on the scheduler worker,
  # not the reactor thread, so threadvar would give each thread a separate (nil) copy.
  gClients: Table[int, TorrentClient]
  gClientRates: Table[int, PeerRates]  # Same owner and lifetime as gClients.
  gClientMaps: Table[int, PieceMapCache]  # Direct reads share the heartbeat's revision.
  # Owned by the same executor as gClients. All swarms share one redraw
  # deadline. User actions and transitions continue to notify immediately.
  gNextProgressWake: Atomic[int64]  # The main-thread watchdog can read this deadline.
  gProgressWakeScheduled: bool
  gPeerBudget: PeerBudget[TorrentClient]
  gWorkerNetwork: PreparedNetwork
  gNetworkTasks: Table[pointer, CpsVoidFuture]

  # Shared resources across all torrents (created once, reused).
  # Avoids fd exhaustion when running multiple concurrent torrents.
  gSharedListener: TcpListener
  gSharedUtpMgr: UtpManager
  gSharedBandwidthLimiter: BandwidthLimiter
  gNatMgr: NatManager
  gPortMapping: PortMappingControl
  gListenerEvidence: ListenerEvidence
  gLastReach: PeerReachability
  gLastMapping: MappingStatus

  gClientRuns: Table[int, CpsVoidFuture]
  gMagnetWrites: Table[int, CpsVoidFuture]
  gClosingNetwork: bool
  gCancelRelocations: Atomic[bool]
  gWorkerPauseAfterDownload: bool

proc parseEncryptionMode(modeStr: string): EncryptionMode
proc encryptionModeLabel(mode: EncryptionMode): string
proc enqueueCommand(cmd: sink BridgeCommand, critical = false): bool {.discardable.}

proc markDirty(mask: uint32) {.inline.} =
  gDirtyMask = gDirtyMask or mask

proc requiresNetworkSetup(profile: ConnectionProfile): bool =
  profile.constrained or profile.blocklistPath.len > 0 or profile.locationsPath.len > 0

proc trackNetwork(task: CpsVoidFuture) =
  # On this executor a lock waiter may survive its original client. Join
  # these readers, mutations and validators before releasing the old route.
  if task == nil or task.finished: return
  let key = cast[pointer](task)
  gNetworkTasks[key] = task
  task.addCallback(proc() = gNetworkTasks.del(key))

proc networkJobs(): seq[CpsVoidFuture] =
  for task in gNetworkTasks.values: result.add(task)

proc showNotice(message: string, addingId = -1, torrentId = -1) =
  # The watchdog clears transient feedback. Form and session errors have
  # their own state and remain visible until the user can address them.
  gStatusText = message
  gRuntime.addingId = addingId
  gRuntime.noticeTorrentId = torrentId
  gRuntime.noticeExpires = getMonoTime() + initDuration(seconds = 6)
  markDirty(dmStatus)

# ============================================================
# JSON helpers
# ============================================================

proc jStr(node: JsonNode, key: string, default: string): string =
  if node.hasKey(key) and node[key].kind == JString:
    node[key].str
  else: default

proc jInt(node: JsonNode, key: string, default: int): int =
  if node.hasKey(key) and node[key].kind == JInt:
    int(node[key].num)
  else: default

proc jFloat(node: JsonNode, key: string, default: float): float =
  if node.hasKey(key):
    if node[key].kind == JFloat: node[key].fnum
    elif node[key].kind == JInt: float(node[key].num)
    else: default
  else: default

proc jBool(node: JsonNode, key: string, default: bool): bool =
  if node.hasKey(key) and node[key].kind == JBool:
    node[key].bval
  else: default

# ============================================================
# Session persistence
# ============================================================

const
  # Keep the original application support path across upgrades to Swell.
  sessionDir {.strdefine.} = "~/Library/Application Support/CpsTorrent"
  sessionFile = sessionDir / "session.json"

proc settingsJson(): JsonNode =
  var settings = newJObject()
  settings["network"] = gRuntime.networkProfile.profileJson
  settings["downloadDir"] = %gDownloadDir
  if gRuntime.defaultVolumeId.len > 0:
    settings["volumeId"] = %gRuntime.defaultVolumeId
  if gRuntime.incompleteDir.len > 0:
    settings["incompleteDir"] = %gRuntime.incompleteDir
    settings["incompleteVolumeId"] = %gRuntime.incompleteVolumeId
  if gRuntime.completedDir.len > 0:
    settings["completedDir"] = %gRuntime.completedDir
    settings["completedVolumeId"] = %gRuntime.completedVolumeId
  settings["listenPort"] = %gListenPort
  settings["downloadBandwidth"] = %gDownloadBandwidth
  settings["uploadBandwidth"] = %gUploadBandwidth
  settings["downloadBandwidthUnit"] = %gDownloadBandwidthUnit
  settings["uploadBandwidthUnit"] = %gUploadBandwidthUnit
  settings["bandwidthPercent"] = %gBandwidthPercent
  settings["maxPeers"] = %gMaxPeers
  settings["maxConcurrent"] = %gRuntime.maxConcurrent
  settings["automaticQueue"] = %gRuntime.automaticQueue
  settings["seedingDefaults"] = %gRuntime.seedingDefaults
  settings["scheduleRules"] = %gRuntime.scheduleRules
  settings["bandwidthProfiles"] = %gRuntime.bandwidthChoices
  for key, value in fieldPairs(gRuntime.protocols): settings[key] = %value
  settings["dhtEnabled"] = %gDhtEnabled
  settings["dhtIndexEnabled"] = %gRuntime.indexEnabled
  settings["dhtIndexChecksPerMinute"] = %gRuntime.indexChecksPerMinute
  settings["pexEnabled"] = %gPexEnabled
  settings["lsdEnabled"] = %gLsdEnabled
  settings["utpEnabled"] = %gUtpEnabled
  settings["webSeedEnabled"] = %gWebSeedEnabled
  settings["trackerScrapeEnabled"] = %gTrackerScrapeEnabled
  settings["holepunchEnabled"] = %gHolepunchEnabled
  settings["encryptionMode"] = %gEncryptionMode
  settings["incomingPeersEnabled"] = %gRuntime.incomingPeersEnabled
  settings["portMappingEnabled"] = %gRuntime.portMappingEnabled
  settings["pauseAfterDownload"] = %gRuntime.pauseAfterDownload
  settings

include ./json_writer

proc writeSessionRow(w: var JsonWriter, i: int, removing = false, wasPaused = true) =
  let change = gTorrents[i].location
  let ts = if change != nil and change.candidate != nil: addr change.candidate[]
           else: addr gTorrents[i]
  if (ts.removalPending and not removing) or (ts.torrentFilePath.len == 0 and ts.magnetUri.len == 0): return
  w.beginObject()
  if ts.seedSource.len == 0:
    w.writeField("path", ts.torrentFilePath)
  else:
    # Older readers must never restore a read-only original as a download.
    w.writeField("seedTorrentPath", ts.torrentFilePath)
    w.writeField("seedSource", ts.seedSource)
  w.writeField("magnetUri", ts.magnetUri)
  # A published copy is usable even if shutdown prevents deleting the
  # originals. Preserve pre-move or queue intent during teardown.
  # If quit interrupts the initial drive lookup, retain the entry but
  # require an explicit resume before using an unidentified volume.
  let paused = if removing: wasPaused
               elif ts.volumePending: true
               elif change != nil: not change.resume
               else: ts.paused or (ts.pausePending and not ts.queueAfterPause) or ts.status == tsPaused
  w.writeField("paused", paused)
  w.key("policy")
  w.beginObject()
  # Other transfers can reorder this row while a location is being saved.
  for name, value in fieldPairs(gTorrents[i].policy):
    # Omit dormant timers in large libraries. Zero is meaningful for
    # either rate while the corresponding temporary limit is active.
    when name in ["temporaryLimitUntil", "temporaryUpload", "temporaryDownload"]:
      if gTorrents[i].policy.temporaryLimitUntil > 0: w.writeField(name, value)
    elif name == "temporaryPauseUntil":
      if value > 0: w.writeField(name, value)
    elif name == "resumedDuringPause":
      if value > 0 and value == gRuntime.bandwidthChoices.pauseUntil: w.writeField(name, value)
    elif name in ["downloadLimit", "uploadLimit", "seedMinutes", "seedRatio", "seededSeconds",
                   "seedHealthyCopies", "connectionLimit", "shareTarget"]:
      if value != 0: w.writeField(name, value)
    elif name in ["superSeeding", "shareMode", "trackerExchange", "seedGoalMet"]:
      if value: w.writeField(name, value)
    else:
      # Keep the explicit protocol override and last-seed switch. All-off
      # is distinct from inheriting the global defaults.
      w.writeField(name, value)
  w.endObject()
  let rules {.cursor.} = gTorrents[i].connections
  if rules.overrideTrackers or rules.bans.len > 0:
    w.key("connections")
    w.sep()
    w.buf.add($rules.connectionsJson)
  w.writeField("pieceLength", ts.pieceLength)
  w.writeField("format", ts.torrentFormat)
  w.writeField("hashV2", ts.hashV2)
  w.writeField("hashV1", ts.hashV1)
  w.writeField("trackerHosts", ts.trackerHosts)
  w.writeField("lastActivity", ts.lastActivity)
  if ts.uploadCalendar.week > 0:
    w.writeField("uploadDay", ts.uploadCalendar.day)
    w.writeField("uploadedToday", ts.uploadCalendar.today)
    w.writeField("uploadedWeek", ts.uploadCalendar.week)
  w.writeField("allocatedBytes", ts.allocatedBytes)
  w.writeField("downloadDir", ts.downloadDir)
  if ts.volumeId.len > 0: w.writeField("volumeId", ts.volumeId)
  if ts.completion != nil:
    w.writeField("completionDir", ts.completion.target)
    w.writeField("completionVolumeId", ts.completion.volumeId)
    w.writeField("completionDue", ts.completion.due)
    if ts.completion.issue.len > 0: w.writeField("completionIssue", ts.completion.issue)
  w.writeField("infoHash", ts.infoHash)
  w.writeField("private", ts.protocol.isPrivate)
  w.writeField("totalSize", ts.totalSize)
  w.writeField("pieceCount", ts.pieceCount)
  w.writeField("downloaded", ts.downloaded)
  w.writeField("uploaded", ts.uploaded)
  w.writeField("verifiedPieces", ts.verifiedPieces)
  if ts.verifiedSnapshot.len > 0: w.writeField("verifiedSnapshot", ts.verifiedSnapshot)
  # Never persist an old selection's apparent completion next to the new
  # priorities. A restart can reconstruct the selection from its metadata.
  if ts.selectionTicket == 0:
    w.writeField("wantedProgress", ts.wantedProgress)
    w.writeField("wantedBytes", ts.wantedBytes)
    w.writeField("wantedRemaining", ts.wantedRemaining)
  w.writeField("progress", ts.progress)
  w.writeField("completedDate", ts.completedDate)
  w.writeField("addedDate", ts.addedDate)
  w.writeField("name", ts.name)
  w.key("filePriorities")
  w.beginArray()
  for priority in ts.filePriorities: w.writeString(priority)
  w.endArray()
  w.endObject()

proc buildSessionJson(): string =
  ## Capture only committed state, including accepted commands whose
  ## acknowledgement may arrive after the final poll. Write directly to
  ## the snapshot to avoid retaining a second library as a JSON tree.
  var w = initJsonWriter(1024 + gTorrents.len * 800)
  w.beginObject()
  w.key("settings")
  w.sep()
  w.buf.add($settingsJson())
  w.key("torrents")
  w.beginArray()
  for i in 0 ..< gTorrents.len:
    w.writeSessionRow(i)
  w.endArray()
  w.endObject()
  result = w.finish()

proc writeSessionToDisk(jsonStr: string): string =
  try:
    savePrivateFile(sessionFile.expandTilde, jsonStr)
  except CatchableError as err:
    result = "Could not save your library — " & err.msg
    logBridge "[SESSION] " & result

proc queueSessionSave(): SessionSave =
  ## Serialize committed state on the main thread. A newer snapshot replaces
  ## any queued snapshot before it can tie up more memory.
  if gRuntime.sessionWriteBlocked: return
  try:
    new(result.encoded)
    result.encoded[] = buildSessionJson()
    inc gNextRevision
    gRuntime.savedThroughId = gNextTorrentId
    result.revision = gNextRevision
    discard gPendingSessionSave.drainAll()
    discard gPendingSessionSave.send(result, critical = true)
    # This snapshot already contains the latest counters. Do not schedule
    # the periodic copy again on the very next poll after a library edit.
    gLastSaveTime = getMonoTime().ticks.float / 1e9
    gRuntime.checkpointPending = false
  except CatchableError as err:
    gRuntime.sessionSaveError = "Could not save your library — " & err.msg
    markDirty(dmStatus)

proc saveSession() =
  discard queueSessionSave()

proc flushSessionSave(required = SessionSave()): string {.discardable.} =
  ## Claim the latest snapshot only after acquiring the writer. An old
  ## background save cannot overwrite a newer shutdown snapshot. Before
  ## removing original data a blocking worker must actually see a committed
  ## revision, even if a maintenance write claimed the snapshot first.
  if required.revision > 0:
    acquire(gSessionWriter)
  elif not tryAcquire(gSessionWriter): return
  defer: release(gSessionWriter)
  let saved = gSavedRevision.load(moRelaxed)
  if required.revision > 0 and saved >= required.revision: return
  let pending = gPendingSessionSave.drainAll()
  # Borrow from the drained batch or the caller through the write. The
  # backwards-index overload returns an owning copy of the entire record.
  let latest {.cursor.} =
    if pending.len > 0 and pending[pending.high].revision > required.revision: pending[pending.high]
    else: required
  if latest.revision > saved:
    result = writeSessionToDisk(latest.data)
    if result.len == 0: gSavedRevision.store(latest.revision, moRelease)

proc restoreSettings(s: JsonNode, fromDraft = false) =
  ## Only a session load can replace controls that are applied independently
  ## of Settings. In particular, reloading a draft must not silently drop a
  ## just-expired timer before the worker has restored the underlying rate.
  gDownloadDir = jStr(s, "downloadDir", gDownloadDir)
  gRuntime.defaultVolumeId = jStr(s, "volumeId", "")
  gRuntime.incompleteDir = jStr(s, "incompleteDir", "")
  gRuntime.completedDir = jStr(s, "completedDir", "")
  gRuntime.incompleteVolumeId = jStr(s, "incompleteVolumeId", "")
  gRuntime.completedVolumeId = jStr(s, "completedVolumeId", "")
  gListenPort = jStr(s, "listenPort", gListenPort)
  gDownloadBandwidth = jStr(s, "downloadBandwidth", gDownloadBandwidth)
  gUploadBandwidth = jStr(s, "uploadBandwidth", gUploadBandwidth)
  gDownloadBandwidthUnit = jStr(s, "downloadBandwidthUnit", gDownloadBandwidthUnit)
  gUploadBandwidthUnit = jStr(s, "uploadBandwidthUnit", gUploadBandwidthUnit)
  gBandwidthPercent = jStr(s, "bandwidthPercent", LegacyLibraryDefaults.percent)
  gMaxPeers = jStr(s, "maxPeers", LegacyLibraryDefaults.peers)
  gRuntime.maxConcurrent = jStr(s, "maxConcurrent", LegacyLibraryDefaults.downloads)
  if not fromDraft:
    gRuntime.automaticQueue = jBool(s, "automaticQueue", true)
    try:
      gRuntime.seedingDefaults = if s.hasKey("seedingDefaults"):
        parseSeedingDefaults(s["seedingDefaults"])
      else:
        SeedingDefaults()
    except ValueError:
      gRuntime.seedingDefaults = SeedingDefaults()
    gRuntime.bandwidthChoices = loadChoices(s{"bandwidthProfiles"}, getTime().toUnix.int)
  try:
    if parseInt(gRuntime.maxConcurrent) notin 0..MaxQueueSize: gRuntime.maxConcurrent = "0"
  except ValueError: gRuntime.maxConcurrent = "0"
  gRuntime.scheduleRules = jStr(s, "scheduleRules", "")
  try:
    gRuntime.schedules = parseSchedules(gRuntime.scheduleRules)
  except CatchableError:
    gRuntime.scheduleRules = ""
    gRuntime.schedules = @[]
  if not fromDraft:
    gRuntime.activeProfile = currentProfile(gRuntime.schedules, now())
  gRuntime.scheduleMinute = -1
  gRuntime.protocols = loadProtocols(s)
  gDhtEnabled = jBool(s, "dhtEnabled", gDhtEnabled)
  if not fromDraft:
    gRuntime.indexEnabled = jBool(s, "dhtIndexEnabled", false)
    let checkRate = jInt(s, "dhtIndexChecksPerMinute", 0)
    gRuntime.indexChecksPerMinute = if checkRate in IndexCheckRates: checkRate else: 0
  gPexEnabled = jBool(s, "pexEnabled", gPexEnabled)
  gLsdEnabled = jBool(s, "lsdEnabled", gLsdEnabled)
  gUtpEnabled = jBool(s, "utpEnabled", gUtpEnabled)
  gWebSeedEnabled = jBool(s, "webSeedEnabled", gWebSeedEnabled)
  gTrackerScrapeEnabled = jBool(s, "trackerScrapeEnabled", gTrackerScrapeEnabled)
  gHolepunchEnabled = jBool(s, "holepunchEnabled", gHolepunchEnabled)
  gEncryptionMode = jStr(s, "encryptionMode", gEncryptionMode)
  gRuntime.incomingPeersEnabled = jBool(s, "incomingPeersEnabled", gRuntime.incomingPeersEnabled)
  gRuntime.portMappingEnabled = jBool(s, "portMappingEnabled", gRuntime.portMappingEnabled)
  gRuntime.pauseAfterDownload = jBool(s, "pauseAfterDownload", false)

# The UI knows magnet hashes immediately. A worker only learns a file's
# hash after parsing it. Claim once before starting the client, including
# paused entries, without holding the registry lock across any I/O or await.
var gHashOwners: Table[string, int]
var gOwnerKeys: Table[int, seq[string]]
var gPathOwners: Table[string, int] # Main thread only, like the ordered library
var gHashLock: Lock
initLock(gHashLock)

proc releaseHash(id: int) =
  withLock gHashLock:
    # A hybrid can own two identities even if removed while opening. The
    # reverse index avoids scanning every hash for every row in a batch.
    for key in gOwnerKeys.getOrDefault(id):
      if gHashOwners.getOrDefault(key, -1) == id: gHashOwners.del(key)
    gOwnerKeys.del(id)

proc claimLayout(hash, hashV1, hashV2: string, id: int, replacing = -1): int =
  withLock gHashLock:
    let keys = [hash.toLowerAscii, hashV1.toLowerAscii, hashV2.toLowerAscii]
    for key in keys:
      if key.len == 0: continue
      let owner = gHashOwners.getOrDefault(key, id)
      if owner != id and owner != replacing: return owner
    for key in keys:
      if key.len > 0 and gHashOwners.getOrDefault(key, -1) != id:
        gHashOwners[key] = id
        gOwnerKeys.mgetOrPut(id, @[]).add(key)
  id

proc claimHash(hash: string, id: int): int =
  if hash.len == 0: return id
  claimLayout(hash, "", "", id)

proc findTorrentIdx(id: int): int

proc findExistingTorrentIdx(torrentPath, infoHash: string, aliases = default(VerifiedAliases)): int =
  if torrentPath.len > 0 and torrentPath in gPathOwners:
    return findTorrentIdx(gPathOwners[torrentPath])
  if infoHash.len > 0 or aliases.v2.len > 0:
    var owner = -1
    withLock gHashLock:
      for key in [infoHash, aliases.v1, aliases.v2]:
        if key.len > 0:
          owner = gHashOwners.getOrDefault(key.toLowerAscii, -1)
          if owner >= 0: break
    if owner >= 0: return findTorrentIdx(owner)
  return -1

proc configSnapshot(): ClientConfig
proc bandwidthJson(): string

proc temporaryPause(ts: TorrentState): int =
  if ts.paused or ts.status in {tsPaused, tsError} or
      (ts.pausePending and not ts.queueAfterPause): return 0
  ts.policy.heldUntil(gRuntime.bandwidthChoices)

proc reconcileQueue(observedAt = -1.0, updates: ptr seq[int] = nil): bool {.discardable.}
proc queueHasRoom(): bool
proc mountFailure(ts: TorrentState, reason: string): bool
proc normalizePositions()

proc downloadSlots(): int =
  try: result = clamp(parseInt(gRuntime.maxConcurrent), 0, MaxQueueSize)
  except ValueError: discard

proc effectiveProtocolPolicy(ts: TorrentState): TransferPolicy =
  ts.policy.applyModes(gRuntime.protocols, ts.protocol.isPrivate)

proc startCommand(ts: TorrentState, resume = false): BridgeCommand =
  result.intParam = ts.id
  result.policy = ts.effectiveProtocolPolicy
  result.priorities = ts.filePriorities
  result.expectedHash = ts.infoHash
  result.config = configSnapshot()
  result.config.applyConnectionRules(ts.connections, result.policy, ts.downloaded, ts.uploaded)
  if ts.downloadDir.len > 0:
    result.config.downloadDir = ts.downloadDir.expandTilde
  when declared(storageVolumeId):
    result.config.expectedVolumeId = ts.volumeId
  when declared(SeedSourceKind):
    case ts.seedSource
    of "file": result.config.seedSource = sskFile
    of "folder": result.config.seedSource = sskFolder
    of "": discard
    else: raise newException(ValueError, "Unrecognized read-only seed source.")
  if ts.torrentFilePath.len > 0:
    result.kind = if resume: cmdResumeTorrent else: cmdAddTorrentFile
    result.text = ts.torrentFilePath
  else:
    result.kind = cmdAddTorrentMagnet
    result.text = ts.magnetUri
    result.originalPrivateMagnet = ts.protocol.isPrivate

proc registerTorrent(name, addedDate: string, wasPaused: bool, priorities: sink seq[string],
                       torrentPath = "", magnetUri = "", infoHash = "", downloadDir = "",
                       volumeId = "", policy = TransferPolicy(), restoring = false,
                       hashV1 = "", hashV2 = "", probeVolume = false, seedSource = "",
                       deferQueue = false, privateTorrent = false): int =
  ## Shared by session restore, the add sheet and drops.
  if seedSource.len > 0:
    when not declared(SeedSourceKind): return -1
    if seedSource notin ["file", "folder"] or torrentPath.len == 0 or magnetUri.len > 0 or
        infoHash.len notin [40, 64] or not infoHash.allCharsInSet(HexDigits) or downloadDir.len == 0:
      return -1
  let torrentId = gNextTorrentId
  if privateTorrent: gRuntime.indexExclusions.excludePrivate(infoHash, hashV1, hashV2)
  let owner = if hashV1.len > 0 or hashV2.len > 0:
                claimLayout(infoHash, hashV1, hashV2, torrentId)
              else: claimHash(infoHash, torrentId)
  if owner != torrentId: return owner
  let finalDate = if addedDate.len > 0: addedDate
                  else: fromUnixFloat(epochTime()).local.format("yyyy-MM-dd HH:mm:ss'.'ffffff")
  let destination = if downloadDir.len > 0: downloadDir else: gDownloadDir
  let volume = if volumeId.len > 0: volumeId
               elif destination.expandTilde.normalizedPath == gDownloadDir.expandTilde.normalizedPath:
                 gRuntime.defaultVolumeId
               else: ""
  let checking = probeVolume and volume.len == 0
  if not restoring and driveBlocked(destination, volume):
    releaseHash(torrentId)
    showNotice("This drive is being prepared for ejection. Allow writes in Download Drives first.")
    return -1
  if checking and not enqueueCommand(BridgeCommand(kind: cmdReadVolume,
      intParam: torrentId, text: destination)):
    releaseHash(torrentId)
    return -1
  if torrentPath.len > 0: gPathOwners[torrentPath] = torrentId
  inc gNextTorrentId
  gTorrents.add(TorrentState(
    id: torrentId,
    name: name,
    status: if wasPaused: tsPaused
            elif restoring or checking or downloadSlots() > 0 or
                policy.heldUntil(gRuntime.bandwidthChoices) > 0: tsQueued
            else: tsDownloading,
    policy: policy,
    addedDate: finalDate,
    torrentFilePath: torrentPath,
    magnetUri: magnetUri,
    infoHash: infoHash, hashV1: hashV1, hashV2: hashV2,
    protocol: ProtocolSnapshot(isPrivate: privateTorrent),
    downloadDir: destination, volumeId: volume, volumePending: checking, seedSource: seedSource,
    paused: wasPaused,
    spacePending: seedSource.len == 0,
    filePriorities: if seedSource.len == 0: move priorities else: @[],
  ))
  gRuntime.nextTemporaryDeadline.rememberDeadline(policy.temporaryPauseUntil)
  gRuntime.nextTemporaryDeadline.rememberDeadline(policy.temporaryLimitUntil)
  if not restoring: gTorrents[^1].policy.position = gTorrents.high
  if not wasPaused and gRuntime.networkIssue.len > 0:
    gTorrents[^1].errorText = gRuntime.networkIssue
  if gTorrents[^1].policy.priority.len == 0: gTorrents[^1].policy.priority = "normal"
  if checking: return torrentId
  if not wasPaused and gTorrents[^1].status == tsQueued:
    if not restoring and not deferQueue: reconcileQueue()
  elif not wasPaused:
    # A busy worker is temporary. Keep the start intent so the next
    # poll with free mailbox space can admit this new row.
    if gRuntime.workerError.len == 0 and not gShutdownComplete.load(moAcquire) and not queueHasRoom():
      gTorrents[^1].status = tsQueued
      return torrentId
    gTorrents[^1].clientActive = enqueueCommand(startCommand(gTorrents[^1]))
    gTorrents[^1].openingSource = gTorrents[^1].clientActive
    if not gTorrents[^1].clientActive:
      gTorrents[^1].status = tsError
      gTorrents[^1].errorText = gStatusText
  torrentId

proc parseSourceMagnet(source: string): auto =
  when declared(parseMagnet):
    parseMagnet(source)
  elif declared(configureFiles):
    parseMagnetLink(source)
  else:
    # The published parser decodes other fields but expects a literal xt prefix.
    var fields = source.split('&')
    for field in fields.mitems:
      if field.startsWith("magnet:?xt=") or field.startsWith("xt="):
        let pos = field.find('=') + 1
        let topic = decodeUrl(field[pos..^1])
        if topic.len in [41, 49] and topic.startsWith("urn:btih:") and '&' notin topic:
          field = field[0 ..< pos] & topic
    parseMagnetLink(fields.join("&"))

type SourceMagnet = typeof(parseSourceMagnet(""))

proc sourceKey(magnet: SourceMagnet): string =
  when declared(MagnetLink): magnetCacheKey(magnet)
  else: bytesToHex(magnet.infoHash)

proc knownPrivate(keys: DhtExclusions, magnet: SourceMagnet): bool =
  if keys.excludes(magnet.infoHash): return true
  when compiles(magnet.infoHashV2.truncated):
    return keys.excludes(magnet.infoHashV2.truncated)

const PrivateSourceRequired = "This torrent is private. Use the original .torrent file or resume the saved transfer."
const PrivateReviewRequired = "Use the original .torrent file or review the exact magnet that first fetched this private torrent’s metadata in this session."

proc checkMagnetSource(cmd: BridgeCommand, magnet: SourceMagnet) =
  # A matching hash does not authorize another magnet's trackers or x.pe hints.
  if not cmd.originalPrivateMagnet and cmd.indexExclusions.knownPrivate(magnet):
    raise newException(ValueError, PrivateSourceRequired)

proc verifiedAliases(info: TorrentInfo): VerifiedAliases =
  # Claim both identities only after parsing the same info dictionary.
  when declared(MagnetLink):
    if info.metaVersion == 2:
      result.v2 = bytesToHex(info.infoHashV2)
      if info.hasV1: result.v1 = bytesToHex(info.infoHashV1)

proc excludeMetadata(keys: DhtExclusions, info: TorrentInfo) {.gcsafe.} =
  # Apply as soon as the metadata reader authenticates the source, before
  # the UI can poll, pause or discard a late preview.
  if info.isPrivate:
    let aliases = verifiedAliases(info)
    keys.excludePrivate(info.magnetCacheKey, aliases.v1, aliases.v2)

proc loadSourceMagnet(magnet: SourceMagnet, keys: DhtExclusions = nil): ref TorrentMetainfo {.gcsafe.} =
  when declared(MagnetLink): result = loadMagnetInfo(sessionDir.expandTilde, magnet)
  else: result = loadMagnetInfo(sessionDir.expandTilde, magnet.infoHash, magnet.trackers)
  if result != nil: keys.excludeMetadata(result.info)

proc rememberPrivate(ts: var TorrentState, evt: UiEvent) =
  # A terminal event may carry the first authenticated identity of a magnet.
  # Keep both aliases in the session even when shutdown interrupts polling.
  ts.protocol.isPrivate = true
  if ts.infoHash.len == 0: ts.infoHash = evt.text3
  if evt.hashV1.len > 0: ts.hashV1 = evt.hashV1
  if evt.hashV2.len > 0: ts.hashV2 = evt.hashV2
  ts.connections.overrideTrackers = false
  ts.connections.tiers.setLen(0)
  ts.policy.trackerExchange = false
  gRuntime.indexExclusions.excludePrivate(ts.infoHash, ts.hashV1, ts.hashV2)

proc setLayout(evt: var UiEvent, info: TorrentInfo) =
  evt.protocol.isPrivate = info.isPrivate
  evt.torrentFormat = "v1"
  when declared(MagnetLink):
    if info.metaVersion == 2:
      evt.torrentFormat = if info.hasV1: "Hybrid" else: "v2"
      (evt.hashV1, evt.hashV2) = verifiedAliases(info)
    if info.metaVersion == 2 or info.files.anyIt(it.padLength > 0):
      for f in info.files: evt.filePads.add(f.padLength)

proc adoptLayout(ts: var TorrentState, evt: var UiEvent) =
  if evt.torrentFormat.len == 0: return
  ts.torrentFormat = evt.torrentFormat
  ts.hashV1 = evt.hashV1
  ts.hashV2 = evt.hashV2
  ts.filePads = move evt.filePads
  if evt.protocol.isPrivate: ts.rememberPrivate(evt)

proc trackerDomains(urls: seq[string]): string =
  var seen: HashSet[string]
  for url in urls:
    try:
      let host = trackerHost(parseUri(url))
      if host.len == 0 or host in seen: continue
      seen.incl(host)
      if result.len > 0: result.add(',')
      result.add(host)
    except ValueError: discard

proc restoreTorrentEntry(entry: JsonNode, restoring = false): bool =
  ## Restore a single torrent from a session JSON entry. Returns true if restored.
  let seedSource = jStr(entry, "seedSource", "")
  var torrentPath = jStr(entry, "path", "")
  if entry.hasKey("seedSource") or entry.hasKey("seedTorrentPath"):
    if torrentPath.len > 0 or seedSource notin ["file", "folder"] or
        jStr(entry, "downloadDir", "").len == 0: return false
    torrentPath = jStr(entry, "seedTorrentPath", "")
  let magnetUri = jStr(entry, "magnetUri", "")
  let wasPaused = jBool(entry, "paused", false)

  let downloadDir = jStr(entry, "downloadDir", gDownloadDir)
  var infoHash = jStr(entry, "infoHash", "")
  var magnetTrackers: seq[string]
  var magnetSubset = false
  if magnetUri.len > 0:
    try:
      let parsed = parseSourceMagnet(magnetUri)
      infoHash = parsed.sourceKey
      when declared(MagnetLink):
        # Older dual-topic sessions may predate the verified alias fields.
        if jBool(entry, "private", false):
          gRuntime.indexExclusions.excludePrivate(infoHash, "", bytesToHex(parsed.infoHashV2))
      magnetTrackers = parsed.trackers
      when compiles(parsed.selectedFiles):
        magnetSubset = parsed.selectedFiles.len > 0
    except ValueError:
      return false
  if findExistingTorrentIdx(torrentPath, infoHash) >= 0:
    return false

  var priorities: seq[string]
  if entry.hasKey("filePriorities") and entry["filePriorities"].kind == JArray:
    for value in entry["filePriorities"]:
      let pr = value.getStr("normal")
      priorities.add(if pr in ["high", "stream", "sequential", "skip"]: pr else: "normal")

  if torrentPath.len == 0 and magnetUri.len == 0: return false
  let fallback = if torrentPath.len > 0: extractFilename(torrentPath) else: "Loading metadata..."
  # Keep entries even if a removable drive is temporarily absent.
  # Claim both hybrid identities before a worker can open the source.
  let v1 = jStr(entry, "hashV1", "")
  let v2 = jStr(entry, "hashV2", "")
  var connections: TorrentConnections
  try:
    connections = loadConnections(entry{"connections"})
  except ValueError:
    # Never resume a malformed set of bans or overrides as unrestricted.
    return false
  let next = gNextTorrentId
  if registerTorrent(jStr(entry, "name", fallback), jStr(entry, "addedDate", ""),
      wasPaused, move priorities, torrentPath, magnetUri, infoHash, downloadDir,
      jStr(entry, "volumeId", ""), parsePolicy(entry{"policy"}, gTorrents.len), restoring,
      (if v1.len == 40 and v1.allCharsInSet(HexDigits): v1 else: ""),
      (if v2.len == 64 and v2.allCharsInSet(HexDigits): v2 else: ""), seedSource = seedSource,
      privateTorrent = jBool(entry, "private", false)) != next:
    return false
  let ts = addr gTorrents[^1]
  ts.connections = move(connections)
  ts.totalSize = entry{"totalSize"}.getFloat(0.0)
  ts.pieceCount = entry{"pieceCount"}.getInt(0)
  ts.pieceLength = entry{"pieceLength"}.getInt(0)
  ts.torrentFormat = jStr(entry, "format", "")
  ts.trackerHosts = jStr(entry, "trackerHosts", "")
  if magnetTrackers.len > 0:
    ts.announceUrls = move magnetTrackers
    ts.trackerTiers = originalTiers("", @[ts.announceUrls])
    ts.trackerCount = ts.announceUrls.len
    if ts.trackerHosts.len == 0: ts.trackerHosts = trackerDomains(ts.announceUrls)
  ts.lastActivity = entry{"lastActivity"}.getFloat(0.0)
  ts.allocatedBytes = max(0'i64, entry{"allocatedBytes"}.getBiggestInt(0))
  if ts.protocol.isPrivate:
    ts.connections.overrideTrackers = false
    ts.connections.tiers.setLen(0)
    ts.policy.trackerExchange = false
  elif ts.connections.overrideTrackers:
    ts.announceUrls.setLen(0)
    for tier in ts.connections.tiers: ts.announceUrls.add(tier)
    ts.trackerCount = ts.announceUrls.len
    ts.trackerHosts = trackerDomains(ts.announceUrls)
  ts.verifiedPieces = entry{"verifiedPieces"}.getInt(0)
  ts.verifiedSnapshot = jStr(entry, "verifiedSnapshot", "")
  ts.pieceStrip = stripFromSnapshot(ts.verifiedSnapshot, ts.pieceCount)
  # A noncanonical bitset must not reappear through the more permissive
  # decoder when a paused row is selected later.
  if ts.pieceStrip.len == 0: ts.verifiedSnapshot = ""
  ts.downloaded = entry{"downloaded"}.getFloat(0.0)
  ts.uploaded = entry{"uploaded"}.getFloat(0.0)
  ts.uploadCalendar = restoreUploads(entry, ts.uploaded, calendarDay(now()))
  ts.wantedProgress = clamp(entry{"wantedProgress"}.getFloat(0.0), 0.0, 1.0)
  ts.wantedBytes = entry{"wantedBytes"}.getFloat(0.0)
  ts.wantedRemaining = entry{"wantedRemaining"}.getFloat(0.0)
  ts.progress = clamp(entry{"progress"}.getFloat(0.0), 0.0, 1.0)
  # Older libraries can have the payload size but no selection counters.
  # Include unopened paused and queued rows without reading every torrent
  # at launch. Never assume a partial selection needs the entire payload.
  let knownSize = ts.totalSize > 0 and ts.pieceCount > 0
  if ts.wantedBytes == 0 and knownSize and seedSource.len == 0 and
      "skip" notin ts.filePriorities and (ts.filePriorities.len > 0 or not magnetSubset):
    ts.wantedBytes = ts.totalSize
    ts.wantedProgress = ts.progress
    ts.wantedRemaining = ts.totalSize - round(ts.totalSize * ts.progress)
  elif ts.wantedBytes > 0 and not entry.hasKey("wantedRemaining"):
    if ts.wantedBytes == ts.totalSize: ts.wantedProgress = ts.progress
    ts.wantedRemaining = ts.wantedBytes - round(ts.wantedBytes * ts.wantedProgress)
  ts.spacePending = seedSource.len == 0 and ts.progress < 1 and ts.wantedBytes <= 0 and
    (not knownSize or ts.filePriorities.len == 0 or ts.filePriorities.count("skip") != ts.filePriorities.len)
  ts.storedBytes = ts.progress * ts.totalSize
  ts.completedDate = jStr(entry, "completedDate", "")
  # Never infer a route from current settings for an older library entry.
  let target = jStr(entry, "completionDir", "")
  if seedSource.len == 0 and target.len > 0 and '\0' notin target and target.expandTilde.isAbsolute:
    ts.completion = CompletionMove(target: target, volumeId: jStr(entry, "completionVolumeId", ""),
      issue: jStr(entry, "completionIssue", ""), due: jBool(entry, "completionDue", false))
    # Active transfers check their own files first. A paused move interrupted
    # before publication must also get a chance to finish without going online.
    if ts.paused and ts.completion.due and ts.completion.issue.len == 0:
      gRuntime.completionQueue.add(ts.id)
  true

proc restoreSessionFromJson(data: JsonNode): int {.discardable.} =
  ## Validate the container before queueing work. Restore readable records
  ## independently, counting any that require a recovery copy.
  if data.kind != JObject or (not data.hasKey("torrents") and not data.hasKey("settings")):
    raise newException(ValueError, "Unrecognized session format")
  # Some of the earliest sessions contain just a list of transfers.
  if not data.hasKey("settings"):
    gRuntime.maxConcurrent = LegacyLibraryDefaults.downloads
    gMaxPeers = LegacyLibraryDefaults.peers
    gBandwidthPercent = LegacyLibraryDefaults.percent
    gRuntime.networkProfile.writeWorkers = LegacyLibraryDefaults.writers
  if data.hasKey("settings"):
    if data["settings"].kind == JObject:
      restoreSettings(data["settings"])
      try:
        let network = data["settings"]{"network"}
        gRuntime.networkProfile = parseConnectionProfile(if network == nil: newJObject() else: network)
      except ValueError as err:
        gRuntime.networkProfile.error = err.msg
        inc result
    else:
      gRuntime.networkProfile.error = "Invalid saved network settings. Review Connections before starting."
      inc result
  # Do not let a saved authenticated proxy consume a queue slot, fail a
  # start, and strand the row before the user can re-enter its password.
  gRuntime.networkChanging = gRuntime.networkProfile.requiresNetworkSetup
  markDirty(dmSettings)
  if data.hasKey("torrents"):
    if data["torrents"].kind != JArray:
      inc result
    else:
      for entry in data["torrents"]:
        if entry.kind != JObject or not restoreTorrentEntry(entry, restoring = true):
          inc result
      normalizePositions()
      # Start only after every row has its saved policy, progress and
      # selection. Even an unlimited queue respects mailbox capacity.
      reconcileQueue()
  gDirty.store(true, moRelease)

include ./backup_bridge

proc loadSession() =
  if gSessionLoaded: return
  gSessionLoaded = true
  activatePendingBackup()
  let path = sessionFile.expandTilde
  if not fileExists(path): return

  var damaged = false
  try:
    damaged = restoreSessionFromJson(parseJson(readFile(path))) > 0
  except system.IOError, OSError:
    gRuntime.sessionWriteBlocked = true
    gRuntime.sessionWarning = "Could not read the library. Saving is disabled — " & getCurrentExceptionMsg()
    gRuntime.networkProfile.error = "Could not read the saved network settings. Review Connections before starting."
  except CatchableError:
    damaged = true
    gRuntime.networkProfile.error = "Invalid saved network settings. Review Connections before starting."

  if gRuntime.networkProfile.error.len > 0: gRuntime.networkChanging = true

  if damaged:
    # Preserve the exact bytes before replacing any unreadable records.
    let recovery = path & ".unreadable-" & $getTime().toUnix & "-" & $getCurrentProcessId()
    try:
      copyFile(path, recovery)
      setFilePermissions(recovery, {fpUserRead, fpUserWrite})
      gRuntime.checkpointPending = gTorrents.len > 0
      gRuntime.sessionWarning = "Some library data could not be loaded. Original saved at " & recovery
    except CatchableError as err:
      gRuntime.sessionWriteBlocked = true
      gRuntime.sessionWarning = "Library recovery failed. Saving is disabled — " & err.msg
  if gRuntime.sessionWarning.len > 0: markDirty(dmStatus)
  elif not damaged:
    # A complete read of the saved library is the only time unused import
    # copies can be identified without racing a new automatic submission.
    markDirty(dmSourceCache)

# ============================================================
# Notify pipe
# ============================================================

proc notifyPipe(pipeFd: cint, pending: var Atomic[bool]) {.inline.} =
  ## Coalesced pipe write: atomically set pending flag (skip if already pending),
  ## then write a single byte to wake the reader. EINTR-safe.
  if pipeFd < 0: return
  if pending.exchange(true, moAcquireRelease): return
  var buf: array[1, byte] = [1'u8]
  while true:
    let n = posix.write(pipeFd, addr buf[0], 1)
    if n == 1: return
    if osLastError().int == EINTR: continue
    return

proc notifySwift() {.inline.} =
  notifyPipe(gNotifyPipeWrite, gNotifyPending)

proc notifyEventLoop() {.inline.} =
  notifyPipe(gCmdPipeWrite, gCmdNotifyPending)

# ============================================================
# Event queue helpers
# ============================================================
#
# Under --mm:atomicArc, string/seq refcount ops are atomic, so cross-thread
# sharing is safe. Values are moved directly via sink parameters — no
# deep-cloning needed. The previous deep-clone helpers have been removed.

proc enqueueCommand(cmd: sink BridgeCommand, critical = false): bool {.discardable.} =
  ## Main-thread -> event-loop queue transfer.
  ## Under --mm:atomicArc, string/seq refcount ops are atomic, so cross-thread
  ## sharing is safe. The sink parameter moves the value directly — no deep-clone needed.
  let shutdown = cmd.kind == cmdShutdown
  if cmd.kind in {cmdSaveSettings, cmdApplyNetwork}:
    # Keep index consent, its rate and the route in the same mailbox entry.
    # In particular, rate-only saves must not pause a running catalog.
    cmd.catalogEnabled = gRuntime.indexEnabled
    cmd.catalogChecks = gRuntime.indexChecksPerMinute
  if cmd.kind in {cmdAddTorrentFile, cmdAddTorrentMagnet, cmdResumeTorrent, cmdReadMetadata,
                  cmdPreview, cmdChangeLocation, cmdValidateImports}:
    cmd.indexExclusions = gRuntime.indexExclusions
  if gRuntime.workerError.len > 0 or (gEventLoopRunning and gShutdownComplete.load(moAcquire)):
    if not shutdown: showNotice("Transfer service stopped. Quit and reopen Swell.")
    return false
  let mustDeliver = critical or shutdown or cmd.kind == cmdCommitLocation
  if not gCommandQueue.send(move cmd, critical = mustDeliver):
    discard gDroppedCommandCount.fetchAdd(1'u64, moRelaxed)
    showNotice("Command queue is full. Please retry.")
    return false
  notifyEventLoop()
  true

const
  BackgroundWakeNs = 525_000_000'i64
  HiddenProgressBatch = 128

proc notifyProgress(selected = false) =
  # With no library to refresh, the existing one-second housekeeping
  # tick can drain ordinary progress. Bound the backlog even if App Nap
  # delays the tick. Transitions and command replies wake independently.
  if libraryCovered:
    if gEventQueue.count.load(moAcquire) >= HiddenProgressBatch:
      notifySwift()
    return
  # Even two independent 500 ms clocks can double the number of layouts.
  # Let the selected transfer flush every row together on its next sample.
  if gProgressWakeScheduled and not selected: return
  let now = getMonoTime().ticks
  let deadline = gNextProgressWake.load(moRelaxed)
  if selected or now >= deadline:
    # Allow one 500 ms tick plus a little scheduling error. An idle,
    # paused or missing selection cannot starve the other rows.
    gNextProgressWake.store(now + BackgroundWakeNs, moRelease)
    notifySwift()
  else:
    gProgressWakeScheduled = true
    let remainingMs = int((deadline - now + 999_999) div 1_000_000)
    getEventLoop().registerTimer(remainingMs, proc() =
      gProgressWakeScheduled = false
      # The selected row may have drained the batch and moved the
      # deadline. Re-check both without arming a timer per transfer.
      if gEventQueue.head.load(moAcquire) != nil:
        notifyProgress()
    )

proc pushEvent(evt: sink UiEvent) =
  ## Push a UI event and mark state dirty.
  # A magnet's initial file layout is sent exactly once with its progress.
  let transition = evt.kind notin {uiProgress, uiPieceMap, uiPeers, uiPeerConnected, uiPeerDisconnected, uiInfo, uiReactorLag} or
                   evt.fileInfo.len > 0
  let periodic = evt.kind == uiProgress and not transition
  let selected = periodic and evt.torrentId == gSelectedTorrentIdAtomic.load(moAcquire)
  if not gEventQueue.send(evt, critical = transition):
    discard gDroppedEventCount.fetchAdd(1'u64, moRelaxed)
    return
  gDirty.store(true, moRelease)
  if periodic: notifyProgress(selected)
  else: notifySwift()

# ============================================================
# Formatting helpers
# ============================================================

proc formatRate(bytesPerSec: float): string =
  if bytesPerSec < 1: "0 B/s"
  elif bytesPerSec < 1024: $(int(bytesPerSec)) & " B/s"
  elif bytesPerSec < 1024 * 1024:
    formatFloat(bytesPerSec / 1024, ffDecimal, 1) & " KB/s"
  elif bytesPerSec < 1024 * 1024 * 1024:
    formatFloat(bytesPerSec / (1024 * 1024), ffDecimal, 1) & " MB/s"
  else:
    formatFloat(bytesPerSec / (1024 * 1024 * 1024), ffDecimal, 2) & " GB/s"

proc formatBytes(bytes: float): string =
  if bytes < 0: "0 B"
  elif bytes < 1024: $(int(bytes)) & " B"
  elif bytes < 1024 * 1024:
    formatFloat(bytes / 1024, ffDecimal, 1) & " KB"
  elif bytes < 1024 * 1024 * 1024:
    formatFloat(bytes / (1024 * 1024), ffDecimal, 1) & " MB"
  elif bytes < 1024 * 1024 * 1024 * 1024:
    formatFloat(bytes / (1024 * 1024 * 1024), ffDecimal, 2) & " GB"
  else:
    formatFloat(bytes / (1024 * 1024 * 1024 * 1024), ffDecimal, 2) & " TB"

proc formatEta(bytesRemaining: float, rate: float): string =
  if rate < 1: return ""
  let seconds = bytesRemaining / rate
  if seconds < 0 or seconds > 365 * 86400: return "∞"
  let totalSec = int(ceil(seconds))
  if totalSec < 60: return $totalSec & "s"
  elif totalSec < 3600: return $(totalSec div 60) & "m"
  elif totalSec < 86400:
    let h = totalSec div 3600
    let m = (totalSec mod 3600) div 60
    return $h & "h " & $m & "m"
  else:
    let d = totalSec div 86400
    let h = (totalSec mod 86400) div 3600
    return $d & "d " & $h & "h"

proc formatPercent(progress: float): string =
  if progress >= 1.0: "100%"
  elif progress <= 0.0: "0%"
  else: formatFloat(min(99.9, progress * 100), ffDecimal, 1) & "%"

proc formatTimestamp(t: float): string =
  if t <= 0: return ""
  let dt = fromUnixFloat(t).local
  dt.format("yyyy-MM-dd HH:mm")

# ============================================================
# Torrent state lookup
# ============================================================

proc findTorrentIdx(id: int): int =
  # The bridge appends increasing IDs and preserves order on deletion.
  # Filtering and sorting happen only in the Swift presentation.
  if id >= 0 and id < gTorrents.len and gTorrents[id].id == id: return id
  var lo = 0
  var hi = gTorrents.len
  while lo < hi:
    let mid = lo + (hi - lo) div 2
    let current = gTorrents[mid].id
    if current == id: return mid
    if current < id: lo = mid + 1
    else: hi = mid
  return -1

proc findTorrentById(id: int): ptr TorrentState =
  let idx = findTorrentIdx(id)
  if idx >= 0: return addr gTorrents[idx]

# ============================================================
# Piece map encoding
# ============================================================

proc verifiedProgress(pm: PieceManager): float {.inline.} =
  when declared(optimisticBytes):
    pm.progress
  else:
    # The published 1.0 client reports piece counts, including a short tail.
    if pm.info.totalLength == 0: return 1
    var completed = pm.verifiedCount.int64 * pm.info.pieceLength
    if pm.totalPieces > 0 and pm.pieces[^1].state == psVerified:
      completed -= pm.info.pieceLength - pm.pieces[^1].totalLength
    completed.float / pm.info.totalLength.float

when not declared(wantedProgress):
  # Older libraries have no selected-byte counters or payload-only rates.
  # Their whole-torrent metrics are still usable for a legacy checkout.
  proc wantedProgress(tc: TorrentClient): float = tc.pieceMgr.verifiedProgress
  proc wantedBytes(tc: TorrentClient): int64 = tc.metainfo.info.totalLength
  proc wantedBytesRemaining(tc: TorrentClient): int64 =
    int64(round((1 - tc.wantedProgress) * tc.wantedBytes.float))
  proc payloadDownloadRate(evt: ClientEvent): float = evt.downloadRate
  proc payloadUploadRate(evt: ClientEvent): float = evt.uploadRate

proc hasVerifiedLayout(tc: TorrentClient): bool {.inline.} =
  # A cancelled startup may leave an empty piece manager. Only a finished
  # scan can establish that the previously verified pieces are really gone.
  if tc == nil or tc.pieceMgr == nil: return false
  when compiles(tc.initialCheckComplete):
    tc.initialCheckComplete
  else:
    tc.metadataExchange == nil

proc sampleTransfer(tc: TorrentClient): TransferSample =
  if not tc.hasVerifiedLayout: return
  result.valid = true
  result.stored = tc.pieceMgr.downloaded.float
  result.sent = tc.pieceMgr.uploaded.float
  when declared(optimisticBytes):
    let pm = tc.pieceMgr
    result.agreement = AgreementSample(accepted: pm.optimisticAccepted,
      confirmed: pm.optimisticVerified, rejected: pm.optimisticFailed,
      pending: pm.optimisticCount, pendingBytes: pm.optimisticBytes)
  when declared(payloadBytesReceived):
    result.received = tc.payloadBytesReceived.float
  else:
    # The released 1.0 library only exposes the bytes present on disk.
    result.received = result.stored

proc effectiveFilePriority(client: TorrentClient, index: int): string =
  if index in client.filePriorities: return client.filePriorities[index]
  if client.selectedFiles.len > 0 and index notin client.selectedFiles: return "skip"
  "normal"

# ============================================================
# Build peer info from snapshot (no cross-thread access)
# ============================================================

proc buildPeerInfoFromSnapshot(torrentId: int, changes: ptr seq[int] = nil) =
  ## Build gPeers from the stored peer snapshot (populated by event queue).
  ## No cross-thread data access — snapshot was built on the event loop thread.
  ## Rate sampling happens once on the worker, never on a repaint.
  let ts = findTorrentById(torrentId)
  if ts == nil or not gPeerSnapshots.hasKey(torrentId):
    gPeers.setLen(0)
    return
  let snapshot {.cursor.} = gPeerSnapshots[torrentId]
  gPeers.setLen(snapshot.len)
  for i in 0 ..< snapshot.len:
    let entry {.cursor.} = snapshot[i]
    let receiving = entry.traffic.receiving
    let sending = entry.traffic.sending
    # A grant, a queued request and payload appearing on the wire are
    # different observations. Never infer activity from smoothed rates.
    var flags = entry.flags
    if receiving: flags.add('D')
    elif entry.downState != '\0': flags.add(entry.downState)
    if sending: flags.add('U')
    elif entry.upState != '\0': flags.add(entry.upState)
    # Most samples keep the same connection, negotiated capabilities and
    # address. Keep the row's strings when only the traffic changes.
    let row = addr gPeers[i]
    var changed = false
    template update(field, value: untyped) =
      if row.field != value:
        row.field = value
        changed = true
    update(address, entry.address)
    update(client, entry.clientName)
    update(downloadRate, entry.traffic.down)
    update(uploadRate, entry.traffic.up)
    update(progress, entry.progress)
    update(flags, flags)
    if receiving or sending:
      var details = entry.flagsTooltip
      if receiving: details.add("\nReceived payload in the last sample.")
      if sending: details.add("\nSent payload in the last sample.")
      update(flagsTooltip, details)
    else:
      update(flagsTooltip, entry.flagsTooltip)
    # Introductions remain independent of current payload activity.
    update(source, entry.source)
    update(transport, entry.transport)
    update(connectionID, entry.connectionID)
    update(inbound, entry.inbound)
    if changed and changes != nil: changes[].add(i)

# ============================================================
# Build file info for selected torrent
# ============================================================

proc buildFileInfo(ts: TorrentState, changes: ptr seq[int] = nil) =
  gFiles.setLen(ts.fileInfo.len)
  let live = ts.clientActive and ts.status in {tsDownloading, tsSelected, tsSeeding, tsIdle}
  let exact = ts.pieceLength > 0 and ts.pieceStrip.isExactStrip(ts.pieceCount)
  var start = 0'i64
  for i in 0 ..< ts.fileInfo.len:
    let f {.cursor.} = ts.fileInfo[i]
    # On a tab switch we may not yet have a Files sample. Whole-torrent
    # progress is byte-accurate for a single file, even with a short tail.
    # Never infer a file's position from compressed sidebar regions.
    let fileProgress = if ts.progress >= 1 or f.length == 0: 1.0
                       elif ts.fileInfo.len == 1 and (ts.progress > 0 or live): ts.progress
                       elif i < ts.fileProgress.len: ts.fileProgress[i]
                       elif exact: verifiedFileFraction(ts.pieceStrip, ts.pieceLength, start, f.length)
                       elif live and ts.verifiedPieces == 0 and ts.progress == 0: 0.0
                       else: -1.0
    let pad = if i < ts.filePads.len: ts.filePads[i] else: 0'i64
    start += f.length + pad
    let pr {.cursor.} = if i < ts.filePriorities.len and ts.filePriorities[i].len > 0:
      ts.filePriorities[i]
    else:
      "normal"
    if changes != nil:
      # Only copy paths when a file changed. A single block often updates
      # one file in a list containing thousands of rows.
      let prior {.cursor.} = gFiles[i]
      if prior.progress == fileProgress and prior.priority == pr and
          prior.size == f.length.float and prior.padLength == pad.float and
          prior.path == f.path and prior.index == i:
        continue
      changes[].add(i)
    gFiles[i] = (
      index: i,
      path: f.path,
      size: f.length.float,
      progress: fileProgress,
      priority: pr,
      padLength: pad.float
    )

# ============================================================
# Build tracker info for selected torrent
# ============================================================

proc buildTrackerInfo(ts: TorrentState) =
  gTrackers.setLen(0)
  let isActive = ts.clientActive and not ts.paused
  let source = if ts.connections.overrideTrackers and not ts.protocol.isPrivate: "Manual"
               elif ts.magnetUri.len > 0 and ts.torrentFilePath.len == 0: "Magnet"
               else: "Original"
  if ts.trackerStates.len > 0:
    for tr in ts.trackerStates:
      var tracker = tr
      # Cached magnets start via the metainfo constructor.
      if tr.source.len == 0 or tr.source == "Original": tracker.source = source
      if not isActive:
        tracker.status = "disabled"
      gTrackers.add(tracker)
    return

  # The Overview's swarm counts are aggregated. They say nothing about
  # an individual URL before its own announce or scrape has completed.
  for url in ts.announceUrls:
    let status = if isActive:
                   waitingTrackerStatus(url, ts.protocol.isPrivate, gRuntime.protocols.trackerUrlDataEnabled,
                     gRuntime.protocols.webTorrentEnabled and gRuntime.networkProfile.allowsWebTorrent and
                     gEncryptionMode != "force_rc4" and ts.torrentFormat != "v2")
                 else: "disabled"
    gTrackers.add(TrackerState(url: url, source: source, status: status,
      seeders: -1, leechers: -1, completed: -1))

# ============================================================
# Peer snapshot builder (called on event loop thread)
# ============================================================

# Lightweight raw peer data for fast copy under lock.
# Copy only the advertised piece count. Formatting stays outside the lock.
type
  RawPeerData = object
    inbound: bool
    ip: string
    port: uint16
    generation: uint32
    connectedAt: float
    remotePeerId: array[20, byte]
    advertisedClient: string
    supportsExtended, supportsFast: bool
    requestQueue, outstanding: int
    peerChoking, amInterested, amChoking, peerInterested: bool
    markedSeedAt: float
    peerUploadOnly, isSuperSeeder, pexHasUtp, pexHasHolepunch: bool
    mseEncrypted: bool
    remoteListenPort: uint16
    priority: uint32
    piecesHeld: int
    traffic: PeerTraffic
    source: PeerSource
    transport: TransportKind
    supportsMetadata, supportsPex, supportsDontHave, supportsHolepunch: bool
    advertisesTex, negotiatedTex: bool

  RawTrackerData = object
    url: string
    source, contributor: string
    observedIp: string  # BEP 24, only for the selected local inspector.
    exchangeVerified: bool
    status: string
    seeders, leechers, completed: int
    lastAnnounce, nextAnnounce: float
    lastScrape, nextScrape: float
    errorText: string

include ./tracker_exchange_bridge

proc connectionToken(generation: uint32, connectedAt: float): string =
  # A resumed transfer may reuse generation 1 at the same endpoint.
  $generation & "-" & $cast[uint64](connectedAt)

proc copyRawPeerData(peer: PeerConn, client: TorrentClient = nil, totalPieces = 0): RawPeerData =
  ## Fast field-by-field copy of peer data under lock. No formatting, no allocation-heavy ops.
  result = RawPeerData(
    ip: peer.ip,
    inbound: (when compiles(peer.inbound): peer.inbound else: peer.source == srcIncoming),
    port: peer.port,
    generation: peer.connGeneration,
    connectedAt: peer.connectedAt,
    remotePeerId: peer.remotePeerId,
    advertisedClient: (if peer.extensions.clientName.len <= 256: peer.extensions.clientName else: ""),
    supportsExtended: peer.peerSupportsExtensions,
    supportsFast: peer.peerSupportsFastExt,
    outstanding: peer.pendingRequests,
    requestQueue: (when compiles(peer.extensions.reqqAdvertised):
                     (if peer.extensions.reqqAdvertised: peer.extensions.reqq else: 0)
                   else: 0),
    peerChoking: peer.peerChoking,
    amInterested: peer.amInterested,
    amChoking: peer.amChoking,
    peerInterested: peer.peerInterested,
    markedSeedAt: peer.markedSeedAt,
    peerUploadOnly: peer.peerUploadOnly,
    isSuperSeeder: peer.isSuperSeeder,
    pexHasUtp: peer.pexHasUtp,
    pexHasHolepunch: peer.pexHasHolepunch,
    mseEncrypted: peer.mseEncrypted,
    remoteListenPort: peer.remoteListenPort,
    priority: peer.priority,
    source: peer.livePeerSource,
    transport: peer.transport,
    supportsMetadata: peer.extensions.supportsExtension("ut_metadata"),
    supportsPex: peer.extensions.supportsExtension("ut_pex"),
    advertisesTex: peer.extensions.supportsExtension("lt_tex"),
    supportsDontHave: peer.extensions.supportsExtension("lt_donthave"),
    supportsHolepunch: peer.extensions.supportsExtension("ut_holepunch")
  )
  if totalPieces > 0 and not peer.isSuperSeeder:
    when compiles(peer.peerPieceCount(totalPieces)):
      result.piecesHeld = peer.peerPieceCount(totalPieces)
    else:
      result.piecesHeld = countBitsSet(peer.peerBitfield, min(totalPieces, peer.peerBitfield.len * 8))
  when compiles(client.trackerExchangePeerStats(peer).negotiated):
    if result.advertisesTex and client != nil:
      result.negotiatedTex = client.trackerExchangePeerStats(peer).negotiated

proc peerClientLabel(name: string): string =
  # A malformed label must never invalidate the JSON for the entire peer list.
  if name.len == 0 or name.len > 256 or name.validateUtf8 >= 0: return ""
  for ch in name.runes:
    case ch.int
    of 0..31, 127..159, 0x2028..0x202e, 0x2066..0x2069, 0xd800..0xdfff: return ""
    else:
      if ch.int > 0x10ffff: return ""
  name.strip()

proc buildPeerSnapshotFromRaw(raw: RawPeerData, totalPieces: int): PeerSnapshotEntry =
  ## Format the client name and flag strings.
  ## Called OUTSIDE the lock.
  let advertised = peerClientLabel(raw.advertisedClient)
  let inferred = peerClientLabel(parsePeerId(raw.remotePeerId).clientName)
  let clientName = if advertised.len > 0: advertised
                   elif inferred.len > 0: inferred
                   else: "Unknown"
  var flags = ""
  var tips: seq[string]
  if advertised.len == 0 and clientName.startsWith("Unknown"):
    tips.add("The peer did not report a client name.")
  elif advertised.len == 0:
    tips.add("Client identified by peer ID.")
  var downState, upState: char
  if raw.outstanding > 0:
    downState = 'Q'
    tips.add(if raw.outstanding == 1: "One outstanding block request."
             else: $raw.outstanding & " outstanding block requests.")
  elif not raw.peerChoking and raw.amInterested:
    downState = 'W'
    tips.add("Unchoked. No outstanding block requests.")
  elif raw.amInterested:
    downState = 'd'
    tips.add("Interested, but the peer is choking us.")
  elif not raw.peerChoking:
    tips.add("Unchoked. No current interest in this peer's pieces.")
  if not raw.amChoking and raw.peerInterested:
    upState = 'G'
    tips.add("Upload slot granted to this peer.")
  elif raw.peerInterested:
    upState = 'u'
    tips.add("Peer is interested and waiting for an upload slot.")
  if raw.markedSeedAt > 0.0 or raw.peerUploadOnly:
    flags.add("S"); tips.add("S - Seed")
  if raw.peerUploadOnly:
    flags.add("O"); tips.add("O - Upload-only (BEP 21)")
  if raw.isSuperSeeder:
    flags.add("s"); tips.add("s - Super seeder (BEP 16)")
  if raw.pexHasUtp or raw.transport == ptUtp:
    flags.add("T"); tips.add("T - uTP capable")
  if raw.pexHasHolepunch or raw.supportsHolepunch:
    flags.add("H")
    tips.add(if raw.supportsHolepunch: "H - Hole punching (ut_holepunch)"
             else: "H - Hole punching reported by peer exchange")
  if raw.supportsPex:
    flags.add("P"); tips.add("PEX - Peer exchange (ut_pex)")
  if raw.advertisesTex:
    flags.add("X")
    tips.add(if raw.negotiatedTex: "X - Tracker exchange negotiated (lt_tex)"
             else: "X - Peer advertises tracker exchange (lt_tex)")
  if raw.transport == ptWebRtc:
    tips.add("WebTorrent peer. The WebRTC data channel is encrypted with DTLS.")
  elif raw.source == srcHolepunch:
    tips.add("Connected through a hole punch. The relay introduced this peer and the data flows directly.")
  elif raw.source == srcIncoming:
    if raw.transport == ptUtp:
      tips.add("Incoming uTP. No matching relay introduction has been observed for this connection.")
    else:
      tips.add("Incoming TCP. BitTorrent hole punching uses uTP.")
  if raw.mseEncrypted:
    flags.add("E"); tips.add("E - Encrypted")
  if raw.supportsExtended: tips.add("Extension protocol (BEP 10)")
  if raw.supportsFast: tips.add("Fast extension (BEP 6)")
  if raw.supportsMetadata:
    tips.add("Metadata exchange (ut_metadata)")
  if raw.supportsDontHave:
    tips.add("Piece withdrawal (lt_donthave)")
  if raw.requestQueue > 0:
    tips.add("Request queue limit " & $raw.requestQueue)
  if raw.remoteListenPort > 0:
    tips.add("Listen port " & $raw.remoteListenPort)
  if raw.priority > 0: tips.add("BEP 40 priority " & $raw.priority)

  var peerProgress = 0.0
  if raw.isSuperSeeder:
    peerProgress = 1.0
  elif totalPieces > 0:
    peerProgress = raw.piecesHeld.float / totalPieces.float

  let sourceStr = case raw.source
    of srcTracker: "Tracker"
    of srcDht: "DHT"
    of srcPex: "PEX"
    of srcLsd: "LSD"
    of srcIncoming: "Incoming"
    of srcHolepunch: "Holepunch"
    else:
      when declared(srcManual) and declared(srcMagnet):
        if raw.source == srcManual: "Manual"
        elif raw.source == srcMagnet: "Magnet"
        else: ""
      else: ""
  PeerSnapshotEntry(
    connectionID: connectionToken(raw.generation, raw.connectedAt),
    address: formatPeerAddr(raw.ip, raw.port),
    inbound: raw.inbound or raw.source == srcIncoming,
    clientName: clientName,
    traffic: raw.traffic,
    progress: peerProgress,
    flags: flags,
    downState: downState, upState: upState,
    flagsTooltip: if tips.len > 0: tips.join("\n") else: "No advertised capabilities",
    source: sourceStr,
    transport: peerTransportLabel(raw.transport)
  )

proc buildPeerSnapshotEntry(peer: PeerConn, totalPieces: int): PeerSnapshotEntry =
  buildPeerSnapshotFromRaw(copyRawPeerData(peer, totalPieces = totalPieces), totalPieces)

proc formatPeerSnapshot(raw: openArray[RawPeerData], totalPieces: int): seq[PeerSnapshotEntry] =
  result = newSeq[PeerSnapshotEntry](raw.len)
  for i, peer in raw:
    result[i] = buildPeerSnapshotFromRaw(peer, totalPieces)

# ============================================================
# Event loop: drain client events (CPS task, runs on event loop thread)
# ============================================================

proc snapshotTrackers(client: TorrentClient, stopped: bool): seq[RawTrackerData] =
  # Keep metainfo order and include extra URLs discovered by the client.
  var seen = initHashSet[string]()
  var rows: seq[RawTrackerData]
  proc appendTracker(url: string) =
    if url.len == 0 or seen.containsOrIncl(url): return
    let tr = client.trackerRuntime.getOrDefault(url)
    let reported = tr.lastScrape > 0 or tr.lastAnnounce > 0
    rows.add(RawTrackerData(url: url, status: client.trackerStatus(url, tr.status, stopped),
      seeders: if reported: tr.seeders else: -1,
      leechers: if reported: tr.leechers else: -1,
      completed: if tr.lastScrape > 0: tr.completed else: -1,
      lastAnnounce: tr.lastAnnounce,
      nextAnnounce: if tr.status == "updating": 0.0 else: tr.nextAnnounce,
      lastScrape: tr.lastScrape, nextScrape: tr.nextScrape, errorText: trackerProblem(tr)))
    when compiles(tr.externalIp) and compiles(client.config.disableTrackerIpHints):
      if not stopped and not client.config.disableTrackerIpHints:
        rows[^1].observedIp = tr.externalIp
    when declared(trackerSource):
      rows[^1].source = client.trackerSource(url)
      if rows[^1].source == "Peer Exchange":
        rows[^1].contributor = client.trackerContributor(url)
        rows[^1].exchangeVerified = client.trackerExchangeVerified(url)
  withSpinLock(client.trackerLock):
    for tier in client.trackerTiers():
      for url in tier: appendTracker(url)
    when declared(exchangedTrackers):
      for url in client.exchangedTrackers: appendTracker(url)
    else:
      for url in client.trackerRuntime.keys: appendTracker(url)
  move rows

proc storeMagnet(hash, raw, layers: string, hints: MagnetSourceHints): CpsVoidFuture {.cps.} =
  let cached = await spawnBlocking(proc(): bool {.gcsafe.} =
    cacheMagnetInfo(sessionDir.expandTilde, hash, raw, layers, hints)
  )
  if not cached: logBridge "[CACHE] Could not store magnet metadata"

proc metadataProgress(exchange: MetadataExchange): tuple[pieces, received: int] =
  if exchange == nil: return
  result.pieces = exchange.numPieces
  when compiles(exchange.receivedCount):
    result.received = exchange.receivedCount
  else:
    for have in exchange.received:
      if have: inc result.received

when not declared(activePeersLocked):
  iterator activePeersLocked(client: TorrentClient): PeerConn =
    for peer in client.activePeers: yield peer

include ./activity_bridge

proc pauseSnapshot(torrentId: int, client: TorrentClient): UiEvent

proc magnetProgress(client: TorrentClient): tuple[pieces, received: int] =
  when compiles(client.metadataProgress()): client.metadataProgress()
  else: metadataProgress(client.metadataExchange)

proc peerSampleTime(): float {.inline.} =
  getMonoTime().ticks.float / 1e9

type PeerRead = object
  seed: SeedInsights
  at, down, up: float
  tcp, utp, webTorrent, holepunched: int
  rows: seq[RawPeerData]

proc readPeerCounters(rates: var PeerRates, client: TorrentClient, totalPieces: int,
                      details, refresh: bool, metrics: var ActivityMetrics,
                      now: float, interimSession = 0'i64): PeerRead =
  # Called under client.mtx. The sidebar, transport counts and visible rows
  # must describe the same set of active connections at the same instant.
  # An immediate tab read reuses the most recent rate for each live socket.
  # Opening a tab must not reset its baseline or consume a payload sample.
  result.at = now
  if refresh:
    rates.beginSample(now)
    result.seed = captureSeedInsights(client)
  let observedAt = if refresh: epochTime() else: 0.0
  let session = if interimSession > 0: interimSession else: metrics.archive.archiveSession
  for peer in client.activePeersLocked:
    if peer.amInterested:
      inc metrics.interested
      if peer.peerChoking: inc metrics.choked
    if peer.transport == ptUtp:
      inc result.utp
      if peer.livePeerSource == srcHolepunch: inc result.holepunched
    elif peer.transport == ptWebRtc:
      inc result.webTorrent
    else:
      inc result.tcp
    var traffic: PeerTraffic
    if refresh:
      if peer.inbound: gListenerEvidence.observe(peer, observedAt)
      let restored = when compiles(peer.reconnectedAt): peer.reconnectedAt > 0 else: false
      let reading = rates.samplePeerInterval(peer.connGeneration, peer.bytesDownloaded,
        peer.bytesUploaded, restored, session, interimSession > 0)
      traffic = reading.traffic
      if metrics.archive != nil:
        metrics.archive.observe(peer.transport, peer.livePeerSource, traffic, reading.active)
      if traffic.sending: inc result.seed.active
    else:
      traffic = rates.currentPeer(peer.connGeneration)
    result.down += traffic.down
    result.up += traffic.up
    if details:
      result.rows.add(copyRawPeerData(peer, client, totalPieces))
      result.rows[^1].traffic = traffic
  if refresh: rates.finishSample(result.tcp + result.utp + result.webTorrent, client.webSeedBytes)
  result.down += rates.webRate

proc setPeerRead(update: var UiEvent, read: PeerRead, totalPieces: int) =
  # Keep expensive formatting out of the lock.
  update.peerSnapshotTime = read.at
  update.seed = read.seed
  update.liveDown = read.down
  update.liveUp = read.up
  update.intParam2 = read.tcp + read.utp + read.webTorrent
  update.protocol.tcpPeers = read.tcp
  update.protocol.webTorrentPeers = read.webTorrent
  update.protocol.utpPeers = read.utp
  update.protocol.holepunchActive = read.holepunched
  update.peerSnapshot = formatPeerSnapshot(read.rows, totalPieces)

proc readVisiblePeers(id: int, client: TorrentClient): CpsVoidFuture {.cps.} =
  if gSelectedTorrentIdAtomic.load(moAcquire) != id or
      gVisibleDetails.load(moAcquire) != dmPeers: return
  var read: PeerRead
  var totalPieces = 0
  var metrics: ActivityMetrics
  await lock(client.mtx)
  try:
    if gClients.getOrDefault(id) == client and
        gSelectedTorrentIdAtomic.load(moAcquire) == id and
        gVisibleDetails.load(moAcquire) == dmPeers:
      if client.hasVerifiedLayout: totalPieces = client.pieceMgr.totalPieces
      read = readPeerCounters(gClientRates.mgetOrPut(id, PeerRates()), client, totalPieces,
                              true, false, metrics, peerSampleTime())
  finally:
    unlock(client.mtx)
  if read.at > 0:
    var update = UiEvent(kind: uiPeers, torrentId: id)
    update.setPeerRead(read, totalPieces)
    pushEvent(move update)

proc readVisiblePieces(id: int, client: TorrentClient): CpsVoidFuture {.cps.} =
  # Opening Pieces need not wait for the next progress heartbeat. Only
  # answer if both the selected tab and the owning client are still live.
  if gSelectedTorrentIdAtomic.load(moAcquire) != id or
      gVisibleDetails.load(moAcquire) != dmPieceMap: return
  await lock(client.mtx)
  var states = ""
  var snapshot: RequestSnapshot
  var capturedAt = 0'i64
  try:
    if gClients.getOrDefault(id) == client and client.hasVerifiedLayout and
        gSelectedTorrentIdAtomic.load(moAcquire) == id and
        gVisibleDetails.load(moAcquire) == dmPieceMap:
      capturedAt = getMonoTime().ticks
      states = gClientMaps.mgetOrPut(id, PieceMapCache()).sampleMap(
        client.pieceMgr, gClients.len, true)
      snapshot = captureRequests(client, states)
  finally:
    unlock(client.mtx)
  if states.len > 0 and gClients.getOrDefault(id) == client and
      gSelectedTorrentIdAtomic.load(moAcquire) == id and
      gVisibleDetails.load(moAcquire) == dmPieceMap:
    let records = encodeRequests(snapshot)
    pushEvent(UiEvent(kind: uiPieceMap, torrentId: id, pieceMapData: move states,
                      mapCapturedAt: capturedAt,
                      availability: move snapshot.availability, requests: records))

proc releaseStoppedClient(torrentId: int, client: TorrentClient) =
  # A resumed transfer may already own the same library ID.
  if client.state != csStopped or gClients.getOrDefault(torrentId) != client: return
  gClients.del(torrentId)
  gClientRates.del(torrentId)
  gClientMaps.del(torrentId)
  gClientRuns.del(torrentId)
  gPeerBudget.releaseTransfer(client)

proc duplicateEvent(id, owner: int, key: string, layout: UiEvent, stopping = false): UiEvent =
  # The owner may be removed before the main thread sees this result.
  # Keep the authenticated identities, never a second file list or URLs.
  UiEvent(kind: uiDuplicate, torrentId: id, intParam: owner, text3: key,
    hashV1: layout.hashV1, hashV2: layout.hashV2, boolParam: stopping,
    protocol: ProtocolSnapshot(isPrivate: layout.protocol.isPrivate))

proc drainClientEvents(torrentId: int, client: TorrentClient, unresolved = false): CpsVoidFuture {.cps.} =
  ## CPS task to drain events from a TorrentClient and push to UI event queue.
  ##
  ## KEY DESIGN: The lock critical section copies ONLY raw scalar/seq data.
  ## All expensive formatting (parsePeerId, formatTimestamp,
  ## flag building, string concatenation) happens OUTSIDE the lock. This
  ## minimizes lock hold time so eventLoop/unchokeLoop/connectLoop aren't
  ## starved of the mutex while we build GUI snapshots.
  logBridge "[DRAIN] Started draining events for torrent " & $torrentId
  var sentFileInfo = client.pieceMgr != nil and not unresolved
  var awaitingMetadata = unresolved or client.metadataExchange != nil
  var publishedSource = false
  var autoPausing = false
  var stripCache = PieceStripCache()
  var nextWarmMap = 0'i64
  var fileCache = FileProgressCache()
  var checks = RecentChecks()
  var trackerHistory: Table[string, string]
  var allocation: CpsVoidFuture
  var nextAllocation = 0.0
  var previousWanted = -1'i64
  var previousSelection = 0'u64
  # A startup failure can enqueue both cekError and cekStopped before
  # this task first runs. Consume the terminal event in mailbox order.
  while true:
    let evt = await client.events.recv()
    if gClients.getOrDefault(torrentId) != client:
      break
    if evt.kind == cekError or evt.kind == cekInfo:
      logBridge "[DRAIN] Event: " & $evt.kind & " for torrent " & $torrentId
    # A small magnet may finish before the first progress tick. Save the
    # verified file list before publishing its final paused snapshot.
    if (awaitingMetadata or (client.exactSourceResolved and not publishedSource)) and
        evt.kind in {cekStarted, cekProgress, cekStopped} and
        client.metadataExchange == nil and client.pieceMgr != nil and client.rawInfoDict.len > 0:
      awaitingMetadata = false
      publishedSource = true
      gRuntime.indexExclusions.excludeMetadata(client.metainfo.info)
      var identity = UiEvent()
      identity.setLayout(client.metainfo.info)
      let key = client.metainfo.info.magnetCacheKey
      let owner = claimLayout(key, identity.hashV1, identity.hashV2, torrentId)
      if owner != torrentId:
        if evt.kind != cekStopped: client.stop()
        pushEvent(duplicateEvent(torrentId, owner, key, identity, stopping = evt.kind != cekStopped))
        if evt.kind == cekStopped:
          # Stopping an already stopped magnet cannot send another event.
          releaseStoppedClient(torrentId, client)
          break
        continue
      let layers = when declared(MagnetLink): client.metainfo.rawPieceLayers else: ""
      if client.exactSourceResolved:
        # Send once outside coalesced progress updates. The baseline must
        # survive manual edits, tab switches and a fast seeding transition.
        pushEvent(UiEvent(kind: uiMagnetTrackers, torrentId: torrentId,
          text3: key, trackerTiers: client.originalTrackerTiers()))
      let write = storeMagnet(key, client.rawInfoDict, layers, client.metainfo.magnetHints)
      gMagnetWrites[torrentId] = write
      await write
      if gMagnetWrites.getOrDefault(torrentId) == write: gMagnetWrites.del(torrentId)
      if gClients.getOrDefault(torrentId) != client: break
    case evt.kind
    of cekStarted:
      pushEvent(UiEvent(kind: uiTorrentStarted, torrentId: torrentId))
    of cekPieceStateChanged:
      if evt.changedPieceState == psOptimistic:
        checks.rememberCheck(evt.changedPieceIndex)
    of cekPieceVerified:
      # The periodic progress sample includes authoritative counters and the
      # visible map. Avoid waking Swift and encoding the library per piece.
      discard
    of cekProgress:
      # Use the engine timestamp even if the transfer lock or this consumer
      # is delayed. Peer snapshots keep their own freshness clock.
      let sampledAt = when compiles(evt.progressSampledAt.ticks):
          evt.progressSampledAt.ticks.float / 1e9
        else: peerSampleTime()
      let interim = when compiles(evt.progressDueAt.ticks): evt.progressDueAt.ticks == 0
                    else: false
      gPeerBudget.refreshPeerLimits()
      # ---- Raw data containers (populated under lock) ----
      # Explicitly reset sequences for older CPS transforms that reuse
      # uninitialized environment fields across loop iterations.
      var transfer = TransferSample()
      var metrics = ActivityMetrics()
      var snapshot = RequestSnapshot()
      var progress = 0.0
      var verifiedCount = 0
      var fileRevision = 0'u64
      var wanted = 0.0
      var remaining = 0.0
      var wantedFraction = 0.0
      var dhtNodes: int
      var totalPieces = 0
      var totalSize = 0.0
      var peerRead = PeerRead()
      var metadata = (pieces: 0, received: 0)
      var pmData = ""
      var stripData = ""
      var checkData = ""
      var fInfoSnap: seq[tuple[path: string, length: int64]] = @[]
      var fPrioSnap: seq[string] = @[]
      var rawTrackers: seq[RawTrackerData] = @[]  # Raw tracker fields (timestamps formatted outside lock)
      var snapName = ""
      var snapDhtEnabled = false
      var snapLsdAnnounces = 0
      var snapLsdPeers = 0
      var snapLsdLastError = ""
      var snapWebSeedBytes: int64 = 0
      var snapWebSeedFailures = 0
      var snapWebSeedActiveUrl = ""
      var snapHolepunchAttempts = 0
      var snapHolepunchSuccesses = 0
      var snapHolepunchLastError = ""
      var dhtProbes, dhtConnects, dhtDeclines, dhtIntroduced: int
      var snapIsPrivate = false
      var snapEnablePex = false
      var snapEnableLsd = false
      var snapEnableUtp = false
      var snapEnableWebTorrent = false
      var snapEnableWebSeed = false
      var snapEnableTrackerScrape = false
      var snapEnableHolepunch = false
      var snapEncryptionMode = emPreferEncrypted
      var snapClientStopped = false

      # Read DHT node count outside client.mtx — dhtNodeCount() has its own lock
      dhtNodes = client.dhtNodeCount

      snapName = client.metainfo.info.name
      snapDhtEnabled = client.config.enableDht and client.dhtEnabled
      snapIsPrivate = client.isPrivate
      snapEnablePex = client.config.enablePex
      snapEnableLsd = client.config.enableLsd
      snapEnableUtp = client.config.enableUtp
      snapEnableWebTorrent = client.webTorrentEnabled()
      snapEnableWebSeed = client.config.enableWebSeed
      snapEnableTrackerScrape = client.config.enableTrackerScrape
      snapEnableHolepunch = client.config.enableHolepunch
      snapEncryptionMode = client.config.encryptionMode
      snapLsdAnnounces = client.lsdAnnounceCount
      snapLsdPeers = client.lsdPeersDiscovered
      snapLsdLastError = client.lsdLastError
      snapWebSeedBytes = client.webSeedBytes
      snapWebSeedFailures = client.webSeedFailures
      snapWebSeedActiveUrl = client.webSeedActiveUrl
      snapClientStopped = client.state == csStopped

      # ============================================================
      # LOCK: peer data + piece states (mutated by handlePeerEvent)
      # Other transfers keep only bounded piece snapshots and transport totals.
      # ============================================================
      await lock(client.mtx)
      if gClients.getOrDefault(torrentId) != client:
        unlock(client.mtx)
        break
      # Selection can change while waiting for the client. Sample the tab
      # and map timestamp here, after the last suspension before capture.
      let visible = if gSelectedTorrentIdAtomic.load(moAcquire) == torrentId:
                      gVisibleDetails.load(moAcquire)
                    else: 0'u32
      let capturedAt = getMonoTime().ticks
      try:
        # Keep counters, progress, transport totals and the visible map
        # on one sample, including after a recheck or a priority change.
        metrics = captureMetrics(client, sampledAt, interim)
        snapHolepunchAttempts = client.hp.attempts
        snapHolepunchSuccesses = client.hp.successes
        snapHolepunchLastError = client.hp.lastError
        when declared(HolepunchExchange):
          dhtProbes = client.hp.exchange.probes
          dhtConnects = client.hp.exchange.probeConnects
          dhtDeclines = client.hp.exchange.probeDeclines
          dhtIntroduced = client.hp.exchange.probeSuccesses
        if client.hasVerifiedLayout:
          transfer = sampleTransfer(client)
          # A later heartbeat can replace this event in the UI mailbox.
          # Include the cached strip even if its revision is unchanged.
          stripData = stripCache.sampleStrip(client.pieceMgr)
          checkData = checks.recentVerified(client.pieceMgr)
          verifiedCount = client.pieceMgr.verifiedCount
          fileRevision = client.pieceMgr.fileRevision
          progress = client.pieceMgr.verifiedProgress
          totalPieces = client.pieceMgr.totalPieces
          totalSize = client.metainfo.info.totalLength.float
          wanted = client.wantedBytes.float
          remaining = client.wantedBytesRemaining.float
          wantedFraction = client.wantedProgress
          if client.storageMgr != nil and remaining > 0 and
              (allocation == nil or allocation.finished) and
              (epochTime() >= nextAllocation or previousWanted != client.wantedBytes or
               previousSelection != client.allocationRevision):
            previousWanted = client.wantedBytes
            previousSelection = client.allocationRevision
            nextAllocation = epochTime() + (if client.metainfo.info.files.len > 10_000: 300.0 else: 60.0)
            allocation = refreshAllocation(torrentId, client)
        else:
          metadata = magnetProgress(client)
        peerRead = readPeerCounters(gClientRates.mgetOrPut(torrentId, PeerRates()), client,
          totalPieces, visible == dmPeers, true, metrics, peerSampleTime(),
          (if interim: archiveSession(sampledAt) else: 0'i64))
        if totalPieces > 0 and not stripData.isExactStrip(totalPieces):
          pmData = gClientMaps.mgetOrPut(torrentId, PieceMapCache()).sampleMap(
            client.pieceMgr, gClients.len, visible == dmPieceMap)
        if visible == dmPieceMap and totalPieces > 0:
          if stripData.isExactStrip(totalPieces): pmData = stripData
          snapshot = captureRequests(client, pmData)
        else:
          # Send the first frame with the selection patch when possible.
          # Never scan the peer/request lists or unbounded maps off-tab.
          if totalPieces > 0 and capturedAt >= nextWarmMap and not libraryCovered:
            snapshot.availability = snapshotAvailability(client, totalPieces,
              mapBudgetPerTransfer(gClients.len))
            nextWarmMap = capturedAt + 1_000_000_000'i64
          if visible == dmFiles and totalPieces > 0 and client.metainfo.info.files.len > 1:
            fileCache.captureFiles(client.pieceMgr)
      finally:
        unlock(client.mtx)

      # A magnet's first verified sample carries its files and BEP 53 priorities.
      if not sentFileInfo and totalPieces > 0:
        for i, f in client.metainfo.info.files:
          fInfoSnap.add((path: f.path, length: f.length))
          fPrioSnap.add(effectiveFilePriority(client, i))

      # Tracker snapshot under dedicated trackerLock (independent of main mtx)
      # Only for selected torrent — non-selected torrents don't need tracker detail
      if visible == dmTrackers:
        rawTrackers = snapshotTrackers(client, snapClientStopped)

      # ============================================================
      # OUTSIDE LOCK: expensive formatting (parsePeerId,
      # formatTimestamp, flag building, string concatenation)
      # Only for selected torrent — non-selected torrents send empty seqs.
      # ============================================================

      # Format tracker snapshots (formatTimestamp x4 per tracker)
      var trackerSnap: seq[TrackerState] = @[]
      if rawTrackers.len > 0:
        trackerSnap = newSeq[TrackerState](rawTrackers.len)
        var rti = 0
        while rti < rawTrackers.len:
          let rt = rawTrackers[rti]
          trackerSnap[rti] = TrackerState(
            url: rt.url,
            source: rt.source,
            status: rt.status,
            seeders: rt.seeders,
            leechers: rt.leechers,
            completed: rt.completed,
            lastAnnounce: formatTimestamp(rt.lastAnnounce),
            nextAnnounce: formatTimestamp(rt.nextAnnounce),
            lastScrape: formatTimestamp(rt.lastScrape),
            nextScrape: formatTimestamp(rt.nextScrape),
            errorText: rt.errorText
          )
          rti += 1

      var fileProgress: seq[float] = @[]
      if visible == dmFiles and totalPieces > 0:
        if client.metainfo.info.files.len == 1:
          fileProgress = @[progress]
        else:
          fileProgress = fileCache.fileFractions(client.metainfo.info)
      else:
        reset(fileCache)
      if fInfoSnap.len > 0:
        sentFileInfo = true
      var update: UiEvent
      update = UiEvent(kind: uiProgress, torrentId: torrentId,
                        intParam: verifiedCount,
                        wantedProgress: wantedFraction, wantedBytes: wanted,
                        wantedRemaining: remaining,
                        intParam3: verifiedCount,
                        floatParam: evt.payloadDownloadRate, floatParam2: evt.payloadUploadRate,
                        transfer: transfer,
                        floatParam5: progress, floatParam6: totalSize,
                        dhtNodeCount: dhtNodes, totalPieces: totalPieces,
                        pieceLength: client.metainfo.info.pieceLength,
                        text2: snapName,
                        snapshotMask: visible,
                        pieceMapData: move pmData,
                        pieceStrip: move stripData, recentChecks: move checkData,
                        fileInfo: move fInfoSnap,
                        fileRevision: fileRevision, fileProgress: move fileProgress,
                        filePriorities: move fPrioSnap,
                        trackerSnapshot: move trackerSnap,
                        protocol: ProtocolSnapshot(
                          isPrivate: snapIsPrivate,
                          dhtEnabled: snapDhtEnabled,
                          pexEnabled: snapEnablePex and not snapIsPrivate,
                          lsdEnabled: snapEnableLsd and not snapIsPrivate,
                          utpEnabled: snapEnableUtp,
                          webTorrentEnabled: snapEnableWebTorrent,
                          webSeedEnabled: snapEnableWebSeed,
                          scrapeEnabled: snapEnableTrackerScrape,
                          holepunchEnabled: snapEnableUtp and snapEnableHolepunch and not snapIsPrivate,
                          encryptionMode: encryptionModeLabel(snapEncryptionMode),
                          metadataPieces: metadata.pieces,
                          metadataReceived: metadata.received,
                          lsdAnnounces: snapLsdAnnounces,
                          lsdPeers: snapLsdPeers,
                          lsdLastError: snapLsdLastError,
                          webSeedBytes: snapWebSeedBytes,
                          webSeedFailures: snapWebSeedFailures,
                          webSeedActiveUrl: snapWebSeedActiveUrl,
                          holepunchAttempts: snapHolepunchAttempts,
                          holepunchSuccesses: snapHolepunchSuccesses,
                          dhtProbes: dhtProbes, dhtConnects: dhtConnects,
                          dhtDeclines: dhtDeclines, dhtIntroduced: dhtIntroduced,
                          holepunchLastError: snapHolepunchLastError))
      update.setPeerRead(peerRead, totalPieces)
      update.metrics = metrics
      if visible == dmTrackers:
        update.trackerExchangeReport = liveExchangeReport(torrentId, client, rawTrackers)
      update.requests = encodeRequests(snapshot)
      update.availability = move snapshot.availability
      if totalPieces > 0:
        update.mapCapturedAt = capturedAt
        update.mapWarmBudget = mapBudgetPerTransfer(gClients.len)
      update.trackerChanges = captureTrackers(client, trackerHistory)
      if update.fileInfo.len > 0: update.setLayout(client.metainfo.info)
      update.sampledAt = sampledAt
      when compiles(evt.progressDueAt.ticks):
        update.sampleDue = evt.progressDueAt.ticks.float / 1e9
        update.interimProgress = interim
      update.queuedAt = peerSampleTime()
      pushEvent(move update)
    of cekPeerConnected, cekPeerDisconnected:
      # The next progress sample includes both the total and TCP/uTP split.
      # Applying these deltas too would double count a queued connection.
      discard
    of cekCompleted:
      # Completion can precede the next periodic snapshot.
      var completed = UiEvent(kind: uiCompleted, torrentId: torrentId)
      await lock(client.mtx)
      try:
        completed.transfer = sampleTransfer(client)
        if client.hasVerifiedLayout:
          completed.pieceStrip = stripCache.sampleStrip(client.pieceMgr)
          completed.recentChecks = checks.recentVerified(client.pieceMgr)
          let selected = gSelectedTorrentIdAtomic.load(moAcquire) == torrentId and
                         gVisibleDetails.load(moAcquire) == dmPieceMap
          if completed.pieceStrip.isExactStrip(client.pieceMgr.totalPieces):
            if selected: completed.pieceMapData = completed.pieceStrip
          else:
            completed.pieceMapData = gClientMaps.mgetOrPut(torrentId, PieceMapCache()).sampleMap(
              client.pieceMgr, gClients.len, selected)
      finally:
        unlock(client.mtx)
      if gClients.getOrDefault(torrentId) != client: break
      pushEvent(move completed)
    of cekError:
      when compiles(evt.retrying):
        if evt.retrying:
          pushEvent(UiEvent(kind: uiInfo, torrentId: torrentId, text: evt.errMsg))
          continue
      pushEvent(UiEvent(kind: uiError, torrentId: torrentId,
                        text: evt.errMsg))
    of cekInfo:
      # The log above retains DHT round and token diagnostics. Repeated
      # background lookups must not overwrite notices about user actions.
      discard
    of cekStopped:
      releaseStoppedClient(torrentId, client)
      if autoPausing:
        pushEvent(pauseSnapshot(torrentId, client))
      else:
        var stopped = pauseSnapshot(torrentId, client)
        stopped.kind = uiStopped
        pushEvent(move stopped)
      break
    of cekTrackerResponse:
      pushEvent(UiEvent(kind: uiTrackerResponse, torrentId: torrentId,
                        intParam: evt.seeders, intParam2: evt.leechers))
    else: discard  # Metadata-only previews use a separate event consumer.
    if gWorkerPauseAfterDownload and not autoPausing and client.finishedDownload(evt.kind):
      autoPausing = true
      client.stop()
      pushEvent(UiEvent(kind: uiAutoPausing, torrentId: torrentId))

# ============================================================
# Event loop: build config from current settings
# ============================================================

proc tryTcpListen(port: uint16): TcpListener =
  ## Try dual-stack IPv6, then IPv4 on specified port, then any port.
  try: return tcpListen("::", port.int, domain = AF_INET6, dualStack = true)
  except CatchableError: discard
  try: return tcpListen("0.0.0.0", port.int)
  except CatchableError: discard
  try: return tcpListen("0.0.0.0", 0)
  except CatchableError:
    logBridge "[SHARED] Failed to create TCP listener"
    return nil

proc tryUtpManager(port: int): UtpManager =
  ## Try IPv6 uTP manager, then IPv4, then any port.
  try:
    result = newUtpManager(port, AF_INET6)
    result.start(); return
  except CatchableError: discard
  try:
    result = newUtpManager(port)
    result.start(); return
  except CatchableError: discard
  try:
    result = newUtpManager(0)
    result.start(); return
  except CatchableError:
    logBridge "[SHARED] Failed to create uTP manager"
    return nil

proc openSharedTcp(port: uint16): TcpListener =
  # Never fall back to wildcard after a failed interface-specific bind.
  when declared(NetworkRoute):
    if gWorkerNetwork != nil and gWorkerNetwork.route.isBound:
      return gWorkerNetwork.route.openRouteListener(port.int)
  when defined(torrentLsdFixture):
    result = tcpListen("127.0.0.1", 0)
  else:
    result = tryTcpListen(port)
  if result == nil: raise newException(IOError, "Could not open the TCP peer listener.")

proc ensureSharedResources(options: NetworkOptions) =
  ## Resolve a selected route once, before opening any shared transport.
  ## A missing adapter must never fall back to wildcard listeners.
  if gWorkerNetwork != nil and gWorkerNetwork.profile.error.len != 0: return
  when not compiles(default(ClientConfig).disableIncomingPeers):
    if not options.incomingPeersEnabled:
      raise newException(ValueError, "Disabling incoming connections requires an updated BitTorrent engine.")
  when declared(NetworkRoute):
    if gWorkerNetwork != nil and gWorkerNetwork.route.isProxied: return
  if options.incomingPeersEnabled and gSharedListener == nil:
    gSharedListener = openSharedTcp(options.listenPort)
  if options.utp and gSharedUtpMgr == nil:
    let utpPort = if gSharedListener != nil: gSharedListener.localPort() else: options.listenPort.int
    when declared(NetworkRoute):
      if gWorkerNetwork != nil and gWorkerNetwork.route.isBound:
        gSharedUtpMgr = newUtpManager(utpPort, route = gWorkerNetwork.route)
        gSharedUtpMgr.start()
        return
    gSharedUtpMgr = tryUtpManager(utpPort)

proc parseEncryptionMode(modeStr: string): EncryptionMode =
  case modeStr.toLowerAscii
  of "prefer_plaintext":
    emPreferPlaintext
  of "require_encrypted":
    emRequireEncrypted
  of "force_rc4":
    emForceRc4
  else:
    emPreferEncrypted

proc encryptionModeLabel(mode: EncryptionMode): string =
  case mode
  of emPreferPlaintext: "prefer_plaintext"
  of emRequireEncrypted: "require_encrypted"
  of emForceRc4: "force_rc4"
  of emPreferEncrypted: "prefer_encrypted"

proc bandwidthUnitMultiplier(unit: string): int =
  ## Convert a unit string to bytes/sec multiplier.
  case unit
  of "GiB": 1024 * 1024 * 1024
  of "MiB": 1024 * 1024
  else: 1024  # KiB default

proc parseBandwidth(value, unit: string): int =
  ## Parse a bandwidth value string with unit to bytes/sec. Returns 0 for unlimited.
  try:
    let n = parseFloat(value)
    let bytes = n * bandwidthUnitMultiplier(unit).float
    if bytes >= 1 and bytes < high(int).float: int(bytes) else: 0
  except ValueError:
    0

proc validInt(text: string, low, high: int): bool =
  try:
    let number = parseInt(text)
    number >= low and number <= high
  except ValueError:
    false

proc folderSyntaxProblem(path: string): string =
  if path.len == 0 or '\0' in path or not path.expandTilde.isAbsolute:
    return "Choose an absolute download path or a path starting with ~/"
  when defined(macosx):
    if path.expandTilde.normalizedPath == "/Volumes":
      return "Choose a mounted drive inside /Volumes."

proc folderProblem(path: string): string =
  let syntax = folderSyntaxProblem(path)
  if syntax.len > 0: return syntax
  let root = path.expandTilde.normalizedPath
  if root.startsWith("/Volumes/"):
    let volume = "/Volumes/" & root[9..^1].split('/')[0]
    if not dirExists(volume):
      return "Reconnect the drive at " & volume & " and retry."
  if fileExists(root): return "Choose a folder instead of an existing file."
  ""

proc validateSettings(originalFolder = ""): string =
  when not compiles(default(ClientConfig).disableIncomingPeers):
    if not gRuntime.incomingPeersEnabled:
      return "Disabling incoming connections requires an updated BitTorrent engine."
  # Saving a live network change must work with a disconnected default
  # drive. Each transfer checks its mount independently before opening it.
  if gDownloadDir != originalFolder or not gDownloadDir.expandTilde.isAbsolute:
    let problem = folderProblem(gDownloadDir)
    if problem.len > 0: return problem
  if not validInt(gRuntime.protocols.shareTargetDefault.strip, 2, 10000):
    return "Enter a share mode target from 2 to 10,000 in BitTorrent settings."
  if not validInt(gListenPort, 1, 65535):
    return "Enter a listening port between 1 and 65535."
  if not validInt(gMaxPeers, 1, high(int32).int):
    return "Enter a positive number of peers."
  if not validInt(gRuntime.maxConcurrent, 0, MaxQueueSize):
    return "Enter an active download limit from 0 to 100,000. Use 0 for unlimited."
  try:
    gRuntime.schedules = parseSchedules(gRuntime.scheduleRules)
  except CatchableError as err:
    return "Check bandwidth schedules. " & err.msg
  if not validInt(gBandwidthPercent, 1, 100):
    return "Use a bandwidth percentage between 1 and 100."
  for (value, unit) in [(gDownloadBandwidth, gDownloadBandwidthUnit),
                         (gUploadBandwidth, gUploadBandwidthUnit)]:
    try:
      let amount = parseFloat(value)
      let bytes = amount * bandwidthUnitMultiplier(unit).float
      if bytes >= 0.0 and bytes < high(int).float and (bytes == 0 or bytes >= 1):
        continue
    except ValueError:
      discard
    return "Enter a nonnegative transfer rate. Use 0 for unlimited."
  ""

proc configSnapshot(): ClientConfig =
  ## Only the main thread reads settings. Commands carry immutable snapshots.
  result = ClientConfig(
    downloadDir: gDownloadDir.expandTilde,
    listenPort: (if validInt(gListenPort, 1, 65535): parseInt(gListenPort).uint16 else: 6881'u16),
    maxPeers: (try: parseInt(gMaxPeers) except ValueError: parseInt(LegacyLibraryDefaults.peers)),
    downloadBandwidth: parseBandwidth(gDownloadBandwidth, gDownloadBandwidthUnit),
    uploadBandwidth: parseBandwidth(gUploadBandwidth, gUploadBandwidthUnit),
    bandwidthPercent: (try: parseInt(gBandwidthPercent) except ValueError: parseInt(LegacyLibraryDefaults.percent)),
    enableDht: gDhtEnabled,
    enablePex: gPexEnabled,
    enableLsd: gLsdEnabled,
    enableUtp: gUtpEnabled,
    enableWebSeed: gWebSeedEnabled,
    enableTrackerScrape: gTrackerScrapeEnabled,
    enableHolepunch: gHolepunchEnabled and gUtpEnabled,
    encryptionMode: parseEncryptionMode(gEncryptionMode),
    maxRacersPerBlock: 3,
    raceSlowPeerSec: 5.0,
    # Older engines count pending consensus toward completion. Only enable
    # sampling when the engine tracks uncommitted bytes separately.
    enableOptimisticVerification: declared(optimisticBytes),
    optimisticMinAgreePeers: 2,
    optimisticMinAgreeBlocks: 3
  )
  result.applyProtocols(gRuntime.protocols)
  when compiles(result.disableIncomingPeers):
    result.disableIncomingPeers = not gRuntime.incomingPeersEnabled
  let active = gRuntime.bandwidthChoices.effectiveProfile(gRuntime.activeProfile)
  if active.name.len > 0:
    result.downloadBandwidth = active.download * 1024
    result.uploadBandwidth = active.upload * 1024
    result.bandwidthPercent = 100
  when compiles(result.resumeDir):
    result.resumeDir = sessionDir.expandTilde / "Resume"
  when compiles(result.enableDiskPipeline):
    result.enableDiskPipeline = true
    result.diskQueueBytes = 32 * 1024 * 1024
    result.diskHashWorkers = 2

proc findClientByInfoHash(infoHash: array[20, byte]): TorrentClient

when declared(newLsdDispatcher):
  var gLocalDiscovery: LsdDispatcher
  var gLocalDiscoveryJoin: CpsVoidFuture

  proc closeLocalDiscovery() =
    let dispatcher = move gLocalDiscovery
    if dispatcher == nil: return
    dispatcher.close()
    when compiles(dispatcher.join()):
      let joined = dispatcher.join()
      if gLocalDiscoveryJoin == nil or gLocalDiscoveryJoin.finished:
        gLocalDiscoveryJoin = joined
      else:
        gLocalDiscoveryJoin = waitAll([gLocalDiscoveryJoin, joined])

  proc releaseIdleDiscovery() =
    # Keep one receiver for all participating clients, including clients
    # checking disk. Retire the group after the last pause or private magnet.
    if gLocalDiscovery == nil: return
    for client in gClients.values:
      if client.state notin {csStopping, csStopped} and client.config.enableLsd and
          not client.isPrivate and client.config.sharedLsdSock == gLocalDiscovery.socket:
        return
    closeLocalDiscovery()

  proc useSharedLsd(cfg: var ClientConfig) =
    if gLocalDiscovery == nil:
      # Engines with a registration index resolve both hashes themselves.
      # Only older engines need the linear fallback through incoming peers.
      let lookup: LsdClientLookup =
        when compiles(cfg.sharedLsd): nil
        else: findClientByInfoHash
      when defined(torrentLsdFixture):
        # A failed test bind must never fall back to a real LAN socket.
        gLocalDiscovery = newLsdDispatcher(lookup, 0, "127.0.0.1")
        when declared(torrentLsdFixtureReady): torrentLsdFixtureReady(gLocalDiscovery.socket)
      else:
        try:
          gLocalDiscovery = newLsdDispatcher(lookup)
        except CatchableError as err:
          # The client retries on its own socket and reports any error.
          logBridge "[LSD] Shared discovery unavailable: " & err.msg
          return
    cfg.sharedLsdSock = gLocalDiscovery.socket
    when compiles(cfg.sharedLsd): cfg.sharedLsd = gLocalDiscovery

when declared(newDownloadDestinations):
  var gDestinations: DownloadDestinations
when declared(newDhtService):
  var gDht: DhtService

  when defined(torrentDhtFixture):
    from cps/bittorrent/dht import DhtNode
    const torrentDhtPort {.intdefine.} = 0

  proc useSharedDht(cfg: var ClientConfig) =
    if gDht == nil:
      let statePath = sessionDir.expandTilde / "dht.dat"
      when defined(torrentDhtFixture):
        # Explicit test builds can only join a loopback service.
        if cfg.route.bindAddress != "127.0.0.1" or torrentDhtPort notin 1..65535:
          raise newException(ValueError, "Choose the loopback binding and fixture port.")
        gDht = newDhtService(bootstrapNodes = @[DhtNode(ip: "127.0.0.1", port: uint16(torrentDhtPort))],
          bindAddress = "127.0.0.1", route = cfg.route, readOnly = cfg.dhtReadOnly, features = cfg.dhtFeatures)
      elif declared(DhtFeatures):
        gDht = newDhtService(statePath = statePath, route = cfg.route, readOnly = cfg.dhtReadOnly,
          features = cfg.dhtFeatures)
      elif compiles(newDhtService(statePath = statePath, route = cfg.route,
                                  readOnly = cfg.dhtReadOnly)):
        gDht = newDhtService(statePath = statePath, route = cfg.route, readOnly = cfg.dhtReadOnly)
      else:
        gDht = newDhtService(statePath = statePath)
    cfg.sharedDht = gDht
when declared(newFileCacheBudget):
  var gFileCacheBudget: FileCacheBudget
when declared(newDiskResources):
  var gDiskResources: DiskResources

proc buildConfig(snapshot: ClientConfig, privateTorrent = false): ClientConfig =
  ## Attach event-loop resources and advertise the actual bound port.
  result = snapshot
  gWorkerNetwork.applyNetwork(result, sessionDir.expandTilde)
  when declared(newDiskResources):
    if gDiskResources == nil:
      let profile = if gWorkerNetwork == nil or gWorkerNetwork.profile.verifyWorkers == 0:
                      defaultConnectionProfile()
                    else: gWorkerNetwork.profile
      gDiskResources = profile.createSharedDisk()
    result.sharedDisk = gDiskResources
    result.diskHashWorkers = gDiskResources.diskResourceStats().verifyLimit
  when declared(newFileCacheBudget):
    if gFileCacheBudget == nil:
      gFileCacheBudget = newFileCacheBudget(gPeerBudget.payloadCacheLimit)
    result.fileCacheBudget = gFileCacheBudget
  when declared(newDhtService):
    if result.enableDht and not privateTorrent:
      result.useSharedDht()
  when declared(newDownloadDestinations):
    if gDestinations == nil: gDestinations = newDownloadDestinations()
    result.sharedDestinations = gDestinations
  if gSharedListener != nil:
    result.listenPort = gSharedListener.localPort.uint16
  result.sharedListener = gSharedListener
  result.enableUtp = result.enableUtp and gSharedUtpMgr != nil
  result.enableHolepunch = result.enableHolepunch and result.enableUtp and not privateTorrent
  if result.enableUtp: result.sharedUtpMgr = gSharedUtpMgr
  when compiles(result.disableIncomingPeers):
    # The worker may have changed the listener since the command was
    # queued. A nil shared listener must not cause a private ephemeral bind.
    result.disableIncomingPeers = gSharedListener == nil
    if result.disableIncomingPeers:
      result.listenPort = if result.enableUtp: gSharedUtpMgr.port.uint16 else: 0'u16
  if privateTorrent: result.enableLsd = false
  when declared(newLsdDispatcher):
    if result.enableLsd: result.useSharedLsd()
  result.sharedNatMgr = gNatMgr

proc restorePriorities(tc: TorrentClient, priorities: seq[string]) =
  when declared(configureFiles):
    tc.configureFiles(priorities)
  else:
    # Compatibility with the previously published client.
    for i, pr in priorities:
      discard tc.setFilePriority(i, pr)

proc checkActiveTransfer(torrentId: int, infoHash: array[20, byte],
                         downloadDir = "", name = "") =
  # A second file path or a magnet queued before uiClientReady can bypass
  # the main-thread lookup. Never start two writers for the same transfer.
  for id, active in gClients:
    if active.state notin {csStopping, csStopped} and
       (id == torrentId or active.metainfo.info.infoHash == infoHash):
      raise newException(ValueError, "This torrent is already active in the library")
    if name.len > 0 and downloadDir.len > 0 and active.state != csStopped and
       active.metadataExchange == nil and
       (downloadDir / name).normalizedPath ==
         (active.config.downloadDir / active.metainfo.info.name).normalizedPath:
      raise newException(ValueError, "Another torrent is already using this download folder.")

proc packVerifiedPieces(states: string): string =
  # Paused metadata is a display cache only. Resume always checks disk.
  var bits = newString((states.len + 7) div 8)
  for i, state in states:
    if state in verifiedCells:
      bits[i shr 3] = char(ord(bits[i shr 3]) or (1 shl (i and 7)))
  b64.encode(bits)

proc unpackVerifiedPieces(snapshot: string, count: int): string =
  if snapshot.len == 0 or count <= 0: return
  try:
    let bits = b64.decode(snapshot)
    if bits.len != (count + 7) div 8: return
    result = repeat('0', count)
    for i in 0 ..< count:
      if (ord(bits[i shr 3]) and (1 shl (i and 7))) != 0:
        result[i] = '3'
  except ValueError:
    return ""

proc metadataEvent(id: int, meta: TorrentMetainfo, kind: UiEventKind): UiEvent =
  result = UiEvent(kind: kind, torrentId: id, text2: meta.info.name,
    text3: meta.info.magnetCacheKey, floatParam: meta.info.totalLength.float,
    intParam: meta.info.pieceCount, pieceLength: meta.info.pieceLength)
  result.protocol.isPrivate = meta.info.isPrivate
  result.trackerTiers = originalTiers(meta.announce, meta.announceList)
  result.setLayout(meta.info)
  for f in meta.info.files:
    result.fileInfo.add((path: f.path, length: f.length))
  for tier in result.trackerTiers: result.announceUrls.add(tier)
  result.intParam2 = result.announceUrls.len

proc loadMetainfo(path, expectedHash: string, keys: DhtExclusions = nil): TorrentMetainfo =
  when compiles((proc() {.gcsafe.} = discard parseTorrent(""))):
    result = parseTorrent(readFile(path))
  else:
    # Legacy bencode's recursive forward declaration lacks the annotation.
    {.cast(gcsafe).}: result = parseTorrent(readFile(path))
  if expectedHash.len > 0 and cmpIgnoreCase(expectedHash, result.info.magnetCacheKey) != 0:
    raise newException(ValueError, "The .torrent file has changed. Restore the original or remove the old library entry before adding this file.")
  keys.excludeMetadata(result.info)

include ./source_bridge

proc magnetPriorities(files: int, selected: seq[int]): seq[string] =
  if selected.len == 0: return
  result = newSeq[string](files)
  for pr in result.mitems: pr = "skip"
  for index in selected:
    if index in 0 ..< files: result[index] = "normal"

proc inspectDestination(path: string): tuple[parent, volumeId: string] {.gcsafe.} =
  # Shared by admission and opening. Canonicalization and all disk probes
  # run on the blocking pool, including when a folder does not yet exist.
  let problem = folderProblem(path)
  if problem.len > 0: raise newException(ValueError, problem)
  result.parent = resolveDownloadParent(path)
  when declared(storageVolumeId):
    if path != result.parent: discard storageVolumeId(path)
    result.volumeId = storageVolumeId(result.parent)

proc enqueueNetworkChange(task: ConnectionTask): bool
include ./completion_folders

proc inspectVolume(cmd: BridgeCommand): UiEvent {.gcsafe.} =
  if cmd.intParam == DriveTaskId: return inspectDriveTask(cmd)
  result = UiEvent(kind: uiVolumeChecked, torrentId: cmd.intParam, downloadDir: cmd.text)
  try:
    if cmd.folders != nil:
      result.folders = checkCompletionFolders(cmd.folders)
      return
    let destination = inspectDestination(cmd.text)
    result.volumeId = destination.volumeId
    result.text2 = destination.parent
  except CatchableError as err:
    result.text = err.msg

proc inspectPaused(cmd: BridgeCommand): UiEvent =
  # Read metadata only. Never create payload paths or contact peers.
  try:
    var meta: TorrentMetainfo
    var initial: seq[string]
    if cmd.magnetSource.len > 0:
      let magnet = parseSourceMagnet(cmd.magnetSource)
      let saved = loadSourceMagnet(magnet, cmd.indexExclusions)
      if saved == nil: return UiEvent(kind: uiPausedMetadata, torrentId: cmd.intParam)
      meta = move saved[]
      initial = magnetPriorities(meta.info.files.len, magnet.selectedFiles)
    else:
      meta = loadMetainfo(cmd.text, cmd.expectedHash, cmd.indexExclusions)
    result = metadataEvent(cmd.intParam, meta, uiPausedMetadata)
    result.filePriorities = move initial
    if cmd.boolParam:
      result.pieceMapData = repeat('3', meta.info.pieceCount)
    else:
      result.pieceMapData = unpackVerifiedPieces(cmd.verifiedSnapshot, meta.info.pieceCount)
    if result.pieceMapData.len > 0:
      result.pieceStrip = stripFromMap(result.pieceMapData)
      result.fileProgress = verifiedFileProgress(meta.info, result.pieceMapData)
  except CatchableError as err:
    result = UiEvent(kind: uiPausedMetadata, torrentId: cmd.intParam, text: err.msg)

proc readPausedMetadata(cmd: BridgeCommand, slots: AsyncSemaphore): CpsVoidFuture {.cps.} =
  await slots.acquire()
  try:
    if not gClosingNetwork:
      let snapshot = await spawnBlocking(proc(): ref UiEvent {.gcsafe.} =
        new(result)
        result[] = case cmd.kind
                   of cmdReadVolume: inspectVolume(cmd)
                   of cmdValidateImports: inspectImports(cmd.imports, cmd.indexExclusions)
                   else: inspectPaused(cmd)
      )
      snapshot.metadataGeneration = cmd.metadataGeneration
      pushEvent(move snapshot[])
  except CatchableError as err:
    if not gClosingNetwork:
      # A rejected blocking job must resolve its pending row too.
      if cmd.kind == cmdValidateImports:
        pushEvent(UiEvent(kind: uiImportsChecked, torrentId: -1,
          imports: ImportBatch(token: cmd.imports.token, error: err.msg)))
      else:
        pushEvent(UiEvent(kind: if cmd.kind == cmdReadVolume: uiVolumeChecked else: uiPausedMetadata,
          torrentId: cmd.intParam, downloadDir: cmd.text, text: err.msg,
          metadataGeneration: cmd.metadataGeneration))
  finally:
    slots.release()

proc transferBandwidth(policy = TransferPolicy(priority: "background")): BandwidthLimiter =
  # Metadata lookups use background priority. Ordinary transfers supply
  # their own policy, including any absolute per-torrent limits.
  when declared(newTransferLimiter):
    let rates = policy.activeRates
    result = newTransferLimiter(gSharedBandwidthLimiter,
      uploadBps = rates.upload * 1024, downloadBps = rates.download * 1024,
      weight = policy.transferWeight)
  else: result = gSharedBandwidthLimiter

proc activateClient(id: int, tc: TorrentClient, ready: sink UiEvent, policy = TransferPolicy(),
                    standby = false) =
  when declared(setDownloadStandby):
    if standby and not tc.setDownloadStandby(true):
      raise newException(ValueError, "Cannot start discovery while the transfer is busy.")
  tc.bandwidthLimiter = transferBandwidth(policy)
  let requested = if policy.connectionLimit > 0: policy.connectionLimit else: tc.config.maxPeers
  gPeerBudget.registerTransfer(tc, policy.connectionLimit)
  gClients[id] = tc
  gClientMaps.del(id)
  gClientRates[id] = PeerRates()
  gClientRates[id].beginSample(peerSampleTime())
  ready.downloadDir = tc.config.downloadDir
  when declared(storageVolumeId):
    ready.volumeId = tc.config.expectedVolumeId
  pushEvent(move ready)
  if tc.config.maxPeers < requested:
    let message = if tc.config.maxPeers == 0:
                    "Waiting for a free peer slot. Pause another transfer to free resources."
                  else:
                    "Using up to " & $tc.config.maxPeers & " peers for this transfer to stay within the open file limit."
    pushEvent(UiEvent(kind: uiInfo, torrentId: id, text: message))
  let unresolved = tc.metadataExchange != nil
  gClientRuns[id] = tc.start()
  trackNetwork(drainClientEvents(id, tc, unresolved))

proc startWithMetadata(cmd: BridgeCommand, meta: TorrentMetainfo,
                       magnet: SourceMagnet = default(SourceMagnet)) =
  let id = cmd.intParam
  var ready = metadataEvent(id, meta, uiClientReady)
  let owner = claimLayout(ready.text3, ready.hashV1, ready.hashV2, id)
  if owner != id:
    pushEvent(duplicateEvent(id, owner, ready.text3, ready))
    return
  try:
    checkActiveTransfer(id, meta.info.infoHash, cmd.config.downloadDir, meta.info.name)
    let config = buildConfig(cmd.config, meta.info.isPrivate)
    let tc = newTorrentClient(meta, config)
    when declared(setMagnetPeers): tc.setMagnetPeers(magnet.peerHints)
    if cmd.kind == cmdAddTorrentMagnet: tc.setMagnetSources(magnet)
    if cmd.priorities.len > 0:
      tc.restorePriorities(cmd.priorities)
    else:
      ready.filePriorities = magnetPriorities(meta.info.files.len, magnet.selectedFiles)
      tc.restorePriorities(ready.filePriorities)
    activateClient(id, tc, move ready, cmd.policy, cmd.startInStandby)
  except CatchableError:
    # A new file has no hash in the UI until uiClientReady. A failed
    # attempt must not retain an invisible reservation after a retry.
    if cmd.expectedHash.len == 0: releaseHash(id)
    raise

type PreparedSource = ref object
  meta: ref TorrentMetainfo
  magnet: typeof(parseSourceMagnet(""))
  volumeId, parent: string

proc prepareSource(cmd: BridgeCommand): PreparedSource {.gcsafe.} =
  # Opening a torrent, validating a mount and loading cached metadata may
  # involve removable storage. Keep all three on the blocking pool.
  let path = cmd.config.downloadDir
  let destination = inspectDestination(path)
  new(result)
  result.parent = destination.parent
  when declared(storageVolumeId):
    result.volumeId = destination.volumeId
    if cmd.config.expectedVolumeId.len > 0 and cmd.config.expectedVolumeId != result.volumeId:
      raise newException(StorageError, "Cannot confirm the original drive for " & path &
        ". Reconnect it and retry.")
  if cmd.kind == cmdAddTorrentMagnet:
    result.magnet = parseSourceMagnet(cmd.text)
    cmd.checkMagnetSource(result.magnet)
    result.meta = loadSourceMagnet(result.magnet, cmd.indexExclusions)
  else:
    new(result.meta)
    result.meta[] = loadMetainfo(cmd.text, cmd.expectedHash, cmd.indexExclusions)
    result.meta[].preferAnnounceList()

proc setVolume(cmd: var BridgeCommand, volumeId: string) =
  when declared(storageVolumeId):
    cmd.config.expectedVolumeId = volumeId

proc discoveryClient(cmd: BridgeCommand, magnet: SourceMagnet, preview = false): TorrentClient =
  # Recheck at network admission, after the blocking cache read. A known
  # private swarm may fetch missing metadata only via its original trackers.
  cmd.checkMagnetSource(magnet)
  let restricted = cmd.originalPrivateMagnet
  if restricted and magnet.trackers.len == 0:
    raise newException(ValueError, "This private magnet has no original tracker. Restore the original .torrent file.")
  var snapshot = cmd.config
  # Never join multicast for a preview, even for an unknown public magnet.
  if preview: snapshot.enableLsd = false
  var config = buildConfig(snapshot, restricted)
  if restricted:
    when compiles(config.route.isProxied):
      if config.route.isProxied:
        var usable = false
        for tracker in magnet.trackers:
          try:
            let url = parseUri(tracker)
            if url.scheme.toLowerAscii in ["http", "https"] and url.hostname.len > 0:
              usable = true
              break
          except ValueError: discard
        if not usable:
          raise newException(ValueError,
            "The original trackers cannot use this proxy. Restore the private .torrent file.")
    config.enableDht = false
    config.enableLsd = false
    config.enablePex = false
    config.enableHolepunch = false
    config.enableWebSeed = false
    config.enableWebTorrent = false
    config.disableMagnetSources = true
    when compiles(config.enableTrackerExchange): config.enableTrackerExchange = false
    when compiles(config.disableMagnetPeers): config.disableMagnetPeers = true
    when compiles(config.peerCacheDir): config.peerCacheDir = ""
    when compiles(config.overrideTrackers):
      config.overrideTrackers = false
      config.trackerTiers = @[]
  when declared(cekMetadataReady):
    if preview:
      config.metadataOnly = true
      config.maxPeers = min(16, config.maxPeers)
      config.enableWebSeed = false
      config.enableTrackerScrape = false
      when compiles(config.publicTrackersOnly):
        config.publicTrackersOnly = not config.route.isProxied
  when declared(MagnetLink):
    var link = magnet
    when compiles(link.peerHints):
      if restricted: link.peerHints = @[]
    result = newMagnetClient(link, config)
  else:
    result = newMagnetClient(magnet.infoHash, magnet.trackers, magnet.displayName,
                             config, magnet.selectedFiles)
  if restricted:
    result.isPrivate = true
    result.metainfo.info.isPrivate = true

proc startPrepared(source: BridgeCommand, prepared: PreparedSource) =
  # Resolve aliases on the worker. Check the final path again on the reactor
  # in case ejection was requested while that worker read the metadata.
  if driveBlocked(prepared.parent, prepared.volumeId):
    raise newException(IOError, "This drive is being prepared for ejection.")
  var cmd = source
  cmd.setVolume(prepared.volumeId)
  cmd.config.downloadDir = prepared.parent
  let magnet = prepared.magnet
  if prepared.meta != nil:
    startWithMetadata(cmd, prepared.meta[], magnet)
    return

  checkActiveTransfer(cmd.intParam, magnet.infoHash)
  let tc = discoveryClient(cmd, magnet)
  tc.restorePriorities(cmd.priorities)
  let name = if magnet.displayName.len > 0: magnet.displayName else: "Loading metadata…"
  activateClient(cmd.intParam, tc, UiEvent(kind: uiClientReady, torrentId: cmd.intParam,
    text2: name, text3: magnet.sourceKey, intParam2: magnet.trackers.len,
    trackerTiers: originalTiers("", @[magnet.trackers]),
    announceUrls: magnet.trackers), cmd.policy, cmd.startInStandby)

# ============================================================
# Event loop: shared accept loops (dispatch incoming by info hash)
# ============================================================

import ./incoming_peers

var gIncomingPeers: IncomingPeers

proc startSharedIncomingPeers(enabled: bool) =
  gIncomingPeers = startIncomingPeers(gSharedListener, gSharedUtpMgr, addr gClients,
                                     maxPending = gPeerBudget.pendingPeerLimit, enabled = enabled)

proc closePendingIncomingPeers() =
  gIncomingPeers.close()

proc findClientByInfoHash(infoHash: array[20, byte]): TorrentClient =
  gIncomingPeers.findClientByInfoHash(infoHash)

proc drainCommandNotifyPipe() =
  if gCmdPipeRead < 0:
    return
  var buf: array[64, byte]
  while true:
    let n = posix.read(gCmdPipeRead, addr buf[0], buf.len)
    if n > 0:
      continue
    if n < 0:
      let err = osLastError()
      if err.int == EINTR:
        continue
    break
  # Clear coalescing flag after any read attempt from the command wake pipe.
  gCmdNotifyPending.store(false, moRelease)

# ============================================================
# Event loop: command processor (CPS task, runs on event loop thread)
# ============================================================

proc logFlushLoop(): CpsVoidFuture {.cps.} =
  ## Periodically flush buffered log messages to disk.
  ## Runs as an independent CPS task for the lifetime of the event loop.
  while true:
    await cpsSleep(500)
    flushLogBuffer()

proc sampleDiskChecks() =
  # The scanner owns the client mutex for the duration of a scan. Read
  # only its atomic position here, including when a magnet gets metadata.
  when declared(verificationProgress):
    for id, tc in gClients:
      let scan = tc.storageMgr.verificationProgress()
      if scan.total > 0:
        pushEvent(UiEvent(kind: uiCheckProgress, torrentId: id,
                          intParam: scan.checked, totalPieces: scan.total))

proc recheckTask(torrentId: int, tc: TorrentClient): CpsVoidFuture {.cps.} =
  var problem = ""
  try:
    await tc.recheckAllPieces()
  except CatchableError as e:
    problem = "Recheck failed — " & e.msg
  if gClients.getOrDefault(torrentId) != tc: return
  let states = snapshotPieces(tc.pieceMgr)
  pushEvent(UiEvent(kind: uiRechecked, torrentId: torrentId,
    boolParam: tc.state == csSeeding, intParam: tc.pieceMgr.verifiedCount,
    floatParam: tc.pieceMgr.verifiedProgress, text: problem, pieceMapData: states,
    pieceStrip: stripFromMap(states),
    transfer: sampleTransfer(tc),
    fileProgress: verifiedFileProgress(tc.metainfo.info, states),
    wantedProgress: tc.wantedProgress, wantedBytes: tc.wantedBytes.float,
    wantedRemaining: tc.wantedBytesRemaining.float))

when not declared(setFilePriorities):
  proc setFilePriorities(tc: TorrentClient, priorities: seq[string]): CpsVoidFuture {.cps.} =
    # Compatibility with the published single-file API.
    var i = 0
    while i < priorities.len:
      if tc.effectiveFilePriority(i) != priorities[i]:
        await tc.setFilePriority(i, priorities[i])
      inc i

proc setFilePriorityTask(fileIdx: int, priority: string, priorities: seq[string],
                         tc: TorrentClient, confirmId: int = -1, ticket = 0): CpsVoidFuture {.cps.} =
  ## Apply one edit or a single complete selection without blocking the command loop.
  var problem = ""
  try:
    if priorities.len > 0:
      await tc.setFilePriorities(priorities)
    else:
      await tc.setFilePriority(fileIdx, priority)
  except CatchableError as err:
    problem = err.msg
  # In-order with progress samples on this executor. Equal-sized selections
  # can have identical counters but completely different verified files.
  if confirmId >= 0 and gClients.getOrDefault(confirmId) == tc and
      tc.state notin {csStopping, csStopped}:
    pushEvent(UiEvent(kind: uiSelectionApplied, torrentId: confirmId, intParam: ticket, text: problem))
  elif problem.len > 0:
    pushEvent(UiEvent(kind: uiInfo, torrentId: -1, text: "Could not apply the file priority."))

proc executeEffectTask(kind: BridgeEffectKind, payload: string,
                       run: DesktopRunner): CpsVoidFuture {.cps.} =
  ## File checks and process I/O stay off the UI and networking threads.
  var message = effectFailure(kind)
  try:
    message = await spawnBlocking(proc(): string {.gcsafe.} =
      runEffect(kind, payload, run)
    )
  except CatchableError:
    discard
  pushEvent(UiEvent(kind: uiEffectFinished, torrentId: -1, text: message))

proc captureVerifiedTotals(evt: var UiEvent, client: TorrentClient) =
  # Call only after a completed initial check. These scalar fields are
  # also needed at quit, when Swift has already stopped polling and we
  # must not build a map and a file list for every active torrent.
  evt.floatParam = client.pieceMgr.verifiedProgress
  evt.totalPieces = client.pieceMgr.totalPieces
  evt.pieceLength = client.metainfo.info.pieceLength
  evt.floatParam6 = client.metainfo.info.totalLength.float
  evt.intParam3 = client.pieceMgr.verifiedCount
  evt.wantedProgress = client.wantedProgress
  evt.wantedBytes = client.wantedBytes.float
  evt.wantedRemaining = client.wantedBytesRemaining.float

proc publishFinalTransfer(id: int, client: TorrentClient, running: CpsVoidFuture): CpsVoidFuture {.cps.} =
  # A client's owner joins its disk jobs before completing, including a
  # successful final write that raced stop. Other transfers, router cleanup
  # and index jobs can still be outstanding when these counters become safe.
  if running != nil and not running.finished: await waitAll(running)
  let finalSample = sampleTransfer(client)
  if not finalSample.valid: return
  var stopped = UiEvent(kind: uiStopped, torrentId: id,
    text3: client.metainfo.info.magnetCacheKey, transfer: finalSample)
  stopped.captureVerifiedTotals(client)
  pushEvent(move stopped)

proc pauseSnapshot(torrentId: int, client: TorrentClient): UiEvent =
  # A paused client no longer emits progress. Preserve a final snapshot
  # even if the user never opened Files or Pieces while it was active.
  result = UiEvent(kind: uiTorrentPaused, torrentId: torrentId)
  # A second stop can race a completed move or a cancelled start. Still
  # acknowledge the pause even when there is no live client to snapshot.
  if client == nil: return
  if client.isPrivate:
    result.protocol.isPrivate = true
    result.text3 = client.metainfo.info.magnetCacheKey
    (result.hashV1, result.hashV2) = verifiedAliases(client.metainfo.info)
  if not client.hasVerifiedLayout: return
  result.text3 = client.metainfo.info.magnetCacheKey
  # Discard transient blocks and pending hashes. Keep the verification
  # method visible while paused. A fresh client begins a new run.
  result.pieceMapData = snapshotPieces(client.pieceMgr, verifiedOnly = true)
  result.pieceStrip = stripFromMap(result.pieceMapData)
  if not client.pieceMgr.isComplete:
    result.verifiedSnapshot = packVerifiedPieces(result.pieceMapData)
  result.fileProgress = verifiedFileProgress(client.metainfo.info, result.pieceMapData)
  result.captureVerifiedTotals(client)
  result.transfer = sampleTransfer(client)
  result.transfer.stored = round(result.floatParam * client.metainfo.info.totalLength.float)
  result.transfer.agreement.pending = 0
  result.transfer.agreement.pendingBytes = 0
  result.text2 = client.metainfo.info.name
  result.setLayout(client.metainfo.info)
  for i, f in client.metainfo.info.files:
    result.fileInfo.add((path: f.path, length: f.length))
    result.filePriorities.add(effectiveFilePriority(client, i))

type
  PendingStart = ref object
    command: BridgeCommand
    followups: seq[BridgeCommand]

  LocationWork = ref object
    prepared: PreparedRelocation
    id, pieceCount, ticket: int
    committing: bool
    copyProgress, comparison: CopyProgress
    checkPosition: Atomic[int]
    when declared(DownloadReservation):
      source, target: DownloadReservation

  TransferCommands = ref object
    # Owned solely by the CPS executor. Each start has a distinct identity
    # even if the user pauses and resumes the same entry before the read ends.
    slots: AsyncSemaphore
    preparations: Table[pointer, CpsVoidFuture]
    starts: Table[int, PendingStart]
    stops: Table[int, CpsVoidFuture]
    stoppingClients: Table[int, TorrentClient]
    relocating: Table[int, LocationWork]
    copySlot: AsyncSemaphore
    copying: LocationWork  # Single holder of copySlot, sampled by maintenance.
    commitSlot: AsyncSemaphore
    committing: LocationWork  # At most one final byte comparison at a time.

proc newTransferCommands(): TransferCommands =
  # Leave blocking workers available for commits, peer reads and saves.
  TransferCommands(slots: newAsyncSemaphore(2), copySlot: newAsyncSemaphore(1),
                   commitSlot: newAsyncSemaphore(1))

proc trackPreparation(queue: TransferCommands, job: CpsVoidFuture) =
  # A blocked source read owns no transport. Invalidate its generation on
  # profile change, and join its continuation only when the runtime exits.
  if job == nil or job.finished: return
  let key = cast[pointer](job)
  queue.preparations[key] = job
  job.addCallback(proc() = queue.preparations.del(key))

proc applyClientCommand(cmd: BridgeCommand) =
  let tc = gClients.getOrDefault(cmd.intParam)
  if tc == nil: return
  case cmd.kind
  of cmdSetFilePriority:
    trackNetwork(setFilePriorityTask(cmd.intParam2, cmd.text, cmd.priorities, tc,
      (if cmd.boolParam: cmd.intParam else: -1), cmd.metadataGeneration))
  of cmdRecheckTorrent:
    if tc.pieceMgr != nil:
      pushEvent(UiEvent(kind: uiRechecking, torrentId: cmd.intParam))
      trackNetwork(recheckTask(cmd.intParam, tc))
    else:
      pushEvent(UiEvent(kind: uiTorrentStarted, torrentId: cmd.intParam,
                        text: "Waiting for torrent information"))
  else: discard

proc prepareAsync(snapshot: BridgeCommand): CpsFuture[PreparedSource] =
  # Capture the immutable command only. Settings edits and followups stay
  # on the owning executor while the pool reads the source.
  try:
    result = spawnBlocking(proc(): PreparedSource {.gcsafe.} = prepareSource(snapshot))
  except CatchableError as err:
    result = failedFuture[PreparedSource](err)

proc stillStarting(queue: TransferCommands, id: int, pending: PendingStart): bool =
  not gClosingNetwork and not gRuntime.shutdownRequested.load(moAcquire) and
    queue.starts.getOrDefault(id) == pending

proc finishOpening(queue: TransferCommands, id: int, pending: PendingStart,
                   loading: CpsFuture[PreparedSource]) =
  # On the original CPS transform, a failed await inside try/except/finally
  # can skip the cleanup. Observe completion first and read the result in
  # a normal frame, after returning the slot for the next source.
  queue.slots.release()
  if not queue.stillStarting(id, pending): return
  queue.starts.del(id)
  try:
    startPrepared(pending.command, loading.read())
    for cmd in pending.followups: applyClientCommand(cmd)
  except CatchableError as err:
    pushEvent(UiEvent(kind: uiClientError, torrentId: id, text: err.msg))

proc startTransfer(queue: TransferCommands, id: int, pending: PendingStart,
                   priorStop: CpsVoidFuture): CpsVoidFuture {.cps.} =
  if priorStop != nil: await waitAll(priorStop)
  await queue.slots.acquire()
  if not queue.stillStarting(id, pending):
    queue.slots.release()
    return
  let loading = prepareAsync(pending.command)
  await waitAll(loading)
  queue.finishOpening(id, pending, loading)

proc requestFinalStop(client: TorrentClient) =
  when compiles(client.stopForShutdown()):
    client.stopForShutdown()
  else:
    client.stop()

proc expediteStops(queue: TransferCommands) =
  # Pause, removal and relocation detach their clients before joining them.
  # Waking a tracker wait may run that stop's continuation synchronously.
  let stopping = move queue.stoppingClients
  for client in stopping.values: client.requestFinalStop()

proc stopTransfer(queue: TransferCommands, id: int, priorStop: CpsVoidFuture, remove: bool,
                  removedHash: string, reconfiguring = false, reversible = false): CpsVoidFuture {.cps.} =
  # Removal may follow a pause before that client's trackers have stopped.
  if priorStop != nil: await waitAll(priorStop)
  let tc = gClients.getOrDefault(id)
  let run = gClientRuns.getOrDefault(id)
  let writing = gMagnetWrites.getOrDefault(id)
  gClients.del(id)
  gClientRates.del(id)
  gClientMaps.del(id)
  gClientRuns.del(id)
  if tc != nil:
    queue.stoppingClients[id] = tc
    if gRuntime.shutdownRequested.load(moAcquire): tc.requestFinalStop()
    else: tc.stop()
  var runs: seq[CpsVoidFuture] = @[]
  if run != nil: runs.add(run)
  if writing != nil: runs.add(writing)
  await waitAll(runs)
  if tc != nil:
    queue.stoppingClients.del(id)
    gPeerBudget.releaseTransfer(tc)
  if remove:
    var removed = if reversible: pauseSnapshot(id, tc)
                  else: UiEvent(torrentId: id)
    removed.kind = uiTorrentRemoved
    # Keep the hash reserved until an earlier cache write and deletion
    # have both finished. A re-add can safely cache its new copy then.
    if removedHash.len > 0:
      removed.undoCache = await spawnBlocking(proc(): ref RemovedMagnet {.gcsafe.} =
        let root = sessionDir.expandTilde
        if reversible:
          new(result)
          result[] = captureRemovedMagnet(root, removedHash, MaxUndoBytes div 2)
        removeMagnetInfo(root, removedHash)
      )
    pushEvent(move removed)
  else:
    var stopped = pauseSnapshot(id, tc)
    stopped.boolParam = reconfiguring
    pushEvent(move stopped)

proc trackStop(queue: TransferCommands, id: int, job: CpsVoidFuture) =
  queue.stops[id] = job
  job.addCallback(proc() =
    if queue.stops.getOrDefault(id) == job: queue.stops.del(id))

proc scheduleStop(queue: TransferCommands, id: int, remove: bool, removedHash: string,
                  reconfiguring = false, reversible = false) =
  queue.starts.del(id)
  let prior = queue.stops.getOrDefault(id)
  let job = queue.stopTransfer(id, prior, remove, removedHash, reconfiguring, reversible)
  trackNetwork(job)
  queue.trackStop(id, job)

include ./location_bridge
include ./preview_bridge

proc publishReachability(force = false) =
  if gClosingNetwork or gLastMapping.protocol.len == 0: return
  let paths = gListenerEvidence.reachability(epochTime())
  if not force and paths == gLastReach: return
  gLastReach = paths
  var snapshot: ref MappingStatus
  new(snapshot)
  snapshot[] = gLastMapping
  snapshot.inbound4 = paths[ipv4Peers].peerSummary
  snapshot.inbound6 = paths[ipv6Peers].peerSummary
  pushEvent(UiEvent(kind: uiNatStatus, mapping: snapshot))

proc maintenanceLoop(queue: TransferCommands): CpsVoidFuture {.cps.} =
  ## Sample disk checks and flush pending session changes once a second.
  var previousError = ""
  while true:
    let beforeSleep = peerSampleTime()
    await cpsSleep(1000)
    # Measure just the timer, excluding the previous iteration's disk work.
    # This runs on the same executor as the transfers, outside their locks.
    let interval = peerSampleTime() - beforeSleep
    observeReactorCycle(beforeSleep, interval)
    if interval > ActivityGapSeconds and gClients.len > 0:
      pushEvent(UiEvent(kind: uiReactorLag, torrentId: -1, floatParam: interval,
                        queuedAt: peerSampleTime()))
    sampleDiskChecks()
    queue.sampleLocation()
    when declared(newLsdDispatcher): releaseIdleDiscovery()
    gPortMapping.refresh()
    publishReachability()
    if gPendingSessionSave.count.load(moAcquire) > 0:
      let problem = await spawnBlocking(proc(): string {.gcsafe.} =
        flushSessionSave()
      )
      if problem != previousError:
        pushEvent(UiEvent(kind: uiSessionWrite, text: problem))
        previousError = problem

proc restoreCacheTask(id: int, hash: string, cached: ref RemovedMagnet): CpsVoidFuture {.cps.} =
  let saved = await spawnBlocking(proc(): bool {.gcsafe.} =
    restoreRemovedMagnet(sessionDir.expandTilde, hash, cached[])
  )
  pushEvent(UiEvent(kind: uiUndoCache, torrentId: id, boolParam: saved))

proc claimSeedStop(client: TorrentClient, check: SeedCheck): bool =
  # A UI snapshot is historical. Check again at the actual stop boundary.
  # If disk work has the lock, keep seeding and try on a later tick.
  if client == nil or peerSampleTime() > check.expires or not tryLock(client.mtx): return
  try:
    if not client.hasVerifiedLayout or client.state notin {csDownloading, csSeeding}: return
    if client.pieceMgr.isComplete != check.full: return
    if not check.full and (client.wantedBytes <= 0 or client.wantedBytesRemaining != 0): return
    if check.minimum > 0 and client.captureSeedInsights().copiesForDisplay < check.minimum: return
    result = not check.claimed.exchange(true, moAcquireRelease)
  finally:
    unlock(client.mtx)

proc scheduleTransfer(queue: TransferCommands, cmd: sink BridgeCommand) =
  let id = cmd.intParam
  case cmd.kind
  of cmdAddTorrentFile, cmdResumeTorrent, cmdAddTorrentMagnet:
    let pending = PendingStart(command: move cmd)
    queue.starts[id] = pending
    queue.trackPreparation(startTransfer(queue, id, pending, queue.stops.getOrDefault(id)))
  of cmdPauseTorrent, cmdRemoveTorrent:
    if cmd.seedChecks.len > 0:
      for check in cmd.seedChecks:
        let accepted = not gClosingNetwork and check.id notin queue.stops and
          check.id notin queue.starts and gClients.getOrDefault(check.id).claimSeedStop(check)
        pushEvent(UiEvent(kind: uiSeedCheck, torrentId: check.id, seedCheck: check, boolParam: accepted))
        if accepted: queue.scheduleStop(check.id, false, "")
    elif cmd.pauseIds.len > 0:
      for paused in cmd.pauseIds: queue.scheduleStop(paused, false, "")
    else:
      queue.scheduleStop(id, cmd.kind == cmdRemoveTorrent, cmd.expectedHash,
        reversible = cmd.kind == cmdRemoveTorrent and not cmd.boolParam)
  of cmdUndoCache:
    # A subsequent start or another removal must join this write first.
    let task = restoreCacheTask(id, cmd.expectedHash, cmd.undoCache)
    trackNetwork(task)
    queue.trackStop(id, task)
  of cmdChangeLocation:
    queue.scheduleStop(id, false, "")
    queue.trackStop(id, queue.changeLocation(cmd, queue.stops.getOrDefault(id)))
  of cmdCommitLocation:
    queue.trackStop(id, queue.commitLocation(cmd))
  of cmdStandby:
    # Never stall the reactor on another client's disk work. A busy client
    # can retry at the next queue tick. The slot is held until acknowledgment.
    let active = gClients.getOrDefault(id)
    var changed = false
    when declared(setDownloadStandby):
      if active != nil and tryLock(active.mtx):
        try:
          when declared(tryYieldStalledDownload):
            if cmd.drainRetries and cmd.boolParam:
              changed = active.tryYieldStalledDownload(cmd.expectedPayload)
            else:
              changed = active.setDownloadStandby(cmd.boolParam, cmd.expectedPayload)
          else:
            changed = active.setDownloadStandby(cmd.boolParam, cmd.expectedPayload)
        finally:
          unlock(active.mtx)
    pushEvent(UiEvent(kind: uiStandby, torrentId: id, intParam: cmd.intParam2,
                      intParam2: ord(changed), boolParam: cmd.boolParam))
  of cmdTransferPolicy:
    for (target, policy) in cmd.policies:
      let pending = queue.starts.getOrDefault(target)
      if pending != nil:
        pending.command.policy = policy
      let activeTransfer = gClients.getOrDefault(target)
      if activeTransfer != nil: discard gPeerBudget.setTransferLimit(activeTransfer, policy.connectionLimit)
      when declared(newTransferLimiter):
        let client = gClients.getOrDefault(target)
        if client != nil:
          client.bandwidthLimiter.setTransferWeight(policy.transferWeight)
          let rates = policy.activeRates
          client.bandwidthLimiter.updateLimits(
            uploadBps = if rates.upload > 0: rates.upload * 1024 else: -1,
            downloadBps = if rates.download > 0: rates.download * 1024 else: -1)
  of cmdSetFilePriority, cmdRecheckTorrent:
    let pending = queue.starts.getOrDefault(id)
    if pending == nil: applyClientCommand(cmd)
    else: pending.followups.add(move cmd)
  else: discard

proc updatePendingLimits(queue: TransferCommands, config: ClientConfig) =
  for pending in queue.starts.values:
    pending.command.config.maxPeers = config.maxPeers
    pending.command.config.uploadBandwidth = config.uploadBandwidth
    pending.command.config.downloadBandwidth = config.downloadBandwidth
    pending.command.config.bandwidthPercent = config.bandwidthPercent

proc publishMapping(status: MappingStatus) =
  if gClosingNetwork: return
  let now = epochTime()
  gListenerEvidence.setWanAddress(status.externalIp, now)
  if status.tcp != gLastMapping.tcp or status.gateway != gLastMapping.gateway:
    gListenerEvidence.invalidate(ipv4Peers, mpTcp, now)
  if status.udp != gLastMapping.udp or status.gateway != gLastMapping.gateway:
    gListenerEvidence.invalidate(ipv4Peers, mpUdp, now)
  if status.ipv6Firewall != gLastMapping.ipv6Firewall:
    for proto in MappingProto: gListenerEvidence.invalidate(ipv6Peers, proto, now)
  gLastMapping = status
  logBridge "[NAT] " & status.protocol & " TCP " & status.tcp & " UDP " & status.udp &
    " " & status.detail
  publishReachability(force = true)

proc attachPortMapping(manager: NatManager) =
  # Update both views on the owning reactor. A client scanning disk may
  # still be waiting to copy its shared manager during network startup.
  let previous = gNatMgr
  gNatMgr = manager
  if previous == nil: return
  for client in gClients.values:
    if client.config.sharedNatMgr == previous:
      client.config.sharedNatMgr = manager
      client.natMgr = manager

proc recordBinding(bindings: var ListenerBindings, proto: MappingProto, fd: SocketHandle) =
  # Resolve the address families once, on a listener change. Do not query
  # socket options or network routes in the per-peer sampling loop.
  try:
    let domain = fd.getSockDomain()
    if domain == nativesockets.AF_INET6:
      let (address, _) = fd.getLocalAddr(domain)
      let dual = address == "::" and
        fd.getSockOptInt(toInt(nativesockets.IPPROTO_IPV6), posix.IPV6_V6ONLY) == 0
      bindings.paths[ipv4Peers][proto] = if dual: lpListening else: lpMissing
      bindings.paths[ipv6Peers][proto] = lpListening
      if address != "::": bindings.localV6 = address
    elif domain == nativesockets.AF_INET:
      bindings.paths[ipv4Peers][proto] = lpListening
      bindings.paths[ipv6Peers][proto] = lpMissing
    else:
      for family in ListenerFamily: bindings.paths[family][proto] = lpUnknown
  except CatchableError:
    for family in ListenerFamily: bindings.paths[family][proto] = lpUnknown

proc startPortMapping(options: NetworkOptions) =
  # The peer listener may have fallen back to an ephemeral port. Never
  # open a router mapping for a configured port with no matching socket.
  let tcpPort = if gSharedListener != nil: gSharedListener.localPort.uint16 else: 0'u16
  let udpPort = if gSharedUtpMgr != nil: gSharedUtpMgr.port.uint16 else: 0'u16
  let allowed = gWorkerNetwork == nil or not gWorkerNetwork.profile.constrained
  let enabled = options.portMapping and allowed
  let tcpEnabled = options.incomingPeersEnabled and allowed
  var bindings = ListenerBindings(ports: [tcpPort, udpPort])
  let accepting = options.incomingPeersEnabled and (gWorkerNetwork == nil or
    (gWorkerNetwork.profile.proxyKind == 0 and gWorkerNetwork.profile.error.len == 0))
  if accepting:
    for family in ListenerFamily:
      bindings.paths[family][mpTcp] = lpMissing
      if options.utp: bindings.paths[family][mpUdp] = lpMissing
    if tcpPort != 0: bindings.recordBinding(mpTcp, gSharedListener.fd)
    if options.utp and udpPort != 0: bindings.recordBinding(mpUdp, gSharedUtpMgr.udpSock.fd)
  var ipv6: Ipv6Listeners
  if accepting and allowed and lpListening in bindings.paths[ipv6Peers]:
    if bindings.localV6.len == 0: bindings.localV6 = getLocalIpv6()
    ipv6 = Ipv6Listeners(accepting: true, address: bindings.localV6)
    for proto in MappingProto:
      if bindings.paths[ipv6Peers][proto] == lpListening: ipv6.transports.incl(proto)
  gListenerEvidence.configure(bindings, epochTime())
  if gPortMapping == nil:
    gPortMapping = newPortMappingControl(tcpPort, udpPort, options.utp and allowed, enabled,
      publishMapping, attachPortMapping, tcpEnabled = tcpEnabled, ipv6 = ipv6)
  else:
    # Only quit shortens the router deadline. A replacement keeps the same
    # controller so a pending live removal can finish and report its result.
    gPortMapping.updateListeners(tcpPort, udpPort, options.utp and allowed, enabled,
      tcpEnabled = tcpEnabled, ipv6 = ipv6)
  publishReachability()

proc socketBinding(fd: SocketHandle): string =
  # Read the kernel's actual binding. A wildcard IPv6 socket can also
  # accept IPv4, while an interface-specific IPv6 bind cannot.
  try:
    let family = fd.getSockDomain()
    let (address, port) = fd.getLocalAddr(family)
    let label = if family == nativesockets.AF_INET: "IPv4"
                elif address == "::" and
                    fd.getSockOptInt(toInt(nativesockets.IPPROTO_IPV6), posix.IPV6_V6ONLY) == 0:
                  "IPv4 and IPv6"
                else: "IPv6"
    return $port.uint16 & " (" & label & ")"
  except CatchableError:
    return "unknown"

proc localPeerSockets(): string =
  let tcp = if gSharedListener == nil or gSharedListener.closed: "off"
            else: socketBinding(gSharedListener.fd)
  let udp = if gSharedUtpMgr == nil or gSharedUtpMgr.closed: "off"
            else: socketBinding(gSharedUtpMgr.udpSock.fd)
  "Local sockets · TCP " & tcp & " · uTP " & udp

proc checkRouterTask(mgr: NatManager): CpsVoidFuture {.cps.} =
  var report: string
  let listing = RouterListing()
  try:
    report = await checkRouter(mgr, listing)
  except CatchableError as err:
    report = "Router check failed. " & err.msg
  if not gClosingNetwork:
    pushEvent(UiEvent(kind: uiRouterCheck, text: report & "\n" & localPeerSockets(),
                      text2: listing.payload))

proc armCommands(wake: AsyncEvent) =
  # Both threads retain the event. A raw pointer to a short-lived future
  # would let the reactor race its destruction on the command thread.
  getEventLoop().registerRead(gCmdPipeRead, proc() =
    drainCommandNotifyPipe()
    wake.set()
  )

include ./connection_worker
include ./index_worker

proc commandProcessor(options: NetworkOptions): CpsVoidFuture {.cps.} =
  gClosingNetwork = false
  gNextProgressWake.store(0, moRelease)
  gProgressWakeScheduled = false
  gCancelRelocations.store(false, moRelease)
  gWorkerPauseAfterDownload = options.pauseAfterDownload
  # Either metadata service can start before the first transfer. Own the
  # parent on this executor across route changes and live rate updates.
  var indexConfig = options.indexConfig
  gSharedBandwidthLimiter = newBandwidthLimiter(uploadBps = indexConfig.uploadBandwidth,
    downloadBps = indexConfig.downloadBandwidth, percent = indexConfig.bandwidthPercent)
  defer: gSharedBandwidthLimiter = nil
  let catalog = newDhtIndex(sessionDir.expandTilde / "DHT Index.sqlite", options.indexEnabled,
                            options.indexExclusions)
  catalog.setCheckRate(options.indexChecksPerMinute)
  var activeNetwork: PreparedNetwork
  # This executor has no active transfers yet. List files are loaded once
  # here, then shared by reference. Subsequent imports use the worker pool.
  if not gRuntime.shutdownRequested.load(moAcquire):
    activeNetwork = startNetwork(options)
    catalog.configureIndex(indexConfig)
    if options.profile.requiresNetworkSetup or gWorkerNetwork.profile.error.len > 0:
      pushEvent(UiEvent(kind: uiConnection, torrentId: -1,
        connectionTask: ConnectionTask(operation: "startup"), text: gWorkerNetwork.profile.error))

  # Start periodic log flusher (batches disk writes every 500ms)
  when enableBridgeLog:
    discard spawn logFlushLoop()

  let transfers = newTransferCommands()
  var preview = MetadataPreview()
  var previewSource: string
  var playback = PlaybackService()
  discard spawn maintenanceLoop(transfers)

  var diagnostic: NatManager
  var checking: CpsVoidFuture
  var cmd: BridgeCommand
  let wake = newAsyncEvent()
  if gCmdPipeRead >= 0: armCommands(wake)
  logBridge "[CMD] Command processor ready"
  while true:
    # Clear before draining. An enqueue between drain and wait sets the
    # event and the subsequent wait will complete immediately.
    wake.clear()
    reset(cmd)
    var commands = gCommandQueue.drainAll()
    if commands.len == 0:
      if gCmdPipeRead < 0:
        await cpsSleep(10)
      else:
        await wake.wait()
      continue

    var requestedMap = -1
    var requestedPeers = -1
    # A CPS for-loop retains a second copy of this batch across idle waits.
    # Transfer ownership one command at a time, including imported filters.
    var cursor = 0
    while cursor < commands.len:
      cmd = move(commands[cursor])
      inc cursor
      # Swift no longer consumes these views or import reviews on quit.
      # Preserve edits, source checks, move commits and all in-flight I/O.
      if cmd.kind in {cmdReadPeers, cmdReadPieceMap, cmdReadPlayback, cmdValidateImports} and
          gRuntime.shutdownRequested.load(moAcquire): continue
      case cmd.kind
      of cmdConnection:
        if gRuntime.shutdownRequested.load(moAcquire) and
            cmd.connectionTask.operation notin ["ban", "unban", "set-trackers", "index-clear"]: continue
        if cmd.connectionTask.operation.startsWith("index-"):
          trackNetwork(catalog.indexRequest(indexConfig, cmd.connectionTask))
        elif cmd.connectionTask.operation == "apply-profile":
          trackNetwork(validateProfile(cmd.connectionTask))
        else:
          scheduleClientTask(cmd)
      of cmdApplyNetwork:
        # Stop new handshakes before retiring transfers. The UI preserves
        # queue intent and sends fresh starts after each stop acknowledgment.
        closePendingIncomingPeers()
        transfers.stopForNetworkChange(cmd.pauseIds)
        var retiring = networkJobs()
        retiring.add(catalog.stopIndex())
        if preview.current != nil or preview.swarmActive: retiring.add(preview.running)
        else: transfers.trackPreparation(preview.running)
        preview.retirePreview(previewSource)
        playback.withdrawRead()
        if playback.running != nil: retiring.add(playback.running)
        if checking != nil and not checking.finished:
          retiring.add(diagnostic.shutdown())
          retiring.add(checking)
        when declared(newDhtService):
          if gDht != nil:
            retiring.add(gDht.shutdown())
            gDht = nil
        await waitAll(retiring)
        reset(retiring)
        await retireSockets()
        preview = MetadataPreview()
        previewSource = ""
        playback = PlaybackService()
        diagnostic = nil
        checking = nil
        if gRuntime.shutdownRequested.load(moAcquire): continue
        transfers.applyRuntimeLimits(cmd)
        activeNetwork = activateProfile(cmd, activeNetwork)
        indexConfig = cmd.config
        catalog.enabled = cmd.catalogEnabled
        catalog.setCheckRate(cmd.catalogChecks)
        catalog.configureIndex(indexConfig)
        pushEvent(UiEvent(kind: uiConnection, connectionTask: cmd.connectionTask,
          text: gWorkerNetwork.profile.error))
      of cmdPreview:
        if gRuntime.shutdownRequested.load(moAcquire): continue
        previewSource = cmd.text
        preview.schedulePreview(cmd)
      of cmdReadPlayback:
        playback.schedulePlayback(cmd.text, cmd.boolParam, cmd.pausedMedia)
      of cmdReadMetadata, cmdReadVolume, cmdValidateImports:
        transfers.trackPreparation(readPausedMetadata(cmd, transfers.slots))

      of cmdReadPeers:
        if cmd.intParam != requestedPeers and cmd.intParam == gSelectedTorrentIdAtomic.load(moAcquire) and
            gVisibleDetails.load(moAcquire) == dmPeers:
          requestedPeers = cmd.intParam
          scheduleClientTask(cmd)
      of cmdReadPieceMap:
        # A burst of arrow-key navigation can arrive in one drain. Do not
        # queue obsolete reads behind the worker's client locks.
        if cmd.intParam != requestedMap and cmd.intParam == gSelectedTorrentIdAtomic.load(moAcquire) and
            gVisibleDetails.load(moAcquire) == dmPieceMap:
          requestedMap = cmd.intParam
          scheduleClientTask(cmd)

      of cmdAddTorrentFile, cmdResumeTorrent, cmdAddTorrentMagnet,
         cmdPauseTorrent, cmdRemoveTorrent, cmdSetFilePriority, cmdRecheckTorrent,
         cmdChangeLocation, cmdCommitLocation, cmdTransferPolicy, cmdStandby, cmdUndoCache:
        transfers.scheduleTransfer(move cmd)

      of cmdCheckRouter:
        if gRuntime.shutdownRequested.load(moAcquire): continue
        if gWorkerNetwork != nil and gWorkerNetwork.profile.constrained:
          pushEvent(UiEvent(kind: uiRouterCheck,
            text: "Router checks are off for this connection profile.\n" & localPeerSockets()))
        elif checking == nil or checking.finished:
          diagnostic = newNatManager()
          checking = checkRouterTask(diagnostic)

      of cmdSaveSettings:
        transfers.applyRuntimeLimits(cmd)
        if not gRuntime.shutdownRequested.load(moAcquire):
          let updateIndex = catalog.enabled != cmd.catalogEnabled or
            indexConfig.enableDht != cmd.config.enableDht or
            (when declared(DhtFeatures):
               indexConfig.dhtFeatures.disableScrape != cmd.config.dhtFeatures.disableScrape
             else: false) or
            indexConfig.encryptionMode != cmd.config.encryptionMode or
            indexConfig.maxPeers != cmd.config.maxPeers
          indexConfig = cmd.config
          catalog.enabled = cmd.catalogEnabled
          catalog.setCheckRate(cmd.catalogChecks)
          if updateIndex: catalog.configureIndex(indexConfig)
          updatePeerListeners(cmd)

      of cmdExecuteEffect:
        discard spawn executeEffectTask(BridgeEffectKind(cmd.intParam), cmd.text, runDesktopCommand)

      of cmdShutdown:
        # Stop all transfers first so teardown and tracker announces overlap.
        gClosingNetwork = true
        gCancelRelocations.store(true, moRelease)
        transfers.starts.clear()
        closePendingIncomingPeers()
        var runs = networkJobs()
        runs.add(catalog.stopIndex())
        transfers.expediteStops()
        if preview.current != nil: preview.current.requestFinalStop()
        preview.retirePreview("")
        if preview.running != nil: runs.add(preview.running)
        playback.withdrawRead()
        if playback.running != nil: runs.add(playback.running)
        # Detach the owners before stopping. A drain can resume synchronously
        # from stop(), and must not remove a client during table iteration.
        var endingClients: seq[tuple[id: int, client: TorrentClient, running: CpsVoidFuture]] = @[]
        for id, c in gClients:
          endingClients.add((id, c, gClientRuns.getOrDefault(id)))
        gClients.clear()
        gClientRates.clear()
        gClientMaps.clear()
        gClientRuns.clear()
        for ending in endingClients:
          ending.client.requestFinalStop()
          runs.add(publishFinalTransfer(ending.id, ending.client, ending.running))
        for stopping in transfers.stops.values:
          if cast[pointer](stopping) notin gNetworkTasks: runs.add(stopping)
        for preparing in transfers.preparations.values: runs.add(preparing)
        for writing in gMagnetWrites.values: runs.add(writing)
        when declared(newDhtService):
          if gDht != nil:
            runs.add(gDht.shutdown())
            gDht = nil
        # Stop any queued re-enable before the first shutdown suspension.
        # Gateway cleanup can overlap tracker announces and transfer I/O.
        runs.add(gPortMapping.stop())
        if checking != nil and not checking.finished:
          runs.add(diagnostic.shutdown())
          runs.add(checking)
        await waitAll(runs)
        # A published copy may still await a UI acknowledgement at quit.
        # Keep both copies unless a persisted revision authorized cleanup.
        for work in transfers.relocating.values: work.releaseFolders()
        transfers.relocating.clear()
        gPeerBudget.clearTransfers()
        await retireSockets()
        gPortMapping = nil
        gNatMgr = nil
        gWorkerNetwork = nil
        return

# ============================================================
# Process UI events from the event loop thread (runs on main thread)
# ============================================================

type ProcessResult = object
  hadEvents: bool
  selectedTorrentAffected: bool
  changedRows: seq[int]  # empty means the normal full snapshot when dirty

proc cancelSeedCheck(ts: var TorrentState): bool =
  if ts.goalCheck == nil: return true
  if ts.goalCheck.claimed.exchange(true, moAcquireRelease): return false
  ts.goalCheck = nil
  true

proc finishSeedCheck(ts: var TorrentState, evt: UiEvent): bool =
  if evt.seedCheck == nil or evt.seedCheck != ts.goalCheck: return
  ts.goalCheck = nil
  if not evt.boolParam:
    # Keep the last peer count visible, but the next healthy interval must
    # start with a report newer than any seen before this refusal arrived.
    ts.seedRejectedThrough = ts.seedSampleTime
    ts.healthySince = 0
    return
  if not ts.clientActive or ts.pausePending or ts.removalPending: return
  ts.policy.seedGoalMet = true
  ts.pausePending = true
  ts.queueAfterPause = false
  ts.lastSeedTick = 0
  true

proc invalidateSelection(ts: var TorrentState) =
  ts.spacePending = ts.progress < 1 and ts.seedSource.len == 0
  ts.wantedProgress = 0
  ts.wantedBytes = 0
  ts.wantedRemaining = 0

proc clearActivity(ts: var TorrentState) =
  discard ts.cancelSeedCheck()
  ts.goalCheck = nil
  ts.clientActive = false
  if gDetailTab == 0 and ts.id == gSelectedTorrentId: markDirty(dmSeedingReport)
  ts.seed = default(SeedInsights)
  ts.seedSampleTime = 0
  ts.seedRejectedThrough = 0
  ts.healthySince = 0
  ts.seedProtected = false
  ts.standby = default(DownloadStandby)
  # A resumed transfer may reuse this library ID and piece count.
  ts.mapCapturedAt = getMonoTime().ticks
  ts.trackerExchangeReport = ""
  if ts.selectionTicket != 0: ts.invalidateSelection()
  ts.clearSelectionTicket()
  ts.requests = ""
  ts.availability = ""
  ts.lastSeedTick = 0
  if ts.history != nil:
    ts.history.lastSample = 0
  ts.recentChecks = ""
  ts.agreement.pending = 0
  ts.agreement.pendingBytes = 0
  ts.openingSource = false
  ts.metadataPending = false
  ts.recheckPending = false
  ts.scan = (0, 0)
  ts.downloadRate = 0
  ts.uploadRate = 0
  ts.peerCount = 0
  ts.dhtNodeCount = 0
  ts.protocol = ProtocolSnapshot(isPrivate: ts.protocol.isPrivate)
  ts.eta = ""
  ts.peerSnapshotTime = 0
  gPeerSnapshots.del(ts.id)

proc applyTransfer(ts: var TorrentState, sample: TransferSample): bool {.discardable.} =
  # Each client starts fresh counters. Add absolute samples to a fixed base
  # so coalesced, repeated and final pause events all give the same result.
  if not sample.valid: return false
  let downloaded = ts.downloadedAtStart + sample.received
  let uploaded = ts.uploadedAtStart + sample.sent
  if ts.downloaded == downloaded and ts.uploaded == uploaded and
     ts.storedBytes == sample.stored and ts.agreement == sample.agreement: return false
  # Throughput estimates decay after traffic stops. Only new payload
  # counts as activity, even when the last sample arrives during a pause.
  if ts.downloaded < downloaded or ts.uploaded < uploaded:
    ts.lastActivity = epochTime()
  if ts.downloaded < downloaded:
    ts.standby.progressAt = peerSampleTime()
    ts.standby.grantedGrace = false
  if ts.uploaded < uploaded:
    ts.uploadCalendar.recordUpload(ts.uploaded, uploaded, calendarDay(now()))
  ts.downloaded = downloaded
  ts.uploaded = uploaded
  ts.storedBytes = sample.stored
  ts.agreement = sample.agreement
  true

proc applySelection(ts: var TorrentState, sample: UiEvent) =
  ts.spacePending = false
  ts.wantedBytes = sample.wantedBytes
  ts.wantedRemaining = sample.wantedRemaining
  ts.wantedProgress = sample.wantedProgress

proc refreshPausedSelection(ts: var TorrentState, restoring = false) =
  # Count each selected piece once, including boundaries shared with a
  # skipped file. A paused client has no live scheduler to report this.
  if ts.pieceLength <= 0 or ts.fileInfo.len == 0: return
  ts.spacePending = false
  let size = ts.pieceLength.int64
  let total = ts.totalSize.int64
  var offset, wanted, complete = 0'i64
  # A v1 torrent can mix a piece shared by adjacent files with a flagged
  # alignment gap later on. Total only real bytes and decide once per piece
  # whether any of its files were wanted. No bitmap or per-piece allocation.
  var current = -1
  var payload = 0'i64
  var selected = false
  template finishPiece() =
    if selected and current >= 0 and current < ts.pieceCount:
      wanted += payload
      if ts.progress >= 1 or (current < ts.pieceMapData.len and ts.pieceMapData[current] in verifiedCells):
        complete += payload
    selected = false
    payload = 0
  for i, file in ts.fileInfo:
    let stop = offset + file.length
    let enabled = i >= ts.filePriorities.len or ts.filePriorities[i] != "skip"
    while offset < stop:
      let pi = int(offset div size)
      if pi != current:
        finishPiece()
        current = pi
      let chunk = min(stop - offset, size - (offset mod size))
      payload += chunk
      selected = selected or enabled
      offset += chunk
      # Only the two edges of a skipped file can share a wanted piece.
      if not enabled and stop - offset > size: offset = (stop - 1) div size * size
    if i < ts.filePads.len: offset += ts.filePads[i]
  finishPiece()
  # A quit before the final pause acknowledgement can leave the aggregate
  # selection intact with no bitset. Lazy metadata loading must preserve it.
  # Never reuse these totals after a priority edit, even for equal sizes.
  if restoring and ts.pieceMapData.len == 0 and wanted > 0 and wanted < total and
      ts.progress < 1 and ts.wantedBytes == wanted.float and
      ts.wantedRemaining >= 0 and ts.wantedRemaining <= ts.wantedBytes and
      abs(ts.wantedProgress * ts.wantedBytes + ts.wantedRemaining - ts.wantedBytes) < 1:
    return
  # Old sessions lack the bitset. Whole-torrent progress is still known.
  if wanted == total and ts.pieceMapData.len == 0:
    complete = int64(round(ts.progress * ts.totalSize))
  ts.wantedBytes = wanted.float
  ts.wantedRemaining = (wanted - complete).float
  ts.wantedProgress = if wanted > 0: complete.float / wanted.float else: 0.0

proc refreshTransferStatus(ts: var TorrentState) =
  # A recheck can move in either direction. A selected subset is not a seed.
  if ts.progress >= 1:
    ts.status = tsSeeding
    if ts.completedDate.len == 0: ts.completedDate = formatTimestamp(epochTime())
  else:
    ts.completedDate = ""
    if ts.pieceCount > 0 and ts.wantedBytes == 0:
      ts.status = tsIdle
    elif ts.wantedBytes > 0 and ts.wantedRemaining == 0:
      ts.status = tsSelected
    else:
      ts.status = tsDownloading
  ts.eta = if ts.status == tsDownloading and ts.wantedRemaining > 0:
             formatEta(ts.wantedRemaining, ts.downloadRate)
           else: ""

proc releaseRemountedSource(ts: TorrentState) =
  if ts.location != nil and ts.location.remountedSource.len > 0 and
      gPathOwners.getOrDefault(ts.location.remountedSource, -1) == ts.id:
    gPathOwners.del(ts.location.remountedSource)

proc handoffDuplicate(owner, candidate: int) =
  # Keep the retiring owner's keys reserved until its final write drains.
  # A single locked claim transfers both hybrid keys before releaseHash.
  let row = findTorrentById(candidate)
  if row != nil and not row.removalPending:
    discard claimLayout(row.infoHash, row.hashV1, row.hashV2, candidate, replacing = owner)

proc forgetTorrent(idx: int, replacement = -1) =
  let id = gTorrents[idx].id
  if gRuntime.edits.cancelRemoval(id): markDirty(dmLibraryState)
  if gRuntime.duplicate != nil and gRuntime.duplicate.id == id:
    gRuntime.duplicate = nil
    gRuntime.addError = "The saved transfer was removed. Review the source again."
    markDirty(dmLibraryState or dmDialogs)
  gTorrents[idx].releaseRemountedSource()
  gRuntime.activeLocations.excl(id)
  let position = gTorrents[idx].policy.position
  var candidate: int
  if gRuntime.pendingDuplicates.pop(id, candidate): handoffDuplicate(id, candidate)
  releaseHash(id)
  if gTorrents[idx].torrentFilePath.len > 0:
    gPathOwners.del(gTorrents[idx].torrentFilePath)
  gTorrents.delete(idx)
  for row in gTorrents.mitems:
    if row.policy.position > position: dec row.policy.position
  gPeerSnapshots.del(id)
  if gSelectedTorrentId == id:
    gSelectedTorrentId = if findTorrentIdx(replacement) >= 0: replacement else: -1
    gSelectedTorrentIdAtomic.store(gSelectedTorrentId, moRelease)
    gDetailTab = 0
    gVisibleDetails.store(0, moRelease)
    markDirty(dmSelection or dmDetails)
  if replacement >= 0: showNotice("Already in library")
  markDirty(dmTorrents or dmStatus)

proc failVolumeCheck(ts: var TorrentState, problem: string) =
  # With no established identity, a matching folder name alone must never
  # cause an automatic restart. Keep the source for retry or relinking.
  ts.volumePending = false
  ts.waitForVolume = false
  ts.paused = true
  ts.status = tsPaused
  ts.errorText = problem
  inc ts.metadataGeneration
  ts.metadataRequested = false

proc adoptLocationCandidate(ts: var TorrentState, change: LocationChange) =
  # Only the live row tracks queue changes since the copy was published.
  change.candidate.policy = ts.policy
  if change.remountedSource.len > 0:
    gPathOwners.del(ts.torrentFilePath)
    gPathOwners[change.remountedSource] = ts.id
  ts = move change.candidate[]

proc markWaiting(ts: var TorrentState)
proc failConnectionRequests(issue: string)

proc reportWorkerFailure(message: string) =
  # Never queue work to an exited reactor. Keep the handle for the normal
  # shutdown join. Unacknowledged pause and remove requests stay durable.
  if gRuntime.shuttingDown or gRuntime.workerError.len > 0: return
  let reason = if message.len > 0: " (" & message & ")" else: ""
  gRuntime.workerError = "Transfer service stopped" & reason & ". Quit and reopen Swell."
  if gRuntime.edits.cancelRemoval(-1): markDirty(dmLibraryState)
  for owner, candidate in gRuntime.pendingDuplicates:
    handoffDuplicate(owner, candidate)
    releaseHash(owner)
  gRuntime.pendingDuplicates.clear()
  failConnectionRequests(gRuntime.workerError)
  gRuntime.waitingLocations.clear()
  gRuntime.activeLocations.clear()
  if gRuntime.folderDraft != nil:
    gRuntime.folderDraft = nil
    gRuntime.settingsError = gRuntime.workerError
    markDirty(dmFolderReply)
  for ts in gTorrents.mitems:
    if ts.volumePending: ts.failVolumeCheck(gRuntime.workerError)
    let change = ts.location
    if change == nil and not ts.clientActive and not ts.pausePending: continue
    if change != nil:
      ts.releaseRemountedSource()
      ts.location = nil
      if change.candidate != nil:
        # A committed worker may already have removed the originals before
        # its acknowledgement could reach us. The published target is safe.
        ts.adoptLocationCandidate(change)
    if ts.clientActive or ts.pausePending:
      # There is no longer a worker to send a verified-only stop snapshot.
      ts.storedBytes = round(ts.progress * ts.totalSize)
      ts.pieceStrip.keepVerified(ts.pieceCount)
      if ts.pieceMapData.len == 0 and ts.pieceStrip.isExactStrip(ts.pieceCount):
        ts.pieceMapData = ts.pieceStrip
      for cell in ts.pieceMapData.mitems:
        if cell notin verifiedCells: cell = '0'
      if ts.pieceMapData.len == ts.pieceCount and ts.verifiedPieces in 1..<ts.pieceCount:
        ts.verifiedSnapshot = packVerifiedPieces(ts.pieceMapData)
    clearActivity(ts)
    if ts.pausePending or change != nil:
      # A preemption or drive stop must still resume after a restart. A
      # published replacement no longer needs to wait for the old drive.
      let resume = if change != nil: change.resume else: ts.queueAfterPause
      let waiting = if change != nil: change.candidate == nil and change.previousStatus == tsWaiting
                    else: ts.waitForVolume
      ts.pausePending = false
      ts.queueAfterPause = false
      ts.waitForVolume = false
      ts.paused = not resume
      ts.status = if resume: tsQueued else: tsPaused
      ts.errorText = ""
      if resume and waiting: ts.markWaiting()
    else:
      ts.status = tsError
      ts.errorText = gRuntime.workerError
  gStatusDownRate = 0
  gStatusUpRate = 0
  gStatusDhtNodes = 0
  markDirty(dmTorrents or dmDetails or dmStatus)

when not declared(DownloadReservation):
  proc legacyMoveInProgress(): bool =
    # Engines without live folder claims cannot exclude a late magnet
    # resolving into a folder while the worker is removing its originals.
    for row in gTorrents:
      if row.location != nil:
        showNotice("Wait for the folder change to finish before starting a transfer.")
        return true

proc resumeTransfer(ts: var TorrentState, standby = false): bool =
  # Guard every path into the worker, including a retired standby probe.
  if ts.policy.heldUntil(gRuntime.bandwidthChoices) > 0 or driveBlocked(ts): return false
  when not declared(DownloadReservation):
    if legacyMoveInProgress(): return false
  var cmd = startCommand(ts, resume = true)
  cmd.startInStandby = standby
  if not enqueueCommand(move cmd): return false
  ts.probeRetiredAt = 0
  ts.standby = DownloadStandby(yielded: standby, since: peerSampleTime())
  if gRuntime.addingId == ts.id: showNotice("")
  inc ts.metadataGeneration
  ts.metadataRequested = false
  ts.recentChecks = ""
  ts.openingSource = true
  ts.errorText = ""
  ts.paused = false
  ts.queueAfterPause = false
  ts.waitForVolume = false
  ts.status = tsDownloading
  ts.clientActive = true
  true

include ./queue_bridge
include ./drive_management

proc finishVolumeCheck(ts: var TorrentState, evt: UiEvent): bool =
  if not ts.volumePending or ts.removalPending or ts.downloadDir != evt.downloadDir: return
  result = true
  if evt.text.len > 0:
    ts.failVolumeCheck(evt.text)
    return
  ts.volumePending = false
  if ts.downloadDir.expandTilde.normalizedPath == gDownloadDir.expandTilde.normalizedPath:
    if gRuntime.defaultVolumeId.len == 0:
      gRuntime.defaultVolumeId = evt.volumeId
    elif gRuntime.defaultVolumeId != evt.volumeId:
      # Another admission established the default's identity first.
      ts.volumeId = gRuntime.defaultVolumeId
      if not ts.paused: ts.markWaiting()
      return
  ts.volumeId = evt.volumeId
  if evt.text2.len > 0: ts.downloadDir = evt.text2

proc adoptPieceMap(ts: var TorrentState, evt: var UiEvent) =
  ts.pieceMapData = move evt.pieceMapData
  ts.pieceStrip = move evt.pieceStrip
  ts.recentChecks = move evt.recentChecks
  ts.availability = ""
  ts.requests = ""

proc observeSwarm(ts: var TorrentState, evt: UiEvent): uint32 =
  ## A later snapshot may replace a row, but it must never hide an interval
  ## with no complete copies, no useful source or no fresh observations.
  let stamp = evt.peerSnapshotTime
  if evt.kind != uiProgress or stamp < ts.seedSampleTime: return
  let gap = stamp <= 0 or stamp - ts.seedSampleTime > ObservationLifetime
  if gap or evt.seed.copiesForDisplay < ts.policy.seedHealthyCopies:
    ts.healthySince = 0
  if ts.goalCheck != nil and (gap or
      (ts.goalCheck.minimum > 0 and evt.seed.copiesForDisplay < ts.goalCheck.minimum)):
    discard ts.cancelSeedCheck()
  if ts.standby.yielded and (gap or not evt.seed.sampled or evt.seed.readyPeers == 0):
    ts.standby.readySince = 0
    if ts.standby.ready and (gap or (not evt.seed.usableWebSeed and evt.seed.retryPeers == 0)):
      ts.standby.ready = false
      gRuntime.queueRetry = true
  ts.seedSampleTime = stamp
  if ts.seed == evt.seed: return
  if ts.seed.copiesForDisplay != evt.seed.copiesForDisplay: result = dmTorrents
  ts.seed = evt.seed
  if ts.id == gSelectedTorrentId and gDetailTab == 0: markDirty(dmSeedingReport)

proc applyPeerRead(ts: var TorrentState, evt: var UiEvent): uint32 =
  # A tab read may overtake a progress sample. Apply the whole group or
  # none of it. Engine rates in floatParam/floatParam2 still belong to the
  # original chart timestamp, even if the worker has processed more bytes.
  let stamp = evt.peerSnapshotTime
  # A tab preview samples rates only. Do not lose the last complete swarm
  # observation when that lightweight read overtakes the progress event.
  result = ts.observeSwarm(evt)
  if stamp < ts.peerSnapshotTime: return
  ts.peerSnapshotTime = stamp
  let details = evt.kind == uiPeers or evt.snapshotMask == dmPeers
  let count = if details: evt.peerSnapshot.len else: evt.intParam2
  let down = if stamp > 0: evt.liveDown else: evt.floatParam
  let up = if stamp > 0: evt.liveUp else: evt.floatParam2
  if ts.downloadRate != down or ts.uploadRate != up:
    ts.downloadRate = down
    ts.uploadRate = up
    ts.eta = if ts.status == tsDownloading and ts.wantedRemaining > 0:
               formatEta(ts.wantedRemaining, down)
             else: ""
    result = dmTorrents or dmStatus
  if ts.peerCount != count or ts.protocol.utpPeers != evt.protocol.utpPeers or
      ts.protocol.webTorrentPeers != evt.protocol.webTorrentPeers or
      ts.protocol.tcpPeers != evt.protocol.tcpPeers or
      ts.protocol.holepunchActive != evt.protocol.holepunchActive:
    ts.peerCount = count
    ts.protocol.utpPeers = evt.protocol.utpPeers
    ts.protocol.tcpPeers = evt.protocol.tcpPeers
    ts.protocol.webTorrentPeers = evt.protocol.webTorrentPeers
    ts.protocol.holepunchActive = evt.protocol.holepunchActive
    result = result or dmTorrents
  if details:
    gPeerSnapshots[ts.id] = move evt.peerSnapshot
    result = result or dmPeers
  elif ts.id in gPeerSnapshots:
    # Never present an old peer list with a more recent background row.
    gPeerSnapshots.del(ts.id)
    result = result or dmPeers

proc currentMapSample(ts: TorrentState, evt: UiEvent): bool {.inline.} =
  evt.mapCapturedAt == 0 or evt.mapCapturedAt >= ts.mapCapturedAt

proc applyMapSample(ts: var TorrentState, evt: var UiEvent): uint32 =
  # Selection always publishes all three fields. Between selections a
  # block request should not retransmit every piece or every peer count.
  if evt.kind == uiProgress and evt.totalPieces == 0: return
  if not currentMapSample(ts, evt): return
  if evt.mapCapturedAt != 0: ts.mapCapturedAt = evt.mapCapturedAt
  if evt.pieceMapData.len > 0:
    if evt.kind == uiPieceMap and evt.pieceMapData.isExactStrip(ts.pieceCount) and
        ts.pieceStrip != evt.pieceMapData:
      # For short transfers the strip is also the authoritative full map.
      # A direct read can be newer than the last progress sample.
      ts.pieceStrip = evt.pieceMapData
      result = result or dmTorrents or dmPieceCells
    if evt.pieceMapData != ts.pieceMapData:
      ts.pieceMapData = move evt.pieceMapData
      result = result or dmPieceCells
  elif evt.totalPieces > 0 and ts.clientActive:
    # No exact map in this sample. Discard any older full copy instead of
    # guessing the positions from an aggregate strip.
    ts.pieceMapData = ""
  # A worker may have captured the overlay before suspension. Keep the
  # progress cells for drive checks but never restore stale swarm data.
  if libraryCovered: return
  # An off-tab progress sample often has no overlay. It must not erase the
  # last swarm snapshot or a fresher direct read. Release oversized off-tab
  # copies when the working set shrinks as more transfers become active.
  let hasCounts = evt.kind == uiPieceMap or evt.snapshotMask == dmPieceMap or
                  evt.availability.len > 0
  if (hasCounts or (evt.mapWarmBudget > 0 and ts.availability.len > evt.mapWarmBudget)) and
      ts.availability != evt.availability:
    ts.availability = move evt.availability
    result = result or dmPieceAvailability
  if ts.requests != evt.requests:
    ts.requests = move evt.requests
    result = result or dmPieceRequests

proc adoptVerifiedTotals(ts: var TorrentState, evt: var UiEvent) =
  ts.progress = evt.floatParam
  ts.verifiedPieces = evt.intParam3
  ts.verifiedSnapshot = move evt.verifiedSnapshot
  # A small magnet may finish before its first periodic sample.
  if evt.totalPieces > 0:
    ts.pieceCount = evt.totalPieces
    ts.pieceLength = evt.pieceLength
    ts.totalSize = evt.floatParam6
    if evt.text2.len > 0: ts.name = move evt.text2
  applySelection(ts, evt)

proc adoptStoppedPieces(ts: var TorrentState, evt: var UiEvent) =
  # An interrupted initial scan has no authoritative layout. Keep the
  # preceding verified snapshot intact in that case.
  if evt.protocol.isPrivate: ts.rememberPrivate(evt)
  if evt.pieceMapData.len == 0: return
  adoptPieceMap(ts, evt)
  ts.fileProgress = move evt.fileProgress
  applyTransfer(ts, evt.transfer)
  adoptVerifiedTotals(ts, evt)
  if ts.fileInfo.len == 0: ts.fileInfo = move evt.fileInfo
  ts.adoptLayout(evt)
  if ts.filePriorities.len == 0: ts.filePriorities = move evt.filePriorities

proc completeUndoRemoval(i: int, evt: var UiEvent) =
  let ts = addr gTorrents[i]
  for edit in gRuntime.edits.stack:
    if edit.kind != editRemove or edit.resolved or edit.target != ts.id: continue
    # The final snapshot can identify a private magnet before its first disk scan.
    ts[].adoptStoppedPieces(evt)
    var w = initJsonWriter()
    w.writeSessionRow(i, removing = true, wasPaused = edit.wasPaused)
    if not gRuntime.edits.finishRemoval(ts.id, w.finish(), move evt.undoCache):
      showNotice("Transfer removed. Its metadata was too large to keep for undo.")
    markDirty(dmLibraryState)
    return

proc canForgetUnavailableFile(ts: TorrentState): bool =
  # A failed open or missing drive can leave a library entry with no
  # client to stop. Never stat the missing path on the main thread.
  # Magnets still have worker-owned cache writes to serialize.
  if ts.torrentFilePath.len == 0 or ts.magnetUri.len > 0 or
      ts.clientActive or ts.pausePending or ts.removalPending or
      ts.openingSource or ts.recheckPending or ts.volumePending or ts.location != nil: return false
  if ts.status notin {tsWaiting, tsError} and
      not (ts.status == tsPaused and ts.errorText.len > 0): return false
  # A duplicate awaiting a previous owner's stop can look like a paused
  # source. Leave both sides on the normal serialized handoff path.
  for owner, candidate in gRuntime.pendingDuplicates:
    if ts.id == owner or ts.id == candidate: return false
  true

proc locationCandidate(ts: TorrentState, evt: var UiEvent): ref TorrentState =
  # Never copy verification from another volume, even for a successful
  # physical move. Missing or externally modified files can change the map.
  new(result)
  result[] = ts
  result.location = nil
  # A checked relink repairs the current folder without losing a captured
  # completion route. Other manual changes choose a new final folder.
  if ts.location == nil or not ts.location.relinkExisting:
    result.completion = nil
  elif ts.location.remountedSource.len > 0:
    result.torrentFilePath = ts.location.remountedSource
  result.downloadDir = evt.downloadDir
  result.volumeId = evt.volumeId
  result.allocatedBytes = 0
  result.waitForVolume = false
  result[].adoptLayout(evt)
  result.errorText = ""
  adoptPieceMap(result[], evt)
  result.verifiedSnapshot = move evt.verifiedSnapshot
  result.fileProgress = move evt.fileProgress
  if result.filePriorities.len == 0: result.filePriorities = move evt.filePriorities
  result.verifiedPieces = evt.intParam3
  result.storedBytes = evt.transfer.stored
  result.progress = evt.floatParam
  result.agreement = AgreementSample()
  result.wantedProgress = 0
  result.wantedRemaining = result.wantedBytes
  if evt.totalPieces > 0:
    result.name = evt.text2
    result.totalSize = evt.floatParam6
    result.pieceCount = evt.totalPieces
    result.pieceLength = evt.pieceLength
    result.fileInfo = move evt.fileInfo
  if result.progress < 1:
    result.completedDate = ""
  elif result.completedDate.len == 0:
    result.completedDate = formatTimestamp(epochTime())
  result[].refreshPausedSelection()

proc finishLocationChange(ts: var TorrentState, evt: UiEvent) =
  gRuntime.activeLocations.excl(ts.id)
  let change = ts.location
  if change == nil: return
  let accepted = evt.boolParam and change.candidate != nil
  if not accepted: ts.releaseRemountedSource()
  ts.location = nil
  if accepted:
    ts.adoptLocationCandidate(change)
    showNotice(if evt.text.len > 0: evt.text else: "Download folder changed for " & ts.name)
  else:
    if change.automatic:
      ts.reportCompletionIssue(evt.text)
    else:
      let reason = if change.relinkIssue.len > 0: change.relinkIssue else: evt.text
      let problem = "Could not change the download folder — " & reason
      ts.errorText = problem
      showNotice(problem)
  if change.relinkExisting and not accepted:
    # A failed relink must not recreate data in a vacated source directory.
    ts.waitForVolume = false
    ts.paused = true
    ts.status = tsPaused
  elif change.resume and (accepted or change.wasActive):
    if not ts.requestQueueStart():
      ts.status = tsPaused
      ts.paused = true
      ts.errorText = gStatusText
  elif change.resume and change.previousStatus == tsQueued:
    ts.status = tsQueued
    ts.paused = false
  elif change.resume and change.previousStatus == tsWaiting:
    ts.markWaiting()
  elif change.resume:
    ts.status = tsError
    ts.paused = false
  else:
    ts.status = tsPaused
    ts.paused = true

proc admitLocationChanges() =
  # One job can be copying while another saves or verifies. Keep only the
  # stable ID and requested destination for the rest. In particular, never
  # hold a separate list of every occupied folder for every selected row.
  while gRuntime.waitingLocations.len > 0 and gRuntime.activeLocations.len < LocationSlots and
      not gRuntime.shuttingDown and gCommandQueue.count.load(moAcquire) < MailboxMaxCapacity:
    let id = gRuntime.waitingLocations.popFirst()
    let ts = findTorrentById(id)
    if ts == nil or ts.location == nil or ts.location.pending == nil: continue
    let request = move ts.location.pending
    # Include paused owners and pending destinations. The engine's live
    # reservations also cover magnets resolving during the copy.
    for other in gTorrents:
      if other.id == id or other.name.len == 0: continue
      if other.downloadDir.len > 0:
        request.occupied.add(other.downloadDir.expandTilde / other.name)
      if other.location != nil:
        request.occupied.add(other.location.target / other.name)
    var cmd = startCommand(ts[])
    cmd.kind = cmdChangeLocation
    cmd.metadataGeneration = ts.location.ticket
    if ts.location.remountedSource.len > 0: cmd.text = ts.location.remountedSource
    if request.relinkExisting:
      request.expectedPieces = if ts.progress >= 1: ts.pieceCount else: ts.verifiedPieces
      request.completeSelection = ts[].selectionFinished
      request.verified = if ts.pieceMapData.len > 0: packVerifiedPieces(ts.pieceMapData)
                         else: ts.verifiedSnapshot
    cmd.magnetSource = ts.magnetUri
    cmd.location = request
    if enqueueCommand(move cmd):
      gRuntime.activeLocations.incl(id)
      ts.location.phase = "preparing"
    else:
      ts[].releaseRemountedSource()
      ts.location = nil
      if request.automatic: ts[].reportCompletionIssue(gStatusText)
      else: ts.errorText = gStatusText
    markDirty(dmTorrents or dmStatus)

include ./connection_bridge

proc effectiveTiers(ts: TorrentState): seq[seq[string]] =
  if ts.connections.overrideTrackers: return ts.connections.tiers
  if ts.trackerTiers.len > 0: return ts.trackerTiers
  if ts.announceUrls.len > 0: return originalTiers("", @[ts.announceUrls])

proc dropDuplicate() =
  if gRuntime.duplicate != nil:
    gRuntime.duplicate = nil
    markDirty(dmLibraryState)

proc sameDuplicate(offer: DuplicateOffer, ts: TorrentState): bool =
  # A path or one exact topic may match before the existing transfer's
  # metadata is known. Bind every supplied identity before any mutation.
  (offer.key.len == 0 or offer.key == ts.infoHash) and
    (offer.expectedV1.len == 0 or offer.expectedV1 in [ts.infoHash, ts.hashV1]) and
    (offer.expectedV2.len == 0 or offer.expectedV2 in [ts.infoHash, ts.hashV2])

proc verifiedDuplicate(offer: DuplicateOffer, ts: TorrentState): bool =
  ts.infoHash.len > 0 and ts.pieceCount > 0 and ts.fileInfo.len > 0 and
    not ts.metadataPending and not ts.openingSource and offer.sameDuplicate(ts)

proc refreshDuplicate(ts: TorrentState) =
  let offer = gRuntime.duplicate
  if offer == nil or offer.id != ts.id: return
  if offer.key.len == 0: offer.key = ts.infoHash
  offer.verified = offer.verifiedDuplicate(ts)
  offer.privateSource = offer.privateSource or ts.protocol.isPrivate
  if offer.privateSource: offer.proposed.setLen(0)
  offer.proposeTiers(ts.effectiveTiers)
  inc gRuntime.duplicateTicket
  offer.ticket = gRuntime.duplicateTicket
  markDirty(dmLibraryState)

proc finishDuplicate(evt: UiEvent, original: int): bool =
  let index = findTorrentIdx(evt.torrentId)
  if index < 0 or original == evt.torrentId: return
  let row = addr gTorrents[index]
  if row.location != nil or (evt.text3.len > 0 and row.infoHash.len > 0 and
      cmpIgnoreCase(row.infoHash, evt.text3) != 0 and cmpIgnoreCase(row.infoHash, evt.hashV1) != 0 and
      cmpIgnoreCase(row.infoHash, evt.hashV2) != 0): return
  if row.removalPending:
    # Honor an explicit removal, but leave cache ownership in place until
    # its own stop finishes. No duplicate should become an undo snapshot.
    if gRuntime.edits.cancelRemoval(row.id): markDirty(dmLibraryState)
    return
  # The previously reported owner could be gone, replaced or still
  # draining. Recheck all authenticated keys before discarding this source.
  let owner = if evt.kind == uiDuplicate and evt.text3.len > 0:
                claimLayout(evt.text3, evt.hashV1, evt.hashV2, row.id)
              else: original
  let prior = findTorrentById(owner)
  if prior != nil and prior.id != row.id:
    if not prior.removalPending:
      forgetTorrent(index, prior.id)
      return true
    let waiting = findTorrentById(gRuntime.pendingDuplicates.getOrDefault(owner, -1))
    if waiting != nil and waiting.id != row.id and not waiting.removalPending:
      forgetTorrent(index, waiting.id)
      return true
  if row.infoHash.len == 0: row.infoHash = evt.text3
  if evt.hashV1.len > 0: row.hashV1 = evt.hashV1
  if evt.hashV2.len > 0: row.hashV2 = evt.hashV2
  if evt.protocol.isPrivate: row[].rememberPrivate(evt)
  if prior != nil and prior.removalPending:
    if gRuntime.workerError.len > 0: handoffDuplicate(owner, row.id)
    else: gRuntime.pendingDuplicates[owner] = row.id
  # A resolving magnet may still have a client. Join that stop before a
  # retry. A duplicate found during opening never started a client.
  if evt.kind == uiDuplicate and evt.boolParam and row.clientActive and
      not row.pausePending and not gRuntime.shuttingDown:
    discard queuePause(@[row.id], critical = true)
  row[].clearActivity()
  row.paused = true
  row.status = tsPaused
  row.queueAfterPause = false
  row.waitForVolume = false
  row.metadataRequested = false
  inc row.metadataGeneration
  row.errorText = "The other copy was removed. Resume to retry this source."
  if not gRuntime.shuttingDown:
    markDirty(dmTorrents)
    row[].refreshDuplicate()
    showNotice(row.errorText)
  true

proc requestPausedMetadata(allowUnknownMagnet = true)
proc requestInactiveMetadata(ts: ptr TorrentState, allowUnknownMagnet: bool)

proc processUiEvents(indexedUpdates = false, seedClock = -1.0, drain = true): ProcessResult =
  ## Run main-thread housekeeping and, when due, drain the event queue.
  ## Returns whether events occurred and whether the selected torrent was affected.
  ## Lock-free — uses atomic-exchange batch drain + atomic dirty flag.
  var handledAny = false
  let originalSelection = gSelectedTorrentId
  var selectedAffected = false
  var sessionChanged = false
  var slotsChanged = false
  var eventDirtyMask = 0'u32
  var canPatch = indexedUpdates and gTorrents.len > 1 and
    gRuntime.publishedCount == gTorrents.len and (gDirtyMask and dmTorrents) == 0
  var rows: seq[int]
  var reviewedVolumes: seq[int]
  var drainRounds = 0
  while drain and drainRounds < 3:
    drainRounds += 1
    var events = gEventQueue.drainAll()
    let wasDirty = gDirty.exchange(false, moAcquireRelease)
    if events.len == 0 and not wasDirty:
      break

    # Only the last row, file list and peer snapshot need to be rendered.
    # Keep the original scalar readings when a poll drains several seconds.
    var lastProgressIdx: Table[int, int]  # torrentId -> last index in events
    for i in 0 ..< events.len:
      if events[i].kind == uiProgress:
        lastProgressIdx[events[i].torrentId] = i

    handledAny = true
    for i in 0 ..< events.len:
      # A magnet's initial file metadata is sent once. Preserve that event
      # even when another progress sample has already arrived.
      if events[i].kind == uiProgress and events[i].fileInfo.len == 0 and events[i].trackerChanges.len == 0 and
         i != lastProgressIdx.getOrDefault(events[i].torrentId, i):
        let index = findTorrentIdx(events[i].torrentId)
        if index >= 0 and not gTorrents[index].paused:
          if gTorrents[index].observeSwarm(events[i]) != 0:
            eventDirtyMask = eventDirtyMask or dmTorrents
            if canPatch: rows.add(index)
          if events[i].metrics.available: gTorrents[index].recordActivity(events[i])
        continue
      let evt = addr events[i]
      # Priorities and the Pieces tab still need the count after adopting the layout.
      let layoutCount = evt.fileInfo.len
      # Throughput, tracker and peer updates don't affect queue admission.
      # Re-sorting a large queue on each of them steals time from scrolling.
      if evt.kind in {uiTorrentPaused, uiClientError, uiTorrentRemoved, uiDuplicate,
                      uiLocationFinished, uiCompleted, uiStopped, uiRechecked,
                      uiPausedMetadata, uiClientReady, uiVolumeChecked}:
        slotsChanged = true
      var dirtyForEvent = case evt.kind
        of uiStandby, uiUndoCache, uiSeedCheck: 0'u32
        of uiConnection, uiNetworkReady: dmConnectionReply
        of uiClientReady, uiPausedMetadata: dmTorrents or dmFiles or dmTrackers or dmPieceMap
        of uiMagnetTrackers: dmTorrents or dmTrackers
        of uiVolumeChecked, uiClientError, uiAutoPausing, uiTorrentPaused, uiRechecking, uiRechecked,
           uiTorrentStarted, uiCompleted,
           uiError, uiStopped: dmTorrents or dmStatus
        of uiInfo, uiSessionWrite, uiEffectFinished: dmStatus
        of uiWorkerError, uiLocationFinished: dmTorrents or dmDetails or dmStatus
        of uiLocationProgress, uiLocationPrepared: 0'u32
        of uiTrackerResponse: dmTorrents or dmTrackers or dmStatus
        of uiProgress, uiPieceMap, uiPeers, uiCheckProgress, uiPeerConnected, uiPeerDisconnected: 0'u32
        of uiTorrentRemoved, uiDuplicate: dmTorrents or dmStatus
        of uiNatStatus, uiRouterCheck: dmNat
        of uiAllocation, uiSelectionApplied, uiReactorLag: 0'u32
        of uiImportsChecked: dmCheckedImports
        of uiPreview: dmPreview
        of uiSwarm: dmSwarm
        of uiPlayback: dmPlayback
      if evt.kind in {uiClientReady, uiClientError, uiTorrentRemoved, uiTorrentPaused} and
         gRuntime.addingId == evt.torrentId and gRuntime.addingId >= 0:
        showNotice("")
      if evt.kind in {uiClientError, uiTorrentRemoved, uiTorrentPaused, uiStopped, uiDuplicate} and
         gRuntime.noticeTorrentId == evt.torrentId and evt.torrentId >= 0:
        showNotice("")
      case evt.kind
      of uiReactorLag:
        if gRuntime.sampling.deadline > 0: inc gRuntime.sampling.lateTimers
        networkEvent("sampling", "Network timer ran " &
          formatFloat(evt.floatParam - 1, ffDecimal, 1) & " s late.", "warning")
      of uiNetworkReady:
        if submitNetwork(evt[]): sessionChanged = true
        else: continue
        dirtyForEvent = dmTorrents or dmStatus
        canPatch = false
      of uiConnection:
        let changed = finishConnection(evt[])
        if (changed and dmTrackers) != 0 and gRuntime.duplicate != nil:
          let row = findTorrentById(evt.torrentId)
          if row != nil: row[].refreshDuplicate()
        if evt.connectionTask != nil and evt.connectionTask.operation in ["startup", "apply-profile", "apply-protocols"]:
          slotsChanged = true
          canPatch = false
        if changed != 0:
          sessionChanged = true
          dirtyForEvent = dirtyForEvent or changed
      of uiImportsChecked:
        rememberImports(evt.imports)
        continue
      of uiVolumeChecked:
        if evt.torrentId == DriveTaskId:
          finishDriveTask(evt[])
          continue
        if evt.torrentId < 0:
          finishFolderSettings(evt[])
          continue
        let ts = findTorrentById(evt.torrentId)
        if ts == nil or not ts[].finishVolumeCheck(evt[]): continue
        if ts.status == tsQueued and not ts.paused and
            (ts.torrentFilePath.len > 0 or ts.inspectMagnetAfterVolume):
          reviewedVolumes.add(ts.id)
        ts.inspectMagnetAfterVolume = false
        if evt.text.len > 0: showNotice(evt.text, torrentId = ts.id)
        sessionChanged = true
      of uiSwarm:
        if evt.metadataGeneration != gRuntime.previewGeneration: continue
        # A late count must never replace a file selection's hash binding.
        gRuntime.addPreviewSource = evt.text
        gRuntime.addSwarmJSON = move evt.text2
      of uiPreview:
        if evt.metadataGeneration != gRuntime.previewGeneration: continue
        gRuntime.addPreviewSource = evt.text
        gRuntime.addPreviewJSON = evt.text2
        gRuntime.addPreviewError = evt.text3
        gRuntime.previewHash = evt.expectedLayout
        gRuntime.previewAliases = (evt.hashV1, evt.hashV2)
        gRuntime.previewTrackers = move evt.trackerTiers
        gRuntime.previewPrivate = evt.protocol.isPrivate
        if evt.protocol.isPrivate:
          gRuntime.indexExclusions.excludePrivate(evt.expectedLayout, evt.hashV1, evt.hashV2)
          if evt.freshPrivateMagnet and evt.expectedLayout.len > 0 and evt.text3.len == 0:
            gRuntime.reviewedPrivateMagnets.incl(sha256(evt.text))
      of uiPlayback:
        gRuntime.previewResult = move evt.text
        gRuntime.previewBinary = evt.boolParam
      of uiSelectionApplied:
        let ts = findTorrentById(evt.torrentId)
        if ts != nil and evt.intParam == ts.selectionTicket and evt.intParam > 0 and not ts.selectionConfirmed:
          if evt.text.len == 0:
            ts[].selectionApplied(evt.intParam)
          elif not ts.pausePending and ts.clientActive and not ts.removalPending:
            # Keep the new intent for a clean resume. Never treat a failed
            # disk promotion as an acknowledgement for a different edit.
            if queuePause(@[ts.id], critical = true):
              showNotice("Could not apply file selection. Resume the transfer to retry.")
              dirtyForEvent = dmTorrents
              sessionChanged = true
      of uiAllocation:
        let ts = findTorrentById(evt.torrentId)
        if ts != nil and ts.clientActive and ts.location == nil and
            evt.downloadDir == ts.downloadDir and ts.allocatedBytes != evt.intParam.int64 and
            ts[].matchesSelection(evt.allocationMask):
          ts.allocatedBytes = evt.intParam.int64
          gRuntime.checkpointPending = true
          dirtyForEvent = dmTorrents
      of uiLocationProgress:
        let ts = findTorrentById(evt.torrentId)
        if ts != nil and ts.location != nil and evt.metadataGeneration != 0 and
            evt.metadataGeneration != ts.location.ticket: continue
        # A late copy or disk-scan event cannot replace the final comparison
        # once the new location is part of the session snapshot.
        if ts != nil and ts.location != nil and ts.location.relinkIssue.len == 0 and
            ((ts.location.candidate != nil) == (evt.text == "comparing")) and
            (ts.location.phase != evt.text or ts.location.progress != evt.floatParam):
          ts.location.phase = evt.text
          ts.location.progress = evt.floatParam
          dirtyForEvent = dmTorrents
      of uiLocationPrepared:
        let ts = findTorrentById(evt.torrentId)
        var commit = BridgeCommand(kind: cmdCommitLocation, intParam: evt.torrentId,
                                   metadataGeneration: evt.metadataGeneration)
        if ts != nil and ts.location != nil:
          if (evt.metadataGeneration != 0 and evt.metadataGeneration != ts.location.ticket) or
              ts.location.candidate != nil or ts.location.relinkIssue.len > 0: continue
          ts.location.phase = "saving"
          dirtyForEvent = dmTorrents
          ts.location.relinkIssue = ts[].checkFinalRelink(evt[])
          if ts.location.relinkIssue.len == 0:
            ts.location.candidate = locationCandidate(ts[], evt[])
            commit.commit = queueSessionSave()
            for row in gTorrents:
              if row.torrentFilePath.len > 0:
                commit.commit.librarySources.add(row.torrentFilePath)
        # A missing row sends no revision. The reactor only releases its
        # reservations in that case, leaving both copies intact.
        if not enqueueCommand(move commit) and ts != nil:
          ts[].finishLocationChange(UiEvent(text: gStatusText))
          dirtyForEvent = dmTorrents or dmStatus
          sessionChanged = true
      of uiLocationFinished:
        let ts = findTorrentById(evt.torrentId)
        if ts != nil and ts.location != nil:
          if evt.metadataGeneration != 0 and evt.metadataGeneration != ts.location.ticket: continue
          ts[].finishLocationChange(evt[])
          sessionChanged = true
          if evt.torrentId == gSelectedTorrentId: selectedAffected = true

      # --- Lock-free mutation events (state changes from event loop) ---
      of uiMagnetTrackers:
        let row = findTorrentById(evt.torrentId)
        if row == nil or row.removalPending or row.infoHash != evt.text3: continue
        row.trackerTiers = move evt.trackerTiers
        row[].refreshTrackerList()
        row[].refreshDuplicate()
        if gSelectedTorrentId == evt.torrentId and gDetailTab == 3:
          buildTrackerInfo(row[])
      of uiClientReady, uiPausedMetadata:
        let idx = findTorrentIdx(evt.torrentId)
        if idx >= 0:
          if evt.kind == uiPausedMetadata:
            if (not gTorrents[idx].paused and gTorrents[idx].status notin {tsQueued, tsWaiting}) or
                gTorrents[idx].removalPending or
                evt.metadataGeneration != gTorrents[idx].metadataGeneration: continue
            if evt.text.len > 0:
              gTorrents[idx].errorText = evt.text
              gTorrents[idx].metadataRequested = false
              markDirty(dmTorrents)
              continue
            if evt.text3.len == 0 and evt.intParam == 0:
              # A missing cache is expected for an older paused magnet.
              continue
            let owner = claimLayout(evt.text3, evt.hashV1, evt.hashV2, evt.torrentId)
            if owner != evt.torrentId:
              if finishDuplicate(evt[], owner): sessionChanged = true
              continue
            adoptPieceMap(gTorrents[idx], evt[])
            gTorrents[idx].fileProgress = move evt.fileProgress
          else:
            gTorrents[idx].uploadedAtStart = gTorrents[idx].uploaded
            gTorrents[idx].activityEvent("network", "Transfer started")
            gTorrents[idx].agreement = AgreementSample()
            gTorrents[idx].recentChecks = ""
            when declared(payloadBytesReceived):
              gTorrents[idx].downloadedAtStart = gTorrents[idx].downloaded
            gTorrents[idx].status = if evt.intParam > 0: tsChecking else: tsDownloading
            gTorrents[idx].scan = (0, 0)
            gTorrents[idx].paused = false
            gTorrents[idx].clientActive = true
            gTorrents[idx].openingSource = false
            gTorrents[idx].metadataPending = evt.intParam == 0 and gTorrents[idx].magnetUri.len > 0
            gTorrents[idx].metadataRequested = false
            gTorrents[idx].hasTrackerResponse = false
            gTorrents[idx].trackerStates.setLen(0)
          if evt.intParam > 0:
            gTorrents[idx].protocol.isPrivate = evt.protocol.isPrivate
          # A magnet without cached metadata only supplies a placeholder.
          # Keep the last known layout and name until a real sample arrives.
          if not gTorrents[idx].metadataPending or gTorrents[idx].pieceCount == 0:
            gTorrents[idx].name = evt.text2
            gTorrents[idx].totalSize = evt.floatParam
            gTorrents[idx].pieceCount = evt.intParam
            gTorrents[idx].pieceLength = evt.pieceLength
            gTorrents[idx].fileInfo = move evt.fileInfo
            gTorrents[idx].adoptLayout(evt[])
          gTorrents[idx].infoHash = evt.text3
          gTorrents[idx].errorText = ""
          gTorrents[idx].trackerCount = evt.intParam2
          if gTorrents[idx].filePriorities.len == 0 and evt.filePriorities.len > 0:
            gTorrents[idx].filePriorities = move evt.filePriorities
          if layoutCount > 0:
            gTorrents[idx].filePriorities.setLen(layoutCount)
          for i in 0 ..< gTorrents[idx].filePriorities.len:
            if gTorrents[idx].filePriorities[i].len == 0:
              gTorrents[idx].filePriorities[i] = "normal"
          if evt.kind == uiPausedMetadata: refreshPausedSelection(gTorrents[idx], restoring = true)
          let row = addr gTorrents[idx]
          row.trackerTiers = move evt.trackerTiers
          if row.trackerTiers.len == 0 and evt.announceUrls.len > 0:
            row.trackerTiers = originalTiers("", @[evt.announceUrls])
          if row.protocol.isPrivate:
            row[].rememberPrivate(evt[])
          row[].refreshTrackerList()
          row[].refreshDuplicate()
          if evt.downloadDir.len > 0: gTorrents[idx].downloadDir = evt.downloadDir
          if evt.volumeId.len > 0:
            gTorrents[idx].volumeId = evt.volumeId
            if gRuntime.defaultVolumeId.len == 0 and
                evt.downloadDir.normalizedPath == gDownloadDir.expandTilde.normalizedPath:
              gRuntime.defaultVolumeId = evt.volumeId
          sessionChanged = true

      of uiClientError:
        let idx = findTorrentIdx(evt.torrentId)
        if idx >= 0:
          gTorrents[idx].activityEvent("network", "Could not start transfer", "error")
          clearActivity(gTorrents[idx])
          gTorrents[idx].status = tsError
          gTorrents[idx].errorText = evt.text
          if not gTorrents[idx].pausePending and gTorrents[idx].mountFailure(evt.text):
            gTorrents[idx].markWaiting()
          dirtyForEvent = dirtyForEvent or dmDetails

      of uiSeedCheck:
        let ts = findTorrentById(evt.torrentId)
        if ts != nil and ts[].finishSeedCheck(evt[]):
          sessionChanged = true
          dirtyForEvent = dmTorrents
          showNotice("Seeding target reached")
          if ts.id == gSelectedTorrentId: markDirty(dmActivity)
      of uiStandby:
        let ts = findTorrentById(evt.torrentId)
        if ts != nil and ts.clientActive and ts.standby.request != 0 and
            evt.boolParam == (not ts.standby.yielded and not ts.standby.cancellingDrain) and
            evt.intParam == ts.standby.request:
          ts.standby.request = 0
          if ts.standby.cancellingDrain:
            ts.standby.cancellingDrain = false
            if evt.intParam2 == 1: ts.standby.draining = false
          elif evt.intParam2 == 1:
            let stamp = if seedClock >= 0: seedClock else: peerSampleTime()
            ts.standby = DownloadStandby(yielded: evt.boolParam, since: stamp, progressAt: stamp,
              forceWake: evt.boolParam and ts.standby.forceWake)
            slotsChanged = true
            dirtyForEvent = dmTorrents
          elif evt.boolParam:
            # A manual retry already has its payload slot if the yield
            # failed. It must not wake a future, unrelated standby.
            ts.standby.forceWake = false
          else:
            # A failed wake reservation must be retried even when there are
            # no more peer or worker events.
            ts.standby.ready = false
            ts.standby.readySince = 0
            gRuntime.lastQueueService = -1
      of uiAutoPausing:
        let ts = findTorrentById(evt.torrentId)
        if ts != nil and ts.clientActive and not ts.paused and
            not ts.pausePending and not ts.removalPending:
          # Persist the intent even if quit races the final tracker announce.
          ts[].beginAutoPause()
          sessionChanged = true
      of uiTorrentPaused:
        let idx = findTorrentIdx(evt.torrentId)
        if idx >= 0:
          if evt.boolParam and not gTorrents[idx].pausePending and
              not gTorrents[idx].paused and gTorrents[idx].location == nil:
            gTorrents[idx].queueAfterPause = true
          gTorrents[idx].activityEvent("network",
            if gTorrents[idx].waitForVolume: "Waiting for drive"
            elif gTorrents[idx].temporaryPause > 0: "Paused temporarily"
            elif gTorrents[idx].queueAfterPause: "Waiting for a download slot"
            else: "Transfer paused")
          gTorrents[idx].status = tsPaused
          gTorrents[idx].errorText = ""
          gTorrents[idx].pausePending = false
          clearActivity(gTorrents[idx])
          dirtyForEvent = dirtyForEvent or dmDetails
          adoptStoppedPieces(gTorrents[idx], evt[])
          if gTorrents[idx].queueAfterPause:
            gTorrents[idx].queueAfterPause = false
            gTorrents[idx].paused = false
            if gTorrents[idx].waitForVolume: gTorrents[idx].markWaiting()
            else: gTorrents[idx].status = tsQueued
          else:
            gTorrents[idx].paused = true
          # The Overview has no separate detail payload. Still request
          # offline inspection when an open was interrupted there.
          if evt.torrentId == gSelectedTorrentId: selectedAffected = true
          if gTorrents[idx].pieceMapData.len > 0 or gTorrents[idx].spacePending:
            refreshPausedSelection(gTorrents[idx])
          if not gTorrents[idx].waitForVolume: gTorrents[idx].noteCompletion()
          sessionChanged = true

      of uiUndoCache:
        let ts = findTorrentById(evt.torrentId)
        if ts != nil and not ts.removalPending:
          if not evt.boolParam:
            showNotice("Transfer restored. Cached metadata could not be saved.")
          elif ts.paused or ts.status == tsQueued:
            ts.metadataRequested = false
            inc ts.metadataGeneration
            if ts.id == gSelectedTorrentId: requestPausedMetadata()
      of uiDuplicate:
        if finishDuplicate(evt[], evt.intParam):
          sessionChanged = true
          dirtyForEvent = dirtyForEvent or dmDetails
      of uiTorrentRemoved:
        let idx = findTorrentIdx(evt.torrentId)
        if idx >= 0:
          completeUndoRemoval(idx, evt[])
          forgetTorrent(idx)
          sessionChanged = true

      of uiRechecking:
        let idx = findTorrentIdx(evt.torrentId)
        if idx >= 0:
          gTorrents[idx].recentChecks = ""
          gTorrents[idx].status = tsChecking
          gTorrents[idx].scan = (0, 0)

      of uiCheckProgress:
        let idx = findTorrentIdx(evt.torrentId)
        if idx >= 0 and not gTorrents[idx].paused:
          let ts = addr gTorrents[idx]
          # A new magnet has no layout in the UI until its first scan ends.
          if (ts.status == tsChecking or
              (ts.status == tsDownloading and (ts.metadataPending or ts.pieceCount == 0))) and
             ts.scan != (evt.intParam, evt.totalPieces):
            ts.status = tsChecking
            ts.scan = (evt.intParam, evt.totalPieces)
            dirtyForEvent = dmTorrents

      of uiRechecked:
        let idx = findTorrentIdx(evt.torrentId)
        if idx >= 0 and gTorrents[idx].status == tsChecking:
          gTorrents[idx].recheckPending = false
          gTorrents[idx].scan = (0, 0)
          gTorrents[idx].errorText = evt.text
          gTorrents[idx].verifiedPieces = evt.intParam
          gTorrents[idx].verifiedSnapshot = ""
          gTorrents[idx].progress = evt.floatParam
          applyTransfer(gTorrents[idx], evt.transfer)
          applySelection(gTorrents[idx], evt[])
          refreshTransferStatus(gTorrents[idx])
          adoptPieceMap(gTorrents[idx], evt[])
          gTorrents[idx].fileProgress = move evt.fileProgress
          if evt.text.len == 0: gTorrents[idx].noteCompletion()
          dirtyForEvent = dirtyForEvent or dmFiles or dmPieceMap
          sessionChanged = true

      of uiRouterCheck:
        gRuntime.routerCheck = evt.text
        gRuntime.routerMappings = evt.text2
        networkEvent("nat", evt.text)

      of uiNatStatus:
        if evt.mapping != nil and gRuntime.mapping != evt.mapping[]:
          gRuntime.mapping = move evt.mapping[]
          let mapping = gRuntime.mapping
          let message = if mapping.detail.len > 0: mapping.detail
                        else: mapping.protocol & " · TCP " & mapping.tcp & " · UDP " & mapping.udp
          networkEvent("nat", message, if mapping.doubleNat: "warning" else: "info")

      # --- Standard torrent client events ---
      of uiTorrentStarted:
        let idx = findTorrentIdx(evt.torrentId)
        if idx >= 0:
          if evt.text.len > 0:
            gTorrents[idx].recheckPending = false
            showNotice(evt.text)
          # Don't override "seeding" — client may start in seeding mode (100% complete)
          if gTorrents[idx].status != tsSeeding and not gTorrents[idx].recheckPending:
            gTorrents[idx].status = tsDownloading
            gTorrents[idx].scan = (0, 0)

      of uiPeers:
        let ts = findTorrentById(evt.torrentId)
        if ts != nil and ts.clientActive and not ts.paused and
            evt.torrentId == gSelectedTorrentId and detailMask(gDetailTab) == dmPeers and
            evt.peerSnapshotTime > ts.peerSnapshotTime:
          dirtyForEvent = applyPeerRead(ts[], evt[])

      of uiPieceMap:
        let ts = findTorrentById(evt.torrentId)
        if ts != nil and ts.clientActive and not ts.paused and not ts.metadataPending and
            not ts.pausePending and not ts.removalPending and
            evt.torrentId == gSelectedTorrentId and detailMask(gDetailTab) == dmPieceMap and
            evt.pieceMapData.len == ts.pieceCount:
          dirtyForEvent = applyMapSample(ts[], evt[])

      of uiProgress:
        let idx = findTorrentIdx(evt.torrentId)
        if idx >= 0 and not gTorrents[idx].paused:
          # Progress samples also deliver data for the visible detail tab.
          # Compare the library fields separately so a stationary transfer
          # or a detail-only update does not encode the entire library.
          let ts = addr gTorrents[idx]
          let occupiedSlot = ts[].needsDownloadSlot
          if ts.dhtNodeCount != evt.dhtNodeCount:
            ts.dhtNodeCount = evt.dhtNodeCount
            dirtyForEvent = dirtyForEvent or dmStatus
          dirtyForEvent = dirtyForEvent or applyPeerRead(ts[], evt[])
          # A delayed progress event can still update unrelated protocol
          # settings, but must not roll back a newer peer sample.
          evt.protocol.tcpPeers = ts.protocol.tcpPeers
          evt.protocol.webTorrentPeers = ts.protocol.webTorrentPeers
          evt.protocol.utpPeers = ts.protocol.utpPeers
          evt.protocol.holepunchActive = ts.protocol.holepunchActive
          let previousDownloaded = ts.downloaded
          let previousUploaded = ts.uploaded
          if applyTransfer(ts[], evt.transfer):
            if ts.downloaded != previousDownloaded or ts.uploaded != previousUploaded:
              gRuntime.checkpointPending = true
            dirtyForEvent = dirtyForEvent or dmTorrents
          if evt.totalPieces > 0 and currentMapSample(ts[], evt[]) and
              (ts.pieceStrip != evt.pieceStrip or
              ts.recentChecks != evt.recentChecks):
            if evt.pieceStrip.isExactStrip(evt.totalPieces) and evt.pieceStrip != ts.pieceStrip:
              dirtyForEvent = dirtyForEvent or dmPieceCells
            ts.pieceStrip = move evt.pieceStrip
            ts.recentChecks = move evt.recentChecks
            dirtyForEvent = dirtyForEvent or dmTorrents
          # Discovery heartbeats carry peer and protocol data, but no disk result.
          if evt.totalPieces > 0:
            if ts.selectionConfirmed: ts[].clearSelectionTicket()
            if ts.clientActive and evt.fileProgress.len == 0 and
                (ts.fileRevision != evt.fileRevision or ts.verifiedPieces != evt.intParam3 or
                  ts.progress != evt.floatParam5):
              # Drop a previous visit's percentages even if a recheck swaps
              # equal-sized pieces and leaves the byte count unchanged.
              ts.fileProgress.setLen(0)
              dirtyForEvent = dirtyForEvent or dmFiles
            ts.fileRevision = evt.fileRevision
            if ts.spacePending:
              # The size can become known without any persisted counters
              # changing, e.g. when every file is intentionally skipped.
              ts.spacePending = false
              dirtyForEvent = dirtyForEvent or dmTorrents
          if evt.totalPieces > 0 and (ts.verifiedPieces != evt.intParam3 or
              ts.progress != evt.floatParam5 or ts.wantedProgress != evt.wantedProgress or
              ts.wantedBytes != evt.wantedBytes or ts.wantedRemaining != evt.wantedRemaining):
            ts.verifiedPieces = evt.intParam3
            ts.progress = evt.floatParam5
            applySelection(ts[], evt[])
            gRuntime.checkpointPending = true
            dirtyForEvent = dirtyForEvent or dmTorrents
          if evt.totalPieces == 0 and ts.protocol.isPrivate:
            evt.protocol.isPrivate = true
          if gLsdEnabled and not evt.protocol.lsdEnabled and not evt.protocol.isPrivate:
            if gRuntime.networkProfile.proxyKind != 0:
              evt.protocol.lsdRestriction = "Off while using a proxy"
            elif gRuntime.networkProfile.constrained:
              evt.protocol.lsdRestriction = "Off while bound to a network interface"
          # Record the same counters as the coalesced path, before moving
          # the snapshot. Reading a moved protocol reports zero, so the
          # next unchanged heartbeat counts the entire session again.
          ts[].recordActivity(evt[])
          if ts.protocol != evt.protocol:
            if ts.protocol.isPrivate != evt.protocol.isPrivate:
              gRuntime.checkpointPending = true
              if evt.protocol.isPrivate:
                # A live magnet resolves after the provisional ready event.
                # Mirror the privacy change already applied by the engine.
                ts[].rememberPrivate(evt[])
                ts[].refreshTrackerList()
                sessionChanged = true
                dirtyForEvent = dirtyForEvent or dmTrackers
            ts[].recordLocalDiscovery(evt.protocol)
            if evt.protocol.holepunchSuccesses > ts.protocol.holepunchSuccesses:
              ts[].activityEvent("holepunch", "Hole punch connected · " & $evt.protocol.holepunchSuccesses & " successful")
            elif evt.protocol.holepunchAttempts > ts.protocol.holepunchAttempts:
              ts[].activityEvent("holepunch", "Hole punch attempt " & $evt.protocol.holepunchAttempts)
            if evt.protocol.holepunchLastError.len > 0 and
                ts.protocol.holepunchLastError != evt.protocol.holepunchLastError:
              ts[].activityEvent("holepunch", evt.protocol.holepunchLastError, "warning")
            ts.protocol = move evt.protocol
            dirtyForEvent = dirtyForEvent or dmTorrents
          if evt.totalPieces > 0:
            if evt.pieceLength > 0 and ts.pieceLength != evt.pieceLength:
              ts.pieceLength = evt.pieceLength
              gRuntime.checkpointPending = true
            if ts.verifiedSnapshot.len > 0:
              ts.verifiedSnapshot = ""
              gRuntime.checkpointPending = true
            if ts.metadataPending or ts.pieceCount == 0:
              ts.metadataPending = false
              if ts.status == tsChecking and not ts.recheckPending:
                ts.status = tsDownloading
                ts.scan = (0, 0)
              dirtyForEvent = dirtyForEvent or dmTorrents or dmFiles or dmPieceMap
              sessionChanged = true
          if evt.totalPieces > 0 and ts.pieceCount != evt.totalPieces and
              currentMapSample(ts[], evt[]):
            ts.availability = ""
            ts.requests = ""
            ts.pieceCount = evt.totalPieces
            gRuntime.checkpointPending = true
            dirtyForEvent = dirtyForEvent or dmTorrents or dmPieceMap
          if evt.floatParam6 > 0 and ts.totalSize != evt.floatParam6:
            ts.totalSize = evt.floatParam6
            gRuntime.checkpointPending = true
            dirtyForEvent = dirtyForEvent or dmTorrents
          # Metadata supplies the real storage name, including when a
          # magnet display name was supplied before metadata exchange.
          if evt.totalPieces > 0 and evt.text2.len > 0 and ts.name != evt.text2:
            ts.name = move evt.text2
            gRuntime.checkpointPending = true
            dirtyForEvent = dirtyForEvent or dmTorrents
          if evt.totalPieces > 0 and ts.status in {tsDownloading, tsSeeding, tsIdle, tsSelected}:
            let previousStatus = ts.status
            refreshTransferStatus(ts[])
            ts[].noteCompletion()
            if previousStatus != ts.status:
              dirtyForEvent = dirtyForEvent or dmTorrents
          if occupiedSlot != ts[].needsDownloadSlot: slotsChanged = true
          dirtyForEvent = dirtyForEvent or applyMapSample(ts[], evt[])
          # Update file info when metadata arrives (magnet links) — mark dirty only on change
          if layoutCount > 0 and gTorrents[idx].fileInfo.len == 0:
            gTorrents[idx].fileInfo = move evt.fileInfo
            gTorrents[idx].adoptLayout(evt[])
            sessionChanged = true
            dirtyForEvent = dirtyForEvent or dmFiles
          # A running magnet normally resolves here, after uiClientReady.
          # Rotate the ticket only for a meaningful review change.
          let offer = gRuntime.duplicate
          if offer != nil and offer.id == ts.id and
              (offer.verified != offer.verifiedDuplicate(ts[]) or
               (not offer.privateSource and ts.protocol.isPrivate)):
            ts[].refreshDuplicate()
          if evt.fileProgress.len > 0 and gTorrents[idx].fileProgress != evt.fileProgress:
            gTorrents[idx].fileProgress = move evt.fileProgress
            dirtyForEvent = dirtyForEvent or dmFiles
          if evt.filePriorities.len > 0 and gTorrents[idx].filePriorities.len == 0:
            gTorrents[idx].filePriorities = move evt.filePriorities
            gRuntime.checkpointPending = true
            dirtyForEvent = dirtyForEvent or dmFiles
          if evt.snapshotMask == dmTrackers and ts.clientActive and ts.id == gSelectedTorrentId and
              detailMask(gDetailTab) == dmTrackers:
            if evt.trackerSnapshot != ts.trackerStates:
              ts.trackerStates = move evt.trackerSnapshot
              dirtyForEvent = dirtyForEvent or dmTrackers
            if ts.trackerExchangeReport != evt.trackerExchangeReport:
              ts.trackerExchangeReport = move evt.trackerExchangeReport
              dirtyForEvent = dirtyForEvent or dmTrackerExchange
      of uiPeerConnected, uiPeerDisconnected:
        discard  # Progress owns the consistent peer and transport totals.

      of uiCompleted:
        dirtyForEvent = dirtyForEvent or dmFiles or dmPieceMap
        let idx = findTorrentIdx(evt.torrentId)
        if idx >= 0:
          gTorrents[idx].activityEvent("network", "Download verified")
          adoptPieceMap(gTorrents[idx], evt[])
          applyTransfer(gTorrents[idx], evt.transfer)
          if not gTorrents[idx].recheckPending: gTorrents[idx].status = tsSeeding
          gTorrents[idx].progress = 1.0
          gTorrents[idx].verifiedPieces = gTorrents[idx].pieceCount
          gTorrents[idx].verifiedSnapshot = ""
          gTorrents[idx].wantedRemaining = 0
          gTorrents[idx].wantedProgress = 1
          gTorrents[idx].spacePending = false
          sessionChanged = true
          gTorrents[idx].completedDate = formatTimestamp(epochTime())
          gTorrents[idx].eta = ""
          gTorrents[idx].noteCompletion()

      of uiError:
        let idx = findTorrentIdx(evt.torrentId)
        if idx >= 0:
          gTorrents[idx].errorText = evt.text
          gTorrents[idx].activityEvent("network", "Transfer error", "error")

      of uiWorkerError:
        reportWorkerFailure(evt.text)
        selectedAffected = true
      of uiSessionWrite:
        gRuntime.sessionSaveError = evt.text

      of uiEffectFinished:
        showNotice(evt.text)

      of uiInfo:
        if gStatusText == evt.text and gRuntime.noticeTorrentId == evt.torrentId: continue
        showNotice(evt.text, torrentId = evt.torrentId)

      of uiStopped:
        let idx = findTorrentIdx(evt.torrentId)
        if idx >= 0:
          if evt.pieceMapData.len > 0: adoptStoppedPieces(gTorrents[idx], evt[])
          else:
            if evt.protocol.isPrivate: gTorrents[idx].rememberPrivate(evt[])
            applyTransfer(gTorrents[idx], evt.transfer)
          clearActivity(gTorrents[idx])
          dirtyForEvent = dirtyForEvent or dmDetails
          sessionChanged = true
          if not gTorrents[idx].paused:
            gTorrents[idx].status = tsError
            if not gTorrents[idx].pausePending and gTorrents[idx].mountFailure(gTorrents[idx].errorText):
              gTorrents[idx].markWaiting()
            if gTorrents[idx].errorText.len == 0:
              gTorrents[idx].errorText = "Transfer stopped. Retry to restart."

      of uiTrackerResponse:
        let idx = findTorrentIdx(evt.torrentId)
        if idx >= 0:
          gTorrents[idx].seedCount = evt.intParam
          gTorrents[idx].hasTrackerResponse = true
          if not gTorrents[idx].protocol.isPrivate:
            gTorrents[idx].activityEvent("tracker", "Announce reported " & $evt.intParam &
              " seeds and " & $evt.intParam2 & " leechers")
      if canPatch and (dirtyForEvent and dmTorrents) != 0:
        # Restrict patches to events affecting a single stable ID. A duplicate
        # metadata reply can remove a row, in which case forgetTorrent marks
        # the entire library dirty. Queue admission below can do the same.
        if evt.kind in {uiProgress, uiPeers, uiPieceMap, uiCheckProgress, uiLocationProgress, uiAllocation, uiStandby, uiSeedCheck,
                        uiPausedMetadata, uiClientReady, uiVolumeChecked, uiClientError,
                        uiTorrentPaused, uiAutoPausing, uiRechecking, uiRechecked,
                        uiTrackerResponse, uiError, uiCompleted, uiStopped}:
          let idx = findTorrentIdx(evt.torrentId)
          if idx >= 0: rows.add(idx)
        else:
          canPatch = false
      eventDirtyMask = eventDirtyMask or (dirtyForEvent and not dmDetails)
      if evt.torrentId == gSelectedTorrentId:
        if gDetailTab == 4 and layoutCount > 0 and (dirtyForEvent and dmFiles) != 0:
          markDirty(dmFiles)
          selectedAffected = true
        if gDetailTab == 0 and evt.kind in {uiClientReady, uiClientError, uiCompleted, uiError,
            uiStopped, uiTorrentPaused, uiPausedMetadata, uiLocationFinished, uiRechecked}:
          markDirty(dmActivity)
        let changed = dirtyForEvent and detailMask(gDetailTab)
        eventDirtyMask = eventDirtyMask or changed
        if changed != 0: selectedAffected = true

  if gRuntime.waitingLocations.len > 0 and gRuntime.activeLocations.len < LocationSlots:
    admitLocationChanges()
    canPatch = false
  # A preemption can finish after the limit is changed back to unlimited.
  let canRetry = gRuntime.queueRetry and gCommandQueue.count.load(moAcquire) < MailboxMaxCapacity
  # A queue handoff can touch both sides of the transfer, independently of
  # which row the last worker event belonged to. Keep the affected offsets
  # with the rest of the batch. Pending standby requests carry no saved or
  # visible row changes until their worker acknowledges the handoff.
  let queueRows = if canPatch: addr rows else: nil
  let beforeQueue = rows.len
  if slotsChanged or canRetry:
    discard reconcileQueue(seedClock, queueRows)
  if seedClock >= 0:
    discard serviceDownloadQueue(seedClock, queueRows)
  # A start reads its own metadata. Only queue a separate read for files
  # and requested magnet caches still waiting for a download slot.
  for id in reviewedVolumes:
    let ts = findTorrentById(id)
    if ts != nil and ts.status == tsQueued and not ts.clientActive and not ts.removalPending:
      requestInactiveMetadata(ts, true)
  if rows.len != beforeQueue:
    eventDirtyMask = eventDirtyMask or dmTorrents
  if seedClock >= 0:
    let before = rows.len
    if serviceSeeding(seedClock, rows): sessionChanged = true
    if rows.len != before: eventDirtyMask = eventDirtyMask or dmTorrents
  if gRuntime.completionQueue.len > 0 and scheduleCompletedMoves():
    sessionChanged = true
    canPatch = false
  if sessionChanged: saveSession()
  serviceDrives()
  # A duplicate selects the existing owner. The drained event belongs to
  # the discarded row, so the owner also needs a fresh detail snapshot.
  result = ProcessResult(hadEvents: handledAny,
    selectedTorrentAffected: selectedAffected or originalSelection != gSelectedTorrentId)
  if canPatch and rows.len > 0 and rows.len < gTorrents.len and (gDirtyMask and dmTorrents) == 0:
    # Multiple drain rounds can revisit a row. Send its final value once.
    if rows.len > 1:
      rows.sort()
      var n = 1
      for i in 1 ..< rows.len:
        if rows[i] != rows[n - 1]:
          rows[n] = rows[i]
          inc n
      rows.setLen(n)
    result.changedRows = move rows
  if eventDirtyMask != 0'u32:
    markDirty(eventDirtyMask)

  if (eventDirtyMask and dmStatus) != 0:
    gStatusDownRate = 0.0
    gStatusUpRate = 0.0
    gStatusDhtNodes = 0
    for ts in gTorrents:
      gStatusDownRate += ts.downloadRate
      gStatusUpRate += ts.uploadRate
      when declared(newDhtService): gStatusDhtNodes = max(gStatusDhtNodes, ts.dhtNodeCount)
      else: gStatusDhtNodes += ts.dhtNodeCount

# ============================================================
# Alloc / Free / Blob helpers
# ============================================================

proc bridgeAlloc(size: csize_t): pointer {.cdecl.} =
  if size <= 0: return nil
  allocShared(size)

proc bridgeFree(p: pointer) {.cdecl.} =
  if p != nil: deallocShared(p)

proc writeBlob(value: openArray[byte]): GUIBridgeBuffer =
  if value.len == 0:
    return GUIBridgeBuffer(data: nil, len: 0)
  let mem = cast[ptr uint8](bridgeAlloc(value.len.csize_t))
  if mem == nil:
    return GUIBridgeBuffer(data: nil, len: 0)
  copyMem(mem, unsafeAddr value[0], value.len)
  GUIBridgeBuffer(data: mem, len: value.len.uint32)

proc writeBlob(text: string): GUIBridgeBuffer =
  ## String overload — copies directly into shared memory, avoiding an
  ## intermediate seq[byte] allocation.
  if text.len == 0:
    return GUIBridgeBuffer(data: nil, len: 0)
  let mem = cast[ptr uint8](bridgeAlloc(text.len.csize_t))
  if mem == nil:
    return GUIBridgeBuffer(data: nil, len: 0)
  copyMem(mem, unsafeAddr text[0], text.len)
  GUIBridgeBuffer(data: mem, len: text.len.uint32)

proc copyBlob(value: GUIBridgeBuffer): seq[byte] =
  if value.data == nil or value.len == 0'u32:
    return @[]
  result = newSeq[byte](value.len.int)
  copyMem(addr result[0], value.data, value.len.int)

proc freeBlob(value: var GUIBridgeBuffer) =
  if value.data != nil:
    bridgeFree(value.data)
    value.data = nil
    value.len = 0'u32

type BridgeDispatchTestResult* = object
  status*: int32
  statePatch*: seq[byte]
  effects*: seq[byte]
  emittedActions*: seq[byte]
  diagnostics*: string

proc dispatch*(runtime: var BridgeRuntime, payload: ptr uint8, payloadLen: uint32,
               outp: ptr GUIBridgeDispatchOutput): int32

proc newTestRuntime*(): BridgeRuntime =
  result = default(BridgeRuntime)
  initRuntimeDefaults(result)

proc bridgeDispatch(payload: ptr uint8, payloadLen: uint32,
                    outp: ptr GUIBridgeDispatchOutput): int32 {.cdecl.}

proc dispatchTest*(runtime: var BridgeRuntime,
                   payload: openArray[byte]): BridgeDispatchTestResult =
  ## Test helper: dispatch a raw payload and return copied output blobs.
  var outBuf = GUIBridgeDispatchOutput(
    statePatch: GUIBridgeBuffer(data: nil, len: 0),
    effects: GUIBridgeBuffer(data: nil, len: 0),
    emittedActions: GUIBridgeBuffer(data: nil, len: 0),
    diagnostics: GUIBridgeBuffer(data: nil, len: 0)
  )
  let payloadPtr =
    if payload.len == 0: nil
    else: cast[ptr uint8](unsafeAddr payload[0])
  result.status = dispatch(runtime, payloadPtr, payload.len.uint32, addr outBuf)
  result.statePatch = copyBlob(outBuf.statePatch)
  result.effects = copyBlob(outBuf.effects)
  result.emittedActions = copyBlob(outBuf.emittedActions)
  let diagBytes = copyBlob(outBuf.diagnostics)
  if diagBytes.len > 0:
    result.diagnostics = newString(diagBytes.len)
    copyMem(addr result.diagnostics[0], unsafeAddr diagBytes[0], diagBytes.len)
  else:
    result.diagnostics = ""
  freeBlob(outBuf.statePatch)
  freeBlob(outBuf.effects)
  freeBlob(outBuf.emittedActions)
  freeBlob(outBuf.diagnostics)

proc bridgeDispatchForTest*(payload: openArray[byte]): BridgeDispatchTestResult =
  ## Backward-compatible helper for existing tests.
  result = dispatchTest(gRuntime, payload)

proc injectEvent*(runtime: var BridgeRuntime, evt: sink UiEvent): bool =
  ## Test hook: inject an event into the runtime queue.
  discard addr runtime
  if not gEventQueue.send(evt):
    return false
  gDirty.store(true, moRelease)
  true

proc bridgeResetForTest*() =
  ## Resets main-thread bridge state. Intended for unit tests that do not
  ## start the event loop thread.
  discard gCommandQueue.drainAll()
  discard gEventQueue.drainAll()
  discard gPendingSessionSave.drainAll()
  archiveInterval.setRecording(false)
  initRuntimeDefaults(gRuntime)
  withLock gHashLock:
    gHashOwners.clear()
    gOwnerKeys.clear()
  gPathOwners.clear()
  gTorrents = @[]
  gFiles = @[]
  gPeers = @[]
  gTrackers = @[]
  gPeerSnapshots.clear()
  gDirty.store(false, moRelaxed)
  gNotifyPending.store(false, moRelaxed)
  gNextProgressWake.store(0, moRelaxed)
  gDroppedEventCount.store(0'u64, moRelaxed)
  gDroppedCommandCount.store(0'u64, moRelaxed)

# ============================================================
# Payload decoding
# ============================================================

proc decodeLeU32(data: ptr UncheckedArray[uint8], offset: int): uint32 =
  uint32(data[offset]) or
  (uint32(data[offset + 1]) shl 8) or
  (uint32(data[offset + 2]) shl 16) or
  (uint32(data[offset + 3]) shl 24)

proc decodeLeU16(data: ptr UncheckedArray[uint8], offset: int): uint16 =
  uint16(data[offset]) or (uint16(data[offset + 1]) shl 8)

proc decodeActionTag(payload: ptr uint8, payloadLen: uint32): uint32 =
  if payload == nil or payloadLen < 4:
    return high(uint32)
  decodeLeU32(cast[ptr UncheckedArray[uint8]](payload), 0)

type
  RequestField = object
    fieldId: uint16
    valueType: uint8
    payload: seq[byte]

  PatchField = object
    fieldId: uint16
    valueType: uint8
    payload: seq[byte]

proc appendLeU16(dst: var seq[byte], value: uint16) {.inline.} =
  dst.add byte(value and 0xFF'u16)
  dst.add byte((value shr 8) and 0xFF'u16)

proc appendLeU32(dst: var seq[byte], value: uint32) {.inline.} =
  dst.add byte(value and 0xFF'u32)
  dst.add byte((value shr 8) and 0xFF'u32)
  dst.add byte((value shr 16) and 0xFF'u32)
  dst.add byte((value shr 24) and 0xFF'u32)

proc bytesFromString(value: string): seq[byte] =
  if value.len == 0:
    return @[]
  result = newSeq[byte](value.len)
  copyMem(addr result[0], unsafeAddr value[0], value.len)

proc encodeInt64Bytes(value: int64): seq[byte] =
  let bits = cast[uint64](value)
  result = newSeq[byte](8)
  for i in 0 ..< 8:
    result[i] = byte((bits shr (8 * i)) and 0xFF'u64)

proc encodeDoubleBytes(value: float): seq[byte] =
  let bits = cast[uint64](value)
  result = newSeq[byte](8)
  for i in 0 ..< 8:
    result[i] = byte((bits shr (8 * i)) and 0xFF'u64)

proc decodeInt64Bytes(payload: openArray[byte], default: int64 = 0'i64): int64 =
  if payload.len < 8:
    return default
  var bits: uint64 = 0
  for i in 0 ..< 8:
    bits = bits or (uint64(payload[i]) shl (8 * i))
  cast[int64](bits)

proc decodeDoubleBytes(payload: openArray[byte], default: float = 0.0): float =
  if payload.len < 8:
    return default
  var bits: uint64 = 0
  for i in 0 ..< 8:
    bits = bits or (uint64(payload[i]) shl (8 * i))
  cast[float](bits)

proc decodeStringBytes(payload: openArray[byte]): string =
  if payload.len == 0:
    return ""
  result = newString(payload.len)
  copyMem(addr result[0], unsafeAddr payload[0], payload.len)

proc decodeRequestFields(payload: ptr uint8, payloadLen: uint32): seq[RequestField] =
  if payload == nil or payloadLen < 8:
    return @[]
  let arr = cast[ptr UncheckedArray[uint8]](payload)
  let fieldCount = decodeLeU16(arr, 4).int
  var offset = 8
  for _ in 0 ..< fieldCount:
    if offset + 7 >= payloadLen.int:
      break
    let fieldId = decodeLeU16(arr, offset)
    let valueType = arr[offset + 2]
    let valueLen = decodeLeU32(arr, offset + 4).int
    offset += 8
    if valueLen < 0 or offset + valueLen > payloadLen.int:
      break
    var payloadBytes: seq[byte]
    if valueLen > 0:
      payloadBytes = newSeq[byte](valueLen)
      copyMem(addr payloadBytes[0], addr arr[offset], valueLen)
    result.add(RequestField(fieldId: fieldId, valueType: valueType, payload: payloadBytes))
    offset += valueLen

type DecodedRequest = object
  actionTag: uint32
  malformed: bool
  appendUpdates: bool
  indexedUpdates: bool
  binaryMessages: bool
  compactRows: bool
  traceUpdates: bool
  traceReceipt: int
  rowReceipts: bool
  rowReceipt: uint16

proc decodeRequestEnvelope(payload: ptr uint8, payloadLen: uint32): DecodedRequest =
  result.actionTag = decodeActionTag(payload, payloadLen)
  if payload == nil or payloadLen < 8:
    result.malformed = payload != nil or payloadLen != 0
    return
  let arr = cast[ptr UncheckedArray[uint8]](payload)
  let fieldCount = decodeLeU16(arr, 4).int
  let capabilities = decodeLeU16(arr, 6)
  result.appendUpdates = (capabilities and 1'u16) != 0
  result.indexedUpdates = (capabilities and 2'u16) != 0
  result.binaryMessages = (capabilities and 4'u16) != 0
  result.compactRows = (capabilities and RowCapability) != 0
  result.traceUpdates = (capabilities and TraceCapability) != 0
  result.rowReceipts = result.compactRows and (capabilities and RowReceiptCapability) != 0
  var offset = 8
  var consumed = 0
  while consumed < fieldCount:
    if offset + 7 >= payloadLen.int:
      result.malformed = true
      return
    let valueLen = decodeLeU32(arr, offset + 4).int
    let field = decodeLeU16(arr, offset)
    if result.actionTag == tagPoll and ((result.traceUpdates and field == fldTransferActivity) or
        (result.rowReceipts and field == fldTorrents)):
      if arr[offset + 2] != bridgeTypeInt64 or valueLen != 8 or offset + 16 > payloadLen.int:
        result.malformed = true
        return
      let receipt = decodeInt64Bytes(arr.toOpenArray(offset + 8, offset + 15))
      if receipt <= 0 or (field == fldTransferActivity and result.traceReceipt != 0) or
          (field == fldTorrents and (result.rowReceipt != 0 or receipt >= RowRepair.int64)):
        result.malformed = true
        return
      if field == fldTransferActivity: result.traceReceipt = receipt.int
      else: result.rowReceipt = receipt.uint16
    offset += 8
    if valueLen < 0 or offset + valueLen > payloadLen.int:
      result.malformed = true
      return
    offset += valueLen
    inc consumed
  if offset != payloadLen.int:
    # Treat trailing bytes as malformed to keep deterministic frame handling.
    result.malformed = true

type ActionInput = object
  staleFileOwner: bool
  settingsEdits: string
  connectionRequest: string
  ids, operation, value, priorities, seedSource: string
  previewRequest, sources, folder, policy: string

proc syncFromRequestFields(payload: ptr uint8, payloadLen: uint32, tag: uint32,
                           location: LocationRequest = nil, input: ptr ActionInput = nil) =
  let fields = decodeRequestFields(payload, payloadLen)
  for field in fields:
    # Older or generic clients can echo drafts on unrelated actions. Only
    # Save commits settings. Direct clients also have a directory setter.
    if (field.fieldId in fldDownloadDir..fldEncryptionMode or
        field.fieldId in fldSuperSeedingDefault..fldIncomingPeersEnabled or
        field.fieldId in [fldPortMappingEnabled, fldPauseAfterDownload, fldMaxConcurrent, fldScheduleRules,
                          fldIncompleteDir, fldCompletedDir, fldWebTorrentEnabled]) and tag != tagSaveSettings and
       not (tag == tagSetDownloadDir and field.fieldId == fldDownloadDir):
      continue
    case field.fieldId
    of fldSettingsEdits:
      if tag == tagSaveSettings and input != nil:
        input.settingsEdits = if field.valueType == bridgeTypeString and field.payload.len <= 2048:
                                decodeStringBytes(field.payload)
                              else: "invalid"
    of fldConnectionRequest:
      if tag == tagConnectionCommand and input != nil and field.valueType == bridgeTypeString:
        input.connectionRequest = decodeStringBytes(field.payload)
    of fldIncompleteDir:
      if field.valueType == bridgeTypeString: gRuntime.incompleteDir = decodeStringBytes(field.payload)
    of fldCompletedDir:
      if field.valueType == bridgeTypeString: gRuntime.completedDir = decodeStringBytes(field.payload)
    of fldMaxConcurrent:
      if field.valueType == bridgeTypeString: gRuntime.maxConcurrent = decodeStringBytes(field.payload)
    of fldScheduleRules:
      if field.valueType == bridgeTypeString: gRuntime.scheduleRules = decodeStringBytes(field.payload)
    of fldLibraryIds, fldLibraryOperation, fldLibraryValue, fldAddFilePriorities, fldAddSeedSource,
       fldPreviewRequest, fldImportSources, fldImportFolder, fldImportPolicy:
      if input == nil or field.valueType != bridgeTypeString: continue
      case field.fieldId
      of fldLibraryIds: input.ids = decodeStringBytes(field.payload)
      of fldLibraryOperation: input.operation = decodeStringBytes(field.payload)
      of fldLibraryValue: input.value = decodeStringBytes(field.payload)
      of fldAddFilePriorities:
        if tag in [tagAddTorrentFromFile, tagAddTorrentFromMagnet]:
          input.priorities = decodeStringBytes(field.payload)
      of fldAddSeedSource:
        if tag == tagAddTorrentFromFile: input.seedSource = decodeStringBytes(field.payload)
      of fldPreviewRequest: input.previewRequest = decodeStringBytes(field.payload)
      of fldImportSources: input.sources = decodeStringBytes(field.payload)
      of fldImportFolder: input.folder = decodeStringBytes(field.payload)
      of fldImportPolicy: input.policy = decodeStringBytes(field.payload)
      else: discard
    of fldLocationPath:
      if location != nil and field.valueType == bridgeTypeString:
        location.target = decodeStringBytes(field.payload)
    of fldLocationMove:
      if location != nil and field.valueType == bridgeTypeBool and
          field.payload.len == 1 and field.payload[0] <= 1:
        location.moveData = field.payload[0] != 0
        location.hasChoice = true
    of fldAddDownloadDir:
      if tag in [tagAddTorrentFromFile, tagAddTorrentFromMagnet] and field.valueType == bridgeTypeString:
        gRuntime.addDownloadDir = decodeStringBytes(field.payload)
    of fldAddPaused:
      if tag in [tagAddTorrentFromFile, tagAddTorrentFromMagnet] and
          field.valueType == bridgeTypeBool and field.payload.len > 0:
        gRuntime.addPaused = field.payload[0] != 0
    of fldAddMagnetLink:
      if field.valueType == bridgeTypeString:
        gAddMagnetLink = decodeStringBytes(field.payload)
    of fldAddTorrentPath:
      if field.valueType == bridgeTypeString:
        gAddTorrentPath = decodeStringBytes(field.payload)
    of fldDownloadDir:
      if field.valueType == bridgeTypeString:
        gDownloadDir = decodeStringBytes(field.payload)
    of fldListenPort:
      if field.valueType == bridgeTypeString:
        gListenPort = decodeStringBytes(field.payload)
    of fldMaxDownloadRate:
      if field.valueType == bridgeTypeString:
        gDownloadBandwidth = decodeStringBytes(field.payload)
    of fldMaxUploadRate:
      if field.valueType == bridgeTypeString:
        gUploadBandwidth = decodeStringBytes(field.payload)
    of fldBandwidthPercent:
      if field.valueType == bridgeTypeString:
        gBandwidthPercent = decodeStringBytes(field.payload)
    of fldDownloadBandwidthUnit:
      if field.valueType == bridgeTypeString:
        gDownloadBandwidthUnit = decodeStringBytes(field.payload)
    of fldUploadBandwidthUnit:
      if field.valueType == bridgeTypeString:
        gUploadBandwidthUnit = decodeStringBytes(field.payload)
    of fldMaxPeers:
      if field.valueType == bridgeTypeString:
        gMaxPeers = decodeStringBytes(field.payload)
    of fldSuperSeedingDefault:
      if field.valueType == bridgeTypeBool and field.payload.len > 0:
        gRuntime.protocols.superSeedingDefault = field.payload[0] != 0
    of fldShareModeDefault:
      if field.valueType == bridgeTypeBool and field.payload.len > 0:
        gRuntime.protocols.shareModeDefault = field.payload[0] != 0
    of fldShareTargetDefault:
      if field.valueType == bridgeTypeString:
        gRuntime.protocols.shareTargetDefault = decodeStringBytes(field.payload).strip
    of fldTrackerExchangeDefault:
      if field.valueType == bridgeTypeBool and field.payload.len > 0:
        gRuntime.protocols.trackerExchangeDefault = field.payload[0] != 0
    of fldMagnetPeersEnabled:
      if field.valueType == bridgeTypeBool and field.payload.len > 0:
        gRuntime.protocols.magnetPeersEnabled = field.payload[0] != 0
    of fldHttpSeedsEnabled:
      if field.valueType == bridgeTypeBool and field.payload.len > 0:
        gRuntime.protocols.httpSeedsEnabled = field.payload[0] != 0
    of fldUrlSeedsEnabled:
      if field.valueType == bridgeTypeBool and field.payload.len > 0:
        gRuntime.protocols.urlSeedsEnabled = field.payload[0] != 0
    of fldTrackerIpHintsEnabled:
      if field.valueType == bridgeTypeBool and field.payload.len > 0:
        gRuntime.protocols.trackerIpHintsEnabled = field.payload[0] != 0
    of fldTrackerUrlDataEnabled:
      if field.valueType == bridgeTypeBool and field.payload.len > 0:
        gRuntime.protocols.trackerUrlDataEnabled = field.payload[0] != 0
    of fldDhtScrapeEnabled:
      if field.valueType == bridgeTypeBool and field.payload.len > 0:
        gRuntime.protocols.dhtScrapeEnabled = field.payload[0] != 0
    of fldDhtItemsEnabled:
      if field.valueType == bridgeTypeBool and field.payload.len > 0:
        gRuntime.protocols.dhtItemsEnabled = field.payload[0] != 0
    of fldDhtSampleRepliesEnabled:
      if field.valueType == bridgeTypeBool and field.payload.len > 0:
        gRuntime.protocols.dhtSampleRepliesEnabled = field.payload[0] != 0
    of fldOptimisticVerificationEnabled:
      if field.valueType == bridgeTypeBool and field.payload.len > 0:
        gRuntime.protocols.optimisticVerificationEnabled = field.payload[0] != 0
    of fldWebTorrentEnabled:
      if field.valueType == bridgeTypeBool and field.payload.len == 1:
        gRuntime.protocols.webTorrentEnabled = field.payload[0] != 0 and webTorrentSupported()
    of fldBlockRacingEnabled:
      if field.valueType == bridgeTypeBool and field.payload.len > 0:
        gRuntime.protocols.blockRacingEnabled = field.payload[0] != 0
    of fldDhtEnabled:
      if field.valueType == bridgeTypeBool and field.payload.len > 0:
        gDhtEnabled = field.payload[0] != 0
    of fldPexEnabled:
      if field.valueType == bridgeTypeBool and field.payload.len > 0:
        gPexEnabled = field.payload[0] != 0
    of fldLsdEnabled:
      if field.valueType == bridgeTypeBool and field.payload.len > 0:
        gLsdEnabled = field.payload[0] != 0
    of fldUtpEnabled:
      if field.valueType == bridgeTypeBool and field.payload.len > 0:
        gUtpEnabled = field.payload[0] != 0
    of fldWebSeedEnabled:
      if field.valueType == bridgeTypeBool and field.payload.len > 0:
        gWebSeedEnabled = field.payload[0] != 0
    of fldTrackerScrapeEnabled:
      if field.valueType == bridgeTypeBool and field.payload.len > 0:
        gTrackerScrapeEnabled = field.payload[0] != 0
    of fldHolepunchEnabled:
      if field.valueType == bridgeTypeBool and field.payload.len > 0:
        gHolepunchEnabled = field.payload[0] != 0
    of fldEncryptionMode:
      if field.valueType == bridgeTypeString:
        gEncryptionMode = decodeStringBytes(field.payload)
    of fldIncomingPeersEnabled:
      if field.valueType == bridgeTypeBool and field.payload.len > 0:
        gRuntime.incomingPeersEnabled = field.payload[0] != 0
    of fldPortMappingEnabled:
      if field.valueType == bridgeTypeBool and field.payload.len > 0:
        gRuntime.portMappingEnabled = field.payload[0] != 0
    of fldPauseAfterDownload:
      if field.valueType == bridgeTypeBool and field.payload.len > 0:
        gRuntime.pauseAfterDownload = field.payload[0] != 0
    of fldActionPriority:
      if field.valueType == bridgeTypeString:
        gActionPriority = decodeStringBytes(field.payload)
    of fldShowAddTorrent:
      if field.valueType == bridgeTypeBool and field.payload.len > 0:
        gShowAddTorrent = field.payload[0] != 0
    of fldShowSettings:
      if field.valueType == bridgeTypeBool and field.payload.len > 0:
        gShowSettings = field.payload[0] != 0
    of fldShowRemoveConfirm:
      if field.valueType == bridgeTypeBool and field.payload.len > 0:
        gShowRemoveConfirm = field.payload[0] != 0
    of fldRemoveDeleteFiles:
      if field.valueType == bridgeTypeBool and field.payload.len > 0:
        gRemoveDeleteFiles = field.payload[0] != 0
    of fldActionTorrentId:
      if field.valueType == bridgeTypeInt64:
        gActionTorrentId = decodeInt64Bytes(field.payload, gActionTorrentId.int64).int
    of fldSelectedTorrentId:
      if field.valueType == bridgeTypeInt64:
        let requested = decodeInt64Bytes(field.payload, -1).int
        if tag in [tagSetFilePriority, tagSetAllFilePriorities, tagDownloadOnlyFile, tagReadPieceLayout]:
          if requested != gSelectedTorrentId and input != nil: input.staleFileOwner = true
          continue
        gSelectedTorrentId = requested
        gSelectedTorrentIdAtomic.store(gSelectedTorrentId, moRelease)
    of fldDetailTab:
      if field.valueType == bridgeTypeInt64:
        if tag in [tagSetFilePriority, tagSetAllFilePriorities, tagDownloadOnlyFile, tagReadPieceLayout]: continue
        gDetailTab = decodeInt64Bytes(field.payload, gDetailTab.int64).int
    else:
      discard

# ============================================================
# Build patch
# ============================================================

proc addPatchField(fields: var seq[PatchField], fieldId: uint16, valueType: uint8,
                   payload: sink seq[byte]) =
  if fieldId == 0'u16:
    return
  fields.add PatchField(fieldId: fieldId, valueType: valueType, payload: payload)

proc addPatchBoolField(fields: var seq[PatchField], fieldId: uint16, value: bool) =
  addPatchField(fields, fieldId, bridgeTypeBool, @[if value: 1'u8 else: 0'u8])

proc addPatchIntField(fields: var seq[PatchField], fieldId: uint16, value: int) =
  addPatchField(fields, fieldId, bridgeTypeInt64, encodeInt64Bytes(value.int64))

proc addPatchFloatField(fields: var seq[PatchField], fieldId: uint16, value: float) =
  addPatchField(fields, fieldId, bridgeTypeDouble, encodeDoubleBytes(value))

proc addPatchStringField(fields: var seq[PatchField], fieldId: uint16, value: string) =
  addPatchField(fields, fieldId, bridgeTypeString, bytesFromString(value))

proc addPatchJsonStringField(fields: var seq[PatchField], fieldId: uint16, value: string) =
  addPatchField(fields, fieldId, bridgeTypeJson, bytesFromString(value))

proc overviewState(): tuple[id: int, status: TorrentStatus, stopping, relocating, goalMet,
    opening, checking, metadata, hasPeers, yielded, protected, held, removing,
    ready, reopening, first, blocked, network, volume, hasTrackers, waiting: bool, goal: int] =
  # A queued or paused row has no client to publish a fresh graph. Check
  # its diagnosis inputs around each action, including queue side effects.
  result.id = -1
  if libraryCovered or gDetailTab != 0 or gSelectedTorrentId < 0: return
  let ts = findTorrentById(gSelectedTorrentId)
  if ts != nil:
    result = (ts.id, ts.status, ts.pausePending, ts.location != nil, ts.policy.seedGoalMet,
              ts.openingSource, ts.recheckPending or ts.scan.total > 0, ts.metadataPending, ts.peerCount > 0,
              ts.standby.yielded, ts.seedProtected, ts[].temporaryPause > 0, ts.removalPending,
              ts.standby.ready, ts.standby.request != 0 or ts.standby.forceWake,
              ts.policy.position == 0 and ts.policy.priority == "first",
              ts.waitForVolume or driveBlocked(ts[]), gRuntime.networkIssue.len > 0,
              ts.volumePending, ts.trackerCount > 0 or ts.announceUrls.len > 0,
              ts.seed.waiting > 0, ts.policy.seedHealthyCopies)

proc activityJSON(ts: ptr TorrentState, publication = TracePublication(),
                  base = TracePublication()): string =
  if ts == nil: return
  let history = ts.history
  if history == nil and gRuntime.networkEvents.len == 0 and not ts.policy.seedGoalMet and
      ts.location == nil and not ts.pausePending and not ts.standby.yielded and not ts.seedProtected and
      ts.status notin {tsChecking, tsQueued, tsPaused, tsIdle, tsWaiting, tsError} and
      not ts.openingSource and not ts.metadataPending: return
  var current: ActivityMetrics
  result = "{\"id\":" & $ts.id
  if publication.revision > 0:
    result.add(",\"revision\":" & $publication.revision & ",\"base\":" & $base.revision)
  result.add(",\"samples\":[")
  if history != nil:
    let n = history.samples.len
    let start = if base.revision == 0: 0 else: n - (publication.samples - base.samples)
    if n > 0: current = history.samples[(history.cursor + n - 1) mod n].metrics
    for i in start ..< n:
      let p = addr history.samples[(if n < ActivityLimit: i else: (i + history.cursor) mod n)]
      if i > start: result.add(',')
      if p.encoded.len == 0:
        # A given sample is serialized once, even as the chart scrolls.
        let current {.cursor.} = p.metrics
        p.encoded = $(%*{"time": p.time, "clockTime": p.clockTime, "down": p.down, "up": p.up, "peers": p.peers,
          "interested": current.interested, "choked": current.choked, "requests": current.requests,
          "requestTarget": current.requestTarget, "pending": p.pending, "read": current.readRate,
          "disk": current.writeRate, "verified": p.verified, "hash": current.hashRate,
          "diskWaitMs": current.waitMs, "queueBytes": current.queueBytes, "queueDepth": current.queueDepth,
          "queueLimit": current.queueLimit, "sampledBytes": current.sampledBytes,
          "duplicateBytes": current.duplicateBytes, "samplesSent": current.sampled,
          "sampleSpacing": current.spacing, "resumeHits": current.resumeHits,
          "resumeMisses": current.resumeMisses, "received": p.received, "verifiedBytes": p.verifiedBytes})
      result.add(p.encoded)
  result.add(']')
  if base.revision == 0 or publication.network != base.network or publication.events != base.events:
    result.add(",\"events\":[")
    var first = true
    template appendEvents(list: seq[JsonNode]) =
      for event in list:
        if not first: result.add(',')
        first = false
        result.add($event)
    appendEvents(gRuntime.networkEvents)
    if history != nil: appendEvents(history.events)
    result.add(']')
  result.add(",\"diagnosis\":")
  var remedy: string
  result.add($(%transferDiagnosis(ts[], current, addr remedy)))
  if remedy.len > 0:
    result.add(",\"remedy\":")
    result.add($(%remedy))
  if current.resumeReason.len > 0:
    result.add(",\"resumeReason\":")
    result.add($(%current.resumeReason))
  result.add('}')

proc addOverview(fields: var seq[PatchField], ts: ptr TorrentState, incremental: bool, receipt: int) =
  # Never assume a successful dispatch means Swift applied the patch.
  # A receipt is valid for one published view of one transfer only.
  if ts == nil or not incremental:
    gRuntime.publishedTrace = TracePublication()
    addPatchStringField(fields, fldTransferActivity, activityJSON(ts))
    return
  inc gRuntime.traceSerial
  var current = TracePublication(revision: gRuntime.traceSerial, id: ts.id,
                                 network: gRuntime.networkSerial)
  var retained = 0
  if ts.history != nil:
    current.samples = ts.history.sampleSerial
    current.events = ts.history.eventSerial
    retained = ts.history.samples.len
  var base = gRuntime.publishedTrace
  if receipt <= 0 or receipt != base.revision or current.id != base.id or
      current.samples - base.samples notin 0..retained or current.events < base.events:
    base = TracePublication()
  let encoded = activityJSON(ts, current, base)
  if encoded.len > 0:
    addPatchField(fields, fldTransferActivity, TraceValueType, bytesFromString(encoded))
    gRuntime.publishedTrace = current
  else:
    addPatchStringField(fields, fldTransferActivity, "")
    gRuntime.publishedTrace = TracePublication()

const InlinePieceFiles = 128

proc pieceLayoutJson(ts: TorrentState): string =
  # The piece inspector needs only the immutable layout, never priorities or
  # completion fractions. The normal Files tab retains its full row model.
  var w = initJsonWriter(ts.fileInfo.len * 48)
  w.beginArray()
  for i, file in ts.fileInfo:
    w.beginArray()
    w.writeInt(file.length)
    w.writeInt(if i < ts.filePads.len: ts.filePads[i] else: 0'i64)
    w.writeString(file.path)
    w.endArray()
  w.endArray()
  w.finish()

proc beginIndexedRows(w: var JsonWriter, previousCount: int, indices: openArray[int]) =
  w.beginObject()
  w.key("previousCount"); w.writeInt(previousCount)
  w.key("indices"); w.beginArray()
  for i in indices: w.writeInt(i)
  w.endArray()
  w.key("items")

include ./row_writer

proc displayedState(ts: TorrentState, held: int): string =
  if ts.location != nil: return "moving"
  if held > 0 and ts.status == tsQueued: return "paused"
  if ts.status == tsDownloading:
    if ts.standby.yielded: return "queued"
    # A worker starts in downloading before it has opened its source.
    # Originals and already complete selections are checking storage and
    # must not inflate the download count in menus or smart collections.
    if ts.seedSource.len > 0 or (ts.openingSource and not ts.needsDownloadSlot):
      return "checking"
  $ts.status

proc buildPatchBinary(includeEditableFields: bool, dirtyMask: uint32,
                      changedRows: openArray[int] = [], appendFrom = -1,
                      detailRows: openArray[int] = [], binaryMessages = false,
                      compactRows = false, traceUpdates = false, traceReceipt = 0,
                      rowPublication = 0'u16): seq[byte] =
  var fields: seq[PatchField] = @[]
  let selected = findTorrentById(gSelectedTorrentId)
  if (dirtyMask and dmTorrents) != 0:
    let indexed = changedRows.len > 0
    let appending = not indexed and appendFrom in 0 ..< gTorrents.len
    let first = if appending: appendFrom else: 0
    let count = if indexed: changedRows.len else: gTorrents.len - first
    var w = initRows(rowTorrent, compactRows, gTorrents.len, count, changedRows,
                     (if appending: first else: -1))
    for row in 0 ..< count:
      let idx = if indexed: changedRows[row] else: first + row
      let ts {.cursor.} = gTorrents[idx]
      w.beginRow(idx)
      w.writeField("id", ts.id)
      w.writeField("name", ts.name)
      w.writeField("infoHash", ts.infoHash)
      let held = ts.temporaryPause
      w.writeField("state", ts.displayedState(held))
      if held > 0 or ts.policy.temporaryLimitUntil > 0:
        w.beginGroup("activeTimers")
        w.writeField("pauseUntil", held)
        w.writeField("limitUntil", ts.policy.temporaryLimitUntil)
        w.writeField("download", ts.policy.temporaryDownload)
        w.writeField("upload", ts.policy.temporaryUpload)
        w.endGroup()
      w.writeField("pendingAction", if ts.removalPending: "removing"
        elif ts.pausePending and ts.location == nil: "pausing" else: "")
      w.writeField("locationPhase", if ts.location != nil: ts.location.phase else: "")
      w.writeField("locationProgress", if ts.location != nil: ts.location.progress else: 0.0)
      w.writeField("progress", ts.progress)
      w.writeField("downloadRate", ts.downloadRate)
      w.writeField("uploadRate", ts.uploadRate)
      w.writeField("downloaded", ts.downloaded)
      w.writeField("uploaded", ts.uploaded)
      w.writeField("totalSize", ts.totalSize)
      w.writeField("peerCount", ts.peerCount)
      w.writeField("seedCount", if ts.hasTrackerResponse: ts.seedCount else: -1)
      w.writeField("wantedProgress", ts.wantedProgress)
      w.writeField("wantedBytes", ts.wantedBytes)
      w.writeField("wantedRemaining", ts.wantedRemaining)
      w.writeField("downloadDir", ts.downloadDir)
      w.writeField("optimisticAccepted", ts.agreement.accepted)
      w.writeField("optimisticConfirmed", ts.agreement.confirmed)
      w.writeField("optimisticRejected", ts.agreement.rejected)
      w.writeField("optimisticPending", ts.agreement.pending)
      w.writeField("pieceStrip", if ts.metadataPending: "" else: ts.pieceStrip)
      w.writeField("pieceLength", ts.pieceLength)
      w.writeField("queuePosition", ts.policy.position)
      w.writeField("queuePriority", if ts.policy.priority.len == 0: "normal" else: ts.policy.priority)
      w.writeField("tags", ts.policy.tags)
      w.writeField("trackerHosts", ts.trackerHosts)
      w.writeField("downloadLimit", ts.policy.downloadLimit)
      w.writeField("uploadLimit", ts.policy.uploadLimit)
      w.writeField("seedRatio", ts.policy.seedRatio)
      w.writeField("seedMinutes", ts.policy.seedMinutes)
      w.writeField("seededMinutes", int(ts.policy.seededSeconds / 60))
      w.writeField("seedGoalMet", ts.policy.seedGoalMet)
      w.writeField("seedHealthyCopies", ts.policy.seedHealthyCopies)
      w.writeField("protectLastSeed", ts.policy.protectLastSeed)
      w.writeField("seedProtected", ts.seedProtected)
      w.writeField("observedCopies", ts.seed.copiesForDisplay)
      w.writeField("queueYielded", ts.standby.yielded)
      w.writeField("metainfoPath", ts.torrentFilePath)
      w.writeField("uploadedToday", ts.uploadCalendar.today)
      w.writeField("uploadedWeek", ts.uploadCalendar.week)
      w.writeField("lastActivityAt", ts.lastActivity)
      w.writeField("driveId", ts.volumeId)
      if ts.completion != nil:
        w.beginGroup("completionDestination")
        w.writeField("folder", ts.completion.target)
        w.writeField("driveID", ts.completion.volumeId)
        w.endGroup()
      w.writeField("allocatedBytes", ts.allocatedBytes.float)
      w.writeField("lastActivity", if ts.lastActivity > 0: formatTimestamp(ts.lastActivity) else: "")
      w.writeField("torrentFormat", ts.torrentFormat)
      w.writeField("seedSource", ts.seedSource)
      w.writeField("spacePending", ts.spacePending)
      w.writeField("recentChecks", if ts.metadataPending: "" else: ts.recentChecks)
      w.writeField("eta", ts.eta)
      w.writeField("addedDate", ts.addedDate)
      w.writeField("completedDate", ts.completedDate)
      w.writeField("errorText", if ts.errorText.len == 0 and ts.completion != nil:
                      ts.completion.issue else: ts.errorText)
      w.writeField("ratio", ts.ratio)
      # Swift uses a zero piece count to show magnet discovery. Keep the
      # last verified history in the session while this client waits.
      w.writeField("pieceCount", if ts.metadataPending: 0 else: ts.pieceCount)
      w.writeField("verifiedPieces", if ts.metadataPending: 0 else: ts.verifiedPieces)
      w.writeField("checkedPieces", ts.scan.checked)
      w.writeField("piecesToCheck", ts.scan.total)
      w.writeField("openingSource", ts.openingSource or
        (ts.paused and ts.metadataRequested and ts.fileInfo.len == 0 and ts.torrentFilePath.len > 0))
      w.writeField("metadataPieces", ts.protocol.metadataPieces)
      w.writeField("metadataReceived", ts.protocol.metadataReceived)
      w.writeField("trackerCount", ts.trackerCount)
      w.writeField("protocolPrivate", ts.protocol.isPrivate)
      w.writeField("protocolDhtEnabled", ts.protocol.dhtEnabled)
      w.writeField("protocolPexEnabled", ts.protocol.pexEnabled)
      w.writeField("protocolLsdEnabled", ts.protocol.lsdEnabled)
      w.writeField("protocolUtpEnabled", ts.protocol.utpEnabled)
      w.writeField("protocolWebTorrentEnabled", ts.protocol.webTorrentEnabled)
      w.writeField("protocolWebSeedEnabled", ts.protocol.webSeedEnabled)
      w.writeField("protocolScrapeEnabled", ts.protocol.scrapeEnabled)
      w.writeField("protocolHolepunchEnabled", ts.protocol.holepunchEnabled)
      w.writeField("protocolEncryptionMode", ts.protocol.encryptionMode)
      w.writeField("protocolUtpPeers", ts.protocol.utpPeers)
      w.writeField("protocolTcpPeers", ts.protocol.tcpPeers)
      w.writeField("protocolWebTorrentPeers", ts.protocol.webTorrentPeers)
      w.writeField("protocolLsdAnnounces", ts.protocol.lsdAnnounces)
      w.writeField("protocolLsdPeers", ts.protocol.lsdPeers)
      w.writeField("protocolLsdLastError", ts.protocol.lsdLastError)
      w.writeField("protocolLsdRestriction", ts.protocol.lsdRestriction)
      let proto {.cursor.} = ts.protocol
      if proto.webSeedBytes != 0 or proto.webSeedFailures != 0:
        w.beginGroup("webSourceStats")
        w.writeField("bytes", proto.webSeedBytes.float)
        w.writeField("failures", proto.webSeedFailures)
        w.endGroup()
      if proto.holepunchAttempts != 0 or proto.holepunchSuccesses != 0 or
          proto.holepunchActive != 0 or proto.holepunchLastError.len > 0 or
          proto.dhtProbes != 0 or proto.dhtConnects != 0 or proto.dhtDeclines != 0 or
          proto.dhtIntroduced != 0:
        w.beginGroup("introductionStats")
        w.writeField("attempts", proto.holepunchAttempts)
        w.writeField("successes", proto.holepunchSuccesses)
        w.writeField("active", proto.holepunchActive)
        w.writeField("lastError", proto.holepunchLastError)
        w.writeField("dhtProbes", proto.dhtProbes)
        w.writeField("dhtConnects", proto.dhtConnects)
        w.writeField("dhtDeclines", proto.dhtDeclines)
        w.writeField("dhtIntroduced", proto.dhtIntroduced)
        w.endGroup()
      # The manager already accounts for the short last piece. A cached map
      # may be stale when the Pieces tab is hidden and costs O(pieces) to scan.
      let pctVerified = clamp(ts.progress, 0.0, 1.0)
      let pctOptimistic = if ts.totalSize > 0:
                            clamp(ts.agreement.pendingBytes.float / ts.totalSize, 0.0, 1.0 - pctVerified)
                          else: 0.0
      let pctPartial = if ts.totalSize > 0:
                         clamp(ts.storedBytes / ts.totalSize - pctVerified - pctOptimistic,
                               0.0, max(0.0, 1.0 - pctVerified - pctOptimistic))
                       else: 0.0
      w.writeField("pctVerified", pctVerified)
      w.writeField("pctOptimistic", pctOptimistic)
      w.writeField("pctPartial", pctPartial)
      w.endRow()
    fields.finishRows(fldTorrents, w)

  if (dirtyMask and (dmPreview or dmSwarm)) != 0:
    addPatchStringField(fields, fldAddPreviewSource, gRuntime.addPreviewSource)
  if (dirtyMask and dmSwarm) != 0:
    addPatchStringField(fields, fldAddSwarmJSON, gRuntime.addSwarmJSON)
  if (dirtyMask and dmPreview) != 0:
    addPatchStringField(fields, fldAddPreviewJSON, gRuntime.addPreviewJSON)
    addPatchStringField(fields, fldAddPreviewError, gRuntime.addPreviewError)
  if (dirtyMask and dmActivity) != 0:
    fields.addOverview(if gDetailTab == 0: selected else: nil, traceUpdates, traceReceipt)
  if (dirtyMask and (dmSelection or dmSeedingReport)) != 0 and not libraryCovered:
    # Clear a previously displayed report exactly once when leaving Overview.
    # Switching among other tabs has no seeding payload.
    if gDetailTab == 0 and selected != nil and selected.seed.sampled:
      addPatchStringField(fields, fldSeedingReport, selected.seed.encodeSeedInsights(selected.id))
    elif gRuntime.publishedSeedReport or (dirtyMask and dmAll) == dmAll:
      addPatchStringField(fields, fldSeedingReport, "")
  if (dirtyMask and dmArchive) != 0:
    addPatchStringField(fields, fldActivitySample, activityArchiveJSON())
  if (dirtyMask and dmImport) != 0:
    addPatchStringField(fields, fldImportResult, gRuntime.importResult)
    addPatchIntField(fields, fldImportSavedRevision, int(gSavedRevision.load(moAcquire)))
  if (dirtyMask and dmCheckedImports) != 0:
    var tokens = ""
    for batch in gRuntime.checkedImports:
      if tokens.len > 0: tokens.add(',')
      tokens.add(batch.token)
    addPatchStringField(fields, fldCheckedImports, tokens)
  if (dirtyMask and dmSourceCache) != 0:
    var protected = newJArray()
    for row in gTorrents:
      if row.torrentFilePath.len < 72: continue
      let leaf = row.torrentFilePath.extractFilename.toLowerAscii
      if leaf.len == 72 and leaf.endsWith(".torrent"): protected.add(%leaf)
    addPatchStringField(fields, fldSourceCacheKeys, $protected)
  if (dirtyMask and dmPlayback) != 0:
    if gRuntime.previewBinary:
      addPatchField(fields, fldPreviewResult, bridgeTypeMessage, bytesFromString(gRuntime.previewResult))
    else:
      addPatchStringField(fields, fldPreviewResult, gRuntime.previewResult)
  if (dirtyMask and (dmSchedule or dmSettings)) != 0:
    addPatchStringField(fields, fldActiveSchedule,
      if gRuntime.bandwidthChoices.currentKey == "automatic": gRuntime.activeProfile.name else: "")
    addPatchStringField(fields, fldBandwidthState, bandwidthJson())

  let deferredLayout = gDetailTab == 4 and selected != nil and
    not selected.metadataPending and selected.fileInfo.len > InlinePieceFiles
  if (dirtyMask and dmPieceLayout) != 0 and deferredLayout:
    addPatchStringField(fields, fldPieceLayout, pieceLayoutJson(selected[]))
  elif not libraryCovered and ((gDetailTab == 4 and (dirtyMask and dmFiles) != 0) or
      (dirtyMask and dmSelection) != 0):
    # Reset even for different torrents with the same number of files.
    addPatchStringField(fields, fldPieceLayout, if deferredLayout: "pending" else: "")
  if (dirtyMask and dmFiles) != 0:
    if gDetailTab == 4:
      if selected != nil and not selected.metadataPending and not deferredLayout: buildFileInfo(selected[])
      else: gFiles.setLen(0)
    let indexed = gDetailTab == 1 and detailRows.len > 0
    let count = if indexed: detailRows.len else: gFiles.len
    var w = initRows(rowFile, compactRows, gFiles.len, count,
                     detailRows.toOpenArray(0, if indexed: detailRows.high else: -1))
    for row in 0 ..< count:
      let f {.cursor.} = gFiles[if indexed: detailRows[row] else: row]
      w.beginRow(if indexed: detailRows[row] else: row)
      w.writeField("index", f.index)
      w.writeField("path", f.path)
      w.writeField("size", f.size)
      w.writeField("progress", f.progress)
      w.writeField("priority", f.priority)
      w.writeField("padLength", f.padLength)
      w.endRow()
    fields.finishRows(fldFiles, w)

  if (dirtyMask and dmPeers) != 0:
    let indexed = gDetailTab == 2 and detailRows.len > 0
    let count = if indexed: detailRows.len else: gPeers.len
    var w = initRows(rowPeer, compactRows, gPeers.len, count,
                     detailRows.toOpenArray(0, if indexed: detailRows.high else: -1))
    for row in 0 ..< count:
      let p {.cursor.} = gPeers[if indexed: detailRows[row] else: row]
      w.beginRow(if indexed: detailRows[row] else: row)
      w.writeField("address", p.address)
      w.writeField("client", p.client)
      w.writeField("downloadRate", p.downloadRate)
      w.writeField("uploadRate", p.uploadRate)
      w.writeField("progress", p.progress)
      w.writeField("flags", p.flags)
      w.writeField("flagsTooltip", p.flagsTooltip)
      w.writeField("source", p.source)
      w.writeField("transport", p.transport)
      w.writeField("connectionID", p.connectionID)
      w.writeField("inbound", p.inbound)
      w.endRow()
    fields.finishRows(fldPeers, w)

  if (dirtyMask and dmTrackers) != 0:
    var w = initRows(rowTracker, compactRows, gTrackers.len, gTrackers.len, [])
    for row, t in gTrackers:
      w.beginRow(row)
      w.writeField("url", trackerOrigin(t.url))
      w.writeField("status", t.status)
      w.writeField("seeders", t.seeders)
      w.writeField("leechers", t.leechers)
      w.writeField("completed", t.completed)
      w.writeField("lastAnnounce", t.lastAnnounce)
      w.writeField("nextAnnounce", t.nextAnnounce)
      w.writeField("lastScrape", t.lastScrape)
      w.writeField("nextScrape", t.nextScrape)
      w.writeField("errorText", trackerErrorLabel(t.errorText))
      w.writeField("source", t.source)
      w.endRow()
    fields.finishRows(fldTrackers, w)
  if (dirtyMask and (dmTrackers or dmTrackerExchange)) != 0:
    addPatchStringField(fields, fldTrackerExchangeReport, visibleExchangeReport(selected))

  if (dirtyMask and dmPieceMap) != 0:
    let activeMap = selected != nil and gDetailTab == 4 and not selected.metadataPending
    if (dirtyMask and dmPieceCells) != 0:
      addPatchStringField(fields, fldPieceMapData, gPieceMapData)
    if (dirtyMask and dmPieceAvailability) != 0:
      addPatchStringField(fields, fldPieceAvailability, if activeMap: selected.availability else: "")
    if (dirtyMask and dmPieceRequests) != 0:
      addPatchStringField(fields, fldPieceRequests, if activeMap: selected.requests else: "")

  if (dirtyMask and (dmSettings or dmLibraryState)) != 0:
    addPatchBoolField(fields, fldAutomaticQueue, gRuntime.automaticQueue)
    let edit = gRuntime.edits.latest
    addPatchStringField(fields, fldUndoTitle, if edit != nil: edit.actionName else: "")
    addPatchIntField(fields, fldUndoRevision, if edit != nil: edit.serial else: 0)
    addPatchStringField(fields, fldDuplicateInfo, gRuntime.duplicate.duplicateJSON)
  if (dirtyMask and dmStatus) != 0:
    if gDrives.publish or (dirtyMask and dmAll) == dmAll:
      addPatchStringField(fields, fldDriveReport, driveReportJson())
      gDrives.publish = false
    addPatchFloatField(fields, fldStatusDownRate, gStatusDownRate)
    addPatchFloatField(fields, fldStatusUpRate, gStatusUpRate)
    addPatchIntField(fields, fldStatusDhtNodes, gStatusDhtNodes)
    let message = if gRuntime.workerError.len > 0: gRuntime.workerError
                  elif gRuntime.sessionSaveError.len > 0: gRuntime.sessionSaveError
                  elif gRuntime.sessionWarning.len > 0: gRuntime.sessionWarning
                  elif gRuntime.networkIssue.len > 0 and gStatusText.len == 0: gRuntime.networkIssue
                  else: gStatusText
    addPatchStringField(fields, fldStatusText, message)
    addPatchBoolField(fields, fldPollActive, gPollActive)

  if (dirtyMask and dmSelection) != 0:
    addPatchIntField(fields, fldSelectedTorrentId, gSelectedTorrentId)
    addPatchIntField(fields, fldDetailTab, gDetailTab)
    addPatchIntField(fields, fldActionTorrentId, gActionTorrentId)

  if (dirtyMask and dmNat) != 0:
    addPatchStringField(fields, fldNatProtocol, gRuntime.mapping.protocol)
    addPatchStringField(fields, fldNatExternalIp, gRuntime.mapping.externalIp)
    addPatchStringField(fields, fldNatGatewayIp, gRuntime.mapping.gateway)
    addPatchStringField(fields, fldNatLocalIp, gRuntime.mapping.localIp)
    addPatchBoolField(fields, fldNatDoubleNat, gRuntime.mapping.doubleNat)
    addPatchStringField(fields, fldNatOuterProtocol, gRuntime.mapping.outerProtocol)
    addPatchStringField(fields, fldNatOuterGatewayIp, gRuntime.mapping.outerGateway)
    addPatchBoolField(fields, fldNatPortsForwarded, gRuntime.mapping.forwarded)
    addPatchIntField(fields, fldNatActiveMappings, gRuntime.mapping.active)
    addPatchStringField(fields, fldNatDetail, gRuntime.mapping.detail)
    addPatchStringField(fields, fldNatTcpMapping, gRuntime.mapping.tcp)
    addPatchStringField(fields, fldNatUdpMapping, gRuntime.mapping.udp)
    addPatchStringField(fields, fldNatIpv6Firewall, gRuntime.mapping.ipv6Firewall)
    addPatchStringField(fields, fldNatInbound4, gRuntime.mapping.inbound4)
    addPatchStringField(fields, fldNatInbound6, gRuntime.mapping.inbound6)
    addPatchStringField(fields, fldRouterCheck, gRuntime.routerCheck)
    addPatchStringField(fields, fldRouterMappings, gRuntime.routerMappings)

  if (dirtyMask and dmConnectionReply) != 0 and gRuntime.connectionReplies.len > 0:
    let replies = "[" & gRuntime.connectionReplies.join(",") & "]"
    addPatchField(fields, fldConnectionReplies,
      (if binaryMessages: bridgeTypeMessage else: bridgeTypeString), bytesFromString(replies))
    gRuntime.connectionReplies.setLen(0)
  if (dirtyMask and dmFolderReply) != 0 and
      (not includeEditableFields or (dirtyMask and dmDialogs) == 0):
    addPatchBoolField(fields, fldShowSettings, gShowSettings)
    addPatchStringField(fields, fldSettingsError, gRuntime.settingsError)

  if (dirtyMask and (dmSettings or dmSettingsOptions)) != 0:
    addPatchStringField(fields, fldSettingsOptions, $(%*{
      "seedingDefaults": gRuntime.seedingDefaults,
      "indexEnabled": gRuntime.indexEnabled,
      "indexChecks": gRuntime.indexChecksPerMinute,
      "proxyActive": gRuntime.networkProfile.proxyKind != 0}))
  if (dirtyMask and dmSettings) != 0:
    addPatchStringField(fields, fldIncompleteDir, gRuntime.incompleteDir)
    addPatchStringField(fields, fldCompletedDir, gRuntime.completedDir)
    addPatchStringField(fields, fldMaxConcurrent, gRuntime.maxConcurrent)
    addPatchStringField(fields, fldScheduleRules, gRuntime.scheduleRules)
    addPatchBoolField(fields, fldIncomingPeersEnabled, gRuntime.incomingPeersEnabled)
    addPatchBoolField(fields, fldPortMappingEnabled, gRuntime.portMappingEnabled)
    addPatchBoolField(fields, fldPauseAfterDownload, gRuntime.pauseAfterDownload)
    addPatchStringField(fields, fldDownloadDir, gDownloadDir)
    addPatchStringField(fields, fldListenPort, gListenPort)
    addPatchStringField(fields, fldMaxDownloadRate, gDownloadBandwidth)
    addPatchStringField(fields, fldMaxUploadRate, gUploadBandwidth)
    addPatchStringField(fields, fldDownloadBandwidthUnit, gDownloadBandwidthUnit)
    addPatchStringField(fields, fldUploadBandwidthUnit, gUploadBandwidthUnit)
    addPatchStringField(fields, fldBandwidthPercent, gBandwidthPercent)
    addPatchStringField(fields, fldMaxPeers, gMaxPeers)
    addPatchBoolField(fields, fldSuperSeedingDefault, gRuntime.protocols.superSeedingDefault)
    addPatchBoolField(fields, fldShareModeDefault, gRuntime.protocols.shareModeDefault)
    addPatchStringField(fields, fldShareTargetDefault, gRuntime.protocols.shareTargetDefault)
    addPatchBoolField(fields, fldTrackerExchangeDefault, gRuntime.protocols.trackerExchangeDefault)
    addPatchBoolField(fields, fldMagnetPeersEnabled, gRuntime.protocols.magnetPeersEnabled)
    addPatchBoolField(fields, fldHttpSeedsEnabled, gRuntime.protocols.httpSeedsEnabled)
    addPatchBoolField(fields, fldUrlSeedsEnabled, gRuntime.protocols.urlSeedsEnabled)
    addPatchBoolField(fields, fldTrackerIpHintsEnabled, gRuntime.protocols.trackerIpHintsEnabled)
    addPatchBoolField(fields, fldTrackerUrlDataEnabled, gRuntime.protocols.trackerUrlDataEnabled)
    addPatchBoolField(fields, fldDhtScrapeEnabled, gRuntime.protocols.dhtScrapeEnabled)
    addPatchBoolField(fields, fldDhtItemsEnabled, gRuntime.protocols.dhtItemsEnabled)
    addPatchBoolField(fields, fldDhtSampleRepliesEnabled, gRuntime.protocols.dhtSampleRepliesEnabled)
    addPatchBoolField(fields, fldOptimisticVerificationEnabled, gRuntime.protocols.optimisticVerificationEnabled)
    addPatchBoolField(fields, fldBlockRacingEnabled, gRuntime.protocols.blockRacingEnabled)
    addPatchBoolField(fields, fldWebTorrentEnabled, gRuntime.protocols.webTorrentEnabled)
    addPatchBoolField(fields, fldWebTorrentAvailable, webTorrentSupported())
    addPatchBoolField(fields, fldDhtEnabled, gDhtEnabled)
    addPatchBoolField(fields, fldPexEnabled, gPexEnabled)
    addPatchBoolField(fields, fldLsdEnabled, gLsdEnabled)
    addPatchBoolField(fields, fldUtpEnabled, gUtpEnabled)
    addPatchBoolField(fields, fldWebSeedEnabled, gWebSeedEnabled)
    addPatchBoolField(fields, fldTrackerScrapeEnabled, gTrackerScrapeEnabled)
    addPatchBoolField(fields, fldHolepunchEnabled, gHolepunchEnabled)
    addPatchStringField(fields, fldEncryptionMode, gEncryptionMode)
    addPatchStringField(fields, fldActionPriority, gActionPriority)

  if includeEditableFields and (dirtyMask and dmDialogs) != 0:
    addPatchBoolField(fields, fldShowAddTorrent, gShowAddTorrent)
    addPatchStringField(fields, fldAddError, if gShowAddTorrent: gRuntime.addError else: "")
    # A Settings response also updates dialog visibility. Clear a closed
    # source instead of echoing its path or a potentially private magnet.
    addPatchStringField(fields, fldAddMagnetLink, if gShowAddTorrent: gAddMagnetLink else: "")
    addPatchStringField(fields, fldAddTorrentPath, if gShowAddTorrent: gAddTorrentPath else: "")
    addPatchBoolField(fields, fldShowSettings, gShowSettings)
    addPatchStringField(fields, fldSettingsError, gRuntime.settingsError)
    addPatchBoolField(fields, fldShowRemoveConfirm, gShowRemoveConfirm)
    addPatchBoolField(fields, fldRemoveDeleteFiles, gRemoveDeleteFiles)

  let count = min(fields.len, int(high(uint16)))
  var length = 4 + 8 * count
  for i in 0 ..< count: length += fields[i].payload.len
  result = newSeqOfCap[byte](length)
  appendLeU16(result, count.uint16)
  appendLeU16(result, rowPublication)
  for i in 0 ..< count:
    let f {.cursor.} = fields[i]
    appendLeU16(result, f.fieldId)
    result.add f.valueType
    result.add 0'u8
    appendLeU32(result, f.payload.len.uint32)
    if f.payload.len > 0:
      let offset = result.len
      result.setLen(offset + f.payload.len)
      copyMem(addr result[offset], unsafeAddr f.payload[0], f.payload.len)

# ============================================================
# Sync from snapshot
# ============================================================

# ============================================================
# Init
# ============================================================

proc ensureInit() =
  if not gInitialized:
    gPeerBudget.descriptorLimit = ensureTorrentDescriptors()
    # A process-wide signal handler cannot safely outlive this dynamic library.
    when defined(bridgeCrashTrace): installCrashHandler()
    initRuntimeDefaults(gRuntime)
    initMailbox[UiEvent](gEventQueue)
    initMailbox[BridgeCommand](gCommandQueue)
    initMailbox[string](gLogBuffer)
    initMailbox[SessionSave](gPendingSessionSave)
    # Create notification pipe (non-blocking)
    var fds: array[2, cint]
    if posix.pipe(fds) == 0:
      gNotifyPipeRead = fds[0]
      gNotifyPipeWrite = fds[1]
      discard fcntl(gNotifyPipeRead, F_SETFL,
        fcntl(gNotifyPipeRead, F_GETFL) or O_NONBLOCK)
      discard fcntl(gNotifyPipeWrite, F_SETFL,
        fcntl(gNotifyPipeWrite, F_GETFL) or O_NONBLOCK)
    gNotifyPending.store(false)
    # Create command notify pipe (main thread → event loop wake)
    var cmdFds: array[2, cint]
    if posix.pipe(cmdFds) == 0:
      gCmdPipeRead = cmdFds[0]
      gCmdPipeWrite = cmdFds[1]
      discard fcntl(gCmdPipeRead, F_SETFL,
        fcntl(gCmdPipeRead, F_GETFL) or O_NONBLOCK)
      discard fcntl(gCmdPipeWrite, F_SETFL,
        fcntl(gCmdPipeWrite, F_GETFL) or O_NONBLOCK)
    gCmdNotifyPending.store(false)
    gShutdownComplete.store(false)
    gDroppedEventCount.store(0'u64, moRelaxed)
    gDroppedCommandCount.store(0'u64, moRelaxed)
    gDirty.store(true, moRelaxed)
    gDirtyMask = dmAll or dmSettings
    gInitialized = true

# ============================================================
# Event loop thread
# ============================================================

proc eventLoopMain(options: NetworkOptions) {.thread.} =
  {.cast(gcsafe).}:
    try:
      # Client state, shared transports and the dispatch table belong to a
      # single CPS executor. Disk and hash jobs run on the blocking pool.
      let loop = initMtRuntime(numWorkers = 1, numBlockingThreads = 0)
      try:
        let commands = commandProcessor(options)
        runCps(commands)
        commands.read()
      finally:
        shutdownMtRuntime(loop)
    except Exception as e:
      logBridge "[EVENT LOOP] " & e.msg & " (" & $e.name & ")" & getStackTrace(e)
      pushEvent(UiEvent(kind: uiWorkerError, text: e.msg))
    finally:
      # Only the joining thread may clear eventLoopRunning.
      gShutdownComplete.store(true, moRelease)

proc ensureEventLoop() =
  if not gEventLoopRunning and not gRuntime.shuttingDown and gRuntime.workerError.len == 0:
    # A connection request or early poll can arrive before StartPoll.
    # Always load any persisted binding or proxy before opening sockets.
    loadSession()
    gRuntime.networkChanging = gRuntime.networkProfile.requiresNetworkSetup
    let cfg = configSnapshot()
    let options = NetworkOptions(listenPort: cfg.listenPort, utp: cfg.enableUtp,
                   profile: gRuntime.networkProfile,
                   indexEnabled: gRuntime.indexEnabled, indexConfig: cfg,
                   indexChecksPerMinute: gRuntime.indexChecksPerMinute,
                   indexExclusions: gRuntime.indexExclusions,
                   portMapping: gRuntime.portMappingEnabled,
                   incomingPeersEnabled: gRuntime.incomingPeersEnabled,
                   pauseAfterDownload: gRuntime.pauseAfterDownload)
    gShutdownComplete.store(false, moRelaxed)
    createThread(gEventLoopThread, eventLoopMain, options)
    gEventLoopRunning = true

# ============================================================
# Action names (for diagnostics)
# ============================================================

proc actionName(tag: uint32): string =
  if tag < actionNames.len.uint32: actionNames[tag] else: "Unknown"

# ============================================================
# Update selected torrent detail data (runs on main thread)
# ============================================================

proc clearDetailState() =
  gFiles.setLen(0)
  gPeers.setLen(0)
  gTrackers.setLen(0)
  gPieceMapData = ""

proc updateSelectedTorrentDetail(changes: ptr seq[int] = nil) =
  if libraryCovered: return
  if gSelectedTorrentId < 0:
    clearDetailState()
    return

  let idx = findTorrentIdx(gSelectedTorrentId)
  if idx < 0:
    clearDetailState()
    return

  let ts {.cursor.} = gTorrents[idx]
  case detailMask(gDetailTab)
  of dmFiles:
    if ts.metadataPending: gFiles.setLen(0)
    else: buildFileInfo(ts, changes)
  of dmPeers: buildPeerInfoFromSnapshot(ts.id, changes)
  of dmTrackers: buildTrackerInfo(ts)
  of dmPieceMap:
    if ts.metadataPending: gPieceMapData = ""
    elif ts.pieceStrip.isExactStrip(ts.pieceCount): gPieceMapData = ts.pieceStrip
    elif ts.pieceMapData.len == 0 and ts.status in {tsPaused, tsQueued, tsWaiting} and
        ts.fileInfo.len > 0 and ts.pieceCount > 0 and ts.verifiedPieces == 0 and ts.progress == 0:
      # A new, paused transfer has a known layout and no verified pieces.
      # Publish an empty grid only for the open inspector. Never synthesize
      # the location of pieces when an older session saved just a fraction.
      gPieceMapData = repeat('0', ts.pieceCount)
    else: gPieceMapData = ts.pieceMapData
  else: discard

# ============================================================
# Dispatch pipeline types (decode -> domain -> effects -> patch)
# ============================================================

type
  BridgeErrorKind* = enum
    beDecodeError
    beDomainError
    beEffectError
    beInternalInvariantError

  BridgeEffectIntent* = object
    kind*: BridgeEffectKind
    payload*: string

  DomainResult = object
    pollSkipped: bool
    changedRows: seq[int]
    detailRows: seq[int]
    effectIntents: seq[BridgeEffectIntent]
    diagnostics: seq[string]


# ============================================================
# Dispatch (runs on main thread, called by Swift)
# ============================================================

proc bridgeDispatch(payload: ptr uint8, payloadLen: uint32,
                    outp: ptr GUIBridgeDispatchOutput): int32 {.cdecl.} =
  ## Top-level wrapper: catch ALL exceptions (including Defect) to prevent
  ## them from crossing the C FFI boundary into Swift (undefined behavior).
  try:
    return dispatch(gRuntime, payload, payloadLen, outp)
  except Exception as e:
    logBridge "[BRIDGE] UNHANDLED EXCEPTION: " & e.msg & " (" & $e.name & ")"
    if outp != nil:
      outp[].statePatch = writeBlob(@[])
      outp[].effects = writeBlob(@[])
      outp[].emittedActions = writeBlob(@[])
      outp[].diagnostics = writeBlob("Error: " & e.msg)
    return -1

proc requestPausedMetadata(allowUnknownMagnet: bool) =
  requestInactiveMetadata(findTorrentById(gSelectedTorrentId), allowUnknownMagnet)

proc requestInactiveMetadata(ts: ptr TorrentState, allowUnknownMagnet: bool) =
  # A start parked only for drive identification reads the file or
  # magnet cache in prepareSource. Defer a separate read until we know
  # the transfer will wait, even when the queue has a limit.
  if ts != nil and ts.volumePending and ts.status == tsQueued:
    if ts.magnetUri.len > 0 and (allowUnknownMagnet or ts.pieceCount > 0):
      ts.inspectMagnetAfterVolume = true
    return
  # Resume All can be paused before the first scan, without this torrent
  # ever having been selected. Load its last verified map lazily as well.
  if ts != nil and (ts.paused or ts.status in {tsQueued, tsWaiting}) and ts.location == nil and (ts.fileInfo.len == 0 or
      (ts.pieceMapData.len == 0 and (ts.verifiedSnapshot.len > 0 or ts.progress >= 1))) and
      not ts.metadataRequested and (ts.torrentFilePath.len > 0 or
      (ts.magnetUri.len > 0 and (ts.pieceCount > 0 or allowUnknownMagnet))):
    ensureEventLoop()
    ts.metadataRequested = enqueueCommand(BridgeCommand(kind: cmdReadMetadata,
      intParam: ts.id, text: ts.torrentFilePath, expectedHash: ts.infoHash,
      metadataGeneration: ts.metadataGeneration,
      magnetSource: ts.magnetUri,
      verifiedSnapshot: ts.verifiedSnapshot, boolParam: ts.progress >= 1))

proc addSource(source: string, magnet: bool, folder: string, paused: bool,
               priorities: sink seq[string] = @[], tags = "", background = false, expected = "",
               seedSource = "", batch = false, aliases = default(VerifiedAliases),
               privateTorrent = false, reviewDuplicate = false): bool =
  ## Shared entry point for the add sheet and drops. Resolve a duplicate
  ## before launching a second client or writing another session entry.
  var name = ""
  var infoHash = ""
  var magnetTrackers: seq[string]
  var previouslyPrivate = false
  var linkedV2 = ""
  if seedSource.len > 0:
    when not declared(SeedSourceKind):
      showNotice("Update the torrent engine to share original files read-only.")
      return false
    if seedSource notin ["file", "folder"] or magnet or expected.len notin [40, 64] or
        not expected.allCharsInSet(HexDigits):
      showNotice("Review this torrent again before sharing original files.")
      return false
  if magnet:
    try:
      let parsed = parseSourceMagnet(source)
      previouslyPrivate = gRuntime.indexExclusions.knownPrivate(parsed)
      when declared(MagnetLink):
        if parsed.infoHashV2 != default(Hash256):
          linkedV2 = bytesToHex(parsed.infoHashV2)
      infoHash = parsed.sourceKey
      magnetTrackers = parsed.trackers
      name = if parsed.displayName.len > 0: parsed.displayName else: "Loading metadata..."
    except ValueError as e:
      showNotice("Invalid magnet link — " & e.msg)
      return false
  elif source.len == 0 or source.splitFile.ext.toLowerAscii != ".torrent":
    showNotice("Select a .torrent file")
    return false
  else:
    name = extractFilename(source)
    infoHash = expected

  let path = if magnet: "" else: source
  let existing = findExistingTorrentIdx(path, infoHash, aliases)
  if existing < 0 and previouslyPrivate:
    # A cached private file list can be shown for another URI. Only the
    # original reviewed link may supply trackers for a new private row.
    if not privateTorrent or not gRuntime.previewPrivate or expected != infoHash or
        expected != gRuntime.previewHash or source != gRuntime.addPreviewSource or
        sha256(source) notin gRuntime.reviewedPrivateMagnets:
      showNotice(PrivateReviewRequired)
      return false
  if existing >= 0:
    if gTorrents[existing].removalPending:
      showNotice(if background: "This transfer is being removed. The import will be retried."
                 else: "This transfer is being removed. Add it again when removal finishes.")
      return false
    if not background:
      if reviewDuplicate:
        let row = addr gTorrents[existing]
        let matches = infoHash.len == 0 or row.infoHash.len == 0 or
          infoHash in [row.infoHash, row.hashV1, row.hashV2] or
          (aliases.v1.len > 0 and aliases.v1 == row.infoHash) or
          (aliases.v2.len > 0 and aliases.v2 == row.infoHash)
        if not matches or (linkedV2.len > 0 and linkedV2 notin [row.hashV2, row.infoHash] and
            (row.fileInfo.len > 0 or row.hashV2.len > 0)):
          showNotice("The torrent’s identity differs from the saved copy. Review the original source.")
          return false
        let offer = DuplicateOffer(id: row.id, key: row.infoHash,
          expectedV1: (if infoHash.len == 40: infoHash else: aliases.v1),
          expectedV2: (if linkedV2.len > 0: linkedV2 elif infoHash.len == 64: infoHash else: aliases.v2),
          privateSource: previouslyPrivate or privateTorrent or row.protocol.isPrivate)
        if not offer.privateSource:
          if magnet:
            var tiers: seq[seq[string]]
            for url in magnetTrackers: tiers.add(@[url])
            offer.proposed = publicSuggestions(tiers)
          elif expected.len > 0 and gRuntime.addPreviewSource == source and gRuntime.previewHash == expected:
            offer.proposed = gRuntime.previewTrackers
        gRuntime.duplicate = offer
        row[].refreshDuplicate()
        gShowAddTorrent = true
        gRuntime.addError = ""
        markDirty(dmDialogs)
      if magnet and expected.len > 0 and not gTorrents[existing].clientActive and
          gTorrents[existing].fileInfo.len == 0:
        # A previous cache miss suppresses repeated lookups. A successful
        # preview of the same inactive magnet can now supply the layout.
        inc gTorrents[existing].metadataGeneration
        gTorrents[existing].metadataRequested = false
      gSelectedTorrentId = gTorrents[existing].id
      showNotice("Already in library")
  else:
    let problem = folderSyntaxProblem(folder)
    if problem.len > 0:
      showNotice(problem)
      return false
    let route = downloadRoute(folder, seedSource)
    if route.issue.len > 0:
      showNotice(route.issue)
      return false
    let probeVolume = when defined(macosx) and declared(storageVolumeId):
                        route.working.expandTilde.normalizedPath.startsWith("/Volumes/")
                      else: false
    if not paused or probeVolume:
      when not declared(DownloadReservation):
        if legacyMoveInProgress(): return false
      ensureEventLoop()
      if gRuntime.workerError.len > 0 or gShutdownComplete.load(moAcquire):
        showNotice("Transfer service stopped. Quit and reopen Swell.")
        return false
    let next = gNextTorrentId
    let added = registerTorrent(name, "", paused, move priorities,
      torrentPath = path, magnetUri = (if magnet: source else: ""), infoHash = infoHash,
      downloadDir = route.working, volumeId = route.workingVolume,
      policy = gRuntime.seedingDefaults.newTransfer(tags), probeVolume = probeVolume,
      seedSource = seedSource, deferQueue = batch, hashV1 = aliases.v1, hashV2 = aliases.v2,
      privateTorrent = privateTorrent)
    if added < 0: return false
    if added == next and previouslyPrivate:
      gRuntime.reviewedPrivateMagnets.excl(sha256(source))
    if added == next: gTorrents[^1].completion = route.completion
    if added == next and aliases.v2.len > 0:
      gTorrents[^1].torrentFormat = if aliases.v1.len > 0: "Hybrid" else: "v2"
    if added == next and magnetTrackers.len > 0:
      # Tracker rules are useful on a paused or queued magnet before
      # either a metadata cache hit or its first network connection.
      gTorrents[^1].announceUrls = move magnetTrackers
      gTorrents[^1].trackerCount = gTorrents[^1].announceUrls.len
      gTorrents[^1].trackerHosts = trackerDomains(gTorrents[^1].announceUrls)
    if not background: gSelectedTorrentId = added
    let notice = if added != next: "Already in library"
                 elif paused: "Added paused"
                 elif gTorrents[^1].status == tsQueued: "Added to queue"
                 elif magnet: "Adding magnet link…"
                 else: "Adding torrent…"
    if not background and not batch:
      if added != next or gTorrents[^1].status == tsQueued: showNotice(notice)
      elif paused or gTorrents[^1].clientActive: showNotice(notice, added)
    # A monitored source saves the entire batch in one revision.
    if not background and not batch: saveSession()
    markDirty(dmTorrents)
  if background or batch: return true
  gSelectedTorrentIdAtomic.store(gSelectedTorrentId, moRelease)
  gDetailTab = 0
  # A preview can already have populated the cache before this row existed.
  # Keep a cold, unpreviewed paused add free of unnecessary disk requests.
  requestPausedMetadata(allowUnknownMagnet = expected.len > 0 or existing >= 0)
  markDirty(dmSelection)
  true

proc requestLocationChange(id: int, request: LocationRequest) =
  let ts = findTorrentById(id)
  if ts == nil or ts.removalPending or ts.location != nil: return
  if ts.volumePending:
    showNotice("Wait for the drive check to finish, then try again.")
    return
  if gRuntime.sessionWriteBlocked or (request.automatic and gRuntime.sessionSaveError.len > 0):
    showNotice("Resolve the library save error before changing download folders.")
    return
  if ts.pausePending or ts.recheckPending or not ts[].cancelSeedCheck():
    showNotice("Wait for this torrent to finish pausing or checking, then try again.")
    return
  if ts.seedSource.len > 0 and request.moveData:
    showNotice("Originals are read-only. Move them in Finder and choose Use Existing Folder.")
    return
  if request.moveData and ts.infoHash.len notin [40, 64]:
    showNotice("Open this torrent and wait for its metadata before moving data.")
    if gSelectedTorrentId == id: requestPausedMetadata()
    return
  if not request.hasChoice or request.target.len == 0 or '\0' in request.target or
      not request.target.expandTilde.isAbsolute:
    showNotice("Choose a download folder and how to handle existing data.")
    return
  request.target = request.target.expandTilde.normalizedPath
  request.sourceVolume = ts.volumeId
  if driveBlocked(request.target, request.targetVolume) or driveBlocked(ts.downloadDir, ts.volumeId):
    showNotice("This drive is being prepared for ejection. Allow writes in Download Drives first.")
    return
  request.inspect = request.relinkExisting or request.automatic or ts.paused or ts.status in {tsQueued, tsWaiting}
  when not declared(DownloadReservation):
    for other in gTorrents:
      if other.id == id: continue
      if other.location != nil:
        showNotice("Wait for the previous folder change to finish.")
        return
      if request.moveData and (other.clientActive or other.pausePending):
        showNotice("This version of the torrent engine needs other transfers paused before moving files.")
        return
  ensureEventLoop()
  ts.location = LocationChange(target: request.target, resume: not ts.paused,
                               wasActive: ts.clientActive, previousStatus: ts.status,
                               relinkExisting: request.relinkExisting,
                               automatic: request.automatic, pending: request, phase: "queued")
  if request.relinkExisting and ts.status == tsError: ts.location.resume = false
  if request.relinkExisting and request.targetVolume.len > 0:
    let updated = remountedTorrentPath(ts[], request.target)
    if updated.len > 0:
      if gPathOwners.getOrDefault(updated, id) != id:
        ts.location = nil
        showNotice("Another transfer already uses this torrent file.")
        return
      # Claim the prospective source as well as the old one until the
      # worker commits, so a concurrent import cannot steal either name.
      gPathOwners[updated] = id
      ts.location.remountedSource = updated
  inc ts.metadataGeneration
  ts.location.ticket = ts.metadataGeneration
  ts.metadataRequested = false
  gRuntime.waitingLocations.addLast(id)
  admitLocationChanges()
  markDirty(dmTorrents or dmStatus)

include ./library_bridge

proc previewSource(cancel: bool) =
  inc gRuntime.previewGeneration
  gRuntime.addPreviewSource = ""
  gRuntime.addPreviewJSON = ""
  gRuntime.addPreviewError = ""
  gRuntime.addSwarmJSON = ""
  gRuntime.previewHash = ""
  gRuntime.previewAliases = default(VerifiedAliases)
  gRuntime.previewTrackers.setLen(0)
  gRuntime.previewPrivate = false
  markDirty(dmPreview or dmSwarm)
  let path = gAddTorrentPath.strip()
  let source = if cancel: "" elif path.len > 0: path else: gAddMagnetLink.strip()
  var originalPrivate = false
  if path.len == 0 and source.len > 0:
    # After Cancel, an exact reviewed URI can reuse its original tracker
    # under the same restrictions as a saved private source.
    originalPrivate = gRuntime.reviewedPrivateMagnets.len > 0 and
      sha256(source) in gRuntime.reviewedPrivateMagnets
    for torrent in gTorrents:
      if torrent.protocol.isPrivate and torrent.magnetUri == source:
        originalPrivate = true
        break
  if not cancel: ensureEventLoop()
  if (not cancel or gEventLoopRunning) and not enqueueCommand(BridgeCommand(
      kind: cmdPreview, metadataGeneration: gRuntime.previewGeneration, text: source,
      originalPrivateMagnet: originalPrivate,
      config: configSnapshot(), boolParam: path.len == 0), critical = cancel):
    gRuntime.addPreviewSource = source
    gRuntime.addPreviewError = gStatusText

proc selectedPriorities(value: string): seq[string] =
  if value.len == 0: return
  let items = parseJson(value)
  if items.kind != JArray: raise newException(ValueError, "Check the file selection.")
  var any = false
  for item in items:
    let priority = item.getStr()
    if priority notin ["normal", "high", "sequential", "stream", "skip"]:
      raise newException(ValueError, "Check the file priorities.")
    if priority != "skip": any = true
    result.add(priority)
  if not any: raise newException(ValueError, "Select a file to download.")

proc dispatch*(runtime: var BridgeRuntime, payload: ptr uint8, payloadLen: uint32,
               outp: ptr GUIBridgeDispatchOutput): int32 =
  # Migration shim: runtime object API is exposed; singleton runtime is still
  # the active backing store for this cutover.
  discard addr runtime
  ensureInit()

  let request = decodeRequestEnvelope(payload, payloadLen)
  let actionTag = request.actionTag
  if request.malformed:
    if outp != nil:
      outp[].statePatch = writeBlob(@[])
      outp[].effects = writeBlob(@[])
      outp[].emittedActions = writeBlob(@[])
      outp[].diagnostics = writeBlob("DecodeError(malformed_request_frame)")
    return 0'i32
  if gRuntime.shuttingDown:
    if outp != nil: outp[] = default(GUIBridgeDispatchOutput)
    return 0
  let previousDetail = detailMask(gDetailTab)
  let revealing = libraryCovered and actionTag == tagResumeLibraryDisplay
  let previousSelection = gSelectedTorrentId
  let previousOverview = overviewState()
  let priorQueue = gRuntime.queueRevision
  let published = if (gDirtyMask and dmTorrents) == 0 and gRuntime.publishedCount == gTorrents.len:
                    gRuntime.publishedCount
                  else: -1
  let committed = if actionTag == tagSaveSettings: settingsJson() else: nil
  if actionTag in [tagAddTorrentFromFile, tagAddTorrentFromMagnet, tagDropTorrentFile]:
    # Drops and older bridge requests use committed defaults.
    gRuntime.addDownloadDir = gDownloadDir
    gRuntime.addPaused = false
  # Missing fields on a delayed or cancelled action must never repeat an
  # earlier target, especially a previous removal or verification.
  if actionTag in [tagRemoveTorrent, tagConfirmRemove, tagRecheckTorrent,
      tagPauseTorrent, tagResumeTorrent, tagOpenInFinder, tagCopyMagnetLink]:
    gActionTorrentId = -1
  if actionTag in [tagRemoveTorrent, tagConfirmRemove]: gRemoveDeleteFiles = false
  if actionTag in [tagSetFilePriority, tagSetAllFilePriorities, tagDownloadOnlyFile]:
    # An incomplete action must never repeat an earlier file choice.
    gActionTorrentId = -1
    gActionPriority = ""
  var location: LocationRequest
  if actionTag == tagChangeTorrentLocation:
    gActionTorrentId = -1
    new(location)
  var input: ActionInput
  # Both receipts were decoded directly from the validated frame. Skip the
  # intermediate field array on a heartbeat even with both receipts present.
  let receiptBytes = 16 * (ord(request.traceReceipt > 0) + ord(request.rowReceipt > 0))
  if actionTag != tagPoll or payloadLen.int != 8 + receiptBytes:
    syncFromRequestFields(payload, payloadLen, actionTag, location, addr input)

  if actionTag notin [tagPoll, tagReadPreview, tagConnectionCommand]:
    logBridge "bridgeDispatch tag=" & $actionTag & " (" & actionName(actionTag) & ")"

  var domain = DomainResult(
    pollSkipped: false,
    effectIntents: @[],
    diagnostics: @[]
  )
  let editedFiles = if request.indexedUpdates and outp != nil and previousDetail == dmFiles and
      previousSelection == gSelectedTorrentId and gDetailTab == 1 and
      (gDirtyMask and (dmFiles or dmSelection)) == 0: addr domain.detailRows else: nil

  case actionTag
  of tagPoll:
    # Ensure polling cannot launch a second listener or resurrect a shutdown.
    ensureEventLoop()
    if not libraryCovered and request.traceUpdates and gDetailTab == 0 and
        request.traceReceipt != gRuntime.publishedTrace.revision:
      # The last patch never reached this store. Repair even a paused
      # graph, which might otherwise never receive a new sample.
      markDirty(dmActivity)
    let pollTicks = getMonoTime().ticks
    let pollTime = pollTicks.float / 1e9
    # Only Poll consumes the notification. Acknowledge it before the
    # drain so a producer racing that drain or serialization can signal
    # fresh work. Unrelated menu dispatches must neither clear a pending
    # wake nor immediately publish an intentionally deferred batch.
    let signaled = gNotifyPending.exchange(false, moAcquireRelease)
    # A watchdog poll still runs housekeeping, but must not split a
    # deferred batch. If a timer stalls or the pipe is unavailable, the
    # watchdog can drain the entire queue without waiting for a signal.
    let drain = signaled or libraryCovered or gNotifyPipeWrite < 0 or
                pollTicks >= gNextProgressWake.load(moAcquire)
    var pr = processUiEvents(request.indexedUpdates, pollTime, drain)
    if gRuntime.importRevision > 0 and gSavedRevision.load(moAcquire) >= gRuntime.importRevision:
      gRuntime.importRevision = 0
      gRuntime.importResult = ""
      markDirty(dmImport)
    let wallClock = now()
    scheduleTick(wallClock)
    # Expiry can affect rows outside the reactor's incremental patch.
    if serviceTemporary(wallClock): pr.changedRows.setLen(0)
    if gEventLoopRunning and gShutdownComplete.load(moAcquire) and gRuntime.workerError.len == 0:
      reportWorkerFailure("")
      pr.selectedTorrentAffected = true
    else:
      domain.changedRows = move pr.changedRows
    if gStatusText.len > 0 and getMonoTime() >= gRuntime.noticeExpires:
      showNotice("")
    # Update detail data only when events affected the selected torrent
    if gSelectedTorrentId < 0:
      clearDetailState()
    elif pr.selectedTorrentAffected and not libraryCovered:
      let selected = findTorrentById(gSelectedTorrentId)
      if selected != nil and (selected.paused or selected.status in {tsQueued, tsWaiting}) and
          selected.errorText.len == 0:
        requestPausedMetadata()
      if request.indexedUpdates and outp != nil and previousSelection == gSelectedTorrentId and
          previousDetail in [dmFiles, dmPeers] and previousDetail == detailMask(gDetailTab) and
          (gDirtyMask and (dmSelection or dmFiles or dmPeers)) == previousDetail:
        # Selection, tab and collection size must match Swift's baseline.
        # If membership changed at the same size, compare complete rows.
        let before = if previousDetail == dmFiles: gFiles.len else: gPeers.len
        updateSelectedTorrentDetail(addr domain.detailRows)
        let after = if previousDetail == dmFiles: gFiles.len else: gPeers.len
        if before != after or (after > 0 and domain.detailRows.len == after):
          domain.detailRows.setLen(0)
        elif domain.detailRows.len == 0:
          gDirtyMask = gDirtyMask and not previousDetail
      elif gDetailTab != 4 or (gDirtyMask and dmPieceCells) != 0:
        updateSelectedTorrentDetail()
    # Skip patch only when nothing changed at all
    if not pr.hadEvents and gDirtyMask == 0'u32:
      domain.pollSkipped = true
    # Checkpoint progress every 30s, including retries after failed writes.
    # Peer, graph and rate-only ticks never need to encode an idle library.
    if not gRuntime.sessionWriteBlocked and
        (gRuntime.checkpointPending or gRuntime.sessionSaveError.len > 0) and
        pollTime - gLastSaveTime >= 30.0:
      gLastSaveTime = pollTime
      saveSession()

  of tagStartPoll:
    if not gPollActive:
      gPollActive = true
      loadSession()
      ensureEventLoop()
      markDirty(dmSettings)  # Push restored settings to Swift
    else:
      ensureEventLoop()

  of tagAddTorrentFromFile, tagAddTorrentFromMagnet, tagDropTorrentFile:
    if gRuntime.duplicate != nil:
      # A rapid double submit cannot replace an outstanding decision.
      gShowAddTorrent = true
      markDirty(dmDialogs)
    let source = if actionTag == tagAddTorrentFromMagnet: gAddMagnetLink.strip()
                 else: gAddTorrentPath.strip()
    let magnet = actionTag == tagAddTorrentFromMagnet or
      (actionTag == tagDropTorrentFile and source.toLowerAscii.startsWith("magnet:"))
    var accepted = false
    try:
      let priorities = selectedPriorities(input.priorities)
      let expected = if actionTag != tagDropTorrentFile and source == gRuntime.addPreviewSource:
                       gRuntime.previewHash else: ""
      if priorities.len > 0 and expected.len == 0:
        raise newException(ValueError, "Preview this torrent again before choosing files.")
      accepted = gRuntime.duplicate != nil or addSource(source, magnet, gRuntime.addDownloadDir, gRuntime.addPaused,
                           priorities, expected = expected, seedSource = input.seedSource,
                           reviewDuplicate = true,
                           privateTorrent = expected.len > 0 and gRuntime.previewPrivate,
                           aliases = (if expected.len > 0: gRuntime.previewAliases else: default(VerifiedAliases)))
      if accepted and actionTag != tagDropTorrentFile and gRuntime.previewGeneration > 0:
        previewSource(cancel = true)
    except CatchableError as err:
      showNotice(err.msg)
    if actionTag != tagDropTorrentFile:
      gShowAddTorrent = not accepted or gRuntime.duplicate != nil
      gRuntime.addError = if accepted: "" else: gStatusText
      markDirty(dmDialogs)
    markDirty(dmStatus)

  of tagChangeTorrentLocation:
    requestLocationChange(gActionTorrentId, location)
  of tagLibraryCommand:
    domain.changedRows = handleLibraryCommand(input.ids, input.operation, input.value,
      indexed = request.indexedUpdates and published >= 0, fileRows = editedFiles)
  of tagImportTransfers:
    importTransfers(input.sources, input.folder, input.policy)
  of tagValidateImports:
    ensureEventLoop()
    validateImports(input.sources, input.policy)
  of tagDropTorrents:
    dropTorrents(input.sources)
  of tagPreviewTorrent, tagCancelPreview:
    previewSource(cancel = actionTag == tagCancelPreview)
  of tagReadPreview:
    if input.previewRequest.len > 0:
      ensureEventLoop()
      # The sheet sends one close with no reply or retry. Preserve it in
      # FIFO order even at capacity so a stale deadline cannot outlive it.
      # Leave normal range decoding on the worker.
      var closing = false
      if gCommandQueue.count.load(moRelaxed) >= MailboxMaxCapacity:
        try: closing = playbackRead(input.previewRequest).length == 0
        except ValueError: discard
      let paused = pausedMediaForRead(input.previewRequest)
      if not enqueueCommand(BridgeCommand(kind: cmdReadPlayback, text: input.previewRequest,
          pausedMedia: paused, boolParam: request.binaryMessages), critical = closing):
        try:
          let token = playbackRead(input.previewRequest).token
          gRuntime.previewBinary = false
          gRuntime.previewResult = $(%*{"token": token, "error": gStatusText})
          markDirty(dmPlayback)
        except ValueError: discard

  of tagRemoveTorrent, tagConfirmRemove:
    let idx = findTorrentIdx(gActionTorrentId)
    if idx >= 0 and not gTorrents[idx].removalPending and gTorrents[idx].location == nil:
      if not gRemoveDeleteFiles and gTorrents[idx].canForgetUnavailableFile():
        rememberRemoval(gTorrents[idx])
        var removed = UiEvent(kind: uiTorrentRemoved, torrentId: gActionTorrentId)
        completeUndoRemoval(idx, removed)
        if gRuntime.addingId == gActionTorrentId or gRuntime.noticeTorrentId == gActionTorrentId:
          showNotice("")
        forgetTorrent(idx)
        if gSelectedTorrentId < 0: clearDetailState()
        reconcileQueue()
        saveSession()
      else:
        ensureEventLoop()
        if enqueueCommand(BridgeCommand(kind: cmdRemoveTorrent,
            intParam: gActionTorrentId, boolParam: gRemoveDeleteFiles,
            expectedHash: (if gTorrents[idx].magnetUri.len > 0: gTorrents[idx].infoHash else: ""))):
          if not gRemoveDeleteFiles: rememberRemoval(gTorrents[idx])
          gTorrents[idx].removalPending = true
          markDirty(dmTorrents)
          saveSession()
    gShowRemoveConfirm = false

  of tagPauseTorrent, tagPauseAll, tagResumeTorrent, tagResumeAll:
    requestActivity(toHashSet([gActionTorrentId]),
      if actionTag in [tagPauseTorrent, tagPauseAll]: "pause" else: "resume",
      all = actionTag in [tagPauseAll, tagResumeAll])

  of tagSuspendLibraryDisplay:
    if not libraryCovered:
      gLibraryCovered.store(true, moRelease)
      for row in gTorrents.mitems:
        row.availability = ""
        row.requests = ""

  of tagSelectTorrent, tagSetDetailTab, tagNavigateTransfer, tagResumeLibraryDisplay:
    if actionTag == tagResumeLibraryDisplay: gLibraryCovered.store(false, moRelease)
    if actionTag == tagNavigateTransfer:
      if findTorrentIdx(gSelectedTorrentId) < 0:
        gSelectedTorrentId = -1
        gSelectedTorrentIdAtomic.store(-1, moRelease)
      if gDetailTab notin 0..4: gDetailTab = 0
    if actionTag in [tagSelectTorrent, tagNavigateTransfer, tagResumeLibraryDisplay]:
      if gSelectedTorrentId < 0: gDetailTab = 0
      requestPausedMetadata()
    if gDetailTab == 2:
      let ts = findTorrentById(gSelectedTorrentId)
      if ts != nil and ts.clientActive and ts.peerSnapshotTime > 0 and
          peerSampleTime() - ts.peerSnapshotTime > 2.0:
        # A stale sample can show disconnected peers and attribute traffic
        # from a hidden interval to a relay that's already idle.
        gPeerSnapshots.del(ts.id)
    updateSelectedTorrentDetail()

  of tagConnectionCommand:
    handleConnectionCommand(input.connectionRequest)

  of tagReadPieceLayout:
    if gDetailTab == 4 and not input.staleFileOwner: markDirty(dmPieceLayout)

  of tagShowAddTorrent:
    dropDuplicate()
    gRuntime.addError = ""
    gShowAddTorrent = true
    gAddMagnetLink = ""
    gAddTorrentPath = ""

  of tagHideAddTorrent:
    dropDuplicate()
    gRuntime.addError = ""
    gShowAddTorrent = false

  of tagCheckRouter:
    if gRuntime.routerCheck != "Checking…":
      gRuntime.routerMappings = ""
      ensureEventLoop()
      if enqueueCommand(BridgeCommand(kind: cmdCheckRouter)):
        gRuntime.routerCheck = "Checking…"
      else:
        gRuntime.routerCheck = gStatusText
      markDirty(dmNat)

  of tagShowSettings, tagHideSettings:
    gRuntime.folderDraft = nil  # Discard a pending check when Settings closes.
    gShowSettings = actionTag == tagShowSettings
    gRuntime.settingsError = ""
    markDirty(dmSettings)

  of tagShowRemoveConfirm:
    gShowRemoveConfirm = true
    gRemoveDeleteFiles = false

  of tagHideRemoveConfirm:
    gShowRemoveConfirm = false

  of tagSaveSettings:
    saveFolderSettings(committed, input.settingsEdits)
    markDirty(dmDialogs or dmStatus)

  of tagSetBandwidth50:
    gBandwidthPercent = "50"
  of tagSetBandwidth80:
    gBandwidthPercent = "80"
  of tagSetBandwidth100:
    gBandwidthPercent = "100"

  of tagSetFilePriority, tagSetAllFilePriorities, tagDownloadOnlyFile:
    let ts = findTorrentById(gSelectedTorrentId)
    if not input.staleFileOwner and ts != nil and ts.location == nil and not ts.removalPending and
       ts.seedSource.len == 0 and not ts.metadataPending and ts.fileInfo.len > 0 and
       (actionTag == tagSetAllFilePriorities or gActionTorrentId in 0 ..< ts.fileInfo.len) and
       (actionTag == tagDownloadOnlyFile or gActionPriority in ["high", "normal", "sequential", "stream", "skip"]):
      var batch: seq[string]
      if actionTag != tagSetFilePriority:
        let priority = if actionTag == tagDownloadOnlyFile: "skip" else: gActionPriority
        batch = newSeq[string](ts.fileInfo.len)
        for i in 0 ..< batch.len: batch[i] = priority
        if actionTag == tagDownloadOnlyFile: batch[gActionTorrentId] = "normal"
      discard commitFileEdit(ts[], gActionTorrentId, gActionPriority, move batch, fileRows = editedFiles)

  of tagSetDownloadDir, tagSetDhtEnabled, tagMagnetLinkChanged,
     tagToggleRemoveFiles, tagTorrentFileSelected:
    discard  # State already synced from snapshot

  of tagCopyMagnetLink, tagOpenInFinder:
    let ts = findTorrentById(gActionTorrentId)
    if ts == nil or ts.removalPending:
      showNotice("Transfer no longer available.")
    elif actionTag == tagOpenInFinder:
      if ts.downloadDir.len == 0 or ts.name in ["", ".", ".."] or ts.name.find({'/', '\0'}) >= 0:
        showNotice("Download location unavailable.")
      else:
        let path = ts.downloadDir.expandTilde / ts.name
        let effect = if ts.seedSource.len > 0: effRevealOriginal else: effOpenPath
        domain.effectIntents.add(BridgeEffectIntent(kind: effect, payload: path))
    elif ts.infoHash.len notin [40, 64]:
      showNotice("Waiting for torrent information")
    else:
      # Retain tracker and selection parameters from public magnets.
      # Never construct a link with private announce URLs or passkeys.
      var magnet = "magnet:?"
      let btih = if ts.infoHash.len == 40: ts.infoHash else: ts.hashV1
      let btmh = if ts.infoHash.len == 64: ts.infoHash else: ts.hashV2
      if btih.len == 40: magnet.add("xt=urn:btih:" & btih)
      if btmh.len == 64:
        if btih.len == 40: magnet.add('&')
        magnet.add("xt=urn:btmh:1220" & btmh)
      magnet.add("&dn=" & encodeUrl(ts.name))
      if ts.magnetUri.len > 0 and not ts.protocol.isPrivate: magnet = ts.magnetUri
      domain.effectIntents.add(BridgeEffectIntent(kind: effCopyText, payload: magnet))

  of tagRecheckTorrent:
    let ts = findTorrentById(gActionTorrentId)
    if ts != nil and ts.location == nil and ts.clientActive and
        ts.status in {tsDownloading, tsSeeding, tsIdle, tsSelected} and
        not ts.pausePending and not ts.removalPending and not ts.metadataPending and
        ts.selectionTicket == 0 and ts[].cancelSeedCheck() and
        (ts.pieceCount > 0 or ts.fileInfo.len > 0):
      ensureEventLoop()
      if enqueueCommand(BridgeCommand(kind: cmdRecheckTorrent, intParam: ts.id)):
        # Disable re-entry before the next poll can deliver uiRechecking.
        ts.status = tsChecking
        ts.recheckPending = true
        markDirty(dmTorrents)

  of tagAppShutdown:
    logBridge "[BRIDGE] AppShutdown"
    archiveInterval.setRecording(false)
    gRuntime.shuttingDown = true
    gRuntime.shutdownRequested.store(true, moRelease)
    if gSessionLoaded or gTorrents.len > 0: saveSession()
    if gEventLoopRunning:
      enqueueCommand(BridgeCommand(kind: cmdShutdown))

  else:
    discard

  # Swift owns editable form state. Never replace a live sheet or rebuild
  # all detail lists in response to a field edit or context-menu command.
  case actionTag
  of tagSelectTorrent, tagSetDetailTab, tagNavigateTransfer, tagResumeLibraryDisplay:
    markDirty(dmSelection or detailMask(gDetailTab))
    if gSelectedTorrentId < 0: markDirty(dmDetails)
    if gDetailTab == 0: markDirty(dmActivity)
    if gDetailTab == 4: markDirty(dmFiles)
  else: discard
  if actionTag != tagPoll:
    let currentDetail = detailMask(gDetailTab)
    gVisibleDetails.store(if libraryCovered: 0'u32 else: currentDetail, moRelease)
    if previousDetail == dmTrackers and
        (currentDetail != dmTrackers or previousSelection != gSelectedTorrentId):
      let previous = findTorrentById(previousSelection)
      if previous != nil: previous.trackerExchangeReport = ""
      markDirty(dmTrackerExchange)
    if not libraryCovered and currentDetail == dmPeers and
        (revealing or previousDetail != dmPeers or previousSelection != gSelectedTorrentId):
      let ts = findTorrentById(gSelectedTorrentId)
      if ts != nil and ts.clientActive and not ts.pausePending and not ts.removalPending:
        discard enqueueCommand(BridgeCommand(kind: cmdReadPeers, intParam: ts.id))
    # Return the latest progress sample in the selection patch. Refresh
    # live overlays independently, even if we already have the exact cells.
    if not libraryCovered and currentDetail == dmPieceMap and
        (revealing or previousDetail != dmPieceMap or previousSelection != gSelectedTorrentId or
         actionTag in [tagSelectTorrent, tagNavigateTransfer]):
      let ts = findTorrentById(gSelectedTorrentId)
      if ts != nil and ts.clientActive and ts.pieceCount > 0 and
          not ts.metadataPending and not ts.pausePending and not ts.removalPending:
        discard enqueueCommand(BridgeCommand(kind: cmdReadPieceMap, intParam: ts.id))
    if previousDetail == dmPieceMap and currentDetail != dmPieceMap:
      # Swift includes scalar state in subsequent action requests.
      gPieceMapData = ""
      markDirty(dmPieceMap)

  if libraryCovered:
    # Keep the actual history, transfer rows, alerts, preview bytes and
    # command responses current. No window is consuming the presentation
    # snapshots. Resume publishes a complete baseline before any indexed
    # detail changes can follow it.
    gDirtyMask = gDirtyMask and not (dmDetails or dmActivity or dmSeedingReport or
                                    dmPieceLayout or dmTrackerExchange)
  elif gDetailTab == 0 and (gDirtyMask and dmActivity) == 0 and previousOverview != overviewState():
    markDirty(dmActivity)
    domain.pollSkipped = false

  # Unlike the Overview, arrays have a shared baseline. A missed append
  # invalidates future indexed updates, even if a later removal happens to
  # restore the previous count. Rebuild only upon a receipt mismatch.
  let repairRows = request.rowReceipts and actionTag == tagPoll and
    request.rowReceipt != gRuntime.publishedRows
  if repairRows:
    domain.pollSkipped = false
    domain.changedRows.setLen(0)
    domain.detailRows.setLen(0)
    markDirty(dmTorrents or dmSelection or dmStatus)
    if not libraryCovered:
      clearDetailState()
      updateSelectedTorrentDetail()
      markDirty(dmDetails or dmActivity)

  # Build response
  var patchBytes: seq[byte] = @[]
  var dirtyEmitted = 0'u32
  # Enqueue effects to event loop for async execution on blocking pool.
  # This avoids blocking the main thread on process fork+wait.
  for intent in domain.effectIntents:
    enqueueCommand(BridgeCommand(kind: cmdExecuteEffect,
      intParam: intent.kind.ord, text: intent.payload))

  if not domain.pollSkipped and gDirtyMask != 0'u32:
    dirtyEmitted = gDirtyMask
    var appendFrom = -1
    # A full queue may have admitted only new waiting rows. Even with
    # a cap, append them if reconciliation did not affect other entries.
    if request.appendUpdates and published >= 0 and published < gTorrents.len and
        priorQueue == gRuntime.queueRevision and actionTag in [tagAddTorrentFromFile,
        tagAddTorrentFromMagnet, tagDropTorrentFile, tagDropTorrents, tagImportTransfers]:
      appendFrom = published
    var publication = 0'u16
    if request.rowReceipts and outp != nil and
        (dirtyEmitted and (dmSelection or dmTorrents or dmFiles or dmPeers or dmTrackers)) != 0:
      publication = if gRuntime.publishedRows == RowRepair - 1: 1'u16 else: gRuntime.publishedRows + 1
      if repairRows: publication = publication or RowRepair
    patchBytes = buildPatchBinary(actionTag != tagPoll, dirtyEmitted, domain.changedRows, appendFrom,
                                  domain.detailRows, request.binaryMessages, request.compactRows,
                                  request.traceUpdates and outp != nil, request.traceReceipt, publication)
    if publication != 0: gRuntime.publishedRows = publication and not RowRepair
    if (dirtyEmitted and dmPreview) != 0: gRuntime.addPreviewJSON = ""
    if (dirtyEmitted and dmPlayback) != 0:
      gRuntime.previewResult = ""
      gRuntime.previewBinary = false
    if outp != nil and (dirtyEmitted and dmTorrents) != 0:
      gRuntime.publishedCount = gTorrents.len
    if outp != nil and (dirtyEmitted and (dmSelection or dmSeedingReport)) != 0 and not libraryCovered:
      let selected = if gDetailTab == 0: findTorrentById(gSelectedTorrentId) else: nil
      gRuntime.publishedSeedReport = selected != nil and selected.seed.sampled
    gDirtyMask = gDirtyMask and not dirtyEmitted

  let droppedEvents = gDroppedEventCount.exchange(0'u64, moAcquireRelease)
  let droppedCommands = gDroppedCommandCount.exchange(0'u64, moAcquireRelease)
  # Swift allocates a UUID and prints a line for every non-empty diagnostic.
  var diagnosticsText = if actionTag in [tagPoll, tagReadPreview, tagConnectionCommand]: "" else: actionName(actionTag)
  if actionTag == tagPoll and gRuntime.sampling.deadline > 0:
    diagnosticsText = gRuntime.sampling.reportTiming(peerSampleTime())
  if droppedEvents > 0'u64 or droppedCommands > 0'u64:
    diagnosticsText.add " drops(events="
    diagnosticsText.add $droppedEvents
    diagnosticsText.add ",commands="
    diagnosticsText.add $droppedCommands
    diagnosticsText.add ")"
  if domain.diagnostics.len > 0:
    diagnosticsText.add " "
    diagnosticsText.add domain.diagnostics.join("; ")

  if outp != nil:
    outp[].statePatch = writeBlob(patchBytes)
    outp[].effects = writeBlob(@[])
    outp[].emittedActions = writeBlob(@[])
    outp[].diagnostics = writeBlob(diagnosticsText)

  0'i32

# ============================================================
# FFI export
# ============================================================

proc bridgeGetNotifyFd(): int32 {.cdecl.} =
  ensureInit()
  gNotifyPipeRead.int32

proc saveFinalPauses() =
  # Swift stops polling as soon as shutdown begins. Replay just the durable
  # changes, without starting transfers, running UI effects or changing a
  # running torrent's restart intent. A timed-out wait may drain a prefix.
  if not gRuntime.shuttingDown: return
  var changed = false
  var events = gEventQueue.drainAll()
  for evt in events.mitems:
    if evt.kind == uiDuplicate:
      if finishDuplicate(evt, evt.intParam): changed = true
      continue
    if evt.kind == uiTorrentRemoved:
      let index = findTorrentIdx(evt.torrentId)
      if index >= 0 and gTorrents[index].removalPending:
        forgetTorrent(index)
        changed = true
      continue
    if evt.kind == uiConnection and evt.connectionTask != nil and
        evt.connectionTask.operation in ["set-trackers", "ban", "unban"]:
      if finishConnection(evt) != 0: changed = true
      continue
    if evt.kind notin {uiAutoPausing, uiTorrentPaused, uiSeedCheck, uiSelectionApplied, uiVolumeChecked, uiClientReady, uiPausedMetadata,
                       uiProgress, uiCompleted, uiStopped}: continue
    let ts = findTorrentById(evt.torrentId)
    if ts == nil or ts.removalPending or ts.location != nil: continue
    if evt.text3.len > 0 and ts.infoHash.len > 0 and
        cmpIgnoreCase(evt.text3, ts.infoHash) != 0: continue
    if evt.kind == uiPausedMetadata:
      # Offline reads can also reveal duplicates. Ignore reads superseded
      # by a resume or relocation.
      if evt.metadataGeneration != ts.metadataGeneration or
          (not ts.paused and ts.status notin {tsQueued, tsWaiting}): continue
      if evt.text.len == 0 and evt.text3.len > 0:
        let owner = claimLayout(evt.text3, evt.hashV1, evt.hashV2, ts.id)
        if owner != ts.id:
          if finishDuplicate(evt, owner): changed = true
          continue
    if evt.protocol.isPrivate and (not ts.protocol.isPrivate or
        (evt.hashV1.len > 0 and ts.hashV1.len == 0) or (evt.hashV2.len > 0 and ts.hashV2.len == 0)):
      ts[].rememberPrivate(evt)
      changed = true
    if evt.kind == uiPausedMetadata: continue
    if evt.kind == uiSeedCheck:
      if ts[].finishSeedCheck(evt): changed = true
    elif evt.kind == uiVolumeChecked:
      if ts[].finishVolumeCheck(evt): changed = true
    elif evt.kind == uiSelectionApplied:
      if evt.text.len == 0: ts[].selectionApplied(evt.intParam)
    elif evt.kind == uiClientReady:
      # The ready event separates an earlier run's samples from this run's
      # absolute counters. Consume it once, even across repeated waits.
      if not ts.clientActive or not ts.openingSource or ts.paused: continue
      # A newly opened file may not have supplied its identity to the UI
      # before quit. Bind the following terminal sample to this source.
      if ts.infoHash.len == 0 and evt.text3.len > 0:
        ts.infoHash = move evt.text3
        changed = true
      ts.uploadedAtStart = ts.uploaded
      when declared(payloadBytesReceived): ts.downloadedAtStart = ts.downloaded
      ts.openingSource = false
    elif evt.kind in {uiProgress, uiCompleted, uiStopped}:
      if not ts.clientActive or ts.openingSource or ts.paused: continue
      if evt.transfer.valid:
        # A seed's bytes on disk are independent of received payload. Do
        # not add an already published progress or completion sample twice.
        let received = ts.downloadedAtStart + evt.transfer.received
        let sent = ts.uploadedAtStart + evt.transfer.sent
        if received > ts.downloaded or sent > ts.uploaded:
          ts.lastActivity = epochTime()
          if sent > ts.uploaded: ts.uploadCalendar.recordUpload(ts.uploaded, sent, calendarDay(now()))
          ts.downloaded = max(ts.downloaded, received)
          ts.uploaded = max(ts.uploaded, sent)
          changed = true
      if evt.kind == uiStopped:
        # An interrupted initial scan has no authoritative totals. Keep
        # its older snapshot, and never turn a running row into a pause.
        if evt.transfer.valid and evt.totalPieces > 0:
          ts[].adoptVerifiedTotals(evt)
          changed = true
        ts.clientActive = false
    elif evt.kind == uiAutoPausing:
      if ts.clientActive and not ts.paused and not ts.pausePending:
        # The worker saw the last wanted piece. Its final bitset can be
        # delayed beyond the shutdown deadline by a tracker or slow drive.
        ts[].beginAutoPause()
        changed = true
    elif ts.pausePending and evt.pieceMapData.len > 0:
      if ts.openingSource:
        ts.uploadedAtStart = ts.uploaded
        when declared(payloadBytesReceived): ts.downloadedAtStart = ts.downloaded
        ts.openingSource = false
      let priorDownloaded = ts.downloaded
      let priorUploaded = ts.uploaded
      adoptStoppedPieces(ts[], evt)
      ts.downloaded = max(ts.downloaded, priorDownloaded)
      ts.uploaded = max(ts.uploaded, priorUploaded)
      ts.clientActive = false
      ts.paused = not ts.queueAfterPause
      let updated = ts.selectionTicket != 0
      if updated: ts[].invalidateSelection()
      ts[].clearSelectionTicket()
      if updated or ts.completion != nil:
        ts[].refreshPausedSelection()
      if ts.paused: ts[].noteCompletion()
      if ts.queueAfterPause: ts.status = if ts.waitForVolume: tsWaiting else: tsQueued
      ts.pausePending = false
      changed = true
  if changed: saveSession()

proc checkpointShutdown() =
  if not gRuntime.shuttingDown: return
  saveFinalPauses()
  flushSessionSave()

proc bridgeWaitShutdown(timeoutMs: int32): int32 {.cdecl.} =
  if gEventLoopRunning:
    let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
    # Serialize the last accepted actions even if a blocked metadata read
    # keeps the worker pool running until Swift's deadline.
    checkpointShutdown()
    # Coalesce simultaneous stops into a single durable revision. A long
    # cleanup must not keep finished transfers in memory until the timeout.
    var nextCheckpoint = getMonoTime() + initDuration(milliseconds = 100)
    var pollNs = 1_000_000'i64
    while not gShutdownComplete.load(moAcquire):
      let now = getMonoTime()
      if now >= deadline:
        checkpointShutdown()
        return 1
      if now >= nextCheckpoint:
        if gEventQueue.count.load(moAcquire) > 0 or gPendingSessionSave.count.load(moAcquire) > 0:
          checkpointShutdown()
        nextCheckpoint = getMonoTime() + initDuration(milliseconds = 100)
        continue
      # A clean stop often finishes in a few milliseconds. Back off to the
      # existing 10 ms cadence for a slow disk or tracker, clipping the last
      # sleep to the caller's remaining budget, including submillisecond waits.
      var delay = Timespec(tv_nsec: min(pollNs, (deadline - now).inNanoseconds).clong)
      var remaining: Timespec
      discard posix.nanosleep(delay, remaining)
      pollNs = min(10_000_000'i64, pollNs * 2)
    joinThread(gEventLoopThread)
    gEventLoopRunning = false
  saveFinalPauses()
  if gRuntime.shuttingDown:
    gRuntime.connectionRequests.clear()
    gRuntime.pendingNetwork = ""
    gRuntime.pendingActivation = nil
    gRuntime.networkChanging = false
  flushSessionSave()
  if gRuntime.shuttingDown: armPendingBackup()
  flushLogBuffer()
  return 0

var gBridgeTable = GUIBridgeFunctionTable(
  abiVersion: guiBridgeAbiVersion,
  alloc: bridgeAlloc,
  free: bridgeFree,
  dispatch: bridgeDispatch,
  getNotifyFd: bridgeGetNotifyFd,
  waitShutdown: bridgeWaitShutdown
)

proc gui_bridge_get_table(): ptr GUIBridgeFunctionTable {.cdecl, exportc, dynlib.} =
  addr gBridgeTable
