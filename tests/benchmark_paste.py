"""Measure a bracketed paste from the outer PTY through to the foreground program."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import select
import statistics
import time

from conftest import BINARY, SessionEnvironment


def measure(samples, kib, name):
    sessions = SessionEnvironment()
    try:
        child = sessions.spawn(name=name)
        child.sendline("stty raw -echo; printf '\\033[?2004hPASTE_READY'; exec cat >received")
        child.expect_screen("PASTE_READY")
        destination = sessions.path / "received"
        sessions.wait(destination.exists)
        fd = child.child_fd
        os.set_blocking(fd, False)
        line = "中文 Paste 0123456789 ABCDEFGHIJ\n".encode()
        size = kib * 1024
        body = (line * (size // len(line))).ljust(size)
        packet = b"\x1b[200~" + body + b"\x1b[201~"
        times = []
        for sample in range(samples + 1):
            remaining = memoryview(packet)
            start = time.perf_counter_ns()
            while remaining:
                assert select.select([], [fd], [], 5)[1]
                remaining = remaining[os.write(fd, remaining):]
                assert time.perf_counter_ns() - start < 10_000_000_000
            while destination.stat().st_size < (sample + 1) * len(packet):
                assert time.perf_counter_ns() - start < 10_000_000_000
                time.sleep(0.0001)
            elapsed = (time.perf_counter_ns() - start) / 1_000_000
            if sample:
                times.append(elapsed)
        with destination.open("rb") as received:
            for _ in range(samples + 1):
                assert received.read(len(packet)) == packet
            assert not received.read(1)
        return {"median_ms": statistics.median(times),
                "p95_ms": statistics.quantiles(times, n=100, method="inclusive")[94], "samples_ms": times}
    finally:
        sessions.cleanup()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--samples", type=int, default=20)
    parser.add_argument("--kib", type=int, default=256)
    parser.add_argument("--report", type=Path, required=True)
    args = parser.parse_args()
    if args.samples < 2 or args.kib < 1:
        parser.error("samples must be at least two and kib must be positive")
    report = {"kib": args.kib, "binary": str(BINARY), "sha256": hashlib.sha256(BINARY.read_bytes()).hexdigest()}
    for label, session in (("plain", None), ("named", "dev")):
        result = measure(args.samples, args.kib, session)
        report[label] = result
        print(f"{label}: median {result['median_ms']:.3f} ms, p95 {result['p95_ms']:.3f} ms")
    args.report.write_text(json.dumps(report, indent=2) + "\n")
