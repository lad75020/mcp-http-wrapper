#!/usr/bin/env python3
"""Exercise the exact wrapper executable with real concurrent HTTP and stdio.

Usage: python3 -B scripts/pool-integration.py /absolute/path/to/mcp-http-wrapper
"""
import json
import os
from pathlib import Path
import signal
import stat
import subprocess
import sys
import tempfile
import time

from integration import Session, ROOT, free_port, priming_event, read_rpc

ECHO = "__mcp_alpha_echo__"
DEDICATED = "alpha_Echo-Plain.v2"


def until(get, predicate, label, timeout=5):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = get()
        if predicate(value):
            return value
        time.sleep(0.025)
    raise AssertionError(f"Timed out: {label}; last value: {value!r}")


def launch(binary, directory, **pool):
    config = directory / "config.json"
    config.write_text(json.dumps({"mcpServers": {"alpha": {
        "command": sys.executable, "args": ["-B", str(ROOT / "Fixtures" / "alpha_server.py")],
        "env": {"FIXTURE_EVENTS_FILE": str(directory / "events.log")}, **pool,
    }}}))
    status = directory / "status.json"
    port = free_port()
    log = (directory / "wrapper.log").open("w")
    try:
        process = subprocess.Popen([str(binary), "--port", str(port), "--config", str(config),
                                    "--status-file", str(status)], stdout=subprocess.DEVNULL, stderr=log)
    finally:
        log.close()
    return process, status, port


def snapshot(path):
    try:
        return json.loads(path.read_text())
    except FileNotFoundError:
        return None


def pool_snapshot(path, lane="general"):
    data = snapshot(path)
    if data is not None:
        return next((row for row in data["pools"] if row["lane"] == lane), None)
    return None


def wire_messages(directory):
    try:
        events = (directory / "events.log").read_text().splitlines()
    except FileNotFoundError:
        return []
    messages = []
    for line in events:
        try:
            record = json.loads(line)
        except json.JSONDecodeError:
            continue  # Snapshot can end mid-line while the fixture is writing.
        if record.get("method") == "tools/call":
            messages.append(record["params"]["arguments"]["message"])
    return messages


def begin(session, request_id, message):
    connection, result = session.raw("POST", json.dumps({
        "jsonrpc": "2.0", "id": request_id, "method": "tools/call",
        "params": {"name": ECHO, "arguments": {"message": message}},
    }))
    assert result.status == 200
    priming_event(result)
    return connection, result


def cancel(session, request_id):
    session.request("notifications/cancelled", {"requestId": request_id}, notification=True)


def stop(process, path):
    if process.poll() is None:
        process.send_signal(signal.SIGTERM)
    try:
        assert process.wait(timeout=10) == 0
        assert not path.exists(), "Status file remained after graceful stop"
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait()
        raise


def scaling(binary, directory):
    process, path, port = launch(binary, directory, maxProcesses=3, queueLimit=2,
                                 queueWaitSeconds=10, scaleUpDelayMilliseconds=500,
                                 toolProcesses=[["Echo-Plain.v2"]])
    open_streams = []
    try:
        first = until(lambda: snapshot(path), lambda s: s and s["ready"], "listener ready")
        assert first["pid"] == process.pid and stat.S_IMODE(path.stat().st_mode) == 0o600
        assert [(p["lane"], p["workers"], p["maxWorkers"]) for p in
                sorted(first["pools"], key=lambda p: p["lane"])] == [("dedicated-1", 1, 1), ("general", 1, 2)]
        active, queued, auxiliary = [Session(port).initialize() for _ in range(3)]
        open_streams.append(begin(active, 100, "__hang__"))
        until(lambda: wire_messages(directory), lambda m: m.count("__hang__") == 1, "first on wire")
        submitted = time.monotonic()
        open_streams.append(begin(active, 101, "__hang__"))
        until(lambda: wire_messages(directory), lambda m: m.count("__hang__") == 2, "elastic worker")
        assert time.monotonic() - submitted >= 0.45, "Elastic process started before the configured delay"
        until(lambda: pool_snapshot(path), lambda s: s and s["workers"] == s["active"] == 2, "two live workers")
        open_streams.append(begin(queued, 200, "first-in-fifo"))
        until(lambda: pool_snapshot(path), lambda s: s and s["queued"] == 1, "first queued")
        open_streams.append(begin(queued, 201, "second-in-fifo"))
        until(lambda: pool_snapshot(path), lambda s: s and s["queued"] == 2, "second queued")
        refused = auxiliary.call(ECHO, {"message": "over-limit"})["result"]
        assert refused["isError"] is True
        assert not auxiliary.call(DEDICATED, {"message": "dedicated-stays-responsive"})["result"]["isError"]
        cancel(active, 100)
        for index, expected in ((2, "first-in-fifo"), (3, "second-in-fifo")):
            answer = read_rpc(open_streams[index][1])["result"]
            assert answer["structuredContent"]["arguments"]["message"] == expected
        observed = wire_messages(directory)
        assert observed.index("first-in-fifo") < observed.index("second-in-fifo")
        assert "over-limit" not in observed
        cancel(active, 101)
        settled = until(lambda: pool_snapshot(path), lambda s: s and s["active"] == s["queued"] == 0, "queue drained")
        assert settled["workers"] == 2 and settled["lastWaitMilliseconds"] is not None
        assert auxiliary.call(ECHO, {"message": "__exit__"})["result"]["isError"]
        assert wire_messages(directory).count("__exit__") == 1
    finally:
        for connection, stream in open_streams:
            stream.close()
            connection.close()
        stop(process, path)
    print("PASS: lazy scale-up, total cap, dedicated isolation, FIFO, overload, warm reuse, and no replay")


def deadline(binary, directory):
    process, path, port = launch(binary, directory, queueWaitSeconds=1)
    active = None
    try:
        until(lambda: snapshot(path), lambda s: s and s["ready"], "deadline listener")
        holding, waiting = [Session(port).initialize() for _ in range(2)]
        active = begin(holding, 100, "__hang__")
        until(lambda: wire_messages(directory), lambda m: "__hang__" in m, "deadline fixture holding")
        started = time.monotonic()
        answer = waiting.call(ECHO, {"message": "must-not-reach-child"})["result"]
        assert answer["isError"] is True and 0.9 <= time.monotonic() - started < 4
        assert "must-not-reach-child" not in wire_messages(directory)
        cancel(holding, 100)
        assert not waiting.call(ECHO, {"message": "wrapper-recovered"})["result"]["isError"]
    finally:
        if active:
            active[1].close()
            active[0].close()
        stop(process, path)
    print("PASS: queued call expired before dispatch, and subsequent requests worked")


if __name__ == "__main__":
    binary = Path(sys.argv[1]).resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="pool-integration-", dir=ROOT / ".build") as tmp:
        base = Path(tmp)
        for test in (scaling, deadline):
            directory = base / test.__name__
            directory.mkdir()
            test(binary, directory)
