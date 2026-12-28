#!/usr/bin/env python3
"""Replay Swell contracts with no real library, GUI or network."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
SUITES = {"PeerSlots": "peer_slots", "Queue": "queue", "Limits": "limits", "SeedGoals": "seed_goals"}


def run(*cmd, cwd=HERE, data="", comparison=False, env=None):
    p = subprocess.run(cmd, text=True, input=data, capture_output=True, cwd=cwd,
                       env=env, timeout=600)
    if p.returncode and not (comparison and p.returncode == 1 and
                             p.stdout.rstrip().endswith(" differences")):
        raise RuntimeError(f"{cmd[0]} exited {p.returncode}\n{p.stdout[-1200:]}\n{p.stderr[-3000:]}")
    return p.stdout


def observe(exe, keys):
    with tempfile.TemporaryDirectory() as work:
        env = dict(os.environ, HOME=work, TMPDIR=work, XDG_CONFIG_HOME=work)
        lines = run(exe, cwd=work, data="".join(k + "\n" for k in keys), env=env).splitlines()
    if len(keys) != len(lines) or any(not v or "\t" in v for v in lines):
        raise ValueError(f"{exe.name} expected {len(keys)} nonempty replies, got {len(lines)}")
    return lines


def check(model, root, cache, work, trace_filter, limit):
    probe = SUITES[model]
    lean = ["lean", "-j2", "-DwarningAsError=true"]
    run(*lean, "-o", work / (model + ".olean"), model + ".lean")
    driver = work / "Check.lean"
    ns = "Swell." + model
    predicate = f" {ns}.accepts" if model == "PeerSlots" else ""
    driver.write_text(f"""import Replay
import {model}
#eval audit `{model} `{ns}
def main (args : List String) : IO UInt32 := replay "{model}" {ns}.cases args{predicate}
""")
    keys = run(*lean, "--run", driver, "emit").splitlines()
    if not keys or not all(keys) or len(set(keys)) != len(keys):
        raise ValueError(f"{model} emitted empty or duplicate traces")
    selection = []
    if trace_filter is not None:
        if trace_filter not in keys:
            raise ValueError(f"no such {model} case: {trace_filter!r}")
        keys = [trace_filter]
        selection = ["trace", trace_filter]
    # Keep the same relative import depth as tests/formal, even against
    # a previous checkout. Leave that checkout's tests unchanged.
    source = work / (probe + ".nim")
    shutil.copyfile(HERE / source.name, source)
    exe = work / probe
    with (cache / (probe + ".lock")).open("a") as lock:
        if os.name == "posix":
            import fcntl
            fcntl.flock(lock, fcntl.LOCK_EX)
        run("nim", "c", "--hints:off", "--threads:on", "--mm:atomicArc", "--parallelBuild:2",
            "--nimcache:" + str(cache / probe), "-o:" + str(exe), source, cwd=root)
    replies = observe(exe, keys)
    if observe(exe, keys[::-1]) != replies[::-1]:
        raise ValueError(f"{model} results depend on replay order")
    report = run(*lean, "--run", driver, *selection, data="\n".join(replies) + "\n",
                 comparison=True).splitlines()
    errors = []
    seen = set()
    observations = dict(zip(keys, replies))
    for line in report[:-1]:
        trace, expected, observed = line.split("\t")
        if trace in seen or not expected or observations.get(trace) != observed:
            raise ValueError(f"{model} inconsistent comparison for {trace}")
        seen.add(trace)
        errors.append({"trace": trace, "expected": expected, "observed": observed})
    if not report or report[-1] != f"{model} {len(keys)} cases, {len(errors)} differences":
        raise ValueError(f"{model} incomplete comparison")
    print(report[-1], flush=True)
    errors.sort(key=lambda e: (len(e["trace"]), e["trace"]))
    if trace_filter is not None and not errors:
        print(f"  {trace_filter} -> {replies[0]}")
    for e in errors[:max(0, limit)]:
        print(f'  {e["trace"]} expected {e["expected"]}, got {e["observed"]}')
    contract = hashlib.sha256()
    for path in (HERE / (model + ".lean"), source):
        contract.update(path.read_bytes() + b"\0")
    contract.update("\n".join(keys).encode())
    return {"cases": len(keys), "differences": errors, "contract_sha256": contract.hexdigest()}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("models", nargs="*", help="one or more of " + ", ".join(SUITES))
    parser.add_argument("--against", type=Path, default=REPO, help="another configured Swell checkout")
    parser.add_argument("--trace", help="replay an exact trace in one model")
    parser.add_argument("--limit", type=int, default=3, help="example mismatches per model")
    parser.add_argument("--json", type=Path, help="save all differences and contract identifiers")
    args = parser.parse_args()
    models = args.models or list(SUITES)
    if len(set(models)) != len(models) or set(models) - SUITES.keys():
        parser.error("choose distinct models from " + ", ".join(SUITES))
    if args.trace is not None and len(models) != 1:
        parser.error("--trace requires one model")
    root = args.against.resolve()
    if not (root / "cps_torrent_app.nimble").is_file():
        parser.error(f"not a Swell checkout: {root}")
    cache = root / ".nimcache" / "contracts"
    cache.mkdir(parents=True, exist_ok=True)
    results = {}
    with tempfile.TemporaryDirectory(dir=cache.parent) as tmp:
        work = Path(tmp)
        os.environ["LEAN_PATH"] = str(work)
        run("lean", "-j2", "-DwarningAsError=true", "-o", work / "Replay.olean", "Replay.lean")
        for model in models:
            results[model] = check(model, root, cache, work, args.trace, args.limit)
    if args.json:
        args.json.write_text(json.dumps(results, indent=2) + "\n")
    cases = sum(m["cases"] for m in results.values())
    failures = sum(len(m["differences"]) for m in results.values())
    print(f"{cases} cases, {failures} differences across {len(models)} models")
    return int(failures > 0)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, RuntimeError, subprocess.TimeoutExpired) as exc:
        print(f"contract check failed: {exc}", file=sys.stderr)
        sys.exit(2)
