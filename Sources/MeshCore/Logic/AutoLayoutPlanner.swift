import Foundation

/// Pure, deterministic planner that assigns acoustic roles and crossover HPF flags
/// to all peers in the audio mesh based on hardware capabilities and selected preset.
public enum AutoLayoutPlanner {

    /// Computes per-peer `SpeakerConfig` assignments while preserving user trim, delay, and mute settings.
    ///
    /// - Parameters:
    ///   - peers: Ordered list of peers in the mesh. Input order is preserved deterministically
    ///            so speaker assignments do not swap between recalculations. Duplicate peer IDs
    ///            are ignored (first occurrence wins).
    ///   - masterBroadcastOnly: When `true`, any peer with `isMaster == true` is excluded from
    ///                          active acoustic role planning and marked `muted = true`.
    ///   - crossoverHz: Global crossover frequency applied to all peers (clamped to valid range).
    ///   - preset: Desired layout preset (`.auto`, `.system21`, `.stereoWithBass`, `.allFull`, `.manual`).
    ///   - existingConfigs: Previous per-peer configurations whose user-controlled `gainDb`,
    ///                      `delayOffsetMs`, `muted` (and `role`/`hpfEnabled` in `.manual`) are preserved.
    ///   - wasMasterBroadcastOnly: Previous `masterBroadcastOnly` state when known. When `nil`
    ///                             (default) or `true` and `masterBroadcastOnly` is `false`,
    ///                             the master peer is unmuted so toggling broadcast-only off
    ///                             does not leave `muted = true` stuck. Pass `false` on normal
    ///                             replans to preserve an explicit manual mute on the master.
    /// - Returns: A dictionary mapping every unique peer's `UUID` to its updated `SpeakerConfig`.
    public static func plan(
        peers: [PeerIdentity],
        masterBroadcastOnly: Bool,
        crossoverHz: Double = AudioConstants.defaultCrossoverHz,
        preset: LayoutPreset = .auto,
        existingConfigs: [UUID: SpeakerConfig] = [:],
        wasMasterBroadcastOnly: Bool? = nil
    ) -> [UUID: SpeakerConfig] {
        let clampedCrossover = SpeakerConfig.clampCrossover(crossoverHz)
        var seenPeerIDs = Set<UUID>()
        seenPeerIDs.reserveCapacity(peers.count)
        var uniquePeers: [PeerIdentity] = []
        uniquePeers.reserveCapacity(peers.count)
        for peer in peers where seenPeerIDs.insert(peer.id).inserted {
            uniquePeers.append(peer)
        }

        var result: [UUID: SpeakerConfig] = [:]
        result.reserveCapacity(uniquePeers.count)

        var activePeers: [PeerIdentity] = []
        activePeers.reserveCapacity(uniquePeers.count)

        for peer in uniquePeers {
            if peer.isMaster && masterBroadcastOnly {
                let existing = existingConfigs[peer.id]
                result[peer.id] = SpeakerConfig(
                    role: existing?.role ?? .full,
                    hpfEnabled: preset == .manual ? (existing?.hpfEnabled ?? false) : false,
                    crossoverHz: clampedCrossover,
                    gainDb: existing?.gainDb ?? 0.0,
                    delayOffsetMs: existing?.delayOffsetMs ?? 0.0,
                    muted: true
                )
            } else {
                activePeers.append(peer)
            }
        }

        guard !activePeers.isEmpty else {
            return result
        }

        // Prioritize master MacBook Pro first if multiple Pros are present, preserving relative order.
        let activePros: [PeerIdentity] = {
            let pros = activePeers.filter { $0.deviceClass == .macBookPro }
            let masterPros = pros.filter { $0.isMaster }
            let otherPros = pros.filter { !$0.isMaster }
            return masterPros + otherPros
        }()
        let activeNonPros = activePeers.filter { $0.deviceClass != .macBookPro }

        let shouldUnmuteMaster = !masterBroadcastOnly && (wasMasterBroadcastOnly != false)

        func makeConfig(
            for peer: PeerIdentity,
            role: SpeakerRole,
            hpfEnabled: Bool
        ) -> SpeakerConfig {
            let existing = existingConfigs[peer.id]
            let muted: Bool
            if peer.isMaster && shouldUnmuteMaster {
                muted = false
            } else {
                muted = existing?.muted ?? false
            }
            return SpeakerConfig(
                role: role,
                hpfEnabled: hpfEnabled,
                crossoverHz: clampedCrossover,
                gainDb: existing?.gainDb ?? 0.0,
                delayOffsetMs: existing?.delayOffsetMs ?? 0.0,
                muted: muted
            )
        }

        switch preset {
        case .auto:
            planAuto(
                activePros: activePros,
                activeNonPros: activeNonPros,
                makeConfig: makeConfig,
                result: &result
            )

        case .system21:
            planSystem21(
                activePeers: activePeers,
                activePros: activePros,
                makeConfig: makeConfig,
                result: &result
            )

        case .stereoWithBass:
            planStereoWithBass(
                activePeers: activePeers,
                activePros: activePros,
                makeConfig: makeConfig,
                result: &result
            )

        case .allFull:
            for peer in activePeers {
                result[peer.id] = makeConfig(for: peer, role: .full, hpfEnabled: false)
            }

        case .manual:
            for peer in activePeers {
                let existing = existingConfigs[peer.id]
                result[peer.id] = makeConfig(
                    for: peer,
                    role: existing?.role ?? .full,
                    hpfEnabled: existing?.hpfEnabled ?? false
                )
            }
        }

        return result
    }

