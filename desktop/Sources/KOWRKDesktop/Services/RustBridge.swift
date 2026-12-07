import Foundation
import KowrkCore

final class RustBridge {
    private final class Receiver {
        let output: AsyncStream<Data>.Continuation
        init(_ output: AsyncStream<Data>.Continuation) { self.output = output }
    }

    let events: AsyncStream<Data>
    private let receiver: Unmanaged<Receiver>
    private let handle: UnsafeMutableRawPointer?

    init() {
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        events = stream
        receiver = .passRetained(Receiver(continuation))
        handle = kowrk_start({ context, bytes, length in
            guard let context, let bytes else { return }
            let receiver = Unmanaged<Receiver>.fromOpaque(context).takeUnretainedValue()
            receiver.output.yield(Data(bytes: bytes, count: length))
        }, receiver.toOpaque())
        if handle == nil { continuation.finish() }
    }

    var available: Bool { handle != nil }

    @discardableResult
    func send(_ command: Command) -> Bool {
        guard let handle, let data = try? JSONEncoder().encode(command) else { return false }
        return data.withUnsafeBytes { buffer in
            kowrk_command(handle, buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count)
        }
    }

    deinit {
        if let handle { kowrk_stop(handle) }
        receiver.takeUnretainedValue().output.finish()
        receiver.release()
    }
}
