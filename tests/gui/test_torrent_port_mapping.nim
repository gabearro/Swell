## Shared listener mapping status and lifecycle, with no system gateway lookup.
import std/[importutils, strutils, times]
import cps/io/nat
import ../../examples/gui/torrent/port_mapping

var updates: seq[MappingStatus]

proc capture(status: MappingStatus) =
  updates.add(status)

proc lease(proto: MappingProto, local, external: uint16): NatMapping =
  NatMapping(proto: proto, internalPort: local, externalPort: external,
             natProto: npNatPmp, createdAt: epochTime(), lifetime: 3600)

block snapshots:
  let disabled: PortMappingSession = nil
  doAssert disabled.snapshot() == MappingStatus(protocol: "Disabled")
  disabled.refresh()
  let mgr = NatManager(gatewayIp: "192.168.1.1", localIp: "192.168.1.7")
  let session = newPortMappingSession(mgr, 6881, 6882, true, capture)
  session.refresh()
  session.refresh()
  doAssert updates == @[MappingStatus(protocol: "Discovering...", gateway: mgr.gatewayIp,
                                     localIp: mgr.localIp)]
  mgr.protocol = npNatPmp
  mgr.externalIp = "203.0.113.5"
  let tcp = lease(mpTcp, 6881, 49000)
  mgr.mappings = @[lease(mpUdp, 6881, 49000), lease(mpTcp, 6882, 49000), tcp]
  let partial = session.snapshot()
  doAssert partial.protocol == "NAT-PMP" and partial.externalIp == mgr.externalIp
  doAssert partial.active == 1 and not partial.forwarded
  doAssert partial.tcp == "6881 → 49000" and partial.udp == "Pending"
  let udp = lease(mpUdp, 6882, 49001)
  mgr.mappings.add(udp)
  session.refresh()
  doAssert updates.len == 2 and updates[^1].forwarded and updates[^1].active == 2
  doAssert updates[^1].udp == "6882 → 49001" and "different" in updates[^1].detail
  udp.createdAt -= 3601
  session.refresh()
  session.refresh()
  doAssert updates.len == 3 and not updates[^1].forwarded and updates[^1].active == 1
  doAssert updates[^1].udp == "Expired" and "UDP" in updates[^1].detail
  mgr.mappings.add(lease(mpUdp, 6882, 49000))
  session.refresh()
  doAssert updates.len == 4 and updates[^1].forwarded and updates[^1].detail.len == 0
  doAssert updates[1].udp == "6882 → 49001" # Prior mailbox snapshots are immutable.

  let tcpOnly = newPortMappingSession(mgr, 6881, 6882, false)
  tcp.lifetime = 0
  doAssert not tcpOnly.snapshot().forwarded
  tcp.natProto = npUpnpIgd # A zero-duration IGD grant is permanent.
  mgr.protocol = npUpnpIgd
  let single = tcpOnly.snapshot()
  doAssert single.protocol == "UPnP IGD" and single.forwarded and single.active == 1
  doAssert single.udp == "Disabled" and single.detail.len == 0
  let udpOnly = newPortMappingSession(mgr, 0, 6882, true).snapshot()
  doAssert udpOnly.tcp == "Disabled" and udpOnly.udp == "6882 → 49000"
  doAssert udpOnly.active == 1 and udpOnly.forwarded and udpOnly.detail.len == 0
  let missing = newPortMappingSession(mgr, 0, 6882, true, tcpEnabled = true).snapshot()
  doAssert missing.tcp == "No listener" and "TCP" in missing.detail
  doAssert missing.active == 1 and not missing.forwarded
  let noUdp = newPortMappingSession(mgr, 6881, 0, true).snapshot()
  doAssert noUdp.udp == "No listener" and "UDP" in noUdp.detail
  doAssert noUdp.active == 1 and not noUdp.forwarded
  echo "PASS: shared listener status, distinct ports, lease expiry and single transports"

