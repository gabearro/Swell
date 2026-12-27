## The bridge sends scalar observations only. Never include a peer ID,
## address, tracker URL or path in the transfer's seeding summary.
import std/[importutils, json, strutils, tables]
import cps/concurrency/channels
import cps/bittorrent/[client, metainfo, peer]
import ../../examples/gui/torrent/seed_insights

block snapshots:
  let info = TorrentInfo(name: "private-name", totalLength: 4, pieceLength: 4,
    pieces: repeat('x', 20), files: @[FileEntry(path: "private-name", length: 4)])
  let tc = newTorrentClient(TorrentMetainfo(info: info, announce: "https://private.invalid/key"))
  doAssert tc.captureSeedInsights().encodeSeedInsights() == ""
  tc.state = csDownloading
  let summary = tc.captureSeedInsights()
  doAssert summary.sampled and summary.knownPeers == 0 and summary.observedCopies == 0
  doAssert summary.active == 0 and summary.usefulPeers == 0 and summary.readyPeers == 0
  let encoded = summary.encodeSeedInsights()
  let node = parseJson(encoded)
  doAssert node["sampled"].getBool and node["slotLimit"].getInt > 0
  doAssert node["observedCopies"].getInt == 0 and node["connected"].getInt == 0
  doAssert not node["usableWebSeed"].getBool
  doAssert node["uploadLimit"].getFloat == 0 and "private" notin encoded
  for _, value in node: doAssert value.kind in {JInt, JFloat, JBool}
  when declared(SeedStats):
    doAssert summary.detailed
    let mirror = newTorrentClient(TorrentMetainfo(info: info,
      urlList: @["https://private.invalid/mirror?token=redacted"]))
    mirror.state = csDownloading
    let web = mirror.captureSeedInsights().encodeSeedInsights()
    doAssert parseJson(web)["usableWebSeed"].getBool and "private" notin web and "token" notin web
  else:
    doAssert not summary.detailed
  var sample = SeedInsights(sampled: true, detailed: true, connected: 5, incoming: 1,
    knownPeers: 4, observedCopies: 1, active: 2, interested: 3, waiting: 1, pending: 2, paced: 1,
    slotLimit: 2, granted: 2, recent: 2, scarce: 1, contribution: 60, uploadLimit: 100.5)
  let visible = parseJson(sample.encodeSeedInsights())
  doAssert visible["active"].getInt == 2 and visible["scarce"].getInt == 1
  doAssert visible["interested"].getInt == 3 and visible["waiting"].getInt == 1
  doAssert visible["uploadLimit"].getFloat == 100.5
  doAssert visible["observedCopies"].getInt == 1 and visible["contribution"].getInt == 60
  tc.state = csStopped
  doAssert tc.captureSeedInsights().encodeSeedInsights() == ""
  echo "PASS: seeding snapshots distinguish missing and measured counts and expose scalar data only"

block inheritedInventory:
  privateAccess(TorrentClient)
  let tc = newTorrentClient(TorrentMetainfo(info: TorrentInfo(name: "demo",
    pieceLength: 4, totalLength: 4, pieces: repeat('x', 20))))
  tc.state = csDownloading
  let p = newPeerConn("127.0.0.1", 6881, tc.metainfo.info.infoHash, tc.peerId, tc.peerEvents)
  p.state = psActive
  p.remotePeerId[0] = 9
  p.peerBitfield = @[0x80'u8]
  p.pieceInventory = (1, 1)
  p.availabilityKnown = true
  tc.peers[p.cachedAddr] = p
  tc.peerKeysCached.add(p.cachedAddr)
  let current = tc.captureSeedInsights()
  doAssert current.observedCopies == 1 and "127.0.0.1" notin current.encodeSeedInsights()
  p.reconnectedAt = 1
  when declared(SeedStats): p.availabilityInherited = true
  doAssert tc.captureSeedInsights().observedCopies == 0
  when declared(SeedStats):
    p.availabilityInherited = false
    doAssert tc.captureSeedInsights().observedCopies == 1
  else:
    doAssert tc.captureSeedInsights().knownPeers == 0
    p.reconnectedAt = 0
  p.commands.close()
  doAssert tc.captureSeedInsights().observedCopies == 0
  echo "PASS: copy counts ignore inherited inventories and closed writers across supported engines"
