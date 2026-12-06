import Foundation
import Network

/// Minimal HTTP server that streams MJPEG (multipart/x-mixed-replace) to every client.
/// Any request on the port gets the stream, so it can also be opened in a browser.
/// Works over Wi-Fi and over USB (via the usbmuxd tunnel the Linux script opens).
final class MJPEGServer {
    static let boundary = "frame"

    private final class Client {
        let id: Int
        let connection: NWConnection
        var streaming = false
        var inFlight = 0

        init(id: Int, connection: NWConnection) {
            self.id = id
            self.connection = connection
        }
    }

    let port: UInt16

    var onClientsChanged: ((Int) -> Void)?
    var onStatus: ((String) -> Void)?

    private let queue = DispatchQueue(label: "mjpeg.server")
    private var listener: NWListener?
    private var clients: [Int: Client] = [:]
    private var nextId = 0

    private let countLock = NSLock()
    private var _streamingCount = 0

    /// Frames allowed in the send queue per client; extra frames are dropped to keep latency low.
    private let maxInFlight = 3

    init(port: UInt16) {
        self.port = port
    }

    /// Thread-safe; lets the capture thread skip JPEG encoding when nobody is watching.
    var hasClients: Bool {
        countLock.lock(); defer { countLock.unlock() }
        return _streamingCount > 0
    }

    func start() {
        queue.async { self.startListener() }
    }

    func broadcast(jpeg: Data) {
        queue.async {
            var part = Data()
            part.append(Data("--\(Self.boundary)\r\nContent-Type: image/jpeg\r\nContent-Length: \(jpeg.count)\r\n\r\n".utf8))
            part.append(jpeg)
            part.append(Data("\r\n".utf8))

            for client in self.clients.values where client.streaming {
                guard client.inFlight < self.maxInFlight else { continue }
                client.inFlight += 1
                let id = client.id
                client.connection.send(content: part, completion: .contentProcessed { [weak self] error in
                    guard let self else { return }
                    self.clients[id]?.inFlight -= 1
                    if error != nil { self.remove(id) }
                })
            }
        }
    }

    // MARK: - Private (all on `queue`)

    private func startListener() {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true

        do {
            let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
            l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
            l.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.onStatus?("Listening on port \(self.port)")
                case .failed(let error):
                    self.onStatus?("Server error: \(error.localizedDescription). Retrying…")
                    self.listener?.cancel()
                    self.listener = nil
                    self.queue.asyncAfter(deadline: .now() + 2) { self.startListener() }
                default:
                    break
                }
            }
            l.start(queue: queue)
            listener = l
        } catch {
            onStatus?("Could not start server: \(error.localizedDescription)")
        }
    }

    private func accept(_ connection: NWConnection) {
        let id = nextId
        nextId += 1
        clients[id] = Client(id: id, connection: connection)

        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.remove(id)
            default: break
            }
        }
        connection.start(queue: queue)
        receiveLoop(connection, id: id)
    }

    /// The first bytes received are the HTTP request: answer it with the stream headers.
    /// After that we keep reading only to notice when the client hangs up.
    private func receiveLoop(_ connection: NWConnection, id: Int) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            guard let self, let client = self.clients[id] else { return }
            if let data, !data.isEmpty, !client.streaming {
                let header = "HTTP/1.1 200 OK\r\n"
                    + "Content-Type: multipart/x-mixed-replace; boundary=\(Self.boundary)\r\n"
                    + "Cache-Control: no-cache, no-store\r\n"
                    + "Pragma: no-cache\r\n"
                    + "Connection: close\r\n\r\n"
                connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in })
                client.streaming = true
                self.publishCount()
            }
            if isComplete || error != nil {
                self.remove(id)
                return
            }
            self.receiveLoop(connection, id: id)
        }
    }

    private func remove(_ id: Int) {
        guard let client = clients.removeValue(forKey: id) else { return }
        client.connection.cancel()
        publishCount()
    }

    private func publishCount() {
        let n = clients.values.filter(\.streaming).count
        countLock.lock(); _streamingCount = n; countLock.unlock()
        onClientsChanged?(n)
    }
}