block upstream:
  let mgr = NatManager(protocol: npNatPmp, doubleNat: true, externalIp: "10.0.0.3",
    mappings: @[lease(mpTcp, 6881, 49000), lease(mpUdp, 6882, 49000)])
  let session = newPortMappingSession(mgr, 6881, 6882, true)
  let inner = session.snapshot()
  doAssert inner.doubleNat and not inner.forwarded and inner.active == 2
  doAssert "upstream" in inner.detail
  let udp = lease(mpUdp, 49000, 51001)
  let outer = NatManager(protocol: npPcp, gatewayIp: "10.0.0.1", externalIp: "203.0.113.5",
    mappings: @[lease(mpTcp, 49000, 51000), lease(mpUdp, 6882, 51000)])
  mgr.outerMgr = outer
  let partial = session.snapshot()
  doAssert partial.outerProtocol == "PCP" and partial.outerGateway == outer.gatewayIp
  doAssert partial.active == 2 and not partial.forwarded
  doAssert partial.tcp == "6881 → 49000 → 51000" and partial.udp == "6882 → 49000"
  outer.mappings.add(udp)
  let complete = session.snapshot()
  doAssert complete.forwarded and complete.active == 2
  doAssert complete.udp == "6882 → 49000 → 51001" and "different" in complete.detail
  let udpOnly = newPortMappingSession(mgr, 0, 6882, true)
  doAssert udpOnly.snapshot().forwarded and udpOnly.snapshot().detail.len == 0
  doAssert udpOnly.snapshot().udp == complete.udp and udpOnly.snapshot().active == 1
  mgr.mappings[1].externalPort = 49001
  udp.internalPort = 49001
  udp.externalPort = 51000
  doAssert session.snapshot().forwarded and session.snapshot().detail.len == 0
  outer.externalIp = "100.64.1.9"
  doAssert not session.snapshot().forwarded
  outer.externalIp = "203.0.113.5"
  udp.createdAt -= 3601
  doAssert not session.snapshot().forwarded and session.snapshot().active == 2
  doAssert not udpOnly.snapshot().forwarded and "upstream" in udpOnly.snapshot().detail
  echo "PASS: double NAT requires both live upstream grants and compares WAN ports"

