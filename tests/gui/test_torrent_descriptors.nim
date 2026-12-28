## Exercise only the limits inherited by this test process.
import ../../examples/gui/torrent/descriptor_budget
import std/[monotimes, times]

when defined(posix):
  import std/posix

  proc currentLimits(): RLimit =
    doAssert getrlimit(RLIMIT_NOFILE, result) == 0

  proc exercise() =
    var original = currentLimits()
    defer: doAssert setrlimit(RLIMIT_NOFILE, original) == 0
    let maximum: int = original.rlim_max
    let ceiling = if maximum < 0: high(int) else: maximum
    let target = min(ceiling, TorrentDescriptorTarget)
    var narrow = original
    narrow.rlim_cur = min(32, target)
    doAssert setrlimit(RLIMIT_NOFILE, narrow) == 0
    let raised = ensureTorrentDescriptors()
    let after = currentLimits()
    doAssert raised == after.rlim_cur and raised == target
    doAssert after.rlim_max == original.rlim_max
    doAssert ensureTorrentDescriptors() == raised

    # Demonstrate actual descriptor headroom with local pipes and one
    # final open, as needed by a save while connections are active.
    if raised >= 64:
      var pipes: array[20, array[2, cint]]
      var count = 0
      defer:
        for i in 0 ..< count:
          for fd in pipes[i]: discard posix.close(fd)
      while count < pipes.len:
        doAssert posix.pipe(pipes[count]) == 0
        inc count
      let spare = posix.open("/dev/null", O_RDONLY)
      doAssert spare > narrow.rlim_cur
      discard posix.close(spare)

    if ceiling > TorrentDescriptorTarget:
      var higher = original
      higher.rlim_cur = TorrentDescriptorTarget + 1
      if setrlimit(RLIMIT_NOFILE, higher) == 0:
        doAssert ensureTorrentDescriptors() == higher.rlim_cur
        doAssert currentLimits().rlim_max == original.rlim_max
    echo "PASS: process descriptor headroom ", narrow.rlim_cur, " -> ", raised

  exercise()
else:
  doAssert ensureTorrentDescriptors() == 0

type TestTransfer = ref object
  config: tuple[maxPeers: int]
  connectedPeerCount, halfOpenCount: int

proc transfer(requested: int): TestTransfer =
  TestTransfer(config: (maxPeers: requested))

block normalSession:
  var budget = PeerBudget[TestTransfer](descriptorLimit: 4096)
  doAssert budget.pendingPeerLimit == 128
  var clients: seq[TestTransfer]
  for i in 0 ..< 4:
    let active = transfer(400)
    budget.registerTransfer(active)
    clients.add(active)
    doAssert active.config.maxPeers == 400
    active.connectedPeerCount = 350
    active.halfOpenCount = 50
  doAssert budget.peerSlots == 1760
  doAssert budget.sparePeerSlots == 160  # Established and half-open peers both consume room.
  let fifth = transfer(400)
  budget.registerTransfer(fifth)
  doAssert fifth.config.maxPeers == budget.peerSlots - 1600
  for active in clients:
    doAssert active.config.maxPeers in budget.peerSlots div 5 .. budget.peerSlots div 5 + 1
    active.connectedPeerCount = 290
  budget.refreshPeerLimits()
  doAssert fifth.config.maxPeers == budget.peerSlots div 5
  var total = fifth.config.maxPeers
  for active in clients: total += active.config.maxPeers
  doAssert total == budget.peerSlots
  budget.releaseTransfer(fifth)
  for active in clients: doAssert active.config.maxPeers == 400
  budget.setRequestedPeers(32)
  for active in clients: doAssert active.config.maxPeers == 32
  budget.setRequestedPeers(800)
  for active in clients: doAssert active.config.maxPeers == budget.peerSlots div 4
  for i in 0 .. 2:
    budget.releaseTransfer(clients[i])
    budget.releaseTransfer(clients[i]) # A late duplicate stop is harmless.
  doAssert clients[^1].config.maxPeers == 800
  budget.clearTransfers()
  let resumed = transfer(900)
  budget.registerTransfer(resumed)
  doAssert resumed.config.maxPeers == 900
  echo "PASS: active dials stay charged during starts, settings changes and stops"

