#!/usr/bin/env python3
"""Build the package and verify it through real loopback HTTP and real stdio children.
Only Python's standard library is required. All artifacts stay under .build/.
"""
import concurrent.futures
import http.client
import json
import os
from pathlib import Path
import re
import signal
import socket
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT / "Fixtures"))
from fixture_common import EXACT_STRINGS, result_for, tools_for  # noqa: E402

CHECKS = 0


def check(condition, message):
    global CHECKS
    if not condition:
        raise AssertionError(message)
    CHECKS += 1


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


class Session:
    def __init__(self, port, endpoint="/mcp"):
        self.port, self.endpoint = port, endpoint
        self.session = None
        self.version = "2025-11-25"
        self.serial = 0

    def headers(self):
        result = {"Content-Type": "application/json", "Accept": "application/json, text/event-stream"}
        if self.session:
            result.update({"Mcp-Session-Id": self.session, "MCP-Protocol-Version": self.version})
        return result

    def raw(self, method, body=None, headers=None, path=None, timeout=8):
        connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=timeout)
        connection.request(method, path or self.endpoint, body=body, headers=headers or self.headers())
        response = connection.getresponse()
        return connection, response

    def request(self, method, params=None, notification=False, timeout=8):
        self.serial += 1
        message = {"jsonrpc": "2.0", "method": method}
        if params is not None:
            message["params"] = params
        if not notification:
            message["id"] = self.serial
        connection, response = self.raw("POST", json.dumps(message), timeout=timeout)
        try:
            if notification:
                check(response.status == 202, f"Notification returned {response.status}")
                response.read()
                return None
            if response.status != 200:
                raise AssertionError(f"{method} HTTP status {response.status}: {response.read()!r}")
            check(True, "HTTP status 200")
            session = response.getheader("Mcp-Session-Id")
            if session:
                self.session = session
            if response.getheader("Content-Type", "").startswith("text/event-stream"):
                data = []
                while True:
                    line = response.readline()
                    if not line:
                        raise AssertionError(f"SSE ended before JSON-RPC response for {method}")
                    line = line.decode().rstrip("\r\n")
                    if line.startswith("data:"):
                        data.append(line[5:].lstrip())
                    if line == "":
                        if "\n".join(data).strip():
                            event = json.loads("\n".join(data))
                            if event.get("id") == self.serial:
                                return event
                        data = []
            return json.loads(response.read())
        finally:
            response.close()
            connection.close()

    def initialize(self):
        response = self.request("initialize", {"protocolVersion": self.version, "capabilities": {},
                                "clientInfo": {"name": "wrapper-integration", "version": "1.0"}})
        check("result" in response, f"initialize failed: {response}")
        self.version = response["result"]["protocolVersion"]
        check(bool(self.session), "Missing session ID")
        self.request("notifications/initialized", notification=True)
        return self

    def call(self, name, arguments=None, meta=None, timeout=8):
        params = {"name": name}
        if arguments is not None:
            params["arguments"] = arguments
        if meta is not None:
            params["_meta"] = meta
        return self.request("tools/call", params, timeout=timeout)

    def delete(self):
        connection, response = self.raw("DELETE")
        try:
            check(response.status == 200, f"DELETE failed: {response.status}")
            response.read()
        finally:
            connection.close()


