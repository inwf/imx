import argparse
import hashlib
import json
from pathlib import Path
import platform
import statistics
import time

import psutil

from conftest import BINARY, SessionEnvironment


def measure(sessions, expected, count):
    samples = []
    for _ in range(count):
        started = time.perf_counter_ns()
        result = sessions.run("__complete", "sessions", "")
        elapsed = time.perf_counter_ns() - started
        assert result.stdout == expected and result.stderr == ""
        samples.append(elapsed / 1_000_000)
    return {"median_ms": statistics.median(samples), "samples_ms": samples}


def benchmark(count):
    sessions = SessionEnvironment()
    try:
        sessions.spawn("alpha")
        sessions.spawn("beta")
        shell = next(row for row in sessions.sessions() if row["NAME"] == "beta")
        backend = psutil.Process(psutil.Process(int(shell["PID"])).ppid())
        expected = "alpha\nbeta\n"
        running = measure(sessions, expected, count)
        backend.suspend()
        try:
            sessions.wait(lambda: backend.status() == psutil.STATUS_STOPPED)
            paused = measure(sessions, expected, count)
        finally:
            backend.resume()
        return {
            "binary": str(BINARY),
            "sha256": hashlib.sha256(BINARY.read_bytes()).hexdigest(),
            "kernel": platform.release(),
            "architecture": platform.machine(),
            "expected_stdout": expected,
            "both_running": running,
            "one_paused": paused,
        }
    finally:
        sessions.cleanup()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--samples", type=int, default=31)
    parser.add_argument("--report", type=Path, required=True)
    args = parser.parse_args()
    report = json.dumps(benchmark(args.samples), indent=2)
    args.report.write_text(report + "\n")
    print(report)
