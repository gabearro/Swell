## Disk-only checks. No sockets, app session, user defaults or payload files.
import std/[os, strutils, tempfiles, uri]
import cps/bittorrent/[metainfo, metadata, sha1, utils]
import ../../examples/gui/torrent/magnet_cache
import ./v2_fixture

const
  Source = "https://downloads.example.org/file.torrent?token=source-secret"
  Direct = "https://direct.example.org/announce"
  Mirror = "https://direct.example.org/file"
  Primary = "https://tracker.example.org/announce"
  Backup = "udp://backup.example.org:6969/announce"
  Seed = "https://mirror.example.org/file"

proc magnet(topic: string, source = Source): MagnetLink =
  var address = "magnet:?xt=" & topic & "&tr=" & encodeUrl(Direct) &
    "&ws=" & encodeUrl(Mirror) & "&so=0&x.pe=peer.example.org:6881"
  if source.len > 0: address.add("&xs=" & encodeUrl(source))
  parseMagnet(address)

proc publicHints(): MagnetSourceHints =
  MagnetSourceHints(sourceKey: bytesToHex(sha256(Source)),
    trackerTiers: @[@[Primary, Backup]], webSeeds: @[Seed])

proc checkDirect(meta: ref TorrentMetainfo) =
  doAssert meta != nil and meta.trackersFromMagnet
  doAssert meta.announce == Direct and meta.announceList == @[@[Direct]]
  doAssert meta.urlList == @[Mirror]
  doAssert meta.magnetHints.trackerTiers.len == 0 and meta.magnetHints.webSeeds.len == 0

proc checkMerged(meta: ref TorrentMetainfo) =
  doAssert meta != nil and meta.trackersFromMagnet
  doAssert meta.announce == Direct and meta.announceList == @[@[Direct], @[Primary, Backup]]
  doAssert meta.urlList == @[Mirror, Seed]
  doAssert meta.magnetHints == publicHints()

proc checkSources() =
  let root = createTempDir("swell-magnet-cache-", "")
  defer: removeDir(root)
  let raw = "d6:lengthi1e4:name1:x12:piece lengthi1e6:pieces20:" & newString(20) & "e"
  let key = sha1Hex(raw)
  let topic = "urn:btih:" & key
  let link = magnet(topic)
  let info = root / "Metadata" / (key & ".info")
  let sources = info.changeFileExt("sources")

  # A BEP 9 entry that predates exact sources still gets the new link's ws.
  doAssert cacheMagnetInfo(root, key, raw)
  doAssert readFile(info) == raw and not fileExists(sources)
  checkDirect(loadMagnetInfo(root, link))
  var supplied = publicHints()
  supplied.trackerTiers.add(@[Primary & "?passkey=tracker-secret"])
  supplied.webSeeds.add("https://name:password@mirror.example.org/file")
  supplied.webSeeds.add(Seed & "?token=seed-secret")
  doAssert cacheMagnetInfo(root, key.toUpperAscii, raw, "", supplied)
  doAssert readFile(info) == raw
  doAssert getFilePermissions(sources) == {fpUserRead, fpUserWrite}
  let data = readFile(sources)
  for privateField in [Source, "downloads.example.org", "secret", "password", Direct,
                       Mirror, "peer.example.org"]:
    doAssert privateField notin data
  checkMerged(loadMagnetInfo(root, link))
  checkDirect(loadMagnetInfo(root, magnet(topic, "")))
  checkDirect(loadMagnetInfo(root, magnet(topic, Source & "2")))
  doAssert not cacheMagnetInfo(root, key, raw & "changed", "", publicHints())
  doAssert readFile(sources) == data
  echo "PASS: exact source, public tracker tiers and web seeds survive a cache restart"

  # Changing the source or topic must never let a file inherit unrelated hints.
  let other = raw.replace("4:name1:x", "4:name1:y")
  let otherKey = sha1Hex(other)
  doAssert cacheMagnetInfo(root, otherKey, other)
  writeFile(root / "Metadata" / (otherKey & ".sources"), data)
  checkDirect(loadMagnetInfo(root, magnet("urn:btih:" & otherKey)))
  for broken in ["", "broken", data[0..^2], repeat("x", 160 * 1024 + 1)]:
    writeFile(sources, broken)
    checkDirect(loadMagnetInfo(root, link))
  writeFile(sources, data)
  writeFile(info, other)
  doAssert loadMagnetInfo(root, link) == nil
  doAssert cacheMagnetInfo(root, key, raw, "")
  doAssert not fileExists(sources)
  doAssert cacheMagnetInfo(root, key, raw, "", publicHints())
  removeMagnetInfo(root, key.toUpperAscii)
  doAssert not fileExists(info) and not fileExists(sources)
  echo "PASS: corrupt hints leave verified metadata usable, removal clears both files"

  for privateTorrent in [false, true]:
    let meta = v2Fixture(hybrid = true, isPrivate = privateTorrent)
    let v2 = bytesToHex(meta.info.infoHashV2)
    let hybridLink = magnet("urn:btmh:1220" & v2)
    let extra = root / "Metadata" / (v2 & ".sources")
    doAssert cacheMagnetInfo(root, v2, meta.rawInfoDict, meta.rawPieceLayers, publicHints())
    doAssert fileExists(extra) == not privateTorrent
    let restored = loadMagnetInfo(root, hybridLink)
    doAssert restored != nil and restored.info.infoHash == hybridLink.infoHash
    doAssert restored.rawPieceLayers == meta.rawPieceLayers
    if privateTorrent:
      doAssert restored.announceList == @[@[Direct]] and restored.urlList.len == 0
    else:
      checkMerged(restored)
  echo "PASS: v2 routing and authenticated layers survive, private magnets ignore extra sources"

checkSources()