class Wrapper:
    def __init__(self, binary, directory, label, modes=None, endpoint="/mcp", broken_command=False, beta_key="beta",
                 alpha_tool_processes=None):
        self.directory = directory / label
        self.directory.mkdir()
        self.endpoint = endpoint
        self.port = free_port()
        entries = {}
        self.pidfiles = []
        for server in ("alpha", "beta"):
            pidfile = self.directory / (server + ".pid")
            self.pidfiles.append(pidfile)
            key = beta_key if server == "beta" else server
            entries[key] = {"command": sys.executable, "args": ["-B", server + "_server.py"],
                               "env": {"FIXTURE_PID_FILE": str(pidfile), "FIXTURE_EVENTS_FILE": str(self.directory / (server + ".events")), "FIXTURE_MODE": (modes or {}).get(server, "normal"),
                                       "EXPLICIT_VALUE": "explicit-fixture-value"},
                               "cwd": os.path.relpath(ROOT / "Fixtures", self.directory)}
        if alpha_tool_processes is not None:
            entries["alpha"]["toolProcesses"] = alpha_tool_processes
        if broken_command:
            entries[beta_key]["command"] = "/nonexistent/fixture-command"
        config = self.directory / "config.json"
        config.write_text(json.dumps({"mcpServers": entries}))
        self.logpath = self.directory / "stderr.log"
        self.stdoutpath = self.directory / "stdout.log"
        self.log = self.logpath.open("wb")
        self.stdout = self.stdoutpath.open("wb")
        environment = dict(os.environ, WRAPPER_SECRET_SENTINEL="must-not-reach-child-or-logs")
        self.process = subprocess.Popen([str(binary), "--config", str(config), "--port", str(self.port),
                                         "--endpoint", endpoint], cwd=ROOT, env=environment,
                                        stdout=self.stdout, stderr=self.log)

    def ready(self):
        deadline = time.monotonic() + 12
        while time.monotonic() < deadline:
            if self.process.poll() is not None:
                raise AssertionError("Wrapper exited before listening:\n" + self.logpath.read_text())
            try:
                with socket.create_connection(("127.0.0.1", self.port), timeout=0.2):
                    return self
            except OSError:
                time.sleep(0.05)
        raise AssertionError("Wrapper did not listen in time:\n" + self.logpath.read_text())

    def assert_children_gone(self):
        pids = {int(file.read_text()) for file in self.pidfiles if file.exists()}
        for line in self.logpath.read_text().splitlines():
            if "Started downstream" in line and (match := re.search(r"\bpid=(\d+)\b", line)):
                pids.add(int(match[1]))
        for pid in pids:
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                check(True, "Reaped child")
            else:
                raise AssertionError(f"Child {pid} remains alive or zombie after wrapper exit")

    def stop(self, sig=signal.SIGTERM):
        if self.process.poll() is None:
            self.process.send_signal(sig)
        try:
            status = self.process.wait(timeout=8)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait()
            raise AssertionError("Graceful shutdown exceeded eight seconds")
        self.log.close()
        self.stdout.close()
        self.assert_children_gone()
        check(self.stdoutpath.read_bytes() == b"", "Protocol output/logging leaked onto stdout")
        return status


def priming_event(stream):
    lines = []
    while True:
        line = stream.readline()
        if line in (b"\n", b"\r\n", b""):
            break
        lines.append(line)
    check(any(line.startswith(b"retry:") for line in lines), "SSE priming missing")
    return next(line[3:].strip().decode() for line in lines if line.startswith(b"id:"))


def read_rpc(stream):
    data = []
    while True:
        line = stream.readline()
        if not line:
            raise AssertionError("Stream ended before response")
        if line.startswith(b"data:"):
            data.append(line[5:].strip())
        if line in (b"\n", b"\r\n"):
            if b"".join(data):
                return json.loads(b"\n".join(data))
            data = []


def close_socket(connection, response):
    if connection.sock:
        connection.sock.shutdown(socket.SHUT_RDWR)
    response.close()
    connection.close()


def fixture_events(wrapper, server="alpha"):
    file = wrapper.directory / (server + ".events")
    return [json.loads(line) for line in file.read_text().splitlines()] if file.exists() else []


def wait_for_fixture(wrapper, predicate):
    deadline = time.monotonic() + 3
    while time.monotonic() < deadline:
        found = next((e for e in fixture_events(wrapper) if predicate(e)), None)
        if found:
            return found
        time.sleep(0.01)
    raise AssertionError("Fixture did not observe expected request/cancellation promptly")


def begin_call(client, request_id, message, arguments=None):
    conn, response = client.raw("POST", json.dumps({"jsonrpc": "2.0", "id": request_id,
        "method": "tools/call", "params": {"name": "__mcp_alpha_echo__", "arguments":
                                             arguments if arguments is not None else {"message": message}}}))
    check(response.status == 200, "Pending call failed")
    priming_event(response)
    return conn, response


