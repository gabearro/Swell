## Two authentic pieces, one short tail, and no trackers or discovery.
import std/strutils
import cps/bittorrent/[metainfo, sha1]

when declared(alternateInfoHash):
  proc v2Fixture*(hybrid: bool, isPrivate = true): TorrentMetainfo =
    let first = repeat('a', MerkleBlockSize)
    let last = "z"
    let layer = sha256(first).hashBytes & sha256(last).hashBytes
    let root = sha256(layer).hashBytes
    var raw = "d9:file treed1:xd0:d6:lengthi16385e11:pieces root32:" & root & "eee"
    if hybrid: raw.add "6:lengthi16385e"
    raw.add "12:meta versioni2e4:name1:x12:piece lengthi16384e"
    if hybrid:
      raw.add "6:pieces40:"
      for data in [first, last]:
        for b in sha1(data): raw.add(char(b))
    if isPrivate: raw.add "7:privatei1e"
    raw.add "e"
    parseTorrent("d4:info" & raw & "12:piece layersd32:" & root & "64:" & layer & "ee")
