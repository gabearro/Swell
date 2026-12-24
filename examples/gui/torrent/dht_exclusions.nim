## Private swarm identities shared by the GUI library, DHT index and CLI.
## No catalog, network or filesystem access is needed for these checks.
import std/[sets, strutils]
import cps/private/spinlock
import cps/bittorrent/utils

type
  IndexHash = array[20, byte]
  DhtExclusions* = ref object
    lock: SpinLock
    keys: HashSet[IndexHash]

proc newDhtExclusions*(): DhtExclusions =
  ## Shared by the library, metadata readers and every index generation.
  ## A pause, removal or profile change doesn't make a known hash public.
  new(result)
  result.lock.initSpinLock()

proc routingKey(hash: string): IndexHash =
  if hash.len notin [40, 64] or not hash.allCharsInSet(HexDigits): return
  for i, b in hexToBytes(hash[0..<40]): result[i] = b

proc excludePrivate*(excluded: DhtExclusions, hash, hashV1, hashV2: string) =
  if excluded == nil: return
  # Include both sides of a hybrid. DHT routing uses just the first 20
  # bytes of a v2 identity, even when a session has the full 32 bytes.
  let aliases = [routingKey(hash), routingKey(hashV1), routingKey(hashV2)]
  withSpinLock(excluded.lock):
    for key in aliases:
      if key != default(IndexHash): excluded.keys.incl(key)

proc excludes*(excluded: DhtExclusions, key: IndexHash): bool =
  if excluded == nil: return false
  withSpinLock(excluded.lock): result = key in excluded.keys

proc excludes*(excluded: DhtExclusions, hash: string): bool =
  excluded.excludes(routingKey(hash))

proc len*(excluded: DhtExclusions): int =
  if excluded == nil: return 0
  withSpinLock(excluded.lock): result = excluded.keys.len
