import Foundation
import Network
import VideoToolbox

/// Streams length-prefixed H.264 Annex-B access units to the PC receiver.
/// Protocol: [4-byte big-endian length][Annex-B AU] over TCP.
final class Sender {
    private var connection: NWConnection?
    private let queue = DispatchQueue(label: "phonecam.sender")
    private var pendingBytes = 0
    private let maxPending = 2_000_000

    var isConnected: Bool { connection?.state == .ready }
    var stateHandler: ((String) -> Void)?

    func connect(host: String, port: UInt16) {
        disconnect()
        let conn = NWConnection(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(rawValue: port) ?? 7777,
            using: .tcp)
        connection = conn
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready: self.stateHandler?("connected")
            case .waiting(let e): self.stateHandler?("waiting: \(e)")
            case .failed(let e): self.stateHandler?("failed: \(e)")
            case .cancelled: self.stateHandler?("disconnected")
            default: break
            }
        }
        conn.start(queue: queue)
    }

    func disconnect() {
        connection?.cancel()
        connection = nil
        pendingBytes = 0
    }

    /// Returns false if the frame was dropped due to backpressure.
    @discardableResult
    func send(accessUnit: Data, isKeyframe: Bool) -> Bool {
        guard let conn = connection, conn.state == .ready else { return false }
        if pendingBytes > maxPending && !isKeyframe { return false }

        var framed = Data(capacity: accessUnit.count + 4)
        var len = UInt32(accessUnit.count).bigEndian
        withUnsafeBytes(of: &len) { framed.append(contentsOf: $0) }
        framed.append(accessUnit)

        pendingBytes += framed.count
        conn.send(content: framed, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.pendingBytes -= framed.count
            if error != nil { self.stateHandler?("send error") }
        })
        return true
    }
}
