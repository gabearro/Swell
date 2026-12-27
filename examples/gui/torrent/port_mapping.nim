## One router session per pair of shared listeners. Snapshot values contain
## no runtime or socket references and can cross the GUI mailbox safely.

import std/[strutils, json]
import cps/[runtime, eventloop, transform]
import cps/io/nat
when not compiles(default(NatManager).discoveryError):
  import std/times

const supportsGracefulShutdown = compiles(default(NatManager).shutdown(graceful = true))

type
  RouterListing* = ref object
    ## Optional result for GUI diagnostics. Discovery alone stays lightweight.
    payload*: string

  MappingStatus* = object
    protocol*, gateway*, localIp*, externalIp*: string
    outerProtocol*, outerGateway*: string
    tcp*, udp*, detail*: string
    ipv6Firewall*, inbound4*, inbound6*: string
    doubleNat*, forwarded*: bool
    active*: int

  Ipv6Listeners* = object
    ## Set only for accepting IPv6 sockets. A uTP socket kept for outbound
    ## traffic and BEP 55 does not authorize an IPv6 pinhole.
    address*: string
    accepting*: bool
    transports*: set[MappingProto]

  MappingUpdate* = proc(status: MappingStatus) {.nimcall.}

  PortMappingSession* = ref object
    manager: NatManager
    tcpPort, udpPort: uint16
    tcpEnabled, udpEnabled, closing: bool
    tcpDone, udpDone: bool
    tcpProblem, udpProblem, discoveryProblem, cleanupProblem: string
    ipv6: Ipv6Listeners
    checkedFirewall: bool
    pinholeProblems: array[MappingProto, string]
    ready: bool
    last: MappingStatus
    report: MappingUpdate
    stopSignal, discovery: CpsVoidFuture

  PortMappingControl* = ref object
    ## Owned by the listener reactor. A retiring session must finish its
    ## deletes before a new one can request those same ports.
    tcpPort, udpPort: uint16
    tcpEnabled, udpEnabled, enabled, closed: bool
    ipv6: Ipv6Listeners
    session: PortMappingSession
    when supportsGracefulShutdown:
      retiring: NatManager
    stopping: CpsVoidFuture
    report: MappingUpdate
    attach: proc(manager: NatManager) {.nimcall.}
    createManager: proc(): NatManager {.nimcall.}

proc protocolLabel(proto: NatProtocol): string =
  case proto
  of npNatPmp: "NAT-PMP"
  of npPcp: "PCP"
  of npUpnpIgd: "UPnP IGD"
  of npNone: "Not available"

when declared(discoverIpv6Firewall):
  proc firewallLabel(status: Ipv6FirewallStatus): string =
    case status
    of ifsUnknown: "Status unknown"
    of ifsUnsupported: "No control service advertised"
    of ifsDisabled: "Firewall off"
    of ifsProhibited: "Pinholes prohibited"
    of ifsEnabled: "Pinholes permitted"

  proc protocolReport(mgr: NatManager): string =
    for via in NatPreference:
      if result.len > 0: result.add(" · ")
      result.add(protocolLabel(via))
      result.add(if via in mgr.available: " responded" else: " unavailable")
    result.add("\nIPv6 firewall · " & firewallLabel(mgr.firewallStatus))
    if mgr.upstreamNotice.len > 0: result.add("\n" & mgr.upstreamNotice)

  proc checkAlternates(mgr: NatManager): CpsFuture[string] {.cps.} =
    # Discovery stops at the first response. The explicit check also tests
    # alternate services, without ever asking for a grant.
    var index = 0
    while index < NatPreference.len and not mgr.isShuttingDown:
      discard await mgr.probeProtocol(NatPreference[index])
      inc index
    if not mgr.isShuttingDown: discard await mgr.discoverIpv6Firewall()
    return mgr.protocolReport()
else:
  proc checkAlternates(mgr: NatManager): CpsFuture[string] = completedFuture("")

proc ownsGrants(mgr: NatManager): bool =
  if mgr == nil: return false
  when compiles(mgr.pinholes):
    if mgr.pinholes.len > 0: return true
  mgr.mappings.len > 0 or mgr.outerMgr != nil