block explicitLimits:
  var budget = PeerBudget[TestTransfer](descriptorLimit: 256)
  let a = transfer(500)
  let b = transfer(900)
  budget.registerTransfer(a, limit = 2)
  budget.registerTransfer(b)
  doAssert a.config.maxPeers == 2 and b.config.maxPeers == budget.peerSlots - 2
  budget.setRequestedPeers(9)
  doAssert a.config.maxPeers == 2 and b.config.maxPeers == 9
  doAssert budget.setTransferLimit(a, 0) and a.config.maxPeers == 9
  doAssert budget.setTransferLimit(b, 5) and b.config.maxPeers == 5
  doAssert not budget.setTransferLimit(transfer(10), 4)
  b.connectedPeerCount = 5
  doAssert budget.setTransferLimit(b, 2)
  budget.setRequestedPeers(1000)
  doAssert a.config.maxPeers == budget.peerSlots - 5
  b.connectedPeerCount = 1
  budget.refreshPeerLimits()
  doAssert a.config.maxPeers == budget.peerSlots - 2
  echo "PASS: explicit limits survive settings changes and redistribute spare slots"

block reclaimOnlyNecessarySlots:
  var budget = PeerBudget[TestTransfer](descriptorLimit: 256)
  let incumbent = transfer(500)
  let small = transfer(500)
  budget.registerTransfer(incumbent)
  incumbent.connectedPeerCount = incumbent.config.maxPeers
  budget.registerTransfer(small, limit = 2)
  let target = budget.peerSlots - 2
  # A new transfer with a small limit must not temporarily halve the
  # incumbent. Real clients retire peers in response to these decreases.
  doAssert incumbent.config.maxPeers == target and small.config.maxPeers == 0
  let now = getMonoTime()
  incumbent.connectedPeerCount = target + 1
  budget.refreshPeerLimits(now)
  doAssert incumbent.config.maxPeers == target and small.config.maxPeers == 1
  incumbent.connectedPeerCount = target
  budget.refreshPeerLimits(now + initDuration(seconds = 1))
  doAssert incumbent.config.maxPeers == target and small.config.maxPeers == 2
  echo "PASS: unequal limits keep useful incumbents and charge closing peers"

block distributeRemainder:
  var budget = PeerBudget[TestTransfer](descriptorLimit: 4096)
  var clients: seq[TestTransfer]
  for i in 0 ..< 100:
    let c = transfer(50)
    budget.registerTransfer(c)
    clients.add(c)
  doAssert budget.peerSlots == 472
  var assigned = 0
  for c in clients:
    doAssert c.config.maxPeers in 4 .. 5
    assigned += c.config.maxPeers
  doAssert assigned == budget.peerSlots
  # A full peer, including a dial still in flight, gets to keep its
  # fifth slot even if an earlier transfer has spare capacity.
  clients[^1].connectedPeerCount = 4
  clients[^1].halfOpenCount = 1
  budget.setRequestedPeers(50)
  doAssert clients[^1].config.maxPeers == 5
  assigned = 0
  for c in clients: assigned += c.config.maxPeers
  doAssert assigned == budget.peerSlots
  # The final swarm can also use more than one leftover slot when all
  # the others have small explicit limits.
  for i in 0 ..< clients.high:
    doAssert budget.setTransferLimit(clients[i], 1)
  budget.setRequestedPeers(500)
  doAssert clients[^1].config.maxPeers == budget.peerSlots - 99
  echo "PASS: remainder slots stay usable under equal and unequal demand"

block concentratedRemainder:
  # Three swarms want exactly the equal share. The last can use both
  # remainder slots, regardless of its position in the registration order.
  for receiver in 0 .. 3:
    var budget = PeerBudget[TestTransfer](descriptorLimit: 256)
    var clients: array[4, TestTransfer]
    for i in 0 .. 3:
      clients[i] = transfer(20)
      budget.registerTransfer(clients[i], limit = if i == receiver: 0 else: 6)
    doAssert budget.peerSlots == 26
    for i, client in clients:
      doAssert client.config.maxPeers == (if i == receiver: 8 else: 6)
    let active = clients[receiver]
    active.connectedPeerCount = 7
    active.halfOpenCount = 1
    budget.setRequestedPeers(25)
    doAssert active.config.maxPeers == 8
    let next = clients[(receiver + 1) mod clients.len]
    doAssert budget.setTransferLimit(active, 6)
    doAssert budget.setTransferLimit(next, 0)
    doAssert next.config.maxPeers == 6
    let now = getMonoTime()
    active.connectedPeerCount = 6
    budget.refreshPeerLimits(now)
    doAssert next.config.maxPeers == 7 # The dial still holds the last slot.
    active.halfOpenCount = 0
    budget.refreshPeerLimits(now + initDuration(seconds = 1))
    doAssert next.config.maxPeers == 8
  echo "PASS: one swarm can use multiple remainder slots at the equal-share boundary"