# Only run discovery on runtimes that let us redirect every probe to the fixture.
privateAccess(NatManager)
when compiles(NatManager(gatewayPort: 1, ssdpPort: 1)):
  import cps/[runtime, eventloop]
  import cps/io/[udp, timeouts]
  import cps/bittorrent/utils

  proc receive(server: UdpSocket): Datagram =
    result = runCps(withTimeout(server.recvFrom(512), 1000))
    doAssert result.address == "127.0.0.1"

  proc reply(server: UdpSocket, packet: Datagram, data: string) =
    doAssert server.trySendToAddr(data, "127.0.0.1", packet.port)

  proc mappingReply(server: UdpSocket, packet: Datagram, port: uint16, code = 0) =
    var data = "\0" & char(ord(packet.data[1]) + 128) & "\0" & char(code) & "\0\0\0\1"
    data.writeUint16BE(packet.data.readUint16BE(4))
    data.writeUint16BE(port)
    data.writeUint32BE(if port == 0: 0'u32 else: 3600'u32)
    server.reply(packet, data)

  proc finish(future: CpsVoidFuture) =
    let bounded = withTimeout(future, 1000)
    runCps(bounded)
    bounded.read()

  block readOnlyProbe:
    let server = newUdpSocket()
    server.bindAddr("127.0.0.1", 0)
    let mgr = newNatManager("127.0.0.1")
    mgr.gatewayPort = server.localPort()
    mgr.ssdpPort = server.localPort()
    let check = checkRouter(mgr)
    let probe = server.receive()
    doAssert probe.data.len == 24 and probe.data.startsWith("\2\0")
    server.reply(probe, "\2\x80" & repeat('\0', 22))
    let report = runCps(withTimeout(check, 1_000))
    doAssert "PCP responded on 127.0.0.1" in report and "No ports were opened" in report
    doAssert mgr.mappings.len == 0 and mgr.isShuttingDown and mgr.sock == nil
    let extra = server.recvFrom(512)
    doAssert not extra.finished
    extra.cancel()
    server.close()
    discard getEventLoop().poll()
    doAssert not getEventLoop().hasWork()
    echo "PASS: router check emits only an ANNOUNCE and closes its socket"

  type Scenario = enum grantBoth, tcpAlone, denyUdp, stopPending, stopRetry

  proc checkSession(scenario: Scenario) =
    updates.setLen(0)
    let server = newUdpSocket()
    server.bindAddr("127.0.0.1", 0)
    let mgr = newNatManager("127.0.0.1")
    mgr.gatewayPort = server.localPort()
    mgr.ssdpPort = server.localPort()
    if scenario == stopRetry:
      mgr.localIp = "" # No route. Discovery fails before sending any packets.
    let session = newPortMappingSession(mgr, 6881, 6882, scenario != tcpAlone, capture)
    let started = session.start()
    doAssert session.start() == started
    if scenario == stopRetry:
      discard getEventLoop().poll()
      doAssert not started.finished and updates[^1].protocol == "Not available"
      doAssert "Retrying" in updates[^1].detail and not updates[^1].forwarded
    else:
      # Decline PCP ANNOUNCE, then respond to NAT-PMP address discovery.
      let probe = server.receive()
      doAssert probe.data.len == 24 and probe.data.startsWith("\2\0")
      server.reply(probe, "\0\x80\0\1\0\0\0\1")
      let address = server.receive()
      doAssert address.data == "\0\0"
      server.reply(address, "\0\x80\0\0\0\0\0\1\xcb\0\x71\5")
      let tcp = server.receive()
      doAssert tcp.data.len == 12 and tcp.data.startsWith("\0\2")
      doAssert tcp.data.readUint16BE(4) == 6881 and tcp.data.readUint16BE(6) == 6881
      doAssert tcp.data.readUint32BE(8) > 0
      server.mappingReply(tcp, 49000)
    if scenario == tcpAlone:
      finish(started)
      doAssert updates[^1].udp == "Disabled" and updates[^1].tcp == "6881 → 49000"
      doAssert updates[^1].active == 1 and updates[^1].forwarded
    elif scenario in {grantBoth, denyUdp, stopPending}:
      let udp = server.receive()
      doAssert udp.data.len == 12 and udp.data.startsWith("\0\1")
      doAssert udp.data.readUint16BE(4) == 6882 and udp.data.readUint16BE(6) == 49000
      doAssert udp.data.readUint32BE(8) > 0
      let partial = updates[^1]
      doAssert partial.protocol == "NAT-PMP" and partial.externalIp == "203.0.113.5"
      doAssert partial.tcp == "6881 → 49000" and partial.udp == "Pending"
      doAssert partial.active == 1 and not partial.forwarded
      case scenario
      of grantBoth:
        server.mappingReply(udp, 49000)
        finish(started)
        doAssert updates[^1].forwarded and updates[^1].active == 2
        doAssert updates[^1].udp == "6882 → 49000"
      of denyUdp:
        server.mappingReply(udp, 0, code = 2)
        finish(started)
        doAssert updates[^1].udp == "Failed" and "UDP:" in updates[^1].detail
        doAssert updates[^1].active == 1 and not updates[^1].forwarded
      else:
        doAssert not started.finished # Leave the UDP request unanswered.

    let count = updates.len
    let stopped = session.stop()
    var expected = case scenario
      of grantBoth: {1'u8, 2'u8}
      of tcpAlone, denyUdp, stopPending: {2'u8}
      of stopRetry: {}
    while expected.len > 0:
      let deletion = server.receive()
      doAssert deletion.data.len == 12 and deletion.data[0] == '\0'
      let op = deletion.data[1].byte
      doAssert op in expected
      doAssert deletion.data.readUint16BE(4) == (if op == 2: 6881 else: 6882)
      doAssert deletion.data.readUint16BE(6) == 0 and deletion.data.readUint32BE(8) == 0
      server.mappingReply(deletion, 0)
      expected.excl(op)
    finish(stopped)
    doAssert started.finished and mgr.mappings.len == 0
    doAssert session.snapshot() == MappingStatus(protocol: "Disabled")
    session.refresh()
    finish(session.stop())
    doAssert updates.len == count
    server.close()
    discard getEventLoop().poll()
    doAssert not getEventLoop().hasWork()

  for scenario in Scenario:
    checkSession(scenario)
  echo "PASS: loopback discovery, remapping, refusal, cancellation and lease cleanup"

  # The same control owns all successive sessions for one listener pair.
  # Only an enabled session is allowed to create a gateway manager.
  privateAccess(PortMappingControl)
  privateAccess(PortMappingSession)
  var attached: NatManager
  var boundGatewayPort, sessions: int

  proc attach(manager: NatManager) =
    doAssert manager != nil # nil lets individual torrents open their own ports
    attached = manager

  proc loopbackManager(): NatManager =
    inc sessions
    result = newNatManager("127.0.0.1")
    result.gatewayPort = boundGatewayPort
    result.ssdpPort = boundGatewayPort

  proc controller(server: UdpSocket, enabled = false): PortMappingControl =
    sessions = 0
    updates.setLen(0)
    boundGatewayPort = server.localPort()
    newPortMappingControl(6881, 6882, true, enabled, capture, attach, loopbackManager)

  proc firstRequest(server: UdpSocket, local = 6881'u16, tcp = true): Datagram =
    let probe = server.receive()
    doAssert probe.data.len == 24 and probe.data.startsWith("\2\0")
    server.reply(probe, "\0\x80\0\1\0\0\0\1")
    let address = server.receive()
    doAssert address.data == "\0\0"
    server.reply(address, "\0\x80\0\0\0\0\0\1\xcb\0\x71\5")
    result = server.receive()
    doAssert result.data.startsWith(if tcp: "\0\2" else: "\0\1")
    doAssert result.data.readUint16BE(4) == local and result.data.readUint16BE(6) == local
    doAssert result.data.readUint32BE(8) == 7200

  proc grant(server: UdpSocket, control: PortMappingControl, port: uint16) =
    server.mappingReply(server.firstRequest(), port)
    let udp = server.receive()
    doAssert udp.data.startsWith("\0\1") and udp.data.readUint16BE(4) == 6882
    doAssert udp.data.readUint16BE(6) == port and udp.data.readUint32BE(8) == 7200
    server.mappingReply(udp, port)
    finish(control.session.discovery)
    doAssert updates[^1].forwarded and updates[^1].active == 2

  proc receiveDelete(server: UdpSocket, expected: var set[byte]): Datagram =
    result = server.receive()
    doAssert result.data.len == 12 and result.data[0] == '\0'
    let op = result.data[1].byte
    doAssert op in expected
    expected.excl(op)
    doAssert result.data.readUint16BE(4) == (if op == 2: 6881 else: 6882)
    doAssert result.data.readUint16BE(6) == 0 and result.data.readUint32BE(8) == 0

  proc noMoreRequests(server: UdpSocket) =
    let extra = server.recvFrom(512)
    doAssert not extra.finished
    extra.cancel()
    server.close()
    discard getEventLoop().poll()
    doAssert not getEventLoop().hasWork()

  block unboundListeners:
    let server = newUdpSocket()
    server.bindAddr("127.0.0.1", 0)
    boundGatewayPort = server.localPort()
    sessions = 0
    updates.setLen(0)
    let inactive = MappingStatus(protocol: "Disabled", tcp: "Disabled", udp: "Disabled")
    let idle = newPortMappingSession(nil, 0, 0, false, capture)
    let started = idle.start()
    doAssert started.finished and idle.start() == started and updates == @[inactive]
    finish(idle.stop())
    let control = newPortMappingControl(0, 0, false, true, capture, attach, loopbackManager)
    doAssert sessions == 0 and attached.protocol == npNone and updates[^1] == inactive
    control.setEnabled(false)
    doAssert updates[^1] == MappingStatus(protocol: "Disabled")
    control.setEnabled(true)
    doAssert updates[^1] == inactive
    control.updateListeners(0, 0, true, true)
    doAssert updates[^1].protocol == "Not available" and updates[^1].tcp == "Disabled"
    doAssert updates[^1].detail == "UDP listener unavailable."
    control.updateListeners(0, 0, true, true, tcpEnabled = true)
    doAssert updates[^1].detail == "TCP listener unavailable. UDP listener unavailable."
    doAssert sessions == 0 and control.session == nil

    # A successful UDP bind must recover without another Auto-NAT toggle.
    control.updateListeners(0, 6882, true, true)
    let udp = server.firstRequest(6882, tcp = false)
    doAssert sessions == 1 and updates[^1].tcp == "Disabled" and updates[^1].udp == "Pending"
    server.mappingReply(udp, 0, code = 2)
    finish(control.session.discovery)
    doAssert updates[^1].udp == "Failed" and "UDP:" in updates[^1].detail
    doAssert "TCP" notin updates[^1].detail and not updates[^1].forwarded
    control.updateListeners(0, 0, false, true)
    finish(control.stopping)
    doAssert updates[^1] == inactive and sessions == 1
    finish(control.stop())
    server.noMoreRequests()
    echo "PASS: no gateway discovery without listeners, bind recovery and UDP-only refusal"

  block udpOnlyReplacement:
    let server = newUdpSocket()
    server.bindAddr("127.0.0.1", 0)
    let control = server.controller(true)
    server.grant(control, 49000)
    let old = attached
    control.updateListeners(0, 6882, true, true)
    var pending = {1'u8, 2'u8}
    while pending.len > 0:
      server.mappingReply(server.receiveDelete(pending), 0)
      doAssert sessions == 1
    finish(control.stopping)
    doAssert old.mappings.len == 0 and sessions == 2
    server.mappingReply(server.firstRequest(6882, tcp = false), 49001)
    finish(control.session.discovery)
    doAssert attached.mappings.len == 1 and attached.mappings[0].proto == mpUdp
    doAssert updates[^1].tcp == "Disabled" and updates[^1].udp == "6882 → 49001"
    doAssert updates[^1].forwarded and updates[^1].active == 1 and updates[^1].detail.len == 0
    control.updateListeners(6881, 6882, true, true, tcpEnabled = false)
    doAssert sessions == 2 and updates[^1].forwarded
    control.updateListeners(0, 0, false, true)
    pending = {1'u8}
    server.mappingReply(server.receiveDelete(pending), 0)
    finish(control.stopping)
    doAssert sessions == 2 and control.session == nil and updates[^1].protocol == "Disabled"
    control.updateListeners(6881, 6882, true, true)
    server.grant(control, 49002)
    doAssert sessions == 3
    let stopping = control.stop()
    pending = {1'u8, 2'u8}
    while pending.len > 0: server.mappingReply(server.receiveDelete(pending), 0)
    finish(stopping)
    server.noMoreRequests()
    echo "PASS: switching to UDP-only retires obsolete mappings and restores both listeners on demand"

  block unrelatedSession:
    let foreign = NatManager(protocol: npNatPmp,
      mappings: @[lease(mpTcp, 6881, 49000)])
    proc existingManager(): NatManager = foreign
    let control = newPortMappingControl(6881, 6882, true, true, capture, attach, existingManager)
    doAssert updates[^1].protocol == "Not available" and attached != foreign
    control.setEnabled(false)
    finish(control.stop())
    doAssert not foreign.isShuttingDown and foreign.mappings.len == 1
    doAssert foreign.mappings[0].isActive
    echo "PASS: an existing mapping cannot be adopted or deleted by a new session"

  block liveToggle:
    let server = newUdpSocket()
    server.bindAddr("127.0.0.1", 0)
    let control = server.controller()
    doAssert sessions == 0 and attached.protocol == npNone
    doAssert updates == @[MappingStatus(protocol: "Disabled")]
    control.setEnabled(false)
    doAssert sessions == 0 and updates.len == 1
    control.setEnabled(true)
    let first = attached
    server.grant(control, 49000)
    doAssert first.mappings.len == 2 and sessions == 1
    control.setEnabled(true) # saving another preference must not restart NAT
    doAssert sessions == 1 and attached == first

    control.setEnabled(false)
    let retiring = control.stopping
    doAssert attached != first and attached.protocol == npNone
    doAssert updates[^1] == MappingStatus(protocol: "Closing...")
    let count = updates.len
    control.refresh()
    control.setEnabled(true)
    control.setEnabled(false)
    control.setEnabled(true)
    doAssert updates.len == count and sessions == 1 and not retiring.finished
    var expected = {1'u8, 2'u8}
    while expected.len > 0:
      let deletion = server.receiveDelete(expected)
      doAssert sessions == 1 and updates.len == count
      server.mappingReply(deletion, 0)
    finish(retiring)
    doAssert sessions == 2 and attached != first and first.isShuttingDown
    doAssert first.mappings.len == 0 and first.sock == nil
    doAssert updates[^1].protocol == "Discovering..."
    server.grant(control, 49001)
    doAssert updates[^1].tcp == "6881 → 49001" and updates[^1].udp == "6882 → 49001"

    # Quit must join an already running disable, suppressing a queued reopen.
    control.setEnabled(false)
    control.setEnabled(true)
    let stopping = control.stop()
    doAssert stopping == control.stop()
    control.setEnabled(true)
    expected = {1'u8, 2'u8}
    while expected.len > 0:
      server.mappingReply(server.receiveDelete(expected), 0)
    finish(stopping)
    doAssert sessions == 2 and attached.protocol == npNone
    server.noMoreRequests()
    echo "PASS: live toggle deletes both grants, reuses bound ports and joins cleanup on quit"

  block replaceListeners:
    let server = newUdpSocket()
    server.bindAddr("127.0.0.1", 0)
    let control = server.controller(true)
    server.grant(control, 49000)
    let first = attached
    control.updateListeners(6881, 6882, true, true)
    doAssert sessions == 1 and first == attached and control.stopping == nil
    control.updateListeners(7001, 7002, true, true)
    let retiring = control.stopping
    doAssert updates[^1].protocol == "Closing..." and attached.protocol == npNone
    # A second listener replacement arrives before either delete completes.
    control.updateListeners(7101, 0, false, true)
    var pending = {1'u8, 2'u8}
    while pending.len > 0:
      server.mappingReply(server.receiveDelete(pending), 0)
      doAssert sessions == 1
    finish(retiring)
    doAssert sessions == 2 and attached != first and first.mappings.len == 0
    server.mappingReply(server.firstRequest(7101), 49001)
    finish(control.session.discovery)
    doAssert updates[^1].tcp == "7101 → 49001" and updates[^1].udp == "Disabled"
    control.updateListeners(7201, 7202, true, false)
    let deletion = server.receive()
    doAssert deletion.data.startsWith("\0\2") and deletion.data.readUint16BE(4) == 7101
    doAssert deletion.data.readUint32BE(8) == 0
    server.mappingReply(deletion, 0)
    finish(control.stopping)
    doAssert sessions == 2 and attached.protocol == npNone
    doAssert updates[^1] == MappingStatus(protocol: "Disabled")
    finish(control.stop())
    server.noMoreRequests()
    echo "PASS: listener replacement keeps matching grants and only remaps the final port after cleanup"

  block disableDuringDiscovery:
    let server = newUdpSocket()
    server.bindAddr("127.0.0.1", 0)
    let control = server.controller(true)
    let old = attached
    let probe = server.receive()
    doAssert probe.data.startsWith("\2\0")
    control.setEnabled(false)
    finish(control.stopping)
    doAssert old.isShuttingDown and old.sock == nil and attached != old
    doAssert updates[^1] == MappingStatus(protocol: "Disabled")
    finish(control.stop())
    server.noMoreRequests()
    echo "PASS: disabling during discovery stops the probe without opening ports"

  when compiles(default(NatManager).shutdownError):
    for keepUdp in [false, true]:
      # A refused delete for the old TCP port must remain visible after
      # switching to UDP-only, even when the new UDP mapping succeeds.
      let server = newUdpSocket()
      server.bindAddr("127.0.0.1", 0)
      let control = server.controller(true)
      server.grant(control, 49000)
      let old = attached
      control.updateListeners(0, 6882, keepUdp, true)
      var pending = {1'u8, 2'u8}
      while pending.len > 0:
        let deletion = server.receiveDelete(pending)
        server.mappingReply(deletion, 0, code = if deletion.data[1].byte == 2: 2 else: 0)
      finish(control.stopping)
      doAssert "TCP" in old.shutdownError
      if keepUdp:
        server.mappingReply(server.firstRequest(6882, tcp = false), 49001)
        finish(control.session.discovery)
        doAssert updates[^1].forwarded and updates[^1].active == 1
      else:
        doAssert sessions == 1 and updates[^1].protocol == "Disabled"
      doAssert updates[^1].detail == old.shutdownError
      let stopping = control.stop()
      if keepUdp:
        pending = {1'u8}
        server.mappingReply(server.receiveDelete(pending), 0)
      finish(stopping)
      server.noMoreRequests()
    echo "PASS: failed TCP cleanup remains visible after disabling one or both transports"

    for reboot in [false, true]:
      let server = newUdpSocket()
      server.bindAddr("127.0.0.1", 0)
      let control = server.controller(true)
      server.grant(control, 49002)
      if reboot:
        attached.checkPmpEpoch(0)
      else:
        for mapping in attached.mappings: mapping.createdAt -= 3601
      control.refresh()
      doAssert updates[^1].active == 0 and not updates[^1].forwarded
      control.setEnabled(false)
      finish(control.stopping)
      doAssert updates[^1].protocol == "Disabled"
      doAssert (updates[^1].detail.len > 0) == reboot
      finish(control.stop())
      server.noMoreRequests()
    echo "PASS: expired grants close quietly and a reboot leaves a visible warning"

    block unconfirmedRequest:
      let server = newUdpSocket()
      server.bindAddr("127.0.0.1", 0)
      let control = server.controller(true)
      discard server.firstRequest()
      control.setEnabled(false)
      finish(control.stopping)
      doAssert updates[^1].protocol == "Disabled" and updates[^1].detail.len > 0
      doAssert updates[^1].active == 0 and not updates[^1].forwarded
      finish(control.stop())
      server.noMoreRequests()

    for refused in [false, true]:
      let server = newUdpSocket()
      server.bindAddr("127.0.0.1", 0)
      let control = server.controller(true)
      let old = attached
      let grant = server.firstRequest()
      control.setEnabled(false)
      server.mappingReply(grant, 49002) # in-flight TCP grant arrives during disable
      var expected = {2'u8}
      let deletion = server.receiveDelete(expected)
      server.mappingReply(deletion, 0, code = if refused: 2 else: 0)
      finish(control.stopping)
      doAssert old.mappings.len == 0 and old.sock == nil
      doAssert updates[^1].protocol == "Disabled"
      doAssert updates[^1].active == 0 and not updates[^1].forwarded
      doAssert (updates[^1].detail.len > 0) == refused
      control.setEnabled(false) # do not blindly retry an old port
      finish(control.stop())
      server.noMoreRequests()
    echo "PASS: late TCP grant is removed and rejected cleanup is visible"

  when compiles(default(NatManager).shutdown(graceful = true)):
    import cps/io/[tcp, streams, buffered]

    const service = "urn:schemas-upnp-org:service:WANIPConnection:1"

    proc receiveUpnpDelete(server: TcpListener, transport: string): AsyncStream =
      result = runCps(withTimeout(server.accept(), 1000)).AsyncStream
      let reader = newBufferedReader(result)
      let headers = runCps(withTimeout(reader.readUntilHeaderEnd(), 1000))
      doAssert "SOAPAction: \"" & service & "#DeletePortMapping\"" in headers
      var length = 0
      for line in headers.splitLines():
        if line.startsWith("Content-Length: "): length = parseInt(line.split(": ")[1])
      doAssert length > 0
      let body = runCps(withTimeout(reader.readExact(length), 1000))
      doAssert "<NewExternalPort>49000</NewExternalPort>" in body
      doAssert "<NewProtocol>" & transport & "</NewProtocol>" in body

    proc slowRouter(quitting: bool, replacing = false) =
      let server = tcpListen("127.0.0.1", 0)
      defer: server.close()
      # Start with two confirmed grants. A GUI disable must give each
      # exchange longer than the 500 ms process-exit deadline.
      let old = NatManager(protocol: npUpnpIgd, localIp: "127.0.0.1",
        upnpHost: "127.0.0.1", upnpPort: server.localPort(), upnpControlUrl: "/control",
        upnpServiceType: service, mappings: @[lease(mpTcp, 6881, 49000), lease(mpUdp, 6882, 49000)])
      for mapping in old.mappings: mapping.natProto = npUpnpIgd
      let control = PortMappingControl(tcpPort: 6881, udpPort: 6882, udpEnabled: true,
        enabled: true, attach: attach, report: capture,
        session: newPortMappingSession(old, 6881, 6882, true, capture))
      attach(old)
      control.refresh()
      doAssert updates[^1].active == 2
      if replacing: control.updateListeners(7101, 0, false, false)
      else: control.setEnabled(false)
      let pending = control.stopping
      doAssert attached != old and updates[^1].protocol == "Closing..."
      for transport in ["TCP", "UDP"]:
        let peer = server.receiveUpnpDelete(transport)
        defer: peer.close()
        if quitting:
          doAssert control.stop() == pending and control.stop() == pending
          runCps(waitAllOrTimeout([pending], 1800))
          doAssert pending.finished and not pending.hasError
          break
        runCps(cpsSleep(700))
        doAssert not pending.finished and updates[^1].protocol == "Closing..."
        let body = "<s:Envelope xmlns:s='http://schemas.xmlsoap.org/soap/envelope/'>" &
          "<s:Body><u:DeletePortMappingResponse xmlns:u='" & service & "'/></s:Body></s:Envelope>"
        finish(peer.write("HTTP/1.1 200 OK\r\nContent-Length: " & $body.len & "\r\n\r\n" & body))
      finish(pending)
      doAssert old.mappings.len == 0
      if not quitting:
        doAssert updates[^1] == MappingStatus(protocol: "Disabled")
        finish(control.stop())

    slowRouter(false)
    slowRouter(false, replacing = true)
    slowRouter(true, replacing = true)
    discard getEventLoop().poll()
    doAssert not getEventLoop().hasWork()
    echo "PASS: live UPnP removal tolerates slow replies and quit shortens an in-flight wait"
