version = "1.0.0"
author = "Gabriel Arrouye"
description = "Native BitTorrent application built with CPS BitTorrent and the native GUI DSL."
license = "MIT"
srcDir = "."
skipDirs = @["tests", "benchmarks", ".github", "scripts"]

requires "nim >= 2.0.0"
requires "https://github.com/gabearro/cps-runtime == 1.0.0"
requires "https://github.com/gabearro/cps-tls == 1.0.0"
requires "https://github.com/gabearro/cps-bittorrent == 1.0.0"
requires "https://github.com/gabearro/cps-native-gui == 1.0.0"

task test, "Run the project test suite":
  exec "nim c -r tests/gui/test_torrent_bridge_binary_codec.nim"
  exec "nim c -r tests/gui/test_torrent_bridge_latency_harness.nim"
