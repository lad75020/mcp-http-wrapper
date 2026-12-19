"""Dependency-free newline JSON-RPC fixtures. Never imports a network library."""
import json
import os
import signal
import sys
import time
from pathlib import Path


EXACT_STRINGS = [
    "data:;base64,SGVsbG8=", "data:text/plain;base64,SGVsbG8=",
    "data:application/octet-stream;base64,AA==", "data:,Hello%20world",
    "__mcp_http_wrapper_string__:", "__mcp_http_wrapper_string__:data:;base64,SGVsbG8=",
    "__mcp_http_wrapper_string__:__mcp_http_wrapper_string__:literal",
]

def tools_for(server):
    schema = {
        "$schema": "https://json-schema.org/draft/2020-12/schema",
        "type": "object",
        "$defs": {"item": {"type": "object", "properties": {"value": {"type": "integer"}}, "required": ["value"]}},
        "properties": {
            "message": {"type": "string", "description": "Literal text, including Unicode and shell characters"},
            "items": {"type": "array", "items": {"$ref": "#/$defs/item"}},
            "options": {"type": "object", "additionalProperties": True},
            "exact": {"const": EXACT_STRINGS[0], "enum": EXACT_STRINGS, "default": EXACT_STRINGS[5]},
        },
        "required": ["message"], "additionalProperties": False,
    }
    output_schema = {"type": "object", "properties": {"server": {"const": server}, "nativeName": {"type": "string"},
                     "arguments": {"type": ["object", "null"]}}, "required": ["server", "nativeName", "arguments"]}
    result = []
    for name in ["__mcp_echo__", "Echo-Plain.v2", "environment"]:
        result.append({
            "name": name, "title": f"{server} {name} title",
            "description": f"{server}: exact description for {name}.\n  Preserve indentation, punctuation & Unicode: café.",
            "inputSchema": schema, "outputSchema": output_schema,
            "annotations": {"title": "Fixture annotation", "readOnlyHint": True, "destructiveHint": False,
                            "idempotentHint": True, "openWorldHint": False},
            "icons": [{"src": "data:image/png;base64,AA==", "mimeType": "image/png", "sizes": ["16x16", "32x32"]}],
            "_meta": {"fixture/server": server, "nested": {"flags": [True, 2, "literal"]}},
        })
    result[0]["description"] = EXACT_STRINGS[0]
    result[1]["description"] = EXACT_STRINGS[5]
    for tool in result:
        tool["_meta"]["exact"] = EXACT_STRINGS
        tool["outputSchema"]["properties"]["exact"] = {"const": EXACT_STRINGS[0], "enum": EXACT_STRINGS}
    return result


def result_for(server, name, arguments, meta=None):
    return {
        "content": [
            {"type": "text", "text": json.dumps(arguments, ensure_ascii=False, sort_keys=True),
             "annotations": {"audience": ["user"], "priority": 0.5}, "_meta": {"content": {"server": server}, "exact": EXACT_STRINGS}},
            {"type": "image", "data": "AA==", "mimeType": "image/png", "_meta": {"image": True, "exact": EXACT_STRINGS}},
            {"type": "audio", "data": "AA==", "mimeType": "audio/wav", "_meta": {"exact": EXACT_STRINGS}},
            {"type": "text", "text": EXACT_STRINGS[0], "_meta": {"exact": EXACT_STRINGS}},
            {"type": "resource_link", "uri": EXACT_STRINGS[0], "name": EXACT_STRINGS[5],
             "title": EXACT_STRINGS[0], "description": EXACT_STRINGS[0], "mimeType": "text/plain",
             "size": 1234567, "icons": [{"src": EXACT_STRINGS[0], "mimeType": "image/png", "sizes": ["16x16"], "futureIcon": EXACT_STRINGS}],
             "_meta": {"exact": EXACT_STRINGS}, "futureLink": {"exact": EXACT_STRINGS}},
            {"type": "future_content_type", "futureContent": {"exact": EXACT_STRINGS}},
        ],
        "structuredContent": {"server": server, "nativeName": name, "arguments": arguments, "exact": EXACT_STRINGS},
        "isError": bool(arguments and arguments.get("options", {}).get("toolError")),
        "_meta": {"fixture/result": server, "nested": {"received": arguments, "requestMeta": meta}, "exact": EXACT_STRINGS},
        "futureResult": {"exact": EXACT_STRINGS, "nested": [None, True, 42, {"unknown": "kept"}]},
    }


