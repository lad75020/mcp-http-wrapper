# mcp-http-wrapper

A Swift executable that launches configured stdio MCP servers and exposes their
tools through one stateful Streamable HTTP MCP endpoint. It uses the official
MCP Swift SDK, pinned to **0.12.1**, with a SwiftNIO HTTP adapter. The default
endpoint is `http://127.0.0.1:3000/mcp`.

## Requirements and verification

- macOS 13 or later and Swift 6.1 or later.
- Each configured server's executable and its own runtime dependencies.
- Python 3 for the included dependency-free fixture servers and integration test.
- Network access to resolve SwiftPM dependencies on the first build; the HTTP
  integration scenarios themselves use only local processes and loopback HTTP.

From the repository root:

```sh
swift build
swift test
scripts/integration.sh
swift build -c release
```

`scripts/swift.sh build` and `scripts/swift.sh test` are normal SwiftPM commands
with the native SwiftPM build engine selected and caches/temp files directed to
`.build/`. They are useful where the toolchain's default external build service
is unavailable. The integration script uses this helper, builds the executable,
and tests real HTTP sessions against two real stdio fixture processes. It checks
pagination, metadata and argument round trips, concurrent clients, security
validation, body limits, failures, and subprocess cleanup. Regressions include
exact data-URL/sentinel strings, lossless resource links and future fields, active
and queued cancellation, partial stdio writes under cancellation/backpressure
(plus a no-cancellation control), stalled-frame failure, the full 60-second call timeout, and standalone SSE
disconnect/resume ownership. No third-party Python
packages are needed. SwiftPM artifacts and temporary integration files stay in
`.build/`.

## Configuration and running

Copy the included example to the default config path:

```sh
cp mcp-config.example.json mcp-config.json
scripts/swift.sh build
.build/debug/mcp-http-wrapper --config mcp-config.json
```

The example runs both local fixtures:

```json
{
  "mcpServers": {
    "alpha": {
      "command": "python3",
      "args": ["-B", "alpha_server.py"],
      "env": {"LANG": "en_US.UTF-8"},
      "cwd": "Fixtures"
    },
    "beta": {
      "command": "python3",
      "args": ["-B", "beta_server.py"],
      "env": {},
      "cwd": "Fixtures"
    }
  }
}
```

Replace these entries with your own servers. `command` is a required nonempty
string; `args` defaults to `[]`, `env` defaults to `{}`, and `cwd` is optional.
Relative working directories resolve against the config file's directory.
Without `cwd`, children inherit the wrapper's working directory. Bare commands
are resolved through the child's `PATH`; absolute executable paths are useful
for predictable deployment. Commands and arguments are passed directly to
`Process`, with no shell expansion of `$VARIABLE`, `~`, pipes, or substitutions.

The only top-level field is `mcpServers`. Empty configurations/names, unknown
server fields, wrong value types, invalid environment names, NUL characters,
and nonexistent working directories are rejected with an error on stderr and
a nonzero exit status. Environment values must be strings.

### Dedicated processes for selected tools

Optional `toolProcesses` is an array of up to eight nonempty arrays of exact,
case-sensitive **native** tool names. Each inner array starts one additional
instance with the same command, arguments, environment and working directory.
A tool can appear in at most one group. Use `[]` or omit this field to keep a
single process. For GBrain, merge `"toolProcesses": [["run_doctor"]]` into the
existing `gbrain` entry, or use the standalone `mcp-http-wrapper.json` example
with `--config mcp-http-wrapper.json` and `gbrain` on `PATH`.

Unlisted tools run on the primary process. The wrapper lists tools only once,
under their existing public names. Startup refuses unknown or ambiguous routed
tools and refuses a dedicated instance whose routed descriptor does not match
the primary's. If a running dedicated process fails, its tools return errors;
they do not fall back to the primary. This is static routing, not load balancing
or a permission boundary: use it only for tools that do not depend on state in
the primary process, and budget for each instance's resource use.

## Tool naming and preservation

Every exposed tool name includes its configured server key. Ordinary names use
`<server>_<native-name>`. A native name of the exact form
`__mcp_<nonempty name>__` uses `__mcp_<server>_<name>__`. The wrapper preserves
case and spelling and sends the original native name to the downstream server.

| Server key | Native name | Exposed name |
| --- | --- | --- |
| `alpha` | `__mcp_echo__` | `__mcp_alpha_echo__` |
| `beta` | `__mcp_echo__` | `__mcp_beta_echo__` |
| `alpha` | `echo` | `alpha_echo` |
| `beta` | `echo` | `beta_echo` |
| `Alpha-2.test` | `Echo-Plain.v2` | `Alpha-2.test_Echo-Plain.v2` |
| `Alpha-2.test` | `__mcp_echo__` | `__mcp_Alpha-2.test_echo__` |
| `alpha` | `prefix__mcp_echo__` | `alpha_prefix__mcp_echo__` |
| `alpha` | `__mcp___` (empty inner name) | `alpha___mcp___` |
| `xcode` | `RunSomeTests` | `xcode_RunSomeTests` |

Server keys and native names must be nonempty. Every exposed name must contain
1–128 ASCII letters, digits, `_`, `-`, or `.`, including the server key and
delimiters. Invalid or overlong names fail startup with the source server and
tool in the error. A collision, such as `alpha` / `beta_echo` and `alpha_beta` /
`echo`, fails startup and identifies both sources.

**Breaking change for ordinary tool names.** Refresh the client's tool list and
update saved tool references, allowlists, and direct `tools/call` requests to use
the qualified names. The wrapper provides no compatibility aliases. Special
names keep their existing exposed format.

