import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import statistics
import subprocess
import sys

import psutil

from conftest import BINARY, SessionEnvironment
from test_panes import PaneTerminal
from test_select import selector


def sample(sessions, clients):
    processes = {row["NAME"]: psutil.Process(int(row["PID"])).parent() for row in sessions.sessions()}
    seen = {proc.pid for proc in processes.values()}
    for index, client in enumerate(clients):
        ui = psutil.Process(client.pid)
        processes[f"ui{index}"] = ui
        for child in ui.children(recursive=True):
            if child.pid not in seen and child.exe() == str(BINARY):
                processes[f"ui{index}/child{child.pid}"] = child
                seen.add(child.pid)
    assert len({proc.pid for proc in processes.values()}) == len(processes)
    assert all(proc.exe() == str(BINARY) for proc in processes.values())
    return {name: proc.memory_full_info().pss // 1024 for name, proc in processes.items()}


def measure():
    sessions = SessionEnvironment()
    try:
        first = sessions.spawn("alpha", rows=24, cols=80)
        points = {"idle": sample(sessions, [first])}
        first.sendline("stty echo; PS1='LAT> '")
        first.expect_prompt("LAT> ")
        for _ in range(60):
            first.send("x")
            first.expect_screen("LAT> x")
            first.send("\x7f")
            first.expect_prompt("LAT> ")
        points["typing"] = sample(sessions, [first])
        panes = PaneTerminal(sessions, child=first)
        panes.split()
        panes.visible("1: shell")
        for i in range(120):
            panes.focus(i % 2)
        points["focus"] = sample(sessions, [first])
        second = sessions.spawn("beta", rows=24, cols=80)
        panes.focus(0)
        sessions.command(first, "PS1='IMX_PROMPT> '; printf '\\033[2J\\033[HALPHA_CONTENT\\n'")
        sessions.command(second, "printf '\\033[2J\\033[HBETA_CONTENT\\n'")
        picker = selector(sessions, rows=24, cols=80)
        picker.visible("ALPHA_CONTENT")
        for i in range(120):
            picker.child.send("k" if i % 2 else "j")
            picker.visible("ALPHA_CONTENT" if i % 2 else "BETA_CONTENT")
        points["preview"] = sample(sessions, [first, second, picker.child])
        return points
    finally:
        sessions.cleanup()


def compare(before, after, runs):
    versions = {"before": before.resolve(), "after": after.resolve()}
    samples = {name: [] for name in versions}
    for i in range(runs):
        for name in (reversed(versions) if i % 2 else versions):
            result = subprocess.run([sys.executable, __file__, "--sample"], check=True, text=True,
                                    stdout=subprocess.PIPE, env={**os.environ, "IMX_BINARY": str(versions[name])})
            samples[name].append(json.loads(result.stdout))
    medians = {name: {stage: statistics.median(sum(run[stage].values()) for run in results)
                      for stage in results[0]} for name, results in samples.items()}
    return {"unit": "KiB PSS", "kernel": platform.release(), "architecture": platform.machine(),
            "sha256": {name: hashlib.sha256(path.read_bytes()).hexdigest() for name, path in versions.items()},
            "median": medians, "runs": samples}


if __name__ == "__main__":
    if sys.argv[1:] == ["--sample"]:
        print(json.dumps(measure()))
    else:
        parser = argparse.ArgumentParser()
        parser.add_argument("--before", type=Path, required=True)
        parser.add_argument("--after", type=Path, required=True)
        parser.add_argument("--runs", type=int, default=5)
        parser.add_argument("--report", type=Path, required=True)
        args = parser.parse_args()
        if args.runs < 1:
            parser.error("--runs must be positive")
        report = compare(args.before, args.after, args.runs)
        args.report.write_text(json.dumps(report, indent=2) + "\n")
        print(json.dumps(report["median"], indent=2))
