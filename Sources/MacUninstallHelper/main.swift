import Foundation
import MacUninstallCore
import MacUninstallHelperCore
import os

let log = Logger(subsystem: "com.macuninstall.helper", category: "helper")

/// Accepts XPC connections, but only from the app that shipped this helper.
final class ListenerDelegate: NSObject, NSXPCListenerDelegate, @unchecked Sendable {

    let service = HelperService()

    func listener(
        _ listener: NSXPCListener,
        shouldAcceptNewConnection newConnection: NSXPCConnection
    ) -> Bool {
        // Pin the caller to this app's code signature. In non-debug builds, a missing
        // team identifier yields nil and fails closed rather than accepting ad-hoc callers.
        guard let requirement = CodeSigning.clientRequirement else {
            log.error("Refusing XPC connection: no code-signing requirement could be derived.")
            return false
        }

        newConnection.setCodeSigningRequirement(requirement)
        newConnection.exportedInterface = NSXPCInterface(with: HelperProtocol.self)
        newConnection.exportedObject = service
        newConnection.resume()
        return true
    }
}

let delegate = ListenerDelegate()
let listener = NSXPCListener(machServiceName: HelperConstants.machServiceName)
listener.delegate = delegate
listener.resume()

log.info("MacUninstall helper started, protocol version \(HelperConstants.protocolVersion).")

dispatchMain()