def run(server):
    mode = os.environ.get("FIXTURE_MODE", "normal")
    if mode.startswith("backpressure-"):
        # Observe the actual unread pipe bytes before consuming any on resume.
        # This proves the integration exercised a partial write, not just a
        # cancelled queued call or a request already fully delivered to stdin.
        import array
        import fcntl
        import termios
        def resumed(_signal, _frame):
            buffered = array.array("i", [0])
            fcntl.ioctl(sys.stdin.fileno(), termios.FIONREAD, buffered, True)
            with Path(os.environ["FIXTURE_EVENTS_FILE"]).open("a") as events:
                events.write(json.dumps({"event": "resumed-" + mode.removeprefix("backpressure-"),
                                         "bufferedBytes": buffered[0]}) + "\n")
        signal.signal(signal.SIGCONT, resumed)
    if mode == "ignoreterm":
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
    pid_file = os.environ.get("FIXTURE_PID_FILE")
    is_replica = bool(pid_file and Path(pid_file).exists())
    if pid_file:
        Path(pid_file).write_text(str(os.getpid()))
    print(f"Fixture {server} started", file=sys.stderr, flush=True)
    tools = tools_for(server)
    if mode == "replica-mismatch" and is_replica:
        tools[0]["description"] = "Different descriptor on replica"
    if mode == "collision":
        tools[1]["name"] = "beta_Echo-Plain.v2"
    if mode == "invalidname":
        tools[0]["name"] = "invalid tool name"
    if mode == "overlongname":
        tools[1]["name"] = "a" * 124
    for line in sys.stdin:
        message = json.loads(line)
        if os.environ.get("FIXTURE_EVENTS_FILE"):
            with Path(os.environ["FIXTURE_EVENTS_FILE"]).open("a") as events:
                events.write(json.dumps(message) + "\n")
        if "id" not in message:
            continue
        method = message["method"]
        params = message.get("params", {})
        error = None
        if method == "initialize":
            if mode == "hanginit":
                time.sleep(60)
            if mode == "slow-discovery":
                time.sleep(17)
            if mode == "failinit":
                error = {"code": -32603, "message": "Fixture refuses initialization"}
            result = {"protocolVersion": params["protocolVersion"], "capabilities": {"tools": {}},
                      "serverInfo": {"name": server, "version": "1.0.0"}}
        elif method == "tools/list":
            cursor = params.get("cursor")
            if mode == "slow-discovery" and cursor == "third":
                time.sleep(17)
            if mode == "repeatedcursor":
                result = {"tools": tools[:1], "nextCursor": "same"}
            elif cursor is None:
                result = {"tools": tools[:1], "nextCursor": "second"}
            elif cursor == "second":
                result = {"tools": [], "nextCursor": "third"}
            else:
                result = {"tools": tools[1:]}
        elif method == "tools/call":
            name = params["name"]
            arguments = params.get("arguments")
            if arguments and arguments.get("message") == "__hang__":
                # Ignore this request but keep reading, including cancellations and later calls.
                continue
            if arguments and arguments.get("message") == "__exit__":
                os._exit(7)
            if arguments and arguments.get("message") == "__protocol_error__":
                error = {"code": -32603, "message": "sensitive downstream payload must not appear in wrapper logs"}
            if name == "environment":
                result = {"content": [], "structuredContent": {"environment": dict(os.environ), "cwd": os.getcwd()}}
            else:
                result = result_for(server, name, arguments, params.get("_meta"))
        elif method == "ping":
            result = {}
        else:
            result = {}
            error = {"code": -32601, "message": "Unknown method"}
        response = {"jsonrpc": "2.0", "id": message["id"]}
        response["error" if error else "result"] = error if error else result
        # Exercise real SDK batch response decoding on one downstream as well.
        envelope = [response] if server == "beta" and method in ("tools/list", "tools/call") else response
        print(json.dumps(envelope, ensure_ascii=False), flush=True)