when declared(pcpBuildAnnounceRequest):
  proc checkRouter*(mgr: NatManager, listing: RouterListing = nil): CpsFuture[string] {.cps.} =
    ## Use a dedicated manager. No MAP request or lease renewal is allowed.
    if mgr == nil or mgr.ownsGrants or mgr.protocol != npNone:
      return "Router check requires a fresh session."
    let probe = mgr.discover()
    defer:
      if not probe.finished: probe.cancel()
    var problem = ""
    try:
      await probe
      problem = mgr.discoveryError
    except CatchableError as err:
      problem = err.msg
    let address = if mgr.gatewayIp.len > 0: mgr.gatewayIp else: "this network"
    let detected = mgr.protocol
    var canList = detected != npNone
    var report = ""
    if listing != nil:
      report = await mgr.checkAlternates()
      when declared(discoverIpv6Firewall):
        canList = npUpnpIgd in mgr.available
        report = mgr.protocolReport()
    if listing != nil and canList:
      when declared(listRouterMappings):
        try:
          let snapshot = await mgr.listRouterMappings()
          listing.payload = $(%*{"entries": snapshot.entries, "notice": snapshot.notice, "local": mgr.localIp})
        except CatchableError as err:
          listing.payload = $(%*{"entries": [], "notice": err.msg, "local": mgr.localIp})
      else:
        listing.payload = $(%*{"entries": [], "notice": "Update the CPS runtime to list mappings.", "local": ""})
    await mgr.shutdown()
    if report.len > 0:
      if detected == npNone and problem.len > 0: report.add("\n" & problem)
      return report & "\nNo ports were opened."
    if detected != npNone:
      return protocolLabel(detected) & " responded on " & address & ". No ports were opened."
    if problem.len == 0: problem = "No port mapping service responded"
    return problem.strip(chars = {'.', ' '}) & " on " & address &
      ". Check local network access and router settings."
else:
  proc checkRouter*(mgr: NatManager, listing: RouterListing = nil): CpsFuture[string] =
    # Older discovery sends a zero-lifetime MAP, so it cannot be used for
    # a read-only check.
    completedFuture("Router checks require a newer CPS runtime.")

proc active(mapping: NatMapping): bool =
  when declared(isActive) and compiles(isActive(mapping)):
    mapping.isActive
  else:
    # Compatibility with the pinned runtime.
    mapping != nil and mapping.natProto != npNone and mapping.externalPort > 0 and
      mapping.createdAt > 0 and
      (if mapping.lifetime == 0: mapping.natProto == npUpnpIgd
       else: mapping.createdAt + mapping.lifetime.float > epochTime())

proc findMapping(mgr: NatManager, proto: MappingProto, port: uint16): NatMapping =
  if mgr == nil or port == 0: return
  for mapping in mgr.mappings:
    if mapping != nil and mapping.proto == proto and mapping.internalPort == port:
      if mapping.active: return mapping
      result = mapping # An expired lease can still be renewed.

proc describe(status: var MappingStatus, mgr: NatManager, proto: MappingProto,
              port: uint16, attempted: bool): string =
  if port == 0: return "No listener"
  let mapping = mgr.findMapping(proto, port)
  if mapping == nil:
    if mgr.protocol == npNone: return "Unmapped"
    return if attempted: "Failed" else: "Pending"
  if not mapping.active: return "Expired"
  inc status.active
  result = $port & " → " & $mapping.externalPort
  if status.doubleNat:
    let outer = mgr.outerMgr.findMapping(proto, mapping.externalPort)
    if outer == nil or not outer.active:
      status.forwarded = false
    else:
      result.add(" → " & $outer.externalPort)

proc hasListener(owner: PortMappingControl | PortMappingSession): bool {.inline.} =
  (owner.tcpEnabled and owner.tcpPort != 0) or (owner.udpEnabled and owner.udpPort != 0)

proc addProblem(status: var MappingStatus, problem: string) =
  if problem.len == 0: return
  if status.detail.len > 0: status.detail.add(" ")
  status.detail.add(problem)

proc checkBindings(status: var MappingStatus) =
  if status.tcp == "No listener": status.addProblem("TCP listener unavailable.")
  if status.udp == "No listener": status.addProblem("UDP listener unavailable.")

