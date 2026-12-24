import AppKit
import Network

/// The system's view of the network, and of sleep.
@MainActor
final class MacNetwork: Hop.Network {
    private let monitor = NWPathMonitor()
    private var last: (online: Bool, over: [String])?
    private var wake: NSObjectProtocol?

    func watch(_ changed: @escaping @MainActor (Bool) -> Void) {
        monitor.pathUpdateHandler = { [weak self] path in
            let now = (online: path.status == .satisfied, over: path.availableInterfaces.map(\.name))
            Task { @MainActor in
                guard let self else { return }
                let before = self.last
                self.last = now
                // The first report only says how things are.
                if let before { if before != now { changed(now.online) } } else if !now.online { changed(false) }
            }
        }
        monitor.start(queue: DispatchQueue(label: "hop.network"))
        wake = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { changed(self?.last?.online ?? true) }
        }
    }

    deinit {
        monitor.cancel()
        if let wake { NSWorkspace.shared.notificationCenter.removeObserver(wake) }
    }
}
