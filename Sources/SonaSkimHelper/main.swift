import Foundation
import SkimBridge
import SkimHelperCore

/// Sona.app の中の XPC サービス（Contents/XPCServices）。App Sandbox を付けずに署名し、
/// yt-dlp / ffmpeg を起動する。アプリに埋め込んだサービスなので、接続できるのはこのアプリだけ。
final class ListenerDelegate: NSObject, NSXPCListenerDelegate {
    private let engine = SkimEngine()

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: SkimHelperXPC.self)
        connection.remoteObjectInterface = NSXPCInterface(with: SkimHelperProgressXPC.self)
        nonisolated(unsafe) let peer = connection
        let service = SkimHelperService(engine: engine) { job, data in
            (peer.remoteObjectProxy as? any SkimHelperProgressXPC)?.progress(job: job, value: data)
        }
        connection.exportedObject = service
        connection.invalidationHandler = { service.cancelAll() }
        connection.interruptionHandler = { service.cancelAll() }
        connection.resume()
        return true
    }
}

let delegate = ListenerDelegate()
let listener = NSXPCListener.service()
listener.delegate = delegate
listener.resume()
