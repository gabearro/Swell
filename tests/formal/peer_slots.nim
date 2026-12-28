## Emit real Swell peer allowances, with no GUI, sockets or user preferences.
import ../../examples/gui/torrent/descriptor_budget
import std/strutils

type Transfer = ref object
  config: tuple[maxPeers: int]
  connectedPeerCount, halfOpenCount: int

proc snapshot(descriptors: int, limits: array[4, int], busy: bool) =
  var budget = PeerBudget[Transfer](descriptorLimit: descriptors)
  var clients: array[4, Transfer]
  for i, limit in limits:
    let client = Transfer(config: (maxPeers: 100))
    clients[i] = client
    if i == 0 and busy:
      # An incumbent can still have open sockets when the user lowers a
      # limit or adds transfers. Include one outstanding dial when possible.
      budget.registerTransfer(client)
      let held = min(9, client.config.maxPeers)
      client.halfOpenCount = min(1, held)
      client.connectedPeerCount = held - client.halfOpenCount
      doAssert budget.setTransferLimit(client, limit)
    else:
      budget.registerTransfer(client, limit)
  var line = $budget.peerSlots()
  for i, client in clients:
    let held = client.connectedPeerCount + client.halfOpenCount
    line.add(" " & $limits[i] & " " & $held & " " & $client.config.maxPeers)
  echo line

for line in stdin.lines:
  let parts = line.splitWhitespace()
  doAssert parts.len == 6 and parts[1] in ["0", "1"]
  var limits: array[4, int]
  for i in 0 ..< limits.len:
    limits[i] = parseInt(parts[i + 2])
  snapshot(parseInt(parts[0]), limits, parts[1] == "1")
