import Foundation
import MeshCore
import Network

// MARK: - MeshTarget

/// Destination specification for connecting `MeshClient` to a Master node.
public enum MeshTarget: Equatable, Hashable, Sendable {
    /// Connect to a Master discovered via Bonjour / Apple AWDL.
    case bonjour(name: String, type: String, domain: String)
    /// Connect directly to an IP address or hostname and TCP port (manual fallback / testing).
    case hostPort(host: String, port: UInt16)

    /// Human-readable target label for UI status messages.
    public var displayName: String {
        switch self {
        case .bonjour(let name, _, _):
            return name
        case .hostPort(let host, let port):
            return "\(host):\(port)"
        }
    }

    /// Converts this target into a `Network.framework` endpoint.
    public func makeNWEndpoint() throws -> NWEndpoint {
        switch self {
        case .bonjour(let name, let type, let domain):
            return .service(name: name, type: type, domain: domain, interface: nil)
        case .hostPort(let host, let port):
            let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedHost.isEmpty else {
                throw MeshClientError.connectionFailed("Host cannot be empty.")
            }
            guard port > 0, let nwPort = NWEndpoint.Port(rawValue: port) else {
                throw MeshClientError.invalidPort(port)
            }
            return .hostPort(host: NWEndpoint.Host(trimmedHost), port: nwPort)
        }
    }
}

// MARK: - DiscoveredMaster

/// A MeshAudio Master node discovered via Bonjour over Wi-Fi or Apple AWDL.
public struct DiscoveredMaster: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let serviceType: String
    public let domain: String
    public let endpoint: NWEndpoint
    public let masterId: UUID?
    public let udpPort: UInt16?

    public var target: MeshTarget {
        .bonjour(name: name, type: serviceType, domain: domain)
    }

    public init(
        id: String,
        name: String,
        serviceType: String = AudioConstants.bonjourServiceType,
        domain: String = "local.",
        endpoint: NWEndpoint,
        masterId: UUID? = nil,
        udpPort: UInt16? = nil
    ) {
        self.id = id
        self.name = name
        self.serviceType = serviceType
        self.domain = domain
        self.endpoint = endpoint
        self.masterId = masterId
        self.udpPort = udpPort
    }
}

// MARK: - MeshBrowser

/// Discovers MeshAudio Master servers over both normal Wi-Fi and Apple AWDL peer-to-peer
/// using `NWBrowser` for `_meshaudio._tcp`.
///
/// All callbacks (`onMastersChanged`, `onError`) are dispatched on an internal serial
/// `.userInitiated` callback queue.
public final class MeshBrowser: @unchecked Sendable {

    private struct Callbacks {
        var onMastersChanged: (([DiscoveredMaster]) -> Void)?
        var onError: ((Error) -> Void)?
    }

    private let callbacksLock = UnfairLock()
    private var callbacks = Callbacks()

    public var onMastersChanged: (([DiscoveredMaster]) -> Void)? {
        get { callbacksLock.withLock { callbacks.onMastersChanged } }
        set { callbacksLock.withLock { callbacks.onMastersChanged = newValue } }
    }

    public var onError: ((Error) -> Void)? {
        get { callbacksLock.withLock { callbacks.onError } }
        set { callbacksLock.withLock { callbacks.onError = newValue } }
    }

    private let browserQueue = DispatchQueue(label: "com.meshaudio.browser", qos: .userInitiated)
    private let callbackQueue = DispatchQueue(label: "com.meshaudio.browser.callbacks", qos: .userInitiated)
    private let stateLock = UnfairLock()

    private var browser: NWBrowser?
    private var browserGeneration: UInt64 = 0
    private var masters: [DiscoveredMaster] = []

    public init() {}

    deinit {
        stopBrowsing()
    }

