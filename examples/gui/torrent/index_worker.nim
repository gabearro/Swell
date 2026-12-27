## Included by bridge.nim on the network executor. A search stays available
## when offline or behind a proxy. Only indexing needs a live DHT route.

proc indexHeadroom(): tuple[slots: int, downloading: bool] =
  result.slots = gPeerBudget.sparePeerSlots()
  for client in gClients.values:
    if client.state in {csStarting, csDownloading}:
      result.downloading = true
      break

proc configureIndex(index: DhtIndex, snapshot: ClientConfig) =
  # Retire the old lease before attaching a new binding. A profile failure
  # must not silently restart on the default route.
  discard index.stopIndex()
  index.unavailable = ""
  when declared(startIndex):
    if gWorkerNetwork == nil or gWorkerNetwork.profile.error.len > 0:
      index.unavailable = "Check your connection profile in Settings."
    elif gWorkerNetwork.profile.proxyKind != 0:
      index.unavailable = "DHT is unavailable with a TCP proxy."
    elif not snapshot.enableDht:
      index.unavailable = "Enable DHT in Settings to index public swarms."
    elif snapshot.maxPeers <= 0:
      index.unavailable = "Allow at least one peer per torrent in Settings to verify metadata."
    elif index.enabled and not gClosingNetwork and not gRuntime.shutdownRequested.load(moAcquire):
      try:
        var cfg = snapshot
        gWorkerNetwork.applyNetwork(cfg, sessionDir.expandTilde)
        cfg.useSharedDht()
        # All concurrent probes share one background allocation.
        index.startIndex(cfg, transferBandwidth(), indexHeadroom)
      except CatchableError:
        index.unavailable = "Couldn’t open the DHT. Check your connection settings."
  else:
    index.unavailable = "Update the BitTorrent engine to enable DHT indexing."

when not declared(checkAvailability):
  proc checkAvailability(index: DhtIndex, hash: string): CpsVoidFuture =
    raise newException(ValueError, "Update the BitTorrent engine for availability checks.")

proc indexRequest(index: DhtIndex, snapshot: ClientConfig,
                  task: ConnectionTask): CpsVoidFuture {.cps.} =
  var response = UiEvent(kind: uiConnection, connectionTask: task, torrentId: -1)
  try:
    case task.operation
    of "index-search":
      let page = await index.searchIndex(task.query, task.revision, task.indexOrder,
        task.includeFiles, task.prioritizeResults, task.indexedSince.int64)
      response.text2 = $page
    of "index-budget":
      index.setCheckRate(task.checksPerMinute)
    of "index-check":
      await index.checkAvailability(task.query)
    of "index-start":
      index.enabled = true
      index.configureIndex(snapshot)
    of "index-pause":
      index.enabled = false
      await waitAll(index.stopIndex())
    of "index-clear":
      await index.clearIndex()
    else:
      raise newException(ValueError, "Unrecognized index operation.")
    if response.text2.len == 0: response.text2 = $index.indexStatus()
  except ValueError as err:
    response.text = err.msg
  except CatchableError:
    response.text = "Couldn’t access the DHT index. Check available disk space and try again."
  if not gClosingNetwork: pushEvent(move response)
