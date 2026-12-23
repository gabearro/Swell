## Disk-only checks. Every file and directory belongs to a temporary fixture.
import std/[os, strutils, tempfiles]
import cps/bittorrent/[sha1, metainfo, metadata, utils]
import ./v2_fixture
import ../../examples/gui/torrent/[atomic_save, magnet_cache]

proc checkOnlyEntry(path: string) =
  var entries = 0
  for _, entry in walkDir(path.parentDir):
    doAssert entry == path, "Unexpected file after save: " & entry
    inc entries
  doAssert entries == 1

proc testSave() =
  let root = createTempDir("cps-atomic-save-", "")
  defer: removeDir(root)
  let path = root / "Library" / "session.json"
  savePrivateFile(path, "old")
  let reader = open(path, fmRead)
  defer: reader.close()
  let payload = repeat("new\0", 256 * 1024)
  savePrivateFile(path, payload)
  # A reader that opened the prior version still sees its complete contents.
  doAssert reader.readAll() == "old"
  doAssert readFile(path) == payload
  doAssert getFilePermissions(path) == {fpUserRead, fpUserWrite}
  savePrivateFile(path, "")
  doAssert getFileSize(path) == 0
  checkOnlyEntry(path)

  let raw = "d6:lengthi1e4:name1:x12:piece lengthi1e6:pieces20:" & newString(20) & "e"
  let key = sha1Hex(raw)
  let cache = root / "Metadata" / (key.toLowerAscii & ".info")
  doAssert cacheMagnetInfo(root, key, raw)
  doAssert getFilePermissions(cache) == {fpUserRead, fpUserWrite}
  doAssert not cacheMagnetInfo(root, key, raw & "changed")
  doAssert readFile(cache) == raw
  let restored = loadMagnetInfo(root, sha1(raw), @[])
  doAssert restored != nil and restored.rawInfoDict == raw and restored.info.name == "x"
  when compiles(restored.trackersFromMagnet):
    let url = "https://tracker.invalid/announce"
    let linked = loadMagnetInfo(root, sha1(raw), @[url])
    doAssert linked != nil and linked.trackersFromMagnet and linked.announce == url
    doAssert linked.announceList == @[@[url]]
  checkOnlyEntry(cache)

  # Force a rename failure after all file data has been written and synced.
  removeFile(cache)
  createDir(cache)
  let marker = cache / "keep"
  writeFile(marker, "untouched")
  doAssert not cacheMagnetInfo(root, key, raw)
  doAssert readFile(marker) == "untouched"
  checkOnlyEntry(cache)

testSave()
echo "PASS: private atomic replacement, cache contents and failed rename cleanup"

when declared(MagnetLink):
  proc testV2Cache() =
    let root = createTempDir("cps-atomic-v2-", "")
    defer: removeDir(root)
    for hybrid in [false, true]:
      let meta = v2Fixture(hybrid)
      let hash = bytesToHex(meta.info.infoHashV2)
      let topic = "xt=urn:btmh:1220" & hash
      let v2 = parseMagnet("magnet:?" & topic & "&tr=https%3A%2F%2Ftracker.invalid")
      let raw = meta.rawInfoDict
      let layers = meta.rawPieceLayers
      doAssert v2.magnetCacheKey == hash and hash.len == 64
      doAssert not cacheMagnetInfo(root, v2.magnetCacheKey, raw, "")
      doAssert cacheMagnetInfo(root, v2.magnetCacheKey, raw, layers)
      let restored = loadMagnetInfo(root, v2)
      doAssert restored != nil and restored.info.layersComplete and restored.info.hasV1 == hybrid
      doAssert restored.rawInfoDict == raw and restored.rawPieceLayers == layers
      doAssert restored.announce == "https://tracker.invalid"
      when compiles(restored.trackersFromMagnet):
        doAssert restored.trackersFromMagnet
      doAssert restored.info.magnetCacheKey == hash and restored.info.infoHash == v2.infoHash
      doAssert restored.info.pieceCheck(1).checkPiece("z")
      let file = root / "Metadata" / (hash & ".info")
      let original = readFile(file)
      var damaged = layers
      damaged[^2] = char(ord(damaged[^2]) xor 1)
      doAssert not cacheMagnetInfo(root, hash, raw, damaged)
      doAssert readFile(file) == original
      writeFile(file, original.replace(layers, damaged))
      doAssert loadMagnetInfo(root, v2) == nil
      removeMagnetInfo(root, hash)
      doAssert not fileExists(file)
      if hybrid:
        let btih = "magnet:?xt=urn:btih:" & meta.info.infoHashHex
        let dual = parseMagnet(btih & "&" & topic)
        doAssert dual.magnetCacheKey == meta.info.infoHashHex
        doAssert not cacheMagnetInfo(root, dual.magnetCacheKey, raw, "")
        doAssert cacheMagnetInfo(root, dual.magnetCacheKey, raw, layers)
        doAssert loadMagnetInfo(root, dual).info.infoHash == dual.infoHash
        doAssert loadMagnetInfo(root, parseMagnet(btih)).rawPieceLayers == layers
        var different = dual
        different.infoHashV2[^1] = different.infoHashV2[^1] xor 1
        doAssert loadMagnetInfo(root, different) == nil
        doAssert not cacheMagnetInfo(root, repeat("ab", 20), raw, layers)
  testV2Cache()
  echo "PASS: complete v2 and hybrid magnet entries authenticate layers and exact topics"