proc noListeners(tcpEnabled, udpEnabled: bool): MappingStatus =
  result = MappingStatus(protocol: "Disabled", tcp: "Disabled", udp: "Disabled")
  if tcpEnabled or udpEnabled:
    result.protocol = "Not available"
    if tcpEnabled: result.tcp = "No listener"
    if udpEnabled: result.udp = "No listener"
    result.checkBindings()

proc newPortMappingSession*(mgr: NatManager, tcpPort, udpPort: uint16,
                            udpEnabled: bool, report: MappingUpdate = nil,
                            tcpEnabled = tcpPort != 0,
                            ipv6 = Ipv6Listeners()): PortMappingSession =
  ## Pass the ports returned by the sockets, which can differ from preferences.
  ## A zero TCP port means disabled unless tcpEnabled explicitly indicates
  ## that a listener was requested but could not bind.
  PortMappingSession(manager: mgr, tcpPort: tcpPort, udpPort: udpPort,
    tcpEnabled: tcpEnabled, udpEnabled: udpEnabled, report: report, ipv6: ipv6,
    stopSignal: newCpsVoidFuture())

proc boundPort(session: PortMappingSession, proto: MappingProto): uint16 =
  if proto == mpTcp and session.tcpEnabled: return session.tcpPort
  if proto == mpUdp and session.udpEnabled: return session.udpPort

proc describeProtocols(status: var MappingStatus, session: PortMappingSession) =
  # A gateway can support different mapping protocols per transport.
  let mgr = session.manager
  let tcp = mgr.findMapping(mpTcp, session.boundPort(mpTcp))
  let udp = mgr.findMapping(mpUdp, session.boundPort(mpUdp))
  if tcp.active and udp.active and tcp.natProto != udp.natProto:
    status.tcp.add(" · " & protocolLabel(tcp.natProto))
    status.udp.add(" · " & protocolLabel(udp.natProto))
    status.protocol = protocolLabel(tcp.natProto) & " + " & protocolLabel(udp.natProto)
  elif tcp.active: status.protocol = protocolLabel(tcp.natProto)
  elif udp.active: status.protocol = protocolLabel(udp.natProto)

when declared(discoverIpv6Firewall):
  proc describeFirewall(session: PortMappingSession): string =
    if not session.ipv6.accepting or session.ipv6.transports == {}: return
    if not ipv6ListenerAddress(session.ipv6.address): return "No global IPv6 address"
    if not session.checkedFirewall: return "Checking…"
    let mgr = session.manager
    if mgr.firewallStatus != ifsEnabled: return firewallLabel(mgr.firewallStatus)
    for proto in MappingProto:
      let port = session.boundPort(proto)
      if proto notin session.ipv6.transports or port == 0: continue
      var state = if session.pinholeProblems[proto].len == 0: "pending" else: "unconfirmed"
      for hole in mgr.pinholes:
        if hole.proto == proto and hole.internalPort == port and hole.internalClient == session.ipv6.address:
          state = if hole.isActive: "granted" else: "expired"
      if result.len > 0: result.add(" · ")
      result.add((if proto == mpTcp: "TCP " else: "UDP ") & state)

