import argparse
from contextlib import ExitStack
import hashlib
import json
from pathlib import Path
import platform
import select
import subprocess
import time

import pexpect
import psutil

from conftest import BINARY, SessionEnvironment


def allocated_bytes(directory):
    return sum(path.lstat().st_blocks * 512 for path in [directory, *directory.rglob("*")])


def anonymous_bytes(process):
    return sum(mapping.anonymous for mapping in process.memory_maps(grouped=False))


def measure(count):
    sessions = SessionEnvironment()
    try:
        terminal = sessions.spawn()
        backend = psutil.Process(int(sessions.sessions()[0]["PID"])).parent()
        terminal.sendline("while [[ ! -f produce ]]; do sleep 0.02; done; "
                          "printf 'HISTORY-%05d " + "░" * 60 + "\\n' {1..10000}")
        terminal.send("\x1b\\")
        terminal.expect(pexpect.EOF)
        terminal.close()
        idle = backend.memory_full_info().pss
        (sessions.path / "produce").touch()

        def finished():
            text = sessions.run("cat", "dev").stdout
            return text if "HISTORY-10000" in text and text.endswith("IMX_PROMPT>\n") else None

        expected = sessions.wait(finished).encode()
        digest = hashlib.sha256(expected).hexdigest()
        resting = backend.memory_full_info().pss
        resting_anon = anonymous_bytes(backend)
        with ExitStack() as stack:
            readers = []
            for _ in range(count):
                process = subprocess.Popen([BINARY, "cat", "dev"], cwd=sessions.path,
                                           env=sessions.environment, stdout=subprocess.PIPE,
                                           stderr=subprocess.PIPE, pipesize=4096)
                stack.callback(process.wait)
                stack.callback(process.kill)
                assert select.select([process.stdout], [], [], 5)[0]
                readers.append(process)
            time.sleep(0.1)
            busy = backend.memory_full_info().pss
            busy_anon = anonymous_bytes(backend)
            readers_pss = sum(psutil.Process(process.pid).memory_full_info().pss for process in readers)
            for process in readers:
                output, error = process.communicate(timeout=10)
                assert process.returncode == 0 and error == b""
                assert hashlib.sha256(output).hexdigest() == digest
        return {
            "readers": count, "history_bytes": len(expected), "history_sha256": digest,
            "idle_backend_pss": idle, "before_reads_backend_pss": resting,
            "during_reads_backend_pss": busy, "during_reads_clients_pss": readers_pss,
            "before_reads_backend_anonymous": resting_anon, "during_reads_backend_anonymous": busy_anon,
            "runtime_disk_bytes": allocated_bytes(sessions.runtime),
        }
    finally:
        sessions.cleanup()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--readers", type=int, default=160)
    parser.add_argument("--runs", type=int, default=3)
    parser.add_argument("--report", type=Path, required=True)
    args = parser.parse_args()
    report = {
        "binary": str(BINARY), "binary_bytes": BINARY.stat().st_size,
        "binary_sha256": hashlib.sha256(BINARY.read_bytes()).hexdigest(),
        "install_disk_bytes": allocated_bytes(BINARY.parent.parent),
        "kernel": platform.release(), "samples": [measure(args.readers) for _ in range(args.runs)],
    }
    args.report.write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps(report, indent=2))
