import Foundation
import Logging
import MCP

/// Serializes complete stdio sends, including SDK notifications sent after the
/// response continuation has already completed. Actor isolation alone does not
/// protect a frame across StdioTransport.send's backpressure suspension points.
actor OutboundFrameTransport: Transport {
    nonisolated let logger = Logger(label: "wrapper.outbound-frame", factory: { _ in SwiftLogNoOpLogHandler() })
    private let base: any Transport
    private let frameTimeout: Duration
    private var stream = AsyncThrowingStream<Data, Error> { $0.finish() }
    private struct Frame {
        let id = UUID()
        let data: Data
        let sendBy: ContinuousClock.Instant?
        let continuation: CheckedContinuation<Void, Error>
    }
    private struct Active {
        let frame: Frame
        let writer: Task<Void, Never>
        let deadline: Task<Void, Never>
    }
    private var queue: [Frame] = []
    private var active: Active?
    private var failure: (any Error)?
    private var disconnecting: Task<Void, Never>?
    private var failedWriter: Task<Void, Never>?

    init(_ base: any Transport, frameTimeout: Duration = .seconds(5)) {
        self.base = base
        self.frameTimeout = frameTimeout
    }

    func connect() async throws {
        if let failure { throw failure }
        try await base.connect()
        stream = await base.receive()
        if let failure {
            await base.disconnect()
            throw failure
        }
    }

    func receive() -> AsyncThrowingStream<Data, Error> { stream }

    func isHealthy() -> Bool { failure == nil }

    func send(_ data: Data) async throws { try await send(data, sendBy: nil) }

    func send(_ data: Data, sendBy: ContinuousClock.Instant?) async throws {
        if let failure { throw failure }
        // Once accepted, a frame must finish even if its caller is cancelled.
        // Neither the writer nor its deadline inherits the caller's cancellation.
        try await withCheckedThrowingContinuation { continuation in
            queue.append(Frame(data: data, sendBy: sendBy, continuation: continuation))
            startNext()
        }
    }

    private func startNext() {
        guard active == nil, failure == nil, !queue.isEmpty else { return }
        while let deadline = queue.first?.sendBy, deadline <= .now {
            queue.removeFirst().continuation.resume(throwing: PoolError.expired)
        }
        guard !queue.isEmpty else { return }
        let frame = queue.removeFirst()
        let writer = Task {
            do {
                try await base.send(frame.data)
                self.didSend(frame.id)
            } catch {
                await self.fail(error)
            }
        }
        let deadline = Task {
            do { try await Task.sleep(for: frameTimeout) }
            catch { return }
            guard active?.frame.id == frame.id else { return }
            await fail(WrapperError("Downstream stdio frame could not finish within \(frameTimeout)."))
        }
        active = Active(frame: frame, writer: writer, deadline: deadline)
    }

    private func didSend(_ id: UUID) {
        guard let current = active, current.frame.id == id else { return }
        active = nil
        current.deadline.cancel()
        current.frame.continuation.resume()
        startNext()
    }

    private func fail(_ error: any Error) async {
        guard failure == nil else {
            await disconnecting?.value
            return
        }
        // Poison the connection BEFORE any suspension or waking callers. No new
        // frame may follow a failed/partial one, even while disconnect is running.
        failure = error
        let current = active
        active = nil
        let waiting = queue
        queue.removeAll()
        current?.deadline.cancel()
        // SDK disconnect alone does not stop its write loop. Cancelling our own
        // writer interrupts its retry sleep; this is safe only after poisoning.
        current?.writer.cancel()
        failedWriter = current?.writer
        let disconnecting = Task { await base.disconnect() }
        self.disconnecting = disconnecting
        current?.frame.continuation.resume(throwing: error)
        for frame in waiting { frame.continuation.resume(throwing: error) }
        await disconnecting.value
    }

    func disconnect() async {
        await fail(WrapperError("Downstream stdio transport disconnected."))
        // The SDK writer may still be leaving its retry loop. The process owner
        // can close the borrowed file descriptors only after that loop exits.
        await failedWriter?.value
        failedWriter = nil
    }
}