def dedicated_process_regression(wrapper):
    slow = Session(wrapper.port).initialize()
    fast = Session(wrapper.port).initialize()
    entries = slow.request("tools/list")["result"]["tools"]
    expected_names = {"__mcp_alpha_echo__", "alpha_Echo-Plain.v2", "alpha_environment",
                      "__mcp_beta_echo__", "beta_Echo-Plain.v2", "beta_environment"}
    check(len(entries) == len(expected_names) and {e["name"] for e in entries} == expected_names,
          "Dedicated workers changed the public tool catalog")
    pending = begin_call(slow, 500, "__hang__")
    try:
        started = wait_for_fixture(wrapper, lambda e: e.get("params", {}).get("arguments", {}).get("message") == "__hang__")
        args = {"message": "primary-stays-responsive"}
        check(fast.call("alpha_Echo-Plain.v2", args, timeout=3).get("result") ==
              result_for("alpha", "Echo-Plain.v2", args), "Primary blocked behind its own dedicated worker")
        slow.request("notifications/cancelled", {"requestId": 500}, notification=True)
        wait_for_fixture(wrapper, lambda e: e.get("method") == "notifications/cancelled" and
                         e.get("params", {}).get("requestId") == started["id"])
    finally:
        close_socket(*pending)
    slow.serial = 500
    check(slow.call("__mcp_alpha_echo__", {"message": "__exit__"}, timeout=3)["result"]["isError"],
          "Dedicated worker exit was not reported")
    check(slow.call("__mcp_alpha_echo__", {"message": "must-not-spill"}, timeout=3)["result"]["isError"],
          "Dedicated tool spilled onto primary")
    check(fast.call("alpha_Echo-Plain.v2", args, timeout=3).get("result") ==
          result_for("alpha", "Echo-Plain.v2", args), "Dedicated worker exit affected primary")
    slow.delete()
    fast.delete()


def backpressure_regression(wrapper, client, other, cancel):
    """Review section 5: real SIGSTOP, partial 131072-byte pipe write, 700/701."""
    pid = int(wrapper.pidfiles[0].read_text())
    label = "cancel" if cancel else "control"
    first_args = {"message": "backpressure-" + label, "padding": "x" * 131072,
                  "exact": EXACT_STRINGS}
    next_args = {"message": "survivor-" + label, "padding": "y" * 131072,
                 "exact": EXACT_STRINGS}
    opened = []
    os.kill(pid, signal.SIGSTOP)
    suspended = True
    try:
        deadline = time.monotonic() + 2
        while "T" not in subprocess.check_output(["ps", "-o", "stat=", "-p", str(pid)], text=True):
            if time.monotonic() >= deadline:
                raise AssertionError("Fixture did not suspend")
            time.sleep(0.01)
        active = begin_call(client, 700, first_args["message"], first_args)
        opened.append(active)
        # Much larger than the pipe capacity: the SDK must suspend partway through
        # its send. The SIGCONT fixture event below verifies bytes really did land.
        time.sleep(0.25)
        check(not any(e.get("params", {}).get("arguments") == first_args for e in fixture_events(wrapper)),
              "Suspended fixture unexpectedly consumed the large frame")
        if cancel:
            client.request("notifications/cancelled", {"requestId": 700}, notification=True)
        survivor = begin_call(client, 701, next_args["message"], next_args)
        opened.append(survivor)
        check(other.call("__mcp_beta_echo__", {"message": label})["result"] ==
              result_for("beta", "__mcp_echo__", {"message": label}), "Beta blocked behind pipe backpressure")
        time.sleep(0.1)
        started = time.monotonic()
        os.kill(pid, signal.SIGCONT)
        suspended = False
        resumed = wait_for_fixture(wrapper, lambda e: e.get("event") == "resumed-" + label)
        check(4096 < resumed["bufferedBytes"] < 131072, "Did not reproduce a partial large-frame write")
        if not cancel:
            response = read_rpc(active[1])
            check(response.get("id") == 700 and response.get("result") ==
                  result_for("alpha", "__mcp_echo__", first_args), "Backpressure positive control failed")
        response = read_rpc(survivor[1])
        check(response.get("id") == 701 and response.get("result") ==
              result_for("alpha", "__mcp_echo__", next_args), "Request 701 corrupted after partial-write cancellation")
        request = wait_for_fixture(wrapper, lambda e: e.get("params", {}).get("arguments") == first_args)
        if cancel:
            wait_for_fixture(wrapper, lambda e: e.get("method") == "notifications/cancelled" and
                             e.get("params", {}).get("requestId") == request["id"])
        later_args = {"message": "later-" + label, "exact": EXACT_STRINGS}
        client.serial = 701
        check(client.call("__mcp_alpha_echo__", later_args)["result"] ==
              result_for("alpha", "__mcp_echo__", later_args), "Later alpha call failed after backpressure")
        check(time.monotonic() - started < 3, "Backpressure recovery was not prompt")
    finally:
        if suspended:
            os.kill(pid, signal.SIGCONT)
        for conn, response in opened:
            close_socket(conn, response)