proc snapshot*(session: PortMappingSession): MappingStatus =
  ## Count only current grants for this session's bound transports. The
  ## presence of a second gateway alone says nothing about its mappings.
  if session == nil or session.closing:
    return MappingStatus(protocol: "Disabled")
  if not session.hasListener:
    return noListeners(session.tcpEnabled, session.udpEnabled)
  defer: result.addProblem(session.cleanupProblem)
  let mgr = session.manager
  result.gateway = mgr.gatewayIp
  result.localIp = mgr.localIp
  when declared(discoverIpv6Firewall):
    result.ipv6Firewall = session.describeFirewall()
  if not session.ready and mgr.protocol == npNone:
    result.protocol = "Discovering..."
    return
  result.protocol = protocolLabel(mgr.protocol)
  result.externalIp = mgr.getExternalIp()
  result.doubleNat = mgr.doubleNat or mgr.outerMgr != nil
  result.forwarded = mgr.protocol != npNone
  if mgr.outerMgr != nil:
    result.outerProtocol = protocolLabel(mgr.outerMgr.protocol)
    result.outerGateway = mgr.outerMgr.gatewayIp
    if mgr.outerMgr.protocol == npNone or mgr.outerMgr.doubleNat or
        isPrivateIp(mgr.outerMgr.getExternalIp()):
      result.forwarded = false
  result.tcp = if session.tcpEnabled:
                 result.describe(mgr, mpTcp, session.tcpPort, session.tcpDone)
               else: "Disabled"
  result.udp = if session.udpEnabled:
                 result.describe(mgr, mpUdp, session.udpPort, session.udpDone)
               else: "Disabled"
  let requested = ord(session.tcpEnabled) + ord(session.udpEnabled)
  result.describeProtocols(session)
  result.forwarded = result.forwarded and result.active == requested
  result.checkBindings()
  if mgr.protocol == npNone:
    result.addProblem(session.discoveryProblem)
    return

  if result.tcp == "Failed": result.addProblem("TCP: " & session.tcpProblem)
  elif result.tcp == "Expired": result.addProblem("TCP lease expired.")
  if result.udp == "Failed": result.addProblem("UDP: " & session.udpProblem)
  elif result.udp == "Expired": result.addProblem("UDP lease expired.")
  if result.tcp == "Pending" or result.udp == "Pending":
    result.addProblem("Waiting for the router to confirm mappings.")
  elif result.doubleNat and not result.forwarded:
    when compiles(mgr.upstreamNotice):
      if mgr.upstreamNotice.len > 0: result.addProblem(mgr.upstreamNotice)
      else: result.addProblem("Forwarding through the upstream router is unconfirmed.")
    else:
      result.addProblem("Forwarding through the upstream router is unconfirmed.")
  if result.forwarded and requested == 2:
    var tcp = mgr.findMapping(mpTcp, session.tcpPort)
    var udp = mgr.findMapping(mpUdp, session.udpPort)
    if result.doubleNat:
      tcp = mgr.outerMgr.findMapping(mpTcp, tcp.externalPort)
      udp = mgr.outerMgr.findMapping(mpUdp, udp.externalPort)
    if tcp != nil and udp != nil and tcp.externalPort != udp.externalPort:
      result.addProblem("The router assigned different TCP and UDP ports. Incoming uTP may be limited.")

proc refresh*(session: PortMappingSession) =
  ## Re-evaluate leases after renewal, expiry or a gateway reboot.
  if session == nil or session.closing or session.report == nil: return
  let status = session.snapshot()
  if status != session.last:
    session.last = status
    session.report(status)

proc requestMappings(session: PortMappingSession): CpsVoidFuture {.cps.} =
  let mgr = session.manager
  var udpSuggestion = session.udpPort
  if session.tcpEnabled and session.tcpPort != 0:
    try:
      let tcp = await mgr.addMapping(mpTcp, session.tcpPort, session.tcpPort, 7200)
      if tcp.active: udpSuggestion = tcp.externalPort
    except CatchableError as err:
      session.tcpProblem = err.msg
  if session.closing: return
  session.tcpDone = true
  session.refresh()
  if session.udpEnabled and session.udpPort != 0:
    try:
      discard await mgr.addMapping(mpUdp, session.udpPort, udpSuggestion, 7200)
    except CatchableError as err:
      session.udpProblem = err.msg
  if session.closing: return
  session.udpDone = true
  session.refresh()

when declared(discoverIpv6Firewall):
  proc requestPinholes(session: PortMappingSession): CpsVoidFuture {.cps.} =
    let mgr = session.manager
    if session.closing or session.checkedFirewall or not session.ipv6.accepting or
        session.ipv6.transports == {} or not ipv6ListenerAddress(session.ipv6.address): return
    try:
      discard await mgr.discoverIpv6Firewall()
    except CatchableError:
      if session.closing: return
    session.checkedFirewall = true
    session.refresh()
    if session.closing or mgr.firewallStatus != ifsEnabled: return
    var i = 0
    while i <= high(MappingProto).ord and not session.closing:
      let proto = MappingProto(i)
      inc i
      let port = session.boundPort(proto)
      if proto notin session.ipv6.transports or port == 0: continue
      try:
        discard await mgr.addPinhole(proto, port, session.ipv6.address)
      except CatchableError as err:
        session.pinholeProblems[proto] = err.msg
      session.refresh()
else:
  proc requestPinholes(session: PortMappingSession): CpsVoidFuture = completedVoidFuture()

