import Foundation
import Network

/// Minimal HTTP server that streams MJPEG (multipart/x-mixed-replace) to every allowed client.
///
/// Who may connect:
/// - USB: the usbmuxd tunnel arrives on the phone's loopback interface. Loopback clients need
///   no access code, but their Host header must be an IP address or "localhost", so a web page
///   on the computer can't reach the tunnel through DNS rebinding.
/// - Wi-Fi: only when `wifiEnabled` is on (otherwise the listener is bound to 127.0.0.1), and
///   only with the access code as the request path: `GET /<code>`.
final class MJPEGServer {
    static let boundary = "frame"

    private final class Client {
        let id: Int
        let connection: NWConnection
        /// Came in over loopback, i.e. the USB tunnel (or the phone itself).
        let isLocal: Bool
        var streaming = false
        var inFlight = 0
        var request = Data()

        init(id: Int, connection: NWConnection, isLocal: Bool) {
            self.id = id
            self.connection = connection
            self.isLocal = isLocal
        }
    }

    let port: UInt16

    var onClientsChanged: ((Int) -> Void)?
    var onStatus: ((String) -> Void)?

    private let queue = DispatchQueue(label: "mjpeg.server")
    private var listener: NWListener?
    /// Bumped each time the listener is replaced, so stale callbacks and retries are ignored.
    private var listenerGeneration = 0
    private var running = false
    private var clients: [Int: Client] = [:]
    private var nextId = 0

    private var wifiEnabled = false
    private var accessCode = ""

    private let countLock = NSLock()
    private var _streamingCount = 0

    /// Frames allowed in the send queue per client; extra frames are dropped to keep latency low.
    private let maxInFlight = 3
    /// Largest HTTP request head we accept.
    private let maxRequestSize = 8192

    init(port: UInt16) {
        self.port = port
    }

    /// Thread-safe; lets the capture thread skip JPEG encoding when nobody is watching.
    var hasClients: Bool {
        countLock.lock(); defer { countLock.unlock() }
        return _streamingCount > 0
    }

    func start() {
        queue.async {
            self.running = true
            self.startListener()
        }
    }

