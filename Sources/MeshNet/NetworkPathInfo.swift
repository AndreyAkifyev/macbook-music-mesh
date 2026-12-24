import Foundation
import Network

/// Shared internal helpers for classifying `NWPath` network interfaces and formatting `NWEndpoint`s
/// consistently across `MeshServer` and `MeshClient`.
internal enum NetworkPathInfo {

    /// Pure value representation of an `NWInterface` so classification logic is unit-testable
    /// without requiring live AWDL / Wi-Fi / Ethernet `NWPath` objects.
    internal struct InterfaceDescriptor: Equatable, Sendable {
        let name: String
        let type: NWInterface.InterfaceType
        let isUsedByPath: Bool

        init(name: String, type: NWInterface.InterfaceType, isUsedByPath: Bool = true) {
            self.name = name
            self.type = type
            self.isUsedByPath = isUsedByPath
        }
    }

    /// Classifies the active network transport interface from `path` (and optional fallback `endpoint`).
    ///
    /// Precedence:
    /// 1. Explicit loopback endpoints (`127.x.x.x`, `::1`, `::ffff:127.x.x.x`, `localhost`) -> `"Local"`
    /// 2. Explicit `NWInterface` bound directly to `path.localEndpoint` / `path.remoteEndpoint`
    ///    (highest specificity: distinguishes `fe80::...%awdl0` -> `"AWDL"` vs `fe80::...%en0` -> `"Wi-Fi"`).
    /// 3. Active interfaces on `path.availableInterfaces` (ignoring `awdl*` whenever endpoints are IPv4
    ///    or non-link-local IPv6, since Apple AWDL is strictly IPv6 link-local `fe80::/10`, and inspecting
    ///    the primary active interface first so `[en0, awdl0]` never mislabels Wi-Fi as `"AWDL"`).
    /// 4. Path interface type flags (`usesInterfaceType`), then `fallbackEndpoint`.
    static func interfaceLabel(from path: NWPath?, fallbackEndpoint: NWEndpoint? = nil) -> String {
        guard let path else {
            return classify(
                localEndpoint: nil,
                remoteEndpoint: nil,
                availableInterfaces: [],
                usesWiFi: false,
                usesWiredEthernet: false,
                usesLoopback: false,
                fallbackEndpoint: fallbackEndpoint
            )
        }

        let descriptors = path.availableInterfaces.map { iface in
            InterfaceDescriptor(
                name: iface.name,
                type: iface.type,
                isUsedByPath: path.usesInterfaceType(iface.type)
            )
        }

        return classify(
            localEndpoint: path.localEndpoint,
            remoteEndpoint: path.remoteEndpoint,
            availableInterfaces: descriptors,
            usesWiFi: path.usesInterfaceType(.wifi),
            usesWiredEthernet: path.usesInterfaceType(.wiredEthernet),
            usesLoopback: path.usesInterfaceType(.loopback),
            fallbackEndpoint: fallbackEndpoint
        )
    }