    // MARK: - Preset Planners

    private static func planAuto(
        activePros: [PeerIdentity],
        activeNonPros: [PeerIdentity],
        makeConfig: (PeerIdentity, SpeakerRole, Bool) -> SpeakerConfig,
        result: inout [UUID: SpeakerConfig]
    ) {
        if let primaryPro = activePros.first {
            let extraPros = Array(activePros.dropFirst())

            switch activeNonPros.count {
            case 0:
                if extraPros.isEmpty {
                    // 1 Pro + 0 Air
                    result[primaryPro.id] = makeConfig(primaryPro, .full, false)
                } else {
                    // 2+ Pros + 0 Air: stereo across first two Pros, full on remaining Pros
                    result[primaryPro.id] = makeConfig(primaryPro, .left, false)
                    for (index, pro) in extraPros.enumerated() {
                        let role: SpeakerRole = (index == 0) ? .right : .full
                        result[pro.id] = makeConfig(pro, role, false)
                    }
                }

            case 1:
                // 1 Pro + 1 Air
                result[primaryPro.id] = makeConfig(primaryPro, .leftWithMonoBass, false)
                result[activeNonPros[0].id] = makeConfig(activeNonPros[0], .right, true)
                for pro in extraPros {
                    result[pro.id] = makeConfig(pro, .full, false)
                }

            default:
                // 1 Pro + 2+ Air
                result[primaryPro.id] = makeConfig(primaryPro, .subCenter, false)
                for (index, air) in activeNonPros.enumerated() {
                    let role: SpeakerRole
                    switch index {
                    case 0:
                        role = .left
                    case 1:
                        role = .right
                    default:
                        role = .full
                    }
                    result[air.id] = makeConfig(air, role, true)
                }
                for pro in extraPros {
                    result[pro.id] = makeConfig(pro, .full, false)
                }
            }
        } else {
            // 0 Pro (e.g., master is broadcast-only Pro, or master is an Air)
            switch activeNonPros.count {
            case 0:
                break
            case 1:
                result[activeNonPros[0].id] = makeConfig(activeNonPros[0], .full, false)
            default:
                for (index, peer) in activeNonPros.enumerated() {
                    let role: SpeakerRole
                    switch index {
                    case 0:
                        role = .left
                    case 1:
                        role = .right
                    default:
                        role = .full
                    }
                    result[peer.id] = makeConfig(peer, role, false)
                }
            }
        }
    }

    private static func planSystem21(
        activePeers: [PeerIdentity],
        activePros: [PeerIdentity],
        makeConfig: (PeerIdentity, SpeakerRole, Bool) -> SpeakerConfig,
        result: inout [UUID: SpeakerConfig]
    ) {
        if activePeers.count == 1 {
            result[activePeers[0].id] = makeConfig(activePeers[0], .full, false)
            return
        }

        let subPeer = activePros.first ?? activePeers[0]
        result[subPeer.id] = makeConfig(subPeer, .sub, false)

        let satellites = activePeers.filter { $0.id != subPeer.id }
        if satellites.count == 1 {
            result[satellites[0].id] = makeConfig(satellites[0], .full, true)
        } else {
            for (index, sat) in satellites.enumerated() {
                let role: SpeakerRole
                switch index {
                case 0:
                    role = .left
                case 1:
                    role = .right
                default:
                    role = .full
                }
                result[sat.id] = makeConfig(sat, role, true)
            }
        }
    }

    private static func planStereoWithBass(
        activePeers: [PeerIdentity],
        activePros: [PeerIdentity],
        makeConfig: (PeerIdentity, SpeakerRole, Bool) -> SpeakerConfig,
        result: inout [UUID: SpeakerConfig]
    ) {
        if activePeers.count == 1 {
            result[activePeers[0].id] = makeConfig(activePeers[0], .full, false)
            return
        }

        let bassLeftPeer = activePros.first ?? activePeers[0]
        result[bassLeftPeer.id] = makeConfig(bassLeftPeer, .leftWithMonoBass, false)

        let others = activePeers.filter { $0.id != bassLeftPeer.id }
        for (index, peer) in others.enumerated() {
            let role: SpeakerRole = (index == 0) ? .right : .full
            result[peer.id] = makeConfig(peer, role, true)
        }
    }
}
