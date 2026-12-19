#!/usr/bin/env python3
"""Launch and quit a freshly packaged accessory twice using an isolated home.

Usage: python3 -B scripts/menu-relaunch-smoke.py '/path/to/test/MCP Wrapper.app'
Pass only a candidate in this checkout's .build/menu-bundles, never an installed app.
"""
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import time

from integration import ROOT, Session, free_port

APP_LIFECYCLE = r'''
import AppKit
let expected = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL.path
let matches = NSRunningApplication.runningApplications(withBundleIdentifier: "com.mcp-http-wrapper.menu")
    .filter { $0.bundleURL?.standardizedFileURL.path == expected && !$0.isTerminated }
let action = CommandLine.arguments[2]
if action == "quit", matches.isEmpty { exit(0) }
guard matches.count == 1, let app = matches.first else { exit(1) }
if action == "quit" {
    guard app.terminate() else { exit(2) }
    let deadline = Date().addingTimeInterval(8)
    while !app.isTerminated && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
    if !app.isTerminated { exit(3) }
} else {
    guard app.isFinishedLaunching, app.activationPolicy == .accessory else { exit(4) }
    print(app.processIdentifier)
}
'''


def wait_for(body, explanation, seconds=10):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        value = body()
        if value:
            return value
        time.sleep(0.05)
    raise AssertionError(f"Timed out: {explanation}")


def lifecycle(app, action, check=True):
    return subprocess.run(["/usr/bin/swift", "-e", APP_LIFECYCLE, str(app), action],
                          check=check, capture_output=True, text=True, timeout=30)


def snapshot(home):
    for path in (home / "Library" / "Caches").glob("mcp-wrapper-run-*/status.json"):
        try:
            value = json.loads(path.read_text())
        except FileNotFoundError:
            continue
        if value["ready"]:
            return value
    return None


def run(app, home, port, endpoint):
    subprocess.run(["/usr/bin/open", "-gj", "-n", "--env", f"CFFIXED_USER_HOME={home}",
                    "--env", f"HOME={home}", str(app)], check=True, timeout=10)
    try:
        receipt = wait_for(lambda: snapshot(home), "owned loopback service readiness")
        gui = lifecycle(app, "pid").stdout.strip()
        actual_parent = subprocess.check_output(["/bin/ps", "-p", str(receipt["pid"]), "-o", "ppid="], text=True)
        assert actual_parent.strip() == gui, "The restored service is not a child of the candidate app"
        rows = {row["lane"]: row for row in receipt["pools"]}
        assert rows["general"]["maxWorkers"] == 2 and rows["dedicated-1"]["maxWorkers"] == 1
        assert all(row["queueLimit"] == 9 for row in rows.values())
        client = Session(port, endpoint).initialize()
        answer = client.call("__mcp_alpha_echo__", {"message": "packaged-relaunch"})["result"]
        assert answer["structuredContent"]["arguments"]["message"] == "packaged-relaunch"
        client.delete()
        return receipt["pid"]
    finally:
        lifecycle(app, "quit")
        assert not snapshot(home), "Owned wrapper status survived a normal app quit"


def main():
    app = Path(sys.argv[1]).resolve(strict=True)
    if (ROOT / ".build" / "menu-bundles").resolve() not in app.parents:
        raise ValueError("Pass an isolated .app packaged in this checkout; never an installed app.")
    with tempfile.TemporaryDirectory(prefix="menu-relaunch-", dir=ROOT / ".build") as temporary:
        home = Path(temporary)
        settings = home / "Library" / "Application Support" / "com.mcp-http-wrapper.menu" / "launch-settings.json"
        settings.parent.mkdir(parents=True, mode=0o700)
        config = home / "test.json"
        config.write_text(json.dumps({"mcpServers": {"alpha": {
            "command": sys.executable, "args": ["-B", "alpha_server.py"], "cwd": str(ROOT / "Fixtures"),
            "maxProcesses": 3, "queueLimit": 9, "toolProcesses": [["Echo-Plain.v2"]],
        }}}))
        port, endpoint = free_port(), "/relaunch-fixture"
        settings.write_text(json.dumps({"port": str(port), "endpoint": endpoint, "configPath": str(config),
                                        "configDigest": hashlib.sha256(config.read_bytes()).hexdigest()}))
        settings.chmod(0o600)
        stored = json.loads(settings.read_text())
        first = run(app, home, port, endpoint)
        assert json.loads(settings.read_text()) == stored, "Quit changed the saved selection or startup consent"
        second = run(app, home, port, endpoint)
        assert first != second, "Relaunch did not start a fresh service"
        print("PASS: packaged menu app restored its private settings, served genuine MCP HTTP on the saved port/path, and quit cleanly twice")


if __name__ == "__main__":
    main()