    /// Pure classification engine used by `interfaceLabel(from:fallbackEndpoint:)` and unit tests.
    internal static func classify(
        localEndpoint: NWEndpoint?,
        remoteEndpoint: NWEndpoint?,
        availableInterfaces: [InterfaceDescriptor],
        usesWiFi: Bool,
        usesWiredEthernet: Bool,
        usesLoopback: Bool,
        fallbackEndpoint: NWEndpoint? = nil
    ) -> String {
        // 1. Explicit loopback endpoints always classify as `"Local"`, even if peer-to-peer
        //    interfaces (e.g. `awdl0`) also appear in `availableInterfaces`.
        if isLoopbackEndpoint(localEndpoint) || isLoopbackEndpoint(remoteEndpoint) {
            return "Local"
        }

        // 2. Check interface bound directly to local/remote IP endpoints (highest specificity:
        //    accurately distinguishes `fe80::...%awdl0` vs `fe80::...%en0`).
        for endpoint in [localEndpoint, remoteEndpoint] {
            if let endpoint, let label = labelFromEndpointInterface(endpoint) {
                return label
            }
        }

        // 3. Apple AWDL (`awdl0`) is strictly IPv6 link-local (`fe80::/10`). If either resolved
        //    endpoint is IPv4 or non-link-local IPv6, this socket CANNOT be running over AWDL.
        let canBeAWDL = endpointAllowsAWDL(localEndpoint) && endpointAllowsAWDL(remoteEndpoint)

        // Prefer interfaces whose type is actively used by the path, preserving OS preference order.
        let usedInterfaces = availableInterfaces.filter(\.isUsedByPath)
        let rawCandidates = usedInterfaces.isEmpty ? availableInterfaces : usedInterfaces
        let candidates = canBeAWDL
            ? rawCandidates
            : rawCandidates.filter { !isAWDLInterfaceName($0.name) }

        if let primary = candidates.first {
            let primaryLabel = label(name: primary.name, type: primary.type)
            if primaryLabel != "Other" {
                return primaryLabel
            }
        }

        // 4. Fall back to path-level interface type flags when candidate list was empty or `"Other"`.
        if usesWiFi || candidates.contains(where: { $0.type == .wifi }) {
            return "Wi-Fi"
        }
        if usesWiredEthernet || candidates.contains(where: { $0.type == .wiredEthernet }) {
            return "Ethernet"
        }
        if usesLoopback || candidates.contains(where: { $0.type == .loopback }) {
            return "Local"
        }

        // 5. Fallback endpoint (e.g. before `NWPath` has resolved endpoints/interfaces).
        if let fallbackEndpoint {
            if isLoopbackEndpoint(fallbackEndpoint) {
                return "Local"
            }
            if let label = labelFromEndpointInterface(fallbackEndpoint) {
                return label
            }
        }

        return "Other"
    }

    /// Formats a remote `NWEndpoint` into a concise human-readable address string (e.g. `"192.168.1.42:54321"`).
    static func formatEndpoint(_ endpoint: NWEndpoint?) -> String {
        guard let endpoint else { return "" }
        switch endpoint {
        case .hostPort(let host, let port):
            switch host {
            case .ipv4(let v4):
                return "\(v4):\(port.rawValue)"
            case .ipv6(let v6):
                return "[\(v6)]:\(port.rawValue)"
            case .name(let name, _):
                return "\(name):\(port.rawValue)"
            @unknown default:
                return "\(host):\(port.rawValue)"
            }
        case .service(let name, let type, let domain, _):
            return "\(name).\(type).\(domain)"
        default:
            return String(describing: endpoint)
        }
    }

    // MARK: - Private Helpers

    private static func isAWDLInterfaceName(_ name: String) -> Bool {
        name.lowercased().hasPrefix("awdl")
    }

    private static func endpointAllowsAWDL(_ endpoint: NWEndpoint?) -> Bool {
        guard let endpoint, case .hostPort(let host, _) = endpoint else {
            return true
        }
        switch host {
        case .ipv4:
            return false
        case .ipv6(let v6):
            return v6.isLinkLocal
        case .name:
            return true
        @unknown default:
            return true
        }
    }

    private static func labelFromEndpointInterface(_ endpoint: NWEndpoint) -> String? {
        guard case .hostPort(let host, _) = endpoint else {
            return nil
        }
        switch host {
        case .ipv6(let v6):
            guard let iface = v6.interface else { return nil }
            return label(name: iface.name, type: iface.type)
        case .ipv4(let v4):
            guard let iface = v4.interface else { return nil }
            return label(name: iface.name, type: iface.type)
        case .name:
            return nil
        @unknown default:
            return nil
        }
    }

    private static func label(name: String, type: NWInterface.InterfaceType) -> String {
        if isAWDLInterfaceName(name) {
            return "AWDL"
        }
        switch type {
        case .wifi:
            return "Wi-Fi"
        case .wiredEthernet:
            return "Ethernet"
        case .loopback:
            return "Local"
        default:
            return "Other"
        }
    }

    private static func isLoopbackEndpoint(_ endpoint: NWEndpoint?) -> Bool {
        guard let endpoint, case .hostPort(let host, _) = endpoint else {
            return false
        }
        switch host {
        case .ipv4(let v4):
            return v4.rawValue.first == 127
        case .ipv6(let v6):
            if v6 == IPv6Address.loopback {
                return true
            }
            if let mappedV4 = v6.asIPv4, mappedV4.rawValue.first == 127 {
                return true
            }
            return false
        case .name(let name, _):
            let lowered = name.lowercased()
            return lowered == "localhost" || lowered == "127.0.0.1" || lowered == "::1"
        @unknown default:
            return false
        }
    }
}