def stalled_frame_regression(wrapper, client):
    """A stalled frame must fail explicitly and leave no spinning SDK reader."""
    pid = int(wrapper.pidfiles[0].read_text())
    opened = []
    os.kill(pid, signal.SIGSTOP)
    try:
        started = time.monotonic()
        active = begin_call(client, 700, "stalled-frame", {"message": "stalled-frame", "padding": "x" * 131072})
        opened.append(active)
        time.sleep(0.25)
        client.request("notifications/cancelled", {"requestId": 700}, notification=True)
        survivor = begin_call(client, 701, "behind-stalled-frame")
        opened.append(survivor)
        response = read_rpc(survivor[1])
        elapsed = time.monotonic() - started
        check(4.5 <= elapsed < 7.5, f"Stalled frame did not fail within five-second bound: {elapsed:.2f}s")
        check(response.get("id") == 701 and response.get("result", {}).get("isError") is True,
              "Stalled frame did not fail the queued call explicitly")
        check("alpha" in response["result"]["content"][0]["text"], "Stalled frame error lacks source context")
        started = time.monotonic()
        client.serial = 701
        check(client.call("__mcp_alpha_echo__", {"message": "after-stalled-frame"})["result"]["isError"] is True,
              "Failed transport accepted a later frame")
        check(time.monotonic() - started < 1, "Later call hung on a failed transport")
        beta_args = {"message": "beta-after-stalled-frame"}
        check(client.call("__mcp_beta_echo__", beta_args)["result"] == result_for("beta", "__mcp_echo__", beta_args),
              "Frame deadline disconnected a healthy downstream")
        # Observe cumulative user + system CPU for this live wrapper, not ps's
        # instantaneous/lifetime %CPU or the test runner/fixture CPU. Keep alpha
        # suspended throughout so child exit cannot mask the receive-loop bug.
        def cpu_seconds():
            check(wrapper.process.poll() is None, "Wrapper exited before CPU observation")
            fields = subprocess.check_output(
                ["ps", "-o", "time=", "-p", str(wrapper.process.pid)], text=True).strip().split(":")
            return sum(float(value) * 60 ** index for index, value in enumerate(reversed(fields)))

        time.sleep(0.25)  # Allow terminal reader cleanup to settle after the failure.
        cpu_before = cpu_seconds()
        observed_from = time.monotonic()
        time.sleep(2)
        cpu_used = cpu_seconds() - cpu_before
        observed_for = time.monotonic() - observed_from
        print(f"Post-stall wrapper CPU: {cpu_used:.3f}s over {observed_for:.3f}s", flush=True)
        check(2 <= observed_for < 4, f"Post-stall CPU observation was not bounded: {observed_for:.3f}s")
        check(0 <= cpu_used < 0.2,
              f"Terminal reader did not settle: wrapper used {cpu_used:.3f}s CPU over {observed_for:.3f}s")
    finally:
        os.kill(pid, signal.SIGCONT)
        for conn, response in opened:
            close_socket(conn, response)