block narrowSession:
  var budget = PeerBudget[TestTransfer](descriptorLimit: 256)
  doAssert budget.pendingPeerLimit == 8
  let first = transfer(400)
  budget.registerTransfer(first)
  first.connectedPeerCount = first.config.maxPeers
  let second = transfer(400)
  budget.registerTransfer(second)
  doAssert second.config.maxPeers == 0
  first.connectedPeerCount = 0
  budget.refreshPeerLimits()
  doAssert first.config.maxPeers > 0 and first.config.maxPeers == second.config.maxPeers
  doAssert first.config.maxPeers + second.config.maxPeers <= budget.peerSlots
  let third = transfer(400)
  let fourth = transfer(400)
  budget.registerTransfer(third)
  budget.registerTransfer(fourth)
  var assigned = 0
  for client in [first, second, third, fourth]:
    doAssert client.config.maxPeers in budget.peerSlots div 4 .. budget.peerSlots div 4 + 1
    doAssert client.config.maxPeers > 0
    assigned += client.config.maxPeers
  doAssert assigned == budget.peerSlots
  # With one available slot a second client waits until the first is released.
  budget.clearTransfers()
  budget.descriptorLimit = 32
  let old = transfer(400)
  let replacement = transfer(400)
  budget.registerTransfer(old)
  budget.registerTransfer(replacement)
  doAssert budget.peerSlots == 1
  doAssert old.config.maxPeers == 1 and replacement.config.maxPeers == 0
  budget.releaseTransfer(old)
  doAssert replacement.config.maxPeers == 1
  budget.clearTransfers()
  budget.descriptorLimit = 16
  let blocked = transfer(400)
  budget.registerTransfer(blocked)
  doAssert budget.peerSlots == 0 and blocked.config.maxPeers == 0
  echo "PASS: constrained sessions share admissions and recover when pressure falls"

block rotatingAdmissions:
  var budget = PeerBudget[TestTransfer](descriptorLimit: 32)
  let clients = @[transfer(10), transfer(10), transfer(10)]
  for client in clients: budget.registerTransfer(client)
  doAssert budget.payloadCacheLimit == 0 and budget.peerSlots == 1
  let now = getMonoTime()
  budget.refreshPeerLimits(now)
  doAssert clients[0].config.maxPeers == 1 and clients[1].config.maxPeers == 0
  budget.refreshPeerLimits(now + initDuration(seconds = 11))
  doAssert clients[1].config.maxPeers == 1 and clients[0].config.maxPeers == 0
  clients[1].halfOpenCount = 1
  budget.refreshPeerLimits(now + initDuration(seconds = 22))
  doAssert clients[1].config.maxPeers == 1 and clients[2].config.maxPeers == 0
  clients[1].halfOpenCount = 0
  budget.refreshPeerLimits(now + initDuration(seconds = 23))
  doAssert clients[2].config.maxPeers == 1 and clients[1].config.maxPeers == 0
  budget.clearTransfers()
  budget.descriptorLimit = 4096
  var many: seq[TestTransfer]
  for i in 0 ..< 600:
    let active = transfer(400)
    budget.registerTransfer(active)
    many.add(active)
  var admitted = 0
  for client in many: admitted += client.config.maxPeers
  doAssert admitted == budget.peerSlots and admitted < many.len
  doAssert budget.payloadCacheLimit + 2 * admitted + 2 * budget.pendingPeerLimit < 4096
  budget.refreshPeerLimits(now)
  budget.refreshPeerLimits(now + initDuration(seconds = 10))
  doAssert many[^1].config.maxPeers == 1
  echo "PASS: idle peer slots rotate without reassigning live or connecting sockets"