Descriptions, input/output schemas, titles, annotations, icons, and tool `_meta`
are preserved exactly. A scoped transport layer protects arbitrary JSON strings
from the pinned SDK's data-URL coercion. Calls restore the native name and
forward arguments and request `_meta`. Results preserve content (including
content metadata), `structuredContent`, `isError`, and result `_meta`. Tool-call
results remain JSON objects, preserving resource-link `_meta`, `size`, `icons`,
and future fields and content types.

## CLI and HTTP clients

| Option | Default | Meaning |
| --- | --- | --- |
| `--config <path>` | `mcp-config.json` | JSON configuration file |
| `--host <address>` | `127.0.0.1` | `127.0.0.1`, `localhost`, or `::1` |
| `--port <number>` | `3000` | Integer from 1 to 65535 |
| `--endpoint <path>` | `/mcp` | Absolute HTTP path without whitespace, query, or fragment |
| `--allow-remote` | off | Acknowledges remote intent; remote binding is still refused because authentication is not implemented |
| `--help` | | Print usage and exit |

In an MCP client, select **Streamable HTTP** and set the URL to
`http://127.0.0.1:3000/mcp` (or your configured loopback endpoint). Clients that
use URL-based JSON entries commonly accept:

```json
{"mcpServers":{"wrapped":{"url":"http://127.0.0.1:3000/mcp"}}}
```

The client's exact configuration format may differ. For direct HTTP clients,
POST a JSON-RPC `initialize` request with `Content-Type: application/json` and
`Accept: application/json, text/event-stream`. Save the returned `Mcp-Session-Id`,
send `notifications/initialized`, then include that session header and the
negotiated `MCP-Protocol-Version` on subsequent requests. Parse POST responses as
SSE when their content type is `text/event-stream`. GET opens the session's SSE
stream; DELETE closes the session and its streams. The integration script
contains a complete standard-library Python client. Sessions idle for more
than one hour are expired by a periodic cleanup task.

## Lifecycle and failures

All children initialize and finish paginated tool discovery before the HTTP
listener starts. Repeated pagination cursors fail startup. A launch,
initialization, discovery, collision, or bind failure exits nonzero and cleans
up started children. Downstream initialization and each `tools/list` page have
their own 30-second timeout. Tool calls have a 60-second timeout, except the exact
native tool `RunSomeTests` on the exact configured server key `xcode`, which has
a 180-second timeout. A call to `xcode_RunSomeTests` uses that timeout after
routing resolves the case-sensitive server key and native name. Initialization/discovery timeouts
disconnect that downstream client. Tool-call timeouts and external cancellation
cancel only the affected SDK request, releasing serialization ownership so later
calls can use the same healthy downstream. Cancelled queued calls leave the queue.
For diagnosis, set `MCP_WRAPPER_TRACE_LATENCY=1` in the wrapper's environment.
Its stderr then records the tool name, queue depth, active tool at arrival (if
any), queue wait, downstream round trip, and outcome. Arguments and results are
not logged. The downstream duration includes stdio and SDK handling; it does
not isolate database execution. Tracing is off by default.
Every outbound stdio frame, including cancellation notifications, is serialized
until its newline is fully written. Caller cancellation does not interrupt an
accepted frame. A frame that cannot finish within five seconds fails and
disconnects that transport; queued and subsequent sends fail explicitly, while
other downstreams remain available. Restart the wrapper to reconnect it.

HTTP sessions share the same running downstream processes and immutable routing
snapshot. Calls to each process are serialized; different processes can run
concurrently. Unknown exposed names return JSON-RPC invalid params
(`-32602`). Downstream protocol/transport failures become `isError: true` tool
results with source context while other downstreams remain available. Native
tool error results pass through unchanged.

SIGINT and SIGTERM close HTTP sessions/connections, disconnect clients, close
pipes, and terminate/reap children. Children get up to two seconds to terminate
before SIGKILL. Logs go to stderr; normal operation leaves stdout empty.

## Security and limitations

- Loopback binding and the SDK's localhost Host/Origin validation are enforced.
  Non-loopback binding is refused even with `--allow-remote`. There is no built-in
  authentication or TLS. Access from another machine requires a separately
  configured, authenticated reverse proxy; preserve an allowed loopback Host
  and configure browser origins deliberately.
- Request bodies are capped at 4 MiB, including chunked requests; larger bodies
  receive HTTP 413 and the connection closes.
- Child environments inherit only `PATH`, `HOME`, `USER`, `LANG`, `LC_ALL`,
  `TERM`, `SHELL`, `TMPDIR`, and `XDG_*`, plus explicit configured `env` values.
  Explicit overrides take precedence. Protect configs that contain credentials.
- Tool arguments/results, authorization headers, and environment values are not
  logged. Child stderr is drained asynchronously and logged only as a redacted
  byte count because arbitrary child output can contain secrets.
- Configured programs run with your user privileges; use trusted servers and
  configs. Cleanup owns the direct child processes, not arbitrary grandchildren
  that those programs might create.
- This wrapper proxies **tools only**. It does not proxy downstream resources,
  prompts, subscriptions, server-initiated sampling/elicitation, or tool-change
  notifications. The startup tool snapshot stays fixed until restart. There is
  no automatic child restart or persistent HTTP session/SSE replay store. The SDK's
  in-memory SSE replay state is lost when the wrapper exits.
- The body cap does not cap downstream output or the number of HTTP sessions.
  Run behind appropriate access and resource controls for your environment.

The project is MIT licensed; SDK-derived adapter code retains the Apache 2.0
notice in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