def cancellation_regressions(wrapper, client, other):
    opened = []
    try:
        active = begin_call(client, 700, "__hang__")
        opened.append(active)
        request = wait_for_fixture(wrapper, lambda e: e.get("params", {}).get("arguments", {}).get("message") == "__hang__")
        for request_id in (710, 711):
            opened.append(begin_call(client, request_id, "cancelled-queued-" + str(request_id)))
        survivor = begin_call(client, 720, "surviving-queued-call")
        opened.append(survivor)
        # Give the SDK handler tasks time to enter the queue while alpha is held.
        time.sleep(0.1)
        for request_id in (710, 711):
            client.request("notifications/cancelled", {"requestId": request_id}, notification=True)
        check("result" in other.call("__mcp_beta_echo__", {"message": "beta-during-alpha-hang"}),
              "Beta blocked behind hung alpha")
        started = time.monotonic()
        client.request("notifications/cancelled", {"requestId": 700}, notification=True)
        wait_for_fixture(wrapper, lambda e: e.get("method") == "notifications/cancelled"
                         and e.get("params", {}).get("requestId") == request["id"])
        response = read_rpc(survivor[1])
        check(response.get("id") == 720 and response.get("result") ==
              result_for("alpha", "__mcp_echo__", {"message": "surviving-queued-call"}),
              "Cancellation failed to release alpha or woke the wrong queued caller")
        client.serial = 700
        check("result" in client.call("__mcp_alpha_echo__", {"message": "after-cancel"}),
              "Request 701 failed after cancellation")
        check(time.monotonic() - started < 3, "Cancellation/next same-server call was not prompt")
        check(not any(e.get("params", {}).get("arguments", {}).get("message", "").startswith("cancelled-queued-")
                      for e in fixture_events(wrapper)), "Cancelled queued call reached downstream")
        # Exercise cancellation very near asynchronous SDK registration repeatedly.
        for index in range(8):
            pending = begin_call(client, 800 + index, "registration-race-" + str(index))
            opened.append(pending)
            client.request("notifications/cancelled", {"requestId": 800 + index}, notification=True)
        check("result" in client.call("__mcp_alpha_echo__", {"message": "after-registration-races"}),
              "Registration/cancellation race stranded alpha")
    finally:
        for conn, response in opened:
            close_socket(conn, response)


def timeout_regression(wrapper, client, other):
    timed = Session(wrapper.port)
    timed.session, timed.version, timed.serial = client.session, client.version, 2000
    previous_ids = {event["id"] for event in fixture_events(wrapper) if "id" in event}
    started = time.monotonic()
    with concurrent.futures.ThreadPoolExecutor(max_workers=1) as pool:
        future = pool.submit(timed.call, "__mcp_alpha_echo__", {"message": "__hang__"}, None, 68)
        wait_for_fixture(wrapper, lambda e: e.get("method") == "tools/call" and
                         e.get("params", {}).get("arguments", {}).get("message") == "__hang__" and
                         e["id"] not in previous_ids)
        check("result" in other.call("__mcp_beta_echo__", {"message": "beta-during-timeout"}), "Beta blocked during timeout")
        result = future.result(timeout=66)
    elapsed = time.monotonic() - started
    check(59 <= elapsed < 65, f"60-second timeout completed outside its bound: {elapsed:.2f}s")
    check(result.get("result", {}).get("isError") is True, "Timeout did not become useful tool error")
    check("alpha" in result["result"]["content"][0]["text"], "Timeout error lacks source context")
    check("result" in client.call("__mcp_alpha_echo__", {"message": "after-timeout"}), "Timeout poisoned healthy alpha")


def sse_disconnect_regressions(client):
    def open_get(last_id=None):
        headers = client.headers()
        if last_id:
            headers["Last-Event-ID"] = last_id
        # Socket teardown and actor cleanup can race the new HTTP request.
        deadline = time.monotonic() + 2
        while True:
            conn, stream = client.raw("GET", headers=headers)
            if stream.status != 409 or time.monotonic() >= deadline:
                break
            stream.read(); conn.close()
            time.sleep(0.01)
        check(stream.status == 200, f"GET reconnect failed: {stream.status}")
        return conn, stream, priming_event(stream)

    conn, stream, event_id = open_get()
    close_socket(conn, stream)
    # Fresh GET after disconnect must be accepted without Last-Event-ID.
    conn, stream, event_id = open_get()
    close_socket(conn, stream)
    conn, stream, resumed_id = open_get(event_id)
    close_socket(conn, stream)
    # A resumed stream's disconnect must release the same standalone slot.
    old_conn, old_stream, event_id = open_get()
    new_conn, new_stream, new_id = open_get(event_id)
    check(old_stream.read() == b"", "Resume did not finish the previous GET owner")
    close_socket(old_conn, old_stream)
    # Delayed teardown of the old owner must leave the replacement active.
    for _ in range(3):
        conn, response = client.raw("GET")
        check(response.status == 409, "Old teardown cleared the replacement GET stream")
        response.read(); conn.close()
        time.sleep(0.03)
    close_socket(new_conn, new_stream)
    conn, stream, _ = open_get(new_id)
    close_socket(conn, stream)
    return open_get()[:2]  # Leave one live for the existing DELETE regression.


