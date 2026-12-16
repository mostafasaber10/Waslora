import Foundation
import Network
import Darwin
import Combine

final class LocalTransferServer: ObservableObject {
    @Published private(set) var address: String?
    @Published private(set) var isRunning = false
    @Published private(set) var message = "شغّل النقل عندما يكون الكمبيوتر والآيفون على شبكة Wi‑Fi نفسها."

    @Published private(set) var messages: [String] = []
    private var session: TransferSession?
    private var listener: NWListener?

    func send(_ message: String) {
        queue.async { self.session?.message("↗ " + message) }
    }
    private let queue = DispatchQueue(label: "com.waslora.ios.local-transfer", qos: .userInitiated)
    // All listener, connection, and file finalization work stays on this serial queue.
    private var connections: [UUID: TransferConnection] = [:]

    func start() {
        queue.async { [weak self] in
            guard let self, self.listener == nil else { return }
            do {
                let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
                let session = TransferSession()
                session.changed = { [weak self] messages in DispatchQueue.main.async { self?.messages = messages } }
                session.received = { DispatchQueue.main.async { NotificationCenter.default.post(name: .wasloraReceived, object: nil) } }
                self.session = session
                let newListener = try NWListener(using: .tcp, on: .any)
                newListener.newConnectionHandler = { [weak self, weak newListener] connection in
                    guard let self, let newListener, self.listener === newListener,
                          self.connections.count < 16 else {
                        connection.cancel()
                        return
                    }
                    let id = UUID()
                    let transfer = TransferConnection(connection: connection, token: token,
                                                      session: session, queue: self.queue) { [weak self] in
                        self?.connections.removeValue(forKey: id)
                    }
                    self.connections[id] = transfer
                    transfer.start()
                }
                newListener.stateUpdateHandler = { [weak self, weak newListener] state in
                    guard let self, let newListener, self.listener === newListener else { return }
                    switch state {
                    case .ready:
                        guard let port = newListener.port, let ip = Self.localIPv4() else {
                            self.stopOnQueue(message: "تعذر العثور على عنوان Wi‑Fi. تحقق من اتصال الآيفون والكمبيوتر بالشبكة نفسها.")
                            return
                        }
                        self.publish(address: "http://\(ip):\(port.rawValue)/\(token)/#\(session.secret)",
                                     message: "افتح الرابط في متصفح الكمبيوتر المتصل بالشبكة نفسها.")
                    case .failed(let error):
                        self.stopOnQueue(message: "تعذر تشغيل النقل: \(error.localizedDescription)")
                    case .cancelled:
                        self.stopOnQueue(message: "تم إيقاف النقل المحلي.")
                    default:
                        break
                    }
                }
                self.listener = newListener
                self.publish(address: nil, message: "جارٍ تشغيل صفحة النقل المحلية…")
                newListener.start(queue: self.queue)
            } catch {
                self.publish(address: nil, message: "تعذر تشغيل النقل المحلي: \(error.localizedDescription)")
            }
        }
    }

    func stop() {
        queue.async { [weak self] in self?.stopOnQueue(message: "تم إيقاف النقل المحلي.") }
    }

    private func stopOnQueue(message: String) {
        listener?.newConnectionHandler = nil
        listener?.stateUpdateHandler = nil
        listener?.cancel()
        listener = nil
        session = nil
        TransferOutbox.clear()
        DispatchQueue.main.async { self.messages = [] }
        let active = Array(connections.values)
        connections.removeAll()
        active.forEach { $0.cancel() }
        publish(address: nil, message: message)
    }

    private func publish(address: String?, message: String) {
        DispatchQueue.main.async { [weak self] in
            self?.address = address
            self?.isRunning = address != nil
            self?.message = message
        }
    }

    private static func localIPv4() -> String? {
        var firstAddress: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&firstAddress) == 0, let firstAddress else { return nil }
        defer { freeifaddrs(firstAddress) }
        var current: UnsafeMutablePointer<ifaddrs>? = firstAddress
        while let item = current {
            let interface = String(cString: item.pointee.ifa_name)
            if (interface == "en0" || interface.hasPrefix("bridge")), let address = item.pointee.ifa_addr,
               Int32(address.pointee.sa_family) == AF_INET {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let result = getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
                if result == 0 { return String(cString: host) }
            }
            current = item.pointee.ifa_next
        }
        return nil
    }
}

private final class TransferConnection {
    private let connection: NWConnection
    private let token: String
    private let session: TransferSession
    private let queue: DispatchQueue
    private var onFinish: (() -> Void)?
    private var timeout: DispatchSourceTimer?
    private var buffer = Data()
    private var expected: Int?
    private var didRespond = false
    private var finished = false
    private static let headerLimit = 32 * 1024

