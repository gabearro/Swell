version = "1.2.10"
author = "Gabriel Arrouye"
description = "Swell is a native macOS app built with CPS BitTorrent and the native GUI DSL."
license = "MIT"
srcDir = "."
skipDirs = @["tests", "benchmarks", ".github", "scripts", "docs"]

requires "nim >= 2.0.0"
requires "https://github.com/gabearro/cps-runtime == 2.1.5"
requires "https://github.com/gabearro/cps-tls == 2.1.5"
requires "https://github.com/gabearro/cps-bittorrent == 1.2.4"
requires "https://github.com/gabearro/cps-native-gui == 1.1.0"

import std/strutils

# One-based CI shards. A local run with no selector always runs every test.
proc testShard(total: int): tuple[first, stride: int] =
  let value = getEnv("CPS_TEST_SHARD")
  if value.len == 0: return (0, 1)
  let parts = value.split('/')
  if parts.len != 2:
    quit "CPS_TEST_SHARD must have the form index/count", 1
  let index = parseInt(parts[0])
  let count = parseInt(parts[1])
  if index < 1 or index > count or count > total:
    quit "CPS_TEST_SHARD requires 1 <= index <= count <= " & $total, 1
  result = (index - 1, count)

const testCommands = [
  "nim c -r tests/gui/test_torrent_bridge_binary_codec.nim",
  "nim c -r tests/gui/test_torrent_bridge_latency_harness.nim",
  "nim c -r tests/gui/test_torrent_session.nim",
  "nim c -r tests/gui/test_torrent_library_bridge.nim",
  "nim c --threads:on --mm:atomicArc -r tests/gui/test_torrent_admission.nim",
  "nim c --threads:on --mm:atomicArc -r tests/gui/test_torrent_preview_bridge.nim",
  "nim c -r tests/gui/test_torrent_piece_strip.nim",
  "nim c -r tests/gui/test_torrent_atomic_save.nim",
  "nim c -r tests/gui/test_torrent_relocation.nim",
  "nim c -r tests/gui/test_torrent_location_bridge.nim",
  "nim c --threads:on --mm:atomicArc -r tests/gui/test_torrent_completion_folders.nim",
  "nim c --threads:on --mm:atomicArc -r tests/gui/test_torrent_connections.nim",
  "nim c --threads:on --mm:atomicArc -r tests/gui/test_torrent_dht_catalog.nim",
  "nim c --threads:on --mm:atomicArc -d:testDhtResolverMt -r tests/gui/test_torrent_dht_resolver.nim",
  "nim c --threads:on --mm:atomicArc -r tests/gui/test_torrent_dht_index.nim",
  "nim c --threads:on --mm:atomicArc -r tests/gui/test_torrent_lsd.nim",
  "nim c --threads:on --mm:atomicArc -r tests/gui/test_torrent_reconfiguration.nim",
  "nim c -r tests/gui/test_torrent_descriptors.nim",
  "nim c -r tests/gui/test_torrent_profile_dates.nim",
  "nim c --threads:on --mm:atomicArc -r tests/gui/test_torrent_port_mapping.nim",
  "nim c --threads:on --mm:atomicArc -r tests/gui/test_torrent_bridge_shutdown.nim",
  "nim c --threads:on --mm:atomicArc -r tests/gui/test_torrent_magnet_cache.nim",
  "nim c --threads:on --mm:atomicArc -r tests/gui/test_torrent_magnet_cache_sources.nim",
  "nim c --threads:on --mm:atomicArc -r tests/gui/test_torrent_incoming.nim",
  "nim c --threads:on --mm:atomicArc -r tests/gui/test_torrent_cli_listeners.nim",
  "nim c --threads:on --mm:atomicArc -r tests/gui/test_torrent_activity_archive.nim",
  "nim c --threads:on --mm:atomicArc -r tests/gui/test_torrent_backup.nim",
  "nim c --threads:on --mm:atomicArc -r tests/gui/test_torrent_drive_management.nim",
  "nim c --threads:on --mm:atomicArc -r tests/gui/test_torrent_profiles.nim",
  "nim c --threads:on --mm:atomicArc -r tests/gui/test_torrent_lifecycle.nim",
  "nim c --threads:on --mm:atomicArc -r tests/gui/test_torrent_queue_handoffs.nim",
  "nim c --threads:on --mm:atomicArc -r tests/gui/test_torrent_seed_goals.nim",
  "nim c --threads:on --mm:atomicArc -r tests/gui/test_torrent_edits.nim",
  "nim c --threads:on --mm:atomicArc -r tests/gui/test_torrent_seeding.nim",
  "bash tests/gui/run_cli_tests.sh"]

task test, "Run the project test suite":
  let shard = testShard(testCommands.len)
  for i in countup(shard.first, testCommands.high, shard.stride):
    exec testCommands[i]

task testContracts, "Verify Lean transfer policies against the offline Swell bridge":
  exec "python3 tests/formal/check.py"