const canRetryDiscovery = compiles(default(NatManager).discoveryError)

proc runDiscovery(session: PortMappingSession): CpsVoidFuture {.cps.} =
  let mgr = session.manager
  var delaySeconds = 15
  while not session.closing:
    session.ready = false
    session.discoveryProblem = ""
    session.refresh()
    try:
      await mgr.discover()
    except CatchableError as err:
      session.discoveryProblem = err.msg
    if session.closing: return
    session.ready = true
    if mgr.protocol != npNone:
      session.refresh()
      await session.requestMappings()
    if session.closing: return
    await session.requestPinholes()
    var needsRenewal = mgr.mappings.len > 0
    when declared(discoverIpv6Firewall):
      needsRenewal = needsRenewal or mgr.pinholes.len > 0
    if session.closing: return
    if needsRenewal: discard mgr.startRenewal()
    if mgr.protocol != npNone: return
    when compiles(mgr.discoveryError):
      if session.discoveryProblem.len == 0: session.discoveryProblem = mgr.discoveryError
    if session.discoveryProblem.len == 0:
      session.discoveryProblem = "No compatible port mapping service responded"
    if not canRetryDiscovery:
      session.refresh()
      return
    session.discoveryProblem = session.discoveryProblem.strip(chars = {'.', ' '}) &
      ". Retrying in " & $delaySeconds & " seconds."
    session.refresh()
    await sleepOrSignal(delaySeconds * 1000, session.stopSignal)
    delaySeconds = min(delaySeconds * 2, 300)

proc start*(session: PortMappingSession): CpsVoidFuture =
  ## Run discovery alongside peer and tracker startup.
  if session == nil or session.closing: return completedVoidFuture()
  if session.discovery == nil:
    if session.hasListener:
      session.discovery = session.runDiscovery()
    else:
      session.discovery = completedVoidFuture()
      session.refresh()
  session.discovery

proc stopManager(manager: NatManager, liveDisable: bool): CpsVoidFuture =
  # Resolve the optional runtime API before the CPS transform inspects awaits.
  when supportsGracefulShutdown:
    manager.shutdown(graceful = liveDisable)
  else:
    manager.shutdown()

proc stop*(session: PortMappingSession, liveDisable: bool = false): CpsVoidFuture {.cps.} =
  ## Wake discovery and renewal before releasing the listeners' mappings.
  if session == nil: return
  if not session.closing:
    session.closing = true
    session.stopSignal.complete()
  let pending = session.discovery
  # Let the manager settle in-flight grants and delete them before the
  # task is released. Closing prevents a subsequent UDP request.
  when not declared(isShuttingDown):
    if pending != nil and not pending.finished: pending.cancel()
  if session.manager != nil: await stopManager(session.manager, liveDisable)
  if pending != nil and not pending.finished:
    await waitAllOrTimeout([pending], 1000)
    if not pending.finished: pending.cancel()
  session.discovery = nil

proc enable(control: PortMappingControl, cleanupProblem = "") =
  # Each session gets an exclusive manager. Its lease list contains only
  # these listeners' grants, never those of a diagnostic or another app.
  if not control.hasListener:
    # Even constructing a real manager would look up the default gateway.
    control.attach(NatManager(protocol: npNone))
    var status = noListeners(control.tcpEnabled, control.udpEnabled)
    status.addProblem(cleanupProblem)
    control.report(status)
    return
  try:
    let manager = if control.createManager == nil: newNatManager() else: control.createManager()
    if manager == nil or manager.ownsGrants:
      raise newException(NatError, "Port mapping requires a fresh router session.")
    control.attach(manager)
    control.session = newPortMappingSession(manager, control.tcpPort, control.udpPort,
      control.udpEnabled, control.report, control.tcpEnabled, control.ipv6)
    control.session.cleanupProblem = cleanupProblem
    discard control.session.start()
  except CatchableError as err:
    control.attach(NatManager(protocol: npNone))
    var status = MappingStatus(protocol: "Not available", detail: err.msg)
    status.addProblem(cleanupProblem)
    control.report(status)