    init(connection: NWConnection, token: String, session: TransferSession, queue: DispatchQueue,
         onFinish: @escaping () -> Void) {
        self.connection = connection
        self.token = token
        self.session = session
        self.queue = queue
        self.onFinish = onFinish
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.cancel()
            default:
                break
            }
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in self?.cancel() }
        timeout = timer
        resetTimeout()
        timer.resume()
        connection.start(queue: queue)
        receive()
    }

    func cancel() {
        guard !finished else { return }
        finished = true
        timeout?.setEventHandler {}
        timeout?.cancel()
        timeout = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        let completion = onFinish
        onFinish = nil
        completion?()
    }

    private func resetTimeout() {
        timeout?.schedule(deadline: .now() + 60)
    }

    private func receive() {
        guard !finished, !didRespond else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !self.finished else { return }
            if error != nil { self.cancel(); return }
            if let data, !data.isEmpty {
                self.resetTimeout()
                self.buffer.append(data)
                if self.expected != nil { self.processPacket() }
                else { self.parseRequestIfReady() }
            }
            // A client may half-close its request side while still awaiting our response.
            guard !self.finished, !self.didRespond else { return }
            if isComplete {
                self.reject(status: 400, reason: "Bad Request", message: "انقطع الطلب قبل اكتمال البيانات.")
            } else {
                self.receive()
            }
        }
    }

    private func parseRequestIfReady() {
        guard !didRespond, !finished else { return }
        guard let marker = buffer.range(of: Data([13, 10, 13, 10])) else {
            if buffer.count > Self.headerLimit {
                reject(status: 431, reason: "Request Header Fields Too Large")
            }
            return
        }
        guard marker.lowerBound <= Self.headerLimit else {
            reject(status: 431, reason: "Request Header Fields Too Large")
            return
        }
        let headerData = buffer.subdata(in: 0..<marker.lowerBound)
        let body = buffer.subdata(in: marker.upperBound..<buffer.endIndex)
        buffer.removeAll(keepingCapacity: false)
        guard let text = String(data: headerData, encoding: .utf8),
              !text.unicodeScalars.contains(where: { $0.value == 0 }) else {
            reject(status: 400, reason: "Bad Request"); return
        }
        let lines = text.components(separatedBy: "\r\n")
        let first = lines.first?.split(separator: " ") ?? []
        guard first.count == 3, first[2] == "HTTP/1.1" || first[2] == "HTTP/1.0" else {
            reject(status: 400, reason: "Bad Request"); return
        }
        let method = String(first[0])
        let target = String(first[1])
        var headers: [String: String] = [:]
        let fieldCharacters = CharacterSet(charactersIn: "!#$%&'*+-.^_\u{0060}|~0123456789abcdefghijklmnopqrstuvwxyz")
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else {
                reject(status: 400, reason: "Bad Request"); return
            }
            let name = String(line[..<colon]).lowercased()
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, name.unicodeScalars.allSatisfy({ fieldCharacters.contains($0) }),
                  !value.unicodeScalars.contains(where: { $0.value < 32 && $0.value != 9 || $0.value == 127 }),
                  headers[name] == nil else {
                reject(status: 400, reason: "Bad Request"); return
            }
            headers[name] = value
        }
        guard first[2] != "HTTP/1.1" || !(headers["host"] ?? "").isEmpty else {
            reject(status: 400, reason: "Bad Request"); return
        }
        // Browser File uploads have a known Content-Length. Reject ambiguous framing.
        guard headers["transfer-encoding"] == nil else {
            reject(status: 501, reason: "Not Implemented", message: "أرسل الملف بطول Content-Length محدد."); return
        }
        guard headers["expect"] == nil else {
            reject(status: 417, reason: "Expectation Failed"); return
        }
        var contentLength: Int64 = 0
        if let length = headers["content-length"] {
            guard !length.isEmpty, length.utf8.allSatisfy({ (48...57).contains($0) }),
                  let parsed = Int64(length) else {
                reject(status: 400, reason: "Bad Request"); return
            }
            contentLength = parsed
        }
        guard target.hasPrefix("/"), !target.hasPrefix("//"),
              let components = URLComponents(string: target),
              components.scheme == nil, components.host == nil, components.fragment == nil,
              let requestPath = components.percentEncodedPath.removingPercentEncoding,
              !requestPath.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else {
            reject(status: 400, reason: "Bad Request"); return
        }
        let prefix = "/\(token)/"
        guard requestPath.hasPrefix(prefix) else { respond(status: 403, reason: "Forbidden", body: Data()); return }
        let route = String(requestPath.dropFirst(prefix.count))
        if method == "POST" && route == "exchange" {
            guard (28...1_060_000).contains(contentLength), headers["content-type"] == "application/octet-stream" else {
                reject(status: 400, reason: "Bad Request"); return
            }
            expected = Int(contentLength)
            buffer = body
            processPacket()
            return
        }
        guard method == "GET", contentLength == 0, body.isEmpty,
              route.isEmpty || route == "drop.js" else { reject(status: 404, reason: "Not Found"); return }
        let ext = route.isEmpty ? "html" : "js"
        guard let file = Bundle.main.url(forResource: "drop", withExtension: ext),
              let data = try? Data(contentsOf: file) else { reject(status: 404, reason: "Not Found"); return }
        respond(status: 200, reason: "OK", type: route.isEmpty ? "text/html; charset=utf-8" : "application/javascript", body: data)
    }

    private func processPacket() {
        guard let expected, buffer.count >= expected else { return }
        guard buffer.count == expected, let data = try? session.handle(buffer) else {
            reject(status: 403, reason: "Forbidden"); return
        }
        respond(status: 200, reason: "OK", type: "application/octet-stream", body: data)
    }

    private static let commonHeaders =
        "Content-Security-Policy: default-src 'self'; media-src blob:; style-src 'unsafe-inline'; object-src 'none'; base-uri 'none'\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nX-Frame-Options: DENY\r\nConnection: close\r\n"

    private func respond(status: Int, reason: String, type: String = "text/plain; charset=utf-8", body: Data, headOnly: Bool = false) {
        guard !finished, !didRespond else { return }
        didRespond = true
        var response = Data("HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n\(Self.commonHeaders)\r\n".utf8)
        if !headOnly { response.append(body) }
        connection.send(content: response, isComplete: true, completion: .contentProcessed { [weak self] _ in self?.cancel() })
    }

    private func reject(status: Int, reason: String, message: String = "") {
        buffer.removeAll()
        respond(status: status, reason: reason, body: Data(message.utf8))
    }
}

extension Notification.Name {
    static let wasloraReceived = Notification.Name("WasloraReceived")
}
