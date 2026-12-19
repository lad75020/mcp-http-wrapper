# Independent review fix addendum

The first implementation passed its original tests, but independent review found four verified gaps. Fix all four; do not merely document them.

## 1. P1 cancellation must not permanently lock a downstream

`Downstream.bounded` currently puts a non-cancellation-aware SDK request and a sleeping timeout in the same throwing task group. External cancellation cancels the timer before it disconnects the client, leaving the operation suspended and the per-server serialization lock held. Reviewer reproduced a cancelled hung alpha request followed by request 701 receiving no response after 65 seconds while beta remained healthy.

Requirements:
- External cancellation must explicitly cancel the SDK pending request by ID (preferred for tool calls) or disconnect the client so the continuation resumes. Never depend on a cancelled timer for cleanup.
- Timeout must still release the pending request within the advertised bound.
- Make queued acquisition cancellation-aware; a cancelled queued caller must be removed and resumed, without corrupting FIFO ownership or waking the wrong caller. Handle cancellation/registration races.
- Preserve useful tool-error conversion and keep other downstreams usable. Prefer cancelling only the affected request so later calls on the same healthy downstream can succeed.
- Add a real integration regression using an unresponsive fixture call, `notifications/cancelled`, and a subsequent call that must complete promptly. Include a cancelled queued call if practical.

## 2. P2 arbitrary JSON strings must remain exact

SDK 0.12.1 `Value.init(from:)` converts strings that parse as data URLs into `.data`, then emits a canonicalized data URL. Reviewer verified `data:;base64,SGVsbG8=` became `data:text/plain;base64,SGVsbG8=` in a real call. This affects tool schemas, arguments, structuredContent, and metadata and violates exact forwarding.

Requirements:
- Add end-to-end tests with data-URL strings (including the exact value above) and strings resembling any internal escape sentinel in tool inputSchema const/enum/default fields, call arguments, structuredContent, tool/result/content `_meta`, descriptions and resource-link fields.
- Do not normalize these strings. Do not solve this by rejecting valid data URLs.
- Avoid SDK `Value` data-URL coercion at BOTH downstream stdio decoding and upstream HTTP server decoding/encoding. A reversible transport-level escaping layer plus lossless payload types is acceptable. It must not alter initialization or unrelated methods, must handle batch envelopes if supported, and must unescape exactly once on the wire.

## 3. P2 resource_link results must be lossless

The typed SDK `CallTool.Result` drops resource-link `_meta`, `size`, and `icons`, and any future unknown fields. Use a lossless JSON object/result representation for the proxied `tools/call` method instead of typed `CallTool.Result` where necessary. Custom SDK `Method` conformance can reuse method name `tools/call` and existing `CallTool.Parameters`.

Important SDK detail: `Client` first decodes responses into `AnyResponse`/`Value`, and `Server.TypedRequestHandler` converts custom results back into `Value`. A custom Codable type alone is therefore insufficient. Transport-level reversible escaping must protect strings through both conversions. `Value.string` encoding itself is lossless; only decoding performs data-URL coercion.

Requirements:
- Real fixture result must include a resource_link with `_meta`, `size`, `icons`, plus ordinary text/image/audio if useful. Assert exact upstream equality.
- Preserve arbitrary/future result fields as JSON, not just a hardcoded field list.
- Existing descriptions, schemas, annotations, icons, metadata, arguments, structuredContent, isError, and native error behavior must remain green.

## 4. P2 GET SSE disconnect must release the stream slot

The SDK retains `standaloneSSEContinuation` after an HTTP consumer disconnects, so a replacement GET returns 409. Reviewer reproduced this. The current integration only tests DELETE closure.

Requirements:
- Implement identity-safe standalone GET cleanup. An old stream's teardown must never clear a replacement stream.
- The SDK actor has no public cleanup API. A scoped vendored adaptation of `StatefulHTTPServerTransport` is acceptable (retain Apache notice); add a monotonically increasing generation/token and `AsyncThrowingStream.Continuation.onTermination` cleanup guarded by that token. Also cover resumed standalone streams. Do not use reflection or global session replacement.
- Add real integration tests: open GET/consume priming/close socket, then reopen without Last-Event-ID and verify 200; repeat with Last-Event-ID resume where practical; verify old teardown cannot kill a replacement; keep DELETE behavior green.

## 5. P1 follow-up: preserve stdio framing under cancellation/backpressure

Focused re-review confirmed findings 1–4 resolved, but reproduced a new partial-write bug. SDK `cancelRequest` resumes the pending response before sending its cancellation notification. `ToolPayloadTransport.send` is actor-reentrant across `await base.send`, so the notification and later requests can interleave with an unfinished JSON line. With a suspended fixture and 131072-byte padding, request 700 was cancelled, request 701 failed after resume, and subsequent alpha calls failed. The no-cancellation control succeeded.

Requirements:
- Serialize every COMPLETE outbound stdio frame across all suspension points, including SDK-generated cancellation notifications and sends whose response continuation was already cancelled. Do not rely on the Downstream per-call lock, because SDK cancellation sends occur outside it.
- Never interrupt/interleave an already-partial frame. A dedicated outbound serializer around the base transport is acceptable. Preserve cancellation registration handling and do not drop the cancellation notification merely because the response continuation completed.
- If a frame cannot finish within a bounded interval, disconnect the base transport so the active send and subsequent calls fail explicitly rather than hanging or corrupting later frames. Ensure timeout cleanup itself is cancellation-safe.
- Add a real integration backpressure regression matching the review: suspend a fixture, send a large request that partially fills the pipe, cancel it, queue a second request, resume the fixture, and verify exact successful round trips for the surviving request and a later request. Keep a no-cancellation positive control. Other downstreams must remain usable.
- Do not weaken existing active/queued cancellation, exact JSON, resource-link, SSE, timeout, or shutdown tests.

## 6. P2 follow-up: terminate the SDK receive loop on fatal EOF

The section 5 runtime reproduction now passes, including the five-second poisoned-transport behavior. However, reviewer measured approximately 98.6% CPU after the stalled-frame failure. `OutboundFrameTransport.fail` disconnects the base transport, its receive stream finishes normally, and `ToolPayloadTransport` forwards normal completion. SDK 0.12.1's Client outer loop repeatedly calls `receive()` on that finished stream.

Requirements:
- Unexpected/fatal normal EOF must finish the ToolPayloadTransport receive stream with a terminal error (for example `MCPError.connectionClosed`) so the SDK Client breaks its receive loop. Intentional client/transport shutdown must remain clean.
- Do not await the reader task from itself. Preserve normal initialization, active calls, cancellation, framing, and explicit shutdown behavior.
- Extend the real stalled-frame regression to verify terminal reader cleanup and negligible wrapper CPU consumption after the failure, using a bounded before/after CPU-time observation rather than a single instantaneous percentage. Keep the existing explicit-send failure assertions.
- Re-run every previous test and integration case.

## Verification

Run normal `swift build`, `swift test`, `scripts/integration.sh`, and `swift build -c release`. All previous and new checks must pass. Inspect final status/diff scope. Do not commit, edit dependency checkouts as a solution, manually compile dependencies, or modify files outside this repository.