    /// Starts browsing for `_meshaudio._tcp` Masters (including Apple AWDL peer-to-peer).
    public func startBrowsing() {
        let shouldStart = stateLock.withLock { () -> Bool in
            browser == nil
        }
        guard shouldStart else { return }

        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(
            type: AudioConstants.bonjourServiceType,
            domain: nil
        )
        let params = NWParameters()
        params.includePeerToPeer = true

        let newBrowser = NWBrowser(for: descriptor, using: params)

        let generation: UInt64? = stateLock.withLock {
            guard browser == nil else { return nil }
            browserGeneration &+= 1
            browser = newBrowser
            return browserGeneration
        }

        guard let generation else {
            newBrowser.cancel()
            return
        }

        newBrowser.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .failed(let error) = state {
                self.stateLock.withLock {
                    guard self.browserGeneration == generation else { return }
                    self.enqueueErrorLocked(error)
                }
            }
        }

        newBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            let discovered = Self.parseResults(results)
            self.stateLock.withLock {
                guard self.browserGeneration == generation else { return }
                self.masters = discovered
                self.enqueueMastersChangedLocked(discovered)
            }
        }

        let stillCurrent = stateLock.withLock {
            browserGeneration == generation && browser === newBrowser
        }
        if stillCurrent {
            newBrowser.start(queue: browserQueue)
        } else {
            newBrowser.stateUpdateHandler = nil
            newBrowser.browseResultsChangedHandler = nil
            newBrowser.cancel()
        }
    }

    /// Stops Bonjour discovery and clears cached results.
    public func stopBrowsing() {
        let oldBrowser: NWBrowser? = stateLock.withLock {
            browserGeneration &+= 1
            let b = browser
            browser = nil
            masters.removeAll()
            return b
        }

        oldBrowser?.stateUpdateHandler = nil
        oldBrowser?.browseResultsChangedHandler = nil
        oldBrowser?.cancel()
    }

    /// Returns the most recently discovered Master servers.
    public func currentMasters() -> [DiscoveredMaster] {
        stateLock.withLock { masters }
    }

    // MARK: Helpers

    private static func parseResults(_ results: Set<NWBrowser.Result>) -> [DiscoveredMaster] {
        var byId: [String: DiscoveredMaster] = [:]

        for result in results {
            guard case .service(let name, let type, let domain, _) = result.endpoint else {
                continue
            }

            var masterId: UUID?
            var udpPort: UInt16?
            if case .bonjour(let txtRecord) = result.metadata {
                if let rawId = txtRecord["masterId"] {
                    masterId = UUID(uuidString: rawId)
                }
                if let rawPort = txtRecord["udpPort"], let parsed = UInt16(rawPort), parsed > 0 {
                    udpPort = parsed
                }
            }

            let id = "\(name).\(type).\(domain)"
            let item = DiscoveredMaster(
                id: id,
                name: name,
                serviceType: type,
                domain: domain,
                endpoint: result.endpoint,
                masterId: masterId,
                udpPort: udpPort
            )
            if let existing = byId[id] {
                let existingHasMetadata = existing.masterId != nil || existing.udpPort != nil
                let newHasMetadata = item.masterId != nil || item.udpPort != nil
                if newHasMetadata || !existingHasMetadata {
                    byId[id] = item
                }
            } else {
                byId[id] = item
            }
        }

        return byId.values.sorted { lhs, rhs in
            if lhs.name != rhs.name {
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
            return lhs.id < rhs.id
        }
    }

    /// Must be called while holding `stateLock` (lock order: `stateLock -> callbacksLock`).
    private func enqueueMastersChangedLocked(_ list: [DiscoveredMaster]) {
        guard let handler = callbacksLock.withLock({ callbacks.onMastersChanged }) else { return }
        callbackQueue.async { handler(list) }
    }

    /// Must be called while holding `stateLock` (lock order: `stateLock -> callbacksLock`).
    private func enqueueErrorLocked(_ error: Error) {
        guard let handler = callbacksLock.withLock({ callbacks.onError }) else { return }
        callbackQueue.async { handler(error) }
    }
}
