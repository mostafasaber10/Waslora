import Foundation
import Network

// Reuse the iPhone HTTP parser, AES-GCM session and file I/O over loopback in CI.
@main
struct DropServer {
    static func main() throws {
        UserDefaults.standard.set("en", forKey: "language")
        let inbox = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let session = TransferSession(inbox: inbox)
        let token = UUID().uuidString.lowercased()
        let queue = DispatchQueue(label: "waslora.drop.smoke")
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        var active = [UUID: TransferConnection]()
        session.received = {
            let url = inbox.appendingPathComponent("folder/clip.mp4")
            TransferOutbox.enqueue(url, path: "folder/clip.mp4", backup: "test-id")
        }
        listener.newConnectionHandler = { connection in
            let id = UUID()
            let client = TransferConnection(connection: connection, token: token, session: session, queue: queue) {
                active.removeValue(forKey: id)
            }
            active[id] = client
            client.start()
        }
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                print("http://127.0.0.1:\(listener.port!.rawValue)/\(token)/#\(session.secret)")
                fflush(stdout)
            case .failed(let error):
                fatalError(error.localizedDescription)
            default: break
            }
        }
        listener.start(queue: queue)
        dispatchMain()
    }
}