proc finishDisable(control: PortMappingControl, previous: PortMappingSession): CpsVoidFuture {.cps.} =
  var problem = ""
  when supportsGracefulShutdown:
    if not control.closed: control.retiring = previous.manager
  when not compiles(previous.manager.shutdownError):
    # Older managers discard deletion results, including timeouts.
    if previous.manager.mappings.len > 0 or (previous.ready and
        previous.manager.protocol != npNone and previous.discovery != nil and
        not previous.discovery.finished):
      problem = "This runtime cannot confirm removal. Leases may remain until they expire."
  try:
    await previous.stop(liveDisable = not control.closed)
    when compiles(previous.manager.shutdownError):
      problem = previous.manager.shutdownError
  except CatchableError as err:
    problem = "Could not confirm removal of port mappings. " & err.msg
  when supportsGracefulShutdown:
    control.retiring = nil
  if control.closed: return
  if control.enabled:
    control.enable(problem)
  else:
    control.report(MappingStatus(protocol: "Disabled", detail: problem))

proc disable(control: PortMappingControl) =
  # A non-nil empty manager also stops clients still starting up from
  # creating independent mappings when they reach network setup.
  control.attach(NatManager(protocol: npNone))
  let previous = move(control.session)
  if previous == nil:
    if not control.closed: control.report(MappingStatus(protocol: "Disabled"))
    return
  if not control.closed: control.report(MappingStatus(protocol: "Closing..."))
  control.stopping = control.finishDisable(previous)

proc newPortMappingControl*(tcpPort, udpPort: uint16, udpEnabled, enabled: bool,
                            report: MappingUpdate, attach: proc(manager: NatManager) {.nimcall.},
                            createManager: proc(): NatManager {.nimcall.} = nil,
                            tcpEnabled = tcpPort != 0,
                            ipv6 = Ipv6Listeners()): PortMappingControl =
  result = PortMappingControl(tcpPort: tcpPort, udpPort: udpPort,
    tcpEnabled: tcpEnabled, udpEnabled: udpEnabled,
    enabled: enabled, report: report, attach: attach, createManager: createManager, ipv6: ipv6)
  if enabled: result.enable()
  else: result.disable()

proc setEnabled*(control: PortMappingControl, enabled: bool) =
  ## Coalesce changes during teardown. The command processor remains free
  ## to pause transfers, save settings or quit while the router responds.
  if control == nil or control.closed or control.enabled == enabled: return
  control.enabled = enabled
  if control.stopping != nil and not control.stopping.finished: return
  if enabled: control.enable()
  else: control.disable()

proc updateListeners*(control: PortMappingControl, tcpPort, udpPort: uint16,
                      udpEnabled, enabled: bool, tcpEnabled = tcpPort != 0,
                      ipv6 = Ipv6Listeners()) =
  ## Keep grants on unchanged listener ports. When they change, remove the
  ## old session's grants on the live deadline before opening the latest pair.
  if control == nil or control.closed: return
  if control.tcpEnabled == tcpEnabled and control.udpEnabled == udpEnabled and control.ipv6 == ipv6 and
      (not tcpEnabled or control.tcpPort == tcpPort) and
      (not udpEnabled or control.udpPort == udpPort):
    control.setEnabled(enabled)
    return
  control.tcpPort = tcpPort
  control.udpPort = udpPort
  control.tcpEnabled = tcpEnabled
  control.udpEnabled = udpEnabled
  control.ipv6 = ipv6
  if control.session == nil:
    # An enabled control can be idle until its first listener binds.
    # A pending close will pick up the latest ports on completion.
    if enabled and control.enabled:
      if control.stopping == nil or control.stopping.finished: control.enable()
    else:
      control.setEnabled(enabled)
    return
  control.enabled = enabled
  control.disable()

proc refresh*(control: PortMappingControl) =
  if control != nil: control.session.refresh()

proc stop*(control: PortMappingControl): CpsVoidFuture =
  ## A final stop cancels any queued re-enable and joins a live disable.
  if control == nil: return completedVoidFuture()
  if not control.closed:
    control.closed = true
    control.enabled = false
    if control.session != nil:
      control.disable()
    when supportsGracefulShutdown:
      # Shorten an in-flight router wait to the exit budget. The original
      # future still owns cleanup and joins the same manager shutdown.
      if control.retiring != nil: discard control.retiring.shutdown()
  if control.stopping != nil: return control.stopping
  completedVoidFuture()