def main():
    os.chdir(ROOT)
    subprocess.run([str(ROOT / "scripts/swift.sh"), "build"], check=True)
    binary_dir = subprocess.check_output([str(ROOT / "scripts/swift.sh"), "build", "--show-bin-path"], text=True).strip()
    binary = Path(binary_dir) / "mcp-http-wrapper"
    build = ROOT / ".build"
    with tempfile.TemporaryDirectory(prefix="integration-", dir=build) as temp:
        directory = Path(temp)
        running = []
        try:
            wrapper = Wrapper(binary, directory, "normal")
            running.append(wrapper)
            wrapper.ready()
            first = Session(wrapper.port).initialize()
            second = Session(wrapper.port).initialize()
            check(first.session != second.session, "HTTP sessions must have different IDs")
            expected = []
            for server in ("alpha", "beta"):
                exposed_names = {"__mcp_echo__": f"__mcp_{server}_echo__",
                                 "Echo-Plain.v2": f"{server}_Echo-Plain.v2", "environment": f"{server}_environment"}
                expected.extend({**tool, "name": exposed_names[tool["name"]]} for tool in tools_for(server))
            for client in (first, second):
                listed = client.request("tools/list", {})["result"]["tools"]
                check(listed == expected, "Tool names/schema/description/title/annotations/icons/_meta must be exact")
            args = {"message": "café ☃ $HOME; `printf no-shell`", "items": [{"value": 42}],
                    "options": {"nested": [1, True, None, {"literal": "unchanged"}], "exact": EXACT_STRINGS},
                    "data:;base64,SGVsbG8=": EXACT_STRINGS, "messageExact": EXACT_STRINGS[0]}
            meta = {"fixture/request": {"literal": "metadata", "exact": EXACT_STRINGS}, "data:;base64,SGVsbG8=": EXACT_STRINGS[5]}
            for server, client in (("alpha", first), ("beta", second)):
                response = client.call(f"__mcp_{server}_echo__", args, meta)
                check(response["result"] == result_for(server, "__mcp_echo__", args, meta), "Renamed tool/result round trip failed")
                native_name = "Echo-Plain.v2"
                exposed_name = f"{server}_{native_name}"
                response = client.call(exposed_name, args, meta)
                check(response["result"] == result_for(server, native_name, args, meta), "Ordinary tool round trip failed")
                response = client.call(exposed_name)
                check(response["result"] == result_for(server, native_name, None), "Omitted arguments changed")
                error_args = {"message": "tool-level error", "options": {"toolError": True}}
                check(client.call(exposed_name, error_args)["result"] == result_for(server, native_name, error_args), "isError was not preserved")
            environment = first.call("alpha_environment")["result"]["structuredContent"]
            check("WRAPPER_SECRET_SENTINEL" not in environment["environment"], "Wrapper environment leaked")
            check(environment["environment"]["EXPLICIT_VALUE"] == "explicit-fixture-value", "Configured env missing")
            check(environment["cwd"] == str(ROOT / "Fixtures"), "Relative cwd was not config-relative")
            # The SSE disconnect fix keeps socket reads enabled. Ordinary sequential
            # HTTP keep-alive requests must still work on one physical connection.
            conn = http.client.HTTPConnection("127.0.0.1", wrapper.port, timeout=8)
            for request_id in (4000, 4001, 4002):
                conn.request("POST", "/mcp", body=json.dumps({"jsonrpc": "2.0", "id": request_id,
                             "method": "tools/list", "params": {}}), headers=first.headers())
                response = conn.getresponse()
                check(response.status == 200, "Sequential HTTP keep-alive request failed")
                check(read_rpc(response)["result"]["tools"] == expected, "Keep-alive response corrupted")
                response.read()
            conn.close()
            for name in ("does_not_exist", "Echo-Plain.v2", "alpha_echo-plain.v2"):
                unknown = first.call(name, args)
                check(unknown.get("error", {}).get("code") == -32602, f"Unexpected routing for {name}")
                check(name in unknown["error"]["message"], "Unknown-tool error is not actionable")
            # Concurrent sessions/calls exercise sharing of both downstream clients.
            def concurrent_call(index):
                client = Session(wrapper.port)
                client.session = first.session if index % 2 else second.session
                # IDs must be unique among requests in flight in the same MCP session.
                client.serial = 1000 + index
                return client.call("__mcp_alpha_echo__" if index % 3 else "__mcp_beta_echo__", args)
            with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
                responses = list(pool.map(concurrent_call, range(24)))
            check(all(r.get("result", {}).get("structuredContent", {}).get("arguments") == args for r in responses), "Concurrent calls lost/corrupted arguments")
            cancellation_regressions(wrapper, first, second)
            for cancel in (False, True):
                pressured = Wrapper(binary, directory, "backpressure-" + str(cancel),
                                    modes={"alpha": "backpressure-cancel" if cancel else "backpressure-control"})
                running.append(pressured)
                pressured.ready()
                pressured_client = Session(pressured.port).initialize()
                backpressure_regression(pressured, pressured_client, pressured_client, cancel)
                pressured_client.delete()
                check(pressured.stop() == 0, "Backpressure wrapper shutdown failed")
            stalled = Wrapper(binary, directory, "stalled-frame")
            running.append(stalled)
            stalled.ready()
            stalled_client = Session(stalled.port).initialize()
            stalled_frame_regression(stalled, stalled_client)
            stalled_client.delete()
            check(stalled.stop() == 0, "Stalled-frame wrapper shutdown failed")
            timeout_regression(wrapper, first, second)
            stream_connection, stream = sse_disconnect_regressions(first)
            for method in ("POST", "GET", "DELETE"):
                headers = second.headers() | {"Origin": "https://untrusted.example"}
                body = json.dumps({"jsonrpc": "2.0", "id": 100, "method": "tools/list"}) if method == "POST" else None
                conn, response = second.raw(method, body, headers)
                check(response.status == 403, f"Invalid Origin accepted on {method}")
                response.read(); conn.close()
            headers = second.headers() | {"Host": "untrusted.example"}
            conn, response = second.raw("GET", headers=headers)
            check(response.status == 421, "Invalid Host accepted")
            response.read(); conn.close()
            # Body limit must work both with declared Content-Length and streaming chunked bodies.
            for chunked in (False, True):
                conn = http.client.HTTPConnection("127.0.0.1", wrapper.port, timeout=8)
                if chunked:
                    conn.request("POST", "/mcp", body=iter([b"x" * 65536] * 65), headers=second.headers(), encode_chunked=True)
                else:
                    conn.putrequest("POST", "/mcp")
                    for key, value in second.headers().items(): conn.putheader(key, value)
                    conn.putheader("Content-Length", str(4 * 1024 * 1024 + 1)); conn.endheaders()
                response = conn.getresponse()
                check(response.status == 413, "Oversized body was not rejected with 413")
                response.read(); conn.close()
            check(first.call("__mcp_alpha_echo__", {"message": "__protocol_error__"})["result"]["isError"], "Protocol error did not become tool error")
            check(first.call("__mcp_alpha_echo__", {"message": "__exit__"})["result"]["isError"], "Child exit did not become tool error")
            check("result" in second.call("__mcp_beta_echo__", args), "Healthy downstream stopped after another failed")
            first.delete()
            check(stream.read() == b"", "DELETE did not finish GET SSE")
            stream_connection.close()
            conn, response = first.raw("GET")
            check(response.status == 404, "Deleted session remained usable")
            response.read(); conn.close()
            second.delete()
            check(wrapper.stop() == 0, "SIGTERM exit was not clean")
            logs = wrapper.logpath.read_text()
            for secret in (args["message"], "must-not-reach-child-or-logs", "sensitive downstream payload"):
                check(secret not in logs, "Sensitive payload reached wrapper logs")
            isolated = Wrapper(binary, directory, "dedicated", alpha_tool_processes=[["__mcp_echo__"]])
            running.append(isolated)
            dedicated_process_regression(isolated.ready())
            check(isolated.stop() == 0, "Dedicated wrapper shutdown failed")
            check(sum("Started downstream" in line for line in isolated.logpath.read_text().splitlines()) == 3,
                  "Expected exactly two alpha processes and one beta process")
            for label, groups, modes, expected in (
                    ("unknown-dedicated-tool", [["missing"]], {}, "native tool 'missing'"),
                    ("dedicated-schema-mismatch", [["__mcp_echo__"]], {"alpha": "replica-mismatch"}, "same descriptor")):
                bad = Wrapper(binary, directory, label, modes=modes, alpha_tool_processes=groups)
                running.append(bad)
                check(bad.process.wait(timeout=12) != 0, f"{label} unexpectedly started")
                bad.stop()
                check(expected in bad.logpath.read_text(), f"{label} error lacks useful context")
            # Partial startup failures must name sources and reap already-started children.
            cases = [("duplicate", {"alpha": "collision"}, "Duplicate exposed name", False),
                     ("cursor", {"beta": "repeatedcursor"}, "beta", False),
                     ("invalidname", {"beta": "invalidname"}, "Invalid exposed tool name", False),
                     ("overlongname", {"beta": "overlongname"}, "Invalid exposed tool name", False),
                     ("initialization", {"beta": "failinit"}, "beta", False),
                     ("command", {}, "beta", True)]
            for label, modes, expected_error, broken in cases:
                bad = Wrapper(binary, directory, label, modes=modes, broken_command=broken,
                              beta_key="alpha_beta" if label == "duplicate" else "beta")
                running.append(bad)
                check(bad.process.wait(timeout=12) != 0, f"{label} unexpectedly started")
                bad.stop()
                check(expected_error in bad.logpath.read_text(), f"{label} error lacks useful source/context")
                if label == "duplicate":
                    sources = ("server 'alpha' tool 'beta_Echo-Plain.v2'", "server 'alpha_beta' tool 'Echo-Plain.v2'")
                    check(all(source in bad.logpath.read_text() for source in sources), "Collision must name both sources")
            # SIGINT and stubborn-child termination while an SSE stream remains open.
            stubborn = Wrapper(binary, directory, "sigint", modes={"beta": "ignoreterm"}, endpoint="/custom")
            running.append(stubborn)
            stubborn.ready()
            client = Session(stubborn.port, "/custom").initialize()
            conn, stream = client.raw("GET")
            check(stream.status == 200, "Custom endpoint SSE failed")
            check(stubborn.stop(signal.SIGINT) == 0, "SIGINT/stubborn child shutdown was not clean")
            conn.close()
            for argv, expected_error in [(["--port", "bad"], "--port"), (["--config", "nonexistent.json"], "Cannot read config"),
                                         (["--host", "0.0.0.0"], "--allow-remote"),
                                         (["--host", "0.0.0.0", "--allow-remote"], "authentication")]:
                result = subprocess.run([str(binary), *argv], capture_output=True, text=True, cwd=ROOT, timeout=8)
                check(result.returncode != 0 and expected_error in result.stderr, f"Invalid CLI/config was accepted: {argv}")
                check(result.stdout == "", "CLI error polluted stdout")
            help_result = subprocess.run([str(binary), "--help"], capture_output=True, text=True, timeout=8)
            check(help_result.returncode == 0 and "Usage:" in help_result.stdout, "--help failed")
        finally:
            for wrapper in running:
                if wrapper.process.poll() is None:
                    wrapper.stop()
    print(f"PASS: {CHECKS} real HTTP/stdio integration assertions")


if __name__ == "__main__":
    try:
        main()
    except (AssertionError, OSError, subprocess.SubprocessError) as error:
        print(f"FAIL: {error}", file=sys.stderr)
        sys.exit(1)