    /// Changing either value disconnects Wi-Fi clients; USB clients stay connected.
    func configure(wifiEnabled: Bool, accessCode: String) {
        queue.async {
            let wifiChanged = wifiEnabled != self.wifiEnabled
            let codeChanged = accessCode != self.accessCode
            self.wifiEnabled = wifiEnabled
            self.accessCode = accessCode
            if wifiChanged || codeChanged {
                for client in self.clients.values where !client.isLocal { self.remove(client.id) }
            }
            if wifiChanged && self.running { self.startListener() }
        }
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
        listener?.cancel()
        listener = nil
        listenerGeneration += 1
        let generation = listenerGeneration

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true
        let port = NWEndpoint.Port(rawValue: self.port)!
        let wifi = wifiEnabled

        do {
            let l: NWListener
            if wifi {
                l = try NWListener(using: params, on: port)
            } else {
                // Loopback only: reachable through the USB tunnel, invisible on the network.
                params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
                l = try NWListener(using: params)
            }
            l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
            l.stateUpdateHandler = { [weak self] state in
                guard let self, generation == self.listenerGeneration else { return }
                switch state {
                case .ready:
                    self.onStatus?("Listening on port \(self.port) (\(wifi ? "USB and Wi-Fi" : "USB only"))")
                case .failed(let error):
                    self.onStatus?("Server error: \(error.localizedDescription). Retrying…")
                    self.listener?.cancel()
                    self.listener = nil
                    self.queue.asyncAfter(deadline: .now() + 2) {
                        guard generation == self.listenerGeneration else { return }
                        self.startListener()
                    }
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
        let isLocal = Self.isLoopback(connection.endpoint)
        // The loopback-only listener shouldn't hand us anything else, but don't rely on it.
        guard isLocal || wifiEnabled else {
            connection.cancel()
            return
        }

        let id = nextId
        nextId += 1
        clients[id] = Client(id: id, connection: connection, isLocal: isLocal)

        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.remove(id)
            default: break
            }
        }
        connection.start(queue: queue)
        receiveLoop(connection, id: id)
    }

    /// Reads the HTTP request head and answers it with the stream, or refuses it.
    /// After that we keep reading only to notice when the client hangs up.
    private func receiveLoop(_ connection: NWConnection, id: Int) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            guard let self, let client = self.clients[id] else { return }
            if let data, !data.isEmpty, !client.streaming {
                client.request.append(data)
                if let end = client.request.range(of: Data("\r\n\r\n".utf8)) {
                    let head = String(decoding: client.request[..<end.lowerBound], as: UTF8.self)
                    client.request = Data()
                    guard self.isAllowed(head, client: client) else {
                        self.refuse(client)
                        return
                    }
                    self.startStreaming(client)
                } else if client.request.count > self.maxRequestSize {
                    self.refuse(client)
                    return
                }
            }
            if isComplete || error != nil {
                self.remove(id)
                return
            }
            self.receiveLoop(connection, id: id)
        }
    }

    private func isAllowed(_ head: String, client: Client) -> Bool {
        let lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.first?.split(separator: " ") ?? []
        guard requestLine.count >= 2, requestLine[0] == "GET" else { return false }

        if client.isLocal {
            // Browsers always send Host; a DNS-rebinding page would send its own hostname.
            let host = lines.dropFirst()
                .first { $0.lowercased().hasPrefix("host:") }
                .map { $0.dropFirst("host:".count).trimmingCharacters(in: .whitespaces) }
            return host.map(Self.isIPOrLocalhost) ?? true
        }

        guard wifiEnabled else { return false }
        var path = Substring(requestLine[1])
        if let query = path.firstIndex(of: "?") { path = path[..<query] }
        let code = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return Self.constantTimeEqual(code, accessCode)
    }

    private func startStreaming(_ client: Client) {
        let header = "HTTP/1.1 200 OK\r\n"
            + "Content-Type: multipart/x-mixed-replace; boundary=\(Self.boundary)\r\n"
            + "Cache-Control: no-cache, no-store\r\n"
            + "Pragma: no-cache\r\n"
            + "Connection: close\r\n\r\n"
        client.connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in })
        client.streaming = true
        publishCount()
    }

    private func refuse(_ client: Client) {
        let body = "Wrong or missing access code. Use the address shown in the Webcam app.\n"
        let response = "HTTP/1.1 403 Forbidden\r\n"
            + "Content-Type: text/plain; charset=utf-8\r\n"
            + "Content-Length: \(body.utf8.count)\r\n"
            + "Connection: close\r\n\r\n"
            + body
        let id = client.id
        client.connection.send(content: Data(response.utf8), completion: .contentProcessed { [weak self] _ in
            self?.remove(id)
        })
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

    // MARK: - Helpers

    private static func isLoopback(_ endpoint: NWEndpoint) -> Bool {
        guard case let .hostPort(host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let address): return address.isLoopback
        case .ipv6(let address): return address.isLoopback || (address.asIPv4?.isLoopback ?? false)
        default: return false
        }
    }

    /// True for "127.0.0.1:5000", "[::1]:5000", "localhost" and the like: anything but a hostname.
    private static func isIPOrLocalhost(_ hostHeader: String) -> Bool {
        if hostHeader.hasPrefix("[") {
            guard let end = hostHeader.firstIndex(of: "]") else { return false }
            return IPv6Address(String(hostHeader[hostHeader.index(after: hostHeader.startIndex)..<end])) != nil
        }
        var host = Substring(hostHeader)
        if let colon = host.lastIndex(of: ":") { host = host[..<colon] }
        return host.lowercased() == "localhost" || IPv4Address(String(host)) != nil
    }

    private static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard !y.isEmpty, x.count == y.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<x.count { diff |= x[i] ^ y[i] }
        return diff == 0
    }
}
